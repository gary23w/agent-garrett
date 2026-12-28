//! cli/account.zig: the signed-in account from the command line. Signing in and out (`login`, `logout`), what has
//! been used and what is left (`usage`), the billing pages (`billing`), which model each role runs on (`route`), and
//! whether this server uses the hosted models or the owner's own (`mode`). Every verb is a thin caller of the same
//! routes the desk uses (config/garrett_*.zig), so both show one account and change one table.

const std = @import("std");
const cli = @import("../cli.zig");

const Ctx = cli.Ctx;
const out = cli.out;

/// A route's JSON answer, read into `T`. Null when there is none to read; the reason has been printed.
pub fn ask(comptime T: type, ctx: *Ctx, a: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, autostart: bool) ?T {
    return askFor(T, ctx, a, method, path, body, autostart, 40);
}

/// `ask`, for a route that may take up to `timeout_s` seconds to answer.
pub fn askFor(comptime T: type, ctx: *Ctx, a: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, autostart: bool, timeout_s: u32) ?T {
    const resp = cli.call(ctx, method, path, body, timeout_s, autostart) catch {
        if (autostart) _ = cli.unreachable_msg(ctx) else out("no garrett server is running on :{d}\n", .{ctx.port});
        return null;
    };
    defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
    const text = a.dupe(u8, resp.body) catch return null;
    printable(text);
    if (resp.status != 200) {
        const Why = struct { err: []const u8 = "", @"error": []const u8 = "" };
        const why: Why = std.json.parseFromSliceLeaky(Why, a, text, .{ .ignore_unknown_fields = true }) catch .{};
        const said = if (why.err.len > 0) why.err else why.@"error";
        if (resp.status == 401) {
            out("The local server refused this command. Run it on the computer garrett runs on, as the user who started it.\n", .{});
        } else if (said.len > 0) out("{s}\n", .{said}) else out("The local server answered HTTP {d}.\n", .{resp.status});
        return null;
    }
    return std.json.parseFromSliceLeaky(T, a, text, .{ .ignore_unknown_fields = true }) catch {
        out("The local server's answer could not be read. It may be another version: restart garrett.\n", .{});
        return null;
    };
}

/// `askFor` without a word printed, and without starting a server: for a live screen, which says what failed in
/// its own rows, and for a thread working beside one.
pub fn peek(comptime T: type, ctx: *Ctx, a: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, timeout_s: u32) ?T {
    const resp = cli.call(ctx, method, path, body, timeout_s, false) catch return null;
    defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
    if (resp.status != 200) return null;
    const text = a.dupe(u8, resp.body) catch return null;
    printable(text);
    return std.json.parseFromSliceLeaky(T, a, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// Names and notes in an answer come from the service and go to a terminal, which obeys control characters. Blank
/// them in the JSON text, escaped or raw, without changing its length: tab and newline stay.
pub fn printable(json: []u8) void {
    var i: usize = 0;
    while (i < json.len) : (i += 1) {
        if (json[i] == 0xc2 and i + 1 < json.len and json[i + 1] < 0xa0) {
            @memset(json[i..][0..2], ' ');
        } else if (json[i] == 0x7f) {
            json[i] = ' ';
        } else if (json[i] == '\\' and i + 1 < json.len) {
            i += 1;
            switch (json[i]) {
                'b', 'f', 'r' => json[i] = 'n',
                'u' => if (i + 4 < json.len) {
                    const c = std.fmt.parseInt(u16, json[i + 1 ..][0..4], 16) catch continue;
                    if ((c < ' ' and c != '\t' and c != '\n') or (c >= 0x7f and c < 0xa0)) @memcpy(json[i + 1 ..][0..4], "0020");
                },
                else => {},
            }
        }
    }
}

test "a name from the service cannot drive the terminal" {
    var text = "{\"a\":\"\\u001b[2Jx\\u009by\\u0041\\tz\\\\u001b\\r\",\"b\":\"\xc2\x9b\xc3\xa9\"}".*;
    printable(&text);
    const T = struct { a: []const u8, b: []const u8 };
    const got = try std.json.parseFromSlice(T, std.testing.allocator, &text, .{});
    defer got.deinit();
    try std.testing.expectEqualStrings(" [2Jx yA\tz\\u001b\n", got.value.a);
    try std.testing.expectEqualStrings("  \xc3\xa9", got.value.b);
}

pub const signed_out = "Not signed in to Agent Garrett. Run `garrett login`, or open the app (`garrett`) and sign in under Settings.\n";

// ------------------------------------------------------------------------------ login

pub const CALLBACK = "/api/v1/oauth/garrett/callback";

/// Whether the running server holds a sign-in; null when it cannot say.
pub fn signedIn(ctx: *Ctx) ?bool {
    const resp = cli.call(ctx, "GET", "/api/v1/garrett/account", null, 40, false) catch return null;
    defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
    if (resp.status != 200) return null;
    const In = struct { signed_in: bool = false };
    const p = std.json.parseFromSlice(In, ctx.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return null;
    defer p.deinit();
    return p.value.signed_in;
}

/// What the address a browser ended on says about a sign-in.
pub const Reply = union(enum) {
    /// The two values the local callback takes, still encoded as the browser had them.
    ok: struct { code: []const u8, state: []const u8 },
    refused: []const u8,
    none,
};

/// Read a pasted address (or only its query). Only `code` and `state` are taken from it, and only when each is
/// made of the characters a query value is made of: what a person pastes becomes two values in one local request,
/// never a path, a host or a third parameter.
pub fn readReply(pasted: []const u8) Reply {
    const after = if (std.mem.indexOfScalar(u8, pasted, '?')) |i| pasted[i + 1 ..] else pasted;
    const query = after[0 .. std.mem.indexOfScalar(u8, after, '#') orelse after.len];
    var code: []const u8 = "";
    var state: []const u8 = "";
    var failed: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const value = pair[eq + 1 ..];
        if (std.mem.eql(u8, pair[0..eq], "code")) code = value;
        if (std.mem.eql(u8, pair[0..eq], "state")) state = value;
        if (std.mem.eql(u8, pair[0..eq], "error")) failed = value;
    }
    if (failed) |why| return .{ .refused = if (std.mem.eql(u8, why, "access_denied")) "The sign-in was cancelled." else "Agent Garrett refused the sign-in." };
    if (!queryValue(code) or !queryValue(state)) return .none;
    return .{ .ok = .{ .code = code, .state = state } };
}

/// An address fit to print and to hand to a browser: https, and no space or control character in it.
pub fn pageAddress(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "https://") or url.len > 2000) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

/// Whether a browser opened here would show to the person at this terminal: on Windows and macOS always, elsewhere
/// only inside a graphical session. A server reached over SSH has none, and gets the address to open elsewhere.
pub fn showsBrowser(environ: *const std.process.Environ.Map, os: std.Target.Os.Tag) bool {
    if (os == .windows or os == .macos) return true;
    for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY" }) |name| {
        if (environ.get(name)) |v| if (v.len > 0) return true;
    }
    return false;
}

fn queryValue(v: []const u8) bool {
    if (v.len == 0 or v.len > 512) return false;
    for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '%')) return false;
    return true;
}

