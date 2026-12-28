//! People see private mode as "local mode" (`garrett --local`, Settings > General); the code, the config and the wire keep
//! the name it was made with.
//!
//! Where this server's model requests go: the account's hosted models, or, in PRIVATE MODE, the endpoints its owner
//! chose (a runtime on this computer, a provider key, a Cloudflare login).
//!
//!   GET  /api/v1/garrett/mode       which mode it is in, and whether the caller may change it
//!   POST /api/v1/garrett/mode       {"private":true|false}, live, and remembered for the next start
//!   GET  /api/v1/garrett/inference  what could serve a model here: the endpoints found on this computer, in its
//!                                   settings and in its environment
//!
//! Private mode is about where model requests go. Signing in, and the account tools of a signed-in user, still reach
//! Agent Garrett when they are used: that is what lets someone in private mode sign in and switch back.
//!
//! Only the owner, at this computer, may switch it or look for endpoints. The mode decides who pays for every user's
//! turns and who reads their text, and the search dials ports on this machine.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const httpc = @import("../worker/httpc.zig");
const portprobe = @import("../worker/portprobe.zig");
const cf_oauth = @import("cf_oauth.zig");
const garrett_model = @import("garrett_model.zig");
const garrett_oauth = @import("garrett_oauth.zig");
const modelcfg = @import("modelcfg");
const App = http.App;

const Body = struct { private: ?bool = null };

/// GET and POST /api/v1/garrett/mode.
pub fn mode(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    const may = app.auth.isAdmin(u) and http.directLocal(req);
    var saved = true;
    if (req.method == .POST) {
        if (!may) return http.unauth(res);
        const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
        const on = b.private orelse return http.badReq(res, "private is true or false");
        if (on != app.cfg.private()) {
            app.cfg.setPrivate(on) catch {
                saved = false;
            };
            garrett_model.forgetModels(app.io, u.id);
            app.audit.record(u.email, "private_mode", if (on) "on" else "off");
        }
    }
    try res.json(.{
        .ok = true,
        .private = app.cfg.private(),
        .hosted = app.hosted(),
        .signed_in = garrett_oauth.signedIn(app, u.id),
        .can_change = may,
        // False: switched now, but the choice could not be written down, so the next start comes up in the old mode.
        .saved = saved,
    }, .{});
}

// ------------------------------------------------------------------------------ what could serve a model here

/// The ports the common local runtimes listen on out of the box. A port says where to look, never what answered: an
/// entry is listed only when a model list came back, and is named by its port unless it is Ollama, which says so.
const OLLAMA_PORT: u16 = 11434;
const LOCAL_PORTS = [_]u16{ 1234, 8080, 8000, 1337 };
const MODELS_SHOWN = 40;

const Source = struct {
    /// "local" answered on this computer; "env" is this server's environment; "default" is its own default model;
    /// "key" is a saved provider key; "cloudflare" is the caller's Cloudflare login.
    kind: []const u8,
    name: []const u8,
    base_url: []const u8,
    models: []const []const u8 = &.{},
    /// Whether a key or login for it is held here. Never the key.
    has_key: bool = false,
};

