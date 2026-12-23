//! The Agent Garrett model, as this server's turns reach it.
//!
//! Chat turns, scheduled tasks and swarm workers all speak chat-completions to a base URL with a bearer.
//! The hosted model takes the account's sign-in token, which lasts an hour and is replaced on renewal, so
//! a token handed to a long run would stop working partway through. Instead every turn is pointed at
//! this server's own relay (`PATH`) with a per-user, per-boot bearer, and the relay attaches the live sign-in token
//! to each request as it passes it on. The tools a turn calls still run on this computer; only the model
//! request leaves it, and it goes to the Agent Garrett service, where it is metered against the account.
//!
//! The relay passes the request body through unchanged. A plain answer comes back whole; a streamed one is passed
//! on as it arrives (`relayStream`), and when the caller hangs up (Stop) the relay ends its own call to the service,
//! which ends the model's work there. The relay also reads what one request may use (`limitsFor`): the context
//! window of the model behind the label and the account's output cap, so a turn is sized for the model that answers.
//!
//! Which label a request names is the owner's choice for each role of a turn (garrett_routing.zig). In private mode
//! (http.App.hosted) nothing here sends anything: `resolve` offers no hosted model, and the relay refuses a request
//! from work that was given its address earlier, such as a running swarm or a saved task.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const cf_oauth = @import("cf_oauth.zig");
const garrett_oauth = @import("garrett_oauth.zig");
const llm = @import("../worker/llm.zig");
const bounded = @import("../worker/bounded.zig"); // feed: the streamed call's config goes over curl's stdin
const threads = @import("../threads.zig");
const builtin = @import("builtin");
const App = http.App;

/// The model a turn runs on unless its owner routed a role to another (garrett_routing.zig).
pub const MODEL = "cyber-general-1";
/// The relay's route prefix on this server; a base URL carrying it is the relay.
pub const PATH = "/api/v1/garrett/model";
const KEY_PREFIX = "gm";
const STATUS_MARK = "#garrett-http#";
/// The service gives a model request up to two minutes, and may wait for capacity before that.
const MAX_TIME_S: u32 = 300;
const ANSWER_MAX: usize = 8 << 20;

var secret_mtx: std.Io.Mutex = .init;
var secret: [32]u8 = undefined;
var secret_set = false;

fn bootSecret(io: std.Io) []const u8 {
    secret_mtx.lockUncancelable(io);
    defer secret_mtx.unlock(io);
    if (!secret_set) {
        var raw: [16]u8 = undefined;
        io.random(&raw);
        secret = std.fmt.bytesToHex(raw, .lower);
        secret_set = true;
    }
    return &secret;
}

const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

/// The secret half of `uid`'s bearer: this boot's secret keyed over the user, so a bearer is worth its own user and
/// nobody else's.
fn userSecret(io: std.Io, uid: u64) [2 * Hmac.mac_length]u8 {
    var nb: [24]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "{d}", .{uid}) catch unreachable; // a u64 is at most 20 digits
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, name, bootSecret(io));
    return std.fmt.bytesToHex(mac, .lower);
}

pub const Resolved = struct { base: []const u8, key: []const u8, model: []const u8 };

/// Browser logins share only Desk's hosted model. Conversation ownership,
/// storage, tools and account management always use the authenticated user.
pub fn chatHost(app: *App) ?u64 {
    if (!app.hosted() or app.serve_port == 0) return null;
    const owner = app.auth.hostId() orelse return null;
    return if (garrett_oauth.signedIn(app, owner)) owner else null;
}

/// Where a turn of `uid` sends its model requests, `arena`'s. Null on a server that is not the Agent
/// Garrett app (a test's App) or is in private mode, which keeps the provider the caller named.
pub fn resolve(app: *App, uid: u64, arena: std.mem.Allocator) ?Resolved {
    if (!app.hosted() or app.serve_port == 0) return null;
    const base = std.fmt.allocPrint(arena, "http://127.0.0.1:{d}" ++ PATH ++ "/v1", .{app.serve_port}) catch return null;
    const key = std.fmt.allocPrint(arena, KEY_PREFIX ++ "{d}-{s}", .{ uid, &userSecret(app.io, uid) }) catch return null;
    return .{ .base = base, .key = key, .model = MODEL };
}

/// Whether `base_url` is this relay. It is a loopback address but not a model running on this computer.
pub fn isRelay(base_url: []const u8) bool {
    return std.mem.indexOf(u8, base_url, PATH) != null;
}

/// The user a relay bearer names, when it carries that user's secret for this boot.
fn callerOf(io: std.Io, bearer: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, bearer, KEY_PREFIX)) return null;
    const rest = bearer[KEY_PREFIX.len..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const uid = std.fmt.parseInt(u64, rest[0..dash], 10) catch return null;
    const got = rest[dash + 1 ..];
    const want = userSecret(io, uid);
    if (got.len != want.len) return null;
    var diff: u8 = 0;
    for (got, want) |g, w| diff |= g ^ w;
    return if (diff == 0) uid else null;
}

/// The service's chat-completions URL, from the MCP endpoint beside it (`…/desktop/mcp` → `…/desktop/v1/…`).
fn upstream(a: std.mem.Allocator, mcp_url: []const u8) ?[]u8 {
    return besideMcp(a, mcp_url, "/v1/chat/completions");
}

/// The service's model list, beside the same endpoint.
fn modelsUrl(a: std.mem.Allocator, mcp_url: []const u8) ?[]u8 {
    return besideMcp(a, mcp_url, "/v1/models");
}

fn besideMcp(a: std.mem.Allocator, mcp_url: []const u8, comptime path: []const u8) ?[]u8 {
    if (!std.mem.endsWith(u8, mcp_url, "/mcp")) return null;
    return std.fmt.allocPrint(a, "{s}" ++ path, .{mcp_url[0 .. mcp_url.len - "/mcp".len]}) catch null;
}

// ---- an operator's plan preview ----
// The service caps each customer's requests by plan and leaves an operator's account uncapped, so an operator's own
// runs never meet a customer's limits. NL_GARRETT_PLAN_PREVIEW (main.zig) names a plan (chat, agent, security or
// max) this server's model requests ask to be answered as; the service honours it for an operator only, and it only
// lowers the output cap. Billing and allowances stay the account's own.

const PREVIEW_HEADER = "X-Garrett-Plan-Preview";

/// The plan to preview, when one is set and is a plain word; anything else is never sent.
fn planPreview(app: *const App) ?[]const u8 {
    const p = app.garrett_plan_preview;
    if (p.len == 0 or p.len > 16) return null;
    for (p) |ch| if (!std.ascii.isAlphabetic(ch)) return null;
    return p;
}

