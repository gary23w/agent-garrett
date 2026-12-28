//! RSVP for the chat: Rapid Serial Visual Presentation, bent to a typewriter.
//!
//! An RSVP reader shows one word at a time at a fixed point. Many mark one letter of each word as the anchor
//! the eye rests on, and hold a word longer when it is long or ends a clause. The chat keeps its lines: the
//! reply still types out where it belongs, and the word that was just finished carries the treatment (a larger
//! size, and its anchor letter marked: in red where the palette has a red) while the next word is being typed.
//! The reader's eye travels along the line, one anchored word at a time, at a speed they choose.
//!
//! This file is the pure half: where the anchor letter sits, how long a word is held, how many bytes of a
//! reply are on screen after so many seconds at so many words a minute, and which word of a line is the
//! anchored one. No drawing, no clock, no allocation; main.zig feeds it text and frame time.

const std = @import("std");

pub const WPM_MIN: u16 = 120;
pub const WPM_MAX: u16 = 900;
pub const WPM_DEFAULT: u16 = 260;
pub const WPM_STEP: u16 = 20;

/// The anchored word draws at this percent of the body size.
pub const GROW_PCT: i32 = 135;
/// Seconds the anchored word takes to grow to that size.
pub const GROW_S: f64 = 0.09;

pub fn clampWpm(v: i64) u16 {
    return @intCast(std.math.clamp(v, WPM_MIN, WPM_MAX));
}

/// The body size an anchored word grows to.
pub fn bigSize(size: i32) i32 {
    return @divTrunc(size * GROW_PCT + 50, 100);
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t';
}

fn isLetter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// A token a reader reads: it holds a letter, a digit or a non-ASCII byte. Bare markup and punctuation
/// ("-", "|", "```", "**", ">") is not: it takes no time and is never the anchored word.
pub fn readable(word: []const u8) bool {
    for (word) |c| {
        if (isLetter(c)) return true;
    }
    return false;
}

pub const Range = struct { start: usize, end: usize };

/// The word without the punctuation and markup wrapped around it: `(done).` is `done`.
fn core(word: []const u8) Range {
    var a: usize = 0;
    var b: usize = word.len;
    while (a < b and !isLetter(word[a])) a += 1;
    while (b > a and !isLetter(word[b - 1])) b -= 1;
    return .{ .start = a, .end = b };
}

