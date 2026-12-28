//! The text behind every input of the window: its characters, the caret, the selection, undo, and moving over the rows
//! a box wraps it into. Nothing here reads a key or draws: main.zig does both and calls this, so all of it is tested
//! without a window.
const std = @import("std");

pub const CAP = 4096;

/// The width of a piece of text as it is drawn.
pub const Measure = *const fn ([]const u8) f32;

/// One row of a box: the bytes `[a, b)` of the text. `soft`: the row ends only because the box does, and the next row
/// goes on where it stopped.
pub const Row = struct { a: usize, b: usize, soft: bool };

pub const Field = struct {
    buf: [CAP]u8 = [_]u8{0} ** CAP, // 4K: the chat composer's char budget scales up to ~4000 for large models
    len: usize = 0,
    cur: usize = 0, // caret byte index (0..=len), kept on a UTF-8 codepoint boundary
    sel: ?usize = null, // selection anchor; the selection is [min(cur,sel), max(cur,sel))
    top: usize = 0, // the first row a box of several rows shows
    left: usize = 0, // the first byte a field of one row shows
    goal: ?f32 = null, // how far along the row Up and Down aim, kept while they pass shorter rows
    wrap_w: f32 = 0, // the width a box of several rows was last drawn with; 0 = one row
    rows: usize = 0, // how many rows the text took there, and how many of them fit
    shown: usize = 0,
    seen: [2]usize = .{ 0, 0 }, // the caret and the length the view last followed

    pub fn str(f: *const Field) []const u8 {
        return f.buf[0..f.len];
    }
    pub fn clear(f: *Field) void {
        f.len = 0;
        f.cur = 0;
        f.sel = null;
        f.top = 0;
        f.left = 0;
        f.goal = null;
    }
    pub fn clampCur(f: *Field) void {
        if (f.cur > f.len) f.cur = f.len;
        if (f.sel) |s| if (s > f.len) {
            f.sel = f.len;
        };
    }
    /// byte index one codepoint left of i (skips UTF-8 continuation bytes so the caret never lands mid-sequence)
    pub fn prevCp(f: *const Field, i: usize) usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if ((f.buf[j] & 0xC0) != 0x80) break;
        }
        return j;
    }
    pub fn nextCp(f: *const Field, i: usize) usize {
        var j = i;
        if (j < f.len) {
            j += 1;
            while (j < f.len and (f.buf[j] & 0xC0) == 0x80) j += 1;
        }
        return j;
    }
    /// the normalized selection [lo, hi), or null when empty
    pub fn selRange(f: *const Field) ?[2]usize {
        const s = f.sel orelse return null;
        if (s == f.cur) return null;
        return .{ @min(s, f.cur), @max(s, f.cur) };
    }
    /// delete the selection if one exists; returns whether anything was removed
    pub fn delSel(f: *Field) bool {
        const rg = f.selRange() orelse {
            f.sel = null;
            return false;
        };
        f.cut(rg[0], rg[1]);
        return true;
    }
    fn cut(f: *Field, lo: usize, hi: usize) void {
        std.mem.copyForwards(u8, f.buf[lo .. f.len - (hi - lo)], f.buf[hi..f.len]);
        f.len -= hi - lo;
        f.cur = lo;
        f.sel = null;
        f.goal = null;
    }
    pub fn insert(f: *Field, ch: u8) void {
        _ = f.put(&.{ch});
    }
    /// Put `text` in place of the selection, or at the caret. What does not fit is left out, never half a character;
    /// returns how many bytes went in.
    pub fn put(f: *Field, text: []const u8) usize {
        _ = f.delSel();
        f.goal = null;
        var n = @min(text.len, f.buf.len - 1 -| f.len);
        if (n < text.len) while (n > 0 and (text[n] & 0xC0) == 0x80) : (n -= 1) {};
        std.mem.copyBackwards(u8, f.buf[f.cur + n .. f.len + n], f.buf[f.cur..f.len]);
        @memcpy(f.buf[f.cur..][0..n], text[0..n]);
        f.cur += n;
        f.len += n;
        return n;
    }
    /// Delete the selection, or else everything between the caret and `to`.
    pub fn erase(f: *Field, to: usize) void {
        if (f.delSel()) return;
        const end = @min(to, f.len);
        f.cut(@min(end, f.cur), @max(end, f.cur));
    }

    /// Put the caret at `to`. `extend` (Shift) grows the selection to there; without it the selection is dropped.
    pub fn move(f: *Field, to: usize, extend: bool) void {
        if (!extend) f.sel = null else if (f.sel == null) f.sel = f.cur;
        f.cur = @min(to, f.len);
        f.goal = null;
    }
    pub fn selectAll(f: *Field) void {
        f.sel = 0;
        f.cur = f.len;
        f.goal = null;
    }

    /// The start of the word before `i`, over the spaces between.
    pub fn wordLeft(f: *const Field, i: usize) usize {
        var j = i;
        while (j > 0 and class(f.buf[j - 1]) == .space) j -= 1;
        if (j == 0) return 0;
        const c = class(f.buf[j - 1]);
        while (j > 0 and class(f.buf[j - 1]) == c) j -= 1;
        return j;
    }
    /// The start of the word after `i`.
    pub fn wordRight(f: *const Field, i: usize) usize {
        var j = i;
        if (j >= f.len) return f.len;
        const c = class(f.buf[j]);
        if (c != .space) while (j < f.len and class(f.buf[j]) == c) : (j += 1) {};
        while (j < f.len and class(f.buf[j]) == .space) j += 1;
        return j;
    }
    /// The word (or the run of signs or spaces) at `i`: what a double click selects.
    pub fn wordAt(f: *const Field, i: usize) [2]usize {
        if (f.len == 0) return .{ 0, 0 };
        var at = @min(i, f.len - 1);
        // Past the last letter of a word the click still means that word.
        if (class(f.buf[at]) == .space and at > 0 and class(f.buf[at - 1]) != .space) at -= 1;
        const c = class(f.buf[at]);
        if (f.buf[at] == '\n') return .{ at, at };
        var a = at;
        while (a > 0 and f.buf[a - 1] != '\n' and class(f.buf[a - 1]) == c) a -= 1;
        var b = at + 1;
        while (b < f.len and f.buf[b] != '\n' and class(f.buf[b]) == c) b += 1;
        return .{ a, b };
    }
    /// The whole line at `i`, however many rows it takes: what a triple click selects.
    pub fn lineAt(f: *const Field, i: usize) [2]usize {
        var a = @min(i, f.len);
        while (a > 0 and f.buf[a - 1] != '\n') a -= 1;
        var b = @min(i, f.len);
        while (b < f.len and f.buf[b] != '\n') b += 1;
        return .{ a, b };
    }

    /// Up and Down by `by` rows, aiming at the same place along the row. Past the first or the last row the caret goes
    /// to the start or the end of the text.
    pub fn vertical(f: *Field, rows: []const Row, by: isize, extend: bool, measure: Measure) void {
        if (rows.len == 0) return;
        const at = rowOf(rows, f.cur);
        const goal = f.goal orelse measure(f.buf[rows[at].a..f.cur]);
        const want = @as(isize, @intCast(at)) + by;
        if (want < 0) {
            f.move(0, extend);
        } else if (want >= rows.len) {
            f.move(f.len, extend);
        } else {
            const i: usize = @intCast(want);
            f.move(@min(rows[i].a + colAt(f.buf[rows[i].a..rows[i].b], goal, measure), f.rowEnd(rows[i])), extend);
        }
        f.goal = goal;
    }
    /// The last place in a row. In one that goes on below, the place after its last character is the next row's first.
    pub fn rowEnd(f: *const Field, r: Row) usize {
        return if (r.soft and r.b > r.a) @max(r.a, f.prevCp(r.b)) else r.b;
    }
    /// Keep the caret's row in view after the caret or the text moved. Scrolling alone never pulls the view back.
    pub fn follow(f: *Field, rows: []const Row, shown: usize) void {
        f.rows = rows.len;
        f.shown = shown;
        if (f.seen[0] != f.cur or f.seen[1] != f.len) {
            const at = rowOf(rows, f.cur);
            if (at < f.top) f.top = at;
            if (at >= f.top + shown) f.top = at + 1 - shown;
            f.seen = .{ f.cur, f.len };
        }
        f.top = @min(f.top, rows.len -| shown);
    }
    /// The same for one row: slide the text sideways until the caret is inside `w`. `text` is what is drawn: the text
    /// itself, or stars.
    pub fn slide(f: *Field, text: []const u8, w: f32, measure: Measure) void {
        f.left = @min(f.left, text.len);
        while (f.left > 0 and f.left < text.len and (text[f.left] & 0xC0) == 0x80) f.left -= 1;
        if (f.cur < f.left) f.left = f.cur;
        if (measure(text[f.left..f.cur]) > w) { // the first place from which the caret is still inside
            var lo = f.left;
            var hi = f.cur;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (measure(text[mid..f.cur]) > w) lo = mid + 1 else hi = mid;
            }
            while (lo < f.cur and (f.buf[lo] & 0xC0) == 0x80) lo += 1;
            f.left = lo;
        }
        // Nothing stays hidden on the left while there is room for it.
        while (f.left > 0 and measure(text[f.prevCp(f.left)..]) <= w) f.left = f.prevCp(f.left);
    }
};