/// GET /api/v1/garrett/inference. Each port is dialed only when something holds it (portprobe), since a refused
/// loopback connection takes about two seconds on Windows.
pub fn inference(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireAdmin(app, req, res) orelse return;
    if (!http.directLocal(req)) return http.unauth(res);
    const a = res.arena;
    var out: std.ArrayListUnmanaged(Source) = .empty;
    if (try ollama(app, a, test_ollama_port)) |s| try out.append(a, s);
    for (test_ports orelse &LOCAL_PORTS) |port| {
        if (port == app.serve_port) continue;
        if (try compatible(app, a, port)) |s| try out.append(a, s);
    }
    if (app.sup.parent_env) |env| if (fromEnv(a, env)) |s| try out.append(a, s);
    const d = app.cfg.defaults(a);
    if (d.base_url.len > 0 and d.model.len > 0) {
        try out.append(a, .{ .kind = "default", .name = "This server's default model", .base_url = d.base_url, .models = try one(a, d.model) });
    }
    for (app.vault.list(u.id, a) catch &.{}) |k| {
        // Only a catalog provider: the vault also keeps sign-ins, which are not model endpoints.
        for (modelcfg.providers) |p| {
            if (p.local or !std.mem.eql(u8, p.key, k.provider)) continue;
            const base = if (k.base_url.len > 0) k.base_url else p.base_url;
            if (std.mem.indexOf(u8, base, "{account}") != null) continue; // needs the account's own address
            const ids = try a.alloc([]const u8, p.models.len);
            for (p.models, ids) |m, *id| id.* = m.id;
            try out.append(a, .{ .kind = "key", .name = p.label, .base_url = base, .models = ids, .has_key = true });
        }
    }
    if (app.vault.resolveOAuth(u.id, cf_oauth.CF_PROVIDER, a)) |cf| {
        if (cf.refresh_token.len > 0 and cf.account_id.len > 0) try out.append(a, .{
            .kind = "cloudflare",
            .name = "Cloudflare Workers AI",
            .base_url = try std.fmt.allocPrint(a, "https://api.cloudflare.com/client/v4/accounts/{s}/ai/v1", .{cf.account_id}),
            .has_key = true,
        });
    }
    res.header("Cache-Control", "no-store");
    try res.json(.{ .ok = true, .private = app.cfg.private(), .sources = out.items }, .{});
}

fn one(a: std.mem.Allocator, model: []const u8) ![]const []const u8 {
    const ids = try a.alloc([]const u8, 1);
    ids[0] = model;
    return ids;
}

fn get(app: *App, a: std.mem.Allocator, port: u16, path: []const u8) ?[]const u8 {
    if (port == 0 or !portprobe.held(app.io, port)) return null;
    return switch (httpc.request(app.io, a, .{ .method = "GET", .port = port, .path = path, .timeout_s = 2, .cap = 1 << 20 })) {
        .ok => |r| if (r.status == 200) r.body else null,
        else => null,
    };
}

fn ollama(app: *App, a: std.mem.Allocator, port: u16) !?Source {
    const raw = get(app, a, port, "/api/tags") orelse return null;
    const Tags = struct { models: []const struct { name: []const u8 = "" } };
    const tags = std.json.parseFromSliceLeaky(Tags, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    var ids: std.ArrayListUnmanaged([]const u8) = .empty;
    for (tags.models) |m| if (m.name.len > 0 and ids.items.len < MODELS_SHOWN) try ids.append(a, m.name);
    return .{ .kind = "local", .name = "Ollama", .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port}), .models = ids.items };
}

/// A server that answers the OpenAI-style model list. Anything else on the port is someone's own program.
fn compatible(app: *App, a: std.mem.Allocator, port: u16) !?Source {
    const raw = get(app, a, port, "/v1/models") orelse return null;
    const List = struct { data: []const struct { id: []const u8 } };
    const list = std.json.parseFromSliceLeaky(List, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    var ids: std.ArrayListUnmanaged([]const u8) = .empty;
    for (list.data) |m| if (m.id.len > 0 and ids.items.len < MODELS_SHOWN) try ids.append(a, m.id);
    if (ids.items.len == 0) return null;
    return .{
        .kind = "local",
        .name = try std.fmt.allocPrint(a, "Model server on port {d}", .{port}),
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port}),
        .models = ids.items,
    };
}

/// The provider this server's environment names (NL_LLM_*, the variables the command line reads).
fn fromEnv(a: std.mem.Allocator, env: *const std.process.Environ.Map) ?Source {
    const base = env.get("NL_LLM_BASE_URL") orelse return null;
    if (base.len == 0) return null;
    const model = env.get("NL_LLM_MODEL") orelse "";
    const key = env.get("NL_LLM_KEY") orelse "";
    const models: []const []const u8 = if (model.len > 0) (one(a, model) catch return null) else &.{};
    return .{
        .kind = "env",
        .name = "Environment (NL_LLM_BASE_URL)",
        .base_url = base,
        .models = models,
        .has_key = key.len > 0,
    };
}

// ------------------------------------------------------------------------------ tests

/// TEST ONLY where the search looks, so the suite never reads the developer's own runtimes.
var test_ollama_port: u16 = OLLAMA_PORT;
var test_ports: ?[]const u16 = null;