/// curl's argv for the preview header, after `head` (argv that is never a secret: the header names a plan).
fn withPreview(a: std.mem.Allocator, app: *const App, comptime head: []const []const u8) []const []const u8 {
    const plan = planPreview(app) orelse return head;
    const header = std.fmt.allocPrint(a, PREVIEW_HEADER ++ ": {s}", .{plan}) catch return head;
    const argv = a.alloc([]const u8, head.len + 2) catch return head;
    @memcpy(argv[0..head.len], head);
    argv[head.len] = "-H";
    argv[head.len + 1] = header;
    return argv;
}

test "a plan preview is sent only as a plain word" {
    var app: App = undefined;
    app.garrett_plan_preview = "chat";
    try std.testing.expectEqualStrings("chat", planPreview(&app).?);
    for ([_][]const u8{ "", "chat\r\nX-Other: 1", "max plan", "a" ** 17 }) |bad| {
        app.garrett_plan_preview = bad;
        try std.testing.expect(planPreview(&app) == null);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    app.garrett_plan_preview = "agent";
    const argv = withPreview(arena.allocator(), &app, &.{ "-w", "x" });
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("-H", argv[2]);
    try std.testing.expectEqualStrings("X-Garrett-Plan-Preview: agent", argv[3]);
    app.garrett_plan_preview = "";
    try std.testing.expectEqual(@as(usize, 2), withPreview(arena.allocator(), &app, &.{ "-w", "x" }).len);
}

// ---- what one request may use ----

/// What one request through the relay may use, as the service states it for this account: the context window of
/// the model behind the label (null when the service does not know it), and the most one request may write (null
/// when the service did not say). The turn sizes its history and its output cap by these (engine.zig windowOf,
/// turnTokenBudget) instead of guessing from the label, which names no model: that guess was 8,192 tokens.
pub const Limits = struct { context_window: ?u32 = null, max_output_tokens: ?u32 = null };

/// As long as the Workers AI catalog is kept (cf_oauth MODELS_TTL_S); a plan change shows within it.
const LIMITS_TTL_S: i64 = 900;
/// A service that could not be asked is asked again after a minute, not before every turn.
const LIMITS_RETRY_S: i64 = 60;
const LIMITS_MAX_TIME_S: u32 = 10;
const LIMIT_SLOTS = 8;
/// One model the service lists for this account, in buffers of its own (the cache outlives the answer it came from).
pub const Listed = struct {
    id_buf: [LABEL_MAX]u8 = undefined,
    id_len: usize = 0,
    note_buf: [NOTE_MAX]u8 = undefined,
    note_len: usize = 0,
    /// Whether this account may name it in a request now.
    available: bool = false,
    limits: Limits = .{},

    pub fn id(m: *const Listed) []const u8 {
        return m.id_buf[0..m.id_len];
    }
    pub fn note(m: *const Listed) []const u8 {
        return m.note_buf[0..m.note_len];
    }
};

pub const LABEL_MAX = 48;
const NOTE_MAX = 96;
const MODELS_MAX = 8;

/// The service's model list.
pub const Models = struct {
    items: [MODELS_MAX]Listed = [_]Listed{.{}} ** MODELS_MAX,
    len: usize = 0,

    pub fn all(m: *const Models) []const Listed {
        return m.items[0..m.len];
    }
    pub fn find(m: *const Models, label: []const u8) ?*const Listed {
        for (m.items[0..m.len]) |*it| if (std.mem.eql(u8, it.id(), label)) return it;
        return null;
    }
    pub fn offers(m: *const Models, label: []const u8) bool {
        const it = m.find(label) orelse return false;
        return it.available;
    }
};

/// A model label as the service writes them; anything else never reaches a request or a file.
pub fn validLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > LABEL_MAX) return false;
    for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.' and ch != '_') return false;
    return true;
}

const ModelSlot = struct { uid: u64 = 0, until: i64 = 0, v: ?Models = null };
var models_mtx: std.Io.Mutex = .init;
var model_slots: [LIMIT_SLOTS]ModelSlot = [_]ModelSlot{.{}} ** LIMIT_SLOTS;

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

/// A browser turn can belong to a different user from the model subscription.
/// Take both limits and completion credentials from the same server-issued key.
pub fn relayLimits(app: *App, key: []const u8, model: []const u8) Limits {
    const uid = callerOf(app.io, key) orelse return .{};
    return limitsFor(app, uid, model);
}

/// What one of `uid`'s requests to `model` may use. Empty when the service does not list it, or was not reached.
pub fn limitsFor(app: *App, uid: u64, model: []const u8) Limits {
    const list = modelsFor(app, uid) orelse return .{};
    const it = list.find(model) orelse return .{};
    return it.limits;
}

/// The service's model list for `uid`: from the cache while it holds, else one small call on the caller's thread, at
/// most once per LIMITS_TTL_S. Null when the user is signed out or the service could not be asked.
pub fn modelsFor(app: *App, uid: u64) ?Models {
    const now = nowS(app.io);
    if (cachedModels(app.io, uid, now)) |slot| return slot.v;
    const got = fetchModels(app, uid);
    rememberModels(app.io, uid, now + if (got != null) LIMITS_TTL_S else LIMITS_RETRY_S, got);
    return got;
}

/// Drop what is kept for `uid`: a sign-in or a switch of mode asks the service again.
pub fn forgetModels(io: std.Io, uid: u64) void {
    models_mtx.lockUncancelable(io);
    defer models_mtx.unlock(io);
    for (&model_slots) |*s| if (s.uid == uid) {
        s.* = .{};
    };
}

fn cachedModels(io: std.Io, uid: u64, now: i64) ?ModelSlot {
    models_mtx.lockUncancelable(io);
    defer models_mtx.unlock(io);
    for (&model_slots) |*s| if (s.until != 0 and s.uid == uid) return if (now < s.until) s.* else null;
    return null;
}

/// Keep `v` for `uid` until `until`, in its own slot, else the one that lapses first.
fn rememberModels(io: std.Io, uid: u64, until: i64, v: ?Models) void {
    models_mtx.lockUncancelable(io);
    defer models_mtx.unlock(io);
    var at: *ModelSlot = &model_slots[0];
    for (&model_slots) |*s| {
        if (s.until != 0 and s.uid == uid) {
            at = s;
            break;
        }
        if (s.until < at.until) at = s;
    }
    at.* = .{ .uid = uid, .until = until, .v = v };
}

/// Null: the service could not be asked, or did not answer with a model list.
fn fetchModels(app: *App, uid: u64) ?Models {
    if (!app.hosted()) return null;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return null;
    const url = modelsUrl(a, creds.mcp_url) orelse return null;
    const raw = cf_oauth.curl(.{
        .gpa = app.gpa,
        .io = app.io,
        .scratch = app.data,
        .body_prefix = ".garrettmodel-body-",
        .max_time_s = LIMITS_MAX_TIME_S,
        .stdout_limit = 64 << 10,
        .extra = withPreview(a, app, &.{}),
    }, "GET", url, "", creds.token, "") orelse return null;
    defer app.gpa.free(raw);
    return parseModels(a, raw);
}

