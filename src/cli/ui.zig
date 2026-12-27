//! cli/ui.zig — what the command line's lines look like: colour, a reply's text set into the terminal's width as
//! it streams, the line being typed, key bytes turned into keys, and the few lines at the foot of the terminal that
//! are drawn again in place (what is being worked on, what is being typed).
//!
//! Everything here is pure: text in, text out, no terminal touched. `tty.zig` is the thin shell that reads the
//! keyboard and writes these lines. On anything that is not a terminal at both ends neither file is used, and the
//! caller prints plain lines.

const std = @import("std");

pub const ESC = "\x1b";

// ------------------------------------------------------------------------------------------ colour

/// How much colour the terminal takes.
pub const Ink = enum { none, basic, cube, full };

/// What the terminal shows. `glyphs`: it draws the dots, rules and marks outside ASCII.
pub const Look = struct { ink: Ink = .none, glyphs: bool = true };

/// What a piece of text is, which decides its colour.
pub const Tone = enum { plain, dim, strong, accent, title, good, warn, bad, code };

/// The escape code that starts a tone, in the greens of the agent's picture. Nothing where colour is off.
pub fn sgr(look: Look, tone: Tone) []const u8 {
    return switch (look.ink) {
        .none => "",
        .basic => switch (tone) {
            .plain => "",
            .dim => ESC ++ "[2m",
            .strong => ESC ++ "[1m",
            .accent, .good => ESC ++ "[32m",
            .title => ESC ++ "[1;32m",
            .warn => ESC ++ "[33m",
            .bad => ESC ++ "[31m",
            .code => ESC ++ "[36m",
        },
        .cube => switch (tone) {
            .plain => "",
            .dim => ESC ++ "[38;5;245m",
            .strong => ESC ++ "[1m",
            .accent => ESC ++ "[38;5;108m",
            .title => ESC ++ "[1;38;5;108m",
            .good => ESC ++ "[38;5;114m",
            .warn => ESC ++ "[38;5;179m",
            .bad => ESC ++ "[38;5;174m",
            .code => ESC ++ "[38;5;151m",
        },
        .full => switch (tone) {
            .plain => "",
            .dim => ESC ++ "[38;2;128;136;128m",
            .strong => ESC ++ "[1m",
            .accent => ESC ++ "[38;2;123;169;108m",
            .title => ESC ++ "[1;38;2;123;169;108m",
            .good => ESC ++ "[38;2;146;187;126m",
            .warn => ESC ++ "[38;2;214;180;106m",
            .bad => ESC ++ "[38;2;224;108;98m",
            .code => ESC ++ "[38;2;146;187;126m",
        },
    };
}

/// The escape code that ends every tone.
pub fn plain(look: Look) []const u8 {
    return if (look.ink == .none) "" else ESC ++ "[0m";
}

/// The marks, with an ASCII stand-in for a terminal that draws nothing else.
pub const Mark = enum { prompt, dot, small_dot, done, failed, rule, bar, reply };

pub fn mark(look: Look, m: Mark) []const u8 {
    return if (look.glyphs) switch (m) {
        .prompt => ">",
        .dot => "\u{25cf}",
        .small_dot => "\u{b7}",
        .done => "\u{2713}",
        .failed => "\u{2717}",
        .rule => "\u{2500}",
        .bar => "\u{2502}",
        .reply => "\u{25cf}",
    } else switch (m) {
        .prompt => ">",
        .dot => "*",
        .small_dot => "-",
        .done => "ok",
        .failed => "x",
        .rule => "-",
        .bar => "|",
        .reply => "*",
    };
}

const SPIN = [_][]const u8{ "\u{280b}", "\u{2819}", "\u{2839}", "\u{2838}", "\u{283c}", "\u{2834}", "\u{2826}", "\u{2827}", "\u{2807}", "\u{280f}" };
const SPIN_PLAIN = [_][]const u8{ "|", "/", "-", "\\" };

/// The moving mark beside work in progress, for a time in milliseconds.
pub fn spinner(look: Look, ms: i64) []const u8 {
    const t: usize = @intCast(@max(ms, 0));
    return if (look.glyphs) SPIN[(t / 80) % SPIN.len] else SPIN_PLAIN[(t / 160) % SPIN_PLAIN.len];
}

// ------------------------------------------------------------------------------------------ width

/// Columns one character takes: none for a joining mark, two for a wide one.
pub fn charCols(cp: u21) usize {
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if ((cp >= 0x300 and cp <= 0x36f) or cp == 0x200b or cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115f) or (cp >= 0x2e80 and cp <= 0xa4cf) or (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or (cp >= 0xfe30 and cp <= 0xfe4f) or (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or (cp >= 0x1f300 and cp <= 0x1faff) or (cp >= 0x20000 and cp <= 0x3fffd)) return 2;
    return 1;
}

/// Bytes of the character that starts at `s[0]`. A byte that starts none counts as one.
pub fn charLen(s: []const u8) usize {
    if (s.len == 0) return 0;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return 1;
    return if (n > s.len) 1 else n;
}

fn charAt(s: []const u8) u21 {
    const n = charLen(s);
    if (n <= 1) return s[0];
    return std.unicode.utf8Decode(s[0..n]) catch 0xfffd;
}

/// Columns a piece of text takes on the terminal. Escape codes take none.
pub fn cols(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e)) : (i += 1) {}
            i += 1;
            continue;
        }
        n += charCols(charAt(s[i..]));
        i += charLen(s[i..]);
    }
    return n;
}

/// The longest start of `s` that takes at most `max` columns, in bytes. Whole characters and whole escape codes.
pub fn fit(s: []const u8, max: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            var j = i + 2;
            while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) : (j += 1) {}
            i = @min(j + 1, s.len);
            continue;
        }
        const w = charCols(charAt(s[i..]));
        if (n + w > max) break;
        n += w;
        i += charLen(s[i..]);
    }
    return i;
}

/// A number with a comma between its thousands, into `buf`.
pub fn thousands(buf: []u8, n: u64) []const u8 {
    var raw: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&raw, "{d}", .{n}) catch return "";
    var at: usize = 0;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            if (at >= buf.len) return buf[0..at];
            buf[at] = ',';
            at += 1;
        }
        if (at >= buf.len) return buf[0..at];
        buf[at] = d;
        at += 1;
    }
    return buf[0..at];
}

/// How long something took, the way a person says it: 0.4s, 12s, 3m 05s, 2h 10m.
pub fn took(buf: []u8, ms: i64) []const u8 {
    const t: u64 = @intCast(@max(ms, 0));
    if (t < 10_000) return std.fmt.bufPrint(buf, "{d}.{d}s", .{ t / 1000, (t % 1000) / 100 }) catch "";
    const s = t / 1000;
    if (s < 60) return std.fmt.bufPrint(buf, "{d}s", .{s}) catch "";
    if (s < 3600) return std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ s / 60, s % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{d}h {d:0>2}m", .{ s / 3600, (s % 3600) / 60 }) catch "";
}

