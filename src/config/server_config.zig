//! server_config.zig — the handful of settings a SERVER ADMIN owns, changeable while running.
//!
//! Today that is the default model every web user falls back to when they have chosen nothing. It
//! started as NL_DEFAULT_MODEL / NL_DEFAULT_BASE_URL read once at boot, which is right for
//! provisioning a container and wrong for a person: it meant knowing the exact model id and base URL
//! strings, editing a launch script, and restarting the server to change a dropdown's worth of state.
//!
//! So: the env vars still SEED the config the first time (a fresh install with NL_DEFAULT_MODEL set
//! comes up configured, unattended), and after that the admin sets it from the web UI and it persists
//! to {data}/server-config.json. The file is plain JSON on purpose — an operator with no UI access can
//! still read and edit it, and it is obvious in a backup what it holds.
//!
//! CONCURRENCY. This is read on EVERY chat turn, from httpz worker threads, while an admin may be
//! writing it from another. Fixed-size buffers behind a mutex, copied in and out — no slice handed out
//! that could dangle when the value changes underneath a request, and no allocation on the read path.

const std = @import("std");
// The browser launcher keeps a process-global copy of the family preference because discover() is reached
// with only an env map (see launch.zig) — this config PUBLISHES to it whenever `browser` changes.
const launch = @import("../worker/browser/launch.zig");

pub const MODEL_MAX = 160; // longest catalog id today is ~55 bytes (@cf/... slugs); generous
pub const BASE_MAX = 256;
pub const BROWSER_MAX = 16; // "chromium" is the longest family name; this is a NAME preference, never a path

