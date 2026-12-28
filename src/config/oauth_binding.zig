//! Bind a browser consent reply to the browser and local credential that started it.
const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");

pub const Verdict = enum { allow, redirect, deny };
const Alias = enum { configured, loopback, localhost };

pub const Binding = struct {
    native: bool = false,
    uid: u64 = 0,
    credential: [128]u8 = @splat(0),
    credential_len: usize = 0,
    nonce: [48]u8 = @splat(0),
    alias: Alias = .configured,

    fn current(self: *const Binding, app: *http.App) bool {
        const credential = self.credential[0..self.credential_len];
        if (self.native) {
            const keys = app.keys orelse return false;
            const uid = keys.verify(credential) orelse return false;
            const user = app.auth.userById(uid) orelse return false;
            return uid == self.uid and !user.banned and app.auth.isAdmin(user);
        }
        const user = app.auth.whoami(credential) orelse return false;
        return user.id == self.uid and !user.banned;
    }
};

const Target = struct { authority: []const u8, path: []const u8, secure: bool };

fn target(url: []const u8) ?Target {
    const secure = std.mem.startsWith(u8, url, "https://");
    const rest = if (secure) url[8..] else if (std.mem.startsWith(u8, url, "http://")) url[7..] else return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or std.mem.indexOfAny(u8, rest, "?#\r\n") != null) return null;
    return .{ .authority = rest[0..slash], .path = rest[slash..], .secure = secure };
}

fn localAuthority(host: []const u8, port: u16) bool {
    var buf: [64]u8 = undefined;
    const literal = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch return false;
    if (std.ascii.eqlIgnoreCase(host, literal)) return true;
    const named = std.fmt.bufPrint(&buf, "localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(host, named);
}

fn aliasFor(app: *http.App, t: Target, host: []const u8) ?Alias {
    if (std.ascii.eqlIgnoreCase(host, t.authority)) return .configured;
    // Only these two names can carry a callback to another origin. The port must
    // be our actual listener, never a request-controlled hostname or destination.
    if (t.secure or app.serve_port == 0 or !localAuthority(t.authority, app.serve_port) or !localAuthority(host, app.serve_port)) return null;
    return if (host.len >= 10 and std.ascii.eqlIgnoreCase(host[0..10], "localhost:")) .localhost else .loopback;
}

pub fn begin(app: *http.App, req: *httpz.Request, res: *httpz.Response, identity: http.Identity, callback_url: []const u8, cookie_name: []const u8, state: []const u8) !?Binding {
    var binding: Binding = .{ .uid = identity.user.id };
    if (identity.source == .api_key) {
        // The native desktop has no browser session cookie. Only the computer's
        // owner, authenticated by a key over a direct loopback socket, gets this
        // exception; a proxy, LAN client or rebound web page cannot claim it.
        if (!app.auth.isAdmin(identity.user) or !http.directLocal(req) or req.header("origin") != null or
            !localAuthority(req.header("host") orelse "", app.serve_port))
        {
            try http.badReq(res, "Start browser sign-in from this computer's desktop app or an authenticated browser session.");
            return null;
        }
        const credential = http.apiKeyFromReq(req) orelse return null;
        if (credential.len > binding.credential.len) return null;
        binding.native = true;
        binding.credential_len = credential.len;
        @memcpy(binding.credential[0..credential.len], credential);
        return binding;
    }
    const t = target(callback_url) orelse {
        try http.badReq(res, "The browser callback address is not configured correctly.");
        return null;
    };
    binding.alias = aliasFor(app, t, req.header("host") orelse "") orelse {
        try http.badReq(res, "Open the local web app at the browser callback's hostname to start sign-in.");
        return null;
    };
    const credential = http.sessionToken(req) orelse return null;
    if (credential.len > binding.credential.len) return null;
    binding.credential_len = credential.len;
    @memcpy(binding.credential[0..credential.len], credential);
    var raw: [24]u8 = undefined;
    app.io.random(&raw);
    binding.nonce = std.fmt.bytesToHex(raw, .lower);
    const binding_cookie = try std.fmt.allocPrint(res.arena, "{s}_{s}={s}; HttpOnly; SameSite=Lax; Path={s}; Max-Age=600{s}", .{
        cookie_name, state, binding.nonce, t.path, if (t.secure or http.viaProxy(req)) "; Secure" else "",
    });
    res.header("Set-Cookie", binding_cookie);
    return binding;
}

fn cookie(req: *httpz.Request, name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, req.header("cookie") orelse return null, ';');
    while (parts.next()) |part| {
        const p = std.mem.trim(u8, part, " \t");
        if (p.len > name.len and std.mem.eql(u8, p[0..name.len], name) and p[name.len] == '=') return p[name.len + 1 ..];
    }
    return null;
}

fn encoded(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') try out.append(a, c) else {
            try out.append(a, '%');
            try out.append(a, hex[c >> 4]);
            try out.append(a, hex[c & 15]);
        }
    }
}

