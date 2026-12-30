//! A child process run under a bound that holds on every platform, with both of its streams kept.
//!
//! WHY NOT std.process.run's `.timeout`. On Windows it is no bound for a child that prints nothing. run's
//! MultiReader.fill returns error.Timeout on time, but run's deferred `multi_reader.deinit()` runs BEFORE its
//! deferred `child.kill()`, and Io.Threaded's Windows batchCancel waits for an APC (an INFINITE alertable
//! NtDelayExecution) BEFORE it cancels the pending pipe reads. A child that still holds its pipes and prints
//! nothing delivers no APC, so deinit waits for it to exit on its own, and only then is it killed. Measured
//! 2026-10-14 on Zig 0.16: a 1 s `.timeout` on a silent `cmd /C "ping -n 6 127.0.0.1 >NUL"` came back after
//! 5099 ms, while a child printing a line a second came back on time, each line delivering an APC. And a
//! `.duration` timeout restarts at every fill, so even where it works it bounds the silence between reads, not
//! the run: a child that prints steadily is never cut at all. Its output limits hang outright: past stdout_limit
//! run returns StreamTooLong with stdout's next read only queued (Batch.addAt issues it at the next await), so
//! deinit waits on stderr's read alone; with stderr silent nothing ever arrives, and the child blocks forever on
//! its full stdout pipe (measured: a looping `echo` sat there 8 minutes until killed by hand).
//!
//! So run() reads both pipes itself under ONE deadline for the whole run. At it, or past an output limit, the
//! child is killed with everything it started (killTree), and on Windows our own pending reads are cancelled
//! (CancelIoEx) BEFORE the reader's deinit, so its batch cancel finds the APCs it waits for. POSIX's batch
//! cancel only frees poll storage; the tree kill is what it gains.
//!
//! EOF on both pipes does not imply process exit. The same clock covers the final wait.
//!
//! TWO COPIES, ONE FILE: src/worker/bounded.zig and desk/src/bounded.zig are identical, header included (scripts/
//! check.ps1 -Scan [twins]). The desk is compiled into `veil` as a module of its own, and a source file may belong to
//! exactly one module, so it cannot import this one; so the file imports nothing but std and builtin, in either
//! package.
const std = @import("std");
const builtin = @import("builtin");

const win = builtin.os.tag == .windows;

extern "kernel32" fn GetProcessId(hProcess: *anyopaque) callconv(.winapi) u32; // Child.Id is a HANDLE; taskkill wants the pid
extern "kernel32" fn CancelIoEx(hFile: *anyopaque, lpOverlapped: ?*anyopaque) callconv(.winapi) i32;

/// TEST SEAM: `cap_ms` caps every bound, so a test can drive a caller whose real bound is minutes (the 240 s
/// declared checks) to its cut in a second.
pub const seam = if (builtin.is_test) struct {
    pub var cap_ms: ?u64 = null;
} else struct {};

pub const Options = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    /// The child's whole environment; null = this process's own, as std.process.run.
    environ_map: ?*const std.process.Environ.Map = null,
    /// The bound: the whole run, spawn to exit, in milliseconds. Output never extends it.
    bound_ms: u64,
    /// Optional early stop, including for a silent download during app shutdown.
    stop: ?*const std.atomic.Value(bool) = null,
    stop_check: ?StopCheck = null,
    /// A launcher can report its own timeout before this outer deadline.
    /// The trailer is removed from stderr and only the owned tree is ended.
    cut_trailer: ?[]const u8 = null,
    /// stdout past this many bytes ends the run as `.overflow` (std.process.run's stdout_limit, whose
    /// StreamTooLong also ended it), unless `head_tail`.
    stdout_limit: usize,
    /// The same for stderr, unless `stderr_tail` or `head_tail`.
    stderr_limit: usize,
    /// Keep only stderr's TAIL instead, so it never ends the run: past 4x stderr_limit it is cut back to its last
    /// stderr_limit bytes. For a caller that shows stderr only as a tail, where a progress bar must not grow it
    /// unbounded.
    stderr_tail: bool = false,
    /// Keep the HEAD and TAIL of both streams instead, so neither ever ends the run: past its limit a stream's first
    /// `limit` bytes are set aside and the rest is cut back as stderr_tail's is. What a stream kept is its first and
    /// last `limit` bytes with one line between them naming how many bytes were not kept (all of it, when it printed
    /// no more than 2x its limit). For a caller that scores a run by its exit code however much it printed, and reads
    /// both ends of its output: a compiler's first error is at the top, a test runner's summary at the bottom.
    /// Overrides stderr_tail.
    head_tail: bool = false,
    /// Bytes for the child's stdin, written whole and then closed before anything is read; null = no stdin
    /// (`.ignore`), as std.process.run. They must fit the pipe with no reader (STDIN_MAX: llm.KEY_CFG_MAX says
    /// why), or the write waits on a child that is not reading and the bound is no bound; longer, run() spawns
    /// nothing and ends `.unread` with error.StdinTooLarge. A child that is gone before it takes them ends the run
    /// as `.unread` with error.StdinRefused.
    stdin: ?[]const u8 = null,
};

/// The most Options.stdin may hold: what fits the pipe with no reader (4096 bytes, llm.KEY_CFG_MAX).
pub const STDIN_MAX: usize = 4096;

/// How a run ended. `.killed` = still running at the bound; `.overflow` = printed past a limit (never under
/// `head_tail`); `.unread` = its output could not be read, its exit not collected, or it refused its stdin;
/// `.unstarted` = the spawn failed. `.killed`, `.overflow` and `.unread` were killed with everything they started,
/// save an `.unread` for stdin past STDIN_MAX, which never started.
pub const End = enum { exited, signal, killed, overflow, unread, unstarted };