// ------------------------------------------------------------------------------------------ a reply, as it streams

/// A reply's text, taken as it arrives and set into rows no wider than the terminal. Words wrap; headings, lists,
/// quotes, rules, code and the two inline marks (`**strong**`, `` `code` ``) are drawn instead of printed. A row is
/// finished the moment the next word does not fit it, so rows never change once written: only the last, unfinished
/// row is drawn again.
pub const Md = struct {
    gpa: std.mem.Allocator,
    look: Look,
    /// The most columns a row may take.
    width: usize,
    /// Columns left empty before every row.
    margin: usize = 2,
    /// Finished rows, each ended by a newline.
    done: std.ArrayListUnmanaged(u8) = .empty,
    row: std.ArrayListUnmanaged(u8) = .empty,
    row_cols: usize = 0,
    /// The word being received, or the whole line while it is code or a table.
    word: std.ArrayListUnmanaged(u8) = .empty,
    line_start: bool = true,
    gap: bool = false,
    lead: usize = 0,
    hang: usize = 0,
    kind: Kind = .text,
    fence: bool = false,
    strong: bool = false,
    tick: bool = false,
    held_rule: bool = false,
    /// Whether anything was written yet, and whether the last row written was empty.
    any: bool = false,
    last_blank: bool = false,
    /// The mark before the reply's first row is still owed.
    owes_mark: bool = true,
    /// The row was just opened and holds no word yet.
    fresh: bool = false,
    /// A first word of dashes, kept until the line shows whether it is a rule or text.
    held: [16]u8 = undefined,
    held_len: usize = 0,
    /// The first byte of a two-byte character that may be a control character is waiting for its second.
    c2: bool = false,

    const Kind = enum { text, heading, quote, raw, fence_open };

    pub fn init(gpa: std.mem.Allocator, look: Look, width: usize) Md {
        return .{ .gpa = gpa, .look = look, .width = @max(width, 24) };
    }

    pub fn deinit(self: *Md) void {
        self.done.deinit(self.gpa);
        self.row.deinit(self.gpa);
        self.word.deinit(self.gpa);
    }

    /// Start a new reply: the next row carries the mark again.
    pub fn begin(self: *Md) void {
        self.finish();
        self.owes_mark = true;
        self.any = false;
        self.last_blank = false;
        self.fence = false;
    }

    /// Whether this reply has put anything on the terminal yet.
    pub fn started(self: *const Md) bool {
        return self.any or self.row.items.len > 0 or self.word.items.len > 0;
    }

    pub fn feed(self: *Md, text: []const u8) void {
        for (text) |b| {
            // The text comes from a model or a page it read, and a terminal obeys control characters: they are left
            // out. The second kind (U+0080 to U+009F) takes two bytes, which may arrive in two pieces.
            if (self.c2) {
                self.c2 = false;
                if (b < 0xa0) continue;
                self.byte(0xc2);
            } else if (b == 0xc2) {
                self.c2 = true;
                continue;
            }
            if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) continue;
            self.byte(b);
        }
    }

    /// The reply ended: what is still being built becomes a finished row.
    pub fn finish(self: *Md) void {
        if (self.fence or self.kind == .raw or self.kind == .fence_open) {
            if (self.word.items.len > 0) self.endLine();
        } else if (self.word.items.len > 0 or self.row.items.len > 0 or self.held_rule) self.endLine();
        self.resetLine();
    }

    /// The unfinished row as it stands, for the lines drawn in place. Empty when there is none.
    pub fn partial(self: *Md, into: *std.ArrayListUnmanaged(u8)) void {
        into.clearRetainingCapacity();
        if (self.fence or self.kind == .raw) {
            if (self.word.items.len == 0) return;
            self.pad(into, self.margin + 2);
            into.appendSlice(self.gpa, sgr(self.look, .code)) catch {};
            const room = self.width -| (self.margin + 2);
            into.appendSlice(self.gpa, self.word.items[0..fit(self.word.items, room)]) catch {};
            into.appendSlice(self.gpa, plain(self.look)) catch {};
            return;
        }
        if (self.row.items.len == 0 and self.word.items.len == 0) return;
        if (self.row.items.len == 0) {
            if (self.owes_mark and self.margin >= 2) {
                into.appendSlice(self.gpa, sgr(self.look, .accent)) catch {};
                into.appendSlice(self.gpa, mark(self.look, .reply)) catch {};
                into.appendSlice(self.gpa, plain(self.look)) catch {};
                into.append(self.gpa, ' ') catch {};
                self.pad(into, self.margin - 2 + self.lead);
            } else self.pad(into, self.margin + self.lead);
        } else into.appendSlice(self.gpa, self.row.items) catch {};
        const used = cols(into.items);
        if (self.word.items.len > 0 and used < self.width) {
            if (self.gap and self.row.items.len > 0 and !self.fresh) into.append(self.gpa, ' ') catch {};
            const room = self.width -| (used + 1);
            into.appendSlice(self.gpa, self.word.items[0..fit(self.word.items, room)]) catch {};
        }
        into.appendSlice(self.gpa, plain(self.look)) catch {};
    }

    fn pad(self: *Md, into: *std.ArrayListUnmanaged(u8), n: usize) void {
        into.appendNTimes(self.gpa, ' ', n) catch {};
    }

    fn byte(self: *Md, b: u8) void {
        if (b == '\r') return;
        if (self.fence or self.kind == .raw or self.kind == .fence_open) {
            if (b == '\n') return self.endLine();
            if (b == '\t') {
                self.word.appendSlice(self.gpa, "    ") catch {};
            } else self.word.append(self.gpa, b) catch {};
            return;
        }
        switch (b) {
            '\n' => self.endLine(),
            ' ', '\t' => {
                if (self.line_start and self.word.items.len == 0) {
                    self.lead += if (b == '\t') 4 else 1;
                } else {
                    self.placeWord();
                    self.gap = true;
                }
            },
            else => self.word.append(self.gpa, b) catch {},
        }
    }

    fn resetLine(self: *Md) void {
        self.word.clearRetainingCapacity();
        self.row.clearRetainingCapacity();
        self.row_cols = 0;
        self.line_start = true;
        self.gap = false;
        self.lead = 0;
        self.hang = 0;
        self.kind = .text;
        self.strong = false;
        self.tick = false;
        self.held_rule = false;
        self.fresh = false;
    }

    fn endLine(self: *Md) void {
        defer self.resetLine();
        if (self.kind == .fence_open) return; // the line that opened a code block names its language: not shown
        if (self.fence) {
            const line = std.mem.trimEnd(u8, self.word.items, " ");
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
                self.fence = false;
                return;
            }
            return self.rawRows(line);
        }
        if (self.kind == .raw) return self.rawRows(std.mem.trimEnd(u8, self.word.items, " "));
        self.placeWord();
        if (self.kind == .fence_open) return; // the line was the opening of a code block and nothing else
        if (self.kind == .raw) return self.rawRows(std.mem.trimEnd(u8, self.word.items, " "));
        if (self.held_rule) {
            self.openRow(0);
            self.row.appendSlice(self.gpa, sgr(self.look, .dim)) catch {};
            const n = @min(self.width -| self.margin, 48);
            for (0..n) |_| self.row.appendSlice(self.gpa, mark(self.look, .rule)) catch {};
            self.row_cols += n;
            return self.closeRow();
        }
        if (self.row.items.len == 0) {
            // an empty line: one is kept between two blocks, none before the first
            if (self.any and !self.last_blank) {
                self.done.append(self.gpa, '\n') catch {};
                self.last_blank = true;
            }
            return;
        }
        self.closeRow();
    }

    /// A line shown as it was written: code, or a row of a table. Cut into rows, never re-flowed.
    fn rawRows(self: *Md, line: []const u8) void {
        const room = @max(self.width -| (self.margin + 2), 8);
        var rest = line;
        while (true) {
            const n = if (cols(rest) <= room) rest.len else @max(fit(rest, room), 1);
            self.lead_in(&self.done);
            self.pad(&self.done, 2);
            self.done.appendSlice(self.gpa, sgr(self.look, .code)) catch {};
            self.done.appendSlice(self.gpa, rest[0..n]) catch {};
            self.done.appendSlice(self.gpa, plain(self.look)) catch {};
            self.done.append(self.gpa, '\n') catch {};
            self.any = true;
            self.last_blank = false;
            rest = rest[n..];
            if (rest.len == 0) break;
        }
    }

    /// The margin before a row, into `into`: the reply's own mark in it once, spaces after that.
    fn lead_in(self: *Md, into: *std.ArrayListUnmanaged(u8)) void {
        if (self.owes_mark and self.margin >= 2) {
            self.owes_mark = false;
            into.appendSlice(self.gpa, sgr(self.look, .accent)) catch {};
            into.appendSlice(self.gpa, mark(self.look, .reply)) catch {};
            into.appendSlice(self.gpa, plain(self.look)) catch {};
            into.append(self.gpa, ' ') catch {};
            self.pad(into, self.margin - 2);
        } else self.pad(into, self.margin);
    }

    /// Begin a row: the margin (or the reply's mark in it), then `indent` more columns, then the line's own style.
    fn openRow(self: *Md, indent: usize) void {
        self.row.clearRetainingCapacity();
        self.lead_in(&self.row);
        self.pad(&self.row, indent);
        self.row_cols = self.margin + indent;
        self.restyle();
    }

    fn closeRow(self: *Md) void {
        self.done.appendSlice(self.gpa, self.row.items) catch {};
        self.done.appendSlice(self.gpa, plain(self.look)) catch {};
        self.done.append(self.gpa, '\n') catch {};
        self.row.clearRetainingCapacity();
        self.row_cols = 0;
        self.any = true;
        self.last_blank = false;
    }

    /// The style in force, written out again: after a row begins, and after a mark turned one on or off.
    fn restyle(self: *Md) void {
        if (self.look.ink == .none) return;
        self.row.appendSlice(self.gpa, plain(self.look)) catch {};
        switch (self.kind) {
            .heading => self.row.appendSlice(self.gpa, sgr(self.look, .title)) catch {},
            .quote => self.row.appendSlice(self.gpa, sgr(self.look, .dim)) catch {},
            else => {},
        }
        if (self.strong) self.row.appendSlice(self.gpa, sgr(self.look, .strong)) catch {};
        if (self.tick) self.row.appendSlice(self.gpa, sgr(self.look, .code)) catch {};
    }

    fn isRule(w: []const u8) bool {
        if (w.len < 3) return false;
        if (w[0] != '-' and w[0] != '*' and w[0] != '_') return false;
        for (w) |c| if (c != w[0]) return false;
        return true;
    }

    fn isNumber(w: []const u8) bool {
        if (w.len < 2 or w.len > 4) return false;
        if (w[w.len - 1] != '.' and w[w.len - 1] != ')') return false;
        for (w[0 .. w.len - 1]) |c| if (c < '0' or c > '9') return false;
        return true;
    }

    /// The word just completed goes onto the row. The first word of a line decides what the line is.
    fn placeWord(self: *Md) void {
        if (self.word.items.len == 0) return;
        var keep = false;
        defer if (!keep) self.word.clearRetainingCapacity();
        const w = self.word.items;
        if (self.held_rule) {
            // dashes followed by more words were text after all
            self.held_rule = false;
            self.openRow(self.lead);
            self.hang = self.lead;
            self.fresh = true;
            self.put(self.held[0..self.held_len]);
            self.gap = true;
        }
        if (self.line_start) {
            self.line_start = false;
            if (std.mem.startsWith(u8, w, "```")) {
                self.fence = true;
                self.kind = .fence_open;
                return;
            }
            if (w[0] == '|') {
                // a table row: kept as written. The word list holds the whole line from here on.
                self.kind = .raw;
                keep = true;
                self.word.append(self.gpa, ' ') catch {};
                return;
            }
            var hashes: usize = 0;
            while (hashes < w.len and w[hashes] == '#') hashes += 1;
            if (hashes == w.len and hashes <= 6) {
                self.kind = .heading;
                self.openRow(0);
                self.gap = false;
                self.fresh = true;
                return;
            }
            if (isRule(w)) {
                self.held_rule = true;
                self.held_len = @min(w.len, self.held.len);
                @memcpy(self.held[0..self.held_len], w[0..self.held_len]);
                return;
            }
            if (w.len == 1 and (w[0] == '-' or w[0] == '*' or w[0] == '+')) {
                self.openRow(self.lead);
                self.row.appendSlice(self.gpa, sgr(self.look, .accent)) catch {};
                self.row.appendSlice(self.gpa, mark(self.look, .small_dot)) catch {};
                self.row.appendSlice(self.gpa, plain(self.look)) catch {};
                self.row_cols += 1;
                self.hang = self.lead + 2;
                self.gap = true;
                self.fresh = false;
                return;
            }
            if (isNumber(w)) {
                self.openRow(self.lead);
                self.row.appendSlice(self.gpa, sgr(self.look, .dim)) catch {};
                self.row.appendSlice(self.gpa, w) catch {};
                self.row.appendSlice(self.gpa, plain(self.look)) catch {};
                self.row_cols += w.len;
                self.hang = self.lead + w.len + 1;
                self.gap = true;
                self.fresh = false;
                return;
            }
            if (w.len == 1 and w[0] == '>') {
                self.kind = .quote;
                self.openRow(self.lead);
                self.row.appendSlice(self.gpa, mark(self.look, .bar)) catch {};
                self.row_cols += 1;
                self.hang = self.lead + 2;
                self.gap = true;
                self.fresh = false;
                return;
            }
            self.openRow(self.lead);
            self.hang = self.lead;
            self.gap = false;
            self.fresh = true;
        }
        self.put(w);
    }

    /// Columns of a word once its marks are taken out.
    fn shown(self: *const Md, w: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        var tick = self.tick;
        while (i < w.len) {
            if (w[i] == '`') {
                tick = !tick;
                i += 1;
                continue;
            }
            if (!tick and w[i] == '*' and i + 1 < w.len and w[i + 1] == '*') {
                i += 2;
                continue;
            }
            n += charCols(charAt(w[i..]));
            i += charLen(w[i..]);
        }
        return n;
    }

    fn put(self: *Md, w: []const u8) void {
        const need = self.shown(w);
        const lead_gap: usize = if (self.gap and !self.fresh) 1 else 0;
        if (!self.fresh and self.row_cols + lead_gap + need > self.width) {
            self.closeRow();
            self.openRow(self.hang);
            self.fresh = true;
        } else if (lead_gap == 1) {
            self.row.append(self.gpa, ' ') catch {};
            self.row_cols += 1;
        }
        self.gap = false;
        var i: usize = 0;
        while (i < w.len) {
            if (w[i] == '`') {
                self.tick = !self.tick;
                self.restyle();
                i += 1;
                continue;
            }
            if (!self.tick and w[i] == '*' and i + 1 < w.len and w[i + 1] == '*') {
                self.strong = !self.strong;
                self.restyle();
                i += 2;
                continue;
            }
            const n = charLen(w[i..]);
            const c = charCols(charAt(w[i..]));
            if (self.row_cols + c > self.width and !self.fresh) {
                // a word longer than a row (an address) is cut where the row ends
                self.closeRow();
                self.openRow(self.hang);
            }
            self.row.appendSlice(self.gpa, w[i .. i + n]) catch {};
            self.row_cols += c;
            self.fresh = false;
            i += n;
        }
        self.fresh = false;
    }

    /// Take the finished rows: the caller writes them and they are forgotten here.
    pub fn take(self: *Md) []const u8 {
        return self.done.items;
    }
    pub fn taken(self: *Md) void {
        self.done.clearRetainingCapacity();
    }
};