pub fn check(binding: *const Binding, app: *http.App, req: *httpz.Request, res: *httpz.Response, callback_url: []const u8, cookie_name: []const u8, state: []const u8, code: []const u8, oauth_error: []const u8, description: []const u8) !Verdict {
    res.header("Cache-Control", "no-store");
    res.header("Referrer-Policy", "no-referrer");
    if (!binding.current(app)) return .deny;
    if (binding.native) return if (http.directLocal(req) and localAuthority(req.header("host") orelse "", app.serve_port)) .allow else .deny;
    const t = target(callback_url) orelse return .deny;
    var host_buf: [64]u8 = undefined;
    const expected_host = switch (binding.alias) {
        .configured => t.authority,
        .loopback => try std.fmt.bufPrint(&host_buf, "127.0.0.1:{d}", .{app.serve_port}),
        .localhost => try std.fmt.bufPrint(&host_buf, "localhost:{d}", .{app.serve_port}),
    };
    const host = req.header("host") orelse return .deny;
    if (!std.ascii.eqlIgnoreCase(host, expected_host)) {
        if (binding.alias == .configured or !std.ascii.eqlIgnoreCase(host, t.authority) or t.secure or
            !localAuthority(t.authority, app.serve_port) or !http.directLocal(req)) return .deny;
        var location: std.ArrayListUnmanaged(u8) = .empty;
        try location.print(res.arena, "http://{s}{s}?state=", .{ expected_host, t.path });
        try encoded(res.arena, &location, state);
        if (code.len > 0) {
            try location.appendSlice(res.arena, "&code=");
            try encoded(res.arena, &location, code);
        }
        if (oauth_error.len > 0) {
            try location.appendSlice(res.arena, "&error=");
            try encoded(res.arena, &location, oauth_error);
            try location.appendSlice(res.arena, "&error_description=");
            try encoded(res.arena, &location, description);
        }
        res.status = 303;
        res.header("Location", location.items);
        res.body = "Continue sign-in in the local app.";
        return .redirect;
    }
    const name = try std.fmt.allocPrint(res.arena, "{s}_{s}", .{ cookie_name, state });
    const got = cookie(req, name) orelse return .deny;
    if (!std.mem.eql(u8, got, &binding.nonce)) return .deny;
    if (http.sessionToken(req)) |session| {
        return if (std.mem.eql(u8, session, binding.credential[0..binding.credential_len])) .allow else .deny;
    }
    // nl_sess is SameSite=Strict and is withheld on the provider's navigation.
    // Commit a local document first, then make one same-origin navigation. The
    // resulting request must carry the exact initiating session; changing local
    // workspaces or deleting the cookie cannot complete the previous sign-in.
    const query = try req.query();
    if (query.get("browser") != null) return .deny;
    res.status = 200;
    res.content_type = .HTML;
    res.body = "<!doctype html><meta charset=\"utf-8\"><title>Completing sign-in</title><p>Completing sign-in in this browser.</p><script>const u=new URL(location.href);u.searchParams.set('browser','1');location.replace(u.href);</script>";
    return .redirect;
}

pub fn clear(res: *httpz.Response, callback_url: []const u8, cookie_name: []const u8, state: []const u8) !void {
    const t = target(callback_url) orelse return;
    res.header("Set-Cookie", try std.fmt.allocPrint(res.arena, "{s}_{s}=; HttpOnly; SameSite=Lax; Path={s}; Max-Age=0{s}", .{ cookie_name, state, t.path, if (t.secure) "; Secure" else "" }));
}

test "a browser consent reply needs its own nonce and the exact live local session" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    var ta = try http.testApp(a, threaded.io(), "zig-oauth-browser-binding-tmp");
    defer ta.deinit();
    ta.app.serve_port = 8787;
    ta.auth.register("browser-owner@example.test", "correct horse battery") catch return error.SkipZigTest;
    const session = try ta.auth.login("browser-owner@example.test", "correct horse battery");
    defer a.free(session);
    const local_cookie = try std.fmt.allocPrint(a, http.COOKIE ++ "={s}", .{session});
    defer a.free(local_cookie);
    const callback_url = "http://127.0.0.1:8787/api/v1/oauth/garrett/callback";
    var start_web = httpz.testing.init(.{});
    defer start_web.deinit();
    start_web.header("host", "127.0.0.1:8787");
    start_web.header("cookie", local_cookie);
    const identity = http.requireIdentity(&ta.app, start_web.req, start_web.res).?;
    const binding = (try begin(&ta.app, start_web.req, start_web.res, identity, callback_url, "test_binding", "state-a")).?;
    try start_web.expectHeader("Set-Cookie", try std.fmt.allocPrint(start_web.arena, "test_binding_state-a={s}; HttpOnly; SameSite=Lax; Path=/api/v1/oauth/garrett/callback; Max-Age=600", .{binding.nonce}));
    const bound_cookie = try std.fmt.allocPrint(a, "test_binding_state-a={s}; {s}", .{ binding.nonce, local_cookie });
    defer a.free(bound_cookie);

    var reply = httpz.testing.init(.{});
    defer reply.deinit();
    reply.header("host", "127.0.0.1:8787");
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
    reply.header("cookie", "test_binding_state-a=wrong-browser");
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
    const nonce_only = try std.fmt.allocPrint(a, "test_binding_state-a={s}", .{binding.nonce});
    defer a.free(nonce_only);
    reply.req.headers.reset();
    reply.header("host", "127.0.0.1:8787");
    reply.header("cookie", nonce_only);
    try std.testing.expectEqual(Verdict.redirect, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
    try std.testing.expect(std.mem.indexOf(u8, reply.res.body, "provider-code") == null);
    reply.query("browser", "1");
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
    reply.req.headers.reset();
    reply.header("host", "127.0.0.1:8787");
    reply.header("cookie", bound_cookie);
    try std.testing.expectEqual(Verdict.allow, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
    const other_session = try ta.auth.login("browser-owner@example.test", "correct horse battery");
    defer a.free(other_session);
    const switched = try std.fmt.allocPrint(a, "test_binding_state-a={s}; " ++ http.COOKIE ++ "={s}", .{ binding.nonce, other_session });
    defer a.free(switched);
    reply.req.headers.reset();
    reply.header("host", "127.0.0.1:8787");
    reply.header("cookie", switched);
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
    reply.req.headers.reset();
    reply.header("host", "127.0.0.1:8787");
    reply.header("cookie", bound_cookie);
    try ta.auth.logoutChecked(session);
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, reply.req, reply.res, callback_url, "test_binding", "state-a", "provider-code", "", ""));
}

