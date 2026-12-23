//! garrett_account.zig — the signed-in Agent Garrett account, as the web dashboard shows it.
//!
//! The service's `garrett_account` tool answers the plan and what it allows, the hosted model allowance and
//! credits, the workspace, and where billing is managed. This reads it with the sign-in's token and serves a
//! flat copy to the desk:
//!
//!   GET /api/v1/garrett/account[?refresh=1]
//!
//! Nothing here is the app's own: the plan names and prices are the service's price list, read each time, and
//! `member` means an active Max plan or the operator's admin account. The desk shows these and decides
//! what a membership opens (desk/src/garrett.zig); buying and changing a plan happen in the dashboard.
//!
//! The answer is kept for FRESH_S so the desk's poll is not one service call each. No copy is written to disk.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const garrett = @import("../worker/garrett.zig"); // rpc: the one MCP call
const garrett_oauth = @import("garrett_oauth.zig");
const garrett_seal = @import("garrett_seal.zig"); // the signed-in account's chats opened, the others' sealed
const sched = @import("../worker/sched.zig"); // scheduled runs the account refused, woken when it can pay (mutual import)
const App = http.App;

const FRESH_S: i64 = 60;

/// The account, flattened. Every string is a slice of the buffers below it.
pub const Account = struct {
    ok: bool = false,
    plan: []const u8 = "",
    plan_name: []const u8 = "",
    member: bool = false,
    active: bool = false,
    agent_active: bool = false,
    chat_active: bool = false,
    email: []const u8 = "",
    workspace: []const u8 = "",
    access_until: i64 = 0,
    cancel: bool = false,
    saved_chats: i64 = -1,
    day_on: bool = false,
    day_used: i64 = 0,
    day_limit: i64 = -1,
    day_remaining: i64 = -1,
    day_reset: i64 = 0,
    month_on: bool = false,
    month_limit: i64 = 0,
    month_used: i64 = 0,
    month_remaining: i64 = 0,
    month_reset: i64 = 0,
    wallet: i64 = -1,
    day_extra: i64 = -1, // requests bought credits still allow today past the plan's own; -1: not reported
    pack_credits: i64 = 0,
    pack_cents: i64 = 0,
    pack_currency: []const u8 = "",
    agent_name: []const u8 = "",
    agent_cents: i64 = 0,
    max_name: []const u8 = "",
    max_cents: i64 = 0,
    url_billing: []const u8 = "",
    url_chat: []const u8 = "",
    url_dashboard: []const u8 = "",
    /// Every plan a billing link can start or change to, in the service's order, with its name and monthly price.
    plans: [PLANS.len]Plan = [_]Plan{.{}} ** PLANS.len,
    n_plans: usize = 0,
};

pub const Plan = struct { id: []const u8 = "", name: []const u8 = "", cents: i64 = 0, daily: i64 = 0 };
/// The plans the billing route takes.
const PLANS = [_][]const u8{ "chat", "agent", "security", "max", "family" };

fn buyable(id: []const u8) bool {
    for (PLANS) |p| if (std.mem.eql(u8, p, id)) return true;
    return false;
}

fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

fn obj(v: std.json.Value, key: []const u8) std.json.Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

fn str(v: std.json.Value, key: []const u8) []const u8 {
    const got = obj(v, key);
    return if (got == .string) got.string else "";
}

fn flag(v: std.json.Value, key: []const u8) bool {
    const got = obj(v, key);
    return got == .bool and got.bool;
}

/// Above any real count, and small enough that what is drawn from one (a bar, a sum) cannot overflow.
const MOST = 9_000_000_000_000_000;

/// A count, or `absent` when the service sent null (no limit) or nothing.
fn int(v: std.json.Value, key: []const u8, absent: i64) i64 {
    return switch (obj(v, key)) {
        .integer => |n| std.math.clamp(n, -MOST, MOST),
        .float => |f| if (f >= 0 and f < 9.0e15) @intFromFloat(f) else absent,
        else => absent,
    };
}

/// The service's answer (the tool's structured result), flattened. Strings point into `v`.
pub fn flatten(v: std.json.Value) Account {
    const billing = obj(v, "billing");
    if (billing != .object or obj(billing, "active") != .bool) return .{};
    var a: Account = .{ .ok = true };
    a.plan = str(billing, "plan");
    a.active = flag(billing, "active");
    a.agent_active = flag(billing, "agent_active");
    a.chat_active = flag(billing, "chat_active");
    a.access_until = int(billing, "access_until", 0);
    a.cancel = flag(billing, "cancel_at_period_end");
    a.saved_chats = int(billing, "saved_chats", -1);
    a.member = (a.active and std.mem.eql(u8, a.plan, "max")) or std.mem.eql(u8, a.plan, "admin");
    a.email = str(v, "email");
    a.workspace = str(obj(v, "workspace"), "label");

    const plans = obj(v, "plans");
    a.plan_name = str(obj(plans, a.plan), "name");
    a.agent_name = str(obj(plans, "agent"), "name");
    a.agent_cents = int(obj(plans, "agent"), "amount_cad", 0);
    a.max_name = str(obj(plans, "max"), "name");
    a.max_cents = int(obj(plans, "max"), "amount_cad", 0);
    if (plans == .object) {
        var it = plans.object.iterator();
        while (it.next()) |e| {
            const name = str(e.value_ptr.*, "name");
            const cents = int(e.value_ptr.*, "amount_cad", 0);
            if (!buyable(e.key_ptr.*) or name.len == 0 or cents <= 0) continue;
            a.plans[a.n_plans] = .{ .id = e.key_ptr.*, .name = name, .cents = cents, .daily = int(e.value_ptr.*, "daily_model_calls", 0) };
            a.n_plans += 1;
        }
    }

    const allowance = obj(v, "model_allowance");
    if (flag(allowance, "available")) {
        a.day_on = true;
        a.day_used = int(allowance, "used", 0);
        a.day_limit = int(allowance, "limit", -1);
        a.day_remaining = int(allowance, "remaining", -1);
        a.day_reset = int(allowance, "reset_at", 0);
    }
    const month = obj(allowance, "resources");
    if (flag(month, "enabled")) {
        // The app spends AI credits only. Where the service breaks the month down, count that part alone:
        // its total also holds hosted-compute credits, which would read as credits left after AI ran out.
        const ai = obj(obj(month, "buckets"), "ai");
        const bucket = if (ai == .object) ai else month;
        a.month_limit = int(bucket, "limit", -1);
        a.month_used = int(bucket, "used", 0);
        a.month_remaining = int(bucket, "remaining", -1);
        a.month_reset = int(month, "reset_at", 0);
        // Unreported and unlimited allowances must never look like an exhausted balance.
        a.month_on = a.month_remaining >= 0;
    }
    const credits = obj(allowance, "credits");
    a.wallet = int(credits, "balance", -1);
    a.day_extra = int(credits, "additional_requests", -1);
    const offer = obj(credits, "offer");
    a.pack_credits = int(offer, "credits", 0);
    a.pack_cents = int(offer, "amount", 0);
    a.pack_currency = str(offer, "currency");

    const links = obj(v, "links");
    a.url_billing = str(links, "billing");
    a.url_chat = str(links, "chat");
    a.url_dashboard = str(links, "dashboard");
    return a;
}