const Class = enum { space, word, sign };

fn class(c: u8) Class {
    if (c == ' ' or (c >= '\t' and c <= '\r')) return .space;
    return if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) .word else .sign;
}

/// The row a place in the text is drawn on.
pub fn rowOf(rows: []const Row, i: usize) usize {
    var at: usize = 0;
    for (rows, 0..) |r, k| if (i >= r.a) {
        at = k;
    };
    return at;
}

/// The place in `text` nearest to `px` along it, never inside a character.
pub fn colAt(text: []const u8, px: f32, measure: Measure) usize {
    if (px <= 0) return 0;
    var lo: usize = 0;
    var hi: usize = text.len;
    while (lo < hi) {
        const mid = (lo + hi + 1) / 2;
        if (measure(text[0..mid]) <= px) lo = mid else hi = mid - 1;
    }
    while (lo > 0 and lo < text.len and (text[lo] & 0xC0) == 0x80) lo -= 1;
    if (lo == text.len) return lo;
    var next = lo + 1;
    while (next < text.len and (text[next] & 0xC0) == 0x80) next += 1;
    return if (px - measure(text[0..lo]) > measure(text[0..next]) - px) next else lo;
}

/// How much of `text` fits in `w`: whole characters, from the start.
pub fn colFit(text: []const u8, w: f32, measure: Measure) usize {
    var lo: usize = 0;
    var hi: usize = text.len;
    while (lo < hi) {
        const mid = (lo + hi + 1) / 2;
        if (measure(text[0..mid]) <= w) lo = mid else hi = mid - 1;
    }
    while (lo > 0 and lo < text.len and (text[lo] & 0xC0) == 0x80) lo -= 1;
    return lo;
}