/// `garrett login`: sign this computer in to Agent Garrett. The sign-in page opens in a browser here when there is
/// one. A computer with no browser prints the address instead: open it on any other device, and paste the address
/// that device's browser ends on. The page answers to this computer only (the callback is a loopback address), so
/// on another device it does not load; its address still carries the reply, which is of use to this server alone
/// (it holds the other half, the PKCE verifier).
pub fn login(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len > 0) return help("usage: garrett login\n");
    // On a terminal the sign-in waits for the browser by itself and says when it has landed.
    if (@import("tty.zig").Tty.open(ctx)) |opened| {
        var t = opened;
        defer t.close();
        const flows = @import("flows.zig");
        if (!flows.server(ctx, &t)) {
            t.close();
            return cli.unreachable_msg(ctx);
        }
        return if (flows.signIn(ctx, &t)) 0 else 1;
    }
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Asked through `ask`, which starts the server when none runs: a stopped server holds a sign-in too.
    const In = struct { signed_in: bool = false };
    const before = ask(In, ctx, a, "GET", "/api/v1/garrett/account", null, true) orelse return 1;
    if (before.signed_in) {
        out("This computer is already signed in to Agent Garrett. For another account: garrett logout, then garrett login.\n", .{});
        return 0;
    }
    const Start = struct { ok: bool = false, authorize_url: []const u8 = "", err: []const u8 = "" };
    const s = ask(Start, ctx, a, "POST", "/api/v1/oauth/garrett/start", "{}", true) orelse return 1;
    if (!s.ok or !pageAddress(s.authorize_url)) {
        out("{s}\n", .{if (s.err.len > 0) s.err else "The sign-in could not be started."});
        return 1;
    }
    out("Sign in to Agent Garrett on this page:\n\n{s}\n\n", .{s.authorize_url});
    if (showsBrowser(ctx.environ, @import("builtin").os.tag)) cli.openInBrowser(ctx, s.authorize_url);
    out("When the page says \"Signed in to Agent Garrett\", press Enter here. Nothing needs to be pasted.\n\n" ++
        "Only if you opened the page on another device: its last page will not load there. Copy that page's\n" ++
        "whole address (it starts with http://127.0.0.1 and has code= in it) and paste it here instead.\n> ", .{});
    var buf: [2048]u8 = undefined;
    const line = cli.readPrompt(ctx, &buf) orelse "";
    // What was typed may carry no reply, or one already used, and the sign-in be done all the same: a browser
    // on this computer has delivered it. So either is said only when this computer is still signed out.
    var unread = false;
    var spent = false;
    if (line.len > 0) switch (readReply(line)) {
        .none => unread = true,
        .refused => |why| {
            out("{s}\n", .{why});
            return 1;
        },
        .ok => |r| {
            const path = std.fmt.allocPrint(a, CALLBACK ++ "?code={s}&state={s}", .{ r.code, r.state }) catch return 1;
            const resp = cli.call(ctx, "GET", path, null, 60, false) catch return cli.unreachable_msg(ctx);
            defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
            spent = resp.status != 200;
        },
    };
    if (signedIn(ctx) orelse false) {
        out("Signed in to Agent Garrett.\n", .{});
        return 0;
    }
    if (spent) {
        out("The sign-in did not finish: it expired, was already used, or Agent Garrett did not complete it. Run `garrett login` again.\n", .{});
    } else if (unread) {
        out("Not signed in, and what you pasted carries no sign-in reply. Run `garrett login` again; from another\n" ++
            "device, paste the last page's whole address.\n", .{});
    } else out("Not signed in yet. Run `garrett login` again when the page has finished.\n", .{});
    return 1;
}

/// `garrett logout`: sign this computer out. The account and what it holds on the service are untouched.
pub fn logout(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len > 0) return help("usage: garrett logout\n");
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const Gone = struct { ok: bool = false };
    const g = ask(Gone, ctx, arena.allocator(), "DELETE", "/api/v1/garrett/connection", null, true) orelse return 1;
    if (!g.ok) return 1;
    out("Signed out of Agent Garrett on this computer.\n", .{});
    return 0;
}

// ------------------------------------------------------------------------------ usage

pub const Plan = struct { id: []const u8 = "", name: []const u8 = "", cents: i64 = 0, daily: i64 = 0 };

