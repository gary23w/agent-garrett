//! WATCH: what a `/loop --watch` target looks like right now, observed by the app itself with no model.
//!
//! A watched loop looks at its target before each tick and sends the tick to the model only when the target looks
//! different from the last look the model answered (loop.watchNext). This file is the looking: one bounded
//! observation of a file, a folder, the status an http(s) address answers with, a local port, or a process, reduced
//! to one number. It reads and never writes, runs nothing the user typed as a command, follows no redirect, and
//! sends nothing to the service.
//!
//! What it does NOT see: the text of a page. Two fetches of an unchanged page differ (times, counters, a challenge
//! served to anything that is not a browser), so a page's text needs a noise rule this file does not have. A watched
//! address is its status code and nothing more.

const std = @import("std");
const builtin = @import("builtin");
const bounded = @import("bounded.zig"); // curl, tasklist and pgrep under a bound that holds on Windows too

pub const Kind = enum { path, url, port, process };

/// A file whose bytes are read to tell a change from a touch. A larger one is told by its size and its time.
const FILE_READ_MAX: usize = 4 << 20;
/// The entries of a folder that are looked at. A larger folder is told by its first entries, in listing order.
const DIR_MAX: u32 = 5000;

fn clean(target: []const u8) []const u8 {
    return std.mem.trim(u8, target, " \t\r\n\"");
}

/// A path that names one place whatever the working folder is: `C:\...`, `C:/...`, `\\server\...` or `/...`.
fn fullPath(t: []const u8) bool {
    if (t.len >= 3 and std.ascii.isAlphabetic(t[0]) and t[1] == ':' and (t[2] == '\\' or t[2] == '/')) return true;
    if (t.len >= 2 and (t[0] == '/' or (t[0] == '\\' and t[1] == '\\'))) return true;
    return builtin.is_test and std.mem.startsWith(u8, t, "zig-"); // the tests' own scratch folders
}

/// What `target` names, or null for a target this file cannot look at: an http(s) address, `port:<number>`,
/// `proc:<name>`, or the full path of a file or a folder. Pure.
pub fn kindOf(target: []const u8) ?Kind {
    const t = clean(target);
    if (t.len == 0 or t.len > 400) return null;
    for (t) |ch| if (ch < ' ' or ch == 0x7f) return null;
    const is_http = std.ascii.startsWithIgnoreCase(t, "http://");
    const is_https = std.ascii.startsWithIgnoreCase(t, "https://");
    if (is_http or is_https) {
        const host = t[if (is_https) "https://".len else "http://".len..];
        // one argument to curl: no space, and a host to ask
        if (host.len == 0 or std.mem.indexOfScalar(u8, t, ' ') != null) return null;
        return .url;
    }
    if (std.ascii.startsWithIgnoreCase(t, "port:")) {
        const n = std.fmt.parseInt(u16, t["port:".len..], 10) catch return null;
        return if (n > 0) .port else null;
    }
    if (std.ascii.startsWithIgnoreCase(t, "proc:")) {
        const name = t["proc:".len..];
        if (name.len == 0 or name.len > 120) return null;
        for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_' or ch == '+' or ch == ' ')) return null;
        return .process;
    }
    return if (fullPath(t)) .path else null;
}

/// One look at `target`: a number that stays the same while the target looks the same, and is never 0. null when
/// the look itself failed (curl is missing, a folder could not be read): that is neither "changed" nor "unchanged",
/// and the caller must not count it as either. A file that is not there, a port that is closed, an address that does
/// not answer and a process that is not running ARE looks: each is a state, and leaving it is a change.
pub fn observe(gpa: std.mem.Allocator, io: std.Io, target: []const u8) ?u64 {
    const t = clean(target);
    const kind = kindOf(t) orelse return null;
    var h = std.hash.Wyhash.init(0x6c6f6f6b);
    h.update(@tagName(kind));
    const ok = switch (kind) {
        .path => observePath(gpa, io, t, &h),
        .url => observeUrl(gpa, io, t, &h),
        .port => observePort(gpa, io, t["port:".len..], &h),
        .process => observeProcess(gpa, io, t["proc:".len..], &h),
    };
    if (!ok) return null;
    const d = h.final();
    return if (d == 0) 1 else d;
}