// ------------------------------------------------------------------------------------------ keys

pub const Key = union(enum) {
    /// One typed character, as its UTF-8 bytes.
    text: struct { bytes: [4]u8, len: u3 },
    /// A line break inside pasted text: it belongs to the text, it does not send it.
    newline,
    enter,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    tab,
    escape,
    ctrl_c,
    ctrl_d,
    ctrl_u,
    ctrl_k,
    ctrl_w,
    ctrl_l,

    pub fn char(c: u8) Key {
        return .{ .text = .{ .bytes = .{ c, 0, 0, 0 }, .len = 1 } };
    }
};

/// Bytes from the keyboard into keys. A terminal sends an arrow as Escape followed by more bytes, so an Escape
/// byte alone is the Escape key only once nothing has followed it for a moment (`idle`).
pub const Decoder = struct {
    state: enum { ground, esc, csi, ss3 } = .ground,
    params: [12]u8 = undefined,
    plen: usize = 0,
    utf: [4]u8 = undefined,
    ulen: usize = 0,
    uneed: usize = 0,
    esc_ms: i64 = 0,
    pasting: bool = false,

    const ESC_WAIT_MS = 60;

    pub fn feed(self: *Decoder, b: u8, now_ms: i64) ?Key {
        switch (self.state) {
            .esc => {
                if (b == '[') {
                    self.state = .csi;
                    self.plen = 0;
                    return null;
                }
                if (b == 'O') {
                    self.state = .ss3;
                    return null;
                }
                if (b == 0x1b) {
                    self.esc_ms = now_ms;
                    return .escape;
                }
                self.state = .ground; // Alt and a key: nothing here uses it
                return null;
            },
            .csi => {
                if (b >= 0x30 and b <= 0x3f) {
                    if (self.plen < self.params.len) {
                        self.params[self.plen] = b;
                        self.plen += 1;
                    }
                    return null;
                }
                if (b >= 0x20 and b <= 0x2f) return null;
                self.state = .ground;
                const p = self.params[0..self.plen];
                const held = std.mem.endsWith(u8, p, ";5") or std.mem.endsWith(u8, p, ";3");
                return switch (b) {
                    'A' => .up,
                    'B' => .down,
                    'C' => if (held) .word_right else .right,
                    'D' => if (held) .word_left else .left,
                    'H' => .home,
                    'F' => .end,
                    '~' => if (std.mem.eql(u8, p, "1") or std.mem.eql(u8, p, "7"))
                        .home
                    else if (std.mem.eql(u8, p, "4") or std.mem.eql(u8, p, "8"))
                        .end
                    else if (std.mem.eql(u8, p, "3"))
                        .delete
                    else if (std.mem.eql(u8, p, "200")) blk: {
                        self.pasting = true;
                        break :blk null;
                    } else if (std.mem.eql(u8, p, "201")) blk: {
                        self.pasting = false;
                        break :blk null;
                    } else null,
                    else => null,
                };
            },
            .ss3 => {
                self.state = .ground;
                return switch (b) {
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    'H' => .home,
                    'F' => .end,
                    else => null,
                };
            },
            .ground => {},
        }
        if (self.uneed > 0) {
            if ((b & 0xC0) == 0x80) {
                self.utf[self.ulen] = b;
                self.ulen += 1;
                if (self.ulen < self.uneed) return null;
                const k: Key = .{ .text = .{ .bytes = self.utf, .len = @intCast(self.uneed) } };
                self.uneed = 0;
                return k;
            }
            self.uneed = 0; // a character that was cut short is dropped, and this byte is read afresh
        }
        switch (b) {
            0x1b => {
                self.state = .esc;
                self.esc_ms = now_ms;
                return null;
            },
            '\r', '\n' => return if (self.pasting) .newline else .enter,
            0x7f, 0x08 => return .backspace,
            0x03 => return .ctrl_c,
            0x04 => return .ctrl_d,
            0x15 => return .ctrl_u,
            0x0b => return .ctrl_k,
            0x17 => return .ctrl_w,
            0x0c => return .ctrl_l,
            0x01 => return .home,
            0x05 => return .end,
            0x09 => return if (self.pasting) Key.char(' ') else .tab,
            else => {},
        }
        if (b < 0x20) return null;
        if (b < 0x80) return Key.char(b);
        const need = std.unicode.utf8ByteSequenceLength(b) catch return null;
        if (need < 2) return null;
        self.utf = .{ b, 0, 0, 0 };
        self.ulen = 1;
        self.uneed = need;
        return null;
    }

    /// Called when no byte is waiting: an Escape that nothing followed is the key.
    pub fn idle(self: *Decoder, now_ms: i64) ?Key {
        if (self.state == .esc and now_ms - self.esc_ms >= ESC_WAIT_MS) {
            self.state = .ground;
            return .escape;
        }
        return null;
    }
};