/// The signed-in account as the local server reports it (GET /api/v1/garrett/account): the plan, what is left of
/// its allowances, and the service's own names and prices. -1 in a count means "no limit" or "not reported", never
/// zero. The rules below (what can spend, what a stopped account is offered, when a purchase has landed) are the
/// desktop app's, from desk/src/garrett.zig: the two are kept in step, so the command line and the window never
/// say different things about one account.
pub const Account = struct {
    signed_in: bool = false,
    known: bool = false,
    member: bool = false,
    active: bool = false,
    agent_active: bool = false,
    cancel: bool = false,
    access_until: i64 = 0,
    plan: []const u8 = "",
    plan_name: []const u8 = "",
    email: []const u8 = "",
    workspace: []const u8 = "",
    day_on: bool = false,
    day_used: i64 = 0,
    day_limit: i64 = -1,
    day_remaining: i64 = -1,
    month_on: bool = false,
    month_limit: i64 = 0,
    month_used: i64 = 0,
    month_remaining: i64 = 0,
    day_reset: i64 = 0,
    month_reset: i64 = 0,
    checked_at: i64 = 0, // when the server read this: the resets are counted from it
    day_extra: i64 = -1, // requests bought credits still allow today past the plan's own; -1: not reported
    wallet: i64 = -1,
    pack_credits: i64 = 0,
    pack_cents: i64 = 0,
    pack_currency: []const u8 = "",
    /// The account's own billing page on the Agent Garrett site.
    url_billing: []const u8 = "",
    plans: []const Plan = &.{},

    /// The account's billing page, where the plan is changed, features are added and the payment side is reached.
    /// Null when the service gave none, or gave an address that is not on the Agent Garrett site.
    pub fn billingPage(a: *const Account) ?[]const u8 {
        return if (std.mem.startsWith(u8, a.url_billing, "https://agent.garrettstimpson.ca/")) a.url_billing else null;
    }

    /// Whether hosted work can run right now: the plan is active and neither allowance is spent with no purchased
    /// credits to fall back on.
    pub fn canSpend(a: *const Account) bool {
        if (!a.known or !a.active) return false;
        if (a.day_on and a.day_remaining == 0 and a.day_extra == 0) return false; // credits do not lift this ceiling
        if (a.wallet > 0) return true;
        if (a.day_on and a.day_remaining == 0) return false;
        if (a.month_on and a.month_remaining == 0) return false;
        return true;
    }

    /// The day's request limit is what stops the account, not the month's credits.
    fn dayStop(a: *const Account) bool {
        return a.day_on and a.day_remaining == 0 and !(a.month_on and a.month_remaining == 0 and a.wallet <= 0);
    }

    pub fn offersCredits(a: *const Account) bool {
        return a.known and a.active and a.pack_credits > 0;
    }

    /// The account apart from its use, as one number (never 0): what a plan change or a cancellation moves.
    pub fn mark(a: *const Account) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(a.plan);
        h.update(&[_]u8{ @intFromBool(a.known), @intFromBool(a.active), @intFromBool(a.agent_active), @intFromBool(a.member), @intFromBool(a.cancel) });
        for ([_]i64{ a.access_until, a.day_limit, a.month_limit }) |n| h.update(std.mem.asBytes(&n));
        return h.final() | 1;
    }

    pub const Level = enum { fine, low, out };
    /// What is left of the allowance that runs out first to show: the month's credits where the plan has them,
    /// else today's requests. `limit` 0 means there is nothing to draw a meter against.
    pub const Left = struct { level: Level, left: i64, limit: i64, monthly: bool };

    pub fn left(a: *const Account) ?Left {
        if (!a.known or !a.active) return null;
        const month = a.month_on and a.month_remaining >= 0;
        const day = a.day_on and a.day_remaining >= 0;
        // If today's cap stopped the turn, a full monthly meter would contradict the message.
        var u: Left = if (day and (!month or (a.day_remaining == 0 and a.month_remaining > 0)))
            .{ .level = .fine, .left = a.day_remaining, .limit = @max(a.day_limit, 0), .monthly = false }
        else if (month)
            .{ .level = .fine, .left = a.month_remaining, .limit = @max(a.month_limit, 0), .monthly = true }
        else
            return null;
        if (!a.canSpend()) u.level = .out else if (u.limit > 0 and u.left <= @divTrunc(u.limit, 5)) u.level = .low;
        return u;
    }

    /// The usage counter's one line, or null while the account is unread. An account with no limit has nothing left
    /// to count down, so its line counts what it used today.
    pub fn usageLine(a: *const Account, buf: []u8) ?[]const u8 {
        if (!a.known) return null;
        if (!a.active) return "No active plan";
        const u = a.left() orelse return if (a.day_on) std.fmt.bufPrint(buf, "{d} request{s} today, no limit", .{ a.day_used, if (a.day_used == 1) "" else "s" }) catch null else null;
        if (u.level == .out) return if (u.monthly) "Out of credits" else "Today's requests are used up";
        if (u.left == 0 and a.wallet > 0) return std.fmt.bufPrint(buf, "Using purchased credits: {d} left", .{a.wallet}) catch null;
        if (u.limit == 0) return std.fmt.bufPrint(buf, "{d} {s} left", .{ u.left, if (u.monthly) "credits" else "requests today" }) catch null;
        if (!u.monthly) return std.fmt.bufPrint(buf, "{d} of {d} requests left today", .{ u.left, u.limit }) catch null;
        if (a.wallet > 0) return std.fmt.bufPrint(buf, "{d} of {d} credits left + {d} bought", .{ u.left, u.limit, a.wallet }) catch null;
        return std.fmt.bufPrint(buf, "{d} of {d} credits left", .{ u.left, u.limit }) catch null;
    }

    /// Why the account is stopped, with the time until it can go on. Null while it can spend.
    pub fn stopLine(a: *const Account, buf: []u8) ?[]const u8 {
        if (!a.known or a.canSpend()) return null;
        if (!a.active) return "No active plan";
        const day = a.dayStop();
        const what: []const u8 = if (day) "Today's requests are used up" else "Out of credits";
        const span = (if (day) a.day_reset else a.month_reset) - a.checked_at;
        if (a.checked_at <= 0 or span <= 0) return what;
        var tb: [32]u8 = undefined;
        const when = if (span >= 2 * 86400)
            std.fmt.bufPrint(&tb, "{d} days", .{@divFloor(span + 43200, 86400)}) catch return what
        else if (span >= 5400)
            std.fmt.bufPrint(&tb, "{d} h", .{@divFloor(span + 1800, 3600)}) catch return what
        else
            std.fmt.bufPrint(&tb, "{d} min", .{@divFloor(span + 59, 60)}) catch return what;
        return std.fmt.bufPrint(buf, "{s}. {s} in about {s}", .{ what, if (day) "New ones" else "They renew", when }) catch what;
    }

    /// The plans this account may start or change to from here: every one but its own. None for a Family member's
    /// or an operator's sign-in, whose plan is not changed this way.
    pub fn choices(a: *const Account, buf: []Plan) []const Plan {
        if (!a.known or a.member or (a.active and std.mem.eql(u8, a.plan, "family"))) return &.{};
        var n: usize = 0;
        for (a.plans) |p| {
            if (n >= buf.len) break;
            if (a.active and std.mem.eql(u8, p.id, a.plan)) continue;
            buf[n] = p;
            n += 1;
        }
        return buf[0..n];
    }

    /// The cheapest plan that allows more requests a day than this one. Family is bought for several people, not
    /// for a higher limit, so it is never the answer here.
    pub fn roomier(a: *const Account) ?Plan {
        var buf: [8]Plan = undefined;
        var best: ?Plan = null;
        for (a.choices(&buf)) |p| {
            if (p.daily <= a.day_limit or std.mem.eql(u8, p.id, "family")) continue;
            if (best == null or p.cents < best.?.cents) best = p;
        }
        return best;
    }

    /// The billing page that ends a refusal.
    pub const Door = enum { plans, upgrade, credits, billing };

    /// Null while the account is unread or can still spend. With no active plan the door is the plans; with a plan
    /// whose allowance is spent it is the credit pack where the service offers one, else billing.
    pub fn stopDoor(a: *const Account) ?Door {
        if (!a.known or a.canSpend()) return null;
        if (!a.active) return .plans;
        if (a.dayStop()) {
            if (a.roomier() != null) return .upgrade;
            if (a.day_extra == 0) return .billing; // a pack would not help today
        }
        return if (a.offersCredits()) .credits else .billing;
    }

    /// The credit pack on offer, in words: "800 credits for CAD 5.00". A price is quoted only when the service
    /// supplied its currency; any other offer is reviewed in the browser. Empty when no pack is offered.
    pub fn packLine(a: *const Account, buf: []u8) []const u8 {
        if (a.pack_credits <= 0) return "";
        if (a.pack_cents > 0) {
            for ([_][]const u8{ "CAD", "USD" }) |code| {
                if (std.ascii.eqlIgnoreCase(code, a.pack_currency)) {
                    return std.fmt.bufPrint(buf, "{d} credits for {s} {d}.{d:0>2}", .{ a.pack_credits, code, @divTrunc(a.pack_cents, 100), @as(u64, @intCast(@mod(a.pack_cents, 100))) }) catch "";
                }
            }
        }
        return std.fmt.bufPrint(buf, "{d} credits", .{a.pack_credits}) catch "";
    }

    /// What ends a stop, as the command to type. `slash`: inside the chat, where the commands begin with one.
    pub fn nextStep(a: *const Account, buf: []u8, slash: bool) ?[]const u8 {
        const door = a.stopDoor() orelse return null;
        var pb: [64]u8 = undefined;
        return switch (door) {
            .plans => if (slash) "See the plans: /plans" else "See the plans: garrett billing plans",
            .upgrade => blk: {
                const p = a.roomier() orelse break :blk null;
                break :blk std.fmt.bufPrint(buf, "The {s} plan allows {d} requests a day: {s} {s}", .{ p.name, p.daily, if (slash) "/plan" else "garrett billing plan", p.id }) catch null;
            },
            .credits => std.fmt.bufPrint(buf, "Buy {s}: {s}", .{ a.packLine(&pb), if (slash) "/buy" else "garrett billing credits" }) catch null,
            .billing => if (slash) "Open your billing page: /billing" else "Open your billing page: garrett billing",
        };
    }
};

/// The account service can take a minute to answer, and the local server waits that long for it. Waiting less here
/// reported a slow service as "no garrett server".
pub const ACCOUNT_WAIT_S: u32 = 70;

/// The account. `fresh`: asked of the service now, past the server's kept answer (a minute old at most).
pub fn readAccount(ctx: *Ctx, a: std.mem.Allocator, fresh: bool, autostart: bool) ?Account {
    return askFor(Account, ctx, a, "GET", if (fresh) "/api/v1/garrett/account?refresh=1" else "/api/v1/garrett/account", null, autostart, ACCOUNT_WAIT_S);
}

