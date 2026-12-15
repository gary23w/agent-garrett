//! One-way dashboard imports for the current sign-in. Only list and history
//! reads run here. A web-{uuid} folder is a local, read-only transcript.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const vthread = @import("../threads.zig"); // every thread: small Windows stack commit + a name
const garrett = @import("../worker/garrett.zig"); // rpc: the one MCP call
const garrett_oauth = @import("garrett_oauth.zig");
const dashboard = @import("dashboard_chat");
const App = http.App;
const seal = @import("garrett_seal.zig");

const EVERY_S: i64 = 300;
/// The newest chats one pass reads (the service lists newest first).
const MAX_CHATS = 25;
const SEEN_FILE = ".web_sync";

var running: std.atomic.Value(bool) = .init(false);
var last_s: std.atomic.Value(i64) = .init(0);

// Desktop owner only. The session number invalidates a grant across logout,
// even when the next Garrett account uses the same local user id.
const Consent = struct { uid: u64, gen: u64, serial: u64, offset: usize = 0 };
var consent: ?Consent = null;
var serial: u64 = 0;
const Job = struct { app: *App, uid: u64, ticket: Consent };

fn current(io: std.Io, uid: u64) ?Consent {
    mirror_mtx.lockUncancelable(io);
    defer mirror_mtx.unlock(io);
    const c = consent orelse return null;
    return if (c.uid == uid and c.gen == seal.generation()) c else null;
}

pub fn enabled(io: std.Io, uid: u64) bool {
    return current(io, uid) != null;
}

fn choose(io: std.Io, uid: u64, gen: u64, on: bool) bool {
    mirror_mtx.lockUncancelable(io);
    defer mirror_mtx.unlock(io);
    if (gen != seal.generation()) return false;
    serial +%= 1;
    consent = if (on) .{ .uid = uid, .gen = gen, .serial = serial } else null;
    last_s.store(0, .monotonic);
    return true;
}

pub fn setSync(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireAdmin(app, req, res) orelse return;
    if (http.viaProxy(req) or !http.isLoopbackPeer(req.address)) {
        res.status = 403;
        return res.json(.{ .ok = false }, .{});
    }
    const gen = seal.generation();
    const Choice = struct { enabled: bool };
    const b = (req.json(Choice) catch null) orelse return http.badReq(res, "Choose whether to import web chats.");
    if (b.enabled and !garrett_oauth.signedIn(app, u.id)) return http.badReq(res, "Sign in with your browser to import web chats.");
    if (!choose(app.io, u.id, gen, b.enabled)) return http.badReq(res, "Sign-in changed. Try again.");
    if (b.enabled) kick(app, u.id, true);
    try res.json(.{ .ok = true, .enabled = b.enabled }, .{});
}

test "privacy: web chat imports require a fresh choice for each sign-in" {
    const io = std.testing.io;
    const gen = seal.generation();
    try std.testing.expect(!enabled(io, 1));
    try std.testing.expect(choose(io, 1, gen, true));
    try std.testing.expect(enabled(io, 1) and !enabled(io, 2));
    const first = current(io, 1).?;
    try std.testing.expect(choose(io, 1, gen, false));
    try std.testing.expect(!enabled(io, 1));
    try std.testing.expect(choose(io, 1, gen, true));
    try std.testing.expect(first.serial != current(io, 1).?.serial);
    seal.forget(io);
    try std.testing.expect(!enabled(io, 1));
    try std.testing.expect(!choose(io, 1, gen, true));
}

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