/// The flat JSON the desk reads. `signed_in` false means there is no account to show.
pub fn render(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), signed_in: bool, a: Account, checked_at: i64) !void {
    try out.print(gpa, "{{\"ok\":true,\"signed_in\":{},\"known\":{},\"plan\":", .{ signed_in, a.ok });
    try http.jstr(gpa, out, a.plan);
    try out.appendSlice(gpa, ",\"plan_name\":");
    try http.jstr(gpa, out, a.plan_name);
    try out.print(gpa, ",\"member\":{},\"active\":{},\"agent_active\":{},\"chat_active\":{},\"email\":", .{ a.member, a.active, a.agent_active, a.chat_active });
    try http.jstr(gpa, out, a.email);
    try out.appendSlice(gpa, ",\"workspace\":");
    try http.jstr(gpa, out, a.workspace);
    try out.print(gpa, ",\"access_until\":{d},\"cancel\":{},\"saved_chats\":{d}", .{ a.access_until, a.cancel, a.saved_chats });
    try out.print(gpa, ",\"day_on\":{},\"day_used\":{d},\"day_limit\":{d},\"day_remaining\":{d},\"day_reset\":{d}", .{ a.day_on, a.day_used, a.day_limit, a.day_remaining, a.day_reset });
    try out.print(gpa, ",\"month_on\":{},\"month_limit\":{d},\"month_used\":{d},\"month_remaining\":{d},\"month_reset\":{d}", .{ a.month_on, a.month_limit, a.month_used, a.month_remaining, a.month_reset });
    try out.print(gpa, ",\"day_extra\":{d}", .{a.day_extra});
    try out.print(gpa, ",\"wallet\":{d},\"pack_credits\":{d},\"pack_cents\":{d},\"pack_currency\":", .{ a.wallet, a.pack_credits, a.pack_cents });
    try http.jstr(gpa, out, a.pack_currency);
    try out.appendSlice(gpa, ",\"agent_name\":");
    try http.jstr(gpa, out, a.agent_name);
    try out.print(gpa, ",\"agent_cents\":{d},\"max_name\":", .{a.agent_cents});
    try http.jstr(gpa, out, a.max_name);
    try out.print(gpa, ",\"max_cents\":{d},\"url_billing\":", .{a.max_cents});
    try http.jstr(gpa, out, a.url_billing);
    try out.appendSlice(gpa, ",\"url_chat\":");
    try http.jstr(gpa, out, a.url_chat);
    try out.appendSlice(gpa, ",\"url_dashboard\":");
    try http.jstr(gpa, out, a.url_dashboard);
    try out.appendSlice(gpa, ",\"plans\":[");
    for (a.plans[0..a.n_plans], 0..) |p, i| {
        try out.appendSlice(gpa, if (i == 0) "{\"id\":" else ",{\"id\":");
        try http.jstr(gpa, out, p.id);
        try out.appendSlice(gpa, ",\"name\":");
        try http.jstr(gpa, out, p.name);
        try out.print(gpa, ",\"cents\":{d},\"daily\":{d}}}", .{ p.cents, p.daily });
    }
    try out.print(gpa, "],\"checked_at\":{d}}}", .{checked_at});
}

// ------------------------------------------------------------------------------ the kept answer

var kept_mtx: std.Io.Mutex = .init;
var kept_uid: u64 = 0;
var kept_owner: ?garrett_seal.OwnerKey = null;

/// Only a service-confirmed account in this process may identify a backup source.
pub fn confirmedOwner(io: std.Io, uid: u64) ?garrett_seal.OwnerKey {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    return if (kept_uid == uid and kept_len != 0) kept_owner else null;
}

var kept_at: i64 = 0;
var kept_len: usize = 0;
var kept: [4096]u8 = undefined;
var kept_fp: u64 = 0; // fingerprint() of the kept answer

fn keptFor(io: std.Io, uid: u64, out: *[4096]u8) ?[]const u8 {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    if (kept_len == 0 or kept_uid != uid or nowS(io) - kept_at >= FRESH_S) return null;
    @memcpy(out[0..kept_len], kept[0..kept_len]);
    return out[0..kept_len];
}

fn keep(io: std.Io, uid: u64, body: []const u8, member: bool, gen: u64, email: []const u8, fp: u64) void {
    if (body.len > kept.len) return;
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    if (gen != garrett_seal.generation()) return;
    last_uid = uid;
    last_member = member;
    @memcpy(kept[0..body.len], body);
    kept_len = body.len;
    kept_uid = uid;
    kept_owner = garrett_seal.ownerKey(email);
    kept_at = nowS(io);
    kept_fp = fp;
}

// ------------------------------------------------------------------------------ runs waiting on the account
//
// A scheduled run the account refused (signed out, no active plan, or the allowance and the credits spent) is
// paused, not failed (sched.recordBillingPause). It runs again as soon as an answer from the service shows the
// account CHANGED since the refusal and able to pay: credits bought, a plan started, a sign-in, a new day's or
// month's allowance. "Changed", and not only "able to pay": credits can be left while the daily request cap
// still refuses, and waking on every poll would then start a refused run every minute. Kept in memory: after a
// start, the first answer that can pay wakes whatever is still paused on disk.

var wait_fp: ?u64 = 0; // the account as it stood at the refusal; 0: not read then; null: no run waits
var wait_uid: ?u64 = null; // whose runs wait; null: anyone's (after a start)

/// What a refused run waits to see change: the plan and its standing, the allowances, the credits. Never 0.
fn fingerprint(a: Account) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(a.plan);
    h.update(&[_]u8{ @intFromBool(a.ok), @intFromBool(a.active), @intFromBool(a.agent_active), @intFromBool(a.chat_active) });
    for ([_]i64{ a.wallet, a.day_limit, a.day_remaining, a.day_reset, a.month_limit, a.month_remaining, a.month_reset }) |n|
        h.update(std.mem.asBytes(&n));
    return h.final() | 1;
}