/// `readAccount` without a word printed (see `peek`).
pub fn peekAccount(ctx: *Ctx, a: std.mem.Allocator, fresh: bool) ?Account {
    return peek(Account, ctx, a, "GET", if (fresh) "/api/v1/garrett/account?refresh=1" else "/api/v1/garrett/account", null, ACCOUNT_WAIT_S);
}

/// Whether a fresh answer shows the purchase or change a billing page was opened for: the plan, its standing or its
/// limits moved (`Account.mark`), or the purchased credits rose. Credits that only fell were spent, not bought, and
/// -1 is "not reported", so a first report of none is no rise.
pub fn billingChanged(mark_then: u64, wallet_then: i64, mark_now: u64, wallet_now: i64) bool {
    return mark_now != mark_then or wallet_now > @max(wallet_then, 0);
}

/// How often the account is read while a billing page is open: every 5 seconds for 5 minutes, then every 20.
pub fn billingEvery(since_s: i64) i64 {
    return if (since_s < 300) 5 else 20;
}

/// How long a billing page is watched for.
pub const BILLING_WATCH_S: i64 = 20 * 60;

/// A billing page is open in the browser: what the account was before, to know when it has changed.
pub const BillingWatch = struct {
    mark: u64 = 0,
    wallet: i64 = -1,
    from_s: i64 = 0,
    last_s: i64 = 0,

    pub const Seen = enum { waiting, updated, updated_can_send, over };

    pub fn begin(before: ?Account, now_s: i64) BillingWatch {
        return .{
            .mark = if (before) |b| (if (b.known) b.mark() else 0) else 0,
            .wallet = if (before) |b| b.wallet else -1,
            .from_s = now_s,
            .last_s = now_s,
        };
    }

    /// Call often. Reads the account when a read is due, and says whether the purchase or change has landed.
    pub fn look(w: *BillingWatch, ctx: *Ctx, now_s: i64) Seen {
        const since = now_s - w.from_s;
        if (since >= BILLING_WATCH_S) return .over;
        if (now_s - w.last_s < billingEvery(since)) return .waiting;
        w.last_s = now_s;
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const now = peekAccount(ctx, arena.allocator(), true) orelse return .waiting;
        if (!now.known) return .waiting;
        if (w.mark == 0) {
            // Not known when the page opened: the first answer is the "before".
            w.mark = now.mark();
            w.wallet = now.wallet;
            return .waiting;
        }
        if (!billingChanged(w.mark, w.wallet, now.mark(), now.wallet)) {
            w.wallet = @min(w.wallet, now.wallet); // spent meanwhile: a purchase is a rise from here
            return .waiting;
        }
        return if (now.canSpend()) .updated_can_send else .updated;
    }
};
const Day = struct { date: []const u8 = "", requests: i64 = 0, failed: i64 = 0, input: i64 = 0, output: i64 = 0 };
const Model = struct { id: []const u8 = "", requests: i64 = 0 };
const Usage = struct { signed_in: bool = false, known: bool = false, days: []const Day = &.{}, models: []const Model = &.{} };

const BAR = 24;

/// A bar of BAR cells, `part` of `whole` filled. Anything above nothing shows at least one cell.
fn bar(buf: *[BAR]u8, part: i64, whole: i64) []const u8 {
    const n: usize = if (part <= 0 or whole <= 0) 0 else @intCast(std.math.clamp(@divTrunc(@min(part, whole) * BAR, whole), 1, BAR));
    @memset(buf[0..n], '#');
    @memset(buf[n..], '.');
    return buf;
}

/// "1234567" as "1,234,567".
pub fn grouped(buf: *[32]u8, n: i64) []const u8 {
    var raw: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&raw, "{d}", .{@max(n, 0)}) catch return "";
    var w: usize = 0;
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            buf[w] = ',';
            w += 1;
        }
        buf[w] = c;
        w += 1;
    }
    return buf[0..w];
}

/// `garrett usage [--days N]`.
pub fn usage(ctx: *Ctx, args: []const []const u8) u8 {
    var days: usize = 7;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = cli.flagVal(args, &i, args[i], "--days") orelse return help("usage: garrett usage [--days N]\n");
        days = std.fmt.parseInt(usize, v, 10) catch return help("--days takes a number\n");
        if (days == 0) return help("--days takes a number above 0\n");
    }
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const acct = readAccount(ctx, a, true, true) orelse return 1;
    if (!acct.signed_in) {
        out(signed_out, .{});
        return 1;
    }
    if (!acct.known) {
        out("Agent Garrett could not be reached, so your usage is not known right now.\n", .{});
        return 1;
    }
    if (acct.email.len > 0) out("account   {s}\n", .{acct.email});
    out("plan      {s}{s}\n", .{ if (!acct.active) "no active plan (see `garrett billing plans`)" else if (acct.plan_name.len > 0) acct.plan_name else acct.plan, if (acct.active and acct.cancel) " (ends at the close of this period)" else "" });
    var bb: [BAR]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    if (acct.month_on and acct.month_limit > 0) out("month     {s}  {s} of {s} credits left\n", .{ bar(&bb, acct.month_used, acct.month_limit), grouped(&b1, acct.month_remaining), grouped(&b2, acct.month_limit) });
    if (acct.day_on and acct.day_limit > 0 and acct.day_remaining >= 0) out("today     {s}  {s} of {s} requests left\n", .{ bar(&bb, acct.day_used, acct.day_limit), grouped(&b1, acct.day_remaining), grouped(&b2, acct.day_limit) });
    if (acct.active and acct.day_on and acct.day_remaining < 0) out("today     {s} requests, no limit\n", .{grouped(&b1, acct.day_used)});
    if (acct.wallet >= 0) out("bought    {s} credits left\n", .{grouped(&b1, acct.wallet)});
    // A stopped account: why, when it goes on by itself, and the one thing that ends the stop sooner.
    var sb: [160]u8 = undefined;
    var nb: [200]u8 = undefined;
    if (acct.stopLine(&sb)) |why| {
        out("\nstopped   {s}.\n", .{why});
        if (acct.nextStep(&nb, false)) |step| out("          {s}\n", .{step});
    }
    var pb: [64]u8 = undefined;
    const pack = acct.packLine(&pb);
    const buy_hint: []const u8 = if (acct.offersCredits() and pack.len > 0)
        std.fmt.allocPrint(a, "\nBuy {s}: garrett billing credits    Change plan: garrett billing plans\n", .{pack}) catch ""
    else
        "\nBuy credits: garrett billing credits    Change plan: garrett billing plans\n";

    const u = askFor(Usage, ctx, a, "GET", "/api/v1/garrett/usage?refresh=1", null, false, ACCOUNT_WAIT_S) orelse return 1;
    if (!u.known) {
        out("\nDaily history is not available from the service right now.\n{s}", .{buy_hint});
        return 0;
    }
    if (u.days.len == 0) {
        out("\nNo requests yet.\n{s}", .{buy_hint});
        return 0;
    }
    var most: i64 = 1;
    const shown = u.days[u.days.len -| days..];
    for (shown) |d| most = @max(most, d.requests);
    out("\n{s: <10}  {s: <24}  {s: >8}  {s: >12}  {s: >12}\n", .{ "DAY (UTC)", "", "REQUESTS", "TOKENS IN", "TOKENS OUT" });
    for (shown) |d| {
        var bn: [32]u8 = undefined;
        out("{s: <10}  {s}  {s: >8}  {s: >12}  {s: >12}", .{ d.date, bar(&bb, d.requests, most), grouped(&bn, d.requests), grouped(&b1, d.input), grouped(&b2, d.output) });
        if (d.failed > 0) out("  ({d} failed)", .{d.failed});
        out("\n", .{});
    }
    if (u.models.len > 0) {
        out("\n{s: <24}  {s: >8}\n", .{ std.fmt.allocPrint(a, "MODEL, LAST {d} DAYS", .{u.days.len}) catch "MODEL", "REQUESTS" });
        for (u.models) |m| out("{s: <24}  {s: >8}\n", .{ m.id, grouped(&b1, m.requests) });
    }
    out("{s}", .{buy_hint});
    return 0;
}