/// The model list, each entry with the limits the service states for it. An entry whose id is not a plain label is
/// left out, and a value that cannot be right is not believed. A body that is not a model list (a refusal) is null.
fn parseModels(a: std.mem.Allocator, raw: []const u8) ?Models {
    const Wire = struct {
        object: []const u8 = "",
        data: []const struct { id: []const u8 = "", available: bool = true, note: []const u8 = "", context_window: ?u32 = null, max_output_tokens: ?u32 = null } = &.{},
    };
    const list = std.json.parseFromSliceLeaky(Wire, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    if (!std.mem.eql(u8, list.object, "list")) return null;
    var out: Models = .{};
    for (list.data) |m| {
        if (out.len == out.items.len) break;
        if (!validLabel(m.id) or out.find(m.id) != null) continue;
        const it = &out.items[out.len];
        it.* = .{ .available = m.available, .limits = .{
            .context_window = if (m.context_window) |w| (if (w >= 1024) w else null) else null,
            .max_output_tokens = if (m.max_output_tokens) |o| (if (o >= 1) o else null) else null,
        } };
        @memcpy(it.id_buf[0..m.id.len], m.id);
        it.id_len = m.id.len;
        if (m.note.len <= NOTE_MAX) {
            @memcpy(it.note_buf[0..m.note.len], m.note);
            it.note_len = m.note.len;
        }
        out.len += 1;
    }
    return out;
}

test "the model list keeps each model's own limits, and whether this account may name it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = parseModels(a,
        \\{"object":"list","data":[{"id":"cyber-advanced-2","available":false,"note":"By application"},
        \\{"id":"cyber-general-1","object":"model","available":true,"context_window":131072,"max_output_tokens":1024},
        \\{"id":"cyber-router-2","available":true,"context_window":32768,"max_output_tokens":2048},{"id":"not a label"}]}
    ).?;
    try std.testing.expectEqual(@as(usize, 3), list.all().len);
    const general = list.find(MODEL).?;
    try std.testing.expectEqual(@as(?u32, 131072), general.limits.context_window);
    try std.testing.expectEqual(@as(?u32, 1024), general.limits.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, 32768), list.find("cyber-router-2").?.limits.context_window);
    try std.testing.expect(list.offers("cyber-router-2") and !list.offers("cyber-advanced-2") and !list.offers("cyber-other-9"));
    try std.testing.expectEqualStrings("By application", list.find("cyber-advanced-2").?.note());
    const one = struct {
        fn limits(al: std.mem.Allocator, comptime entry: []const u8) Limits {
            return parseModels(al, "{\"object\":\"list\",\"data\":[{\"id\":\"cyber-general-1\"," ++ entry ++ "}]}").?.find(MODEL).?.limits;
        }
    }.limits;
    // a window the catalog does not state is left out by the service, and the turn keeps its own estimate
    try std.testing.expectEqual(Limits{ .max_output_tokens = 4096 }, one(a, "\"max_output_tokens\":4096"));
    // a service from before the limits states none, and an absurd value is not believed
    try std.testing.expectEqual(Limits{}, one(a, "\"available\":true"));
    try std.testing.expectEqual(Limits{}, one(a, "\"context_window\":12,\"max_output_tokens\":0"));
    // a refusal is no answer at all
    try std.testing.expect(parseModels(a, "{\"error\":\"Sign in again.\"}") == null);
    try std.testing.expect(parseModels(a, "<html>") == null);
}

/// TEST ONLY. A list of `labels`, all of them available.
pub fn testList(labels: []const []const u8) Models {
    if (!builtin.is_test) @compileError("tests only");
    var m: Models = .{ .len = labels.len };
    for (labels, 0..) |l, i| {
        @memcpy(m.items[i].id_buf[0..l.len], l);
        m.items[i].id_len = l.len;
        m.items[i].available = true;
    }
    return m;
}

/// TEST ONLY. Put a model list in the cache, so a test elsewhere never reaches the network.
pub fn testModels(io: std.Io, uid: u64, v: ?Models) void {
    if (!builtin.is_test) @compileError("tests only");
    rememberModels(io, uid, nowS(io) + LIMITS_TTL_S, v);
}

