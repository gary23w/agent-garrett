//! garrett_seal.zig — another account's chats and workspaces, sealed on a computer more than one account uses.
//!
//! The chats on this computer are kept per computer. The desk records which account owns each one
//! (`.veil-desk/chats/.owners`, desk/src/garrett.zig Owners) and shows an account only its own. This is the
//! other half: the files of a chat that is not the signed-in account's are sealed where they lie, and opened
//! again when their owner signs in.
//!
//! THE KEY IS THE ACCOUNT'S, AND IT IS NOT KEPT HERE. The service's `garrett_data_key` tool answers 32 bytes
//! derived from the account's id, to that account's sign-in alone. They are the secret half of an X25519
//! pair. The PUBLIC half is written beside the ledger (`.pubkeys`), so this computer can seal an account's
//! files at any time, signed in as someone else or as nobody, and cannot open them. The secret half is held
//! in memory only while its account is signed in.
//!
//! WHAT IS SEALED, for a chat `{id}` owned by another account:
//!   {data}/.veil-desk/chats/{id}.jsonl and {id}.hist      the desk's copy and its archive
//!   {data}/u{uid}/_chat/convs/{id}/                       the server's conversation
//!   {data}/u{uid}/_chat/builds/{id}/                      its workspace
//! Each file becomes `{name}.gsealed` beside it. File and folder names stay readable; contents do not.
//!
//! NOTHING IS OVERWRITTEN. A file is removed only after its sealed (or opened) copy was written whole and
//! published without replacing an existing file. Where both a file and its sealed copy exist (a turn wrote to a chat after it was
//! sealed, a delete was refused), both are left as they are and the pass says so in the log.
//!
//! Until the service answers a data key for an account, no public half is recorded for it and nothing of
//! its is sealed: a service without the tool leaves every file as it is.

const std = @import("std");
const builtin = @import("builtin");
const private_files = @import("private_files.zig");
const http = @import("../gateway/http.zig");
const vthread = @import("../threads.zig"); // every thread: small Windows stack commit + a name
const garrett = @import("../worker/garrett.zig"); // rpc: the one MCP call
const garrett_oauth = @import("garrett_oauth.zig");
const chat_engine = @import("../worker/chat/engine.zig"); // isTurnLive: a running turn's chat is left alone
const App = http.App;
const log = std.log.scoped(.garrett_seal);

const X25519 = std.crypto.dh.X25519;
const SealedBox = std.crypto.nacl.SealedBox;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;

pub const SUFFIX = ".gsealed";
const PART_SEAL = ".gsealed.part";
const PART_OPEN = ".gopen.part";
const MAGIC = "GSEAL1\n";
const CHUNK = 64 * 1024;
const WRAPPED = 32 + SealedBox.seal_length;
/// magic, the file key sealed to the owner, the nonce prefix, the file's own modified time (seconds).
const HEADER = MAGIC.len + WRAPPED + 16 + 8;

/// A pass at most this often, unless the signed-in account changed.
const EVERY_S: i64 = 60;
/// Always protect recently edited workspace files. Inactive transcripts can seal at sign-out.
const IDLE_S: i64 = 120;

const LEDGER_DIR = ".veil-desk/chats";
const OWNERS_FILE = ".owners";
const PUBKEYS_FILE = ".pubkeys";

// ------------------------------------------------------------------------------ names

/// An account as the ledger names it. THE TWIN of desk/src/garrett.zig Owners.accountKey: the desk writes
/// the ledger with its copy and this reads it with this one, so both tests pin the same value.
pub const OwnerKey = [16]u8;

pub fn ownerKey(email: []const u8) ?OwnerKey {
    const e = std.mem.trim(u8, email, " \t\r\n");
    var lower: [96]u8 = undefined;
    if (e.len == 0 or e.len > lower.len) return null;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("agent-garrett-account\n");
    h.update(std.ascii.lowerString(&lower, e));
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d[0..8].*, .lower);
}

/// A chat id as it may name a file or folder here: the ledger is a file anyone on the computer can write,
/// so an id is admitted only when it cannot step out of the three places above.
fn safeId(id: []const u8) bool {
    if (id.len == 0 or id.len > 96 or id[0] == '.') return false;
    for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    return std.mem.indexOf(u8, id, "..") == null;
}

fn isPart(name: []const u8) bool {
    return std.mem.endsWith(u8, name, PART_SEAL) or std.mem.endsWith(u8, name, PART_OPEN);
}

// ------------------------------------------------------------------------------ one file

fn nonceFor(prefix: [16]u8, index: u64) [Aead.nonce_length]u8 {
    var n: [Aead.nonce_length]u8 = undefined;
    @memcpy(n[0..16], &prefix);
    std.mem.writeInt(u64, n[16..24], index, .little);
    return n;
}