/// Whether the account can pay for a hosted model request: the desk's own test (desk/src/garrett.zig canSpend).
pub fn spendable(a: Account) bool {
    if (!a.ok or !a.active) return false;
    if (a.day_on and a.day_remaining == 0 and a.day_extra == 0) return false; // credits do not lift this ceiling
    if (a.wallet > 0) return true;
    if (a.day_on and a.day_remaining == 0) return false;
    if (a.month_on and a.month_remaining == 0) return false;
    return true;
}

/// "about 5 h", for the time left until a reset. Pure.
fn about(buf: []u8, secs: i64) []const u8 {
    const s = @max(secs, 60);
    if (s >= 2 * 86400) return std.fmt.bufPrint(buf, "about {d} days", .{@divFloor(s + 43200, 86400)}) catch "";
    if (s >= 5400) return std.fmt.bufPrint(buf, "about {d} h", .{@divFloor(s + 1800, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "about {d} min", .{@divFloor(s + 59, 60)}) catch "";
}

/// The cheapest plan that allows more requests a day than this account's own, where the account can change plan
/// here. Family is left out: it is bought for several people, not for a higher limit.
fn roomier(a: *const Account) ?*const Plan {
    if (a.member or std.mem.eql(u8, a.plan, "family")) return null;
    var best: ?*const Plan = null;
    for (a.plans[0..a.n_plans]) |*p| {
        if (p.daily <= a.day_limit or std.mem.eql(u8, p.id, "family")) continue;
        if (best == null or p.cents < best.?.cents) best = p;
    }
    return best;
}

/// What a chat says when the allowance ended its turn: which one, when it comes back, and what raises it. Null when
/// the account does not show a spent allowance: the caller then shows the service's own sentence. Pure.
fn advice(buf: []u8, a: Account, now: i64) ?[]const u8 {
    if (!a.ok or !a.active or spendable(a)) return null;
    var w: std.Io.Writer = .fixed(buf);
    var tb: [32]u8 = undefined;
    if (a.month_on and a.month_remaining == 0 and a.wallet <= 0) {
        w.writeAll("You have used this period's AI credits.") catch return null;
        if (a.month_reset > now) w.print(" They renew in {s}.", .{about(&tb, a.month_reset - now)}) catch return null;
        w.writeAll(" To continue sooner, open Settings > Agent Garrett to buy credits or change your plan.") catch return null;
        return w.buffered();
    }
    w.writeAll("You have used today's requests.") catch return null;
    if (a.day_reset > now) w.print(" New ones arrive in {s}.", .{about(&tb, a.day_reset - now)}) catch return null;
    const plan = roomier(&a);
    const pack = a.pack_credits > 0 and a.wallet <= 0 and a.day_extra > 0;
    if (plan == null and !pack) return w.buffered();
    w.writeAll(" To continue sooner, open Settings > Agent Garrett:") catch return null;
    if (plan) |p| w.print(" the {s} plan allows {d} requests a day", .{ p.name, p.daily }) catch return null;
    if (pack) w.print("{s} buying credits allows up to {d} more today", .{ if (plan != null) ", and" else "", a.day_extra }) catch return null;
    w.writeAll(".") catch return null;
    return w.buffered();
}

/// `advice` for `uid`, from the account read now. The answer is kept, so a run that waits for the account compares
/// later answers with the account as it stood at the refusal.
pub fn stopAdvice(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    const gen = garrett_seal.generation();
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return null;
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    const raw = garrett.rpc(c, "tools/call", "{\"name\":\"garrett_account\",\"arguments\":{}}") orelse return null;
    defer app.gpa.free(raw);
    const acct = flatten(structured(a, raw) orelse return null);
    if (!acct.ok) return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (render(a, &out, true, acct, nowS(app.io))) |_| keep(app.io, uid, out.items, acct.member, gen, acct.email, fingerprint(acct)) else |_| {}
    return advice(buf, acct, nowS(app.io));
}

test "a spent allowance says when it comes back and what raises it" {
    var buf: [500]u8 = undefined;
    var a: Account = .{ .ok = true, .active = true, .plan = "chat", .day_on = true, .day_limit = 60, .day_remaining = 0, .day_reset = 1000 + 5 * 3600, .day_extra = 60, .month_on = true, .month_limit = 700, .month_remaining = 680, .month_reset = 1000 + 9 * 86400, .wallet = 0, .pack_credits = 800 };
    a.plans[0] = .{ .id = "agent", .name = "Agent", .cents = 499, .daily = 60 };
    a.plans[1] = .{ .id = "max", .name = "Max", .cents = 3500, .daily = 600 };
    a.plans[2] = .{ .id = "security", .name = "Security", .cents = 1337, .daily = 300 };
    a.plans[3] = .{ .id = "family", .name = "Family", .cents = 100, .daily = 1000 };
    a.n_plans = 4;
    try tt.expectEqualStrings("You have used today's requests. New ones arrive in about 5 h. To continue sooner, open Settings > Agent Garrett: the Security plan allows 300 requests a day, and buying credits allows up to 60 more today.", advice(&buf, a, 1000).?);
    // credits are left but the day's extra requests are used too: buying more would not help, and is not offered
    a.wallet = 797;
    a.day_extra = 0;
    try tt.expect(!spendable(a));
    try tt.expectEqualStrings("You have used today's requests. New ones arrive in about 5 h. To continue sooner, open Settings > Agent Garrett: the Security plan allows 300 requests a day.", advice(&buf, a, 1000).?);
    a.n_plans = 0;
    try tt.expectEqualStrings("You have used today's requests. New ones arrive in about 5 h.", advice(&buf, a, 1000).?);
    a.day_extra = 12; // credits still pay for requests: nothing is spent
    try tt.expect(spendable(a) and advice(&buf, a, 1000) == null);
    a.wallet = 0;
    a.month_remaining = 0;
    try tt.expectEqualStrings("You have used this period's AI credits. They renew in about 9 days. To continue sooner, open Settings > Agent Garrett to buy credits or change your plan.", advice(&buf, a, 1000).?);
    a.active = false;
    try tt.expect(advice(&buf, a, 1000) == null);
}

/// A scheduled run of `uid`'s was refused by the account: its tasks wait for the account to change.
pub fn noteRefused(io: std.Io, uid: u64) void {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    wait_uid = uid;
    wait_fp = if (kept_len != 0 and kept_uid == uid) kept_fp else 0;
}

/// Whether an answer for `uid` with fingerprint `fp` ends the wait: it is theirs, it differs from the account at
/// the refusal, and the account can pay. Ending it clears it, so one change wakes the runs once.
fn endsWait(io: std.Io, uid: u64, fp: u64, can_pay: bool) bool {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    const at = wait_fp orelse return false;
    if (wait_uid) |w| if (w != uid) return false;
    if (at == fp or !can_pay) return false;
    wait_fp = null;
    wait_uid = null;
    return true;
}

/// After an answer from the service for `uid`: start their paused runs when the account changed and can pay.
fn wakeIfChanged(app: *App, uid: u64, a: Account) void {
    if (!a.ok) return;
    if (endsWait(app.io, uid, fingerprint(a), spendable(a))) _ = sched.wakeBillingPaused(app, uid);
}

/// Forget the kept answer (a sign-out, or a sign-in as someone else).
pub fn forget(io: std.Io) void {
    forgetUsage(io);
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    std.crypto.secureZero(u8, &kept);
    kept_len = 0;
    kept_owner = null;
    last_member = null;
}

// ------------------------------------------------------------------------------ the membership, server side
//
// The desk hides the membership's tabs, but the routes behind them are reachable without the desk (the
// command line, a script, a chat's cast tool). So the server asks the same question before it starts a swarm
// or a tater-tot. The answer is the service's: the kept account while it is fresh, else a new read. When the
// service cannot be reached, the last answer it gave during this run stands; with none, nothing starts.

var last_uid: u64 = 0;
var last_member: ?bool = null;

pub const Standing = enum { member, not_member, signed_out, unknown };

/// What the last answer for `uid` said, kept answer or not; null when the service has not answered for them.
fn lastStanding(io: std.Io, uid: u64, fresh_only: bool) ?bool {
    kept_mtx.lockUncancelable(io);
    defer kept_mtx.unlock(io);
    if (last_uid != uid) return null;
    if (fresh_only and (kept_len == 0 or kept_uid != uid or nowS(io) - kept_at >= FRESH_S)) return null;
    return last_member;
}

pub fn standing(app: *App, uid: u64) Standing {
    const gen = garrett_seal.generation();
    if (lastStanding(app.io, uid, true)) |m| return if (m) .member else .not_member;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, uid, a) orelse return .signed_out;
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    if (garrett.rpc(c, "tools/call", "{\"name\":\"garrett_account\",\"arguments\":{}}")) |raw| {
        defer app.gpa.free(raw);
        if (structured(a, raw)) |v| valid: {
            const acct = flatten(v);
            if (!acct.ok) break :valid;
            var out: std.ArrayListUnmanaged(u8) = .empty;
            if (render(a, &out, true, acct, nowS(app.io))) |_| keep(app.io, uid, out.items, acct.member, gen, acct.email, fingerprint(acct)) else |_| {}
            if (gen != garrett_seal.generation()) return .unknown;
            wakeIfChanged(app, uid, acct);
            return if (acct.member) .member else .not_member;
        }
    }
    if (lastStanding(app.io, uid, false)) |m| return if (m) .member else .not_member;
    return .unknown;
}

/// Why `s` does not start a swarm or a tater-tot; null when it does.
pub fn refusal(s: Standing) ?[]const u8 {
    return switch (s) {
        .member => null,
        .not_member => "Swarms are part of the top Agent Garrett membership. See plans in Settings.",
        .signed_out => "Sign in to Agent Garrett to use swarms.",
        .unknown => "Your Agent Garrett plan could not be checked. Check your connection and try again.",
    };
}

/// The gate itself: null when the server may start the work for `uid`.
pub fn gate(app: *App, uid: u64) ?[]const u8 {
    if (!app.hosted()) return null;
    return refusal(standing(app, uid));
}

/// GET /api/v1/garrett/account: the signed-in account, from the service or the kept answer.
pub fn account(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const q = try req.query();
    const refresh = std.mem.eql(u8, q.get("refresh") orelse "0", "1");
    const gen = garrett_seal.generation();
    var kb: [4096]u8 = undefined;
    if (!refresh) if (keptFor(app.io, u.id, &kb)) |body| {
        res.body = try res.arena.dupe(u8, body);
        return;
    };
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse {
        try render(a, &out, false, .{}, nowS(app.io));
        res.body = try res.arena.dupe(u8, out.items);
        return;
    };
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    var acct: Account = .{};
    if (garrett.rpc(c, "tools/call", "{\"name\":\"garrett_account\",\"arguments\":{}}")) |raw| {
        defer app.gpa.free(raw);
        if (structured(a, raw)) |v| acct = flatten(v);
    }
    if (gen != garrett_seal.generation()) {
        res.status = 409;
        try res.json(.{ .ok = false, .connected = false }, .{});
        return;
    }
    try render(a, &out, true, acct, nowS(app.io));
    // Only an answer the service gave is kept: an unreachable service is asked again on the next poll.
    if (acct.ok) keep(app.io, u.id, out.items, acct.member, gen, acct.email, fingerprint(acct));
    // The service has said whose sign-in this is: that account's chats are opened, every other account's sealed.
    if (acct.ok) garrett_seal.kickFor(app, u.id, acct.email, gen);
    // Credits bought, a plan started, a new allowance: scheduled runs the account refused start now.
    wakeIfChanged(app, u.id, acct);
    res.body = try res.arena.dupe(u8, out.items);
}

/// The `structuredContent` of an MCP tools/call answer, copied into `a`; null for an error answer.
fn structured(a: std.mem.Allocator, raw: []const u8) ?std.json.Value {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return null;
    const result = obj(root, "result");
    if (flag(result, "isError")) return null;
    const value = obj(result, "structuredContent");
    const ok = obj(value, "ok");
    if (ok == .bool and !ok.bool) return null;
    return if (value == .object) value else null;
}

// ------------------------------------------------------------------------------ the account's setup switches
//
//   GET  /api/v1/garrett/settings                     read them
//   POST /api/v1/garrett/settings {mode|weekly_summary|email_alerts}   change one or more, then read
//
// The service's `garrett_account_settings` tool does both and applies the account's own rules. The alert
// address, monitoring and billing are not offered by it: those stay in the dashboard.

/// The switches, flattened. Strings point into the parsed answer.
pub const Settings = struct {
    known: bool = false,
    access: bool = false,
    mode: []const u8 = "",
    weekly: bool = false,
    alerts: bool = false,
    alerts_confirmed: bool = false,
    alerts_address: []const u8 = "",
    err: []const u8 = "",
    note: []const u8 = "",
};

fn firstStr(v: std.json.Value, key: []const u8) []const u8 {
    const got = obj(v, key);
    if (got != .array or got.array.items.len == 0) return "";
    return if (got.array.items[0] == .string) got.array.items[0].string else "";
}

/// A tools/call answer for the settings tool: its structured result whether or not a change was refused
/// (a refusal still carries the switches as they are, and why).
pub fn flattenSettings(a: std.mem.Allocator, raw: []const u8) Settings {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always }) catch return .{};
    const v = obj(obj(root, "result"), "structuredContent");
    if (v != .object or obj(v, "alerts") != .object) return .{};
    const alerts = obj(v, "alerts");
    return .{ .known = true, .access = flag(v, "protection_access"), .mode = str(v, "mode"), .weekly = flag(v, "weekly_summary"), .alerts = flag(alerts, "enabled"), .alerts_confirmed = flag(alerts, "confirmed"), .alerts_address = str(alerts, "address"), .err = firstStr(v, "errors"), .note = firstStr(v, "notes") };
}

