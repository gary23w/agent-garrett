//! splash.zig — the agent that draws itself in a terminal.
//!
//! The picture (agent_light.b64: 105 x 120 brightness samples of the side-profile icon, zlib then base64)
//! and the way it is drawn (dithered dots in twelve greens, a light that sweeps across once) are the first-run
//! intro of the f*ck_data_brokers command line tool, src/fuck_data_brokers/intro.py, carried over value for
//! value. That tool is MIT licensed, Copyright (c) 2026 The fuck_data_brokers contributors.
//!
//! Where it shows:
//!   `garrett splash`      the picture comes up and stays. Piped or redirected: one still frame, no colour.
//!   the first command     once for a data folder, before a command a person types by hand (firstRun), the
//!                         way the tool above does it: it comes up, the light passes, and it clears again.
//!
//! What a terminal can show is asked, never assumed: no escape codes without a terminal, with TERM=dumb or
//! with NO_COLOR; plain ASCII marks where the locale is not UTF-8 or on the Linux console, whose fonts lack
//! the round dots; 24-bit colour only where COLORTERM says so, else the 256-colour cube, else plain green.

const std = @import("std");
const builtin = @import("builtin");
const bu = @import("../worker/browser/util.zig"); // sleepMs: the CLI's main thread never sleeps through Io

pub const WIDTH = 105;
pub const HEIGHT = 120;
const LIGHT_B64 = @embedFile("agent_light.b64");
/// The picture is drawn at most this large: one character for each sample across, one for two down.
const MAX_COLS = WIDTH;
const MAX_ROWS = 60;
const MOST_LINES = 40;

pub const FRAMES = 36;
/// The frame at which the picture is fully lit and the passing light has left it.
pub const LIT = 27;
const FRAME_MS = 80;

