//! cli/sentinel.zig: the sentinel this computer runs, from the command line. The switch, the cases and the decisions
//! are the ones the app's Settings show (config/sentinel_local.zig): every verb here calls those routes, so the app
//! and the terminal see and change one sentinel.
//!
//!   garrett sentinel                              whether it runs, in which mode, and the latest cases
//!   garrett sentinel on [--mode M] [--yes]        switch it on (fetching the program first when there is none)
//!   garrett sentinel off                          switch it off; what it paused continues
//!   garrett sentinel mode pause|report|kill
//!   garrett sentinel judge on|off                 Agent Garrett's model judges paused programs
//!   garrett sentinel cases [--all]                 the cases on the list; --all with the cleared ones
//!   garrett sentinel clear [--undo]                clear the list, or bring the cleared cases back
//!   garrett sentinel stop|release|trust|confirm|restore <case>
//!   garrett sentinel fetch                        get the sentinel program, checked against the signed list
//!
//! The sentinel runs for as long as the server does. The server is what a service manager keeps running on a
//! computer with no desktop (`garrett --server-only`), so there it watches from boot to shutdown.

const std = @import("std");
const cli = @import("../cli.zig");
const account = @import("account.zig");

const Ctx = cli.Ctx;
const out = cli.out;
const eql = std.mem.eql;

pub const ROUTE = "/api/v1/garrett/sentinel/local";
const USAGE = "usage: garrett sentinel [on | off | mode <m> | judge on|off | cases [--all] | clear [--undo] | stop|release|trust|confirm|restore <case> | fetch]\n";
/// A download of the program file is given this long by the server (sentinel_local.FETCH_S) and a little more here.
const FETCH_WAIT_S: u32 = 330;

pub const Mode = struct { id: []const u8, about: []const u8 };
// The app's own words for the three choices (desk/src/garrett.zig, local_modes).
pub const MODES = [_]Mode{
    .{ .id = "pause", .about = "The sentinel freezes the program and everything it started. It stays frozen until you end it or let it continue, or until the sentinel is turned off. Freezing is reversible." },
    .{ .id = "report", .about = "The sentinel only lists it. Nothing is paused or stopped." },
    .{ .id = "kill", .about = "The sentinel ends the program and everything it started at once. This cannot be undone: a false alarm ends a legitimate program." },
};
pub const CONSENT = "I own or manage this computer, and I authorize the sentinel to watch its running programs and connections and to act as chosen above.";
const DECISIONS = [_][]const u8{ "stop", "release", "trust", "confirm", "restore" };

pub const Case = struct {
    at: i64 = 0,
    paused: bool = false,
    ended: bool = false,
    waiting: bool = false,
    key: []const u8 = "",
    level: []const u8 = "",
    name: []const u8 = "",
    path: []const u8 = "",
    parent: []const u8 = "",
    signals: []const []const u8 = &.{},
    verdict: []const u8 = "",
    by: []const u8 = "",
    confidence: []const u8 = "",
    summary: []const u8 = "",
};
pub const Status = struct {
    ok: bool = false,
    found: bool = false,
    running: bool = false,
    want_on: bool = false,
    judge: bool = false,
    model_ready: bool = false,
    mode: []const u8 = "",
    bin: []const u8 = "",
    version: []const u8 = "",
    err: []const u8 = "",
    judge_err: []const u8 = "",
    cases: []const Case = &.{},
    total: usize = 0,
    cleared: usize = 0,
};
const Done = struct { ok: bool = false, err: []const u8 = "" };
const Fetched = struct { ok: bool = false, fetched: bool = false, version: []const u8 = "", bin: []const u8 = "", err: []const u8 = "" };

pub fn modeOf(id: []const u8) ?Mode {
    for (MODES) |m| if (eql(u8, m.id, id)) return m;
    return null;
}

fn help(text: []const u8) u8 {
    out("{s}", .{text});
    return 2;
}

