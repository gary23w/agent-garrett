//! assets.zig — the desk's BUNDLED art and type, compiled INTO the exe.
//!
//! Why embed rather than ship an assets/ dir: every asset here used to be loaded from a CWD-relative path
//! ("assets/icon48x48.png", "desk/assets/...", "../assets/..."). Those probes resolve against the process's
//! working directory, NOT the exe's directory, so a released bundle launched from anywhere but the repo
//! root missed every candidate and silently degraded — generic system tray icon, procedural bust for the
//! window/taskbar icon, a vector figure instead of the veil mark, Comic Sans instead of OpenDyslexic.
//! Nothing crashed, which is exactly why it shipped unnoticed. Bytes in the binary cannot be misplaced.
//!
//! Each accessor is EMBEDDED-FIRST with the old disk probes kept behind it (see the call sites in
//! main.zig / theme.zig / tray.zig): a source checkout that edits desk/assets/ still wins nothing, but a
//! corrupt embed or an unsupported decoder can still fall through to the previous behaviour.
//!
//! The UI and mono faces are the site's own, Geist and JetBrains Mono (SIL OFL, see assets/fonts/geist/OFL.txt
//! and assets/fonts/jetbrains-mono/OFL.txt), so the app reads the same on every OS. The system faces are the
//! fallback, and fill in the few math symbols those two do not have (brandFont).

const std = @import("std");
const rl = @import("raylib");

/// The brand mark used for the titlebar client icon and the chat veil mark (theme.drawMark/drawMarkPulse).
/// Named 16x16 for its intended DISPLAY size; the source art is 1024x1024 so mipmaps stay crisp.
pub const icon16_png: []const u8 = @embedFile("desk_icon16_png");
/// The window/taskbar icon and the Shell_NotifyIcon tray icon. Also 1024x1024 source art.
pub const icon48_png: []const u8 = @embedFile("desk_icon48_png");

pub const dyslexic_regular_ttf: []const u8 = @embedFile("desk_opendyslexic_regular_ttf");
pub const dyslexic_bold_ttf: []const u8 = @embedFile("desk_opendyslexic_bold_ttf");

/// The site's faces: Geist for reading, its Black weight for page headings, JetBrains Mono for code and data.
pub const Face = enum { ui, ui_bold, heading, mono, mono_bold };

fn faceBytes(face: Face) []const u8 {
    return switch (face) {
        .ui => @embedFile("desk_geist_regular_ttf"),
        .ui_bold => @embedFile("desk_geist_bold_ttf"),
        .heading => @embedFile("desk_geist_black_ttf"),
        .mono => @embedFile("desk_jetbrains_regular_ttf"),
        .mono_bold => @embedFile("desk_jetbrains_bold_ttf"),
    };
}

/// One bundled face on its own, ASCII only.
pub fn plainFont(face: Face, size: i32) ?rl.Font {
    const f = rl.loadFontFromMemory(".ttf", faceBytes(face), size, null) catch return null;
    return if (f.glyphCount > 0) f else null;
}

/// The site's own moon and sun (color-mode.js), rendered white so a tint colours them.
pub fn modeIcon(moon: bool) ?rl.Texture2D {
    const img = rl.loadImageFromMemory(".png", if (moon) @embedFile("desk_mode_moon_png") else @embedFile("desk_mode_sun_png")) catch return null;
    defer rl.unloadImage(img);
    var tex = rl.loadTextureFromImage(img) catch return null;
    rl.genTextureMipmaps(&tex);
    rl.setTextureFilter(tex, .trilinear);
    return tex;
}

const ATLAS_PADDING = 4; // raylib's own padding for TTF atlases

