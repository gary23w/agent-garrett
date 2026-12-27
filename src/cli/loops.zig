//! cli/loops.zig — loop mode from the command line.
//!
//!   garrett loop "<what to check or do>" [--every 5m] [--until "<condition>"] [--max N] [--for 2d] [--watch T]
//!   garrett loop status | stop | resume | now  [--conv <id>]
//!   garrett loops
//!
//! A loop is set by the `/loop` command inside a conversation, and the server sends its ticks on its own timer for
//! as long as it runs, with the terminal open or closed. These commands are that command typed for you: the first
//! opens a chat on a new conversation with the loop set in it, and stays to show the ticks; the others speak to a
//! loop that is already set. `garrett loops` lists every loop (GET /api/v1/chat/loops).
//!
//! A tick is an ordinary turn of the conversation, with the conversation's own tools: it can start swarms, open
//! sub-chats, schedule tasks and run commands. It runs on the server, in the conversation's own work folder, not in
//! the folder the command line was started from.

const std = @import("std");
const cli = @import("../cli.zig");
const account = @import("account.zig");
const chat = @import("chat.zig");

const Ctx = cli.Ctx;
const out = cli.out;
const eql = std.mem.eql;

/// One loop, as the server lists it (worker/sched.zig LoopRow). There is no key or address in it.
pub const Row = struct {
    conv: []const u8 = "",
    prompt: []const u8 = "",
    until: []const u8 = "",
    status: []const u8 = "",
    every_s: i64 = 0,
    max_runs: u32 = 0,
    runs: u32 = 0,
    next_due: i64 = 0,
    last_fire: i64 = 0,
    expires: i64 = 0,
    awaiting: bool = false,
    last_signal: []const u8 = "",
    last_note: []const u8 = "",
    watch: []const u8 = "",
    account_paused: bool = false,
    resume_tick: bool = false,

    pub fn active(r: Row) bool {
        return eql(u8, r.status, "active");
    }
};

pub const Listing = struct { ok: bool = false, now: i64 = 0, loops: []const Row = &.{}, err: []const u8 = "" };

pub fn list(ctx: *Ctx, a: std.mem.Allocator, autostart: bool) ?Listing {
    return account.ask(Listing, ctx, a, "GET", "/api/v1/chat/loops", null, autostart);
}

/// How many loops are running, of those the user set (a resume tick of the auto-loop is not one).
pub fn running(l: Listing) usize {
    var n: usize = 0;
    for (l.loops) |r| {
        if (r.active() and !r.resume_tick) n += 1;
    }
    return n;
}