/// A press of the mouse in an input and the drag that follows. One click places the caret, a second one at the same
/// spot selects the word and a third the line; a drag then goes on by what the press selected.
pub const Pick = struct {
    f: ?*const Field = null, // the input the button went down in, while it is held
    clicks: u8 = 0,
    from: [2]usize = .{ 0, 0 },
    at: f64 = -10,
    spot: [2]f32 = .{ 0, 0 },
    last: ?*const Field = null,

    const AGAIN_S = 0.4;
    const NEAR = 5;

    pub fn press(p: *Pick, f: *Field, i: usize, extend: bool, spot: [2]f32, now: f64) void {
        const again = p.last == f and now - p.at < AGAIN_S and @abs(spot[0] - p.spot[0]) < NEAR and @abs(spot[1] - p.spot[1]) < NEAR;
        p.clicks = if (extend or !again) 1 else p.clicks % 3 + 1;
        p.f = f;
        p.last = f;
        p.at = now;
        p.spot = spot;
        if (extend) {
            f.move(i, true);
            p.from = .{ f.sel.?, f.sel.? };
            return;
        }
        p.from = p.around(f, i);
        f.move(p.from[1], false);
        f.sel = p.from[0];
    }
    pub fn drag(p: *const Pick, f: *Field, i: usize) void {
        const to = p.around(f, i);
        const back = to[0] < p.from[0];
        const cur = if (back) to[0] else @max(to[1], p.from[1]);
        if (cur == f.cur) return;
        f.move(cur, true);
        f.sel = if (back) p.from[1] else p.from[0];
    }
    fn around(p: *const Pick, f: *const Field, i: usize) [2]usize {
        return switch (p.clicks) {
            2 => f.wordAt(i),
            3 => f.lineAt(i),
            else => .{ i, i },
        };
    }
};