const GREENS = [12][3]u8{
    .{ 0x12, 0x24, 0x18 }, .{ 0x1a, 0x34, 0x21 }, .{ 0x22, 0x45, 0x2b }, .{ 0x30, 0x5a, 0x37 },
    .{ 0x40, 0x6e, 0x43 }, .{ 0x51, 0x83, 0x4e }, .{ 0x65, 0x96, 0x5c }, .{ 0x7b, 0xa9, 0x6c },
    .{ 0x92, 0xbb, 0x7e }, .{ 0xaa, 0xcc, 0x93 }, .{ 0xc2, 0xdf, 0xa9 }, .{ 0xde, 0xf3, 0xc8 },
};
const BAYER = [16]f64{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
const COVERAGE = [4]f64{ 0, 0.3, 0.6, 1 };
const DOTS = [4][]const u8{ " ", "\u{b7}", "\u{2022}", "\u{25cf}" };
const MARKS = [4][]const u8{ " ", ".", "o", "@" };

/// How much colour the terminal takes.
pub const Ink = enum { none, basic, cube, full };
pub const Look = struct { ink: Ink = .none, dots: bool = true };

/// The brightness samples, WIDTH across and HEIGHT down. False when the embedded picture does not unpack.
pub fn light(gpa: std.mem.Allocator, into: *[WIDTH * HEIGHT]u8) bool {
    const decoder = std.base64.standard.decoderWithIgnore("\r\n");
    const packed_max = decoder.calcSizeUpperBound(LIGHT_B64.len);
    const packed_buf = gpa.alloc(u8, packed_max) catch return false;
    defer gpa.free(packed_buf);
    const n = decoder.decode(packed_buf, LIGHT_B64) catch return false;
    const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return false;
    defer gpa.free(window);
    var in: std.Io.Reader = .fixed(packed_buf[0..n]);
    var unpack: std.compress.flate.Decompress = .init(&in, .zlib, window);
    unpack.reader.readSliceAll(into) catch return false;
    return true;
}

/// Python's round(): a half goes to the even neighbour. The picture's sizes and inks were chosen with it.
fn roundHalfEven(x: f64) f64 {
    const down = @floor(x);
    const rest = x - down;
    if (rest < 0.5) return down;
    if (rest > 0.5) return down + 1;
    return if (@mod(down, 2) == 0) down else down + 1;
}

pub const Size = struct { cols: usize, rows: usize };

/// The picture's size in a terminal of `columns` by `lines`: never wider than the terminal, never taller than
/// MOST_LINES, and its shape kept.
pub fn fit(columns: usize, lines: usize) Size {
    const across = @as(f64, @floatFromInt(@max(1, columns -| 1))) / WIDTH;
    const down = @as(f64, @floatFromInt(@min(MOST_LINES, lines))) / MAX_ROWS;
    const scale = @min(1.0, across, down);
    return .{
        .cols = @intFromFloat(std.math.clamp(roundHalfEven(WIDTH * scale), 1, MAX_COLS)),
        .rows = @intFromFloat(std.math.clamp(roundHalfEven(MAX_ROWS * scale), 1, MAX_ROWS)),
    };
}

/// One brightness, 0 to 1, for each character of a picture `size` large: the mean of the samples under it,
/// pulled toward their brightest so thin lines survive being made small.
pub fn cells(samples: *const [WIDTH * HEIGHT]u8, size: Size, into: []f64) []f64 {
    var y: usize = 0;
    while (y < size.rows) : (y += 1) {
        var x: usize = 0;
        while (x < size.cols) : (x += 1) {
            var sum: usize = 0;
            var most: u8 = 0;
            var count: usize = 0;
            var sy = y * HEIGHT / size.rows;
            while (sy < (y + 1) * HEIGHT / size.rows) : (sy += 1) {
                var sx = x * WIDTH / size.cols;
                while (sx < (x + 1) * WIDTH / size.cols) : (sx += 1) {
                    const v = samples[sy * WIDTH + sx];
                    sum += v;
                    most = @max(most, v);
                    count += 1;
                }
            }
            const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(@max(1, count)));
            into[y * size.cols + x] = roundHalfEven(mean + 0.45 * (@as(f64, @floatFromInt(most)) - mean)) / 255;
        }
    }
    return into[0 .. size.cols * size.rows];
}

/// The nearest step of the 256-colour cube's six levels.
fn cubeStep(v: u8) u8 {
    const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
    var best: u8 = 0;
    for (levels, 0..) |level, i| {
        if (@abs(@as(i16, level) - v) < @abs(@as(i16, levels[best]) - v)) best = @intCast(i);
    }
    return best;
}

