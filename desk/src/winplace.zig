//! Where the window was left: its position, its size, and whether it filled the monitor. Kept in
//! {data}/.veil-desk/window.json, read before the window opens and written once a move or a resize has settled, so
//! an app that is ended from outside comes back in the place it was seen last. Nothing here touches the window:
//! main.zig hands in what it is now and applies what comes back.

const std = @import("std");

/// The smallest window the layout is made for (main.zig's resize grip and restore hold the same floor).
pub const MIN_W = 760;
pub const MIN_H = 520;
/// The strip a person can grab to move the window. A place where too little of it shows is not used.
const GRAB_H = 34;
const GRAB_W = 160;
/// A change is written once it has stood still this long.
const SETTLE_S: f64 = 0.8;
const FILE_MAX = 512;

pub const Rect = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

/// `rect` is the window at its own size: while it fills the monitor (`max`), the place it goes back to.
pub const Place = struct { rect: Rect = .{}, max: bool = false };

/// What the file says, or null when it is not a window's place.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) ?Place {
    const Wire = struct { x: i32, y: i32, w: i32, h: i32, max: bool = false };
    const p = std.json.parseFromSlice(Wire, gpa, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer p.deinit();
    const v = p.value;
    const far = 1 << 20; // no desktop reaches this; past it the sums below could overflow
    if (v.w < 1 or v.h < 1 or v.w > far or v.h > far or v.x < -far or v.x > far or v.y < -far or v.y > far) return null;
    return .{ .rect = .{ .x = v.x, .y = v.y, .w = v.w, .h = v.h }, .max = v.max };
}

pub fn json(buf: []u8, p: Place) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{{\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d},\"max\":{}}}\n", .{ p.rect.x, p.rect.y, p.rect.w, p.rect.h, p.max }) catch null;
}

fn overlap(a0: i32, a1: i32, b0: i32, b1: i32) i64 {
    return @max(0, @as(i64, @min(a1, b1)) - @max(a0, b0));
}

/// The monitor that shows the most of `r`, or null when none shows any of it.
pub fn monitorOf(r: Rect, monitors: []const Rect) ?usize {
    var best: ?usize = null;
    var most: i64 = 0;
    for (monitors, 0..) |m, i| {
        const area = overlap(r.x, r.x + r.w, m.x, m.x + m.w) * overlap(r.y, r.y + r.h, m.y, m.y + m.h);
        if (area > most) {
            most = area;
            best = i;
        }
    }
    return best;
}

/// `r` as it can be opened on the monitors there are now. A window whose title bar can be reached stays exactly where
/// it was. One left on a monitor that is gone, or under the edge of one, is brought onto a monitor whole. Without
/// `at_saved` only the size counts, and it opens in the middle of the first monitor.
pub fn fit(size: Rect, at_saved: bool, monitors: []const Rect) Rect {
    var r = size;
    r.w = @max(MIN_W, r.w);
    r.h = @max(MIN_H, r.h);
    if (monitors.len == 0) return r;
    if (at_saved) for (monitors) |m| {
        const across = overlap(r.x, r.x + r.w, m.x, m.x + m.w);
        const down = overlap(r.y, r.y + GRAB_H, m.y, m.y + m.h);
        if (across < GRAB_W or down < GRAB_H) continue;
        // Reachable. It may lie across several monitors, but never past all of them.
        var right = m.x + m.w;
        var bottom = m.y + m.h;
        for (monitors) |o| {
            right = @max(right, o.x + o.w);
            bottom = @max(bottom, o.y + o.h);
        }
        r.w = @max(MIN_W, @min(r.w, right - @min(r.x, m.x)));
        r.h = @max(MIN_H, @min(r.h, bottom - r.y));
        return r;
    };
    const seen = if (at_saved) monitorOf(r, monitors) else null;
    const m = monitors[seen orelse 0];
    r.w = @max(MIN_W, @min(r.w, m.w));
    r.h = @max(MIN_H, @min(r.h, m.h));
    if (seen != null) {
        r.x = @max(m.x, @min(r.x, m.x + m.w - r.w));
        r.y = @max(m.y, @min(r.y, m.y + m.h - r.h));
    } else {
        r.x = m.x + @max(0, @divTrunc(m.w - r.w, 2));
        r.y = m.y + @max(0, @divTrunc(m.h - r.h, 2));
    }
    return r;
}

