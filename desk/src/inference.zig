//! Where this app's model requests go and what they used: the local server's answers as plain values. The poller parses
//! them, the store keeps them (store.zig) and the window draws them (main.zig).
//!
//!   Mode     GET /api/v1/garrett/mode       hosted, or private mode
//!   Routing  GET /api/v1/garrett/routing    which Agent Garrett model answers for each role of a turn
//!   History  GET /api/v1/garrett/usage      hosted requests and tokens by day, and by model
//!   Sources  GET /api/v1/garrett/inference  what could serve a model here, for private mode
const std = @import("std");
const catalog = @import("catalog.zig");
const store_mod = @import("store.zig");
const Text = @import("garrett.zig").Text;

fn read(comptime Wire: type, gpa: std.mem.Allocator, body: []const u8) ?std.json.Parsed(Wire) {
    return std.json.parseFromSlice(Wire, gpa, body, .{ .ignore_unknown_fields = true }) catch null;
}

pub const Mode = struct {
    /// False: not read yet, or a server from before private mode.
    known: bool = false,
    private: bool = false,
    /// Only the owner, at the server's own computer, may switch it.
    can_change: bool = false,
    saved: bool = true,

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Mode {
        const p = read(struct { ok: bool = false, private: bool = false, can_change: bool = false, saved: bool = true }, gpa, body) orelse return .{};
        defer p.deinit();
        return if (p.value.ok) .{ .known = true, .private = p.value.private, .can_change = p.value.can_change, .saved = p.value.saved } else .{};
    }
};

pub const Role = enum {
    coding,
    thinking,
    prompting,

    pub fn name(r: Role) [:0]const u8 {
        return switch (r) {
            .coding => "Coding",
            .thinking => "Thinking",
            .prompting => "Prompting",
        };
    }
    pub fn title(r: Role) [:0]const u8 {
        return switch (r) {
            .coding => "CODING",
            .thinking => "THINKING",
            .prompting => "PROMPTING",
        };
    }
    /// What the engine asks this role's model for (src/worker/chat/engine.zig Role).
    pub fn does(r: Role) [:0]const u8 {
        return switch (r) {
            .coding => "Writes the answers, uses tools and edits files.",
            .thinking => "Plans the work and summarizes long conversations.",
            .prompting => "Makes the short decisions between steps.",
        };
    }
};
pub const ROLES = std.enums.values(Role);

pub const Label = Text(48);

/// The model that answers while a chosen one is not offered (src/config/garrett_routing.zig).
pub const GENERAL = "cyber-general-1";

/// One model per role, in Role's order.
pub const Table = struct {
    by: [3]Label = [_]Label{.{}} ** 3,

    const Wire = struct { coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };
    fn of(w: Wire) Table {
        var t: Table = .{};
        inline for (.{ w.coding, w.thinking, w.prompting }, 0..) |label, i| t.by[i].set(label);
        return t;
    }
    pub fn get(t: *const Table, r: Role) []const u8 {
        return t.by[@intFromEnum(r)].str();
    }
    pub fn set(t: *Table, r: Role, label: []const u8) void {
        t.by[@intFromEnum(r)].set(label);
    }
    pub fn eql(t: *const Table, other: *const Table) bool {
        for (ROLES) |r| if (!std.mem.eql(u8, t.get(r), other.get(r))) return false;
        return true;
    }
    /// The model every role is on, or empty when they differ.
    pub fn same(t: *const Table) []const u8 {
        for (ROLES) |r| if (!std.mem.eql(u8, t.get(r), t.by[0].str())) return "";
        return t.by[0].str();
    }
    /// Whether `r` is the first role on its model.
    fn first(t: *const Table, r: Role) bool {
        for (ROLES[0..@intFromEnum(r)]) |before| if (std.mem.eql(u8, t.get(before), t.get(r))) return false;
        return true;
    }

    /// "cyber-general-1", or "cyber-general-1 + cyber-router-2" when the roles differ.
    pub fn models(t: *const Table, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        for (ROLES) |r| {
            if (!t.first(r)) continue;
            w.print("{s}{s}", .{ if (r == .coding) "" else " + ", t.get(r) }) catch break;
        }
        return w.buffered();
    }

    /// "cyber-general-1 for everything", or "cyber-general-1 for coding, cyber-router-2 for thinking and prompting".
    pub fn describe(t: *const Table, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        for (ROLES) |r| {
            if (!t.first(r)) continue;
            w.print("{s}{s} for ", .{ if (r == .coding) "" else ", ", t.get(r) }) catch break;
            var n: usize = 0;
            for (ROLES) |other| if (std.mem.eql(u8, t.get(other), t.get(r))) {
                n += 1;
            };
            if (n == ROLES.len) {
                w.writeAll("everything") catch {};
                break;
            }
            var named: usize = 0;
            for (ROLES) |other| if (std.mem.eql(u8, t.get(other), t.get(r))) {
                w.print("{s}{s}", .{ if (named == 0) "" else " and ", @tagName(other) }) catch break;
                named += 1;
            };
        }
        return w.buffered();
    }
};

