//! cli/flows.zig — the steps of the command line that finish somewhere else, done so that it waits for them and
//! says when they are done: the server starting, a sign-in in the browser, a billing page in the browser, and the
//! sentinel's one consent question. Each is drawn on a live terminal (`tty.zig`); the plain commands keep their own
//! line-by-line forms for a pipe or a script.

const std = @import("std");
const cli = @import("../cli.zig");
const ui = @import("ui.zig");
const tty = @import("tty.zig");
const account = @import("account.zig");
const sentinel = @import("sentinel.zig");

const Ctx = cli.Ctx;
const Tty = tty.Tty;

fn nowS(ctx: *Ctx) i64 {
    return std.Io.Timestamp.now(ctx.io, .real).toSeconds();
}

/// The server, running. When none answers it is started, with a line of moving work while it comes up.
pub fn server(ctx: *Ctx, t: *Tty) bool {
    if (cli.serverUp(ctx)) return true;
    if (!cli.spawnServer(ctx)) return false;
    const since = t.now();
    var tries: usize = 0;
    var last_probe: i64 = 0;
    while (t.now() - since < 20_000) : (tries += 1) {
        if (t.now() - last_probe >= 400) {
            last_probe = t.now();
            if (cli.serverUp(ctx)) {
                ctx.loadToken(); // the server just wrote its access key: pick it up
                t.rest();
                return true;
            }
        }
        var r = t.rows();
        defer r.deinit();
        t.working(&r, "Starting Agent Garrett", since);
        t.draw(r.slice(), .{});
        t.nap();
    }
    t.rest();
    return false;
}

/// Sign this computer in, from a live screen. The page opens in the browser where there is one; the screen waits
/// and goes on by itself the moment the sign-in lands, with nothing to press. From another device, the last page's
/// address is pasted here. True when this computer is signed in at the end.
pub fn signIn(ctx: *Ctx, t: *Tty) bool {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    t.rest();
    if (account.signedIn(ctx) orelse false) {
        t.note(.dim, "This computer is already signed in to Agent Garrett.");
        return true;
    }
    const Start = struct { ok: bool = false, authorize_url: []const u8 = "", err: []const u8 = "" };
    const s = account.ask(Start, ctx, a, "POST", "/api/v1/oauth/garrett/start", "{}", true) orelse return false;
    if (!s.ok or !account.pageAddress(s.authorize_url)) {
        t.note(.bad, if (s.err.len > 0) s.err else "The sign-in could not be started.");
        return false;
    }
    const shows = account.showsBrowser(ctx.environ, @import("builtin").os.tag);
    t.say("");
    t.note(.title, "Sign in to Agent Garrett");
    t.note(.dim, if (shows) "Your browser is opening this page. Finish there and this screen goes on by itself." else "Open this page on any device and sign in:");
    t.say("");
    t.sayf("  {s}", .{s.authorize_url});
    t.say("");
    if (shows) cli.openInBrowser(ctx, s.authorize_url);

    var ed = ui.Editor.init(ctx.gpa);
    defer ed.deinit();
    const lead = std.fmt.allocPrint(a, "  {s}{s}{s} ", .{ ui.sgr(t.look, .accent), ui.mark(t.look, .prompt), ui.plain(t.look) }) catch return false;
    const since = t.now();
    var last_look: i64 = since;
    while (true) {
        if (t.gone()) return false;
        const now = t.now();
        while (t.key()) |k| switch (ed.key(k)) {
            .send => {
                const pasted = std.mem.trim(u8, ed.str(), " \r\n\t");
                if (pasted.len == 0) continue;
                switch (account.readReply(pasted)) {
                    .none => t.note(.warn, "That carries no sign-in reply. Paste the last page's whole address: it starts with http://127.0.0.1 and has code= in it."),
                    .refused => |why| {
                        t.note(.bad, why);
                        t.rest();
                        return false;
                    },
                    .ok => |got| {
                        const path = std.fmt.allocPrint(a, account.CALLBACK ++ "?code={s}&state={s}", .{ got.code, got.state }) catch return false;
                        if (cli.call(ctx, "GET", path, null, 60, false)) |resp| {
                            if (resp.body.len > 0) ctx.gpa.free(resp.body);
                        } else |_| {}
                        last_look = 0; // look now: the reply either landed or was already used by the browser
                    },
                }
                ed.clear();
            },
            .escape, .interrupt, .leave => {
                t.note(.dim, "Sign-in cancelled. Nothing was changed.");
                t.rest();
                return false;
            },
            else => {},
        };
        if (now - last_look >= 1500) {
            last_look = now;
            if (account.signedIn(ctx) orelse false) {
                t.note(.good, "Signed in to Agent Garrett.");
                t.rest();
                return true;
            }
        }
        if (now - since > 15 * 60_000) {
            t.note(.warn, "The sign-in page was open for 15 minutes without finishing. Start it again when you are ready.");
            t.rest();
            return false;
        }
        var r = t.rows();
        defer r.deinit();
        t.working(&r, "Waiting for the sign-in to finish in the browser", since);
        r.add("");
        const place = ui.typedRows(ctx.gpa, &r.list, lead, ed.str(), ed.cur, t.width(), 3);
        r.addf("  {s}signed in elsewhere? paste the last page's address {s} esc cancels{s}", .{ ui.sgr(t.look, .dim), ui.mark(t.look, .small_dot), ui.plain(t.look) });
        t.draw(r.slice(), .{ .row = 2 + place.row, .col = place.col });
        t.nap();
    }
}