// ------------------------------------------------------------------------------------------ the line being typed

/// The line being typed: its text, where the cursor is in it, and the lines sent before it.
pub const Editor = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayListUnmanaged(u8) = .empty,
    /// The cursor, as a count of bytes from the start. Always between two characters.
    cur: usize = 0,
    past: std.ArrayListUnmanaged([]u8) = .empty,
    /// Which earlier line is shown, counted back from the newest. Null while the line is the user's own.
    back: ?usize = null,
    draft: std.ArrayListUnmanaged(u8) = .empty,

    pub const Did = enum { nothing, changed, send, interrupt, leave, escape, clear };

    const MOST = 64 << 10;
    const KEPT = 100;

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Editor) void {
        self.text.deinit(self.gpa);
        self.draft.deinit(self.gpa);
        for (self.past.items) |p| self.gpa.free(p);
        self.past.deinit(self.gpa);
    }

    pub fn str(self: *const Editor) []const u8 {
        return self.text.items;
    }

    pub fn set(self: *Editor, s: []const u8) void {
        self.text.clearRetainingCapacity();
        self.text.appendSlice(self.gpa, s) catch {};
        self.cur = self.text.items.len;
    }

    pub fn clear(self: *Editor) void {
        self.text.clearRetainingCapacity();
        self.cur = 0;
        self.back = null;
    }

    /// The line was sent: remember it, and start an empty one.
    pub fn sent(self: *Editor) void {
        const t = std.mem.trim(u8, self.text.items, " \r\n\t");
        const same = self.past.items.len > 0 and std.mem.eql(u8, self.past.items[self.past.items.len - 1], t);
        if (t.len > 0 and !same) {
            if (self.gpa.dupe(u8, t)) |copy| {
                self.past.append(self.gpa, copy) catch self.gpa.free(copy);
                if (self.past.items.len > KEPT) self.gpa.free(self.past.orderedRemove(0));
            } else |_| {}
        }
        self.clear();
    }

    fn before(self: *const Editor) usize {
        var i = self.cur;
        if (i == 0) return 0;
        i -= 1;
        while (i > 0 and (self.text.items[i] & 0xC0) == 0x80) i -= 1;
        return i;
    }

    fn after(self: *const Editor) usize {
        if (self.cur >= self.text.items.len) return self.text.items.len;
        return @min(self.cur + charLen(self.text.items[self.cur..]), self.text.items.len);
    }

    fn wordBefore(self: *const Editor) usize {
        var i = self.cur;
        const t = self.text.items;
        while (i > 0 and t[i - 1] == ' ') i -= 1;
        while (i > 0 and t[i - 1] != ' ') i -= 1;
        return i;
    }

    fn wordAfter(self: *const Editor) usize {
        var i = self.cur;
        const t = self.text.items;
        while (i < t.len and t[i] == ' ') i += 1;
        while (i < t.len and t[i] != ' ') i += 1;
        return i;
    }

    fn cut(self: *Editor, from: usize, to: usize) void {
        if (to <= from) return;
        self.text.replaceRange(self.gpa, from, to - from, "") catch return;
        self.cur = from;
    }

    fn insert(self: *Editor, s: []const u8) void {
        if (self.text.items.len + s.len > MOST) return;
        self.text.insertSlice(self.gpa, self.cur, s) catch return;
        self.cur += s.len;
    }

    fn recall(self: *Editor, n: ?usize) void {
        if (self.back == null) {
            self.draft.clearRetainingCapacity();
            self.draft.appendSlice(self.gpa, self.text.items) catch {};
        }
        self.back = n;
        if (n) |k| self.set(self.past.items[self.past.items.len - 1 - k]) else self.set(self.draft.items);
    }

    pub fn key(self: *Editor, k: Key) Did {
        switch (k) {
            .text => |t| self.insert(t.bytes[0..t.len]),
            .newline => self.insert("\n"),
            .tab => self.insert(" "),
            .enter => return .send,
            .backspace => self.cut(self.before(), self.cur),
            .delete => {
                const to = self.after();
                const at = self.cur;
                self.cut(at, to);
            },
            .left => self.cur = self.before(),
            .right => self.cur = self.after(),
            .word_left => self.cur = self.wordBefore(),
            .word_right => self.cur = self.wordAfter(),
            .home => self.cur = 0,
            .end => self.cur = self.text.items.len,
            .ctrl_u => self.cut(0, self.cur),
            .ctrl_k => {
                const at = self.cur;
                self.cut(at, self.text.items.len);
            },
            .ctrl_w => self.cut(self.wordBefore(), self.cur),
            .up => {
                const next = if (self.back) |b| b + 1 else 0;
                if (next < self.past.items.len) self.recall(next) else return .nothing;
            },
            .down => {
                const b = self.back orelse return .nothing;
                self.recall(if (b == 0) null else b - 1);
            },
            .escape => return .escape,
            .ctrl_c => {
                if (self.text.items.len == 0) return .interrupt;
                self.clear();
            },
            .ctrl_d => {
                if (self.text.items.len == 0) return .leave;
                const to = self.after();
                const at = self.cur;
                self.cut(at, to);
            },
            .ctrl_l => return .clear,
        }
        return .changed;
    }
};