/// Characters (not bytes) in `s`: continuation bytes of a UTF-8 sequence are not counted.
fn chars(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (c & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// Byte offset in `word` of its anchor letter: the letter the eye rests on, a little left of the middle and
/// further in as the word gets longer (1 letter: the 1st; up to 5: the 2nd; up to 9: the 3rd; up to 13: the
/// 4th; longer: the 5th). Punctuation around the word is not counted.
pub fn pivot(word: []const u8) usize {
    const c = core(word);
    const n = chars(word[c.start..c.end]);
    var skip: usize = if (n <= 1) 0 else if (n <= 5) 1 else if (n <= 9) 2 else if (n <= 13) 3 else 4;
    var i = c.start;
    while (skip > 0 and i < c.end) {
        i += 1;
        while (i < c.end and word[i] & 0xC0 == 0x80) i += 1;
        skip -= 1;
    }
    return @min(i, word.len);
}

/// Bytes of the character that starts at `at`.
pub fn charLen(s: []const u8, at: usize) usize {
    if (at >= s.len) return 0;
    var n: usize = 1;
    while (at + n < s.len and s[at + n] & 0xC0 == 0x80) n += 1;
    return n;
}

/// The punctuation mark a word ends on, looking past whatever closes around it: `done.")` ends on `.`.
/// 0 when it ends on none.
fn endMark(word: []const u8) u8 {
    var b = word.len;
    while (b > 0) {
        const c = word[b - 1];
        if (c == '"' or c == '\'' or c == ')' or c == ']' or c == '}' or c == '*' or c == '_' or c == '`' or c == '~') {
            b -= 1;
            continue;
        }
        // a closing curly quote (U+2019, U+201D)
        if (b >= 3 and word[b - 3] == 0xE2 and word[b - 2] == 0x80 and (c == 0x99 or c == 0x9D)) {
            b -= 3;
            continue;
        }
        return switch (c) {
            '.', '!', '?', ',', ';', ':' => c,
            else => 0,
        };
    }
    return 0;
}

/// How much longer a finished word is held, as a share of one word's time: the end of a sentence most, a
/// clause less, and a long word a little on top.
pub fn dwell(word: []const u8) f64 {
    var f: f64 = switch (endMark(word)) {
        '.', '!', '?' => 1.2,
        ',', ';', ':' => 0.6,
        else => 0,
    };
    const c = core(word);
    if (chars(word[c.start..c.end]) > 8) f += 0.3;
    return f;
}

/// THE PACER. Fed the reply so far and the seconds since the last frame, it says how many bytes to show.
/// Every readable word takes one word's time to type, its letters spread evenly over that time, and is then
/// held for its dwell before the next one starts; the white space after a word appears with its last letter,
/// so a word reads as finished the moment it is whole. Markup and bare punctuation take no time.
///
/// A live reply (`final` false) may end in the middle of a token the model is still writing: that token is
/// typed as far as it goes and counts as finished only once white space follows it. A committed reply
/// (`final` true) ends where it ends: its last word is finished at the last byte, and is held one extra
/// word's time, because no next word follows to keep it on screen.
pub const Pace = struct {
    pos: usize = 0, // bytes on screen
    bank: f64 = 0, // seconds earned and not yet spent
    hold: f64 = 0, // seconds still to stay on the word just finished

    pub fn reset(p: *Pace) void {
        p.* = .{};
    }

    /// Everything is on screen and the last word has had its time.
    pub fn done(p: *const Pace, len: usize) bool {
        return p.pos >= len and p.hold <= 0;
    }

    pub fn advance(p: *Pace, text: []const u8, wpm: u16, dt_raw: f64, final: bool) usize {
        if (p.pos > text.len) p.pos = text.len; // the text shrank under the reader
        const base: f64 = 60.0 / @as(f64, @floatFromInt(std.math.clamp(wpm, WPM_MIN, WPM_MAX)));
        p.bank += @min(@max(dt_raw, 0), 0.1); // a first frame or a hitch never types a burst
        while (true) {
            if (p.hold > 0) {
                const use = @min(p.hold, p.bank);
                p.hold -= use;
                p.bank -= use;
                if (p.hold > 0) break;
            }
            if (p.pos >= text.len) {
                p.bank = 0; // caught up: waiting is not saved up for the next arrival
                break;
            }
            if (isSpace(text[p.pos])) {
                // White space under the cursor right after a letter: the token that was waiting at the end of
                // a live reply has just been closed by what arrived. It is finished now.
                const closes = p.pos > 0 and !isSpace(text[p.pos - 1]);
                var ws = p.pos;
                while (ws > 0 and !isSpace(text[ws - 1])) ws -= 1;
                const word = text[ws..p.pos];
                while (p.pos < text.len and isSpace(text[p.pos])) p.pos += 1;
                if (closes and readable(word)) p.hold = base * dwell(word);
                continue;
            }
            var ws = p.pos;
            while (ws > 0 and !isSpace(text[ws - 1])) ws -= 1;
            var we = p.pos;
            while (we < text.len and !isSpace(text[we])) we += 1;
            const word = text[ws..we];
            const timed = readable(word);
            if (timed) {
                const per = base / @as(f64, @floatFromInt(word.len));
                const can: usize = @intFromFloat(@floor(p.bank / per));
                if (can == 0) break;
                const take = @min(can, we - p.pos);
                p.pos += take;
                p.bank -= @as(f64, @floatFromInt(take)) * per;
                if (p.pos < we) break;
            } else {
                p.pos = we;
            }
            // the token is whole on screen
            if (we == text.len) {
                if (final) {
                    if (timed) p.hold = base * (1.0 + dwell(word));
                } else {
                    p.bank = 0; // the model may still be writing it
                }
                break;
            }
            while (p.pos < text.len and isSpace(text[p.pos])) p.pos += 1;
            if (timed) p.hold = base * dwell(word);
        }
        return p.pos;
    }
};

/// Which word of one displayed line is the anchored one. `skip_last`: the line's last word is still being
/// typed, so the anchored word is before it. The nearest readable word is taken, looking back over at most
/// three tokens of bare punctuation; null when there is none that close (the anchored word is then on an
/// earlier line, or nowhere).
pub fn pick(line: []const u8, skip_last: bool) ?Range {
    var end = line.len;
    var skipped = !skip_last;
    var looked: usize = 0;
    while (looked < 4) {
        while (end > 0 and isSpace(line[end - 1])) end -= 1;
        if (end == 0) return null;
        var start = end;
        while (start > 0 and !isSpace(line[start - 1])) start -= 1;
        if (!skipped) {
            skipped = true;
        } else {
            if (readable(line[start..end])) return .{ .start = start, .end = end };
            looked += 1;
        }
        end = start;
    }
    return null;
}

/// Where a reply that was being typed from the live view carries on once it has been committed as a message.
/// `typed` bytes of the answer were on screen, the last of them `tail`. The committed text is normally the
/// same bytes, so the place is `typed`; when the text was reworked on the way, the tail is looked for; when
/// it is not there at all, the whole message is shown, since typing again what was already read is worse
/// than showing the rest at once.
pub fn carryOn(msg: []const u8, typed: usize, tail: []const u8) usize {
    if (typed == 0 or tail.len == 0) return 0;
    if (typed <= msg.len and typed >= tail.len and std.mem.eql(u8, msg[typed - tail.len .. typed], tail)) return typed;
    if (std.mem.indexOf(u8, msg, tail)) |at| return at + tail.len;
    return msg.len;
}

// ---------------------------------------------------------------------------------------------------------

test "the anchor letter sits further in as the word gets longer, and punctuation around it is not counted" {
    try std.testing.expectEqual(@as(usize, 0), pivot("a"));
    try std.testing.expectEqual(@as(usize, 1), pivot("to"));
    try std.testing.expectEqual(@as(usize, 1), pivot("first"));
    try std.testing.expectEqual(@as(usize, 2), pivot("parser"));
    try std.testing.expectEqual(@as(usize, 2), pivot("behaviour"));
    try std.testing.expectEqual(@as(usize, 3), pivot("everything"));
    try std.testing.expectEqual(@as(usize, 4), pivot("internationally"));
    // "(done)." anchors on the 'o' of done, not on a bracket
    try std.testing.expectEqual(@as(usize, 2), pivot("(done)."));
    try std.testing.expectEqual(@as(usize, 2), pivot("\"first,\""));
    // an accented letter is one letter: the anchor of "caf\u{e9}s" is its second letter, and the third of
    // "\u{e9}t\u{e9}s." starts after the two-byte first one
    try std.testing.expectEqual(@as(usize, 1), pivot("caf\u{e9}s"));
    try std.testing.expectEqual(@as(usize, 2), pivot("\u{e9}t\u{e9}"));
    try std.testing.expectEqual(@as(usize, 2), charLen("\u{e9}t\u{e9}", 0));
    try std.testing.expectEqual(@as(usize, 1), charLen("\u{e9}t\u{e9}", 2));
    // nothing to anchor on
    try std.testing.expectEqual(@as(usize, 0), pivot(""));
    try std.testing.expect(!readable("--"));
    try std.testing.expect(!readable("|"));
    try std.testing.expect(readable("x."));
    try std.testing.expect(readable("3"));
}

test "a word is held longer at the end of a sentence than at a comma, and a long word a little more" {
    try std.testing.expectEqual(@as(f64, 0), dwell("word"));
    try std.testing.expectEqual(@as(f64, 0.6), dwell("word,"));
    try std.testing.expectEqual(@as(f64, 1.2), dwell("word."));
    try std.testing.expectEqual(@as(f64, 1.2), dwell("word?\""));
    try std.testing.expectEqual(@as(f64, 1.2), dwell("**done.**"));
    try std.testing.expectEqual(@as(f64, 1.2), dwell("done.\u{201d}"));
    try std.testing.expectEqual(@as(f64, 0.3), dwell("behaviour"));
    try std.testing.expectEqual(@as(f64, 1.5), dwell("behaviour."));
    try std.testing.expectEqual(@as(f64, 0), dwell("3.5")); // a point inside a number ends nothing
}

fn runFor(p: *Pace, text: []const u8, wpm: u16, seconds: f64, final: bool) usize {
    const dt: f64 = 1.0 / 60.0;
    var shown: usize = p.pos;
    var clock: f64 = 0;
    while (clock < seconds) : (clock += dt) shown = p.advance(text, wpm, dt, final);
    return shown;
}

test "the pacer types at the chosen words a minute, whatever the length of the words" {
    // ten short words with no punctuation at 300 wpm: 0.2 s a word, 2 s for all ten
    const text = "one two six ten red sky fog cup map end";
    var p: Pace = .{};
    const half = runFor(&p, text, 300, 1.0, true);
    // after one second five words are whole and the sixth has started
    try std.testing.expect(half >= "one two six ten red ".len and half < "one two six ten red sky ".len);
    _ = runFor(&p, text, 300, 1.05, true);
    try std.testing.expectEqual(text.len, p.pos);
    // long words take the same time each: three at 300 wpm are not done after 0.5 s, and are after 0.7 s
    // (0.2 s each, plus 0.06 s held on each of the first two for their length)
    const long = "international organisation responsibilities";
    var q: Pace = .{};
    try std.testing.expect(runFor(&q, long, 300, 0.5, true) < long.len);
    try std.testing.expectEqual(long.len, runFor(&q, long, 300, 0.25, true));
    // twice the speed, half the time
    var slow: Pace = .{};
    var fast: Pace = .{};
    const a = runFor(&slow, text, 150, 1.0, true);
    const b = runFor(&fast, text, 300, 0.5, true);
    try std.testing.expect(@max(a, b) - @min(a, b) <= 2);
}

test "the white space after a word appears with its last letter, and the sentence end is held" {
    const text = "Stop. Go on";
    var p: Pace = .{};
    // 120 wpm: half a second a word. "Stop." is whole at 0.5 s and the space comes with it...
    _ = runFor(&p, text, 120, 0.52, true);
    try std.testing.expectEqual("Stop. ".len, p.pos);
    // ...then it is held 1.2 words (0.6 s) before "Go" starts: nothing moves for the next half second
    _ = runFor(&p, text, 120, 0.5, true);
    try std.testing.expectEqual("Stop. ".len, p.pos);
    // the hold ends, and the first letter of "Go" takes a quarter of a second more
    _ = runFor(&p, text, 120, 0.4, true);
    try std.testing.expect(p.pos > "Stop. ".len);
}

test "markup and bare punctuation take no time" {
    const plain = "alpha beta";
    const marked = "- alpha | --- beta";
    var a: Pace = .{};
    var b: Pace = .{};
    var ta: f64 = 0;
    var tb: f64 = 0;
    const dt: f64 = 1.0 / 60.0;
    while (a.pos < plain.len) : (ta += dt) _ = a.advance(plain, 240, dt, true);
    while (b.pos < marked.len) : (tb += dt) _ = b.advance(marked, 240, dt, true);
    try std.testing.expect(@abs(ta - tb) < dt * 2);
}

test "a live reply waits on the token the model is still writing, and holds it once it is closed" {
    var p: Pace = .{};
    // the wire has "The par" so far: both tokens type out, and the pacer then waits at the end
    _ = runFor(&p, "The par", 300, 2.0, false);
    try std.testing.expectEqual(@as(usize, 7), p.pos);
    try std.testing.expect(!p.done(7) or p.hold <= 0);
    // waiting earned nothing: when the rest of the word lands it is typed, not dumped
    const more = "The parser. Next";
    try std.testing.expectEqual(@as(usize, 7), p.advance(more, 300, 0, false));
    const s = p.advance(more, 300, 1.0 / 60.0, false);
    try std.testing.expect(s < "The parser.".len);
    // it finishes, the space after it comes with it, and the full stop is held before "Next"
    _ = runFor(&p, more, 300, 0.2, false);
    try std.testing.expectEqual("The parser. ".len, p.pos);
    try std.testing.expect(p.hold > 0);
    // a token closed by white space that arrives LATER is held the same way
    var q: Pace = .{};
    _ = runFor(&q, "Done.", 300, 1.0, false);
    try std.testing.expectEqual(@as(usize, 5), q.pos);
    try std.testing.expect(q.hold <= 0);
    _ = q.advance("Done. And", 300, 1.0 / 60.0, false);
    try std.testing.expectEqual(@as(usize, 6), q.pos);
    try std.testing.expect(q.hold > 0.2);
}

test "a committed reply holds its last word one more word's time, then is done" {
    var p: Pace = .{};
    const text = "all good";
    _ = runFor(&p, text, 300, 0.42, true);
    try std.testing.expectEqual(text.len, p.pos);
    try std.testing.expect(!p.done(text.len));
    _ = runFor(&p, text, 300, 0.25, true);
    try std.testing.expect(p.done(text.len));
    // a text that shrinks under the reader never leaves the position past its end
    var q: Pace = .{ .pos = 40 };
    try std.testing.expectEqual(@as(usize, 3), q.advance("abc", 300, 0, true));
    // an empty text is done at once
    var e: Pace = .{};
    try std.testing.expectEqual(@as(usize, 0), e.advance("", 300, 0.1, true));
    try std.testing.expect(e.done(0));
}

test "a slow frame never types a burst" {
    var p: Pace = .{};
    const text = "one two three four five six seven eight nine ten";
    // a ten-second hitch counts as a tenth of a second: at 600 wpm that is one word
    const s = p.advance(text, 600, 10.0, true);
    try std.testing.expect(s <= "one two ".len);
}

test "the anchored word of a line is the last finished one, looking past bare punctuation" {
    const eq = std.testing.expectEqualStrings;
    {
        const l = "The parser stops";
        const r = pick(l, false).?;
        try eq("stops", l[r.start..r.end]);
        const r2 = pick(l, true).?; // "stops" is still being typed
        try eq("parser", l[r2.start..r2.end]);
    }
    {
        const l = "first - then";
        const r = pick(l, true).?; // "then" is being typed, "-" is not a word
        try eq("first", l[r.start..r.end]);
    }
    {
        const l = "done. ";
        const r = pick(l, false).?;
        try eq("done.", l[r.start..r.end]);
    }
    // one word that is still being typed: the anchored word is on an earlier line
    try std.testing.expect(pick("alone", true) == null);
    try std.testing.expect(pick("", false) == null);
    try std.testing.expect(pick("   ", true) == null);
    // nothing readable close enough
    try std.testing.expect(pick("word - - - - x", true) == null);
    try std.testing.expect(pick("| --- |", false) == null);
}

test "a reply carries on where the live view left it" {
    const msg = "The parser stops at the first blank line.";
    // the same bytes: carry on at the same place
    try std.testing.expectEqual(@as(usize, 10), carryOn(msg, 10, "The parser"));
    try std.testing.expectEqual(@as(usize, 16), carryOn(msg, 16, "parser stops"));
    // nothing of the answer had been typed: start at the beginning
    try std.testing.expectEqual(@as(usize, 0), carryOn(msg, 0, ""));
    // the text was reworked in front of the place: found by its last bytes
    try std.testing.expectEqual(@as(usize, 16), carryOn(msg, 30, "parser stops"));
    // not there at all: show everything
    try std.testing.expectEqual(msg.len, carryOn(msg, 12, "something else"));
    try std.testing.expectEqual(@as(usize, 5), carryOn("short", 12, "nothing alike"));
}

/// The least a row being typed shows: up to and including its first character that is not white space, so
/// the row is never drawn with nothing in it. A text of white space alone gives its whole length.
pub fn firstInk(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and isSpace(text[i])) i += 1;
    return i + charLen(text, i);
}

test "a row being typed never shows less than its first character" {
    try std.testing.expectEqual(@as(usize, 1), firstInk("Here is"));
    try std.testing.expectEqual(@as(usize, 5), firstInk("\n\n  Here"));
    try std.testing.expectEqual(@as(usize, 2), firstInk("\xc3\x89t\xc3\xa9")); // a two-byte letter is not cut
    try std.testing.expectEqual(@as(usize, 0), firstInk(""));
    try std.testing.expectEqual(@as(usize, 3), firstInk(" \n\t"));
}

test "the size an anchored word grows to" {
    try std.testing.expectEqual(@as(i32, 19), bigSize(14));
    try std.testing.expectEqual(@as(i32, 30), bigSize(22));
    try std.testing.expectEqual(@as(u16, 120), clampWpm(5));
    try std.testing.expectEqual(@as(u16, 900), clampWpm(5000));
    try std.testing.expectEqual(@as(u16, 260), clampWpm(260));
}