/// What every chunk is bound to: its place, whether it is the last, and the header's time. A sealed file
/// cut short, reordered or given another time does not open.
fn adFor(index: u64, last: bool, mtime_s: i64) [17]u8 {
    var ad: [17]u8 = undefined;
    std.mem.writeInt(u64, ad[0..8], index, .little);
    ad[8] = @intFromBool(last);
    std.mem.writeInt(i64, ad[9..17], mtime_s, .little);
    return ad;
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

pub const FileError = error{ Exists, NotSealed, WrongKey, Io, OutOfMemory };

fn publishFile(io: std.Io, out: *std.Io.File.Atomic) FileError!void {
    private_files.publishAtomic(io, out) catch |e| return if (e == error.PathAlreadyExists) error.Exists else error.Io;
}

/// Seal `path` to `public` as `path ++ SUFFIX`, then remove `path`. With a sealed copy already there,
/// nothing is touched (error.Exists).
pub fn sealFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8, public: [32]u8) FileError!void {
    const cwd = std.Io.Dir.cwd();
    const dest = try std.fmt.allocPrint(gpa, "{s}{s}", .{ path, SUFFIX });
    defer gpa.free(dest);
    if (exists(io, dest)) return error.Exists;

    const st = cwd.statFile(io, path, .{}) catch return error.Io;
    const mtime_s: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
    const src = cwd.openFile(io, path, .{}) catch return error.Io;
    var src_open = true;
    defer if (src_open) src.close(io);

    var file_key: [Aead.key_length]u8 = undefined;
    io.random(&file_key);
    defer std.crypto.secureZero(u8, &file_key);
    var head: [HEADER]u8 = undefined;
    @memcpy(head[0..MAGIC.len], MAGIC);
    SealedBox.seal(io, head[MAGIC.len..][0..WRAPPED], &file_key, public) catch return error.WrongKey;
    var prefix: [16]u8 = undefined;
    io.random(&prefix);
    @memcpy(head[MAGIC.len + WRAPPED ..][0..16], &prefix);
    std.mem.writeInt(i64, head[MAGIC.len + WRAPPED + 16 ..][0..8], mtime_s, .little);

    var out = cwd.createFileAtomic(io, dest, .{
        .permissions = if (builtin.os.tag == .windows) .default_file else @enumFromInt(0o600),
    }) catch return error.Io;
    defer out.deinit(io);
    {
        out.file.writePositionalAll(io, &head, 0) catch return error.Io;
        const plain = try gpa.alloc(u8, CHUNK);
        defer gpa.free(plain);
        defer std.crypto.secureZero(u8, plain);
        const boxed = try gpa.alloc(u8, CHUNK + Aead.tag_length);
        defer gpa.free(boxed);
        var at: u64 = 0;
        var w: u64 = HEADER;
        var index: u64 = 0;
        while (true) : (index += 1) {
            const n = src.readPositionalAll(io, plain, at) catch return error.Io;
            at += n;
            // The last chunk is the one that comes up short, an empty one included: a file that is an exact
            // number of chunks ends with an empty last chunk, so a cut at a chunk edge is still seen.
            const last = n < CHUNK;
            var tag: [Aead.tag_length]u8 = undefined;
            Aead.encrypt(boxed[0..n], &tag, plain[0..n], &adFor(index, last, mtime_s), nonceFor(prefix, index), file_key);
            @memcpy(boxed[n..][0..Aead.tag_length], &tag);
            out.file.writePositionalAll(io, boxed[0 .. n + Aead.tag_length], w) catch return error.Io;
            w += n + Aead.tag_length;
            if (last) break;
        }
        // The file grew or shrank while it was read: what was sealed is not the file. Leave it for a later pass.
        const after = cwd.statFile(io, path, .{}) catch return error.Io;
        if (after.size != at or after.mtime.nanoseconds != st.mtime.nanoseconds) return error.Io;
    }
    try publishFile(io, &out);
    src.close(io);
    src_open = false;
    // The sealed copy is whole and in place. A refused delete leaves both; the next pass reports it.
    cwd.deleteFile(io, path) catch |e| log.warn("sealed, but the original could not be removed ({t}): {s}", .{ e, path });
}

/// Open `sealed` (a `... ++ SUFFIX` path) with `kp` back into the file it was, then remove `sealed`. With
/// the file already there, nothing is touched (error.Exists).
pub fn openFile(io: std.Io, gpa: std.mem.Allocator, sealed: []const u8, kp: X25519.KeyPair) FileError!void {
    if (!std.mem.endsWith(u8, sealed, SUFFIX) or sealed.len == SUFFIX.len) return error.NotSealed;
    const cwd = std.Io.Dir.cwd();
    const dest = sealed[0 .. sealed.len - SUFFIX.len];
    if (exists(io, dest)) return error.Exists;

    const src = cwd.openFile(io, sealed, .{}) catch return error.Io;
    var src_open = true;
    defer if (src_open) src.close(io);
    const size = (src.stat(io) catch return error.Io).size;
    if (size < HEADER + Aead.tag_length) return error.NotSealed;
    var head: [HEADER]u8 = undefined;
    if ((src.readPositionalAll(io, &head, 0) catch return error.Io) != HEADER) return error.NotSealed;
    if (!std.mem.eql(u8, head[0..MAGIC.len], MAGIC)) return error.NotSealed;
    var file_key: [Aead.key_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &file_key);
    SealedBox.open(&file_key, head[MAGIC.len..][0..WRAPPED], kp) catch return error.WrongKey;
    const prefix: [16]u8 = head[MAGIC.len + WRAPPED ..][0..16].*;
    const mtime_s = std.mem.readInt(i64, head[MAGIC.len + WRAPPED + 16 ..][0..8], .little);

    var out = cwd.createFileAtomic(io, dest, .{
        .permissions = if (builtin.os.tag == .windows) .default_file else @enumFromInt(0o600),
    }) catch return error.Io;
    defer out.deinit(io);
    {
        const boxed = try gpa.alloc(u8, CHUNK + Aead.tag_length);
        defer gpa.free(boxed);
        const plain = try gpa.alloc(u8, CHUNK);
        defer gpa.free(plain);
        defer std.crypto.secureZero(u8, plain);
        var at: u64 = HEADER;
        var w: u64 = 0;
        var index: u64 = 0;
        while (true) : (index += 1) {
            const want: usize = @intCast(@min(@as(u64, CHUNK + Aead.tag_length), size - at));
            if (want < Aead.tag_length) return error.NotSealed;
            if ((src.readPositionalAll(io, boxed[0..want], at) catch return error.Io) != want) return error.Io;
            at += want;
            const n = want - Aead.tag_length;
            const last = at == size;
            // A full chunk at the very end of the file is not a last chunk (the last one always comes up
            // short): it means the true last chunk was cut off.
            if (last and n == CHUNK) return error.NotSealed;
            const tag: [Aead.tag_length]u8 = boxed[n..][0..Aead.tag_length].*;
            Aead.decrypt(plain[0..n], boxed[0..n], tag, &adFor(index, last, mtime_s), nonceFor(prefix, index), file_key) catch return error.WrongKey;
            out.file.writePositionalAll(io, plain[0..n], w) catch return error.Io;
            w += n;
            if (last) break;
        }
        // The chat list orders by a file's time, so an opened chat keeps the time it had.
        out.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, mtime_s) * std.time.ns_per_s } } }) catch {};
    }
    try publishFile(io, &out);
    src.close(io);
    src_open = false;
    cwd.deleteFile(io, sealed) catch |e| log.warn("opened, but the sealed copy could not be removed ({t}): {s}", .{ e, sealed });
}

