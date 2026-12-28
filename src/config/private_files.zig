//! The local profile and its bearer files must not inherit a permissive Unix umask.
const std = @import("std");
const builtin = @import("builtin");

pub fn ensureDir(io: std.Io, path: []const u8) !void {
    const permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else @enumFromInt(0o700);
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, path, permissions);
    if (builtin.os.tag != .windows) {
        // Linux O_PATH directory handles cannot be used with fchmod.
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        try dir.setPermissions(io, permissions);
    }
}

pub fn restrictFile(io: std.Io, path: []const u8) !void {
    if (builtin.os.tag == .windows) return; // inherit the existing Windows profile ACL
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    try file.setPermissions(io, @enumFromInt(0o600));
}

pub fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    restrictFile(io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = bytes,
        .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else @enumFromInt(0o600) },
    });
    try restrictFile(io, path);
}

/// Flush and publish an owned staged file without replacing a destination.
/// On Linux the open inode can be linked directly, including on filesystems
/// such as WSL's DrvFS that do not support renameat2(RENAME_NOREPLACE).
/// The caller still owns the Atomic and must deinit it on every outcome.
pub fn publishAtomic(io: std.Io, out: *std.Io.File.Atomic) !void {
    try out.file.sync(io);
    if (builtin.os.tag == .linux) {
        try out.file.hardLink(io, out.dir, out.dest_sub_path, .{});
    } else {
        try out.link(io);
    }
}

test "a profile and existing secret files become private regardless of the original mode" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = "zig-private-files-tmp";
    const path = root ++ "/.desktop_key";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir);
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    try dir.setPermissions(io, @enumFromInt(0o755));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "previous local bearer" });
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    try file.setPermissions(io, @enumFromInt(0o644));
    file.close(io);

    try ensureDir(io, root);
    try writeFile(io, path, "replacement local bearer");
    const ds = try std.Io.Dir.cwd().statFile(io, root, .{});
    const fs = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(@intFromEnum(ds.permissions))) & 0o777);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@intFromEnum(fs.permissions))) & 0o777);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(100));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("replacement local bearer", bytes);

    try writeFile(io, root ++ "/admin-password.txt", "new generated password");
    const fresh = try std.Io.Dir.cwd().statFile(io, root ++ "/admin-password.txt", .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@intFromEnum(fresh.permissions))) & 0o777);
}