pub const Result = struct {
    end: End = .unstarted,
    /// The exit code, when `end == .exited`.
    code: u32 = 0,
    canceled: bool = false,
    /// What it printed, up to its end. Both gpa-owned (possibly empty); deinit frees them.
    stdout: []u8 = &.{},
    stderr: []u8 = &.{},
    /// The error behind `.unstarted` (the spawn's own, so deps.isSpawnMissing can tell a missing program from one
    /// that failed) or `.unread`.
    err: ?anyerror = null,

    pub fn deinit(r: *Result, gpa: std.mem.Allocator) void {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
    pub fn ok(r: *const Result) bool {
        return r.end == .exited and r.code == 0;
    }
    /// The exit code when the child exited on its own; null for any other end.
    pub fn exited(r: *const Result) ?u32 {
        return if (r.end == .exited) r.code else null;
    }
    /// The child ran to its own end, exit or signal: exactly the runs std.process.run returned a RunResult for.
    pub fn finished(r: *const Result) bool {
        return r.end == .exited or r.end == .signal;
    }
    pub fn why(r: *const Result) []const u8 {
        return if (r.err) |e| @errorName(e) else "";
    }
};

/// One stream kept as its head and tail (Options.head_tail).
const Ends = struct {
    /// Its first `limit` bytes, gpa-owned, set aside once it passed its limit. Empty before that, and also after
    /// should that copy fail, when the stream is kept as a plain tail.
    head: []u8 = &.{},
    taken: bool = false,
    /// Bytes tossed from the reader after the head.
    dropped: usize = 0,

    /// After each fill: past `limit`, set the head aside once, then cut what follows it back to its last `limit`
    /// bytes whenever it passes 4x that, as stderr_tail does.
    fn trim(e: *Ends, gpa: std.mem.Allocator, rd: *std.Io.Reader, limit: usize) void {
        if (rd.buffered().len <= limit) return;
        if (!e.taken) {
            e.taken = true;
            if (gpa.dupe(u8, rd.buffered()[0..limit])) |h| {
                e.head = h;
                rd.toss(limit);
            } else |_| {}
        }
        const n = rd.buffered().len;
        if (n > 4 *| limit) {
            rd.toss(n - limit);
            e.dropped += n - limit;
        }
    }

    /// What the stream kept, gpa-owned: the head, a line naming how many bytes were not kept, and the last `limit`
    /// bytes of `rest` (what the reader still holds); the head and `rest` whole when nothing was dropped. Each side
    /// of the cut is cut back to whole lines where a line ends within 512 bytes of it, so a caller reading lines
    /// (checkDiag, errorHeaders) never meets half of one there.
    fn join(e: *const Ends, gpa: std.mem.Allocator, rest: []const u8, limit: usize) []u8 {
        if (e.head.len == 0) return gpa.dupe(u8, rest) catch &.{};
        const tail = rest[rest.len -| limit..];
        if (e.dropped == 0 and tail.len == rest.len) return std.mem.concat(gpa, u8, &.{ e.head, rest }) catch &.{};
        const hs = e.head.len -| 512;
        const h = if (std.mem.lastIndexOfScalar(u8, e.head[hs..], '\n')) |i| e.head[0 .. hs + i + 1] else e.head;
        const t = if (std.mem.indexOfScalar(u8, tail[0..@min(tail.len, 512)], '\n')) |i| tail[i + 1 ..] else tail;
        const not_kept = e.head.len + e.dropped + rest.len - h.len - t.len;
        var mb: [64]u8 = undefined;
        const mark = std.fmt.bufPrint(&mb, "[... {d} bytes not kept ...]\n", .{not_kept}) catch "";
        const nl: []const u8 = if (h.len > 0 and h[h.len - 1] != '\n') "\n" else "";
        return std.mem.concat(gpa, u8, &.{ h, nl, mark, t }) catch &.{};
    }
};

// A separate owner for each invocation. Never use the app's job or a process
// name: another chat may be running the same executable at the same time.
const Native = if (win) struct {
    const Handle = *anyopaque;
    const Limits = extern struct {
        process_time: i64,
        job_time: i64,
        flags: u32,
        min_ws: usize,
        max_ws: usize,
        active: u32,
        affinity: usize,
        priority: u32,
        scheduling: u32,
    };
    const Extended = extern struct { basic: Limits, counters: [6]u64, memory: [4]usize };
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?Handle;
    extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) i32;
    extern "kernel32" fn SetInformationJobObject(Handle, c_int, *const Extended, u32) callconv(.winapi) i32;
    extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
    extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;
    extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
    fn setKillOnClose(job: Handle, armed: bool) bool {
        var limits = std.mem.zeroes(Extended);
        limits.basic.flags = if (armed) 0x2000 else 0;
        return SetInformationJobObject(job, 9, &limits, @sizeOf(Extended)) != 0;
    }
} else struct {};

