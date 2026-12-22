//! storm.zig: the 3D matrix rain behind the desktop's pages, the same scene as Agent Garrett's site
//! (web/public/digital-storm.js). The camera, stream counts, speeds, sizes and fades are that file's values.
//!
//! The site draws it with instanced shaders. Here each character is projected on the CPU and drawn as one
//! textured quad from a single atlas, so it goes through raylib's ordinary batch and needs no shader support.
//!
//! It never runs behind the chat, holds still while the window is not focused (the frame loop drops to 6 fps
//! there), and is not drawn at all when Windows has animation effects turned off.

const std = @import("std");
const builtin = @import("builtin");
const rl = @import("raylib");
const t = @import("theme.zig");
const assets = @import("assets.zig");

const STREAMS = 280;
const SEGMENTS = 24;
const DROPS = 1200;
const CELL = 64; // one atlas cell, 16 x 4 of them
const GLYPHS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789{}[]<>/+=:;?!$#%&*@_|~^.-()01";

const HALF_FOV_TAN: f32 = 0.4452287; // tan(24 deg), half of the 48 degree camera
const CAM_Y: f32 = 1;
const CAM_Z: f32 = 26;
const LOOK_LEN: f32 = 31.016125; // |(0,1,26) - (0,0,-5)|

const Stream = struct { x: f32, z: f32, speed: f32, phase: f32, size: f32, len: f32, seeds: [SEGMENTS]f32 };
const Drop = struct { x: f32, z: f32, speed: f32, phase: f32, len: f32, alpha: f32 };
const Vec3 = struct { x: f32, y: f32, z: f32 };
const BOLT_POINTS = 25;

var streams: [STREAMS]Stream = undefined;
var drops: [DROPS]Drop = undefined;
var seeded = false;
var atlas: ?rl.Texture2D = null;
var atlas_tried = false;
var allowed: ?bool = null;
var time: f32 = 12;
var prng: std.Random.DefaultPrng = .init(0x6761727265747421);
var bolt: [BOLT_POINTS]Vec3 = undefined;
var last_strike: f32 = -100;
var next_strike: f32 = 18;

/// Where the page's text is, which decides where the rain is dimmed: a centred column this wide, or everywhere.
pub const Shade = union(enum) { column: i32, page };

fn range(lo: f32, hi: f32) f32 {
    return lo + prng.random().float(f32) * (hi - lo);
}

/// x is stored in units of the view's half width at that depth, so a resized window stays evenly covered.
fn seed() void {
    for (&streams) |*s| {
        s.* = .{ .x = range(-1.15, 1.15), .z = range(-36, 14), .speed = range(2.4, 6.5), .phase = range(0, 42), .size = range(0.28, 0.52), .len = range(12, SEGMENTS), .seeds = undefined };
        for (&s.seeds) |*v| v.* = range(0, 999);
    }
    for (&drops) |*d| d.* = .{ .x = range(-1.2, 1.2), .z = range(-42, 15), .speed = range(9, 17), .phase = range(0, 40), .len = range(0.13, 0.65), .alpha = range(0.1, 0.6) };
    seeded = true;
}

fn animationsOn() bool {
    if (builtin.os.tag != .windows) return true;
    const user32 = struct {
        extern "user32" fn SystemParametersInfoW(action: u32, param: u32, out: *i32, ini: u32) callconv(.winapi) i32;
    };
    var on: i32 = 1;
    if (user32.SystemParametersInfoW(0x1042, 0, &on, 0) == 0) return true; // SPI_GETCLIENTAREAANIMATION
    return on != 0;
}

fn ensureAtlas() ?rl.Texture2D {
    if (atlas_tried) return atlas;
    atlas_tried = true;
    const font = assets.plainFont(.mono_bold, 43) orelse return null;
    defer rl.unloadFont(font);
    var img = rl.genImageColor(CELL * 16, CELL * 4, .{ .r = 255, .g = 255, .b = 255, .a = 0 });
    defer rl.unloadImage(img);
    for (0..CELL) |i| {
        const c = [2:0]u8{ GLYPHS[i], 0 };
        const w = rl.measureTextEx(font, c[0..1 :0], 43, 0).x;
        const at = rl.Vector2{ .x = @as(f32, @floatFromInt(i % 16 * CELL)) + (CELL - w) / 2, .y = @floatFromInt(i / 16 * CELL + 10) };
        rl.imageDrawTextEx(&img, font, c[0..1 :0], at, 43, 0, rl.Color.white);
    }
    var tex = rl.loadTextureFromImage(img) catch return null;
    rl.genTextureMipmaps(&tex);
    rl.setTextureFilter(tex, .trilinear);
    atlas = tex;
    return tex;
}