// ------------------------------------------------------------------------------ a chat's files

pub const Tally = struct { done: u32 = 0, left: u32 = 0 };

const Mode = union(enum) { seal: [32]u8, open: X25519.KeyPair };

/// Is `name` (a file's own name) this mode's to work on? A leftover part file never is.
fn wants(mode: Mode, name: []const u8) bool {
    if (isPart(name)) return false;
    const sealed = std.mem.endsWith(u8, name, SUFFIX);
    return if (mode == .open) sealed else !sealed;
}

fn oneFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8, mode: Mode, now_s: ?i64, tally: *Tally) void {
    switch (mode) {
        .seal => |public| {
            const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return;
            if (now_s != null and now_s.? - @as(i64, @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s))) < IDLE_S) {
                tally.left += 1;
                return;
            }
            sealFile(io, gpa, path, public) catch |e| {
                tally.left += 1;
                if (e == error.Exists) log.warn("left unsealed, a sealed copy is already present", .{}) else log.warn("could not seal ({t})", .{e});
                return;
            };
        },
        .open => |kp| openFile(io, gpa, path, kp) catch |e| {
            tally.left += 1;
            if (e == error.Exists) log.warn("left sealed, plaintext already present", .{}) else log.warn("could not open ({t})", .{e});
            return;
        },
    }
    tally.done += 1;
}

/// Every file under `root` (a folder; a missing one is nothing to do) that is this mode's.
fn tree(io: std.Io, gpa: std.mem.Allocator, root: []const u8, mode: Mode, now_s: ?i64, tally: *Tally) void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    // The names are gathered first: sealing renames and removes files in the folders being walked.
    var names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    {
        var walker = dir.walk(gpa) catch return;
        defer walker.deinit();
        while (walker.next(io) catch null) |ent| {
            if (ent.kind != .file or !wants(mode, ent.basename)) continue;
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ root, ent.path }) catch return;
            names.append(gpa, full) catch {
                gpa.free(full);
                return;
            };
        }
    }
    for (names.items) |path| oneFile(io, gpa, path, mode, now_s, tally);
}

/// The files of chat `id` under the data folder `data`, for local user `uid`.
fn chat(io: std.Io, gpa: std.mem.Allocator, data: []const u8, uid: u64, id: []const u8, mode: Mode, now_s: i64, signed_out: bool, tally: *Tally) void {
    for ([_][]const u8{ ".jsonl", ".hist" }) |ext| {
        const path = std.fmt.allocPrint(gpa, "{s}/{s}/{s}{s}{s}", .{ data, LEDGER_DIR, id, ext, if (mode == .open) SUFFIX else "" }) catch return;
        defer gpa.free(path);
        if (exists(io, path)) oneFile(io, gpa, path, mode, if (signed_out) null else now_s, tally);
    }
    for ([_][]const u8{ "convs", "builds" }) |kind| {
        const root = std.fmt.allocPrint(gpa, "{s}/u{d}/_chat/{s}/{s}", .{ data, uid, kind, id }) catch return;
        defer gpa.free(root);
        tree(io, gpa, root, mode, if (signed_out and std.mem.eql(u8, kind, "convs")) null else now_s, tally);
    }
}

// ------------------------------------------------------------------------------ the two small files

/// "<name>\t<value>\n" lines. `first` keeps a name's first value (the owners ledger: a chat's first owner
/// stands), else its last (the public keys: the newest the service gave).
fn parseLines(gpa: std.mem.Allocator, text: []const u8, first: bool) std.StringHashMapUnmanaged([]const u8) {
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const row = std.mem.trimEnd(u8, raw, "\r");
        const tab = std.mem.indexOfScalar(u8, row, '\t') orelse continue;
        if (tab == 0 or tab + 1 >= row.len) continue;
        const slot = map.getOrPut(gpa, row[0..tab]) catch continue;
        if (!slot.found_existing or !first) slot.value_ptr.* = row[tab + 1 ..];
    }
    return map;
}