pub fn help(text: []const u8) u8 {
    out("{s}", .{text});
    return 2;
}

// ------------------------------------------------------------------------------ billing

/// `garrett billing [credits | plans | plan <name> | manage]`. Opens the page in the browser; nothing is charged or
/// changed until the owner confirms there. On a terminal it then waits for the purchase or change to land and says
/// so (`--no-wait` returns at once).
pub fn billing(ctx: *Ctx, args: []const []const u8) u8 {
    const usage_text = "usage: garrett billing [credits | plans | plan <name> | manage] [--no-wait]\n";
    const eql = std.mem.eql;
    var words: [3][]const u8 = undefined;
    var n: usize = 0;
    var wait = true;
    for (args) |arg| {
        if (eql(u8, arg, "--no-wait")) {
            wait = false;
        } else if (n < words.len) {
            words[n] = arg;
            n += 1;
        } else return help(usage_text);
    }
    const what = if (n > 0) words[0] else "manage";
    const is_plan = eql(u8, what, "plan");
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (eql(u8, what, "plans") or (is_plan and n < 2)) return plans(ctx, a);
    if (!is_plan and (n > 1 or (!eql(u8, what, "credits") and !eql(u8, what, "manage")))) return help(usage_text);
    if (is_plan and n > 2) return help("usage: garrett billing plan <name>\n");
    const opened = openBilling(ctx, a, what, if (is_plan) words[1] else "") orelse return 1;
    if (!wait or !opened.checkout) return 0;
    return @import("flows.zig").afterCheckout(ctx, opened.before);
}

/// A billing page that was opened: the account as it stood before, which is what a purchase is told apart from,
/// and whether the page is one a purchase or change can be made on. The service answers with a plain account page
/// and its reason when it has no checkout for this account (an operator's sign-in, credits with no paid plan).
pub const Opened = struct { before: Account, checkout: bool };

/// Everything a billing command does up to the page opening in the browser: checks the sign-in, says what is being
/// bought, asks the service for the page and opens it. Null when no page was opened; the reason has been printed.
pub fn openBilling(ctx: *Ctx, a: std.mem.Allocator, what: []const u8, plan_name: []const u8) ?Opened {
    const eql = std.mem.eql;
    const acct = readAccount(ctx, a, false, true) orelse return null;
    if (!acct.signed_in) {
        out(signed_out, .{});
        return null;
    }
    var lower: [32]u8 = undefined;
    var name: []const u8 = "";
    if (eql(u8, what, "plan")) {
        name = if (plan_name.len <= lower.len) std.ascii.lowerString(&lower, plan_name) else "";
        var listed = false;
        for (acct.plans) |p| if (eql(u8, p.id, name)) {
            listed = true;
        };
        // An unread plan list proves nothing about the name: the service decides then.
        if (name.len == 0 or (acct.plans.len > 0 and !listed)) {
            out("No plan is called \"{s}\".\n\n", .{plan_name});
            printPlans(acct);
            return null;
        }
    }
    if (eql(u8, what, "credits")) {
        if (acct.known and !acct.active) {
            out("AI credits are bought on top of an active plan, and this account has none. See the plans: garrett billing plans\n", .{});
            return null;
        }
        var pb: [64]u8 = undefined;
        const pack = acct.packLine(&pb);
        if (pack.len > 0) out("{s}. They pay for hosted AI requests once your plan's own allowance is used.\n", .{pack});
    }
    // Managing billing means the account's own billing page: the plan, added features and the payment side are all
    // reached from there. It is never a payment processor's page opened directly.
    if (eql(u8, what, "manage")) {
        const page = acct.billingPage() orelse {
            out("Your account's billing page could not be read just now. `garrett usage` reads the account again.\n", .{});
            return null;
        };
        out("Opening your Agent Garrett billing page in your browser.\n{s}\n", .{page});
        cli.openInBrowser(ctx, page);
        return .{ .before = acct, .checkout = false };
    }
    const body = std.json.Stringify.valueAlloc(a, .{ .intent = what, .plan = name }, .{}) catch return null;
    const Link = struct { ok: bool = false, url: []const u8 = "", hosted: bool = false, reason: []const u8 = "", err: []const u8 = "" };
    const l = askFor(Link, ctx, a, "POST", "/api/v1/garrett/billing", body, true, ACCOUNT_WAIT_S) orelse return null;
    if (!l.ok or !@import("../config/garrett_account.zig").billingUrlAllowed(l.url)) {
        out("{s}\n", .{if (l.err.len > 0) l.err else "The billing page could not be opened."});
        return null;
    }
    if (l.reason.len > 0) out("{s}\n", .{l.reason});
    // `hosted`: the service made a checkout or billing page for this. Without it the address is the account's own
    // page, where nothing was started, so there is no purchase to wait for.
    if (l.hosted) {
        out("Opening in your browser. You confirm there before anything is charged or changed.\n{s}\n", .{l.url});
    } else out("Opening your account page instead:\n{s}\n", .{l.url});
    cli.openInBrowser(ctx, l.url);
    return .{ .before = acct, .checkout = l.hosted };
}

fn printPlans(acct: Account) void {
    out("{s: <12}  {s: <16}  {s: >13}  {s: >16}\n", .{ "NAME", "PLAN", "CAD PER MONTH", "REQUESTS A DAY" });
    for (acct.plans) |p| {
        const yours = acct.active and std.mem.eql(u8, p.id, acct.plan);
        var price: [24]u8 = undefined;
        var daily: [24]u8 = undefined;
        out("{s: <12}  {s: <16}  {s: >13}  {s: >16}{s}\n", .{
            p.id,
            p.name,
            std.fmt.bufPrint(&price, "{d}.{d:0>2}", .{ @as(u64, @intCast(@divTrunc(@max(p.cents, 0), 100))), @as(u64, @intCast(@mod(@max(p.cents, 0), 100))) }) catch "",
            if (p.daily > 0) (std.fmt.bufPrint(&daily, "{d}", .{p.daily}) catch "") else "",
            if (yours) "   your plan" else "",
        });
    }
    out("\nStart or change: garrett billing plan <name>\n", .{});
}

fn plans(ctx: *Ctx, a: std.mem.Allocator) u8 {
    const acct = readAccount(ctx, a, false, true) orelse return 1;
    if (!acct.signed_in) {
        out(signed_out, .{});
        return 1;
    }
    if (acct.plans.len == 0) {
        out("The plans could not be read from the service. Try again in a moment.\n", .{});
        return 1;
    }
    printPlans(acct);
    return 0;
}

// ------------------------------------------------------------------------------ route

const Roles = struct { coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };
const Stack = struct { name: []const u8 = "", coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };
const Label = struct { id: []const u8 = "", available: bool = false, note: []const u8 = "" };
const Routing = struct {
    hosted: bool = false,
    signed_in: bool = false,
    known: bool = false,
    style: []const u8 = "",
    coding: []const u8 = "",
    thinking: []const u8 = "",
    prompting: []const u8 = "",
    in_use: Roles = .{},
    stack: []const u8 = "",
    stacks: []const Stack = &.{},
    styles: []const Stack = &.{},
    models: []const Label = &.{},
};