/// `garrett sentinel ...`.
pub fn cmd(ctx: *Ctx, args: []const []const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const verb = if (args.len > 0) args[0] else "status";
    const rest = if (args.len > 0) args[1..] else args;
    if (eql(u8, verb, "status")) return if (rest.len == 0) show(ctx, a, ROUTE, 5) else help(USAGE);
    if (eql(u8, verb, "cases")) {
        if (rest.len == 0) return show(ctx, a, ROUTE, std.math.maxInt(usize));
        return if (rest.len == 1 and eql(u8, rest[0], "--all")) show(ctx, a, ROUTE ++ "?all=1", std.math.maxInt(usize)) else help(USAGE);
    }
    if (eql(u8, verb, "clear")) {
        if (rest.len == 0) return clear(ctx, a, false);
        return if (rest.len == 1 and eql(u8, rest[0], "--undo")) clear(ctx, a, true) else help(USAGE);
    }
    if (eql(u8, verb, "on")) return on(ctx, a, rest);
    if (eql(u8, verb, "off")) return if (rest.len == 0) off(ctx, a) else help(USAGE);
    if (eql(u8, verb, "mode")) return mode(ctx, a, rest);
    if (eql(u8, verb, "judge")) return judge(ctx, a, rest);
    if (eql(u8, verb, "fetch")) return if (rest.len == 0) fetch(ctx, a) else help(USAGE);
    for (DECISIONS) |d| if (eql(u8, verb, d)) return decide(ctx, a, d, rest);
    return help(USAGE);
}

pub fn status(ctx: *Ctx, a: std.mem.Allocator) ?Status {
    return account.ask(Status, ctx, a, "GET", ROUTE, null, true);
}

/// The note that this data folder's owner has been asked, once, whether to switch the sentinel on. The home screen
/// asks only while it is absent; answering the question anywhere (the installer, `garrett sentinel on`) keeps it.
const ASKED = ".cli-sentinel-asked";

pub fn noteAsked(ctx: *Ctx) void {
    var pb: [700]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/" ++ ASKED, .{ctx.data}) catch return;
    const note = std.Io.Dir.cwd().createFile(ctx.io, path, .{}) catch return;
    note.close(ctx.io);
}

pub fn wasAsked(ctx: *Ctx) bool {
    var pb: [700]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/" ++ ASKED, .{ctx.data}) catch return true;
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}

// ------------------------------------------------------------------------------ what it shows

/// What became of the program a case is about. The app's words for the same states (LocalSentinel.Row.state).
fn became(c: Case) []const u8 {
    if (c.waiting) return "paused, waiting for you";
    if (eql(u8, c.verdict, "stop")) return if (eql(u8, c.by, "judge")) "ended by the model" else "ended by you";
    if (eql(u8, c.verdict, "release")) return "let continue by you";
    if (eql(u8, c.verdict, "trust")) return "yours: left alone";
    if (eql(u8, c.verdict, "confirm")) return "an attack: confirmed by you";
    if (eql(u8, c.verdict, "restore")) return "put back by you";
    if (c.ended) return "ended by the sentinel";
    return if (c.paused) "paused, then let continue" else "reported";
}

/// "2026-12-27 14:02" (UTC) for a time in seconds.
fn when(buf: *[16]u8, at: i64) []const u8 {
    const secs = std.time.epoch.EpochSeconds{ .secs = @intCast(std.math.clamp(at, 0, 253402300799)) }; // to the end of year 9999
    const day = secs.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const t = secs.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ day.year, md.month.numeric(), @as(u32, md.day_index) + 1, t.getHoursIntoDay(), t.getMinutesIntoHour() }) catch "";
}

/// The first characters of a case id: enough to name it on a command line.
const SHORT = 8;

fn printCase(c: Case) void {
    var wb: [16]u8 = undefined;
    out("{s: <8}  {s}  {s: <8}  {s}: {s}\n", .{ c.key[0..@min(c.key.len, SHORT)], when(&wb, c.at), c.level, if (c.name.len > 0) c.name else "(no name)", became(c) });
    if (c.path.len > 0 or c.parent.len > 0) out("          {s}{s}{s}\n", .{ c.path, if (c.parent.len > 0) ", started by " else "", c.parent });
    if (c.signals.len > 0) {
        out("          signals:", .{});
        for (c.signals, 0..) |id, i| out("{s} {s}", .{ if (i > 0) "," else "", id });
        out("\n", .{});
    }
    if (c.summary.len > 0) out("          the model ({s} confidence): {s}\n", .{ if (c.confidence.len > 0) c.confidence else "unknown", c.summary });
}