pub fn renderSettings(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: Settings) !void {
    try out.print(gpa, "{{\"ok\":true,\"set_known\":{},\"set_access\":{},\"set_weekly\":{},\"set_alerts\":{},\"set_alerts_confirmed\":{},\"set_mode\":", .{ s.known, s.access, s.weekly, s.alerts, s.alerts_confirmed });
    try http.jstr(gpa, out, s.mode);
    try out.appendSlice(gpa, ",\"set_alerts_address\":");
    try http.jstr(gpa, out, s.alerts_address);
    try out.appendSlice(gpa, ",\"set_err\":");
    try http.jstr(gpa, out, s.err);
    try out.appendSlice(gpa, ",\"set_note\":");
    try http.jstr(gpa, out, s.note);
    try out.append(gpa, '}');
}

/// GET or POST /api/v1/garrett/settings.
pub fn settings(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.ArrayListUnmanaged(u8) = .empty;
    try args.append(a, '{');
    if (req.method == .POST) {
        const Body = struct { mode: ?[]const u8 = null, weekly_summary: ?bool = null, email_alerts: ?bool = null };
        const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
        if (b.mode) |m| {
            if (!std.mem.eql(u8, m, "auto") and !std.mem.eql(u8, m, "manual")) return http.badReq(res, "mode is auto or manual");
            try args.print(a, "\"mode\":\"{s}\"", .{m});
        }
        if (b.weekly_summary) |w| try args.print(a, "{s}\"weekly_summary\":{}", .{ if (args.items.len > 1) "," else "", w });
        if (b.email_alerts) |e| try args.print(a, "{s}\"email_alerts\":{}", .{ if (args.items.len > 1) "," else "", e });
        if (args.items.len == 1) return http.badReq(res, "nothing to change");
    }
    try args.append(a, '}');
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var got: Settings = .{};
    if (garrett_oauth.credsFor(app, u.id, a)) |creds| {
        const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
        const params = try std.fmt.allocPrint(a, "{{\"name\":\"garrett_account_settings\",\"arguments\":{s}}}", .{args.items});
        if (garrett.rpc(c, "tools/call", params)) |raw| {
            defer app.gpa.free(raw);
            got = flattenSettings(a, raw);
        }
    }
    try renderSettings(a, &out, got);
    res.body = try res.arena.dupe(u8, out.items);
}

