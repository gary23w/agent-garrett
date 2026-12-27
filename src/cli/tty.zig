//! cli/tty.zig — the keyboard and the terminal behind the command line's live screens (the home screen, the chat).
//!
//! `ui.zig` decides what every line looks like; this file reads keys and writes those lines. A live screen keeps a
//! few lines at the foot of the terminal that it draws again in place (what is being worked on, what is being
//! typed) and writes finished lines above them for good, so the terminal's own scrollback holds the whole session.
//! No alternate screen is used.
//!
//! `Tty.open` answers null unless stdin and stdout are both terminals that take escape codes. The caller then
//! prints plain lines, as every command did before: a pipe, a file, TERM=dumb and GARRETT_PLAIN=1 all get that.
//!
//! Keys are read on a thread of their own for the rest of the process once a live screen has opened. Nothing else
//! may read stdin after that: a question asked from a live screen is asked through `pick` or `line`.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("../cli.zig");
const ui = @import("ui.zig");
const splash = @import("splash.zig");
const vthread = @import("../threads.zig"); // every thread: small Windows stack commit + a name
const bu = @import("../worker/browser/util.zig"); // sleepMs: an OS sleep, never io.sleep

const ESC = ui.ESC;
const is_windows = builtin.os.tag == .windows;

const K = if (is_windows) struct {
    extern "kernel32" fn GetStdHandle(n: u32) callconv(.c) ?*anyopaque;
    extern "kernel32" fn GetConsoleMode(h: *anyopaque, mode: *u32) callconv(.c) i32;
    extern "kernel32" fn SetConsoleMode(h: *anyopaque, mode: u32) callconv(.c) i32;
    extern "kernel32" fn ReadConsoleW(h: *anyopaque, buf: [*]u16, want: u32, got: *u32, control: ?*anyopaque) callconv(.c) i32;
    const STDIN: u32 = 0xFFFFFFF6;
    const STDOUT: u32 = 0xFFFFFFF5;
    const ENABLE_PROCESSED_INPUT: u32 = 0x1;
    const ENABLE_LINE_INPUT: u32 = 0x2;
    const ENABLE_ECHO_INPUT: u32 = 0x4;
    const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x200;
    const ENABLE_PROCESSED_OUTPUT: u32 = 0x1;
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x4;
} else struct {};

/// Bytes typed, read on their own thread (a blocking one-byte read) into a ring the screen drains.
const Keys = struct {
    mu: std.Io.Mutex = .init,
    ring: [RING]u8 = undefined,
    head: usize = 0,
    tail: usize = 0,
    io: std.Io,
    eof: std.atomic.Value(bool) = .init(false), // stdin ended: nobody is typing

    const RING = 16 << 10; // a pasted page fits

    fn push(self: *Keys, bytes: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (bytes) |b| {
            const next = (self.head + 1) % self.ring.len;
            if (next == self.tail) return;
            self.ring[self.head] = b;
            self.head = next;
        }
    }

    /// Windows: the console's own characters. Read as bytes, some versions answer a letter outside ASCII with no
    /// bytes at all, which looks like the end of the input. False when stdin is no console (a terminal that gives a
    /// pipe): its bytes are read as they are.
    fn readerW(self: *Keys) bool {
        const h = K.GetStdHandle(K.STDIN) orelse return false;
        var mode: u32 = 0;
        if (K.GetConsoleMode(h, &mode) == 0) return false;
        var high: u16 = 0; // the first half of a character that takes two
        var empty: u32 = 0;
        while (true) {
            var unit: [1]u16 = undefined;
            var got: u32 = 0;
            if (K.ReadConsoleW(h, &unit, 1, &got, null) == 0) return true;
            if (got == 0) { // not the end by itself: only a console that keeps saying it is gone
                empty += 1;
                if (empty > 100) return true;
                bu.sleepMs(10);
                continue;
            }
            empty = 0;
            var point: u21 = unit[0];
            if (std.unicode.utf16IsHighSurrogate(unit[0])) {
                high = unit[0];
                continue;
            }
            if (std.unicode.utf16IsLowSurrogate(unit[0])) {
                if (high == 0) continue;
                point = std.unicode.utf16DecodeSurrogatePair(&.{ high, unit[0] }) catch continue;
            }
            high = 0;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(point, &buf) catch continue;
            self.push(buf[0..n]);
        }
    }

    fn reader(self: *Keys) void {
        defer self.eof.store(true, .release);
        if (is_windows) if (self.readerW()) return;
        const stdin = std.Io.File.stdin();
        while (true) {
            var one: [1]u8 = undefined;
            var bufs = [_][]u8{&one};
            const got = stdin.readStreaming(self.io, &bufs) catch return;
            if (got == 0) return;
            self.push(&one);
        }
    }

    fn pop(self: *Keys) ?u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.tail == self.head) return null;
        const b = self.ring[self.tail];
        self.tail = (self.tail + 1) % self.ring.len;
        return b;
    }
};