/// The switch, the mode, the judge and the cases: every one that waits for the owner, and the newest `latest`.
fn show(ctx: *Ctx, a: std.mem.Allocator, route: []const u8, latest: usize) u8 {
    const s = account.ask(Status, ctx, a, "GET", route, null, true) orelse return 1;
    printState(ctx, s);
    var waiting: usize = 0;
    for (s.cases) |c| {
        if (c.waiting) waiting += 1;
    }
    if (s.cases.len == 0) {
        if (s.cleared > 0) {
            out("\nNo cases since you cleared the list ({d} cleared: garrett sentinel cases --all).\n", .{s.cleared});
        } else out("\nNo cases on record. That is nothing caught so far, not proof the computer is clean.\n", .{});
        return 0;
    }
    if (waiting > 0) {
        out("\nWAITING FOR YOU ({d})\n", .{waiting});
        for (s.cases) |c| {
            if (c.waiting) printCase(c);
        }
        out("End one: garrett sentinel stop <case>    Let it continue: garrett sentinel release <case>\n", .{});
    }
    var shown: usize = 0;
    for (s.cases) |c| {
        if (c.waiting) continue;
        if (shown == latest) break;
        if (shown == 0) out("\nLATEST CASES (times in UTC)\n", .{});
        printCase(c);
        shown += 1;
    }
    const others = s.cases.len - waiting;
    if (shown < others) out("and {d} more: garrett sentinel cases\n", .{others - shown});
    if (shown == others and s.total > s.cases.len) out("and {d} older ones on record\n", .{s.total - s.cases.len});
    if (s.cleared > 0) out("{d} cleared: garrett sentinel cases --all\n", .{s.cleared});
    return 0;
}

/// Clear the list, or bring the cleared cases back. Only the list changes, here and in the app: the sentinel keeps its
/// own record, and a program that waits for the owner stays listed.
fn clear(ctx: *Ctx, a: std.mem.Allocator, undo: bool) u8 {
    const before = status(ctx, a) orelse return 1;
    const done = account.ask(Done, ctx, a, "POST", ROUTE ++ "/clear", if (undo) "{\"show\":true}" else "{}", true) orelse return 1;
    if (!done.ok) {
        out("{s}\n", .{if (done.err.len > 0) done.err else "The list could not be changed."});
        return 1;
    }
    const s = status(ctx, a) orelse return 1;
    if (undo) {
        out("{d} cleared cases are back on the list.\n", .{before.cleared -| s.cleared});
        return 0;
    }
    out("Cleared {d} cases from the list. The sentinel keeps its own record: garrett sentinel cases --all\n", .{s.cleared -| before.cleared});
    if (s.total > 0) out("{d} still wait for you: garrett sentinel cases\n", .{s.total});
    return 0;
}

fn printState(ctx: *Ctx, s: Status) void {
    if (!s.found) {
        // Also a program that is here and did not answer for this app's folder: the reason below says which.
        out("sentinel   not ready on this computer\n", .{});
        if (s.err.len > 0) out("           {s}\n", .{s.err});
        out("           Get it and switch it on: garrett sentinel on\n", .{});
        return;
    }
    const state: []const u8 = if (s.running) "running" else if (s.want_on) "switched on, not running" else "off";
    out("sentinel   {s} (version {s})\n", .{ state, s.version });
    if (s.err.len > 0) out("           {s}\n", .{s.err});
    if (!s.want_on) {
        out("           Switch it on: garrett sentinel on\n", .{});
        return;
    }
    out("mode       {s}: {s}\n", .{ s.mode, if (modeOf(s.mode)) |m| m.about else "" });
    if (!s.judge) {
        out("judge      off: paused programs wait for you. Let Agent Garrett's model judge them: garrett sentinel judge on\n", .{});
    } else if (s.judge_err.len > 0) {
        out("judge      on, but: {s}\n", .{s.judge_err});
    } else if (!s.model_ready) {
        out("judge      on, but this server is in local mode, where the hosted model is not used (`garrett mode garrett`)\n", .{});
    } else if (account.signedIn(ctx) == false) {
        out("judge      on, but this computer is not signed in to Agent Garrett: garrett login\n", .{});
    } else {
        out("judge      on: Agent Garrett's model reads each paused program's case\n", .{});
    }
    out("program    {s}\n", .{s.bin});
}

