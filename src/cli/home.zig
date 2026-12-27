//! cli/home.zig — the home screen: `garrett home`, and a bare `garrett` on a build with no desktop window when it
//! is started in a terminal.
//!
//! One screen that says where this computer stands (the account and what is left of it, which models answer,
//! whether the sentinel is running, the loops that are set) and leads to the work: the chat, the loops, usage and
//! billing, the sentinel, signing in and out. Every path comes back here.
//!
//! Started signed out on the hosted models, it offers the sign-in first and goes on to this screen when the
//! browser has finished. Off a terminal (`garrett home | cat`) it prints the same facts as plain lines.

const std = @import("std");
const cli = @import("../cli.zig");
const ui = @import("ui.zig");
const tty = @import("tty.zig");
const account = @import("account.zig");
const chat = @import("chat.zig");
const flows = @import("flows.zig");
const loops = @import("loops.zig");
const sentinel = @import("sentinel.zig");
const vthread = @import("../threads.zig");
const bu = @import("../worker/browser/util.zig");

const Ctx = cli.Ctx;
const Tty = tty.Tty;
const Item = tty.Item;
const List = std.ArrayListUnmanaged(u8);

/// Where this computer stands, read from the local server on a thread of its own so the screen keeps moving.
const Snap = struct {
    ctx: *Ctx,
    arena: std.heap.ArenaAllocator,
    fresh: bool = false,
    /// The first look after the screen opened: the server may have come up a moment ago.
    first: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    private: ?bool = null,
    acct: ?account.Account = null,
    guard: ?sentinel.Status = null,
    set: ?loops.Listing = null,

    fn read(s: *Snap) void {
        const a = s.arena.allocator();
        s.private = account.isPrivate(s.ctx);
        s.acct = account.peekAccount(s.ctx, a, s.fresh);
        s.guard = account.peek(sentinel.Status, s.ctx, a, "GET", sentinel.ROUTE, null, 20);
        // A sentinel left on is started by the server a few seconds after it comes up. Read too soon, the screen would
        // say it is not running and then stand there wrong.
        var tries: u32 = 0;
        while (s.first and tries < 20) : (tries += 1) {
            const g = s.guard orelse break;
            if (!g.found or !g.want_on or g.running or g.err.len > 0) break;
            bu.sleepMs(300);
            s.guard = account.peek(sentinel.Status, s.ctx, a, "GET", sentinel.ROUTE, null, 20);
        }
        s.set = account.peek(loops.Listing, s.ctx, a, "GET", "/api/v1/chat/loops", null, 20);
        s.done.store(true, .release);
    }

    fn free(s: *Snap) void {
        const gpa = s.ctx.gpa;
        s.arena.deinit();
        gpa.destroy(s);
    }

    fn signedIn(s: *const Snap) bool {
        return if (s.acct) |a| a.signed_in else false;
    }

    fn hosted(s: *const Snap) bool {
        return s.private != true;
    }
};

/// Read where things stand, with a line of moving work while the answers come. Null when the user left meanwhile.
fn look(ctx: *Ctx, t: *Tty, fresh: bool, first: bool) ?*Snap {
    const s = ctx.gpa.create(Snap) catch return null;
    s.* = .{ .ctx = ctx, .arena = std.heap.ArenaAllocator.init(ctx.gpa), .fresh = fresh, .first = first };
    if (vthread.spawn("cli-home", Snap.read, .{s})) |th| th.detach() else |_| s.read();
    const since = t.now();
    while (!s.done.load(.acquire)) {
        if (t.gone()) return null; // the thread still holds `s`: it is left to it
        while (t.key()) |k| switch (k) {
            .ctrl_c, .ctrl_d, .escape => {
                t.rest();
                return null;
            },
            else => {},
        };
        var r = t.rows();
        defer r.deinit();
        r.add("");
        t.working(&r, "Reading your account", since);
        t.draw(r.slice(), .{});
        t.nap();
    }
    t.rest();
    return s;
}

fn planLabel(a: account.Account) []const u8 {
    if (!a.active) return "no active plan";
    return if (a.plan_name.len > 0) a.plan_name else if (a.plan.len > 0) a.plan else "active";
}

const LABEL = 9; // the widest label below

fn fact(t: *Tty, r: *Tty.Rows, label: []const u8, value: []const u8, tone: ui.Tone) void {
    var row: List = .empty;
    defer row.deinit(t.ctx.gpa);
    ui.fact(t.ctx.gpa, &row, t.look, label, LABEL, value, tone);
    r.add(std.mem.trimEnd(u8, row.items, "\n"));
}