/// Start a pass in the background unless one is running or (without `now`) one ran inside EVERY_S.
pub fn kick(app: *App, uid: u64, now: bool) void {
    const ticket = current(app.io, uid) orelse return;
    const t = nowS(app.io);
    if (!now and t - last_s.load(.monotonic) < EVERY_S) return;
    if (running.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
    last_s.store(t, .monotonic);
    const job = app.gpa.create(Job) catch {
        running.store(false, .release);
        return;
    };
    job.* = .{ .app = app, .uid = uid, .ticket = ticket };
    if (vthread.spawn("garrett-chats", thread, .{job})) |th| th.detach() else |_| {
        app.gpa.destroy(job);
        running.store(false, .release);
    }
}

fn thread(job: *Job) void {
    defer running.store(false, .release);
    const app = job.app;
    const uid = job.uid;
    const ticket = job.ticket;
    app.gpa.destroy(job);
    pass(app, uid, ticket);
}

fn pass(app: *App, uid: u64, ticket: Consent) void {
    if ((current(app.io, uid) orelse return).serial != ticket.serial) return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return;
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    if ((current(app.io, uid) orelse return).serial != ticket.serial) return;
    const listed = toolCall(c, a, "garrett_chat_list", "{}") orelse return;
    const chats = arrayOf(listed, "chats") orelse return;
    const recent = chats[0..@min(chats.len, MAX_CHATS)];
    const count = batchSize(listed, recent.len);
    if (count == 0) return;
    // The list has no last-message revision. A stable title or "ready"
    // state cannot tell us whether a reply finished since the last pass.
    for (0..count) |i| {
        if ((current(app.io, uid) orelse return).serial != ticket.serial) return;
        const id = strOf(recent[(ticket.offset + i) % recent.len], "id");
        if (!validChatId(id) or removed(app, uid, id)) continue;
        // Release each history before requesting the next one.
        var page = std.heap.ArenaAllocator.init(app.gpa);
        defer page.deinit();
        const args = std.fmt.allocPrint(page.allocator(), "{{\"chat_id\":\"{s}\"}}", .{id}) catch return;
        const history = toolCall(c, page.allocator(), "garrett_chat_get", args) orelse continue;
        const messages = arrayOf(history, "messages") orelse continue;
        mirror(app, ticket, page.allocator(), id, messages);
    }
    mirror_mtx.lockUncancelable(app.io);
    defer mirror_mtx.unlock(app.io);
    if (consent) |*grant| {
        if (grant.serial == ticket.serial) grant.offset = (ticket.offset + count) % recent.len;
    }
}

// Use the service's saved-chat allowance as a read budget. It can be
// smaller than the existing list (extra slots or a plan change), so rotate
// through the recent window. No local history is pruned on a downgrade.
fn batchSize(listed: std.json.Value, available: usize) usize {
    const limit = listed.object.get("chat_limit") orelse return available;
    if (limit != .integer) return available; // null means uncapped
    return @intCast(std.math.clamp(limit.integer, 0, @as(i64, @intCast(available))));
}

/// One of the service's tools, answered: its structured result, or null (unreachable, refused, an error).
fn toolCall(c: garrett.Ctx, a: std.mem.Allocator, tool: []const u8, args_json: []const u8) ?std.json.Value {
    const params = std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ tool, args_json }) catch return null;
    const raw = garrett.rpc(c, "tools/call", params) orelse return null;
    defer c.gpa.free(raw);
    return structured(a, raw);
}

/// The `structuredContent` of an MCP tools/call answer, copied into `a`; null for an error answer.
fn structured(a: std.mem.Allocator, raw: []const u8) ?std.json.Value {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return null;
    if (root != .object) return null;
    const result = root.object.get("result") orelse return null;
    if (result != .object) return null;
    if (result.object.get("isError")) |e| if (e == .bool and e.bool) return null;
    const value = result.object.get("structuredContent") orelse return null;
    return if (value == .object) value else null;
}

fn arrayOf(v: std.json.Value, key: []const u8) ?[]const std.json.Value {
    if (v != .object) return null;
    const got = v.object.get(key) orelse return null;
    return if (got == .array) got.array.items else null;
}

fn strOf(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const got = v.object.get(key) orelse return "";
    return if (got == .string) got.string else "";
}

fn intOf(v: std.json.Value, key: []const u8) i64 {
    if (v != .object) return 0;
    const got = v.object.get(key) orelse return 0;
    return switch (got) {
        .integer => |n| n,
        .float => |f| if (f > 0 and f < 9.0e15) @intFromFloat(f) else 0,
        else => 0,
    };
}

