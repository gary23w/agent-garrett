//! The routing table: which Agent Garrett model each role of a turn runs on.
//!
//! A turn is not one kind of work. The engine asks for a model by role (worker/chat/engine.zig Role): `coding` writes
//! the replies and does the work, `thinking` plans and summarizes, `prompting` makes the short decisions between
//! steps and drives a swarm's housekeeping. The service offers more than one labelled model and charges each request
//! what it used, so which label answers for which role is the owner's lever on what their account is spent on.
//!
//!   GET  /api/v1/garrett/routing   the table, the styles, and the selectable labels and their current availability
//!   POST /api/v1/garrett/routing   {"style":"economy"} or any of {"coding":"...","thinking":"...","prompting":"..."}
//!                                  {"stack":"Night work"}                    use a stack the owner saved
//!                                  {"save":"Night work","coding":"...",...}  save one and use it; "was" names the one it replaces
//!                                  {"remove":"Night work"}                   forget one; the table in use stays
//!
//! A stack is a table the owner named. A style is one that came with the app; both are only names for a table, and the
//! table is what a turn reads.
//!
//! The table is kept per user, in this server's data folder ({data}/u{uid}/garrett-routing.json); the desk and the
//! command line change the same one. With no table every role runs on garrett_model.MODEL, as it always did.
//!
//! A label is only ever used while the service lists it as available. When it stops being offered, the role runs on
//! garrett_model.MODEL and the table keeps the choice for when it comes back.

const std = @import("std");
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const garrett_model = @import("garrett_model.zig");
const garrett_oauth = @import("garrett_oauth.zig");
const App = http.App;

const GENERAL = garrett_model.MODEL;
/// The economy model: fewer credits for the same tokens.
const ECONOMY = "cyber-router-2";

/// A choice can outlive the last catalog fetch or the account's current access.
/// Only inUse decides which model may actually receive a request.
const builtins = [_][]const u8{ GENERAL, "cyber-general-2", ECONOMY, "cyber-advanced-2" };
fn selectable(label: []const u8, list: ?*const garrett_model.Models) bool {
    for (builtins) |id| if (std.mem.eql(u8, label, id)) return true;
    return if (list) |models| models.find(label) != null else false;
}

pub const Label = struct {
    buf: [garrett_model.LABEL_MAX]u8 = undefined,
    len: usize = 0,

    pub fn of(label: []const u8) Label {
        var l: Label = .{};
        const v = if (garrett_model.validLabel(label)) label else GENERAL;
        @memcpy(l.buf[0..v.len], v);
        l.len = v.len;
        return l;
    }
    pub fn str(l: *const Label) []const u8 {
        return l.buf[0..l.len];
    }
    fn eql(l: *const Label, other: []const u8) bool {
        return std.mem.eql(u8, l.str(), other);
    }
};

pub const Table = struct {
    coding: Label,
    thinking: Label,
    prompting: Label,

    pub fn from(coding: []const u8, thinking: []const u8, prompting: []const u8) Table {
        return .{ .coding = .of(coding), .thinking = .of(thinking), .prompting = .of(prompting) };
    }
    fn same(t: *const Table, o: *const Table) bool {
        return t.coding.eql(o.coding.str()) and t.thinking.eql(o.thinking.str()) and t.prompting.eql(o.prompting.str());
    }
    fn onlyGeneral(t: *const Table) bool {
        return t.coding.eql(GENERAL) and t.thinking.eql(GENERAL) and t.prompting.eql(GENERAL);
    }
};

/// A style is a ready-made table. It is not stored: the table is, and the style shown is the first that matches it.
pub const Style = enum { general, balanced, economy };

pub fn preset(style: Style) Table {
    return switch (style) {
        .general => .from(GENERAL, GENERAL, GENERAL),
        // The short decisions between steps are many and small: they move first. The replies and the plans stay.
        .balanced => .from(GENERAL, GENERAL, ECONOMY),
        .economy => .from(ECONOMY, ECONOMY, ECONOMY),
    };
}

/// The style whose table this is, or "custom".
fn styleOf(t: *const Table) []const u8 {
    for (std.enums.values(Style)) |s| if (t.same(&preset(s))) return @tagName(s);
    return "custom";
}

// ------------------------------------------------------------------------------ the kept table