// ------------------------------------------------------------------------------ the usage meter
//
//   GET /api/v1/garrett/usage[?refresh=1]   the account's hosted model requests and tokens by day, and by model
//
// What is left of the plan and the credits comes with the account above; this is what it went on. The service's
// `garrett_usage` tool counts it, for the desktop app, dashboard chat and hosted tasks together. `known` is false when
// the service could not be asked, or is from before the tool.

pub const USAGE_DAYS = 14;
const USAGE_MODELS = 8;

const Day = struct { date: []const u8 = "", requests: i64 = 0, failed: i64 = 0, input: i64 = 0, output: i64 = 0 };
const ModelCount = struct { id: []const u8 = "", requests: i64 = 0 };
const Usage = struct { known: bool = false, days: []const Day = &.{}, models: []const ModelCount = &.{} };

/// The tool's structured result. A row that is not one is left out; strings point into `v`.
fn flattenUsage(a: std.mem.Allocator, v: std.json.Value) !Usage {
    const rows = obj(v, "days");
    if (rows != .array) return .{};
    var days: std.ArrayListUnmanaged(Day) = .empty;
    for (rows.array.items) |r| {
        const date = str(r, "date");
        if (date.len != 10 or days.items.len == 31) continue;
        try days.append(a, .{ .date = date, .requests = int(r, "requests", 0), .failed = int(r, "failed", 0), .input = int(r, "input_tokens", 0), .output = int(r, "output_tokens", 0) });
    }
    var models: std.ArrayListUnmanaged(ModelCount) = .empty;
    const counts = obj(v, "models");
    if (counts == .array) for (counts.array.items) |r| {
        const id = str(r, "id");
        if (id.len == 0 or models.items.len == USAGE_MODELS) continue;
        try models.append(a, .{ .id = id, .requests = int(r, "requests", 0) });
    };
    return .{ .known = true, .days = days.items, .models = models.items };
}

var usage_mtx: std.Io.Mutex = .init;
var usage_uid: u64 = 0;
var usage_at: i64 = 0;
var usage_len: usize = 0;
var usage_kept: [8192]u8 = undefined;

fn forgetUsage(io: std.Io) void {
    usage_mtx.lockUncancelable(io);
    defer usage_mtx.unlock(io);
    usage_len = 0;
}

pub fn usage(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const q = try req.query();
    const gen = garrett_seal.generation();
    if (!std.mem.eql(u8, q.get("refresh") orelse "0", "1")) {
        usage_mtx.lockUncancelable(app.io);
        defer usage_mtx.unlock(app.io);
        if (usage_len > 0 and usage_uid == u.id and nowS(app.io) - usage_at < FRESH_S) {
            res.body = try res.arena.dupe(u8, usage_kept[0..usage_len]);
            return;
        }
    }
    const a = res.arena;
    var got: Usage = .{};
    const creds = garrett_oauth.credsFor(app, u.id, a);
    if (creds) |k| {
        const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = k.mcp_url, .token = k.token };
        if (garrett.rpc(c, "tools/call", std.fmt.comptimePrint("{{\"name\":\"garrett_usage\",\"arguments\":{{\"days\":{d}}}}}", .{USAGE_DAYS}))) |raw| {
            defer app.gpa.free(raw);
            if (structured(a, raw)) |v| got = try flattenUsage(a, v);
        }
    }
    const body = try std.json.Stringify.valueAlloc(a, .{ .ok = true, .signed_in = creds != null, .known = got.known, .days = got.days, .models = got.models, .checked_at = nowS(app.io) }, .{});
    res.body = body;
    if (!got.known or body.len > usage_kept.len) return;
    usage_mtx.lockUncancelable(app.io);
    defer usage_mtx.unlock(app.io);
    if (gen != garrett_seal.generation()) return; // signed out, or in as someone else, while the service answered
    @memcpy(usage_kept[0..body.len], body);
    usage_len = body.len;
    usage_uid = u.id;
    usage_at = nowS(app.io);
}