pub const Tree = struct {
    job: ?*anyopaque = null,

    /// Don't let a fast launcher create its descendants before it joins its job.
    /// A restrictive enclosing Windows job can forbid nesting. In that case keep
    /// the original direct-child/tree fallback, never touch the enclosing job.
    pub fn spawn(tree: *Tree, io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
        var opts = options;
        if (!win) {
            opts.pgid = 0;
            return std.process.spawn(io, opts);
        }
        opts.start_suspended = true;
        var child = try std.process.spawn(io, opts);
        errdefer child.kill(io);
        if (Native.CreateJobObjectW(null, null)) |job| {
            if (Native.setKillOnClose(job, true) and Native.AssignProcessToJobObject(job, child.id.?) != 0) {
                tree.job = job;
            } else {
                _ = Native.CloseHandle(job);
            }
        }
        errdefer tree.release();
        if (Native.ResumeThread(child.thread_handle) == 0xffffffff) return error.ResumeFailed;
        return child;
    }

    /// Successful commands may intentionally launch a service with redirected
    /// output. Disarm on normal return; a crashing owner never runs this defer.
    pub fn release(tree: *Tree) void {
        if (win) if (tree.job) |job| {
            _ = Native.setKillOnClose(job, false);
            _ = Native.CloseHandle(job);
            tree.job = null;
        };
    }

    /// A delegated executor can itself start a bounded command in a new group.
    /// Collect those groups while their ancestry is still intact. Only signal
    /// groups rooted below this unreaped executor, never a shared parent group.
    pub fn stopTool(tree: *Tree, gpa: std.mem.Allocator, io: std.Io, child: *std.process.Child) void {
        if (!win and child.id != null) {
            var below: std.ArrayListUnmanaged(i32) = .empty;
            defer below.deinit(gpa);
            startedBy(gpa, io, child, &below);
            for (below.items) |pid| if (pid > 1) {
                std.posix.kill(-pid, .KILL) catch {};
            };
        }
        tree.stop(io, child);
    }

    pub fn stop(tree: *Tree, io: std.Io, child: *std.process.Child) void {
        tree.abort(io, child);
        child.kill(io);
    }

    /// Called before reaping. An unreaped group leader pins its PID on Unix.
    pub fn abort(tree: *Tree, io: std.Io, child: *const std.process.Child) void {
        if (win) if (tree.job) |job| {
            _ = Native.TerminateJobObject(job, 1);
            _ = Native.CloseHandle(job);
            tree.job = null;
            return;
        };
        killTree(io, child);
    }
};

/// macOS and Linux: the processes started below `child`, at any depth. Read before the kill: a process whose parent
/// is gone belongs to init, and nothing says any more where it came from. Windows ends a whole tree by itself.
fn startedBy(gpa: std.mem.Allocator, io: std.Io, child: *const std.process.Child, into: *std.ArrayListUnmanaged(i32)) void {
    if (builtin.os.tag == .windows) return;
    const root: i32 = @intCast(child.id orelse return);
    const Row = struct { pid: i32, parent: i32 };
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    defer rows.deinit(gpa);
    if (builtin.os.tag == .linux) {
        var dir = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            var nb: [40]u8 = undefined;
            const path = std.fmt.bufPrint(&nb, "{d}/stat", .{pid}) catch continue;
            // Read as a stream: these files say they are 0 bytes long, and a whole-file read believes it.
            const file = dir.openFile(io, path, .{}) catch continue; // it ended meanwhile
            defer file.close(io);
            var text: [1024]u8 = undefined;
            var into_text = [_][]u8{&text};
            const n = file.readStreaming(io, &into_text) catch continue;
            rows.append(gpa, .{ .pid = pid, .parent = parentIn(text[0..n]) orelse continue }) catch return;
        }
    } else {
        var r = run(gpa, io, .{ .argv = &.{ "/bin/ps", "-A", "-o", "pid=", "-o", "ppid=" }, .bound_ms = 5_000, .stdout_limit = 1 << 20, .stderr_limit = 4096 });
        defer r.deinit(gpa);
        var lines = std.mem.splitScalar(u8, r.stdout, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const pid = std.fmt.parseInt(i32, words.next() orelse continue, 10) catch continue;
            const parent = std.fmt.parseInt(i32, words.next() orelse continue, 10) catch continue;
            rows.append(gpa, .{ .pid = pid, .parent = parent }) catch return;
        }
    }
    // One pass for each level: a process joins when its parent is the root or already in.
    var grew = true;
    while (grew) {
        grew = false;
        for (rows.items) |row| {
            if (row.pid == root or std.mem.indexOfScalar(i32, into.items, row.pid) != null) continue;
            if (row.parent != root and std.mem.indexOfScalar(i32, into.items, row.parent) == null) continue;
            into.append(gpa, row.pid) catch return;
            grew = true;
        }
    }
}

/// The parent's id in a /proc/<pid>/stat line: "<pid> (<name>) <state> <parent> ...". The name may hold anything.
fn parentIn(stat: []const u8) ?i32 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var words = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    _ = words.next() orelse return null;
    return std.fmt.parseInt(i32, words.next() orelse return null, 10) catch null;
}

test "a process's parent is read past a name with spaces and brackets in it" {
    try std.testing.expectEqual(@as(?i32, 7), parentIn("42 (a) b) S 7 42 42 0"));
    try std.testing.expectEqual(@as(?i32, null), parentIn("42"));
}

test "what a process started is found while it runs, whatever group it is in" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // taskkill walks the tree there
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "sh -c 'sleep 5; true'; true" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    defer child.kill(io);
    defer killTree(io, &child);
    var below: std.ArrayListUnmanaged(i32) = .empty;
    defer below.deinit(gpa);
    var tries: u32 = 0;
    while (tries < 40 and below.items.len < 2) : (tries += 1) {
        io.sleep(.{ .nanoseconds = 50 * std.time.ns_per_ms }, .awake) catch {};
        below.clearRetainingCapacity();
        startedBy(gpa, io, &child, &below);
    }
    try std.testing.expectEqual(@as(usize, 2), below.items.len); // the inner shell and its sleep
}

const Darwin = if (builtin.os.tag == .macos) struct {
    extern "c" fn waitid(kind: c_int, id: u32, info: *std.c.siginfo_t, flags: c_int) c_int;
} else struct {};