fn readSmall(io: std.Io, gpa: std.mem.Allocator, data: []const u8, name: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ data, LEDGER_DIR, name }) catch return null;
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 << 20)) catch null;
}

/// Uses a caller-owned arena, including the slices referenced by the map.
/// Match the desk's first-owner rule. Missing ownership never permits an upload.
pub fn backupOwners(io: std.Io, arena: std.mem.Allocator, data: []const u8) ?std.StringHashMapUnmanaged([]const u8) {
    const rows = readSmall(io, arena, data, OWNERS_FILE) orelse return null;
    return parseLines(arena, rows, true);
}

fn publicOf(hex: []const u8) ?[32]u8 {
    var out: [32]u8 = undefined;
    if (hex.len != 64) return null;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// Record `public` as `owner`'s, unless the last line for them already says so.
fn recordPublic(io: std.Io, gpa: std.mem.Allocator, data: []const u8, owner: OwnerKey, public: [32]u8) void {
    const hex = std.fmt.bytesToHex(public, .lower);
    if (readSmall(io, gpa, data, PUBKEYS_FILE)) |text| {
        defer gpa.free(text);
        var map = parseLines(gpa, text, false);
        defer map.deinit(gpa);
        if (map.get(&owner)) |had| if (std.mem.eql(u8, had, &hex)) return;
    }
    const path = std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ data, LEDGER_DIR, PUBKEYS_FILE }) catch return;
    defer gpa.free(path);
    var line: [16 + 1 + 64 + 1]u8 = undefined;
    _ = std.fmt.bufPrint(&line, "{s}\t{s}\n", .{ &owner, &hex }) catch return;
    const size: u64 = if (std.Io.Dir.cwd().statFile(io, path, .{})) |st| st.size else |_| 0;
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
    defer f.close(io);
    f.writePositionalAll(io, &line, size) catch |e| log.warn("could not record the account's public key: {t}", .{e});
}

// ------------------------------------------------------------------------------ a pass

/// Who is signed in, for one pass. `kp` is null when the service did not answer the key.
pub const Me = struct { owner: OwnerKey, kp: ?X25519.KeyPair };

/// Seal every owned chat that is not `me`'s and whose owner's public key is known; open `me`'s. With
/// `me` null (nobody signed in) every owned chat with a known key is sealed. `live` says a chat has a
/// running turn, and such a chat is left for a later pass.
pub fn sweep(io: std.Io, gpa: std.mem.Allocator, data: []const u8, uid: u64, me: ?Me, now_s: i64, live: *const fn (std.Io, []const u8) bool) struct { sealed: Tally, opened: Tally } {
    var sealed: Tally = .{};
    var opened: Tally = .{};
    if (me) |m| if (m.kp) |kp| recordPublic(io, gpa, data, m.owner, kp.public_key);
    const owners_text = readSmall(io, gpa, data, OWNERS_FILE) orelse return .{ .sealed = sealed, .opened = opened };
    defer gpa.free(owners_text);
    var owners = parseLines(gpa, owners_text, true);
    defer owners.deinit(gpa);
    const keys_text: []const u8 = readSmall(io, gpa, data, PUBKEYS_FILE) orelse "";
    defer if (keys_text.len > 0) gpa.free(keys_text);
    var keys = parseLines(gpa, keys_text, false);
    defer keys.deinit(gpa);

    var it = owners.iterator();
    while (it.next()) |row| {
        const id = row.key_ptr.*;
        const owner = row.value_ptr.*;
        if (!safeId(id) or owner.len != @sizeOf(OwnerKey)) continue;
        if (live(io, id)) continue;
        if (me != null and std.mem.eql(u8, owner, &me.?.owner)) {
            if (me.?.kp) |kp| chat(io, gpa, data, uid, id, .{ .open = kp }, now_s, false, &opened);
        } else if (publicOf(keys.get(owner) orelse "")) |public| {
            chat(io, gpa, data, uid, id, .{ .seal = public }, now_s, me == null, &sealed);
        }
    }
    return .{ .sealed = sealed, .opened = opened };
}

// ------------------------------------------------------------------------------ the key, and the thread

// Serialize sweeps, remembering the latest account change even if a key fetch is in flight.
var running = false;
var pending: ?Job = null;
var epoch: std.atomic.Value(u64) = .init(0);

pub fn generation() u64 {
    return epoch.load(.acquire);
}
var last_s: std.atomic.Value(i64) = .init(0);
var mtx: std.Io.Mutex = .init;
/// The signed-in account's secret half, in memory only, with the account it is for.
var held_owner: ?OwnerKey = null;
var held_seed: [32]u8 = undefined;
/// The account the last pass ran for (all zero: nobody), so a change of account runs one at once.
var last_owner: OwnerKey = @splat(0);

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

/// Forget the held key (a sign-out, or a sign-in as someone else).
pub fn forget(io: std.Io) void {
    mtx.lockUncancelable(io);
    defer mtx.unlock(io);
    _ = epoch.fetchAdd(1, .acq_rel);
    pending = null;
    last_s.store(0, .monotonic);
    std.crypto.secureZero(u8, &held_seed);
    held_owner = null;
}