test "usage keeps the service's days and models, and is unknown when the service has no such tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = structured(a,
        \\{"result":{"structuredContent":{"days":[{"date":"2026-12-15","requests":3,"failed":1,"input_tokens":1200,"output_tokens":80},{"date":"x"}],
        \\"models":[{"id":"cyber-general-1","requests":2},{"id":"cyber-router-2","requests":1},{"requests":9}],"reset_at":1,"as_of":1}}}
    ).?;
    const got = try flattenUsage(a, v);
    try std.testing.expect(got.known);
    try std.testing.expectEqual(@as(usize, 1), got.days.len);
    try std.testing.expectEqual(@as(i64, 1200), got.days[0].input);
    try std.testing.expectEqual(@as(usize, 2), got.models.len);
    try std.testing.expectEqualStrings("cyber-router-2", got.models[1].id);
    try std.testing.expect(structured(a, "{\"error\":{\"code\":-32602,\"message\":\"Unknown tool\"}}") == null);
    try std.testing.expect(!(try flattenUsage(a, .null)).known);
}

/// Where a billing link may point: the Agent Garrett site, or Stripe's own checkout and billing pages.
pub fn billingUrlAllowed(url: []const u8) bool {
    for ([_][]const u8{ "https://agent.garrettstimpson.ca/", "https://checkout.stripe.com/", "https://billing.stripe.com/" }) |origin| {
        if (std.mem.startsWith(u8, url, origin)) return true;
    }
    return false;
}

/// POST /api/v1/garrett/billing {"intent":"credits"|"plan"|"manage","plan":"max"}: the link the owner opens
/// to buy a credit pack, change plan or manage billing. The service answers a Stripe-hosted page where it
/// can, else its dashboard's billing panel with the reason. Asking for the link charges and changes nothing:
/// the owner confirms on the page it opens.
pub fn billingLink(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const Body = struct { intent: []const u8 = "", plan: []const u8 = "" };
    const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
    const is_plan = std.mem.eql(u8, b.intent, "plan");
    if (!is_plan and !std.mem.eql(u8, b.intent, "credits") and !std.mem.eql(u8, b.intent, "manage")) return http.badReq(res, "intent is credits, plan or manage");
    if (is_plan and !buyable(b.plan)) return http.badReq(res, "choose a plan");
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const creds = garrett_oauth.credsFor(app, u.id, a) orelse return res.json(.{ .ok = false, .err = "Sign in to Agent Garrett first." }, .{});
    const c: garrett.Ctx = .{ .gpa = app.gpa, .io = app.io, .scratch = app.data, .url = creds.mcp_url, .token = creds.token };
    const params = if (is_plan)
        try std.fmt.allocPrint(a, "{{\"name\":\"garrett_billing_link\",\"arguments\":{{\"intent\":\"plan\",\"plan\":\"{s}\"}}}}", .{b.plan})
    else
        try std.fmt.allocPrint(a, "{{\"name\":\"garrett_billing_link\",\"arguments\":{{\"intent\":\"{s}\"}}}}", .{b.intent});
    const raw = garrett.rpc(c, "tools/call", params) orelse return res.json(.{ .ok = false, .err = "Agent Garrett could not be reached." }, .{});
    defer app.gpa.free(raw);
    const v = structured(a, raw) orelse return res.json(.{ .ok = false, .err = "Agent Garrett did not return a billing page. Open the dashboard to manage billing." }, .{});
    const url = str(v, "url");
    if (!billingUrlAllowed(url)) return res.json(.{ .ok = false, .err = "Agent Garrett did not return a billing page. Open the dashboard to manage billing." }, .{});
    // A purchase or plan change is about to happen in the browser: the kept account answer is read again after it.
    forget(app.io);
    return res.json(.{ .ok = true, .url = url, .hosted = flag(v, "hosted"), .reason = str(v, "reason") }, .{});
}

// ------------------------------------------------------------------------------ tests

test "a billing link opens only the Agent Garrett site or Stripe's own pages" {
    try std.testing.expect(billingUrlAllowed("https://checkout.stripe.com/c/pay/cs_test_x"));
    try std.testing.expect(billingUrlAllowed("https://billing.stripe.com/p/session/x"));
    try std.testing.expect(billingUrlAllowed("https://agent.garrettstimpson.ca/dashboard#billing-panel"));
    try std.testing.expect(!billingUrlAllowed("https://checkout.stripe.com.evil.example/x"));
    try std.testing.expect(!billingUrlAllowed("http://checkout.stripe.com/x"));
    try std.testing.expect(!billingUrlAllowed(""));
}

test "only a membership starts a swarm or a tater-tot, and the last answer stands for its own user only" {
    const io = std.testing.io;
    forget(io);
    try std.testing.expect(refusal(.member) == null);
    for ([_]Standing{ .not_member, .signed_out, .unknown }) |s| try std.testing.expect(refusal(s) != null);
    try std.testing.expect(lastStanding(io, 7, false) == null);
    const gen = garrett_seal.generation();
    keep(io, 7, "{}", true, gen, "test@example.test", 1);
    try std.testing.expectEqual(@as(?bool, true), lastStanding(io, 7, true));
    try std.testing.expect(lastStanding(io, 8, false) == null);
    try std.testing.expect(confirmedOwner(io, 7) != null and confirmedOwner(io, 8) == null);
    keep(io, 7, "{}", false, gen, "test@example.test", 1);
    try std.testing.expectEqual(@as(?bool, false), lastStanding(io, 7, false));
    garrett_seal.forget(io);
    forget(io);
    keep(io, 7, "{}", true, gen, "test@example.test", 1); // A response from before logout cannot refill the cache.
    try std.testing.expect(lastStanding(io, 7, false) == null);
    try std.testing.expect(confirmedOwner(io, 7) == null);
}

const tt = std.testing;