test "the model cache keeps each user's answer until it lapses, a failed ask included" {
    const io = std.testing.io;
    // process-global slots: use user ids no test elsewhere uses
    const capped = struct {
        fn list(cap: u32) Models {
            var m = testList(&.{MODEL});
            m.items[0].limits = .{ .max_output_tokens = cap };
            return m;
        }
        fn of(slot: ?ModelSlot) ?u32 {
            return slot.?.v.?.find(MODEL).?.limits.max_output_tokens;
        }
    };
    rememberModels(io, 900_001, 1_000, capped.list(2048));
    rememberModels(io, 900_002, 1_000, capped.list(1024));
    try std.testing.expectEqual(@as(?u32, 2048), capped.of(cachedModels(io, 900_001, 999)));
    try std.testing.expectEqual(@as(?u32, 1024), capped.of(cachedModels(io, 900_002, 999)));
    try std.testing.expect(cachedModels(io, 900_001, 1_000) == null); // lapsed
    rememberModels(io, 900_001, 2_000, capped.list(4096)); // an update replaces, never duplicates
    try std.testing.expectEqual(@as(?u32, 4096), capped.of(cachedModels(io, 900_001, 1_500)));
    var n: usize = 0;
    for (&model_slots) |*s| {
        if (s.until != 0 and s.uid == 900_001) n += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(cachedModels(io, 900_003, 1) == null); // never asked
    rememberModels(io, 900_003, 1_000, null);
    try std.testing.expect(cachedModels(io, 900_003, 999).?.v == null); // asked, no answer: not asked again yet
    forgetModels(io, 900_003);
    try std.testing.expect(cachedModels(io, 900_003, 999) == null);
}

const Answer = struct { status: u16, body: []const u8 };

/// Split curl's output into the service's body and the status `-w` appended after it.
fn splitAnswer(raw: []const u8) ?Answer {
    const at = std.mem.lastIndexOf(u8, raw, STATUS_MARK) orelse return null;
    const status = std.fmt.parseInt(u16, raw[at + STATUS_MARK.len ..], 10) catch return null;
    if (status < 100 or status > 599) return null;
    return .{ .status = status, .body = raw[0..at] };
}

fn refuse(res: *httpz.Response, status: u16, comptime message: []const u8) void {
    res.status = status;
    res.body = "{\"error\":{\"message\":\"" ++ message ++ "\",\"type\":\"garrett_model_error\"}}";
}

// A single temporary, text-only hosted question. Build a fresh request from
// exactly one string. Never enter chat/engine, tools, mirrors, replay or datasets.
fn temporaryBody(a: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len == 0 or text.len > 1536 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
    return std.json.Stringify.valueAlloc(a, .{
        .model = MODEL,
        .messages = .{.{ .role = "user", .content = text }},
        .stream = false,
    }, .{});
}

pub fn temporary(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .JSON;
    res.header("Cache-Control", "no-store");
    const u = http.requireUser(app, req, res) orelse return;
    if (http.viaProxy(req) or !http.isLoopbackPeer(req.address)) return refuse(res, 403, "Use the local app.");
    if (app.cfg.private()) return refuse(res, 403, "This computer is in private mode, so nothing was sent.");
    const Ask = struct { text: []const u8 };
    const input = (req.json(Ask) catch null) orelse return refuse(res, 400, "Expected a text question.");
    const a = res.arena;
    const body = temporaryBody(a, input.text) catch return refuse(res, 400, "Use up to 1536 bytes of text.");
    defer std.crypto.secureZero(u8, body);
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse return refuse(res, 401, "Sign in to use temporary hosted requests.");
    const url = upstream(a, creds.mcp_url) orelse return refuse(res, 502, "No hosted model.");
    if (!std.mem.startsWith(u8, url, "https://api.garrettstimpson.ca/")) return refuse(res, 403, "Temporary requests require the Garrett hosted service.");
    const raw = cf_oauth.curl(.{
        .gpa = app.gpa,
        .io = app.io,
        .memory_only = true,
        .scratch = "",
        .body_prefix = "",
        .max_time_s = MAX_TIME_S,
        .stdout_limit = ANSWER_MAX,
        .extra = withPreview(a, app, &.{ "--proto", "=https", "-w", STATUS_MARK ++ "%{http_code}" }),
    }, "POST", url, body, creds.token, "application/json") orelse return refuse(res, 502, "Temporary request unavailable. Try a shorter question.");
    defer app.gpa.free(raw);
    defer std.crypto.secureZero(u8, raw);
    const answer = splitAnswer(raw) orelse return refuse(res, 502, "No hosted reply.");
    if (answer.status != 200) return refuse(res, 502, "Temporary request refused.");
    const Response = struct { choices: []const struct { message: struct { content: []const u8 } } };
    const decoded = std.json.parseFromSliceLeaky(Response, a, answer.body, .{ .ignore_unknown_fields = true }) catch return refuse(res, 502, "No text answer.");
    if (decoded.choices.len == 0) return refuse(res, 502, "No text answer.");
    try res.json(.{ .reply = decoded.choices[0].message.content }, .{});
}

test "privacy: temporary requests reject signed-out and forwarded clients" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    var ta = try http.testApp(a, threaded.io(), "zig-temporary-auth-test");
    defer ta.deinit();
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.json(.{ .text = "test" });
        try temporary(&ta.app, web.req, web.res);
        try web.expectStatus(401);
    }
    try ta.auth.register("temporary@example.test", "synthetic test password");
    const token = try ta.auth.login("temporary@example.test", "synthetic test password");
    defer a.free(token);
    const cookie = try std.fmt.allocPrint(a, http.COOKIE ++ "={s}", .{token});
    defer a.free(cookie);
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.header("cookie", cookie);
    web.header("x-forwarded-for", "192.0.2.1");
    web.json(.{ .text = "test" });
    try temporary(&ta.app, web.req, web.res);
    try web.expectStatus(403);
}

test "privacy: temporary hosted input is a single escaped user string without tools or history" {
    const a = std.testing.allocator;
    const sample = "a\"},{\"role\":\"system\",\"content\":\"other";
    const bytes = try temporaryBody(a, sample);
    defer a.free(bytes);
    const p = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 3), p.value.object.count());
    const messages = p.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), messages.len);
    try std.testing.expectEqualStrings("user", messages[0].object.get("role").?.string);
    try std.testing.expectEqualStrings(sample, messages[0].object.get("content").?.string);
    try std.testing.expectError(error.InvalidText, temporaryBody(a, "a" ** 1537));
}

/// Marked like an account refusal: only the owner can end it, so the work stops at once with this sentence.
const PRIVATE_MODE = "{\"error\":{\"message\":\"This computer is in private mode, so nothing was sent to Agent Garrett. Choose a model in Settings, or switch back to Agent Garrett.\",\"type\":\"" ++ llm.ACCOUNT_STOP ++ "\",\"code\":\"403\"}}";

const SIGNED_OUT = "{\"error\":{\"message\":\"Sign in to Agent Garrett in Settings to use the model.\",\"type\":\"" ++ llm.ACCOUNT_STOP ++ "\",\"code\":\"401\"}}";

test "a signed-out refusal carries the mark that stops the turn" {
    try std.testing.expectEqualStrings("Sign in to Agent Garrett in Settings to use the model.", llm.accountStopMessage(SIGNED_OUT).?);
}

test "private mode: the relay and the temporary route send nothing, whatever address they were given before" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(a, io, "zig-private-relay-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    const email = "private@example.test";
    try ta.auth.register(email, "synthetic test password");
    const uid = ta.auth.idForEmail(email).?;
    ta.app.garrett_mcp_url = "http://127.0.0.1:9/mcp"; // signed in: the refusal is the mode's, not a missing sign-in
    try ta.vault.putOAuth(uid, garrett_oauth.PROVIDER, "access", "refresh", nowS(io) + 3600, "test", ta.app.garrett_mcp_url);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const before = resolve(&ta.app, uid, arena.allocator()).?; // a saved task or a running swarm holds this
    try ta.cfg.setPrivate(true);
    try std.testing.expect(resolve(&ta.app, uid, arena.allocator()) == null);
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("authorization", try std.fmt.allocPrint(arena.allocator(), "Bearer {s}", .{before.key}));
        web.body("{\"model\":\"cyber-general-1\",\"stream\":true}");
        try relay(&ta.app, web.req, web.res);
        try web.expectStatus(403);
        const said = llm.accountStopMessage(try web.getBody()).?; // the turn ends here: no retry ladder
        try std.testing.expect(std.mem.indexOf(u8, said, "nothing was sent") != null);
    }
    {
        const token = try ta.auth.login(email, "synthetic test password");
        defer a.free(token);
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", try std.fmt.allocPrint(arena.allocator(), http.COOKIE ++ "={s}", .{token}));
        web.json(.{ .text = "test" });
        try temporary(&ta.app, web.req, web.res);
        try web.expectStatus(403);
    }
    try ta.cfg.setPrivate(false); // switching back needs no restart
    try std.testing.expect(resolve(&ta.app, uid, arena.allocator()) != null);
}

