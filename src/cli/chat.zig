//! cli/chat.zig — `garrett chat`. It drives the SERVER-side chat brain over the same REST surface the desktop
//! uses: POST a message to /api/v1/chat/convs/:id/messages, read the turn's frames from /events, and send a line
//! typed while a turn runs into that turn (/control {op:steer}).
//!
//! On a terminal the chat is the live screen in session.zig. Everywhere else (a pipe, a script, TERM=dumb,
//! GARRETT_PLAIN=1) it is the line-by-line form below: a message, the turn's frames to its end, the next message.

const std = @import("std");
const cli = @import("../cli.zig");
const account = @import("account.zig");
const session = @import("session.zig");
const flows = @import("flows.zig");
const tty = @import("tty.zig");

const Ctx = cli.Ctx;

/// Where a turn's model calls go, read once from the environment and this computer's settings, and the message
/// body that carries it. Every string lives as long as the arena given to `read`.
pub const Wire = struct {
    /// True in private mode, false on the hosted models, null when the server did not say.
    private: ?bool = null,
    base_url: []const u8 = "",
    model: []const u8 = "",
    api_key: []const u8 = "",
    think_base: []const u8 = "",
    think_model: []const u8 = "",
    think_key: []const u8 = "",
    prompt_base: []const u8 = "",
    prompt_model: []const u8 = "",
    prompt_key: []const u8 = "",
    garrett: bool = false,
    clef: bool = false,

    pub fn read(ctx: *Ctx, arena: std.mem.Allocator, garrett: bool, clef: bool) Wire {
        // provider fields come from the environment: NL_LLM_BASE_URL / NL_LLM_MODEL / NL_LLM_KEY. Blank base_url
        // means the server has no backend to call (a chat turn needs one), so if it's unset we default to a local
        // Ollama — the common local case — and let the user override via env.
        // With no NL_LLM_* set, the desk's chat model (cli.Ctx.bindDesk) is the CLI's too, when the server can resolve
        // it without a URL from us: a custom endpoint the desk names, or a Workers AI model behind the login.
        const desk_model = ctx.defModel();
        const desk_ok = desk_model.len > 0 and (ctx.defBase().len > 0 or std.mem.startsWith(u8, desk_model, "@cf/"));
        // In private mode, with neither, the first model found on this computer or in its settings (`garrett mode` lists
        // them) is used, so a running local runtime needs no configuration.
        const private = account.isPrivate(ctx);
        const named = ctx.environ.get("NL_LLM_BASE_URL") != null or ctx.environ.get("NL_LLM_MODEL") != null or desk_ok;
        const found: ?account.Endpoint = if (private == true and !named) account.firstFound(ctx, arena) else null;
        return .{
            .private = private,
            .base_url = ctx.environ.get("NL_LLM_BASE_URL") orelse (if (desk_ok) ctx.defBase() else if (found) |f| f.base else "http://127.0.0.1:11434/v1"),
            .model = ctx.environ.get("NL_LLM_MODEL") orelse (if (desk_ok) desk_model else if (found) |f| f.model else "gpt-oss:20b"),
            // The key belongs to the address beside it: it never goes to a server that was only found on a local port.
            .api_key = if (ctx.environ.get("NL_LLM_BASE_URL") != null) ctx.environ.get("NL_LLM_KEY") orelse "" else "",
            // MODEL TRIO (optional): route the calls that are not the agentic step at other models via
            // NL_LLM_THINK_* / NL_LLM_PROMPT_*. thinking = plan/reflect/compact/ctxsum/summary/lesson (planning plus
            // the mechanical transcript housekeeping); prompting = the one-line drive steps — the auto-loop's next
            // step, web-search query rewrites, stuck recovery. Any left unset stays "" and the server falls back to
            // the base model above (ModelTrio.pick) — a plain NL_LLM_* setup is unchanged. `veil help` documents it.
            .think_base = ctx.environ.get("NL_LLM_THINK_BASE_URL") orelse "",
            .think_model = ctx.environ.get("NL_LLM_THINK_MODEL") orelse "",
            .think_key = ctx.environ.get("NL_LLM_THINK_KEY") orelse "",
            .prompt_base = ctx.environ.get("NL_LLM_PROMPT_BASE_URL") orelse "",
            .prompt_model = ctx.environ.get("NL_LLM_PROMPT_MODEL") orelse "",
            .prompt_key = ctx.environ.get("NL_LLM_PROMPT_KEY") orelse "",
            .garrett = garrett,
            .clef = clef,
        };
    }

    /// The JSON body of one message: `text` as a fresh turn (loop=0), with tool calls handed to this computer.
    pub fn body(w: *const Wire, gpa: std.mem.Allocator, jb: *std.ArrayListUnmanaged(u8), text: []const u8) bool {
        const Field = struct { name: []const u8, value: []const u8 };
        const fields = [_]Field{
            .{ .name = "{\"text\":", .value = text },
            .{ .name = ",\"base_url\":", .value = w.base_url },
            .{ .name = ",\"model\":", .value = w.model },
            .{ .name = ",\"api_key\":", .value = w.api_key },
            // model trio: empty roles are sent as "" and the server falls back to the base model above.
            .{ .name = ",\"think_base_url\":", .value = w.think_base },
            .{ .name = ",\"think_model\":", .value = w.think_model },
            .{ .name = ",\"think_api_key\":", .value = w.think_key },
            .{ .name = ",\"prompt_base_url\":", .value = w.prompt_base },
            .{ .name = ",\"prompt_model\":", .value = w.prompt_model },
            .{ .name = ",\"prompt_api_key\":", .value = w.prompt_key },
        };
        for (fields) |f| {
            jb.appendSlice(gpa, f.name) catch return false;
            appendJsonStr(gpa, jb, f.value);
        }
        // client mode: the server delegates tool calls back to us and we run them locally.
        jb.appendSlice(gpa, ",\"tool_client\":true,\"loop\":0") catch return false;
        // Agent Garrett's belt, when asked for: the server derives the pair; a missing deployment is a turn without the verbs
        if (w.garrett) jb.appendSlice(gpa, ",\"garrett\":true") catch return false;
        // clef mode, when asked for: without the flag the server's default stands
        if (w.clef) jb.appendSlice(gpa, ",\"clef\":true") catch return false;
        jb.appendSlice(gpa, "}") catch return false;
        return true;
    }

    /// Which models answer, in a few words.
    pub fn modelLine(w: *const Wire, buf: []u8) []const u8 {
        // In private mode the server sends the turn where this says; on the hosted models it follows the account's
        // routing table and these settings are not used.
        if (w.private) |on| {
            if (!on) return "Agent Garrett's models, on your account";
            return std.fmt.bufPrint(buf, "private mode: {s} at {s}", .{ w.model, if (w.base_url.len > 0) w.base_url else "your Cloudflare login" }) catch "private mode";
        }
        return "model chosen by the server";
    }
};

