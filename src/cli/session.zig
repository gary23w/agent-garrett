//! cli/session.zig — the chat on a live terminal.
//!
//! One conversation, followed for as long as the screen is open: what the model is doing is one line drawn in
//! place (the step, the model's thinking as it streams, the tool that is running and what it was asked, how long it
//! has taken), each finished tool is one row, and the reply is set into the terminal's width as it arrives. The
//! line being typed stays at the foot the whole time, so a line sent while a turn runs reaches that turn, and
//! Escape stops it.
//!
//! The conversation is followed while idle too. A loop set here (`/loop`) sends its ticks from the server on its
//! own timer: they show as they happen, and so does anything else that writes to this conversation.
//!
//! Tools the server hands to this computer run on a thread of their own (`Jobs`), so the screen keeps moving and
//! keeps taking keys while a search or a fetch is out.

const std = @import("std");
const cli = @import("../cli.zig");
const ui = @import("ui.zig");
const tty = @import("tty.zig");
const chat = @import("chat.zig");
const account = @import("account.zig");
const flows = @import("flows.zig");
const sentinel = @import("sentinel.zig");
const vthread = @import("../threads.zig");
const bu = @import("../worker/browser/util.zig");
const commands = @import("chat_commands"); // the server's own slash commands: /loop, /goal, /help
const exec_tool = @import("exec_tool.zig");

const Ctx = cli.Ctx;
const Tty = tty.Tty;
const List = std.ArrayListUnmanaged(u8);

pub const Opts = struct {
    /// The conversation to open; a new one when empty.
    conv: []const u8 = "",
    /// Sent as the first message.
    say: []const u8 = "",
    /// Leave when the first turn has ended.
    once: bool = false,
};

pub const Leave = enum { quit, home };

/// The commands this screen answers itself. Everything else that starts with a slash goes to the server.
const Local = struct { text: []const u8, args: []const u8 = "", about: []const u8 };
const LOCAL = [_]Local{
    .{ .text = "/new", .about = "Start a fresh conversation" },
    .{ .text = "/stop", .about = "Stop the running turn" },
    .{ .text = "/usage", .about = "Your plan, what is left of it, and what you used" },
    .{ .text = "/buy", .about = "Buy AI credits" },
    .{ .text = "/plans", .about = "The plans and their prices" },
    .{ .text = "/plan", .args = "<name>", .about = "Start or change to a plan" },
    .{ .text = "/billing", .about = "Open your billing page" },
    .{ .text = "/login", .about = "Sign this computer in to Agent Garrett" },
    .{ .text = "/logout", .about = "Sign this computer out" },
    .{ .text = "/sentinel", .about = "Whether the sentinel is running, and its latest cases" },
    .{ .text = "/verbose", .about = "Show or hide the engine's own notes" },
    .{ .text = "/home", .about = "Back to the home screen" },
    .{ .text = "/quit", .about = "Leave" },
};

/// Work for the thread beside the screen: an event of the conversation that asks this computer for something (a
/// tool, a file), or a look at the account for the line at the foot.
const Jobs = struct {
    ctx: *Ctx,
    mu: std.Io.Mutex = .init,
    queue: std.ArrayListUnmanaged(Job) = .empty,
    stop: std.atomic.Value(bool) = .init(false),
    want_meter: std.atomic.Value(bool) = .init(false),
    /// The account line, written by the thread and read by the screen under `mu`.
    meter: [120]u8 = undefined,
    meter_len: usize = 0,
    meter_tone: ui.Tone = .dim,
    step: [220]u8 = undefined,
    step_len: usize = 0,
    signed_out: bool = false,
    meter_new: bool = false,
    /// The tool that is running, by its call's id, and whether it is to be ended. Written under `mu`.
    running: [96]u8 = undefined,
    running_len: usize = 0,
    halt: std.atomic.Value(bool) = .init(false),
    /// Calls the server took back before they were started here.
    dropped: [8][96]u8 = undefined,
    dropped_len: [8]usize = @splat(0),
    dropped_at: usize = 0,

    const Job = struct { conv: [64]u8 = undefined, conv_len: usize = 0, page: []u8 };

    fn worker(self: *Jobs) void {
        while (!self.stop.load(.acquire)) {
            var job: ?Job = null;
            self.mu.lockUncancelable(self.ctx.io);
            if (self.queue.items.len > 0) job = self.queue.orderedRemove(0);
            self.mu.unlock(self.ctx.io);
            if (job) |j| {
                cli.runDelegatedTools(self.ctx, j.conv[0..j.conv_len], j.page, .{ .of = self, .run = runTool });
                self.ctx.gpa.free(j.page);
                continue;
            }
            if (self.want_meter.swap(false, .acq_rel)) {
                self.readMeter();
                continue;
            }
            bu.sleepMs(15);
        }
    }

    fn push(self: *Jobs, conv: []const u8, page: []const u8) void {
        var j: Job = .{ .page = self.ctx.gpa.dupe(u8, page) catch return };
        j.conv_len = @min(conv.len, j.conv.len);
        @memcpy(j.conv[0..j.conv_len], conv[0..j.conv_len]);
        self.mu.lockUncancelable(self.ctx.io);
        defer self.mu.unlock(self.ctx.io);
        self.queue.append(self.ctx.gpa, j) catch self.ctx.gpa.free(j.page);
    }

    /// One handed-over tool. Null when it was ended or taken back.
    fn runTool(of: *anyopaque, conv: []const u8, id: []const u8, tool: []const u8, args: []const u8) ?[]u8 {
        const self: *Jobs = @ptrCast(@alignCast(of));
        if (id.len > self.running.len) return exec_tool.runTool(self.ctx, ".", tool, args); // it cannot be taken back by name
        {
            self.mu.lockUncancelable(self.ctx.io);
            defer self.mu.unlock(self.ctx.io);
            for (&self.dropped, self.dropped_len) |*d, n| if (n > 0 and std.mem.eql(u8, d[0..n], id)) return null;
            if (self.stop.load(.acquire)) return null;
            @memcpy(self.running[0..id.len], id);
            self.running_len = id.len;
            self.halt.store(false, .release);
        }
        defer {
            self.mu.lockUncancelable(self.ctx.io);
            self.running_len = 0;
            self.mu.unlock(self.ctx.io);
        }
        return exec_tool.runApart(self.ctx, conv, id, tool, args, &self.halt);
    }

    /// The server no longer waits for call `id` (the turn was stopped): end it, or never start it.
    fn cancel(self: *Jobs, id: []const u8) void {
        if (id.len == 0 or id.len > self.running.len) return;
        self.mu.lockUncancelable(self.ctx.io);
        defer self.mu.unlock(self.ctx.io);
        if (std.mem.eql(u8, self.running[0..self.running_len], id)) return self.halt.store(true, .release);
        @memcpy(self.dropped[self.dropped_at][0..id.len], id);
        self.dropped_len[self.dropped_at] = id.len;
        self.dropped_at = (self.dropped_at + 1) % self.dropped.len;
    }

    /// End whatever tool is running: no turn of this screen waits for it.
    fn haltAll(self: *Jobs) void {
        self.mu.lockUncancelable(self.ctx.io);
        defer self.mu.unlock(self.ctx.io);
        if (self.running_len > 0) self.halt.store(true, .release);
    }

    fn busy(self: *Jobs) bool {
        self.mu.lockUncancelable(self.ctx.io);
        defer self.mu.unlock(self.ctx.io);
        return self.running_len > 0;
    }

    /// What the account has left, as the one line under the typing line, and what ends a stop.
    fn readMeter(self: *Jobs) void {
        var arena = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer arena.deinit();
        var line: [120]u8 = undefined;
        var step: [220]u8 = undefined;
        var text: []const u8 = "";
        var next: []const u8 = "";
        var tone: ui.Tone = .dim;
        var out = false;
        const private = account.isPrivate(self.ctx) orelse false;
        if (!private) {
            if (account.peekAccount(self.ctx, arena.allocator(), false)) |a| {
                if (!a.signed_in) {
                    out = true;
                    text = "not signed in";
                    next = "Sign in: /login";
                    tone = .warn;
                } else if (a.known) {
                    var sb: [120]u8 = undefined;
                    if (a.stopLine(&sb)) |why| {
                        text = std.fmt.bufPrint(&line, "{s}", .{why}) catch "";
                        tone = .bad;
                        next = a.nextStep(&step, true) orelse "";
                    } else if (a.usageLine(&sb)) |u| {
                        text = std.fmt.bufPrint(&line, "{s}", .{u}) catch "";
                        if (a.left()) |l| if (l.level == .low) {
                            tone = .warn;
                        };
                    }
                }
            }
        } else text = "private mode";
        self.mu.lockUncancelable(self.ctx.io);
        defer self.mu.unlock(self.ctx.io);
        self.meter_len = @min(text.len, self.meter.len);
        @memcpy(self.meter[0..self.meter_len], text[0..self.meter_len]);
        self.step_len = @min(next.len, self.step.len);
        @memcpy(self.step[0..self.step_len], next[0..self.step_len]);
        self.meter_tone = tone;
        self.signed_out = out;
        self.meter_new = true;
    }
};