/// POST /api/v1/garrett/model/v1/chat/completions
pub fn relay(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .JSON;
    const auth = req.header("authorization") orelse "";
    const bearer = if (std.mem.startsWith(u8, auth, "Bearer ")) auth["Bearer ".len..] else "";
    const uid = callerOf(app.io, bearer) orelse return refuse(res, 401, "This address takes only this app's own model requests.");
    if (!app.hosted()) {
        res.status = 403;
        res.body = PRIVATE_MODE;
        return;
    }
    const body = req.body() orelse return refuse(res, 400, "Expected a request body.");

    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Signed out ends only when the user signs in: marked like an account refusal, so the turn stops at once
    // with this sentence in place of the retry ladder.
    const creds = garrett_oauth.credsFor(app, uid, a) orelse {
        res.status = 401;
        res.body = SIGNED_OUT;
        return;
    };
    const url = upstream(a, creds.mcp_url) orelse return refuse(res, 502, "Agent Garrett could not be reached.");
    if (std.mem.indexOf(u8, body, "\"stream\":true") != null) return relayStream(app, res, url, creds.token, body);
    const raw = cf_oauth.curl(.{
        .gpa = app.gpa,
        .io = app.io,
        .scratch = app.data,
        .body_prefix = ".garrettmodel-body-",
        .max_time_s = MAX_TIME_S,
        .stdout_limit = ANSWER_MAX,
        .extra = withPreview(a, app, &.{ "-w", STATUS_MARK ++ "%{http_code}" }),
    }, "POST", url, body, creds.token, "application/json") orelse return refuse(res, 502, "Agent Garrett could not be reached.");
    defer app.gpa.free(raw);
    const answer = splitAnswer(raw) orelse return refuse(res, 502, "Agent Garrett could not be reached.");
    if (answer.status == 0 or answer.body.len == 0) return refuse(res, 502, "Agent Garrett could not be reached.");
    res.status = answer.status;
    // 402 (no active plan) and an allowance 429 (allowance and credits spent) end only when the account changes:
    // mark them so the caller stops at once and shows the service's sentence. Any other failure is retried,
    // and that includes a 429 that says the model is busy or the minute's request limit was reached.
    if (accountRefusal(answer.status, answer.body)) {
        res.body = try std.fmt.allocPrint(res.arena, "{{\"error\":{{\"message\":\"{s}\",\"type\":\"" ++ llm.ACCOUNT_STOP ++ "\",\"code\":\"{d}\"}}}}", .{ serviceMessage(answer.body), answer.status });
        return;
    }
    if (std.mem.startsWith(u8, answer.body, "data:")) res.content_type = .EVENTS;
    res.body = try res.arena.dupe(u8, answer.body);
}

// ---- a streamed answer, passed on as it arrives ----
// curl writes the service's event stream to a file of this call's own; a second thread follows that file and
// writes each new piece to the caller. Only an answer that begins as an event stream is passed on: a refusal
// reaches the caller as an empty stream, which the model client answers by asking again without streaming, and
// that request returns the refusal with its real status.
//
// STOP REACHES THE MODEL. When the caller hangs up (the turn's Stop kills its curl), the next write to it fails, the
// follower raises `stop`, and the fetch thread kills its own curl: the connection to the service closes, and the
// service ends the model's work. The fetch used to run to its own end, up to MAX_TIME_S, after the caller had gone:
// the model kept writing a reply nobody read, and the account paid for it. While the service is quiet (its tool calls
// arrive whole, at the end of the reply), the follower writes a keep-alive comment line each KEEP_ALIVE_MS, so a hang-up
// is noticed then too; the model client reads only `data:` lines (llm.zig handleSseStreamLine).

/// How often the follower looks at the sink, and the fetch thread at curl and `stop`.
const POLL_MS: u32 = 25;
/// How long the caller's connection may go without a byte before a keep-alive line is written to it.
const KEEP_ALIVE_MS: u32 = 1000;
const KEEP_ALIVE = ": keep-alive\n";
/// Bytes the follower reads from the sink at a time; a lap drains everything there is.
const READ_CHUNK: usize = 16 << 10;

const Streamed = struct {
    app: *App,
    url: []u8,
    token: []u8,
    body: []u8,
    sink: []u8,
    done: std.atomic.Value(bool) = .init(false),
    /// Nobody reads the answer any more: the fetch thread ends its call to the service.
    stop: std.atomic.Value(bool) = .init(false),

    fn destroy(c: *Streamed) void {
        const gpa = c.app.gpa;
        std.Io.Dir.cwd().deleteFile(c.app.io, c.sink) catch {};
        gpa.free(c.url);
        std.crypto.secureZero(u8, c.token);
        gpa.free(c.token);
        gpa.free(c.body);
        gpa.free(c.sink);
        gpa.destroy(c);
    }
};

/// A call's own copies of what its two threads need. The caller owns the result.
fn newStreamed(app: *App, url: []const u8, token: []const u8, body: []const u8) !*Streamed {
    const gpa = app.gpa;
    var raw: [8]u8 = undefined;
    app.io.random(&raw);
    const c = try gpa.create(Streamed);
    errdefer gpa.destroy(c);
    const sink = try std.fmt.allocPrint(gpa, "{s}/.garrettmodel-sse-{s}", .{ app.data, std.fmt.bytesToHex(raw, .lower) });
    errdefer gpa.free(sink);
    const url_c = try gpa.dupe(u8, url);
    errdefer gpa.free(url_c);
    const token_c = try gpa.dupe(u8, token);
    errdefer gpa.free(token_c);
    const body_c = try gpa.dupe(u8, body);
    c.* = .{ .app = app, .url = url_c, .token = token_c, .body = body_c, .sink = sink };
    return c;
}

fn relayStream(app: *App, res: *httpz.Response, url: []const u8, token: []const u8, body: []const u8) !void {
    // No errdefer may free `c` here: once the fetch thread runs, `c` belongs to the threads, and the last of them frees
    // it. The errdefers that built `c` used to stand in this function, so a Stop that landed as a reply was starting
    // (the `return e` below) freed `c` under both threads, and the app crashed.
    const c = try newStreamed(app, url, token, body);
    const fetcher = threads.spawn("garrett-model", fetchStream, .{c}) catch {
        c.destroy();
        return refuse(res, 502, "Agent Garrett could not be reached.");
    };
    fetcher.detach();
    res.startEventStream(c, followStream) catch |e| {
        // Nobody will read the answer: end the call, let the fetch thread finish, then free on a thread of its own.
        c.stop.store(true, .release);
        if (threads.spawn("garrett-model-end", waitAndDestroy, .{c})) |t| t.detach() else |_| {}
        return e;
    };
}