/// What a `garrett route` line asks the server for: the body of its POST. The words before the first option are a name,
/// so one with spaces needs no quotes.
const Change = struct {
    style: []const u8 = "",
    stack: []const u8 = "",
    save: []const u8 = "",
    remove: []const u8 = "",
    coding: []const u8 = "",
    thinking: []const u8 = "",
    prompting: []const u8 = "",
};

fn routeName(buf: []u8, words: []const []const u8) ?struct { name: []const u8, used: usize } {
    var w = std.Io.Writer.fixed(buf);
    var n: usize = 0;
    while (n < words.len and words[n].len > 0 and words[n][0] != '-') : (n += 1) {
        w.print("{s}{s}", .{ if (n > 0) " " else "", words[n] }) catch return null;
    }
    return .{ .name = w.buffered(), .used = n };
}

test "a route name may have spaces, and ends where the options start" {
    var b: [64]u8 = undefined;
    const got = routeName(&b, &.{ "Night", "work", "--coding", "x" }).?;
    try std.testing.expectEqualStrings("Night work", got.name);
    try std.testing.expectEqual(@as(usize, 2), got.used);
    try std.testing.expectEqual(@as(usize, 0), routeName(&b, &.{"--coding"}).?.used);
}

/// `garrett route`, `garrett route <style or stack>`, `garrett route --prompting <model> ...`, `garrett route save|remove <name>`.
pub fn route(ctx: *Ctx, args: []const []const u8) u8 {
    const usage_text =
        \\usage: garrett route [STACK] [--coding M] [--thinking M] [--prompting M]
        \\       garrett route save NAME [--coding M] [--thinking M] [--prompting M]
        \\       garrett route remove NAME
        \\
    ;
    var want: Change = .{};
    var i: usize = 0;
    var nb: [128]u8 = undefined;
    if (args.len > 0 and args[0].len > 0 and args[0][0] != '-') {
        const saving = std.mem.eql(u8, args[0], "save");
        const removing = std.mem.eql(u8, args[0], "remove");
        const from: usize = @intFromBool(saving or removing);
        const got = routeName(&nb, args[from..]) orelse return help(usage_text);
        if (got.used == 0) return help(usage_text);
        i = from + got.used;
        if (removing and i < args.len) return help(usage_text);
        if (saving) want.save = got.name else if (removing) want.remove = got.name else {
            const ready_made = for ([_][]const u8{ "general", "balanced", "economy" }) |s| {
                if (std.ascii.eqlIgnoreCase(s, got.name)) break s;
            } else "";
            if (ready_made.len > 0) want.style = ready_made else want.stack = got.name;
        }
    }
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cli.flagVal(args, &i, arg, "--coding")) |v| want.coding = v else if (cli.flagVal(args, &i, arg, "--thinking")) |v| want.thinking = v else if (cli.flagVal(args, &i, arg, "--prompting")) |v| want.prompting = v else return help(usage_text);
    }
    const set = args.len > 0;
    if (set and want.style.len + want.stack.len + want.save.len + want.remove.len + want.coding.len + want.thinking.len + want.prompting.len == 0) return help(usage_text);
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body: ?[]const u8 = if (set) (std.json.Stringify.valueAlloc(a, want, .{}) catch return 1) else null;
    const r = ask(Routing, ctx, a, if (set) "POST" else "GET", "/api/v1/garrett/routing", body, true) orelse return 1;
    if (!r.hosted) out("This server is in local mode, so this table is not used until you switch back (`garrett mode garrett`).\n", .{});
    out("stack      {s}\n", .{if (r.stack.len > 0) r.stack else if (std.mem.eql(u8, r.style, "custom")) "not saved (keep it: garrett route save NAME)" else r.style});
    inline for (.{
        .{ "coding", "replies and tool work" },
        .{ "thinking", "planning and summaries" },
        .{ "prompting", "short decisions between steps" },
    }) |role| {
        const picked = @field(r, role[0]);
        const now = @field(r.in_use, role[0]);
        out("{s: <9}  {s: <20}  {s}", .{ role[0], picked, role[1] });
        if (r.hosted and now.len > 0 and !std.mem.eql(u8, picked, now)) out("  (running on {s}: {s})", .{ now, if (r.known) "not offered right now" else "the service could not be asked" });
        out("\n", .{});
    }
    out("\nstacks\n", .{});
    inline for (.{ r.stacks, r.styles }) |list| {
        for (list) |s| out("  {s: <24}  {s} / {s} / {s}\n", .{ s.name, s.coding, s.thinking, s.prompting });
    }
    out("\nmodels\n", .{});
    for (r.models) |m| out("  {s: <20}  {s}{s}{s}\n", .{ m.id, if (m.available) "available" else "not available", if (m.note.len > 0) ": " else "", m.note });
    if (r.hosted and !r.known) out("  {s}\n", .{if (r.signed_in) "The service could not be asked for the full list." else "Sign in to Agent Garrett to see the others."});
    return 0;
}

// ------------------------------------------------------------------------------ mode

const Mode = struct { private: bool = false, hosted: bool = false, signed_in: bool = false, can_change: bool = false, saved: bool = true };
const Found = struct { sources: []const Source = &.{} };
const Source = struct { kind: []const u8 = "", name: []const u8 = "", base_url: []const u8 = "", models: []const []const u8 = &.{} };