fn observePath(gpa: std.mem.Allocator, io: std.Io, path: []const u8, h: *std.hash.Wyhash) bool {
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => {
            h.update("absent");
            return true;
        },
        else => return false,
    };
    if (st.kind == .directory) {
        var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return false;
        defer dir.close(io);
        // Summed, not chained: the order a folder lists in is the file system's business and may differ between
        // two looks at the same folder.
        var sum: u64 = 0;
        var n: u32 = 0;
        var it = dir.iterate();
        while (n < DIR_MAX) {
            const ent = (it.next(io) catch return false) orelse break;
            n += 1;
            var eh = std.hash.Wyhash.init(1);
            eh.update(ent.name);
            eh.update(@tagName(ent.kind));
            if (dir.statFile(io, ent.name, .{})) |es| {
                const size: u64 = es.size;
                const when: i64 = es.mtime.toSeconds();
                eh.update(std.mem.asBytes(&size));
                eh.update(std.mem.asBytes(&when));
            } else |_| {}
            sum +%= eh.final();
        }
        h.update("folder");
        h.update(std.mem.asBytes(&n));
        h.update(std.mem.asBytes(&sum));
        return true;
    }
    const size: u64 = st.size;
    h.update("file");
    h.update(std.mem.asBytes(&size));
    if (size <= FILE_READ_MAX) {
        // the bytes themselves: a file written again with the same content has not changed
        const data = cwd.readFileAlloc(io, path, gpa, .limited(FILE_READ_MAX + 1)) catch return false;
        defer gpa.free(data);
        h.update(data);
    } else {
        const when: i64 = st.mtime.toSeconds();
        h.update(std.mem.asBytes(&when));
    }
    return true;
}

const NULL_DEV = if (builtin.os.tag == .windows) "NUL" else "/dev/null";

/// The status an address answers with. No redirect is followed and the body is thrown away. An address that does
/// not answer is a state of its own ("no answer"); only a curl that could not be started is a failed look.
fn observeUrl(gpa: std.mem.Allocator, io: std.Io, url: []const u8, h: *std.hash.Wyhash) bool {
    const argv = [_][]const u8{ "curl", "-sS", "-g", "--proto", "=http,https", "-o", NULL_DEV, "-w", "%{http_code}", "--max-time", "10", "--connect-timeout", "8", url };
    var r = bounded.run(gpa, io, .{ .argv = &argv, .bound_ms = 15_000, .stdout_limit = 64, .stderr_limit = 1024, .stderr_tail = true });
    defer r.deinit(gpa);
    if (r.end == .unstarted) return false;
    const code = std.mem.trim(u8, r.stdout, " \r\n\t");
    h.update(if (code.len == 3 and !std.mem.eql(u8, code, "000")) code else "no answer");
    return true;
}

/// Whether something listens on a port of this PC. As poll does it: curl's exit 7 is a refused connection, and
/// anything that connected is an open port, whatever it answered.
fn observePort(gpa: std.mem.Allocator, io: std.Io, port: []const u8, h: *std.hash.Wyhash) bool {
    var ub: [48]u8 = undefined;
    const url = std.fmt.bufPrint(&ub, "http://127.0.0.1:{s}/", .{port}) catch return false;
    const argv = [_][]const u8{ "curl", "-sS", "-o", NULL_DEV, "--max-time", "3", "--connect-timeout", "3", url };
    var r = bounded.run(gpa, io, .{ .argv = &argv, .bound_ms = 8_000, .stdout_limit = 64, .stderr_limit = 1024, .stderr_tail = true });
    defer r.deinit(gpa);
    if (r.end == .unstarted) return false;
    h.update(if (r.exited() == 7) "closed" else "open");
    return true;
}

/// Whether a process of that name runs. As poll does it: tasklist by image name on Windows, pgrep -x elsewhere.
fn observeProcess(gpa: std.mem.Allocator, io: std.Io, name: []const u8, h: *std.hash.Wyhash) bool {
    var fb: [160]u8 = undefined;
    const by_name = std.fmt.bufPrint(&fb, "IMAGENAME eq {s}", .{name}) catch return false;
    const argv_win = [_][]const u8{ "tasklist", "/FI", by_name, "/NH" };
    const argv_posix = [_][]const u8{ "pgrep", "-x", name };
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &argv_win else &argv_posix;
    // tasklist prints a row per match, so a common name can pass the limit: past it rows WERE printed, which is the answer
    var r = bounded.run(gpa, io, .{ .argv = argv, .bound_ms = 15_000, .stdout_limit = 8 << 10, .stderr_limit = 4096, .stderr_tail = true });
    defer r.deinit(gpa);
    if (!r.finished() and r.end != .overflow) return false;
    const present = if (builtin.os.tag == .windows) std.ascii.indexOfIgnoreCase(r.stdout, name) != null else (r.ok() or r.end == .overflow);
    h.update(if (present) "running" else "not running");
    return true;
}

