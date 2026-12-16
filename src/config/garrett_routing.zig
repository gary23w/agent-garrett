//! The routing table: which Agent Garrett model each role of a turn runs on.
//!
//! A turn is not one kind of work. The engine asks for a model by role (worker/chat/engine.zig Role): `coding` writes
//! the replies and does the work, `thinking` plans and summarizes, `prompting` makes the short decisions between
//! steps and drives a swarm's housekeeping. The service offers more than one labelled model and charges each request
//! what it used, so which label answers for which role is the owner's lever on what their account is spent on.
//!
//!   GET  /api/v1/garrett/routing   the table, the styles, and the labels this account may use
//!   POST /api/v1/garrett/routing   {"style":"economy"} or any of {"coding":"...","thinking":"...","prompting":"..."}
//!
//! The table is kept per user, in this server's data folder ({data}/u{uid}/garrett-routing.json); the desk and the
//! command line change the same one. With no table every role runs on garrett_model.MODEL, as it always did.
//!
//! A label is only ever used while the service lists it as available. When it stops being offered, the role runs on
//! garrett_model.MODEL and the table keeps the choice for when it comes back.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const garrett_model = @import("garrett_model.zig");
const garrett_oauth = @import("garrett_oauth.zig");
const App = http.App;

const GENERAL = garrett_model.MODEL;
/// The economy model: fewer credits for the same tokens.
const ECONOMY = "cyber-router-2";

pub const Label = struct {
    buf: [garrett_model.LABEL_MAX]u8 = undefined,
    len: usize = 0,

    pub fn of(label: []const u8) Label {
        var l: Label = .{};
        const v = if (garrett_model.validLabel(label)) label else GENERAL;
        @memcpy(l.buf[0..v.len], v);
        l.len = v.len;
        return l;
    }
    pub fn str(l: *const Label) []const u8 {
        return l.buf[0..l.len];
    }
    fn eql(l: *const Label, other: []const u8) bool {
        return std.mem.eql(u8, l.str(), other);
    }
};

pub const Table = struct {
    coding: Label,
    thinking: Label,
    prompting: Label,

    pub fn from(coding: []const u8, thinking: []const u8, prompting: []const u8) Table {
        return .{ .coding = .of(coding), .thinking = .of(thinking), .prompting = .of(prompting) };
    }
    fn same(t: *const Table, o: *const Table) bool {
        return t.coding.eql(o.coding.str()) and t.thinking.eql(o.thinking.str()) and t.prompting.eql(o.prompting.str());
    }
    fn onlyGeneral(t: *const Table) bool {
        return t.coding.eql(GENERAL) and t.thinking.eql(GENERAL) and t.prompting.eql(GENERAL);
    }
};

/// A style is a ready-made table. It is not stored: the table is, and the style shown is the first that matches it.
pub const Style = enum { general, balanced, economy };

pub fn preset(style: Style) Table {
    return switch (style) {
        .general => .from(GENERAL, GENERAL, GENERAL),
        // The short decisions between steps are many and small: they move first. The replies and the plans stay.
        .balanced => .from(GENERAL, GENERAL, ECONOMY),
        .economy => .from(ECONOMY, ECONOMY, ECONOMY),
    };
}

/// The style whose table this is, or "custom".
fn styleOf(t: *const Table) []const u8 {
    for (std.enums.values(Style)) |s| if (t.same(&preset(s))) return @tagName(s);
    return "custom";
}

// ------------------------------------------------------------------------------ the kept table

const FILE_MAX = 1024;
var file_mtx: std.Io.Mutex = .init;

fn pathFor(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/u{d}/garrett-routing.json", .{ app.data, uid }) catch null;
}