pub fn deinit() void {
    if (atlas) |tex| rl.unloadTexture(tex);
    atlas = null;
    atlas_tried = false;
}

fn fract(v: f32) f32 {
    return v - @floor(v);
}
fn hash(n: f32) f32 {
    return fract(@sin(n) * 43758.5453);
}

const Projected = struct { x: f32, y: f32, k: f32 };

/// World point to window pixels. `k` is pixels per world unit at that depth; null behind the camera.
fn project(p: Vec3, r: t.Rect) ?Projected {
    const dy = p.y - CAM_Y;
    const dz = p.z - CAM_Z;
    const depth = (-dy - 31 * dz) / LOOK_LEN;
    if (depth < 1) return null;
    const up = (31 * dy - dz) / LOOK_LEN;
    const k = r.height / 2 / HALF_FOV_TAN / depth;
    return .{ .x = r.x + r.width / 2 + p.x * k, .y = r.y + r.height / 2 - up * k, .k = k };
}

fn halfWidth(z: f32, r: t.Rect) f32 {
    return HALF_FOV_TAN * (CAM_Z - z) * r.width / @max(1, r.height);
}

fn alphaOf(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255);
}
fn mix(a: t.Color, b: t.Color, k: f32) t.Color {
    const f = struct {
        fn c(x: u8, y: u8, q: f32) u8 {
            return @intFromFloat(@as(f32, @floatFromInt(x)) * (1 - q) + @as(f32, @floatFromInt(y)) * q);
        }
    }.c;
    return .{ .r = f(a.r, b.r, k), .g = f(a.g, b.g, k), .b = f(a.b, b.b, k), .a = 255 };
}
fn tint(c: t.Color, a: f32) t.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = alphaOf(a) };
}

/// Draw the scene into `r`, then the shade that keeps the page readable. Call before the page's own drawing.
pub fn draw(r: t.Rect, shade: Shade) void {
    if (!t.activeSquare() or r.width < 1 or r.height < 1) return; // only Agent Garrett's own two themes
    const on = allowed orelse blk: {
        allowed = animationsOn();
        break :blk allowed.?;
    };
    if (!on) return;
    const tex = ensureAtlas() orelse return;
    if (!seeded) seed();
    if (rl.isWindowFocused()) time += @min(rl.getFrameTime(), 0.1);
    const dark = t.activeDark();
    rl.beginScissorMode(@intFromFloat(r.x), @intFromFloat(r.y), @intFromFloat(r.width), @intFromFloat(r.height));
    defer rl.endScissorMode();

    const wind = @sin(time * 0.17) * 0.7;
    const flash = if (dark) lightning(r) else 0;
    const body = if (dark) t.blue else rl.Color.black;
    const head_color = if (dark) t.heading() else rl.Color.black;
    if (dark) rl.beginBlendMode(.additive);
    for (&streams) |*s| {
        const head = 24 - @mod(time * s.speed + s.phase, 42);
        const base_x = s.x * halfWidth(s.z, r) + (head - 15) * (0.035 + wind * 0.025) + @sin(time * 0.22 + s.phase) * 0.25;
        const fade = std.math.clamp(1 - (6 - s.z) / 85, 0.16, 1);
        for (s.seeds, 0..) |sd, j| {
            const jf: f32 = @floatFromInt(j);
            const tail = jf / s.len;
            if (tail > 1) break;
            const p = project(.{ .x = base_x, .y = head + jf * s.size * 1.23, .z = s.z }, r) orelse continue;
            const px = s.size * p.k;
            if (p.y < r.y - px or p.y > r.y + r.height + px or p.x < r.x - px or p.x > r.x + r.width + px) continue;
            const q = std.math.clamp(tail / 0.12, 0, 1);
            const lead = 1 - q * q * (3 - 2 * q);
            const a = std.math.pow(f32, 1 - tail, 1.45) * fade * (0.68 + lead * 0.32);
            if (a < 0.012) continue;
            const cell: u32 = @min(63, @as(u32, @intFromFloat(hash(sd + @floor(time * (2 + hash(sd) * 5))) * 64)));
            const src = t.Rect{ .x = @floatFromInt(cell % 16 * CELL), .y = @floatFromInt(cell / 16 * CELL), .width = CELL, .height = CELL };
            rl.drawTexturePro(tex, src, .{ .x = p.x - px / 2, .y = p.y - px / 2, .width = px, .height = px }, .{ .x = 0, .y = 0 }, 0, tint(mix(body, head_color, lead), a));
        }
    }
    if (dark) {
        for (&drops) |*d| {
            const y = 24 - @mod(time * d.speed + d.phase, 40);
            const p = project(.{ .x = d.x * halfWidth(d.z, r) + (y - 15) * (0.035 + wind * 0.025), .y = y, .z = d.z }, r) orelse continue;
            const len = d.len * p.k;
            if (p.y < r.y - len or p.y > r.y + r.height + len) continue;
            const a = d.alpha * std.math.clamp(1 - (10 - d.z) / 75, 0.1, 1) * 0.3;
            rl.drawLineEx(.{ .x = p.x, .y = p.y - len / 2 }, .{ .x = p.x, .y = p.y + len / 2 }, @max(0.8, 0.014 * p.k), tint(body, a + flash * 0.2));
        }
        rl.endBlendMode();
    }
    drawShade(r, shade, dark);
}