/// The facts at the top of the screen.
fn board(t: *Tty, s: *const Snap, r: *Tty.Rows) void {
    const look_ = t.look;
    const gpa = t.ctx.gpa;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dot = ui.mark(look_, .small_dot);
    r.add("");
    r.addf("  {s}{s}{s} {s}Agent Garrett{s}{s}{s}{s}{s}", .{
        ui.sgr(look_, .accent),                              ui.mark(look_, .dot),                                ui.plain(look_),
        ui.sgr(look_, .strong),                              ui.plain(look_),                                     ui.sgr(look_, .dim),
        if (cli.own_version.len > 0) "  " else "",           cli.own_version,                                     ui.plain(look_),
    });
    r.add("");
    const acct = s.acct orelse {
        fact(t, r, "account", "the garrett server did not answer. `garrett doctor` checks it.", .warn);
        r.add("");
        return;
    };
    // account
    if (!acct.signed_in) {
        fact(t, r, "account", if (s.hosted()) "not signed in" else "not signed in (private mode needs no account)", if (s.hosted()) .warn else .dim);
    } else if (!acct.known) {
        fact(t, r, "account", "signed in. Agent Garrett could not be reached just now, so the plan is not known.", .warn);
    } else {
        const who = if (acct.email.len > 0) (std.fmt.allocPrint(a, "{s} {s} {s}", .{ acct.email, dot, planLabel(acct) }) catch planLabel(acct)) else planLabel(acct);
        fact(t, r, "account", who, if (acct.active) .plain else .warn);
        // what is left
        var ub: [120]u8 = undefined;
        var sb: [160]u8 = undefined;
        if (acct.stopLine(&sb)) |why| {
            fact(t, r, "usage", why, .bad);
        } else if (acct.usageLine(&ub)) |line| {
            var mb: [80]u8 = undefined;
            const left = acct.left();
            const tone: ui.Tone = if (left) |l| (if (l.level == .low) .warn else .plain) else .plain;
            if (left) |l| if (l.limit > 0) {
                const used: u64 = @intCast(@max(l.limit - l.left, 0));
                const text = std.fmt.allocPrint(a, "{s}  {s}", .{ ui.meter(&mb, look_, used, @intCast(l.limit), 12), line }) catch line;
                fact(t, r, "usage", text, tone);
            } else fact(t, r, "usage", line, tone);
            if (left == null) fact(t, r, "usage", line, tone);
        }
        var pb: [64]u8 = undefined;
        const pack = acct.packLine(&pb);
        if (acct.wallet >= 0 or (acct.offersCredits() and pack.len > 0)) {
            var gb: [32]u8 = undefined;
            const have = if (acct.wallet >= 0) (std.fmt.allocPrint(a, "{s} bought", .{account.grouped(&gb, acct.wallet)}) catch "") else "";
            const more = if (acct.offersCredits() and pack.len > 0) (std.fmt.allocPrint(a, "{s}{s} {s}", .{ if (have.len > 0) (std.fmt.allocPrint(a, " {s} ", .{dot}) catch " ") else "", "more:", pack }) catch "") else "";
            fact(t, r, "credits", std.fmt.allocPrint(a, "{s}{s}", .{ have, more }) catch have, .plain);
        }
    }
    // models
    fact(t, r, "models", if (s.private) |on| (if (on) "private: your own models. Nothing is sent to the hosted ones." else "Agent Garrett's, on your account") else "chosen by the server", .plain);
    // sentinel
    if (s.guard) |g| {
        if (!g.found) {
            fact(t, r, "sentinel", "off: the sentinel program is not on this computer yet", .dim);
        } else if (g.running) {
            var waiting: usize = 0;
            for (g.cases) |c| {
                if (c.waiting) waiting += 1;
            }
            const text = if (waiting > 0)
                (std.fmt.allocPrint(a, "running {s} {s} mode {s} {d} program{s} waiting for you", .{ dot, g.mode, dot, waiting, if (waiting == 1) "" else "s" }) catch "running")
            else
                (std.fmt.allocPrint(a, "running {s} {s} mode", .{ dot, g.mode }) catch "running");
            fact(t, r, "sentinel", text, if (waiting > 0) .warn else .good);
        } else if (g.want_on) {
            fact(t, r, "sentinel", if (g.err.len > 0) (std.fmt.allocPrint(a, "switched on, not running: {s}", .{g.err}) catch "switched on, not running") else "switched on, not running", .warn);
        } else fact(t, r, "sentinel", "off", .dim);
    }
    // loops
    if (s.set) |l| if (l.ok) {
        const n = loops.running(l);
        var busy = false;
        for (l.loops) |row| {
            if (row.active() and row.awaiting and !row.resume_tick) busy = true;
        }
        if (n == 0) {
            fact(t, r, "loops", "none running", .dim);
        } else fact(t, r, "loops", std.fmt.allocPrint(a, "{d} running{s}", .{ n, if (busy) (std.fmt.allocPrint(a, " {s} a tick is working now", .{dot}) catch "") else "" }) catch "running", .plain);
    };
    r.add("");
}