/// 64 hex digits, as the service's tool answers them.
fn seedOf(raw: []const u8, a: std.mem.Allocator) ?[32]u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return null;
    if (root != .object) return null;
    const result = root.object.get("result") orelse return null;
    if (result != .object) return null;
    if (result.object.get("isError")) |e| if (e == .bool and e.bool) return null;
    const value = result.object.get("structuredContent") orelse return null;
    if (value != .object) return null;
    const key = value.object.get("key") orelse return null;
    if (key != .string) return null;
    return publicOf(key.string); // the same shape: 64 hex digits to 32 bytes
}

fn keyFor(app: *App, uid: u64, owner: OwnerKey, gen: u64) ?X25519.KeyPair {
    {
        mtx.lockUncancelable(app.io);
        defer mtx.unlock(app.io);
        if (gen != generation()) return null;
        if (held_owner) |h| if (std.mem.eql(u8, &h, &owner)) return X25519.KeyPair.generateDeterministic(held_seed) catch null;
    }
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return null;
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    const raw = garrett.rpc(c, "tools/call", "{\"name\":\"garrett_data_key\",\"arguments\":{}}") orelse return null;
    defer {
        std.crypto.secureZero(u8, raw);
        app.gpa.free(raw);
    }
    var seed = seedOf(raw, a) orelse return null;
    defer std.crypto.secureZero(u8, &seed);
    const kp = X25519.KeyPair.generateDeterministic(seed) catch return null;
    mtx.lockUncancelable(app.io);
    defer mtx.unlock(app.io);
    if (gen != generation()) return null;
    held_seed = seed;
    held_owner = owner;
    return kp;
}

const Job = struct { app: *App, uid: u64, owner: ?OwnerKey, gen: u64 };

/// Start a pass in the background. `email` is the signed-in account's address as the service just
/// answered it; null means nobody is signed in (the caller has checked the sign-in itself, not the network).
/// At most one pass runs, and one starts at most every EVERY_S unless the account changed.
pub fn kick(app: *App, uid: u64, email: ?[]const u8) void {
    kickFor(app, uid, email, generation());
}

pub fn kickFor(app: *App, uid: u64, email: ?[]const u8, gen: u64) void {
    const owner: ?OwnerKey = if (email) |e| (ownerKey(e) orelse return) else null;
    if (owner == null) {
        var buf: [1024]u8 = undefined;
        const ledger = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ app.data, LEDGER_DIR, OWNERS_FILE }) catch return;
        if (!exists(app.io, ledger)) return;
    }
    const now = nowS(app.io);
    mtx.lockUncancelable(app.io);
    defer mtx.unlock(app.io);
    if (gen != generation()) return;
    const next: OwnerKey = owner orelse @splat(0);
    if (std.mem.eql(u8, &next, &last_owner) and now - last_s.load(.monotonic) < EVERY_S) return;
    const job: Job = .{ .app = app, .uid = uid, .owner = owner, .gen = gen };
    if (running) {
        pending = job;
        return;
    }
    running = true;
    if (vthread.spawn("garrett-seal", thread, .{job})) |th| {
        th.detach();
    } else |_| {
        running = false;
    }
}

fn thread(first: Job) void {
    var job = first;
    while (true) {
        runSweep(job);
        const io = job.app.io;
        mtx.lockUncancelable(io);
        defer mtx.unlock(io);
        job = pending orelse {
            running = false;
            return;
        };
        pending = null;
    }
}

fn runSweep(job: Job) void {
    const app = job.app;
    const uid = job.uid;
    const owner = job.owner;
    {
        mtx.lockUncancelable(app.io);
        defer mtx.unlock(app.io);
        if (job.gen != generation()) return;
        last_s.store(nowS(app.io), .monotonic);
        last_owner = owner orelse @splat(0);
        // The key in hand is another account's: it goes before anything else happens.
        if (held_owner) |h| if (owner == null or !std.mem.eql(u8, &h, &owner.?)) {
            std.crypto.secureZero(u8, &held_seed);
            held_owner = null;
        };
    }
    const me: ?Me = if (owner) |o| .{ .owner = o, .kp = keyFor(app, uid, o, job.gen) } else null;
    if (job.gen != generation()) return;
    const got = sweep(app.io, app.gpa, app.data, uid, me, nowS(app.io), chat_engine.isTurnLive);
    if (got.sealed.done + got.sealed.left + got.opened.done + got.opened.left > 0)
        log.info("sealed {d} file(s) of other accounts ({d} left), opened {d} of this account's ({d} left)", .{ got.sealed.done, got.sealed.left, got.opened.done, got.opened.left });
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

fn testHardLink(io: std.Io, old: []const u8, new: []const u8) !void {
    if (builtin.os.tag == .windows) {
        // Zig 0.16's Dir.hardLink is not implemented on Windows. Keep the
        // real alias fixture instead of dropping its assertions on NTFS.
        const win = struct {
            extern "kernel32" fn CreateHardLinkW(new_name: [*:0]const u16, old_name: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) i32;
        };
        const old_w = try std.unicode.utf8ToUtf16LeAllocZ(tt.allocator, old);
        defer tt.allocator.free(old_w);
        const new_w = try std.unicode.utf8ToUtf16LeAllocZ(tt.allocator, new);
        defer tt.allocator.free(new_w);
        if (win.CreateHardLinkW(new_w, old_w, null) == 0) return error.HardLinkFixtureFailed;
    } else {
        try std.Io.Dir.cwd().hardLink(old, .cwd(), new, io, .{});
    }
}

fn neverLive(_: std.Io, _: []const u8) bool {
    return false;
}

test "an account's ledger name is the desk's: the two copies of the rule agree" {
    try tt.expectEqualStrings("2ecd82adedd7b778", &ownerKey(" Ann@Example.com\n").?);
    try tt.expect(ownerKey("") == null);
}

test "only an id that stays inside the chat folders is worked on" {
    for ([_][]const u8{ "c66f1a2b", "web-0a1b2c3d-0000-4000-8000-000000000000", "c42__s1", "scheduled_t1_20261214" }) |ok| try tt.expect(safeId(ok));
    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "a\\b", "a..b", ".owners", "c:" }) |bad| try tt.expect(!safeId(bad));
}

