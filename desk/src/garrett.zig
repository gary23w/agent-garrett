//! Garrett dashboard handoff: accept a key or the copied MCP configuration.
//! The desktop never needs the user's Cloudflare or Stripe credentials.
const std = @import("std");
pub const dashboard = "https://agent.garrettstimpson.ca/dashboard";
pub const logs = "https://agent.garrettstimpson.ca/logs";
/// The service's plans, on its dashboard.
pub const plans = "https://agent.garrettstimpson.ca/dashboard#choose-plan";
const service = "https://agent.garrettstimpson.ca/";

/// Where a billing page may open: the Agent Garrett site, or Stripe's own checkout and billing pages.
pub fn billingUrl(url: []const u8) bool {
    for ([_][]const u8{ "https://agent.garrettstimpson.ca/", "https://checkout.stripe.com/", "https://billing.stripe.com/" }) |origin| {
        if (std.mem.startsWith(u8, url, origin)) return true;
    }
    return false;
}
/// The name the window, the tray and the notifications wear.
pub const product = "Agent Garrett";

/// What the Models page asks of the user before it offers a model provider.
pub const Gate = enum {
    /// Model providers (the Cloudflare login among them) are offered.
    open,
    /// Only the Agent Garrett sign-in is offered.
    sign_in,
};

/// The sign-in policy: the Agent Garrett account comes first for everyone. `garrett_signed_in`: a
/// verified dashboard key is saved for this user. `cloudflare_connected` is taken so the policy can be
/// read in one place, and does not open the gate: a Cloudflare login alone is not an account here.
/// `private`: the server is in private mode, so nothing here runs on the account and nobody has to have one.
pub fn gate(garrett_signed_in: bool, cloudflare_connected: bool, private: bool) Gate {
    _ = cloudflare_connected;
    return if (garrett_signed_in or private) .open else .sign_in;
}
test "the Models page asks for the Agent Garrett sign-in until a key is saved, Cloudflare login or not" {
    try std.testing.expectEqual(Gate.sign_in, gate(false, false, false));
    try std.testing.expectEqual(Gate.sign_in, gate(false, true, false));
    try std.testing.expectEqual(Gate.open, gate(true, false, false));
    try std.testing.expectEqual(Gate.open, gate(true, true, false));
    for ([_]bool{ false, true }) |signed_in| try std.testing.expectEqual(Gate.open, gate(signed_in, false, true));
}
pub fn validKey(key: []const u8) bool {
    if (key.len != 68 or !std.mem.startsWith(u8, key, "gtt_")) return false;
    for (key[4..]) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}
pub fn copiedKey(a: std.mem.Allocator, text: []const u8) ?[]u8 {
    if (text.len > 8192) return null;
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (validKey(value)) return a.dupe(u8, value) catch null;
    const p = std.json.parseFromSlice(std.json.Value, a, value, .{}) catch return null;
    defer p.deinit();
    if (p.value != .object) return null;
    const servers = p.value.object.get("mcpServers") orelse return null;
    if (servers != .object) return null;
    const agent = servers.object.get("agent-garrett") orelse return null;
    if (agent != .object) return null;
    const headers = agent.object.get("headers") orelse return null;
    if (headers != .object) return null;
    const auth = headers.object.get("Authorization") orelse return null;
    if (auth != .string or !std.mem.startsWith(u8, auth.string, "Bearer ")) return null;
    const key = auth.string[7..];
    if (!validKey(key)) return null;
    // Only the key is handed to the fixed Garrett service; pasted URLs cannot
    // turn onboarding into an arbitrary destination for a credential.
    return a.dupe(u8, key) catch null;
}
test "dashboard handoff accepts real key shape and copied MCP config; rejects placeholders" {
    const a = std.testing.allocator;
    const key = "gtt_" ++ "a" ** 64;
    const raw = copiedKey(a, " \n" ++ key ++ "\r\n").?;
    defer a.free(raw);
    try std.testing.expectEqualStrings(key, raw);
    const config = "{\"mcpServers\":{\"agent-garrett\":{\"url\":\"https://agent.garrettstimpson.ca/mcp\",\"headers\":{\"Authorization\":\"Bearer " ++ key ++ "\"}}}}";
    const copied = copiedKey(a, config).?;
    defer a.free(copied);
    try std.testing.expectEqualStrings(key, copied);
    for ([_][]const u8{ "YOUR_GARRETT_API_KEY", "gtt_short", "Bearer " ++ key, "{\"mcpServers\":{\"other\":{}}}", key ++ "\r\nX: injected", "gtt_" ++ "A" ** 64 }) |bad| try std.testing.expect(copiedKey(a, bad) == null);
}

