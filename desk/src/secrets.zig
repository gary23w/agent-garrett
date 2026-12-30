//! Desktop-only key storage. Windows uses current-user DPAPI. Other platforms
//! use owner-only files. Replacements are atomic and failures never downgrade
//! a protected file to plaintext or delete the only legacy copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const log = @import("log.zig");
const catalog = @import("catalog.zig");

const FILE_WIN = "chat_key.bin";
const FILE_POSIX = "chat_key";
const PAT_WIN = "github_pat.bin";
const PAT_POSIX = "github_pat";

const win = struct {
    const DATA_BLOB = extern struct { cbData: u32, pbData: ?[*]u8 };
    const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;
    extern "crypt32" fn CryptProtectData(input: *const DATA_BLOB, description: ?[*:0]const u16, entropy: ?*const DATA_BLOB, reserved: ?*anyopaque, prompt: ?*anyopaque, flags: u32, output: *DATA_BLOB) callconv(.winapi) i32;
    extern "crypt32" fn CryptUnprotectData(pDataIn: *const DATA_BLOB, ppszDataDescr: ?*?[*:0]u16, pOptionalEntropy: ?*const DATA_BLOB, pvReserved: ?*anyopaque, pPromptStruct: ?*anyopaque, dwFlags: u32, pDataOut: *DATA_BLOB) callconv(.winapi) i32;
    extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
};

fn pathFor(gpa: std.mem.Allocator, dir: []const u8, win_name: []const u8, posix_name: []const u8) ?[]u8 {
    const name = if (builtin.os.tag == .windows) win_name else posix_name;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name }) catch null;
}

fn path(gpa: std.mem.Allocator, dir: []const u8) ?[]u8 {
    return pathFor(gpa, dir, FILE_WIN, FILE_POSIX);
}

/// Persist the GitHub PAT under `dir`. Empty removes it.
pub fn savePat(io: Io, gpa: std.mem.Allocator, dir: []const u8, pat: []const u8) bool {
    const p = pathFor(gpa, dir, PAT_WIN, PAT_POSIX) orelse return false;
    defer gpa.free(p);
    return saveAt(io, gpa, p, pat);
}

/// Load the GitHub PAT into `out`; returns its length (0 = none / unreadable). Sealed blobs stay sealed.
pub fn loadPat(io: Io, gpa: std.mem.Allocator, dir: []const u8, out: []u8) usize {
    const p = pathFor(gpa, dir, PAT_WIN, PAT_POSIX) orelse return 0;
    defer gpa.free(p);
    return loadAt(io, gpa, p, out);
}

/// Persist `key` under `dir` (the .veil-desk sidecar dir). An empty key removes it.
pub fn save(io: Io, gpa: std.mem.Allocator, dir: []const u8, key: []const u8) bool {
    log.trace("secrets.save dir={s} key_len={d}", .{ dir, key.len });
    const p = path(gpa, dir) orelse return false;
    defer gpa.free(p);
    return saveAt(io, gpa, p, key);
}