/// Poll without reaping. Keep ownership through the final cleanup decision even
/// if a grandchild holds a pipe open or the leader closes both streams early.
pub fn exited(child: *const std.process.Child) !bool {
    const id = child.id orelse return true;
    switch (builtin.os.tag) {
        .windows => return switch (Native.WaitForSingleObject(id, 0)) {
            0 => true,
            258 => false,
            else => error.WaitFailed,
        },
        .linux => {
            const linux = std.os.linux;
            var info = std.mem.zeroes(linux.siginfo_t);
            switch (linux.errno(linux.waitid(.PID, id, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null))) {
                .SUCCESS => return info.fields.common.first.piduid.pid == id,
                .INTR => return false,
                else => return error.WaitFailed,
            }
        },
        .macos => {
            var info = std.mem.zeroes(std.c.siginfo_t);
            // Darwin P_PID, WEXITED | WNOHANG | WNOWAIT.
            switch (std.posix.errno(Darwin.waitid(1, @intCast(id), &info, 4 | 1 | 0x20))) {
                .SUCCESS => return info.pid == id,
                .INTR => return false,
                else => return error.WaitFailed,
            }
        },
        else => @compileError("provide a non-reaping wait for this target"),
    }
}

/// Chat workers can have a pending thread alert. On Windows Io.sleep can
/// consume that alert and panic on an unexpected unpark. A non-alertable
/// handle wait preserves the alert and also wakes immediately on exit.
fn pauseUntilPoll(io: std.Io, child: *const std.process.Child, ms: u32) !void {
    if (win) {
        switch (Native.WaitForSingleObject(child.id orelse return, ms)) {
            0, 258 => return,
            else => return error.WaitFailed,
        }
    }
    try io.sleep(.{ .nanoseconds = @as(i64, ms) * std.time.ns_per_ms }, .awake);
}

/// A conversation-scoped stop callback. Throttle it even on continuously
/// readable pipes because it can read the conversation's control stream.
pub const StopCheck = struct {
    ctx: *anyopaque,
    check: *const fn (*anyopaque) bool,
};

const Watch = struct {
    deadline: std.Io.Timeout,
    stop: ?*const std.atomic.Value(bool),
    check: ?StopCheck,
    next: i64 = 0,
    canceled: bool = false,

    fn left(w: *Watch, io: std.Io) i64 {
        const ms = w.deadline.toDurationFromNow(io).?.raw.toMilliseconds();
        if (ms <= 0) return 0;
        if (w.stop) |flag| if (flag.load(.acquire)) {
            w.canceled = true;
            return 0;
        };
        if (w.check) |cb| {
            if (w.next == 0 or ms <= w.next) {
                w.next = @max(1, ms - 200);
                if (cb.check(cb.ctx)) {
                    w.canceled = true;
                    return 0;
                }
            }
        }
        return ms;
    }

    fn fill(w: *Watch, mr: *std.Io.File.MultiReader, io: std.Io) !void {
        while (true) {
            const remaining = w.left(io);
            if (remaining <= 0) return error.Timeout;
            if (w.stop == null and w.check == null) return mr.fill(256, w.deadline);
            mr.fill(256, .{ .duration = .{ .raw = .fromMilliseconds(@min(remaining, 200)), .clock = .awake } }) catch |err| {
                if (err == error.Timeout) continue;
                return err;
            };
            return;
        }
    }
};