/// `uid`'s table as they chose it; every role on the general model when they chose none.
pub fn chosen(app: *App, uid: u64) Table {
    var pb: [700]u8 = undefined;
    const path = pathFor(app, uid, &pb) orelse return preset(.general);
    var fb: [FILE_MAX]u8 = undefined;
    const raw = blk: {
        file_mtx.lockUncancelable(app.io);
        defer file_mtx.unlock(app.io);
        break :blk std.Io.Dir.cwd().readFile(app.io, path, &fb) catch return preset(.general);
    };
    var mem: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const Kept = struct { coding: []const u8 = GENERAL, thinking: []const u8 = GENERAL, prompting: []const u8 = GENERAL };
    const k = std.json.parseFromSliceLeaky(Kept, fba.allocator(), raw, .{ .ignore_unknown_fields = true }) catch return preset(.general);
    return .from(k.coding, k.thinking, k.prompting);
}

fn save(app: *App, uid: u64, t: *const Table) !void {
    var pb: [700]u8 = undefined;
    const path = pathFor(app, uid, &pb) orelse return error.PathTooLong;
    var bb: [FILE_MAX]u8 = undefined;
    // Labels are plain words (validLabel), so nothing here needs escaping.
    const body = try std.fmt.bufPrint(&bb, "{{\"coding\":\"{s}\",\"thinking\":\"{s}\",\"prompting\":\"{s}\"}}\n", .{ t.coding.str(), t.thinking.str(), t.prompting.str() });
    file_mtx.lockUncancelable(app.io);
    defer file_mtx.unlock(app.io);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| _ = try cwd.createDirPathStatus(app.io, dir, .default_dir);
    var tb: [710]u8 = undefined;
    const part = try std.fmt.bufPrint(&tb, "{s}.part", .{path});
    try cwd.writeFile(app.io, .{ .sub_path = part, .data = body });
    errdefer cwd.deleteFile(app.io, part) catch {};
    try cwd.rename(part, cwd, path, app.io);
}

// ------------------------------------------------------------------------------ what a turn uses

/// The table `uid`'s next request runs on: their own, with every label the service does not offer now replaced by the
/// general model. A table that names only the general model asks nobody.
pub fn inUse(app: *App, uid: u64) Table {
    const t = chosen(app, uid);
    if (t.onlyGeneral()) return t;
    const list = garrett_model.modelsFor(app, uid) orelse return preset(.general);
    return offered(&t, &list);
}

fn offered(t: *const Table, list: *const garrett_model.Models) Table {
    const pick = struct {
        fn of(l: *const Label, from: *const garrett_model.Models) []const u8 {
            return if (from.offers(l.str())) l.str() else GENERAL;
        }
    }.of;
    return .from(pick(&t.coding, list), pick(&t.thinking, list), pick(&t.prompting, list));
}

/// The endpoints of one turn, by role. `thinking` and `prompting` are null when they run on coding's model, which is
/// how the engine knows there is no second model (ModelTrio.pick, independentReviewer).
pub const Trio = struct {
    coding: garrett_model.Resolved,
    thinking: ?garrett_model.Resolved = null,
    prompting: ?garrett_model.Resolved = null,
};

/// Where each role of `uid`'s turn sends its requests, `arena`'s. Null when this server does not run on the hosted
/// model (private mode, or a test's App): the caller keeps the providers it was given.
pub fn trio(app: *App, uid: u64, arena: std.mem.Allocator) ?Trio {
    const at = garrett_model.resolve(app, uid, arena) orelse return null;
    const t = inUse(app, uid);
    const coding = arena.dupe(u8, t.coding.str()) catch return .{ .coding = at };
    var out: Trio = .{ .coding = .{ .base = at.base, .key = at.key, .model = coding } };
    inline for (.{ "thinking", "prompting" }) |role| {
        const l = @field(t, role);
        if (!l.eql(coding)) {
            if (arena.dupe(u8, l.str())) |model| {
                @field(out, role) = .{ .base = at.base, .key = at.key, .model = model };
            } else |_| {}
        }
    }
    return out;
}

// ------------------------------------------------------------------------------ the route

const ROLES = .{ "coding", "thinking", "prompting" };