fn saveAt(io: Io, gpa: std.mem.Allocator, p: []const u8, key: []const u8) bool {
    _ = gpa;
    if (key.len == 0) {
        Io.Dir.cwd().deleteFile(io, p) catch |err| return err == error.FileNotFound;
        return true;
    }
    if (key.len > 4096) return false;
    var out: win.DATA_BLOB = .{ .cbData = 0, .pbData = null };
    defer if (builtin.os.tag == .windows and out.pbData != null) {
        _ = win.LocalFree(out.pbData);
    };
    const bytes = if (builtin.os.tag == .windows) blk: {
        const input = win.DATA_BLOB{ .cbData = @intCast(key.len), .pbData = @constCast(key.ptr) };
        if (win.CryptProtectData(&input, null, null, null, null, win.CRYPTPROTECT_UI_FORBIDDEN, &out) == 0) return false;
        break :blk (out.pbData orelse return false)[0..out.cbData];
    } else key;
    var file = Io.Dir.cwd().createFileAtomic(io, p, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return false;
    defer file.deinit(io);
    file.file.writeStreamingAll(io, bytes) catch return false;
    file.file.sync(io) catch return false;
    file.replace(io) catch return false;
    return true;
}

/// Load the stored key into `out`; returns its length (0 = none stored / unreadable).
pub fn load(io: Io, gpa: std.mem.Allocator, dir: []const u8, out: []u8) usize {
    log.trace("secrets.load dir={s}", .{dir});
    const p = path(gpa, dir) orelse return 0;
    defer gpa.free(p);
    return loadAt(io, gpa, p, out);
}

// ---- PER-PROVIDER keys ---------------------------------------------------------------------------------
// Each cloud/BYOK provider (and the custom URL) keeps its OWN at-rest key, so selecting DeepSeek and saving a
// key never overwrites (or gets mismatched with) the OpenAI/Anthropic/… key. The `slug` is the provider's
// stable catalog id (e.g. "deepseek", "workers-ai", "custom") — filesystem-safe by construction.

/// `<dir>/chat_key_<slug>[.bin]` — the per-provider key file. null only on alloc failure.
fn pathForSlug(gpa: std.mem.Allocator, dir: []const u8, slug: []const u8) ?[]u8 {
    const ext = if (builtin.os.tag == .windows) ".bin" else "";
    return std.fmt.allocPrint(gpa, "{s}/chat_key_{s}{s}", .{ dir, slug, ext }) catch null;
}

pub fn modelSlot(slug: []const u8) bool {
    for (catalog.providers) |p| if (p.needs_key and std.mem.eql(u8, slug, p.key)) return true;
    const prefix = "custom-";
    if (!std.mem.startsWith(u8, slug, prefix) or slug.len != prefix.len + 32) return false;
    for (slug[prefix.len..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn modelKeyFile(name: []const u8) bool {
    const ext = if (builtin.os.tag == .windows) ".bin" else "";
    if (!std.mem.endsWith(u8, name, ext)) return false;
    const stem = name[0 .. name.len - ext.len];
    if (std.mem.eql(u8, stem, FILE_POSIX)) return true;
    const prefix = FILE_POSIX ++ "_";
    if (!std.mem.startsWith(u8, stem, prefix)) return false;
    const slug = stem[prefix.len..];
    return std.mem.eql(u8, slug, "custom") or modelSlot(slug);
}

/// Only the desktop's model slots, including legacy keys and inactive custom origins.
/// Finish enumerating this directory before deleting so iteration never skips a key.
pub fn clearModelKeys(io: Io, gpa: std.mem.Allocator, dir: []const u8) !void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer d.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and modelKeyFile(entry.name)) try names.append(a, try a.dupe(u8, entry.name));
    }
    var failed = false;
    for (names.items) |name| {
        d.deleteFile(io, name) catch |err| {
            if (err != error.FileNotFound) failed = true;
        };
    }
    if (failed) return error.Incomplete;
}

/// Persist `key` for provider `slug`. Empty removes just that provider's key.
pub fn saveFor(io: Io, gpa: std.mem.Allocator, dir: []const u8, slug: []const u8, key: []const u8) bool {
    log.trace("secrets.saveFor slug={s} key_len={d}", .{ slug, key.len });
    const p = pathForSlug(gpa, dir, slug) orelse return false;
    defer gpa.free(p);
    return saveAt(io, gpa, p, key);
}

/// Load provider `slug`'s key into `out`; returns its length (0 = none stored for this provider).
pub fn loadFor(io: Io, gpa: std.mem.Allocator, dir: []const u8, slug: []const u8, out: []u8) usize {
    const p = pathForSlug(gpa, dir, slug) orelse return 0;
    defer gpa.free(p);
    return loadAt(io, gpa, p, out);
}

/// ONE-TIME UPGRADE: an older build stored a SINGLE global key (`chat_key`) shared across every provider.
/// Move it to `slug` — the provider it was actually being used for — and delete the legacy file, so the
/// upgrading user keeps their key for the current provider while every OTHER provider correctly starts empty
/// (the old shared-key mismatch is gone). Returns the migrated length in `out` (0 = nothing to migrate).
pub fn migrateLegacy(io: Io, gpa: std.mem.Allocator, dir: []const u8, slug: []const u8, out: []u8) usize {
    const legacy = path(gpa, dir) orelse return 0;
    defer gpa.free(legacy);
    const n = loadAt(io, gpa, legacy, out);
    if (n == 0) return 0;
    if (!saveFor(io, gpa, dir, slug, out[0..n])) return 0;
    Io.Dir.cwd().deleteFile(io, legacy) catch {};
    log.info("secrets: migrated the legacy shared chat key to provider '{s}'", .{slug});
    return n;
}

fn loadAt(io: Io, gpa: std.mem.Allocator, p: []const u8, out: []u8) usize {
    const data = Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(16 << 10)) catch return 0;
    defer gpa.free(data);
    defer std.crypto.secureZero(u8, data);
    if (data.len == 0) return 0;
    if (builtin.os.tag == .windows) {
        const input = win.DATA_BLOB{ .cbData = @intCast(data.len), .pbData = data.ptr };
        var result: win.DATA_BLOB = .{ .cbData = 0, .pbData = null };
        if (win.CryptUnprotectData(&input, null, null, null, null, win.CRYPTPROTECT_UI_FORBIDDEN, &result) != 0) {
            defer _ = win.LocalFree(result.pbData);
            const plain = (result.pbData orelse return 0)[0..result.cbData];
            defer std.crypto.secureZero(u8, plain);
            if (plain.len > out.len) return 0;
            @memcpy(out[0..plain.len], plain);
            return plain.len;
        }
        // Legacy cleartext only. A corrupt or foreign DPAPI blob must fail closed.
        const plain = std.mem.trim(u8, data, " \r\n\t");
        if (plain.len == 0 or plain.len > out.len) return 0;
        for (plain) |b| if (b < 0x20 or b > 0x7e) return 0;
        if (!saveAt(io, gpa, p, plain)) {
            log.err("secrets: could not protect the old key. Original left intact.", .{});
            return 0;
        }
        @memcpy(out[0..plain.len], plain);
        return plain.len;
    }
    const trimmed = std.mem.trim(u8, data, " \r\n\t");
    if (trimmed.len > out.len) return 0;
    @memcpy(out[0..trimmed.len], trimmed);
    return trimmed.len;
}