/// Copy what was pasted as this input keeps it: line ends as one '\n' where several lines are allowed and as one space
/// where not, and no other control characters. Returns the part of `out` that was filled.
pub fn clean(out: []u8, text: []const u8, several: bool) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) : (i += 1) {
        var c = text[i];
        if (c == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') continue;
            c = '\n';
        }
        if (!several and (c == '\n' or c == '\t')) {
            if (n > 0 and out[n - 1] == ' ') continue;
            c = ' ';
        }
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) continue;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

/// Undo and redo for one input at a time. Typing on without a pause is one step, and so is erasing.
pub const History = struct {
    pub const KEEP = 48;
    pub const Snap = struct {
        text: [CAP]u8,
        len: usize,
        cur: usize,
        sel: ?usize,

        fn take(s: *Snap, f: *const Field) void {
            @memcpy(s.text[0..f.len], f.str());
            s.len = f.len;
            s.cur = f.cur;
            s.sel = f.sel;
        }
        fn give(s: *const Snap, f: *Field) void {
            @memcpy(f.buf[0..s.len], s.text[0..s.len]);
            f.len = s.len;
            f.cur = s.cur;
            f.sel = s.sel;
            f.goal = null;
        }
    };
    pub const Kind = enum { typing, erasing, other };
    const PAUSE_S = 1.0;
    const WORDS = 32; // a long stretch of typing is undone in pieces of about this many characters

    undone: *[KEEP]Snap, // both kept outside, so they take no room in the program's file
    redone: *[KEEP]Snap,
    n_undo: usize = 0,
    n_redo: usize = 0,
    of: ?*const Field = null,
    mark: u64 = 0, // the text as the last change here left it
    kind: Kind = .other,
    at: f64 = 0,
    caret: usize = 0,
    grown: usize = 0,

    /// Forget it all when this is another input, or the text was changed from outside (sent, cleared, filled in).
    fn check(h: *History, f: *const Field) void {
        if (h.of == f and h.mark == hash(f)) return;
        h.n_undo = 0;
        h.n_redo = 0;
        h.kind = .other;
        h.of = f;
    }
    fn hash(f: *const Field) u64 {
        return std.hash.Wyhash.hash(f.len, f.str());
    }

    /// Call before a change.
    pub fn before(h: *History, f: *const Field, kind: Kind, now: f64) void {
        h.check(f);
        h.n_redo = 0;
        const at_word = f.cur > 0 and class(f.buf[f.cur - 1]) == .space;
        const same = kind != .other and kind == h.kind and now - h.at < PAUSE_S and f.cur == h.caret and f.selRange() == null and !(h.grown >= WORDS and at_word);
        h.kind = kind;
        h.at = now;
        if (same and h.n_undo > 0) {
            h.grown += 1;
            return;
        }
        h.grown = 0;
        push(h.undone, &h.n_undo, f);
    }
    /// Call after it.
    pub fn after(h: *History, f: *const Field) void {
        h.mark = hash(f);
        h.caret = f.cur;
    }
    pub fn undo(h: *History, f: *Field) bool {
        h.check(f);
        return h.step(f, h.undone, &h.n_undo, h.redone, &h.n_redo);
    }
    pub fn redo(h: *History, f: *Field) bool {
        h.check(f);
        return h.step(f, h.redone, &h.n_redo, h.undone, &h.n_undo);
    }
    fn step(h: *History, f: *Field, from: *[KEEP]Snap, n_from: *usize, to: *[KEEP]Snap, n_to: *usize) bool {
        if (n_from.* == 0) return false;
        push(to, n_to, f);
        n_from.* -= 1;
        from[n_from.*].give(f);
        h.kind = .other;
        h.after(f);
        return true;
    }
    fn push(list: *[KEEP]Snap, n: *usize, f: *const Field) void {
        if (n.* == KEEP) {
            std.mem.copyForwards(Snap, list[0 .. KEEP - 1], list[1..KEEP]);
            n.* -= 1;
        }
        list[n.*].take(f);
        n.* += 1;
    }
};

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