/// A short text kept by value (the store hands snapshots across threads).
pub fn Text(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: usize = 0,
        pub fn set(self: *@This(), s: []const u8) void {
            self.len = @min(s.len, n);
            @memcpy(self.buf[0..self.len], s[0..self.len]);
        }
        pub fn str(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// The signed-in account as the local server reports it (GET /api/v1/garrett/account): the plan, what is
/// left of its allowances, and the service's own names and prices. -1 in a count means "no limit" or "not
/// reported", never zero.
pub const Account = struct {
    known: bool = false,
    member: bool = false,
    active: bool = false,
    agent_active: bool = false,
    cancel: bool = false,
    access_until: i64 = 0,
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
    pack_currency: Text(3) = .{},
    agent_cents: i64 = 0,
    max_cents: i64 = 0,
    plan: Text(16) = .{},
    plan_name: Text(32) = .{},
    agent_name: Text(32) = .{},
    max_name: Text(32) = .{},
    email: Text(96) = .{},
    workspace: Text(64) = .{},
    url_billing: Text(160) = .{},
    url_chat: Text(160) = .{},
    /// The plans a billing link can start or change to, with the service's names and prices.
    plans: [5]Plan = [_]Plan{.{}} ** 5,
    n_plans: usize = 0,
    /// The account's setup switches (GET /api/v1/garrett/settings), kept beside the plan.
    set: Switches = .{},

    pub const Plan = struct { id: Text(16) = .{}, name: Text(32) = .{}, cents: i64 = 0, daily: i64 = 0 };

    const Wire = struct {
        plans: []const struct { id: []const u8 = "", name: []const u8 = "", cents: i64 = 0, daily: i64 = 0 } = &.{},
        known: bool = false,
        member: bool = false,
        active: bool = false,
        agent_active: bool = false,
        cancel: bool = false,
        access_until: i64 = 0,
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
        checked_at: i64 = 0,
        day_extra: i64 = -1,
        wallet: i64 = -1,
        pack_credits: i64 = 0,
        pack_cents: i64 = 0,
        pack_currency: []const u8 = "",
        agent_cents: i64 = 0,
        max_cents: i64 = 0,
        plan: []const u8 = "",
        plan_name: []const u8 = "",
        agent_name: []const u8 = "",
        max_name: []const u8 = "",
        email: []const u8 = "",
        workspace: []const u8 = "",
        url_billing: []const u8 = "",
        url_chat: []const u8 = "",
    };

    /// The server's answer, or an unknown account when it cannot be read.
    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Account {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        var a: Account = .{ .known = w.known, .member = w.member, .active = w.active, .agent_active = w.agent_active, .cancel = w.cancel, .access_until = w.access_until, .day_on = w.day_on, .day_used = w.day_used, .day_limit = w.day_limit, .day_remaining = w.day_remaining, .month_on = w.month_on, .month_limit = w.month_limit, .month_used = w.month_used, .month_remaining = w.month_remaining, .wallet = w.wallet, .pack_credits = w.pack_credits, .pack_cents = w.pack_cents, .agent_cents = w.agent_cents, .max_cents = w.max_cents };
        a.day_reset = w.day_reset;
        a.month_reset = w.month_reset;
        a.checked_at = w.checked_at;
        a.day_extra = w.day_extra;
        a.plan.set(w.plan);
        a.plan_name.set(w.plan_name);
        a.agent_name.set(w.agent_name);
        a.max_name.set(w.max_name);
        if (w.pack_currency.len == 3) a.pack_currency.set(w.pack_currency);
        a.email.set(w.email);
        a.workspace.set(w.workspace);
        for (w.plans[0..@min(w.plans.len, a.plans.len)]) |plan| {
            a.plans[a.n_plans].cents = plan.cents;
            a.plans[a.n_plans].daily = plan.daily;
            a.plans[a.n_plans].id.set(plan.id);
            a.plans[a.n_plans].name.set(plan.name);
            a.n_plans += 1;
        }
        // Only the service's own pages are opened from here.
        if (std.mem.startsWith(u8, w.url_billing, "https://agent.garrettstimpson.ca/")) a.url_billing.set(w.url_billing);
        if (std.mem.startsWith(u8, w.url_chat, "https://agent.garrettstimpson.ca/")) a.url_chat.set(w.url_chat);
        return a;
    }

    /// Whether hosted work can run right now: the plan is active and neither allowance is spent with no
    /// purchased credits to fall back on.
    pub fn canSpend(a: *const Account) bool {
        if (!a.known or !a.active) return false;
        if (a.day_on and a.day_remaining == 0 and a.day_extra == 0) return false; // credits do not lift this ceiling
        if (a.wallet > 0) return true;
        if (a.day_on and a.day_remaining == 0) return false;
        if (a.month_on and a.month_remaining == 0) return false;
        return true;
    }

    /// The account apart from its use, as one number (never 0): what a plan change or a cancellation moves. The
    /// poller's billing watch compares it, and watches purchased credits (`wallet`) for a rise on its own, because
    /// using them lowers them, as using the allowances lowers what is left of those.
    pub fn mark(a: *const Account) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(a.plan.str());
        h.update(&[_]u8{ @intFromBool(a.known), @intFromBool(a.active), @intFromBool(a.agent_active), @intFromBool(a.member), @intFromBool(a.cancel) });
        for ([_]i64{ a.access_until, a.day_limit, a.month_limit }) |n| h.update(std.mem.asBytes(&n));
        return h.final() | 1;
    }

    pub fn isFamily(a: *const Account) bool {
        return a.active and std.mem.eql(u8, a.plan.str(), "family");
    }

    /// The plans this account may start or change to from here: every one but its own. None for a Family member's
    /// or an operator's sign-in, whose plan is not changed this way.
    pub fn planChoices(a: *const Account, buf: *[5]Plan) []const Plan {
        if (!a.known or a.isFamily() or a.member) return &.{};
        var n: usize = 0;
        for (a.plans[0..a.n_plans]) |*p| {
            if (a.active and std.mem.eql(u8, p.id.str(), a.plan.str())) continue;
            buf[n] = p.*;
            n += 1;
        }
        return buf[0..n];
    }

    pub fn planLabel(a: *const Account) []const u8 {
        if (a.plan_name.len > 0) return a.plan_name.str();
        return if (a.plan.len > 0) a.plan.str() else "Active";
    }

    pub fn offersCredits(a: *const Account) bool {
        return a.known and a.active and a.pack_credits > 0;
    }

    /// Only quote a price when the service supplied its currency and the unit is known.
    /// Other offers still lead to a review in the browser.
    pub fn creditLabel(a: *const Account, buf: []u8) []const u8 {
        var mb: [32]u8 = undefined;
        const price = money(&mb, a.pack_cents);
        if (price.len > 0) {
            for ([_][]const u8{ "CAD", "USD" }) |code| {
                if (std.ascii.eqlIgnoreCase(code, a.pack_currency.str())) {
                    return std.fmt.bufPrint(buf, "Buy {d} credits ({s} {s})", .{ a.pack_credits, code, price[1..] }) catch "Buy credits"; // the code says which dollars
                }
            }
        }
        return std.fmt.bufPrint(buf, "Buy {d} credits", .{a.pack_credits}) catch "Buy credits";
    }

    /// How close the account is to its limit: the colour of the usage counter.
    pub const Level = enum { fine, low, out };
    /// What is left of the allowance that runs out first to show: the month's credits where the plan has
    /// them, else today's requests. `limit` 0 means there is nothing to draw a bar against.
    pub const Usage = struct { level: Level, left: i64, limit: i64, monthly: bool };

    pub fn usage(a: *const Account) ?Usage {
        if (!a.known or !a.active) return null;
        const month = a.month_on and a.month_remaining >= 0;
        const day = a.day_on and a.day_remaining >= 0;
        // If today's cap stopped the turn, a full monthly bar would contradict the message.
        var u: Usage = if (day and (!month or (a.day_remaining == 0 and a.month_remaining > 0)))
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
        const u = a.usage() orelse return if (a.day_on) std.fmt.bufPrint(buf, "{d} request{s} today, no limit", .{ a.day_used, if (a.day_used == 1) "" else "s" }) catch null else null;
        if (u.level == .out) return if (u.monthly) "Out of credits" else "Today's requests are used up";
        if (u.left == 0 and a.wallet > 0) return std.fmt.bufPrint(buf, "Using purchased credits: {d} left", .{a.wallet}) catch null;
        if (u.limit == 0) return std.fmt.bufPrint(buf, "{d} {s} left", .{ u.left, if (u.monthly) "credits" else "requests today" }) catch null;
        if (!u.monthly) return std.fmt.bufPrint(buf, "{d} of {d} requests left today", .{ u.left, u.limit }) catch null;
        if (a.wallet > 0) return std.fmt.bufPrint(buf, "{d} of {d} credits left + {d} bought", .{ u.left, u.limit, a.wallet }) catch null;
        return std.fmt.bufPrint(buf, "{d} of {d} credits left", .{ u.left, u.limit }) catch null;
    }

    /// The billing page that ends a refusal: where the chat sends an account that cannot run hosted work.
    pub const Door = enum {
        plans,
        upgrade,
        credits,
        billing,

        /// The plan picker is a dashboard link, separate from the customer billing portal.
        pub fn intent(d: Door) ?[]const u8 {
            return switch (d) {
                .plans => null,
                .upgrade => "plan",
                .credits => "credits",
                .billing => "manage",
            };
        }
    };

    /// Null while the account is unread or can still spend. With no active plan the door is the plans; with
    /// a plan whose allowance is spent it is the credit pack where the service offers one, else billing.
    pub fn stopDoor(a: *const Account) ?Door {
        if (!a.known or a.canSpend()) return null;
        if (!a.active) return .plans;
        if (a.dayStop()) {
            if (a.roomier() != null) return .upgrade;
            if (a.day_extra == 0) return .billing; // a pack would not help today
        }
        return if (a.offersCredits()) .credits else .billing;
    }

    /// The day's request limit is what stops the account, not the month's credits.
    fn dayStop(a: *const Account) bool {
        return a.day_on and a.day_remaining == 0 and !(a.month_on and a.month_remaining == 0 and a.wallet <= 0);
    }

    /// The cheapest plan that allows more requests a day than this one. Family is bought for several people, not
    /// for a higher limit, so it is never the answer here.
    pub fn roomier(a: *const Account) ?Plan {
        var buf: [5]Plan = undefined;
        var best: ?Plan = null;
        for (a.planChoices(&buf)) |p| {
            if (p.daily <= a.day_limit or std.mem.eql(u8, p.id.str(), "family")) continue;
            if (best == null or p.cents < best.?.cents) best = p;
        }
        return best;
    }

    /// Why the account is stopped, with the time until it can go on. Null while it can spend.
    pub fn stopLine(a: *const Account, buf: []u8) ?[]const u8 {
        if (!a.known or a.canSpend()) return null;
        if (!a.active) return "No active plan";
        const day = a.dayStop();
        const what: []const u8 = if (day) "Today's requests are used up" else "Out of credits";
        const left = (if (day) a.day_reset else a.month_reset) - a.checked_at;
        if (a.checked_at <= 0 or left <= 0) return what;
        var tb: [32]u8 = undefined;
        const when = if (left >= 2 * 86400)
            std.fmt.bufPrint(&tb, "{d} days", .{@divFloor(left + 43200, 86400)}) catch return what
        else if (left >= 5400)
            std.fmt.bufPrint(&tb, "{d} h", .{@divFloor(left + 1800, 3600)}) catch return what
        else
            std.fmt.bufPrint(&tb, "{d} min", .{@divFloor(left + 59, 60)}) catch return what;
        return std.fmt.bufPrint(buf, "{s}. {s} in about {s}", .{ what, if (day) "New ones" else "They renew", when }) catch what;
    }
};

test "an account that cannot spend is shown the page that ends it" {
    var a: Account = .{};
    try std.testing.expect(a.stopDoor() == null); // not read yet: nothing is claimed about it
    a.known = true;
    try std.testing.expectEqual(Account.Door.plans, a.stopDoor().?); // no active plan
    a.pack_credits = 1000; // a pack on offer does not stand in for a plan
    try std.testing.expectEqual(Account.Door.plans, a.stopDoor().?);
    a.active = true;
    a.month_on = true;
    a.month_limit = 1000;
    a.month_remaining = 993;
    a.wallet = 0;
    try std.testing.expect(a.stopDoor() == null); // can spend
    a.month_remaining = 0;
    try std.testing.expectEqual(Account.Door.credits, a.stopDoor().?);
    try std.testing.expectEqualStrings("credits", a.stopDoor().?.intent().?);
    a.pack_credits = 0;
    try std.testing.expectEqual(Account.Door.billing, a.stopDoor().?);
    try std.testing.expectEqualStrings("manage", a.stopDoor().?.intent().?);
    try std.testing.expect(Account.Door.plans.intent() == null);
}

test "a spent day offers the plan that raises it, and never a pack that would not help" {
    var buf: [96]u8 = undefined;
    var a = Account.parse(std.testing.allocator,
        \\{"known":true,"active":true,"plan":"chat","day_on":true,"day_limit":60,"day_remaining":0,"day_reset":19000,"day_extra":60,"month_on":true,"month_limit":700,"month_remaining":680,"month_reset":800000,"checked_at":1000,"wallet":0,"pack_credits":800,"plans":[{"id":"agent","name":"Agent","cents":499,"daily":60},{"id":"family","name":"Family","cents":100,"daily":900},{"id":"max","name":"Max","cents":3500,"daily":600},{"id":"security","name":"Security","cents":1337,"daily":300}]}
    );
    try std.testing.expectEqual(Account.Door.upgrade, a.stopDoor().?);
    try std.testing.expectEqualStrings("plan", a.stopDoor().?.intent().?);
    try std.testing.expectEqualStrings("security", a.roomier().?.id.str());
    try std.testing.expectEqualStrings("Today's requests are used up. New ones in about 5 h", a.stopLine(&buf).?);
    a.wallet = 797;
    try std.testing.expect(a.canSpend() and a.stopDoor() == null and a.stopLine(&buf) == null); // the pack pays for more
    a.day_extra = 0; // and those are used too
    try std.testing.expect(!a.canSpend());
    try std.testing.expectEqual(Account.Door.upgrade, a.stopDoor().?);
    a.n_plans = 0;
    try std.testing.expectEqual(Account.Door.billing, a.stopDoor().?);
    // the month's credits are gone: the pack is the way on, as before
    a.wallet = 0;
    a.month_remaining = 0;
    try std.testing.expectEqual(Account.Door.credits, a.stopDoor().?);
    try std.testing.expectEqualStrings("Out of credits. They renew in about 9 days", a.stopLine(&buf).?);
}

test "credit offers show the quoted currency and never show an empty price or offer a pack in place of a plan" {
    var a = Account.parse(std.testing.allocator,
        \\{"known":true,"active":true,"plan":"agent","pack_credits":1000,"pack_cents":505,"pack_currency":"cad"}
    );
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("agent", a.planLabel());
    try std.testing.expectEqualStrings("Buy 1000 credits (CAD 5.05)", a.creditLabel(&buf));
    a.pack_currency.set("USD");
    try std.testing.expectEqualStrings("Buy 1000 credits (USD 5.05)", a.creditLabel(&buf));
    a.pack_currency.set("JPY");
    try std.testing.expectEqualStrings("Buy 1000 credits", a.creditLabel(&buf));
    a.pack_currency.set("CAD");
    a.pack_cents = 0;
    try std.testing.expectEqualStrings("Buy 1000 credits", a.creditLabel(&buf));
    try std.testing.expect(a.offersCredits());
    a.active = false;
    try std.testing.expect(!a.offersCredits());
}

// ------------------------------------------------------------------------------ whose chats these are
//
// The chats on this computer are kept per computer, and the web chats of whoever signs in are copied down
// beside them. So each chat is given an owner, the account signed in when the list first saw it, and the
// list shows an account only its own. Nothing is deleted or moved: another account's chats stay on disk and
// show again when that account signs in. A chat with no owner yet (every chat made before this rule) goes
// to the first account the service confirms.

pub const Owners = struct {
    /// An account as the ledger names it: 16 hex digits of a hash of its address, so the ledger holds no
    /// address and two accounts never share a name.
    pub const Key = [16]u8;

    pub fn accountKey(email: []const u8) ?Key {
        const e = std.mem.trim(u8, email, " \t\r\n");
        var lower: [96]u8 = undefined;
        if (e.len == 0 or e.len > lower.len) return null;
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update("agent-garrett-account\n");
        h.update(std.ascii.lowerString(&lower, e));
        var d: [32]u8 = undefined;
        h.final(&d);
        return std.fmt.bytesToHex(d[0..8].*, .lower);
    }

    /// Who is looking at the list.
    pub const Viewer = union(enum) {
        /// The account the service answered for during this run.
        account: Key,
        /// The last account it answered for, while it has not answered yet this run (starting up, offline).
        remembered: Key,
        signed_out,
        /// Signed in or not is not known yet, and no account is remembered.
        unread,
    };

    /// `seen`: the sign-in state has been read at least once. `a` counts only while signed in.
    pub fn viewer(seen: bool, signed_in: bool, a: *const Account, remembered: ?Key) Viewer {
        if (seen and !signed_in) return .signed_out;
        if (seen and a.known) {
            if (accountKey(a.email.str())) |k| return .{ .account = k };
        }
        if (remembered) |k| return .{ .remembered = k };
        return .unread;
    }

    /// The owner of the chats made in private mode: this computer. Not hex, so no account's key can be it. In
    /// private mode they show whoever is signed in; in hosted mode they do not, so a chat that never left this
    /// computer is not continued on a hosted model by accident.
    pub const LOCAL: Key = "private-computer".*;

    /// Who an unowned chat goes to: this computer in private mode, else the account the service confirmed. A
    /// remembered account may be stale, so it takes none.
    pub fn claimant(v: Viewer, private: bool) ?Key {
        if (private) return LOCAL;
        return if (v == .account) v.account else null;
    }

    /// Which list this viewer is shown, or null for none: two viewers with the same one see the same chats.
    pub fn listId(v: Viewer, private: bool) ?Key {
        if (v != .account) return claimant(v, private);
        var k = v.account;
        if (private) k[0] = 'p'; // the account's chats and this computer's together: another list than either
        return k;
    }

    pub const Verdict = enum { show, hide, claim };

    /// What the list does with a chat whose recorded owner is `owner` (null: none recorded).
    pub fn verdict(v: Viewer, private: bool, owner: ?[]const u8) Verdict {
        const o = owner orelse return if (claimant(v, private) != null) .claim else .hide;
        if (private and std.mem.eql(u8, &LOCAL, o)) return .show;
        return switch (v) {
            .account => |k| if (std.mem.eql(u8, &k, o)) .show else .hide,
            .remembered, .signed_out, .unread => .hide,
        };
    }

    /// The ledger: one "<chat id>\t<key>\n" line per owned chat. The FIRST line for an id is its owner, so a
    /// line added later for the same chat changes nothing.
    pub const Ledger = struct {
        map: std.StringHashMapUnmanaged([]const u8) = .empty,

        /// The entries point into `text`, which must outlive the ledger.
        pub fn parse(gpa: std.mem.Allocator, text: []const u8) Ledger {
            var l: Ledger = .{};
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |raw| {
                const row = std.mem.trimEnd(u8, raw, "\r");
                const tab = std.mem.indexOfScalar(u8, row, '\t') orelse continue;
                const id = row[0..tab];
                const key = row[tab + 1 ..];
                if (id.len == 0 or key.len != @sizeOf(Key)) continue;
                const slot = l.map.getOrPut(gpa, id) catch continue;
                if (!slot.found_existing) slot.value_ptr.* = key;
            }
            return l;
        }

        pub fn deinit(l: *Ledger, gpa: std.mem.Allocator) void {
            l.map.deinit(gpa);
        }

        pub fn ownerOf(l: *const Ledger, id: []const u8) ?[]const u8 {
            return l.map.get(id);
        }
    };
};

test "a chat is shown to its owner alone, and only a confirmed account takes an unowned one" {
    const O = Owners;
    const ann = O.accountKey(" Ann@Example.com\n").?;
    const bob = O.accountKey("bob@example.com").?;
    try std.testing.expectEqualStrings(&ann, &O.accountKey("ann@example.com").?); // one account, however it is typed
    try std.testing.expect(!std.mem.eql(u8, &ann, &bob));
    try std.testing.expect(O.accountKey("") == null);

    // who is looking
    var a: Account = .{};
    try std.testing.expect(O.viewer(false, false, &a, null) == .unread);
    try std.testing.expectEqualStrings(&ann, &O.viewer(false, false, &a, ann).remembered);
    try std.testing.expect(O.viewer(true, false, &a, ann) == .signed_out); // signed out forgets the last account
    try std.testing.expectEqualStrings(&ann, &O.viewer(true, true, &a, ann).remembered); // signed in, not read yet
    a.known = true;
    a.email.set("bob@example.com");
    try std.testing.expectEqualStrings(&bob, &O.viewer(true, true, &a, ann).account); // the service's answer wins

    // what each sees
    const as_bob: O.Viewer = .{ .account = bob };
    try std.testing.expectEqual(O.Verdict.show, O.verdict(as_bob, false, &bob));
    try std.testing.expectEqual(O.Verdict.hide, O.verdict(as_bob, false, &ann));
    try std.testing.expectEqual(O.Verdict.claim, O.verdict(as_bob, false, null));
    const was_ann: O.Viewer = .{ .remembered = ann };
    try std.testing.expectEqual(O.Verdict.hide, O.verdict(was_ann, false, &ann));
    try std.testing.expectEqual(O.Verdict.hide, O.verdict(was_ann, false, &bob));
    try std.testing.expectEqual(O.Verdict.hide, O.verdict(was_ann, false, null));
    for ([_]O.Viewer{ .signed_out, .unread }) |v| {
        try std.testing.expectEqual(O.Verdict.hide, O.verdict(v, false, &ann));
        try std.testing.expectEqual(O.Verdict.hide, O.verdict(v, false, null));
    }
}

test "chats made in private mode belong to this computer, and no account's chats open with them" {
    const O = Owners;
    const ann = O.accountKey("ann@example.com").?;
    const bob = O.accountKey("bob@example.com").?;
    const as_bob: O.Viewer = .{ .account = bob };
    for ([_]O.Viewer{ .signed_out, .unread, .{ .remembered = ann }, as_bob }) |v| {
        try std.testing.expectEqual(O.Verdict.show, O.verdict(v, true, &O.LOCAL));
        try std.testing.expectEqual(O.Verdict.hide, O.verdict(v, false, &O.LOCAL)); // hosted mode
        try std.testing.expectEqual(O.Verdict.hide, O.verdict(v, true, &ann)); // not confirmed as ann
        try std.testing.expectEqual(O.Verdict.claim, O.verdict(v, true, null));
        try std.testing.expectEqualStrings(&O.LOCAL, &O.claimant(v, true).?); // never the signed-in account
    }
    try std.testing.expectEqual(O.Verdict.show, O.verdict(as_bob, true, &bob)); // signed in: his own as well
    // switching the mode, signing in and signing out are each another list
    const ids = [_]?O.Key{ O.listId(as_bob, false), O.listId(as_bob, true), O.listId(.signed_out, true), O.listId(.signed_out, false) };
    for (ids, 0..) |a, i| for (ids[i + 1 ..]) |b| {
        if (a != null and b != null) try std.testing.expect(!std.mem.eql(u8, &a.?, &b.?));
    };
    try std.testing.expect(ids[3] == null);
    // the ledger keeps the key like any other
    var l = O.Ledger.parse(std.testing.allocator, "c1\t" ++ O.LOCAL ++ "\n");
    defer l.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(&O.LOCAL, l.ownerOf("c1").?);
}

test "the ledger keeps a chat's first owner and skips a line it cannot read" {
    const text = "c1\t0123456789abcdef\r\nc2\tfedcba9876543210\nc1\tfedcba9876543210\nbad line\n\tfedcba9876543210\nc3\tshort\n";
    var l = Owners.Ledger.parse(std.testing.allocator, text);
    defer l.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("0123456789abcdef", l.ownerOf("c1").?);
    try std.testing.expectEqualStrings("fedcba9876543210", l.ownerOf("c2").?);
    try std.testing.expect(l.ownerOf("c3") == null);
    try std.testing.expect(l.ownerOf("") == null);
    try std.testing.expect(l.ownerOf("bad line") == null);
}

/// The account's setup switches as the service reports them. `err` is why the last change was refused.
pub const Switches = struct {
    known: bool = false,
    access: bool = false,
    auto: bool = false,
    mode_set: bool = false,
    weekly: bool = false,
    alerts: bool = false,
    alerts_confirmed: bool = false,
    alerts_address: Text(96) = .{},
    err: Text(200) = .{},
    note: Text(200) = .{},

    const Wire = struct { set_known: bool = false, set_access: bool = false, set_weekly: bool = false, set_alerts: bool = false, set_alerts_confirmed: bool = false, set_mode: []const u8 = "", set_alerts_address: []const u8 = "", set_err: []const u8 = "", set_note: []const u8 = "" };

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Switches {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        var s: Switches = .{ .known = w.set_known, .access = w.set_access, .auto = std.mem.eql(u8, w.set_mode, "auto"), .mode_set = w.set_mode.len > 0, .weekly = w.set_weekly, .alerts = w.set_alerts, .alerts_confirmed = w.set_alerts_confirmed };
        s.alerts_address.set(w.set_alerts_address);
        s.err.set(w.set_err);
        s.note.set(w.set_note);
        return s;
    }
};

test "the setup switches parse, and no saved mode is neither Auto nor chosen" {
    const s = Switches.parse(std.testing.allocator, "{\"ok\":true,\"set_known\":true,\"set_access\":true,\"set_weekly\":true,\"set_alerts\":false,\"set_mode\":\"auto\",\"set_alerts_address\":\"o***@example.com\",\"set_err\":\"\",\"set_note\":\"\"}");
    try std.testing.expect(s.known and s.access and s.auto and s.mode_set and s.weekly and !s.alerts);
    try std.testing.expectEqualStrings("o***@example.com", s.alerts_address.str());
    const none = Switches.parse(std.testing.allocator, "{\"set_known\":true,\"set_mode\":\"\"}");
    try std.testing.expect(none.known and !none.auto and !none.mode_set);
    try std.testing.expect(!Switches.parse(std.testing.allocator, "nope").known);
}

// ------------------------------------------------------------------------------ Sentinel
//
// Sentinel is the service's agent for a computer. The wording below is the web dashboard's own (its Sentinel
// panel): the choice of what Sentinel does, what each choice means, and the consent the owner gives.

/// The consent this wording covers. An account asked for another version is sent to the dashboard.
pub const sentinel_consent_version = "garrett-sentinel-install-v1";
pub const sentinel_choice = "What Sentinel does about a hostile program";
pub const sentinel_consent = "I own or manage the computers I will run this on, and I authorize Sentinel to watch their running programs and connections and to act as chosen above.";

pub const SentinelMode = struct {
    id: []const u8,
    label: [:0]const u8,
    compact: ?[:0]const u8 = null,
    about: []const u8,
};
/// In the dashboard's order; the first is its default.
pub const sentinel_modes = [_]SentinelMode{
    .{ .id = "pause", .label = "Pause it and ask me (recommended)", .compact = "Pause it and ask me", .about = "Sentinel freezes the program and everything it started, and tells you. It stays frozen until you stop it or let it continue here. Freezing is reversible." },
    .{ .id = "decide", .label = "Pause it and use AI-assisted response (Sentinel AI)", .compact = "Pause it for AI review", .about = "Sentinel freezes the program, then AI judges it: it ends the program only when it is highly confident; otherwise it stays frozen until you decide here. The AI never lets a frozen program continue. Included with Sentinel AI." },
    .{ .id = "kill", .label = "End it at once", .about = "Sentinel ends the program and everything it started at once, then tells you. This cannot be undone: a false alarm ends a legitimate program. Mark a program as yours and Sentinel leaves it alone." },
    .{ .id = "report", .label = "Only report it", .about = "Sentinel only tells you. Nothing is paused or stopped." },
};

/// Sentinel for the signed-in account, as the local server reports it (GET /api/v1/garrett/sentinel).
/// `read`: an answer arrived. `known`: the service answered it. -1 devices: not reported.
pub const Sentinel = struct {
    read: bool = false,
    known: bool = false,
    sentinel_ai: bool = false,
    install_active: bool = false,
    consent_ok: bool = false,
    devices: i64 = -1,
    agent_version: Text(24) = .{},
    manage_url: Text(160) = .{},
    err: Text(240) = .{},

    const Wire = struct { known: bool = false, sentinel_ai: bool = false, install_active: bool = false, devices: i64 = -1, consent_version: []const u8 = "", agent_version: []const u8 = "", manage_url: []const u8 = "", err: []const u8 = "" };

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Sentinel {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        var s: Sentinel = .{ .read = true, .known = w.known, .sentinel_ai = w.sentinel_ai, .install_active = w.install_active, .consent_ok = std.mem.eql(u8, w.consent_version, sentinel_consent_version), .devices = w.devices };
        s.agent_version.set(w.agent_version);
        // Only the service's own pages are opened from here.
        if (std.mem.startsWith(u8, w.manage_url, service) and w.manage_url.len <= 160) s.manage_url.set(w.manage_url);
        s.err.set(w.err);
        return s;
    }
};

/// One "Protect this computer" press, from the press to its outcome.
pub const SentinelRun = struct {
    pub const State = enum { idle, busy, started, paste, failed };
    state: State = .idle,
    /// Counts outcomes, so the screen can tell a new one from the one it already showed.
    gen: u32 = 0,
    /// Seconds the install command still worked for when the outcome arrived.
    left_s: i64 = 0,
    notice: Text(480) = .{},
    err: Text(240) = .{},
    /// The command to paste into a terminal (macOS and Linux). It carries the one-hour key.
    unix: Text(1024) = .{},

    pub fn wipe(r: *SentinelRun) void {
        std.crypto.secureZero(u8, &r.unix.buf);
        r.unix.len = 0;
    }
};

// The sentinel this app runs on this computer (the local server's config/sentinel_local.zig). The choices are
// the three its agent takes without a service; the judge is this app.
pub const local_modes = [_]SentinelMode{
    .{ .id = "pause", .label = "Pause it and ask me", .about = "The sentinel freezes the program and everything it started. It stays frozen until you end it or let it continue here, or until the sentinel is turned off. Freezing is reversible." },
    .{ .id = "kill", .label = "End it at once", .about = "The sentinel ends the program and everything it started at once. This cannot be undone: a false alarm ends a legitimate program." },
    .{ .id = "report", .label = "Only report it", .about = "The sentinel only lists it here. Nothing is paused or stopped." },
};
pub const local_about = "Manual mode monitors programs you can see and stores cases on this computer. Closing the app stops manual protection and resumes any programs it paused.";
pub const local_consent = "I own or manage this computer, and I authorize the sentinel to watch its running programs and connections and to act as chosen above.";
pub const local_judge = "Share local cases with the hosted model";
pub const local_judge_about = "The hosted model can read case details in chat and judge paused programs. It can end a program when highly confident. Otherwise the program stays paused for you to review.";

pub const local_share_about = "The hosted model can read case details in chat.";

/// The sentinel on this computer, as the local server reports it (GET /api/v1/garrett/sentinel/local).
pub const LocalSentinel = struct {
    /// As many as the server lists (config/sentinel_local.zig CASES_SHOWN); the screen pages through them.
    pub const ROWS = 96;
    pub const Row = struct {
        at: i64 = 0,
        paused: bool = false,
        ended: bool = false, // the sentinel ended it when it caught it
        waiting: bool = false, // frozen now, and nobody has ended it or let it continue: the owner's to decide
        answered: bool = false, // the owner answered, and the program's own computer has not carried it out yet
        key: Text(32) = .{},
        computer: Text(48) = .{}, // which of the account's computers; empty for this one
        name: Text(48) = .{},
        level: Text(12) = .{},
        verdict: Text(8) = .{},
        by: Text(8) = .{},
        signals: Text(120) = .{},
        summary: Text(200) = .{},

        /// What became of the program, for the case's own line.
        pub fn state(r: *const Row) []const u8 {
            const v = r.verdict.str();
            if (r.waiting) return "paused, waiting for you";
            if (r.answered) return "answered, not carried out yet";
            if (std.mem.eql(u8, v, "stop")) return if (std.mem.eql(u8, r.by.str(), "judge")) "ended by the model" else "ended by you";
            if (std.mem.eql(u8, v, "release")) return "let continue by you";
            if (std.mem.eql(u8, v, "trust")) return "yours: left alone";
            if (r.ended) return "ended by the sentinel";
            return if (r.paused) "paused, then let continue" else "reported";
        }
    };
    read: bool = false,
    found: bool = false,
    running: bool = false,
    want_on: bool = false,
    judge: bool = false,
    model_ready: bool = false,
    mode: Text(8) = .{},
    version: Text(24) = .{},
    err: Text(200) = .{},
    judge_err: Text(200) = .{},
    rows: [ROWS]Row = [_]Row{.{}} ** ROWS,
    n: usize = 0,
    waiting: usize = 0, // every case that waits for the owner, the ones past ROWS too
    total: usize = 0, // every case on the list, the ones past ROWS too
    cleared: usize = 0, // the ones the owner cleared from it

    const WireCase = struct { at: i64 = 0, paused: bool = false, ended: bool = false, waiting: bool = false, answered: bool = false, computer: []const u8 = "", key: []const u8 = "", name: []const u8 = "", level: []const u8 = "", verdict: []const u8 = "", by: []const u8 = "", summary: []const u8 = "", signals: []const []const u8 = &.{} };
    const Wire = struct { ok: bool = false, found: bool = false, waiting: usize = 0, running: bool = false, want_on: bool = false, judge: bool = false, model_ready: bool = false, mode: []const u8 = "", version: []const u8 = "", err: []const u8 = "", judge_err: []const u8 = "", cases: []const WireCase = &.{}, total: usize = 0, cleared: usize = 0 };

    /// ROWS cases are kept: the ones that wait for the owner first, then the newest, each as the server lists them
    /// (newest first).
    pub fn parse(gpa: std.mem.Allocator, body: []const u8) LocalSentinel {
        const p = std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch return .{};
        defer p.deinit();
        const w = p.value;
        if (!w.ok) return .{};
        var s: LocalSentinel = .{ .read = true, .found = w.found, .running = w.running, .want_on = w.want_on, .judge = w.judge, .model_ready = w.model_ready, .cleared = w.cleared };
        s.mode.set(w.mode);
        s.version.set(w.version);
        s.err.set(w.err);
        s.judge_err.set(w.judge_err);
        for (w.cases) |c| {
            if (c.key.len == 32 and c.waiting) s.waiting += 1;
        }
        s.waiting = @max(s.waiting, w.waiting); // the service lists its newest cases and counts every one that waits
        for (0..w.cases.len * 2) |i| {
            if (s.n == ROWS) break;
            const c = w.cases[i % w.cases.len];
            if (c.key.len != 32 or c.waiting != (i < w.cases.len)) continue;
            const r = &s.rows[s.n];
            r.* = .{ .at = c.at, .paused = c.paused, .ended = c.ended, .waiting = c.waiting, .answered = c.answered };
            r.key.set(c.key);
            r.computer.set(c.computer);
            r.name.set(c.name);
            r.level.set(c.level);
            r.verdict.set(c.verdict);
            r.by.set(c.by);
            r.summary.set(c.summary);
            var sig: [120]u8 = undefined;
            var n: usize = 0;
            for (c.signals) |id| {
                const sep: []const u8 = if (n > 0) ", " else "";
                if (n + sep.len + id.len > sig.len) break;
                @memcpy(sig[n..][0..sep.len], sep);
                @memcpy(sig[n + sep.len ..][0..id.len], id);
                n += sep.len + id.len;
            }
            r.signals.set(sig[0..n]);
            s.n += 1;
        }
        s.total = @max(s.n, w.total); // a server from before clearing counts nothing
        return s;
    }

    /// The newest case on the list: what clearing it goes up to, so nothing that came in unseen is cleared.
    pub fn newest(s: *const LocalSentinel) i64 {
        var at: i64 = 0;
        for (s.rows[0..s.n]) |*r| at = @max(at, r.at);
        return at;
    }

    /// Rows that do not wait for the owner: the ones the case list shows and clears. The ones that wait come first.
    pub fn settled(s: *const LocalSentinel) []const Row {
        var first: usize = 0;
        while (first < s.n and s.rows[first].waiting) first += 1;
        return s.rows[first..s.n];
    }
};

/// One page of a list: `page` as asked for, or the last there is when the list became shorter.
pub const Page = struct {
    at: usize,
    pages: usize,
    from: usize,
    to: usize,

    pub fn of(n: usize, size: usize, page: usize) Page {
        const pages = @max(1, std.math.divCeil(usize, n, size) catch 1);
        const at = @min(page, pages - 1);
        return .{ .at = at, .pages = pages, .from = @min(n, at * size), .to = @min(n, (at + 1) * size) };
    }
};

test "a list is paged whole, and a page that is gone falls back to the last one" {
    try std.testing.expectEqual(Page{ .at = 0, .pages = 1, .from = 0, .to = 0 }, Page.of(0, 8, 3));
    try std.testing.expectEqual(Page{ .at = 0, .pages = 1, .from = 0, .to = 8 }, Page.of(8, 8, 0));
    try std.testing.expectEqual(Page{ .at = 1, .pages = 2, .from = 8, .to = 9 }, Page.of(9, 8, 1));
    try std.testing.expectEqual(Page{ .at = 1, .pages = 2, .from = 8, .to = 9 }, Page.of(9, 8, 7));
    var covered: usize = 0;
    for (0..Page.of(96, 8, 0).pages) |i| covered += Page.of(96, 8, i).to - Page.of(96, 8, i).from;
    try std.testing.expectEqual(@as(usize, 96), covered);
}

test "the sentinel on this computer parses, with its newest cases and who is waiting on the owner" {
    const a = std.testing.allocator;
    const k = "0123456789abcdef0123456789abcdef";
    const s = LocalSentinel.parse(a, "{\"ok\":true,\"found\":true,\"running\":true,\"want_on\":true,\"judge\":true,\"model_ready\":true,\"mode\":\"pause\",\"bin\":\"/usr/lib/garrett/garrett-agent\",\"version\":\"1.9.3\",\"err\":\"\",\"judge_err\":\"\",\"cases\":[" ++
        "{\"at\":130,\"ended\":true,\"key\":\"" ++ k ++ "\",\"level\":\"hostile\",\"name\":\"z\"}," ++
        "{\"at\":120,\"paused\":true,\"waiting\":true,\"key\":\"" ++ k ++ "\",\"level\":\"hostile\",\"name\":\"sh\",\"path\":\"/bin/sh\",\"parent\":\"nginx\",\"signals\":[\"web_shell\",\"download_and_run\"],\"verdict\":\"hold\",\"by\":\"judge\",\"confidence\":\"low\",\"summary\":\"Unclear.\"}," ++
        "{\"at\":110,\"paused\":true,\"key\":\"" ++ k ++ "\",\"name\":\"x\",\"signals\":[],\"verdict\":\"release\",\"by\":\"owner\"}," ++
        "{\"at\":100,\"paused\":false,\"key\":\"short\",\"name\":\"y\"}]}");
    try std.testing.expect(s.read and s.found and s.running and s.want_on and s.judge and s.model_ready);
    try std.testing.expectEqualStrings("pause", s.mode.str());
    try std.testing.expectEqualStrings("1.9.3", s.version.str());
    try std.testing.expectEqual(@as(usize, 3), s.n);
    try std.testing.expectEqual(@as(usize, 1), s.waiting);
    try std.testing.expectEqualStrings("web_shell, download_and_run", s.rows[0].signals.str());
    try std.testing.expectEqualStrings("Unclear.", s.rows[0].summary.str());
    try std.testing.expect(s.rows[0].waiting and !s.rows[1].waiting and !s.rows[2].waiting); // the one to decide comes first
    try std.testing.expectEqualStrings("paused, waiting for you", s.rows[0].state());
    try std.testing.expectEqualStrings("ended by the sentinel", s.rows[1].state());
    try std.testing.expectEqualStrings("let continue by you", s.rows[2].state());
    var gone: LocalSentinel.Row = .{ .paused = true };
    try std.testing.expectEqualStrings("paused, then let continue", gone.state()); // the sentinel was turned off
    try std.testing.expect(!LocalSentinel.parse(a, "not json").read);
    try std.testing.expect(!LocalSentinel.parse(a, "{\"ok\":false,\"err\":\"unauthorized\"}").read);
    try std.testing.expectEqualStrings("pause", local_modes[0].id);
}

test "a program that waits for the owner stays on the list however many cases came after it" {
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendSlice(std.testing.allocator, "{\"ok\":true,\"cases\":[");
    for (0..LocalSentinel.ROWS + 4) |i| {
        var b: [160]u8 = undefined;
        try body.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&b, "{s}{{\"at\":{d},\"key\":\"{x:0>32}\",\"waiting\":{}}}", .{ if (i > 0) "," else "", 1000 - i, i, i >= LocalSentinel.ROWS + 2 }));
    }
    try body.appendSlice(std.testing.allocator, "],\"total\":240,\"cleared\":7}");
    const s = LocalSentinel.parse(std.testing.allocator, body.items);
    try std.testing.expectEqual(@as(usize, 2), s.waiting);
    try std.testing.expectEqual(@as(usize, LocalSentinel.ROWS), s.n);
    try std.testing.expectEqual(@as(i64, 1000 - LocalSentinel.ROWS - 2), s.rows[0].at);
    try std.testing.expectEqual(@as(i64, 1000 - LocalSentinel.ROWS - 3), s.rows[1].at);
    try std.testing.expectEqual(@as(i64, 1000), s.rows[2].at);
    try std.testing.expectEqual(@as(usize, LocalSentinel.ROWS - 2), s.settled().len);
    try std.testing.expectEqual(@as(i64, 1000), s.settled()[0].at);
    try std.testing.expectEqual(@as(i64, 1000), s.newest());
    try std.testing.expect(s.total == 240 and s.cleared == 7);
}