fn putInk(w: *std.Io.Writer, ink: Ink, shade: usize) !void {
    const rgb = GREENS[shade];
    switch (ink) {
        .none => {},
        .basic => try w.writeAll(if (shade >= 8) "\x1b[1;32m" else if (shade >= 4) "\x1b[0;32m" else "\x1b[2;32m"),
        .cube => try w.print("\x1b[38;5;{d}m", .{@as(u16, 16) + 36 * @as(u16, cubeStep(rgb[0])) + 6 * @as(u16, cubeStep(rgb[1])) + cubeStep(rgb[2])}),
        .full => try w.print("\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] }),
    }
}

/// One frame of the picture as text: `size.rows` lines, no newline after the last. `moving` is the animation
/// (it comes up over the first frames, a light passes, it goes down over the last); without it the picture
/// is simply lit.
pub fn frame(w: *std.Io.Writer, lit: []const f64, size: Size, number: usize, look: Look, moving: bool) !void {
    const f: f64 = @floatFromInt(number);
    var fade: f64 = if (moving) @min(1.0, f / 8, (35 - f) / 8) else 1;
    fade = fade * fade * (3 - 2 * fade);
    const cols: f64 = @floatFromInt(size.cols);
    const rows: f64 = @floatFromInt(size.rows);
    const marks = if (look.dots) DOTS else MARKS;
    var last: ?usize = null;
    var y: usize = 0;
    while (y < size.rows) : (y += 1) {
        if (y > 0) try w.writeByte('\n');
        var x: usize = 0;
        while (x < size.cols) : (x += 1) {
            const distance = (@as(f64, @floatFromInt(x)) / cols + 0.22 * @as(f64, @floatFromInt(y)) / rows - ((f - 8) / 19 * 1.8 - 0.4)) / 0.10;
            const peak = @min(1.0, lit[y * size.cols + x] * (1 + 0.42 * @exp(-distance * distance)));
            const level = fade * 0.95 * std.math.pow(f64, peak, 0.85);
            const step: usize = @intFromFloat(std.math.clamp(@floor(level * 3 + BAYER[y % 4 * 4 + x % 4] / 16 + 0.03), 0, 3));
            if (look.ink != .none and step > 0) {
                const gain = @min(1.0, (level + 0.06) / COVERAGE[step]);
                const shade: usize = @intFromFloat(std.math.clamp(roundHalfEven(11 * @sqrt(peak) * (0.3 + 0.7 * gain)), 0, 11));
                if (last == null or last.? != shade) {
                    try putInk(w, look.ink, shade);
                    last = shade;
                }
            }
            try w.writeAll(marks[step]);
        }
    }
}

// ------------------------------------------------------------------------------ the terminal

const K = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetStdHandle(n: u32) callconv(.c) ?*anyopaque;
    extern "kernel32" fn GetConsoleScreenBufferInfo(h: *anyopaque, info: *CSBI) callconv(.c) i32;
    const CSBI = extern struct { size: [2]i16, cursor: [2]i16, attrs: u16, win: [4]i16, max: [2]i16 };
    const STDOUT: u32 = 0xFFFFFFF5;
} else struct {};

/// Columns and lines of the terminal on stdout; 80 by 24 when it cannot be asked.
pub fn terminalSize() Size {
    if (builtin.os.tag == .windows) {
        if (K.GetStdHandle(K.STDOUT)) |h| {
            var info: K.CSBI = undefined;
            if (K.GetConsoleScreenBufferInfo(h, &info) != 0) {
                const w: i32 = @as(i32, info.win[2]) - info.win[0] + 1;
                const hh: i32 = @as(i32, info.win[3]) - info.win[1] + 1;
                if (w > 0 and hh > 0) return .{ .cols = @intCast(w), .rows = @intCast(hh) };
            }
        }
    } else {
        var ws: std.posix.winsize = undefined;
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.ioctl(std.posix.STDOUT_FILENO, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws))
        else
            @as(usize, @bitCast(@as(isize, std.c.ioctl(std.posix.STDOUT_FILENO, std.c.T.IOCGWINSZ, @intFromPtr(&ws)))));
        if (rc == 0 and ws.col > 0 and ws.row > 0) return .{ .cols = ws.col, .rows = ws.row };
    }
    return .{ .cols = 80, .rows = 24 };
}

fn has(text: ?[]const u8, word: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(text orelse return false, word) != null;
}

/// What the environment says the terminal shows. `escapes`: stdout is a terminal that takes escape codes.
/// Pure, so the choices can be tested: the caller says what the system is.
pub fn lookOf(environ: *const std.process.Environ.Map, escapes: bool, os: std.Target.Os.Tag) Look {
    const term = environ.get("TERM");
    const console = term != null and std.mem.eql(u8, term.?, "linux");
    // The first of these that is set decides the character set, as it does for every program.
    const locale = for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        if (environ.get(name)) |v| if (v.len > 0) break v;
    } else "";
    const utf8 = os == .windows or os == .macos or has(locale, "utf-8") or has(locale, "utf8");
    var look: Look = .{ .dots = utf8 and !console };
    if (!escapes or environ.get("NO_COLOR") != null or (term != null and std.mem.eql(u8, term.?, "dumb"))) return look;
    const colorterm = environ.get("COLORTERM");
    look.ink = if (has(colorterm, "truecolor") or has(colorterm, "24bit") or os == .windows)
        .full
    else if (has(term, "256color"))
        .cube
    else
        .basic;
    return look;
}