/// Rasterize a bundled face at `size`, taking the codepoints it does not have from the first of `fallbacks` that
/// loads. raylib draws '?' for a glyph missing from the atlas, and neither face covers all of the math the chat
/// renders, so both go into one atlas with their baselines lined up. Null when the bundled face did not load.
pub fn brandFont(face: Face, size: i32, codepoints: []const i32, fallbacks: []const [:0]const u8) ?rl.Font {
    const own = rl.loadFontData(faceBytes(face), size, codepoints, .default) catch return null;
    var missing: [512]i32 = undefined;
    var n: usize = 0;
    for (codepoints) |cp| {
        if (hasGlyph(own, cp)) continue;
        if (n == missing.len) break;
        missing[n] = cp;
        n += 1;
    }
    var extra: []rl.GlyphInfo = &.{};
    for (fallbacks) |path| {
        if (n == 0) break;
        const bytes = rl.loadFileData(path) catch continue;
        defer rl.unloadFileData(bytes);
        extra = rl.loadFontData(bytes, size, missing[0..n], .default) catch continue;
        const shift = if (baseline(bytes, size)) |theirs| (baseline(faceBytes(face), size) orelse theirs) - theirs else 0;
        for (extra) |*g| g.offsetY += shift;
        break;
    }
    // One raylib allocation, because unloadFont frees the glyph array as one.
    const total = own.len + extra.len;
    const all: [*]rl.GlyphInfo = @ptrCast(@alignCast(rl.memAlloc(@intCast(total * @sizeOf(rl.GlyphInfo)))));
    @memcpy(all[0..own.len], own);
    @memcpy(all[own.len..total], extra);
    rl.memFree(own.ptr);
    if (extra.len > 0) rl.memFree(extra.ptr);
    const image, const recs = rl.genImageFontAtlas(all[0..total], size, ATLAS_PADDING, 0) catch {
        rl.unloadFontData(all[0..total]);
        return null;
    };
    defer rl.unloadImage(image);
    const texture = rl.loadTextureFromImage(image) catch {
        rl.unloadFontData(all[0..total]);
        rl.memFree(recs.ptr);
        return null;
    };
    return .{ .baseSize = size, .glyphCount = @intCast(total), .glyphPadding = ATLAS_PADDING, .texture = texture, .recs = recs.ptr, .glyphs = all };
}

fn hasGlyph(glyphs: []const rl.GlyphInfo, cp: i32) bool {
    for (glyphs) |g| if (g.value == cp) return true;
    return false;
}

/// Where 'H' stands, in pixels from the top of the line: the baseline of the face at `size`.
fn baseline(bytes: []const u8, size: i32) ?i32 {
    const g = rl.loadFontData(bytes, size, &.{'H'}, .default) catch return null;
    defer rl.unloadFontData(g);
    return if (g.len == 1) g[0].offsetY + g[0].image.height else null;
}

/// Decode the window/taskbar/tray icon from the embedded PNG. Caller owns the image (rl.unloadImage).
pub fn iconImage() ?rl.Image {
    return rl.loadImageFromMemory(".png", icon48_png) catch null;
}

/// Decode the brand mark. Prefers the mark art, falling back to the larger app icon so a decoder failure
/// on one asset still yields a real mark rather than the vector figure.
pub fn markImage() ?rl.Image {
    if (rl.loadImageFromMemory(".png", icon16_png)) |img| return img else |_| {}
    if (rl.loadImageFromMemory(".png", icon48_png)) |img| return img else |_| {}
    return null;
}

/// Rasterize the bundled OpenDyslexic face at `size` for `codepoints`. Mirrors loadFontEx's contract:
/// null when the face did not produce a usable atlas, so callers keep their system-font fallbacks.
pub fn dyslexicFont(bold: bool, size: i32, codepoints: []const i32) ?rl.Font {
    const bytes = if (bold) dyslexic_bold_ttf else dyslexic_regular_ttf;
    if (rl.loadFontFromMemory(".ttf", bytes, size, codepoints)) |f| {
        if (f.glyphCount > 0) return f;
    } else |_| {}
    return null;
}

// ---- tests ---------------------------------------------------------------------------------------------
//
// The failure this file exists to prevent is SILENT — a generic tray icon, a procedural bust, Comic Sans —
// so the embed itself is what has to be pinned: real art and real type, in the binary, at a resolution the
// icon mip chain can use. A build that embedded a placeholder, a Git-LFS pointer, or the same file under
// two names would look exactly like a working build until someone squinted at the taskbar.