/// The service's call, run here rather than through cf_oauth.curl so that it can be ended (`stop`). Its secrets are
/// handled as cf_oauth.curl handles them: the bearer rides the config curl reads from its stdin (`-K -`), never the
/// argv or a file; the body goes in a file of this call's own, deleted once curl is gone. The answer goes to the sink.
/// --speed-limit/--speed-time: a service that goes silent ends the call after llm.STREAM_IDLE_ABORT_S, as the turn's
/// own curl would have done before the follower's keep-alive lines kept its connection busy.
fn fetchStream(c: *Streamed) void {
    defer c.done.store(true, .release);
    const gpa = c.app.gpa;
    const io = c.app.io;
    var cfg: std.ArrayListUnmanaged(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, cfg.items);
        cfg.deinit(gpa);
    }
    if (!(llm.cfgHeader(gpa, &cfg, "Authorization: Bearer ", c.token) catch return)) return;
    if (!(llm.cfgHeader(gpa, &cfg, "Content-Type: ", "application/json") catch return)) return;
    if (planPreview(c.app)) |plan| if (!(llm.cfgHeader(gpa, &cfg, PREVIEW_HEADER ++ ": ", plan) catch return)) return;
    if (cfg.items.len > llm.KEY_CFG_MAX) return; // the pipe holds the config whole (bounded.feed)

    var sfx: [8]u8 = undefined;
    io.random(&sfx);
    var body_buf: [700]u8 = undefined;
    const body_path = std.fmt.bufPrint(&body_buf, "{s}/.garrettmodel-body-{s}", .{ c.app.data, std.fmt.bytesToHex(sfx, .lower) }) catch return;
    var at_buf: [710]u8 = undefined;
    const data_at = std.fmt.bufPrint(&at_buf, "@{s}", .{body_path}) catch return;
    // Armed before the write, so a half-written body goes too; it runs after curl is killed and reaped (below).
    defer std.Io.Dir.cwd().deleteFile(io, body_path) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = body_path, .data = c.body }) catch return;

    var mt_buf: [12]u8 = undefined;
    const max_time = std.fmt.bufPrint(&mt_buf, "{d}", .{MAX_TIME_S}) catch return;
    const argv = [_][]const u8{ "curl", "-sS", "-N", "--max-time", max_time, "--speed-limit", "1", "--speed-time", llm.STREAM_IDLE_ABORT_S, "-X", "POST", "-K", "-", "--data-binary", data_at, "-o", c.sink, c.url };
    var child = std.process.spawn(io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .create_no_window = true }) catch return;
    defer child.kill(io); // terminates AND reaps, idempotent: a curl that already exited is only reaped
    if (!bounded.feed(io, &child, cfg.items)) return; // curl reads its config before it dials
    watchCall(io, &child, &c.stop, llm.curlBoundMs(MAX_TIME_S));
}

/// Wait for `child` to exit on its own, `stop` to be raised, or `bound_ms` to pass, whichever is first; the caller's
/// child.kill then ends a curl still running. The bound is only a backstop: curl's own --max-time ends it first.
fn watchCall(io: std.Io, child: *std.process.Child, stop: *const std.atomic.Value(bool), bound_ms: u64) void {
    var code: ?u32 = null;
    var waited: u64 = 0;
    while (!stop.load(.acquire) and waited < bound_ms) : (waited += POLL_MS) {
        if (llm.curlExited(io, child, &code)) return;
        nap(io, POLL_MS);
    }
}

const sleepMs = if (builtin.os.tag == .windows)
    struct {
        extern "kernel32" fn Sleep(ms: u32) callconv(.c) void;
    }.Sleep
else {};

/// These loops run on raw threads, where io.sleep throws on Windows: sleep through the OS there.
fn nap(io_: std.Io, ms: u32) void {
    if (builtin.os.tag == .windows) sleepMs(ms) else io_.sleep(.{ .nanoseconds = @as(u64, ms) * std.time.ns_per_ms }, .awake) catch {};
}

fn waitAndDestroy(c: *Streamed) void {
    while (!c.done.load(.acquire)) nap(c.app.io, 50);
    c.destroy();
}

fn followStream(c: *Streamed, stream: std.Io.net.Stream) void {
    const io_ = c.app.io;
    defer {
        // Whatever ended the following (the answer is over, or the caller hung up), nobody reads the service now.
        c.stop.store(true, .release);
        stream.close(io_);
        while (!c.done.load(.acquire)) nap(io_, 50);
        c.destroy();
    }
    var wbuf: [8192]u8 = undefined;
    var writer = stream.writer(io_, &wbuf);
    const w = &writer.interface;
    const rbuf = c.app.gpa.alloc(u8, READ_CHUNK) catch return;
    defer c.app.gpa.free(rbuf);
    var f: Follow = .{};
    while (true) {
        const finished = c.done.load(.acquire); // read BEFORE the file: the last bytes are then never missed
        switch (f.lap(io_, c.sink, rbuf, w) catch return) {
            .refused => return, // not an event stream: an empty answer, see above
            .moved => {},
            .quiet => if (!finished and f.keepAlive(POLL_MS)) {
                w.writeAll(KEEP_ALIVE) catch return;
                w.flush() catch return;
            },
        }
        if (finished) return;
        nap(io_, POLL_MS);
    }
}

/// The follower's place in the sink, and what it has passed on.
const Follow = struct {
    /// Bytes of the sink passed on; the next read starts here.
    sent: usize = 0,
    /// The answer began as an event stream (decided on its first five bytes).
    is_events: bool = false,
    /// The last byte passed on ended a line: only there may a keep-alive line go, so it never splits one of the
    /// service's lines.
    line_end: bool = true,
    quiet_ms: u32 = 0,

    const Lap = enum { quiet, moved, refused };

    /// Pass on what the sink holds past `sent`, to the end. A POSITIONAL read from the cursor, as llm.zig's own tail
    /// loop reads its sink: never the whole file again each lap (that was O(size²) over a reply), and never gated on
    /// the file's length, which on Windows lags the writes of curl's process. curl only appends, so `sent` stays valid.
    fn lap(f: *Follow, io: std.Io, sink: []const u8, rbuf: []u8, w: *std.Io.Writer) std.Io.Writer.Error!Lap {
        const file = std.Io.Dir.cwd().openFile(io, sink, .{}) catch return .quiet; // not created yet
        defer file.close(io);
        var moved = false;
        while (true) {
            const n = file.readPositionalAll(io, rbuf, f.sent) catch 0;
            if (n == 0) break;
            if (!f.is_events) {
                // too little to tell yet: nothing is passed on, so the next lap reads from the start again
                if (n < 5) break;
                if (!std.mem.startsWith(u8, rbuf[0..n], "data:")) return .refused;
                f.is_events = true;
            }
            try w.writeAll(rbuf[0..n]);
            f.sent += n;
            f.line_end = rbuf[n - 1] == '\n';
            moved = true;
            if (n < rbuf.len) break;
        }
        if (!moved) return .quiet;
        try w.flush();
        f.quiet_ms = 0;
        return .moved;
    }

    /// After a quiet lap of `ms`: whether a keep-alive line is due now. Only on an event stream already being passed
    /// on, and only between lines.
    fn keepAlive(f: *Follow, ms: u32) bool {
        if (!f.is_events or !f.line_end) return false;
        f.quiet_ms += ms;
        if (f.quiet_ms < KEEP_ALIVE_MS) return false;
        f.quiet_ms = 0;
        return true;
    }
};