/// Decides when the place is written: once, after a change has settled. Reading or writing the file is the caller's.
pub const Keeper = struct {
    saved: Place = .{},
    seen: Place = .{},
    since: f64 = 0,

    pub fn due(k: *Keeper, now: Place, at_s: f64) bool {
        if (!std.meta.eql(now, k.seen)) {
            k.seen = now;
            k.since = at_s;
        }
        return !std.meta.eql(k.seen, k.saved) and at_s - k.since >= SETTLE_S;
    }
};

fn path(buf: []u8, data: []const u8, tail: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.veil-desk{s}", .{ data, tail }) catch null;
}

pub fn load(gpa: std.mem.Allocator, io: std.Io, data: []const u8) ?Place {
    var pb: [700]u8 = undefined;
    const p = path(&pb, data, "/window.json") orelse return null;
    const got = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(FILE_MAX)) catch return null;
    defer gpa.free(got);
    return parse(gpa, got);
}

pub fn save(io: std.Io, data: []const u8, p: Place) void {
    var pb: [700]u8 = undefined;
    var tb: [160]u8 = undefined;
    const body = json(&tb, p) orelse return;
    if (path(&pb, data, "")) |dir| _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, .default_dir) catch {};
    const file = path(&pb, data, "/window.json") orelse return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = body }) catch {};
}

// ---- tests ---------------------------------------------------------------------------------------------

const one = [_]Rect{.{ .x = 0, .y = 0, .w = 1920, .h = 1080 }};
const two = [_]Rect{ .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .{ .x = -2560, .y = -200, .w = 2560, .h = 1440 } };

test "a window comes back exactly where it was left" {
    for ([_]Rect{
        .{ .x = 40, .y = 60, .w = 1220, .h = 820 },
        .{ .x = 0, .y = 0, .w = 1920, .h = 1080 },
        .{ .x = 1500, .y = 300, .w = 900, .h = 700 }, // partly past the right edge: its title bar still shows
        .{ .x = -400, .y = 20, .w = 1000, .h = 700 },
    }) |r| try std.testing.expectEqual(r, fit(r, true, &one));
    // on the second monitor, whose coordinates are negative, and across both
    for ([_]Rect{ .{ .x = -2400, .y = -150, .w = 1400, .h = 900 }, .{ .x = -600, .y = 100, .w = 1400, .h = 800 } }) |r|
        try std.testing.expectEqual(r, fit(r, true, &two));
}

test "a window nobody could reach is brought back onto a monitor" {
    // the second monitor was unplugged: the middle of the one that is left
    try std.testing.expectEqual(Rect{ .x = 350, .y = 130, .w = 1220, .h = 820 }, fit(.{ .x = -2400, .y = -150, .w = 1220, .h = 820 }, true, &one));
    // Windows parks a minimized window here
    try std.testing.expectEqual(Rect{ .x = 350, .y = 130, .w = 1220, .h = 820 }, fit(.{ .x = -32000, .y = -32000, .w = 1220, .h = 820 }, true, &one));
    // the title bar above the top, below the bottom, or all but gone at the side
    try std.testing.expectEqual(Rect{ .x = 200, .y = 0, .w = 1220, .h = 820 }, fit(.{ .x = 200, .y = -400, .w = 1220, .h = 820 }, true, &one));
    try std.testing.expectEqual(Rect{ .x = 200, .y = 260, .w = 1220, .h = 820 }, fit(.{ .x = 200, .y = 1060, .w = 1220, .h = 820 }, true, &one));
    try std.testing.expectEqual(Rect{ .x = 700, .y = 100, .w = 1220, .h = 820 }, fit(.{ .x = 1880, .y = 100, .w = 1220, .h = 820 }, true, &one));
}