pub const Routing = struct {
    /// The server answered. `known`: the service could be asked which models this account may use.
    read: bool = false,
    known: bool = false,
    style: Text(16) = .{},
    chosen: Table = .{},
    /// What a turn started now runs on: differs from `chosen` only while a chosen model is not offered.
    in_use: Table = .{},
    styles: [4]Style = [_]Style{.{}} ** 4,
    n_styles: usize = 0,
    /// The saved stack in use, or empty.
    stack: Name = .{},
    stacks: [STACKS]Style = [_]Style{.{}} ** STACKS,
    n_stacks: usize = 0,
    list: [12]Model = [_]Model{.{}} ** 12, // eight service models plus the four built-in choices
    n_models: usize = 0,

    /// What the server keeps for one user (src/config/garrett_routing.zig STACKS_MAX, NAME_MAX).
    pub const STACKS = 12;
    pub const STACK_NAME = 24;
    pub const Name = Text(STACK_NAME);
    pub const Style = struct { name: Name = .{}, table: Table = .{} };
    pub const Model = struct { id: Label = .{}, available: bool = false, note: Text(120) = .{} };

    const Named = struct { name: []const u8 = "", coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Routing {
        const Wire = struct {
            ok: bool = false,
            known: bool = false,
            style: []const u8 = "",
            coding: []const u8 = "",
            thinking: []const u8 = "",
            prompting: []const u8 = "",
            in_use: Table.Wire = .{},
            styles: []const Named = &.{},
            stack: []const u8 = "",
            stacks: []const Named = &.{},
            models: []const struct { id: []const u8 = "", available: bool = true, note: []const u8 = "" } = &.{},
        };
        const p = read(Wire, gpa, body) orelse return .{};
        defer p.deinit();
        const w = p.value;
        if (!w.ok or w.coding.len == 0) return .{};
        var r: Routing = .{ .read = true, .known = w.known };
        r.style.set(w.style);
        r.chosen = .of(.{ .coding = w.coding, .thinking = w.thinking, .prompting = w.prompting });
        r.in_use = .of(w.in_use);
        for (w.styles[0..@min(w.styles.len, r.styles.len)]) |s| {
            r.styles[r.n_styles].name.set(s.name);
            r.styles[r.n_styles].table = .of(.{ .coding = s.coding, .thinking = s.thinking, .prompting = s.prompting });
            r.n_styles += 1;
        }
        r.stack.set(w.stack);
        for (w.stacks[0..@min(w.stacks.len, r.stacks.len)]) |s| {
            r.stacks[r.n_stacks].name.set(s.name);
            r.stacks[r.n_stacks].table = .of(.{ .coding = s.coding, .thinking = s.thinking, .prompting = s.prompting });
            r.n_stacks += 1;
        }
        for (w.models[0..@min(w.models.len, r.list.len)]) |m| {
            r.list[r.n_models].id.set(m.id);
            r.list[r.n_models].available = m.available;
            r.list[r.n_models].note.set(m.note);
            r.n_models += 1;
        }
        return r;
    }
    pub fn all(r: *const Routing) []const Model {
        return r.list[0..r.n_models];
    }
    /// The owner's own stacks, oldest first.
    pub fn saved(r: *const Routing) []const Style {
        return r.stacks[0..r.n_stacks];
    }
    /// The table in use has no name: a role was changed by hand and that was not saved.
    pub fn unnamed(r: *const Routing) bool {
        if (r.stack.len > 0) return false;
        for (r.styles[0..r.n_styles]) |*s| if (std.mem.eql(u8, s.name.str(), r.style.str())) return false;
        return true;
    }
    /// The stacks as the lists show them: the ready-made ones, then the owner's, so a new one never moves the others.
    pub fn count(r: *const Routing) usize {
        return r.n_styles + r.n_stacks;
    }
    pub fn at(r: *const Routing, i: usize) *const Style {
        return if (i < r.n_styles) &r.styles[i] else &r.stacks[i - r.n_styles];
    }
    /// Which of them is in use, or null for a mix without a name.
    pub fn current(r: *const Routing) ?usize {
        const own = r.stack.len > 0;
        for (0..r.count()) |i| {
            if ((i >= r.n_styles) == own and std.mem.eql(u8, r.at(i).name.str(), if (own) r.stack.str() else r.style.str())) return i;
        }
        return null;
    }

    // A change made here the way the server makes it (garrett_routing.zig), so the window can show it before the answer.

    pub fn use(r: *Routing, i: usize) void {
        const picked = r.at(i).*;
        r.stack = if (i < r.n_styles) .{} else picked.name;
        r.run(&picked.table);
    }
    /// Run on `table`. The owner's stack in use is changed with it.
    pub fn setTable(r: *Routing, table: *const Table) void {
        if (r.stack.len > 0) if (r.find(r.stack.str())) |i| {
            r.stacks[i].table = table.*;
        };
        r.run(table);
    }
    fn run(r: *Routing, table: *const Table) void {
        r.chosen = table.*;
        r.in_use = r.chosen;
        for (ROLES) |role| if (!r.offered(r.chosen.get(role))) r.in_use.set(role, GENERAL);
        r.style.set("custom");
        for (r.styles[0..r.n_styles]) |*s| if (s.table.eql(&r.chosen)) {
            r.style.set(s.name.str());
            break;
        };
    }
    /// Keep what is in use as the owner's stack `name`, in place of `was` when that is one. False when there is no room.
    pub fn put(r: *Routing, name: []const u8, was: []const u8) bool {
        const i = r.find(if (was.len > 0) was else name) orelse if (r.n_stacks < STACKS) r.n_stacks else return false;
        r.n_stacks = @max(r.n_stacks, i + 1);
        r.stack.set(name);
        r.stacks[i] = .{ .name = r.stack, .table = r.chosen };
        return true;
    }
    pub fn remove(r: *Routing, name: []const u8) void {
        const i = r.find(name) orelse return;
        std.mem.copyForwards(Style, r.stacks[i .. r.n_stacks - 1], r.stacks[i + 1 .. r.n_stacks]);
        r.n_stacks -= 1;
        if (r.find(r.stack.str()) == null) r.stack = .{};
    }
    fn find(r: *const Routing, name: []const u8) ?usize {
        for (r.saved(), 0..) |*s, i| if (std.ascii.eqlIgnoreCase(s.name.str(), name)) return i;
        return null;
    }
    /// "My stack", or "My stack 2" and so on when that is taken.
    pub fn freeName(r: *const Routing, buf: *[STACK_NAME]u8) []const u8 {
        for (1..STACKS + 2) |n| {
            const name = if (n == 1) "My stack" else std.fmt.bufPrint(buf, "My stack {d}", .{n}) catch break;
            if (r.find(name) == null) return name;
        }
        return "My stack";
    }

    /// Why the owner's stack cannot be saved under `name`, or null when it can. `was` is the stack being changed. The
    /// server decides (garrett_routing.zig Name); this says it while they type.
    pub fn nameProblem(r: *const Routing, name: []const u8, was: []const u8) ?[:0]const u8 {
        const n = std.mem.trim(u8, name, " ");
        if (n.len == 0) return "Give it a name.";
        for (n) |c| if (c < 0x20 or c > 0x7e or c == '"' or c == '\\' or c == '\'') return "Use plain letters, digits and signs, without quotes.";
        if (n[0] == '-') return "A name cannot start with a dash.";
        if (std.ascii.eqlIgnoreCase(n, "custom")) return "That name is used by the app.";
        for (r.styles[0..r.n_styles]) |*s| if (std.ascii.eqlIgnoreCase(s.name.str(), n)) return "That is the name of a ready-made stack.";
        if (was.len > 0 and std.ascii.eqlIgnoreCase(n, was)) return null;
        for (r.saved()) |*s| if (std.ascii.eqlIgnoreCase(s.name.str(), n)) return "You already have a stack with that name.";
        return if (was.len == 0 and r.n_stacks == STACKS) "You have as many stacks as there can be. Delete one first." else null;
    }
    /// Whether this account is offered every model of `table`. Without a catalog the server uses General.
    pub fn offers(r: *const Routing, table: *const Table) bool {
        for (ROLES) |role| if (!r.offered(table.get(role))) return false;
        return true;
    }
    pub fn offered(r: *const Routing, label: []const u8) bool {
        if (std.mem.eql(u8, label, GENERAL)) return true;
        if (!r.known) return false;
        for (r.all()) |*m| if (m.available and std.mem.eql(u8, m.id.str(), label)) return true;
        return false;
    }
};

pub const History = struct {
    pub const DAYS = 14;
    pub const Day = struct { date: Text(10) = .{}, requests: i64 = 0, failed: i64 = 0, input: i64 = 0, output: i64 = 0 };
    pub const Count = struct { id: Label = .{}, requests: i64 = 0 };

    read: bool = false,
    known: bool = false,
    list: [DAYS]Day = [_]Day{.{}} ** DAYS,
    n_days: usize = 0,
    counts: [8]Count = [_]Count{.{}} ** 8,
    n_models: usize = 0,

    /// The newest DAYS of the answer; the service counts a day without requests as zeros, so none is missing.
    pub fn parse(gpa: std.mem.Allocator, body: []const u8) History {
        const Wire = struct {
            ok: bool = false,
            known: bool = false,
            days: []const struct { date: []const u8 = "", requests: i64 = 0, failed: i64 = 0, input: i64 = 0, output: i64 = 0 } = &.{},
            models: []const struct { id: []const u8 = "", requests: i64 = 0 } = &.{},
        };
        const p = read(Wire, gpa, body) orelse return .{};
        defer p.deinit();
        const w = p.value;
        var h: History = .{ .read = w.ok, .known = w.ok and w.known };
        for (w.days[w.days.len -| DAYS..]) |d| {
            h.list[h.n_days] = .{ .requests = @max(d.requests, 0), .failed = @max(d.failed, 0), .input = @max(d.input, 0), .output = @max(d.output, 0) };
            h.list[h.n_days].date.set(d.date);
            h.n_days += 1;
        }
        for (w.models[0..@min(w.models.len, h.counts.len)]) |m| {
            h.counts[h.n_models] = .{ .requests = @max(m.requests, 0) };
            h.counts[h.n_models].id.set(m.id);
            h.n_models += 1;
        }
        return h;
    }
    pub fn days(h: *const History) []const Day {
        return h.list[0..h.n_days];
    }
    pub fn models(h: *const History) []const Count {
        return h.counts[0..h.n_models];
    }
    pub fn most(h: *const History) i64 {
        var n: i64 = 0;
        for (h.days()) |d| n = @max(n, d.requests);
        return n;
    }
};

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

pub const Sources = struct {
    read: bool = false,
    list: [12]Source = [_]Source{.{}} ** 12,
    n: usize = 0,

    pub const Kind = enum { local, env, default, key, cloudflare, other };
    pub const Source = struct {
        kind: Kind = .other,
        name: Text(64) = .{},
        base: Text(192) = .{},
        ids: [16]Text(96) = [_]Text(96){.{}} ** 16,
        n_models: usize = 0,
        /// Models it has beyond the ones kept here.
        more: usize = 0,
        has_key: bool = false,

        pub fn models(s: *const Source) []const Text(96) {
            return s.ids[0..s.n_models];
        }
    };

    pub fn parse(gpa: std.mem.Allocator, body: []const u8) Sources {
        const Wire = struct {
            ok: bool = false,
            sources: []const struct { kind: []const u8 = "", name: []const u8 = "", base_url: []const u8 = "", models: []const []const u8 = &.{}, has_key: bool = false } = &.{},
        };
        const p = read(Wire, gpa, body) orelse return .{};
        defer p.deinit();
        var out: Sources = .{ .read = p.value.ok };
        for (p.value.sources) |s| {
            if (out.n == out.list.len) break;
            const to = &out.list[out.n];
            // An address or a model name that does not fit whole would name something else.
            if (s.base_url.len == 0 or s.base_url.len > to.base.buf.len) continue;
            to.* = .{ .kind = std.meta.stringToEnum(Kind, s.kind) orelse .other, .has_key = s.has_key };
            to.name.set(s.name);
            to.base.set(s.base_url);
            for (s.models) |m| {
                if (m.len == 0 or m.len > to.ids[0].buf.len) continue;
                if (to.n_models == to.ids.len) {
                    to.more += 1;
                    continue;
                }
                to.ids[to.n_models].set(m);
                to.n_models += 1;
            }
            out.n += 1;
        }
        return out;
    }
    pub fn all(s: *const Sources) []const Source {
        return s.list[0..s.n];
    }
};

/// Point the chat at a source and one of its models, in the terms Settings already has: the local runtime, a catalog
/// provider whose key this server keeps, or a custom address. Per-role models, where set, stay as they are. Cloudflare
/// is not taken here: its login is the Cloudflare default's own switch (main.zig applyCfDefaultLocked).
pub fn seat(s: *store_mod.Settings, from: *const Sources.Source, model: []const u8) void {
    const put = struct {
        fn f(buf: []u8, v: []const u8) usize {
            const n = @min(buf.len, v.len);
            @memcpy(buf[0..n], v[0..n]);
            return n;
        }
    }.f;
    const base = from.base.str();
    s.cf_default = 2;
    s.chat_base_len = 0;
    s.clearKeyFor(0); // the last address's; saving the settings loads the one kept for this address (chat.zig loadKey)
    if (from.kind == .key) {
        for (catalog.providers, 0..) |p, i| if (std.mem.eql(u8, p.label, from.name.str())) {
            s.chat_kind = 1;
            s.chat_byok = @intCast(i);
        };
    } else if (from.kind == .local and std.mem.eql(u8, from.name.str(), "Ollama")) {
        s.chat_kind = 0;
        if (!std.mem.eql(u8, base, "http://127.0.0.1:11434/v1")) s.chat_base_len = @intCast(put(&s.chat_base, base));
    } else {
        s.chat_kind = 2;
        s.chat_base_len = @intCast(put(&s.chat_base, base));
    }
    s.chat_model_len = @intCast(put(&s.chat_model, model));
}

/// Whether the chat runs on this source now: putting it there again would change nothing.
pub fn seated(s: *const store_mod.Settings, from: *const Sources.Source) bool {
    if (from.kind == .cloudflare) return false;
    var same = s.*;
    seat(&same, from, s.chatModel());
    return same.chat_kind == s.chat_kind and (s.chat_kind != 1 or same.chat_byok == s.chat_byok) and
        std.mem.eql(u8, same.chat_base[0..same.chat_base_len], s.chat_base[0..s.chat_base_len]);
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "the mode is private only when the server says so" {
    const on = Mode.parse(tt.allocator, "{\"ok\":true,\"private\":true,\"hosted\":false,\"signed_in\":false,\"can_change\":true,\"saved\":true}");
    try tt.expect(on.known and on.private and on.can_change);
    for ([_][]const u8{ "", "not json", "{\"ok\":false,\"err\":\"not found\",\"private\":true}" }) |body| {
        const m = Mode.parse(tt.allocator, body);
        try tt.expect(!m.known and !m.private and !m.can_change);
    }
}

test "missing availability implies access and explicit restrictions still use the runtime fallback" {
    var r = Routing.parse(std.testing.allocator,
        \\{"ok":true,"known":true,"coding":"a","models":[{"id":"a"},{"id":"b","available":false}]}
    );
    try std.testing.expect(r.offered("a"));
    try std.testing.expect(!r.offered("b"));
    r.known = false;
    try std.testing.expect(!r.offered("a") and r.offered(GENERAL));
}

test "the routing table says which model answers for which role" {
    const r = Routing.parse(tt.allocator,
        \\{"ok":true,"hosted":true,"signed_in":true,"known":true,"style":"custom","coding":"general","thinking":"router","prompting":"router",
        \\ "in_use":{"coding":"general","thinking":"general","prompting":"general"},
        \\ "styles":[{"name":"general","coding":"general","thinking":"general","prompting":"general"}],
        \\ "models":[{"id":"general","available":true,"note":""},{"id":"router","available":false,"note":"Economy model"}]}
    );
    var b: [160]u8 = undefined;
    try tt.expect(r.read and r.known);
    try tt.expectEqualStrings("router", r.chosen.get(.prompting));
    try tt.expectEqualStrings("general for coding, router for thinking and prompting", r.chosen.describe(&b));
    try tt.expectEqualStrings("general + router", r.chosen.models(&b));
    try tt.expectEqualStrings("general for everything", r.in_use.describe(&b));
    try tt.expectEqualStrings("general", r.in_use.models(&b));
    try tt.expectEqual(@as(usize, 1), r.n_styles);
    try tt.expect(r.all()[0].available and !r.all()[1].available);
    try tt.expect(r.offers(&r.styles[0].table) and !r.offers(&r.chosen));
    var odd: Table = .{};
    for ([_][]const u8{ "a", "b", "a" }, 0..) |l, i| odd.by[i].set(l);
    try tt.expectEqualStrings("a for coding and prompting, b for thinking", odd.describe(&b));
    try tt.expect(!Routing.parse(tt.allocator, "{\"ok\":false,\"err\":\"not found\"}").read);
}

test "the owner's stacks are read with the ready-made ones, and a name says why it cannot be used" {
    const gpa = std.testing.allocator;
    const r = Routing.parse(gpa,
        \\{"ok":true,"known":true,"style":"economy","coding":"b","thinking":"b","prompting":"b","stack":"Night work",
        \\ "styles":[{"name":"general","coding":"a","thinking":"a","prompting":"a"},{"name":"economy","coding":"b","thinking":"b","prompting":"b"}],
        \\ "stacks":[{"name":"Night work","coding":"b","thinking":"b","prompting":"b"},{"name":"Day","coding":"a","thinking":"b","prompting":"b"}],
        \\ "models":[{"id":"a","available":true},{"id":"b","available":true}]}
    );
    try std.testing.expectEqual(@as(usize, 2), r.saved().len);
    try std.testing.expectEqualStrings("Night work", r.stack.str());
    try std.testing.expectEqualStrings("a", r.saved()[1].table.get(.coding));
    try std.testing.expect(!r.unnamed());
    var by_hand = r;
    by_hand.stack.set("");
    try std.testing.expect(!by_hand.unnamed()); // still the table of a ready-made one
    by_hand.style.set("custom");
    try std.testing.expect(by_hand.unnamed());

    try std.testing.expect(r.nameProblem("Evening", "") == null);
    try std.testing.expect(r.nameProblem("night work", "Night work") == null); // the same one, cased another way
    for ([_][2][]const u8{ .{ "  ", "" }, .{ "Economy", "" }, .{ "custom", "" }, .{ "day", "" }, .{ "Day", "Night work" }, .{ "a\"b", "" }, .{ "caf\xc3\xa9", "" }, .{ "--all", "" } }) |bad| {
        try std.testing.expect(r.nameProblem(bad[0], bad[1]) != null);
    }
    var full = r;
    full.n_stacks = Routing.STACKS;
    for (full.stacks[2..], 2..) |*s, i| s.name.set(&.{ 's', '0' + @as(u8, @intCast(i)) });
    try std.testing.expect(full.nameProblem("Evening", "") != null and full.nameProblem("Evening", "Day") == null);
}

test "usage keeps the newest days and the tallest one sets the scale" {
    var body: std.Io.Writer.Allocating = .init(tt.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"ok\":true,\"known\":true,\"days\":[");
    for (0..20) |i| try body.writer.print("{s}{{\"date\":\"2026-12-{d:0>2}\",\"requests\":{d},\"failed\":0,\"input\":10,\"output\":1}}", .{ if (i == 0) "" else ",", i + 1, i });
    try body.writer.writeAll("],\"models\":[{\"id\":\"general\",\"requests\":190}]}");
    const h = History.parse(tt.allocator, body.written());
    try tt.expectEqual(@as(usize, History.DAYS), h.n_days);
    try tt.expectEqualStrings("2026-12-20", h.days()[History.DAYS - 1].date.str());
    try tt.expectEqual(@as(i64, 19), h.most());
    try tt.expectEqual(@as(i64, 190), h.models()[0].requests);
    const none = History.parse(tt.allocator, "{\"ok\":true,\"known\":false,\"days\":[],\"models\":[]}");
    try tt.expect(none.read and !none.known and none.most() == 0);
    var b: [32]u8 = undefined;
    try tt.expectEqualStrings("1,234,567", grouped(&b, 1234567));
    try tt.expectEqualStrings("0", grouped(&b, -4));
}

test "a source found here becomes the chat's provider" {
    const found = Sources.parse(tt.allocator,
        \\{"ok":true,"private":true,"sources":[
        \\ {"kind":"local","name":"Ollama","base_url":"http://127.0.0.1:11434/v1","models":["llama-a","llama-b"],"has_key":false},
        \\ {"kind":"local","name":"Model server on port 1234","base_url":"http://127.0.0.1:1234/v1","models":["served"],"has_key":false},
        \\ {"kind":"key","name":"OpenAI","base_url":"https://api.openai.com/v1","models":["m"],"has_key":true},
        \\ {"kind":"new-kind","name":"x","base_url":"","models":[]}]}
    );
    try tt.expectEqual(@as(usize, 3), found.n);
    var s: store_mod.Settings = .{};
    s.cf_default = 1;
    s.chat_key_len = 9;
    seat(&s, &found.all()[0], "llama-b");
    try tt.expectEqual(@as(u8, 0), s.chat_key_len); // a key entered for another address does not come along
    try tt.expectEqual(@as(u8, 0), s.chat_kind);
    try tt.expectEqualStrings("", s.chatBase()); // the default address needs no override
    try tt.expectEqualStrings("llama-b", s.chatModel());
    try tt.expectEqual(@as(u8, 2), s.cf_default); // a choice of one's own turns the Cloudflare default off
    try tt.expect(seated(&s, &found.all()[0]) and !seated(&s, &found.all()[1]));
    seat(&s, &found.all()[1], "served");
    try tt.expectEqual(@as(u8, 2), s.chat_kind);
    try tt.expectEqualStrings("http://127.0.0.1:1234/v1", s.chatBase());
    try tt.expect(seated(&s, &found.all()[1]) and !seated(&s, &found.all()[0]));
    for (catalog.providers) |p| {
        if (p.needs_account or !p.needs_key) continue;
        var key = found.all()[2];
        key.name.set(p.label);
        seat(&s, &key, p.models[0].id);
        try tt.expectEqual(@as(u8, 1), s.chat_kind);
        try tt.expectEqualStrings(p.key, catalog.providers[s.chat_byok].key);
        try tt.expectEqualStrings("", s.chatBase());
    }
}

test "a stack picked, changed, named and deleted shows as the server will answer" {
    const body =
        \\{"ok":true,"known":true,"style":"general","stack":"","coding":"cyber-general-1","thinking":"cyber-general-1","prompting":"cyber-general-1",
        \\"in_use":{"coding":"cyber-general-1","thinking":"cyber-general-1","prompting":"cyber-general-1"},
        \\"styles":[{"name":"general","coding":"cyber-general-1","thinking":"cyber-general-1","prompting":"cyber-general-1"},
        \\{"name":"balanced","coding":"cyber-general-1","thinking":"cyber-router-2","prompting":"cyber-router-2"}],
        \\"stacks":[{"name":"My stack","coding":"cyber-router-2","thinking":"cyber-router-2","prompting":"cyber-router-2"}],
        \\"models":[{"id":"cyber-general-1","available":true},{"id":"cyber-router-2","available":true},{"id":"cyber-advanced-2","available":false}]}
    ;
    var r = Routing.parse(tt.allocator, body);
    try tt.expectEqual(@as(usize, 3), r.count());
    try tt.expectEqual(@as(?usize, 0), r.current());
    r.use(2);
    try tt.expectEqual(@as(?usize, 2), r.current());
    try tt.expectEqualStrings("cyber-router-2", r.in_use.get(.coding));
    r.use(1);
    try tt.expectEqual(@as(?usize, 1), r.current());
    try tt.expectEqualStrings("", r.stack.str());

    // a ready-made stack changed by hand is a mix without a name, and one again when it matches
    var table = r.chosen;
    table.set(.coding, "cyber-advanced-2");
    r.setTable(&table);
    try tt.expect(r.unnamed() and r.current() == null);
    try tt.expectEqualStrings("cyber-general-1", r.in_use.get(.coding)); // not offered: it runs on the general model
    try tt.expectEqualStrings("cyber-general-1", r.styles[1].table.get(.coding));
    table.set(.coding, "cyber-general-1");
    r.setTable(&table);
    try tt.expectEqual(@as(?usize, 1), r.current());

    // saved under a free name, then changed as it stands, renamed and deleted
    var b: [Routing.STACK_NAME]u8 = undefined;
    const name = r.freeName(&b);
    try tt.expectEqualStrings("My stack 2", name);
    try tt.expect(r.put(name, ""));
    try tt.expectEqual(@as(?usize, 3), r.current()); // the owner's stack, though a ready-made one is the same
    table.set(.prompting, "cyber-general-1");
    r.setTable(&table);
    try tt.expectEqual(@as(?usize, 3), r.current());
    try tt.expectEqualStrings("cyber-general-1", r.stacks[1].table.get(.prompting));
    try tt.expect(r.put("Night work", "My stack 2"));
    try tt.expectEqual(@as(usize, 2), r.n_stacks);
    try tt.expectEqualStrings("Night work", r.at(3).name.str());
    r.remove("Night work");
    try tt.expect(r.stack.len == 0 and r.n_stacks == 1);
    try tt.expectEqualStrings("cyber-router-2", (Table{ .by = r.stacks[0].table.by }).same());
    try tt.expectEqualStrings("", r.chosen.same());

    while (r.put(r.freeName(&b), "")) {}
    try tt.expectEqual(@as(usize, Routing.STACKS), r.n_stacks);
}