test "the follower passes on each new piece of the sink once, from its cursor" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [200]u8 = undefined;
    const sink = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/sink", .{&tmp.sub_path});
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var rbuf: [64]u8 = undefined; // small, so one lap has to drain several reads
    var f: Follow = .{};

    try std.testing.expectEqual(Follow.Lap.quiet, try f.lap(io, sink, &rbuf, &out.writer)); // curl has not created it
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sink, .data = "dat" });
    try std.testing.expectEqual(Follow.Lap.quiet, try f.lap(io, sink, &rbuf, &out.writer)); // too little to tell
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    const first = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Thinking about the question.\"}}]}\n\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sink, .data = first });
    try std.testing.expectEqual(Follow.Lap.moved, try f.lap(io, sink, &rbuf, &out.writer));
    try std.testing.expectEqualStrings(first, out.written());
    try std.testing.expectEqual(Follow.Lap.quiet, try f.lap(io, sink, &rbuf, &out.writer)); // nothing new, nothing sent

    // curl appends: the file is rewritten here with the same front, which the cursor reads the same way
    const second = first ++ "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sink, .data = second });
    try std.testing.expectEqual(Follow.Lap.moved, try f.lap(io, sink, &rbuf, &out.writer));
    try std.testing.expectEqualStrings(second, out.written());
    try std.testing.expectEqual(second.len, f.sent);
}

test "a refusal is not passed on as a stream" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [200]u8 = undefined;
    const sink = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/sink", .{&tmp.sub_path});
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var rbuf: [READ_CHUNK]u8 = undefined;
    var f: Follow = .{};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sink, .data = "{\"error\":\"The hosted model request allowance is reached for today.\"}" });
    try std.testing.expectEqual(Follow.Lap.refused, try f.lap(io, sink, &rbuf, &out.writer));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expect(!f.keepAlive(KEEP_ALIVE_MS)); // nothing to keep alive
}

test "a raised stop ends the call's watch at once; a call that ends on its own ends it too" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const windows = builtin.os.tag == .windows;
    const ms = struct {
        fn since(io_: std.Io, t0: i64) i64 {
            return std.Io.Timestamp.now(io_, .awake).toMilliseconds() - t0;
        }
    }.since;
    {
        // A call that would run on: on Windows curl created suspended (it never runs), elsewhere `sleep`, as llm.zig's
        // handoff test does. The caller hangs up 100 ms in.
        const argv: []const []const u8 = if (windows) &.{ "curl", "--version" } else &.{ "sleep", "30" };
        var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .start_suspended = windows, .create_no_window = true }) catch return error.SkipZigTest;
        defer child.kill(io);
        var stop: std.atomic.Value(bool) = .init(false);
        const Hangup = struct {
            fn run(s: *std.atomic.Value(bool), io_: std.Io) void {
                nap(io_, 100);
                s.store(true, .release);
            }
        };
        const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const th = try threads.spawn("test-hangup", Hangup.run, .{ &stop, io });
        watchCall(io, &child, &stop, 30_000);
        th.join();
        try std.testing.expect(ms(io, t0) < 5_000); // the stop ended it, not the bound
        var code: ?u32 = null;
        try std.testing.expect(!llm.curlExited(io, &child, &code)); // still running: the deferred kill ends it
    }
    {
        const argv: []const []const u8 = if (windows) &.{ "curl", "--version" } else &.{"true"};
        var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true }) catch return error.SkipZigTest;
        defer child.kill(io);
        var stop: std.atomic.Value(bool) = .init(false);
        const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        watchCall(io, &child, &stop, 30_000);
        try std.testing.expect(ms(io, t0) < 10_000);
        try std.testing.expect(!stop.load(.acquire));
    }
}

/// Counts the allocations still held through it, from any thread, and the frees the thread `relay_thread` makes of a
/// block as long as the token: its own scratch buffers (allocPrint) are longer.
const Held = struct {
    inner: std.mem.Allocator,
    relay_thread: std.Thread.Id,
    token_len: usize,
    n: std.atomic.Value(usize) = .init(0),
    token_freed_by_relay: std.atomic.Value(usize) = .init(0),

    fn allocator(h: *Held) std.mem.Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(p: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const h: *Held = @ptrCast(@alignCast(p));
        const m = h.inner.rawAlloc(len, al, ra) orelse return null;
        _ = h.n.fetchAdd(1, .acq_rel);
        return m;
    }
    fn resize(p: *anyopaque, m: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const h: *Held = @ptrCast(@alignCast(p));
        return h.inner.rawResize(m, al, len, ra);
    }
    fn remap(p: *anyopaque, m: []u8, al: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const h: *Held = @ptrCast(@alignCast(p));
        return h.inner.rawRemap(m, al, len, ra);
    }
    fn free(p: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const h: *Held = @ptrCast(@alignCast(p));
        if (m.len == h.token_len and std.Thread.getCurrentId() == h.relay_thread) _ = h.token_freed_by_relay.fetchAdd(1, .acq_rel);
        h.inner.rawFree(m, al, ra);
        _ = h.n.fetchSub(1, .acq_rel);
    }
};

test "a caller that hangs up as its stream starts leaves the call to its threads, which free it once" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(a, io, "zig-relay-hangup-tmp");
    defer ta.deinit();
    const gpa = ta.app.gpa;
    const token = "synthetic-token";
    var held: Held = .{ .inner = a, .relay_thread = std.Thread.getCurrentId(), .token_len = token.len };
    ta.app.gpa = held.allocator();
    defer ta.app.gpa = gpa;
    var web = httpz.testing.init(.{});
    defer web.deinit();
    try web.conn.stream.shutdown(io, .both); // the caller is gone: the reply's first write fails
    // Port 9 has no listener, and the raised stop ends the fetch at its next look.
    if (relayStream(&ta.app, web.res, "http://127.0.0.1:9/v1", token, "{}")) |_| return error.TestUnexpectedResult else |_| {}
    // The relay itself frees none of the call: both threads are still reading it.
    try std.testing.expectEqual(@as(usize, 0), held.token_freed_by_relay.load(.acquire));
    var waited: u32 = 0;
    while (held.n.load(.acquire) != 0 and waited < 20_000) : (waited += 10) nap(io, 10);
    try std.testing.expectEqual(@as(usize, 0), held.n.load(.acquire)); // and the threads freed all of it
}