/// Where the cursor belongs among the rows of the lines drawn in place.
pub const Place = struct { row: usize = 0, col: usize = 0 };

/// The line being typed as rows: `lead` (a mark and a space) before the first, the same width of spaces before the
/// rest. A line break in the text starts a new row. Rows are appended to `rows`; the returned place is the cursor's,
/// counted from the first row appended. At most `most` rows are shown, the ones around the cursor.
pub fn typedRows(gpa: std.mem.Allocator, rows: *std.ArrayListUnmanaged([]u8), lead: []const u8, text: []const u8, cur: usize, width: usize, most: usize) Place {
    const lead_cols = cols(lead);
    const room = @max(width -| lead_cols, 8);
    var all: std.ArrayListUnmanaged([]u8) = .empty;
    defer all.deinit(gpa);
    var place: Place = .{};
    var row: std.ArrayListUnmanaged(u8) = .empty;
    defer row.deinit(gpa);
    var used: usize = 0;
    var i: usize = 0;
    const open = struct {
        fn f(g: std.mem.Allocator, r: *std.ArrayListUnmanaged(u8), first: bool, l: []const u8, lc: usize) void {
            r.clearRetainingCapacity();
            if (first) r.appendSlice(g, l) catch {} else r.appendNTimes(g, ' ', lc) catch {};
        }
    }.f;
    open(gpa, &row, true, lead, lead_cols);
    while (true) {
        if (i == cur) place = .{ .row = all.items.len, .col = lead_cols + used };
        if (i >= text.len) break;
        const n = charLen(text[i..]);
        const brk = text[i] == '\n';
        const c = if (brk) 0 else charCols(charAt(text[i..]));
        if (brk or used + c > room) {
            const full = gpa.dupe(u8, row.items) catch break;
            all.append(gpa, full) catch {
                gpa.free(full);
                break;
            };
            open(gpa, &row, false, lead, lead_cols);
            used = 0;
            if (brk) {
                i += n;
                continue;
            }
            if (i == cur) place = .{ .row = all.items.len, .col = lead_cols };
        }
        row.appendSlice(gpa, text[i .. i + n]) catch {};
        used += c;
        i += n;
    }
    if (gpa.dupe(u8, row.items)) |last| {
        all.append(gpa, last) catch gpa.free(last);
    } else |_| {}
    if (all.items.len == 0) return .{};
    // the rows around the cursor
    const show = @max(most, 1);
    var first: usize = 0;
    if (all.items.len > show) first = @min(place.row -| (show - 1), all.items.len - show);
    for (all.items, 0..) |r, n| {
        if (n >= first and n < first + show) {
            rows.append(gpa, r) catch gpa.free(r);
        } else gpa.free(r);
    }
    return .{ .row = @min(place.row -| first, show - 1), .col = place.col };
}