// ------------------------------------------------------------------------------ the switch

/// Y or y, and nothing else, is a yes.
fn yes(line: ?[]const u8) bool {
    const l = line orelse return false;
    return eql(u8, l, "y") or eql(u8, l, "Y") or std.ascii.eqlIgnoreCase(l, "yes");
}

/// The JSON body that switches the sentinel on in `mode_id`, with the owner's consent.
fn onBody(a: std.mem.Allocator, mode_id: []const u8) ?[]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .on = true, .consent = true, .mode = mode_id }, .{}) catch null;
}

fn on(ctx: *Ctx, a: std.mem.Allocator, args: []const []const u8) u8 {
    const usage_text = "usage: garrett sentinel on [--mode pause|report|kill] [--yes]\n";
    var want_mode: []const u8 = "";
    var agreed = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cli.flagVal(args, &i, arg, "--mode")) |v| want_mode = v else if (eql(u8, arg, "--yes") or eql(u8, arg, "-y")) agreed = true else return help(usage_text);
    }
    if (want_mode.len > 0 and modeOf(want_mode) == null) return help("--mode is pause, report or kill\n");
    var s = status(ctx, a) orelse return 1;
    const m = modeOf(if (want_mode.len > 0) want_mode else s.mode) orelse MODES[0];
    noteAsked(ctx); // the question is being answered here, one way or the other
    if (!agreed) {
        if (!(std.Io.File.stdin().isTty(ctx.io) catch false)) {
            out("Switching the sentinel on needs your consent. Run this in a terminal, or add --yes to give it:\n  {s}\n", .{CONSENT});
            return 2;
        }
        out("The sentinel watches the programs running on this computer and their connections, for as long as the\n" ++
            "garrett server runs. What it does about a hostile program ({s}):\n  {s}\n\n{s}\nSwitch it on? [y/N] ", .{ m.id, m.about, CONSENT });
        var buf: [64]u8 = undefined;
        if (!yes(cli.readPrompt(ctx, &buf))) {
            out("Left as it was.\n", .{});
            return 1;
        }
    }
    if (!s.found) {
        if (fetch(ctx, a) != 0) return 1;
    }
    const body = onBody(a, m.id) orelse return 1;
    const done = account.ask(Done, ctx, a, "POST", ROUTE, body, true) orelse return 1;
    if (!done.ok) {
        out("{s}\n", .{if (done.err.len > 0) done.err else "The sentinel could not be switched on."});
        return 1;
    }
    // The server's loop starts it within a few seconds. Wait for that, or for the reason it did not start.
    var tries: usize = 0;
    while (tries < 24) : (tries += 1) {
        @import("../worker/browser/util.zig").sleepMs(500);
        s = status(ctx, a) orelse return 1;
        if (s.running or s.err.len > 0) break;
    }
    printState(ctx, s);
    if (!s.running) return 1;
    out("\nIt runs for as long as the garrett server does, and starts again with it.\n", .{});
    return 0;
}

fn off(ctx: *Ctx, a: std.mem.Allocator) u8 {
    const done = account.ask(Done, ctx, a, "POST", ROUTE, "{\"on\":false}", true) orelse return 1;
    if (!done.ok) return 1;
    out("The sentinel is off. Every program it had paused continues.\n", .{});
    return 0;
}

fn mode(ctx: *Ctx, a: std.mem.Allocator, args: []const []const u8) u8 {
    if (args.len != 1) return help("usage: garrett sentinel mode pause|report|kill\n");
    const m = modeOf(args[0]) orelse return help("usage: garrett sentinel mode pause|report|kill\n");
    const body = std.json.Stringify.valueAlloc(a, .{ .mode = m.id }, .{}) catch return 1;
    const done = account.ask(Done, ctx, a, "POST", ROUTE, body, true) orelse return 1;
    if (!done.ok) return 1;
    out("mode       {s}: {s}\n", .{ m.id, m.about });
    return 0;
}