const tt = std.testing;
const fakehttp = @import("../worker/fakehttp.zig");

fn login(ta: *http.TestApp, gpa: std.mem.Allocator, email: []const u8) ![]u8 {
    try ta.auth.register(email, "synthetic test password");
    const token = try ta.auth.login(email, "synthetic test password");
    defer gpa.free(token);
    return std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
}

test "only the owner at this computer switches the mode, and the switch takes hold at once" {
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const ta = try http.testApp(gpa, threaded.io(), "zig-garrett-mode-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    ta.auth.setAdminEmail("owner@example.test");
    const owner = try login(ta, gpa, "owner@example.test");
    defer gpa.free(owner);
    const guest = try login(ta, gpa, "guest@example.test");
    defer gpa.free(guest);

    const Case = struct { cookie: []const u8 = "", proxied: bool = false, on: ?bool, status: u16, private: bool };
    for ([_]Case{
        .{ .on = true, .status = 401, .private = false },
        .{ .cookie = guest, .on = true, .status = 401, .private = false },
        .{ .cookie = owner, .proxied = true, .on = true, .status = 401, .private = false },
        .{ .cookie = owner, .on = true, .status = 200, .private = true },
        .{ .cookie = guest, .on = false, .status = 401, .private = true },
        .{ .cookie = owner, .on = false, .status = 200, .private = false },
    }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        if (c.cookie.len > 0) web.header("cookie", c.cookie);
        if (c.proxied) web.header("x-forwarded-for", "192.0.2.1");
        web.json(.{ .private = c.on });
        try mode(&ta.app, web.req, web.res);
        try web.expectStatus(c.status);
        try tt.expectEqual(c.private, ta.cfg.private());
        try tt.expectEqual(!c.private, ta.app.hosted());
    }
    // anyone signed in to this server may read it
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.header("cookie", guest);
    try mode(&ta.app, web.req, web.res);
    const got = (try web.getJson()).object;
    try tt.expect(!got.get("private").?.bool and !got.get("can_change").?.bool);
}

test "the search lists what answered with models, the owner's keys without their values, and nothing else" {
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(gpa, io, "zig-garrett-inference-tmp");
    defer ta.deinit();
    ta.auth.setAdminEmail("owner@example.test");
    const owner = try login(ta, gpa, "owner@example.test");
    defer gpa.free(owner);
    const guest = try login(ta, gpa, "guest@example.test");
    defer gpa.free(guest);

    var runtime: fakehttp.Server = undefined;
    try runtime.start(io, fakehttp.wire("{\"object\":\"list\",\"data\":[{\"id\":\"local-a\"},{\"id\":\"local-b\"}]}"));
    defer runtime.stop();
    var other: fakehttp.Server = undefined; // someone's own web server on a port a runtime often uses
    try other.start(io, fakehttp.wire("<html>hello</html>"));
    defer other.stop();
    const ports = [_]u16{ other.port, runtime.port };
    test_ports = &ports;
    test_ollama_port = 0;
    defer {
        test_ports = null;
        test_ollama_port = OLLAMA_PORT;
    }
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("NL_LLM_BASE_URL", "https://api.example.test/v1");
    try env.put("NL_LLM_MODEL", "example-model");
    try env.put("NL_LLM_KEY", "sk-synthetic-secret");
    const before = ta.sup.parent_env;
    ta.sup.parent_env = &env;
    defer ta.sup.parent_env = before;

    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", guest);
        try inference(&ta.app, web.req, web.res);
        try web.expectStatus(401);
    }
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.header("cookie", owner);
    try inference(&ta.app, web.req, web.res);
    try web.expectStatus(200);
    const body = try web.getBody();
    try tt.expect(std.mem.indexOf(u8, body, "sk-synthetic-secret") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const sources = parsed.value.object.get("sources").?.array.items;
    try tt.expectEqual(@as(usize, 2), sources.len);
    try tt.expectEqualStrings("local", sources[0].object.get("kind").?.string);
    try tt.expectEqualStrings("local-b", sources[0].object.get("models").?.array.items[1].string);
    try tt.expectEqualStrings("env", sources[1].object.get("kind").?.string);
    try tt.expect(sources[1].object.get("has_key").?.bool);
}