/// GET and POST /api/v1/garrett/routing. `known` is false when the service could not be asked which models this
/// account may use; the table can then only be put back on the general model.
pub fn routing(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const list = garrett_model.modelsFor(app, u.id);
    if (req.method == .POST) {
        const Body = struct { style: []const u8 = "", coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };
        const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
        var next = chosen(app, u.id);
        if (b.style.len > 0) {
            next = preset(std.meta.stringToEnum(Style, b.style) orelse return http.badReq(res, "style is general, balanced or economy"));
        }
        inline for (ROLES) |role| {
            const label = @field(b, role);
            if (label.len > 0) {
                if (!garrett_model.validLabel(label)) return http.badReq(res, "unknown model");
                @field(next, role) = .of(label);
            }
        }
        inline for (ROLES) |role| {
            const l = @field(next, role);
            // Only what this request sets is checked: a label chosen earlier that is not offered now stays in the table.
            const set = b.style.len > 0 or @field(b, role).len > 0;
            if (set and !l.eql(GENERAL)) {
                const models = list orelse return http.badReq(res, if (!app.hosted())
                    "This server is in private mode. Switch back to Agent Garrett to change which of its models you use."
                else if (!garrett_oauth.signedIn(app, u.id))
                    "Sign in to Agent Garrett to choose which models you use."
                else
                    "Agent Garrett could not be asked which models your account can use. Try again.");
                if (!models.offers(l.str())) {
                    return http.badReq(res, try std.fmt.allocPrint(res.arena, "{s} is not offered right now.", .{l.str()}));
                }
            }
        }
        save(app, u.id, &next) catch return http.serverErr(res, "The routing table could not be saved.");
    }
    const t = chosen(app, u.id);
    const now = if (list) |*l| offered(&t, l) else preset(.general);
    const Shown = struct { id: []const u8, available: bool, note: []const u8 };
    var shown: std.ArrayListUnmanaged(Shown) = .empty;
    if (list) |*l| {
        for (l.all()) |*m| try shown.append(res.arena, .{ .id = try res.arena.dupe(u8, m.id()), .available = m.available, .note = try res.arena.dupe(u8, m.note()) });
    } else try shown.append(res.arena, .{ .id = GENERAL, .available = true, .note = "" });
    const styles = std.enums.values(Style);
    const Made = struct { name: []const u8, coding: []const u8, thinking: []const u8, prompting: []const u8 };
    var tables: [styles.len]Table = undefined;
    var made: [styles.len]Made = undefined;
    for (styles, &tables, &made) |s, *from, *m| {
        from.* = preset(s);
        m.* = .{ .name = @tagName(s), .coding = from.coding.str(), .thinking = from.thinking.str(), .prompting = from.prompting.str() };
    }
    try res.json(.{
        .ok = true,
        .hosted = app.hosted(),
        .signed_in = garrett_oauth.signedIn(app, u.id),
        .known = list != null,
        .style = styleOf(&t),
        .coding = t.coding.str(),
        .thinking = t.thinking.str(),
        .prompting = t.prompting.str(),
        // What a turn started now would run on: differs from the table only while a chosen label is not offered.
        .in_use = .{ .coding = now.coding.str(), .thinking = now.thinking.str(), .prompting = now.prompting.str() },
        .styles = &made,
        .models = shown.items,
    }, .{});
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "a style is shown by the table it makes, and any other table is custom" {
    // each is its own table: two that matched would show the first one whichever was picked
    for (std.enums.values(Style)) |s| try tt.expectEqualStrings(@tagName(s), styleOf(&preset(s)));
    try tt.expectEqualStrings("custom", styleOf(&Table.from(ECONOMY, GENERAL, ECONOMY)));
    // every style keeps to the labels the service has, and one that is not a label never gets in
    for (std.enums.values(Style)) |s| {
        const t = preset(s);
        inline for (ROLES) |role| {
            const l = @field(t, role);
            try tt.expect(l.eql(GENERAL) or l.eql(ECONOMY));
        }
    }
    try tt.expect(Label.of("no such\"model").eql(GENERAL));
}

test "the table is kept per user, and a role runs on the general model while its label is not offered" {
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(gpa, io, "zig-routing-table-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    const uid: u64 = 910_001;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // No table: one model, and no second endpoint for the engine to see.
    const plain = trio(&ta.app, uid, a).?;
    try tt.expectEqualStrings(GENERAL, plain.coding.model);
    try tt.expect(plain.thinking == null and plain.prompting == null);

    try save(&ta.app, uid, &Table.from(GENERAL, ECONOMY, ECONOMY));
    try tt.expect(chosen(&ta.app, uid + 1).onlyGeneral()); // another user's table is their own
    garrett_model.testModels(io, uid, garrett_model.testList(&.{ GENERAL, ECONOMY }));
    const split = trio(&ta.app, uid, a).?;
    try tt.expectEqualStrings(GENERAL, split.coding.model);
    try tt.expectEqualStrings(ECONOMY, split.thinking.?.model);
    try tt.expectEqualStrings(ECONOMY, split.prompting.?.model);
    try tt.expectEqualStrings(split.coding.base, split.thinking.?.base); // the relay, with the same bearer
    try tt.expectEqualStrings(split.coding.key, split.prompting.?.key);

    garrett_model.testModels(io, uid, garrett_model.testList(&.{GENERAL})); // the economy model was switched off
    const without = trio(&ta.app, uid, a).?;
    try tt.expect(without.thinking == null and without.prompting == null);
    try tt.expect(chosen(&ta.app, uid).thinking.eql(ECONOMY)); // the choice is kept for when it is back
    garrett_model.testModels(io, uid, null); // the service could not be asked
    try tt.expect(inUse(&ta.app, uid).onlyGeneral());

    try ta.cfg.setPrivate(true);
    try tt.expect(trio(&ta.app, uid, a) == null);
}

test "the routing route sets a style or one role, and refuses a model the account is not offered" {
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(gpa, io, "zig-routing-route-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    const email = "routing@example.test";
    try ta.auth.register(email, "synthetic test password");
    const token = try ta.auth.login(email, "synthetic test password");
    defer gpa.free(token);
    const cookie = try std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
    defer gpa.free(cookie);
    const uid = ta.auth.whoami(token).?.id;
    garrett_model.testModels(io, uid, garrett_model.testList(&.{ GENERAL, ECONOMY }));

    const Case = struct { style: []const u8 = "", prompting: []const u8 = "", status: u16, shown: []const u8 = "", prompt_on: []const u8 = "" };
    for ([_]Case{
        .{ .prompting = "cyber-advanced-2", .status = 400 },
        .{ .prompting = "bad label", .status = 400 },
        .{ .style = "turbo", .status = 400 },
        .{ .style = "economy", .status = 200, .shown = "economy", .prompt_on = ECONOMY },
        .{ .prompting = GENERAL, .status = 200, .shown = "custom", .prompt_on = GENERAL },
        .{ .style = "general", .status = 200, .shown = "general", .prompt_on = GENERAL },
    }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        web.header("cookie", cookie);
        web.json(.{ .style = c.style, .prompting = c.prompting });
        try routing(&ta.app, web.req, web.res);
        try web.expectStatus(c.status);
        if (c.status != 200) continue;
        const got = (try web.getJson()).object;
        try tt.expectEqualStrings(c.shown, got.get("style").?.string);
        try tt.expectEqualStrings(c.prompt_on, got.get("prompting").?.string);
        try tt.expectEqual(@as(usize, 2), got.get("models").?.array.items.len);
        // what each style sets, so no client repeats the table
        const styles = got.get("styles").?.array.items;
        try tt.expectEqual(std.enums.values(Style).len, styles.len);
        try tt.expectEqualStrings(ECONOMY, styles[@intFromEnum(Style.economy)].object.get("coding").?.string);
    }
    // offline: the table can still be read, and put back on the general model
    garrett_model.testModels(io, uid, null);
    for ([_]struct { style: []const u8, status: u16 }{ .{ .style = "economy", .status = 400 }, .{ .style = "general", .status = 200 } }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        web.header("cookie", cookie);
        web.json(.{ .style = c.style });
        try routing(&ta.app, web.req, web.res);
        try web.expectStatus(c.status);
    }
}