fn judge(ctx: *Ctx, a: std.mem.Allocator, args: []const []const u8) u8 {
    const usage_text = "usage: garrett sentinel judge on|off\n";
    if (args.len != 1) return help(usage_text);
    const want = eql(u8, args[0], "on");
    if (!want and !eql(u8, args[0], "off")) return help(usage_text);
    const done = account.ask(Done, ctx, a, "POST", ROUTE, if (want) "{\"judge\":true}" else "{\"judge\":false}", true) orelse return 1;
    if (!done.ok) return 1;
    if (!want) {
        out("judge      off: case details stay on this computer, and paused programs wait for you.\n", .{});
        return 0;
    }
    out("judge      on: Agent Garrett's hosted model can read case details in chat and judge paused programs.\n" ++
        "           It ends a program only when highly confident. Otherwise the program stays paused for you.\n", .{});
    if (account.signedIn(ctx) == false) out("           This computer is not signed in to Agent Garrett yet: garrett login\n", .{});
    return 0;
}

// ------------------------------------------------------------------------------ decisions

const Named = union(enum) { case: Case, unknown, several };

/// The case a person named: its whole id, or the first characters of it (six or more) when only one case starts
/// with them. Only a case on the list is one: the agent takes a decision about an id it has never seen without
/// a word, and this command would then say a program was ended when none was.
fn caseNamed(cases: []const Case, typed: []const u8) Named {
    if (typed.len < 6 or typed.len > 32) return .unknown;
    for (typed) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return .unknown;
    var found: ?Case = null;
    for (cases) |c| {
        if (!std.mem.startsWith(u8, c.key, typed)) continue;
        if (found != null) return .several;
        found = c;
    }
    return if (found) |c| .{ .case = c } else .unknown;
}

/// Why `action` cannot be taken on this case, as a sentence; null when it can. Ending a program and letting it
/// continue are about a program that is paused now.
fn refusal(action: []const u8, c: Case) ?[]const u8 {
    if (c.waiting) return null;
    if (eql(u8, action, "stop")) return "No program is paused under that case, so there is nothing to end.\n";
    if (eql(u8, action, "release")) return "No program is paused under that case, so there is nothing to let continue.\n";
    return null;
}

fn decide(ctx: *Ctx, a: std.mem.Allocator, action: []const u8, args: []const []const u8) u8 {
    if (args.len != 1) {
        out("usage: garrett sentinel {s} <case>   (the case id, or its first characters, from `garrett sentinel cases`)\n", .{action});
        return 2;
    }
    const s = account.ask(Status, ctx, a, "GET", ROUTE ++ "?all=1", null, true) orelse return 1; // a cleared case can still be decided
    const case = switch (caseNamed(s.cases, args[0])) {
        .case => |c| c,
        .several => return help("More than one case starts with that. Give more of the id.\n"),
        .unknown => return help("No case with that id. See them: garrett sentinel cases\n"),
    };
    if (refusal(action, case)) |why| return help(why);
    const body = std.json.Stringify.valueAlloc(a, .{ .key = case.key, .action = action }, .{}) catch return 1;
    const done = account.ask(Done, ctx, a, "POST", ROUTE ++ "/decide", body, true) orelse return 1;
    if (!done.ok) {
        out("{s}\n", .{if (done.err.len > 0) done.err else "The sentinel did not take that decision."});
        return 1;
    }
    out("{s}\n", .{said(action)});
    return 0;
}

/// What a decision did, in the agent's own words for its verbs.
fn said(action: []const u8) []const u8 {
    if (eql(u8, action, "stop")) return "Ended.";
    if (eql(u8, action, "release")) return "It continues.";
    if (eql(u8, action, "trust")) return "Marked as yours: the sentinel leaves this program alone.";
    if (eql(u8, action, "confirm")) return "Confirmed as an attack: the sentinel will not leave that program running again.";
    return "Put back what was cleaned up under this case.";
}

// ------------------------------------------------------------------------------ the program file