test "a sealed file opens only with its owner's key, whole, and with the time it had" {
    const io = tt.io;
    const a = tt.allocator;
    const cwd = std.Io.Dir.cwd();
    const dir = "zig-seal-file-tmp";
    _ = cwd.createDirPathStatus(io, dir, .default_dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};
    const ann = try X25519.KeyPair.generateDeterministic(@splat(7));
    const bob = try X25519.KeyPair.generateDeterministic(@splat(9));

    // an empty file, a short one, exactly one chunk, and one that runs past two chunks
    for ([_]usize{ 0, 11, CHUNK, 2 * CHUNK + 5 }) |len| {
        const body = try a.alloc(u8, len);
        defer a.free(body);
        for (body, 0..) |*b, i| b.* = @truncate(i *% 31 +% len);
        const path = dir ++ "/note.txt";
        try cwd.writeFile(io, .{ .sub_path = path, .data = body });
        const before = try cwd.statFile(io, path, .{});
        try sealFile(io, a, path, ann.public_key);
        try tt.expect(!exists(io, path)); // the readable copy is gone
        const sealed = try cwd.readFileAlloc(io, path ++ SUFFIX, a, .limited(1 << 20));
        defer a.free(sealed);
        if (len >= 11) try tt.expect(std.mem.indexOf(u8, sealed, body[0..11]) == null);
        try tt.expectError(error.WrongKey, openFile(io, a, path ++ SUFFIX, bob)); // another account's key
        try tt.expect(exists(io, path ++ SUFFIX) and !exists(io, path) and !exists(io, path ++ PART_OPEN));
        try openFile(io, a, path ++ SUFFIX, ann);
        const back = try cwd.readFileAlloc(io, path, a, .limited(1 << 20));
        defer a.free(back);
        try tt.expectEqualSlices(u8, body, back);
        try tt.expect(!exists(io, path ++ SUFFIX));
        const after = try cwd.statFile(io, path, .{});
        try tt.expectEqual(@divTrunc(before.mtime.nanoseconds, std.time.ns_per_s), @divTrunc(after.mtime.nanoseconds, std.time.ns_per_s));
        try cwd.deleteFile(io, path);
    }
}

test "a sealed file that was cut, or changed, does not open, and nothing is ever overwritten" {
    const io = tt.io;
    const a = tt.allocator;
    const cwd = std.Io.Dir.cwd();
    const dir = "zig-seal-cut-tmp";
    _ = cwd.createDirPathStatus(io, dir, .default_dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};
    const ann = try X25519.KeyPair.generateDeterministic(@splat(7));
    const path = dir ++ "/log.jsonl";
    const body = try a.alloc(u8, 2 * CHUNK);
    defer a.free(body);
    @memset(body, 'x');
    try cwd.writeFile(io, .{ .sub_path = path, .data = body });
    try sealFile(io, a, path, ann.public_key);
    const whole = try cwd.readFileAlloc(io, path ++ SUFFIX, a, .limited(1 << 20));
    defer a.free(whole);

    // cut at a chunk edge (the empty last chunk dropped), cut mid-chunk, and one byte flipped
    const edge = HEADER + 2 * (CHUNK + Aead.tag_length);
    try tt.expectEqual(edge + Aead.tag_length, whole.len);
    for ([_]usize{ edge, edge - 100, HEADER + CHUNK + Aead.tag_length }) |cut| {
        try cwd.writeFile(io, .{ .sub_path = path ++ SUFFIX, .data = whole[0..cut] });
        try tt.expect(std.meta.isError(openFile(io, a, path ++ SUFFIX, ann)));
        try tt.expect(!exists(io, path) and !exists(io, path ++ PART_OPEN));
    }
    const flipped = try a.dupe(u8, whole);
    defer a.free(flipped);
    flipped[HEADER + 10] ^= 1;
    try cwd.writeFile(io, .{ .sub_path = path ++ SUFFIX, .data = flipped });
    try tt.expectError(error.WrongKey, openFile(io, a, path ++ SUFFIX, ann));
    try tt.expect(!exists(io, path));

    // both there: neither direction replaces the other
    try cwd.writeFile(io, .{ .sub_path = path ++ SUFFIX, .data = whole });
    try cwd.writeFile(io, .{ .sub_path = path, .data = "written after the seal" });
    try tt.expectError(error.Exists, sealFile(io, a, path, ann.public_key));
    try tt.expectError(error.Exists, openFile(io, a, path ++ SUFFIX, ann));
    const kept = try cwd.readFileAlloc(io, path, a, .limited(4096));
    defer a.free(kept);
    try tt.expectEqualStrings("written after the seal", kept);
    const kept_sealed = try cwd.readFileAlloc(io, path ++ SUFFIX, a, .limited(1 << 20));
    defer a.free(kept_sealed);
    try tt.expectEqualSlices(u8, whole, kept_sealed);
}

