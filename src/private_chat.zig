//! Standalone local text session. No server startup, Garrett profile, plugins,
//! DNS, snapshots, model discovery or fallback. A separately managed local
//! inference process is a trust boundary and can itself log or forward text.
const std = @import("std");
const httpc = @import("worker/httpc.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const max_line = 8192;
const max_text = 64 * 1024;
const max_messages = 32;
pub const Message = struct { role: []const u8, content: []const u8 };

const Options = struct {
    port: u16,
    model: []const u8,

    fn parse(args: []const []const u8) ?Options {
        // No origin, prompt, credentials or arbitrary option from argv.
        if (args.len != 4) return null;
        var port: ?u16 = null;
        var model: ?[]const u8 = null;
        for ([_]usize{ 0, 2 }) |i| {
            const val = args[i + 1];
            if (std.mem.eql(u8, args[i], "--port") and port == null) {
                port = std.fmt.parseInt(u16, val, 10) catch return null;
                if (port.? == 0) return null;
            } else if (std.mem.eql(u8, args[i], "--model") and model == null) {
                if (val.len == 0 or val.len > 128 or !std.ascii.isAlphanumeric(val[0])) return null;
                for (val) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, ".-_:/", ch) == null) return null;
                // Never implicitly select a cloud model through a local runtime.
                if (std.ascii.findIgnoreCase(val, "cloud") != null or std.mem.indexOf(u8, val, "://") != null) return null;
                model = val;
            } else return null;
        }
        return .{ .port = port orelse return null, .model = model orelse return null };
    }
};

const Session = struct {
    items: [max_messages]Message = undefined,
    count: usize = 0,
    bytes: usize = 0,

    fn clear(self: *Session, a: Allocator) void {
        for (self.items[0..self.count]) |msg| {
            std.crypto.secureZero(u8, @constCast(msg.content));
            a.free(msg.content);
        }
        self.* = .{};
    }

    fn ask(self: *Session, a: Allocator, io: Io, opts: Options, line: []const u8) ![]const u8 {
        if (self.bytes + line.len > max_text or self.count + 2 > max_messages) return error.ContextFull;
        const prompt = try a.dupe(u8, line);
        errdefer {
            std.crypto.secureZero(u8, prompt);
            a.free(prompt);
        }
        self.items[self.count] = .{ .role = "user", .content = prompt };
        const body = try std.json.Stringify.valueAlloc(a, .{
            .model = opts.model,
            .messages = self.items[0 .. self.count + 1],
            .stream = false,
            .max_tokens = 2048,
        }, .{});
        defer a.free(body);
        defer std.crypto.secureZero(u8, body);
        // httpc's empty host means a literal IPv4 loopback socket. No proxy
        // settings, redirect following, network tools or hosted fallback.
        const result = httpc.request(io, a, .{
            .method = "POST",
            .port = opts.port,
            .path = "/v1/chat/completions",
            .body = body,
            .timeout_s = 180,
            .cap = 1 << 20,
        });
        const response = switch (result) {
            .ok => |r| r,
            else => return error.Unavailable,
        };
        defer a.free(response.body);
        defer std.crypto.secureZero(u8, response.body);
        if (response.status != 200) return error.Unavailable;
        const Reply = struct { choices: []const struct { message: struct { content: []const u8 } } };
        const decoded = try std.json.parseFromSlice(Reply, a, response.body, .{ .ignore_unknown_fields = true });
        defer decoded.deinit();
        if (decoded.value.choices.len == 0) return error.EmptyReply;
        const reply = decoded.value.choices[0].message.content;
        if (reply.len == 0) return error.EmptyReply;
        if (self.bytes + line.len + reply.len > max_text) return error.ContextFull;
        const copy = try a.dupe(u8, reply);
        self.items[self.count + 1] = .{ .role = "assistant", .content = copy };
        self.count += 2;
        self.bytes += prompt.len + copy.len;
        return copy;
    }
};

/// Text-only local web sessions have no shared history, tools, remote fallback,
/// or persistence. The caller owns both the HTTP body and response arena.
pub fn validModel(name: []const u8) bool {
    return Options.parse(&.{ "--port", "11434", "--model", name }) != null;
}