test "only a direct loopback owner key may start a native consent flow" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    var ta = try http.testApp(a, threaded.io(), "zig-oauth-native-binding-tmp");
    defer ta.deinit();
    ta.app.serve_port = 8787;
    ta.auth.register("desktop-owner@example.test", "correct horse battery") catch return error.SkipZigTest;
    const uid = ta.auth.idForEmail("desktop-owner@example.test").?;
    var keys = http.ApiKeys.init(a, ta.auth.nb);
    defer keys.deinit();
    ta.app.keys = &keys;
    const key = try keys.create(uid, "native desktop");
    defer a.free(key);
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{key});
    defer a.free(bearer);
    const callback_url = "http://127.0.0.1:8787/api/v1/oauth/garrett/callback";
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.req.address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 40000 } };
    web.header("host", "127.0.0.1:8787");
    web.header("authorization", bearer);
    const identity = http.requireIdentity(&ta.app, web.req, web.res).?;
    const binding = (try begin(&ta.app, web.req, web.res, identity, callback_url, "test_binding", "native-state")).?;
    try std.testing.expect(binding.native);
    try std.testing.expectEqual(Verdict.allow, try check(&binding, &ta.app, web.req, web.res, callback_url, "test_binding", "native-state", "code", "", ""));
    web.header("cf-connecting-ip", "203.0.113.9");
    try std.testing.expect((try begin(&ta.app, web.req, web.res, identity, callback_url, "test_binding", "proxied-state")) == null);
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, web.req, web.res, callback_url, "test_binding", "native-state", "code", "", ""));
    var remote = httpz.testing.init(.{});
    defer remote.deinit();
    remote.req.address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 8 }, .port = 40000 } };
    remote.header("host", "127.0.0.1:8787");
    remote.header("authorization", bearer);
    try std.testing.expect((try begin(&ta.app, remote.req, remote.res, identity, callback_url, "test_binding", "remote-state")) == null);
    for ([_]bool{ false, true }) |page_origin| {
        var page = httpz.testing.init(.{});
        defer page.deinit();
        page.req.address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 40000 } };
        page.header("host", if (page_origin) "127.0.0.1:8787" else "attacker.test:8787");
        page.header("authorization", bearer);
        if (page_origin) page.header("origin", "http://attacker.test:8787");
        try std.testing.expect((try begin(&ta.app, page.req, page.res, identity, callback_url, "test_binding", "page-state")) == null);
    }
    var clean = httpz.testing.init(.{});
    defer clean.deinit();
    clean.req.address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 40000 } };
    clean.header("host", "127.0.0.1:8787");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    const id = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expect(try keys.revoke(uid, &id));
    try std.testing.expectEqual(Verdict.deny, try check(&binding, &ta.app, clean.req, clean.res, callback_url, "test_binding", "native-state", "code", "", ""));
}

test "browser alias callbacks can only return to the other canonical local name" {
    var app: http.App = undefined;
    app.serve_port = 8787;
    const t = target("http://127.0.0.1:8787/api/v1/oauth/garrett/callback").?;
    try std.testing.expectEqual(Alias.localhost, aliasFor(&app, t, "localhost:8787").?);
    try std.testing.expectEqual(Alias.configured, aliasFor(&app, t, "127.0.0.1:8787").?);
    for ([_][]const u8{ "attacker.test:8787", "localhost.attacker.test:8787", "127.0.0.1:8788", "127.0.0.1:8787@attacker.test", "localhost:8787/path" }) |host|
        try std.testing.expect(aliasFor(&app, t, host) == null);
}