/// A strike every 18 to 34 seconds at the edge of the scene, fading over about three seconds.
fn lightning(r: t.Rect) f32 {
    if (time >= next_strike) {
        const side: f32 = if (prng.random().boolean()) 1 else -1;
        const x = side * halfWidth(-15, r) * range(0.88, 0.96);
        const drift = range(-1.6, 1.6);
        for (&bolt, 0..) |*p, i| {
            const k = @as(f32, @floatFromInt(i)) / (BOLT_POINTS - 1);
            const ends = i == 0 or i == BOLT_POINTS - 1;
            p.* = .{ .x = x + drift * k + (if (ends) 0 else range(-0.85, 0.85)), .y = 20 - 38 * k, .z = -15 };
        }
        last_strike = time;
        next_strike = time + range(18, 34);
    }
    const age = time - last_strike;
    if (age > 3.2) return 0;
    const fade = @exp(-age * 1.55);
    rl.beginBlendMode(.additive);
    defer rl.endBlendMode();
    var from = project(bolt[0], r) orelse return 0;
    for (bolt[1..]) |b| {
        const to = project(b, r) orelse break;
        const a = rl.Vector2{ .x = from.x, .y = from.y };
        const z = rl.Vector2{ .x = to.x, .y = to.y };
        rl.drawLineEx(a, z, 0.9 * to.k, tint(t.blue, fade * 0.1));
        rl.drawLineEx(a, z, @max(1, 0.13 * to.k), tint(mix(t.blue, rl.Color.white, 0.2), fade * 0.35));
        from = to;
    }
    return fade * 0.2;
}

fn drawShade(r: t.Rect, shade: Shade, dark: bool) void {
    const x: i32 = @intFromFloat(r.x);
    const y: i32 = @intFromFloat(r.y);
    const w: i32 = @intFromFloat(r.width);
    const h: i32 = @intFromFloat(r.height);
    // The site's own shade values: 84% behind the workspace, 94% behind a reading column. Light is fainter still.
    const column = switch (shade) {
        .page => return rl.drawRectangle(x, y, w, h, t.withAlpha(t.bg, if (dark) 214 else 226)),
        .column => |width| width,
    };
    rl.drawRectangle(x, y, w, h, t.withAlpha(t.bg, if (dark) 31 else 178));
    const inner: i32 = @min(w, column);
    const feather: i32 = 90;
    const x0 = x + @divTrunc(w - inner, 2);
    const strong = t.withAlpha(t.bg, 240);
    const clear = t.withAlpha(t.bg, 0);
    rl.drawRectangle(x0, y, inner, h, strong);
    rl.drawRectangleGradientH(x0 - feather, y, feather, h, clear, strong);
    rl.drawRectangleGradientH(x0 + inner, y, feather, h, strong, clear);
}

test "the camera matches the site's: the look-at point is the centre and depth shrinks the glyphs" {
    const r = t.Rect{ .x = 0, .y = 80, .width = 1200, .height = 700 };
    const c = project(.{ .x = 0, .y = 0, .z = -5 }, r).?;
    try std.testing.expectApproxEqAbs(@as(f32, 600), c.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 430), c.y, 0.05);
    const near = project(.{ .x = 0, .y = 0, .z = 10 }, r).?;
    const far = project(.{ .x = 0, .y = 0, .z = -36 }, r).?;
    try std.testing.expect(near.k > c.k and c.k > far.k);
    try std.testing.expect(project(.{ .x = 0, .y = 0, .z = 30 }, r) == null);
}

test "every atlas cell has a character, and the seeded scene stays inside its ranges" {
    try std.testing.expect(GLYPHS.len >= CELL);
    seed();
    for (streams) |s| {
        try std.testing.expect(s.len >= 12 and s.len <= SEGMENTS and s.size >= 0.28 and s.size <= 0.52);
        try std.testing.expect(s.z >= -36 and s.z <= 14);
    }
}