test "a run the account refused wakes once, when the account changed and can pay" {
    const io = std.testing.io;
    forget(io);
    const gen = garrett_seal.generation();
    const spent: Account = .{ .ok = true, .active = true, .plan = "agent", .month_on = true, .month_limit = 40, .month_remaining = 0, .wallet = 0 };
    var bought = spent;
    bought.wallet = 1000;
    var capped = bought; // credits left, but the daily request cap refuses
    capped.day_on = true;
    capped.day_remaining = 0;
    var next_day = capped;
    next_day.day_remaining = 60;
    next_day.day_reset += 86400;
    try tt.expect(!spendable(spent));
    try tt.expect(spendable(bought) and spendable(capped));
    try tt.expect(!spendable(.{ .ok = true, .active = false, .wallet = 1000 })); // no active plan
    try tt.expect(fingerprint(spent) != fingerprint(bought) and fingerprint(capped) != fingerprint(next_day));

    keep(io, 7, "{}", false, gen, "", fingerprint(spent));
    noteRefused(io, 7);
    try tt.expect(!endsWait(io, 7, fingerprint(spent), spendable(spent))); // nothing changed
    try tt.expect(!endsWait(io, 8, fingerprint(bought), true)); // someone else's account
    try tt.expect(endsWait(io, 7, fingerprint(bought), true)); // credits bought: wake
    try tt.expect(!endsWait(io, 7, fingerprint(next_day), true)); // once: nothing waits now

    // Refused again with credits left (the daily cap): the same answer, polled every minute, never wakes it.
    keep(io, 7, "{}", false, gen, "", fingerprint(capped));
    noteRefused(io, 7);
    try tt.expect(!endsWait(io, 7, fingerprint(capped), spendable(capped)));
    try tt.expect(endsWait(io, 7, fingerprint(next_day), true)); // a new day's allowance: wake

    // Refused with no account read yet (or after a start): the first answer that can pay wakes.
    forget(io);
    noteRefused(io, 7);
    try tt.expect(!endsWait(io, 7, fingerprint(spent), false));
    try tt.expect(endsWait(io, 7, fingerprint(spent), true));
    forget(io);
}

test "billing handoff refreshes the cached plan, handles dashboard fallback, and refuses failed offers" {
    const fake = @import("../worker/fakehttp.zig");
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const probe = std.process.run(gpa, io, .{ .argv = &.{ "curl", "--version" }, .stdout_limit = .limited(16 << 10) }) catch return error.SkipZigTest;
    gpa.free(probe.stdout);
    gpa.free(probe.stderr);
    if (probe.term != .exited or probe.term.exited != 0) return error.SkipZigTest;
    const ta = try http.testApp(gpa, io, "zig-billing-handoff-tmp");
    defer ta.deinit();
    forget(io);
    defer forget(io);
    const email = "billing@example.invalid";
    try ta.auth.register(email, "local test only");
    const token = try ta.auth.login(email, "local test only");
    defer gpa.free(token);
    const cookie = try std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
    defer gpa.free(cookie);
    const uid = ta.auth.whoami(token).?.id;
    const routes = [_]fake.Route{
        .{ .method = "POST", .path = "/mcp", .has = &.{"\"garrett_account\""}, .times = 1, .reply = fake.wire(
            \\{"result":{"structuredContent":{"billing":{"plan":"agent","active":true}}}}
        ) },
        .{ .method = "POST", .path = "/mcp", .has = &.{ "\"garrett_billing_link\"", "\"intent\":\"plan\"", "\"plan\":\"max\"" }, .reply = fake.wire(
            \\{"result":{"structuredContent":{"hosted":true,"url":"https://checkout.stripe.com/c/pay/fixture"}}}
        ) },
        .{ .method = "POST", .path = "/mcp", .has = &.{"\"garrett_account\""}, .reply = fake.wire(
            \\{"result":{"structuredContent":{"billing":{"plan":"max","active":true}}}}
        ) },
        .{ .method = "POST", .path = "/mcp", .has = &.{"\"intent\":\"manage\""}, .reply = fake.wire(
            \\{"result":{"structuredContent":{"url":"https://agent.garrettstimpson.ca/dashboard#billing-panel","reason":"Use the dashboard"}}}
        ) },
        .{ .method = "POST", .path = "/mcp", .has = &.{"\"intent\":\"credits\""}, .reply = fake.wire(
            \\{"result":{"isError":true,"structuredContent":{"url":"https://checkout.stripe.com/c/pay/failed"}}}
        ) },
    };
    var srv: fake.Server = undefined;
    try srv.startRouted(io, &routes, fake.wire("{}"));
    defer srv.stop();
    var url_buf: [80]u8 = undefined;
    ta.app.garrett_mcp_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/mcp", .{srv.port});
    try ta.vault.putOAuth(uid, garrett_oauth.PROVIDER, "test-access", "test-refresh", nowS(io) + 3600, "fixture", ta.app.garrett_mcp_url);
    try tt.expectEqual(Standing.not_member, standing(&ta.app, uid));
    try tt.expectEqual(Standing.not_member, standing(&ta.app, uid)); // cached
    for ([_][]const u8{ "plan", "manage", "credits" }, 0..) |intent, i| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.header("cookie", cookie);
        web.json(.{ .intent = intent, .plan = if (i == 0) "max" else "" });
        try billingLink(&ta.app, web.req, web.res);
        try web.expectStatus(200);
        const reply = try web.getJson();
        try tt.expectEqual(i != 2, flag(reply, "ok"));
        switch (i) {
            0 => {
                try tt.expect(flag(reply, "hosted"));
                try tt.expectEqualStrings("https://checkout.stripe.com/c/pay/fixture", str(reply, "url"));
                try tt.expectEqual(Standing.member, standing(&ta.app, uid));
            },
            1 => {
                try tt.expect(!flag(reply, "hosted"));
                try tt.expectEqualStrings("Use the dashboard", str(reply, "reason"));
            },
            else => try tt.expectEqualStrings("", str(reply, "url")),
        }
    }
}

test "the month's count is the AI part alone where the service breaks it down" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "{\"billing\":{\"plan\":\"agent\",\"active\":true},\"model_allowance\":{\"available\":true,\"resources\":{\"enabled\":true,\"limit\":1060,\"used\":1000,\"remaining\":60,\"buckets\":{\"ai\":{\"limit\":1000,\"used\":1000,\"remaining\":0},\"runtime\":{\"limit\":60,\"used\":0,\"remaining\":60}}}}}";
    const acct = flatten(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}));
    try std.testing.expect(acct.month_on);
    try std.testing.expectEqual(@as(i64, 1000), acct.month_limit);
    try std.testing.expectEqual(@as(i64, 0), acct.month_remaining);
}