const FILE_MAX = 6144;
var file_mtx: std.Io.Mutex = .init;

fn pathFor(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/u{d}/garrett-routing.json", .{ app.data, uid }) catch null;
}

/// The stacks one user can keep, and how long a name may be: what a row of cards and one terminal line can show.
const STACKS_MAX = 12;
const NAME_MAX = 24;

/// A stack's name: words the owner typed. Printable ASCII, because the window draws nothing else; no quotes or
/// backslash, so it can be typed in a terminal and kept in JSON as it is.
pub const Name = struct {
    buf: [NAME_MAX]u8 = undefined,
    len: usize = 0,

    pub fn of(raw: []const u8) ?Name {
        const v = std.mem.trim(u8, raw, " ");
        if (v.len == 0 or v.len > NAME_MAX) return null;
        for (v) |c| if (c < 0x20 or c > 0x7e or c == '"' or c == '\\' or c == '\'') return null;
        var n: Name = .{ .len = v.len };
        @memcpy(n.buf[0..v.len], v);
        return n;
    }
    pub fn str(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
    /// A name the app uses itself, so a stack called that could not be told from it.
    fn taken(n: *const Name) bool {
        for (std.enums.values(Style)) |s| if (std.ascii.eqlIgnoreCase(@tagName(s), n.str())) return true;
        return std.ascii.eqlIgnoreCase("custom", n.str()) or n.str()[0] == '-'; // a dash would read as an option
    }
};

pub const Stack = struct { name: Name = .{}, table: Table };

/// What is kept for one user: the table in use, the name of the stack it came from (none after a role was changed by
/// hand), and the stacks they saved, oldest first.
pub const Kept = struct {
    table: Table,
    stack: Name = .{},
    list: [STACKS_MAX]Stack = undefined,
    n: usize = 0,

    fn all(k: *const Kept) []const Stack {
        return k.list[0..k.n];
    }
    fn find(k: *const Kept, name: []const u8) ?usize {
        for (k.all(), 0..) |*s, i| if (std.ascii.eqlIgnoreCase(s.name.str(), name)) return i;
        return null;
    }
    /// The stack in use: only while its table still is the one a turn runs on.
    fn current(k: *const Kept) []const u8 {
        const i = k.find(k.stack.str()) orelse return "";
        return if (k.list[i].table.same(&k.table)) k.list[i].name.str() else "";
    }
    fn put(k: *Kept, s: Stack, was: []const u8) error{Full}!void {
        const at = (if (was.len > 0) k.find(was) else null) orelse k.find(s.name.str()) orelse blk: {
            if (k.n == STACKS_MAX) return error.Full;
            k.n += 1;
            break :blk k.n - 1;
        };
        k.list[at] = s;
        k.stack = s.name;
        k.table = s.table;
    }
    fn remove(k: *Kept, at: usize) void {
        std.mem.copyForwards(Stack, k.list[at .. k.n - 1], k.list[at + 1 .. k.n]);
        k.n -= 1;
    }
};

/// `uid`'s table as they chose it; every role on the general model when they chose none.
pub fn chosen(app: *App, uid: u64) Table {
    return kept(app, uid).table;
}

fn kept(app: *App, uid: u64) Kept {
    var out: Kept = .{ .table = preset(.general) };
    var pb: [700]u8 = undefined;
    const path = pathFor(app, uid, &pb) orelse return out;
    var fb: [FILE_MAX]u8 = undefined;
    const raw = blk: {
        file_mtx.lockUncancelable(app.io);
        defer file_mtx.unlock(app.io);
        break :blk std.Io.Dir.cwd().readFile(app.io, path, &fb) catch return out;
    };
    var mem: [6144]u8 = undefined; // the rows only: their text stays in `fb`
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const Row = struct { name: []const u8 = "", coding: []const u8 = GENERAL, thinking: []const u8 = GENERAL, prompting: []const u8 = GENERAL };
    const Wire = struct { coding: []const u8 = GENERAL, thinking: []const u8 = GENERAL, prompting: []const u8 = GENERAL, stack: []const u8 = "", stacks: []const Row = &.{} };
    const k = std.json.parseFromSliceLeaky(Wire, fba.allocator(), raw, .{ .ignore_unknown_fields = true }) catch return out;
    out.table = .from(k.coding, k.thinking, k.prompting);
    out.stack = Name.of(k.stack) orelse .{};
    for (k.stacks) |*s| {
        if (out.n == STACKS_MAX) break;
        const name = Name.of(s.name) orelse continue;
        if (name.taken() or out.find(name.str()) != null) continue;
        out.list[out.n] = .{ .name = name, .table = .from(s.coding, s.thinking, s.prompting) };
        out.n += 1;
    }
    return out;
}

fn save(app: *App, uid: u64, k: *const Kept) !void {
    var pb: [700]u8 = undefined;
    const path = pathFor(app, uid, &pb) orelse return error.PathTooLong;
    var bb: [FILE_MAX]u8 = undefined;
    var w = std.Io.Writer.fixed(&bb);
    // Labels are plain words (validLabel) and a name holds no quote or backslash (Name.of): nothing needs escaping.
    try w.print("{{\"coding\":\"{s}\",\"thinking\":\"{s}\",\"prompting\":\"{s}\",\"stack\":\"{s}\",\"stacks\":[", .{ k.table.coding.str(), k.table.thinking.str(), k.table.prompting.str(), k.stack.str() });
    for (k.all(), 0..) |*s, i| {
        try w.print("{s}{{\"name\":\"{s}\",\"coding\":\"{s}\",\"thinking\":\"{s}\",\"prompting\":\"{s}\"}}", .{ if (i > 0) "," else "", s.name.str(), s.table.coding.str(), s.table.thinking.str(), s.table.prompting.str() });
    }
    try w.writeAll("]}\n");
    const body = w.buffered();
    file_mtx.lockUncancelable(app.io);
    defer file_mtx.unlock(app.io);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| _ = try cwd.createDirPathStatus(app.io, dir, .default_dir);
    var tb: [710]u8 = undefined;
    const part = try std.fmt.bufPrint(&tb, "{s}.part", .{path});
    try cwd.writeFile(app.io, .{ .sub_path = part, .data = body });
    errdefer cwd.deleteFile(app.io, part) catch {};
    try cwd.rename(part, cwd, path, app.io);
}

// ------------------------------------------------------------------------------ what a turn uses

/// The table `uid`'s next request runs on: their own, with every label the service does not offer now replaced by the
/// general model. A table that names only the general model asks nobody.
pub fn inUse(app: *App, uid: u64) Table {
    const t = chosen(app, uid);
    if (t.onlyGeneral()) return t;
    const list = garrett_model.modelsFor(app, uid) orelse return preset(.general);
    return offered(&t, &list);
}

fn offered(t: *const Table, list: *const garrett_model.Models) Table {
    const pick = struct {
        fn of(l: *const Label, from: *const garrett_model.Models) []const u8 {
            return if (from.offers(l.str())) l.str() else GENERAL;
        }
    }.of;
    return .from(pick(&t.coding, list), pick(&t.thinking, list), pick(&t.prompting, list));
}

/// The endpoints of one turn, by role. `thinking` and `prompting` are null when they run on coding's model, which is
/// how the engine knows there is no second model (ModelTrio.pick, independentReviewer).
pub const Trio = struct {
    coding: garrett_model.Resolved,
    thinking: ?garrett_model.Resolved = null,
    prompting: ?garrett_model.Resolved = null,
};

/// Where each role of `uid`'s turn sends its requests, `arena`'s. Null when this server does not run on the hosted
/// model (private mode, or a test's App): the caller keeps the providers it was given.
pub fn trio(app: *App, uid: u64, arena: std.mem.Allocator) ?Trio {
    const at = garrett_model.resolve(app, uid, arena) orelse return null;
    const t = inUse(app, uid);
    const coding = arena.dupe(u8, t.coding.str()) catch return .{ .coding = at };
    var out: Trio = .{ .coding = .{ .base = at.base, .key = at.key, .model = coding } };
    inline for (.{ "thinking", "prompting" }) |role| {
        const l = @field(t, role);
        if (!l.eql(coding)) {
            if (arena.dupe(u8, l.str())) |model| {
                @field(out, role) = .{ .base = at.base, .key = at.key, .model = model };
            } else |_| {}
        }
    }
    return out;
}

// ------------------------------------------------------------------------------ the route

const ROLES = .{ "coding", "thinking", "prompting" };

/// GET and POST /api/v1/garrett/routing. `known` is false when the service could not be asked which models this
/// account may use; the table can then only be put back on the general model.
pub fn routing(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = http.requireUser(app, req, res) orelse return;
    res.content_type = .JSON;
    const list = garrett_model.modelsFor(app, u.id);
    if (req.method == .POST) {
        const Body = struct { style: []const u8 = "", coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "", stack: []const u8 = "", save: []const u8 = "", was: []const u8 = "", remove: []const u8 = "" };
        const b = (req.json(Body) catch return http.badReq(res, "malformed JSON body")) orelse return http.badReq(res, "bad body");
        const has = kept(app, u.id);
        if (b.remove.len > 0) {
            var left = has;
            left.remove(left.find(b.remove) orelse return http.badReq(res, "There is no saved stack with that name."));
            save(app, u.id, &left) catch return http.serverErr(res, "The routing table could not be saved.");
            return show(app, u.id, res, list);
        }
        const named: ?Name = if (b.save.len == 0) null else blk: {
            const name = Name.of(b.save) orelse return http.badReq(res, try std.fmt.allocPrint(res.arena, "A stack's name is 1 to {d} plain letters, digits or signs, without quotes or a backslash.", .{NAME_MAX}));
            if (name.taken()) return http.badReq(res, "That name is already used by the app. Choose another.");
            if (b.was.len > 0 and !std.ascii.eqlIgnoreCase(b.was, name.str())) {
                if (has.find(b.was) == null) return http.badReq(res, "There is no saved stack with that name.");
                if (has.find(name.str()) != null) return http.badReq(res, "You already have a stack with that name.");
            } else if (has.n == STACKS_MAX and has.find(name.str()) == null) {
                return http.badReq(res, try std.fmt.allocPrint(res.arena, "You have {d} saved stacks, the most there can be. Delete one first.", .{STACKS_MAX}));
            }
            break :blk name;
        };
        var next = has.table;
        if (b.style.len > 0) {
            next = preset(std.meta.stringToEnum(Style, b.style) orelse return http.badReq(res, "style is general, balanced or economy"));
        } else if (b.stack.len > 0) {
            next = has.list[has.find(b.stack) orelse return http.badReq(res, "There is no saved stack with that name.")].table;
        }
        inline for (ROLES) |role| {
            const label = @field(b, role);
            if (label.len > 0) {
                if (!garrett_model.validLabel(label)) return http.badReq(res, "unknown model");
                @field(next, role) = .of(label);
            }
        }
        inline for (ROLES) |role| {
            const l = @field(next, role);
            // Only what this request sets is checked: a label chosen earlier that is not offered now stays in the table.
            // A stack can be renamed, or have another role changed, while a model it names is not offered.
            const had = if (named != null and b.was.len > 0) has.find(b.was) else null;
            const same = if (had) |i| @field(has.list[i].table, role).eql(l.str()) else false;
            const set = !same and (b.style.len > 0 or b.stack.len > 0 or @field(b, role).len > 0);
            if (set and !l.eql(GENERAL)) {
                if (list == null) {
                    if (!app.hosted()) return http.badReq(res, "Switch back to Agent Garrett to choose hosted models.");
                    if (!garrett_oauth.signedIn(app, u.id)) return http.badReq(res, "Sign in to Agent Garrett to choose hosted models.");
                }
                if (!selectable(l.str(), if (list) |*models| models else null)) return http.badReq(res, "unknown model");
            }
        }
        var after = has;
        after.table = next;
        if (named) |name| {
            after.put(.{ .name = name, .table = next }, b.was) catch return http.badReq(res, "There is no room for another stack.");
        } else if (b.stack.len > 0) {
            after.stack = has.list[has.find(b.stack).?].name;
        } else if (b.style.len > 0) after.stack = .{};
        save(app, u.id, &after) catch return http.serverErr(res, "The routing table could not be saved.");
    }
    return show(app, u.id, res, list);
}

/// The answer to both: the table, what a turn would run on, and everything it can be changed to.
fn show(app: *App, uid: u64, res: *httpz.Response, list: ?garrett_model.Models) !void {
    const k = kept(app, uid);
    const t = k.table;
    const now = if (list) |*l| offered(&t, l) else preset(.general);
    const Shown = struct { id: []const u8, available: bool, note: []const u8 };
    var shown: std.ArrayListUnmanaged(Shown) = .empty;
    if (list) |*l| {
        for (l.all()) |*m| try shown.append(res.arena, .{ .id = try res.arena.dupe(u8, m.id()), .available = m.available, .note = try res.arena.dupe(u8, m.note()) });
    }
    for (builtins) |id| {
        if (list) |*l| if (l.find(id) != null) continue;
        try shown.append(res.arena, .{ .id = id, .available = std.mem.eql(u8, id, GENERAL), .note = "" });
    }
    const styles = std.enums.values(Style);
    const Made = struct { name: []const u8, coding: []const u8, thinking: []const u8, prompting: []const u8 };
    const saved = try res.arena.alloc(Made, k.n);
    for (k.all(), saved) |*s, *m| m.* = .{ .name = s.name.str(), .coding = s.table.coding.str(), .thinking = s.table.thinking.str(), .prompting = s.table.prompting.str() };
    var tables: [styles.len]Table = undefined;
    var made: [styles.len]Made = undefined;
    for (styles, &tables, &made) |s, *from, *m| {
        from.* = preset(s);
        m.* = .{ .name = @tagName(s), .coding = from.coding.str(), .thinking = from.thinking.str(), .prompting = from.prompting.str() };
    }
    try res.json(.{
        .ok = true,
        .hosted = app.hosted(),
        .signed_in = garrett_oauth.signedIn(app, uid),
        .known = list != null,
        .style = styleOf(&t),
        // The saved stack in use, or "". It can have the same table as a style: both names are then true.
        .stack = k.current(),
        .stacks = saved,
        .coding = t.coding.str(),
        .thinking = t.thinking.str(),
        .prompting = t.prompting.str(),
        // What a turn started now would run on: differs from the table only while a chosen label is not offered.
        .in_use = .{ .coding = now.coding.str(), .thinking = now.thinking.str(), .prompting = now.prompting.str() },
        .styles = &made,
        .models = shown.items,
    }, .{});
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

test "a style is shown by the table it makes, and any other table is custom" {
    // each is its own table: two that matched would show the first one whichever was picked
    for (std.enums.values(Style)) |s| try tt.expectEqualStrings(@tagName(s), styleOf(&preset(s)));
    try tt.expectEqualStrings("custom", styleOf(&Table.from(ECONOMY, GENERAL, ECONOMY)));
    // every style keeps to the labels the service has, and one that is not a label never gets in
    for (std.enums.values(Style)) |s| {
        const t = preset(s);
        inline for (ROLES) |role| {
            const l = @field(t, role);
            try tt.expect(l.eql(GENERAL) or l.eql(ECONOMY));
        }
    }
    try tt.expect(Label.of("no such\"model").eql(GENERAL));
}

test "the table is kept per user, and a role runs on the general model while its label is not offered" {
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(gpa, io, "zig-routing-table-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    const uid: u64 = 910_001;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // No table: one model, and no second endpoint for the engine to see.
    const plain = trio(&ta.app, uid, a).?;
    try tt.expectEqualStrings(GENERAL, plain.coding.model);
    try tt.expect(plain.thinking == null and plain.prompting == null);

    try save(&ta.app, uid, &.{ .table = .from(GENERAL, ECONOMY, ECONOMY) });
    try tt.expect(chosen(&ta.app, uid + 1).onlyGeneral()); // another user's table is their own
    garrett_model.testModels(io, uid, garrett_model.testList(&.{ GENERAL, ECONOMY }));
    const split = trio(&ta.app, uid, a).?;
    try tt.expectEqualStrings(GENERAL, split.coding.model);
    try tt.expectEqualStrings(ECONOMY, split.thinking.?.model);
    try tt.expectEqualStrings(ECONOMY, split.prompting.?.model);
    try tt.expectEqualStrings(split.coding.base, split.thinking.?.base); // the relay, with the same bearer
    try tt.expectEqualStrings(split.coding.key, split.prompting.?.key);

    garrett_model.testModels(io, uid, garrett_model.testList(&.{GENERAL})); // the economy model was switched off
    const without = trio(&ta.app, uid, a).?;
    try tt.expect(without.thinking == null and without.prompting == null);
    try tt.expect(chosen(&ta.app, uid).thinking.eql(ECONOMY)); // the choice is kept for when it is back
    garrett_model.testModels(io, uid, null); // the service could not be asked
    try tt.expect(inUse(&ta.app, uid).onlyGeneral());

    try ta.cfg.setPrivate(true);
    try tt.expect(trio(&ta.app, uid, a) == null);
}

test "routing saves catalog preferences, enforces access at inference and rejects unknown labels" {
    const gpa = tt.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const ta = try http.testApp(gpa, io, "zig-routing-route-tmp");
    defer ta.deinit();
    ta.app.membership_gate = true;
    ta.app.serve_port = 8788;
    const email = "routing@example.test";
    try ta.auth.register(email, "synthetic test password");
    const token = try ta.auth.login(email, "synthetic test password");
    defer gpa.free(token);
    const cookie = try std.fmt.allocPrint(gpa, http.COOKIE ++ "={s}", .{token});
    defer gpa.free(cookie);
    const uid = ta.auth.whoami(token).?.id;
    garrett_model.testModels(io, uid, garrett_model.testList(&.{ GENERAL, ECONOMY }));

    const Case = struct { style: []const u8 = "", prompting: []const u8 = "", status: u16, shown: []const u8 = "", prompt_on: []const u8 = "" };
    for ([_]Case{
        .{ .prompting = "cyber-advanced-2", .status = 200, .shown = "custom", .prompt_on = "cyber-advanced-2" },
        .{ .prompting = "cyber-unknown-9", .status = 400 },
        .{ .prompting = "bad label", .status = 400 },
        .{ .style = "turbo", .status = 400 },
        .{ .style = "economy", .status = 200, .shown = "economy", .prompt_on = ECONOMY },
        .{ .prompting = GENERAL, .status = 200, .shown = "custom", .prompt_on = GENERAL },
        .{ .style = "general", .status = 200, .shown = "general", .prompt_on = GENERAL },
    }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        web.header("cookie", cookie);
        web.json(.{ .style = c.style, .prompting = c.prompting });
        try routing(&ta.app, web.req, web.res);
        try web.expectStatus(c.status);
        if (c.status != 200) continue;
        const got = (try web.getJson()).object;
        try tt.expectEqualStrings(c.shown, got.get("style").?.string);
        try tt.expectEqualStrings(c.prompt_on, got.get("prompting").?.string);
        try tt.expectEqual(builtins.len, got.get("models").?.array.items.len);
        const actual = if (std.mem.eql(u8, c.prompt_on, "cyber-advanced-2")) GENERAL else c.prompt_on;
        try tt.expectEqualStrings(actual, got.get("in_use").?.object.get("prompting").?.string);
        try tt.expectEqualStrings(actual, inUse(&ta.app, uid).prompting.str());
        // what each style sets, so no client repeats the table
        const styles = got.get("styles").?.array.items;
        try tt.expectEqual(std.enums.values(Style).len, styles.len);
        try tt.expectEqualStrings(ECONOMY, styles[@intFromEnum(Style.economy)].object.get("coding").?.string);
    }
    const Ask = struct { stack: []const u8 = "", save: []const u8 = "", was: []const u8 = "", remove: []const u8 = "", style: []const u8 = "", coding: []const u8 = "", thinking: []const u8 = "", prompting: []const u8 = "" };
    const Stacks = struct { ask: Ask, status: u16 = 200, stack: []const u8 = "", style: []const u8 = "", n: usize = 0, thinks_on: []const u8 = "" };
    for ([_]Stacks{
        .{ .ask = .{ .save = "Night work", .coding = ECONOMY, .thinking = GENERAL, .prompting = ECONOMY }, .stack = "Night work", .style = "custom", .n = 1, .thinks_on = GENERAL },
        .{ .ask = .{ .style = "economy" }, .style = "economy", .n = 1, .thinks_on = ECONOMY },
        .{ .ask = .{ .stack = "night work" }, .stack = "Night work", .style = "custom", .n = 1, .thinks_on = GENERAL }, // a name is found however it is cased
        .{ .ask = .{ .thinking = ECONOMY }, .style = "economy", .n = 1, .thinks_on = ECONOMY }, // changed by hand: no longer that stack
        .{ .ask = .{ .save = "Cheap", .was = "Night work" }, .stack = "Cheap", .style = "economy", .n = 1, .thinks_on = ECONOMY }, // renamed, on the table in use
        .{ .ask = .{ .save = "Second", .coding = GENERAL }, .stack = "Second", .style = "custom", .n = 2, .thinks_on = ECONOMY },
        .{ .ask = .{ .save = "Second", .was = "Cheap" }, .status = 400 }, // would leave two with one name
        .{ .ask = .{ .save = "x", .was = "gone" }, .status = 400 },
        .{ .ask = .{ .save = "Economy" }, .status = 400 }, // a style's name
        .{ .ask = .{ .save = "--all" }, .status = 400 },
        .{ .ask = .{ .save = "a \"quoted\" name" }, .status = 400 },
        .{ .ask = .{ .save = "a name that is far too long to show" }, .status = 400 },
        .{ .ask = .{ .save = "Bad", .coding = "cyber-unknown-9" }, .status = 400 }, // unknown: nothing is saved
        .{ .ask = .{ .stack = "gone" }, .status = 400 },
        .{ .ask = .{ .remove = "gone" }, .status = 400 },
        .{ .ask = .{ .remove = "SECOND" }, .style = "custom", .n = 1, .thinks_on = ECONOMY }, // the table it set stays in use
        .{ .ask = .{ .remove = "Cheap" }, .style = "custom", .n = 0, .thinks_on = ECONOMY },
    }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        web.header("cookie", cookie);
        web.json(c.ask);
        try routing(&ta.app, web.req, web.res);
        try web.expectStatus(c.status);
        if (c.status != 200) continue;
        const got = (try web.getJson()).object;
        try tt.expectEqualStrings(c.stack, got.get("stack").?.string);
        try tt.expectEqualStrings(c.style, got.get("style").?.string);
        try tt.expectEqual(c.n, got.get("stacks").?.array.items.len);
        try tt.expectEqualStrings(c.thinks_on, got.get("thinking").?.string);
    }
    // A listed model with an explicit access restriction can be chosen now.
    // No rewrite of the stack is needed when access arrives.
    var catalog = garrett_model.testList(&.{ GENERAL, "cyber-new-3" });
    catalog.items[1].available = false;
    garrett_model.testModels(io, uid, catalog);
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        web.header("cookie", cookie);
        web.json(.{ .save = "Later", .coding = "cyber-new-3" });
        try routing(&ta.app, web.req, web.res);
        try web.expectStatus(200);
        try tt.expectEqualStrings("cyber-new-3", chosen(&ta.app, uid).coding.str());
        try tt.expectEqualStrings(GENERAL, inUse(&ta.app, uid).coding.str());
        catalog.items[1].available = true;
        garrett_model.testModels(io, uid, catalog);
        try tt.expectEqualStrings("cyber-new-3", inUse(&ta.app, uid).coding.str());
    }
    // a full set of the longest names and labels is written and read back whole; one more is refused
    var full: Kept = .{ .table = preset(.general) };
    const long = "m" ** garrett_model.LABEL_MAX;
    for (0..STACKS_MAX) |i| {
        var nb: [NAME_MAX]u8 = @splat('x');
        _ = try std.fmt.bufPrint(&nb, "{d:0>2}", .{i});
        try full.put(.{ .name = Name.of(&nb).?, .table = .from(long, long, long) }, "");
    }
    try tt.expectError(error.Full, full.put(.{ .name = Name.of("one more").?, .table = preset(.general) }, ""));
    try save(&ta.app, uid, &full);
    const back = kept(&ta.app, uid);
    try tt.expectEqual(@as(usize, STACKS_MAX), back.n);
    try tt.expectEqualStrings(full.stack.str(), back.current());
    try tt.expectEqualStrings(long, back.list[STACKS_MAX - 1].table.prompting.str());

    // offline: the table can still be read, and put back on the general model
    garrett_model.testModels(io, uid, null);
    for ([_]struct { style: []const u8, status: u16 }{ .{ .style = "economy", .status = 400 }, .{ .style = "general", .status = 200 } }) |c| {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.req.method = .POST;
        web.header("cookie", cookie);
        web.json(.{ .style = c.style });
        try routing(&ta.app, web.req, web.res);
        try web.expectStatus(c.status);
    }
}