/// The local server's answer to an install request (POST /api/v1/garrett/sentinel/install).
pub const SentinelInstall = struct {
    ok: bool = false,
    expires_at: i64 = 0,
    err: []const u8 = "",
    notice: []const u8 = "",
    windows: []const u8 = "",
    unix: []const u8 = "",
};

/// The arguments the system PowerShell is started with to run `command` as administrator: no profile, the
/// window left open on the result, and the command as one double-quoted argument. Null when the command
/// could not be passed that way whole (a double quote, a control or non-ASCII byte, or no room).
pub fn sentinelElevatedArgs(buf: []u8, command: []const u8) ?[]const u8 {
    if (command.len == 0) return null;
    for (command) |c| if (c == '"' or c < 0x20 or c >= 0x7f) return null;
    // A backslash before the closing quote would escape it.
    if (command[command.len - 1] == '\\') return null;
    return std.fmt.bufPrint(buf, "-NoProfile -NoExit -Command \"{s}\"", .{command}) catch null;
}

test "Sentinel status parses, and only the service's own manage page is kept" {
    const a = std.testing.allocator;
    const s = Sentinel.parse(a, "{\"ok\":true,\"signed_in\":true,\"known\":true,\"sentinel_ai\":true,\"install_active\":false,\"install_expires\":0,\"devices\":2,\"install_mode\":\"\",\"consent_version\":\"garrett-sentinel-install-v1\",\"agent_version\":\"1.9.3\",\"manage_url\":\"https://agent.garrettstimpson.ca/dashboard\",\"err\":\"\"}");
    try std.testing.expect(s.read and s.known and s.sentinel_ai and s.consent_ok and !s.install_active);
    try std.testing.expectEqual(@as(i64, 2), s.devices);
    try std.testing.expectEqualStrings("1.9.3", s.agent_version.str());
    try std.testing.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard", s.manage_url.str());
    const other = Sentinel.parse(a, "{\"known\":true,\"sentinel_ai\":false,\"consent_version\":\"garrett-sentinel-install-v2\",\"manage_url\":\"https://agent.garrettstimpson.ca.evil.example/dashboard\"}");
    try std.testing.expect(other.read and other.known and !other.sentinel_ai and !other.consent_ok);
    try std.testing.expectEqual(@as(i64, -1), other.devices);
    try std.testing.expectEqualStrings("", other.manage_url.str());
    const refused = Sentinel.parse(a, "{\"known\":false,\"err\":\"Agent Garrett could not be reached.\"}");
    try std.testing.expect(refused.read and !refused.known);
    try std.testing.expectEqualStrings("Agent Garrett could not be reached.", refused.err.str());
    try std.testing.expect(!Sentinel.parse(a, "not json").read);
}