const validChatId = dashboard.validId;

/// A message's key in SEEN_FILE: the turn id and the role (a turn's prompt and its reply share the id).
/// Only a key made of plain id characters is kept, since the file is one key per line.
fn keyOf(buf: *[96]u8, m: std.json.Value) ?[]const u8 {
    const id = strOf(m, "id");
    const role = strOf(m, "role");
    if (id.len == 0 or id.len > 80) return null;
    for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return null;
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ id, if (std.mem.eql(u8, role, "user")) "u" else "a" }) catch null;
}

/// The conversation lines and SEEN_FILE keys for the messages of `messages` not yet in `seen`. A reply that
/// is still being written (no text, or a state that is not final) is left for a later pass.
fn render(gpa: std.mem.Allocator, messages: []const std.json.Value, seen: []const u8, lines: *std.ArrayListUnmanaged(u8), keys: *std.ArrayListUnmanaged(u8), now: i64) !void {
    // Index once per page instead of rescanning the entire ledger per message.
    var known: std.StringHashMapUnmanaged(void) = .empty;
    defer known.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, seen, '\n');
    while (it.next()) |key| try known.put(gpa, key, {});
    for (messages) |m| {
        const role = strOf(m, "role");
        const is_user = std.mem.eql(u8, role, "user");
        if (!is_user and !std.mem.eql(u8, role, "assistant")) continue;
        const text = std.mem.trim(u8, strOf(m, "text"), " \r\n\t");
        if (text.len == 0) continue;
        if (!is_user) {
            const state = strOf(m, "state");
            const final = std.mem.eql(u8, state, "complete") or std.mem.eql(u8, state, "error") or std.mem.eql(u8, state, "cancelled");
            if (!final) continue;
        }
        var kb: [96]u8 = undefined;
        const key = keyOf(&kb, m) orelse continue;
        if (known.contains(key)) continue;
        try known.put(gpa, try gpa.dupe(u8, key), {}); // page arena, independent of the growing keys buffer
        var at = intOf(m, "at");
        if (at > 100_000_000_000) at = @divTrunc(at, 1000); // milliseconds
        if (at <= 0) at = now;
        try lines.appendSlice(gpa, if (is_user) "{\"role\":\"user\",\"content\":" else "{\"role\":\"assistant\",\"content\":");
        try http.jstr(gpa, lines, text);
        try lines.print(gpa, ",\"kind\":\"{s}\",\"ts\":{d}}}\n", .{ if (is_user) "user" else "veil", at });
        try keys.appendSlice(gpa, key);
        try keys.append(gpa, '\n');
    }
}

// Persist just a digest of a removed remote ID outside its conversation.
// A later sync must not re-download a removed chat or append an in-flight page.
fn marker(app: *App, uid: u64, id: []const u8, buf: []u8) ?[]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &digest, .{});
    return std.fmt.bufPrint(buf, "{s}/u{d}/_chat/.removed/{s}", .{ app.data, uid, std.fmt.bytesToHex(digest, .lower) }) catch null;
}

pub fn removed(app: *App, uid: u64, id: []const u8) bool {
    var pb: [1024]u8 = undefined;
    const path = marker(app, uid, id, &pb) orelse return true;
    std.Io.Dir.cwd().access(app.io, path, .{}) catch |err| return err != error.FileNotFound;
    return true;
}

pub fn suppressMirror(app: *App, uid: u64, id: []const u8) !void {
    if (!validChatId(id)) return error.InvalidId;
    mirror_mtx.lockUncancelable(app.io);
    defer mirror_mtx.unlock(app.io);
    var pb: [1024]u8 = undefined;
    const path = marker(app, uid, id, &pb) orelse return error.PathTooLong;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(app.io, std.fs.path.dirname(path).?);
    try cwd.writeFile(app.io, .{ .sub_path = path, .data = "" });
}