/// Ten wide for every character, however many bytes it takes.
fn tens(s: []const u8) f32 {
    var n: f32 = 0;
    for (s) |c| if ((c & 0xC0) != 0x80) {
        n += 10;
    };
    return n;
}

fn with(text: []const u8, cur: usize) Field {
    var f: Field = .{};
    _ = f.put(text);
    f.cur = cur;
    return f;
}

test "the caret moves by character and by word, and Shift grows the selection from where it began" {
    var f = with("caf\u{e9} au-lait  now", 0);
    f.move(f.nextCp(3), false);
    try tt.expectEqual(@as(usize, 5), f.cur); // over both bytes of the accent
    try tt.expectEqual(@as(usize, 3), f.prevCp(5));
    try tt.expectEqual(@as(usize, 6), f.wordRight(0));
    try tt.expectEqual(@as(usize, 8), f.wordRight(6)); // a sign is a word of its own
    try tt.expectEqual(@as(usize, 15), f.wordRight(9));
    try tt.expectEqual(@as(usize, 18), f.wordRight(15));
    try tt.expectEqual(@as(usize, 9), f.wordLeft(15));
    try tt.expectEqual(@as(usize, 0), f.wordLeft(6));
    f.move(6, false);
    f.move(8, true);
    f.move(13, true);
    try tt.expectEqual([2]usize{ 6, 13 }, f.selRange().?);
    f.move(0, true); // back past the start
    try tt.expectEqual([2]usize{ 0, 6 }, f.selRange().?);
    f.move(3, false);
    try tt.expect(f.selRange() == null);
    f.selectAll();
    try tt.expectEqual([2]usize{ 0, 18 }, f.selRange().?);
}

test "text goes in over the selection, erasing takes a selection first, and a full input keeps whole characters" {
    var f = with("one two three", 7);
    f.sel = 4;
    try tt.expectEqual(@as(usize, 3), f.put("2, "));
    try tt.expectEqualStrings("one 2,  three", f.str());
    f.erase(f.wordLeft(f.cur));
    try tt.expectEqualStrings("one 2 three", f.str());
    f.erase(f.wordRight(f.cur));
    try tt.expectEqualStrings("one 2three", f.str());
    f.sel = 0;
    f.erase(f.nextCp(f.cur));
    try tt.expectEqualStrings("three", f.str());
    try tt.expectEqual(@as(usize, 0), f.cur);

    var full: Field = .{};
    _ = full.put("x" ** (CAP - 2));
    try tt.expectEqual(@as(usize, 0), full.put("\u{e9}")); // one byte of room is none for it
    try tt.expectEqual(@as(usize, 1), full.put("yz"));
    try tt.expectEqual(@as(usize, CAP - 1), full.len);
    try tt.expectEqual(@as(usize, 0), full.put("z"));
}

test "a double click takes the word and a triple click the line" {
    const f = with("go to\nthe  file.zig now", 0);
    try tt.expectEqual([2]usize{ 3, 5 }, f.wordAt(4));
    try tt.expectEqual([2]usize{ 3, 5 }, f.wordAt(5)); // just past its end
    try tt.expectEqual([2]usize{ 11, 15 }, f.wordAt(12));
    try tt.expectEqual([2]usize{ 15, 16 }, f.wordAt(15));
    try tt.expectEqual([2]usize{ 20, 23 }, f.wordAt(23));
    try tt.expectEqual([2]usize{ 0, 5 }, f.lineAt(2));
    try tt.expectEqual([2]usize{ 6, 23 }, f.lineAt(9));
    try tt.expectEqual([2]usize{ 0, 0 }, (Field{}).wordAt(0));
}