/// The chat on a terminal that is already a live screen (the home screen opens it this way).
pub fn open(ctx: *Ctx, t: *tty.Tty, opts: session.Opts, garrett: bool, clef: bool) session.Leave {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const wire = Wire.read(ctx, arena.allocator(), garrett, clef);
    // On the hosted models a turn from a computer that is not signed in is refused: offer the sign-in first.
    if (wire.private == false and account.signedIn(ctx) == false) {
        t.say("");
        t.note(.warn, "This computer is not signed in to Agent Garrett, so its models will not answer yet.");
        if (t.pick(&.{}, &.{
            .{ .label = "Sign in now", .hot = 's' },
            .{ .label = "Not now", .hot = 'n' },
        }, 0)) |choice| {
            if (choice == 0) _ = flows.signIn(ctx, t);
        }
    }
    return session.run(ctx, t, &wire, opts);
}

/// `call`, `followConv`, `ensureServer`, and `unreachable_msg` are passed in from cli.zig so this file never
/// re-implements the HTTP path — it just composes the chat flow on top of them.
pub fn run(
    ctx: *Ctx,
    args: []const []const u8,
    call: cli.CallFn,
    followConv: *const fn (ctx: *Ctx, conv: []const u8, start: usize) void,
    ensureServer: *const fn (ctx: *Ctx) bool,
    unreachable_msg: *const fn (ctx: *Ctx) u8,
) u8 {
    // conversation id: explicit arg, else a fresh timestamp-free hex the server will create on first message.
    var conv_buf: [64]u8 = undefined;
    var conv: []const u8 = "";
    // `--say "<message>"` sends that message first; `--once` leaves after one turn (how `veil goal` runs);
    // `--garrett` puts the user's own Agent Garrett (Settings > Deploy Agent Garrett) on every turn's belt.
    var say: []const u8 = "";
    var once = false;
    var use_garrett = false;
    // `--clef` asks for clef mode on every turn: the turn's yes/no decisions go to Cloudflare's Clef model first.
    var use_clef = false;
    // `--plain` keeps the line-by-line form on a terminal too.
    var plain = false;
    {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "--say")) {
                if (i + 1 < args.len) {
                    say = args[i + 1];
                    i += 1;
                }
            } else if (std.mem.eql(u8, a, "--once")) {
                once = true;
            } else if (std.mem.eql(u8, a, "--garrett")) {
                use_garrett = true;
            } else if (std.mem.eql(u8, a, "--clef")) {
                use_clef = true;
            } else if (std.mem.eql(u8, a, "--plain")) {
                plain = true;
            } else if (a.len > 0 and a[0] != '-' and conv.len == 0) {
                const n = @min(a.len, conv_buf.len);
                @memcpy(conv_buf[0..n], a[0..n]);
                conv = conv_buf[0..n];
            }
        }
    }

    // A terminal gets the live screen: the server coming up, the sign-in and the chat are all drawn on it.
    if (!plain) if (tty.Tty.open(ctx)) |opened| {
        var t = opened;
        defer t.close();
        if (!flows.server(ctx, &t)) {
            t.close();
            return unreachable_msg(ctx);
        }
        _ = open(ctx, &t, .{ .conv = conv, .say = say, .once = once }, use_garrett, use_clef);
        return 0;
    };

    if (!ensureServer(ctx)) return unreachable_msg(ctx);
    if (conv.len == 0) {
        // mint a client-side id from the process — safeSeg-clean; the server creates the dir on first message.
        var rnd: [6]u8 = undefined;
        ctx.io.random(&rnd);
        const hex = std.fmt.bufPrint(&conv_buf, "cli{s}", .{std.fmt.bytesToHex(rnd, .lower)}) catch "clichat";
        conv = hex;
    }

    // One message and out (`--once`): its answer is the whole output, with no banner above it.
    if (!once) cli.out(
        \\garrett chat — conversation {s}
        \\  type a message and press enter. Each turn runs to its end before the next line is read.
        \\  /stop  interrupt the current turn      /new  start a fresh conversation
        \\  /quit  leave                            (Ctrl-C also exits)
        \\
    , .{conv});

    var wire_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer wire_arena.deinit();
    const wire = Wire.read(ctx, wire_arena.allocator(), use_garrett, use_clef);
    var mb: [400]u8 = undefined;
    if (!once) cli.out("  {s}\n", .{wire.modelLine(&mb)});
    if (wire.private == false and account.signedIn(ctx) == false) cli.out("  This computer is not signed in to Agent Garrett: run `garrett login` first.\n", .{});

    var stdin_buf: [4096]u8 = undefined;
    var said = false;
    while (true) {
        if (once and said) break;
        const line: []const u8 = if (say.len > 0 and !said) say else blk: {
            cli.out("\n> ", .{});
            break :blk readLine(ctx, &stdin_buf) orelse break; // EOF (Ctrl-D / closed pipe) ends the REPL
        };
        said = true;
        const msg = std.mem.trim(u8, line, " \r\n\t");
        if (msg.len == 0) continue;
        if (std.mem.eql(u8, msg, "/quit") or std.mem.eql(u8, msg, "/exit")) break;
        if (std.mem.eql(u8, msg, "/new")) {
            var rnd: [6]u8 = undefined;
            ctx.io.random(&rnd);
            conv = std.fmt.bufPrint(&conv_buf, "cli{s}", .{std.fmt.bytesToHex(rnd, .lower)}) catch conv;
            cli.out("(new conversation {s})\n", .{conv});
            continue;
        }
        if (std.mem.eql(u8, msg, "/stop")) {
            _ = postControl(ctx, call, conv, "{\"op\":\"stop\"}");
            cli.out("(stop requested)\n", .{});
            continue;
        }

        // send the message as a fresh turn (loop=0), then stream its frames to completion.
        var jb: std.ArrayListUnmanaged(u8) = .empty;
        defer jb.deinit(ctx.gpa);
        if (!wire.body(ctx.gpa, &jb, msg)) continue;

        const before = cli.convEnd(ctx, conv); // this turn's frames start here; earlier turns are not replayed
        var pb: [220]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}/messages", .{conv}) catch continue;
        const resp = call(ctx, "POST", path, jb.items, 30, false) catch {
            std.debug.print("(server unreachable — is it still running?)\n", .{});
            continue;
        };
        defer if (resp.body.len > 0) ctx.gpa.free(resp.body);
        if (resp.status == 409) {
            // A turn is already running there (a loop's tick, another window): the line goes into that turn, where
            // a command such as /loop stop is answered at once.
            var sb: std.ArrayListUnmanaged(u8) = .empty;
            defer sb.deinit(ctx.gpa);
            sb.appendSlice(ctx.gpa, "{\"op\":\"steer\",\"text\":") catch continue;
            appendJsonStr(ctx.gpa, &sb, msg);
            sb.append(ctx.gpa, '}') catch continue;
            if (!postControl(ctx, call, conv, sb.items)) {
                std.debug.print("(a turn is running in this conversation, and the line did not reach it)\n", .{});
                continue;
            }
            std.debug.print("(a turn is running in this conversation: the line was added to it)\n", .{});
        } else if (resp.status != 200 and resp.status != 201 and resp.status != 202) {
            const why = cli.jsonStr(ctx.gpa, resp.body, "err") orelse cli.jsonStr(ctx.gpa, resp.body, "error");
            defer if (why) |w| ctx.gpa.free(w);
            if (why) |w| std.debug.print("(send failed: {s})\n", .{w}) else std.debug.print("(send failed — HTTP {d})\n", .{resp.status});
            continue;
        }
        // stream the turn; a {done} frame returns. The turn streams to completion, then the next line is read.
        followConv(ctx, conv, before);
        cli.out("\n", .{});
    }
    return 0;
}

