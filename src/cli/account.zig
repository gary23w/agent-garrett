//! cli/account.zig: the signed-in account from the command line. What has been used and what is left (`usage`), the
//! billing pages (`billing`), which model each role runs on (`route`), and whether this server uses the hosted models
//! or the owner's own (`mode`). Every verb is a thin caller of the same routes the desk uses (config/garrett_*.zig),
//! so both show one account and change one table.

const std = @import("std");
const cli = @import("../cli.zig");

const Ctx = cli.Ctx;
const out = cli.out;

/// A route's JSON answer, read into `T`. Null when there is none to read; the reason has been printed.
fn ask(comptime T: type, ctx: *Ctx, a: std.mem.Allocator, method: []const u8, path: []const u8, body: ?[]const u8, autostart: bool) ?T {
    const resp = cli.call(ctx, method, path, body, 40, autostart) catch {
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

/// Names and notes in an answer come from the service and go to a terminal, which obeys control characters. Blank
/// them in the JSON text, escaped or raw, without changing its length: tab and newline stay.
fn printable(json: []u8) void {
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

const signed_out = "Not signed in to Agent Garrett. Open the app (`garrett`) and sign in under Settings.\n";

// ------------------------------------------------------------------------------ usage

const Plan = struct { id: []const u8 = "", name: []const u8 = "", cents: i64 = 0 };
const Account = struct {
    signed_in: bool = false,
    known: bool = false,
    active: bool = false,
    plan: []const u8 = "",
    plan_name: []const u8 = "",
    day_on: bool = false,
    day_used: i64 = 0,
    day_limit: i64 = -1,
    day_remaining: i64 = -1,
    month_on: bool = false,
    month_limit: i64 = 0,
    month_used: i64 = 0,
    month_remaining: i64 = 0,
    wallet: i64 = -1,
    plans: []const Plan = &.{},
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
    const acct = ask(Account, ctx, a, "GET", "/api/v1/garrett/account?refresh=1", null, true) orelse return 1;
    if (!acct.signed_in) {
        out(signed_out, .{});
        return 1;
    }
    if (!acct.known) {
        out("Agent Garrett could not be reached, so your usage is not known right now.\n", .{});
        return 1;
    }
    out("plan      {s}\n", .{if (!acct.active) "no active plan (see `garrett billing plans`)" else if (acct.plan_name.len > 0) acct.plan_name else acct.plan});
    var bb: [BAR]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    if (acct.month_on and acct.month_limit > 0) out("month     {s}  {s} of {s} credits left\n", .{ bar(&bb, acct.month_used, acct.month_limit), grouped(&b1, acct.month_remaining), grouped(&b2, acct.month_limit) });
    if (acct.day_on and acct.day_limit > 0 and acct.day_remaining >= 0) out("today     {s}  {s} of {s} requests left\n", .{ bar(&bb, acct.day_used, acct.day_limit), grouped(&b1, acct.day_remaining), grouped(&b2, acct.day_limit) });
    if (acct.active and acct.day_on and acct.day_remaining < 0) out("today     {s} requests, no limit\n", .{grouped(&b1, acct.day_used)});
    if (acct.wallet >= 0) out("bought    {s} credits left\n", .{grouped(&b1, acct.wallet)});

    const u = ask(Usage, ctx, a, "GET", "/api/v1/garrett/usage?refresh=1", null, false) orelse return 1;
    if (!u.known) {
        out("\nDaily history is not available from the service right now.\n", .{});
        return 0;
    }
    if (u.days.len == 0) {
        out("\nNo requests yet.\n", .{});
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
    out("\nBuy credits: garrett billing credits    Change plan: garrett billing plans\n", .{});
    return 0;
}

fn help(text: []const u8) u8 {
    out("{s}", .{text});
    return 2;
}

// ------------------------------------------------------------------------------ billing

/// `garrett billing [credits | plans | plan <name> | manage]`. Opens the page in the browser; nothing is charged or
/// changed until the owner confirms there.
pub fn billing(ctx: *Ctx, args: []const []const u8) u8 {
    const what = if (args.len > 0) args[0] else "manage";
    const eql = std.mem.eql;
    const is_plan = eql(u8, what, "plan");
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (eql(u8, what, "plans") or (is_plan and args.len < 2)) return plans(ctx, a);
    if (!is_plan and (args.len > 1 or (!eql(u8, what, "credits") and !eql(u8, what, "manage")))) return help("usage: garrett billing [credits | plans | plan <name> | manage]\n");
    if (is_plan and args.len > 2) return help("usage: garrett billing plan <name>\n");
    var lower: [32]u8 = undefined;
    const name: []const u8 = if (!is_plan) "" else if (args[1].len <= lower.len) std.ascii.lowerString(&lower, args[1]) else return plans(ctx, a);
    const body = std.json.Stringify.valueAlloc(a, .{ .intent = what, .plan = name }, .{}) catch return 1;
    const Link = struct { ok: bool = false, url: []const u8 = "", reason: []const u8 = "", err: []const u8 = "" };
    const l = ask(Link, ctx, a, "POST", "/api/v1/garrett/billing", body, true) orelse return 1;
    if (!l.ok or !@import("../config/garrett_account.zig").billingUrlAllowed(l.url)) {
        out("{s}\n", .{if (l.err.len > 0) l.err else "The billing page could not be opened."});
        return 1;
    }
    if (l.reason.len > 0) out("{s}\n", .{l.reason});
    out("Opening in your browser. You confirm there before anything is charged or changed.\n{s}\n", .{l.url});
    cli.openInBrowser(ctx, l.url);
    return 0;
}

fn plans(ctx: *Ctx, a: std.mem.Allocator) u8 {
    const acct = ask(Account, ctx, a, "GET", "/api/v1/garrett/account", null, true) orelse return 1;
    if (!acct.signed_in) {
        out(signed_out, .{});
        return 1;
    }
    if (acct.plans.len == 0) {
        out("The plans could not be read from the service. Try again in a moment.\n", .{});
        return 1;
    }
    out("{s: <12}  {s: <16}  {s}\n", .{ "NAME", "PLAN", "CAD PER MONTH" });
    for (acct.plans) |p| {
        const yours = acct.active and std.mem.eql(u8, p.id, acct.plan);
        out("{s: <12}  {s: <16}  {d}.{d:0>2}{s}\n", .{ p.id, p.name, @as(u64, @intCast(@divTrunc(@max(p.cents, 0), 100))), @as(u64, @intCast(@mod(@max(p.cents, 0), 100))), if (yours) "   your plan" else "" });
    }
    out("\nStart or change: garrett billing plan <name>\n", .{});
    return 0;
}

// ------------------------------------------------------------------------------ route

const Roles = struct { coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };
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
    models: []const Label = &.{},
};

/// `garrett route`, `garrett route <style>`, `garrett route --prompting <model> ...`.
pub fn route(ctx: *Ctx, args: []const []const u8) u8 {
    const usage_text = "usage: garrett route [general|balanced|economy] [--coding M] [--thinking M] [--prompting M]\n";
    var want: struct { style: []const u8 = "", coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" } = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cli.flagVal(args, &i, arg, "--coding")) |v| want.coding = v else if (cli.flagVal(args, &i, arg, "--thinking")) |v| want.thinking = v else if (cli.flagVal(args, &i, arg, "--prompting")) |v| want.prompting = v else if (i == 0 and arg.len > 0 and arg[0] != '-') want.style = arg else return help(usage_text);
    }
    const set = args.len > 0;
    if (set and want.style.len + want.coding.len + want.thinking.len + want.prompting.len == 0) return help(usage_text);
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body: ?[]const u8 = if (set) (std.json.Stringify.valueAlloc(a, want, .{}) catch return 1) else null;
    const r = ask(Routing, ctx, a, if (set) "POST" else "GET", "/api/v1/garrett/routing", body, true) orelse return 1;
    if (!r.hosted) out("This server is in private mode, so this table is not used until you switch back (`garrett mode hosted`).\n", .{});
    out("style      {s}\n", .{r.style});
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

/// `garrett mode [private|hosted]`.
pub fn mode(ctx: *Ctx, args: []const []const u8) u8 {
    if (args.len > 1) return help("usage: garrett mode [private|hosted]\n");
    if (args.len == 1) {
        const private = std.mem.eql(u8, args[0], "private");
        if (!private and !std.mem.eql(u8, args[0], "hosted")) return help("usage: garrett mode [private|hosted]\n");
        // With nothing running there is nothing to switch; say how to start it in that mode.
        const before = isPrivate(ctx) orelse {
            if (private) out("garrett is not running. Start it in private mode: garrett --private\n", .{}) else out("garrett is not running. Start it (`garrett`), then run this again.\n", .{});
            return 1;
        };
        switch (setMode(ctx, private)) {
            .failed => return 1,
            .not_saved => out("Switched, but the choice could not be saved: the next start comes up in the other mode.\n", .{}),
            .switched => if (before == private) out("Already in {s} mode.\n", .{args[0]}),
        }
    }
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const m = ask(Mode, ctx, a, "GET", "/api/v1/garrett/mode", null, true) orelse return 1;
    if (!m.private) {
        out("hosted: model requests go to Agent Garrett, on your account ({s}).\n", .{if (m.signed_in) "signed in" else "not signed in yet: open the app and sign in under Settings"});
        out("Use your own models instead: garrett mode private\n", .{});
        return 0;
    }
    out("private: model requests go to your own models, never to the hosted one.\n", .{});
    out("Back to Agent Garrett: garrett mode hosted ({s})\n\n", .{if (m.signed_in) "you are signed in" else "then sign in under Settings"});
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

test "counts are grouped by thousands" {
    var b: [32]u8 = undefined;
    for ([_]struct { i64, []const u8 }{ .{ 0, "0" }, .{ 999, "999" }, .{ 1000, "1,000" }, .{ 1234567, "1,234,567" }, .{ -4, "0" } }) |c| try tt.expectEqualStrings(c[1], grouped(&b, c[0]));
}