/// Run `o.argv` to its end or its bound, whichever comes first, with both streams captured. Never fails: how it
/// ended is `end`. stdin is `o.stdin` then closed, or closed from the start (`.ignore`), and no console window opens
/// on Windows.
pub fn run(gpa: std.mem.Allocator, io: std.Io, o: Options) Result {
    const bound_ms = if (builtin.is_test) @min(o.bound_ms, seam.cap_ms orelse o.bound_ms) else o.bound_ms;
    // Refused here, before the spawn, rather than left to each caller: past the pipe, feed() would wait on a child
    // that is not reading, with no deadline running yet.
    if (o.stdin) |bytes| if (bytes.len > STDIN_MAX) return .{ .end = .unread, .err = error.StdinTooLarge };
    // POSIX: its own process group, so killTree reaches what the child started. dash does not exec a nested
    // `sh -c` either: measured in WSL, killing the direct child alone left `sh -c sleep 6` and its sleep running.
    // The cost, accepted: a terminal's Ctrl-C signals only its foreground group, so it no longer reaches the child.
    var watch: Watch = .{
        .deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(@intCast(bound_ms)), .clock = .awake } }).toDeadline(io),
        .stop = o.stop,
        .check = o.stop_check,
    };
    if (watch.left(io) == 0) return .{ .end = .killed, .canceled = watch.canceled };
    var tree: Tree = .{};
    defer tree.release();
    var child = tree.spawn(io, .{
        .argv = o.argv,
        .cwd = o.cwd,
        .environ_map = o.environ_map,
        .stdin = if (o.stdin == null) .ignore else .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }) catch |e| return .{ .err = e };
    defer child.kill(io);
    if (o.stdin) |bytes| if (!feed(io, &child, bytes)) {
        tree.abort(io, &child);
        return .{ .end = .unread, .err = error.StdinRefused };
    };
    var bufs: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(gpa, io, bufs.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    const out = mr.reader(0);
    const er = mr.reader(1);
    var ends: [2]Ends = .{ .{}, .{} }; // stdout, stderr under head_tail
    defer for (ends) |e| gpa.free(e.head);
    var r: Result = .{ .end = .exited };
    while (watch.fill(&mr, io)) |_| {
        if (o.head_tail) {
            ends[0].trim(gpa, out, o.stdout_limit);
            ends[1].trim(gpa, er, o.stderr_limit);
            continue;
        }
        if (out.buffered().len > o.stdout_limit) {
            r.end = .overflow;
            break;
        }
        if (er.buffered().len > o.stderr_limit) {
            if (!o.stderr_tail) {
                r.end = .overflow;
                break;
            }
            if (er.buffered().len > 4 *| o.stderr_limit) er.toss(er.buffered().len - o.stderr_limit);
        }
    } else |e| switch (e) {
        // both streams are done; one that ended on a read error rather than EOF says so here
        error.EndOfStream => mr.checkAnyError() catch |re| {
            r.end = .unread;
            r.err = re;
        },
        error.Timeout => r.end = .killed,
        else => {
            r.end = .unread;
            r.err = e;
        },
    }
    // COPIES, never mr.toOwnedSlice. On Windows a run cut at its bound or a limit still has its overlapped pipe
    // reads pending in the kernel, aimed past the buffered bytes of these very buffers; toOwnedSlice reallocs or
    // frees them on the spot, so whatever the child printed during the tree kill below was copied by the kernel into
    // heap we no longer owned (measured: a still-printing probe's bytes turned up in released blocks under a
    // quarantine allocator). The buffers stay the MultiReader's until its deferred deinit, whose batch cancel drains
    // those reads before it frees anything.
    r.stdout = if (o.head_tail) ends[0].join(gpa, out.buffered(), o.stdout_limit) else gpa.dupe(u8, out.buffered()) catch &.{};
    r.stderr = if (o.head_tail) ends[1].join(gpa, er.buffered(), o.stderr_limit) else gpa.dupe(u8, er.buffered()) catch &.{};
    if (r.end == .exited) {
        while (true) {
            if (exited(&child) catch |err| {
                r.end = .unread;
                r.err = err;
                break;
            }) break;
            const remaining = watch.left(io);
            if (remaining == 0) {
                r.end = .killed;
                break;
            }
            pauseUntilPoll(io, &child, @intCast(@min(remaining, 20))) catch {
                r.end = .killed;
                break;
            };
        }
    }
    r.canceled = watch.canceled;
    if (r.end != .exited) {
        tree.abort(io, &child); // then the deferred child.kill reaps the direct child
        // Cancelled HERE, before the deferred deinit: its Windows batch cancel waits for an APC before it cancels
        // anything (see the file comment). The tree kill closes the pipes; cancelling our own reads covers a holder
        // that escaped it, so the bound stays a bound.
        if (win) {
            _ = CancelIoEx(child.stdout.?.handle, null);
            _ = CancelIoEx(child.stderr.?.handle, null);
        }
        return r;
    }
    if (o.cut_trailer) |trailer| {
        if (std.mem.endsWith(u8, r.stderr, trailer)) {
            tree.abort(io, &child);
            const clean: []u8 = gpa.dupe(u8, r.stderr[0 .. r.stderr.len - trailer.len]) catch &.{};
            gpa.free(r.stderr);
            r.stderr = clean;
        }
    }
    const term = child.wait(io) catch |e| {
        r.end = .unread;
        r.err = e;
        return r;
    };
    switch (term) {
        .exited => |c| r.code = c,
        else => r.end = .signal,
    }
    return r;
}

/// Write `bytes` to the child's stdin and close it. Returns at once when they fit the pipe (Options.stdin). False when
/// the child is already gone: the write fails instead of blocking (PIPE_CLOSING on Windows; EPIPE on POSIX, where
/// Io.Threaded's SIGPIPE handler turns the signal into an error). The caller's child.kill then reaps it.
pub fn feed(io: std.Io, child: *std.process.Child, bytes: []const u8) bool {
    const pipe = child.stdin orelse return false;
    child.stdin = null; // closed here, so child.kill never closes it a second time
    defer pipe.close(io);
    pipe.writeStreamingAll(io, bytes) catch return false;
    return true;
}

/// Kill `child` and everything it started; the caller still reaps `child` itself (child.kill or child.wait).
/// Windows: `taskkill /F /T` on its pid, because cmd.exe never execs, so a shell's grandchild outlives a kill of the
/// shell alone (measured 2026-10-14: a ping under cmd did), and keeps the pipes open. spawnGuarded, not
/// std.process.run, because the latter is not a bound on Windows (see the file comment): a taskkill stuck
/// mid-enumeration is terminated by handle at 10 s. POSIX: the process group the child leads (run() spawns it as a
/// group leader), then the child itself, should the group signal be refused or the child lead no group.
pub fn killTree(io: std.Io, child: *const std.process.Child) void {
    const h = child.id orelse return;
    if (win) {
        if (Native.WaitForSingleObject(h, 0) != 258) return;
        var pb: [16]u8 = undefined;
        const ps = std.fmt.bufPrint(&pb, "{d}", .{GetProcessId(h)}) catch return;
        _ = spawnGuarded(io, &.{ "taskkill", "/F", "/T", "/PID", ps }, 10_000);
    } else {
        std.posix.kill(-h, .KILL) catch {};
        std.posix.kill(h, .KILL) catch {};
    }
}

//// No detached thread may hold a stale copy of a handle after wait frees it.
/// Also used by the taskkill fallback, so never recursively invoke that fallback.
pub fn spawnGuarded(io: std.Io, argv: []const []const u8, deadline_ms: u32) ?anyerror {
    var tree: Tree = .{};
    defer tree.release();
    var child = tree.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true }) catch |e| return e;
    defer child.kill(io);
    const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(deadline_ms), .clock = .awake } }).toDeadline(io);
    while (true) {
        if (exited(&child) catch break) {
            _ = child.wait(io) catch {};
            return null;
        }
        const remaining = deadline.toDurationFromNow(io).?.raw.toMilliseconds();
        if (remaining <= 0) break;
        pauseUntilPoll(io, &child, @intCast(@min(remaining, 25))) catch break;
    }
    if (!win or tree.job != null) tree.abort(io, &child);
    return null;
}