test "Up and Down keep their place along the row, over short rows and wrapped ones" {
    // "abcdef" | "x" | "" | "hello " + "world" (one line, wrapped)
    var f = with("abcdef\nx\n\nhello world", 5);
    const rows = [_]Row{ .{ .a = 0, .b = 6, .soft = false }, .{ .a = 7, .b = 8, .soft = false }, .{ .a = 9, .b = 9, .soft = false }, .{ .a = 10, .b = 16, .soft = true }, .{ .a = 16, .b = 21, .soft = false } };
    f.vertical(&rows, 1, false, tens);
    try tt.expectEqual(@as(usize, 8), f.cur);
    f.vertical(&rows, 1, false, tens);
    try tt.expectEqual(@as(usize, 9), f.cur);
    f.vertical(&rows, 1, false, tens);
    try tt.expectEqual(@as(usize, 15), f.cur); // back out to the fifth place
    try tt.expectEqual(@as(usize, 3), rowOf(&rows, f.cur));
    f.vertical(&rows, 1, true, tens);
    try tt.expectEqual(@as(usize, 21), f.cur);
    try tt.expectEqual([2]usize{ 15, 21 }, f.selRange().?);
    f.vertical(&rows, -4, false, tens);
    try tt.expectEqual(@as(usize, 5), f.cur);
    f.vertical(&rows, -1, false, tens); // above the first row: the start
    try tt.expectEqual(@as(usize, 0), f.cur);
    f.vertical(&rows, 9, false, tens); // below the last: the end
    try tt.expectEqual(f.len, f.cur);
    try tt.expectEqual(@as(usize, 15), f.rowEnd(rows[3])); // the end of a wrapped row is still on that row
    try tt.expectEqual(@as(usize, 6), f.rowEnd(rows[0]));
}

test "the view follows the caret, not the wheel, and never runs past the text" {
    var f = with("a\nb\nc\nd\ne\nf", 11);
    var rows: [6]Row = undefined;
    for (&rows, 0..) |*r, i| r.* = .{ .a = i * 2, .b = i * 2 + 1, .soft = false };
    f.follow(&rows, 3);
    try tt.expectEqual(@as(usize, 3), f.top);
    f.top = 0; // the wheel
    f.follow(&rows, 3);
    try tt.expectEqual(@as(usize, 0), f.top);
    f.move(8, false); // row 4: down just far enough
    f.follow(&rows, 3);
    try tt.expectEqual(@as(usize, 2), f.top);
    f.move(6, false); // row 3 is in view: nothing moves
    f.follow(&rows, 3);
    try tt.expectEqual(@as(usize, 2), f.top);
    f.move(0, false);
    f.follow(&rows, 3);
    try tt.expectEqual(@as(usize, 0), f.top);
    f.top = 40;
    f.follow(&rows, 3);
    try tt.expectEqual(@as(usize, 3), f.top);
}

test "one row slides sideways to keep the caret inside, and back when there is room" {
    var f = with("abcdefghij", 10);
    f.slide(f.str(), 40, tens);
    try tt.expectEqual(@as(usize, 6), f.left);
    f.cur = 7;
    f.slide(f.str(), 40, tens);
    try tt.expectEqual(@as(usize, 6), f.left);
    f.cur = 2;
    f.slide(f.str(), 40, tens);
    try tt.expectEqual(@as(usize, 2), f.left);
    f.cur = 0;
    f.slide(f.str(), 40, tens);
    try tt.expectEqual(@as(usize, 0), f.left);
    f.cur = 10;
    f.slide(f.str(), 400, tens);
    try tt.expectEqual(@as(usize, 0), f.left);
}

test "a click lands on the nearer side of a character" {
    try tt.expectEqual(@as(usize, 0), colAt("abc", -4, tens));
    try tt.expectEqual(@as(usize, 0), colAt("abc", 4, tens));
    try tt.expectEqual(@as(usize, 1), colAt("abc", 6, tens));
    try tt.expectEqual(@as(usize, 3), colAt("abc", 90, tens));
    try tt.expectEqual(@as(usize, 2), colAt("\u{e9}b", 8, tens)); // after both bytes, never between them
    try tt.expectEqual(@as(usize, 0), colAt("", 30, tens));
}