test "privacy: deleting a mirrored chat prevents late responses and new polls from restoring it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = "zig-private-mirror";
    const ta = try http.testApp(gpa, io, root);
    defer ta.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "01234567-89ab-cdef-0123-456789abcdef";
    const messages = try std.json.parseFromSliceLeaky([]const std.json.Value, a, "[{\"id\":\"t1\",\"role\":\"user\",\"text\":\"synthetic\",\"state\":\"accepted\"}]", .{});
    const dir = root ++ "/u1/_chat/convs/web-" ++ id;
    try std.testing.expect(choose(io, 1, seal.generation(), true));
    const old = current(io, 1).?;
    try std.testing.expect(choose(io, 1, seal.generation(), false));
    mirror(&ta.app, old, a, id, messages);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dir, .{}));
    try std.testing.expect(choose(io, 1, seal.generation(), true));
    defer _ = choose(io, 1, seal.generation(), false);
    const ticket = current(io, 1).?;
    mirror(&ta.app, ticket, a, id, messages);
    try std.Io.Dir.cwd().access(io, dir ++ "/messages.jsonl", .{});
    try suppressMirror(&ta.app, 1, id);
    try std.Io.Dir.cwd().deleteTree(io, dir);
    try std.testing.expect(removed(&ta.app, 1, id));
    try std.testing.expect(!removed(&ta.app, 2, id));
    mirror(&ta.app, ticket, a, id, messages);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dir, .{}));
}

var mirror_mtx: std.Io.Mutex = .init;

fn mirror(app: *App, ticket: Consent, a: std.mem.Allocator, id: []const u8, messages: []const std.json.Value) void {
    const uid = ticket.uid;
    if (!validChatId(id) or (current(app.io, uid) orelse return).serial != ticket.serial) return;
    const dir = std.fmt.allocPrint(a, "{s}/u{d}/_chat/convs/web-{s}", .{ app.data, uid, id }) catch return;
    const seen_path = std.fmt.allocPrint(a, "{s}/" ++ SEEN_FILE, .{dir}) catch return;
    const log_path = std.fmt.allocPrint(a, "{s}/messages.jsonl", .{dir}) catch return;
    const seen = std.Io.Dir.cwd().readFileAlloc(app.io, seen_path, a, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return,
    };
    var lines: std.ArrayListUnmanaged(u8) = .empty;
    var keys: std.ArrayListUnmanaged(u8) = .empty;
    render(a, messages, seen, &lines, &keys, nowS(app.io)) catch return;
    if (lines.items.len == 0) return;
    // Only one pass runs. Hold the consent/deletion lock just for the commit.
    mirror_mtx.lockUncancelable(app.io);
    defer mirror_mtx.unlock(app.io);
    const c = consent orelse return;
    if (c.uid != uid or c.gen != seal.generation() or c.serial != ticket.serial or removed(app, uid, id)) return;
    _ = std.Io.Dir.cwd().createDirPathStatus(app.io, dir, .default_dir) catch return;
    // The log first: a pass cut between the two writes repeats these messages next time, and never loses them.
    http.appendFile(app.io, app.gpa, log_path, lines.items) catch return;
    http.appendFile(app.io, app.gpa, seen_path, keys.items) catch {};
}

/// Old clients may still offer the former web-chat creation command.
pub fn create(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = http.requireUser(app, req, res) orelse return;
    return readOnly(res);
}

pub fn readOnly(res: *httpz.Response) !void {
    res.status = 403;
    return res.json(.{ .ok = false, .err = "Dashboard chats are read-only here. Open the dashboard to start or continue a chat." }, .{});
}

const tt = std.testing;

test "history batches follow the reported allowance including zero and unlimited" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{}", "{\"chat_limit\":null}", "{\"chat_limit\":2}", "{\"chat_limit\":0}", "{\"chat_limit\":100}" }, [_]usize{ 8, 8, 2, 0, 8 }) |json, expected| {
        try tt.expectEqual(expected, batchSize(try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}), 8));
    }
}