/// "45s", "5m", "2h", "3d": a span in the largest unit that is at least one.
pub fn span(buf: []u8, secs: i64) []const u8 {
    const s = @max(secs, 0);
    if (s < 90) return std.fmt.bufPrint(buf, "{d}s", .{s}) catch "";
    if (s < 90 * 60) return std.fmt.bufPrint(buf, "{d}m", .{@divFloor(s + 30, 60)}) catch "";
    if (s < 36 * 3600) return std.fmt.bufPrint(buf, "{d}h", .{@divFloor(s + 1800, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "{d}d", .{@divFloor(s + 43200, 86400)}) catch "";
}

/// Where a loop stands, in a few words.
pub fn state(buf: []u8, r: Row, now: i64) []const u8 {
    if (!r.active()) {
        if (eql(u8, r.status, "done")) return "done";
        if (eql(u8, r.status, "stopped")) return "stopped";
        if (eql(u8, r.status, "budget")) return "ended: its run limit";
        if (eql(u8, r.status, "expired")) return "ended: its time limit";
        if (eql(u8, r.status, "failed")) return "ended: no answers";
        return r.status;
    }
    if (r.awaiting) return "running a tick now";
    if (r.account_paused) return "waiting for the account";
    var sb: [16]u8 = undefined;
    if (r.next_due <= now) return "next tick due";
    return std.fmt.bufPrint(buf, "next tick in {s}", .{span(&sb, r.next_due - now)}) catch "running";
}

/// The pace, in a few words.
pub fn pace(buf: []u8, r: Row) []const u8 {
    var sb: [16]u8 = undefined;
    if (r.every_s <= 0) return "paces itself";
    return std.fmt.bufPrint(buf, "every {s}", .{span(&sb, r.every_s)}) catch "";
}

fn firstLine(s: []const u8, max: usize) []const u8 {
    const line = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    var n = @min(line.len, max);
    while (n > 0 and n < line.len and (line[n] & 0xC0) == 0x80) n -= 1; // never cut inside a character
    return line[0..n];
}

/// `garrett loops`: every loop, the running ones first.
pub fn cmdLoops(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len > 0) {
        out("usage: garrett loops\n", .{});
        return 2;
    }
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const l = list(ctx, arena.allocator(), true) orelse return 1;
    if (!l.ok) {
        out("{s}\n", .{if (l.err.len > 0) l.err else "The loops could not be read."});
        return 1;
    }
    return table(l);
}

fn table(l: Listing) u8 {
    var shown: usize = 0;
    for (l.loops) |r| {
        if (!r.resume_tick) shown += 1;
    }
    if (shown == 0) {
        out("No loop is set. Start one: garrett loop \"<what to check or do>\" [--every 5m] [--until \"<condition>\"]\n", .{});
        return 0;
    }
    out("{s: <18}  {s: <24}  {s: <14}  {s: >5}  {s}\n", .{ "CONVERSATION", "STATE", "PACE", "RUNS", "TASK" });
    for ([_]bool{ true, false }) |want_active| {
        for (l.loops) |r| {
            if (r.resume_tick or r.active() != want_active) continue;
            var sb: [48]u8 = undefined;
            var pb: [32]u8 = undefined;
            out("{s: <18}  {s: <24}  {s: <14}  {d: >5}  {s}\n", .{ r.conv, state(&sb, r, l.now), pace(&pb, r), r.runs, firstLine(r.prompt, 60) });
            if (r.until.len > 0) out("{s: <18}  until {s}\n", .{ "", firstLine(r.until, 90) });
            if (r.last_note.len > 0) out("{s: <18}  last: {s}\n", .{ "", firstLine(r.last_note, 90) });
        }
    }
    out("\nWatch one: garrett chat <conversation>    Stop or resume: garrett loop stop|resume --conv <conversation>\n", .{});
    return 0;
}

const USAGE =
    \\usage: garrett loop "<what to check or do>" [--every 5m] [--until "<condition>"] [--max N] [--for 2d]
    \\                    [--watch <file, folder, address, port:N or proc:name>] [--conv <id>]
    \\       garrett loop status | stop | resume | now  [--conv <id>]
    \\       garrett loops
    \\
    \\A loop sends its task into one conversation again and again until it is done, stopped or out of time. Each
    \\tick is a turn with the conversation's own tools, so it can start swarms, open sub-chats and schedule tasks.
    \\It runs on the garrett server for as long as that runs, with this terminal open or closed.
    \\
;

/// The conversation a loop command is for: the one named, else the only loop there is (the only running one when
/// several are set). Null when it cannot be told; the reason has been printed.
fn theLoop(ctx: *Ctx, a: std.mem.Allocator, named: []const u8) ?[]const u8 {
    if (named.len > 0) return named;
    const l = list(ctx, a, true) orelse return null;
    if (!l.ok) {
        out("{s}\n", .{if (l.err.len > 0) l.err else "The loops could not be read."});
        return null;
    }
    var only: ?[]const u8 = null;
    var active_only: ?[]const u8 = null;
    var n: usize = 0;
    var n_active: usize = 0;
    for (l.loops) |r| {
        if (r.resume_tick) continue;
        n += 1;
        only = r.conv;
        if (r.active()) {
            n_active += 1;
            active_only = r.conv;
        }
    }
    if (n == 0) {
        out("No loop is set. Start one: garrett loop \"<what to check or do>\"\n", .{});
        return null;
    }
    if (n_active == 1) return active_only;
    if (n == 1) return only;
    out("More than one loop is set. Name the conversation with --conv:\n\n", .{});
    _ = table(l);
    return null;
}

/// `garrett loop ...`.
pub fn cmdLoop(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len == 0) return cmdLoops(ctx, args);
    if (eql(u8, args[0], "--help") or eql(u8, args[0], "-h") or eql(u8, args[0], "help")) {
        out("{s}", .{USAGE});
        return 0;
    }
    if (eql(u8, args[0], "list") or eql(u8, args[0], "ls")) return cmdLoops(ctx, args[1..]);
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var task: []const u8 = "";
    var conv: []const u8 = "";
    var every: []const u8 = "";
    var until: []const u8 = "";
    var most: []const u8 = "";
    var life: []const u8 = "";
    var watch: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cli.flagVal(args, &i, arg, "--conv")) |v| conv = v else if (cli.flagVal(args, &i, arg, "--every")) |v| every = v else if (cli.flagVal(args, &i, arg, "--until")) |v| until = v else if (cli.flagVal(args, &i, arg, "--max")) |v| most = v else if (cli.flagVal(args, &i, arg, "--for")) |v| life = v else if (cli.flagVal(args, &i, arg, "--watch")) |v| watch = v else if (arg.len > 0 and arg[0] != '-' and task.len == 0) {
            task = arg;
        } else {
            out("{s}", .{USAGE});
            return 2;
        }
    }
    if (task.len == 0) {
        out("{s}", .{USAGE});
        return 2;
    }

    // A word that speaks to a loop already set.
    for ([_][]const u8{ "status", "stop", "resume", "now" }) |word| {
        if (!eql(u8, task, word)) continue;
        if (every.len + until.len + most.len + life.len + watch.len > 0) {
            out("{s}", .{USAGE});
            return 2;
        }
        const target = theLoop(ctx, a, conv) orelse return 1;
        const text = std.fmt.allocPrint(a, "/loop {s}", .{word}) catch return 1;
        return cli.chatOnce(ctx, target, text);
    }

    // A new loop: the /loop command with its options, sent as the first message of a chat that stays open on it.
    var text: std.ArrayListUnmanaged(u8) = .empty;
    text.appendSlice(a, "/loop ") catch return 1;
    text.appendSlice(a, task) catch return 1;
    if (every.len > 0) text.print(a, " --every {s}", .{every}) catch return 1;
    if (watch.len > 0) text.print(a, " --watch {s}", .{watch}) catch return 1;
    if (most.len > 0) text.print(a, " --max {s}", .{most}) catch return 1;
    if (life.len > 0) text.print(a, " --for {s}", .{life}) catch return 1;
    if (until.len > 0) text.print(a, " --until {s}", .{until}) catch return 1; // last: it takes the rest of the line
    return cli.chatSay(ctx, conv, text.items);
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "a loop's state and pace are said in a few words" {
    var b: [48]u8 = undefined;
    try tt.expectEqualStrings("running a tick now", state(&b, .{ .status = "active", .awaiting = true }, 100));
    try tt.expectEqualStrings("waiting for the account", state(&b, .{ .status = "active", .account_paused = true }, 100));
    try tt.expectEqualStrings("next tick in 5m", state(&b, .{ .status = "active", .next_due = 400 }, 100));
    try tt.expectEqualStrings("next tick due", state(&b, .{ .status = "active", .next_due = 90 }, 100));
    try tt.expectEqualStrings("stopped", state(&b, .{ .status = "stopped" }, 100));
    try tt.expectEqualStrings("ended: its run limit", state(&b, .{ .status = "budget" }, 100));
    try tt.expectEqualStrings("every 5m", pace(&b, .{ .every_s = 300 }));
    try tt.expectEqualStrings("paces itself", pace(&b, .{}));
    try tt.expectEqualStrings("45s", span(&b, 45));
    try tt.expectEqualStrings("2h", span(&b, 7200));
    try tt.expectEqualStrings("3d", span(&b, 3 * 86400));
}

test "only the loops a user set count as running" {
    const rows = [_]Row{
        .{ .conv = "a", .status = "active" },
        .{ .conv = "b", .status = "stopped" },
        .{ .conv = "c", .status = "active", .resume_tick = true },
    };
    try tt.expectEqual(@as(usize, 1), running(.{ .ok = true, .loops = &rows }));
}

test "a listing parses, and a field the server adds later is ignored" {
    const body =
        \\{"ok":true,"now":1700000000,"loops":[{"conv":"c1","prompt":"check the feed","until":"","status":"active","every_s":300,"max_runs":0,"runs":4,"next_due":1700000120,"last_fire":1699999820,"expires":1700600000,"awaiting":false,"last_signal":"quiet","last_note":"nothing new","watch":"","account_paused":false,"resume_tick":false,"later":1}]}
    ;
    const p = try std.json.parseFromSlice(Listing, tt.allocator, body, .{ .ignore_unknown_fields = true });
    defer p.deinit();
    try tt.expect(p.value.ok and p.value.loops.len == 1);
    try tt.expectEqualStrings("c1", p.value.loops[0].conv);
    var b: [48]u8 = undefined;
    try tt.expectEqualStrings("next tick in 2m", state(&b, p.value.loops[0], p.value.now));
}