/// Whether the running server is in private mode; null when it cannot say (not running, or an older version).
pub fn isPrivate(ctx: *Ctx) ?bool {
    const resp = cli.call(ctx, "GET", "/api/v1/garrett/mode", null, 8, false) catch return null;
    defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
    if (resp.status != 200) return null;
    const p = std.json.parseFromSlice(Mode, ctx.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return null;
    defer p.deinit();
    return p.value.private;
}

pub const Endpoint = struct { base: []const u8, model: []const u8 };

/// The first endpoint the running server found that names a model and needs no key typed here. `a`'s.
pub fn firstFound(ctx: *Ctx, a: std.mem.Allocator) ?Endpoint {
    const resp = cli.call(ctx, "GET", "/api/v1/garrett/inference", null, 30, false) catch return null;
    defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
    if (resp.status != 200) return null;
    const text = a.dupe(u8, resp.body) catch return null;
    printable(text);
    return pickFound(std.json.parseFromSliceLeaky(Found, a, text, .{ .ignore_unknown_fields = true }) catch return null);
}

/// The server's own default comes before a runtime that merely answered: someone chose it.
fn pickFound(f: Found) ?Endpoint {
    for ([_][]const u8{ "default", "local" }) |kind| {
        for (f.sources) |s| if (std.mem.eql(u8, s.kind, kind) and s.models.len > 0) return .{ .base = s.base_url, .model = s.models[0] };
    }
    return null;
}

pub const Switched = enum { switched, not_saved, failed };

/// Ask the running server to switch. Nothing is started for it: a server that is not running has no mode to switch.
pub fn setMode(ctx: *Ctx, private: bool) Switched {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const m = ask(Mode, ctx, arena.allocator(), "POST", "/api/v1/garrett/mode", if (private) "{\"private\":true}" else "{\"private\":false}", false) orelse return .failed;
    if (m.private != private) return .failed;
    return if (m.saved) .switched else .not_saved;
}

/// Whether the word asks for the owner's own models (true) or for Agent Garrett (false). The first names of the two
/// modes, `private` and `hosted`, keep working.
fn modeWord(word: []const u8) ?bool {
    for ([_][]const u8{ "local", "private" }) |w| if (std.mem.eql(u8, word, w)) return true;
    for ([_][]const u8{ "garrett", "hosted" }) |w| if (std.mem.eql(u8, word, w)) return false;
    return null;
}

test "both modes answer to their names, the first ones too" {
    try std.testing.expect(modeWord("local").? and modeWord("private").?);
    try std.testing.expect(!modeWord("garrett").? and !modeWord("hosted").?);
    try std.testing.expect(modeWord("offline") == null);
}

/// `garrett mode [garrett|local]`.
pub fn mode(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len > 1) return help("usage: garrett mode [garrett|local]\n");
    if (args.len == 1) {
        const private = modeWord(args[0]) orelse return help("usage: garrett mode [garrett|local]\n");
        // With nothing running there is nothing to switch; say how to start it in that mode.
        const before = isPrivate(ctx) orelse {
            if (private) out("garrett is not running. Start it in local mode: garrett --local\n", .{}) else out("garrett is not running. Start it (`garrett`), then run this again.\n", .{});
            return 1;
        };
        switch (setMode(ctx, private)) {
            .failed => return 1,
            .not_saved => out("Switched, but the choice could not be saved: the next start comes up in the other mode.\n", .{}),
            .switched => if (before == private) out("Already in {s} mode.\n", .{if (private) "local" else "Agent Garrett"}),
        }
    }
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const m = ask(Mode, ctx, a, "GET", "/api/v1/garrett/mode", null, true) orelse return 1;
    if (!m.private) {
        out("Agent Garrett: model requests go to Agent Garrett, on your account ({s}).\n", .{if (m.signed_in) "signed in" else "not signed in yet: garrett login"});
        out("Use your own models instead: garrett mode local\n", .{});
        return 0;
    }
    out("local: model requests go to your own models, never to the hosted one.\n", .{});
    out("Back to Agent Garrett: garrett mode garrett ({s})\n\n", .{if (m.signed_in) "you are signed in" else "then sign in: garrett login"});
    if (!m.can_change) return 0;
    const f = ask(Found, ctx, a, "GET", "/api/v1/garrett/inference", null, false) orelse return 1;
    if (f.sources.len == 0) {
        out("No model was found on this computer or in its settings. Start a local runtime such as Ollama, or add a provider under Settings > Models.\n", .{});
        return 0;
    }
    out("found\n", .{});
    for (f.sources) |s| {
        out("  {s}  {s}\n", .{ s.name, s.base_url });
        for (s.models[0..@min(s.models.len, 8)]) |id| out("      {s}\n", .{id});
        if (s.models.len > 8) out("      and {d} more\n", .{s.models.len - 8});
    }
    return 0;
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "a bar is empty for nothing, shows the smallest use, and never runs past its end" {
    var b: [BAR]u8 = undefined;
    try tt.expectEqual(@as(usize, 0), std.mem.count(u8, bar(&b, 0, 100), "#"));
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, bar(&b, 1, 100000), "#"));
    try tt.expectEqual(@as(usize, BAR / 2), std.mem.count(u8, bar(&b, 50, 100), "#"));
    try tt.expectEqual(@as(usize, BAR), std.mem.count(u8, bar(&b, 900, 100), "#"));
    try tt.expectEqual(@as(usize, 0), std.mem.count(u8, bar(&b, 5, 0), "#"));
}

test "the model used when none is named: the server's default, else the first runtime that lists one" {
    const ids: []const []const u8 = &.{ "a", "b" };
    const runtime: Source = .{ .kind = "local", .base_url = "http://127.0.0.1:1234/v1", .models = ids };
    const empty: Source = .{ .kind = "local", .base_url = "http://127.0.0.1:11434/v1" };
    const key: Source = .{ .kind = "key", .base_url = "https://provider.example/v1", .models = ids };
    const default: Source = .{ .kind = "default", .base_url = "http://127.0.0.1:9/v1", .models = ids[1..] };
    try tt.expect(pickFound(.{ .sources = &.{ empty, key } }) == null); // a provider that costs money is never assumed
    try tt.expectEqualStrings("http://127.0.0.1:1234/v1", pickFound(.{ .sources = &.{ empty, runtime } }).?.base);
    try tt.expectEqualStrings("b", pickFound(.{ .sources = &.{ runtime, default } }).?.model);
}

test "a pasted address gives the sign-in reply's two values and nothing else" {
    const full = readReply("http://127.0.0.1:8787/api/v1/oauth/garrett/callback?code=ab-C_9.~%2B&state=st-1_x");
    try tt.expectEqualStrings("ab-C_9.~%2B", full.ok.code);
    try tt.expectEqualStrings("st-1_x", full.ok.state);
    // The order, a fragment, other parameters and a bare query are all the same reply.
    const bare = readReply("iss=x&state=s1&code=c1#top");
    try tt.expectEqualStrings("c1", bare.ok.code);
    try tt.expectEqualStrings("s1", bare.ok.state);
    try tt.expectEqualStrings("The sign-in was cancelled.", readReply("http://127.0.0.1:8787/cb?error=access_denied&state=s1").refused);
    try tt.expectEqualStrings("Agent Garrett refused the sign-in.", readReply("?error=server_error&code=c1&state=s1").refused);
    // Missing, empty, too long, or holding a character that could start another parameter, a path or a header.
    for ([_][]const u8{
        "",                         "http://127.0.0.1:8787/",          "?code=c1",                 "?state=s1",
        "?code=&state=s1",          "?code=c1&state=",                 "?code=c 1&state=s1",       "?code=c1&state=s1/../x",
        "?code=c1&state=s1\r\nX: y", "?code=c1&state=s1?x=1",           "?code=c1;x&state=s1",      "?code=" ++ "a" ** 513 ++ "&state=s1",
        "?code=c1&state=s1\"",      "?code=c1&state=s+1",
    }) |bad| try tt.expect(readReply(bad) == .none);
}

test "the sign-in page is opened only where a browser would show, and only an https address is printed" {
    var env = std.process.Environ.Map.init(tt.allocator);
    defer env.deinit();
    try tt.expect(showsBrowser(&env, .windows) and showsBrowser(&env, .macos));
    try tt.expect(!showsBrowser(&env, .linux));
    try env.put("DISPLAY", "");
    try tt.expect(!showsBrowser(&env, .linux));
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    try tt.expect(showsBrowser(&env, .linux));
    try tt.expect(pageAddress("https://example.org/authorize?response_type=code&state=a-b"));
    for ([_][]const u8{ "", "http://example.org/authorize", "https://a/\x1b[2J", "https://a/ b", "https://a/\nb", "javascript:alert(1)", "https://a/" ++ "b" ** 2000 }) |bad| try tt.expect(!pageAddress(bad));
}

test "counts are grouped by thousands" {
    var b: [32]u8 = undefined;
    for ([_]struct { i64, []const u8 }{ .{ 0, "0" }, .{ 999, "999" }, .{ 1000, "1,000" }, .{ 1234567, "1,234,567" }, .{ -4, "0" } }) |c| try tt.expectEqualStrings(c[1], grouped(&b, c[0]));
}