// ------------------------------------------------------------------------------------------ the lines drawn in place

/// The few lines at the foot of the terminal that are drawn again in place, and the rows written above them for
/// good. It only builds the bytes: `frame` returns what to write so that the terminal shows `above` (finished rows)
/// followed by `rows`, with the cursor at `at`, wherever the last frame left things.
pub const Region = struct {
    gpa: std.mem.Allocator,
    /// Rows of the last frame still on the terminal, and which of them the cursor was left on.
    drawn: usize = 0,
    cursor: usize = 0,
    out: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *Region) void {
        self.out.deinit(self.gpa);
    }

    fn rewind(self: *Region) void {
        if (self.drawn == 0) return;
        if (self.cursor > 0) self.out.print(self.gpa, ESC ++ "[{d}A", .{self.cursor}) catch {};
        self.out.appendSlice(self.gpa, "\r" ++ ESC ++ "[J") catch {};
        self.drawn = 0;
        self.cursor = 0;
    }

    /// `above`: finished rows, each ended by a newline (may be empty). `rows`: the lines to keep at the foot.
    pub fn frame(self: *Region, above: []const u8, rows: []const []const u8, at: Place) []const u8 {
        self.out.clearRetainingCapacity();
        self.out.appendSlice(self.gpa, ESC ++ "[?25l") catch {};
        self.rewind();
        for (above) |b| {
            if (b == '\n') self.out.appendSlice(self.gpa, "\r\n") catch {} else self.out.append(self.gpa, b) catch {};
        }
        for (rows, 0..) |r, i| {
            if (i > 0) self.out.appendSlice(self.gpa, "\r\n") catch {};
            self.out.appendSlice(self.gpa, r) catch {};
        }
        if (rows.len > 0) {
            const row = @min(at.row, rows.len - 1);
            const up = rows.len - 1 - row;
            if (up > 0) self.out.print(self.gpa, ESC ++ "[{d}A", .{up}) catch {};
            self.out.append(self.gpa, '\r') catch {};
            if (at.col > 0) self.out.print(self.gpa, ESC ++ "[{d}C", .{at.col}) catch {};
            self.drawn = rows.len;
            self.cursor = row;
        }
        self.out.appendSlice(self.gpa, ESC ++ "[?25h") catch {};
        return self.out.items;
    }
};

// ------------------------------------------------------------------------------------------ small pieces of a screen

/// `label` padded to `width` columns, then `value`: one row of a list of facts.
pub fn fact(gpa: std.mem.Allocator, into: *std.ArrayListUnmanaged(u8), look: Look, label: []const u8, width: usize, value: []const u8, tone: Tone) void {
    into.appendSlice(gpa, "  ") catch {};
    into.appendSlice(gpa, sgr(look, .dim)) catch {};
    into.appendSlice(gpa, label) catch {};
    into.appendSlice(gpa, plain(look)) catch {};
    into.appendNTimes(gpa, ' ', (width -| cols(label)) + 2) catch {};
    into.appendSlice(gpa, sgr(look, tone)) catch {};
    into.appendSlice(gpa, value) catch {};
    into.appendSlice(gpa, plain(look)) catch {};
    into.append(gpa, '\n') catch {};
}

/// A meter `cells` wide for `used` of `limit`, into `buf`: filled for what is used.
pub fn meter(buf: []u8, look: Look, used: u64, limit: u64, cells: usize) []const u8 {
    const full: []const u8 = if (look.glyphs) "\u{2588}" else "#";
    const empty: []const u8 = if (look.glyphs) "\u{2591}" else ".";
    const n: usize = if (limit == 0) 0 else @intCast(@min(@as(u64, cells), (used * cells + limit - 1) / limit));
    var at: usize = 0;
    for (0..cells) |i| {
        const piece = if (i < n) full else empty;
        if (at + piece.len > buf.len) break;
        @memcpy(buf[at .. at + piece.len], piece);
        at += piece.len;
    }
    return buf[0..at];
}

/// What a tool was asked, in a few words: the one value of its arguments a person would name it by.
pub fn toolSubject(gpa: std.mem.Allocator, args_json: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, args_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const names = [_][]const u8{ "query", "url", "path", "file", "file_path", "command", "cmd", "pattern", "goal", "prompt", "task", "name", "text", "q" };
    for (names) |name| {
        const v = parsed.value.object.get(name) orelse continue;
        if (v != .string or v.string.len == 0) continue;
        const copy = gpa.dupe(u8, v.string) catch return null;
        for (copy) |*c| if (c.* == '\n' or c.* == '\r' or c.* == '\t' or c.* == 0x1b) {
            c.* = ' ';
        };
        return copy;
    }
    return null;
}

/// One line of `s` no wider than `max` columns, with three dots where it was cut. Control bytes become spaces.
pub fn oneLine(gpa: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const trimmed = std.mem.trim(u8, s, " \r\n\t");
    const whole = cols(trimmed) <= max;
    const n = if (whole) trimmed.len else fit(trimmed, max -| 3);
    out.appendSlice(gpa, trimmed[0..n]) catch {};
    clean(out.items, ' ');
    if (!whole) out.appendSlice(gpa, "...") catch {};
    return out.toOwnedSlice(gpa) catch "";
}

/// Blank the control characters in words that go to the terminal, in place and without changing their length. A line
/// break and a tab become `gap`; with 0 they stay.
pub fn clean(text: []u8, gap: u8) void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n' or c == '\t') {
            if (gap != 0) text[i] = gap;
        } else if (c < 0x20 or c == 0x7f) {
            text[i] = ' ';
        } else if (c == 0xc2 and i + 1 < text.len and text[i + 1] < 0xa0) {
            text[i] = ' ';
            text[i + 1] = ' ';
            i += 1;
        }
    }
}

test "words from a model or a page cannot drive the terminal" {
    const one = oneLine(tt.allocator, "a\x1b[2Jb\xc2\x9b2Jc\x7f\xc3\xa9", 40);
    defer tt.allocator.free(one);
    try tt.expectEqualStrings("a [2Jb  2Jc \xc3\xa9", one);
    var md = Md.init(tt.allocator, NO, 60);
    defer md.deinit();
    md.feed("x\x1b[2Jy\xc2");
    md.feed("\x9dz \xc2\xa9 \xc3\xa9");
    md.finish();
    try tt.expect(std.mem.indexOfScalar(u8, md.take(), 0x1b) == null);
    try tt.expect(std.mem.indexOf(u8, md.take(), "x[2Jyz \xc2\xa9 \xc3\xa9") != null);
}