const Block = enum { none, user, reply, tools, note, summary };

const Live = struct {
    ctx: *Ctx,
    t: *Tty,
    wire: *const chat.Wire,
    opts: Opts,
    md: ui.Md,
    ed: ui.Editor,
    jobs: *Jobs,
    conv_buf: [64]u8 = undefined,
    conv_len: usize = 0,
    /// How far into the conversation's events this screen has read.
    from: usize = 0,
    /// A turn is running in this conversation.
    live: bool = false,
    /// The running turn was sent from this screen, so the tools it hands over are this screen's to run. Another
    /// window on the same conversation runs the ones of the turns it sent: run here too, a command would run twice.
    ours: bool = false,
    /// Since when the server has not answered, 0 while it does.
    lost_ms: i64 = 0,
    replying: bool = false,
    /// The reply being shown arrived as it was written, so the whole message that follows it is not shown again.
    streamed: bool = false,
    /// The words of the reply shown last as it was written. A turn that ends early sends them once more, whole.
    spoken: List = .empty,
    turn_ms: i64 = 0,
    status: List = .empty,
    think: List = .empty,
    tool: List = .empty,
    tool_name: List = .empty,
    echo: List = .empty,
    held: List = .empty,
    part: List = .empty,
    steps: u32 = 0,
    tools: u32 = 0,
    tok_in: u64 = 0,
    tok_out: u64 = 0,
    turns: u32 = 0,
    failed: bool = false,
    /// A stop was asked for and the turn has not ended yet. Said in the working row, never as a row of its own: a
    /// reply may be half written above it.
    stopping: bool = false,
    /// The stop ended a loop's own run, which stops the loop too. Said once the turn has ended.
    stopped_loop: bool = false,
    block: Block = .none,
    verbose: bool = false,
    dirty: bool = true,
    polled_ms: i64 = 0,
    drawn_ms: i64 = 0,
    meter: [120]u8 = undefined,
    meter_len: usize = 0,
    meter_tone: ui.Tone = .dim,
    step: [220]u8 = undefined,
    step_len: usize = 0,
    signed_out: bool = false,

    fn gpa(self: *Live) std.mem.Allocator {
        return self.ctx.gpa;
    }

    fn conv(self: *const Live) []const u8 {
        return self.conv_buf[0..self.conv_len];
    }

    fn newConv(self: *Live) void {
        var rnd: [6]u8 = undefined;
        self.ctx.io.random(&rnd);
        const hex = std.fmt.bufPrint(&self.conv_buf, "cli{s}", .{std.fmt.bytesToHex(rnd, .lower)}) catch "clichat";
        self.conv_len = hex.len;
        self.from = 0;
    }

    fn deinit(self: *Live) void {
        self.md.deinit();
        self.ed.deinit();
        for ([_]*List{ &self.spoken, &self.status, &self.think, &self.tool, &self.tool_name, &self.echo, &self.held, &self.part }) |l| l.deinit(self.gpa());
        // The thread ends after the job it is on, and its state stays allocated. A tool that is running is ended with
        // the screen: waited for a moment, because the program may exit right after this and would leave it behind.
        self.jobs.stop.store(true, .release);
        self.jobs.haltAll();
        var waited: usize = 0;
        while (self.jobs.busy() and waited < 100) : (waited += 1) bu.sleepMs(30);
    }

    // ------------------------------------------------------------------------------ rows above the foot

    /// A finished row of one kind. An empty row is put between two kinds, never inside one.
    fn put(self: *Live, kind: Block, text: []const u8) void {
        if (kind != self.block and self.block != .none) self.t.say("");
        self.block = kind;
        self.t.say(text);
        self.dirty = true;
    }

    fn putf(self: *Live, kind: Block, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.gpa(), fmt, args) catch return;
        defer self.gpa().free(text);
        self.put(kind, text);
    }

    /// Plain words, wrapped to the terminal, each row in one tone.
    fn wrapped(self: *Live, kind: Block, tone: ui.Tone, lead: []const u8, text: []const u8) void {
        var md = ui.Md.init(self.gpa(), .{ .ink = .none, .glyphs = self.t.look.glyphs }, self.t.width() -| ui.cols(lead));
        defer md.deinit();
        md.owes_mark = false;
        md.margin = 0;
        md.feed(text);
        md.finish();
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, md.take(), "\n"), '\n');
        var first = true;
        while (it.next()) |row| {
            if (first) {
                self.putf(kind, "{s}{s}{s}{s}", .{ lead, ui.sgr(self.t.look, tone), row, ui.plain(self.t.look) });
            } else {
                var pad: [16]u8 = undefined;
                const n = @min(ui.cols(lead), pad.len);
                @memset(pad[0..n], ' ');
                self.putf(kind, "{s}{s}{s}{s}", .{ pad[0..n], ui.sgr(self.t.look, tone), row, ui.plain(self.t.look) });
            }
            first = false;
        }
    }

    fn note(self: *Live, tone: ui.Tone, text: []const u8) void {
        self.wrapped(.note, tone, "  ", text);
    }

    fn flushReply(self: *Live) void {
        const rows = self.md.take();
        if (rows.len == 0) return;
        self.put(.reply, rows);
        self.md.taken();
    }

    fn beginReply(self: *Live) void {
        if (self.replying) return;
        self.md.width = self.t.width();
        self.md.begin();
        self.replying = true;
    }

    fn endReply(self: *Live) void {
        if (!self.replying) return;
        self.md.finish();
        self.flushReply();
        self.replying = false;
    }

    fn head(self: *Live) void {
        const look = self.t.look;
        var mb: [200]u8 = undefined;
        self.t.say("");
        self.t.sayf("  {s}{s}{s} {s}Agent Garrett{s} {s}{s} chat{s}", .{
            ui.sgr(look, .accent), ui.mark(look, .dot),       ui.plain(look),
            ui.sgr(look, .strong), ui.plain(look),            ui.sgr(look, .dim),
            ui.mark(look, .small_dot), ui.plain(look),
        });
        self.t.sayf("  {s}{s}{s}", .{ ui.sgr(look, .dim), self.wire.modelLine(&mb), ui.plain(look) });
        var hb: [200]u8 = undefined;
        const dot = ui.mark(look, .small_dot);
        self.t.note(.dim, std.fmt.bufPrint(&hb, "enter sends {s} esc stops a running turn {s} /help lists the commands {s} ctrl-c leaves", .{ dot, dot, dot }) catch "");
        self.block = .note;
    }

    // ------------------------------------------------------------------------------ the conversation's events

    /// Where the conversation's events end now. Asked as a size, in one request.
    fn end(self: *Live) usize {
        var pb: [220]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}/events?from={d}", .{ self.conv(), std.math.maxInt(u64) }) catch return 0;
        const resp = cli.call(self.ctx, "GET", path, null, 8, false) catch return cli.convEnd(self.ctx, self.conv());
        defer if (resp.body.len > 0) self.gpa().free(resp.body);
        if (resp.status != 200) return 0;
        const Size = struct { ok: bool = false, len: usize = 0 };
        const p = std.json.parseFromSlice(Size, self.gpa(), resp.body, .{ .ignore_unknown_fields = true }) catch return cli.convEnd(self.ctx, self.conv());
        defer p.deinit();
        return if (p.value.ok) p.value.len else cli.convEnd(self.ctx, self.conv());
    }

    /// Whether a turn is running in the conversation right now (one this screen did not start: a loop's tick).
    fn runningNow(self: *Live) bool {
        var pb: [220]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}", .{self.conv()}) catch return false;
        const resp = cli.call(self.ctx, "GET", path, null, 8, false) catch return false;
        defer if (resp.body.len > 0) self.gpa().free(resp.body);
        if (resp.status != 200) return false;
        const Conv = struct { live: bool = false };
        const p = std.json.parseFromSlice(Conv, self.gpa(), resp.body, .{ .ignore_unknown_fields = true }) catch return false;
        defer p.deinit();
        return p.value.live;
    }

    fn poll(self: *Live) void {
        var pb: [220]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}/events?from={d}", .{ self.conv(), self.from }) catch return;
        const resp = cli.call(self.ctx, "GET", path, null, 8, false) catch return self.unanswered();
        defer if (resp.body.len > 0) self.gpa().free(resp.body);
        self.lost_ms = 0;
        if (resp.status != 200 or resp.body.len == 0) return;
        // A page can end in the middle of a line. Only whole lines are taken; the rest is read again, whole, next time.
        const whole = if (resp.body[resp.body.len - 1] == '\n')
            resp.body.len
        else if (std.mem.lastIndexOfScalar(u8, resp.body, '\n')) |nl| nl + 1 else 0;
        const use = if (whole == 0 and resp.body.len >= (512 << 10)) resp.body else resp.body[0..whole];
        if (use.len == 0) return;
        var it = std.mem.splitScalar(u8, use, '\n');
        while (it.next()) |line| {
            // One at a time and in order: a page can hold the end of this screen's turn and the start of another's.
            if (self.ours and asksThisComputer(line)) self.jobs.push(self.conv(), line);
            self.frame(std.mem.trim(u8, line, " \r\t"));
        }
        self.from += use.len;
        self.flushReply();
        self.dirty = true;
    }

    /// How long the server may be silent before a running turn is given up.
    const LOST_MS: i64 = 10_000;

    /// The server did not answer. A turn cannot go on without it, so after a while the screen is given back.
    fn unanswered(self: *Live) void {
        const t = self.t.now();
        if (self.lost_ms == 0) self.lost_ms = t;
        if (!self.live or t - self.lost_ms < LOST_MS) return;
        self.endReply();
        self.wrapped(.note, .bad, "  ! ", "The garrett server stopped answering, so this turn ended here. `garrett doctor` checks it.");
        self.jobs.haltAll();
        self.over();
    }

    /// No turn is running any more.
    fn over(self: *Live) void {
        self.stopping = false;
        self.stopped_loop = false;
        self.live = false;
        self.ours = false;
        self.streamed = false;
        self.turns += 1;
        for ([_]*List{ &self.spoken, &self.status, &self.think, &self.tool, &self.tool_name, &self.echo }) |l| l.clearRetainingCapacity();
        self.dirty = true;
    }

    fn asksThisComputer(page: []const u8) bool {
        for ([_][]const u8{ "\"kind\":\"tool_request\"", "\"kind\":\"file_sync\"", "\"kind\":\"sync_request\"", "\"kind\":\"file_pull\"" }) |needle| {
            if (std.mem.indexOf(u8, page, needle) != null) return true;
        }
        return false;
    }

    /// A field's text for the screen: control characters in it are blanked.
    fn str(self: *Live, line: []const u8, field: []const u8) ?[]u8 {
        const text = cli.jsonStr(self.gpa(), line, field) orelse return null;
        ui.clean(text, 0);
        return text;
    }

    fn began(self: *Live) void {
        if (self.live) return;
        self.live = true;
        self.turn_ms = self.t.now();
        self.steps = 0;
        self.tools = 0;
        self.tok_in = 0;
        self.tok_out = 0;
        self.failed = false;
        self.stopping = false;
        self.stopped_loop = false;
    }

    fn set(list: *List, g: std.mem.Allocator, text: []const u8) void {
        list.clearRetainingCapacity();
        list.appendSlice(g, text) catch {};
    }

    fn frame(self: *Live, line: []const u8) void {
        if (line.len == 0) return;
        const g = self.gpa();
        const kind = self.str(line, "kind") orelse return;
        defer g.free(kind);
        const eql = std.mem.eql;
        if (eql(u8, kind, "token")) {
            const d = self.str(line, "delta") orelse return;
            defer g.free(d);
            self.began();
            self.beginReply();
            if (!self.streamed) self.spoken.clearRetainingCapacity();
            self.streamed = true;
            self.spoken.appendSlice(g, d) catch {};
            self.think.clearRetainingCapacity();
            set(&self.status, g, "writing");
            self.md.feed(d);
        } else if (eql(u8, kind, "reasoning")) {
            const d = self.str(line, "delta") orelse return;
            defer g.free(d);
            self.began();
            self.think.appendSlice(g, d) catch {};
            // only the end of it is ever shown: keep the last few hundred bytes
            if (self.think.items.len > 2048) {
                const keep = 512;
                std.mem.copyForwards(u8, self.think.items[0..keep], self.think.items[self.think.items.len - keep ..]);
                self.think.items.len = keep;
            }
        } else if (eql(u8, kind, "status")) {
            const text = self.str(line, "text") orelse return;
            defer g.free(text);
            self.began();
            self.think.clearRetainingCapacity();
            self.tool.clearRetainingCapacity();
            set(&self.status, g, text);
        } else if (eql(u8, kind, "message")) {
            const role = self.str(line, "role") orelse return;
            defer g.free(role);
            const content = self.str(line, "content") orelse return;
            defer g.free(content);
            if (eql(u8, role, "user")) {
                self.began();
                if (self.echo.items.len > 0 and eql(u8, std.mem.trim(u8, content, " \r\n\t"), self.echo.items)) {
                    self.echo.clearRetainingCapacity(); // this screen sent it and has shown it
                } else self.incoming(content);
            } else if (eql(u8, role, "assistant")) {
                if (!self.streamed and !cli.sameWords(content, self.spoken.items) and std.mem.trim(u8, content, " \r\n\t").len > 0) {
                    self.beginReply();
                    self.md.feed(content);
                    self.md.feed("\n");
                }
                self.endReply();
                self.streamed = false;
                self.spoken.clearRetainingCapacity();
            } else {
                self.endReply();
                self.note(.dim, content);
            }
        } else if (eql(u8, kind, "tool")) {
            const name = self.str(line, "tool") orelse return;
            defer g.free(name);
            const state = self.str(line, "state") orelse g.dupe(u8, "") catch return;
            defer g.free(state);
            self.began();
            if (eql(u8, state, "start")) {
                self.endReply();
                self.streamed = false;
                self.think.clearRetainingCapacity();
                set(&self.tool_name, g, name);
                self.tool.clearRetainingCapacity();
                if (self.str(line, "args")) |args| {
                    defer g.free(args);
                    if (ui.toolSubject(g, args)) |subject| {
                        defer g.free(subject);
                        self.tool.appendSlice(g, subject) catch {};
                    }
                }
            } else {
                const failed = std.mem.indexOf(u8, line, "\"ok\":false") != null;
                self.toolRow(name, if (eql(u8, name, self.tool_name.items)) self.tool.items else "", @intCast(cli.jsonNum(line, "ms")), !failed);
                self.tools += 1;
                self.tool_name.clearRetainingCapacity();
                self.tool.clearRetainingCapacity();
            }
        } else if (eql(u8, kind, "tool_cancel")) {
            const id = cli.jsonStr(g, line, "id") orelse return;
            defer g.free(id);
            self.jobs.cancel(id);
        } else if (eql(u8, kind, "error")) {
            const why = self.str(line, "err") orelse return;
            defer g.free(why);
            self.endReply();
            self.failed = true;
            self.wrapped(.note, .bad, "  ! ", why);
        } else if (eql(u8, kind, "usage")) {
            self.tok_in = cli.jsonNum(line, "tokens_in");
            self.tok_out = cli.jsonNum(line, "tokens_out");
        } else if (eql(u8, kind, "llm")) {
            self.steps += 1;
        } else if (eql(u8, kind, "goal")) {
            self.endReply();
            const status = self.str(line, "status") orelse g.dupe(u8, "") catch return;
            defer g.free(status);
            if (std.mem.indexOf(u8, line, "\"ended\":true") != null) {
                self.putf(.note, "  {s}goal ended: {s}, after {d} step(s), {d} improved{s}", .{ ui.sgr(self.t.look, .dim), status, cli.jsonNum(line, "iteration"), cli.jsonNum(line, "improved"), ui.plain(self.t.look) });
            } else {
                const outcome = self.str(line, "outcome") orelse g.dupe(u8, "") catch return;
                defer g.free(outcome);
                self.putf(.note, "  {s}goal step {d}: {s} {s} {d} improved so far{s}", .{ ui.sgr(self.t.look, .dim), cli.jsonNum(line, "iteration"), outcome, ui.mark(self.t.look, .small_dot), cli.jsonNum(line, "improved"), ui.plain(self.t.look) });
            }
        } else if (eql(u8, kind, "trace")) {
            if (!self.verbose) return;
            const text = self.str(line, "text") orelse return;
            defer g.free(text);
            const shown = ui.oneLine(g, text, self.t.width() -| 4);
            defer g.free(shown);
            self.putf(.note, "  {s}{s}{s}", .{ ui.sgr(self.t.look, .dim), shown, ui.plain(self.t.look) });
        } else if (eql(u8, kind, "done")) {
            self.endReply();
            if (self.stopping) self.putf(.summary, "  {s}stopped{s}", .{ ui.sgr(self.t.look, .warn), ui.plain(self.t.look) });
            self.summary();
            if (self.stopped_loop) self.note(.dim, "The loop is stopped with it: /loop resume starts it again.");
            self.over();
            self.jobs.want_meter.store(true, .release);
        }
    }

    /// A message this screen did not send: a loop's tick, or a line from another window on the same conversation.
    fn incoming(self: *Live, content: []const u8) void {
        const look = self.t.look;
        const first = std.mem.trim(u8, content[0 .. std.mem.indexOfScalar(u8, content, '\n') orelse content.len], " \r\t");
        // A loop's tick arrives marked "[loop tick 2 of 5] <the task>": shown as which tick it is, then the task.
        if (std.mem.startsWith(u8, first, "[loop tick")) if (std.mem.indexOfScalar(u8, first, ']')) |close| {
            const which = first[1..close];
            const task = ui.oneLine(self.gpa(), std.mem.trim(u8, first[close + 1 ..], " \t"), self.t.width() -| (7 + which.len));
            defer self.gpa().free(task);
            self.putf(.user, "{s}{s}{s} {s}{s}{s} {s}{s} {s}{s}", .{
                ui.sgr(look, .accent), ui.mark(look, .prompt),    ui.plain(look),
                ui.sgr(look, .title),  which,                     ui.plain(look),
                ui.sgr(look, .dim),    ui.mark(look, .small_dot), task,
                ui.plain(look),
            });
            return;
        };
        const shown = ui.oneLine(self.gpa(), first, self.t.width() -| 4);
        defer self.gpa().free(shown);
        self.putf(.user, "{s}{s} {s}{s}", .{ ui.sgr(look, .dim), ui.mark(look, .prompt), shown, ui.plain(look) });
    }

    fn toolRow(self: *Live, name: []const u8, subject: []const u8, ms: i64, ok: bool) void {
        const look = self.t.look;
        var tb: [24]u8 = undefined;
        const time = ui.took(&tb, ms);
        const name_cols = @max(ui.cols(name), 12);
        const room = self.t.width() -| (4 + name_cols + 2 + 2 + time.len);
        const what = ui.oneLine(self.gpa(), subject, room);
        defer self.gpa().free(what);
        var pad: [24]u8 = undefined;
        const n = @min(name_cols - ui.cols(name), pad.len);
        @memset(pad[0..n], ' ');
        self.putf(.tools, "  {s}{s}{s} {s}{s}  {s}{s}{s}{s}{s}", .{
            ui.sgr(look, if (ok) .good else .bad), ui.mark(look, if (ok) .done else .failed), ui.plain(look),
            name,                                  pad[0..n],                                  ui.sgr(look, .dim),
            what,                                  if (what.len > 0) "  " else "",             time,
            ui.plain(look),
        });
    }

    /// One quiet row when a turn ends: how long it took and what it used. A turn that made no model call (a command
    /// the server answered itself) has nothing to sum up.
    fn summary(self: *Live) void {
        if (self.steps == 0 and self.tok_in == 0 and self.tok_out == 0) return;
        const look = self.t.look;
        var tb: [24]u8 = undefined;
        var ib: [32]u8 = undefined;
        var ob: [32]u8 = undefined;
        var row: List = .empty;
        defer row.deinit(self.gpa());
        const dot = ui.mark(look, .small_dot);
        row.print(self.gpa(), "  {s}{s}", .{ ui.sgr(look, .dim), ui.took(&tb, self.t.now() - self.turn_ms) }) catch {};
        if (self.steps > 0) row.print(self.gpa(), " {s} {d} model step{s}", .{ dot, self.steps, if (self.steps == 1) "" else "s" }) catch {};
        if (self.tools > 0) row.print(self.gpa(), " {s} {d} tool{s}", .{ dot, self.tools, if (self.tools == 1) "" else "s" }) catch {};
        if (self.tok_in > 0 or self.tok_out > 0) row.print(self.gpa(), " {s} {s} tokens in, {s} out", .{ dot, ui.thousands(&ib, self.tok_in), ui.thousands(&ob, self.tok_out) }) catch {};
        row.appendSlice(self.gpa(), ui.plain(look)) catch {};
        self.put(.summary, row.items);
    }

    // ------------------------------------------------------------------------------ sending

    fn control(self: *Live, body: []const u8) ?[]u8 {
        var pb: [220]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}/control", .{self.conv()}) catch return null;
        const resp = cli.call(self.ctx, "POST", path, body, 8, false) catch return null;
        if (resp.status != 200 and resp.status != 202) {
            if (resp.body.len > 0) self.gpa().free(resp.body);
            return null;
        }
        return if (resp.body.len > 0) resp.body else self.gpa().dupe(u8, "{}") catch null;
    }

    /// False when the server could not be told.
    fn stop(self: *Live) bool {
        const reply = self.control("{\"op\":\"stop\"}") orelse {
            self.note(.warn, "The stop did not reach the server.");
            return false;
        };
        defer self.gpa().free(reply);
        self.stopping = true;
        // Stopping a loop's own run stops the loop with it.
        self.stopped_loop = std.mem.indexOf(u8, reply, "\"loop_stopped\":true") != null;
        self.dirty = true;
        return true;
    }

    /// Show a line the user sent, under the conversation so far.
    fn mine(self: *Live, text: []const u8) void {
        const look = self.t.look;
        const lead = std.fmt.allocPrint(self.gpa(), "{s}{s}{s} ", .{ ui.sgr(look, .accent), ui.mark(look, .prompt), ui.plain(look) }) catch return;
        defer self.gpa().free(lead);
        var rows: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (rows.items) |r| self.gpa().free(r);
            rows.deinit(self.gpa());
        }
        _ = ui.typedRows(self.gpa(), &rows, lead, text, text.len, self.t.width(), 40);
        for (rows.items) |r| self.put(.user, r);
    }

    /// Send `text` as a new turn. A turn that is already running takes it as a line into that turn instead. False
    /// when it did not go out.
    fn send(self: *Live, text: []const u8) bool {
        self.poll(); // what other windows did here is read first: none of it belongs to the turn this starts
        var jb: List = .empty;
        defer jb.deinit(self.gpa());
        if (!self.wire.body(self.gpa(), &jb, text)) return false;
        var pb: [220]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/api/v1/chat/convs/{s}/messages", .{self.conv()}) catch return false;
        const resp = cli.call(self.ctx, "POST", path, jb.items, 30, false) catch {
            self.note(.bad, "The garrett server did not answer. Is it still running? `garrett doctor` checks it.");
            return false;
        };
        defer if (resp.body.len > 0) self.gpa().free(resp.body);
        if (resp.status == 409) { // a turn began meanwhile (a loop's tick)
            self.steer(text, false);
            return true;
        }
        if (resp.status != 200 and resp.status != 201 and resp.status != 202) {
            const why = cli.jsonStr(self.gpa(), resp.body, "err") orelse cli.jsonStr(self.gpa(), resp.body, "error");
            defer if (why) |w| self.gpa().free(w);
            if (why) |w| self.wrapped(.note, .bad, "  ! ", w) else self.putf(.note, "  {s}! The server refused the message (HTTP {d}).{s}", .{ ui.sgr(self.t.look, .bad), resp.status, ui.plain(self.t.look) });
            return false;
        }
        set(&self.echo, self.gpa(), std.mem.trim(u8, text, " \r\n\t"));
        self.began();
        self.ours = true;
        set(&self.status, self.gpa(), "sending");
        self.polled_ms = 0;
        return true;
    }

    /// A line typed while a turn runs goes into that turn. A command the server answers at once is answered; a new
    /// loop or goal waits for the turn to end and is sent then.
    fn steer(self: *Live, text: []const u8, shown: bool) void {
        _ = shown;
        var jb: List = .empty;
        defer jb.deinit(self.gpa());
        jb.appendSlice(self.gpa(), "{\"op\":\"steer\",\"text\":") catch return;
        cli.jstr(self.gpa(), &jb, text);
        jb.append(self.gpa(), '}') catch return;
        const reply = self.control(jb.items) orelse {
            self.note(.warn, "That line did not reach the running turn.");
            return;
        };
        defer self.gpa().free(reply);
        if (std.mem.indexOf(u8, reply, "\"live\":false") != null) {
            set(&self.held, self.gpa(), text);
            if (self.live) self.note(.dim, "(sent when this turn ends)");
        } else if (std.mem.indexOf(u8, reply, "\"command\":true") == null) {
            self.note(.dim, "(added to the running turn)");
        }
        self.polled_ms = 0;
    }

    // ------------------------------------------------------------------------------ this screen's own commands

    const Did = enum { no, done, quit, home };

    fn help(self: *Live) void {
        const look = self.t.look;
        if (self.block == .note) self.t.say(""); // apart from a note right above it
        self.putf(.note, "  {s}On this screen{s}", .{ ui.sgr(look, .title), ui.plain(look) });
        for (LOCAL) |c| self.helpRow(c.text, c.args, c.about);
        self.putf(.note, "", .{});
        self.putf(.note, "  {s}In the conversation{s}", .{ ui.sgr(look, .title), ui.plain(look) });
        for (commands.all) |c| self.helpRow(c.text, c.args, c.about);
        self.putf(.note, "", .{});
        self.note(.dim, "A loop keeps running on the server with this screen open or closed, and shows here whenever it is open. A line sent while a turn runs is added to that turn; Escape stops it.");
    }

    fn helpRow(self: *Live, text: []const u8, args: []const u8, about: []const u8) void {
        const look = self.t.look;
        var pad: [28]u8 = undefined;
        const used = text.len + (if (args.len > 0) args.len + 1 else 0);
        const n = if (used < 24) 24 - used else 1;
        @memset(pad[0..n], ' ');
        const room = self.t.width() -| (4 + used + n);
        const shown = ui.oneLine(self.gpa(), about, room);
        defer self.gpa().free(shown);
        self.putf(.note, "    {s}{s}{s}{s}{s}{s}{s}{s}", .{ text, if (args.len > 0) " " else "", args, pad[0..n], ui.sgr(look, .dim), shown, ui.plain(look), "" });
    }

    /// Run one of the plain commands from this screen: its lines print under the conversation.
    fn plain(self: *Live, comptime f: anytype, args: []const []const u8) void {
        self.t.rest();
        cli.out("\n", .{});
        cli.outMargin("  ");
        _ = f(self.ctx, args);
        cli.outMargin("");
        self.block = .note;
        self.dirty = true;
    }

    fn local(self: *Live, line: []const u8) Did {
        const eql = std.mem.eql;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const word = it.next() orelse return .no;
        const rest = std.mem.trim(u8, it.rest(), " \t");
        if (eql(u8, word, "/quit") or eql(u8, word, "/exit") or eql(u8, word, "/q")) return .quit;
        if (eql(u8, word, "/home")) return .home;
        if (eql(u8, word, "/help") or eql(u8, word, "/commands") or eql(u8, word, "/?")) {
            self.help();
            return .done;
        }
        if (eql(u8, word, "/new")) {
            if (self.live) {
                self.note(.warn, "A turn is running here. Stop it first (Escape), or wait for it.");
                return .done;
            }
            self.newConv();
            self.note(.dim, "(new conversation)");
            return .done;
        }
        if (eql(u8, word, "/stop")) {
            if (self.live) {
                _ = self.stop();
            } else self.note(.dim, "Nothing is running.");
            return .done;
        }
        if (eql(u8, word, "/verbose")) {
            self.verbose = !self.verbose;
            self.note(.dim, if (self.verbose) "The engine's notes are shown." else "The engine's notes are hidden.");
            return .done;
        }
        if (eql(u8, word, "/usage")) {
            self.plain(account.usage, &.{});
            self.jobs.want_meter.store(true, .release);
            return .done;
        }
        if (eql(u8, word, "/plans")) {
            self.plain(account.billing, &.{"plans"});
            return .done;
        }
        if (eql(u8, word, "/buy") or eql(u8, word, "/billing") or eql(u8, word, "/plan")) {
            if (eql(u8, word, "/plan") and rest.len == 0) {
                self.plain(account.billing, &.{"plans"});
                return .done;
            }
            self.t.rest(); // the lines waiting above the foot first: what prints next starts under them
            cli.out("\n", .{});
            const what: []const u8 = if (eql(u8, word, "/buy")) "credits" else if (eql(u8, word, "/plan")) "plan" else "manage";
            _ = flows.billing(self.ctx, self.t, what, rest);
            self.block = .note;
            self.jobs.want_meter.store(true, .release);
            return .done;
        }
        if (eql(u8, word, "/login")) {
            _ = flows.signIn(self.ctx, self.t);
            self.block = .note;
            self.jobs.want_meter.store(true, .release);
            return .done;
        }
        if (eql(u8, word, "/logout")) {
            self.plain(account.logout, &.{});
            self.jobs.want_meter.store(true, .release);
            return .done;
        }
        if (eql(u8, word, "/sentinel")) {
            var words: [6][]const u8 = undefined;
            var n: usize = 0;
            var parts = std.mem.tokenizeAny(u8, rest, " \t");
            while (parts.next()) |p| {
                if (n < words.len) {
                    words[n] = p;
                    n += 1;
                }
            }
            // Switching it on asks for consent, and a question from this screen is asked on this screen.
            var agreed = false;
            for (words[0..n]) |w| if (eql(u8, w, "--yes") or eql(u8, w, "-y")) {
                agreed = true;
            };
            if (n > 0 and eql(u8, words[0], "on") and !agreed) {
                var mode: []const u8 = "";
                for (words[0..n], 0..) |w, i| if (eql(u8, w, "--mode") and i + 1 < n) {
                    mode = words[i + 1];
                };
                _ = flows.sentinelOn(self.ctx, self.t, mode);
                self.block = .note;
            } else self.plain(sentinel.cmd, words[0..n]);
            return .done;
        }
        return .no;
    }

    fn submit(self: *Live) ?Leave {
        const typed = std.mem.trim(u8, self.ed.str(), " \r\n\t");
        if (typed.len == 0) {
            self.ed.clear();
            return null;
        }
        const text = self.gpa().dupe(u8, typed) catch return null;
        defer self.gpa().free(text);
        self.ed.sent();
        self.mine(text);
        if (text[0] == '/') switch (self.local(text)) {
            .quit => return .quit,
            .home => return .home,
            .done => return null,
            .no => {},
        };
        if (self.live) self.steer(text, true) else _ = self.send(text);
        return null;
    }

    /// Tab on a command being typed finishes it when one command starts that way.
    fn complete(self: *Live) void {
        const typed = self.ed.str();
        if (typed.len < 2 or typed[0] != '/' or std.mem.indexOfScalar(u8, typed, ' ') != null) return;
        var hit: ?[]const u8 = null;
        var many = false;
        for (LOCAL) |c| if (std.mem.startsWith(u8, c.text, typed)) {
            if (hit != null and !std.mem.eql(u8, hit.?, c.text)) many = true;
            hit = c.text;
        };
        for (commands.all) |c| if (std.mem.startsWith(u8, c.text, typed) and std.mem.indexOfScalar(u8, c.text, ' ') == null) {
            if (hit != null and !std.mem.eql(u8, hit.?, c.text)) many = true;
            hit = c.text;
        };
        if (hit == null or many) return;
        const full = std.fmt.allocPrint(self.gpa(), "{s} ", .{hit.?}) catch return;
        defer self.gpa().free(full);
        self.ed.set(full);
    }

    fn onKey(self: *Live, k: ui.Key) ?Leave {
        self.dirty = true;
        if (k == .tab) {
            self.complete();
            return null;
        }
        switch (self.ed.key(k)) {
            .send => return self.submit(),
            .escape => if (self.live) {
                _ = self.stop();
            },
            // The first one stops the turn. A second one, or one the server cannot be told about, leaves.
            .interrupt => if (!self.live or self.stopping or !self.stop()) return .quit,
            .leave => return .quit,
            .clear => cli.out(ui.ESC ++ "[2J" ++ ui.ESC ++ "[H", .{}),
            else => {},
        }
        return null;
    }

    // ------------------------------------------------------------------------------ the foot

    fn takeMeter(self: *Live) void {
        const j = self.jobs;
        j.mu.lockUncancelable(self.ctx.io);
        defer j.mu.unlock(self.ctx.io);
        if (!j.meter_new) return;
        j.meter_new = false;
        self.meter_len = j.meter_len;
        @memcpy(self.meter[0..self.meter_len], j.meter[0..j.meter_len]);
        self.step_len = j.step_len;
        @memcpy(self.step[0..self.step_len], j.step[0..j.step_len]);
        self.meter_tone = j.meter_tone;
        self.signed_out = j.signed_out;
        self.dirty = true;
    }

    fn draw(self: *Live) void {
        const look = self.t.look;
        const g = self.gpa();
        var r = self.t.rows();
        defer r.deinit();
        if (self.live) {
            if (self.replying) {
                self.md.partial(&self.part);
                if (self.part.items.len > 0) r.add(self.part.items);
            }
            if (r.list.items.len > 0 or self.block != .none) r.add("");
            if (self.stopping) {
                self.t.working(&r, "stopping", self.turn_ms);
            } else if (self.tool_name.items.len > 0) {
                const text = std.fmt.allocPrint(g, "{s}  {s}", .{ self.tool_name.items, self.tool.items }) catch "";
                defer if (text.len > 0) g.free(text);
                self.t.working(&r, text, self.turn_ms);
            } else if (self.think.items.len > 0) {
                // the end of what the model is thinking, on one line
                const room = self.t.width() -| 24;
                var flat: List = .empty;
                defer flat.deinit(g);
                flat.appendSlice(g, self.think.items) catch {};
                ui.clean(flat.items, ' ');
                var from: usize = 0;
                while (ui.cols(flat.items[from..]) > room and from < flat.items.len) from += ui.charLen(flat.items[from..]);
                const text = std.fmt.allocPrint(g, "thinking  {s}", .{flat.items[from..]}) catch "";
                defer if (text.len > 0) g.free(text);
                self.t.working(&r, text, self.turn_ms);
            } else self.t.working(&r, if (self.status.items.len > 0) self.status.items else "working", self.turn_ms);
        }
        r.add("");
        const lead = std.fmt.allocPrint(g, "{s}{s}{s} ", .{ ui.sgr(look, .accent), ui.mark(look, .prompt), ui.plain(look) }) catch return;
        defer g.free(lead);
        const first = r.list.items.len;
        const short = self.t.height() < 24; // a short window: fewer rows kept at the foot
        const place = ui.typedRows(g, &r.list, lead, self.ed.str(), self.ed.cur, self.t.width(), if (short) 3 else 8);
        self.foot(&r, if (short) 3 else 6);
        self.t.draw(r.slice(), .{ .row = first + place.row, .col = place.col });
        self.drawn_ms = self.t.now();
        self.dirty = false;
    }

    /// Under the typing line: the commands that start the way the line does, or what the account has left.
    fn foot(self: *Live, r: *Tty.Rows, most: usize) void {
        const look = self.t.look;
        const typed = self.ed.str();
        if (typed.len > 0 and typed[0] == '/' and std.mem.indexOfScalar(u8, typed, '\n') == null) {
            var shown: usize = 0;
            for (LOCAL) |c| if (shown < most and std.mem.startsWith(u8, c.text, typed)) {
                self.hint(r, c.text, c.args, c.about);
                shown += 1;
            };
            for (commands.all) |c| if (shown < most and std.ascii.startsWithIgnoreCase(c.text, typed)) {
                self.hint(r, c.text, c.args, c.about);
                shown += 1;
            };
            if (shown > 0) return;
        }
        const dot = ui.mark(look, .small_dot);
        if (self.live) {
            r.addf("  {s}esc stops this turn {s} a line sent now is added to it{s}", .{ ui.sgr(look, .dim), dot, ui.plain(look) });
            return;
        }
        if (self.step_len > 0) {
            r.addf("  {s}{s}{s} {s}{s} {s}{s}", .{ ui.sgr(look, self.meter_tone), self.meter[0..self.meter_len], ui.plain(look), ui.sgr(look, .dim), dot, self.step[0..self.step_len], ui.plain(look) });
        } else if (self.meter_len > 0) {
            r.addf("  {s}/help {s}{s} {s}{s}{s}", .{ ui.sgr(look, .dim), dot, ui.plain(look), ui.sgr(look, self.meter_tone), self.meter[0..self.meter_len], ui.plain(look) });
        } else r.addf("  {s}/help{s}", .{ ui.sgr(look, .dim), ui.plain(look) });
    }

    fn hint(self: *Live, r: *Tty.Rows, text: []const u8, args: []const u8, about: []const u8) void {
        const look = self.t.look;
        var pad: [28]u8 = undefined;
        const used = text.len + (if (args.len > 0) args.len + 1 else 0);
        const n = if (used < 22) 22 - used else 1;
        @memset(pad[0..n], ' ');
        const shown = ui.oneLine(self.gpa(), about, self.t.width() -| (2 + used + n));
        defer self.gpa().free(shown);
        r.addf("  {s}{s}{s}{s}{s}{s}{s}", .{ text, if (args.len > 0) " " else "", args, pad[0..n], ui.sgr(look, .dim), shown, ui.plain(look) });
    }
};