pub fn askLocal(a: Allocator, io: Io, model: []const u8, port: u16, history: []const Message, prompt: []const u8) ![]const u8 {
    if (port == 0 or !validModel(model)) return error.Unavailable;
    if (prompt.len == 0 or prompt.len > max_line or history.len % 2 != 0 or history.len > max_messages - 2) return error.ContextFull;
    var session: Session = .{};
    // History is borrowed from the current request. Session.ask adds only this
    // request's prompt and reply, both owned by the caller's short-lived arena.
    for (history, 0..) |m, i| {
        if (!std.mem.eql(u8, m.role, if (i % 2 == 0) "user" else "assistant") or m.content.len == 0) return error.InvalidHistory;
        if (m.content.len > max_text - session.bytes) return error.ContextFull;
        session.items[i] = m;
        session.bytes += m.content.len;
        session.count += 1;
    }
    return session.ask(a, io, .{ .model = model, .port = port }, prompt);
}

fn write(io: Io, data: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, data) catch {};
}

pub fn showReply(io: Io, reply: []const u8) void {
    // Never let model text send terminal control sequences.
    var start: usize = 0;
    for (reply, 0..) |ch, i| {
        if ((ch < 32 and ch != '\n' and ch != '\t') or ch == 127) {
            write(io, reply[start..i]);
            start = i + 1;
        }
    }
    write(io, reply[start..]);
    write(io, "\n");
}

pub fn readLine(io: Io, buf: []u8) !?[]const u8 {
    var n: usize = 0;
    var overflow = false;
    while (true) {
        var byte: [1]u8 = undefined;
        var buffers = [_][]u8{&byte};
        const size = Io.File.stdin().readStreaming(io, &buffers) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
        if (size == 0) {
            if (n == 0 and !overflow) return null;
            break;
        }
        if (byte[0] == '\n') break;
        if (n == buf.len) {
            overflow = true;
            continue;
        }
        buf[n] = byte[0];
        n += 1;
    }
    if (overflow or !std.unicode.utf8ValidateSlice(buf[0..n])) return error.InvalidLine;
    return std.mem.trim(u8, buf[0..n], " \r\t");
}

pub fn run(a: Allocator, io: Io, args: []const []const u8) u8 {
    const opts = Options.parse(args) orelse {
        write(io, "Usage  garrett private --port PORT --model LOCAL_MODEL\nUse a trusted, already running model on 127.0.0.1. Enter messages on stdin only.\n");
        return 2;
    };
    write(io, "Local text chat. No Garrett account, hosted fallback, tools or saved harness history.\nThe selected local model server receives the conversation and may log or forward it.\nTerminal scrollback may remain. Use /clear to reset context or /exit to end.\n");
    var session: Session = .{};
    defer session.clear(a);
    var buf: [max_line]u8 = undefined;
    while (true) {
        defer std.crypto.secureZero(u8, &buf);
        write(io, "> ");
        const line = (readLine(io, &buf) catch {
            write(io, "Input must be one UTF-8 line of at most 8192 bytes. Nothing was sent.\n");
            return 2;
        }) orelse break;
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "/exit")) break;
        if (std.mem.eql(u8, line, "/clear")) {
            session.clear(a);
            write(io, "Harness context cleared.\n");
            continue;
        }
        const reply = session.ask(a, io, opts, line) catch |err| {
            if (err == error.ContextFull) {
                write(io, "Session limit reached. Use /clear to start again.\n");
                continue;
            }
            write(io, "No usable reply from the local model. No fallback was attempted.\n");
            return 1;
        };
        showReply(io, reply);
    }
    return 0;
}

test "privacy: local mode requires explicit port and local model and never accepts a URL or prompt" {
    try std.testing.expect(Options.parse(&.{ "--port", "8080", "--model", "local-q4:8b" }) != null);
    try std.testing.expect(Options.parse(&.{ "--port", "0", "--model", "test" }) == null);
    try std.testing.expect(Options.parse(&.{ "--port", "8080", "--model", "test:cloud" }) == null);
    try std.testing.expect(Options.parse(&.{ "--port", "8080", "--model", "https://example.org" }) == null);
    try std.testing.expect(Options.parse(&.{ "--port", "8080", "prompt", "unsafe" }) == null);
    try std.testing.expect(Options.parse(&.{ "--host", "example.org", "--model", "local" }) == null);
}