pub const ServerConfig = struct {
    mu: std.Io.Mutex = .init,
    save_mu: std.Io.Mutex = .init, // one save at a time, so an older snapshot never lands on a newer one
    io: std.Io,
    gpa: std.mem.Allocator,
    data: []const u8,

    // Three roles, mirroring the per-user trio: coding is the fallback for the other two, exactly as
    // ModelTrio.pick already resolves them. An admin who wants one model for everything simply leaves
    // thinking and prompting empty — the same shape a user's own settings take.
    model_buf: [MODEL_MAX]u8 = undefined,
    model_len: usize = 0,
    base_buf: [BASE_MAX]u8 = undefined,
    base_len: usize = 0,
    think_model_buf: [MODEL_MAX]u8 = undefined,
    think_model_len: usize = 0,
    think_base_buf: [BASE_MAX]u8 = undefined,
    think_base_len: usize = 0,
    prompt_model_buf: [MODEL_MAX]u8 = undefined,
    prompt_model_len: usize = 0,
    prompt_base_buf: [BASE_MAX]u8 = undefined,
    prompt_base_len: usize = 0,

    // Browser-family preference for headless-browser discovery — "" | "chrome" | "edge" | "chromium". This is
    // ORTHOGONAL to the model trio, so it round-trips on its own axis: setAll() never touches it and
    // setBrowser() never touches the models. A NAME preference, never a path (an arbitrary executable stays the
    // NL_BROWSER_BIN operator escape). Every change is published to launch.discover() via setPreferredBrowser().
    browser_buf: [BROWSER_MAX]u8 = undefined,
    browser_len: usize = 0,

    // CLEF MODE's server default (worker/chat/clef.zig): what a chat turn gets when its client did not choose.
    // Orthogonal to the models and the browser, like the browser: setClef() touches nothing else. OFF unless
    // NL_CLEF turns it on or the admin chose it: while on, a Cloudflare-logged-in user's turn text goes to
    // Workers AI on that user's Cloudflare account.
    clef_on: bool = false,
    // Whether clef_on is an admin's choice (setClef, or a saved `clef_opt_in`) rather than NL_CLEF's seed. Only a
    // choice is written down, so a value seeded from the environment is not kept once the variable is gone.
    clef_chosen: bool = false,

    // PRIVATE MODE: model requests go to the endpoints chosen on this server (a local runtime, the owner's own
    // provider key or Cloudflare login) and never to Agent Garrett's hosted model (http.App.hosted reads it, and
    // garrett_model.relay refuses while it is on). An atomic, because every turn and every relayed request reads it.
    // It is remembered: a private install opened again by a double-click stays private until its owner switches back.
    private_on: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, data: []const u8) ServerConfig {
        return .{ .io = io, .gpa = gpa, .data = data };
    }

    /// The configured default, copied into `alloc`. Empty strings mean "no default set" — callers
    /// treat that as "the user must choose", which is the pre-existing behaviour.
    pub const Defaults = struct {
        model: []const u8 = "",
        base_url: []const u8 = "",
        think_model: []const u8 = "",
        think_base_url: []const u8 = "",
        prompt_model: []const u8 = "",
        prompt_base_url: []const u8 = "",
        browser: []const u8 = "", // "" | "chrome" | "edge" | "chromium"; blank = Edge-first default order
        clef: bool = false, // clef mode for a turn whose client did not choose
    };

    /// The server's clef mode default. Read on every chat turn that did not choose for itself.
    pub fn clef(self: *ServerConfig) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.clef_on;
    }

    /// Set the server's clef mode default, live, as the admin's choice. It leaves every model value and the browser
    /// untouched.
    pub fn setClef(self: *ServerConfig, on: bool) void {
        self.mu.lockUncancelable(self.io);
        self.clef_on = on;
        self.clef_chosen = true;
        self.mu.unlock(self.io);
        self.save() catch {}; // a failed persist must not fail the request; the value is already live
    }

    /// Whether this server is in private mode.
    pub fn private(self: *const ServerConfig) bool {
        return self.private_on.load(.acquire);
    }

    /// Switch private mode, live. An error means it is on (or off) now but could not be written down, so the next
    /// start would come up in the other mode: the caller must say so.
    pub fn setPrivate(self: *ServerConfig, on: bool) !void {
        self.private_on.store(on, .release);
        try self.save();
    }

    /// What NL_CLEF seeds the default with. Unset is OFF. Set, it is a switch read by the rule NL_TOOL_MAP is read
    /// with: on when non-empty, not starting with `0` and not `off`. So `NL_CLEF=1` is how a launch turns it on.
    fn envSeed(value: ?[]const u8) bool {
        const v = value orelse return false;
        return v.len > 0 and v[0] != '0' and !std.ascii.eqlIgnoreCase(v, "off");
    }

    pub fn defaults(self: *ServerConfig, alloc: std.mem.Allocator) Defaults {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return .{
            .model = alloc.dupe(u8, self.model_buf[0..self.model_len]) catch "",
            .base_url = alloc.dupe(u8, self.base_buf[0..self.base_len]) catch "",
            .think_model = alloc.dupe(u8, self.think_model_buf[0..self.think_model_len]) catch "",
            .think_base_url = alloc.dupe(u8, self.think_base_buf[0..self.think_base_len]) catch "",
            .prompt_model = alloc.dupe(u8, self.prompt_model_buf[0..self.prompt_model_len]) catch "",
            .prompt_base_url = alloc.dupe(u8, self.prompt_base_buf[0..self.prompt_base_len]) catch "",
            .browser = alloc.dupe(u8, self.browser_buf[0..self.browser_len]) catch "",
            .clef = self.clef_on,
        };
    }

    /// Validate one model/base pair. Rejects rather than truncates: a silently clipped model id would
    /// fail later as a confusing 404 from the provider instead of an error where it was typed.
    fn check(model: []const u8, base_url: []const u8) !void {
        if (model.len > MODEL_MAX or base_url.len > BASE_MAX) return error.TooLong;
        // This lands in a JSON file and in an HTTP response body, so no quotes or control bytes.
        for (model) |c| if (c < 0x20 or c == '"' or c == '\\') return error.BadInput;
        for (base_url) |c| if (c < 0x20 or c == '"' or c == '\\') return error.BadInput;
    }

    fn put(buf: []u8, len: *usize, v: []const u8) void {
        @memcpy(buf[0..v.len], v);
        len.* = v.len;
    }

    /// Set the coding role only, leaving thinking/prompting untouched.
    pub fn set(self: *ServerConfig, model: []const u8, base_url: []const u8) !void {
        const d = self.defaultsRaw();
        try self.setAll(model, base_url, d.think_model, d.think_base_url, d.prompt_model, d.prompt_base_url);
    }

    /// Set all three roles at once. Thinking and prompting may be empty — they then fall back to the
    /// coding model inside ModelTrio.pick, which is exactly how a user's own trio behaves.
    pub fn setAll(
        self: *ServerConfig,
        model: []const u8,
        base_url: []const u8,
        think_model: []const u8,
        think_base_url: []const u8,
        prompt_model: []const u8,
        prompt_base_url: []const u8,
    ) !void {
        const WS = " \r\n\t";
        const m = std.mem.trim(u8, model, WS);
        const b = std.mem.trim(u8, base_url, WS);
        const tm = std.mem.trim(u8, think_model, WS);
        const tb = std.mem.trim(u8, think_base_url, WS);
        const pm = std.mem.trim(u8, prompt_model, WS);
        const pb2 = std.mem.trim(u8, prompt_base_url, WS);
        try check(m, b);
        try check(tm, tb);
        try check(pm, pb2);

        self.mu.lockUncancelable(self.io);
        put(&self.model_buf, &self.model_len, m);
        put(&self.base_buf, &self.base_len, b);
        put(&self.think_model_buf, &self.think_model_len, tm);
        put(&self.think_base_buf, &self.think_base_len, tb);
        put(&self.prompt_model_buf, &self.prompt_model_len, pm);
        put(&self.prompt_base_buf, &self.prompt_base_len, pb2);
        self.mu.unlock(self.io);

        self.save() catch {}; // a failed write must not fail the request; the value is already live
    }

    /// Snapshot WITHOUT allocating — used internally where a caller already holds no lock.
    fn defaultsRaw(self: *ServerConfig) Defaults {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return .{
            .model = self.model_buf[0..self.model_len],
            .base_url = self.base_buf[0..self.base_len],
            .think_model = self.think_model_buf[0..self.think_model_len],
            .think_base_url = self.think_base_buf[0..self.think_base_len],
            .prompt_model = self.prompt_model_buf[0..self.prompt_model_len],
            .prompt_base_url = self.prompt_base_buf[0..self.prompt_base_len],
            .browser = self.browser_buf[0..self.browser_len],
            .clef = self.clef_on,
        };
    }

    /// Normalize a browser-family preference to the known set, or "" for anything else. Unknown/garbage values
    /// collapse to "" so a fat-fingered admin entry degrades to the Edge-first default order instead of
    /// persisting junk — launch.discover() would ignore an unknown value anyway.
    fn normBrowser(name: []const u8) []const u8 {
        const t = std.mem.trim(u8, name, " \r\n\t");
        if (std.ascii.eqlIgnoreCase(t, "chrome")) return "chrome";
        if (std.ascii.eqlIgnoreCase(t, "edge")) return "edge";
        if (std.ascii.eqlIgnoreCase(t, "chromium")) return "chromium";
        return "";
    }

    /// Write the browser preference into the buffer and PUBLISH it to the launcher, WITHOUT saving. Shared by
    /// load() (which saves once via setAll afterwards) and setBrowser() (which saves itself).
    fn applyBrowser(self: *ServerConfig, name: []const u8) void {
        const v = normBrowser(name);
        self.mu.lockUncancelable(self.io);
        put(&self.browser_buf, &self.browser_len, v);
        self.mu.unlock(self.io);
        // discover() has no ServerConfig handle (it's reached from Session.open with just env), so the launcher
        // keeps a process-global copy this pushes on every change.
        launch.setPreferredBrowser(v);
    }

    /// Set the server-wide browser-family preference ("" | "chrome" | "edge" | "chromium"). Admin-settable and
    /// orthogonal to the model trio, so it leaves every model/base value untouched. Blank = Edge-first default.
    pub fn setBrowser(self: *ServerConfig, name: []const u8) void {
        self.applyBrowser(name);
        self.save() catch {}; // a failed persist must not fail the request; the value is already live
    }

    fn path(self: *ServerConfig, buf: []u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/server-config.json", .{self.data}) catch null;
    }

    fn save(self: *ServerConfig) !void {
        var pb: [700]u8 = undefined;
        const p = self.path(&pb) orelse return;
        self.save_mu.lockUncancelable(self.io);
        defer self.save_mu.unlock(self.io);
        self.mu.lockUncancelable(self.io);
        var body_buf: [(MODEL_MAX + BASE_MAX) * 3 + BROWSER_MAX + 288]u8 = undefined;
        // Clef is written only as a choice, under `clef_opt_in`. The `clef` key older builds wrote on every save
        // recorded their ON default, not a choice, so it is no longer written and an old `true` is not read back.
        const clef_kv: []const u8 = if (!self.clef_chosen) "" else if (self.clef_on) ",\"clef_opt_in\":true" else ",\"clef_opt_in\":false";
        const body = std.fmt.bufPrint(&body_buf, "{{\"default_model\":\"{s}\",\"default_base_url\":\"{s}\"," ++
            "\"think_model\":\"{s}\",\"think_base_url\":\"{s}\"," ++
            "\"prompt_model\":\"{s}\",\"prompt_base_url\":\"{s}\"," ++
            "\"browser\":\"{s}\"{s},\"private\":{}}}\n", .{
            self.model_buf[0..self.model_len],               self.base_buf[0..self.base_len],
            self.think_model_buf[0..self.think_model_len],   self.think_base_buf[0..self.think_base_len],
            self.prompt_model_buf[0..self.prompt_model_len], self.prompt_base_buf[0..self.prompt_base_len],
            self.browser_buf[0..self.browser_len],           clef_kv,
            self.private(),
        }) catch {
            self.mu.unlock(self.io);
            return;
        };
        self.mu.unlock(self.io);
        // Whole or not at all: a file cut short says nothing about private mode.
        var file = try std.Io.Dir.cwd().createFileAtomic(self.io, p, .{ .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, body);
        try file.replace(self.io);
    }

    /// The file is there and does not say which mode its owner chose. Private is the one that sends nothing anywhere
    /// until a model is picked, and Settings switches back.
    fn unreadable(self: *ServerConfig) void {
        self.private_on.store(true, .release);
        std.log.warn("server-config.json could not be read: starting in private mode. Settings > Models switches back.", .{});
    }

    /// Load from disk, falling back to the env vars when there is no file yet. The env is a SEED, not
    /// an override: once an admin has set a value in the UI, a stale NL_DEFAULT_MODEL in some launch
    /// script must not silently win on the next restart and undo them.
    pub fn load(self: *ServerConfig, environ: *const std.process.Environ.Map) void {
        var pb: [700]u8 = undefined;
        if (self.path(&pb)) |p| {
            if (std.Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(8 << 10))) |data| {
                defer self.gpa.free(data);
                const P = struct {
                    default_model: []const u8 = "",
                    default_base_url: []const u8 = "",
                    think_model: []const u8 = "",
                    think_base_url: []const u8 = "",
                    prompt_model: []const u8 = "",
                    prompt_base_url: []const u8 = "",
                    browser: []const u8 = "",
                    clef_opt_in: ?bool = null,
                    clef: ?bool = null, // written by older builds on every save; see save()
                    private: bool = false,
                };
                if (std.json.parseFromSlice(P, self.gpa, data, .{ .ignore_unknown_fields = true })) |parsed| {
                    defer parsed.deinit();
                    const v = parsed.value;
                    // A saved choice wins. An older file's `clef:false` is kept as a choice to stay off; its
                    // `clef:true` was the old default, so it is not consent and NL_CLEF seeds it like a fresh install.
                    const legacy_off: ?bool = if (v.clef) |on| (if (on) null else false) else null;
                    const chosen: ?bool = v.clef_opt_in orelse legacy_off;
                    self.mu.lockUncancelable(self.io);
                    self.clef_on = chosen orelse envSeed(environ.get("NL_CLEF"));
                    self.clef_chosen = chosen != null;
                    self.mu.unlock(self.io);
                    self.private_on.store(v.private, .release); // before setAll's save() writes the file again
                    self.applyBrowser(v.browser); // populate + publish before setAll's save() captures the full config
                    self.setAll(v.default_model, v.default_base_url, v.think_model, v.think_base_url, v.prompt_model, v.prompt_base_url) catch {};
                    return;
                } else |_| self.unreadable();
            } else |e| if (e != error.FileNotFound) self.unreadable();
        }
        const clef_seed = envSeed(environ.get("NL_CLEF"));
        self.mu.lockUncancelable(self.io);
        self.clef_on = clef_seed;
        self.mu.unlock(self.io);
        const m = environ.get("NL_DEFAULT_MODEL") orelse "";
        const b = environ.get("NL_DEFAULT_BASE_URL") orelse "";
        if (m.len > 0) self.set(m, b) catch {};
    }
};