pub const Mode = enum {
    /// It comes up, the light passes, and it stays on the screen.
    stay,
    /// It comes up, the light passes, it goes down, and its lines are given back to what prints next.
    pass,
};

/// Draw the agent on stdout through `w`, the one writer the command line prints with. On a terminal it moves;
/// anywhere else (a pipe, a file, TERM=dumb, NO_COLOR) it is one still frame. Returns false when nothing was
/// drawn.
pub fn play(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, w: *std.Io.Writer, mode: Mode) bool {
    const stdout = std.Io.File.stdout();
    const terminal = stdout.isTty(io) catch false;
    var escapes = terminal;
    if (terminal and builtin.os.tag == .windows) {
        stdout.enableAnsiEscapeCodes(io) catch {
            escapes = false;
        };
    }
    const look = lookOf(environ, escapes, builtin.os.tag);
    const samples = gpa.create([WIDTH * HEIGHT]u8) catch return false;
    defer gpa.destroy(samples);
    if (!light(gpa, samples)) return false;
    const term = if (terminal) terminalSize() else Size{ .cols = 80, .rows = 24 };
    const size = fit(term.cols, term.rows);
    const lit_buf = gpa.alloc(f64, MAX_COLS * MAX_ROWS) catch return false;
    defer gpa.free(lit_buf);
    const lit = cells(samples, size, lit_buf);

    const moving = look.ink != .none;
    if (!moving) {
        frame(w, lit, size, 0, look, false) catch return false;
        w.writeByte('\n') catch return false;
        w.flush() catch {};
        return true;
    }
    const last: usize = if (mode == .stay) LIT else FRAMES - 1;
    var number: usize = 0;
    while (number <= last) : (number += 1) {
        // Each frame is written over the one before: up to the picture's first line, then the whole of it.
        // Colour ends with the frame, so a command interrupted between two frames leaves the terminal as it was.
        if (number > 0) {
            if (size.rows > 1) w.print("\x1b[{d}A", .{size.rows - 1}) catch return false;
            w.writeByte('\r') catch return false;
        }
        frame(w, lit, size, number, look, true) catch return false;
        w.writeAll("\x1b[0m") catch return false;
        w.flush() catch return false;
        if (number < last) bu.sleepMs(FRAME_MS);
    }
    if (mode == .stay) {
        w.writeByte('\n') catch {};
    } else {
        if (size.rows > 1) w.print("\x1b[{d}A", .{size.rows - 1}) catch {};
        w.writeByte('\r') catch {};
    }
    w.flush() catch {};
    return true;
}

/// The file whose presence says the agent has been shown for this data folder.
const SEEN = ".cli-splash";

/// Commands a person types by hand and waits on. The first one in a data folder is where the agent shows.
pub fn greets(sub: []const u8) bool {
    for ([_][]const u8{ "help", "--help", "-h", "chat", "doctor", "health", "configure", "--configure", "sentinel", "login", "home", "loop", "loops" }) |v| {
        if (std.mem.eql(u8, sub, v)) return true;
    }
    return false;
}

/// Once for a data folder: the agent passes before the first command a person types at a terminal. Never
/// when either end is not a terminal, when GARRETT_NO_SPLASH is set, or when the folder cannot keep the note
/// that it was shown (it would then show every time).
pub fn firstRun(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, data: []const u8, sub: []const u8, w: *std.Io.Writer) void {
    if (!greets(sub) or environ.get("GARRETT_NO_SPLASH") != null) return;
    if (!(std.Io.File.stdout().isTty(io) catch false) or !(std.Io.File.stdin().isTty(io) catch false)) return;
    if (!noteSeen(io, data)) return;
    _ = play(gpa, io, environ, w, .pass);
}