/// A billing page is open in the browser: wait on a live screen until the purchase or the change shows on the
/// account, and say so. Escape stops the waiting only. True when the account changed.
pub fn awaitCheckout(ctx: *Ctx, t: *Tty, before: ?account.Account) bool {
    var watch = account.BillingWatch.begin(before, nowS(ctx));
    const since = t.now();
    while (true) {
        if (t.gone()) return false;
        while (t.key()) |k| switch (k) {
            .escape, .ctrl_c, .ctrl_d, .enter => {
                t.note(.dim, "Stopped waiting. Nothing is lost: when you finish in the browser, your usage shows the change.");
                t.rest();
                return false;
            },
            else => {},
        };
        switch (watch.look(ctx, nowS(ctx))) {
            .waiting => {},
            .updated_can_send => {
                t.note(.good, "Your account is updated. You can send again.");
                t.rest();
                return true;
            },
            .updated => {
                t.note(.good, "Your account is updated.");
                t.rest();
                return true;
            },
            .over => {
                t.note(.dim, "Stopped waiting after 20 minutes. Your usage shows the account as it is now.");
                t.rest();
                return false;
            },
        }
        var r = t.rows();
        defer r.deinit();
        t.working(&r, "Waiting for the purchase or change to finish in your browser", since);
        r.addf("  {s}esc stops waiting {s} nothing is charged until you confirm in the browser{s}", .{ ui.sgr(t.look, .dim), ui.mark(t.look, .small_dot), ui.plain(t.look) });
        t.draw(r.slice(), .{});
        t.nap();
    }
}

/// After a plain `garrett billing ...` opened its page: on a terminal, wait for the purchase to land; anywhere else
/// say where it will show.
pub fn afterCheckout(ctx: *Ctx, before: account.Account) u8 {
    var t = Tty.open(ctx) orelse {
        cli.out("When you have finished there, `garrett usage` shows the change.\n", .{});
        return 0;
    };
    defer t.close();
    _ = awaitCheckout(ctx, &t, before);
    return 0;
}

/// A billing page from a live screen: `what` is credits, plan or manage. True when the account changed.
pub fn billing(ctx: *Ctx, t: *Tty, what: []const u8, plan_name: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    t.rest();
    cli.outMargin("  ");
    const page = account.openBilling(ctx, arena.allocator(), what, plan_name);
    cli.outMargin("");
    const opened = page orelse return false;
    if (!opened.checkout) return false;
    return awaitCheckout(ctx, t, opened.before);
}

/// The sentinel's one consent question, on a live screen, in the words the plain command asks it in. No is the
/// answer unless Yes is chosen. True when the sentinel is running at the end.
pub fn sentinelOn(ctx: *Ctx, t: *Tty, mode_id: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    t.rest();
    const st = account.peek(sentinel.Status, ctx, a, "GET", sentinel.ROUTE, null, 20);
    const m = sentinel.modeOf(if (mode_id.len > 0) mode_id else if (st) |s| s.mode else "") orelse sentinel.MODES[0];
    var md = ui.Md.init(ctx.gpa, t.look, t.width());
    defer md.deinit();
    md.owes_mark = false;
    md.feed("The sentinel watches the programs running on this computer and their connections, for as long as the garrett server runs. What it does about a hostile program (");
    md.feed(m.id);
    md.feed("):\n\n");
    md.feed(m.about);
    md.feed("\n\n");
    // A computer with no sentinel program gets the published one first: said before the answer, not after it.
    if (st) |s| if (!s.found) md.feed("The sentinel program is not on this computer yet. Switching it on first gets the one published by the sentinels project, checked against the project's signed list.\n\n");
    md.feed(sentinel.CONSENT);
    md.feed("\n");
    md.finish();
    t.say("");
    t.note(.title, "Switch the sentinel on?");
    t.say("");
    t.say(md.take());
    t.say("");
    sentinel.noteAsked(ctx);
    const choice = t.pick(&.{}, &.{
        .{ .label = "No, leave it off", .hot = 'n' },
        .{ .label = "Yes, switch it on", .note = std.fmt.allocPrint(a, "{s} mode", .{m.id}) catch "", .hot = 'y' },
    }, 0);
    if (choice == null or choice.? != 1) {
        t.note(.dim, "Left as it was.");
        return false;
    }
    t.rest();
    cli.outMargin("  ");
    defer cli.outMargin("");
    return sentinel.cmd(ctx, &.{ "on", "--mode", m.id, "--yes" }) == 0;
}