test "sealing and opening leave existing part files and their hard-linked targets untouched" {
    const io = tt.io;
    const a = tt.allocator;
    const cwd = std.Io.Dir.cwd();
    const root = "zig-seal-hardlink-parts-tmp";
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/work");
    const path = root ++ "/work/note.txt";
    const target = root ++ "/outside-workspace.txt";
    const marker = "an unrelated synthetic record";
    const body = "the workspace document";
    const kp = try X25519.KeyPair.generateDeterministic(@splat(7));
    try cwd.writeFile(io, .{ .sub_path = path, .data = body });
    try cwd.writeFile(io, .{ .sub_path = target, .data = marker });
    try testHardLink(io, target, path ++ PART_SEAL);
    try testHardLink(io, target, path ++ PART_OPEN);
    try sealFile(io, a, path, kp.public_key);
    try openFile(io, a, path ++ SUFFIX, kp);
    for ([_][]const u8{ target, path ++ PART_SEAL, path ++ PART_OPEN }) |name| {
        const kept = try cwd.readFileAlloc(io, name, a, .limited(4096));
        defer a.free(kept);
        try tt.expectEqualStrings(marker, kept);
    }
    const back = try cwd.readFileAlloc(io, path, a, .limited(4096));
    defer a.free(back);
    try tt.expectEqualStrings(body, back);
}

test "workspace part symlinks cannot redirect sealed or opened output" {
    const io = tt.io;
    const a = tt.allocator;
    const cwd = std.Io.Dir.cwd();
    const root = "zig-seal-symlink-parts-tmp";
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/work");
    const path = root ++ "/work/note.txt";
    const target = root ++ "/outside-workspace.txt";
    const marker = "an unrelated synthetic record";
    const body = "the workspace document";
    const kp = try X25519.KeyPair.generateDeterministic(@splat(7));
    try cwd.writeFile(io, .{ .sub_path = path, .data = body });
    try cwd.writeFile(io, .{ .sub_path = target, .data = marker });
    cwd.symLink(io, "../outside-workspace.txt", path ++ PART_SEAL, .{}) catch |e| {
        if (builtin.os.tag == .windows and (e == error.PermissionDenied or e == error.AccessDenied)) return error.SkipZigTest;
        return e;
    };
    try cwd.symLink(io, "../outside-workspace.txt", path ++ PART_OPEN, .{});
    try sealFile(io, a, path, kp.public_key);
    try openFile(io, a, path ++ SUFFIX, kp);
    const kept = try cwd.readFileAlloc(io, target, a, .limited(4096));
    defer a.free(kept);
    try tt.expectEqualStrings(marker, kept);
    const back = try cwd.readFileAlloc(io, path, a, .limited(4096));
    defer a.free(back);
    try tt.expectEqualStrings(body, back);
}

test "a destination created during output staging wins without being replaced" {
    const io = tt.io;
    const a = tt.allocator;
    const cwd = std.Io.Dir.cwd();
    const root = "zig-seal-publication-race-tmp";
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);
    for ([_][]const u8{ root ++ "/note.txt", root ++ "/note.txt" ++ SUFFIX }) |dest| {
        var out = try cwd.createFileAtomic(io, dest, .{
            .permissions = if (builtin.os.tag == .windows) .default_file else @enumFromInt(0o600),
        });
        defer out.deinit(io);
        try out.file.writeStreamingAll(io, "a staged conversion");
        try cwd.writeFile(io, .{ .sub_path = dest, .data = "a newly arrived original" });
        try tt.expectError(error.Exists, publishFile(io, &out));
        const kept = try cwd.readFileAlloc(io, dest, a, .limited(4096));
        defer a.free(kept);
        try tt.expectEqualStrings("a newly arrived original", kept);
    }
}

test "sealed and opened files are private regardless of the source mode" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = tt.io;
    const a = tt.allocator;
    const cwd = std.Io.Dir.cwd();
    const root = "zig-seal-private-output-tmp";
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);
    const path = root ++ "/note.txt";
    try cwd.writeFile(io, .{ .sub_path = path, .data = "a synthetic workspace document" });
    const src = try cwd.openFile(io, path, .{});
    try src.setPermissions(io, @enumFromInt(0o644));
    src.close(io);
    const kp = try X25519.KeyPair.generateDeterministic(@splat(7));
    try sealFile(io, a, path, kp.public_key);
    const boxed = try cwd.statFile(io, path ++ SUFFIX, .{});
    try tt.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@intFromEnum(boxed.permissions))) & 0o777);
    try openFile(io, a, path ++ SUFFIX, kp);
    const opened = try cwd.statFile(io, path, .{});
    try tt.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@intFromEnum(opened.permissions))) & 0o777);
}