/// Keep the note that the agent was shown for this data folder. True when this call wrote it: it was not there
/// before. `garrett splash` on a terminal keeps it too, so an installer that ends on the agent is the one showing.
pub fn noteSeen(io: std.Io, data: []const u8) bool {
    var pb: [700]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/" ++ SEEN, .{data}) catch return false;
    const note = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch return false;
    note.close(io);
    return true;
}

// ------------------------------------------------------------------------------ tests

const tt = std.testing;

fn sha(text: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn frameText(a: std.mem.Allocator, columns: usize, lines: usize, number: usize, look: Look, moving: bool) ![]u8 {
    const samples = try a.create([WIDTH * HEIGHT]u8);
    try tt.expect(light(a, samples));
    const size = fit(columns, lines);
    const lit = cells(samples, size, try a.alloc(f64, MAX_COLS * MAX_ROWS));
    var out: std.Io.Writer.Allocating = .init(a);
    try frame(&out.writer, lit, size, number, look, moving);
    return out.written();
}

test "the embedded picture unpacks to the samples the intro it came from draws" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const samples = try arena.allocator().create([WIDTH * HEIGHT]u8);
    try tt.expect(light(arena.allocator(), samples));
    try tt.expectEqualStrings("a2a1d24639d1a90369b63a5a2068e677628d1e8093d53a0d2d2faac3c08b3d1c", &sha(samples));
}

test "the picture keeps its shape, fits the terminal, and is never taller than forty lines" {
    try tt.expectEqual(Size{ .cols = 42, .rows = 24 }, fit(80, 24));
    try tt.expectEqual(Size{ .cols = 70, .rows = 40 }, fit(200, 60));
    try tt.expectEqual(Size{ .cols = 52, .rows = 30 }, fit(120, 30));
    try tt.expectEqual(Size{ .cols = 18, .rows = 10 }, fit(20, 10));
    try tt.expectEqual(Size{ .cols = 70, .rows = 40 }, fit(1000, 1000));
    try tt.expectEqual(Size{ .cols = 1, .rows = 1 }, fit(0, 0));
}

test "every frame is the one the intro it came from draws, character for character" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const still: Look = .{};
    const full: Look = .{ .ink = .full };
    // Columns, lines, frame, look, moving, and the SHA-256 of that frame as intro.py's arithmetic gives it.
    try tt.expectEqualStrings("ce2594c4d06756cf51e189d3336646dfaea8b0e0ad7a10def50861a44103f854", &sha(try frameText(a, 80, 24, 0, still, false)));
    try tt.expectEqualStrings("7a8114968e689b632b80a58488a14c2c03e75f2b55976004949113be7ee58967", &sha(try frameText(a, 200, 60, 0, still, false)));
    try tt.expectEqualStrings("a1b8a94a3e40626651b16d84e750d9b54f1f51b8a76634c90ec4363fcf83eb83", &sha(try frameText(a, 120, 30, 0, still, false)));
    try tt.expectEqualStrings("e87a57442767775e07ac953b44bd58aef1c0941f0f331f1c407ef796ea908acf", &sha(try frameText(a, 20, 10, 0, still, false)));
    try tt.expectEqualStrings("f5af6ba69ed205589984d6b5504aff124b6899bf4866624ce09667225c4e8f20", &sha(try frameText(a, 80, 24, 3, full, true)));
    try tt.expectEqualStrings("f2e3cbdf827abddb68df0d49424f1d558d9ee1950d0f5bddcaccd5f94b07f7b9", &sha(try frameText(a, 80, 24, 12, full, true)));
    try tt.expectEqualStrings("c65726d7cdb616bb8162c481a2968110f78ca0f72098b6f50f269d025bb27f94", &sha(try frameText(a, 200, 60, 20, full, true)));
    try tt.expectEqualStrings("294b19ada940fdd9a406c57ec6934ff52f833c446f6cf5f5e1770f637898bc0e", &sha(try frameText(a, 80, 24, 35, full, true)));
    // The frame the picture stays on is the picture simply lit: the light has left it.
    try tt.expectEqualStrings(try frameText(a, 80, 24, 12, full, true), try frameText(a, 80, 24, LIT, full, true));
}