const SAMPLE =
    \\{"email":"owner@example.com",
    \\ "billing":{"plan":"agent","active":true,"agent_active":true,"chat_active":true,"access_until":1800000000,"cancel_at_period_end":false,"saved_chats":3,"daily_model_calls":60},
    \\ "plans":{"chat":{"name":"Chat","amount_cad":299},"agent":{"name":"Agent","amount_cad":499},"security":{"name":"Security","amount_cad":1337},"max":{"name":"Max","amount_cad":3500}},
    \\ "model_allowance":{"available":true,"reset_at":1700086400,"used":12,"limit":60,"remaining":48,
    \\   "resources":{"enabled":true,"limit":100,"used":40,"remaining":60,"reset_at":1701388800},
    \\   "credits":{"balance":250,"free":0,"purchased":250,"offer":{"credits":1000,"amount":500,"currency":"cad"}}},
    \\ "workspace":{"id":"w1","label":"My instance","status":"ready"},
    \\ "links":{"dashboard":"https://agent.garrettstimpson.ca/dashboard","billing":"https://agent.garrettstimpson.ca/dashboard#billing-panel","chat":"https://agent.garrettstimpson.ca/chat"}}
;

test "the account flattens to what the desk shows, with the service's own names and prices" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const acct = flatten(try std.json.parseFromSliceLeaky(std.json.Value, a, SAMPLE, .{}));
    try tt.expect(acct.ok and acct.active and acct.agent_active and !acct.member);
    try tt.expectEqualStrings("agent", acct.plan);
    try tt.expectEqualStrings("Agent", acct.plan_name);
    try tt.expectEqual(@as(i64, 499), acct.agent_cents);
    try tt.expectEqual(@as(i64, 3500), acct.max_cents);
    try tt.expectEqualStrings("Max", acct.max_name);
    try tt.expectEqual(@as(i64, 48), acct.day_remaining);
    try tt.expectEqual(@as(i64, 60), acct.month_remaining);
    try tt.expectEqual(@as(i64, 250), acct.wallet);
    try tt.expectEqual(@as(i64, 1000), acct.pack_credits);
    try tt.expectEqual(@as(i64, 500), acct.pack_cents);
    try tt.expectEqualStrings("My instance", acct.workspace);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try render(a, &out, true, acct, 7);
    const back = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    try tt.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard#billing-panel", str(back, "url_billing"));
    try tt.expect(flag(back, "signed_in") and flag(back, "known") and !flag(back, "member"));
    try tt.expectEqual(@as(i64, 7), int(back, "checked_at", 0));
    const listed = obj(back, "plans").array.items;
    try tt.expectEqual(@as(usize, 4), listed.len);
    try tt.expectEqualStrings("security", str(listed[2], "id"));
    try tt.expectEqual(@as(i64, 1337), int(listed[2], "cents", 0));
}

test "membership requires active Max or operator status even when the plan name outlives access" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ .{ "max", true }, .{ "admin", true }, .{ "agent", false }, .{ "security", false }, .{ "chat", false }, .{ "none", false }, .{ "", false } }) |case| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"" ++ case[0] ++ "\",\"active\":true,\"cancel_at_period_end\":true}}", .{});
        try tt.expectEqual(case[1], flatten(v).member);
    }
    const expired = flatten(try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"max\",\"active\":false}}", .{}));
    try tt.expect(expired.ok and !expired.member);
    const partial = flatten(try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"max\"}}", .{}));
    try tt.expect(!partial.ok and !partial.member);
}

test "an unknown AI balance neither spends runtime credits nor sends the customer to checkout" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const body =
        \\{"billing":{"plan":"agent","active":true},"model_allowance":{"resources":{"enabled":true,
        \\ "remaining":60,"limit":1060,"buckets":{"ai":{"limit":1000,"remaining":null}}}}}
    ;
    const acct = flatten(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}));
    try tt.expect(acct.ok and !acct.month_on);
    try tt.expectEqual(@as(i64, -1), acct.month_remaining);
}

test "an account with no limits and no allowance report reads as unlimited and unknown, not as zero left" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"admin\",\"active\":true,\"saved_chats\":null},\"model_allowance\":{\"available\":true,\"used\":3,\"limit\":null,\"remaining\":null}}", .{});
    const acct = flatten(v);
    try tt.expect(acct.day_on and !acct.month_on);
    try tt.expectEqual(@as(i64, -1), acct.day_limit);
    try tt.expectEqual(@as(i64, -1), acct.day_remaining);
    try tt.expectEqual(@as(i64, -1), acct.saved_chats);
    try tt.expectEqual(@as(i64, -1), acct.wallet);
    const none = flatten(try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"billing\":{\"plan\":\"none\"},\"model_allowance\":{\"available\":false}}", .{}));
    try tt.expect(!none.day_on and !none.active);
}

test "an error answer from the service is not an account" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expect(structured(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"error\":\"x\"},\"isError\":true}}") == null);
    try tt.expect(structured(a, "{\"error\":\"MCP access requires a paid plan\"}") == null);
    try tt.expect(structured(a, "{\"result\":{\"structuredContent\":{\"ok\":false,\"url\":\"https://checkout.stripe.com/c/pay/x\"}}}") == null);
    try tt.expect(structured(a, "not json") == null);
}

test "the setup switches flatten, and a refused change still carries them with the reason" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = flattenSettings(a, "{\"result\":{\"structuredContent\":{\"ok\":true,\"errors\":[],\"notes\":[\"Auto setup started.\"],\"protection_access\":true,\"mode\":\"auto\",\"weekly_summary\":true,\"alerts\":{\"enabled\":true,\"confirmed\":false,\"address\":\"o***@example.com\"}},\"isError\":false}}");
    try tt.expect(ok.known and ok.access and ok.weekly and ok.alerts and !ok.alerts_confirmed);
    try tt.expectEqualStrings("auto", ok.mode);
    try tt.expectEqualStrings("o***@example.com", ok.alerts_address);
    try tt.expectEqualStrings("Auto setup started.", ok.note);
    const refused = flattenSettings(a, "{\"result\":{\"structuredContent\":{\"ok\":false,\"errors\":[\"A paid plan is needed.\"],\"notes\":[],\"protection_access\":false,\"mode\":null,\"weekly_summary\":false,\"alerts\":{\"enabled\":false,\"confirmed\":false,\"address\":null}},\"isError\":true}}");
    try tt.expect(refused.known and !refused.access);
    try tt.expectEqualStrings("", refused.mode);
    try tt.expectEqualStrings("A paid plan is needed.", refused.err);
    try tt.expect(!flattenSettings(a, "{\"error\":\"payment required\"}").known);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try renderSettings(a, &out, ok);
    const back = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    try tt.expect(flag(back, "set_known") and flag(back, "set_weekly"));
    try tt.expectEqualStrings("auto", str(back, "set_mode"));
}