test "an account can spend until its plan ends or both its allowance and its credits are gone" {
    const paid: Account = .{ .signed_in = true, .known = true, .active = true, .plan = "agent", .month_on = true, .month_limit = 5000, .month_remaining = 5000, .wallet = 0 };
    try tt.expect(paid.canSpend());
    var spent = paid;
    spent.month_remaining = 0;
    try tt.expect(!spent.canSpend());
    spent.wallet = 800; // purchased credits carry it on
    try tt.expect(spent.canSpend());
    var ended = paid;
    ended.active = false;
    try tt.expect(!ended.canSpend());
    // a day's ceiling that credits do not lift stops it whatever was bought
    var capped = paid;
    capped.day_on = true;
    capped.day_remaining = 0;
    capped.day_extra = 0;
    capped.wallet = 800;
    try tt.expect(!capped.canSpend());
    try tt.expect(!(Account{}).canSpend()); // never read
}

test "a stopped account is told why, and the one command that ends the stop" {
    const plans_list = [_]Plan{
        .{ .id = "chat", .name = "Chat", .cents = 900, .daily = 100 },
        .{ .id = "agent", .name = "Agent", .cents = 2900, .daily = 500 },
        .{ .id = "max", .name = "Max", .cents = 9900, .daily = 2000 },
        .{ .id = "family", .name = "Family", .cents = 4900, .daily = 500 },
    };
    var sb: [200]u8 = undefined;
    var nb: [200]u8 = undefined;
    // out of the month's credits, with a pack on offer: buy the pack, named with its price and never "CAD $"
    const out_month: Account = .{ .signed_in = true, .known = true, .active = true, .plan = "agent", .month_on = true, .month_limit = 5000, .month_remaining = 0, .wallet = 0, .pack_credits = 800, .pack_cents = 500, .pack_currency = "cad", .plans = &plans_list, .checked_at = 1000, .month_reset = 1000 + 3 * 86400 };
    try tt.expectEqual(Account.Door.credits, out_month.stopDoor().?);
    try tt.expectEqualStrings("Out of credits. They renew in about 3 days", out_month.stopLine(&sb).?);
    try tt.expectEqualStrings("Buy 800 credits for CAD 5.00: garrett billing credits", out_month.nextStep(&nb, false).?);
    try tt.expectEqualStrings("Buy 800 credits for CAD 5.00: /buy", out_month.nextStep(&nb, true).?);
    // today's requests used up on a plan with a roomier one above it: the cheapest that allows more a day, never Family
    const out_day: Account = .{ .signed_in = true, .known = true, .active = true, .plan = "chat", .day_on = true, .day_limit = 100, .day_remaining = 0, .wallet = 0, .plans = &plans_list, .checked_at = 1000, .day_reset = 1000 + 7200 };
    try tt.expectEqual(Account.Door.upgrade, out_day.stopDoor().?);
    try tt.expectEqualStrings("Today's requests are used up. New ones in about 2 h", out_day.stopLine(&sb).?);
    try tt.expectEqualStrings("The Agent plan allows 500 requests a day: garrett billing plan agent", out_day.nextStep(&nb, false).?);
    // no plan at all: the plans
    const none: Account = .{ .signed_in = true, .known = true, .plans = &plans_list };
    try tt.expectEqual(Account.Door.plans, none.stopDoor().?);
    try tt.expectEqualStrings("No active plan", none.stopLine(&sb).?);
    try tt.expectEqualStrings("See the plans: garrett billing plans", none.nextStep(&nb, false).?);
    // an account that can spend is told nothing
    const fine: Account = .{ .signed_in = true, .known = true, .active = true, .plan = "agent", .month_on = true, .month_limit = 5000, .month_remaining = 4000 };
    try tt.expect(fine.stopDoor() == null and fine.stopLine(&sb) == null and fine.nextStep(&nb, false) == null);
}

test "the credit pack is quoted with its currency code, or without a price when the service names none" {
    var b: [64]u8 = undefined;
    try tt.expectEqualStrings("800 credits for CAD 5.00", (Account{ .pack_credits = 800, .pack_cents = 500, .pack_currency = "CAD" }).packLine(&b));
    try tt.expectEqualStrings("800 credits for USD 4.05", (Account{ .pack_credits = 800, .pack_cents = 405, .pack_currency = "usd" }).packLine(&b));
    try tt.expectEqualStrings("800 credits", (Account{ .pack_credits = 800, .pack_cents = 500, .pack_currency = "" }).packLine(&b));
    try tt.expectEqualStrings("800 credits", (Account{ .pack_credits = 800, .pack_cents = 500, .pack_currency = "EUR" }).packLine(&b));
    try tt.expectEqualStrings("", (Account{}).packLine(&b));
    for ([_]Account{ .{ .pack_credits = 800, .pack_cents = 500, .pack_currency = "CAD" }, .{ .pack_credits = 800, .pack_cents = 405, .pack_currency = "usd" } }) |a| {
        try tt.expect(std.mem.indexOfScalar(u8, a.packLine(&b), '$') == null);
    }
}

test "the usage line counts down what is left, and names bought credits when the plan's own are gone" {
    var b: [120]u8 = undefined;
    const a: Account = .{ .known = true, .active = true, .month_on = true, .month_limit = 5000, .month_remaining = 3200, .wallet = 0 };
    try tt.expectEqualStrings("3200 of 5000 credits left", a.usageLine(&b).?);
    try tt.expectEqual(Account.Level.fine, a.left().?.level);
    var low = a;
    low.month_remaining = 900;
    try tt.expectEqual(Account.Level.low, low.left().?.level);
    var bought = a;
    bought.month_remaining = 0;
    bought.wallet = 640;
    try tt.expectEqualStrings("Using purchased credits: 640 left", bought.usageLine(&b).?);
    const unlimited: Account = .{ .known = true, .active = true, .day_on = true, .day_used = 30, .day_limit = -1, .day_remaining = -1 };
    try tt.expectEqualStrings("30 requests today, no limit", unlimited.usageLine(&b).?);
    try tt.expectEqualStrings("No active plan", (Account{ .known = true }).usageLine(&b).?);
    try tt.expect((Account{}).usageLine(&b) == null);
}

test "managing billing opens the account's own billing page, never another site's" {
    var a: Account = .{ .url_billing = "https://agent.garrettstimpson.ca/dashboard#billing-panel" };
    try tt.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard#billing-panel", a.billingPage().?);
    a.url_billing = "https://billing.stripe.com/p/session/x";
    try tt.expect(a.billingPage() == null);
    a.url_billing = "https://agent.garrettstimpson.ca.evil.example/dashboard";
    try tt.expect(a.billingPage() == null);
    a.url_billing = "";
    try tt.expect(a.billingPage() == null);
}

test "a billing page's watch ends on a purchase or a plan change, never on credits being spent" {
    try tt.expect(billingChanged(7, 0, 7, 800)); // credits bought
    try tt.expect(billingChanged(7, -1, 7, 800)); // from "not reported"
    try tt.expect(!billingChanged(7, 800, 7, 640)); // spent
    try tt.expect(!billingChanged(7, -1, 7, 0)); // a first report of none
    try tt.expect(billingChanged(7, 0, 9, 0)); // the plan or its standing moved
    const before: Account = .{ .known = true, .active = true, .plan = "chat", .day_limit = 100 };
    var after = before;
    after.plan = "agent";
    after.day_limit = 500;
    try tt.expect(before.mark() != after.mark());
    var used = before;
    used.day_used = 40;
    used.day_remaining = 60;
    try tt.expectEqual(before.mark(), used.mark()); // use alone moves nothing
    try tt.expectEqual(@as(i64, 5), billingEvery(0));
    try tt.expectEqual(@as(i64, 20), billingEvery(300));
}