/// Test-only: an Io over the REAL process environment (TESTING.md: an empty one leaves a Windows child without
/// SystemRoot/PATH), and a fresh cwd-relative scratch dir the caller defers deleting.
const Fixture = struct {
    threaded: std.Io.Threaded,

    fn init(f: *Fixture, gpa: std.mem.Allocator, root: []const u8) void {
        const environ: std.process.Environ = if (win)
            .{ .block = .global }
        else
            .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
        f.threaded = std.Io.Threaded.init(gpa, .{ .environ = environ });
        const io = f.threaded.io();
        std.Io.Dir.cwd().deleteTree(io, root) catch {};
        _ = std.Io.Dir.cwd().createDirPathStatus(io, root, .default_dir) catch {};
    }
    fn deinit(f: *Fixture, root: []const u8) void {
        std.Io.Dir.cwd().deleteTree(f.threaded.io(), root) catch {};
        f.threaded.deinit();
    }
};

/// Test-only: a shell running `script` the way the callers' rows run (cmd /C, sh -c).
fn shell(script: []const u8) [3][]const u8 {
    return if (win) .{ "cmd", "/C", script } else .{ "/bin/sh", "-c", script };
}

/// Test-only: the proof that nothing a cut run started is still alive. Windows: `held` was a file the run's
/// grandchild held open by redirect (cmd's redirect shares no delete), so it deletes only once that process is gone
/// (retried briefly while the killed tree's handles close). POSIX: `held` was a heartbeat the grandchild kept
/// growing, so its size stops changing.
pub fn expectTreeGone(io: std.Io, held: []const u8) !void {
    if (win) {
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            if (std.Io.Dir.cwd().deleteFile(io, held)) |_| return else |e| {
                if (e == error.FileNotFound or tries >= 40) return e; // FileNotFound = it never ran: no proof
                io.sleep(.{ .nanoseconds = 50 * std.time.ns_per_ms }, .awake) catch {};
            }
        }
    }
    const s1 = (try std.Io.Dir.cwd().statFile(io, held, .{})).size;
    io.sleep(.{ .nanoseconds = 500 * std.time.ns_per_ms }, .awake) catch {};
    const s2 = (try std.Io.Dir.cwd().statFile(io, held, .{})).size;
    try std.testing.expect(s1 > 0);
    try std.testing.expectEqual(s1, s2);
}

test "a child silent on its pipes is cut at the bound with everything it started, not waited out (real shell)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-silent-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    // The real work runs a level below the shell and never writes to either pipe.
    // On Windows taskkill can stop ping before cmd. An unconditional '&' lets
    // cmd write a false completion marker even when ping returned an error.
    const script = if (win)
        "ping -n 30 127.0.0.1 >" ++ root ++ "\\held.txt 2>&1 && echo natural>" ++ root ++ "\\end.txt"
    else
        "sh -c 'i=0; while [ $i -lt 300 ]; do echo x >> " ++ root ++ "/held.txt; i=$((i+1)); sleep 0.1; done'; echo natural > " ++ root ++ "/end.txt";
    const argv = shell(script);
    const start = std.Io.Timestamp.now(io, .awake);
    var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 1000, .stdout_limit = 4096, .stderr_limit = 4096 });
    defer r.deinit(gpa);
    // Check elapsed time independently of the marker, allowing for the 10 s
    // tree cleanup guard while still catching a wait for the full 30 s child.
    try std.testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 15_000);
    try std.testing.expectEqual(End.killed, r.end);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, root ++ "/end.txt", .{}));
    try expectTreeGone(io, root ++ "/held.txt");
}

test "a grandchild holding a pipe is stopped even after its launcher exits (real shell, Windows)" {
    // POSIX's batch cancel never waits on the pipes, and a background job stays in the group run() kills: no escape
    if (!win) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const root = "zig-bounded-escaped-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    // The shell exits before the deadline. Only the job still owns ping.
    const argv = shell("start /B ping -n 6 127.0.0.1 >" ++ root ++ "\\held.txt");
    var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 1000, .stdout_limit = 4096, .stderr_limit = 4096 });
    defer r.deinit(gpa);
    try std.testing.expectEqual(End.killed, r.end);
    try expectTreeGone(io, root ++ "/held.txt");
}

test "a child that keeps printing is cut at the same bound: one deadline for the whole run, not a silence timer (real shell)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-chatty-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    // A tick about every second for ~30 s. A `.duration` timeout of 3 s restarts at every tick and so never fires;
    // the run would go on to its natural end and write end.txt.
    const script = if (win)
        "(for /L %i in (1,1,30) do @(echo tick %i& ping -n 2 127.0.0.1 >NUL))& echo natural>" ++ root ++ "\\end.txt"
    else
        "i=0; while [ $i -lt 30 ]; do echo tick $i; i=$((i+1)); sleep 1; done; echo natural > " ++ root ++ "/end.txt";
    const argv = shell(script);
    var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 3000, .stdout_limit = 4096, .stderr_limit = 4096 });
    defer r.deinit(gpa);
    try std.testing.expectEqual(End.killed, r.end);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "tick 1") != null); // what it printed before the cut is kept
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, root ++ "/end.txt", .{}));
}