fn fetch(ctx: *Ctx, a: std.mem.Allocator) u8 {
    out("Getting the sentinel program for this computer...\n", .{});
    const f = account.askFor(Fetched, ctx, a, "POST", ROUTE ++ "/fetch", "{}", true, FETCH_WAIT_S) orelse return 1;
    if (!f.ok) {
        out("{s}\n", .{if (f.err.len > 0) f.err else "The sentinel program could not be fetched."});
        return 1;
    }
    if (f.fetched) out("Fetched version {s}; its checksum is the one in the sentinels project's signed list.\n{s}\n", .{ f.version, f.bin }) else out("Already here: version {s}\n{s}\n", .{ f.version, f.bin });
    return 0;
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "a case is named by its id or by enough of its start to be the only one" {
    const cases = [_]Case{ .{ .key = "0123456789abcdef0123456789abcdef" }, .{ .key = "0123459999abcdef0123456789abcdef" }, .{ .key = "fedcba9876543210fedcba9876543210" } };
    try tt.expectEqualStrings("fedcba9876543210fedcba9876543210", caseNamed(&cases, "fedcba").case.key);
    try tt.expectEqualStrings("0123456789abcdef0123456789abcdef", caseNamed(&cases, "0123456").case.key);
    try tt.expectEqualStrings("0123456789abcdef0123456789abcdef", caseNamed(&cases, "0123456789abcdef0123456789abcdef").case.key);
    try tt.expect(caseNamed(&cases, "012345") == .several);
    // An id that is not on the list names no case, however well formed: a whole one included.
    for ([_][]const u8{ "", "fedcb", "aaaaaa", "a" ** 32, "FEDCBA", "fedcbz", "fedcba 9", "fedcba;x", "a" ** 33, "--help" }) |bad| try tt.expect(caseNamed(&cases, bad) == .unknown);
    try tt.expect(caseNamed(&.{}, "0123456789abcdef0123456789abcdef") == .unknown);
}

test "a program is ended or let continue only while it is paused; the other decisions fit any case" {
    const paused: Case = .{ .key = "0123456789abcdef0123456789abcdef", .paused = true, .waiting = true };
    const over: Case = .{ .key = "fedcba9876543210fedcba9876543210", .paused = true, .ended = true, .verdict = "stop", .by = "judge" };
    const reported: Case = .{ .key = "0123459999abcdef0123456789abcdef" };
    for ([_][]const u8{ "stop", "release", "trust", "confirm", "restore" }) |action| try tt.expect(refusal(action, paused) == null);
    for ([_]Case{ over, reported }) |c| {
        try tt.expect(std.mem.indexOf(u8, refusal("stop", c).?, "nothing to end") != null);
        try tt.expect(std.mem.indexOf(u8, refusal("release", c).?, "nothing to let continue") != null);
        for ([_][]const u8{ "trust", "confirm", "restore" }) |action| try tt.expect(refusal(action, c) == null);
    }
}

test "only a plain yes is consent, and the body that switches on carries it with the mode" {
    for ([_][]const u8{ "y", "Y", "yes", "YES" }) |ok| try tt.expect(yes(ok));
    for ([_][]const u8{ "", "n", "no", "yy", "ok", "y es" }) |no| try tt.expect(!yes(no));
    try tt.expect(!yes(null));
    const body = onBody(tt.allocator, "report").?;
    defer tt.allocator.free(body);
    try tt.expectEqualStrings("{\"on\":true,\"consent\":true,\"mode\":\"report\"}", body);
    try tt.expect(modeOf("pause") != null and modeOf("report") != null and modeOf("kill") != null);
    try tt.expect(modeOf("decide") == null and modeOf("") == null);
}

test "a case says what became of its program, and when" {
    try tt.expectEqualStrings("paused, waiting for you", became(.{ .waiting = true, .paused = true, .verdict = "hold", .by = "judge" }));
    try tt.expectEqualStrings("ended by the model", became(.{ .paused = true, .verdict = "stop", .by = "judge" }));
    try tt.expectEqualStrings("ended by you", became(.{ .paused = true, .verdict = "stop", .by = "owner" }));
    try tt.expectEqualStrings("let continue by you", became(.{ .paused = true, .verdict = "release", .by = "owner" }));
    try tt.expectEqualStrings("yours: left alone", became(.{ .verdict = "trust", .by = "owner" }));
    try tt.expectEqualStrings("ended by the sentinel", became(.{ .ended = true }));
    try tt.expectEqualStrings("paused, then let continue", became(.{ .paused = true }));
    try tt.expectEqualStrings("reported", became(.{}));
    var b: [16]u8 = undefined;
    try tt.expectEqualStrings("2026-12-27 14:02", when(&b, 1798380173));
    try tt.expectEqualStrings("1970-01-01 00:00", when(&b, -5));
    try tt.expectEqualStrings("2024-02-29 23:59", when(&b, 1709251199));
}