test "set rejects over-long and control-bearing input rather than truncating" {
    var cfg = ServerConfig{ .io = undefined, .gpa = std.testing.allocator, .data = "." };
    try std.testing.expectError(error.TooLong, cfg.set("x" ** (MODEL_MAX + 1), ""));
    try std.testing.expectError(error.BadInput, cfg.set("gpt\"quote", ""));
    try std.testing.expectError(error.BadInput, cfg.set("gpt\nnewline", ""));
}

test "setAll round-trips every role through defaults()" {
    const t = std.testing;
    // A real Io: setAll takes the mutex, and locking an undefined Io segfaults —
    // the validation-only test above passes solely because check() returns first.
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = "." };
    try cfg.setAll("m", "b", "tm", "tb", "pm", "pb");
    const d = cfg.defaultsRaw();
    try t.expectEqualStrings("m", d.model);
    try t.expectEqualStrings("b", d.base_url);
    try t.expectEqualStrings("tm", d.think_model);
    try t.expectEqualStrings("tb", d.think_base_url);
    try t.expectEqualStrings("pm", d.prompt_model);
    try t.expectEqualStrings("pb", d.prompt_base_url);
}

test "browser preference normalizes and round-trips independently of the model trio" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var cfg = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = "." };
    try cfg.setAll("m", "b", "tm", "tb", "pm", "pb");
    cfg.setBrowser("  Chrome "); // trimmed + lowercased to the canonical family name
    try t.expectEqualStrings("chrome", cfg.defaultsRaw().browser);
    // re-setting the model trio must NOT clear the orthogonal browser preference
    try cfg.setAll("m2", "b2", "", "", "", "");
    try t.expectEqualStrings("chrome", cfg.defaultsRaw().browser);
    // an unknown family degrades to "" (default order) rather than persisting junk
    cfg.setBrowser("firefox");
    try t.expectEqual(@as(usize, 0), cfg.defaultsRaw().browser.len);
}