test "a run that ends inside its bound keeps both streams and its own exit code (real shell)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-exit-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const argv = shell(if (win) "echo out-line& echo err-line 1>&2& exit /b 3" else "echo out-line; echo err-line >&2; exit 3");
    var r = run(gpa, f.threaded.io(), .{ .argv = &argv, .bound_ms = 30_000, .stdout_limit = 4096, .stderr_limit = 4096 });
    defer r.deinit(gpa);
    try std.testing.expectEqual(End.exited, r.end);
    try std.testing.expectEqual(@as(?u32, 3), r.exited());
    try std.testing.expect(r.finished() and !r.ok());
    try std.testing.expectEqualStrings("out-line", std.mem.trim(u8, r.stdout, " \r\n"));
    try std.testing.expectEqualStrings("err-line", std.mem.trim(u8, r.stderr, " \r\n"));
}

test "stdout past its limit ends the run as an overflow, as StreamTooLong did; stderr kept as a tail never does (real shell)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-limit-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    {
        // far more than the limit, for far longer than this test: only the limit can end it this soon
        const argv = shell(if (win) "for /L %i in (1,1,200000) do @echo 0123456789" else "i=0; while [ $i -lt 200000 ]; do echo 0123456789; i=$((i+1)); done");
        var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 60_000, .stdout_limit = 1024, .stderr_limit = 1024 });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.overflow, r.end);
        try std.testing.expect(r.stdout.len > 1024 and !r.finished());
    }
    {
        // ~14 KB of stderr against a 64-byte limit, then the line that matters
        const argv = shell(if (win) "(for /L %i in (1,1,2000) do @echo e%i 1>&2)& echo LAST 1>&2" else "i=0; while [ $i -lt 2000 ]; do echo e$i >&2; i=$((i+1)); done; echo LAST >&2");
        var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 60_000, .stdout_limit = 1024, .stderr_limit = 64, .stderr_tail = true });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.exited, r.end);
        try std.testing.expect(r.stderr.len <= 4 * 64 + 4096); // a tail: at most one read past the trim point
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, r.stderr, " \r\n"), "LAST"));
    }
}

test "head_tail runs a stream to its exit however much it prints, keeps both ends, and names every byte it did not keep (real shell)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-headtail-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    const nl = if (win) "\r\n" else "\n";
    {
        // ~36 KB on each stream against 1 KB limits, far past every trim point, then the run's own exit code
        const argv = shell(if (win)
            "echo FIRST& (for /L %i in (1,1,3000) do @echo 0123456789)& echo LAST& echo EFIRST 1>&2& (for /L %i in (1,1,3000) do @echo 0123456789 1>&2)& echo ELAST 1>&2& exit /b 5"
        else
            "echo FIRST; i=0; while [ $i -lt 3000 ]; do echo 0123456789; i=$((i+1)); done; echo LAST; echo EFIRST >&2; i=0; while [ $i -lt 3000 ]; do echo 0123456789 >&2; i=$((i+1)); done; echo ELAST >&2; exit 5");
        var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 60_000, .stdout_limit = 1024, .stderr_limit = 1024, .head_tail = true });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.exited, r.end);
        try std.testing.expectEqual(@as(?u32, 5), r.exited());
        try std.testing.expect(std.mem.startsWith(u8, r.stdout, "FIRST" ++ nl) and std.mem.endsWith(u8, r.stdout, "LAST" ++ nl));
        try std.testing.expect(std.mem.startsWith(u8, r.stderr, "EFIRST") and std.mem.endsWith(u8, std.mem.trimEnd(u8, r.stderr, " \r\n"), "ELAST"));
        try std.testing.expect(r.stdout.len <= 2 * 1024 + 64 and r.stderr.len <= 2 * 1024 + 64);
        // What it kept plus what the marker line says it did not keep is exactly what the script printed, and the
        // cut fell between whole lines on both sides.
        const printed = ("FIRST" ++ nl).len + 3000 * ("0123456789" ++ nl).len + ("LAST" ++ nl).len;
        const at = std.mem.indexOf(u8, r.stdout, "\n[... ") orelse return error.NoMarker;
        const line_end = std.mem.indexOfScalarPos(u8, r.stdout, at + 1, '\n') orelse return error.NoMarker;
        const mark = r.stdout[at + 1 .. line_end + 1];
        try std.testing.expect(std.mem.endsWith(u8, mark, " bytes not kept ...]\n"));
        const num_end = std.mem.indexOfScalarPos(u8, mark, "[... ".len, ' ') orelse return error.NoMarker;
        const not_kept = try std.fmt.parseInt(usize, mark["[... ".len..num_end], 10);
        try std.testing.expectEqual(printed, r.stdout.len - mark.len + not_kept);
        try std.testing.expect(std.mem.endsWith(u8, r.stdout[0 .. at + 1], "0123456789" ++ nl));
        try std.testing.expect(std.mem.startsWith(u8, r.stdout[line_end + 1 ..], "0123456789" ++ nl));
    }
    {
        // ~1.4 KB against a 1 KB limit: the head is set aside but nothing is dropped, so what it kept is byte for byte
        // what an uncapped run of the same script keeps
        const argv = shell(if (win) "for /L %i in (1,1,125) do @echo 0123456789" else "i=0; while [ $i -lt 125 ]; do echo 0123456789; i=$((i+1)); done");
        var whole = run(gpa, io, .{ .argv = &argv, .bound_ms = 60_000, .stdout_limit = 1 << 20, .stderr_limit = 1024 });
        defer whole.deinit(gpa);
        var kept = run(gpa, io, .{ .argv = &argv, .bound_ms = 60_000, .stdout_limit = 1024, .stderr_limit = 1024, .head_tail = true });
        defer kept.deinit(gpa);
        try std.testing.expectEqual(End.exited, kept.end);
        try std.testing.expect(whole.stdout.len > 1024 and whole.stdout.len <= 2 * 1024);
        try std.testing.expectEqualStrings(whole.stdout, kept.stdout);
    }
}