/// The chat, on a live terminal, until the user leaves it.
pub fn run(ctx: *Ctx, t: *Tty, wire: *const chat.Wire, opts: Opts) Leave {
    const jobs = ctx.gpa.create(Jobs) catch return .quit;
    jobs.* = .{ .ctx = ctx };
    cli.quiet_tools = true; // the rows of this screen say what a tool did; nothing else may print over them
    if (vthread.spawn("cli-jobs", Jobs.worker, .{jobs})) |th| th.detach() else |_| {}
    var s: Live = .{
        .ctx = ctx,
        .t = t,
        .wire = wire,
        .opts = opts,
        .md = ui.Md.init(ctx.gpa, t.look, t.width()),
        .ed = ui.Editor.init(ctx.gpa),
        .jobs = jobs,
    };
    defer s.deinit();
    if (opts.conv.len > 0) {
        s.conv_len = @min(opts.conv.len, s.conv_buf.len);
        @memcpy(s.conv_buf[0..s.conv_len], opts.conv[0..s.conv_len]);
        s.from = s.end();
        if (s.runningNow()) {
            s.began();
            s.note(.dim, "A turn is running in this conversation: it shows from here on.");
        }
    } else s.newConv();
    s.head();
    jobs.want_meter.store(true, .release);
    if (opts.say.len > 0) {
        s.mine(opts.say);
        if (!s.send(opts.say) and opts.once) {
            s.draw(); // why it did not go out
            return .quit;
        }
    }
    while (true) {
        if (t.gone()) return .quit;
        const now = t.now();
        while (t.key()) |k| {
            if (s.onKey(k)) |leave| return leave;
        }
        if (now - s.polled_ms >= @as(i64, if (s.live) 120 else 1500)) {
            s.polled_ms = now;
            s.poll();
        }
        if (!s.live and s.held.items.len > 0) {
            // a new loop or goal typed while a turn ran: it goes out now that the turn has ended
            const text = ctx.gpa.dupe(u8, s.held.items) catch "";
            s.held.clearRetainingCapacity();
            if (text.len > 0) {
                defer ctx.gpa.free(text);
                _ = s.send(text);
            }
        }
        if (opts.once and s.turns > 0 and !s.live) return .quit;
        s.takeMeter();
        if (s.dirty or (s.live and now - s.drawn_ms >= 80)) s.draw();
        t.nap();
    }
}