test "clef mode default: off until turned on, independent of the model trio, and only a set NL_CLEF turns the seed on" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var cfg = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = dir };
    try t.expect(!cfg.clef());
    try t.expect(!cfg.defaultsRaw().clef);
    try cfg.setAll("m", "b", "", "", "", "");
    cfg.setClef(true);
    try t.expect(cfg.clef());
    try t.expect(cfg.defaultsRaw().clef);
    try cfg.setAll("m2", "b2", "", "", "", ""); // re-setting the models must not turn it back off
    try t.expect(cfg.clef());
    try t.expectEqualStrings("m2", cfg.defaultsRaw().model);
    cfg.setClef(false);
    try t.expect(!cfg.clef());
    for ([_]?[]const u8{ "1", "on" }) |v| try t.expect(ServerConfig.envSeed(v));
    for ([_]?[]const u8{ null, "", "0", "off", "OFF" }) |v| try t.expect(!ServerConfig.envSeed(v));
}

test "clef mode on disk: an old file's ON default is not consent, NL_CLEF seeds an unchosen install, a choice is kept" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var unset = std.process.Environ.Map.init(t.allocator);
    defer unset.deinit();
    var seeded = std.process.Environ.Map.init(t.allocator);
    defer seeded.deinit();
    try seeded.put("NL_CLEF", "1");

    const Case = struct { file: ?[]const u8, env: *const std.process.Environ.Map, on: bool };
    for ([_]Case{
        // No file: the environment decides, and unset is off.
        .{ .file = null, .env = &unset, .on = false },
        .{ .file = null, .env = &seeded, .on = true },
        // Every earlier build wrote "clef":true on any save. That was its default, so it stays off...
        .{ .file = "{\"default_model\":\"m\",\"clef\":true}", .env = &unset, .on = false },
        // ...unless NL_CLEF turns it on now.
        .{ .file = "{\"default_model\":\"m\",\"clef\":true}", .env = &seeded, .on = true },
        // An old "clef":false stays off even when NL_CLEF is set: it may be an admin's choice.
        .{ .file = "{\"default_model\":\"m\",\"clef\":false}", .env = &seeded, .on = false },
        // A saved choice wins over the environment both ways.
        .{ .file = "{\"default_model\":\"m\",\"clef_opt_in\":true}", .env = &unset, .on = true },
        .{ .file = "{\"default_model\":\"m\",\"clef_opt_in\":false}", .env = &seeded, .on = false },
    }) |c| {
        tmp.dir.deleteFile(io, "server-config.json") catch {};
        if (c.file) |f| try tmp.dir.writeFile(io, .{ .sub_path = "server-config.json", .data = f });
        var cfg = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        cfg.load(c.env);
        try t.expectEqual(c.on, cfg.clef());
    }

    // A seeded value is not written down: with NL_CLEF gone, the next start is off again.
    tmp.dir.deleteFile(io, "server-config.json") catch {};
    {
        var cfg = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        cfg.load(&seeded);
        try t.expect(cfg.clef());
        try cfg.setAll("m", "", "", "", "", "");
        const saved = try tmp.dir.readFileAlloc(io, "server-config.json", t.allocator, .limited(8 << 10));
        defer t.allocator.free(saved);
        try t.expect(std.mem.indexOf(u8, saved, "clef") == null);
        var next = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        next.load(&unset);
        try t.expect(!next.clef());
    }
    // The admin's choice is written down and survives a restart without NL_CLEF.
    {
        var cfg = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        cfg.load(&unset);
        cfg.setClef(true);
        var next = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        next.load(&unset);
        try t.expect(next.clef());
        next.setClef(false);
        var after = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        after.load(&seeded);
        try t.expect(!after.clef());
    }
}