test "a program that is not there reads as unstarted with the spawn's own error (deps.zig tells a missing one from a failing one by it)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-missing-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    var r = run(gpa, f.threaded.io(), .{ .argv = &.{"nl-bounded-no-such-program"}, .bound_ms = 30_000, .stdout_limit = 64, .stderr_limit = 64 });
    defer r.deinit(gpa);
    try std.testing.expectEqual(End.unstarted, r.end);
    try std.testing.expectEqual(@as(?anyerror, error.FileNotFound), r.err);
    try std.testing.expect(!r.finished() and r.exited() == null);
}

test "stdin is handed over whole and closed, so a child reading to EOF finishes; a run fed stdin is still cut past its limit (real child)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-stdin-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    const fed = "header = \"X-Fed: 1\"\nurl = \"fed-line\"\n";
    {
        // findstr and cat read to EOF: had the pipe been left open they would wait for more until the bound, and the
        // run would end `.killed`, not `.exited`
        const argv: []const []const u8 = if (win) &.{ "findstr", "/R", "." } else &.{"cat"};
        var r = run(gpa, io, .{ .argv = argv, .stdin = fed, .bound_ms = 30_000, .stdout_limit = 4096, .stderr_limit = 4096 });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.exited, r.end);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "X-Fed: 1") != null and std.mem.indexOf(u8, r.stdout, "url = \"fed-line\"") != null);
    }
    {
        // takes its stdin, then prints far past the limit for far longer than this test: only the limit ends it
        const argv = shell(if (win) "findstr /R . & for /L %i in (1,1,200000) do @echo 0123456789" else "cat; i=0; while [ $i -lt 200000 ]; do echo 0123456789; i=$((i+1)); done");
        var r = run(gpa, io, .{ .argv = &argv, .stdin = fed, .bound_ms = 60_000, .stdout_limit = 1024, .stderr_limit = 1024 });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.overflow, r.end);
        try std.testing.expect(std.mem.startsWith(u8, r.stdout, "header = \"X-Fed: 1\""));
    }
}

test "stdin past STDIN_MAX is refused before anything is spawned; exactly STDIN_MAX is handed over whole (real child)" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-stdinmax-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    const fed = try gpa.alloc(u8, STDIN_MAX + 1);
    defer gpa.free(fed);
    for (fed, 0..) |*c, i| c.* = if (i % 64 == 63) '\n' else 'x';
    {
        // the shell would leave ran.txt behind had it been started
        const argv = shell(if (win) "echo ran>" ++ root ++ "\\ran.txt" else "echo ran > " ++ root ++ "/ran.txt");
        var r = run(gpa, io, .{ .argv = &argv, .stdin = fed, .bound_ms = 30_000, .stdout_limit = 64, .stderr_limit = 64 });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.unread, r.end);
        try std.testing.expectEqual(@as(?anyerror, error.StdinTooLarge), r.err);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, root ++ "/ran.txt", .{}));
    }
    {
        const argv: []const []const u8 = if (win) &.{ "findstr", "/R", "." } else &.{"cat"};
        const whole = fed[0..STDIN_MAX];
        var r = run(gpa, io, .{ .argv = argv, .stdin = whole, .bound_ms = 30_000, .stdout_limit = 16 << 10, .stderr_limit = 4096 });
        defer r.deinit(gpa);
        try std.testing.expectEqual(End.exited, r.end);
        try std.testing.expectEqual(std.mem.count(u8, whole, "x"), std.mem.count(u8, r.stdout, "x"));
    }
}

test "a child closing both streams early still has a deadline and honors Stop" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-close-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    const argv: []const []const u8 = if (win)
        &.{ "python", "-c", "import os,time; os.close(1); os.close(2); time.sleep(6)" }
    else
        &.{ "/bin/sh", "-c", "exec 1>&- 2>&-; sleep 6" };
    const Cancel = struct {
        n: usize = 0,
        fn check(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.n += 1;
            return self.n > 2;
        }
    };
    for ([_]bool{ false, true }) |cancel| {
        var signal: Cancel = .{};
        const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        var r = run(gpa, io, .{ .argv = argv, .bound_ms = if (cancel) 5000 else 900, .stdout_limit = 64, .stderr_limit = 128, .stop_check = if (cancel) .{ .ctx = &signal, .check = Cancel.check } else null });
        defer r.deinit(gpa);
        if (win and r.end == .unstarted and r.err.? == error.FileNotFound) return error.SkipZigTest;
        try std.testing.expectEqual(End.killed, r.end);
        try std.testing.expectEqual(cancel, r.canceled);
        try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - started < 4000);
    }
}

test "a successful command may leave a redirected background job for the next call" {
    const gpa = std.testing.allocator;
    const root = "zig-bounded-service-tmp";
    var f: Fixture = undefined;
    f.init(gpa, root);
    defer f.deinit(root);
    const io = f.threaded.io();
    const argv = [_][]const u8{
        if (win) "python" else "python3", "-c",
        \\import subprocess, sys
        \\subprocess.Popen([sys.executable, "-c","import time; time.sleep(1); open('zig-bounded-service-tmp/ready','w').write('ok')"], stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    };
    var r = run(gpa, io, .{ .argv = &argv, .bound_ms = 3000, .stdout_limit = 1024, .stderr_limit = 1024 });
    if (r.end == .unstarted and r.err.? == error.FileNotFound) return error.SkipZigTest;
    defer r.deinit(gpa);
    try std.testing.expect(r.ok());
    for (0..80) |_| {
        if (std.Io.Dir.cwd().statFile(io, root ++ "/ready", .{})) |st| {
            if (st.size > 0) return;
        } else |_| {}
        io.sleep(.{ .nanoseconds = 50 * std.time.ns_per_ms }, .awake) catch {};
    }
    return error.ServiceWasInterrupted;
}