test "the four Sentinel modes are the service's, with pause first" {
    try std.testing.expectEqualStrings("pause", sentinel_modes[0].id);
    for ([_][]const u8{ "report", "pause", "decide", "kill" }) |want| {
        var found = false;
        for (sentinel_modes) |m| {
            if (std.mem.eql(u8, m.id, want)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "the elevated PowerShell takes the command as one quoted argument, or not at all" {
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings("-NoProfile -NoExit -Command \"$p='x'; & { Write-Output $p }\"", sentinelElevatedArgs(&b, "$p='x'; & { Write-Output $p }").?);
    for ([_][]const u8{ "", "Write-Output \"x\"", "a\nb", "a\tb", "caf\xc3\xa9", "dir C:\\" }) |bad| try std.testing.expect(sentinelElevatedArgs(&b, bad) == null);
    var small: [8]u8 = undefined;
    try std.testing.expect(sentinelElevatedArgs(&small, "Write-Output 1") == null);
}

test "an install answer parses with its commands whole, and a spent run forgets its command" {
    const a = std.testing.allocator;
    const p = try std.json.parseFromSlice(SentinelInstall, a, "{\"ok\":true,\"expires_at\":1800003600,\"mode\":\"pause\",\"notice\":\"Keep it private.\",\"windows\":\"& { 'a' }\",\"unix\":\"printf %s \\\"$b\\\"\"}", .{ .ignore_unknown_fields = true });
    defer p.deinit();
    try std.testing.expect(p.value.ok);
    try std.testing.expectEqualStrings("printf %s \"$b\"", p.value.unix);
    try std.testing.expectEqualStrings("& { 'a' }", p.value.windows);
    var run: SentinelRun = .{};
    run.unix.set(p.value.unix);
    run.wipe();
    try std.testing.expectEqual(@as(usize, 0), run.unix.len);
    for (run.unix.buf[0..16]) |c| try std.testing.expectEqual(@as(u8, 0), c);
}

/// What the membership opens. Chat, tasks, the dashboard and Settings are every plan's.
pub const Feature = enum { swarm, hub };

/// The membership rule: these are the top plan's. An account that could not be read opens nothing, so a
/// network fault never opens what the plan does not. In private mode the work runs on the owner's own models, and
/// no plan is asked for (the server's rule too: garrett_account.gate).
pub fn opens(a: *const Account, feature: Feature, private: bool) bool {
    _ = feature;
    return private or (a.known and a.member);
}

/// "$4.99" from 499.
pub fn money(buf: []u8, cents: i64) []const u8 {
    if (cents <= 0) return "";
    return std.fmt.bufPrint(buf, "${d}.{d:0>2}", .{ @divTrunc(cents, 100), @as(u64, @intCast(@mod(cents, 100))) }) catch "";
}

test "the account parses, keeps unlimited apart from zero, and opens only the service's own links" {
    const body =
        \\{"ok":true,"signed_in":true,"known":true,"plan":"agent","plan_name":"Agent","member":false,"active":true,"agent_active":true,
        \\ "email":"owner@example.com","workspace":"My instance","day_on":true,"day_used":12,"day_limit":60,"day_remaining":48,
        \\ "month_on":true,"month_limit":100,"month_used":40,"month_remaining":60,"wallet":250,"pack_credits":1000,"pack_cents":500,
        \\ "agent_name":"Agent","agent_cents":499,"max_name":"Max","max_cents":3500,
        \\ "url_billing":"https://agent.garrettstimpson.ca/dashboard#billing-panel","url_chat":"https://evil.example/chat","extra":1}
    ;
    const a = Account.parse(std.testing.allocator, body);
    try std.testing.expect(a.known and a.active and !a.member);
    try std.testing.expectEqualStrings("Agent", a.plan_name.str());
    try std.testing.expectEqual(@as(i64, 48), a.day_remaining);
    try std.testing.expectEqualStrings("https://agent.garrettstimpson.ca/dashboard#billing-panel", a.url_billing.str());
    try std.testing.expectEqualStrings("", a.url_chat.str());
    try std.testing.expect(!Account.parse(std.testing.allocator, "not json").known);
    const open_ended = Account.parse(std.testing.allocator, "{\"known\":true,\"active\":true}");
    try std.testing.expectEqual(@as(i64, -1), open_ended.day_limit);
    try std.testing.expectEqual(@as(i64, -1), open_ended.wallet);
}

test "the membership opens swarm and the hub, and an unread account opens nothing" {
    var a: Account = .{};
    for ([_]Feature{ .swarm, .hub }) |f| try std.testing.expect(!opens(&a, f, false));
    for ([_]Feature{ .swarm, .hub }) |f| try std.testing.expect(opens(&a, f, true)); // private mode: no account needed
    a.member = true; // claimed, but never read from the service
    try std.testing.expect(!opens(&a, .swarm, false));
    a.known = true;
    for ([_]Feature{ .swarm, .hub }) |f| try std.testing.expect(opens(&a, f, false));
    a.member = false;
    try std.testing.expect(!opens(&a, .hub, false));
}

test "every plan but the account's own can be chosen, and a Family or operator sign-in is offered none" {
    var a = Account.parse(std.testing.allocator,
        \\{"known":true,"active":true,"plan":"agent","plans":[{"id":"chat","name":"Chat","cents":100},{"id":"agent","name":"Agent","cents":499},{"id":"max","name":"Max","cents":3500}]}
    );
    var b: [5]Account.Plan = undefined;
    try std.testing.expectEqual(@as(usize, 2), a.planChoices(&b).len);
    try std.testing.expectEqualStrings("Max", a.planChoices(&b)[1].name.str());
    a.active = false; // no plan now: the last one can be started again
    try std.testing.expectEqual(@as(usize, 3), a.planChoices(&b).len);
    a.member = true;
    try std.testing.expectEqual(@as(usize, 0), a.planChoices(&b).len);
    a.member = false;
    a.active = true;
    a.plan.set("family");
    try std.testing.expectEqual(@as(usize, 0), a.planChoices(&b).len);
}

test "the usage counter reads the month's credits, warns when low and says when it is out" {
    var buf: [96]u8 = undefined;
    var a: Account = .{};
    try std.testing.expect(a.usageLine(&buf) == null); // not read yet
    a.known = true;
    try std.testing.expectEqualStrings("No active plan", a.usageLine(&buf).?);
    a.active = true;
    try std.testing.expect(a.usageLine(&buf) == null); // no counter reported
    // An account with no limit still has its meter: what it used today, with no bar and no warning.
    a.day_on = true;
    a.day_used = 834;
    try std.testing.expectEqualStrings("834 requests today, no limit", a.usageLine(&buf).?);
    try std.testing.expect(a.usage() == null and a.canSpend());
    a.day_used = 1;
    try std.testing.expectEqualStrings("1 request today, no limit", a.usageLine(&buf).?);
    a.day_on = false;
    a.month_on = true;
    a.month_limit = 1000;
    a.month_remaining = 412;
    try std.testing.expectEqualStrings("412 of 1000 credits left", a.usageLine(&buf).?);
    try std.testing.expectEqual(Account.Level.fine, a.usage().?.level);
    a.month_remaining = 200;
    try std.testing.expectEqual(Account.Level.low, a.usage().?.level);
    a.wallet = 50;
    try std.testing.expectEqualStrings("200 of 1000 credits left + 50 bought", a.usageLine(&buf).?);
    a.wallet = 0;
    a.month_remaining = 0;
    try std.testing.expectEqualStrings("Out of credits", a.usageLine(&buf).?);
    try std.testing.expectEqual(Account.Level.out, a.usage().?.level);
    // credits remain but today's requests are spent
    a.month_remaining = 300;
    a.day_on = true;
    a.day_limit = 60;
    a.day_remaining = 0;
    try std.testing.expectEqualStrings("Today's requests are used up", a.usageLine(&buf).?);
    // a plan with only a daily limit counts requests
    a.month_on = false;
    a.day_remaining = 48;
    try std.testing.expectEqualStrings("48 of 60 requests left today", a.usageLine(&buf).?);
}

test "hosted work stops when an allowance is spent, unless purchased credits remain" {
    var a: Account = .{ .known = true, .active = true, .day_on = true, .day_remaining = 5, .month_on = true, .month_remaining = 10 };
    try std.testing.expect(a.canSpend());
    a.day_remaining = 0;
    try std.testing.expect(!a.canSpend());
    a.wallet = 100;
    try std.testing.expect(a.canSpend());
    a.wallet = 0;
    a.day_remaining = -1; // no daily limit
    a.month_remaining = 0;
    try std.testing.expect(!a.canSpend());
    a.month_on = false;
    try std.testing.expect(a.canSpend());
    a.active = false;
    try std.testing.expect(!a.canSpend());
}

test "billing, counter and recovery agree across plan, allowance, wallet and offer states" {
    const balances = [_]i64{ -1, 0, 1, 20, 100, std.math.maxInt(i64) };
    const flags = [_]bool{ false, true };
    var buf: [128]u8 = undefined;
    for (flags) |known| for (flags) |active| for (flags) |daily| for (flags) |monthly| {
        for (balances) |requests| for (balances) |credits| for ([_]i64{ -1, 0, 50 }) |wallet| for (flags) |offer| {
            const a = Account{
                .known = known,
                .active = active,
                .day_on = daily,
                .day_limit = 100,
                .day_remaining = requests,
                .month_on = monthly,
                .month_limit = 100,
                .month_remaining = credits,
                .wallet = wallet,
                .pack_credits = if (offer) 1000 else 0,
            };
            const exhausted = (daily and requests == 0) or (monthly and credits == 0);
            const available = known and active and (!exhausted or wallet > 0);
            try std.testing.expectEqual(available, a.canSpend());
            try std.testing.expectEqual(known and active and offer, a.offersCredits());
            const expected: ?Account.Door = if (!known or available) null else if (!active) .plans else if (offer) .credits else .billing;
            try std.testing.expectEqual(expected, a.stopDoor());
            const line = a.usageLine(&buf);
            if (!known) try std.testing.expect(line == null);
            if (known and !active) try std.testing.expectEqualStrings("No active plan", line.?);
            if (known and active and exhausted) {
                const u = a.usage().?;
                try std.testing.expectEqual(@as(i64, 0), u.left);
                try std.testing.expectEqual(wallet <= 0, u.level == .out);
                if (wallet > 0) try std.testing.expectEqualStrings("Using purchased credits: 50 left", line.?);
            }
        };
    };
}

test "money prints cents as dollars" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("$4.99", money(&b, 499));
    try std.testing.expectEqualStrings("$35.00", money(&b, 3500));
    try std.testing.expectEqualStrings("$5.05", money(&b, 505));
    try std.testing.expectEqualStrings("", money(&b, 0));
}

test "Family shows the balance for this sign-in, including a spent allowance" {
    var a = Account.parse(std.testing.allocator,
        \\{"known":true,"active":true,"agent_active":true,"plan":"family","plan_name":"Family","month_on":true,"month_limit":2000,"month_remaining":23,"wallet":0}
    );
    try std.testing.expect(a.isFamily() and a.canSpend());
    try std.testing.expectEqualStrings("Family", a.planLabel());
    try std.testing.expectEqual(@as(i64, 23), a.usage().?.left);
    a.month_remaining = 0;
    try std.testing.expect(!a.canSpend());
    a.active = false;
    try std.testing.expect(!a.isFamily());
}