// ------------------------------------------------------------------------------------------ tests

const tt = std.testing;
const NO: Look = .{ .ink = .none, .glyphs = false };

fn keyOf(key: Key) Key {
    return key;
}

fn rendered(text: []const u8, width: usize) ![]u8 {
    var md = Md.init(tt.allocator, NO, width);
    defer md.deinit();
    md.feed(text);
    md.finish();
    return tt.allocator.dupe(u8, md.take());
}

test "colour is nothing where the terminal takes none, and every tone ends with one code" {
    try tt.expectEqualStrings("", sgr(NO, .accent));
    try tt.expectEqualStrings("", plain(NO));
    const full: Look = .{ .ink = .full };
    try tt.expect(std.mem.startsWith(u8, sgr(full, .accent), ESC ++ "["));
    try tt.expectEqualStrings(ESC ++ "[0m", plain(full));
    try tt.expectEqualStrings(">", mark(NO, .prompt));
}

test "columns: escape codes take none, a wide character two, and a cut never splits a character" {
    try tt.expectEqual(@as(usize, 5), cols("hello"));
    try tt.expectEqual(@as(usize, 5), cols(ESC ++ "[1mhello" ++ ESC ++ "[0m"));
    try tt.expectEqual(@as(usize, 4), cols("\u{4e16}\u{754c}"));
    try tt.expectEqual(@as(usize, 3), cols("caf\u{e9}") - 1);
    try tt.expectEqual(@as(usize, 3), fit("\u{4e16}\u{754c}", 3)); // one wide character fits three columns, two do not
    try tt.expectEqual(@as(usize, 4), fit(ESC ++ "[1mhello", 0)); // the code alone takes no columns
}

test "numbers and times read the way a person says them" {
    var b: [32]u8 = undefined;
    try tt.expectEqualStrings("128,885", thousands(&b, 128885));
    try tt.expectEqualStrings("999", thousands(&b, 999));
    try tt.expectEqualStrings("1,000", thousands(&b, 1000));
    try tt.expectEqualStrings("0.4s", took(&b, 400));
    try tt.expectEqualStrings("12s", took(&b, 12_300));
    try tt.expectEqualStrings("3m 05s", took(&b, 185_000));
    try tt.expectEqualStrings("2h 10m", took(&b, 7_800_000));
}

test "a reply wraps at words, and a finished row never changes when more text arrives" {
    const got = try rendered("one two three four five six seven eight nine ten eleven twelve", 26);
    defer tt.allocator.free(got);
    try tt.expectEqualStrings("* one two three four five\n  six seven eight nine ten\n  eleven twelve\n", got);
    var it = std.mem.splitScalar(u8, got, '\n');
    while (it.next()) |row| try tt.expect(cols(row) <= 26);

    // fed a byte at a time, the rows are the same and each is written once
    var md = Md.init(tt.allocator, NO, 26);
    defer md.deinit();
    var seen: std.ArrayListUnmanaged(u8) = .empty;
    defer seen.deinit(tt.allocator);
    for ("one two three four five six seven eight nine ten eleven twelve") |c| {
        md.feed(&.{c});
        try seen.appendSlice(tt.allocator, md.take());
        md.taken();
    }
    md.finish();
    try seen.appendSlice(tt.allocator, md.take());
    try tt.expectEqualStrings(got, seen.items);
}

test "a reply's headings, lists, quotes, rules and marks are drawn, not printed" {
    const got = try rendered("# Title here\n\nSome **strong** and `code` text.\n\n- first item\n- second item that is long enough to wrap onto another row\n1. numbered\n> quoted words\n\n---\n", 40);
    defer tt.allocator.free(got);
    try tt.expectEqualStrings(
        "* Title here\n" ++
            "\n" ++
            "  Some strong and code text.\n" ++
            "\n" ++
            "  - first item\n" ++
            "  - second item that is long enough to\n" ++
            "    wrap onto another row\n" ++
            "  1. numbered\n" ++
            "  | quoted words\n" ++
            "\n" ++
            "  " ++ ("-" ** 38) ++ "\n", got);
}

test "a reply's code block keeps its lines as written, and several empty lines become one" {
    const got = try rendered("Run this:\n\n\n\n```sh\nls   -la\n  indented\n```\nDone.\n", 40);
    defer tt.allocator.free(got);
    try tt.expectEqualStrings("* Run this:\n\n    ls   -la\n      indented\n  Done.\n", got);
}

test "three dashes followed by words are text, a table row is kept, and a long address is cut at the row's end" {
    const a = try rendered("--- not a rule\n", 40);
    defer tt.allocator.free(a);
    try tt.expectEqualStrings("* --- not a rule\n", a);
    const b = try rendered("| a | b |\n", 40);
    defer tt.allocator.free(b);
    try tt.expectEqualStrings("*   | a | b |\n", b);
    const c = try rendered("see https://example.org/a/very/long/address/that/does/not/fit/in/one/row ok\n", 30);
    defer tt.allocator.free(c);
    var it = std.mem.splitScalar(u8, c, '\n');
    while (it.next()) |row| try tt.expect(cols(row) <= 30);
    try tt.expect(std.mem.indexOf(u8, c, "ok") != null);
}

test "the unfinished row shows what has arrived, mark and all, and is never wider than the terminal" {
    var md = Md.init(tt.allocator, NO, 30);
    defer md.deinit();
    var part: std.ArrayListUnmanaged(u8) = .empty;
    defer part.deinit(tt.allocator);
    md.partial(&part);
    try tt.expectEqualStrings("", part.items);
    md.feed("Hello wor");
    md.partial(&part);
    try tt.expectEqualStrings("* Hello wor", part.items);
    md.feed("ld and a great deal more text than one row holds");
    md.partial(&part);
    try tt.expect(cols(part.items) <= 30);
    try tt.expect(md.take().len > 0); // the first row is finished already
}

test "colour codes do not count toward a row's width, and each row ends its colour" {
    var md = Md.init(tt.allocator, .{ .ink = .full }, 30);
    defer md.deinit();
    md.feed("**strong words that run past the end of one row of the terminal**\n");
    md.finish();
    var it = std.mem.splitScalar(u8, md.take(), '\n');
    var rows: usize = 0;
    while (it.next()) |row| {
        if (row.len == 0) continue;
        rows += 1;
        try tt.expect(cols(row) <= 30);
        try tt.expect(std.mem.endsWith(u8, row, ESC ++ "[0m"));
    }
    try tt.expect(rows >= 2);
}