test "a pass seals the other account's chat and workspace, leaves this account's, and the owner gets them back" {
    const io = tt.io;
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const data = "zig-seal-pass-tmp";
    defer cwd.deleteTree(io, data) catch {};
    for ([_][]const u8{ "/.veil-desk/chats", "/u1/_chat/convs/c1", "/u1/_chat/builds/c1/src", "/u1/_chat/convs/c2" }) |d| _ = try cwd.createDirPathStatus(io, try std.fmt.allocPrint(a, "{s}{s}", .{ data, d }), .default_dir);
    const ann_kp = try X25519.KeyPair.generateDeterministic(@splat(7));
    const bob_kp = try X25519.KeyPair.generateDeterministic(@splat(9));
    const ann = ownerKey("ann@example.com").?;
    const bob = ownerKey("bob@example.com").?;
    const files = [_][]const u8{ "/.veil-desk/chats/c1.jsonl", "/.veil-desk/chats/c1.hist", "/u1/_chat/convs/c1/messages.jsonl", "/u1/_chat/builds/c1/src/main.py", "/.veil-desk/chats/c2.jsonl", "/u1/_chat/convs/c2/messages.jsonl" };
    for (files) |f| try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}{s}", .{ data, f }), .data = f });
    try cwd.writeFile(io, .{ .sub_path = data ++ "/.veil-desk/chats/" ++ OWNERS_FILE, .data = "c1\t" ++ ann ++ "\nc2\t" ++ bob ++ "\n../u1\t" ++ ann ++ "\n" });
    const T = struct {
        fn has(tio: std.Io, comptime f: []const u8) bool {
            return exists(tio, data ++ f);
        }
    };
    // the files were just written; a pass that runs "later" sees them idle
    const later = nowS(io) + IDLE_S + 5;

    // bob signs in first. Ann's public key is not known here yet, so nothing of hers is sealed.
    var got = sweep(io, a, data, 1, .{ .owner = bob, .kp = bob_kp }, later, neverLive);
    try tt.expectEqual(@as(u32, 0), got.sealed.done);
    try tt.expect(T.has(io, "/.veil-desk/chats/c1.jsonl"));

    // ann signs in: her key is recorded, and bob's chat is sealed (his key was recorded on his pass)
    got = sweep(io, a, data, 1, .{ .owner = ann, .kp = ann_kp }, later, neverLive);
    try tt.expectEqual(@as(u32, 2), got.sealed.done);
    try tt.expect(!T.has(io, "/.veil-desk/chats/c2.jsonl") and T.has(io, "/.veil-desk/chats/c2.jsonl" ++ SUFFIX));
    try tt.expect(!T.has(io, "/u1/_chat/convs/c2/messages.jsonl") and T.has(io, "/u1/_chat/convs/c2/messages.jsonl" ++ SUFFIX));
    try tt.expect(T.has(io, "/.veil-desk/chats/c1.jsonl")); // her own stay readable

    // bob again: ann's chat, its archive, the server's copy and the workspace are sealed; his own open
    got = sweep(io, a, data, 1, .{ .owner = bob, .kp = bob_kp }, later, neverLive);
    try tt.expectEqual(@as(u32, 4), got.sealed.done);
    try tt.expectEqual(@as(u32, 2), got.opened.done);
    for ([_][]const u8{ "/.veil-desk/chats/c1.jsonl", "/.veil-desk/chats/c1.hist", "/u1/_chat/convs/c1/messages.jsonl", "/u1/_chat/builds/c1/src/main.py" }) |f| {
        const p = try std.fmt.allocPrint(a, "{s}{s}", .{ data, f });
        const ps = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ data, f, SUFFIX });
        try tt.expect(!exists(io, p) and exists(io, ps));
    }
    const mine = try cwd.readFileAlloc(io, data ++ "/u1/_chat/convs/c2/messages.jsonl", a, .limited(4096));
    try tt.expectEqualStrings("/u1/_chat/convs/c2/messages.jsonl", mine);

    // a running turn's chat is left alone; a file still being written is left for a later pass
    try cwd.writeFile(io, .{ .sub_path = data ++ "/u1/_chat/convs/c1/new.txt", .data = "fresh" });
    got = sweep(io, a, data, 1, .{ .owner = bob, .kp = bob_kp }, nowS(io), neverLive);
    try tt.expectEqual(@as(u32, 0), got.sealed.done);
    try tt.expectEqual(@as(u32, 1), got.sealed.left);

    // nobody signed in: every owned chat with a known key is sealed, bob's included
    got = sweep(io, a, data, 1, null, nowS(io), neverLive);
    try tt.expectEqual(@as(u32, 3), got.sealed.done);
    try tt.expect(!T.has(io, "/.veil-desk/chats/c2.jsonl"));

    // ann comes back and has everything of hers, as it was
    got = sweep(io, a, data, 1, .{ .owner = ann, .kp = ann_kp }, later, neverLive);
    try tt.expectEqual(@as(u32, 5), got.opened.done);
    const back = try cwd.readFileAlloc(io, data ++ "/u1/_chat/builds/c1/src/main.py", a, .limited(4096));
    try tt.expectEqualStrings("/u1/_chat/builds/c1/src/main.py", back);
    try tt.expect(!T.has(io, "/.veil-desk/chats/c2.jsonl")); // bob's stays sealed
    // signed in, but the service did not answer the key: nothing of hers is opened, nothing is sealed to it
    got = sweep(io, a, data, 1, .{ .owner = bob, .kp = null }, later, neverLive);
    try tt.expectEqual(@as(u32, 0), got.opened.done);
}