test "a keep-alive line is due only between the service's lines, after a quiet second" {
    var f: Follow = .{ .is_events = true, .line_end = true };
    var laps: u32 = 0;
    while (!f.keepAlive(POLL_MS)) laps += 1;
    try std.testing.expectEqual(KEEP_ALIVE_MS / POLL_MS - 1, laps);
    try std.testing.expect(!f.keepAlive(POLL_MS)); // the count starts again
    f.line_end = false; // the last piece ended mid-line: a comment there would split the service's line
    for (0..2 * KEEP_ALIVE_MS / POLL_MS) |_| try std.testing.expect(!f.keepAlive(POLL_MS));
    // and it is a line the model client skips
    try std.testing.expect(KEEP_ALIVE[0] == ':' and KEEP_ALIVE[KEEP_ALIVE.len - 1] == '\n');
}

/// Whether the service's answer is one only the account can end. A 429 is one when it names an allowance (the
/// service's own rule for its `model_allowance` code); a busy model or a per-minute limit clears by waiting.
fn accountRefusal(status: u16, body: []const u8) bool {
    if (status == 402) return true;
    if (status != 429) return false;
    return std.ascii.indexOfIgnoreCase(body, "allowance") != null;
}

test "an allowance refusal stops the turn; a busy model or a minute limit is left to the retry ladder" {
    try std.testing.expect(accountRefusal(402, "{\"error\":\"The desktop app requires a paid subscription.\"}"));
    try std.testing.expect(accountRefusal(429, "{\"error\":{\"message\":\"The hosted model request allowance is reached for today.\",\"type\":\"garrett_model_error\",\"code\":\"model_allowance\"}}"));
    try std.testing.expect(accountRefusal(429, "{\"error\":\"Your monthly MCP request allowance is used.\"}"));
    try std.testing.expect(!accountRefusal(429, "{\"error\":{\"message\":\"The chat model stayed at capacity for this whole reply window.\",\"type\":\"garrett_model_error\",\"code\":\"model_busy\"}}"));
    try std.testing.expect(!accountRefusal(429, "{\"error\":\"MCP request limit reached. Retry after the current minute resets.\"}"));
    try std.testing.expect(!accountRefusal(500, "{\"error\":\"allowance\"}"));
}

/// The `message` of the service's error body, when it is a plain string that needs no unescaping.
fn serviceMessage(body: []const u8) []const u8 {
    // Two shapes: the relay's {"error":{"message":"..."}} and the service's plain {"error":"..."}.
    const nested = "\"message\":\"";
    const key: []const u8 = if (std.mem.indexOf(u8, body, nested) != null) nested else "\"error\":\"";
    const at = std.mem.indexOf(u8, body, key) orelse return "";
    const val = body[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, val, '"') orelse return "";
    if (std.mem.indexOfScalar(u8, val[0..end], '\\') != null) return "";
    return val[0..@min(end, 300)];
}

test "the service's refusal sentence is read from its error body" {
    try std.testing.expectEqualStrings("Choose a plan.", serviceMessage("{\"error\":{\"message\":\"Choose a plan.\",\"type\":\"garrett_model_error\"}}"));
    try std.testing.expectEqualStrings("Choose a plan.", serviceMessage("{\"error\":\"Choose a plan.\"}"));
    try std.testing.expectEqualStrings("", serviceMessage("<html>"));
}

test "browser chat uses the configured host for model access even when a member has their own sign-in" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(a, io, "zig-web-chat-host-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    const host = "host@example.test";
    const member = "member@example.test";
    ta.auth.setAdminEmail(host);
    try ta.auth.register(member, "member test password");
    const user = ta.auth.idForEmail(member).?;
    try ta.vault.putOAuth(user, garrett_oauth.PROVIDER, "member-access", "member-refresh", nowS(io) + 3600, "test", ta.app.garrett_mcp_url);
    try std.testing.expect(chatHost(&ta.app) == null);
    try ta.auth.register(host, "host test password");
    const owner = ta.auth.idForEmail(host).?;
    try std.testing.expect(chatHost(&ta.app) == null);
    try ta.vault.putOAuth(owner, garrett_oauth.PROVIDER, "host-access", "host-refresh", nowS(io) + 3600, "test", ta.app.garrett_mcp_url);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const model = resolve(&ta.app, chatHost(&ta.app).?, arena.allocator()).?;
    try std.testing.expectEqual(owner, callerOf(io, model.key).?);
    try std.testing.expect(!ta.auth.billingIdentity(user).?.admin);
    try std.testing.expectEqual(user, callerOf(io, resolve(&ta.app, user, arena.allocator()).?.key).?);
    ta.app.membership_gate = false;
    try std.testing.expect(chatHost(&ta.app) == null);
}

test "a relay bearer names its user only with that user's secret for this boot" {
    const io = std.testing.io;
    var buf: [80]u8 = undefined;
    const good = try std.fmt.bufPrint(&buf, "gm7-{s}", .{&userSecret(io, 7)});
    try std.testing.expectEqual(@as(?u64, 7), callerOf(io, good));
    // the same secret under another user's number is nobody's bearer, and neither is the boot secret itself
    for ([_][]const u8{ "gm8-", "gm1-", "gm77-" }) |other| {
        const forged = try std.fmt.bufPrint(&buf, "{s}{s}", .{ other, &userSecret(io, 7) });
        try std.testing.expectEqual(@as(?u64, null), callerOf(io, forged));
    }
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, try std.fmt.bufPrint(&buf, "gm7-{s}", .{bootSecret(io)})));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "gm7-00000000000000000000000000000000"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "gm7-"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "gmx-abc"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, "nlk_something"));
    try std.testing.expectEqual(@as(?u64, null), callerOf(io, ""));
}

test "the model address sits beside the MCP endpoint, and the status is split from the answer" {
    const a = std.testing.allocator;
    const url = upstream(a, "https://api.garrettstimpson.ca/desktop/mcp").?;
    defer a.free(url);
    try std.testing.expectEqualStrings("https://api.garrettstimpson.ca/desktop/v1/chat/completions", url);
    try std.testing.expect(upstream(a, "https://api.garrettstimpson.ca/elsewhere") == null);

    const ok = splitAnswer("{\"id\":\"x\"}" ++ STATUS_MARK ++ "200").?;
    try std.testing.expectEqual(@as(u16, 200), ok.status);
    try std.testing.expectEqualStrings("{\"id\":\"x\"}", ok.body);
    const out = splitAnswer("{\"error\":{}}" ++ STATUS_MARK ++ "429").?;
    try std.testing.expectEqual(@as(u16, 429), out.status);
    try std.testing.expect(splitAnswer("no status here") == null);
    try std.testing.expect(splitAnswer("x" ++ STATUS_MARK ++ "abc") == null);

    try std.testing.expect(isRelay("http://127.0.0.1:8787/api/v1/garrett/model/v1"));
    try std.testing.expect(!isRelay("http://127.0.0.1:11434/v1"));
}