/// Width/height straight out of a PNG's IHDR (always the first chunk, always at a fixed offset), so the
/// resolution check needs no decoder and no window.
fn pngHeader(bytes: []const u8) ?struct { w: u32, h: u32, depth: u8, color_type: u8 } {
    if (bytes.len < 26) return null;
    if (!std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return null;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    return .{
        .w = std.mem.readInt(u32, bytes[16..20], .big),
        .h = std.mem.readInt(u32, bytes[20..24], .big),
        .depth = bytes[24],
        .color_type = bytes[25],
    };
}

/// A conservative view of a decoded image's pixels: 3 bytes per pixel is the floor for any uncompressed
/// RGB/RGBA decode, so this can never read past the buffer whatever format raylib chose.
fn pixelBytes(img: rl.Image) []const u8 {
    const addr = @intFromPtr(img.data);
    if (addr == 0 or img.width <= 0 or img.height <= 0) return &.{};
    const px: usize = @as(usize, @intCast(img.width)) * @as(usize, @intCast(img.height));
    const p: [*]const u8 = @ptrFromInt(addr);
    return p[0 .. px * 3];
}

test "the embedded art is real PNG at a resolution the icon mip chain can use" {
    for ([_][]const u8{ icon16_png, icon48_png }) |png| {
        const h = pngHeader(png) orelse return error.TestUnexpectedResult;
        // square and far larger than any display size: both are named for where they are USED (16px mark,
        // 48px tray/taskbar) and are downscaled at load, so a source re-exported at its display size would
        // still "work" while looking soft in every mip.
        try std.testing.expectEqual(h.w, h.h);
        try std.testing.expect(h.w >= 256);
        try std.testing.expectEqual(@as(u8, 8), h.depth);
        try std.testing.expectEqual(@as(u8, 6), h.color_type); // RGBA — these icons need their alpha
        try std.testing.expect(png.len > 100 * 1024); // not a 1x1 placeholder or an LFS pointer file
    }
    // four distinct anonymous imports in build.zig: a copy-paste that pointed two of them at one file
    // would ship the app icon as the brand mark (or one weight of the face as both).
    try std.testing.expect(!std.mem.eql(u8, icon16_png, icon48_png));
    try std.testing.expect(!std.mem.eql(u8, dyslexic_regular_ttf, dyslexic_bold_ttf));
}

test "the embedded faces are real sfnt TrueType, not a stub or a text file" {
    for ([_][]const u8{ dyslexic_regular_ttf, dyslexic_bold_ttf, faceBytes(.ui), faceBytes(.ui_bold), faceBytes(.heading), faceBytes(.mono), faceBytes(.mono_bold) }) |ttf| {
        try std.testing.expect(ttf.len > 60 * 1024);
        // sfnt version 1.0 — the tag stb_truetype needs to see; "OTTO"/"true"/HTML/JSON all fail here
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x01, 0x00, 0x00 }, ttf[0..4]);
        try std.testing.expect(std.mem.readInt(u16, ttf[4..6], .big) > 0); // numTables
    }
}

test "markImage prefers the mark art, and the icon it falls back to decodes on its own" {
    // Safe without a window: loadImageFromMemory is a CPU-side stb_image decode. Rasterising a FONT is not
    // (loadFontFromMemory uploads a GPU atlas), which is why dyslexicFont() is left to the running app.
    //
    // raylib announces every successful decode on STDOUT, and under `zig build test` stdout IS the test
    // runner's IPC channel (--listen=-): four "INFO: IMAGE: Data loaded successfully" lines in that pipe
    // wedge the build until it is killed, while the same binary run standalone passes. Silence the decoder
    // for the duration — .info is raylib's own default, which main.zig lowers to .warning at startup.
    rl.setTraceLogLevel(.none);
    defer rl.setTraceLogLevel(.info);

    const mark = markImage() orelse return error.TestUnexpectedResult;
    defer rl.unloadImage(mark);
    const icon = iconImage() orelse return error.TestUnexpectedResult;
    defer rl.unloadImage(icon);
    try std.testing.expect(rl.isImageValid(mark) and rl.isImageValid(icon));

    const from_mark_art = rl.loadImageFromMemory(".png", icon16_png) catch return error.TestUnexpectedResult;
    defer rl.unloadImage(from_mark_art);
    const from_app_icon = rl.loadImageFromMemory(".png", icon48_png) catch return error.TestUnexpectedResult;
    defer rl.unloadImage(from_app_icon);
    // both embeds decode standalone, so markImage's second arm is a live fallback and not dead code
    try std.testing.expect(rl.isImageValid(from_mark_art) and rl.isImageValid(from_app_icon));
    // the two are genuinely different art — without this the preference assertion below proves nothing
    try std.testing.expect(!std.mem.eql(u8, pixelBytes(from_mark_art), pixelBytes(from_app_icon)));
    // ORDER: the mark comes from the mark art…
    try std.testing.expect(std.mem.eql(u8, pixelBytes(mark), pixelBytes(from_mark_art)));
    // …and the window/tray icon from the app icon, which is the larger-surface art
    try std.testing.expect(std.mem.eql(u8, pixelBytes(icon), pixelBytes(from_app_icon)));
}