test "watch: a target is an address, a port, a process or a full path, and nothing else" {
    const tt = std.testing;
    try tt.expectEqual(@as(?Kind, .url), kindOf("https://example.com/status"));
    try tt.expectEqual(@as(?Kind, .url), kindOf(" \"http://localhost:8080/\" "));
    try tt.expectEqual(@as(?Kind, .port), kindOf("port:8080"));
    try tt.expectEqual(@as(?Kind, .process), kindOf("proc:node.exe"));
    try tt.expectEqual(@as(?Kind, .path), kindOf("C:\\work\\build.log"));
    try tt.expectEqual(@as(?Kind, .path), kindOf("C:/work/out"));
    try tt.expectEqual(@as(?Kind, .path), kindOf("/var/log/app.log"));
    try tt.expectEqual(@as(?Kind, .path), kindOf("\\\\server\\share\\file.txt"));
    // not lookable: a relative path, another scheme, a bare word, an address with a space, a port that is no port,
    // a process name that could carry a filter, and nothing at all
    try tt.expect(kindOf("build.log") == null);
    try tt.expect(kindOf("ftp://example.com/x") == null);
    try tt.expect(kindOf("file:///etc/passwd") == null);
    try tt.expect(kindOf("https://") == null);
    try tt.expect(kindOf("https://example.com/a b") == null);
    try tt.expect(kindOf("port:0") == null);
    try tt.expect(kindOf("port:99999") == null);
    try tt.expect(kindOf("proc:a\" /FI \"x") == null);
    try tt.expect(kindOf("proc:") == null);
    try tt.expect(kindOf("") == null);
    try tt.expect(kindOf("C:\\a\nb") == null);
    // a target that cannot be looked at is a failed look, never a state
    try tt.expect(observe(tt.allocator, tt.io, "build.log") == null);
}

test "watch: a file is its bytes, a folder is what it holds, and a missing file is a state of its own" {
    const tt = std.testing;
    const gpa = tt.allocator;
    const io = tt.io;
    const cwd = std.Io.Dir.cwd();
    const dir = "zig-watch-tmp";
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};
    _ = cwd.createDirPathStatus(io, dir, .default_dir) catch {};
    const file = dir ++ "/state.txt";

    // not there yet: a look, the same each time
    const absent = observe(gpa, io, file).?;
    try tt.expect(absent != 0);
    try tt.expectEqual(absent, observe(gpa, io, file).?);

    // written: a change; written again with the same bytes: no change; other bytes of the same length: a change
    try cwd.writeFile(io, .{ .sub_path = file, .data = "build 41 passed" });
    const one = observe(gpa, io, file).?;
    try tt.expect(one != absent);
    try cwd.writeFile(io, .{ .sub_path = file, .data = "build 41 passed" });
    try tt.expectEqual(one, observe(gpa, io, file).?);
    try cwd.writeFile(io, .{ .sub_path = file, .data = "build 42 passed" });
    const two = observe(gpa, io, file).?;
    try tt.expect(two != one);

    // the folder: the same while it holds the same, different once a file is added or one of its files grows
    const before = observe(gpa, io, dir).?;
    try tt.expectEqual(before, observe(gpa, io, dir).?);
    try cwd.writeFile(io, .{ .sub_path = dir ++ "/new.txt", .data = "x" });
    const added = observe(gpa, io, dir).?;
    try tt.expect(added != before);
    try cwd.writeFile(io, .{ .sub_path = dir ++ "/new.txt", .data = "xy" });
    try tt.expect(observe(gpa, io, dir).? != added);
    // a folder and a file never look alike
    try tt.expect(added != two);

    // gone again: back to the missing state
    cwd.deleteFile(io, file) catch {};
    try tt.expectEqual(absent, observe(gpa, io, file).?);
}