var keys: Keys = undefined;
var keys_started = false;

/// One choice of a list (`Tty.pick`).
pub const Item = struct {
    label: []const u8,
    /// A few words after the label, in the quiet colour.
    note: []const u8 = "",
    /// A letter that chooses it at once. 0 for none.
    hot: u8 = 0,
};

pub const Tty = struct {
    ctx: *cli.Ctx,
    look: ui.Look,
    region: ui.Region,
    /// Finished rows waiting for the next draw.
    above: std.ArrayListUnmanaged(u8) = .empty,
    dec: ui.Decoder = .{},
    win_in: u32 = 0,
    win_out: u32 = 0,
    saved: if (is_windows) void else ?std.posix.termios = if (is_windows) {} else null,
    raw: bool = false,

    /// Null unless this is a terminal a live screen can be drawn on.
    pub fn open(ctx: *cli.Ctx) ?Tty {
        const io = ctx.io;
        if (!(std.Io.File.stdout().isTty(io) catch false) or !(std.Io.File.stdin().isTty(io) catch false)) return null;
        if (ctx.environ.get("TERM")) |term| if (std.mem.eql(u8, term, "dumb")) return null;
        if (ctx.environ.get("GARRETT_PLAIN")) |v| if (v.len > 0 and !std.mem.eql(u8, v, "0")) return null;
        const seen = splash.lookOf(ctx.environ, true, builtin.os.tag);
        var t: Tty = .{
            .ctx = ctx,
            .look = .{
                .ink = switch (seen.ink) {
                    .none => .none,
                    .basic => .basic,
                    .cube => .cube,
                    .full => .full,
                },
                .glyphs = seen.dots,
            },
            .region = .{ .gpa = ctx.gpa },
        };
        if (!keys_started) {
            keys = .{ .io = io };
            const th = vthread.spawn("cli-keys", Keys.reader, .{&keys}) catch return null;
            th.detach();
            keys_started = true;
        }
        t.enter();
        return t;
    }

    fn enter(self: *Tty) void {
        if (is_windows) {
            if (K.GetStdHandle(K.STDIN)) |h| {
                var mode: u32 = 0;
                if (K.GetConsoleMode(h, &mode) != 0) {
                    self.win_in = mode;
                    _ = K.SetConsoleMode(h, (mode & ~(K.ENABLE_LINE_INPUT | K.ENABLE_ECHO_INPUT | K.ENABLE_PROCESSED_INPUT)) | K.ENABLE_VIRTUAL_TERMINAL_INPUT);
                }
            }
            if (K.GetStdHandle(K.STDOUT)) |h| {
                var mode: u32 = 0;
                if (K.GetConsoleMode(h, &mode) != 0) {
                    self.win_out = mode;
                    _ = K.SetConsoleMode(h, mode | K.ENABLE_PROCESSED_OUTPUT | K.ENABLE_VIRTUAL_TERMINAL_PROCESSING);
                }
            }
        } else {
            if (std.posix.tcgetattr(std.posix.STDIN_FILENO)) |t0| {
                self.saved = t0;
                var t = t0;
                t.lflag.ICANON = false;
                t.lflag.ECHO = false;
                t.lflag.ISIG = false; // Ctrl-C arrives as a key, so the terminal is always given back as it was
                t.lflag.IEXTEN = false;
                t.iflag.ICRNL = false;
                t.iflag.IXON = false;
                t.cc[@intFromEnum(std.posix.V.MIN)] = 1;
                t.cc[@intFromEnum(std.posix.V.TIME)] = 0;
                std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, t) catch {};
            } else |_| {}
        }
        cli.out(ESC ++ "[?2004h", .{}); // a paste arrives marked, so its line breaks do not send it
        self.raw = true;
    }

    /// Take the lines at the foot away and give the terminal back as it was found.
    pub fn close(self: *Tty) void {
        if (!self.raw) return;
        self.rest();
        cli.out(ESC ++ "[?2004l" ++ ESC ++ "[?25h" ++ ESC ++ "[0m", .{});
        if (is_windows) {
            if (self.win_in != 0) if (K.GetStdHandle(K.STDIN)) |h| {
                _ = K.SetConsoleMode(h, self.win_in);
            };
            if (self.win_out != 0) if (K.GetStdHandle(K.STDOUT)) |h| {
                _ = K.SetConsoleMode(h, self.win_out);
            };
        } else if (self.saved) |t| std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, t) catch {};
        self.raw = false;
        self.above.deinit(self.ctx.gpa);
        self.above = .empty;
        self.region.deinit();
        self.region = .{ .gpa = self.ctx.gpa };
    }

    /// The most columns a row may take: one less than the terminal is wide, so no row ever wraps by itself.
    pub fn width(self: *const Tty) usize {
        _ = self;
        return std.math.clamp(splash.terminalSize().cols, 40, 200) - 1;
    }

    /// The rows of the terminal's window. The lines kept at the foot must fit in it with room to spare: a foot taller
    /// than the window cannot be drawn again in place.
    pub fn height(self: *const Tty) usize {
        _ = self;
        return std.math.clamp(splash.terminalSize().rows, 8, 200);
    }

    pub fn now(self: *const Tty) i64 {
        return std.Io.Timestamp.now(self.ctx.io, .real).toMilliseconds();
    }

    /// The next key typed, if one is waiting.
    pub fn key(self: *Tty) ?ui.Key {
        const t = self.now();
        while (keys.pop()) |b| {
            if (self.dec.feed(b, t)) |k| return k;
        }
        return self.dec.idle(t);
    }

    /// The keyboard is gone (stdin closed): a live screen has nobody to wait for.
    pub fn gone(self: *const Tty) bool {
        _ = self;
        return keys.eof.load(.acquire);
    }

    pub fn nap(self: *const Tty) void {
        _ = self;
        bu.sleepMs(30);
    }

    /// A finished row (or several, a newline after each): written above the foot at the next draw.
    pub fn say(self: *Tty, text: []const u8) void {
        self.above.appendSlice(self.ctx.gpa, text) catch {};
        if (text.len == 0 or text[text.len - 1] != '\n') self.above.append(self.ctx.gpa, '\n') catch {};
    }

    pub fn sayf(self: *Tty, comptime fmt: []const u8, args: anytype) void {
        self.above.print(self.ctx.gpa, fmt, args) catch {};
        if (self.above.items.len == 0 or self.above.items[self.above.items.len - 1] != '\n') self.above.append(self.ctx.gpa, '\n') catch {};
    }

    /// Finished words in one tone, two columns in, wrapped to the window.
    pub fn note(self: *Tty, tone: ui.Tone, text: []const u8) void {
        var r = self.rows();
        defer r.deinit();
        self.para(&r, tone, text);
        for (r.slice()) |row| self.say(row);
    }

    /// Plain words in one tone, two columns in, wrapped to the window: one row of `into` for each line they take.
    /// A heading built this way reads whole on a narrow window, where a fixed row would be cut at the edge.
    pub fn para(self: *const Tty, into: *Rows, tone: ui.Tone, text: []const u8) void {
        var md = ui.Md.init(self.ctx.gpa, .{ .ink = .none, .glyphs = self.look.glyphs }, self.width() -| 2);
        defer md.deinit();
        md.owes_mark = false;
        md.margin = 0;
        md.feed(text);
        md.finish();
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, md.take(), "\n"), '\n');
        while (it.next()) |row| into.addf("  {s}{s}{s}", .{ ui.sgr(self.look, tone), row, ui.plain(self.look) });
    }

    /// Write what is waiting, then the lines at the foot, with the cursor at `at` among them.
    pub fn draw(self: *Tty, foot: []const []const u8, at: ui.Place) void {
        // A row at the foot is drawn again in place, which only works while it takes one line of the terminal:
        // one that is too wide is cut here, whatever built it.
        const gpa = self.ctx.gpa;
        const most = self.width();
        var cut: std.ArrayListUnmanaged([]const u8) = .empty;
        var owned: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (owned.items) |o| gpa.free(o);
            owned.deinit(gpa);
            cut.deinit(gpa);
        }
        var fits = true;
        for (foot) |r| {
            if (ui.cols(r) <= most) {
                cut.append(gpa, r) catch {
                    fits = false;
                };
                continue;
            }
            const short = std.fmt.allocPrint(gpa, "{s}{s}", .{ r[0..ui.fit(r, most)], ui.plain(self.look) }) catch {
                fits = false;
                continue;
            };
            owned.append(gpa, short) catch {
                gpa.free(short);
                fits = false;
                continue;
            };
            cut.append(gpa, short) catch {
                fits = false;
            };
        }
        cli.out("{s}", .{self.region.frame(self.above.items, if (fits) cut.items else foot, at)});
        self.above.clearRetainingCapacity();
    }

    /// Write what is waiting and leave no lines at the foot: what prints next starts on a clean line.
    pub fn rest(self: *Tty) void {
        self.draw(&.{}, .{});
    }

    /// The foot's rows, built for one draw and freed after it.
    pub const Rows = struct {
        gpa: std.mem.Allocator,
        list: std.ArrayListUnmanaged([]u8) = .empty,

        pub fn deinit(self: *Rows) void {
            for (self.list.items) |r| self.gpa.free(r);
            self.list.deinit(self.gpa);
        }
        pub fn add(self: *Rows, row: []const u8) void {
            const copy = self.gpa.dupe(u8, row) catch return;
            self.list.append(self.gpa, copy) catch self.gpa.free(copy);
        }
        pub fn addf(self: *Rows, comptime fmt: []const u8, args: anytype) void {
            const row = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
            self.list.append(self.gpa, row) catch self.gpa.free(row);
        }
        pub fn slice(self: *const Rows) []const []const u8 {
            return @ptrCast(self.list.items);
        }
    };

    pub fn rows(self: *const Tty) Rows {
        return .{ .gpa = self.ctx.gpa };
    }

    /// One line of moving work: the spinner, what is happening, and how long it has taken.
    pub fn working(self: *const Tty, into: *Rows, text: []const u8, since_ms: i64) void {
        const t = self.now();
        var tb: [24]u8 = undefined;
        const elapsed = ui.took(&tb, t - since_ms);
        const room = self.width() -| (6 + elapsed.len);
        const shown = ui.oneLine(self.ctx.gpa, text, room);
        defer self.ctx.gpa.free(shown);
        into.addf("  {s}{s}{s} {s}  {s}{s}{s}", .{
            ui.sgr(self.look, .accent), ui.spinner(self.look, t), ui.plain(self.look), shown,
            ui.sgr(self.look, .dim),    elapsed,                  ui.plain(self.look),
        });
    }

    /// A list to choose from with the arrow keys and Enter, a digit, or an item's own letter. `head` is drawn above
    /// it. Null when the user backs out (Escape, q, Ctrl-C) or the keyboard is gone.
    pub fn pick(self: *Tty, head_in: []const []const u8, items: []const Item, start: usize) ?usize {
        if (items.len == 0) return null;
        var at: usize = @min(start, items.len - 1);
        var dirty = true;
        // On a window too short to hold the heading and the list together, the heading is written once above the
        // list and only the list is drawn in place.
        var head = head_in;
        if (head.len + items.len + 3 > self.height()) {
            var last = head.len;
            while (last > 0 and head[last - 1].len == 0) last -= 1;
            for (head[0..last]) |h| self.say(h);
            head = &.{""}; // one empty row between what was written and the list
        }
        while (true) {
            if (self.gone()) return null;
            while (self.key()) |k| {
                dirty = true;
                switch (k) {
                    .up => at = if (at == 0) items.len - 1 else at - 1,
                    .down, .tab => at = (at + 1) % items.len,
                    .home => at = 0,
                    .end => at = items.len - 1,
                    .enter => {
                        self.rest();
                        return at;
                    },
                    .escape, .ctrl_c, .ctrl_d => {
                        self.rest();
                        return null;
                    },
                    .text => |t| if (t.len == 1) {
                        const c = std.ascii.toLower(t.bytes[0]);
                        var hit: ?usize = null;
                        for (items, 0..) |it, i| if (it.hot != 0 and std.ascii.toLower(it.hot) == c) {
                            hit = i;
                        };
                        if (hit == null and c >= '1' and c <= '9' and c - '1' < items.len) hit = c - '1';
                        if (hit) |i| {
                            self.rest();
                            return i;
                        }
                        if (c == 'q') {
                            self.rest();
                            return null;
                        }
                    },
                    else => {},
                }
            }
            if (dirty) {
                dirty = false;
                var r = self.rows();
                defer r.deinit();
                for (head) |h| r.add(h);
                // Three columns: the letter that chooses the row, its name, and a few quiet words. The names share
                // one width so the words after them start in one column.
                var name_cols: usize = 0;
                for (items) |it| name_cols = @max(name_cols, ui.cols(it.label));
                name_cols = @min(name_cols, 32);
                for (items, 0..) |it, i| {
                    const on = i == at;
                    var row: std.ArrayListUnmanaged(u8) = .empty;
                    defer row.deinit(self.ctx.gpa);
                    row.print(self.ctx.gpa, "  {s}{s}{s} ", .{ ui.sgr(self.look, .accent), if (on) ui.mark(self.look, .prompt) else " ", ui.plain(self.look) }) catch {};
                    // the key that chooses the row: its letter, or its number when it has none
                    const letter = [1]u8{if (it.hot != 0) std.ascii.toLower(it.hot) else if (i < 9) '1' + @as(u8, @intCast(i)) else ' '};
                    row.print(self.ctx.gpa, "{s}{s}{s}  ", .{ ui.sgr(self.look, .dim), letter[0..], ui.plain(self.look) }) catch {};
                    row.print(self.ctx.gpa, "{s}{s}{s}", .{ if (on) ui.sgr(self.look, .strong) else "", it.label, ui.plain(self.look) }) catch {};
                    if (it.note.len > 0) {
                        var gap = name_cols -| ui.cols(it.label);
                        while (gap > 0) : (gap -= 1) row.append(self.ctx.gpa, ' ') catch {};
                        // cut to what the terminal holds
                        const shown = ui.oneLine(self.ctx.gpa, it.note, self.width() -| (ui.cols(row.items) + 3));
                        defer self.ctx.gpa.free(shown);
                        row.print(self.ctx.gpa, "   {s}{s}{s}", .{ ui.sgr(self.look, .dim), shown, ui.plain(self.look) }) catch {};
                    }
                    r.add(row.items);
                }
                r.add("");
                const dot = ui.mark(self.look, .small_dot);
                r.addf("  {s}up and down move {s} enter or its key chooses {s} esc backs out{s}", .{ ui.sgr(self.look, .dim), dot, dot, ui.plain(self.look) });
                self.draw(r.slice(), .{ .row = head.len + at, .col = 2 });
            }
            self.nap();
        }
    }

    /// One typed line, under `head`. The caller owns the answer. Null when the user backs out.
    pub fn line(self: *Tty, head: []const []const u8, hint: []const u8) ?[]u8 {
        var ed = ui.Editor.init(self.ctx.gpa);
        defer ed.deinit();
        var dirty = true;
        const lead = std.fmt.allocPrint(self.ctx.gpa, "  {s}{s}{s} ", .{ ui.sgr(self.look, .accent), ui.mark(self.look, .prompt), ui.plain(self.look) }) catch return null;
        defer self.ctx.gpa.free(lead);
        while (true) {
            if (self.gone()) return null;
            while (self.key()) |k| {
                dirty = true;
                switch (ed.key(k)) {
                    .send => {
                        const answer = self.ctx.gpa.dupe(u8, std.mem.trim(u8, ed.str(), " \r\n\t")) catch return null;
                        self.rest();
                        return answer;
                    },
                    .escape, .interrupt, .leave => {
                        self.rest();
                        return null;
                    },
                    else => {},
                }
            }
            if (dirty) {
                dirty = false;
                var r = self.rows();
                defer r.deinit();
                for (head) |h| r.add(h);
                const place = ui.typedRows(self.ctx.gpa, &r.list, lead, ed.str(), ed.cur, self.width(), 6);
                const first = head.len;
                if (hint.len > 0) r.addf("  {s}{s}{s}", .{ ui.sgr(self.look, .dim), hint, ui.plain(self.look) });
                self.draw(r.slice(), .{ .row = first + place.row, .col = place.col });
            }
            self.nap();
        }
    }
};
