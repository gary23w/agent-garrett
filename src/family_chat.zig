//! Temporary text chat for the host's web clients. The model is chosen only
//! on the host. No conversation files, tools, proxies or cloud fallback.
const std = @import("std");
const httpz = @import("httpz");
const http = @import("gateway/http.zig");
const engine = @import("worker/chat/engine.zig");
const account = @import("config/garrett_account.zig");
const relay = @import("config/garrett_model.zig");
const local = @import("private_chat.zig");

const Model = struct { name: []const u8, port: u16 };
var configured: ?Model = null;
pub var portNumber: u16 = 11434;

pub fn configure(env: *const std.process.Environ.Map) void {
    const port = std.fmt.parseInt(u16, env.get("GARRETT_FAMILY_PORT") orelse "11434", 10) catch return;
    if (port == 0) return;
    portNumber = port;
    const name = env.get("GARRETT_FAMILY_MODEL") orelse return;
    if (local.validModel(name)) configured = .{ .name = name, .port = port };
}

pub fn managed() bool {
    return configured != null;
}

pub fn modelName(app: *http.App, a: std.mem.Allocator) []const u8 {
    if (configured) |choice| return choice.name;
    return app.cfg.familyModel(a) catch "";
}

fn model(app: *http.App, a: std.mem.Allocator) ?Model {
    const name = modelName(app, a);
    return if (local.validModel(name)) .{ .name = name, .port = portNumber } else null;
}

fn reject(res: *httpz.Response, code: u16, msg: []const u8) !void {
    res.status = code;
    return res.json(.{ .ok = false, .err = msg }, .{});
}

fn requireUserSession(app: *http.App, req: *httpz.Request, res: *httpz.Response) ?u64 {
    const identity = http.requireIdentity(app, req, res) orelse return null;
    if (identity.source == .session and req.header("x-garrett-workspace") != null) return identity.user.id;
    reject(res, 403, "Sign in to your local web app.") catch {};
    return null;
}

pub fn status(app: *http.App, req: *httpz.Request, res: *httpz.Response) !void {
    res.header("Cache-Control", "no-store");
    const uid = requireUserSession(app, req, res) orelse return;
    const host = relay.chatHost(app);
    return res.json(.{ .available = host != null and model(app, res.arena) != null and account.allowFamilyChat(app, host.?, host.?, ""), .owner = host == uid }, .{});
}

pub fn ask(app: *http.App, req: *httpz.Request, res: *httpz.Response) !void {
    res.header("Cache-Control", "no-store");
    const uid = requireUserSession(app, req, res) orelse return;
    const host = relay.chatHost(app) orelse return reject(res, 403, "The host needs to sign in to Garrett.");
    const choice = model(app, res.arena) orelse return reject(res, 503, "The host has no local model configured.");
    if ((req.body() orelse return http.badReq(res, "Missing request.")).len > 100 * 1024) return reject(res, 413, "Start a new private chat.");
    const Input = struct { code: []const u8 = "", text: []const u8, history: []const local.Message = &.{} };
    const input = (req.json(Input) catch null) orelse return http.badReq(res, "A text message is required.");
    if (uid != host and input.code.len != 32) return reject(res, 403, "Enter a Family connection code.");
    if (!account.allowFamilyChat(app, host, uid, input.code)) return reject(res, 403, "Family access could not be verified. Check the host sign-in or get a new code in Plan & settings.");
    if (!engine.tryClaimLocal(app)) return reject(res, 409, "The local model is busy. Try again shortly.");
    defer engine.releaseLocal(app.io);
    const reply = local.askLocal(res.arena, app.io, choice.name, choice.port, input.history, input.text) catch |err| switch (err) {
        error.InvalidHistory, error.ContextFull => return reject(res, 400, "Shorten your message or start a new private chat."),
        else => return reject(res, 503, "The local model did not answer. No hosted model was used."),
    };
    return res.json(.{ .ok = true, .reply = reply }, .{});
}

test "Family chat only permits local model identifiers" {
    try std.testing.expect(local.validModel("local:8b"));
    for ([_][]const u8{ "", "test:cloud", "https://remote.invalid", "http://localhost:1234", "model\nother" }) |name|
        try std.testing.expect(!local.validModel(name));
}