test "privacy: Windows protects both new and legacy PATs and rejects a damaged blob" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "zig-test-pat-protection";
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};
    const p = dir ++ "/" ++ PAT_WIN;
    const marker = "fictional-pat-unit-test";
    var buf: [128]u8 = undefined;
    for ([_]bool{ false, true }) |legacy| {
        if (legacy) try cwd.writeFile(io, .{ .sub_path = p, .data = marker }) else try std.testing.expect(savePat(io, gpa, dir, marker));
        try std.testing.expectEqualStrings(marker, buf[0..loadPat(io, gpa, dir, &buf)]);
        const saved = try cwd.readFileAlloc(io, p, gpa, .limited(16384));
        defer gpa.free(saved);
        try std.testing.expect(std.mem.indexOf(u8, saved, marker) == null);
        saved[saved.len - 1] ^= 1;
        try cwd.writeFile(io, .{ .sub_path = p, .data = saved });
        try std.testing.expectEqual(@as(usize, 0), loadPat(io, gpa, dir, &buf));
    }
}

test "secrets round-trip (native store)" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = "zig-secrets-tmp";
    _ = Io.Dir.cwd().createDirPathStatus(io, dir, .default_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.testing.expect(save(io, std.testing.allocator, dir, "sk-test-1234"));
    var buf: [64]u8 = undefined;
    const n = load(io, std.testing.allocator, dir, &buf);
    try std.testing.expectEqualStrings("sk-test-1234", buf[0..n]);
    // empty key removes the secret
    try std.testing.expect(save(io, std.testing.allocator, dir, ""));
    try std.testing.expectEqual(@as(usize, 0), load(io, std.testing.allocator, dir, &buf));
}

test "per-provider keys stay separate; legacy migrates to the current provider only" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = std.testing.allocator;
    const dir = "zig-secrets-pp-tmp";
    _ = Io.Dir.cwd().createDirPathStatus(io, dir, .default_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var buf: [64]u8 = undefined;

    // two providers, two distinct keys — neither clobbers the other
    try std.testing.expect(saveFor(io, gpa, dir, "deepseek", "sk-deep"));
    try std.testing.expect(saveFor(io, gpa, dir, "openai", "sk-open"));
    try std.testing.expectEqualStrings("sk-deep", buf[0..loadFor(io, gpa, dir, "deepseek", &buf)]);
    try std.testing.expectEqualStrings("sk-open", buf[0..loadFor(io, gpa, dir, "openai", &buf)]);
    // a provider never given a key reads empty (no cross-provider leak)
    try std.testing.expectEqual(@as(usize, 0), loadFor(io, gpa, dir, "anthropic", &buf));

    // legacy: a single global key migrates to the CURRENT provider and is then gone; others stay empty
    const dir2 = "zig-secrets-mig-tmp";
    _ = Io.Dir.cwd().createDirPathStatus(io, dir2, .default_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir2) catch {};
    try std.testing.expect(save(io, gpa, dir2, "sk-legacy"));
    try std.testing.expectEqual(@as(usize, 9), migrateLegacy(io, gpa, dir2, "deepseek", &buf));
    try std.testing.expectEqualStrings("sk-legacy", buf[0..loadFor(io, gpa, dir2, "deepseek", &buf)]);
    try std.testing.expectEqual(@as(usize, 0), load(io, gpa, dir2, &buf)); // legacy file consumed
    try std.testing.expectEqual(@as(usize, 0), migrateLegacy(io, gpa, dir2, "openai", &buf)); // nothing left to migrate
}
