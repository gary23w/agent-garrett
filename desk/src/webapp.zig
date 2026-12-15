//! One bounded page of local app logins. Only the poller does HTTP.
//! The command queue carries a wake-up, never user input or credentials.
const std = @import("std");
const net = @import("netcli.zig");

pub const capacity = 12;
pub const Action = enum { read, create, suspend_login, restore_login, allow, close, list_models, family_model };

pub const Request = struct {
    port: u16,
    page: usize,
    size: usize,
    action: Action,
    buf: [2048]u8 = undefined,
    len: usize = 0,

    pub fn prepare(r: *Request, email: []const u8, password: []const u8) !void {
        var w = std.Io.Writer.fixed(&r.buf);
        switch (r.action) {
            .read, .list_models => {},
            .family_model => try std.json.Stringify.value(.{ .model = email }, .{}, &w),
            .create => {
                if (password.len < 8 or password.len > 200 or email.len > 254) return error.InvalidLogin;
                try std.json.Stringify.value(.{ .email = email, .password = password }, .{}, &w);
            },
            .suspend_login, .restore_login => {
                const verb: []const u8 = if (r.action == .suspend_login) "ban" else "unban";
                try std.json.Stringify.value(.{ .email = email, .action = verb }, .{}, &w);
            },
            .allow, .close => try std.json.Stringify.value(.{ .open = r.action == .allow }, .{}, &w),
        }
        r.len = w.buffered().len;
    }

    pub fn wipe(r: *Request) void {
        std.crypto.secureZero(u8, &r.buf);
        r.len = 0;
    }
};

pub const Login = struct {
    id: u64 = 0,
    email: [254]u8 = undefined,
    len: usize = 0,
    banned: bool = false,
    admin: bool = false,

    pub fn address(l: *const Login) []const u8 {
        return l.email[0..l.len];
    }
};