fn postControl(ctx: *Ctx, call: cli.CallFn, conv: []const u8, body: []const u8) bool {
    var pb: [220]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}/control", .{conv}) catch return false;
    const resp = call(ctx, "POST", path, body, 8, false) catch return false;
    if (resp.body.len > 0) ctx.gpa.free(resp.body);
    return resp.status == 200 or resp.status == 202;
}

/// Read one line from stdin (Io-based, byte at a time — fine for a line-oriented REPL). Returns null on EOF.
fn readLine(ctx: *Ctx, buf: []u8) ?[]const u8 {
    const stdin = std.Io.File.stdin();
    var n: usize = 0;
    while (n < buf.len) {
        var one: [1]u8 = undefined;
        var bufs = [_][]u8{&one};
        const got = stdin.readStreaming(ctx.io, &bufs) catch return if (n == 0) null else buf[0..n];
        if (got == 0) return if (n == 0) null else buf[0..n]; // EOF
        if (one[0] == '\n') return buf[0..n];
        buf[n] = one[0];
        n += 1;
    }
    return buf[0..n];
}

/// The user's typed or pasted line goes into `{"text":...}` and is parsed by the server. This was a
/// private copy that stopped at `\t` and let every other control byte through raw — so pasting
/// terminal output to ask about it (colour is ESC, 0x1B) built invalid JSON and the message simply
/// never sent. One escaper now (0055).
const appendJsonStr = cli.jstr;