test "a frame holds only what its look allows" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try frameText(a, 80, 24, 0, .{ .dots = false }, false);
    for (plain) |c| try tt.expect(c == ' ' or c == '.' or c == 'o' or c == '@' or c == '\n');
    try tt.expectEqual(@as(usize, 23), std.mem.count(u8, plain, "\n"));
    try tt.expect(std.mem.indexOfScalar(u8, try frameText(a, 80, 24, 0, .{}, false), 0x1b) == null);
    const cube = try frameText(a, 80, 24, LIT, .{ .ink = .cube }, true);
    try tt.expect(std.mem.indexOf(u8, cube, "\x1b[38;5;") != null and std.mem.indexOf(u8, cube, "\x1b[38;2;") == null);
    const basic = try frameText(a, 80, 24, LIT, .{ .ink = .basic }, true);
    try tt.expect(std.mem.indexOf(u8, basic, "32m") != null and std.mem.indexOf(u8, basic, "\x1b[38;") == null);
    // The last frame of the passing picture is empty: its lines go back to what prints next.
    for (try frameText(a, 80, 24, FRAMES - 1, .{ .ink = .full }, true)) |c| try tt.expect(c == ' ' or c == '\n');
}

test "the look follows the terminal: no escapes without one, ASCII without UTF-8, the colours it names" {
    var env = std.process.Environ.Map.init(tt.allocator);
    defer env.deinit();
    try tt.expectEqual(Look{ .ink = .none, .dots = false }, lookOf(&env, false, .linux));
    try tt.expectEqual(Look{ .ink = .basic, .dots = false }, lookOf(&env, true, .linux));
    try env.put("LANG", "en_US.UTF-8");
    try env.put("TERM", "xterm-256color");
    try tt.expectEqual(Look{ .ink = .cube, .dots = true }, lookOf(&env, true, .linux));
    try tt.expectEqual(Look{ .ink = .none, .dots = true }, lookOf(&env, false, .linux));
    try env.put("COLORTERM", "truecolor");
    try tt.expectEqual(Look{ .ink = .full, .dots = true }, lookOf(&env, true, .linux));
    try env.put("NO_COLOR", "1");
    try tt.expectEqual(Look{ .ink = .none, .dots = true }, lookOf(&env, true, .linux));
    _ = env.orderedRemove("NO_COLOR");
    try env.put("LC_ALL", "C");
    try tt.expectEqual(Look{ .ink = .full, .dots = false }, lookOf(&env, true, .linux));
    _ = env.orderedRemove("LC_ALL");
    try env.put("TERM", "linux");
    _ = env.orderedRemove("COLORTERM");
    try tt.expectEqual(Look{ .ink = .basic, .dots = false }, lookOf(&env, true, .linux));
    try env.put("TERM", "dumb");
    try tt.expectEqual(Look{ .ink = .none, .dots = true }, lookOf(&env, true, .linux));
    var bare = std.process.Environ.Map.init(tt.allocator);
    defer bare.deinit();
    try tt.expectEqual(Look{ .ink = .full, .dots = true }, lookOf(&bare, true, .windows));
    try tt.expectEqual(Look{ .ink = .basic, .dots = true }, lookOf(&bare, true, .macos));
}

test "the agent greets before commands a person types, never before the ones programs run" {
    for ([_][]const u8{ "help", "chat", "doctor", "sentinel", "login", "configure" }) |v| try tt.expect(greets(v));
    for ([_][]const u8{ "exec-tool", "sync-read", "sync-manifest", "version", "--version", "list", "cast", "temporary", "splash", "" }) |v| try tt.expect(!greets(v));
}