test "a tools/call answer yields its structured result, and an error answer yields nothing" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"structuredContent\":{\"chats\":[{\"id\":\"01234567-89ab-cdef-0123-456789abcdef\",\"label\":\"Notes\"}]},\"isError\":false}}").?;
    const chats = arrayOf(ok, "chats").?;
    try tt.expectEqual(@as(usize, 1), chats.len);
    try tt.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", strOf(chats[0], "id"));
    try tt.expect(structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"error\":\"Chat not found\",\"status\":404},\"isError\":true}}") == null);
    try tt.expect(structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad\"}}") == null);
    try tt.expect(structured(a, "<html>gateway error</html>") == null);
}

test "only a chat id shaped like the service's becomes a folder name" {
    try tt.expect(validChatId("01234567-89ab-cdef-0123-456789abcdef"));
    for ([_][]const u8{ "", "../../../../etc/passwd-0123456789012345", "01234567-89AB-cdef-0123-456789abcdef", "01234567-89ab-cdef-0123-456789abcde", "01234567/89ab-cdef-0123-456789abcdef" }) |bad| try tt.expect(!validChatId(bad));
}

test "messages come down once, in order, and an unfinished reply waits" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history =
        \\{"messages":[
        \\ {"id":"t1","role":"user","text":"What changed in the \"release\"?","state":"accepted","at":1700000000},
        \\ {"id":"t1","role":"assistant","text":"Two things.\nBoth small.","state":"complete","at":1700000005000},
        \\ {"id":"t2","role":"user","text":"And the second?","state":"accepted","at":1700000100},
        \\ {"id":"t2","role":"assistant","text":"Still wri","state":"running","at":1700000101},
        \\ {"id":"t3","role":"tool","text":"ignored","at":1},
        \\ {"id":"bad id","role":"user","text":"no key, no line","at":2}
        \\]}
    ;
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, history, .{});
    const messages = arrayOf(v, "messages").?;
    var lines: std.ArrayListUnmanaged(u8) = .empty;
    var keys: std.ArrayListUnmanaged(u8) = .empty;
    try render(a, messages, "", &lines, &keys, 42);
    try tt.expectEqualStrings(
        "{\"role\":\"user\",\"content\":\"What changed in the \\\"release\\\"?\",\"kind\":\"user\",\"ts\":1700000000}\n" ++
            "{\"role\":\"assistant\",\"content\":\"Two things.\\nBoth small.\",\"kind\":\"veil\",\"ts\":1700000005}\n" ++
            "{\"role\":\"user\",\"content\":\"And the second?\",\"kind\":\"user\",\"ts\":1700000100}\n",
        lines.items,
    );
    try tt.expectEqualStrings("t1:u\nt1:a\nt2:u\n", keys.items);

    // The next pass: the reply has finished. Only it comes down.
    const later = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"messages\":[{\"id\":\"t1\",\"role\":\"user\",\"text\":\"x\",\"at\":1},{\"id\":\"t2\",\"role\":\"assistant\",\"text\":\"Still writing, done.\",\"state\":\"complete\"}]}", .{});
    var lines2: std.ArrayListUnmanaged(u8) = .empty;
    var keys2: std.ArrayListUnmanaged(u8) = .empty;
    try render(a, arrayOf(later, "messages").?, keys.items, &lines2, &keys2, 42);
    try tt.expectEqualStrings("{\"role\":\"assistant\",\"content\":\"Still writing, done.\",\"kind\":\"veil\",\"ts\":42}\n", lines2.items);
    try tt.expectEqualStrings("t2:a\n", keys2.items);
}

test "only dashboard UUIDs and their branches are read-only" {
    const conv = "web-01234567-89ab-cdef-0123-456789abcdef";
    try tt.expect(dashboard.readOnly(conv));
    try tt.expect(dashboard.readOnly(conv ++ "__s1"));
    try tt.expect(dashboard.readOnly("WEB-01234567-89AB-CDEF-0123-456789ABCDEF__S5"));
    try tt.expect(!dashboard.readOnly("web-20261215-122400-abcd"));
    try tt.expect(!dashboard.readOnly("web-20261215-122400-abcd__s2"));
    try tt.expect(!dashboard.readOnly("web-------------------------------------"));
    try tt.expect(!dashboard.readOnly("01234567-89ab-cdef-0123-456789abcdef"));
}