const Model = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn set(self: *Model, name: []const u8) !void {
        if (name.len > self.buf.len) return error.InvalidModel;
        self.len = name.len;
        @memcpy(self.buf[0..self.len], name);
    }

    pub fn str(self: *const Model) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const State = struct {
    private_model: Model = .{},
    private_managed: bool = false,
    choices: [12]Model = @splat(.{}),
    choice_count: usize = 0,
    port: u16 = 0,
    ready: bool = false,
    busy: bool = false,
    page: usize = 0,
    size: usize = 0,
    total: usize = 0,
    rows: [capacity]Login = @splat(.{}),
    count: usize = 0,
    registration: bool = false,
    managed: bool = false,
    host_connected: bool = false,
    model: [128]u8 = undefined,
    model_len: usize = 0,
    // Messages are constant strings. Never display an arbitrary response body.
    message: []const u8 = "",
    failed: bool = false,

    pub fn failure(port: u16, message: []const u8) State {
        return .{ .port = port, .failed = true, .message = message };
    }

    fn decode(s: *State, gpa: std.mem.Allocator, json: []const u8) !void {
        const Wire = struct {
            page: usize,
            total: usize,
            open_registration: bool,
            managed: bool,
            host_connected: bool = false,
            hosted_model: []const u8,
            private_model: []const u8 = "",
            private_managed: bool = false,
            installed: []const []const u8 = &.{},
            users: []const struct { id: u64, email: []const u8, banned: bool, admin: bool },
        };
        const parsed = try std.json.parseFromSlice(Wire, gpa, json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const v = parsed.value;
        if (v.users.len > capacity or v.users.len > s.size or v.hosted_model.len > s.model.len or
            s.size == 0 or v.page > (v.total -| 1) / s.size or v.users.len != @min(s.size, v.total - v.page * s.size)) return error.InvalidPage;
        s.page = v.page;
        s.total = v.total;
        s.count = v.users.len;
        s.registration = v.open_registration;
        s.managed = v.managed;
        s.host_connected = v.host_connected;
        try s.private_model.set(v.private_model);
        s.private_managed = v.private_managed;
        s.choice_count = @min(s.choices.len, v.installed.len);
        for (v.installed[0..s.choice_count], 0..) |name, i| try s.choices[i].set(name);
        s.model_len = v.hosted_model.len;
        @memcpy(s.model[0..s.model_len], v.hosted_model);
        for (v.users, 0..) |u, i| {
            const row = &s.rows[i];
            if (u.email.len == 0 or u.email.len > row.email.len) return error.InvalidLogin;
            row.* = .{ .id = u.id, .len = u.email.len, .admin = u.admin, .banned = u.banned };
            @memcpy(row.email[0..row.len], u.email);
        }
        s.ready = true;
    }
};

const denied = "Sign in with the local administrator account to manage app logins.";

pub fn run(io: std.Io, gpa: std.mem.Allocator, token: []const u8, r: *Request) State {
    if (token.len == 0) return State.failure(r.port, denied);
    var result: State = .{ .port = r.port, .size = r.size };
    if (r.action != .read and r.action != .list_models) {
        const target: net.WebChange = switch (r.action) {
            .create => .create,
            .suspend_login, .restore_login => .moderate,
            .allow, .close => .registration,
            .family_model => .family_model,
            .read, .list_models => unreachable,
        };
        const response = net.webChange(io, gpa, r.port, token, target, r.buf[0..r.len]) orelse
            return State.failure(r.port, "Could not confirm the change. Refresh before trying again.");
        defer gpa.free(response.body);
        r.wipe();
        if (response.status == 401 or response.status == 403) return State.failure(r.port, denied);
        result.failed = response.status < 200 or response.status >= 300;
        result.message = if (result.failed) switch (r.action) {
            .create => if (std.mem.indexOf(u8, response.body, "already has an account") != null)
                "That email already has a login."
            else if (response.status == 400) "Check the email and password, then try again." else "Could not save this login.",
            .family_model => "Check your organizer sign-in and that this model is still installed.",
            else => "The server declined the change. Review the current settings.",
        } else switch (r.action) {
            .family_model => "Private chat settings updated. Reload the local app to see the change.",
            .create => "Login created. Share the email and password with this person privately.",
            .suspend_login => "Login suspended. Sessions ended and active swarms paused.",
            .restore_login => "Login restored. The user can sign in again.",
            .allow => "Registration is open on this computer until you close it or the server stops.",
            .close => "Registration closed. Existing logins still work.",
            .read, .list_models => unreachable,
        };
    }
    const response = net.webLogins(io, gpa, r.port, token, r.page, r.size, r.action == .list_models) orelse
        return State.failure(r.port, if (r.action == .read) "Local server unavailable. Check the connection and refresh." else "Could not reload logins. Refresh before trying again.");
    defer gpa.free(response.body);
    if (response.status == 401 or response.status == 403) return State.failure(r.port, denied);
    if (response.status == 404) return State.failure(r.port, "This local server needs an update. Restart with the latest Agent Garrett build.");
    if (response.status != 200) return State.failure(r.port, "Could not load logins. Try Refresh.");
    result.decode(gpa, response.body) catch return State.failure(r.port, "Could not read login details. Try Refresh.");
    if (r.action == .list_models and result.choice_count == 0) result.message = "No local models found. Start Ollama with a downloaded model on this computer, then try again.";
    return result;
}

test "Family model picker retains only local choices and serializes turning it off" {
    var s: State = .{ .size = 1 };
    try s.decode(std.testing.allocator,
        \\{"page":0,"total":0,"open_registration":false,"managed":false,"hosted_model":"hosted","users":[],"private_model":"local:8b","installed":["local:8b","other"]}
    );
    try std.testing.expectEqualStrings("local:8b", s.private_model.str());
    try std.testing.expectEqual(@as(usize, 2), s.choice_count);
    try std.testing.expectEqualStrings("other", s.choices[1].str());
    var req: Request = .{ .action = .family_model, .port = 8788, .page = 0, .size = 1 };
    try req.prepare("", "");
    try std.testing.expectEqualStrings("{\"model\":\"\"}", req.buf[0..req.len]);
}

test "Web App credentials round trip without truncation and are wiped" {
    var r: Request = .{ .port = 8787, .page = 0, .size = 3, .action = .create };
    try std.testing.expectError(error.InvalidLogin, r.prepare("a@b.test", "short"));
    const password = "space \" and \\ escaped";
    try r.prepare("a@b.test", password);
    const json = try std.json.parseFromSlice(struct { email: []const u8, password: []const u8 }, std.testing.allocator, r.buf[0..r.len], .{});
    defer json.deinit();
    try std.testing.expectEqualStrings(password, json.value.password);
    r.wipe();
    for (r.buf) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "App shows one host connection independently of local logins" {
    var s: State = .{ .size = 1 };
    const page =
        \\{"page":1,"total":2,"open_registration":false,"managed":false,"hosted_model":"test","host_connected":true,"users":[{"id":1,"email":"admin@a.test","admin":true,"banned":false}]}
    ;
    try s.decode(std.testing.allocator, page);
    try std.testing.expect(s.ready and s.rows[0].admin and s.host_connected and !s.registration and s.page == 1);
    try std.testing.expectEqualStrings("admin@a.test", s.rows[0].address());
    s.size = 3;
    try std.testing.expectError(error.InvalidPage, s.decode(std.testing.allocator, page));
}