test "clicks select by character, word and line, and a drag goes on by the same" {
    var f = with("one two three\nfour", 0);
    var p: Pick = .{};
    p.press(&f, 5, false, .{ 50, 9 }, 1);
    try tt.expectEqual(@as(usize, 5), f.cur);
    try tt.expect(f.selRange() == null);
    p.drag(&f, 9);
    try tt.expectEqual([2]usize{ 5, 9 }, f.selRange().?);
    p.drag(&f, 2); // back over where it began
    try tt.expectEqual([2]usize{ 2, 5 }, f.selRange().?);
    p.press(&f, 5, false, .{ 50, 9 }, 3);
    p.press(&f, 5, false, .{ 51, 9 }, 3.2);
    try tt.expectEqual([2]usize{ 4, 7 }, f.selRange().?);
    p.drag(&f, 9);
    try tt.expectEqual([2]usize{ 4, 13 }, f.selRange().?);
    p.drag(&f, 1); // the word it began on stays selected
    try tt.expectEqual([2]usize{ 0, 7 }, f.selRange().?);
    p.press(&f, 5, false, .{ 51, 9 }, 3.4);
    try tt.expectEqual([2]usize{ 0, 13 }, f.selRange().?);
    p.press(&f, 5, false, .{ 51, 9 }, 3.6); // a fourth begins again
    try tt.expect(f.selRange() == null);
    p.press(&f, 5, false, .{ 90, 9 }, 3.7); // elsewhere: not a double click
    try tt.expect(f.selRange() == null);
    p.press(&f, 10, true, .{ 100, 9 }, 9); // Shift
    try tt.expectEqual([2]usize{ 5, 10 }, f.selRange().?);
    p.drag(&f, 1);
    try tt.expectEqual([2]usize{ 1, 5 }, f.selRange().?);
    try tt.expectEqual(@as(usize, 1), colFit("\u{e9}b", 15, tens) - 1); // both bytes of the accent, not the b
    try tt.expectEqual(@as(usize, 0), colFit("abc", 5, tens));
}

test "a paste keeps its lines in a box and becomes one line in a field" {
    var b: [64]u8 = undefined;
    try tt.expectEqualStrings("a\nb\n\tc\n\nd", clean(&b, "a\r\nb\n\tc\r\rd\x07", true));
    try tt.expectEqualStrings("a b c", clean(&b, "a\r\nb\n\tc", false));
    try tt.expectEqualStrings("caf\u{e9}", clean(&b, "caf\u{e9}\x00", false));
    var small: [2]u8 = undefined;
    try tt.expectEqualStrings("ab", clean(&small, "abc", true));
}

test "undo takes back a stretch of typing at once, redo brings it again, and a sent message ends both" {
    const gpa = tt.allocator;
    const lists = try gpa.create([2][History.KEEP]History.Snap);
    defer gpa.destroy(lists);
    var h: History = .{ .undone = &lists[0], .redone = &lists[1] };
    var f: Field = .{};
    const type_ = struct {
        fn run(hist: *History, field: *Field, text: []const u8, from: f64) void {
            for (text, 0..) |c, i| {
                hist.before(field, .typing, from + @as(f64, @floatFromInt(i)) * 0.1);
                field.insert(c);
                hist.after(field);
            }
        }
    }.run;
    type_(&h, &f, "hello", 0);
    type_(&h, &f, " you", 9); // after a pause
    h.before(&f, .erasing, 9.5);
    f.erase(f.prevCp(f.cur));
    h.after(&f);
    try tt.expectEqualStrings("hello yo", f.str());
    try tt.expect(h.undo(&f));
    try tt.expectEqualStrings("hello you", f.str());
    try tt.expect(h.undo(&f));
    try tt.expectEqualStrings("hello", f.str());
    try tt.expect(h.undo(&f));
    try tt.expectEqualStrings("", f.str());
    try tt.expect(!h.undo(&f));
    try tt.expect(h.redo(&f) and h.redo(&f));
    try tt.expectEqualStrings("hello you", f.str());
    type_(&h, &f, "!", 20); // a new change drops what could be redone
    try tt.expect(!h.redo(&f));
    f.clear(); // sent
    try tt.expect(!h.undo(&f));
    try tt.expectEqualStrings("", f.str());

    // more steps than are kept: the oldest go first
    for (0..History.KEEP + 10) |i| type_(&h, &f, "x", 100 + @as(f64, @floatFromInt(i)) * 5);
    var n: usize = 0;
    while (h.undo(&f)) n += 1;
    try tt.expectEqual(@as(usize, History.KEEP), n);
    try tt.expectEqual(@as(usize, 10), f.len);

    // a long stretch comes back in pieces, not all at once
    f.clear();
    type_(&h, &f, "word " ** 20, 1000);
    try tt.expect(h.undo(&f));
    try tt.expect(f.len > 0 and f.len < 100);
}