test "keys: arrows, Home, Delete and a pasted block arrive as keys; Escape alone is the key once nothing follows" {
    var d: Decoder = .{};
    try tt.expectEqual(@as(?Key, null), d.feed(0x1b, 0));
    try tt.expectEqual(@as(?Key, null), d.feed('[', 1));
    try tt.expectEqual(keyOf(.up), d.feed('A', 2).?);
    for (ESC ++ "[3") |b| _ = d.feed(b, 3);
    try tt.expectEqual(keyOf(.delete), d.feed('~', 3).?);
    for (ESC ++ "[1;5") |b| _ = d.feed(b, 3);
    try tt.expectEqual(keyOf(.word_right), d.feed('C', 3).?);
    for (ESC ++ "O") |b| _ = d.feed(b, 3);
    try tt.expectEqual(keyOf(.home), d.feed('H', 3).?);

    try tt.expectEqual(@as(?Key, null), d.feed(0x1b, 100));
    try tt.expectEqual(@as(?Key, null), d.idle(120)); // too soon to tell
    try tt.expectEqual(keyOf(.escape), d.idle(170).?);
    try tt.expectEqual(@as(?Key, null), d.idle(400));

    try tt.expectEqual(keyOf(.enter), d.feed('\r', 0).?);
    for (ESC ++ "[200~") |b| _ = d.feed(b, 0);
    try tt.expectEqual(keyOf(.newline), d.feed('\r', 0).?); // inside a paste a line break belongs to the text
    for (ESC ++ "[201~") |b| _ = d.feed(b, 0);
    try tt.expectEqual(keyOf(.enter), d.feed('\r', 0).?);

    try tt.expectEqual(@as(?Key, null), d.feed(0xc3, 0));
    const e = d.feed(0xa9, 0).?;
    try tt.expectEqualStrings("\u{e9}", e.text.bytes[0..e.text.len]);
    try tt.expectEqual(keyOf(.ctrl_c), d.feed(3, 0).?);
}

test "the typed line: characters go in at the cursor, whole characters are removed, and earlier lines come back" {
    var e = Editor.init(tt.allocator);
    defer e.deinit();
    for ("helo") |c| _ = e.key(Key.char(c));
    _ = e.key(.left);
    _ = e.key(Key.char('l'));
    try tt.expectEqualStrings("hello", e.str());
    _ = e.key(.end);
    _ = e.key(.{ .text = .{ .bytes = .{ 0xc3, 0xa9, 0, 0 }, .len = 2 } });
    try tt.expectEqualStrings("hello\u{e9}", e.str());
    _ = e.key(.backspace);
    try tt.expectEqualStrings("hello", e.str());
    try tt.expectEqual(Editor.Did.send, e.key(.enter));
    e.sent();
    try tt.expectEqualStrings("", e.str());

    for ("second line") |c| _ = e.key(Key.char(c));
    e.sent();
    for ("draft") |c| _ = e.key(Key.char(c));
    _ = e.key(.up);
    try tt.expectEqualStrings("second line", e.str());
    _ = e.key(.up);
    try tt.expectEqualStrings("hello", e.str());
    try tt.expectEqual(Editor.Did.nothing, e.key(.up));
    _ = e.key(.down);
    _ = e.key(.down);
    try tt.expectEqualStrings("draft", e.str());

    _ = e.key(.ctrl_w);
    try tt.expectEqualStrings("", e.str());
    try tt.expectEqual(Editor.Did.interrupt, e.key(.ctrl_c));
    try tt.expectEqual(Editor.Did.leave, e.key(.ctrl_d));
    for ("x") |c| _ = e.key(Key.char(c));
    try tt.expectEqual(Editor.Did.changed, e.key(.ctrl_c)); // with text typed, Ctrl-C clears the line first
    try tt.expectEqualStrings("", e.str());
}

test "the typed line wraps onto rows under its mark, and the cursor's place is counted in columns" {
    var rows: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (rows.items) |r| tt.allocator.free(r);
        rows.deinit(tt.allocator);
    }
    const p = typedRows(tt.allocator, &rows, "> ", "abcdefghijklmnop", 16, 12, 8);
    try tt.expectEqual(@as(usize, 2), rows.items.len);
    try tt.expectEqualStrings("> abcdefghij", rows.items[0]);
    try tt.expectEqualStrings("  klmnop", rows.items[1]);
    try tt.expectEqual(Place{ .row = 1, .col = 8 }, p);

    for (rows.items) |r| tt.allocator.free(r);
    rows.clearRetainingCapacity();
    const q = typedRows(tt.allocator, &rows, "> ", "one\ntwo", 2, 40, 8);
    try tt.expectEqual(@as(usize, 2), rows.items.len);
    try tt.expectEqualStrings("  two", rows.items[1]);
    try tt.expectEqual(Place{ .row = 0, .col = 4 }, q);
}

test "the lines at the foot: a frame takes back the rows of the last one, however the cursor was left" {
    var r: Region = .{ .gpa = tt.allocator };
    defer r.deinit();
    const first = r.frame("", &.{ "status", "> typed" }, .{ .row = 1, .col = 7 });
    try tt.expect(std.mem.indexOf(u8, first, "status\r\n> typed") != null);
    try tt.expect(std.mem.indexOf(u8, first, ESC ++ "[7C") != null);
    try tt.expectEqual(@as(usize, 2), r.drawn);
    try tt.expectEqual(@as(usize, 1), r.cursor);

    // the next frame goes up one row to the first of them, clears to the end, writes the finished row, then the foot
    const second = r.frame("a finished row\n", &.{"> typed"}, .{ .row = 0, .col = 2 });
    try tt.expect(std.mem.indexOf(u8, second, ESC ++ "[1A\r" ++ ESC ++ "[J") != null);
    try tt.expect(std.mem.indexOf(u8, second, "a finished row\r\n> typed") != null);
    try tt.expectEqual(@as(usize, 1), r.drawn);

    // no rows: the foot is taken off the terminal and nothing is left to take back
    const third = r.frame("", &.{}, .{});
    try tt.expect(std.mem.indexOf(u8, third, "\r" ++ ESC ++ "[J") != null);
    try tt.expectEqual(@as(usize, 0), r.drawn);
    try tt.expect(std.mem.indexOf(u8, r.frame("", &.{}, .{}), ESC ++ "[J") == null);
}

test "a tool is named by what it was asked, and a long line is cut with three dots" {
    const s = toolSubject(tt.allocator, "{\"limit\":10,\"query\":\"top news\\ntoday\"}").?;
    defer tt.allocator.free(s);
    try tt.expectEqualStrings("top news today", s);
    try tt.expectEqual(@as(?[]u8, null), toolSubject(tt.allocator, "{\"limit\":10}"));
    try tt.expectEqual(@as(?[]u8, null), toolSubject(tt.allocator, "not json"));
    const l = oneLine(tt.allocator, "  a line that is far too long\n", 12);
    defer tt.allocator.free(l);
    try tt.expectEqualStrings("a line th...", l);
    var b: [64]u8 = undefined;
    try tt.expectEqualStrings("##..", meter(&b, NO, 2, 4, 4));
    try tt.expectEqualStrings("#...", meter(&b, NO, 1, 100, 4)); // anything used shows
    try tt.expectEqualStrings("....", meter(&b, NO, 0, 4, 4));
}