// ------------------------------------------------------------------------------ the screens behind the menu

fn loopsScreen(ctx: *Ctx, t: *Tty) ?chatLeave {
    while (true) {
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const l = account.peek(loops.Listing, ctx, a, "GET", "/api/v1/chat/loops", null, 20) orelse {
            t.note(.warn, "The loops could not be read from the garrett server.");
            return null;
        };
        var items: std.ArrayListUnmanaged(Item) = .empty;
        var convs: std.ArrayListUnmanaged([]const u8) = .empty;
        items.append(a, .{ .label = "Start a new loop", .note = "a task Agent Garrett repeats until it is done", .hot = 'n' }) catch return null;
        for ([_]bool{ true, false }) |want_active| {
            for (l.loops) |row| {
                if (row.resume_tick or row.active() != want_active) continue;
                var sb: [48]u8 = undefined;
                var pb: [32]u8 = undefined;
                const first = row.prompt[0 .. std.mem.indexOfScalar(u8, row.prompt, '\n') orelse row.prompt.len];
                const label = ui.oneLine(a, first, 48);
                const note = std.fmt.allocPrint(a, "{s} {s} {s} {s} {d} run{s}", .{ loops.state(&sb, row, l.now), ui.mark(t.look, .small_dot), loops.pace(&pb, row), ui.mark(t.look, .small_dot), row.runs, if (row.runs == 1) "" else "s" }) catch "";
                items.append(a, .{ .label = label, .note = note }) catch return null;
                convs.append(a, row.conv) catch return null;
            }
        }
        items.append(a, .{ .label = "Back", .hot = 'b' }) catch return null;
        var head = t.rows();
        defer head.deinit();
        head.add("");
        head.addf("  {s}Loops{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
        t.para(&head, .dim, "A loop runs on the garrett server, with this screen open or closed. Each tick is a turn that can start swarms, open sub-chats and schedule tasks.");
        head.add("");
        const choice = t.pick(head.slice(), items.items, 0) orelse return null;
        if (choice == items.items.len - 1) return null;
        if (choice == 0) {
            if (newLoop(ctx, t)) |leave| return leave;
            continue;
        }
        const conv = convs.items[choice - 1];
        var one: loops.Row = .{};
        for (l.loops) |x| {
            if (std.mem.eql(u8, x.conv, conv)) one = x;
        }
        var acts: [4]Item = undefined;
        acts[0] = .{ .label = "Open it", .note = "its conversation, with the ticks as they happen", .hot = 'o' };
        acts[1] = if (one.active()) .{ .label = "Stop it", .hot = 's' } else .{ .label = "Resume it", .hot = 'r' };
        acts[2] = .{ .label = "Run a tick now", .hot = 't' };
        acts[3] = .{ .label = "Back", .hot = 'b' };
        var h2 = t.rows();
        defer h2.deinit();
        h2.add("");
        const shown = ui.oneLine(a, one.prompt, t.width() -| 4);
        h2.addf("  {s}{s}{s}", .{ ui.sgr(t.look, .title), shown, ui.plain(t.look) });
        if (one.until.len > 0) h2.addf("  {s}until {s}{s}", .{ ui.sgr(t.look, .dim), ui.oneLine(a, one.until, t.width() -| 10), ui.plain(t.look) });
        if (one.last_note.len > 0) h2.addf("  {s}last: {s}{s}", .{ ui.sgr(t.look, .dim), ui.oneLine(a, one.last_note, t.width() -| 10), ui.plain(t.look) });
        h2.add("");
        const act = t.pick(h2.slice(), &acts, 0) orelse continue;
        switch (act) {
            0 => return chat.open(ctx, t, .{ .conv = conv }, false, false),
            1 => {
                t.rest();
                _ = cli.chatOnce(ctx, conv, if (one.active()) "/loop stop" else "/loop resume");
            },
            2 => {
                t.rest();
                _ = cli.chatOnce(ctx, conv, "/loop now");
            },
            else => {},
        }
    }
}

const chatLeave = @import("session.zig").Leave;

/// Ask for a loop's task and pace, then open a chat with it set. Null when the user backed out.
fn newLoop(ctx: *Ctx, t: *Tty) ?chatLeave {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var head = t.rows();
    defer head.deinit();
    head.add("");
    head.addf("  {s}What should the loop check or do?{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
    head.add("");
    const task = t.line(head.slice(), "enter to go on, esc to go back") orelse return null;
    defer ctx.gpa.free(task);
    if (task.len == 0) return null;
    const paces = [_]Item{
        .{ .label = "Let it pace itself", .note = "it looks again sooner when things change, later when they are quiet" },
        .{ .label = "Every 5 minutes" },
        .{ .label = "Every 15 minutes" },
        .{ .label = "Every hour" },
    };
    const flags = [_][]const u8{ "", " --every 5m", " --every 15m", " --every 1h" };
    var h2 = t.rows();
    defer h2.deinit();
    h2.add("");
    h2.addf("  {s}How often?{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
    h2.add("");
    const p = t.pick(h2.slice(), &paces, 0) orelse return null;
    const text = std.fmt.allocPrint(a, "/loop {s}{s}", .{ task, flags[p] }) catch return null;
    return chat.open(ctx, t, .{ .say = text }, false, false);
}

fn billingScreen(ctx: *Ctx, t: *Tty, s: *const Snap) void {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const acct = s.acct orelse return;
    var pb: [64]u8 = undefined;
    const pack = acct.packLine(&pb);
    var items: std.ArrayListUnmanaged(Item) = .empty;
    const Act = enum { usage, credits, plan, manage, back };
    var acts: std.ArrayListUnmanaged(Act) = .empty;
    items.append(a, .{ .label = "Show my usage", .note = "the plan, what is left, and each day's requests", .hot = 'u' }) catch return;
    acts.append(a, .usage) catch return;
    if (acct.offersCredits()) {
        items.append(a, .{ .label = "Buy AI credits", .note = if (pack.len > 0) pack else "", .hot = 'c' }) catch return;
        acts.append(a, .credits) catch return;
    }
    var cb: [8]account.Plan = undefined;
    const choices = acct.choices(&cb);
    if (choices.len > 0) {
        items.append(a, .{ .label = if (acct.active) "Change plan" else "Start a plan", .hot = 'p' }) catch return;
        acts.append(a, .plan) catch return;
    }
    items.append(a, .{ .label = "Open my billing page", .note = "change plan, add features, payment details", .hot = 'm' }) catch return;
    acts.append(a, .manage) catch return;
    items.append(a, .{ .label = "Back", .hot = 'b' }) catch return;
    acts.append(a, .back) catch return;
    var head = t.rows();
    defer head.deinit();
    head.add("");
    head.addf("  {s}Usage and billing{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
    t.para(&head, .dim, "Buying opens a page in your browser. Nothing is charged or changed until you confirm there.");
    head.add("");
    const choice = t.pick(head.slice(), items.items, 0) orelse return;
    switch (acts.items[choice]) {
        .usage => {
            t.rest();
            cli.out("\n", .{});
            cli.outMargin("  ");
            _ = account.usage(ctx, &.{});
            cli.outMargin("");
        },
        .credits => {
            cli.out("\n", .{});
            _ = flows.billing(ctx, t, "credits", "");
        },
        .manage => {
            cli.out("\n", .{});
            _ = flows.billing(ctx, t, "manage", "");
        },
        .plan => {
            var plans: std.ArrayListUnmanaged(Item) = .empty;
            for (choices) |p| {
                const note = if (p.daily > 0)
                    (std.fmt.allocPrint(a, "CAD {d}.{d:0>2} a month {s} {d} requests a day", .{ @divTrunc(@max(p.cents, 0), 100), @as(u64, @intCast(@mod(@max(p.cents, 0), 100))), ui.mark(t.look, .small_dot), p.daily }) catch "")
                else
                    (std.fmt.allocPrint(a, "CAD {d}.{d:0>2} a month", .{ @divTrunc(@max(p.cents, 0), 100), @as(u64, @intCast(@mod(@max(p.cents, 0), 100))) }) catch "");
                plans.append(a, .{ .label = p.name, .note = note }) catch return;
            }
            plans.append(a, .{ .label = "Back", .hot = 'b' }) catch return;
            var h2 = t.rows();
            defer h2.deinit();
            h2.add("");
            h2.addf("  {s}Plans{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
            h2.add("");
            const picked = t.pick(h2.slice(), plans.items, 0) orelse return;
            if (picked >= choices.len) return;
            cli.out("\n", .{});
            _ = flows.billing(ctx, t, "plan", choices[picked].id);
        },
        .back => {},
    }
}

fn sentinelScreen(ctx: *Ctx, t: *Tty, s: *const Snap) void {
    t.rest();
    cli.out("\n", .{});
    cli.outMargin("  ");
    _ = sentinel.cmd(ctx, &.{});
    cli.outMargin("");
    const g = s.guard orelse return;
    var items: [4]Item = undefined;
    var n: usize = 0;
    const Act = enum { on, off, mode, back };
    var acts: [4]Act = undefined;
    if (g.want_on) {
        items[n] = .{ .label = "Switch it off", .note = "every program it paused continues", .hot = 'o' };
        acts[n] = .off;
        n += 1;
        items[n] = .{ .label = "Change what it does", .note = "pause, report or end a hostile program", .hot = 'c' };
        acts[n] = .mode;
        n += 1;
    } else {
        items[n] = .{ .label = "Switch it on", .note = "asks for your consent first", .hot = 'o' };
        acts[n] = .on;
        n += 1;
    }
    items[n] = .{ .label = "Back", .hot = 'b' };
    acts[n] = .back;
    n += 1;
    const head = [_][]const u8{""};
    const choice = t.pick(&head, items[0..n], n - 1) orelse return;
    switch (acts[choice]) {
        .off => {
            t.rest();
            cli.outMargin("  ");
            _ = sentinel.cmd(ctx, &.{"off"});
            cli.outMargin("");
        },
        .on, .mode => {
            var modes: [sentinel.MODES.len]Item = undefined;
            for (sentinel.MODES, 0..) |m, i| modes[i] = .{ .label = m.id, .note = m.about };
            var h2 = t.rows();
            defer h2.deinit();
            h2.add("");
            h2.addf("  {s}What it does about a hostile program{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
            h2.add("");
            var start: usize = 0;
            for (sentinel.MODES, 0..) |m, i| {
                if (std.mem.eql(u8, m.id, g.mode)) start = i;
            }
            const picked = t.pick(h2.slice(), &modes, start) orelse return;
            if (acts[choice] == .on) {
                _ = flows.sentinelOn(ctx, t, sentinel.MODES[picked].id);
            } else {
                t.rest();
                cli.outMargin("  ");
                _ = sentinel.cmd(ctx, &.{ "mode", sentinel.MODES[picked].id });
                cli.outMargin("");
            }
        },
        .back => {},
    }
}

// ------------------------------------------------------------------------------ the home screen itself

/// The same facts as plain lines, for a pipe or a script.
fn plainFacts(ctx: *Ctx) u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const acct = account.readAccount(ctx, a, false, true) orelse return 1;
    const private = account.isPrivate(ctx);
    if (!acct.signed_in) {
        cli.out("account    not signed in (`garrett login`)\n", .{});
    } else if (!acct.known) {
        cli.out("account    signed in; Agent Garrett could not be reached just now\n", .{});
    } else {
        var ub: [120]u8 = undefined;
        var sb: [160]u8 = undefined;
        cli.out("account    {s}{s}{s}\n", .{ acct.email, if (acct.email.len > 0) ", " else "", planLabel(acct) });
        if (acct.stopLine(&sb)) |why| cli.out("usage      {s}\n", .{why}) else if (acct.usageLine(&ub)) |line| cli.out("usage      {s}\n", .{line});
    }
    cli.out("models     {s}\n", .{if (private) |on| (if (on) "private: your own models" else "Agent Garrett's, on your account") else "chosen by the server"});
    if (account.peek(sentinel.Status, ctx, a, "GET", sentinel.ROUTE, null, 20)) |g| {
        cli.out("sentinel   {s}\n", .{if (!g.found) "off: not on this computer yet" else if (g.running) "running" else if (g.want_on) "switched on, not running" else "off"});
    }
    if (account.peek(loops.Listing, ctx, a, "GET", "/api/v1/chat/loops", null, 20)) |l| {
        if (l.ok) cli.out("loops      {d} running\n", .{loops.running(l)});
    }
    cli.out("\nChat: garrett chat    Loops: garrett loops    Usage: garrett usage    Everything: garrett help\n", .{});
    return 0;
}

/// `garrett home`.
pub fn cmd(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len > 0) {
        cli.out("usage: garrett home\n", .{});
        return 2;
    }
    var t = Tty.open(ctx) orelse return plainFacts(ctx);
    defer t.close();
    if (!flows.server(ctx, &t)) {
        t.close();
        return cli.unreachable_msg(ctx);
    }
    var first = true;
    var fresh = false;
    var at: usize = 0;
    while (true) {
        const s = look(ctx, &t, fresh, first) orelse return 0;
        defer s.free();
        fresh = false;

        if (first) {
            first = false;
            // Started signed out on the hosted models: the sign-in comes first, then this screen.
            if (s.acct != null and s.hosted() and !s.signedIn()) {
                var head = t.rows();
                defer head.deinit();
                board(&t, s, &head);
                head.addf("  {s}Sign in to use Agent Garrett's models from this computer.{s}", .{ ui.sgr(t.look, .title), ui.plain(t.look) });
                head.add("");
                const choice = t.pick(head.slice(), &.{
                    .{ .label = "Sign in", .note = "opens the page in your browser", .hot = 's' },
                    .{ .label = "Not now", .hot = 'n' },
                }, 0);
                if (choice != null and choice.? == 0) {
                    _ = flows.signIn(ctx, &t);
                    fresh = true;
                    continue;
                }
            }
            // Asked once for a data folder: whether to switch the sentinel on. No is the answer unless Yes is chosen.
            if (s.guard) |g| if (!g.want_on and !sentinel.wasAsked(ctx)) {
                if (flows.sentinelOn(ctx, &t, "")) {
                    fresh = true;
                    continue;
                }
            };
        }

        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const Act = enum { chat, loops, billing, sentinel, sign, refresh, quit };
        var items: [7]Item = undefined;
        var acts: [7]Act = undefined;
        var n: usize = 0;
        items[n] = .{ .label = "Chat", .note = "ask, build and investigate; it works in the folder you started in", .hot = 'c' };
        acts[n] = .chat;
        n += 1;
        const running = if (s.set) |l| loops.running(l) else 0;
        items[n] = .{ .label = "Loops", .note = if (running > 0) (std.fmt.allocPrint(a, "{d} running", .{running}) catch "") else "a task repeated until it is done", .hot = 'l' };
        acts[n] = .loops;
        n += 1;
        if (s.signedIn()) {
            items[n] = .{ .label = "Usage and billing", .note = "what is left, buy credits, change plan", .hot = 'u' };
            acts[n] = .billing;
            n += 1;
        }
        items[n] = .{ .label = "Sentinel", .note = "watches this computer's programs while garrett runs", .hot = 's' };
        acts[n] = .sentinel;
        n += 1;
        items[n] = if (s.signedIn()) .{ .label = "Sign out", .hot = 'o' } else .{ .label = "Sign in", .note = "opens the page in your browser", .hot = 'i' };
        acts[n] = .sign;
        n += 1;
        items[n] = .{ .label = "Refresh", .hot = 'r' };
        acts[n] = .refresh;
        n += 1;
        items[n] = .{ .label = "Quit", .hot = 'q' };
        acts[n] = .quit;
        n += 1;

        var head = t.rows();
        defer head.deinit();
        board(&t, s, &head);
        const choice = t.pick(head.slice(), items[0..n], @min(at, n - 1)) orelse return 0;
        at = choice;
        switch (acts[choice]) {
            .chat => if (chat.open(ctx, &t, .{}, false, false) == .quit) return 0,
            .loops => if (loopsScreen(ctx, &t)) |leave| {
                if (leave == .quit) return 0;
            },
            .billing => {
                billingScreen(ctx, &t, s);
                fresh = true; // a purchase or a plan change shows at once
            },
            .sentinel => sentinelScreen(ctx, &t, s),
            .sign => {
                if (s.signedIn()) {
                    t.rest();
                    cli.out("\n", .{});
                    cli.outMargin("  ");
                    _ = account.logout(ctx, &.{});
                    cli.outMargin("");
                } else _ = flows.signIn(ctx, &t);
                fresh = true;
            },
            .refresh => fresh = true,
            .quit => return 0,
        }
    }
}