test "a window is never larger than the desktop nor smaller than its layout" {
    const small = [_]Rect{.{ .x = 0, .y = 0, .w = 1366, .h = 768 }};
    // the first start on a laptop: the default is taller than the screen
    try std.testing.expectEqual(Rect{ .x = 73, .y = 0, .w = 1220, .h = 768 }, fit(.{ .w = 1220, .h = 820 }, false, &small));
    // left large on a big monitor, opened on a small one
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1366, .h = 768 }, fit(.{ .x = 0, .y = 0, .w = 2500, .h = 1400 }, true, &small));
    try std.testing.expectEqual(Rect{ .x = 100, .y = 100, .w = MIN_W, .h = MIN_H }, fit(.{ .x = 100, .y = 100, .w = 20, .h = 20 }, true, &one));
    // with no monitor to measure against, the size is all that can be kept
    try std.testing.expectEqual(Rect{ .x = 5, .y = 6, .w = 900, .h = 700 }, fit(.{ .x = 5, .y = 6, .w = 900, .h = 700 }, true, &.{}));
}

test "the monitor a full window goes back to is the one it was on" {
    try std.testing.expectEqual(@as(?usize, 1), monitorOf(.{ .x = -2400, .y = -150, .w = 1400, .h = 900 }, &two));
    try std.testing.expectEqual(@as(?usize, 0), monitorOf(.{ .x = -100, .y = 100, .w = 1400, .h = 800 }, &two));
    try std.testing.expectEqual(@as(?usize, null), monitorOf(.{ .x = 9000, .y = 0, .w = 800, .h = 600 }, &two));
}

test "the file reads back as it was written, and anything else is not a place" {
    const a = std.testing.allocator;
    var b: [160]u8 = undefined;
    for ([_]Place{ .{ .rect = .{ .x = -2400, .y = -150, .w = 1400, .h = 900 }, .max = true }, .{ .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 } } }) |p|
        try std.testing.expectEqual(p, parse(a, json(&b, p).?).?);
    for ([_][]const u8{ "", "{}", "null", "[1,2]", "{\"x\":1,\"y\":2,\"w\":0,\"h\":4}", "{\"x\":1,\"y\":2,\"w\":9000000,\"h\":4}", "{\"x\":99999999999,\"y\":2,\"w\":3,\"h\":4}", "{\"x\":\"a\",\"y\":2,\"w\":3,\"h\":4}" }) |bad|
        try std.testing.expect(parse(a, bad) == null);
}

test "a drag is written once, after it has stopped" {
    var k = Keeper{ .saved = .{ .rect = .{ .w = 1220, .h = 820 } }, .seen = .{ .rect = .{ .w = 1220, .h = 820 } } };
    try std.testing.expect(!k.due(k.saved, 10)); // nothing moved
    var at: f64 = 10;
    var p = k.saved;
    for (0..60) |_| { // a second of dragging
        at += 1.0 / 60.0;
        p.rect.x += 5;
        try std.testing.expect(!k.due(p, at));
    }
    try std.testing.expect(!k.due(p, at + 0.5));
    try std.testing.expect(k.due(p, at + 0.9));
    k.saved = p;
    try std.testing.expect(!k.due(p, at + 5));
}

test "the place is kept in the data folder and read from it" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = "zig-winplace-tmp";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.testing.expect(load(a, io, root) == null);
    const p = Place{ .rect = .{ .x = 12, .y = 34, .w = 1000, .h = 700 }, .max = true };
    save(io, root, p); // the folder is not there yet on a first start
    try std.testing.expectEqual(p, load(a, io, root).?);
}