test "a config file that does not say which mode was chosen starts in private mode" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    for ([_][]const u8{ "", "{\"default_model\":\"m", "{\"private\":\"yes\"}" }) |cut| {
        try tmp.dir.writeFile(io, .{ .sub_path = "server-config.json", .data = cut });
        var cfg = ServerConfig{ .io = io, .gpa = t.allocator, .data = dir };
        cfg.load(&env);
        try t.expect(cfg.private());
    }
}

test "private mode is off until chosen, is written down, and survives a model change" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var cfg = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = dir };
    cfg.load(&env);
    try t.expect(!cfg.private());
    try cfg.setPrivate(true);
    try cfg.setAll("m", "http://127.0.0.1:11434/v1", "", "", "", "");
    var again = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = dir };
    again.load(&env);
    try t.expect(again.private());
    try t.expectEqualStrings("m", again.defaultsRaw().model);
    try again.setPrivate(false);
    var back = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = dir };
    back.load(&env);
    try t.expect(!back.private());
    try t.expectEqualStrings("m", back.defaultsRaw().model); // switching back keeps the private model choice
}

test "clearing is expressible: empty values really do empty the config" {
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    var cfg = ServerConfig{ .io = threaded.io(), .gpa = t.allocator, .data = "." };
    try cfg.setAll("m", "b", "tm", "tb", "pm", "pb");
    try cfg.setAll("", "", "", "", "", "");
    const d = cfg.defaultsRaw();
    try t.expectEqual(@as(usize, 0), d.model.len);
    try t.expectEqual(@as(usize, 0), d.think_model.len);
    try t.expectEqual(@as(usize, 0), d.prompt_base_url.len);
}
