//! veil-desk — the native desktop dashboard for nl-veil: a borderless (own-chrome) raylib window styled in
//! the web UI's Tokyo Night palette. Same-machine companion — a background poller thread owns io and reads
//! the run directories directly, while this (main) thread runs raylib and draws the Store. Deploy swarms,
//! chat/monitor/stop them, and watch the live event console + metrics.

const std = @import("std");
const vthread = @import("threads.zig"); // every thread: small Windows stack commit + a name (threads.zig)
const builtin = @import("builtin");
const nap = @import("nap.zig");
const storm = @import("storm.zig");
pub const updater = @import("updater.zig");
pub const distribution = @import("distribution.zig");
const rl = @import("raylib");
extern fn rlDrawRenderBatchActive() callconv(.c) void;
const t = @import("theme.zig");
const store_mod = @import("store.zig");
const dashboard = @import("dashboard_chat");
const webapp = @import("webapp.zig");
const scan = @import("scan.zig");
const garrett_setup = @import("garrett.zig");
const inference = @import("inference.zig"); // hosted or private, the routing table, what it used
const poller_mod = @import("poller.zig");
const chat_mod = @import("chat.zig");
const llm = @import("llm.zig");
const tray_mod = @import("tray.zig");
const catalog = @import("catalog.zig");
const md = @import("mdutil.zig");
const rsvp = @import("rsvp.zig"); // RSVP in the chat: the anchored word and the reading-speed pacer
const watchdog = @import("watchdog.zig");
const textedit = @import("textedit.zig"); // the text, caret, selection and undo behind every input
const winplace = @import("winplace.zig"); // where the window was left, and where it can be opened now
const log = @import("log.zig");
const assets = @import("assets.zig");
const roles_mod = @import("roles.zig");
const term = @import("term.zig"); // the micro-console's terminal model (parse, wrap, copy, prompt, colours)
const commands = @import("chat_commands"); // the table behind the command list, shared with the engine's /help

const Store = store_mod.Store;
const Tab = store_mod.Tab;

// This Zig's Windows net layer maps a refused localhost connection to error.Unexpected, which we handle
// (server offline); silence the diagnostic trace so the 1Hz liveness probe doesn't spam stderr.
pub const std_options: std.Options = .{ .unexpected_error_tracing = false };

// The server spawns us with `.stderr = .ignore`, so a ReleaseSafe panic (bounds violation, unreachable,
// unwrapped null) dies SILENTLY — the log just stops mid-turn and the fault is lost. Install a panic handler
// that appends the panic message + return address to a durable file BEFORE the normal panic path runs, so a
// recurrence is pinpointable regardless of how the desk was launched. Best-effort and allocation-free — we
// may be in a corrupt state.
pub const panic = std.debug.FullPanic(deskPanic);

extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;

// Re-entry guard: writeCrashReport walks the stack + reads the PDB, which itself can fault on a truly corrupt
// heap — that would re-enter deskPanic and recurse forever. The first entrant writes the report; a re-entrant
// panic (the reporter faulted) skips straight to abort. The bare header is flushed BEFORE the risky trace, so
// even a reporter fault leaves the panic message + address on disk.
var panicking = std.atomic.Value(bool).init(false);

fn deskPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (!panicking.swap(true, .seq_cst)) writeCrashReport(msg, first_trace_addr);
    std.debug.defaultPanic(msg, first_trace_addr); // preserve the normal stderr trace + abort
}

/// Write the panic message, addresses, AND a SYMBOLICATED stack trace to a durable file. The desk is spawned
/// with stderr ignored, so defaultPanic's trace vanishes; this puts file:line frames on disk regardless of how
/// the desk was launched. Module base + RVA are logged too, so even a stripped-PDB build's bare address can be
/// mapped later. Best-effort: the header is flushed first, then the trace is attempted (guarded against a
/// reporter fault by `panicking` above).
fn writeCrashReport(msg: []const u8, ra: ?usize) void {
    // The app's gpa may be corrupt mid-panic, so stand up a throwaway blocking Io on the page allocator
    // (lock-free VirtualAlloc, no shared state). Skip deinit: we abort in defaultPanic right after.
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .stack_size = vthread.io_stack_size });
    const io = threaded.io();
    const base = @intFromPtr(GetModuleHandleW(null)); // this module's load base → RVA = ret_addr - base
    // The desk's cwd varies (repo root, zig-out/bin, Explorer double-click) and createFile makes no parent
    // dirs — a single hardcoded "data/..." path once made a live crash INVISIBLE from the wrong cwd. Try each
    // known data location, then the cwd itself; the first that opens gets the report.
    for ([_][]const u8{ "data/desk-panic.log", "../data/desk-panic.log", "../../data/desk-panic.log", "desk-panic.log" }) |p| {
        const f = std.Io.Dir.cwd().createFile(io, p, .{}) catch continue;
        defer f.close(io);
        var buf: [8 << 10]u8 = undefined;
        var fw = f.writer(io, &buf);
        const w = &fw.interface;
        if (ra) |a|
            w.print("=== desk PANIC === {s} (ret_addr=0x{x} base=0x{x} rva=0x{x})\n", .{ msg, a, base, a -% base }) catch {}
        else
            w.print("=== desk PANIC === {s} (ret_addr=? base=0x{x})\n", .{ msg, base }) catch {};
        w.flush() catch {}; // header is durable now, before the risky symbolication
        // Best-effort symbolicated backtrace (reads the co-located PDB). A fault here re-enters deskPanic →
        // the `panicking` guard sends it to abort, so the flushed header survives.
        std.debug.writeCurrentStackTrace(.{ .first_address = ra }, .{ .writer = w, .mode = .no_color }) catch {};
        w.flush() catch {};
        return;
    }
}

const WIN_W = 1220;
const WIN_H = 820;
/// Idle tick while the desk is hidden (5 Hz). Not a target-FPS value — the hidden path skips EndDrawing
/// and paces itself — and it sits well inside the watchdog's stall window, so `beat(.idle_start)` keeps
/// catching a genuine freeze while the desk is away.
const HIDDEN_SLEEP_MS: u64 = 200;
const TITLE_H = 34;
const TAB_H = 38;

// The empty transcript has the same grid pitch as the browser workspace.
const CHAT_GRID_CELL: f32 = 22;
const CHAT_GRID_ALPHA: u8 = 58;

// Titlebar interactive zones — ONE definition shared by drawTitlebar (pixels) and handleWindowChrome
// (drag hit-test) so the drag zone and the rendered rects can't drift apart.
fn tbFileRect() t.Rect {
    return .{ .x = 36, .y = 5, .width = 46, .height = TITLE_H - 10 };
}
/// The site's half filled circle, at the site's 19 pixels.
var mode_icon: ?rl.Texture2D = null;
fn drawModeIcon(x: f32, y: f32, c: t.Color) void {
    if (mode_icon == null) mode_icon = assets.modeIcon();
    const tex = mode_icon orelse return;
    rl.drawTexturePro(tex, .{ .x = 0, .y = 0, .width = @floatFromInt(tex.width), .height = @floatFromInt(tex.height) }, .{ .x = x, .y = y, .width = 19, .height = 19 }, .{ .x = 0, .y = 0 }, 0, c);
}

fn tbThemeRect() t.Rect {
    return .{ .x = 90, .y = 5, .width = 78, .height = TITLE_H - 10 };
}

const WindowButtons = struct {
    const Button = enum { minimize, maximize, close };
    const all = std.enums.values(Button);
    const width = 46;
    const total_width = width * all.len;

    hot: ?Button = null,
    held: ?Button = null,

    fn rect(sw: f32, button: Button) t.Rect {
        const index: f32 = @floatFromInt(@intFromEnum(button));
        return .{ .x = sw - total_width + index * width, .y = 0, .width = width, .height = TITLE_H };
    }

    fn hit(sw: f32, mp: t.Vec2) ?Button {
        for (all) |button| {
            if (rl.checkCollisionPointRec(mp, rect(sw, button))) return button;
        }
        return null;
    }

    // Only a release over the original button activates it. Dragging across a
    // neighbour or out of the window must not light up or fire another action.
    fn update(self: *WindowButtons, over: ?Button, pressed: bool, down: bool) ?Button {
        if (pressed) self.held = over;
        self.hot = if (down and self.held != over) null else over;
        if (down) return null;
        defer self.held = null;
        return if (self.held == over) over else null;
    }
};

test "title bar buttons share edges and stay flush with the corner" {
    for ([_]f32{ 760, 1221, 1920 }) |sw| {
        const left = sw - WindowButtons.total_width;
        try std.testing.expect(WindowButtons.hit(sw, .{ .x = left - 1, .y = 0 }) == null);
        try std.testing.expect(WindowButtons.hit(sw, .{ .x = sw - 1, .y = TITLE_H }) == null);
        for (WindowButtons.all, 0..) |button, i| {
            const x = left + @as(f32, @floatFromInt(i * WindowButtons.width));
            try std.testing.expect(WindowButtons.hit(sw, .{ .x = x, .y = 0 }) == button);
            try std.testing.expect(WindowButtons.hit(sw, .{ .x = x + WindowButtons.width - 1, .y = TITLE_H - 1 }) == button);
        }
    }
}

test "title bar hover follows the pointer and only a matching release clicks" {
    var buttons = WindowButtons{};
    for (WindowButtons.all) |button| {
        try std.testing.expect(buttons.update(button, false, false) == null);
        try std.testing.expect(buttons.hot == button and buttons.held == null);
        try std.testing.expect(buttons.update(button, true, true) == null);
        try std.testing.expect(buttons.hot == button and buttons.held == button);
        try std.testing.expect(buttons.update(button, false, false) == button);
        try std.testing.expect(buttons.update(button, false, false) == null);
    }
    _ = buttons.update(.maximize, true, true);
    try std.testing.expect(buttons.update(.close, false, true) == null);
    try std.testing.expect(buttons.hot == null);
    try std.testing.expect(buttons.update(.close, false, false) == null);
    _ = buttons.update(.close, true, true);
    try std.testing.expect(buttons.update(null, false, false) == null);
    try std.testing.expect(buttons.hot == null and buttons.held == null);
}

const InnerTab = enum { console, details, files };
const DdKind = enum { none, provider, model, style, minutes, stack, mode, chat_provider, chat_byok, chat_model, think_provider, think_byok, think_model, prompt_provider, prompt_byok, prompt_model, sched_model, chat_role };

/// A catalog edit must never silently retarget the Workers AI switch.
const WORKERS_AI_IDX: u8 = blk: {
    for (catalog.providers, 0..) |p, i| {
        if (std.mem.eql(u8, p.key, "workers-ai")) break :blk @intCast(i);
    }
    @compileError("models.yaml no longer ships a 'workers-ai' provider");
};

const ChatInner = enum { chat, metrics, files }; // the Chat center-pane inner tabs
const RightTab = enum { activity, tasks, memory }; // the right pane's inner tabs (Swarm activity | Tasks | Memory)
const SchedInner = enum { tasks, build }; // the Tasks tab's inner tabs (task list | builder form)
const SwarmInner = enum { live, deploy, lineages }; // the Swarm tab's inner tabs (live view | deploy form | lineages)
const ChatsInner = enum { chats, sched }; // the chat LEFT pane's inner tabs (conversations | scheduled tasks)
const PaneDrag = enum { none, left, right, console }; // which divider is being drag-resized (else none)

/// UI-thread-only interaction state (the Store holds the machine's state; this holds the cursor's).
const Ui = struct {
    tab: Tab = .dashboard,
    inner: InnerTab = .console,
    focus: Focus = .none,
    input_active: bool = false, // handleKeys/editField set this when they consume a keystroke — drives FPS
    tot_frames: u32 = 0, // frames of snappy 60fps remaining after the last activity (activity-gated redraw)
    // Chat message render-height cache: word-wrapping every message twice per frame (measure + draw) pins a
    // CPU core on long chats. Cache heights; recompute only when the message set or wrap width changes.
    // INCREMENTAL: per-row fingerprints (mh_mfp) so a change re-measures only the changed/new rows (re-wrapping
    // the WHOLE transcript on every few-hundred-ms server commit scaled cost with history length × commit rate).
    mh: [store_mod.MAX_CHAT_MSGS]f32 = undefined,
    mh_mfp: [store_mod.MAX_CHAT_MSGS]u64 = undefined,
    mh_count: usize = 0,
    mh_width: f32 = 0,
    mh_scale: f32 = 0,
    mh_mono: bool = false,
    mh_fp: u64 = 0,
    // live-stream measure cache: the growing preview only re-wraps when its length actually changed (not
    // every frame at 30-60fps while busy).
    stream_h: f32 = 0,
    stream_h_len: usize = std.math.maxInt(usize),
    stream_h_fp: u64 = 0,
    // SMOOTH REVEAL, paced by latency: how much of the in-flight reply is on screen, and the arrival cadence it
    // is paced to (see Reveal). Dumping each poll batch at once made a slow reply appear in visible jumps, and
    // draining each batch FASTER than the next arrives made it chunk-pause-chunk; the pacer measures how the
    // text is arriving and types at that pace, so the flow is unbroken at a brisk model's rate and a slow one's.
    reveal: Reveal = .{},
    // RSVP (rsvp.zig, rsvpFrame): the reading-speed pacers and what they are typing.
    rv_live: rsvp.Pace = .{}, // the live reply
    rv_play: rsvp.Pace = .{}, // a committed row being typed out: a reply the reader has not finished, or a replay
    rv_uid: u32 = 0, // that row (0 = none)
    rv_manual: bool = false, // the user asked for it (the replay chip): it runs until it is done or they stop it
    rv_show: usize = 0, // bytes of that row on screen
    rv_stream: bool = false, // the live pacer owns a reply right now
    rv_at: usize = 0, // where the answer began in the live reply last frame (after any quoted reasoning)
    rv_typed: usize = 0, // bytes of the answer typed from the live reply
    rv_tail: [48]u8 = undefined, // the last of them, to find the place again in the committed message
    rv_tail_len: usize = 0,
    rv_typed_t: f64 = -1e9, // when the live reply last had some of its answer on screen
    rv_live_t: f64 = -1e9, // when a turn was last seen running
    rv_conv_key: u64 = 0, // the conversation all of this belongs to (0 = RSVP is off)
    rv_conv_t: f64 = 0, // when it was opened: history that loads right after is not a new reply
    rv_seen_uid: u32 = 0, // the newest row already accounted for
    rv_h: f32 = 0, // measured height of the partly typed row
    rv_h_len: usize = std.math.maxInt(usize),
    rv_key: u64 = 0, // the anchored word that is growing in, and since when
    rv_t0: f64 = 0,
    // EXPANDED ROWS (tool calls + reasoning traces), keyed by the stable ChatMsg.uid rather than by row index.
    // Index keying was wrong twice over: the message array shifts under the UI (a reasoning trace is INSERTED
    // before the answer it produced; the 64-slot ring evicts from the front), so an open block popped shut and
    // whatever row inherited the index opened in its place. And it was ONE slot, so expanding a tool chip
    // slammed shut the reasoning the user was mid-read of. This is a set: what you open stays open.
    open_uids: [store_mod.MAX_CHAT_MSGS]u32 = [_]u32{0} ** store_mod.MAX_CHAT_MSGS,
    open_n: usize = 0,
    // A newly-arrived reasoning trace AUTO-EXPANDS: the thinking streams live as a blockquote, and folding it
    // into a one-line chip the instant it commits yanks away what the user is reading. Traces at or below this
    // watermark are history — those stay collapsed until the user asks for them.
    thought_uid_hi: u32 = 0,
    open_conv_key: u64 = 0, // which conversation the open set belongs to (switch → drop it, don't re-open by uid)
    chat: Field = .{},
    // Chat tab
    c_input: Field = .{},
    c_attach: Attach = .{}, // optional image attachment for the next send (drop/paste → thumbnail chip in the composer)
    attach_seq: u32 = 0, // monotonic counter for scratch paste-image filenames (Date-free; resets across restarts, fine for a scratch dir)
    c_rename: Field = .{},
    c_renaming: bool = false, // the active conversation's title is being edited in the left pane
    chat_scroll: f32 = 0,
    chat_follow: bool = true,
    chat_reflow: bool = false,
    chat_view_h: f32 = 0,
    chat_sb_drag: bool = false, // the transcript's scrollbar thumb is being dragged (vScrollbar)
    chat_sb_grab: f32 = 0, // where inside the thumb the drag took hold (px from its top)
    conv_sb_drag: bool = false, // the Chats list's scrollbar thumb is being dragged
    conv_sb_grab: f32 = 0,
    tasks_seen: usize = 0, // delegated tasks shown last frame — a rise from zero surfaces the Tasks tab once
    run_task: [160]u8 = undefined, // the RUNNING foreground task's id this frame ("cancel" by the status line names it)
    run_task_len: usize = 0,
    chat_inner: ChatInner = .chat, // center pane: conversation | Metrics (perf graphs) | Files (this chat's build dir)
    chat_file_scroll: f32 = 0, // scroll offset for the chat Files content viewer
    chat_file_hscroll: f32 = 0, // HORIZONTAL scroll offset (px) for the chat Files content viewer
    chat_file_hgrab: bool = false, // dragging the Files viewer horizontal scrollbar thumb
    chat_file_list_scroll: f32 = 0, // scroll offset (px) for the chat Files LEFT file list
    llm_scroll: f32 = 0, // Dashboard LLM BREAKDOWN vertical scroll (the model list can exceed its panel)
    metrics_scroll: f32 = 0, // chat Metrics vertical scroll (one block PER MODEL — a trio never fits the panel)
    tbl_hscroll: [4]TblHScroll = .{ .{}, .{}, .{}, .{} }, // per chat-table horizontal scroll (content-keyed FIFO)
    tbl_hgrab: u64 = 0, // id of the chat table whose h-scrollbar thumb is being dragged (0 = none)
    msg_thumbs: [8]MsgThumb = .{ .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{} }, // path-keyed transcript-image texture cache (FIFO)
    pane_drag: PaneDrag = .none, // which side-panel divider is being dragged (drag-to-resize)
    prefer_right_pane: bool = false, // last opened sidebar wins when both cannot fit
    right_tab_picked: bool = false, // the user chose a right-pane tab: a starting task no longer switches it
    right_tab: RightTab = .activity, // right pane: Swarm activity | Memory (durable keys/logins/prefs)
    mem_scroll: f32 = 0, // scroll offset for the Memory tab list
    conv_scroll: f32 = 0, // scroll offset for the Chats list (left pane)
    chats_inner: ChatsInner = .chats, // left pane inner tabs: conversations | scheduled tasks
    con_scroll: [2]f32 = .{ 0, 0 }, // micro-console scrollback per tab (You/Veil): wrapped lines back from the tail; 0 = follow
    cast_scroll: f32 = 0, // swarm-activity live console: events back from the tail; 0 = follow
    sel_msg: ?usize = null, // chat text selection: which message (null = none), and the [anchor,cursor) flat range
    sel_anchor: usize = 0,
    sel_cursor: usize = 0,
    sel_dragging: bool = false,
    // Settings: chat model provider fields
    s_model: Field = .{},
    s_url: Field = .{},
    clear_keys_confirm: bool = false,
    s_ckey: Field = .{},
    s_garrett: Field = .{}, // transient dashboard key, never persisted in desktop settings
    web_page: enum { logins, registration, connection } = .logins,
    web_email: Field = .{},
    web_password: Field = .{},
    web_confirm: ?webapp.Login = null,
    web_allow_confirm: bool = false,
    web_refresh: bool = true,
    settings_grab: f32 = 0,
    s_stack: Field = .{}, // the name of the model stack being built
    stacks: StackPanel = .{},
    s_cfacct: Field = .{}, // Cloudflare account id (chat BYOK, when the provider needs one)
    s_tkey: Field = .{}, // MODEL TRIO: thinking-role api key entry (non-unified panel)
    s_pkey: Field = .{}, // MODEL TRIO: prompting-role api key entry (non-unified panel)
    s_seeded: bool = false, // provider fields copied from the store once (after the chat thread loads)
    // Settings: server target (host empty = this machine)
    s_host: Field = .{},
    s_port: Field = .{},
    srv_seeded: bool = false, // host/port copied from the store once (after loadSettings finishes)
    // deploy form
    d_name: Field = .{},
    d_key: Field = .{},
    d_cfacct: Field = .{}, // Cloudflare account id (Deploy form, when the provider needs one)
    d_goal: Field = .{},
    d_gateway: Field = .{},
    d_lineage: Field = .{}, // optional lineage id: re-casts with the same id share one memory (lineage.zig)
    d_provider: usize = 0,
    d_model: usize = 0,
    d_use_default: bool = false, // deploy PROVIDER slot 0: inherit the client's configured chat LLM
    d_private: bool = false, // the form was last drawn in private mode: entering it selects that slot once
    d_minds: i32 = 3,
    d_minutes: usize = 3, // index into catalog.minutes
    d_style: usize = 0,
    d_stack: usize = 0,
    d_mode: usize = 0,
    d_population: bool = false,
    d_encrypt: bool = false,
    // RSI dials (mirror the deploy wizard's swarm.json knobs)
    d_autonomy_full: bool = true,
    d_internet: bool = true,
    d_gap: bool = true,
    d_breakout: bool = false,
    d_psyche: bool = false,
    d_garrett: bool = false,
    swarm_inner: SwarmInner = .live, // Swarm tab: live view | the deploy form (Deploy folded in as an inner tab)
    lin_scroll: f32 = 0, // Swarm tab Lineages view
    // live-reply activity tracking (drives the thinking mark's energy): the stream's last seen length +
    // the wall time it last GREW. Updated at the one live renderMsg call site each frame.
    live_len_prev: usize = 0,
    live_change_t: f64 = -10,
    // chat input drag-resize (the grab strip above the input row) + transcript select-all state
    input_extra: f32 = 0,
    input_dragging: bool = false,
    conv_selected: bool = false, // Ctrl+A on the transcript: the WHOLE conversation is the copy target
    // Settings page scroll (content outgrows the window at larger text sizes)
    settings_drag: bool = false,
    settings_page: usize = 0,
    agent_tab: AgentTab = .account, // Settings > Agent: the account, the sentinel, or its cases
    agent_enter: bool = false, // the page was just opened: it starts where something waits for the owner
    settings_colw: f32 = 720,
    settings_scroll: f32 = 0,
    settings_h: f32 = 0, // content height measured last frame — the scroll clamp
    // Tasks tab: task list + builder form ("once" fires at now+N; "every" repeats; "daily" at HH:MM)
    sched_inner: SchedInner = .tasks,
    sched_scroll: f32 = 0,
    sc_name: Field = .{},
    sc_prompt: Field = .{},
    sc_details: Field = .{},
    sc_kind: usize = 0, // 0 once / 1 every N min / 2 daily at — mirrors the wire "kind"
    sc_once_min: i32 = 30, // once: run this many minutes from submit
    sc_every_min: i32 = 30, // every: interval minutes
    sc_hour: i32 = 9, // daily: HH
    sc_minute: i32 = 0, // daily: MM
    sc_enabled: bool = true,
    // per-task provider override (all three blank at create = snapshot the chat provider from Settings)
    sc_base: Field = .{},
    sc_model: Field = .{},
    sc_key: Field = .{},
    // edit mode: non-empty = the builder form is EDITING this existing task (save → POST /sched/:id)
    sc_edit_id: [64]u8 = [_]u8{0} ** 64,
    sc_edit_id_len: u8 = 0,
    sc_original: SchedTiming = .{},
    // micro-console (below the swarm activity): dual-tab shell
    con_tab: u8 = 0, // 0 = You, 1 = Veil (the AI's tab)
    con_input: Field = .{},
    // You-shell command HISTORY: a ring of past commands, browsed with Up/Down exactly like a real prompt.
    con_hist: [32][512]u8 = undefined,
    con_hist_len: [32]usize = [_]usize{0} ** 32,
    con_hist_total: usize = 0, // monotonically increasing push count; slot = total % ring size
    con_hist_back: usize = 0, // 0 = the live draft; N = N entries back into history
    con_hist_draft: [512]u8 = undefined, // the in-progress text saved when browsing starts (Down restores it)
    con_hist_draft_len: usize = 0,
    // The terminal's mouse selection, in visual rows/columns of its grid (valid for the tab, width and
    // scrollback it was made over: a narrower pane, a cleared or trimmed scrollback, or another tab drops it).
    con_sel_a: term.Pos = .{ .row = 0, .col = 0 },
    con_sel_b: term.Pos = .{ .row = 0, .col = 0 },
    con_sel_on: bool = false, // a selection exists (copy it with Ctrl+C or a right-click)
    con_sel_drag: bool = false, // the left button is dragging one out
    con_sel_tab: u8 = 0,
    con_sel_cols: usize = 0,
    con_sel_len: usize = 0,
    con_cols_pub: u16 = 0, // the column count last published to the Store (re-published only on a change)
    con_comp: ConComp = .{},
    con_seen_len: usize = 0, // the prompt line's length + caret last frame: an edit scrolls back to the prompt
    con_seen_cur: usize = 0,
    // Files tab view state
    file_scroll: f32 = 0,
    file_list_scroll: f32 = 0, // scroll offset (px) for the swarm Files LEFT file list
    // deploy dropdowns
    open_dd: DdKind = .none,
    sentinel: SentinelPanel = .{},
    dd_rect: t.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    dd_scroll: f32 = 0, // scroll offset (rows) for a long dropdown list
    // THE COMMAND LIST over the message box (chat_commands): what is offered follows the text in the box, so only
    // the choice and whether the list was closed are kept
    cmd_sel: usize = 0,
    cmd_moved: bool = false, // the person moved the choice, so Enter takes it
    cmd_shut_at: usize = 0, // closed by Escape or by a choice, at this length of the text; 0 = not closed
    cmd_len: usize = 0, // the text's length when the choice was last set back to the top
    cmd_ate_enter: bool = false, // the list used this frame's Enter, so the message box must not send
    cmd_box: t.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 }, // the message box, as last drawn
    cmd_list: t.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 }, // the list, as last drawn
    cmd_scroll: usize = 0,
    // window chrome
    win_buttons: WindowButtons = .{},
    dragging: bool = false,
    drag_grab_x: f32 = 0, // mouse-in-window offset captured at drag start (absolute-tracking, not delta)
    drag_grab_y: f32 = 0,
    resizing: bool = false,
    file_menu: bool = false,
    // THE SPLIT: close_req ends the PROCESS (and with it the in-process server) and is now written by
    // exactly two things — File>Quit and tray Quit. hide_req only puts the window away; the titlebar X and
    // an OS close gesture raise it, and `hidden` is the state the loop's idle path reads. Before this, all
    // four exits meant the same thing, so closing the desk took the server down with it.
    close_req: bool = false,
    hide_req: bool = false,
    hidden: bool = false,
    // manual maximize/restore (the window is undecorated, so we drive it ourselves): on maximize we save the
    // current rect and grow to fill the monitor; on restore we write the saved rect back.
    win_max: bool = false,
    saved_x: i32 = 0,
    saved_y: i32 = 0,
    saved_w: i32 = 0,
    saved_h: i32 = 0,
    snapshot_path: [768]u8 = undefined,
    snapshot_len: usize = 0,
    show_log: bool = false, // F12 debug overlay
    // log console
    log_scroll: f32 = 0,
    log_follow: bool = true,
    details_scroll: f32 = 0, // swarm Details tab: the goal + config + blueprint can outgrow the panel

    const Focus = enum { none, chat, d_name, d_key, d_cfacct, d_goal, d_gateway, d_lineage, c_input, c_rename, s_model, s_url, s_ckey, s_garrett, web_email, web_password, s_stack, s_cfacct, s_tkey, s_pkey, s_host, s_port, con_input, sc_name, sc_prompt, sc_details, sc_base, sc_model, sc_key };
    // Per chat-table horizontal-scroll offset (px), keyed by a content hash so it survives vertical scroll +
    // stream-settle. A tiny FIFO (see tblScrollOff): a new table evicts the oldest.
    const TblHScroll = struct { id: u64 = 0, off: f32 = 0 };
    // One decoded transcript-image thumbnail texture, keyed by a hash of its source path. A small FIFO (see
    // msgThumb): a new image evicts + unloads the oldest slot. MAIN/GL THREAD ONLY (renderMsg's draw pass).
    const MsgThumb = struct { id: u64 = 0, tex: ?rl.Texture2D = null, w: i32 = 0, h: i32 = 0 };
    /// Tab completion in the You shell: the line as it stood before the first Tab, the entries that matched the
    /// word under the caret, and which one is in the line now. Repeated Tab / Shift+Tab cycle; any other edit
    /// (the line no longer equals what the last completion produced) starts over.
    const ConComp = struct {
        n: usize = 0, // matches (0 = no completion in progress)
        i: usize = 0, // the match in the line now
        names: [64][128]u8 = undefined,
        name_len: [64]u8 = [_]u8{0} ** 64,
        is_dir: [64]bool = [_]bool{false} ** 64,
        head: [512]u8 = undefined, // the line before the completed word
        head_len: usize = 0,
        tail: [512]u8 = undefined, // the line after the caret
        tail_len: usize = 0,
        dir: [256]u8 = undefined, // the directory part of the word, as typed
        dir_len: usize = 0,
        quote: u8 = 0, // the quote the word opened with (0 when bare)
        shown: [1024]u8 = undefined, // the line the last completion produced
        shown_len: usize = 0,
    };

    const Field = textedit.Field;
    // One optional image attachment for the next send. The SOURCE file path (drop target or a scratch PNG we
    // export a pasted clipboard image to) rides the command ring to the chat thread; `tex` is a small GL
    // thumbnail (main-thread only) for the composer chip. base64 is done on the chat thread from `path`.
    const Attach = struct {
        path: [512]u8 = [_]u8{0} ** 512,
        path_len: u16 = 0,
        tex: ?rl.Texture2D = null,
        w: i32 = 0,
        h: i32 = 0,
        fn pathStr(a: *const Attach) []const u8 {
            return a.path[0..a.path_len];
        }
        fn clear(a: *Attach) void {
            if (a.tex) |tx| rl.unloadTexture(tx);
            a.tex = null;
            a.path_len = 0;
            a.w = 0;
            a.h = 0;
        }
    };
};

var ui: Ui = .{};

/// Entry point for the STANDALONE veil-desk binary (`cd desk && zig build`), kept for development: run the
/// dashboard on its own against an already-running server. The shipped app does NOT come through here — the
/// GUI is compiled into `veil` and src/main.zig calls runApp directly (see below).
pub fn main() !void {
    return runApp(null, null);
}

/// The server an attaching desk drives. src/main.zig's data-dir claim (config/datalock.zig) hands this down when it
/// finds the data dir already served by another veil: that server's port, read from its lock record, on the local
/// loopback (`host` empty), which reaches a holder bound to 127.0.0.1 or 0.0.0.0 alike. Pinned for the run:
/// seedSettings writes it into the Store before the chat thread starts, and that thread's settings.json loader
/// leaves port and host alone (Settings.target_pinned), so a persisted target cannot point this desk at a server
/// that is not the one holding its data dir. Measured 2026-10-15: without it a holder on another port read as
/// "server down" in the desk that had just been told to attach to it.
pub const AttachTarget = struct {
    port: u16,
    host: []const u8 = "",
    /// Whether the process that serves the data dir has ended. The desk then closes, and `serverEnded` says why, so its
    /// caller can start the app again with a server of its own instead of leaving a window with nothing behind it.
    gone: ?*const fn () bool = null,
};

var server_ended = false;

/// Whether the last runApp returned because the server it was a client of had ended.
pub fn serverEnded() bool {
    return server_ended;
}

/// THE GUI. Owns the raylib window and must run on the process's MAIN thread — raylib's window creation and
/// event pump are main-thread-only on macOS and unreliable off it elsewhere. Returns when the user closes the
/// window; in-process that return IS the app's shutdown signal (src/main.zig then stops httpz and exits).
///
/// `data_dir` pins the server's already-resolved data directory. The standalone binary passes null and falls
/// back to seedSettings' CWD-relative probe ("data", "../data", ...), which is right for a dev checkout
/// launched from the repo. In-process there is no such guarantee — `veil` can be started from anywhere — so
/// the server hands down the absolute path it resolved from its own executable location. Without this the
/// desk would probe relative to the user's shell CWD and quietly find no <data>/.desktop_key.
///
/// `attach` names the server this desk is a client of when another veil already serves `data_dir` (AttachTarget);
/// null = the configured target (settings.json, else 8787 on the loopback), which is every other start: the
/// standalone binary, and the one-process app whose server is in this very process.
pub fn runApp(data_dir: ?[]const u8, attach: ?AttachTarget) !void {
    const gpa = std.heap.c_allocator;

    // carry the real process environ so spawned children (curl, explorer) get a working environment.
    // async_limit: at the default (cpu-1) ceiling io.async DEGRADES TO INLINE on the caller — every httpc
    // timeout race then blocks its calling thread for request+timeout, and a saturated pool froze the window
    // (poller probes inline on whoever calls them). Losing race timers hold slots ~5-8s each on Windows, so
    // the default saturates under ordinary polling; a high ceiling only spawns threads when actually needed.
    // stack_size: those pool threads take the same small Windows stack commit as every desk thread (threads.zig).
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = llm.osEnviron(), .async_limit = .limited(256), .stack_size = vthread.io_stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    ui_io = io; // the console's Tab completion lists a directory from the draw code

    var store = Store{};
    seedSettings(&store, gpa, io, data_dir, attach);
    store.family_on = familyEnvOn(gpa);
    ui.d_name.len = seedName(&ui.d_name.buf);

    var poller = poller_mod.Poller{ .io = io, .gpa = gpa, .store = &store };
    const th = try vthread.spawn("desk-poller", poller_mod.Poller.run, .{&poller});
    defer {
        poller.stop.store(true, .monotonic);
        th.join();
    }

    // The chat worker is the third thread (model turns + swarm casting); it owns its own Io instance so
    // the poller's cadence and the chat's long-running streams never contend.
    var chat_threaded = std.Io.Threaded.init(gpa, .{ .environ = llm.osEnviron(), .async_limit = .limited(256), .stack_size = vthread.io_stack_size });
    defer chat_threaded.deinit();
    var chat_worker = chat_mod.Chat{ .io = chat_threaded.io(), .gpa = gpa, .store = &store };
    const cth = try vthread.spawn("desk-chat", chat_mod.Chat.run, .{&chat_worker});
    defer {
        chat_worker.stop.store(true, .monotonic);
        cth.join();
    }

    // Borderless: we draw our own title bar (drag / File / minimize / close). Resizable stays on so the
    // grip in the corner can drive setWindowSize. 60fps focused so scrolling/typing/hover feel instant; we
    // drop to a low idle FPS when the window is in the background (heat control) below.
    // window_always_run is the other half of the minimized-hang fix (see the idle path in the frame loop).
    // Without it raylib's PollInputEvents spins on `while (minimized) glfwWaitEvents()` and BLOCKS, so
    // skipping the draw alone would only move the stall from EndDrawing into the poll — same frozen thread,
    // same Not Responding, different line number. hideDesk already had to clear the minimized state before
    // hiding for exactly this reason; with the flag set, that is belt-and-braces rather than load-bearing.
    rl.setConfigFlags(.{ .window_resizable = true, .window_undecorated = true, .window_always_run = true });
    rl.setTraceLogLevel(.warning);
    var pdb: [512]u8 = undefined;
    const place_dir = blk: {
        store.lock();
        defer store.unlock();
        const dd = store.settings.dataDir();
        const n = @min(dd.len, pdb.len);
        @memcpy(pdb[0..n], dd[0..n]);
        break :blk pdb[0..n];
    };
    const left_at = winplace.load(gpa, io, place_dir);
    rl.initWindow(if (left_at) |p| p.rect.w else WIN_W, if (left_at) |p| p.rect.h else WIN_H, garrett_setup.product);
    // A WINDOW IS NOT GUARANTEED. A virtual machine, a Remote Desktop session, or a box running the
    // Microsoft Basic Display Adapter has no OpenGL 3.3, and GLFW simply fails to create one. raylib
    // reports that through a trace log — which a DOUBLE-CLICKED veil has nowhere to print, having just
    // relaunched itself with CREATE_NO_WINDOW (see detachOwnConsole in the server's main). The old path
    // then fell straight through windowShouldClose() on the very first frame, returned, and the caller
    // shut the server down and exited: the user double-clicked and saw precisely nothing happen.
    // Report it instead, so the caller can keep the server up and say where the web UI is. Checked
    // BEFORE the closeWindow defer is registered — there is no window to close.
    if (!rl.isWindowReady()) return error.WindowUnavailable;
    defer rl.closeWindow();
    // Straight away, before the fonts load: the window is on screen from here on.
    var place = winplace.Keeper{ .saved = openPlace(left_at) };
    place.seen = place.saved;
    defer keepPlace(io, place_dir, &place, true); // before closeWindow: the window still answers
    defer t.deinit();
    defer storm.deinit();
    defer if (mode_icon) |tex| rl.unloadTexture(tex);
    // Escape is raylib's default EXIT key, but here it's the "unfocus the input" key (handleKeys) — leaving
    // it as the exit key would quit the app whenever someone escapes a text field.
    rl.setExitKey(.null);
    rl.setTargetFPS(60);

    // Real TTFs replace raylib's blocky default: a proportional UI font + a monospace console font. Load at
    // a HIGH base size (48) and generate mipmaps + TRILINEAR filtering so downscaling to 11..22px picks the
    // right mip level and stays crisp (loading near the render size, or bilinear-minifying a 48px glyph to
    // 12px, leaves small text blurry). Mipmaps + trilinear is the standard raylib recipe for multi-size fonts.
    var ui_loaded = false;
    var mono_loaded = false;
    if (loadUiFont(false)) |f| {
        var fm = f;
        rl.genTextureMipmaps(&fm.texture);
        rl.setTextureFilter(fm.texture, .trilinear);
        t.setFont(fm);
        ui_loaded = true;
    }
    if (assets.brandFont(.mono, 44, glyph_set[0..], monoCandidates()) orelse loadFontAt(monoCandidates(), 44)) |f| {
        var fm = f;
        rl.genTextureMipmaps(&fm.texture);
        rl.setTextureFilter(fm.texture, .trilinear);
        t.setMono(fm);
        mono_loaded = true;
    }
    applyChatVariantFonts(false, false); // bold + italic chat faces; the settings reconcile below re-applies
    // Window + taskbar icon from assets/icon48x48.png (with a procedural fallback).
    const icon = makeIcon();
    rl.setWindowIcon(icon);
    rl.unloadImage(icon);

    if (data_dir != null) updater.start(rl.getWindowHandle());
    var clean_quit = false;
    defer if (data_dir != null) {
        store.lock();
        const automatic = store.settings_loaded and store.settings.auto_update;
        store.unlock();
        updater.finish(automatic and clean_quit);
    };

    var tray: tray_mod.Tray = .{};
    tray.init(garrett_setup.product);
    defer tray.deinit();
    // Nothing may hide the window unless a live icon exists to bring it back. A tray that failed to
    // register — or the POSIX stub, whose init reports success while every method is a no-op — keeps the
    // old behavior, where the close button quits.
    const can_hide = tray.canHide();
    if (!can_hide) {
        const d = tray.diag();
        log.warn("tray icon unavailable (reg={d} hwnd={} add={} err={d}) — the close button quits the app, as before", .{ d.reg, d.hwnd, d.add, d.err });
    }

    {
        store.lock();
        const dd = store.settings.dataDir();
        const tk = store.settings.token_len;
        const pt = store.settings.port;
        log.info("veil-desk start; data={s} port={d} token={d}b fonts(ui={} mono={})", .{ dd, pt, tk, ui_loaded, mono_loaded });
        store.unlock();
    }

    syncThemeFromStore(&store, gpa, io);

    // AUTOMATION HOOK — poll <data>/.veil-desk/SIM.txt: whenever it exists AND the chat is idle + connected,
    // send its contents as a chat message and delete it. Drives multi-turn steering sims with zero synthetic
    // UI input (a borderless window delivers that unreliably); no trigger file = normal run (no-op). `sim_mode`
    // (set once any trigger fires) holds 30fps so a headless, unfocused run's turn/cast poll stays responsive.
    var sim_ticks: u32 = 0;
    var sim_mode = false;

    var auto_selected = false;
    // FRAME WATCHDOG: a UI freeze leaves no panic, no dump and no stack — Windows just logs
    // "stopped interacting with Windows and was closed" and kills us (twice in one day on this machine).
    // The only witness possible is a thread that is NOT the frozen one, so start one; it costs two relaxed
    // atomic stores per frame and turns the next freeze into a log line naming the section it died in.
    {
        // The stall record goes to {data}/desk-hang.log, written straight through on each stall — log.zig's
        // ring only reaches disk if the process outlives its flusher, and a freeze is exactly the case where
        // it may not (proven: a real hang, a running watchdog, and not one surviving line).
        var wdb: [512]u8 = undefined;
        store.lock();
        const wdd = store.settings.dataDir();
        const wdn = @min(wdd.len, wdb.len);
        @memcpy(wdb[0..wdn], wdd[0..wdn]);
        store.unlock();
        watchdog.start(chat_threaded.io(), wdb[0..wdn], rl.getWindowHandle());
    }
    defer watchdog.stop();
    server_ended = false;
    var gone_at: f64 = 0;
    while (true) {
        watchdog.beat(.idle_start);
        if (updater.phase.load(.acquire) == .restart) break;
        // Read the close flag ONCE: it is a one-frame edge, cleared at the tail of the next
        // PollInputEvents, so it must be consumed in the same iteration that observed it.
        const os_close = rl.windowShouldClose();
        // An OS close aimed at an ALREADY-hidden window is the only close left that can mean "end this
        // process" — `taskkill /PID` without /F, a shutdown script, an updater. Without this branch the
        // hide below would swallow it and nothing short of /F could stop the app.
        if (os_close and ui.hidden) {
            exitReason(&store, "external close request while hidden");
            break;
        }
        if (ui.close_req) {
            clean_quit = true;
            exitReason(&store, "ui.close_req (tray Quit / File>Quit)");
            break;
        }
        // Asked once a second, and not while the window is put away: starting again would bring it back unasked.
        if (attach) |target| if (target.gone) |gone| if (!ui.hidden and rl.getTime() >= gone_at) {
            gone_at = rl.getTime() + 1;
            if (gone()) {
                server_ended = true;
                exitReason(&store, "the server this window used has ended");
                break;
            }
        };
        // The close GESTURE — titlebar X, Alt+F4, taskbar Close — puts the desk away and leaves the
        // server running. With no tray icon to bring it back, it still means quit.
        if (os_close or ui.hide_req) {
            ui.hide_req = false;
            // Asked LIVE, not the startup answer: a NIM_ADD the shell timed out at startup can land on one of
            // tray.pump's retries later, and from then on the close gesture has an icon to come back from.
            if (tray.canHide()) {
                hideDesk(&store, &tray, gpa);
            } else {
                clean_quit = true;
                exitReason(&store, "close gesture with no tray icon to return to");
                break;
            }
        }
        store.lock();
        const auto_updates = store.settings_loaded and store.settings.auto_update;
        const online0 = store.server_online;
        const busy0 = store.chat_busy;
        const dys0 = store.settings.dyslexia;
        const bold0 = store.settings.font_bold;
        const scale0 = store.settings.font_scale;
        // POLLER hand-off: a run-now (or any background action) minted a conversation to show — consume it
        // once, open it in Chat, and switch tabs, so "run now" visibly runs instead of just toasting.
        var goto_buf: [64]u8 = undefined;
        var goto_len: usize = 0;
        if (store.goto_conv_len > 0) {
            goto_len = store.goto_conv_len;
            @memcpy(goto_buf[0..goto_len], store.goto_conv[0..goto_len]);
            store.goto_conv_len = 0;
        }
        store.unlock();
        if (data_dir != null and updater.tick(updateTime(), auto_updates)) {
            store.pushNotif("Agent Garrett update available", if (updater.isStore()) "Open Dashboard to update through Microsoft Store." else "Open Dashboard for release notes and update options.", 1);
        }
        if (goto_len > 0) {
            store.pushChatCmd(store_mod.mkChatCmd(.select_conv, goto_buf[0..goto_len], ""));
            setTab(.chat);
        }
        // TEXT SETTINGS: hot-swap the UI font when face/weight differ from what's applied — covers the
        // Settings toggles AND the persisted values landing after startup (settings load on the chat
        // thread; fonts must load HERE, on the GL thread). Applied-state updates even on a failed load
        // so a missing font file can't become a per-frame retry. The size setting is draw-time math —
        // no atlas rebuild — and the chat's line heights follow the combined factor.
        if (dys0 != font_dyslexia_applied or bold0 != font_bold_applied) {
            applyUiFont(dys0, bold0);
            applyChatVariantFonts(dys0, bold0); // keep the chat's bold/italic variants in the same family
            font_dyslexia_applied = dys0;
            font_bold_applied = bold0;
            ui.mh_width = 0;
        }
        t.setUiScale(@as(f32, @floatFromInt(scale0)) / 100.0);
        MSG_LINE_H = @round(19.0 * t.uiScale());
        MSG_HEAD_H = @round(18.0 * t.uiScale());
        // Activity-gated frame rate. This is an immediate-mode UI: EVERY frame re-lays-out + redraws every chat
        // message's markdown, so holding 60fps while the user is just READING pins a CPU core. Stay at 60 only
        // when something is actually changing — mouse activity, a keystroke, or a live token stream — and idle
        // down otherwise. Input is still polled every frame; only the redraw rate drops.
        {
            const mdelta = rl.getMouseDelta();
            const mouse_active = mdelta.x != 0 or mdelta.y != 0 or rl.isMouseButtonDown(.left) or rl.isMouseButtonDown(.right) or rl.getMouseWheelMove() != 0;
            if (mouse_active or ui.input_active or busy0) ui.tot_frames = 40; // ~0.66s of 60fps after any activity
            ui.input_active = false; // handleKeys/editField below re-arm it for the next frame
            const focused = rl.isWindowFocused();
            // idle floors: 30 focused / 6 unfocused. Input is still polled EVERY frame, so the first wake
            // costs at most one idle frame (~33ms) before tot_frames restores 60fps, and the
            // focused-idle redraw was the last steady CPU line item after the poller/log churn fixes.
            const fps: i32 = if (ui.tot_frames > 0) (if (focused) 60 else 30) else if (focused) 30 else 6;
            if (ui.tot_frames > 0) ui.tot_frames -= 1;
            rl.setTargetFPS(fps);
        }
        // KEYBOARD NAVIGATION (accessibility): Tab / Shift+Tab walk a high-contrast focus ring across
        // every button/tab/checkbox in draw order; Enter or Space activates — but ONLY while no text
        // field owns the keyboard, so typing is never hijacked. Escape or any click drops the ring.
        // With the narrator on, each focus move SPEAKS the control ("dyslexia mode: OFF. button") —
        // the app is operable and audible without sight or mouse.
        {
            const tab_k = rl.isKeyPressed(.tab) and ui.focus != .con_input and ui.focus != .web_email and ui.focus != .web_password and !commandsOpen();
            const kshift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
            const no_field = ui.focus == .none;
            t.kbFrame(tab_k and !kshift, tab_k and kshift, no_field and (rl.isKeyPressed(.enter) or rl.isKeyPressed(.kp_enter) or rl.isKeyPressed(.space)));
            if (rl.isMouseButtonPressed(.left) or rl.isKeyPressed(.escape)) t.kbCancel();
            if (tab_k) ui.input_active = true; // keep 60fps while walking the ring
            var ab: [160]u8 = undefined;
            const an = t.kbTakeAnnouncement(&ab);
            if (an > 0) store.pushNarr(ab[0..an]);
        }
        pumpTray(&store, &tray, gpa); // the tray window's messages arrive through raylib's own poll (tray.zig says why)
        // Cheap per-frame apply: pick up a theme the async loadSettings landed after boot, or a titlebar
        // cycle. No JSON re-read here (the workspace was merged once at boot in syncThemeFromStore); this is
        // just an id match against the already-loaded registry.
        applyPersistedTheme(&store);
        if (!auto_selected) auto_selected = autoSelect(&store);
        sim_ticks += 1;
        // Command-approval controls must work WHILE the chat is busy (a parked shell command holds the turn),
        // so ::approve/::bypass/::deny bypass the !busy gate below. Dropped as their own SIM.txt; inert in real use.
        if (store.console_pending) {
            var ddb2: [512]u8 = undefined;
            store.lock();
            const dd2 = store.settings.dataDir();
            const ddn2 = @min(dd2.len, ddb2.len);
            @memcpy(ddb2[0..ddn2], dd2[0..ddn2]);
            store.unlock();
            var pb2: [640]u8 = undefined;
            if (std.fmt.bufPrint(&pb2, "{s}/.veil-desk/SIM.txt", .{ddb2[0..ddn2]})) |p2| {
                if (std.Io.Dir.cwd().readFileAlloc(io, p2, gpa, .limited(64))) |c2| {
                    defer gpa.free(c2);
                    const m2 = std.mem.trim(u8, c2, " \r\n\t");
                    if (std.mem.eql(u8, m2, "::approve")) {
                        std.Io.Dir.cwd().deleteFile(io, p2) catch {};
                        store.pushChatCmd(store_mod.mkChatCmd(.console_approve, "once", ""));
                    } else if (std.mem.eql(u8, m2, "::bypass")) {
                        std.Io.Dir.cwd().deleteFile(io, p2) catch {};
                        store.pushChatCmd(store_mod.mkChatCmd(.console_approve, "always", ""));
                    } else if (std.mem.eql(u8, m2, "::deny")) {
                        std.Io.Dir.cwd().deleteFile(io, p2) catch {};
                        store.pushChatCmd(store_mod.mkChatCmd(.console_deny, "veil", ""));
                    }
                } else |_| {}
            } else |_| {}
        }
        if (online0 and !busy0 and sim_ticks >= 30) { // ~1s cadence, only fire when connected AND idle
            sim_ticks = 0;
            var ddb: [512]u8 = undefined;
            store.lock();
            const dd = store.settings.dataDir();
            const ddn = @min(dd.len, ddb.len);
            @memcpy(ddb[0..ddn], dd[0..ddn]);
            store.unlock();
            var pathb: [640]u8 = undefined;
            const path = std.fmt.bufPrint(&pathb, "{s}/.veil-desk/SIM.txt", .{ddb[0..ddn]}) catch "";
            if (path.len > 0) {
                if (std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8000))) |content| {
                    defer gpa.free(content);
                    std.Io.Dir.cwd().deleteFile(io, path) catch {}; // consume immediately — never double-send
                    const msg = std.mem.trim(u8, content, " \r\n\t");
                    if (msg.len > 0) {
                        sim_mode = true;
                        // DEV/TEST control: a line beginning with `::` steers the UI headlessly (switch tabs,
                        // toggle the auto-loop) instead of sending a chat message — for automated verification
                        // when synthetic clicks can't reach a borderless window. Only reachable by dropping
                        // SIM.txt, which a normal user never does, so it's inert in real use.
                        if (std.mem.startsWith(u8, msg, "::")) {
                            const cmd = std.mem.trim(u8, msg[2..], " \r\n\t");
                            if (std.mem.eql(u8, cmd, "loop on")) {
                                store.chat_loop = true;
                                store.pushChatCmd(store_mod.mkChatCmd(.loop_kick, "", ""));
                            } else if (std.mem.eql(u8, cmd, "loop afk")) {
                                // third tier (UI: double-click the toggle): the loop never backs itself out
                                store.chat_loop = true;
                                store.chat_loop_afk = true;
                                store.pushChatCmd(store_mod.mkChatCmd(.loop_kick, "", ""));
                            } else if (std.mem.eql(u8, cmd, "loop off")) {
                                store.chat_loop = false;
                                store.chat_loop_afk = false;
                            } else if (std.mem.startsWith(u8, cmd, "tab ")) {
                                const tn = std.mem.trim(u8, cmd[4..], " \r\n\t");
                                if (std.mem.eql(u8, tn, "webapp") or std.mem.eql(u8, tn, "app")) {
                                    setTab(.settings);
                                    selectSettingsPage(app_page);
                                } else if (std.mem.eql(u8, tn, "deploy")) {
                                    gotoDeploy(); // deploy is the Swarm tab's inner form now — "tab deploy" still lands there
                                } else {
                                    const tv: ?Tab =
                                        if (std.mem.eql(u8, tn, "dashboard")) .dashboard else if (std.mem.eql(u8, tn, "chat")) .chat else if (std.mem.eql(u8, tn, "swarm")) .swarm else if (std.mem.eql(u8, tn, "hub")) .hub else if (std.mem.eql(u8, tn, "scheduled")) .scheduled else if (std.mem.eql(u8, tn, "tasks")) .scheduled else if (std.mem.eql(u8, tn, "settings")) .settings else null;
                                    if (tv) |v| setTab(v);
                                }
                            } else if (std.mem.startsWith(u8, cmd, "size ")) {
                                var dims = std.mem.tokenizeScalar(u8, cmd[5..], ' ');
                                const width = std.fmt.parseInt(i32, dims.next() orelse "", 10) catch 0;
                                const height = std.fmt.parseInt(i32, dims.next() orelse "", 10) catch 0;
                                if (width >= 760 and width <= 3840 and height >= 520 and height <= 2160 and dims.next() == null)
                                    rl.setWindowSize(width, height);
                            } else if (std.mem.startsWith(u8, cmd, "snapshot ")) {
                                const snapshot_dest = std.mem.trim(u8, cmd[9..], " \r\n\t");
                                ui.snapshot_len = @min(snapshot_dest.len, ui.snapshot_path.len - 1);
                                @memcpy(ui.snapshot_path[0..ui.snapshot_len], snapshot_dest[0..ui.snapshot_len]);
                                ui.snapshot_path[ui.snapshot_len] = 0;
                            } else if (std.mem.startsWith(u8, cmd, "console ")) {
                                // run a command in the console's You shell, as Enter at its prompt would
                                setTab(.chat);
                                ui.con_tab = 0;
                                store.pushChatCmd(store_mod.mkChatCmd(.console_run, "you", std.mem.trim(u8, cmd[8..], " \r\n\t")));
                            } else if (std.mem.startsWith(u8, cmd, "contype ")) {
                                // put text on the You prompt as if typed (the live line, its colours and caret)
                                setTab(.chat);
                                ui.con_tab = 0;
                                ui.focus = .con_input;
                                setField(&ui.con_input, cmd[8..]);
                            } else if (std.mem.startsWith(u8, cmd, "chattype ")) {
                                // put text in the message box as if typed (the command list follows it)
                                setTab(.chat);
                                ui.focus = .c_input;
                                setField(&ui.c_input, cmd[9..]);
                            } else if (std.mem.startsWith(u8, cmd, "settings page ")) {
                                const page = std.fmt.parseInt(usize, cmd[14..], 10) catch 0;
                                selectSettingsPage(@min(page, app_page));
                                ui.settings_scroll = 0;
                                ui.settings_h = 0;
                            } else if (std.mem.startsWith(u8, cmd, "agent ")) {
                                setTab(.settings);
                                selectSettingsPage(agent_page);
                                ui.agent_enter = false;
                                ui.agent_tab = std.meta.stringToEnum(AgentTab, std.mem.trim(u8, cmd[6..], " \r\n\t")) orelse .account;
                            } else if (std.mem.startsWith(u8, cmd, "right ")) {
                                // switch the right pane's inner tab (Swarm activity | Memory) for headless verification
                                const rn = std.mem.trim(u8, cmd[6..], " \r\n\t");
                                if (std.mem.eql(u8, rn, "memory")) ui.right_tab = .memory else if (std.mem.eql(u8, rn, "activity")) ui.right_tab = .activity;
                            } else if (std.mem.startsWith(u8, cmd, "trace ")) {
                                // function-entry tracing toggle for a diagnosis session (default OFF — the
                                // per-second trace volume kept the log flusher writing to disk forever)
                                const v = std.mem.trim(u8, cmd[6..], " \r\n\t");
                                log.setTraceEnabled(std.mem.eql(u8, v, "on"));
                            } else if (std.mem.startsWith(u8, cmd, "speed ")) {
                                // headless speed-mode toggle for automated verification
                                const v = std.mem.trim(u8, cmd[6..], " \r\n\t");
                                store.lock();
                                store.settings.speed_mode = std.mem.eql(u8, v, "on");
                                store.unlock();
                                store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                            } else if (std.mem.eql(u8, cmd, "newconv")) {
                                // start a FRESH conversation headlessly (clean build dir, no prior history)
                                setTab(.chat);
                                store.pushChatCmd(store_mod.mkChatCmd(.new_conv, "", ""));
                            } else if (std.mem.startsWith(u8, cmd, "conv ")) {
                                // select a conversation by id (headless verification of OLD chats — e.g.
                                // re-driving a post-cast conversation; same path as clicking it in the list)
                                const cid = std.mem.trim(u8, cmd[5..], " \r\n\t");
                                if (cid.len > 0) {
                                    setTab(.chat);
                                    store.pushChatCmd(store_mod.mkChatCmd(.select_conv, cid, ""));
                                }
                            } else if (std.mem.eql(u8, cmd, "approve")) {
                                store.pushChatCmd(store_mod.mkChatCmd(.console_approve, "once", "")); // headless: approve a parked command
                            } else if (std.mem.eql(u8, cmd, "bypass")) {
                                store.pushChatCmd(store_mod.mkChatCmd(.console_approve, "always", ""));
                            } else if (std.mem.eql(u8, cmd, "deny")) {
                                store.pushChatCmd(store_mod.mkChatCmd(.console_deny, "veil", ""));
                            } else if (std.mem.startsWith(u8, cmd, "pat ")) {
                                // seal the GitHub token. It rides in the command's TEXT field (not id) so
                                // mkChatCmd's trace logs only its length — the token never hits the log or
                                // the transcript. The SIM.txt message itself is consumed (deleted) as usual.
                                const tok = std.mem.trim(u8, cmd[4..], " \r\n\t");
                                if (tok.len > 0) store.pushChatCmd(store_mod.mkChatCmd(.set_github_pat, "", tok));
                            } else if (std.mem.startsWith(u8, cmd, "ghuser ")) {
                                const usr = std.mem.trim(u8, cmd[7..], " \r\n\t");
                                if (usr.len > 0) store.pushChatCmd(store_mod.mkChatCmd(.set_github_user, "", usr));
                            } else if (std.mem.eql(u8, cmd, "adopt")) {
                                // headless: accept the FIRST pending judge proposal (same path as the
                                // Memory pane's keep button — test harness only, inert in real use)
                                var tag = [1]u8{'0'};
                                var txt: [420]u8 = undefined;
                                var tl: usize = 0;
                                {
                                    store.lock();
                                    defer store.unlock();
                                    if (store.chat_prop_count > 0) {
                                        const p0 = &store.chat_props[0];
                                        tag[0] = '0' + p0.scope;
                                        tl = p0.text_len;
                                        @memcpy(txt[0..tl], p0.text[0..tl]);
                                    }
                                }
                                if (tl > 0) store.pushChatCmd(store_mod.mkChatCmd(.prop_accept, tag[0..1], txt[0..tl]));
                            }
                            log.info("SIM.txt control command: {s}", .{cmd});
                        } else {
                            setTab(.chat); // land on Chat so the run is visible
                            store.pushChatCmd(store_mod.mkChatCmd(.send, "", msg));
                            log.info("SIM.txt auto-sent chat message ({d} bytes)", .{msg.len});
                        }
                    }
                } else |_| {}
            }
        }
        // HIDDEN IDLE PATH. Everything above still runs while the desk is away — the store snapshot, the
        // theme/font reconcile (so reopening is instant), the tray pump that carries Open/Quit, and the
        // headless SIM.txt + console-approval probes. Everything below is input, layout and drawing for a
        // window nobody can see, so it is skipped: no GL, no swap, no stale mouse dragging an invisible
        // window. pollInputEvents is what EndDrawing would have called — it drains the message queue and
        // refreshes the close flag, which is how an external close still reaches the branch above.
        //
        // MINIMIZED TAKES THE SAME PATH, and this is the whole "veil hangs and crashes" bug. `hidden` is
        // OUR tray state; a minimized window is the compositor's, and it will not service a present for a
        // window it does not intend to show — so EndDrawing blocks inside the driver for as long as that
        // lasts. data/desk-hang.log: 684 stalls, 100% of them phase='GL endDrawing (driver)', the frame
        // counter frozen at one number across all of them, the longest 72 MINUTES before the swap returned.
        // A thread parked in SwapBuffers is not pumping the message queue, so Windows marks the window Not
        // Responding and closes it: seven Application Hang (1002) events and ZERO 1000 faults. Nothing was
        // crashing — it was waiting on a present nobody was going to service. Checked every frame rather
        // than latched on an event, because occlusion and display sleep leave the same state and there is
        // no restore message to hook.
        // A title bar click can minimize this frame. Check again before drawing.
        if (!ui.hidden and !rl.isWindowMinimized()) {
            watchdog.mark(.input);
            handleWindowChrome();
            keepPlace(io, place_dir, &place, false);
        }
        if (ui.hidden or rl.isWindowMinimized()) {
            ui.win_buttons = .{};
            rl.pollInputEvents();
            watchdog.frameDone();
            nap.ms(HIDDEN_SLEEP_MS); // NOT io.sleep: the UI thread must never park on the runtime (nap.zig)
            continue;
        }
        // Show the splash until the server confirms a sign-in or local mode.
        const locked = appLocked(&store);
        if (locked and inAppSettings() and !ui.web_refresh) {
            resetWebForm();
            ui.web_refresh = true;
        }
        if (locked and ui.focus != .s_garrett) ui.focus = .none;
        handleKeys(&store);

        // DROP-TO-ATTACH: a file dropped onto the Chat tab becomes the next send's image attachment (v1 = one
        // image). isFileDropped is per-frame global state, so poll it here (not focus-gated); the FilePathList is
        // valid only until unloadDroppedFiles, so setAttachFromPath copies the path + builds the thumbnail now.
        if (ui.tab == .chat and rl.isFileDropped()) {
            const fl = rl.loadDroppedFiles();
            defer rl.unloadDroppedFiles(fl);
            if (fl.count > 0 and !dashboardOpen(&store)) {
                const dropped = std.mem.span(fl.paths[0]);
                _ = setAttachFromPath(dropped);
            }
        }

        rl.beginDrawing();
        // GL SWAP is the LAST thing a frame does and the one place a stall means the graphics driver rather
        // than our code — so mark it in the defer, which runs at the swap. On this machine that distinction
        // is load-bearing: there is a confirmed nvoglv64.dll fault today and a hybrid AMD + NVIDIA setup.
        defer {
            watchdog.mark(.gl_swap);
            rl.endDrawing();
            watchdog.frameDone();
        }
        rl.clearBackground(t.bg);

        watchdog.mark(.draw_chrome);
        // Nothing moves behind the chat: it is where people read, as on the site.
        if (locked or ui.tab != .chat) {
            const under: f32 = if (locked) TITLE_H else TITLE_H + TAB_H;
            storm.draw(.{ .x = 0, .y = under, .width = @floatFromInt(rl.getScreenWidth()), .height = @as(f32, @floatFromInt(rl.getScreenHeight())) - under }, if (locked) .{ .column = 680 } else if (ui.tab == .settings) .{ .column = 880 } else .page);
        }
        drawTitlebar(&store);
        if (locked) {
            watchdog.mark(.draw_tab);
            drawSignIn(&store);
        } else {
            drawTabbar(&store);
            watchdog.mark(.draw_tab);
            const top = TITLE_H + TAB_H;
            const body = t.Rect{ .x = 0, .y = top, .width = @floatFromInt(rl.getScreenWidth()), .height = @floatFromInt(rl.getScreenHeight() - top) };
            switch (ui.tab) {
                .dashboard => drawDashboard(&store, body),
                .chat => drawChat(&store, body),
                .swarm => if (membershipOpens(&store, .swarm)) drawSwarm(&store, body) else drawMembership(&store, body, "Swarm"),
                .hub => if (membershipOpens(&store, .hub)) drawHub(body) else drawMembership(&store, body, "Hub"),
                .scheduled => drawScheduled(&store, body),
                .settings => drawSettings(&store, body),
            }
        }
        drawResizeGrip();
        if (ui.file_menu) drawFileMenu(&store);
        drawToasts(&store);
        if (ui.show_log) drawLogOverlay();
        t.flushTip(); // the one tooltip a hovered control asked for this frame, drawn over everything else
        if (ui.snapshot_len > 0) {
            rlDrawRenderBatchActive();
            rl.takeScreenshot(ui.snapshot_path[0..ui.snapshot_len :0]);
            ui.snapshot_len = 0;
        }
        t.applyCursor(); // one OS-cursor update per frame: pointer over buttons, I-beam over inputs
    }
}

fn setField(f: *Ui.Field, s: []const u8) void {
    const n = @min(s.len, f.buf.len);
    @memcpy(f.buf[0..n], s[0..n]);
    f.len = n;
    f.cur = n;
    f.sel = null;
}

/// Whether `path` ends in a supported image extension (case-insensitive). A cheap gate before we ask raylib
/// to decode a dropped file — the actual decode (isImageValid) is the real filter.
fn isImageExtPath(path: []const u8) bool {
    const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".bmp", ".gif" };
    for (exts) |ext| {
        if (path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext)) return true;
    }
    return false;
}

/// Load the image at `path`, shrink it to a ~64px-tall thumbnail texture, and stash it (plus the SOURCE path)
/// as the pending attachment. Main/GL thread ONLY (texture ops). Any previous attachment texture is unloaded
/// on success; on failure the existing attachment is left intact. Returns true when an attachment was set.
fn setAttachFromPath(path: []const u8) bool {
    if (path.len == 0 or path.len > ui.c_attach.path.len) return false;
    if (!isImageExtPath(path)) return false;
    var zbuf: [520]u8 = undefined;
    const zp = std.fmt.bufPrintZ(&zbuf, "{s}", .{path}) catch return false;
    var img = rl.loadImage(zp) catch return false;
    if (!rl.isImageValid(img)) {
        rl.unloadImage(img);
        return false;
    }
    const th: i32 = 64;
    if (img.height > 0 and img.height != th) {
        var tw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(img.width)) * (@as(f32, @floatFromInt(th)) / @as(f32, @floatFromInt(img.height)))));
        if (tw < 1) tw = 1;
        if (tw > 320) tw = 320; // clamp the chip width for a very wide source
        rl.imageResize(&img, tw, th);
    }
    const tex = rl.loadTextureFromImage(img) catch {
        rl.unloadImage(img);
        return false;
    };
    rl.unloadImage(img);
    ui.c_attach.clear(); // unload any prior thumbnail now that the new one is safely created
    ui.c_attach.tex = tex;
    ui.c_attach.w = tex.width;
    ui.c_attach.h = tex.height;
    const n = @min(path.len, ui.c_attach.path.len);
    @memcpy(ui.c_attach.path[0..n], path[0..n]);
    ui.c_attach.path_len = @intCast(n);
    return true;
}

/// If the clipboard holds an image, export it to a scratch PNG under <data>/.veil-desk/attach/ and set it as
/// the pending attachment. Main/GL thread only. Returns true when an image was consumed (caller then skips the
/// text-paste). An empty/text clipboard yields width 0 → returns false (no allocation to release in that case).
fn pasteClipboardImage(store: *Store) bool {
    const img = rl.getClipboardImage();
    if (img.width <= 0 or img.height <= 0 or @intFromPtr(img.data) == 0) return false;
    defer rl.unloadImage(img);
    var ddb: [512]u8 = undefined;
    store.lock();
    const dd = store.settings.dataDir();
    const ddn = @min(dd.len, ddb.len);
    @memcpy(ddb[0..ddn], dd[0..ddn]);
    store.unlock();
    var dirb: [640]u8 = undefined;
    const dirz = std.fmt.bufPrintZ(&dirb, "{s}/.veil-desk/attach", .{ddb[0..ddn]}) catch return false;
    _ = rl.makeDirectory(dirz);
    ui.attach_seq +%= 1;
    var pathb: [700]u8 = undefined;
    const pz = std.fmt.bufPrintZ(&pathb, "{s}/paste-{d}.png", .{ dirz, ui.attach_seq }) catch return false;
    if (!rl.exportImage(img, pz)) return false;
    return setAttachFromPath(pz);
}

fn drawLogOverlay() void {
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const sh: f32 = @floatFromInt(rl.getScreenHeight());
    const r = t.Rect{ .x = 8, .y = TITLE_H + TAB_H + 8, .width = sw - 16, .height = sh - TITLE_H - TAB_H - 16 };
    rl.drawRectangleRounded(r, 0.02, 6, t.withAlpha(t.bg_dark, 245));
    t.panelBordered(r, t.withAlpha(t.bg_dark, 0), t.blue);
    t.text(t.z("debug log  (F12 to close)  -  also written to <data>/veil-desk.log", .{}), @intFromFloat(r.x + 12), @intFromFloat(r.y + 8), 13, t.comment);
    var lines: [200]log.Line = undefined;
    const n = log.snapshot(&lines);
    const rows: usize = @intFromFloat((r.height - 40) / 16);
    const start = if (n > rows) n - rows else 0;
    var yy: f32 = r.y + 30;
    var i: usize = start;
    while (i < n) : (i += 1) {
        const c = switch (lines[i].level) {
            .err => t.red,
            .warn => t.yellow,
            .dbg => t.comment,
            else => t.fg_dim,
        };
        t.textMonoClip(lines[i].str(), @intFromFloat(r.x + 12), @intFromFloat(yy), 13, c, @intFromFloat(r.width - 24));
        yy += 16;
    }
}

// -------------------------------------------------------------------------------- window chrome

fn handleWindowChrome() void {
    const mp = rl.getMousePosition();
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const pressed = rl.isMouseButtonPressed(.left);
    const down = rl.isMouseButtonDown(.left);
    // The last mouse position can remain inside a button after the cursor leaves the window.
    const over = if (rl.isCursorOnScreen()) WindowButtons.hit(sw, mp) else null;
    if (!rl.isWindowFocused()) ui.win_buttons.held = null;
    if (ui.win_buttons.update(over, pressed, down)) |button| {
        switch (button) {
            .minimize => rl.minimizeWindow(),
            .maximize => toggleMaximize(),
            .close => ui.hide_req = true, // use the same tray policy as Alt+F4
        }
        return;
    }
    // resize grip (bottom-right 18px)
    const grip = t.Rect{ .x = sw - 18, .y = @as(f32, @floatFromInt(rl.getScreenHeight())) - 18, .width = 18, .height = 18 };
    if (rl.checkCollisionPointRec(mp, grip) or ui.resizing) t.wantCursor(.resize_nwse);
    if (pressed and rl.checkCollisionPointRec(mp, grip)) ui.resizing = true;
    if (ui.resizing) {
        if (down) {
            const d = rl.getMouseDelta();
            const nw = @max(760, rl.getScreenWidth() + @as(i32, @intFromFloat(d.x)));
            const nh = @max(520, rl.getScreenHeight() + @as(i32, @intFromFloat(d.y)));
            rl.setWindowSize(nw, nh);
            ui.win_max = false; // a manual resize means we're no longer "fullscreen"
        } else ui.resizing = false;
    }
    // title-bar drag (empty zone only: not over window controls, File, or the theme selector — the SAME
    // rects drawTitlebar renders, so the drag zone stays in sync with the pixels)
    const over_file = rl.checkCollisionPointRec(mp, tbFileRect());
    const over_theme = rl.checkCollisionPointRec(mp, tbThemeRect());
    const in_title = mp.y >= 0 and mp.y < TITLE_H and mp.x < sw - WindowButtons.total_width and !(over_file or over_theme);
    if (pressed and in_title and !ui.resizing) {
        ui.dragging = true;
        ui.win_max = false; // dragging undocks a fullscreen window
        const g = rl.getMousePosition(); // remember WHERE on the title bar we grabbed
        ui.drag_grab_x = g.x;
        ui.drag_grab_y = g.y;
    }
    if (ui.dragging) {
        if (down) {
            // Absolute tracking: keep the grabbed point under the cursor. getMouseDelta() is window-relative,
            // and moving the window shifts the mouse's window coords, corrupting the delta into a jitter loop.
            // screen_mouse = windowPos + mousePos; new = screen_mouse - grab.
            const p = rl.getWindowPosition();
            const m = rl.getMousePosition();
            rl.setWindowPosition(@intFromFloat(p.x + m.x - ui.drag_grab_x), @intFromFloat(p.y + m.y - ui.drag_grab_y));
        } else ui.dragging = false;
    }
}

/// Toggle the window between its normal rect and filling the current monitor ("fullscreen"). The window is
/// undecorated so rl.maximizeWindow() is unreliable across platforms — we drive size/pos ourselves and remember
/// the pre-maximize rect to restore it. The self-drawn titlebar (incl. this button) stays visible at the top.
fn toggleMaximize() void {
    if (!ui.win_max) {
        const p = rl.getWindowPosition();
        ui.saved_x = @intFromFloat(p.x);
        ui.saved_y = @intFromFloat(p.y);
        ui.saved_w = rl.getScreenWidth();
        ui.saved_h = rl.getScreenHeight();
        const mon = rl.getCurrentMonitor();
        const mp = rl.getMonitorPosition(mon);
        rl.setWindowPosition(@intFromFloat(mp.x), @intFromFloat(mp.y));
        rl.setWindowSize(rl.getMonitorWidth(mon), rl.getMonitorHeight(mon));
        ui.win_max = true;
    } else {
        rl.setWindowPosition(ui.saved_x, ui.saved_y);
        rl.setWindowSize(@max(760, ui.saved_w), @max(520, ui.saved_h));
        ui.win_max = false;
    }
}

/// Open the window where it was left, as far as the monitors there are now allow, and return the place it got. With
/// nothing kept it is the default size in the middle of the first monitor, no larger than that monitor.
fn openPlace(left_at: ?winplace.Place) winplace.Place {
    var mb: [16]winplace.Rect = undefined;
    const monitors = monitorRects(&mb);
    const r = winplace.fit(if (left_at) |p| p.rect else .{ .w = WIN_W, .h = WIN_H }, left_at != null, monitors);
    if (rl.getScreenWidth() != r.w or rl.getScreenHeight() != r.h) rl.setWindowSize(r.w, r.h);
    if (monitors.len > 0) rl.setWindowPosition(r.x, r.y);
    const max = if (left_at) |p| p.max else false;
    ui.saved_x = r.x;
    ui.saved_y = r.y;
    ui.saved_w = r.w;
    ui.saved_h = r.h;
    if (max and monitors.len > 0) {
        const m = monitors[winplace.monitorOf(r, monitors) orelse 0];
        rl.setWindowPosition(m.x, m.y);
        rl.setWindowSize(m.w, m.h);
        ui.win_max = true;
    }
    return .{ .rect = r, .max = ui.win_max };
}

fn monitorRects(buf: []winplace.Rect) []const winplace.Rect {
    const n: usize = @min(buf.len, @as(usize, @intCast(@max(0, rl.getMonitorCount()))));
    for (buf[0..n], 0..) |*m, i| {
        const at = rl.getMonitorPosition(@intCast(i));
        m.* = .{ .x = @intFromFloat(at.x), .y = @intFromFloat(at.y), .w = rl.getMonitorWidth(@intCast(i)), .h = rl.getMonitorHeight(@intCast(i)) };
    }
    return buf[0..n];
}

/// Write the window's place when it has changed and settled; `now` writes a change at once (the app is ending). Put
/// away or minimized it has no place of its own: Windows parks it far off the desktop, so the last one seen stands.
fn keepPlace(io: std.Io, data_dir: []const u8, place: *winplace.Keeper, now: bool) void {
    if (!ui.hidden and !rl.isWindowMinimized() and !ui.dragging and !ui.resizing) {
        const p = rl.getWindowPosition();
        const at: winplace.Place = .{ .max = ui.win_max, .rect = if (ui.win_max)
            .{ .x = ui.saved_x, .y = ui.saved_y, .w = ui.saved_w, .h = ui.saved_h }
        else
            .{ .x = @intFromFloat(p.x), .y = @intFromFloat(p.y), .w = rl.getScreenWidth(), .h = rl.getScreenHeight() } };
        if (!place.due(at, rl.getTime()) and !now) return;
    } else if (!now) return;
    if (std.meta.eql(place.seen, place.saved)) return;
    place.saved = place.seen;
    winplace.save(io, data_dir, place.saved);
}

fn drawTitlebar(store: *Store) void {
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    t.fillRect(0, 0, @intFromFloat(sw), TITLE_H, t.bg_dark);
    // mark only (no wordmark)
    t.drawMark(18, TITLE_H / 2, 9, false);
    // File menu button (rect shared with handleWindowChrome so the drag zone matches the pixels)
    const fr = tbFileRect();
    if (t.hovering(fr) or ui.file_menu) t.panel(fr, t.bg_hl);
    const fw = t.measure(t.z("File", .{}), 13);
    t.text(t.z("File", .{}), @intFromFloat(fr.x + (fr.width - @as(f32, @floatFromInt(fw))) / 2), @intFromFloat(fr.y + (fr.height - 13) / 2), 13, if (t.hovering(fr) or ui.file_menu) t.fg else t.fg_dim);
    if (t.hovering(fr)) t.wantCursor(.pointing_hand);
    if (t.hovering(fr) and rl.isMouseButtonPressed(.left)) ui.file_menu = !ui.file_menu;

    // Theme selector beside File — click-through cycles the WHOLE workspace (the 3 shipped themes plus any
    // the user authored in <data>/themes/*.lua, merged from the server's themes.json cache). The label shows
    // the active theme's name; the chosen id is persisted so it survives a restart.
    const tr = tbThemeRect();
    const theme_hot = t.hovering(tr);
    if (theme_hot) t.panel(tr, t.bg_hl);
    const theme_color = if (theme_hot) t.fg else t.fg_dim;
    const theme_y: i32 = @intFromFloat(tr.y + (tr.height - 12) / 2);
    if (t.otherMode()) |mode| {
        // The site's button: an icon and the mode it switches to.
        drawModeIcon(tr.x + 9, @round(tr.y + (tr.height - 19) / 2), theme_color);
        t.dataLabel(if (mode == .dark) "Dark" else "Light", @intFromFloat(tr.x + 35), theme_y, 12, theme_color);
    } else t.textClip(t.z("Theme: {s}", .{t.activeName()}), @intFromFloat(tr.x + 10), theme_y, 12, theme_color, @intFromFloat(tr.width - 16));
    if (theme_hot) t.wantCursor(.pointing_hand);
    if (theme_hot and rl.isMouseButtonPressed(.left)) {
        const new_id = t.advanceTheme();
        store.lock();
        store.setThemeId(new_id);
        store.unlock();
        store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
    }

    // right: server status + minimize + maximize/restore + close
    store.lock();
    const online = store.server_online;
    const minds = store.fleet_minds;
    const private = store.mode.private;
    const cf_on = store.cf_oauth_connected;
    var cfn: [96]u8 = undefined;
    var cfn_n: usize = @min(store.cf_oauth_name_len, cfn.len);
    @memcpy(cfn[0..cfn_n], store.cf_oauth_name[0..cfn_n]);
    if (cfn_n == 0) {
        cfn_n = @min(store.cf_oauth_account_len, cfn.len);
        @memcpy(cfn[0..cfn_n], store.cf_oauth_account[0..cfn_n]);
    }
    store.unlock();
    // A SILENT POLLER SAYS SO, here: it is the thread that keeps this chip and the Cloudflare mark current, so
    // while it is quiet both would go on showing its last reading, "online" included. The notice replaces them.
    var pbuf: [96]u8 = undefined;
    const poll_silent = silentNotice(&pbuf, SILENT_POLL_FMT, nap.nowMs(), store.poll_beat_ms.load(.monotonic));
    // Down is an ALARM state, not a shade of grey: the muted "offline" read as a stale-but-fine chip while
    // every request was actually failing — say "server down" in red so a dead control plane is unmissable.
    const label = if (poll_silent) |txt| t.zs(txt) else if (online) t.z("{s}online   {d} minds", .{ if (private) "local mode   " else "", minds }) else t.z("server down", .{});
    const label_c = if (poll_silent != null) t.orange else if (online) t.green else t.red;
    const lw = t.measure(label, 12);
    const lx = sw - WindowButtons.total_width - t.PAD - @as(f32, @floatFromInt(lw));
    t.statusDot(@intFromFloat(lx - 11), TITLE_H / 2, label_c);
    t.text(label, @intFromFloat(lx), (TITLE_H - 12) / 2, 12, label_c);
    // The Cloudflare mark: an orange dot and who you are, to the left of the server status, while
    // connected — the account is a standing fact about this session, so it lives in the chrome.
    if (cf_on and poll_silent == null) {
        const who: []const u8 = if (cfn_n > 0) cfn[0..cfn_n] else "cloudflare";
        const max_w: f32 = 180;
        const cx = lx - 11 - 22 - max_w;
        t.statusDot(@intFromFloat(cx - 11), TITLE_H / 2, CF_ORANGE);
        t.textClip(who, @intFromFloat(cx), (TITLE_H - 12) / 2, 12, t.fg_dim, @intFromFloat(max_w));
    }

    for (WindowButtons.all) |button| {
        const hot = ui.win_buttons.hot == button;
        t.winButton(WindowButtons.rect(sw, button), switch (button) {
            .minimize => .minimize,
            .maximize => if (ui.win_max) .restore else .maximize,
            .close => .close,
        }, if (!hot) .idle else if (ui.win_buttons.held == button) .pressed else .hover);
    }
    // Keep the divider continuous under the full-height button hit areas.
    t.hline(0, TITLE_H - 1, @intFromFloat(sw), t.border);
}

fn drawFileMenu(store: *Store) void {
    const items = [_][:0]const u8{ t.z("New swarm", .{}), t.z("Refresh now", .{}), t.z("Open data folder", .{}), t.z("Themes folder", .{}), t.z("Quit", .{}) };
    const w: f32 = 190;
    const ih: f32 = 32;
    const fr = tbFileRect();
    const r = t.Rect{ .x = fr.x, .y = TITLE_H, .width = w, .height = ih * items.len + 12 };
    t.panelBordered(r, t.bg_dark, t.border);
    // click-away closes
    if (rl.isMouseButtonPressed(.left) and !t.hovering(r) and !t.hovering(fr)) ui.file_menu = false;
    var yy = r.y + 6;
    for (items, 0..) |it, i| {
        const ir = t.Rect{ .x = r.x + 6, .y = yy, .width = w - 12, .height = ih };
        const hot = t.hovering(ir);
        if (hot) {
            t.panel(ir, t.bg_hl);
            t.wantCursor(.pointing_hand);
        }
        t.text(it, @intFromFloat(ir.x + 12), @intFromFloat(ir.y + (ih - 13) / 2), 13, if (i == 4) t.red else t.fg);
        if (hot and rl.isMouseButtonPressed(.left)) {
            ui.file_menu = false;
            switch (i) {
                0 => gotoDeploy(),
                1 => store.pushCmd(store_mod.mkCmd(.refresh_now, "", "")),
                2 => store.pushCmd(store_mod.mkCmd(.open_folder, "", "")),
                // Open <data>/themes so a user can drop in their own *.lua theme (see PLUGINS.md). The
                // server compiles the workspace to themes.json, which the desk cycle reads.
                3 => store.pushCmd(store_mod.mkCmd(.open_folder, "themes", "")),
                4 => ui.close_req = true,
                else => {},
            }
        }
        yy += ih;
    }
}

fn drawResizeGrip() void {
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const sh: f32 = @floatFromInt(rl.getScreenHeight());
    var i: i32 = 0;
    while (i < 3) : (i += 1) {
        const o: f32 = @floatFromInt(4 + i * 4);
        rl.drawLineEx(.{ .x = sw - o, .y = sh - 4 }, .{ .x = sw - 4, .y = sh - o }, 1.0, t.comment);
    }
}

// -------------------------------------------------------------------------------- setup

// ASCII 32..126, PLUS the full Latin-1 supplement (0xA0..0xFF) and the General-Punctuation dashes/quotes.
// LLM-authored goal text is littered with these (non-breaking space 0xA0, non-breaking hyphen 0x2011, …);
// requesting the real codepoints from the TTF renders them as the proper space/dash instead of tofu ('?').
const glyph_set = blk: {
    const extra = [_]i32{ 0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2026, 0x2192, 0x25CF, 0x25CB };
    // Math glyphs so LaTeX-ish formulas render legibly (see mdutil.mathToUnicode): fraction slash, arrows,
    // operators/relations, set symbols, a couple of scattered subscript letters (i j r u v). Greek block and the
    // contiguous super/subscript block are added as ranges below.
    const mathops = [_]i32{ 0x2044, 0x2190, 0x2191, 0x2193, 0x21D2, 0x2202, 0x2207, 0x2208, 0x2209, 0x220F, 0x2211, 0x221A, 0x221D, 0x221E, 0x2229, 0x222A, 0x222B, 0x2248, 0x2260, 0x2261, 0x2264, 0x2265, 0x22C5, 0x25E6, 0x1D62, 0x1D63, 0x1D64, 0x1D65, 0x2C7C };
    const latin1 = 0xFF - 0xA0 + 1; // 0xA0..0xFF inclusive
    const greek = 0x03C9 - 0x0391 + 1; // Greek letters used in math (upper + lower)
    const supsub = 0x209C - 0x2070 + 1; // super/subscript digits, signs, and common subscript letters
    var arr: [95 + latin1 + extra.len + mathops.len + greek + supsub]i32 = undefined;
    var i: usize = 0;
    var c: i32 = 32;
    while (c <= 126) : (c += 1) {
        arr[i] = c;
        i += 1;
    }
    c = 0xA0;
    while (c <= 0xFF) : (c += 1) {
        arr[i] = c;
        i += 1;
    }
    c = 0x0391;
    while (c <= 0x03C9) : (c += 1) {
        arr[i] = c;
        i += 1;
    }
    c = 0x2070;
    while (c <= 0x209C) : (c += 1) {
        arr[i] = c;
        i += 1;
    }
    for (extra) |e| {
        arr[i] = e;
        i += 1;
    }
    for (mathops) |e| {
        arr[i] = e;
        i += 1;
    }
    break :blk arr;
};

// Two fonts: a clean proportional SANS for the UI (Calibri on Windows — modern + rounded, deliberately NOT
// Segoe UI) and a MONOSPACE for the log console so its columns align. Per-OS fallbacks pick the nearest
// clean sans / mono.
fn uiCandidates() []const [:0]const u8 {
    return switch (builtin.os.tag) {
        .windows => &.{ "C:/Windows/Fonts/calibri.ttf", "C:/Windows/Fonts/corbel.ttf", "C:/Windows/Fonts/candara.ttf", "C:/Windows/Fonts/segoeui.ttf" },
        .macos => &.{ "/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/HelveticaNeue.ttc", "/Library/Fonts/Arial.ttf" },
        else => &.{ "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/TTF/DejaVuSans.ttf", "/usr/share/fonts/liberation/LiberationSans-Regular.ttf" },
    };
}
fn monoCandidates() []const [:0]const u8 {
    return switch (builtin.os.tag) {
        .windows => &.{ "C:/Windows/Fonts/consola.ttf", "C:/Windows/Fonts/lucon.ttf", "C:/Windows/Fonts/cour.ttf" },
        .macos => &.{ "/System/Library/Fonts/Menlo.ttc", "/System/Library/Fonts/SFNSMono.ttf", "/System/Library/Fonts/Courier.ttc" },
        else => &.{ "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", "/usr/share/fonts/TTF/DejaVuSansMono.ttf", "/usr/share/fonts/liberation/LiberationMono-Regular.ttf" },
    };
}

/// Bold system faces mirroring uiCandidates — the text-weight setting for the standard face.
fn uiBoldCandidates() []const [:0]const u8 {
    return switch (builtin.os.tag) {
        .windows => &.{ "C:/Windows/Fonts/calibrib.ttf", "C:/Windows/Fonts/corbelb.ttf", "C:/Windows/Fonts/candarab.ttf", "C:/Windows/Fonts/segoeuib.ttf" },
        .macos => &.{ "/Library/Fonts/Arial Bold.ttf", "/System/Library/Fonts/HelveticaNeue.ttc" },
        else => &.{ "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf", "/usr/share/fonts/liberation/LiberationSans-Bold.ttf" },
    };
}

/// Italic system faces mirroring uiCandidates — the chat markdown's *em* spans.
fn uiItalicCandidates() []const [:0]const u8 {
    return switch (builtin.os.tag) {
        .windows => &.{ "C:/Windows/Fonts/calibrii.ttf", "C:/Windows/Fonts/corbeli.ttf", "C:/Windows/Fonts/candarai.ttf", "C:/Windows/Fonts/segoeuii.ttf" },
        .macos => &.{ "/Library/Fonts/Arial Italic.ttf", "/System/Library/Fonts/HelveticaNeue.ttc" },
        else => &.{ "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf", "/usr/share/fonts/TTF/DejaVuSans-Oblique.ttf", "/usr/share/fonts/liberation/LiberationSans-Italic.ttf" },
    };
}

/// Dyslexia mode's UI face at `size`: the BUNDLED OpenDyslexic (SIL OFL), rasterized from the copy
/// EMBEDDED in the exe. Falls back to the on-disk copies and then to system faces on the British Dyslexia
/// Association's recommended list, so the mode still helps if the embed fails to rasterize.
///
/// The embed is what makes this correct in a released bundle: the disk candidates below are CWD-relative,
/// so outside the repo they all missed and "dyslexia mode" quietly rendered in Comic Sans / Verdana.
fn loadDyslexiaFontAt(bold: bool, size: i32) ?rl.Font {
    if (assets.dyslexicFont(bold, size, glyph_set[0..])) |f| return f;
    return loadFontAt(dyslexiaCandidates(bold), size);
}

/// On-disk / system fallbacks for the dyslexia face — see loadDyslexiaFontAt, which tries the embedded
/// copy before any of these.
fn dyslexiaCandidates(bold: bool) []const [:0]const u8 {
    if (bold) return &.{
        "assets/fonts/OpenDyslexic3-Bold.ttf",
        "desk/assets/fonts/OpenDyslexic3-Bold.ttf",
        "../assets/fonts/OpenDyslexic3-Bold.ttf",
        "../desk/assets/fonts/OpenDyslexic3-Bold.ttf",
        "C:/Windows/Fonts/comicbd.ttf",
        "C:/Windows/Fonts/verdanab.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    };
    return &.{
        "assets/fonts/OpenDyslexic3-Regular.ttf",
        "desk/assets/fonts/OpenDyslexic3-Regular.ttf",
        "../assets/fonts/OpenDyslexic3-Regular.ttf",
        "../desk/assets/fonts/OpenDyslexic3-Regular.ttf",
        "C:/Windows/Fonts/comic.ttf",
        "C:/Windows/Fonts/verdana.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    };
}

var font_dyslexia_applied: bool = false; // what the loaded UI atlas currently is (frame loop reconciles)
var font_bold_applied: bool = false;

/// (Re)load the proportional UI font per the accessibility settings and hand it to the theme, which also
/// derives the face's optical-size compensation (OpenDyslexic's glyphs are ~2/3 of Calibri's at the same
/// px — uncompensated, dyslexia mode rendered unreadably small). GL texture work — RENDER THREAD ONLY.
/// On load failure the current font stays (the caller records the attempt so a missing bold file can't
/// turn into a per-frame retry storm).
fn applyUiFont(dyslexia: bool, bold: bool) void {
    const loaded = if (dyslexia)
        loadDyslexiaFontAt(bold, 48)
    else
        loadUiFont(bold);
    if (loaded) |f| {
        var fm = f;
        rl.genTextureMipmaps(&fm.texture);
        rl.setTextureFilter(fm.texture, .trilinear);
        const comp = t.swapFont(fm);
        log.info("ui font applied (dyslexia={} bold={}) glyphs={d} comp={d:.2}", .{ dyslexia, bold, fm.glyphCount, comp });
    } else {
        log.warn("ui font load FAILED (dyslexia={} bold={}) - keeping the current font", .{ dyslexia, bold });
    }
}
/// The site's reading face, or the system's when the bundled one does not load.
fn loadUiFont(bold: bool) ?rl.Font {
    const system = if (bold) uiBoldCandidates() else uiCandidates();
    return assets.brandFont(if (bold) .ui_bold else .ui, 48, glyph_set[0..], system) orelse loadFontAt(system, 48);
}
fn loadFontAt(candidates: []const [:0]const u8, size: i32) ?rl.Font {
    for (candidates) |path| {
        if (rl.loadFontEx(path, size, glyph_set[0..])) |f| {
            if (f.glyphCount > 0) return f;
        } else |_| {}
    }
    return null;
}

/// Mipmaps + trilinear on a freshly loaded face — the same multi-size crispness recipe the base fonts use.
fn prepFont(f: rl.Font) rl.Font {
    var fm = f;
    rl.genTextureMipmaps(&fm.texture);
    rl.setTextureFilter(fm.texture, .trilinear);
    return fm;
}

/// (Re)load the chat markdown's STRONG + EM variant faces to match the active UI face. Regular face: the
/// system bold + italic variants. Weight setting ON: the base face IS already bold, so strong keeps the
/// bold file but renders double-struck (setStrongDistinct(false)) to keep a visible emphasis step.
/// Dyslexia mode: the bundled OpenDyslexic bold for strong and NO italic — slanted glyphs hurt exactly the
/// readers that mode serves, so *em* stays upright there. GL texture work — RENDER THREAD ONLY.
fn applyChatVariantFonts(dyslexia: bool, bold: bool) void {
    var strong: ?rl.Font = null;
    var em: ?rl.Font = null;
    var headings: ?rl.Font = null;
    if (dyslexia) {
        if (loadDyslexiaFontAt(true, 48)) |f| strong = prepFont(f);
    } else {
        if (assets.brandFont(.ui_bold, 48, glyph_set[0..], uiBoldCandidates())) |f| {
            strong = prepFont(f); // Geist has no italic: *em* stays upright rather than changing family mid-line
        } else {
            if (loadFontAt(uiBoldCandidates(), 48)) |f| strong = prepFont(f);
            if (loadFontAt(uiItalicCandidates(), 48)) |f| em = prepFont(f);
        }
        if (assets.brandFont(.heading, 48, glyph_set[0..], uiBoldCandidates())) |f| headings = prepFont(f);
    }
    t.swapHeading(headings);
    t.swapStrong(strong);
    t.swapEm(em);
    t.setStrongDistinct(strong != null and !bold);
    log.info("chat variant fonts (dyslexia={} bold={}): strong={} em={}", .{ dyslexia, bold, strong != null, em != null });
}

fn makeIcon() rl.Image {
    // EMBEDDED FIRST — the window + taskbar icon must survive in a released bundle. The CWD-relative probes
    // below only ever hit when launched from the repo, so on their own they left every bundle showing the
    // procedural bust at the bottom of this function.
    if (assets.iconImage()) |img| return img;
    const candidates = [_][:0]const u8{
        "assets/icon48x48.png",
        "desk/assets/icon48x48.png",
        "../assets/icon48x48.png",
        "../desk/assets/icon48x48.png",
    };
    for (candidates) |path| {
        if (rl.loadImage(path)) |img| return img else |_| {}
    }

    var img = rl.genImageColor(64, 64, .{ .r = 0x1a, .g = 0x1b, .b = 0x26, .a = 255 });
    const mag = rl.Color{ .r = 0xbb, .g = 0x9a, .b = 0xf7, .a = 255 };
    // agent bust: broad shoulders (wider than head) + head — the person silhouette, not a padlock.
    rl.imageDrawRectangle(&img, 12, 36, 40, 22, mag);
    rl.imageDrawCircle(&img, 32, 26, 13, mag);
    return img;
}

fn syncThemeFromStore(store: *Store, gpa: std.mem.Allocator, io: std.Io) void {
    // Merge the server's compiled theme workspace (user themes + builtins) from <data>/themes/themes.json,
    // then apply the persisted choice by id. Falls back to the legacy u8 scheme (0/1/2) for a settings file
    // written before themes became ids. loadThemesJson is offline-safe (keeps the 3 builtins if the cache
    // is absent), so this runs every frame cheaply once loaded — but the JSON re-read is only worth doing
    // when the persisted id actually changed, so callers gate the reload; see the boot + frame sites.
    store.lock();
    var dd_buf: [256]u8 = undefined;
    const dd_src = store.settings.dataDir();
    const dd_len = @min(dd_src.len, dd_buf.len);
    @memcpy(dd_buf[0..dd_len], dd_src[0..dd_len]);
    var tid_buf: [24]u8 = undefined;
    const tid_src = store.settings.themeId();
    const tid_len = @min(tid_src.len, tid_buf.len);
    @memcpy(tid_buf[0..tid_len], tid_src[0..tid_len]);
    const legacy = store.settings.theme;
    store.unlock();
    _ = gpa;
    _ = io;
    t.initThemes();
    const want = if (tid_len > 0) tid_buf[0..tid_len] else t.idForUnset(legacy);
    _ = t.applyById(want);
}

/// Cheap per-frame theme sync: apply the persisted theme id if it differs from the active one. No JSON
/// read, no allocation — just a compare + (rare) palette swap. This is what catches the async loadSettings
/// landing a persisted theme after boot, and keeps the frame loop honest without re-parsing the workspace.
fn applyPersistedTheme(store: *Store) void {
    store.lock();
    var tid_buf: [24]u8 = undefined;
    const tid_src = store.settings.themeId();
    const tid_len = @min(tid_src.len, tid_buf.len);
    @memcpy(tid_buf[0..tid_len], tid_src[0..tid_len]);
    const legacy = store.settings.theme;
    store.unlock();
    const want = if (tid_len > 0) tid_buf[0..tid_len] else t.idForUnset(legacy);
    if (std.mem.eql(u8, want, t.activeId())) return; // already showing it — nothing to do
    _ = t.applyById(want);
}

/// NL_FAMILY_VIEW in this process's environment (the family view's desk half). DEFAULT ON since 2026-11-19, the
/// server's rule (family.flagDefaultOn): unset is on, and "0", "off" or an empty value switches it off. Read ONCE,
/// before the poller and chat threads start, into Store.family_on, so both threads read one field and never the
/// environment.
fn familyEnvOn(gpa: std.mem.Allocator) bool {
    var env = std.process.Environ.createMap(llm.osEnviron(), gpa) catch return false;
    defer env.deinit();
    const v = env.get("NL_FAMILY_VIEW") orelse return true;
    return store_mod.familyFlagOn(v);
}

fn seedName(buf: []u8) usize {
    const s = "swarm";
    @memcpy(buf[0..s.len], s);
    return s.len;
}

fn seedSettings(store: *Store, gpa: std.mem.Allocator, io: std.Io, pinned: ?[]const u8, attach: ?AttachTarget) void {
    seedChatDefaults(store);
    if (builtin.os.tag == .linux) {
        store.mesh_os = std.c.getenv("MESHTOR_GARRETT_SOCKET") != null or
            if (std.Io.Dir.cwd().access(io, "/usr/local/lib/meshtor/garrett_tools.py", .{})) true else |_| false;
    }
    if (std.c.getenv("NL_TOOL_MAP")) |p| {
        const value = std.mem.span(p);
        store.settings.tool_map = value.len > 0 and value[0] != '0' and !std.ascii.eqlIgnoreCase(value, "off");
    }
    if (std.c.getenv("NL_CLEF")) |p| {
        const value = std.mem.span(p);
        store.settings.clef = value.len > 0 and value[0] != '0' and !std.ascii.eqlIgnoreCase(value, "off");
    }
    seedDataDir(store, gpa, io, pinned);
    // An attaching desk's server is decided before any settings file is read: the one holding the data dir. The chat
    // thread's loader sees the pin and leaves the target alone (chat.zig loadSettings).
    if (attach) |a| {
        store.lock();
        defer store.unlock();
        store.settings.pinTarget(a.port, a.host);
    }
}

fn seedDataDir(store: *Store, gpa: std.mem.Allocator, io: std.Io, pinned: ?[]const u8) void {
    // A caller-pinned data dir (the in-process GUI: the server already resolved it from its own executable
    // path) wins outright — no probing, because the CWD-relative candidates below are meaningless when
    // `veil` was launched from an arbitrary directory.
    if (pinned) |dd| {
        if (dd.len > 0) {
            setDataDir(store, dd);
            loadDesktopKey(store, gpa, io, dd);
            return;
        }
    }
    const candidates = [_][]const u8{ "data", "../data", "../../data", "../nl-veil/data" };
    for (candidates) |c| {
        if (dirExists(io, c)) {
            setDataDir(store, c);
            loadDesktopKey(store, gpa, io, c);
            return;
        }
    }
    setDataDir(store, "data");
    loadDesktopKey(store, gpa, io, "data");
}

/// Chat provider defaults: local Ollama + the catalog's local default model. The chat thread overwrites
/// these with the persisted .veil-desk/settings.json right after it starts.
fn seedChatDefaults(store: *Store) void {
    store.lock();
    defer store.unlock();
    const s = &store.settings;
    s.chat_kind = 0;
    const model = catalog.defaults.local_model; // the catalog's local default (models.yaml)
    const n = @min(model.len, s.chat_model.len);
    @memcpy(s.chat_model[0..n], model[0..n]);
    s.chat_model_len = @intCast(n);
}

/// Auto-load the admin API key the server dropped at <data>/.desktop_key so Deploy works with no manual
/// paste. The desktop is a same-machine companion; the key is the server's own local admin key.
fn loadDesktopKey(store: *Store, gpa: std.mem.Allocator, io: std.Io, dd: []const u8) void {
    const path = std.fmt.allocPrint(gpa, "{s}/.desktop_key", .{dd}) catch return;
    defer gpa.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256)) catch return;
    defer gpa.free(data);
    const key = std.mem.trim(u8, data, " \r\n\t");
    if (key.len == 0) return;
    store.lock();
    defer store.unlock();
    const n = @min(key.len, store.settings.token.len);
    @memcpy(store.settings.token[0..n], key[0..n]);
    store.settings.token_len = @intCast(n);
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn setDataDir(store: *Store, dd: []const u8) void {
    store.lock();
    defer store.unlock();
    const n = @min(dd.len, store.settings.data_dir.len);
    @memcpy(store.settings.data_dir[0..n], dd[0..n]);
    store.settings.data_dir_len = @intCast(n);
}

fn autoSelect(store: *Store) bool {
    store.lock();
    const have = store.swarm_count > 0;
    var id: [96]u8 = undefined; // = scan.SwarmSummary.id capacity; a [64] here panicked on a wider roster id
    var idn: usize = 0;
    if (have and store.selected_len == 0) {
        idn = @min(store.swarms[0].id_len, id.len);
        @memcpy(id[0..idn], store.swarms[0].id[0..idn]);
    }
    store.unlock();
    if (have and idn > 0) {
        store.pushCmd(store_mod.mkCmd(.select, id[0..idn], ""));
        return true;
    }
    return have;
}

// ------------------------------------------------------------------- hide / show / exit reason

/// Write the exit reason beside the rest of the desk's state. The two original writes used a CWD-relative
/// path while runApp holds an absolute data dir, so launched from anywhere but the repo root they landed
/// somewhere else or failed silently.
fn exitReason(store: *Store, why: [:0]const u8) void {
    var pb: [700]u8 = undefined;
    store.lock();
    const dd = store.settings.dataDir();
    const n = @min(dd.len, pb.len - 32);
    @memcpy(pb[0..n], dd[0..n]);
    store.unlock();
    var full: [768]u8 = undefined;
    const path = std.fmt.bufPrintZ(&full, "{s}/desk-exit-reason.txt", .{pb[0..n]}) catch return;
    _ = rl.saveFileText(path, why);
    log.info("desk exiting: {s}", .{why});
}

var hide_hinted = false;

/// Put the desk away without ending the process. The server, the workers and the tray keep running.
fn hideDesk(store: *Store, tray: *tray_mod.Tray, gpa: std.mem.Allocator) void {
    if (ui.hidden) return;
    // Stale interaction state must not survive the hide, or the window comes back mid-drag with a menu open.
    ui.dragging = false;
    ui.resizing = false;
    ui.file_menu = false;
    // MANDATORY before hiding: a minimized window sends PollInputEvents down the blocking glfwWaitEvents
    // branch, which would starve the idle loop and feed the watchdog false stalls.
    if (rl.isWindowMinimized()) rl.clearWindowState(.{ .window_minimized = true });
    ui.hidden = true;
    rl.setWindowState(.{ .window_hidden = true });
    log.info("desk hidden to tray — server still running", .{});
    // The first hide is the one moment the app can look like it died: the window is gone from the screen,
    // the taskbar and Alt-Tab at once, and Windows 11 parks new tray icons in the overflow flyout, so a
    // successful NIM_ADD does not prove the user can SEE the icon. Say where it went, once per session.
    if (!hide_hinted) {
        hide_hinted = true;
        tray.notify(gpa, "Agent Garrett is still running", "Click the tray icon to reopen the desk. Right-click > Quit to stop the server.", 0);
    }
    _ = store;
}

/// Bring the desk back — from hidden OR merely minimized, since the tray icon is the way back from both.
fn showDesk() void {
    if (!ui.hidden and !rl.isWindowMinimized()) return;
    // clearWindowState(hidden) is the ONLY un-hide; restoreWindow never shows a hidden window. Doing it in
    // the other order would let SW_RESTORE reveal the window behind raylib's back while the HIDDEN flag
    // stayed set, desyncing the next hide into a silent no-op.
    if (ui.hidden) rl.clearWindowState(.{ .window_hidden = true });
    rl.restoreWindow();
    rl.setWindowFocused(); // the shell's show is SW_SHOWNA and does not activate
    ui.hidden = false;
    ui.dragging = false;
    ui.resizing = false;
    ui.file_menu = false;
    ui.tot_frames = 60; // come back at full frame rate, not the idle pacer
    log.info("desk reopened from tray", .{});
}

// -------------------------------------------------------------------------------- tray pump

fn pumpTray(store: *Store, tray: *tray_mod.Tray, gpa: std.mem.Allocator) void {
    store.lock();
    tray.setOnline(store.server_online);
    var notify_on = store.settings.notify;
    tray.setNotifyEnabled(notify_on);
    var to_send: [8]store_mod.Notif = undefined;
    var send_n: usize = 0;
    var i: usize = 0;
    while (i < store.notif_count) : (i += 1) {
        const idx = (store.notif_head + i) % store.notifs.len;
        if (store.notifs[idx].fresh) {
            store.notifs[idx].fresh = false;
            if (send_n < to_send.len) {
                to_send[send_n] = store.notifs[idx];
                send_n += 1;
            }
        }
    }
    store.unlock();
    tray.pump(); // the once-per-process Windows chores (first-run promotion out of the overflow flyout, NIM_ADD retry); reads no messages
    if (tray.takeRestoreRequest()) showDesk();

    while (true) {
        switch (tray.takeMenuAction()) {
            .none => break,
            .open_settings => {
                showDesk();
                setTab(.settings);
            },
            .toggle_notifications => {
                store.lock();
                store.settings.notify = !store.settings.notify;
                const now_on = store.settings.notify;
                store.unlock();
                tray.setNotifyEnabled(now_on);
                notify_on = now_on;
                if (now_on) tray.notify(gpa, garrett_setup.product, "Notifications enabled", 0);
            },
            .refresh_now => store.pushCmd(store_mod.mkCmd(.refresh_now, "", "")),
            .quit => ui.close_req = true,
        }
    }

    for (to_send[0..send_n]) |*n| {
        if (n.asks) tray.notify(gpa, garrett_setup.product, "The sentinel paused a program. It waits for your answer in the app.", n.accent) else if (notify_on) tray.notify(gpa, garrett_setup.product, "Open the app to review an update.", n.accent);
    }
}

// -------------------------------------------------------------------------------- input

/// Switch tabs from ANY input path (digit shortcut or tab click). Resetting open_dd here keeps a dropdown
/// opened on one tab from bleeding onto — or silently blocking every text field of — the next tab (a stray
/// open dropdown wedges focus, and thus Ctrl+V/Ctrl+C, which only run on the focused field). Landing focus
/// in the chat input on the way into Chat lets the app be driven from the keyboard. When a digit key triggers
/// the switch, that keypress also queued a character; swallow it so "2" doesn't type a literal '2' into the
/// input it just focused.
fn setTab(tabv: Tab) void {
    if (ui.tab == .settings and tabv != .settings) discardModelKeys();
    if (inAppSettings() and tabv != .settings) {
        resetWebForm();
        ui.web_refresh = true;
    }
    ui.tab = tabv;
    ui.open_dd = .none;
    ui.focus = if (tabv == .chat) .c_input else .none;
    if (tabv == .chat) while (rl.getCharPressed() > 0) {}; // drain the trigger digit; don't type it into the field
}

/// Jump to the deploy form — an INNER tab of Swarm (there is no Deploy top tab anymore).
fn gotoDeploy() void {
    setTab(.swarm);
    ui.swarm_inner = .deploy;
}

fn dashboardOpen(store: *Store) bool {
    store.lock();
    defer store.unlock();
    return store.dashboard_open;
}

fn handleKeys(store: *Store) void {
    // any handled shortcut counts as activity so the redraw stays at 60fps for a beat (see the FPS gate)
    if (rl.isKeyPressed(.f12) or rl.isKeyPressed(.one) or rl.isKeyPressed(.two) or rl.isKeyPressed(.three) or
        rl.isKeyPressed(.four) or rl.isKeyPressed(.five) or rl.isKeyPressed(.six) or rl.isKeyPressed(.seven) or rl.isKeyPressed(.eight) or
        rl.isKeyPressed(.enter) or rl.isKeyPressed(.escape) or rl.isKeyPressed(.tab) or rl.isKeyDown(.left_control)) ui.input_active = true;
    if (rl.isKeyPressed(.f12)) ui.show_log = !ui.show_log; // debug log overlay
    if (ui.focus == .none) {
        if (rl.isKeyPressed(.one)) setTab(.dashboard);
        if (rl.isKeyPressed(.two)) setTab(.chat);
        if (rl.isKeyPressed(.three)) setTab(.scheduled);
        if (rl.isKeyPressed(.four)) setTab(.swarm);
        if (rl.isKeyPressed(.five) or rl.isKeyPressed(.six)) setTab(.settings);
        if (rl.isKeyPressed(.seven)) gotoDeploy(); // deploy lives inside Swarm now
    }
    // Returning to Chat normally focuses the draft. In a dashboard preview
    // the composer is hidden, so typing and pasting must leave it alone.
    if (ui.tab == .chat and (ui.focus == .c_input or ui.focus == .c_rename) and dashboardOpen(store)) ui.focus = .none;
    // Keyboard copy — ONE priority chain, NOT gated on focus (the Chat tab force-focuses the prompt input and
    // clicks never clear focus, so a focus gate would make "select text, Ctrl+C" copy the empty input instead):
    //   1. the focused field's OWN selection (Ctrl+A in a field must beat a stale transcript drag)
    //   2. a transcript select-all (Ctrl+A outside a field selection)   3. an active drag-selection
    //   4. Ctrl+Shift+C → the WHOLE conversation   5. the focused field's text   6. the LAST veil answer
    {
        const ctrl = rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control);
        const shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
        // Ctrl+A on the chat TRANSCRIPT (no field content to select) = select the whole conversation —
        // the standard chat-app read of select-all. In a field with text, editField's Ctrl+A wins.
        if (ctrl and rl.isKeyPressed(.a) and ui.tab == .chat and ui.chat_inner == .chat) {
            const field_has_text = if (focusedField()) |f| f.len > 0 else false;
            if (!field_has_text) {
                ui.conv_selected = true;
                store.pushNotif("Conversation selected", "Ctrl+C copies the whole conversation", 0);
            }
        }
        if (rl.isMouseButtonPressed(.left)) ui.conv_selected = false; // any click drops the select-all
        if (ctrl and rl.isKeyPressed(.c) and ui.focus != .web_password) {
            const field_sel: ?[2]usize = if (focusedField()) |f| f.selRange() else null;
            if (field_sel) |rg| {
                const f = focusedField().?;
                copyToClipboard(f.buf[rg[0]..rg[1]]);
                markCopied();
            } else if (ui.focus == .con_input) {
                // the terminal owns Ctrl+C, as a terminal does: drawMicroConsole copies its selection, else stops
                // the running command, else cancels the line being typed
            } else if (ui.conv_selected) {
                copyConversation(store);
                ui.conv_selected = false;
            } else if (ui.tab == .chat and ui.chat_inner == .chat and sel_text_len > 0) {
                copyToClipboard(sel_text[0..sel_text_len]);
                markCopied();
            } else if (shift) {
                copyConversation(store);
            } else if (focusedField()) |f| {
                if (f.len > 0) copyToClipboard(f.str());
            } else {
                var last: ?store_mod.ChatMsg = null;
                store.lock();
                const messages = store.visibleMessages();
                var i: usize = messages.len;
                while (i > 0) {
                    i -= 1;
                    if (messages[i].role == .veil) {
                        last = messages[i];
                        break;
                    }
                }
                store.unlock();
                if (last) |m| if (m.textStr().len > 0) copyToClipboard(m.textStr());
            }
        }
    }
    readKeys();
    const list_escape = commandKeys(store);
    if (focusedField()) |f| editField(store, f);
    if (inAppSettings()) {
        if (rl.isKeyPressed(.escape)) resetWebForm();
        if (ui.focus == .web_email or ui.focus == .web_password) {
            const reverse = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
            if (rl.isKeyPressed(.tab)) {
                if (ui.focus == .web_email and !reverse) {
                    ui.focus = .web_password;
                    store.pushNarr("Password, 8 to 200 characters.");
                } else if (ui.focus == .web_password and reverse) {
                    ui.focus = .web_email;
                    store.pushNarr("Email.");
                } else ui.focus = .none;
            } else if (rl.isKeyPressed(.enter) or rl.isKeyPressed(.kp_enter)) {
                if (ui.focus == .web_email) {
                    ui.focus = .web_password;
                    store.pushNarr("Password, 8 to 200 characters.");
                } else createWebLogin(store);
            }
        }
    }
    if (rl.isKeyPressed(.escape) and ui.focus == .con_input and (ui.con_input.len > 0 or ui.con_sel_on)) {
        // in the terminal, Escape reverts the line being typed (and drops a selection) — PSReadLine's
        // RevertLine — and keeps the keyboard; an empty line's Escape leaves the terminal as before
        ui.con_input.clear();
        ui.con_sel_on = false;
        ui.con_comp.n = 0;
    } else if (rl.isKeyPressed(.escape) and !list_escape) {
        ui.focus = .none;
        ui.file_menu = false;
        ui.c_renaming = false;
    }
}

/// The commands to offer for what is in the message box, as indexes into chat_commands.all. Empty = no list.
fn commandRows(buf: *[commands.all.len]u8) []const u8 {
    if (ui.tab != .chat or ui.chat_inner != .chat or ui.focus != .c_input or ui.open_dd != .none or ui.cmd_shut_at > 0) return buf[0..0];
    return commands.matches(ui.c_input.str(), buf);
}

fn commandsOpen() bool {
    var b: [commands.all.len]u8 = undefined;
    return commandRows(&b).len > 0;
}

/// Whether the pointer is on the command list, so what lies under it must not react.
fn overCommands() bool {
    return ui.cmd_list.width > 0 and t.hovering(ui.cmd_list);
}

/// Put a chosen command in the message box and close the list. True when the command is whole and can be sent.
fn takeCommand(c: commands.Command) bool {
    var b: [96]u8 = undefined;
    setField(&ui.c_input, commands.insertion(c, &b));
    ui.cmd_shut_at = ui.c_input.len;
    ui.input_active = true;
    return c.args.len == 0;
}

/// The command list's keys, read before the message box sees them: Up and Down move the choice, Tab puts it in the
/// box, Enter does the same and also sends a command that needs nothing more, Escape closes the list. True when this
/// frame's Escape was the list's, so the message box keeps the keyboard.
fn commandKeys(store: *Store) bool {
    ui.cmd_ate_enter = false;
    const typed = ui.c_input.str();
    // text that got shorter, or is no command any more, opens the list again
    if (ui.cmd_shut_at > 0 and (typed.len < ui.cmd_shut_at or typed[0] != '/')) ui.cmd_shut_at = 0;
    if (ui.cmd_len != typed.len) {
        ui.cmd_len = typed.len;
        ui.cmd_sel = 0;
        ui.cmd_scroll = 0;
        ui.cmd_moved = false;
    }
    var b: [commands.all.len]u8 = undefined;
    const rows = commandRows(&b);
    if (rows.len == 0) return false;
    if (rl.isKeyPressed(.escape)) {
        ui.cmd_shut_at = @max(1, typed.len);
        return true;
    }
    const down = rl.isKeyPressed(.down) or rl.isKeyPressedRepeat(.down);
    if (down or rl.isKeyPressed(.up) or rl.isKeyPressedRepeat(.up)) {
        // the first Down on an untouched list stays on the top row: it is already the choice
        ui.cmd_sel = wrap(ui.cmd_sel, if (down) 1 else -1, rows.len);
        ui.cmd_moved = true;
        ui.input_active = true;
        var nb: [160]u8 = undefined;
        const c = commands.all[rows[ui.cmd_sel]];
        store.pushNarr(std.fmt.bufPrint(&nb, "{s} {s}. {s}", .{ c.text, c.args, c.about }) catch c.about);
    }
    const c = commands.all[rows[@min(ui.cmd_sel, rows.len - 1)]];
    const shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
    if (rl.isKeyPressed(.tab)) {
        _ = takeCommand(c);
    } else if (!shift and (rl.isKeyPressed(.enter) or rl.isKeyPressed(.kp_enter))) {
        // a whole command typed out is sent as it stands, unless another row was picked
        if (ui.cmd_moved or !commands.complete(typed)) ui.cmd_ate_enter = !takeCommand(c);
    }
    return false;
}

/// The command list, over the message box and on top of the chat. Clicking a row puts the command in the box.
fn drawCommandList() void {
    var b: [commands.all.len]u8 = undefined;
    const rows = commandRows(&b);
    const box = ui.cmd_box;
    const ih: f32 = t.textH(13) + 12;
    const room = box.y - 4 - 8 - 48; // under the title bar and the tab row
    ui.cmd_list = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    if (rows.len == 0 or box.width < 80 or room < ih) return;
    const fit: usize = @intFromFloat(@divTrunc(room, ih));
    const vis = @min(rows.len, @min(fit, 10));
    const list = t.Rect{ .x = box.x, .y = box.y - 4 - (ih * @as(f32, @floatFromInt(vis)) + 8), .width = @min(box.width, 680), .height = ih * @as(f32, @floatFromInt(vis)) + 8 };
    ui.cmd_list = list;
    t.panelBordered(list, t.bg_dark, t.blue);
    const sel = @min(ui.cmd_sel, rows.len - 1);
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(list)) {
        ui.cmd_scroll = if (wheel > 0) ui.cmd_scroll -| 1 else ui.cmd_scroll + 1;
    } else if (rl.isKeyDown(.down) or rl.isKeyDown(.up)) { // the choice stays in sight
        if (sel < ui.cmd_scroll) ui.cmd_scroll = sel;
        if (sel >= ui.cmd_scroll + vis) ui.cmd_scroll = sel + 1 - vis;
    }
    ui.cmd_scroll = @min(ui.cmd_scroll, rows.len - vis);
    // the descriptions line up behind the longest command, and are left out where there is no room to read them
    var name_w: i32 = 0;
    for (commands.all) |c| name_w = @max(name_w, t.measure(t.z("{s}", .{c.text}), 13) + 7 + t.measure(t.z("{s}", .{c.args}), 13));
    const about_x: i32 = @as(i32, @intFromFloat(list.x)) + 16 + name_w + 20;
    const about_w: i32 = @as(i32, @intFromFloat(list.x + list.width)) - 16 - about_x;
    var y = list.y + 4;
    for (rows[ui.cmd_scroll .. ui.cmd_scroll + vis], ui.cmd_scroll..) |ci, i| {
        const c = commands.all[ci];
        const row = t.Rect{ .x = list.x + 4, .y = y, .width = list.width - 8, .height = ih };
        const hot = t.hovering(row);
        if (i == sel) t.panel(row, t.bg_sel) else if (hot) t.panel(row, t.bg_hl);
        if (hot) t.wantCursor(.pointing_hand);
        const ty: i32 = @intFromFloat(y + (ih - t.textH(13)) / 2);
        const tx: i32 = @intFromFloat(row.x + 12);
        const name = t.z("{s}", .{c.text});
        t.textClip(name, tx, ty, 13, t.fg, @intFromFloat(row.width - 24));
        if (c.args.len > 0) {
            const at = tx + t.measure(name, 13) + 7;
            const left = @as(i32, @intFromFloat(row.x + row.width)) - 12 - at;
            if (left > 0) t.textClip(c.args, at, ty, 13, t.blue, left);
        }
        if (about_w > 120) t.textClip(c.about, about_x, ty, 13, t.fg_dim, about_w);
        if (hot and rl.isMouseButtonPressed(.left)) _ = takeCommand(c);
        y += ih;
    }
    if (rows.len > vis) {
        const track = list.height - 8;
        const thumb = @max(12.0, track * @as(f32, @floatFromInt(vis)) / @as(f32, @floatFromInt(rows.len)));
        const ty = list.y + 4 + (track - thumb) * @as(f32, @floatFromInt(ui.cmd_scroll)) / @as(f32, @floatFromInt(rows.len - vis));
        t.fillRect(@intFromFloat(list.x + list.width - 5), @intFromFloat(ty), 3, @intFromFloat(thumb), t.withAlpha(t.comment, 140));
    }
}

/// The Field owning the keyboard right now (null when no input has focus).
fn focusedField() ?*Ui.Field {
    return switch (ui.focus) {
        .none => null,
        .chat => &ui.chat,
        .d_name => &ui.d_name,
        .d_key => &ui.d_key,
        .d_cfacct => &ui.d_cfacct,
        .d_goal => &ui.d_goal,
        .d_gateway => &ui.d_gateway,
        .d_lineage => &ui.d_lineage,
        .c_input => &ui.c_input,
        .c_rename => &ui.c_rename,
        .s_model => &ui.s_model,
        .s_url => &ui.s_url,
        .s_ckey => &ui.s_ckey,
        .s_garrett => &ui.s_garrett,
        .web_email => &ui.web_email,
        .web_password => &ui.web_password,
        .s_stack => &ui.s_stack,
        .s_cfacct => &ui.s_cfacct,
        .s_tkey => &ui.s_tkey,
        .s_pkey => &ui.s_pkey,
        .s_host => &ui.s_host,
        .s_port => &ui.s_port,
        .con_input => &ui.con_input,
        .sc_name => &ui.sc_name,
        .sc_prompt => &ui.sc_prompt,
        .sc_details => &ui.sc_details,
        .sc_base => &ui.sc_base,
        .sc_model => &ui.sc_model,
        .sc_key => &ui.sc_key,
    };
}

/// The keys that went down since the last frame, each as often as it was struck, then the ones held long enough to
/// repeat. raylib's isKeyPressed compares a key between two frames, so a tap that begins and ends inside one is lost to
/// it (an idle window draws 30 a second, and a long conversation takes its time); the queue the window fills is not.
var struck: [48]rl.KeyboardKey = undefined;
var struck_n: usize = 0;

fn readKeys() void {
    struck_n = 0;
    var k = rl.getKeyPressed();
    while (k != .null and struck_n < struck.len) : (k = rl.getKeyPressed()) {
        struck[struck_n] = k;
        struck_n += 1;
    }
    for ([_]rl.KeyboardKey{ .left, .right, .up, .down, .home, .end, .page_up, .page_down, .backspace, .delete, .enter, .kp_enter, .z, .y, .v }) |key| {
        if (!rl.isKeyPressedRepeat(key) or struck_n == struck.len) continue;
        struck[struck_n] = key;
        struck_n += 1;
    }
}

/// What was changed in the message box, and in whichever other input was edited last. Kept in memory only.
var undo_lists: [4][textedit.History.KEEP]textedit.History.Snap = undefined;
var undo_chat: textedit.History = .{ .undone = &undo_lists[0], .redone = &undo_lists[1] };
var undo_other: textedit.History = .{ .undone = &undo_lists[2], .redone = &undo_lists[3] };

/// Null for passwords and keys: no second copy of those is kept.
fn undoOf(f: *const Ui.Field) ?*textedit.History {
    if (f == &ui.c_input) return &undo_chat;
    for ([_]*const Ui.Field{ &ui.web_password, &ui.s_garrett, &ui.s_ckey, &ui.s_tkey, &ui.s_pkey, &ui.d_key, &ui.sc_key }) |secret| if (f == secret) return null;
    return &undo_other;
}

/// Put `text` in at the caret, over the selection. Returns whether all of it fitted.
fn typeText(f: *Ui.Field, text: []const u8, kind: textedit.History.Kind) bool {
    const h = undoOf(f);
    if (h) |u| u.before(f, kind, rl.getTime());
    const n = f.put(text);
    if (h) |u| u.after(f);
    ui.input_active = true;
    return n == text.len;
}

/// Delete the selection, or the text between the caret and `to`.
fn eraseText(f: *Ui.Field, to: usize, kind: textedit.History.Kind) void {
    if (f.selRange() == null and to == f.cur) return;
    const h = undoOf(f);
    if (h) |u| u.before(f, kind, rl.getTime());
    f.erase(to);
    if (h) |u| u.after(f);
}

/// Whether this input takes several lines.
fn severalLines(f: *const Ui.Field) bool {
    return f == &ui.c_input or f == &ui.sc_prompt or f == &ui.sc_details;
}

fn pasteText(store: *Store, f: *Ui.Field) void {
    // IMAGE PASTE (chat composer only): an image-bearing clipboard becomes the send's attachment. An
    // image-only clipboard yields empty getClipboardText, so trying the image first never eats a text paste.
    // We export the raw clipboard image to a scratch PNG, then thumbnail it — carrying a path (not pixels)
    // to the chat thread. All raylib image/texture ops here are legal: this runs on the main/GL thread.
    ui.input_active = true;
    if (f == &ui.c_input and pasteClipboardImage(store)) return;
    const clip = clipboardText();
    if (clip.len == 0) return;
    // UTF-8 stays as it is (smart quotes, dashes, accents): the renderer folds it for display, the field keeps the
    // real bytes to send and copy.
    var b: [textedit.CAP]u8 = undefined;
    const text = textedit.clean(&b, clip, severalLines(f));
    if (!typeText(f, text, .other) or text.len == b.len) store.pushNotif("Not all of the paste fits", t.z("This box holds {d} characters.", .{textedit.CAP - 1}), 2);
}

fn copyField(f: *Ui.Field, and_cut: bool) void {
    const rg = f.selRange() orelse return;
    if (f == &ui.web_password) return;
    copyToClipboard(f.buf[rg[0]..rg[1]]);
    markCopied();
    if (and_cut) eraseText(f, f.cur, .other);
}

/// The keyboard, for the input that has it: what every text box does on Windows. The rows Up, Down, Home and End go by
/// are the ones it was last drawn with (textArea).
fn editField(store: *Store, f: *Ui.Field) void {
    f.clampCur(); // external writers (setField/seeds) may have moved len under the caret
    const alt = rl.isKeyDown(.left_alt) or rl.isKeyDown(.right_alt);
    // Ctrl and Alt together are AltGr, which types characters on many keyboards
    const ctrl = (rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control)) and !alt;
    const shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
    var c = rl.getCharPressed();
    while (c > 0) : (c = rl.getCharPressed()) {
        if (c < 32 or (c >= 127 and c < 160)) continue;
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(std.math.cast(u21, c) orelse continue, &b) catch continue;
        _ = typeText(f, b[0..n], .typing);
    }
    const listing = f == &ui.c_input and commandsOpen(); // the command list has Up, Down and Enter
    for (struck[0..struck_n]) |k| {
        const boxed = f.wrap_w > 0;
        switch (k) {
            .left => f.move(if (!shift and f.selRange() != null) f.selRange().?[0] else if (ctrl) f.wordLeft(f.cur) else f.prevCp(f.cur), shift),
            .right => f.move(if (!shift and f.selRange() != null) f.selRange().?[1] else if (ctrl) f.wordRight(f.cur) else f.nextCp(f.cur), shift),
            .up, .down => if (boxed and !listing) f.vertical(rowsOf(f, f.wrap_w), if (k == .up) -1 else 1, shift, fieldPx) else continue,
            .page_up, .page_down => {
                if (!boxed or f.rows <= f.shown) continue; // the page behind has these keys while the whole text is in view
                const by: isize = @intCast(@max(1, f.shown -| 1));
                f.vertical(rowsOf(f, f.wrap_w), if (k == .page_up) -by else by, shift, fieldPx);
            },
            .home, .end => {
                if (boxed and !ctrl) {
                    const rows = rowsOf(f, f.wrap_w);
                    const row = rows[textedit.rowOf(rows, f.cur)];
                    f.move(if (k == .home) row.a else f.rowEnd(row), shift);
                } else f.move(if (k == .home) 0 else f.len, shift);
            },
            .backspace => eraseText(f, if (ctrl) f.wordLeft(f.cur) else f.prevCp(f.cur), if (ctrl) .other else .erasing),
            .delete => if (shift) copyField(f, true) else eraseText(f, if (ctrl) f.wordRight(f.cur) else f.nextCp(f.cur), if (ctrl) .other else .erasing),
            // The message box sends on Enter (drawChatCenter); there Shift+Enter starts a new line.
            .enter, .kp_enter => if (severalLines(f) and (shift or f != &ui.c_input)) {
                _ = typeText(f, "\n", .other);
            } else continue,
            .insert => if (shift) pasteText(store, f) else if (ctrl) copyField(f, false) else continue,
            .a => if (ctrl) f.selectAll() else continue,
            .v => if (ctrl) pasteText(store, f) else continue,
            .x => if (ctrl) copyField(f, true) else continue,
            // (Ctrl+C is owned by the one priority chain in handleKeys: selection > conversation > field > last answer.)
            .z, .y => {
                if (!ctrl) continue;
                const h = undoOf(f) orelse continue;
                _ = if (k == .y or shift) h.redo(f) else h.undo(f);
            },
            else => continue,
        }
        ui.input_active = true; // keep 60fps while typing
    }
}

// -------------------------------------------------------------------------------- tab bar

/// How many programs are held frozen until the owner answers, here and on the account's other computers.
fn sentinelWaiting(store: *Store) usize {
    store.lock();
    defer store.unlock();
    return store.local_sentinel.waiting + store.sentinel_cases.waiting;
}

/// The label of the way to those programs, with their number while there are any.
fn waitingLabel(label: [:0]const u8, waiting: usize) [:0]const u8 {
    return if (waiting == 0) label else t.z("{s} ({d})", .{ label, waiting });
}

/// The web chat: Agent Garrett's own, on the account the desk signs in to.
pub const web_chat_url = "https://agent.garrettstimpson.ca/chat";

fn drawTabbar(store: *Store) void {
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    t.fillRect(0, TITLE_H, @intFromFloat(sw), TAB_H, t.bg_dark);
    t.hline(0, TITLE_H + TAB_H - 1, @intFromFloat(sw), t.border);
    const labels = [_][:0]const u8{ if (updater.recommended()) "Dashboard (update)" else "Dashboard", "Chat", "Tasks", "Swarm", waitingLabel("Settings", sentinelWaiting(store)) };
    const tabs = [_]Tab{ .dashboard, .chat, .scheduled, .swarm, .settings };
    var widths: [labels.len]f32 = undefined;
    for (labels, 0..) |label, i| widths[i] = t.tabW(label);
    t.fitTabs(&widths, 6, sw - 2 * t.PAD);
    var x: f32 = t.PAD;
    for (labels, tabs, widths) |lb, tabv, w| {
        const r = t.Rect{ .x = x, .y = TITLE_H + 5, .width = w, .height = TAB_H - 10 };
        if (t.tab(r, lb, ui.tab == tabv)) setTab(tabv);
        x += w + 6;
    }
    // At the right end: the web chat, opened in the user's browser. Shown only where it fits beside the tabs.
    const web = t.z("Hosted chat", .{});
    const ww = t.tabW(web);
    const wx = sw - t.PAD - ww;
    if (wx >= x + 12) {
        if (t.buttonGhost(.{ .x = wx, .y = TITLE_H + 5, .width = ww, .height = TAB_H - 10 }, web, t.blue, true))
            store.pushCmd(store_mod.mkCmd(.open_url, "", web_chat_url));
    }
}

// -------------------------------------------------------------------------------- Settings > App

const credits_page = 7;
const app_page = 6;
const agent_page = 5;
const web_rows = 6;

fn inAppSettings() bool {
    return ui.tab == .settings and ui.settings_page == app_page;
}

fn selectSettingsPage(page: usize) void {
    if (ui.settings_page == 1 and page != 1) discardModelKeys();
    if (ui.settings_page == app_page and page != app_page) resetWebForm();
    if (page == app_page and ui.settings_page != app_page) ui.web_refresh = true;
    if (page == agent_page and ui.settings_page != agent_page) ui.agent_enter = true;
    ui.settings_page = page;
    ui.settings_scroll = 0;
    ui.settings_drag = false;
    ui.settings_h = 0;
    ui.open_dd = .none;
    ui.focus = .none;
}

test "leaving App settings discards the password and pending access changes" {
    const saved = ui.settings_page;
    defer selectSettingsPage(saved);
    selectSettingsPage(app_page);
    setField(&ui.web_password, "temporary");
    ui.web_allow_confirm = true;
    ui.web_confirm = .{};
    selectSettingsPage(0);
    try std.testing.expect(ui.web_confirm == null and !ui.web_allow_confirm);
    try std.testing.expectEqual(@as(usize, 0), ui.web_password.len);
    for (ui.web_password.buf) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

fn resetWebForm() void {
    std.crypto.secureZero(u8, &ui.web_password.buf);
    ui.web_password.clear();
    ui.web_email.clear();
    ui.web_confirm = null;
    ui.web_allow_confirm = false;
    ui.settings_scroll = 0;
    ui.settings_drag = false;
    ui.focus = .none;
}

fn requestWeb(store: *Store, action: webapp.Action, page: usize, email: []const u8, password: []const u8) bool {
    if (!store.pushWeb(action, page, web_rows, email, password)) {
        store.pushNotif("App", "Could not queue the request. Check the local connection and try again.", 2);
        return false;
    }
    ui.web_confirm = null;
    ui.web_allow_confirm = false;
    ui.settings_scroll = 0;
    ui.settings_drag = false;
    return true;
}

fn createWebLogin(store: *Store) void {
    const email = std.mem.trim(u8, ui.web_email.str(), " ");
    const password = ui.web_password.str();
    const at = std.mem.indexOfScalar(u8, email, '@') orelse 0;
    if (at == 0 or email.len > 254 or std.mem.indexOfScalar(u8, email[at..], '.') == null or
        std.mem.indexOfAny(u8, email, " \"\\") != null or std.mem.lastIndexOfScalar(u8, email, '@') != at)
    {
        store.pushNotif("Check the email", "Enter a complete email address.", 2);
        ui.focus = .web_email;
        return;
    }
    if (password.len < 8 or password.len > 200) {
        store.pushNotif("Check the password", "Use 8 to 200 bytes for the password.", 2);
        ui.focus = .web_password;
        return;
    }
    if (requestWeb(store, .create, 0, email, password)) {
        std.crypto.secureZero(u8, &ui.web_password.buf);
        ui.web_password.clear();
        ui.focus = .none;
    }
}

fn appAction(row: *AccountButtons, label: [:0]const u8, color: t.Color, enabled: bool, style: t.BtnStyle) bool {
    return t.buttonEx(row.next(t.btnW(label, t.BTN_MD)), label, color, enabled, style);
}

fn appHeading(title: [:0]const u8, x: f32, y: f32, w: f32) f32 {
    t.textClip(title, @intFromFloat(x), @intFromFloat(y), 16, t.fg, @intFromFloat(w));
    return y + t.textH(16) + 8;
}

fn drawWebLogins(store: *Store, state: *const webapp.State, x: f32, top: f32, w: f32) f32 {
    const ready = !state.busy;
    if (ui.web_confirm) |user| {
        const label: [:0]const u8 = if (user.banned) "Restore access" else "Suspend access";
        var y = appHeading(label, x, top, w);
        y += textWrapped(user.address(), x, y, 14, t.fg, w) + 8;
        y += textWrapped(if (user.banned) "This person can sign in again. Paused swarms stay paused." else "This signs the person out and pauses their active swarms. You can restore access later.", x, y, 13, t.fg_dim, w) + t.GAP;
        var buttons = AccountButtons{ .x = x, .y = y, .width = w };
        if (appAction(&buttons, label, if (user.banned) t.green else t.red, ready, .solid))
            _ = requestWeb(store, if (user.banned) .restore_login else .suspend_login, state.page, user.address(), "");
        if (appAction(&buttons, "Cancel", t.fg_dim, ready, .tonal)) ui.web_confirm = null;
        return buttons.y + t.BTN_MD;
    }

    const add = "New login";
    const add_w = t.btnW(add, t.BTN_MD);
    const count = t.z("{d} login{s}", .{ state.total, if (state.total == 1) "" else "s" });
    const separate = w < add_w + t.GAP + @as(f32, @floatFromInt(t.measure(count, 16)));
    _ = appHeading(count, x, top + (t.BTN_MD - t.textH(16)) / 2, w);
    var y = top + (if (separate) t.BTN_MD else 0);
    if (t.buttonSolid(.{ .x = if (separate) x else x + w - add_w, .y = y, .width = add_w, .height = t.BTN_MD }, add, t.blue, ready)) {
        resetWebForm();
        ui.web_page = .registration;
        ui.focus = .web_email;
        store.pushNarr("New login. Enter an email and press Tab for the password.");
    }
    y += t.BTN_MD + 8;
    y += textWrapped("Each person signs in with their own email and password. Chats and files stay separate.", x, y, 13, t.fg_dim, w) + 16;

    const action_w = @max(t.btnW("Suspend", t.BTN_SM), t.btnW("Restore", t.BTN_SM));
    const role_w = t.tabW("Administrator");
    const access_w = t.tabW("Suspended");
    const email_w = w - role_w - access_w - action_w;
    const stacked = email_w < 200 * t.uiScale();
    const role_x = x + email_w;
    const access_x = role_x + role_w;
    if (!stacked) {
        flabel(x, y, "EMAIL");
        flabel(role_x, y, "ROLE");
        flabel(access_x, y, "ACCESS");
        y += t.textH(12) + 8;
    }
    for (state.rows[0..state.count]) |*user| {
        t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), t.border);
        y += 9;
        const width = if (stacked) w else email_w - t.GAP;
        const email_h = textWrapped(user.address(), x, y + (if (stacked) @as(f32, 0) else 4), 13, t.fg, width);
        const role: [:0]const u8 = if (user.admin) "Administrator" else "Member";
        const access: [:0]const u8 = if (user.banned) "Suspended" else "Enabled";
        const tint = if (user.banned) t.orange else t.fg_dim;
        var action_y = y;
        if (stacked) {
            const detail = t.z("{s}  /  {s}", .{ role, access });
            const below = !user.admin and w < action_w + t.GAP + @as(f32, @floatFromInt(t.measure(detail, 12)));
            action_y = y + email_h + 4;
            t.textClip(detail, @intFromFloat(x), @intFromFloat(action_y + 4), 12, tint, @intFromFloat(w));
            if (below) action_y += t.textH(12) + t.GAP;
        } else {
            t.text(role, @intFromFloat(role_x), @intFromFloat(y + 4), 13, t.fg_dim);
            t.text(access, @intFromFloat(access_x), @intFromFloat(y + 4), 13, tint);
        }
        if (!user.admin and t.button(.{ .x = x + w - action_w, .y = action_y, .width = action_w, .height = t.BTN_SM }, if (user.banned) "Restore" else "Suspend", if (user.banned) t.green else t.orange, ready)) {
            ui.web_confirm = user.*;
            ui.settings_scroll = 0;
            store.pushNarr(user.address());
            t.kbCancel();
        }
        y = @max(y + email_h + 4, action_y + t.BTN_SM) + 9;
    }
    t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), t.border);
    y += t.GAP;
    if (state.total > web_rows) {
        y = helpPara(t.z("Page {d} of {d}", .{ state.page + 1, (state.total + web_rows - 1) / web_rows }), x, y, w) + 6;
        var pages = AccountButtons{ .x = x, .y = y, .width = w };
        if (appAction(&pages, "Previous", t.blue, ready and state.page > 0, .tonal)) _ = requestWeb(store, .read, state.page -| 1, "", "");
        if (appAction(&pages, "Next", t.blue, ready and (state.page + 1) * web_rows < state.total, .tonal)) _ = requestWeb(store, .read, state.page + 1, "", "");
        y = pages.y + t.BTN_MD + t.GAP;
    }
    return helpPara("If Desk generated your administrator password, look for admin-password.txt in the local data folder.", x, y, w);
}

fn drawWebRegistration(store: *Store, state: *const webapp.State, x: f32, top: f32, w: f32) f32 {
    const ready = !state.busy;
    var y = appHeading("Create a login", x, top, w);
    y += textWrapped("Give one person access to chat. Share their login privately. Desk won't send an email.", x, y, 13, t.fg_dim, w) + t.GAP;
    const stacked = w < 510 * t.uiScale();
    const fw = if (stacked) w else (w - t.GAP) / 2;
    const label_h = t.textH(13) + 6;
    const px = if (stacked) x else x + fw + t.GAP;
    const py = if (stacked) y + label_h + t.FIELD_H + t.GAP else y;
    t.text("Email", @intFromFloat(x), @intFromFloat(y), 13, t.fg);
    t.text("Password", @intFromFloat(px), @intFromFloat(py), 13, t.fg);
    textField(.{ .x = x, .y = y + label_h, .width = fw, .height = t.FIELD_H }, &ui.web_email, ui.focus == .web_email, "name@example.com", .web_email);
    textField(.{ .x = px, .y = py + label_h, .width = fw, .height = t.FIELD_H }, &ui.web_password, ui.focus == .web_password, "8 to 200 characters", .web_password);
    var actions = AccountButtons{ .x = x, .y = py + label_h + t.FIELD_H + t.GAP, .width = w };
    if (appAction(&actions, "Create login", t.green, ready, .solid)) createWebLogin(store);
    if (appAction(&actions, "Clear", t.fg_dim, ready, .tonal)) resetWebForm();
    y = actions.y + t.BTN_MD + 22;
    t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), t.border);
    y = appHeading("Self-registration", x, y + 18, w);
    if (state.managed) return y + textWrapped("The host has enabled self-registration. Change NL_OPEN_REGISTRATION on the host to manage it here.", x, y, 13, t.fg_dim, w);
    y += textWrapped(if (state.registration) "Open on this computer until you close registration or restart the app. Closing registration keeps existing logins." else "Closed. Only administrators can create logins. You can temporarily let people register from this computer.", x, y, 13, t.fg_dim, w) + t.GAP;
    if (ui.web_allow_confirm and !state.registration)
        y += textWrapped("Anyone on this computer can create a login and use the host's AI allowance until registration closes. Existing logins keep access.", x, y, 13, t.fg, w) + t.GAP;
    var access = AccountButtons{ .x = x, .y = y, .width = w };
    if (state.registration) {
        if (appAction(&access, "Close registration", t.orange, ready, .tonal)) _ = requestWeb(store, .close, 0, "", "");
    } else if (ui.web_allow_confirm) {
        if (appAction(&access, "Allow registration", t.green, ready, .solid)) _ = requestWeb(store, .allow, 0, "", "");
        if (appAction(&access, "Cancel", t.fg_dim, true, .tonal)) ui.web_allow_confirm = false;
    } else if (appAction(&access, "Open registration", t.blue, ready, .tonal)) {
        ui.web_allow_confirm = true;
        ui.focus = .none;
        t.kbCancel();
    }
    return access.y + t.BTN_MD;
}

fn drawWebConnection(state: *const webapp.State, x: f32, top: f32, w: f32) f32 {
    var y = appHeading("Chat host", x, top, w);
    y += textWrapped("Keep Desk running while people use the browser. The host provides the model. Each person can choose their own theme.", x, y, 13, t.fg_dim, w) + 16;
    const hosted = state.model_len != 0;
    const labels = [_][:0]const u8{ "Agent Garrett", "Chat model", "Registration" };
    const details = [_][]const u8{
        if (!hosted) "Managed by server" else if (state.host_connected) "Signed in on this computer" else "Sign in from Settings > Agent",
        if (hosted) state.model[0..state.model_len] else "Server default",
        if (state.managed) "Managed by server" else if (state.registration) "Open on this computer" else "Administrator only",
    };
    const inset = t.tabW("Agent Garrett") + t.GAP;
    const stacked = w - inset < 240 * t.uiScale();
    for (labels, details) |name, value| {
        t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), t.border);
        y += 12;
        t.text(name, @intFromFloat(x), @intFromFloat(y), 13, t.fg_dim);
        if (stacked) y += t.textH(13) + 5;
        const dx = if (stacked) 0 else inset;
        y += textWrapped(value, x + dx, y, 13, t.fg, w - dx) + 10;
    }
    return y;
}

fn drawAppSettings(store: *Store, x: f32, top: f32, w: f32) f32 {
    store.lock();
    const state = store.web;
    const local = @import("netcli.zig").localHost(store.settings.hostStr());
    const port = store.settings.port;
    const online = store.server_online;
    store.unlock();
    if (!local) return top + textWrapped("Choose this computer in Settings > Connection to manage app logins.", x, top, 13, t.fg_dim, w);
    const changed = state.port != port;
    const refresh = !state.busy and (ui.web_refresh or changed);
    if (refresh) ui.web_refresh = !requestWeb(store, .read, 0, "", "");
    const ready = state.ready and !changed and !refresh and !ui.web_refresh;
    const open_w = t.btnW("Open app", t.BTN_MD);
    const action_w = open_w + t.GAP + t.btnW("Refresh", t.BTN_MD);
    const stacked = w < action_w + t.tabW("http://127.0.0.1:65535/");
    var y = appHeading("Browser chat", x, top, w);
    const address = t.z("http://127.0.0.1:{d}/", .{port});
    y += textWrapped(address, x, y, 13, t.fg_dim, w) + t.GAP;
    var actions = AccountButtons{ .x = if (stacked) x else x + w - action_w, .y = if (stacked) y else top, .width = if (stacked) w else action_w };
    if (appAction(&actions, "Open app", t.blue, online or ready, .solid)) store.pushCmd(store_mod.mkCmd(.web_open, "", ""));
    if (appAction(&actions, "Refresh", t.fg_dim, !state.busy and !refresh, .tonal)) _ = requestWeb(store, .read, if (changed) 0 else state.page, "", "");
    y = @max(y, actions.y + t.BTN_MD + t.GAP);
    if (ready and state.model_len != 0) {
        y += textWrapped(if (state.host_connected) "Agent Garrett is connected. Chat uses the host's AI allowance and credits." else "Sign in to Agent Garrett on the host to enable chat for everyone.", x, y, 13, if (state.host_connected) t.fg else t.orange, w) + t.GAP;
    }
    const labels = [_][:0]const u8{ "Logins", "Registration", "Host" };
    var nx = x;
    for (labels, 0..) |label, i| {
        const width = t.tabW(label) + 6;
        if (nx > x and nx + width > x + w) {
            nx = x;
            y += t.rowH() + 6;
        }
        if (t.tab(.{ .x = nx, .y = y, .width = width, .height = t.rowH() }, label, @intFromEnum(ui.web_page) == i) and @intFromEnum(ui.web_page) != i) {
            resetWebForm();
            ui.web_page = @enumFromInt(i);
            t.kbCancel();
        }
        nx += width + 6;
    }
    y += t.rowH() + 10;
    t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), t.border);
    y += 16;
    const message = if (state.busy or refresh) "Updating..." else state.message;
    if (message.len > 0) y += textWrapped(message, x, y, 13, if (state.failed) t.orange else t.fg_dim, w) + t.GAP;
    if (!ready) return y;
    return switch (ui.web_page) {
        .logins => drawWebLogins(store, &state, x, y, w),
        .registration => drawWebRegistration(store, &state, x, y, w),
        .connection => drawWebConnection(&state, x, y, w),
    };
}

// -------------------------------------------------------------------------------- dashboard

fn updateTime() i64 {
    return @intFromFloat(@max(0, rl.getTime()));
}

fn openUpdateLink(store: *Store, url: []const u8) void {
    if (!store.tryPushCmd(store_mod.mkCmd(.open_url, "", url)))
        store.pushNotif("Link not opened", "The app is busy. Please try again.", 2);
}

fn drawDesktopConnection(store: *Store, x: f32, top: f32, width: f32) f32 {
    store.lock();
    const mesh = store.mesh_os;
    const state = store.desktop_check;
    const online = store.server_online and store.settings.token_len != 0;
    store.unlock();
    var y = settingSection(x, top, width, if (mesh) "MESHTOR OS" else "NEOVIM");
    const guide: [:0]const u8 = if (mesh)
        "Choose desktop and browser access in the MeshTor launcher. Enable code editing there to work in Neovim. Review edits and save with :w. Stop control ends access."
    else
        "Open a file in Neovim on this device or another one. For another device, forward its loopback port 7101 privately over SSH. Keep the editor off the public network.";
    y += textWrapped(guide, x, y, 13, t.fg, width) + 8;
    if (!mesh) {
        const launch: [:0]const u8 = if (builtin.os.tag == .windows)
            "$env:GARRETT_NVIM='127.0.0.1:7101'; .\\garrett.exe --desk"
        else
            "GARRETT_NVIM=127.0.0.1:7101 garrett --desk";
        y += textWrapped("Run the editor command in your project. Replace example.txt with your file. Quit Garrett, then run the Garrett command with nvim on your PATH. You decide when to save edits.", x, y, 12, t.fg_dim, width) + 10;
        var buttons = AccountButtons{ .x = x, .y = y, .width = width };
        if (appAction(&buttons, "Copy editor command", t.blue, true, .tonal)) {
            copyToClipboard("nvim --listen 127.0.0.1:7101 example.txt");
            store.pushNotif("Editor command copied", "Run it on the device with your file.", 1);
        }
        if (appAction(&buttons, "Copy Garrett command", t.blue, true, .tonal)) {
            copyToClipboard(launch);
            store.pushNotif("Garrett command copied", if (builtin.os.tag == .windows) "Run in PowerShell from the Garrett folder." else "Run in a terminal on this device.", 1);
        }
        y = buttons.y + t.BTN_MD + t.GAP;
    }
    const label: [:0]const u8 = if (state == .checking) "Checking..." else if (mesh) "Test MeshTor control" else "Test Neovim";
    var row = AccountButtons{ .x = x, .y = y, .width = width };
    if (appAction(&row, label, t.blue, online and state != .checking, .solid)) {
        store.lock();
        store.desktop_check = .checking;
        store.unlock();
        if (!store.tryPushCmd(store_mod.mkCmd(.check_desktop, "", ""))) {
            store.lock();
            store.desktop_check = .idle;
            store.unlock();
            store.pushNotif("Check not started", "Try again in a moment.", 2);
        }
    }
    y = row.y + t.BTN_MD + t.GAP;
    const status: [:0]const u8 = if (!online) "Waiting for the local server." else switch (state) {
        .idle, .checking => "",
        .connected => if (mesh) "Desktop control responded. Tor is ready." else "Neovim responded. Ask Garrett to read a visible buffer.",
        .waiting_for_tor => "Desktop control responded. Tor is still connecting.",
        .empty_editor => "Neovim responded. Open a file in a visible window.",
        .unavailable => if (mesh) "Control unavailable. Check access in the MeshTor launcher." else "No response. Check the listener, private forwarding and GARRETT_NVIM on the server.",
    };
    if (status.len > 0) y += textWrapped(status, x, y, 13, if (state == .connected) t.green else t.fg_dim, width) + 6;
    return y + t.GAP;
}

fn drawUpdatePanel(store: *Store, x: f32, y: f32, width: f32) f32 {
    const action = updater.action();
    const latest = updater.latest();
    const current = updater.version();
    const managed = updater.isStore();
    const title: [:0]const u8 = if (latest.len != 0)
        t.z("Update recommended   v{s}  to  {s}", .{ current, latest })
    else if (managed and updater.recommended())
        "Update recommended in Microsoft Store"
    else if (current.len != 0)
        t.z("Agent Garrett  v{s}", .{current})
    else
        "Agent Garrett";
    const link: [:0]const u8 = if (managed) "Store listing" else "Release notes";
    const bw = t.btnW(action.label, t.BTN_MD);
    const lw = t.btnW(link, t.BTN_MD);
    const pad: f32 = 12;
    const inner = @max(1, width - 2 * pad);
    const right = bw + lw + 8;
    const stacked = inner < right + 390;
    const tw = if (stacked) inner else inner - right - pad;
    const left = x + pad;
    const top = y + pad;
    const split = inner < right;
    const buttons_h = t.BTN_MD + (if (split) t.BTN_MD + 6 else 0);
    const line = top + t.textH(14) + 5;
    t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(width), if (updater.recommended()) t.blue else t.border);
    t.textClip(title, @intFromFloat(left), @intFromFloat(top), 14, t.heading(), @intFromFloat(tw));
    const bottom = line + textWrapped(updater.status(), left, line, 12, t.fg_dim, tw);
    const bx = if (stacked) left else x + width - pad - right;
    const by = if (stacked) bottom + 8 else top;
    if (t.buttonSolid(.{ .x = bx, .y = by, .width = @min(inner, bw), .height = t.BTN_MD }, action.label, t.blue, action.does != .nothing)) switch (action.does) {
        .check => updater.manualCheck(updateTime()),
        .install => updater.installNow(),
        .store => openUpdateLink(store, updater.STORE_UPDATES),
        .downloads => openUpdateLink(store, updater.DOWNLOADS),
        .nothing => {},
    };
    const more = t.Rect{ .x = if (split) left else bx + bw + 8, .y = if (split) by + t.BTN_MD + 6 else by, .width = @min(inner, lw), .height = t.BTN_MD };
    if (t.button(more, link, t.blue, true)) openUpdateLink(store, if (managed) updater.STORE_PAGE else updater.RELEASES);
    const end = @max(bottom, by + buttons_h) + pad;
    t.hline(@intFromFloat(x), @intFromFloat(end), @intFromFloat(width), t.border);
    return end + t.GAP;
}

fn drawDashboard(store: *Store, body: t.Rect) void {
    const pad: f32 = t.PAD;
    var y: f32 = body.y + pad;
    const x: f32 = body.x + pad;
    const colw: f32 = body.width - pad * 2;
    t.text(t.z("Dashboard", .{}), @intFromFloat(x), @intFromFloat(y), 20, t.heading());
    const uw = t.btnW("Updates", t.rowH());
    if (colw >= uw + 160 and t.buttonGhost(.{ .x = x + colw - uw, .y = y, .width = uw, .height = t.rowH() }, "Updates", t.blue, true)) {
        setTab(.settings);
        selectSettingsPage(4);
    }
    y += @max(38, t.rowH() + 6);
    if (updater.recommended()) y = drawUpdatePanel(store, x, y, colw);

    store.lock();
    const online = store.server_online;
    const fl = store.fleet_live;
    const fm = store.fleet_minds;
    const fh = store.fleet_headroom;
    const sc = store.swarm_count;
    const tot_calls = store.llm_tot_calls;
    const tot_in = store.llm_tot_in;
    const tot_out = store.llm_tot_out;
    const tot_secs = store.llm_tot_secs;
    store.unlock();

    // row 1: the live fleet
    const card_w = (colw - 3 * t.GAP) / 4;
    statCard(x + 0 * (card_w + t.GAP), y, card_w, "SERVER", if (online) "online" else "offline", if (online) t.green else t.red);
    statCard(x + 1 * (card_w + t.GAP), y, card_w, "LIVE SWARMS", t.z("{d}", .{fl}), t.cyan);
    statCard(x + 2 * (card_w + t.GAP), y, card_w, "LIVE MINDS", t.z("{d}", .{fm}), t.magenta);
    statCard(x + 3 * (card_w + t.GAP), y, card_w, "HEADROOM", t.z("{d}", .{fh}), if (fh > 0) t.green else t.orange);
    y += 92 + t.GAP;

    // row 2: the LLM lifetime totals (every finished chat/task turn meters here)
    var cb1: [24]u8 = undefined;
    var cb2: [24]u8 = undefined;
    var cb3: [24]u8 = undefined;
    const spd: u64 = if (tot_secs > 0) tot_out / tot_secs else 0;
    statCard(x + 0 * (card_w + t.GAP), y, card_w, "TURNS", t.zs(fmtCount(tot_calls, &cb1)), t.blue);
    statCard(x + 1 * (card_w + t.GAP), y, card_w, "TOKENS IN", t.zs(fmtCount(tot_in, &cb2)), t.cyan);
    statCard(x + 2 * (card_w + t.GAP), y, card_w, "TOKENS OUT", t.zs(fmtCount(tot_out, &cb3)), t.magenta);
    statCard(x + 3 * (card_w + t.GAP), y, card_w, "AVG SPEED", t.z("{d} tok/s", .{spd}), t.green);
    y += 92 + t.PAD;

    // two columns: swarms (left) | client + LLM breakdown + activity (right)
    const right_w = @min(460, colw * 0.42);
    const left_w = colw - right_w - t.PAD;
    const bottom = body.y + body.height - pad;

    const nb_label = t.z("+ New swarm", .{});
    const nb = t.Rect{ .x = x, .y = y, .width = t.btnW(nb_label, t.BTN_MD), .height = t.BTN_MD };
    if (t.buttonSolid(nb, nb_label, t.blue, true)) gotoDeploy();
    t.text(t.z("Swarms ({d})", .{sc}), @intFromFloat(nb.x + nb.width + t.PAD), @intFromFloat(y + (t.BTN_MD - 14) / 2), 14, t.fg_dim);
    const list_r = t.Rect{ .x = x, .y = y + t.BTN_MD + t.GAP, .width = left_w, .height = bottom - y - t.BTN_MD - t.GAP };
    drawRoster(store, list_r);

    // right column: CLIENT panel, then the per-model table, then the 14-day bars filling the rest
    const rx = x + left_w + t.PAD;
    const client_h: f32 = 172; // one row taller since the cloudflare line joined the census
    drawClientPanel(store, .{ .x = rx, .y = y, .width = right_w, .height = client_h });
    const bars_h: f32 = 118;
    const table_r = t.Rect{ .x = rx, .y = y + client_h + t.GAP, .width = right_w, .height = @max(90, bottom - y - client_h - bars_h - 2 * t.GAP) };
    drawLlmTable(store, table_r);
    drawLlmBars(store, .{ .x = rx, .y = table_r.y + table_r.height + t.GAP, .width = right_w, .height = bars_h });
}

/// "73.7k" / "1.2M" / "412" — token/call counts at dashboard scale.
fn fmtCount(v: u64, buf: []u8) []const u8 {
    if (v >= 1_000_000) return std.fmt.bufPrint(buf, "{d}.{d}M", .{ v / 1_000_000, (v % 1_000_000) / 100_000 }) catch "?";
    if (v >= 1_000) return std.fmt.bufPrint(buf, "{d}.{d}k", .{ v / 1_000, (v % 1_000) / 100 }) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "?";
}

// Win32 memory census for the CLIENT panel (the one OS fact raylib can't provide). Polled at ~1Hz via
// mem_stat — GlobalMemoryStatusEx is cheap but not draw-loop cheap.
const winmem = if (builtin.os.tag == .windows) struct {
    const MEMORYSTATUSEX = extern struct {
        dwLength: u32,
        dwMemoryLoad: u32,
        ullTotalPhys: u64,
        ullAvailPhys: u64,
        ullTotalPageFile: u64,
        ullAvailPageFile: u64,
        ullTotalVirtual: u64,
        ullAvailVirtual: u64,
        ullAvailExtendedVirtual: u64,
    };
    extern "kernel32" fn GlobalMemoryStatusEx(lpBuffer: *MEMORYSTATUSEX) callconv(.c) i32;
} else struct {};

var mem_stat: struct { total_mb: u64 = 0, avail_mb: u64 = 0, load: u32 = 0, at: f64 = -10 } = .{};
var cached_cores: usize = 0; // queried once on first Dashboard draw

fn refreshMemStat() void {
    if (builtin.os.tag != .windows) return;
    const now = rl.getTime();
    if (now - mem_stat.at < 1.0) return;
    mem_stat.at = now;
    var m: winmem.MEMORYSTATUSEX = undefined;
    m.dwLength = @sizeOf(winmem.MEMORYSTATUSEX);
    if (winmem.GlobalMemoryStatusEx(&m) != 0) {
        mem_stat.total_mb = m.ullTotalPhys >> 20;
        mem_stat.avail_mb = m.ullAvailPhys >> 20;
        mem_stat.load = m.dwMemoryLoad;
    }
}

/// THE CLOUDFLARE DEFAULT, applied (caller holds the store lock): chat on Workers AI through the login, one model
/// for every role. `model` replaces the chat model when given; with null, a model that is already a Workers AI one
/// (`@cf/...`) is kept and any other is replaced by the live list's first entry, else the catalog's default.
fn applyCfDefaultLocked(store: *Store, model: ?[]const u8) void {
    const s = &store.settings;
    s.cf_default = 1;
    s.setKindFor(0, 1);
    s.setByokFor(0, WORKERS_AI_IDX);
    s.chat_unified = true;
    const keep = model == null and std.mem.startsWith(u8, s.chat_model[0..s.chat_model_len], "@cf/");
    if (keep) return;
    const mid: []const u8 = model orelse if (store.cf_model_count > 0)
        store.cf_models[0][0..store.cf_model_lens[0]]
    else
        catalog.defaults.cf_model;
    const n = @min(mid.len, s.chat_model.len);
    @memcpy(s.chat_model[0..n], mid[0..n]);
    s.chat_model_len = @intCast(n);
}

/// CLIENT — what this machine and session look like right now: OS/arch, cores, physical memory, the desk's
/// uptime, and which server this client is pointed at. The "how is my client running" panel.
fn drawClientPanel(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.cardFill(), t.border);
    t.dataLabel(t.z("CLIENT", .{}), @intFromFloat(r.x + 14), @intFromFloat(r.y + 12), 11, t.comment);
    refreshMemStat();

    var host: [64]u8 = undefined;
    var host_n: usize = 0;
    var port: u16 = 0;
    var cf_connected = false;
    var cf_configured = false;
    var cf_name: [96]u8 = undefined;
    var cf_name_n: usize = 0;
    {
        store.lock();
        defer store.unlock();
        const h = store.settings.hostStr();
        host_n = @min(h.len, host.len);
        @memcpy(host[0..host_n], h[0..host_n]);
        port = store.settings.port;
        cf_connected = store.cf_oauth_connected;
        cf_configured = store.cf_oauth_configured;
        cf_name_n = @min(store.cf_oauth_name_len, cf_name.len);
        @memcpy(cf_name[0..cf_name_n], store.cf_oauth_name[0..cf_name_n]);
        if (cf_name_n == 0) {
            cf_name_n = @min(store.cf_oauth_account_len, cf_name.len);
            @memcpy(cf_name[0..cf_name_n], store.cf_oauth_account[0..cf_name_n]);
        }
    }
    const up: u64 = @intFromFloat(@max(0, rl.getTime()));
    // core count can't change mid-session — one syscall ever, not one per frame
    if (cached_cores == 0) cached_cores = std.Thread.getCpuCount() catch 0;
    const cores = cached_cores;

    var yy = r.y + 32;
    const lh: f32 = 22;
    clientRow(r, yy, "system", t.z("{s} / {s}", .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) }));
    yy += lh;
    clientRow(r, yy, "cpu", t.z("{d} logical cores", .{cores}));
    yy += lh;
    if (mem_stat.total_mb > 0) {
        const used = mem_stat.total_mb - mem_stat.avail_mb;
        clientRow(r, yy, "memory", t.z("{d}.{d} / {d}.{d} GB ({d}%)", .{ used / 1024, (used % 1024) / 103, mem_stat.total_mb / 1024, (mem_stat.total_mb % 1024) / 103, mem_stat.load }));
    } else {
        clientRow(r, yy, "memory", t.z("-", .{}));
    }
    yy += lh;
    clientRow(r, yy, "desk uptime", t.z("{d}h {d}m", .{ up / 3600, (up % 3600) / 60 }));
    yy += lh;
    clientRow(r, yy, "server", t.z("{s}:{d}", .{ if (host_n > 0) host[0..host_n] else "127.0.0.1", port }));
    yy += lh;
    // The Cloudflare login, as a client fact: connected shows WHO (profile name, else account id).
    // Only "not connected" when the server actually offers the login — an unconfigured server's
    // dashboard says nothing about a button that does not exist.
    if (cf_connected) {
        clientRow(r, yy, "cloudflare", if (cf_name_n > 0) cf_name[0..cf_name_n] else "connected");
    } else if (cf_configured) {
        clientRow(r, yy, "cloudflare", "not connected (Settings)");
    }
}

fn clientRow(r: t.Rect, y: f32, label: []const u8, value: []const u8) void {
    t.textClip(label, @intFromFloat(r.x + 14), @intFromFloat(y), 12, t.comment, 110);
    t.textClip(value, @intFromFloat(r.x + 130), @intFromFloat(y), 12, t.fg, @intFromFloat(r.width - 144));
}

/// LLM BREAKDOWN — one row per (model, provider host): calls, tokens in/out, and the observed generation
/// speed (out-tokens / summed turn seconds). Busiest first (server pre-sorts).
fn drawLlmTable(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.cardFill(), t.border);
    t.dataLabel(t.z("LLM BREAKDOWN", .{}), @intFromFloat(r.x + 14), @intFromFloat(r.y + 12), 11, t.comment);
    store.lock();
    var rows: [store_mod.MAX_LLM_MODELS]store_mod.LlmModelRow = undefined;
    const n = store.llm_model_count;
    @memcpy(rows[0..n], store.llm_models[0..n]);
    const seen = store.llm_seen;
    store.unlock();

    if (n == 0) {
        const msg = if (seen) t.z("no LLM usage yet - run a chat or a task", .{}) else t.z("fetching usage...", .{});
        t.text(msg, @intFromFloat(r.x + 14), @intFromFloat(r.y + 34), 12, t.comment);
        return;
    }
    // column layout: model+host flexes; the numbers hold fixed right-aligned-ish slots
    const cx_calls = r.x + r.width - 210;
    const cx_in = r.x + r.width - 162;
    const cx_out = r.x + r.width - 108;
    const cx_spd = r.x + r.width - 56;
    const hdr_y = r.y + 32;
    t.text(t.z("calls", .{}), @intFromFloat(cx_calls), @intFromFloat(hdr_y), 11, t.comment);
    t.text(t.z("in", .{}), @intFromFloat(cx_in), @intFromFloat(hdr_y), 11, t.comment);
    t.text(t.z("out", .{}), @intFromFloat(cx_out), @intFromFloat(hdr_y), 11, t.comment);
    t.text(t.z("tok/s", .{}), @intFromFloat(cx_spd), @intFromFloat(hdr_y), 11, t.comment);
    // The model list can outgrow the panel — make it vertically SCROLLABLE. rowH = model line (16) + optional
    // host line (14) + gap (4). content_h drives the scroll clamp + the thumb; a plain wheel over the panel pans.
    const top = r.y + 50;
    const bot = r.y + r.height - 6;
    const visible_h = @max(0, bot - top);
    var content_h: f32 = 0;
    for (rows[0..n]) |*m| content_h += 20 + (if (m.base_len > 0) @as(f32, 14) else 0);
    const max_scroll = @max(0, content_h - visible_h);
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and max_scroll > 0 and t.hovering(r)) ui.llm_scroll -= wheel * 24;
    if (ui.llm_scroll < 0) ui.llm_scroll = 0;
    if (ui.llm_scroll > max_scroll) ui.llm_scroll = max_scroll;

    rl.beginScissorMode(@intFromFloat(r.x), @intFromFloat(top - 2), @intFromFloat(r.width), @intFromFloat(visible_h + 2));
    defer rl.endScissorMode();
    var yy = top - ui.llm_scroll;
    for (rows[0..n]) |*m| {
        const row_h: f32 = 20 + (if (m.base_len > 0) @as(f32, 14) else 0);
        if (yy > bot or yy + row_h < top) {
            yy += row_h; // cull off-screen rows but keep advancing so positions stay stable
            continue;
        }
        t.textClip(m.modelStr(), @intFromFloat(r.x + 14), @intFromFloat(yy), 12, t.fg, @intFromFloat(@max(40, cx_calls - r.x - 22)));
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        var b3: [24]u8 = undefined;
        t.textClip(fmtCount(m.calls, &b1), @intFromFloat(cx_calls), @intFromFloat(yy), 12, t.fg_dim, 44);
        t.textClip(fmtCount(m.tin, &b2), @intFromFloat(cx_in), @intFromFloat(yy), 12, t.cyan, 50);
        t.textClip(fmtCount(m.tout, &b3), @intFromFloat(cx_out), @intFromFloat(yy), 12, t.magenta, 48);
        const spd: u64 = if (m.secs > 0) m.tout / m.secs else 0;
        t.text(t.z("{d}", .{spd}), @intFromFloat(cx_spd), @intFromFloat(yy), 12, t.green);
        yy += 16;
        // the provider host under the model, quieter — the same model id can live on two providers
        if (m.base_len > 0) {
            t.textClip(m.baseStr(), @intFromFloat(r.x + 14), @intFromFloat(yy), 10, t.withAlpha(t.comment, 180), @intFromFloat(@max(40, cx_calls - r.x - 22)));
            yy += 14;
        }
        yy += 4;
    }
    // vertical scrollbar (only when the list overflows) — a thin thumb hugging the panel's right edge
    if (max_scroll > 0 and content_h > 0) {
        const thumb_h = @max(24.0, visible_h * (visible_h / content_h));
        const travel = visible_h - thumb_h;
        const ty = top + (ui.llm_scroll / max_scroll) * travel;
        const sb_thumb = t.Rect{ .x = r.x + r.width - 5, .y = ty, .width = 4, .height = thumb_h };
        t.panel(sb_thumb, t.withAlpha(t.fg_dim, if (t.hovering(sb_thumb)) t.SB_HOT_A else t.SB_IDLE_A));
    }
}

/// 14-DAY ACTIVITY — one bar per local day of total tokens moved (in+out), today rightmost. The quick
/// "how hard has this thing been working lately" read.
fn drawLlmBars(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.cardFill(), t.border);
    t.dataLabel(t.z("14-DAY ACTIVITY (tokens)", .{}), @intFromFloat(r.x + 14), @intFromFloat(r.y + 12), 11, t.comment);
    store.lock();
    const days = store.llm_days;
    store.unlock();

    var maxv: u64 = 1;
    for (days) |d| {
        const v = d.tin + d.tout;
        if (v > maxv) maxv = v;
    }
    const plot_x = r.x + 14;
    const plot_w = r.width - 28;
    const plot_bot = r.y + r.height - 26;
    const plot_h = plot_bot - (r.y + 32);
    const n: f32 = @floatFromInt(days.len);
    const bw = @max(4, plot_w / n - 4);
    for (days, 0..) |d, i| {
        const v = d.tin + d.tout;
        const h: f32 = if (v == 0) 2 else @max(3, plot_h * @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(maxv)));
        const bx = plot_x + @as(f32, @floatFromInt(i)) * (plot_w / n) + 2;
        const col = if (i == days.len - 1) t.green else t.withAlpha(t.cyan, 170); // today pops
        t.fillRect(@intFromFloat(bx), @intFromFloat(plot_bot - h), @intFromFloat(bw), @intFromFloat(h), col);
    }
    // edge labels: the window's first day and "today" (labels stay sparse — the bars carry the story)
    var db: [16]u8 = undefined;
    t.textClip(fmtDayLabel(days[0].day, &db), @intFromFloat(plot_x), @intFromFloat(plot_bot + 6), 10, t.comment, 60);
    t.text(t.z("today", .{}), @intFromFloat(r.x + r.width - 46), @intFromFloat(plot_bot + 6), 10, t.comment);
}

/// Local epoch-day → "M/D" for the bars' left edge label. day 0 (no data yet) → "".
fn fmtDayLabel(day: i64, buf: []u8) []const u8 {
    if (day <= 0) return "";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(day * 86400) };
    const monday = es.getEpochDay().calculateYearDay().calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d}/{d}", .{ monday.month.numeric(), monday.day_index + 1 }) catch "";
}

fn statCard(x: f32, y: f32, w: f32, label: [:0]const u8, value: [:0]const u8, accent: t.Color) void {
    const r = t.Rect{ .x = x, .y = y, .width = w, .height = 92 };
    t.panelBordered(r, t.cardFill(), t.border);
    t.dataLabel(label, @intFromFloat(x + 16), @intFromFloat(y + 16), 11, t.comment);
    t.text(value, @intFromFloat(x + 16), @intFromFloat(y + 42), 26, accent);
}

fn drawRoster(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.cardFill(), t.border);
    rl.beginScissorMode(@intFromFloat(r.x), @intFromFloat(r.y), @intFromFloat(r.width), @intFromFloat(r.height));
    defer rl.endScissorMode();
    store.lock();
    const n = store.swarm_count;
    var rows: [scan.MAX_SWARMS]scan.SwarmSummary = undefined;
    @memcpy(rows[0..n], store.swarms[0..n]);
    var sel: [96]u8 = undefined;
    const sel_n = store.selected_len;
    @memcpy(sel[0..sel_n], store.selected[0..sel_n]);
    const scanned = store.last_refresh_s > 0; // has the poller completed its first pass?
    // The rows' "deleting..." marks, as of these rows: the poller ends a mark when its delete fails, and ends a
    // landed one in the same publish that drops its row (store_mod.Deleting), so the copy never shows it early.
    const dels = store.deleting;
    store.unlock();

    const row_h: f32 = 50;
    var yy: f32 = r.y + 6;
    var idx: usize = 0;
    while (idx < n) : (idx += 1) {
        const sw = &rows[idx];
        const rr = t.Rect{ .x = r.x + 6, .y = yy, .width = r.width - 12, .height = row_h - 6 };
        const is_sel = std.mem.eql(u8, sw.idStr(), sel[0..sel_n]);
        const deleting = dels.has(sw.idStr());
        const hot = t.hovering(rr) and !deleting;
        if (is_sel) t.panel(rr, t.bg_sel) else if (hot) t.panel(rr, t.bg_hl);
        t.statusDot(@intFromFloat(rr.x + 14), @intFromFloat(rr.y + rr.height / 2), if (deleting) t.red else if (sw.live) t.green else if (sw.stopped) t.comment else t.yellow);
        const name_c = if (deleting) t.comment else t.fg;
        // Reserve only ~130px on the right for the round/status columns, so the name stays wide in both the
        // wide dashboard row and the narrow (270px) swarm-tab side panel while clearing the right block.
        const name_w: f32 = @max(48, rr.width - 130);
        t.textClip(sw.nameStr(), @intFromFloat(rr.x + 30), @intFromFloat(rr.y + 7), 14, name_c, @intFromFloat(name_w));
        if (sw.goal_len > 0) t.textClip(sw.goalStr(), @intFromFloat(rr.x + 30), @intFromFloat(rr.y + 26), 12, t.comment, @intFromFloat(name_w));
        // ✕ delete button (right edge, on row hover)
        const xb = t.Rect{ .x = rr.x + rr.width - 30, .y = rr.y + (rr.height - 24) / 2, .width = 24, .height = 24 };
        if (deleting) {
            t.text(t.z("deleting...", .{}), @intFromFloat(rr.x + rr.width - 92), @intFromFloat(rr.y + 26), 11, t.red);
        } else {
            if (hot and t.buttonGhost(xb, t.z("x", .{}), t.red, true)) {
                // A refused delete never leaves: its row stays selectable (Stop still reaches the hive), and the
                // poller's notice says why. Any other marks its row "deleting..." until the poller ends the mark.
                var rb: [96]u8 = undefined;
                store.pushDelete(sw.idStr(), scan.deleteRoute(sw.idStr(), &rb) != .refused);
            }
            const pct = sw.pct;
            const rt = if (pct >= 0) t.z("r{d}  {d}%", .{ sw.round, pct }) else t.z("r{d}", .{sw.round});
            const rtw = t.measure(rt, 12);
            const pc = if (pct >= 100) t.green else if (pct >= 50) t.cyan else if (pct >= 0) t.yellow else t.comment;
            t.text(rt, @intFromFloat(rr.x + rr.width - @as(f32, @floatFromInt(rtw)) - 40), @intFromFloat(rr.y + 7), 12, pc);
            const stt = if (sw.stopped) t.z("done", .{}) else if (sw.live) t.z("LIVE", .{}) else t.z("idle", .{});
            t.text(stt, @intFromFloat(rr.x + rr.width - @as(f32, @floatFromInt(t.measure(stt, 11))) - 40), @intFromFloat(rr.y + 26), 11, if (sw.live) t.green else t.comment);
        }
        if (hot and !t.hovering(xb)) t.wantCursor(.pointing_hand);
        if (hot and !t.hovering(xb) and rl.isMouseButtonPressed(.left)) {
            store.pushCmd(store_mod.mkCmd(.select, sw.idStr(), ""));
            ui.tab = .swarm;
        }
        yy += row_h;
        if (yy > r.y + r.height) break;
    }
    if (n == 0) {
        const msg = if (scanned) t.z("no swarms yet - use New swarm", .{}) else t.z("scanning run directories...", .{});
        t.text(msg, @intFromFloat(r.x + t.PAD_IN + 2), @intFromFloat(r.y + t.PAD_IN + 2), 13, t.comment);
    }
}

// -------------------------------------------------------------------------------- chat

const CHAT_LEFT_W: f32 = 230; // default left pane width (drag-to-resize; persisted in settings.chat_left_w)
const CHAT_RIGHT_W: f32 = 320; // default right pane width (drag-to-resize; persisted in settings.chat_right_w)
const CHAT_ARROW_W: f32 = 26;
const CHAT_LEFT_MIN: f32 = 150;
const CHAT_LEFT_MAX: f32 = 460;
const CHAT_RIGHT_MIN: f32 = 210;
// 560 was too narrow to run a shell in: the console lives in this column, and at 560px a `dir` listing or a
// deep build path wraps or clips (the user's prompt line read ">...nl-veil/data/u1/_chat/builds/c6a7af5f").
// The center pane keeps its own @max(28, ...) floor, so a wide right pane cannot squeeze it negative.
const CHAT_RIGHT_MAX: f32 = 1100;
const CHAT_CON_MIN: f32 = 120; // below this the tabs + input leave no scrollback rows at all
const CHAT_CON_MAX: f32 = 900;

/// The gap above the console, in one place: the divider hit-test and the final layout must agree on it or the
/// grip sits a few px off the seam it is supposed to grab.
fn con_gapFor(con_h: f32, pad: f32) f32 {
    return if (con_h > 0) pad else 0;
}

/// A draggable HORIZONTAL divider: a thin grip line at (y) over [x, x+w]. The twin of drawPaneGrip for the
/// activity/console seam.
fn drawPaneGripH(x: f32, y: f32, w: f32, active: bool) void {
    const c = if (active) t.blue else t.border;
    const a: u8 = if (active) 230 else 80;
    t.fillRect(@intFromFloat(x + 2), @intFromFloat(y - 1), @intFromFloat(w - 4), 2, t.withAlpha(c, a));
    if (active) {
        var i: i32 = -1;
        while (i <= 1) : (i += 1) {
            rl.drawCircle(@intFromFloat(x + w / 2 + @as(f32, @floatFromInt(i)) * 6), @intFromFloat(y), 1.7, t.blue);
        }
    }
}

/// A draggable pane divider: a thin grip line at (x) over [y, y+h]. Brightens when the divider is hot or
/// being dragged. Drawn AFTER the panes so their fills don't overpaint it.
fn drawPaneGrip(x: f32, y: f32, h: f32, active: bool) void {
    const c = if (active) t.blue else t.border;
    const a: u8 = if (active) 230 else 80;
    t.fillRect(@intFromFloat(x - 1), @intFromFloat(y + 2), 2, @intFromFloat(h - 4), t.withAlpha(c, a));
    if (active) { // three grip dots at mid-height signal "grab me"
        var i: i32 = -1;
        while (i <= 1) : (i += 1) {
            rl.drawCircle(@intFromFloat(x), @intFromFloat(y + h / 2 + @as(f32, @floatFromInt(i)) * 6), 1.7, t.blue);
        }
    }
}

/// The silent-worker notices (nap.zig's heartbeats): the chat thread's replaces the chat status line, the
/// poller's replaces the titlebar's server chip, which only the poller keeps current. `{d}` is whole seconds.
const SILENT_CHAT_FMT = "chat thread silent for {d}s - restart the desk";
const SILENT_POLL_FMT = "poller thread silent for {d}s - restart the desk";

/// Format a silent-worker notice into `buf` (a pointer to a byte array) once the heartbeat `beat_ms` has been
/// quiet past nap.SILENT_MS at `now_ms`; null while the worker is live. The comptime check proves the line fits
/// with the widest number an i64 prints, so it always renders whole. v1.1.0's chat notice did not: 98 bytes
/// plus digits into a 96-byte buffer, so bufPrint failed on every frame and only a short fallback ever showed.
fn silentNotice(buf: anytype, comptime fmt: []const u8, now_ms: i64, beat_ms: i64) ?[]const u8 {
    comptime std.debug.assert(std.fmt.count(fmt, .{@as(i64, std.math.minInt(i64))}) <= @typeInfo(@TypeOf(buf.*)).array.len);
    const silent = nap.silentMs(now_ms, beat_ms) orelse return null;
    return std.fmt.bufPrint(buf, fmt, .{@divTrunc(silent, 1000)}) catch unreachable; // proven to fit, above
}

/// The Chat tab: three panes. Left = conversations (create/select/rename/delete, collapsible), center =
/// the message stream + input, right = live swarm-cast activity (collapsible). Pane open state persists
/// via the chat settings file.
fn drawChat(store: *Store, body: t.Rect) void {
    const pad: f32 = t.PAD;

    // copy everything the frame needs under one short lock
    store.lock();
    var convs: [store_mod.MAX_CONVS]store_mod.ConvRow = undefined;
    const conv_n = store.conv_count;
    @memcpy(convs[0..conv_n], store.convs[0..conv_n]);
    var copies: [store_mod.MAX_CONVS]store_mod.ConvRow = undefined;
    const copy_n = if (store.dashboard_count > 0 and store.dashboardVisible()) store.dashboard_count else 0;
    const dashboard_open = copy_n > 0 and store.dashboard_open;
    if (dashboard_open) @memcpy(copies[0..copy_n], store.dashboard_rows[0..copy_n]);
    const preview = store.dashboard_preview;
    // sized FROM the store field (a stale [32] literal here missed the conv-id widening and made selecting
    // any scheduled_* conversation an out-of-bounds render-thread panic — the click-to-view crash)
    const now_s = store.last_refresh_s; // the poller's epoch clock — the UI thread's only wall clock (rail dates)
    var active: @TypeOf(store.conv_active) = undefined;
    const active_n: usize = @min(store.conv_active_len, active.len);
    @memcpy(active[0..active_n], store.conv_active[0..active_n]);
    var msgs: [store_mod.MAX_CHAT_MSGS]store_mod.ChatMsg = undefined;
    const visible_msgs = store.visibleMessages();
    const msg_n = visible_msgs.len;
    @memcpy(msgs[0..msg_n], visible_msgs);
    // sized by the store's own constant (STREAM_CAP) + clamped — never hardcode a smaller size than
    // stream_text, or a streaming reply past that size is an instant OOB.
    var stream_buf: [store_mod.STREAM_CAP]u8 = undefined;
    const stream_n = @min(store.stream_len, stream_buf.len);
    @memcpy(stream_buf[0..stream_n], store.stream_text[0..stream_n]);
    var sreason_buf: [4096]u8 = undefined;
    const sreason_n = @min(store.stream_reason_len, sreason_buf.len);
    @memcpy(sreason_buf[0..sreason_n], store.stream_reason[0..sreason_n]);
    const stream_draft = store.stream_draft;
    const busy = store.chat_busy;
    var status: @TypeOf(store.chat_status) = undefined; // sized FROM the store field, like the buffers above
    var status_n: usize = store.chat_status_len;
    @memcpy(status[0..status_n], store.chat_status[0..status_n]);
    // A SILENT WORKER SAYS SO. The chat thread stamps a heartbeat every tick; when it stops, the last status
    // ("working.") would otherwise stay on screen indefinitely - which is exactly what a wedged desk looked like.
    if (silentNotice(&status, SILENT_CHAT_FMT, nap.nowMs(), store.chat_beat_ms.load(.monotonic))) |txt| status_n = txt.len;
    var casts: [store_mod.MAX_CASTS]store_mod.CastRow = undefined;
    const cast_n = store.cast_count;
    @memcpy(casts[0..cast_n], store.casts[0..cast_n]);
    var tail: [store_mod.CAST_TAIL]scan.Ev = undefined;
    const tail_n = store.cast_tail_count;
    @memcpy(tail[0..tail_n], store.cast_tail[0..tail_n]);
    var plan: [store_mod.MAX_PLAN]store_mod.PlanRow = undefined;
    const plan_n = store.plan_count;
    @memcpy(plan[0..plan_n], store.plan[0..plan_n]);
    var tasks: [store_mod.MAX_TASKS]store_mod.TaskRow = undefined;
    const task_n = store.task_count;
    @memcpy(tasks[0..task_n], store.tasks[0..task_n]);
    if (store.console_show_veil) { // the AI just ran a command — surface its tab once, then clear the flag
        ui.con_tab = 1;
        store.console_show_veil = false;
    }
    var con_buf: [16384]u8 = undefined;
    const con_ai = ui.con_tab == 1;
    const con_src = if (con_ai) store.console_ai[0..store.console_ai_len] else store.console_you[0..store.console_you_len];
    const con_n = @min(con_src.len, con_buf.len);
    @memcpy(con_buf[0..con_n], con_src[0..con_n]);
    const con_busy = if (con_ai) store.console_busy_ai else store.console_busy_you;
    var con_cwd_buf: [400]u8 = undefined;
    const con_cwd_n = @min(store.console_cwd_len, con_cwd_buf.len);
    @memcpy(con_cwd_buf[0..con_cwd_n], store.console_cwd[0..con_cwd_n]);
    var left_open = store.settings.chat_left_open;
    var right_open = store.settings.chat_right_open;
    // User-resizable pane widths (defaults seeded to CHAT_LEFT_W/CHAT_RIGHT_W), clamped to sane bounds.
    var left_w_open: f32 = std.math.clamp(@as(f32, @floatFromInt(store.settings.chat_left_w)), CHAT_LEFT_MIN, CHAT_LEFT_MAX);
    var right_w_open: f32 = std.math.clamp(@as(f32, @floatFromInt(store.settings.chat_right_w)), CHAT_RIGHT_MIN, CHAT_RIGHT_MAX);
    // RSVP (the chat's checkbox): not over a read-only dashboard copy, which has no live reply
    const rv_on = store.settings.chat_rsvp and !dashboard_open;
    const rv_wpm = store.settings.chat_rsvp_wpm;
    const turn_live = store.chat_busy or store.chat_server_turn;
    store.unlock();

    // Keep a usable center on narrow windows. When both panes are requested, give the last
    // opened pane priority until they can fit side by side again.
    const min_center: f32 = 260;
    const side_budget = @max(0, body.width - pad * 3 - min_center);
    left_open = left_open and side_budget >= CHAT_LEFT_MIN;
    right_open = right_open and side_budget >= CHAT_RIGHT_MIN;
    if (left_open and right_open and left_w_open + right_w_open + pad > side_budget) {
        if (ui.prefer_right_pane) left_open = false else right_open = false;
    }
    left_w_open = @min(left_w_open, side_budget);
    right_w_open = @min(right_w_open, side_budget);

    const ph = body.height - pad * 2;
    const yv = body.y + pad;
    // DRAG-TO-RESIZE: grab the divider at an open pane's inner edge to resize it; the width persists on
    // release. Handled before the rects are finalized so the drag tracks the cursor within the same frame.
    const mx = rl.getMousePosition().x;
    const m_down = rl.isMouseButtonDown(.left);
    const m_press = rl.isMouseButtonPressed(.left);
    var l_active = false;
    var r_active = false;
    // If a pane collapsed (responsive or via the chevron) while its divider was mid-drag, drop the drag so
    // pane_drag can't latch — the drag blocks below only run while the pane is open.
    if (ui.pane_drag == .left and !left_open) ui.pane_drag = .none;
    if (ui.pane_drag == .right and !right_open) ui.pane_drag = .none;
    if (left_open) {
        const div = pad + left_w_open;
        const hot = t.hovering(.{ .x = div - 3, .y = yv, .width = 6, .height = ph }) and ui.pane_drag == .none;
        l_active = hot or ui.pane_drag == .left;
        if (l_active) t.wantCursor(.resize_ew);
        if (hot and m_press) ui.pane_drag = .left;
        if (ui.pane_drag == .left) {
            if (m_down) {
                // Track the cursor AND commit to the store every frame: left_w below uses it this frame, and
                // next frame re-seeds from the live width instead of snapping back to the pre-drag value.
                const limit = side_budget - (if (right_open) right_w_open + pad else 0);
                left_w_open = std.math.clamp(mx - pad, CHAT_LEFT_MIN, @min(CHAT_LEFT_MAX, limit));
                store.lock();
                store.settings.chat_left_w = @intFromFloat(left_w_open);
                store.unlock();
            } else {
                ui.pane_drag = .none;
                store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", "")); // flush the final width to disk
            }
        }
    }
    if (right_open) {
        const div = body.width - pad - right_w_open;
        const hot = t.hovering(.{ .x = div - 3, .y = yv, .width = 6, .height = ph }) and ui.pane_drag == .none;
        r_active = hot or ui.pane_drag == .right;
        if (r_active) t.wantCursor(.resize_ew);
        if (hot and m_press) ui.pane_drag = .right;
        if (ui.pane_drag == .right) {
            if (m_down) {
                const limit = side_budget - (if (left_open) left_w_open + pad else 0);
                right_w_open = std.math.clamp(body.width - pad - mx, CHAT_RIGHT_MIN, @min(CHAT_RIGHT_MAX, limit));
                store.lock();
                store.settings.chat_right_w = @intFromFloat(right_w_open);
                store.unlock();
            } else {
                ui.pane_drag = .none;
                store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", "")); // flush the final width to disk
            }
        }
    }

    const left_w: f32 = if (left_open) left_w_open else 0;
    const right_w: f32 = if (right_open) right_w_open else 0;
    const left = t.Rect{ .x = pad, .y = yv, .width = left_w, .height = ph };
    // The right column stacks the swarm-activity panel over a micro-console. The height is the USER'S, from
    // the horizontal grip between the two; it was a hardcoded min(280, 42%) before, which is why the shell was
    // unusable. Clamped against the live pane so a height saved on a big monitor cannot leave zero room for
    // the activity panel on a small one — ACT_MIN is what the panel above always keeps.
    const ACT_MIN: f32 = 90;
    const con_room: f32 = @max(0, ph - ACT_MIN - pad); // the tallest console this pane can currently afford
    var con_h: f32 = 0;
    if (right_open and ph > 380) {
        const want = std.math.clamp(@as(f32, @floatFromInt(store.settings.chat_con_h)), CHAT_CON_MIN, CHAT_CON_MAX);
        con_h = @min(want, con_room);
        if (con_h < CHAT_CON_MIN) con_h = 0; // no room for a usable console: give the height back to activity
    }
    // HORIZONTAL DIVIDER between the activity panel and the console. Same contract as the two vertical grips
    // above: commit to the store every frame while held (so this frame's layout uses the new height and the
    // next re-seeds from it), flush to disk on release.
    if (ui.pane_drag == .console and con_h == 0) ui.pane_drag = .none;
    var c_active = false;
    if (con_h > 0) {
        const my = rl.getMousePosition().y;
        const div_y = yv + ph - con_h - con_gapFor(con_h, pad);
        const hot = t.hovering(.{ .x = body.width - pad - right_w, .y = div_y - 3, .width = right_w, .height = 6 }) and ui.pane_drag == .none;
        c_active = hot or ui.pane_drag == .console;
        if (c_active) t.wantCursor(.resize_ns);
        if (hot and m_press) ui.pane_drag = .console;
        if (ui.pane_drag == .console) {
            if (m_down) {
                con_h = std.math.clamp(yv + ph - my, CHAT_CON_MIN, @min(CHAT_CON_MAX, con_room));
                store.lock();
                store.settings.chat_con_h = @intFromFloat(con_h);
                store.unlock();
            } else {
                ui.pane_drag = .none;
                store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
            }
        }
    }
    const con_gap: f32 = con_gapFor(con_h, pad);
    const right = t.Rect{ .x = body.width - pad - right_w, .y = yv, .width = right_w, .height = ph - con_h - con_gap };
    const console = t.Rect{ .x = right.x, .y = right.y + right.height + con_gap, .width = right_w, .height = con_h };
    const center_x = pad + (if (left_open) left_w + pad else 0);
    const center_end = right.x - (if (right_open) pad else 0);
    const center = t.Rect{ .x = center_x, .y = yv, .width = @max(28, center_end - center_x), .height = ph };

    // The in-flight reply, with any live reasoning prepended as a blockquote so thinking shows line-by-line.
    // Sized for the draft-mode worst case: quoted reasoning (4096 + "> " per line) + separator + "— drafting —"
    // header + the quoted 12288-cap reflect draft; quoteInto ellipsizes gracefully if this still overflows.
    var inflight_buf: [18432]u8 = undefined;
    var answer_at: usize = 0; // where the answer itself begins in it, after any quoted reasoning
    const inflight_full = buildInflight(&inflight_buf, sreason_buf[0..sreason_n], stream_buf[0..stream_n], stream_draft, &answer_at);

    // SMOOTH REVEAL, paced by latency: show a growing prefix of the received buffer, advancing at the pace the
    // text is arriving (Reveal measures bytes per chunk and seconds between chunks), so a chunk types out over
    // the interval until the next one lands instead of appearing at once and leaving a pause. Resets with the
    // buffer between turns.
    const arrival = ui.reveal.advance(inflight_full.len, rl.getTime(), rl.getFrameTime());
    // RSVP types at the reader's speed instead (rsvpFrame). The arrival pacer keeps running underneath, so the
    // reply is where it would have been the moment RSVP is switched off.
    var reveal = if (rv_on) rsvpFrame(inflight_full, answer_at, arrival, msgs[0..msg_n], active[0..active_n], turn_live, rv_wpm) else off: {
        rsvpOff();
        break :off arrival;
    };
    // never cut a multibyte UTF-8 glyph mid-sequence — back up to the last char boundary at/under the reveal
    while (reveal > 0 and reveal < inflight_full.len and (inflight_full[reveal] & 0xC0) == 0x80) reveal -= 1;
    const inflight = inflight_full[0..reveal];

    // Only the NEWEST row can be the live cast (updateCastRow only ever writes casts[n-1]). Scanning ALL rows
    // would let a historical row orphaned mid-"running" (a conv-switch/stop seam) pin the green "hive is
    // working" bar forever, even in a brand-new conversation.
    var cast_live = false;
    if (cast_n > 0) {
        const c = &casts[cast_n - 1];
        cast_live = c.status == .deploying or c.status == .running or c.status == .collecting;
    }

    // the active conversation's display title (the schedule button seeds the task name from it). Default to a
    // human label, never the raw conv id.
    var conv_title: []const u8 = "New chat";
    for (convs[0..conv_n]) |*cv| {
        if (cv.title_len > 0 and std.mem.eql(u8, cv.idStr(), active[0..active_n])) {
            conv_title = cv.titleStr();
            break;
        }
    }

    // While the role-picker list is open, block clicks to everything under it (composer, panes) so a click on
    // an option can't leak through to the widget beneath — same overlay discipline as the Settings/deploy
    // dropdowns. flushChatRoleDropdown clears the block before drawing the list so its own rows stay clickable.
    // The command list blocks them only while the pointer is on it: the rest of the chat stays usable beside it.
    t.setBlockClicks(ui.open_dd == .chat_role or ui.open_dd == .chat_model or overCommands()); // .chat_model: the composer's model list
    defer t.setBlockClicks(false); // never let it leak into the next tab's frame
    if (left_open) drawChatLeft(store, left, if (dashboard_open) copies[0..copy_n] else convs[0..conv_n], if (dashboard_open) preview.idStr() else active[0..active_n], now_s, copy_n, dashboard_open);
    // A task starting is worth a look: the first one to appear surfaces the Tasks tab, unless a live cast is
    // being watched in Activity. Never after the user has picked a tab: a turn runs its tools one after another,
    // so the count falls to zero between them and every next tool would look like the first.
    if (tasksTabDue(task_n, ui.tasks_seen, ui.right_tab, ui.right_tab_picked, cast_live)) ui.right_tab = .tasks;
    ui.tasks_seen = task_n;
    // the RUNNING foreground task, for the status line's own "cancel"
    ui.run_task_len = 0;
    // (several tools can run at once now, one per chat: this chat's own is the row that is running and foreground)
    for (tasks[0..task_n]) |*row| {
        if (row.queued or !row.foreground) continue;
        ui.run_task_len = @min(row.id_len, ui.run_task.len);
        @memcpy(ui.run_task[0..ui.run_task_len], row.id[0..ui.run_task_len]);
        break;
    }
    // A closed pane occupies only an arrow at the edge of the tab row.
    const tab_h = @max(30, t.textH(13) + 12);
    var tabs = t.Rect{ .x = center.x, .y = center.y, .width = center.width, .height = tab_h };
    if (!left_open) {
        const arrow = t.Rect{ .x = center.x, .y = center.y, .width = CHAT_ARROW_W, .height = tab_h };
        if (t.chevron(arrow, true, "Show left panel")) setChatPaneOpen(store, true, true);
        tabs.x += CHAT_ARROW_W;
        tabs.width -= CHAT_ARROW_W;
    }
    if (!right_open) tabs.width -= CHAT_ARROW_W;
    if (dashboard_open and preview.id_len == 0) {
        ui.sel_msg = null;
        sel_text_len = 0;
        const start = drawDashboardHeader(store, center, tabs);
        _ = helpPara("Choose a dashboard chat from the sidebar to read its saved messages.", center.x + 14, start + 14, @max(1, center.width - 28));
    } else if (dashboard_open) {
        const title = if (preview.title_len == 0) "Dashboard chat" else preview.titleStr();
        drawChatCenter(store, center, tabs, msgs[0..msg_n], "", false, "", false, title, &.{}, preview.idStr());
    } else {
        drawChatCenter(store, center, tabs, msgs[0..msg_n], inflight, busy, status[0..status_n], cast_live, conv_title, convs[0..conv_n], active[0..active_n]);
    }
    if (right_open) {
        drawChatRight(store, right, casts[0..cast_n], tail[0..tail_n], plan[0..plan_n], tasks[0..task_n]);
    } else {
        const arrow = t.Rect{ .x = center_end - CHAT_ARROW_W, .y = center.y, .width = CHAT_ARROW_W, .height = tab_h };
        if (t.chevron(arrow, false, "Show right panel")) setChatPaneOpen(store, false, true);
    }
    if (con_h > 0) drawMicroConsole(store, console, con_ai, con_buf[0..con_n], con_busy, con_cwd_buf[0..con_cwd_n]);
    // resize grips over the pane inner edges — drawn last so the pane fills don't overpaint them
    if (left_open) drawPaneGrip(pad + left_w, yv, ph, l_active);
    if (right_open) drawPaneGrip(body.width - pad - right_w, yv, ph, r_active);
    if (con_h > 0) drawPaneGripH(console.x, console.y - con_gap / 2, console.width, c_active);
    flushChatRoleDropdown(store); // the role list, on top of everything (no-op unless .chat_role is open)
    if (ui.open_dd == .chat_model) { // the composer's model list: the Settings list, drawn here over the chat
        t.setBlockClicks(false); // its own rows must be clickable though the chat under it is blocked
        flushChatDropdown(store);
    }
    t.setBlockClicks(false);
    drawCommandList();
}

/// The role-picker's option list, drawn over the whole Chat tab. Mirrors flushChatDropdown: unblock so the
/// rows are clickable, draw the list at the anchor rect, and on a pick SEND the role's doctrine as the next
/// message — the AI then operates under it from turn one. No-op unless the chat_role dropdown is open.
fn flushChatRoleDropdown(store: *Store) void {
    if (ui.open_dd != .chat_role) return;
    const list = roles_mod.all();
    if (list.len == 0) {
        ui.open_dd = .none;
        return;
    }
    var labels: [32][]const u8 = undefined;
    const count = @min(list.len, labels.len);
    for (0..count) |i| labels[i] = list[i].label;
    t.setBlockClicks(false); // the list's own rows must be clickable even though the form under it is blocked
    const chosen = drawList(ui.dd_rect, labels[0..count], count) orelse return; // `count` = no current selection
    ui.open_dd = .none;
    if (chosen >= count) return;
    // Hand the doctrine to the conversation as its next message; the turn starts immediately. Fits the .send
    // buffer by construction — roles.zig's test asserts every prompt <= ChatCommand.text (see MAX_PROMPT).
    store.pushChatCmd(store_mod.mkChatCmd(.send, "", list[chosen].prompt));
    ui.chat_follow = true;
}

/// Push a just-run command into the You-shell history ring (skipping an immediate repeat — the arrow-up +
/// Enter loop must not fill the ring with duplicates) and snap browsing back to the live prompt.
fn conHistPush(cmd: []const u8) void {
    if (cmd.len == 0) return;
    ui.con_hist_back = 0;
    if (ui.con_hist_total > 0) {
        const last = (ui.con_hist_total - 1) % ui.con_hist.len;
        if (std.mem.eql(u8, ui.con_hist[last][0..ui.con_hist_len[last]], cmd)) return;
    }
    const slot = ui.con_hist_total % ui.con_hist.len;
    const n = @min(cmd.len, ui.con_hist[slot].len);
    @memcpy(ui.con_hist[slot][0..n], cmd[0..n]);
    ui.con_hist_len[slot] = n;
    ui.con_hist_total += 1;
}

/// Up/Down history browsing for the focused console input — the missing half of "works like a real shell".
/// Up walks back through past commands (saving the live draft first); Down walks forward and finally
/// restores the draft. Repeat-keys work so holding Up scrubs quickly.
fn conHistBrowse() void {
    const avail = @min(ui.con_hist_total, ui.con_hist.len);
    const up = rl.isKeyPressed(.up) or rl.isKeyPressedRepeat(.up);
    const down = rl.isKeyPressed(.down) or rl.isKeyPressedRepeat(.down);
    if (up and ui.con_hist_back < avail) {
        if (ui.con_hist_back == 0) {
            ui.con_hist_draft_len = @min(ui.con_input.len, ui.con_hist_draft.len);
            @memcpy(ui.con_hist_draft[0..ui.con_hist_draft_len], ui.con_input.buf[0..ui.con_hist_draft_len]);
        }
        ui.con_hist_back += 1;
        const slot = (ui.con_hist_total - ui.con_hist_back) % ui.con_hist.len;
        setField(&ui.con_input, ui.con_hist[slot][0..ui.con_hist_len[slot]]);
        ui.input_active = true;
    } else if (down and ui.con_hist_back > 0) {
        ui.con_hist_back -= 1;
        if (ui.con_hist_back == 0) {
            setField(&ui.con_input, ui.con_hist_draft[0..ui.con_hist_draft_len]);
        } else {
            const slot = (ui.con_hist_total - ui.con_hist_back) % ui.con_hist.len;
            setField(&ui.con_input, ui.con_hist[slot][0..ui.con_hist_len[slot]]);
        }
        ui.input_active = true;
    }
}

// ---- the micro-console, drawn as a terminal --------------------------------------------------------------
// Each frame the scrollback is parsed into a cell grid (term.zig) and drawn the way a terminal draws: soft-
// wrapped at the pane's REAL column count (measured from the mono face, not guessed), coloured, and on the You
// tab followed by the live prompt and the line being typed, caret and all, as the last line of the same flow.
// The grid's storage is static: only the UI thread draws.
var term_cells: [24576]term.Cell = undefined;
var term_lines: [4096]term.Line = undefined;
var term_rows: [400]term.Row = undefined;
var term_copy: [32768]u8 = undefined;
var ui_io: ?std.Io = null; // the UI thread's Io (set in main): Tab completion lists a directory

const TERM_FS: i32 = 12; // the terminal's mono size, before the user's text-size setting

/// The terminal's colours. A dark theme lends its own palette, so a custom dark theme restyles the terminal
/// too; a light theme still gets a dark terminal (the default dark palette's values), as terminals are.
const TermColors = struct { bg: t.Color, fg: t.Color, dim: t.Color, sel: t.Color, cursor: t.Color, ansi: [16]t.Color };

fn termColors() TermColors {
    if (t.isDarkPalette()) return .{
        .bg = t.bg_dark,
        .fg = t.fg_dim,
        .dim = t.comment,
        .sel = t.bg_sel,
        .cursor = t.fg,
        .ansi = .{ t.comment, t.red, t.green, t.yellow, t.blue, t.magenta, t.teal, t.fg_dim, t.comment, t.red, t.green, t.yellow, t.blue, t.magenta, t.cyan, t.fg },
    };
    const H = struct {
        fn c(hex: u24) t.Color {
            return .{ .r = @truncate(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex), .a = 255 };
        }
    };
    // Agent Garrett Light opens the terminal in Agent Garrett Dark's colours.
    if (t.activeSquare()) return .{
        .bg = H.c(0x080808),
        .fg = H.c(0xa3a3a3),
        .dim = H.c(0xa3a3a3),
        .sel = H.c(0x303030),
        .cursor = H.c(0xd4d4d4),
        .ansi = .{
            H.c(0xa3a3a3), H.c(0xff2d55), H.c(0x16c56b), H.c(0xffcc44), H.c(0x00ef72), H.c(0xd7a0e8), H.c(0x00aacc), H.c(0xa3a3a3),
            H.c(0xa3a3a3), H.c(0xff2d55), H.c(0x16c56b), H.c(0xffcc44), H.c(0x00ef72), H.c(0xd7a0e8), H.c(0x7eb7ff), H.c(0xd4d4d4),
        },
    };
    return .{
        .bg = H.c(0x16161e),
        .fg = H.c(0xa9b1d6),
        .dim = H.c(0x565f89),
        .sel = H.c(0x283457),
        .cursor = H.c(0xe9edfa),
        .ansi = .{
            H.c(0x565f89), H.c(0xf7768e), H.c(0x9ece6a), H.c(0xe0af68), H.c(0x7aa2f7), H.c(0xbb9af7), H.c(0x2ac3de), H.c(0xa9b1d6),
            H.c(0x565f89), H.c(0xf7768e), H.c(0x9ece6a), H.c(0xe0af68), H.c(0x7aa2f7), H.c(0xbb9af7), H.c(0x7dcfff), H.c(0xe9edfa),
        },
    };
}

fn termFg(tc: *const TermColors, st: term.Style) t.Color {
    if (st.fg == term.FG_DEFAULT) return if (st.bold) tc.ansi[15] else tc.fg;
    if (st.fg == term.FG_DIM) return tc.dim;
    return tc.ansi[st.fg - 1];
}

/// Shade the part of visual row `vr` that lies inside the cell range [a, b) (either order).
fn termShadeRow(vr: usize, y: f32, a: term.Pos, b: term.Pos, cols: usize, x0: f32, adv: f32, line_h: f32, c: t.Color) void {
    const lo = if (b.before(a)) b else a;
    const hi = if (b.before(a)) a else b;
    if (vr < lo.row or vr > hi.row) return;
    const c0 = if (vr == lo.row) lo.col else 0;
    const c1 = if (vr == hi.row) hi.col else cols;
    if (c1 <= c0) return;
    rl.drawRectangleRec(.{ .x = x0 + @as(f32, @floatFromInt(c0)) * adv, .y = y, .width = @as(f32, @floatFromInt(c1 - c0)) * adv, .height = line_h }, c);
}

/// A bare text chip in the terminal's corner ("Stop", "copy"); true on click.
fn termChip(x: f32, y: f32, label: [:0]const u8, c: t.Color, hot_c: t.Color) bool {
    const w: f32 = @floatFromInt(t.measure(label, 11) + 12);
    const r = t.Rect{ .x = x - w, .y = y, .width = w, .height = 17 };
    const hot = t.hovering(r);
    t.text(label, @intFromFloat(r.x + 6), @intFromFloat(y + 2), 11, if (hot) hot_c else c);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// A dual-tab micro-terminal under the swarm activity. Tab "You" is a prompt in the user's own shell (the one
/// the chat thread found in their environment: PowerShell, cmd, bash, zsh, ...; persistent cwd via the cd/pwd
/// builtins, Up/Down history, Tab completion); tab "Veil" shows the shell the AI drives. The
/// chat thread streams each command's output into store.console_* (chat.zig); here it is laid on a grid at the
/// pane's real width, and on the You tab the prompt and the line being typed follow as the last line of the
/// same flow. Keys at the You prompt: Enter runs, Ctrl+C copies a selection / stops the running command /
/// cancels the line, Ctrl+L clears, Esc reverts the line, Tab and Shift+Tab complete a path, PageUp/PageDown
/// scroll. Mouse: drag selects, right-click copies the selection (or pastes, like a Windows console), the
/// wheel scrolls. `cwd` is the You shell's directory (the chat thread publishes it).
fn drawMicroConsole(store: *Store, r: t.Rect, ai: bool, scroll: []const u8, busy: bool, cwd: []const u8) void {
    const tc = termColors();
    t.panelBordered(r, t.bg_dark, t.border);
    // ---- tab header (You = user shell, Veil = AI shell) ----
    const th: f32 = 26;
    const tw = (r.width - 10) / 2;
    if (t.tab(.{ .x = r.x + 3, .y = r.y + 3, .width = tw, .height = th }, t.z("You", .{}), ui.con_tab == 0)) ui.con_tab = 0;
    if (t.tab(.{ .x = r.x + 7 + tw, .y = r.y + 3, .width = tw, .height = th }, t.z("Garrett", .{}), ui.con_tab == 1)) ui.con_tab = 1;
    if (busy) t.statusDot(@intFromFloat(r.x + r.width - 14), @intFromFloat(r.y + 16), t.yellow);
    const tab_id: u8 = if (ai) 1 else 0;

    const body = t.Rect{ .x = r.x + 1, .y = r.y + th + 7, .width = r.width - 2, .height = r.height - th - 8 };
    if (body.height < 24 or body.width < 80) return;
    rl.drawRectangleRec(body, tc.bg);

    // the Veil tab's approval gate takes the bottom of the body while a command waits on the user
    var pending = false;
    var pcmd: [1024]u8 = undefined;
    var pn: usize = 0;
    if (ai) {
        store.lock();
        pending = store.console_pending;
        if (pending) {
            pn = @min(store.console_pending_len, pcmd.len);
            @memcpy(pcmd[0..pn], store.console_pending_cmd[0..pn]);
        }
        store.unlock();
    }
    // the You tab's shell and the home directory `~` stands for, as the chat thread found them
    var home_b: [400]u8 = undefined;
    store.lock();
    const shell = store.console_shell;
    const home_n = @min(store.console_home_len, home_b.len);
    @memcpy(home_b[0..home_n], store.console_home[0..home_n]);
    store.unlock();
    const home = home_b[0..home_n];
    const gate_h: f32 = if (pending) 78 else 0;
    const inner = t.Rect{ .x = body.x + 7, .y = body.y + 5, .width = body.width - 16, .height = @max(1, body.height - 9 - gate_h) };

    // ---- the grid: real glyph advance, real column count ----
    const adv = @max(1.0, t.measureMonoF(t.z("MM", .{}), TERM_FS) - t.measureMonoF(t.z("M", .{}), TERM_FS));
    const px = t.monoPx(TERM_FS);
    const line_h = @round(px * 1.3);
    const text_dy = @round((line_h - px) / 2);
    const cols: usize = @max(8, @as(usize, @intFromFloat(inner.width / adv)));
    const vis_rows: usize = @min(term_rows.len, @max(1, @as(usize, @intFromFloat(inner.height / line_h))));
    // the shell sizes itself to this terminal: the chat thread lays PowerShell output and prompt paths out for it
    const cols16: u16 = @intCast(@min(cols, 4000));
    if (cols16 != ui.con_cols_pub) {
        store.lock();
        store.console_cols = cols16;
        store.unlock();
        ui.con_cols_pub = cols16;
    }

    // ---- parse the scrollback, then (You tab, idle) the live prompt + the line being typed ----
    var scr = term.Screen.init(&term_cells, &term_lines);
    if (scroll.len == 0) {
        var hb: [256]u8 = undefined;
        scr.feed(if (ai)
            "\x1b[90mAgent Garrett's shell: what the AI runs, and what it prints, shows here\x1b[39m\n"
        else
            term.hint(&hb, shell, cols));
    } else scr.feed(scroll);
    const out_lines = scr.nl; // what copy-all copies: the output, not the line being typed
    const f = &ui.con_input;
    f.clampCur();
    const focused = !ai and ui.focus == .con_input;
    var caret: ?usize = null; // the caret's cell column on the last line
    var in_sel: ?[2]usize = null; // the typed line's own selection, in cells of the last line
    var p0: usize = 0;
    if (!ai and !busy) {
        if (!scr.atLineStart()) scr.newline();
        scr.st = .{};
        var sb: [520]u8 = undefined;
        var pb: [600]u8 = undefined;
        scr.feed(term.prompt(&pb, shell, term.promptPath(&sb, shell, cwd, home, term.promptBudget(cols))));
        p0 = scr.cursorCol();
        var cb: [8192]u8 = undefined;
        scr.feed(term.colorLine(&cb, shell, f.str()));
        caret = p0 + term.cellCount(f.buf[0..f.cur]);
        if (focused) if (f.selRange()) |rg| {
            in_sel = .{ p0 + term.cellCount(f.buf[0..rg[0]]), p0 + term.cellCount(f.buf[0..rg[1]]) };
        };
    } else if (busy and !pending) {
        caret = scr.cursorCol(); // the cursor waits where the command's output will continue
    }
    const last_min = if (caret) |c| c + 1 else 0;
    const total = term.rowCount(&scr, cols, last_min);

    // ---- keys at the You prompt ----
    const sc = &ui.con_scroll[tab_id];
    const ctrl = rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control);
    if (ui.con_sel_on and (ui.con_sel_tab != tab_id or ui.con_sel_cols != cols or scroll.len < ui.con_sel_len)) ui.con_sel_on = false;
    if (ctrl and rl.isKeyPressed(.c) and ui.con_sel_on) { // a selection is the copy target, on either tab
        const nb = term.copyRange(&scr, cols, last_min, ui.con_sel_a, ui.con_sel_b, &term_copy);
        if (nb > 0) {
            copyToClipboard(term_copy[0..nb]);
            markCopied();
        }
        ui.con_sel_on = false;
    } else if (focused and ctrl and rl.isKeyPressed(.c) and f.selRange() == null) {
        if (busy) {
            store.pushChatCmd(store_mod.mkChatCmd(.console_cancel, "you", "")); // ^C: stop the running command
        } else { // ^C at an idle prompt: the line stays in the scrollback, marked, and a fresh prompt follows
            var sb: [520]u8 = undefined;
            var pb: [600]u8 = undefined;
            var cb: [8192]u8 = undefined;
            store.consoleFreshLine(false);
            store.consoleAppend(false, term.prompt(&pb, shell, term.promptPath(&sb, shell, cwd, home, term.promptBudget(cols))));
            store.consoleAppend(false, term.colorLine(&cb, shell, f.str()));
            store.consoleAppend(false, "\x1b[90m^C\x1b[39m\n");
            f.clear();
            ui.con_comp.n = 0;
            sc.* = 0;
        }
    }
    if (focused) {
        if (ctrl and rl.isKeyPressed(.l)) { // clear the screen, as cls does
            store.consoleClear(false);
            ui.con_sel_on = false;
            sc.* = 0;
        }
        conHistBrowse();
        if (rl.isKeyPressed(.tab)) conComplete(f, cwd, shell, home, rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift));
        const enter = rl.isKeyPressed(.enter) or rl.isKeyPressed(.kp_enter);
        if (enter and !busy) {
            const line = f.str();
            if (line.len > 0) conHistPush(line);
            store.pushChatCmd(store_mod.mkChatCmd(.console_run, "you", line)); // an empty line prints a fresh prompt
            f.clear();
            ui.con_comp.n = 0;
            ui.con_sel_on = false;
            sc.* = 0;
        }
        // typing brings the prompt back into view, as in any terminal
        if (f.len != ui.con_seen_len or f.cur != ui.con_seen_cur) sc.* = 0;
        ui.con_seen_len = f.len;
        ui.con_seen_cur = f.cur;
        const page: f32 = @floatFromInt(@max(1, vis_rows - 1));
        if (rl.isKeyPressed(.page_up) or rl.isKeyPressedRepeat(.page_up)) sc.* += page;
        if (rl.isKeyPressed(.page_down) or rl.isKeyPressedRepeat(.page_down)) sc.* -= page;
    }

    // ---- scrolling: 0 = follow the tail ----
    if (t.hovering(body)) {
        const wheel = rl.getMouseWheelMove();
        if (wheel != 0) sc.* += wheel * 3;
    }
    const maxback: f32 = @floatFromInt(if (total > vis_rows) total - vis_rows else 0);
    sc.* = std.math.clamp(sc.*, 0, maxback);
    const back: usize = @intFromFloat(sc.*);
    const first: usize = if (total > vis_rows) total - vis_rows - back else 0;
    const n = term.rows(&scr, cols, last_min, first, term_rows[0..vis_rows]);

    // ---- mouse: a click focuses the prompt; a drag selects; a right-click copies, or pastes ----
    const over = t.hovering(inner) and ui.open_dd == .none;
    if (over) t.wantCursor(.ibeam);
    const mp = rl.getMousePosition();
    const hit = term.Pos{
        .row = first + @as(usize, @intFromFloat(std.math.clamp((mp.y - inner.y) / line_h, 0, @as(f32, @floatFromInt(@max(1, n) - 1))))),
        .col = @intFromFloat(std.math.clamp(@round((mp.x - inner.x) / adv), 0, @as(f32, @floatFromInt(cols)))),
    };
    if (over and rl.isMouseButtonPressed(.left)) {
        ui.focus = if (ai) .none else .con_input; // the Veil shell takes no typing
        ui.con_sel_a = hit;
        ui.con_sel_b = hit;
        ui.con_sel_on = false;
        ui.con_sel_drag = true;
        ui.con_sel_tab = tab_id;
        ui.con_sel_cols = cols;
        ui.con_sel_len = scroll.len;
    }
    if (ui.con_sel_drag) {
        if (rl.isMouseButtonDown(.left) and ui.con_sel_tab == tab_id) {
            ui.con_sel_b = hit;
            if (hit.row != ui.con_sel_a.row or hit.col != ui.con_sel_a.col) ui.con_sel_on = true;
            ui.input_active = true;
        } else ui.con_sel_drag = false;
    }
    if (over and rl.isMouseButtonPressed(.right)) {
        if (ui.con_sel_on) {
            const nb = term.copyRange(&scr, cols, last_min, ui.con_sel_a, ui.con_sel_b, &term_copy);
            if (nb > 0) {
                copyToClipboard(term_copy[0..nb]);
                markCopied();
            }
            ui.con_sel_on = false;
        } else if (!ai) { // the classic console paste: a multi-line clipboard flattens to one line, as in editField
            ui.focus = .con_input;
            pasteText(store, f);
        }
    }

    // ---- draw: selection shading, glyph runs, caret ----
    rl.beginScissorMode(@intFromFloat(body.x), @intFromFloat(body.y), @intFromFloat(body.width), @intFromFloat(body.height - gate_h));
    var run: [1024]u8 = undefined;
    for (term_rows[0..n], 0..) |row, ri| {
        const vr = first + ri;
        const y = inner.y + @as(f32, @floatFromInt(ri)) * line_h;
        if (ui.con_sel_on and ui.con_sel_tab == tab_id) termShadeRow(vr, y, ui.con_sel_a, ui.con_sel_b, cols, inner.x, adv, line_h, tc.sel);
        if (in_sel) |is| termShadeRow(vr, y, term.lastLinePos(&scr, cols, last_min, is[0]), term.lastLinePos(&scr, cols, last_min, is[1]), cols, inner.x, adv, line_h, tc.sel);
        const ln = scr.lines[row.line];
        const cells = scr.cells[ln.start + row.off .. ln.start + row.off + row.len];
        var k: usize = 0;
        while (k < cells.len) {
            const st = cells[k].st;
            var w: usize = 0;
            var blank = true;
            var j = k;
            while (j < cells.len and @as(u8, @bitCast(cells[j].st)) == @as(u8, @bitCast(st)) and w + 4 < run.len) : (j += 1) {
                const g = cells[j].bytes();
                @memcpy(run[w .. w + g.len], g);
                w += g.len;
                if (g[0] != ' ') blank = false;
            }
            if (!blank) {
                run[w] = 0;
                const x = inner.x + @as(f32, @floatFromInt(k)) * adv;
                const col = termFg(&tc, st);
                t.textStyled(run[0..w :0], x, y + text_dy, TERM_FS, col, .mono);
                if (st.bold) t.textStyled(run[0..w :0], x + 0.6, y + text_dy, TERM_FS, col, .mono);
            }
            k = j;
        }
    }
    if (caret) |cc| {
        const pos = term.lastLinePos(&scr, cols, last_min, cc);
        if (pos.row >= first and pos.row < first + n) {
            const cr = t.Rect{ .x = inner.x + @as(f32, @floatFromInt(pos.col)) * adv, .y = inner.y + @as(f32, @floatFromInt(pos.row - first)) * line_h, .width = adv, .height = line_h };
            if (focused and @mod(rl.getTime(), 1.0) < 0.6) {
                rl.drawRectangleRec(cr, tc.cursor);
                const ll = scr.lines[scr.nl - 1];
                if (cc < ll.len) { // the glyph under the block, in the background colour
                    const g = scr.cells[ll.start + cc].bytes();
                    var gb: [4]u8 = undefined;
                    @memcpy(gb[0..g.len], g);
                    gb[g.len] = 0;
                    t.textStyled(gb[0..g.len :0], cr.x, cr.y + text_dy, TERM_FS, tc.bg, .mono);
                }
            } else if (!focused) {
                rl.drawRectangleLinesEx(cr, 1, tc.dim); // an unfocused terminal shows a hollow cursor
            }
        }
    }
    // the scrollbar, only when there is somewhere to scroll
    if (total > vis_rows) {
        const track_h = inner.height;
        const thumb_h = @max(14, track_h * @as(f32, @floatFromInt(vis_rows)) / @as(f32, @floatFromInt(total)));
        const frac = @as(f32, @floatFromInt(first)) / @as(f32, @floatFromInt(total - vis_rows));
        rl.drawRectangleRec(.{ .x = body.x + body.width - 6, .y = inner.y + frac * (track_h - thumb_h), .width = 3, .height = thumb_h }, t.withAlpha(tc.dim, t.SB_IDLE_A));
    }
    rl.endScissorMode();

    // ---- corner chips: Stop while a command runs; copy-all while hovered ----
    var chip_x = body.x + body.width - 8;
    if (busy and !pending) {
        const lbl = t.z("Stop  Ctrl+C", .{});
        if (termChip(chip_x, body.y + 3, if (ai) t.z("Stop", .{}) else lbl, tc.ansi[1], tc.ansi[9])) {
            store.pushChatCmd(store_mod.mkChatCmd(.console_cancel, if (ai) "veil" else "you", ""));
        }
        chip_x -= @as(f32, @floatFromInt(t.measure(if (ai) t.z("Stop", .{}) else lbl, 11) + 14));
    }
    if (scroll.len > 0 and t.hovering(body) and !ui.con_sel_drag) {
        const copied = copyIsFresh();
        if (termChip(chip_x, body.y + 3, if (copied) t.z("copied", .{}) else t.z("copy all", .{}), tc.dim, tc.cursor)) {
            var whole = scr;
            whole.nl = out_lines;
            const nb = term.plainText(&whole, &term_copy);
            if (nb > 0) {
                copyToClipboard(term_copy[0..nb]);
                markCopied();
            }
        }
    }

    // ---- the Veil approval gate: the command the veil wants to run, and the user's three answers ----
    if (pending) {
        const gy = body.y + body.height - gate_h;
        rl.drawRectangleRec(.{ .x = body.x, .y = gy, .width = body.width, .height = 1 }, tc.dim);
        t.textMono(t.z("Agent Garrett wants to run a command:", .{}), @intFromFloat(body.x + 8), @intFromFloat(gy + 5), 11, tc.ansi[3]);
        t.textMonoClip(pcmd[0..pn], @intFromFloat(body.x + 8), @intFromFloat(gy + 21), 12, tc.ansi[15], @intFromFloat(body.width - 16));
        const bh: f32 = 28;
        const by = gy + gate_h - bh - 6;
        const bw = (body.width - 24) / 3;
        if (t.buttonSolid(.{ .x = body.x + 6, .y = by, .width = bw, .height = bh }, t.z("Approve", .{}), t.green, true)) store.pushChatCmd(store_mod.mkChatCmd(.console_approve, "once", ""));
        if (t.button(.{ .x = body.x + 12 + bw, .y = by, .width = bw, .height = bh }, t.z("Always", .{}), t.blue, true)) store.pushChatCmd(store_mod.mkChatCmd(.console_approve, "always", ""));
        if (t.button(.{ .x = body.x + 18 + bw * 2, .y = by, .width = bw, .height = bh }, t.z("Deny", .{}), t.red, true)) store.pushChatCmd(store_mod.mkChatCmd(.console_deny, "veil", ""));
    }
}

/// Tab / Shift+Tab at the You prompt: complete the path under the caret against the shell's directory and
/// cycle through every match on repeated presses, in the shell's own style (term.completionText: PowerShell's
/// `.\` and single quotes, cmd's double quotes, the POSIX shells' backslash escapes and `/`). Windows shells
/// match and sort ignoring case; POSIX shells match case exactly and hide dot files until the word starts `.`.
fn conComplete(f: *Ui.Field, cwd: []const u8, shell: term.Shell, home: []const u8, backward: bool) void {
    const cc = &ui.con_comp;
    const io = ui_io orelse return;
    ui.input_active = true;
    if (cc.n > 0 and std.mem.eql(u8, f.str(), cc.shown[0..cc.shown_len])) {
        cc.i = if (backward) (cc.i + cc.n - 1) % cc.n else (cc.i + 1) % cc.n; // the next match, same word
    } else {
        cc.n = 0;
        const line = f.str();
        const word = term.completionWord(line, f.cur, shell);
        var wb: [600]u8 = undefined;
        const sd = term.splitDir(term.wordPath(&wb, shell, word), shell);
        if (word.start > cc.head.len or line.len - f.cur > cc.tail.len or sd.dir.len > cc.dir.len) return;
        // the directory to list: the word's own directory part (`~` is home), resolved against the shell's
        var pb: [1024]u8 = undefined;
        const dirp = term.completionDir(&pb, shell, cwd, sd.dir, home);
        if (sd.dir.len > 0 and dirp.len == 0) return;
        var d = std.Io.Dir.cwd().openDir(io, if (dirp.len == 0) "." else dirp, .{ .iterate = true }) catch return;
        defer d.close(io);
        var it = d.iterate();
        while (cc.n < cc.names.len) {
            const e = (it.next(io) catch break) orelse break;
            if (e.name.len > cc.names[0].len or !term.prefixMatch(e.name, sd.name, shell)) continue;
            @memcpy(cc.names[cc.n][0..e.name.len], e.name);
            cc.name_len[cc.n] = @intCast(e.name.len);
            cc.is_dir[cc.n] = e.kind == .directory;
            cc.n += 1;
        }
        if (cc.n == 0) return;
        // insertion sort (directory order is the filesystem's, not the reader's): ignoring case on Windows,
        // byte order in a POSIX shell, as `ls` in the C locale lists
        var a: usize = 1;
        while (a < cc.n) : (a += 1) {
            var b = a;
            while (b > 0 and nameLess(shell, cc.names[b][0..cc.name_len[b]], cc.names[b - 1][0..cc.name_len[b - 1]])) : (b -= 1) {
                std.mem.swap([128]u8, &cc.names[b], &cc.names[b - 1]);
                std.mem.swap(u8, &cc.name_len[b], &cc.name_len[b - 1]);
                std.mem.swap(bool, &cc.is_dir[b], &cc.is_dir[b - 1]);
            }
        }
        @memcpy(cc.head[0..word.start], line[0..word.start]);
        cc.head_len = word.start;
        cc.tail_len = line.len - f.cur;
        @memcpy(cc.tail[0..cc.tail_len], line[f.cur..]);
        @memcpy(cc.dir[0..sd.dir.len], sd.dir);
        cc.dir_len = sd.dir.len;
        cc.quote = word.quote;
        cc.i = if (backward) cc.n - 1 else 0;
    }
    var cb: [600]u8 = undefined;
    const comp = term.completionText(&cb, shell, cc.dir[0..cc.dir_len], cc.names[cc.i][0..cc.name_len[cc.i]], cc.is_dir[cc.i], cc.quote);
    if (cc.head_len + comp.len + cc.tail_len > cc.shown.len) return;
    var w: usize = 0;
    for ([_][]const u8{ cc.head[0..cc.head_len], comp, cc.tail[0..cc.tail_len] }) |part| {
        @memcpy(cc.shown[w .. w + part.len], part);
        w += part.len;
    }
    cc.shown_len = w;
    setField(f, cc.shown[0..w]);
    f.cur = cc.head_len + comp.len; // the caret lands after the completed word, before whatever followed it
}

fn nameLess(shell: term.Shell, a: []const u8, b: []const u8) bool {
    return if (shell.isPosix()) std.mem.lessThan(u8, a, b) else std.ascii.lessThanIgnoreCase(a, b);
}

/// Compose the streaming display: reasoning as a `> ` blockquote, a blank line, then the answer. Matches how
/// a finished veil message is stored (Chat.appendVeil), so the live view and the settled view agree. When a
/// turn streams a tool call, detect the prefix live and return a compact one-line placeholder ("writing
/// snake.html…") — otherwise the raw escaped `TOOL: write_file {…}` dumps a wall of JSON until the turn
/// settles. Returns null if not a tool call.
fn streamToolLabel(content: []const u8, buf: []u8) ?[]const u8 {
    const c = std.mem.trimStart(u8, content, " \r\n\t");
    var name: []const u8 = "";
    if (std.mem.startsWith(u8, c, "TOOL:")) {
        const rest = std.mem.trimStart(u8, c[5..], " ");
        var i: usize = 0;
        while (i < rest.len and (std.ascii.isAlphanumeric(rest[i]) or rest[i] == '_')) i += 1;
        name = rest[0..i];
    } else if (std.mem.startsWith(u8, c, "<tool:")) {
        const rest = c[6..];
        name = rest[0 .. std.mem.indexOfScalar(u8, rest, '>') orelse rest.len];
    } else return null;
    if (name.len == 0) return null;
    // pull "path":"…" out of the (still-streaming) args for a friendlier label; empty until it arrives
    var path: []const u8 = "";
    if (std.mem.indexOf(u8, c, "\"path\"")) |at| {
        const after = c[at + 6 ..];
        if (std.mem.indexOfScalar(u8, after, ':')) |colon| {
            const v = std.mem.trimStart(u8, after[colon + 1 ..], " ");
            if (v.len > 1 and v[0] == '"') path = v[1 .. std.mem.indexOfScalarPos(u8, v, 1, '"') orelse v.len];
        }
    }
    const verb: []const u8 = if (std.mem.eql(u8, name, "write_file")) "writing" else if (std.mem.eql(u8, name, "edit_file")) "editing" else if (std.mem.eql(u8, name, "read_file")) "reading" else if (std.mem.eql(u8, name, "run_tests")) "running tests" else if (std.mem.eql(u8, name, "run_python")) "running" else "calling";
    const target = if (path.len > 0) path else name;
    return std.fmt.bufPrint(buf, "{s} {s}...", .{ verb, target }) catch null;
}

/// Append `text` line-by-line as a `> ` blockquote (the thinking style). Returns the new write offset.
/// A line that doesn't fit is partially emitted with a trailing ellipsis (never silently dropped).
fn quoteInto(buf: []u8, at: usize, text: []const u8) usize {
    var w = at;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const ln = std.mem.trim(u8, line, " \r\t");
        if (ln.len == 0) continue;
        if (w + ln.len + 3 > buf.len) {
            if (buf.len - w > 16) { // room for "> " + a meaningful head + "…\n" (… is 3 bytes)
                buf[w] = '>';
                buf[w + 1] = ' ';
                w += 2;
                const take = buf.len - w - 4;
                @memcpy(buf[w .. w + take], ln[0..take]);
                w += take;
                @memcpy(buf[w .. w + 3], "…");
                w += 3;
                buf[w] = '\n';
                w += 1;
            }
            break;
        }
        buf[w] = '>';
        buf[w + 1] = ' ';
        w += 2;
        @memcpy(buf[w .. w + ln.len], ln);
        w += ln.len;
        buf[w] = '\n';
        w += 1;
    }
    return w;
}

/// SMOOTH REVEAL, PACED BY LATENCY. The in-flight reply arrives in chunks - a poll batch, a provider's ten-token
/// delta - and a chunk painted the moment it lands reads as chunk, pause, chunk whenever chunks are sparse (a slow
/// model: ten tokens every 0.7 s). So the view shows a growing prefix that advances at the pace the text is
/// ARRIVING: bytes per chunk over seconds per chunk, both exponential averages of the last few arrivals. Steady
/// state, a chunk types out over the interval until the next one lands (a touch longer, so the flow is unbroken),
/// which puts the view about one chunk behind the wire - a fifth of a second on a brisk model, under a second on a
/// slow one. A burst (several chunks in one poll) drains within one interval; a long silence (a tool call, a
/// thinking model) is a pause, not a cadence, and is not averaged in; a backlog never takes longer than MAX_S to
/// appear whatever the cadence says; the first chunk of a turn, with no cadence known yet, shows briskly. Pure:
/// fed the buffer's length and the clock, it says how many bytes to paint. Resets with the buffer between turns.
const Reveal = struct {
    shown: f64 = 0, // bytes revealed (fractional: a sub-byte per frame still accumulates)
    last_len: usize = 0, // the buffer's length at the last frame (growth = an arrival)
    last_t: f64 = -1, // when the last arrival landed (-1 = none this turn)
    gap: f64 = 0, // EMA of seconds between arrivals (0 = fewer than two seen)
    chunk: f64 = 0, // EMA of bytes per arrival

    const EMA: f64 = 0.35; // weight of the newest arrival: a cadence that changes is followed within a few chunks
    const MAX_GAP_S: f64 = 2.5; // a silence past this is a pause, not a cadence
    const MAX_S: f64 = 1.0; // a backlog never takes longer than this to drain
    const SLACK: f64 = 1.15; // drain a chunk over slightly MORE than the interval, so the next lands mid-flow
    const FIRST_S: f64 = 0.08; // before a cadence is known: a batch drains over the poll interval, as it used to
    const FIRST_BPS: f64 = 400.0; // ...and never slower than this

    /// How many bytes of a buffer `len` long to paint at wall time `now` (seconds), `dt` seconds after the last
    /// frame. Every frame, whether or not anything arrived.
    fn advance(r: *Reveal, len: usize, now: f64, dt_raw: f64) usize {
        if (len == 0) { // committed, cleared: the next turn starts over
            r.* = .{};
            return 0;
        }
        if (len < r.last_len) { // shrank but not gone (live reasoning committed out of it, a conversation switch):
            r.last_len = len; // keep the cadence, never re-type what is already on screen
            const len_now: f64 = @floatFromInt(len);
            if (r.shown > len_now) r.shown = len_now;
        }
        if (len > r.last_len) { // an arrival: measure it
            const grew: f64 = @floatFromInt(len - r.last_len);
            if (r.last_t >= 0) {
                const g = now - r.last_t;
                if (g > 0 and g <= MAX_GAP_S) r.gap = if (r.gap == 0) g else r.gap + (g - r.gap) * EMA;
            }
            r.chunk = if (r.chunk == 0) grew else r.chunk + (grew - r.chunk) * EMA;
            r.last_t = now;
            r.last_len = len;
        }
        const len_f: f64 = @floatFromInt(len);
        if (r.shown >= len_f) {
            r.shown = len_f;
            return len;
        }
        const dt = @min(@max(dt_raw, 0), 0.1); // guard a first-frame / hitch spike
        const backlog = len_f - r.shown;
        // the window one chunk is spread over: the measured interval (with slack), capped; the poll interval
        // until a cadence is known
        const window: f64 = if (r.gap > 0) @min(r.gap * SLACK, MAX_S) else FIRST_S;
        const pace: f64 = if (r.gap > 0) @max(r.chunk, 1) / window else FIRST_BPS;
        // the arrival pace - or faster when more than a chunk is waiting (a burst), so it drains within one window
        const rate = @max(pace, backlog / window);
        r.shown = @min(len_f, r.shown + rate * dt);
        return @intFromFloat(r.shown);
    }
};

test "the reveal paces itself to the arrival cadence: a sparse stream types continuously, a brisk one keeps up, a pause never becomes a crawl" {
    const fps: f64 = 60;
    const dt = 1.0 / fps;
    // tonight's shape: 30-byte chunks every 0.7 s. Painted at once, the view would idle ~70% of the time; paced,
    // it is still typing when the next chunk lands and never more than two chunks behind the wire.
    {
        var r: Reveal = .{};
        var len: usize = 0;
        var clock: f64 = 0;
        var next: f64 = 0;
        var frames: u32 = 0;
        var caught_up: u32 = 0;
        var max_lag: usize = 0;
        while (clock < 14.0) : (clock += dt) {
            if (clock >= next) {
                len += 30;
                next += 0.7;
            }
            const s = r.advance(len, clock, dt);
            if (clock > 2.0) { // past the two arrivals it takes to learn the cadence
                frames += 1;
                if (s >= len) caught_up += 1;
                max_lag = @max(max_lag, len - s);
            }
        }
        try std.testing.expect(caught_up * 4 < frames); // waiting with nothing to show on under a quarter of the frames
        try std.testing.expect(max_lag <= 60);
        // the measured cadence is the real one, within a frame
        try std.testing.expect(r.gap > 0.65 and r.gap < 0.75);
        try std.testing.expect(r.chunk > 29 and r.chunk < 31);
    }
    // a brisk model: 8-byte deltas every 40 ms. The view stays within a few chunks of the wire.
    {
        var r: Reveal = .{};
        var len: usize = 0;
        var clock: f64 = 0;
        var next: f64 = 0;
        var max_lag: usize = 0;
        while (clock < 4.0) : (clock += dt) {
            if (clock >= next) {
                len += 8;
                next += 0.04;
            }
            const s = r.advance(len, clock, dt);
            if (clock > 1.0) max_lag = @max(max_lag, len - s);
        }
        try std.testing.expect(max_lag <= 24);
    }
    // a pause: a 10 s silence (a tool call) between two chunks is not a cadence. The chunk after it is painted
    // within MAX_S, not crawled out over ten seconds.
    {
        var r: Reveal = .{};
        var clock: f64 = 0;
        _ = r.advance(30, clock, dt);
        clock += 0.7;
        _ = r.advance(60, clock, dt);
        var s: usize = 0;
        while (s < 60) : (clock += dt) s = r.advance(60, clock, dt);
        clock += 10.0;
        _ = r.advance(90, clock, dt);
        const at0 = clock;
        s = 0;
        while (s < 90 and clock - at0 < 5.0) : (clock += dt) s = r.advance(90, clock, dt);
        try std.testing.expect(clock - at0 <= Reveal.MAX_S + dt * 2);
        try std.testing.expect(r.gap > 0.65 and r.gap < 0.75); // the silence left the cadence alone
    }
    // the first chunk of a turn, with no cadence known, is on screen within a tenth of a second; a buffer that
    // shrinks (a commit, a new turn) starts the pacer over
    {
        var r: Reveal = .{};
        var clock: f64 = 0;
        var s: usize = 0;
        while (s < 40 and clock < 1.0) : (clock += dt) s = r.advance(40, clock, dt);
        try std.testing.expect(clock <= 0.12);
        // shrunk but not gone (reasoning committed out of the live view): what is there stays painted, the
        // cadence is kept; emptied: everything starts over
        clock += 0.7;
        _ = r.advance(70, clock, dt);
        const kept_chunk = r.chunk;
        try std.testing.expect(kept_chunk > 0 and r.gap > 0);
        try std.testing.expectEqual(@as(usize, 25), r.advance(25, clock + dt, dt));
        try std.testing.expect(r.chunk == kept_chunk and r.gap > 0);
        try std.testing.expectEqual(@as(usize, 0), r.advance(0, clock, dt));
        try std.testing.expectEqual(@as(usize, 0), r.last_len);
        try std.testing.expect(r.chunk == 0 and r.gap == 0 and r.last_t < 0);
    }
}

// ---- RSVP in the chat (rsvp.zig) ------------------------------------------------------------------------
// With the chat's RSVP box ticked, a reply types out at the reader's speed instead of at the pace it arrives,
// and the word just finished is drawn larger with its anchor letter in red while the next one is typed. A
// model finishes a reply long before a reader does, so the typing carries on in the committed message until
// the reader has caught up; a newer reply takes over from one the reader had not finished. The replay chip
// on a reply or an open reasoning block types that row again from its start.

/// What renderMsg is drawing for RSVP: nothing special, a text whose last token may still be in the middle of
/// being typed, or one whose last word is finished. Set only around the draw call for the row being typed.
const RvDraw = enum { off, live, whole };
/// Which word of the line renderInline is laying out is the anchored one: none, its last, or the one before
/// its last (the last is still being typed). Set by renderMsg around that one line.
const RvMark = enum { none, last, before_last };
var rv_draw: RvDraw = .off;
var rv_mark: RvMark = .none;

fn rsvpOn() bool {
    return ui.rv_conv_key != 0;
}

/// RSVP is off (or has to start over): nothing is being typed out, every row shows whole.
fn rsvpOff() void {
    ui.rv_conv_key = 0;
    ui.rv_uid = 0;
    ui.rv_manual = false;
    ui.rv_stream = false;
    ui.rv_live.reset();
    ui.rv_play.reset();
    ui.rv_typed = 0;
    ui.rv_tail_len = 0;
    ui.rv_typed_t = -1e9;
    ui.rv_live_t = -1e9;
}

/// RSVP, once a frame while its box is ticked: which text the reading-speed pacers are typing and how much of
/// it is on screen. Returns the bytes of the live reply `inflight` to show (`arrival` is what the arrival
/// pacer would show, `answer_at` where the answer begins in it); a committed row being typed out is in
/// ui.rv_uid and ui.rv_show. `turn_live`: a turn is running in this conversation.
fn rsvpFrame(inflight: []const u8, answer_at: usize, arrival: usize, msgs: []const store_mod.ChatMsg, active: []const u8, turn_live: bool, wpm: u16) usize {
    const now = rl.getTime();
    const dt: f64 = rl.getFrameTime();
    var conv: u64 = 0xcbf29ce484222325;
    for (active) |c| conv = (conv ^ c) *% 0x100000001b3;
    if (conv == 0) conv = 1;
    var hi: u32 = 0;
    for (msgs) |*m| hi = @max(hi, m.uid);
    const fresh = ui.rv_conv_key == 0; // the box was just ticked
    if (conv != ui.rv_conv_key) {
        // another conversation, or RSVP just switched on: nothing already on screen is a new reply
        rsvpOff();
        ui.rv_conv_key = conv;
        ui.rv_conv_t = now;
        ui.rv_seen_uid = hi;
    }
    if (turn_live or inflight.len > 0) ui.rv_live_t = now;

    var shown: usize = 0;
    if (inflight.len > 0) {
        if (!ui.rv_stream) {
            // A new live reply. One that was already on screen when the box was ticked carries on from there.
            ui.rv_stream = true;
            ui.rv_live.reset();
            if (fresh) ui.rv_live.pos = @min(arrival, inflight.len);
            ui.rv_at = answer_at;
            // the reply the reader had not finished gives way to the new one; a replay they asked for stays
            if (ui.rv_uid != 0 and !ui.rv_manual) ui.rv_uid = 0;
        }
        if (answer_at != ui.rv_at) {
            // The answer moved inside the live text (the reasoning quoted above it grew, or was committed out
            // of it). A reader already in the answer keeps their place in it; one still in reasoning that has
            // left starts at the answer.
            if (ui.rv_live.pos > ui.rv_at) {
                ui.rv_live.pos = answer_at + (ui.rv_live.pos - ui.rv_at);
            } else if (answer_at < ui.rv_at) {
                ui.rv_live.pos = @min(ui.rv_live.pos, answer_at);
            }
            ui.rv_at = answer_at;
        }
        shown = ui.rv_live.advance(inflight, wpm, dt, false);
        // what of the ANSWER is on screen, for the hand-over when it is committed as a message
        ui.rv_typed = if (shown > answer_at) shown - answer_at else 0;
        if (ui.rv_typed > 0) {
            const n = @min(ui.rv_typed, ui.rv_tail.len);
            @memcpy(ui.rv_tail[0..n], inflight[shown - n .. shown]);
            ui.rv_tail_len = n;
            ui.rv_typed_t = now;
        }
        if (shown < inflight.len or ui.rv_live.hold > 0) ui.input_active = true; // keep the frame rate up while it types
    } else if (ui.rv_stream) {
        ui.rv_stream = false; // the live reply was committed, or dropped
        ui.rv_live.reset();
    }

    // New rows. A reply that lands while a turn is running is typed out: from where the live view had got to
    // when it is that reply, from its start otherwise. Rows that load with a conversation are history.
    if (hi > ui.rv_seen_uid) {
        var newest: ?*const store_mod.ChatMsg = null;
        var user_new = false;
        for (msgs) |*m| {
            if (m.uid <= ui.rv_seen_uid) continue;
            if (m.role == .user) user_new = true;
            if (m.role != .veil or m.text_len == 0 or toolName(m.textStr()) != null) continue;
            if (newest == null or m.uid > newest.?.uid) newest = m;
        }
        ui.rv_seen_uid = hi;
        if (user_new and !ui.rv_manual) ui.rv_uid = 0; // the reader has moved on
        if (newest) |m| {
            const settled = now - ui.rv_conv_t > 0.75;
            const replaying = ui.rv_uid != 0 and ui.rv_manual;
            if (settled and now - ui.rv_live_t < 1.5 and !replaying) {
                ui.rv_uid = m.uid;
                ui.rv_manual = false;
                ui.rv_play.reset();
                if (now - ui.rv_typed_t < 1.5) ui.rv_play.pos = rsvp.carryOn(m.textStr(), ui.rv_typed, ui.rv_tail[0..ui.rv_tail_len]);
                ui.rv_show = ui.rv_play.pos;
                ui.rv_h_len = std.math.maxInt(usize);
            }
            ui.rv_typed = 0;
            ui.rv_tail_len = 0;
        }
    }

    // the committed row being typed out
    if (ui.rv_uid != 0) {
        var row: ?*const store_mod.ChatMsg = null;
        for (msgs) |*m| {
            if (m.uid == ui.rv_uid) {
                row = m;
                break;
            }
        }
        if (row) |m| {
            const text = m.textStr();
            var n = ui.rv_play.advance(text, wpm, dt, true);
            if (ui.rv_play.done(text.len)) {
                ui.rv_uid = 0;
                ui.rv_manual = false;
            } else {
                while (n > 0 and n < text.len and (text[n] & 0xC0) == 0x80) n -= 1; // never cut a glyph in two
                ui.rv_show = n;
                ui.input_active = true;
            }
        } else {
            ui.rv_uid = 0; // the row is gone (evicted, another conversation)
            ui.rv_manual = false;
        }
    }
    return shown;
}

/// The RSVP replay chip, beside a row's copy chip: types the row out again from its start at the reading
/// speed. While that runs it reads "stop", which shows the whole row again.
fn replayChip(x: f32, y: f32, running: bool) bool {
    const r = t.Rect{ .x = x, .y = y, .width = 46, .height = 17 };
    const hot = t.hovering(r);
    t.text(if (running) t.z("stop", .{}) else t.z("replay", .{}), @intFromFloat(x + (if (running) @as(f32, 10) else 4)), @intFromFloat(y + 2), 11, if (hot) t.fg else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// The chat's RSVP controls, at the right end of the title row: the checkbox and, while it is ticked, the
/// reading speed in words a minute with a step down and a step up (the wheel over it steps too). Returns the
/// width they took from the title.
fn drawRsvpControls(store: *Store, row: t.Rect) f32 {
    store.lock();
    const on = store.settings.chat_rsvp;
    const wpm = store.settings.chat_rsvp_wpm;
    store.unlock();
    const cb_w: f32 = 34 + @as(f32, @floatFromInt(t.measure("RSVP", 13)));
    if (row.width < cb_w + 120) return 0; // no room beside a title
    var new_on = on;
    var new_wpm: i64 = wpm;
    var x = row.x + row.width - 8 - cb_w;
    const cb = t.Rect{ .x = x, .y = row.y + 2, .width = cb_w, .height = row.height - 4 };
    if (t.checkbox(cb, "RSVP", on)) new_on = !on;
    if (t.hovering(cb)) t.tip(cb, "Rapid Serial Visual Presentation. Replies type out at your reading speed, and the word just finished is drawn larger with one letter marked for the eye to rest on.");
    if (on and row.width >= cb_w + 120 + 150) {
        const bw: f32 = 22;
        const bh: f32 = @min(22, row.height - 6);
        const by = row.y + (row.height - bh) / 2;
        const num_w: f32 = @floatFromInt(t.measure("900 wpm", 12));
        x -= 12 + bw;
        const plus = t.Rect{ .x = x, .y = by, .width = bw, .height = bh };
        x -= 4 + num_w;
        const num = t.Rect{ .x = x, .y = row.y + 2, .width = num_w, .height = row.height - 4 };
        x -= 4 + bw;
        const minus = t.Rect{ .x = x, .y = by, .width = bw, .height = bh };
        if (t.buttonGhost(minus, "-", t.blue, wpm > rsvp.WPM_MIN)) new_wpm -= rsvp.WPM_STEP;
        if (t.buttonGhost(plus, "+", t.blue, wpm < rsvp.WPM_MAX)) new_wpm += rsvp.WPM_STEP;
        const txt = t.z("{d} wpm", .{wpm});
        const tw: f32 = @floatFromInt(t.measure(txt, 12));
        t.text(txt, @intFromFloat(num.x + (num_w - tw) / 2), @intFromFloat(row.y + (row.height - t.textH(12)) / 2), 12, t.fg_dim);
        const all = t.Rect{ .x = minus.x, .y = row.y, .width = plus.x + bw - minus.x, .height = row.height };
        if (t.hovering(all)) {
            const wheel = rl.getMouseWheelMove();
            if (wheel > 0) new_wpm += rsvp.WPM_STEP;
            if (wheel < 0) new_wpm -= rsvp.WPM_STEP;
            if (t.hovering(num)) t.tip(num, "Reading speed, in words a minute.");
        }
    }
    const set_wpm = rsvp.clampWpm(new_wpm);
    if (new_on != on or set_wpm != wpm) {
        store.lock();
        store.settings.chat_rsvp = new_on;
        store.settings.chat_rsvp_wpm = set_wpm;
        store.unlock();
        store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", "")); // persist it with the chat settings
    }
    return row.x + row.width - x + 10;
}

fn buildInflight(buf: []u8, reasoning: []const u8, content: []const u8, draft: bool, answer_at: *usize) []const u8 {
    var w: usize = 0;
    if (reasoning.len > 0) {
        w = quoteInto(buf, w, reasoning);
        if (w + 1 < buf.len) {
            buf[w] = '\n';
            w += 1;
        }
    }
    // If the reply is streaming a tool call, show a compact "writing <file>…" line instead of the raw escaped
    // JSON body (which is a wall of text until the turn settles and collapses to a chip).
    var tbuf: [160]u8 = undefined;
    const tool_label = streamToolLabel(content, &tbuf);
    const shown = tool_label orelse content;
    if (draft and shown.len > 0) {
        // PRE-FINAL draft: render it as thinking (quoted, under a drafting header), never as answer body —
        // a self-check pass will revise it, and only the final committed message should read as the reply.
        w = quoteInto(buf, w, "— drafting —");
        w = quoteInto(buf, w, shown);
        answer_at.* = w; // none of a draft is the answer
        return buf[0..w];
    }
    const cn = @min(shown.len, buf.len - w);
    // the answer starts here; a tool call's one-line placeholder is not one
    answer_at.* = if (tool_label == null) w else w + cn;
    @memcpy(buf[w .. w + cn], shown[0..cn]);
    w += cn;
    return buf[0..w];
}

test "the live reply reports where its answer begins: after quoted reasoning, and nowhere in a draft" {
    var buf: [512]u8 = undefined;
    var at: usize = 99;
    // no reasoning: the answer is the whole text
    var out = buildInflight(&buf, "", "The answer.", false, &at);
    try std.testing.expectEqual(@as(usize, 0), at);
    try std.testing.expectEqualStrings("The answer.", out);
    // reasoning is quoted above it; the answer is what follows
    out = buildInflight(&buf, "thinking it over", "The answer.", false, &at);
    try std.testing.expect(at > 0 and at < out.len);
    try std.testing.expectEqualStrings("The answer.", out[at..]);
    try std.testing.expect(std.mem.indexOf(u8, out[0..at], "thinking it over") != null);
    // reasoning alone: nothing of the answer yet
    out = buildInflight(&buf, "thinking it over", "", false, &at);
    try std.testing.expectEqual(out.len, at);
    // a draft is shown as thinking: none of it is the answer
    out = buildInflight(&buf, "", "A first try.", true, &at);
    try std.testing.expectEqual(out.len, at);
    try std.testing.expect(out.len > 0);
}

fn setChatPaneOpen(store: *Store, left: bool, open: bool) void {
    store.lock();
    if (left) store.settings.chat_left_open = open else store.settings.chat_right_open = open;
    store.unlock();
    if (open) ui.prefer_right_pane = !left;
    store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", "")); // persist the pane state
}

// ---- conversation rail: date organisation -------------------------------------------------------------------
// The rail groups conversations under Today / Yesterday / This week / Earlier and stamps every row with a
// relative time. THE TIERS AND THE RULES ARE THE WEB CLIENT'S (web/public/app.js convGroup + fmtWhen), on
// purpose: the same account looking at the same chats in either UI has to see the same grouping, or the two
// read as two products. ConvRow.mtime_s used to be a sort key and nothing else — the list was sorted by date
// and showed no date anywhere, which is exactly the half of "chats do not organize themselves by date" the
// desk was still guilty of.

const localOffsetSecs = @import("host_clock").localOffsetSecs;

const ConvTier = enum(u8) { today, yesterday, week, earlier };

/// The heading a conversation belongs under. `tz` is localOffsetSecs(); `now_s` the poller's epoch clock.
/// Deliberately the same three distinctions fmtConvWhen draws (today / inside the last week / older) so a
/// row's own stamp can never contradict the heading above it — "Yesterday" is only that tier's first day given
/// a name of its own, because "Wed" sitting directly under "This week" tells a reader nothing new.
fn convTier(mtime_s: i64, now_s: i64, tz: i64) ConvTier {
    if (mtime_s <= 0) return .earlier; // no timestamp is not "now" — the web says Earlier here too
    const day = @divFloor(mtime_s + tz, 86400);
    const today = @divFloor(now_s + tz, 86400);
    if (day >= today) return .today; // >= not ==: a file mtime a few seconds ahead of the poller's clock is today
    if (day == today - 1) return .yesterday;
    // The last-week test is the web's: a rolling 7x24h window, NOT seven calendar days.
    if (now_s - mtime_s < 7 * 86400) return .week;
    return .earlier;
}

fn convTierLabel(tier: ConvTier) [:0]const u8 {
    return switch (tier) {
        .today => t.z("Today", .{}),
        .yesterday => t.z("Yesterday", .{}),
        .week => t.z("This week", .{}),
        .earlier => t.z("Earlier", .{}),
    };
}

/// A row's own stamp: "15:04" today, "Wed" inside the last week, "Jul 12" beyond it — the web's fmtWhen, in the
/// desk's 24-hour convention (every other clock this client prints is 24-hour). Empty when there is no
/// timestamp at all, so a row without one shows nothing rather than a fake date.
fn fmtConvWhen(mtime_s: i64, now_s: i64, tz: i64, buf: []u8) []const u8 {
    if (mtime_s <= 0) return "";
    const local = mtime_s + tz;
    const day = @divFloor(local, 86400);
    if (day >= @divFloor(now_s + tz, 86400)) {
        // @divFloor keeps the second-of-day in [0, 86400) even for a negative `local`, so these casts are safe.
        // They are also REQUIRED: "{d:0>2}" on a SIGNED integer renders a sign into the pad ("+8:+0"), so the
        // clock has to be handed over unsigned.
        const sod = local - day * 86400;
        const hh: u32 = @intCast(@divTrunc(sod, 3600));
        const mm: u32 = @intCast(@divTrunc(@mod(sod, 3600), 60));
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ hh, mm }) catch "";
    }
    if (now_s - mtime_s < 7 * 86400) {
        // epoch day 0 (1970-01-01) was a Thursday, so +4 lands Sunday at index 0
        const wd = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        return wd[@intCast(@mod(day + 4, 7))];
    }
    const mons = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    if (local < 0) return ""; // EpochSeconds is unsigned — a pre-1970 stamp is corrupt, not a date
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(local) };
    const cal = es.getEpochDay().calculateYearDay().calculateMonthDay();
    return std.fmt.bufPrint(buf, "{s} {d}", .{ mons[cal.month.numeric() - 1], cal.day_index + 1 }) catch "";
}

/// The Cloudflare login button. The ORANGE is the identity, so the PLATE wears it — exactly the call
/// the web app's .cf-btn makes, which is what keeps one button across the two clients. It used to draw
/// the near-black "Deploy to Cloudflare" badge instead, brand-fixed in both palettes, and a fixed black
/// slab is a hole punched in a light theme — it read as a dead rectangle, not as a button.
/// The palette moves ONE thing: the dark scheme gets the deeper orange, because the full-strength brand
/// colour glares against a dark form. NOT t.buttonSolid — that picks the label colour from the fill's
/// luma, and this orange sits right on its threshold, so the label is stated here instead of computed.
fn cfBrandButton(r: t.Rect, label: [:0]const u8, enabled: bool) bool {
    const dark = t.isDarkPalette();
    const base = if (dark) t.Color{ .r = 0xdb, .g = 0x73, .b = 0x14, .a = 255 } else t.Color{ .r = 0xf6, .g = 0x82, .b = 0x1f, .a = 255 };
    const lift = if (dark) t.Color{ .r = 0xf0, .g = 0x82, .b = 0x1f, .a = 255 } else t.Color{ .r = 0xff, .g = 0x94, .b = 0x36, .a = 255 };
    const hot = enabled and t.hovering(r) and ui.open_dd == .none;
    // Disabled keeps the shape but drops to a wash, the way every other disabled control here does.
    const fill = if (!enabled) t.withAlpha(base, 90) else if (hot) lift else base;
    const line = if (!enabled) t.border else t.Color{ .r = 0xc9, .g = 0x66, .b = 0x0f, .a = 255 };
    t.panelBordered(r, fill, line);
    const fs: i32 = 14;
    const tw: f32 = @floatFromInt(t.measure(label, fs));
    const on_brand = t.Color{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 255 }; // white on orange — the vendor's own pairing
    t.text(label, @intFromFloat(r.x + (r.width - tw) / 2), @intFromFloat(r.y + (r.height - @as(f32, @floatFromInt(fs))) / 2), fs, if (enabled) on_brand else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// The Cloudflare profile card, pinned to the BOTTOM of the chat left pane — its own box below the
/// chats list (it used to be a chip squeezed into the composer's role row). Disconnected it is the
/// login; connected it names the profile and jumps to Settings. Returns the height it reserved so
/// the list above shrinks around it; an unconfigured server reserves nothing — no dead affordance.
/// The line beside a MODEL dropdown. For Cloudflare Workers AI while connected it says the list is the
/// account's own, live, and how big — so thirty rows read as "yours", not as a file's guess.
fn drawModelsHint(store: *Store, p: *const @TypeOf(catalog.providers[0]), x: f32, y: f32) void {
    if (p.needs_account) {
        store.lock();
        const connected = store.cf_oauth_connected;
        const n = store.cf_model_count;
        store.unlock();
        if (connected and n > 0) {
            t.text(t.z("{d} live models plus the catalog", .{n}), @intFromFloat(x), @intFromFloat(y), 11, CF_ORANGE);
            return;
        }
    }
    t.text(t.z("models available on {s}", .{p.label}), @intFromFloat(x), @intFromFloat(y), 11, t.comment);
}

/// "2m ago" for a card that must stay one glance long.
fn agoStr(buf: []u8, secs: i64) []const u8 {
    const s = @max(secs, 0);
    if (s < 60) return "just now";
    if (s < 3600) return std.fmt.bufPrint(buf, "{d}m ago", .{@divTrunc(s, 60)}) catch "recently";
    if (s < 86400) return std.fmt.bufPrint(buf, "{d}h ago", .{@divTrunc(s, 3600)}) catch "recently";
    return std.fmt.bufPrint(buf, "{d}d ago", .{@divTrunc(s, 86400)}) catch "recently";
}

const GarrettSnap = struct {
    seen: bool = false,
    managed: bool = false,
    tools: usize = 0,
    deployed: bool = false,
    busy: bool = false,
    building: bool = false,
    ready: bool = false,
    use: bool = false,
    private: bool = false, // the server runs on its owner's own models (privateMode)
    cf: bool = false, // logged in with Cloudflare (the deployment needs it)
    url: [200]u8 = undefined,
    url_len: usize = 0,
    err: [200]u8 = undefined,
    err_len: usize = 0,

    fn read(store: *Store) GarrettSnap {
        store.lock();
        defer store.unlock();
        var g: GarrettSnap = .{ .seen = store.garrett_seen, .managed = store.garrett_managed, .tools = store.garrett_tools, .deployed = store.garrett_deployed, .busy = store.garrett_busy, .building = store.garrett_building, .ready = store.garrett_ready, .use = store.settings.use_garrett, .private = store.mode.private, .cf = store.cf_oauth_connected };
        g.url_len = @min(store.garrett_url_len, g.url.len);
        @memcpy(g.url[0..g.url_len], store.garrett_url[0..g.url_len]);
        g.err_len = @min(store.garrett_err_len, g.err.len);
        @memcpy(g.err[0..g.err_len], store.garrett_err[0..g.err_len]);
        return g;
    }
    fn urlStr(g: *const GarrettSnap) []const u8 {
        return g.url[0..g.url_len];
    }
    fn errStr(g: *const GarrettSnap) []const u8 {
        return g.err[0..g.err_len];
    }
};

fn drawGarrettOptIn(store: *Store, r: t.Rect, on: bool) bool {
    const g = GarrettSnap.read(store);
    return t.checkboxEx(r, t.z("Agent Garrett", .{}), on and g.deployed, g.deployed, "Sign in with your dashboard API key in Settings > Agent first.");
}

/// Whether the app is closed behind the Agent Garrett sign-in (garrett_setup.gate): the frame then draws
/// drawSignIn in place of every page.
fn appLocked(store: *Store) bool {
    const g = GarrettSnap.read(store);
    return garrett_setup.gate(g.deployed and g.managed, g.cf, g.private) == .sign_in;
}

/// The whole window while the app is locked: the mark, the name, and the sign-in.
fn drawSignIn(store: *Store) void {
    ui.sentinel = .{};
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const colw: f32 = @min(560, sw - 2 * t.PAD);
    const x = (sw - colw) / 2;
    var y: f32 = TITLE_H + 48;
    t.drawMark(x + 22, y + 22, 22, false);
    t.text(t.z("Agent Garrett", .{}), @intFromFloat(x + 58), @intFromFloat(y + 8), 24, t.heading());
    y += 64;
    const g = GarrettSnap.read(store);
    if (!g.seen) {
        t.text(t.z("Checking your sign-in...", .{}), @intFromFloat(x), @intFromFloat(y), 14, t.fg_dim);
        return;
    }
    y = drawBrowserSignIn(store, x, y, colw);
    if (g.err_len > 0) y = helpPara(g.errStr(), x, y, colw);
    // Signed out, Settings is not reachable, and a program the sentinel froze still waits for its owner.
    store.lock();
    const local = store.local_sentinel;
    store.unlock();
    if (local.waiting == 0) return;
    y = helpPara("The sentinel paused a program on this computer. It stays paused until you answer.", x, y + t.GAP, colw) + t.GAP;
    _ = drawSentinelCases(store, local.rows[0 .. local.n - local.settled().len], x, y, colw, .here);
}

/// The splash offers local mode too. In Settings the user is already in local mode.
fn drawBrowserSignIn(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    store.lock();
    const pending = store.garrett_login_pending;
    const private = store.private_login;
    const mode = store.mode;
    store.unlock();
    const why = modeLocked(mode);
    var y = y0;
    if (!mode.private) {
        const intro = if (why == null) "Sign in through your browser or use your own model without a Garrett account." else "Sign in to open your workspace.";
        y = helpPara(intro, x, y, colw) + t.GAP;
    }
    const label = "Sign in with Agent Garrett";
    const bh: f32 = 40;
    const bw = @min(colw, t.btnW(label, bh) + 28);
    // Enabled while pending too: a browser tab that was closed never reports back, and a second click
    // simply opens a fresh sign-in.
    if (t.buttonSolid(.{ .x = x, .y = y, .width = bw, .height = bh }, label, t.blue, true)) store.pushCmd(store_mod.mkCmd(.garrett_login, "", ""));
    y += bh + t.GAP;
    if (t.button(.{ .x = x, .y = y, .width = bw, .height = bh }, if (private.len > 0) "Restart Tor sign-in" else "Sign in with Tor Browser", t.blue, true)) {
        store.pushCmd(store_mod.mkCmd(.garrett_login, "tor", ""));
    }
    y += bh + t.GAP;
    if (private.len > 0 and pending) {
        y = helpPara("Open the link in Tor Browser. This only covers browser sign-in. The app uses your network settings.", x, y, colw) + t.GAP;
        if (t.button(.{ .x = x, .y = y, .width = bw, .height = bh }, "Copy sign-in link", t.blue, true)) {
            rl.setClipboardText(private.address[0..private.len :0]);
            store.pushNotif("Private sign-in", "Paste the link into Tor Browser on this computer.", 1);
        }
        y += bh + t.GAP;
        y = helpPara(t.z("Check that Garrett shows {s} before you connect. Copy the one-time reply, then finish here.", .{private.challenge[0..10]}), x, y, colw) + t.GAP;
        if (t.buttonSolid(.{ .x = x, .y = y, .width = bw, .height = bh }, "Finish private sign-in", t.blue, true)) {
            const reply = std.mem.trim(u8, clipboardText(), " \t\r\n");
            if (!private.accepts(reply)) {
                store.pushNotif("Private sign-in", "Copy the matching one-time reply from Garrett. Keep your keys private.", 2);
            } else if (store.tryPushCmd(store_mod.mkCmd(.garrett_finish, "", reply))) {
                rl.setClipboardText("");
            }
        }
        return y + bh + t.GAP;
    }
    if (!mode.private) {
        if (t.button(.{ .x = x, .y = y, .width = bw, .height = bh }, "Local mode", t.blue, why == null)) requestMode(store, true);
        y += bh + t.GAP;
        y = helpPara(why orelse "Choose your model or switch back in Settings > Models.", x, y, colw) + t.GAP;
        if (!pending) return y;
    }
    return helpPara(if (pending) "Waiting for the sign-in in your browser... (click again to retry)" else "Opens Agent Garrett in your browser. Nothing to copy or paste.", x, y, colw) + t.GAP;
}

/// The hosted model's public name, shown until the local server has answered with the table in use.
const GENERAL_MODEL = inference.GENERAL;

/// Private mode: model requests go where the owner of the server points them, and the model settings of the app this
/// grew from are drawn (inference.Mode, src/config/garrett_mode.zig).
fn privateMode(store: *Store) bool {
    store.lock();
    defer store.unlock();
    return store.mode.private;
}

/// The model stacks as this window shows them. A change is made here at once, the way the server will make it, and shown
/// until the server has answered for every change sent; from then on its answer is.
var route_view: inference.Routing = .{};
var route_sent: u32 = 0;
var route_rejected = false;

fn routingSnap(store: *Store) inference.Routing {
    store.lock();
    defer store.unlock();
    return if (route_sent == store.routing_done) store.routing else route_view;
}

fn changeRouting(store: *Store, after: *const inference.Routing, what: []const u8, value: []const u8) void {
    switch (store.queueRouting(store_mod.mkCmd(.garrett_routing, what, value))) {
        .queued => route_sent +%= 1,
        .replaced => {},
        .full => {
            route_rejected = true;
            store.pushNotif("Model stack unchanged", "The app is busy. Please try again.", 2);
            return;
        },
    }
    route_rejected = false;
    route_view = after.*;
    ui.input_active = true;
}

test "rapid role edits keep the newest complete table, preserve renames and leave no phantom save on a full queue" {
    const s = try std.testing.allocator.create(Store);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    const old = route_view;
    const sent = route_sent;
    const rejected = route_rejected;
    const active = ui.input_active;
    defer {
        route_view = old;
        route_sent = sent;
        route_rejected = rejected;
        ui.input_active = active;
    }
    route_sent = 0;
    var r: inference.Routing = .{ .read = true };
    setModel(s, &r, null, "first");
    setModel(s, &r, .thinking, "second");
    setModel(s, &r, .prompting, "third");
    try std.testing.expectEqual(@as(u32, 1), route_sent);
    try std.testing.expectEqualStrings("first\nsecond\nthird", s.popCmd().?.textStr());
    try std.testing.expectEqualStrings("second", routingSnap(s).chosen.get(.thinking));
    saveStack(s, &r, "Personal", "");
    saveStack(s, &r, "Work", "Personal");
    setModel(s, &r, .thinking, "fourth");
    setModel(s, &r, .thinking, "fifth");
    try std.testing.expectEqual(@as(u32, 4), route_sent);
    try std.testing.expectEqualStrings("Personal\n\nfirst\nsecond\nthird", s.popCmd().?.textStr());
    try std.testing.expectEqualStrings("Work\nPersonal\nfirst\nsecond\nthird", s.popCmd().?.textStr());
    try std.testing.expectEqualStrings("Work\nWork\nfirst\nfifth\nthird", s.popCmd().?.textStr());
    s.routing_done = route_sent;
    s.routing = r;
    while (s.tryPushCmd(store_mod.mkCmd(.refresh_now, "", ""))) {}
    setModel(s, &r, .thinking, "lost");
    try std.testing.expectEqual(route_sent, s.routing_done);
    try std.testing.expectEqualStrings("fifth", routingSnap(s).chosen.get(.thinking));
}

/// The hosted models a turn started now runs on, for a label.
fn hostedModels(store: *Store, buf: []u8) []const u8 {
    const r = routingSnap(store);
    return if (r.read) r.in_use.models(buf) else GENERAL_MODEL;
}

/// Settings > Agent, where the usage meter and the billing buttons are, read again on the way in.
fn openUsage(store: *Store) void {
    setTab(.settings);
    selectSettingsPage(agent_page);
    ui.agent_enter = false; // the meter is on the account's side, whatever waits on the other
    ui.agent_tab = .account;
    store.pushCmd(store_mod.mkCmd(.garrett_usage, "", ""));
}

fn styleName(name: []const u8) [:0]const u8 {
    return if (name.len == 0) "" else t.z("{c}{s}", .{ std.ascii.toUpper(name[0]), name[1..] });
}

/// The list the name by the Send button opens in hosted mode: the owner's stacks, the ready-made ones, and the way to
/// build one.
fn flushRouteStyles(store: *Store) void {
    var r = routingSnap(store);
    const row_h: f32 = 32;
    const named = r.count();
    // As many as fit above the button; every one of them is in Settings, where the last row leads.
    const fits: usize = @intFromFloat(@max(2, (ui.dd_rect.y - 20) / row_h));
    const rows = @min(named + 1, fits);
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const w: f32 = @max(1, @min(@max(560, ui.dd_rect.width), sw - ui.dd_rect.x - t.PAD));
    const h = row_h * @as(f32, @floatFromInt(rows)) + 8;
    const box = t.Rect{ .x = ui.dd_rect.x, .y = ui.dd_rect.y - 4 - h, .width = w, .height = h };
    t.panelBordered(box, t.bg_dark, t.blue);
    var name_w: f32 = 0;
    for (0..rows - 1) |i| name_w = @max(name_w, @as(f32, @floatFromInt(t.measure(stackAt(&r, i).label, 13))));
    var y = box.y + 4;
    for (0..rows) |i| {
        const row = t.Rect{ .x = box.x + 4, .y = y, .width = w - 8, .height = row_h };
        const hot = t.hovering(row);
        const last = i + 1 == rows;
        if (!last and stackAt(&r, i).in_use) t.panel(row, t.bg_sel) else if (hot) t.panel(row, t.bg_hl);
        const ty: i32 = @intFromFloat(y + (row_h - t.textH(13)) / 2);
        if (last) {
            t.textClip(if (r.unnamed()) "Your own mix is in use: save it as a stack in Settings" else "Change these in Settings", @intFromFloat(row.x + 12), ty, 13, t.fg_dim, @intFromFloat(@max(1, row.width - 24)));
        } else {
            const at = stackAt(&r, i);
            var b: [160]u8 = undefined;
            t.text(at.label, @intFromFloat(row.x + 12), ty, 13, t.fg);
            const what = at.style.table.describe(&b);
            t.textClip(if (r.offers(&at.style.table)) what else t.z("{s} (not offered right now)", .{what}), @intFromFloat(row.x + 28 + name_w), ty + 1, 11, t.comment, @intFromFloat(@max(1, row.width - 40 - name_w)));
        }
        if (hot) t.wantCursor(.pointing_hand);
        if (hot and rl.isMouseButtonPressed(.left)) {
            ui.open_dd = .none;
            if (last) {
                setTab(.settings);
                selectSettingsPage(1);
            } else useStack(store, &r, i);
            return;
        }
        y += row_h;
    }
    if (rl.isMouseButtonPressed(.left) and !t.hovering(box) and !t.hovering(ui.dd_rect)) ui.open_dd = .none;
}

/// One stack as the lists show it: the ready-made ones first, then the owner's own.
const StackAt = struct { style: *const inference.Routing.Style, label: [:0]const u8, own: bool, in_use: bool };

fn stackAt(r: *const inference.Routing, i: usize) StackAt {
    const s = r.at(i);
    const own = i >= r.n_styles;
    return .{ .style = s, .label = if (own) t.z("{s}", .{s.name.str()}) else styleName(s.name.str()), .own = own, .in_use = r.current() == i };
}

fn useStack(store: *Store, r: *inference.Routing, i: usize) void {
    if (r.current() == i) return;
    var name = r.at(i).name;
    const own = i >= r.n_styles;
    r.use(i);
    changeRouting(store, r, if (own) "stack" else "style", name.str());
}

/// Put `id` on `role`, or on every role. One of the owner's stacks is changed as it stands; a ready-made one stays what
/// it is, and what is in use is then a mix of the owner's without a name.
fn setModel(store: *Store, r: *inference.Routing, role: ?inference.Role, id: []const u8) void {
    var table = r.chosen;
    for (inference.ROLES) |each| if (role == null or role.? == each) table.set(each, id);
    if (table.eql(&r.chosen)) return;
    var name = r.stack;
    r.setTable(&table);
    var b: [256]u8 = undefined;
    if (name.len > 0) saveStack(store, r, name.str(), name.str()) else changeRouting(store, r, "roles", std.fmt.bufPrint(&b, "{s}\n{s}\n{s}", .{ table.get(.coding), table.get(.thinking), table.get(.prompting) }) catch return);
}

/// Keep the models in use as the owner's stack `name`. `was`: the stack it replaces, or empty for a new one.
fn saveStack(store: *Store, r: *inference.Routing, name: []const u8, was: []const u8) void {
    if (!r.put(name, was)) return;
    var b: [256]u8 = undefined;
    const c = &r.chosen;
    changeRouting(store, r, "save", std.fmt.bufPrint(&b, "{s}\n{s}\n{s}\n{s}\n{s}", .{ name, was, c.get(.coding), c.get(.thinking), c.get(.prompting) }) catch return);
}

/// A new stack starts as a copy of what is in use, under a name of its own that is ready to be typed over.
fn newStack(store: *Store, r: *inference.Routing) void {
    var b: [inference.Routing.STACK_NAME]u8 = undefined;
    saveStack(store, r, r.freeName(&b), "");
    ui.stacks = .{ .rename = true };
}

/// Settings > Models: the name of the stack in use, while it is one of the owner's.
const StackPanel = struct {
    named: inference.Routing.Name = .{}, // the stack whose name is in the field
    rename: bool = false, // give the field the keyboard, with the name selected
    deleting: bool = false,

    /// The field shows the stack in use, whichever way it came to be that.
    fn follow(self: *StackPanel, name: []const u8) void {
        if (!std.mem.eql(u8, self.named.str(), name)) {
            self.named.set(name);
            self.deleting = false;
            fieldSet(&ui.s_stack, name);
        }
        if (self.rename) {
            self.rename = false;
            ui.focus = .s_stack;
            ui.s_stack.selectAll();
        }
    }
};

/// The name of the owner's stack in use, to type over, and Delete.
fn drawStackName(store: *Store, r: *inference.Routing, x: f32, y0: f32, colw: f32) f32 {
    const panel = &ui.stacks;
    panel.follow(r.stack.str());
    const f = &ui.s_stack;
    if (f.len > inference.Routing.STACK_NAME) {
        f.len = inference.Routing.STACK_NAME;
        f.clampCur();
    }
    var y = y0;
    if (panel.deleting) {
        y = helpPara(t.z("Delete {s}? General is used from then on.", .{r.stack.str()}), x, y, colw) + 6;
        var row = AccountButtons{ .x = x, .y = y, .width = colw };
        if (row.button("Delete it", "Delete", t.red)) {
            var name = r.stack;
            r.remove(name.str());
            changeRouting(store, r, "remove", name.str());
            useStack(store, r, 0);
            panel.* = .{};
            if (ui.focus == .s_stack) ui.focus = .none;
        }
        if (row.button("Keep it", "Keep", t.blue)) panel.deleting = false;
        return row.y + t.BTN_MD + t.GAP;
    }
    flabel(x, y, "NAME");
    y += t.labelH();
    const typed = std.mem.trim(u8, f.str(), " ");
    const changed = !std.mem.eql(u8, typed, r.stack.str());
    const problem = if (changed) r.nameProblem(typed, r.stack.str()) else null;
    const del = "Delete";
    const dw = t.btnW(del, t.FIELD_H) + 12;
    const rw: f32 = if (changed) t.btnW("Rename", t.FIELD_H) + 12 else 0;
    const fw = @max(60, @min(280, colw - dw - 8 - (if (changed) rw + 8 else 0)));
    textField(.{ .x = x, .y = y, .width = fw, .height = t.FIELD_H }, f, ui.focus == .s_stack, "Name", .s_stack);
    var bx = x + fw + 8;
    const entered = ui.focus == .s_stack and rl.isKeyPressed(.enter);
    if (changed) {
        const go = t.button(.{ .x = bx, .y = y, .width = rw, .height = t.FIELD_H }, "Rename", t.green, problem == null);
        if ((go or entered) and problem == null) {
            var was = r.stack;
            var name: inference.Routing.Name = .{};
            name.set(typed);
            saveStack(store, r, name.str(), was.str());
            panel.follow(r.stack.str());
            ui.focus = .none;
        }
        bx += rw + 8;
    } else if (entered) ui.focus = .none;
    if (t.buttonGhost(.{ .x = bx, .y = y, .width = dw, .height = t.FIELD_H }, del, t.red, true)) panel.deleting = true;
    y += t.FIELD_H + 6;
    if (problem) |why| y = helpPara(why, x, y, colw);
    return y + t.GAP;
}

/// Where the next of a row of choices goes: beside the last one, or on a new line when the row is full.
const ChoiceRow = struct {
    x: f32,
    y: f32,
    width: f32,
    used: f32 = 0,

    fn next(self: *ChoiceRow, preferred: f32) t.Rect {
        const w = @min(self.width, preferred);
        if (self.used > 0 and self.used + w > self.width) {
            self.used = 0;
            self.y += t.rowH() + 6;
        }
        defer self.used += w + 6;
        return .{ .x = self.x + self.used, .y = self.y, .width = w, .height = t.rowH() };
    }
    fn choice(self: *ChoiceRow, label: [:0]const u8, w: f32, on: bool) bool {
        const r = self.next(w);
        if (r.width < t.btnW(label, r.height)) return t.tab(r, label, on);
        return t.buttonEx(r, label, t.blue, true, if (on) .solid else .tonal);
    }
    fn bottom(self: *const ChoiceRow) f32 {
        return self.y + t.rowH();
    }
};

test "choices keep to their row's width and go on below" {
    var row = ChoiceRow{ .x = 10, .y = 100, .width = 300 };
    try std.testing.expectEqual(@as(f32, 10), row.next(140).x);
    try std.testing.expectEqual(@as(f32, 156), row.next(140).x);
    const third = row.next(140);
    try std.testing.expect(third.x == 10 and third.y > 100);
    try std.testing.expectEqual(@as(f32, 300), row.next(900).width);
}

/// Each model is shown once. Role buttons stay in the same columns even
/// when a preset becomes a custom mix or the server reports limited access.
fn drawStackModels(store: *Store, r: *inference.Routing, x: f32, y0: f32, colw: f32) f32 {
    const pad: f32 = 10;
    const gap: f32 = 6;
    const inner = @max(1, colw - pad * 2);
    const bh = t.rowH();
    const min_btn = @max(t.btnW("All roles", bh), t.btnW("Prompting", bh));
    const compact = inner < min_btn * 4 + gap * 3 + 210;
    const columns: usize = if (!compact or inner >= min_btn * 4 + gap * 3) 4 else if (inner >= min_btn * 2 + gap) 2 else 1;
    const ncols: f32 = @floatFromInt(columns);
    const rows: f32 = @floatFromInt(4 / columns);
    const bw = if (compact) @max(1, (inner + gap) / ncols - gap) else @min(min_btn + 14, (inner - 210 + gap) / 4 - gap);
    const name_w = if (compact) inner else inner - (bw + gap) * 4 - 10;
    const name_h = t.textH(14) + 4 + t.textH(11);
    const controls_h = (bh + gap) * rows - gap;
    const h = 2 * pad + (if (compact) name_h + pad + controls_h else @max(name_h, controls_h));
    var y = y0;
    for (r.all()) |*m| {
        const id = m.id.str();
        var used: usize = 0;
        for (inference.ROLES) |role| {
            if (std.mem.eql(u8, id, r.chosen.get(role))) used += 1;
        }
        const box = t.Rect{ .x = x, .y = y, .width = colw, .height = h };
        const active = used > 0;
        t.panelBordered(box, if (active) t.bg_dark else t.bg, if (active) t.blue else t.border);
        const left = x + pad;
        const ty = y + (if (compact) pad else (h - name_h) / 2);
        t.textClip(id, @intFromFloat(left), @intFromFloat(ty), 14, if (active) t.heading() else t.fg, @intFromFloat(name_w));
        const note: []const u8 = if (m.note.len > 0) m.note.str() else if (!r.offered(id)) "Uses General until available" else if (used == 3) "All three roles" else if (used > 0) t.z("{d} of 3 roles", .{used}) else "Select a role";
        t.textClip(note, @intFromFloat(left), @intFromFloat(ty + t.textH(14) + 4), 11, if (active and !r.offered(id)) t.orange else t.comment, @intFromFloat(name_w));
        const bx = if (compact) left else x + colw - pad - 4 * (bw + gap) + gap;
        const by = if (compact) ty + name_h + pad else y + (h - bh) / 2;
        for (0..4) |k| {
            const role: ?inference.Role = if (k == 0) null else inference.ROLES[k - 1];
            const label = if (role) |one| one.name() else "All roles";
            const on = if (role) |one| std.mem.eql(u8, r.chosen.get(one), id) else used == 3;
            const spot = t.Rect{
                .x = bx + @as(f32, @floatFromInt(k % columns)) * (bw + gap),
                .y = by + @as(f32, @floatFromInt(k / columns)) * (bh + gap),
                .width = bw,
                .height = bh,
            };
            const hit = if (bw < t.btnW(label, bh)) t.tab(spot, label, on) else t.buttonEx(spot, label, if (k == 0) t.green else t.blue, true, if (on) .solid else .tonal);
            if (t.hovering(spot)) t.tip(spot, if (role) |one| one.does() else "Use this model for coding, thinking and prompting.");
            if (hit and !on) setModel(store, r, role, id);
        }
        y += h + 8;
    }
    return y;
}

/// The MODEL field of the swarm and task forms in hosted mode: what they run on. The table is the account's, not the
/// form's, so the field leads to it. Returns the y below.
fn hostedModelField(store: *Store, x: f32, y0: f32, w: f32) f32 {
    const fh: f32 = t.formRowH();
    const r = t.Rect{ .x = x, .y = y0, .width = w, .height = fh };
    const hot = t.hovering(r) and ui.open_dd == .none;
    var b: [160]u8 = undefined;
    t.panelBordered(r, if (hot) t.bg_hl else t.bg, if (hot) t.fg_dim else t.border);
    t.text(t.z("MODEL", .{}), @intFromFloat(x + 12), @intFromFloat(y0 + 7), 11, t.comment);
    const change_w: f32 = @floatFromInt(t.measure("Change", 12));
    t.textClip(hostedModels(store, &b), @intFromFloat(x + 12), @intFromFloat(y0 + 6 + t.textH(11) + 4), 14, t.fg, @intFromFloat(@max(1, w - 36 - change_w)));
    t.text("Change", @intFromFloat(x + w - 12 - change_w), @intFromFloat(y0 + (fh - t.textH(12)) / 2), 12, if (hot) t.blue else t.fg_dim);
    if (hot) {
        t.wantCursor(.pointing_hand);
        t.tip(r, "Swarms and tasks use your model stack. Click to change it in Settings > Models.");
        if (rl.isMouseButtonPressed(.left)) {
            setTab(.settings);
            selectSettingsPage(1);
        }
    }
    return y0 + fh;
}

/// Settings > Models in hosted mode: the model stacks on one screen. The stacks are a row of choices, and under them
/// stands what the one in use runs on. Every click counts at once; there is nothing to open first or to confirm after.
fn drawGarrettModels(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    var r = routingSnap(store);
    var y = settingSection(x, y0, colw, "MODEL STACKS");
    if (!r.read) {
        y = helpPara("Reading your models from the local server...", x, y, colw) + t.GAP;
    } else {
        store.lock();
        const pending = route_sent != store.routing_done;
        const failed = route_rejected or store.routing_failed;
        store.unlock();
        const status: [:0]const u8 = if (pending) "Saving..." else if (failed) "Save failed" else if (route_sent > 0) "Saved" else "Autosave on";
        const sw: f32 = @floatFromInt(t.measure(status, 12));
        if (colw > sw + 140) t.text(status, @intFromFloat(x + colw - sw), @intFromFloat(y0 + 12), 12, if (pending) t.blue else if (failed) t.red else t.green);
        var row = ChoiceRow{ .x = x, .y = y, .width = colw };
        for (0..r.count()) |i| {
            const at = stackAt(&r, i);
            if (row.choice(at.label, t.btnW(at.label, t.rowH()) + 6, at.in_use)) {
                if (!at.in_use) ui.focus = .none;
                useStack(store, &r, i);
            }
        }
        const own = r.unnamed();
        const full = r.n_stacks == inference.Routing.STACKS;
        const new: [:0]const u8 = if (own) "+ Save mix" else "+ New stack";
        const nw = @max(t.btnW("+ New stack", t.rowH()), t.btnW("+ Save mix", t.rowH()));
        if (t.button(row.next(nw), new, t.green, !full)) newStack(store, &r);
        y = row.bottom() + 12;
        if (r.stack.len > 0) {
            y = drawStackName(store, &r, x, y, colw);
        } else {
            ui.stacks.follow("");
            if (ui.focus == .s_stack) ui.focus = .none;
            const top = y;
            t.text(if (own) "Custom mix" else "Assign models", @intFromFloat(x), @intFromFloat(y), 14, t.heading());
            y = helpPara(if (own and full) "Delete a stack to save this mix under a name." else if (own) "Your changes apply to the next message. Save this mix to name it and use it again." else "Pick a role beside a model, or choose All roles. Your changes apply to the next message.", x, y + t.textH(14) + 6, colw);
            y = @max(y + t.GAP, top + t.labelH() + t.FIELD_H + 6 + t.GAP);
        }
        y = drawStackModels(store, &r, x, y, colw);
        var desc: [224]u8 = undefined;
        if (!r.chosen.eql(&r.in_use)) {
            y = helpPara("Your selection is kept. Roles without access use the general model until access is available.", x, y, colw) + 4;
        }
        y = helpPara(t.z("Next message uses {s}.", .{r.in_use.describe(&desc)}), x, y, colw) + t.GAP;
        const see = "Usage and billing";
        if (t.button(.{ .x = x, .y = y, .width = t.btnW(see, t.BTN_MD) + 20, .height = t.BTN_MD }, see, t.blue, true)) openUsage(store);
        y += t.BTN_MD + t.GAP * 2;
    }
    y = settingSection(x, y, colw, "WHAT LEAVES THIS COMPUTER");
    y = helpPara("Desktop chats, tasks and swarms use your hosted account. Prompts, saved facts and tool results can reach the model. This profile saves chat history.", x, y, colw) + 6;
    y = helpPara("For local text only, run garrett private in a terminal with a trusted local model. For one hosted question without chat history, run garrett temporary.", x, y, colw) + 6;
    y = helpPara("To run the whole app on your own models (a model server on this computer, a provider key or your Cloudflare login), turn on local mode here or start it with garrett --local. It stays in local mode until you switch back.", x, y, colw) + t.GAP;
    modeRow(store, x, &y, t.btnW("local mode: OFF", 32));
    return y;
}

/// Settings > Models in private mode (shown as local mode), above the provider settings: what it means, and what was found to run on.
fn drawPrivateMode(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    var y = settingSection(x, y0, colw, "LOCAL MODE IS ON");
    modeRow(store, x, &y, t.btnW("local mode: OFF", 32));
    return helpPara("This computer remembers your mode and models. Chats and swarms use the provider below. Tasks keep their own model. Account services and signed-in tools can still contact Agent Garrett.", x, y, colw) + t.GAP;
}

fn drawModelDiscovery(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    store.lock();
    const found = store.sources;
    const busy = store.sources_busy;
    const cf_on = store.cf_oauth_connected;
    const set = store.settings;
    store.unlock();
    var y = settingSection(x, y0, colw, "MODELS FOUND HERE");
    const again: [:0]const u8 = if (busy) "Looking..." else "Look again";
    if (t.button(.{ .x = x, .y = y, .width = t.btnW("Look again", t.BTN_MD) + 20, .height = t.BTN_MD }, again, t.blue, !busy)) {
        store.lock();
        store.sources_busy = true;
        store.unlock();
        store.pushCmd(store_mod.mkCmd(.garrett_sources, "", ""));
    }
    y += t.BTN_MD + t.GAP;
    if (found.n > 0) y = helpPara("Click a model to run your chats on it.", x, y, colw) + t.GAP;
    if (found.read and found.n == 0) y = helpPara("Nothing answered. Start your model server (Ollama, for example) and look again, or enter an address or a provider key below.", x, y, colw) + t.GAP;
    for (found.all()) |*s| {
        t.textClip(s.name.str(), @intFromFloat(x), @intFromFloat(y), 13, t.fg, @intFromFloat(colw));
        y += t.textH(13) + 2;
        t.textClip(s.base.str(), @intFromFloat(x), @intFromFloat(y), 11, t.comment, @intFromFloat(colw));
        y += t.textH(11) + 6;
        if (s.kind == .cloudflare) {
            if (cf_on and t.buttonGhost(.{ .x = x, .y = y, .width = t.btnW("Use Workers AI", 24), .height = 24 }, "Use Workers AI", t.blue, true)) useSource(store, s, "");
            y += 24 + t.GAP;
            continue;
        }
        var cx = x;
        const here = inference.seated(&set, s);
        for (s.models()) |*id| {
            const label = t.z("{s}", .{id.str()});
            const w = @min(colw, t.tabW(label));
            if (cx > x and cx + w > x + colw) {
                cx = x;
                y += t.rowH() + 6;
            }
            if (t.tab(.{ .x = cx, .y = y, .width = w, .height = t.rowH() }, label, here and std.mem.eql(u8, id.str(), set.chatModel()))) useSource(store, s, id.str());
            cx += w + 6;
        }
        y += if (s.n_models > 0) t.rowH() + 6 else 0;
        if (s.more > 0) y = helpPara(t.z("and {d} more: type its name under Custom URL below.", .{s.more}), x, y, colw);
        if (s.n_models == 0) y = helpPara("It names no model. Enter one under Custom URL below.", x, y, colw);
        if (s.kind == .env and s.has_key) y = helpPara("Its key stays in the environment. Paste it under API KEY below to use it in the app.", x, y, colw);
        y += t.GAP;
    }
    return y + t.GAP;
}

/// Run the chat, and the swarms and tasks that follow it, on a model found here.
fn useSource(store: *Store, s: *const inference.Sources.Source, model: []const u8) void {
    discardModelKeys();
    store.lock();
    if (s.kind == .cloudflare) applyCfDefaultLocked(store, null) else inference.seat(&store.settings, s, model);
    store.unlock();
    ui.s_seeded = false; // the address and model fields below show the choice
    store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
    store.pushNotif(if (model.len > 0) model else "Cloudflare Workers AI", "Your chats now run on this model.", 1);
}

fn accountSnap(store: *Store) garrett_setup.Account {
    store.lock();
    defer store.unlock();
    return store.garrett_acct;
}

fn membershipOpens(store: *Store, feature: garrett_setup.Feature) bool {
    const a = accountSnap(store);
    return garrett_setup.opens(&a, feature, privateMode(store));
}

// Each action, including Refresh, participates in the same row layout.
const AccountButtons = struct {
    x: f32,
    y: f32,
    width: f32,
    used: f32 = 0,

    fn next(self: *AccountButtons, preferred: f32) t.Rect {
        const width = @min(self.width, preferred);
        if (self.used > 0 and self.used + width > self.width) {
            self.used = 0;
            self.y += t.BTN_MD + t.GAP;
        }
        const rect = t.Rect{ .x = self.x + self.used, .y = self.y, .width = width, .height = t.BTN_MD };
        self.used += width + t.GAP;
        return rect;
    }

    fn button(self: *AccountButtons, label: [:0]const u8, compact: [:0]const u8, color: t.Color) bool {
        const text = if (t.btnW(label, t.BTN_MD) + 20 > self.width) compact else label;
        return t.button(self.next(t.btnW(text, t.BTN_MD) + 20), text, color, true);
    }
};

test "billing actions including refresh wrap inside the available width" {
    for ([_]f32{ 200, 320, 390, 480, 640, 800 }) |width| {
        var row = AccountButtons{ .x = 15, .y = 80, .width = width };
        var prev: ?t.Rect = null;
        for ([_]f32{ 245, 215, 145, 100 }) |w| {
            const rect = row.next(w);
            try std.testing.expect(rect.x >= row.x and rect.x + rect.width <= row.x + width);
            if (prev) |p| try std.testing.expect(rect.y >= p.y + p.height + t.GAP or rect.x >= p.x + p.width + t.GAP);
            prev = rect;
        }
    }
}

/// What a tab shows when the plan does not include it: what it needs, the plan the account has, and the
/// way to the service's own plans page. Nothing is sold here.
fn drawMembership(store: *Store, body: t.Rect, name: []const u8) void {
    const a = accountSnap(store);
    const x: f32 = body.x + t.PAD;
    const colw: f32 = @max(1, @min(body.width - t.PAD * 2, 640));
    var y: f32 = body.y + t.PAD;
    t.text(t.z("{s}", .{name}), @intFromFloat(x), @intFromFloat(y), 20, t.heading());
    y += 34;
    var mb: [16]u8 = undefined;
    const price = garrett_setup.money(&mb, a.max_cents);
    if (!a.known) {
        y = helpPara("Checking your plan with Agent Garrett. This needs a connection.", x, y, colw) + t.GAP;
    } else if (price.len > 0 and a.max_name.len > 0) {
        y = helpPara(t.z("{s} is part of the {s} membership (CAD {s} a month).", .{ name, a.max_name.str(), price }), x, y, colw) + t.GAP;
    } else {
        y = helpPara(t.z("{s} is part of the top membership.", .{name}), x, y, colw) + t.GAP;
    }
    if (a.known) y = helpPara(if (a.active) t.z("Your plan: {s}.", .{a.planLabel()}) else "Your account has no active plan.", x, y, colw) + t.GAP;
    var actions = AccountButtons{ .x = x, .y = y, .width = colw };
    if (a.isFamily()) {
        if (actions.button("Family settings", "Family", t.blue)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.dashboard ++ "#billing-panel"));
    } else if (a.known and a.active and a.max_name.len > 0) {
        if (actions.button(t.z("Move to {s}", .{a.max_name.str()}), "Upgrade", t.green))
            store.pushCmd(store_mod.mkCmd(.garrett_billing, "plan", "max"));
    } else if (actions.button("See plans", "Plans", t.green)) {
        store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.plans));
    }
    if (actions.button("Check again", "Refresh", t.blue))
        store.pushCmd(store_mod.mkCmd(.garrett_account, "", ""));
}

/// The account block under the sign-in line: plan, what is left, and the two doors to the dashboard.
fn drawAccountRows(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const a = accountSnap(store);
    var y = y0;
    flabel(x, y, "PLAN AND CREDITS");
    y += 20;
    if (!a.known) {
        y = helpPara("Waiting for plan details. Check your connection if this takes a while.", x, y, colw) + t.GAP;
        var actions = AccountButtons{ .x = x, .y = y, .width = colw };
        if (actions.button("Refresh", "Refresh", t.blue)) store.pushCmd(store_mod.mkCmd(.garrett_account, "", ""));
        return actions.y + t.BTN_MD + t.GAP;
    }
    if (a.email.len > 0) y = helpPara(t.z("{s}{s}{s}", .{ a.email.str(), if (a.workspace.len > 0) "  -  workspace: " else "", a.workspace.str() }), x, y, colw);
    y = helpPara(if (!a.active) "No active plan." else if (a.cancel) t.z("Plan: {s} (ends at the close of this period)", .{a.planLabel()}) else t.z("Plan: {s}", .{a.planLabel()}), x, y, colw);
    if (a.isFamily()) y = helpPara("Your Family plan includes your own AI credits and removal profile. Each person signs in to Garrett on their own device or in a separate computer user account.", x, y, colw);
    // An allowance is shown only where a plan is there to spend it: with no active plan the service may still
    // report the last plan's counts (1000 credits, 993 left), which read as credits the account can use.
    if (a.active and a.day_on) y = helpPara(if (a.day_limit < 0 or a.day_remaining < 0) t.z("Hosted model requests today: {d} used", .{a.day_used}) else t.z("Hosted model requests today: {d} of {d} used, {d} left", .{ a.day_used, a.day_limit, a.day_remaining }), x, y, colw);
    if (a.active and a.month_on and a.month_remaining >= 0) y = helpPara(if (a.month_limit < 0) t.z("AI credits this month: {d} left", .{a.month_remaining}) else t.z("AI credits this month: {d} of {d} used, {d} left", .{ a.month_used, a.month_limit, a.month_remaining }), x, y, colw);
    if (a.wallet >= 0) y = helpPara(t.z("Purchased credits: {d}", .{a.wallet}), x, y, colw);
    // USAGE: the same counter the chat shows, with a bar of what is left.
    if (a.usage()) |u| {
        var ub: [96]u8 = undefined;
        const tint = switch (u.level) {
            .fine => t.green,
            .low => t.orange,
            .out => t.red,
        };
        y += 4;
        if (u.limit > 0) {
            const bw: f32 = @min(colw, 320);
            const fill: f32 = bw * @as(f32, @floatFromInt(@min(u.left, u.limit))) / @as(f32, @floatFromInt(u.limit));
            t.fillRect(@intFromFloat(x), @intFromFloat(y), @intFromFloat(bw), 8, t.border);
            if (fill >= 1) t.fillRect(@intFromFloat(x), @intFromFloat(y), @intFromFloat(fill), 8, tint);
            y += 14;
        }
        if (a.stopLine(&ub) orelse a.usageLine(&ub)) |line| {
            t.text(t.z("{s}", .{line}), @intFromFloat(x), @intFromFloat(y), 13, if (u.level == .fine) t.fg else tint);
            y += t.textH(13) + 6;
        }
    }
    if (!a.canSpend()) {
        const hint: []const u8 = if (!a.active)
            "Choose a plan to use hosted chat and tools. Purchased credits need an active plan."
        else if (a.stopDoor() == .upgrade) up: {
            const p = a.roomier() orelse break :up "Wait for your allowance to reset or check your billing options.";
            break :up if (a.day_extra > 0 and a.offersCredits())
                t.z("{s} allows {d} requests a day. Buying credits allows up to {d} more today.", .{ p.name.str(), p.daily, a.day_extra })
            else
                t.z("{s} allows {d} requests a day.", .{ p.name.str(), p.daily });
        } else if (a.stopDoor() == .credits)
            "Wait for your allowance to reset or buy more credits to continue."
        else
            "Wait for your allowance to reset or check your billing options.";
        y = helpPara(hint, x, y + 4, colw);
    }
    // The customer reviews and confirms any change in the browser.
    var actions = AccountButtons{ .x = x, .y = y + t.GAP, .width = colw };
    if (a.offersCredits()) {
        var label: [96]u8 = undefined;
        if (actions.button(t.zs(a.creditLabel(&label)), "Buy credits", t.green))
            store.pushCmd(store_mod.mkCmd(.garrett_billing, "credits", ""));
    }
    var pbuf: [5]garrett_setup.Account.Plan = undefined;
    const choices = a.planChoices(&pbuf);
    if (!a.active) {
        if (actions.button("See plans", "Plans", t.green)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.plans));
    } else if (choices.len == 0 and !a.isFamily() and !a.member and a.max_name.len > 0) {
        var pb: [32]u8 = undefined;
        const price = garrett_setup.money(&pb, a.max_cents);
        const up = if (price.len > 0) t.z("Move to {s} (CAD {s} a month)", .{ a.max_name.str(), price }) else t.z("Move to {s}", .{a.max_name.str()});
        if (actions.button(up, "Upgrade", t.green)) store.pushCmd(store_mod.mkCmd(.garrett_billing, "plan", "max"));
    }
    if (a.isFamily()) {
        if (actions.button("Family settings", "Family", t.blue)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.dashboard ++ "#billing-panel"));
    } else if (actions.button("Manage billing", "Billing", t.blue)) store.pushCmd(store_mod.mkCmd(.garrett_billing, "manage", ""));
    if (actions.button("Refresh", "Refresh", t.blue)) store.pushCmd(store_mod.mkCmd(.garrett_usage, "", ""));
    y = actions.y + t.BTN_MD + t.GAP * 2;

    if (choices.len > 0) {
        flabel(x, y, if (a.active) "CHANGE PLAN" else "START A PLAN");
        var row = AccountButtons{ .x = x, .y = y + 20, .width = colw };
        for (choices) |*p| {
            var pb: [32]u8 = undefined;
            const label = t.z("{s}: CAD {s} a month", .{ p.name.str(), garrett_setup.money(&pb, p.cents) });
            if (row.button(label, t.z("{s}", .{p.name.str()}), t.blue)) store.pushCmd(store_mod.mkCmd(.garrett_billing, "plan", p.id.str()));
        }
        y = helpPara("Opens in your browser. Nothing is charged or changed until you confirm there.", x, row.y + t.BTN_MD + 8, colw) + t.GAP * 2;
    }
    y = drawUsageHistory(store, x, y, colw) + t.GAP;

    // The account's own setup switches, the same three the web dashboard's setup offers.
    const s = a.set;
    flabel(x, y, "ACCOUNT SETTINGS");
    y += 20;
    if (!s.known) return helpPara("Reading your account settings from Agent Garrett...", x, y, colw) + t.GAP;
    if (!s.access) y = helpPara("Monitoring, alerts and the weekly summary need a plan that includes protection. Changes are refused without it.", x, y, colw) + 4;
    const row_w = @min(colw, 560);
    if (t.checkbox(.{ .x = x, .y = y, .width = row_w, .height = 26 }, t.z("Auto mode: Garrett sets up and keeps up monitoring for you", .{}), s.auto))
        store.pushCmd(store_mod.mkCmd(.garrett_setting, "mode", if (s.auto) "manual" else "auto"));
    y += 30;
    if (t.checkbox(.{ .x = x, .y = y, .width = row_w, .height = 26 }, t.z("Weekly summary email", .{}), s.weekly))
        store.pushCmd(store_mod.mkCmd(.garrett_setting, "weekly_summary", if (s.weekly) "false" else "true"));
    y += 30;
    if (t.checkbox(.{ .x = x, .y = y, .width = row_w, .height = 26 }, if (s.alerts_address.len > 0) t.z("Email alerts to {s}{s}", .{ s.alerts_address.str(), if (s.alerts and !s.alerts_confirmed) " (waiting for you to confirm the address)" else "" }) else t.z("Email alerts", .{}), s.alerts))
        store.pushCmd(store_mod.mkCmd(.garrett_setting, "email_alerts", if (s.alerts) "false" else "true"));
    y += 34;
    if (s.note.len > 0) y = helpPara(s.note.str(), x, y, colw);
    y = helpPara("The alert address, what is monitored, the removal profile and billing are managed in the web dashboard.", x, y, colw) + t.GAP;
    const dash = t.z("Open dashboard", .{});
    if (t.button(.{ .x = x, .y = y, .width = t.btnW(dash, t.BTN_MD) + 20, .height = t.BTN_MD }, dash, t.blue, true)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.dashboard));
    return y + t.BTN_MD + t.GAP * 2;
}

/// What the plan and the credits went on: hosted requests for each of the last days, then by model. One measure in one
/// colour; a day's other numbers are in its tooltip. `garrett usage` prints the same as a table.
fn drawUsageHistory(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    store.lock();
    const h = store.history;
    store.unlock();
    var y = y0;
    flabel(x, y, "HOSTED REQUESTS BY DAY (UTC)");
    y += 22;
    if (!h.known) return helpPara(if (h.read) "Agent Garrett has no daily history to show right now." else "Reading your usage from Agent Garrett...", x, y, colw) + t.GAP;
    const days = h.days();
    const most = h.most();
    if (most == 0) return helpPara(t.z("No hosted requests in the last {d} days.", .{days.len}), x, y, colw) + t.GAP;

    var nb: [32]u8 = undefined;
    const top = t.z("{s}", .{inference.grouped(&nb, most)});
    const top_w: f32 = @floatFromInt(t.measure(top, 11));
    const plot = t.Rect{ .x = x, .y = y, .width = @max(1, @min(480, colw - top_w - 10)), .height = 72 };
    t.hline(@intFromFloat(plot.x), @intFromFloat(plot.y), @intFromFloat(plot.width), t.border);
    t.text(top, @intFromFloat(plot.x + plot.width + 8), @intFromFloat(plot.y - t.textH(11) / 2), 11, t.comment);
    const slot = plot.width / @as(f32, @floatFromInt(days.len));
    const bar_w = @max(1, @min(24, slot - 2));
    for (days, 0..) |*d, i| {
        const cell = t.Rect{ .x = plot.x + slot * @as(f32, @floatFromInt(i)), .y = plot.y, .width = slot, .height = plot.height };
        const hot = t.hovering(cell);
        if (d.requests > 0) {
            // whole pixels, square like the Dashboard's activity bars: the scroll offset is a fraction
            const bh: i32 = @intFromFloat(@max(2, @round(plot.height * @as(f32, @floatFromInt(d.requests)) / @as(f32, @floatFromInt(most)))));
            const base: i32 = @intFromFloat(plot.y + plot.height);
            t.fillRect(@intFromFloat(cell.x + (slot - bar_w) / 2), base - bh, @intFromFloat(bar_w), bh, if (hot) t.fg_dim else t.blue);
        }
        if (hot) {
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            var b3: [32]u8 = undefined;
            t.tip(cell, t.z("{s}: {s} requests{s}, {s} tokens in, {s} tokens out", .{
                d.date.str(),
                inference.grouped(&b1, d.requests),
                if (d.failed > 0) t.z(" ({d} failed)", .{d.failed}) else "",
                inference.grouped(&b2, d.input),
                inference.grouped(&b3, d.output),
            }));
        }
    }
    y += plot.height;
    t.hline(@intFromFloat(plot.x), @intFromFloat(y), @intFromFloat(plot.width), t.border);
    y += 5;
    const last = &days[days.len - 1];
    const end = t.z("{s}", .{last.date.str()});
    t.text(t.z("{s}", .{days[0].date.str()}), @intFromFloat(x), @intFromFloat(y), 11, t.comment);
    t.text(end, @intFromFloat(plot.x + plot.width - @as(f32, @floatFromInt(t.measure(end, 11)))), @intFromFloat(y), 11, t.comment);
    y += t.textH(11) + 10;
    {
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        y = helpPara(t.z("{s}: {s} requests, {s} tokens in, {s} tokens out", .{ last.date.str(), inference.grouped(&b1, last.requests), inference.grouped(&b2, last.input), inference.grouped(&b3, last.output) }), x, y, colw) + t.GAP;
    }

    var total: i64 = 0;
    var id_w: f32 = 0;
    for (h.models()) |*m| {
        total += m.requests;
        if (m.requests > 0) id_w = @max(id_w, @as(f32, @floatFromInt(t.measure(t.zs(m.id.str()), 12))));
    }
    if (total == 0) return y;
    flabel(x, y, t.z("BY MODEL, LAST {d} DAYS", .{days.len}));
    y += 22;
    const room = @max(1, @min(240, colw - id_w - 90));
    for (h.models()) |*m| {
        if (m.requests == 0) continue;
        t.text(t.zs(m.id.str()), @intFromFloat(x), @intFromFloat(y), 12, t.fg);
        const w = @max(2, room * @as(f32, @floatFromInt(m.requests)) / @as(f32, @floatFromInt(total)));
        t.panel(.{ .x = x + id_w + 14, .y = y + (t.textH(12) - 8) / 2, .width = w, .height = 8 }, t.blue);
        t.text(t.z("{s}", .{inference.grouped(&nb, m.requests)}), @intFromFloat(x + id_w + 14 + w + 8), @intFromFloat(y), 12, t.fg_dim);
        y += t.textH(12) + 8;
    }
    return y + t.GAP;
}

/// Switching between the two sets of controls never starts, stops or installs an agent.
const AgentTab = enum { account, sentinel, cases };
/// Whose cases: the sentinel this app runs here, or the computers where Sentinel is installed for the account.
const CaseList = enum { here, account };
const CASES_PAGE = 8;

const SentinelPanel = struct {
    const Mode = enum { manual, service };
    mode: Mode = .service,
    service_response: usize = 0, // The manual response comes from the local agent.
    consent: bool = false,
    gen: u32 = 0,
    seen_at: f64 = 0,
    page: [2]usize = .{ 0, 0 }, // of each list of cases (CaseList)
    clearing: ?CaseList = null, // the list whose Clear was pressed and not yet confirmed

    fn select(self: *SentinelPanel, mode: Mode) void {
        if (self.mode != mode) self.consent = false;
        self.mode = mode;
    }

    /// Keep Manual selected when a refresh or upgrade makes the service available.
    fn syncAccess(self: *SentinelPanel, s: *const garrett_setup.Sentinel) bool {
        const available = s.read and s.known and s.sentinel_ai;
        if (!available) self.select(.manual);
        if (self.mode == .service and !s.consent_ok) self.consent = false;
        return available;
    }
};

test "Sentinel AI needs confirmed access and a refresh leaves Manual selected" {
    var panel: SentinelPanel = .{};
    var status: garrett_setup.Sentinel = .{ .sentinel_ai = true };
    try std.testing.expect(!panel.syncAccess(&status));
    try std.testing.expectEqual(SentinelPanel.Mode.manual, panel.mode);
    status.read = true;
    try std.testing.expect(!panel.syncAccess(&status));
    status.known = true;
    status.sentinel_ai = false;
    try std.testing.expect(!panel.syncAccess(&status));
    status.sentinel_ai = true;
    try std.testing.expect(panel.syncAccess(&status));
    try std.testing.expectEqual(SentinelPanel.Mode.manual, panel.mode);
}

test "Sentinel consent belongs to the selected mode and current service access" {
    var panel: SentinelPanel = .{};
    var status: garrett_setup.Sentinel = .{ .read = true, .known = true, .sentinel_ai = true, .consent_ok = true };
    try std.testing.expect(panel.syncAccess(&status));
    try std.testing.expectEqual(SentinelPanel.Mode.service, panel.mode);
    panel.service_response = 1;
    panel.consent = true;
    panel.select(.manual);
    try std.testing.expect(!panel.consent);
    panel.consent = true;
    try std.testing.expect(panel.syncAccess(&status));
    try std.testing.expect(panel.consent);
    panel.select(.service);
    try std.testing.expect(!panel.consent);
    try std.testing.expectEqual(@as(usize, 1), panel.service_response);
    panel.consent = true;
    status.consent_ok = false;
    try std.testing.expect(panel.syncAccess(&status));
    try std.testing.expect(!panel.consent);
    status.consent_ok = true;
    panel.consent = true;
    status.sentinel_ai = false;
    try std.testing.expect(!panel.syncAccess(&status));
    try std.testing.expectEqual(SentinelPanel.Mode.manual, panel.mode);
    try std.testing.expect(!panel.consent);
}

const SentinelSnap = struct {
    service: garrett_setup.Sentinel,
    local: garrett_setup.LocalSentinel,
    cases: garrett_setup.LocalSentinel, // of the account's computers
    state: garrett_setup.SentinelRun.State,
    gen: u32,
    left_s: i64,
    notice: garrett_setup.Text(480),
    err: garrett_setup.Text(240),
    has_unix: bool,
};

fn sentinelSnap(store: *Store) SentinelSnap {
    store.lock();
    defer store.unlock();
    store.sentinel_watch = true;
    const r = &store.sentinel_run;
    return .{
        .service = store.garrett_sentinel,
        .local = store.local_sentinel,
        .cases = store.sentinel_cases,
        .state = r.state,
        .gen = r.gen,
        .left_s = r.left_s,
        .notice = r.notice,
        .err = r.err,
        .has_unix = r.unix.len > 0,
    };
}

/// Copy the kept terminal command to the clipboard. It is never drawn: it carries the install key.
fn copySentinelCommand(store: *Store) void {
    var cb: [1025]u8 = undefined;
    defer std.crypto.secureZero(u8, &cb);
    const n = blk: {
        store.lock();
        defer store.unlock();
        const cmd = store.sentinel_run.unix.str();
        @memcpy(cb[0..cmd.len], cmd);
        break :blk cmd.len;
    };
    if (n == 0) return;
    cb[n] = 0;
    rl.setClipboardText(cb[0..n :0]);
    store.pushNotif("Sentinel", "The command was copied. Paste it into a terminal on this computer.", 0);
}

fn drawSentinelRows(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const snap = sentinelSnap(store);
    const panel = &ui.sentinel;
    const available = panel.syncAccess(&snap.service);
    if (snap.gen != panel.gen) {
        panel.gen = snap.gen;
        panel.seen_at = rl.getTime();
    }

    flabel(x, y0, "SENTINEL");
    var modes = AccountButtons{ .x = x, .y = y0 + 22, .width = colw };
    const paid: [:0]const u8 = if (t.btnW("Sentinel AI (paid)", t.BTN_MD) > colw) "Sentinel AI" else "Sentinel AI (paid)";
    const active = panel.mode;
    if (t.buttonEx(modes.next(t.btnW("Manual", t.BTN_MD)), "Manual", t.blue, true, if (active == .manual) .solid else .tonal))
        panel.select(.manual);
    if (t.buttonEx(modes.next(t.btnW(paid, t.BTN_MD)), paid, t.blue, available, if (active == .service) .solid else .tonal))
        panel.select(.service);
    var y = modes.y + t.BTN_MD + t.GAP;
    if (panel.mode == .service) {
        if (snap.local.running) y = helpPara("Manual protection is running on this computer. Open Manual to change it or turn it off.", x, y, colw) + t.GAP;
        return drawSentinelService(store, &snap, x, y, colw);
    }

    // Show the recommendation even while the local agent is loading or missing.
    const usage = "Each AI review in Manual mode uses your hosted allowance or credits. ";
    const advice = if (privateMode(store))
        "Local mode is on, so the hosted AI does not review cases in Manual mode. A paused program stays paused until you answer its case."
    else if (available)
        usage ++ "We recommend using Sentinel AI for the reviews included in your plan."
    else if (!snap.service.known)
        usage ++ "If your plan doesn't include Sentinel AI, we strongly recommend upgrading."
    else
        usage ++ "We strongly recommend upgrading to Sentinel AI, which includes these reviews.";
    y += textWrapped(advice, x, y, 13, t.fg, colw) + t.GAP;
    if (!available) {
        if (!snap.service.read) {
            y = helpPara("Checking your plan for Sentinel AI...", x, y, colw) + t.GAP;
        } else if (!snap.service.known) {
            y = helpPara(if (snap.service.err.len > 0) snap.service.err.str() else "Could not verify Sentinel AI access.", x, y, colw) + t.GAP;
        }
        var actions = AccountButtons{ .x = x, .y = y, .width = colw };
        if (actions.button("See plans", "Plans", t.green)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.plans));
        if (actions.button("Check access", "Refresh", t.blue)) store.pushCmd(store_mod.mkCmd(.garrett_sentinel, "", ""));
        y = actions.y + t.BTN_MD + t.GAP;
    }
    return drawManualSentinel(store, &snap.local, x, y, colw);
}

fn sentinelOption(x: f32, y: *f32, colw: f32, label: [:0]const u8, compact: [:0]const u8, on: bool) bool {
    const row = t.Rect{ .x = x, .y = y.*, .width = @min(colw, 560), .height = 26 };
    y.* += 30;
    const fits = t.measure(label, 13) + 32 <= @as(i32, @intFromFloat(row.width));
    return t.checkbox(row, if (fits) label else compact, on);
}

fn drawSentinelResponse(x: f32, y: *f32, colw: f32, choices: []const garrett_setup.SentinelMode, current: usize) usize {
    y.* = helpPara(garrett_setup.sentinel_choice, x, y.*, colw) + 4;
    var next = current;
    for (choices, 0..) |choice, i| {
        if (sentinelOption(x, y, colw, choice.label, choice.compact orelse choice.label, current == i)) next = i;
    }
    if (next != current) ui.sentinel.consent = false;
    y.* = helpPara(choices[current].about, x, y.*, colw) + t.GAP;
    return next;
}

fn drawSentinelConsent(x: f32, y: f32, colw: f32, wording: []const u8) f32 {
    if (t.checkbox(.{ .x = x, .y = y, .width = 22, .height = 22 }, "", ui.sentinel.consent)) ui.sentinel.consent = !ui.sentinel.consent;
    return @max(helpPara(wording, x + 30, y + 3, colw - 30), y + 22) + t.GAP;
}

/// Installation uses the dashboard's response choices and versioned consent.
fn drawSentinelService(store: *Store, snap: *const SentinelSnap, x: f32, y0: f32, colw: f32) f32 {
    const s = &snap.service;
    var y = y0;
    if (s.devices >= 0) y = helpPara(t.z("{d} computer{s} enrolled in Sentinel AI.", .{ s.devices, if (s.devices == 1) "" else "s" }), x, y, colw);
    if (s.agent_version.len > 0) y = helpPara(t.z("Sentinel version: {s}", .{s.agent_version.str()}), x, y, colw);
    if (s.install_active) y = helpPara("An install command is active for this account. Creating a new one replaces it.", x, y, colw);
    y += t.GAP;
    if (s.consent_ok) {
        ui.sentinel.service_response = drawSentinelResponse(x, &y, colw, &garrett_setup.sentinel_modes, ui.sentinel.service_response);
        y = drawSentinelConsent(x, y, colw, garrett_setup.sentinel_consent);
    } else {
        y = helpPara("This version of the app cannot create a Sentinel install command. Use the dashboard.", x, y, colw) + t.GAP;
    }
    var actions = AccountButtons{ .x = x, .y = y, .width = colw };
    if (s.consent_ok) {
        const busy = snap.state == .busy;
        const protect: [:0]const u8 = if (busy) "Creating install command..." else "Protect this computer";
        if (t.button(actions.next(t.btnW(protect, t.BTN_MD) + 20), protect, t.green, ui.sentinel.consent and !busy)) {
            const mode = garrett_setup.sentinel_modes[ui.sentinel.service_response];
            store.pushCmd(store_mod.mkCmd(.garrett_sentinel_install, mode.id, ""));
            ui.sentinel.consent = false;
        }
    }
    if (actions.button("Manage in dashboard", "Dashboard", t.blue))
        store.pushCmd(store_mod.mkCmd(.open_url, "", if (s.manage_url.len > 0) s.manage_url.str() else garrett_setup.dashboard));
    y = actions.y + t.BTN_MD + t.GAP;
    if (!s.consent_ok) return y + t.GAP;
    switch (snap.state) {
        .idle, .busy => {},
        .failed => y = helpPara(if (snap.err.len > 0) snap.err.str() else "The install command could not be created.", x, y, colw) + t.GAP,
        .started, .paste => {
            if (snap.state == .started) {
                y = helpPara("The Sentinel installer was started in an administrator PowerShell window. Its result is shown there.", x, y, colw);
            } else {
                y = helpPara("Paste this command into a terminal on this computer and press Enter. It has to be run there because the installer asks for the administrator password.", x, y, colw) + 4;
                const copy = t.z("Copy Linux or macOS command", .{});
                if (t.button(.{ .x = x, .y = y, .width = t.btnW(copy, t.BTN_MD) + 20, .height = t.BTN_MD }, copy, t.blue, snap.has_unix)) copySentinelCommand(store);
                y += t.BTN_MD + t.GAP;
            }
            const left: i64 = snap.left_s - @as(i64, @intFromFloat(@max(0, rl.getTime() - ui.sentinel.seen_at)));
            y = helpPara(if (left > 0) t.z("An install command works for one hour. This one has about {d} minutes left.", .{@divTrunc(left + 59, 60)}) else t.z("An install command works for one hour. This one has run out.", .{}), x, y, colw);
            if (snap.notice.len > 0) y = helpPara(snap.notice.str(), x, y, colw);
            y += t.GAP;
        },
    }
    return y + t.GAP;
}

/// Manual response changes go to the local agent, independently of the service's install options.
fn drawManualSentinel(store: *Store, s: *const garrett_setup.LocalSentinel, x: f32, y0: f32, colw: f32) f32 {
    var y = y0;
    if (!s.read) return helpPara("Reading the sentinel on this computer...", x, y, colw) + t.GAP;
    y = helpPara(garrett_setup.local_about, x, y, colw) + 4;
    if (!s.found) {
        y = helpPara(if (s.err.len > 0) s.err.str() else "The sentinel program was not found on this computer.", x, y, colw) + t.GAP;
        var actions = AccountButtons{ .x = x, .y = y, .width = colw };
        if (actions.button("Check this computer", "Check again", t.blue)) store.pushCmd(store_mod.mkCmd(.sentinel_local, "", ""));
        return y + t.BTN_MD + t.GAP * 2;
    }
    y = helpPara(t.z("Manual protection {s}. Sentinel version {s}.", .{ if (s.running) "is running" else if (s.want_on) "is on but hasn't started yet" else "is off", s.version.str() }), x, y, colw);
    if (s.err.len > 0) y = helpPara(s.err.str(), x, y, colw);
    y += t.GAP;

    var mode: usize = 0;
    for (garrett_setup.local_modes, 0..) |m, i| {
        if (std.mem.eql(u8, m.id, s.mode.str())) mode = i;
    }
    const next = drawSentinelResponse(x, &y, colw, &garrett_setup.local_modes, mode);
    if (next != mode) store.pushCmd(store_mod.mkCmd(.sentinel_local_set, "mode", garrett_setup.local_modes[next].id));

    // Chat can read shared cases whatever the sentinel does with a program, so the switch is here for every choice.
    if (sentinelOption(x, &y, colw, garrett_setup.local_judge, "Share cases with hosted AI", s.judge))
        store.pushCmd(store_mod.mkCmd(.sentinel_local_set, "judge", if (s.judge) "false" else "true"));
    y = helpPara(if (mode == 0) garrett_setup.local_judge_about else garrett_setup.local_share_about, x, y, colw);
    if (mode == 0) {
        if (s.judge and !s.model_ready) y = helpPara(if (privateMode(store)) "The hosted AI reviews cases again after you switch back to Agent Garrett." else "No model is available to judge paused programs.", x, y, colw);
        if (s.judge and s.judge_err.len > 0) y = helpPara(s.judge_err.str(), x, y, colw);
    }
    y += t.GAP;

    if (s.want_on) {
        const off = "Turn off manual protection";
        if (t.button(.{ .x = x, .y = y, .width = t.btnW(off, t.BTN_MD) + 20, .height = t.BTN_MD }, off, t.red, true)) store.pushCmd(store_mod.mkCmd(.sentinel_local_set, "on", "false"));
    } else {
        y = drawSentinelConsent(x, y, colw, garrett_setup.local_consent);
        const on = "Turn on manual protection";
        if (t.button(.{ .x = x, .y = y, .width = t.btnW(on, t.BTN_MD) + 20, .height = t.BTN_MD }, on, t.green, ui.sentinel.consent)) {
            store.pushCmd(store_mod.mkCmd(.sentinel_local_set, "on", "true"));
            ui.sentinel.consent = false;
        }
    }
    return y + t.BTN_MD + t.GAP * 2;
}

/// The cases that need nothing from the owner, a page at a time, newest first. Clear empties the list, not the
/// sentinel's record, so it asks once and what it cleared can be shown again. A program that waits is never here.
fn drawCaseList(store: *Store, s: *const garrett_setup.LocalSentinel, title: [:0]const u8, x: f32, y0: f32, colw: f32, whose: CaseList) f32 {
    const panel = &ui.sentinel;
    const list = s.settled();
    const n = @max(list.len, s.total -| s.waiting);
    flabel(x, y0, if (n > 0) t.z("{s} ({d})", .{ title, n }) else title);
    const asking = panel.clearing == whose and n > 0;
    const clear = "Clear";
    const cw = t.btnW(clear, 26);
    if (n > 0 and t.button(.{ .x = x + colw - cw, .y = y0 - 7, .width = cw, .height = 26 }, clear, t.blue, !asking)) panel.clearing = whose;
    var y = y0 + 26;
    if (asking) {
        y = helpPara("This empties the list. The sentinel keeps its own record, and you can show the cases again.", x, y, colw) + 4;
        const yes = if (n == 1) t.z("Clear 1 case", .{}) else t.z("Clear {d} cases", .{n});
        var actions = AccountButtons{ .x = x, .y = y, .width = colw };
        if (actions.button(yes, "Clear", t.red)) {
            var tb: [24]u8 = undefined;
            store.pushCmd(store_mod.mkCmd(.sentinel_clear, @tagName(whose), std.fmt.bufPrint(&tb, "{d}", .{s.newest()}) catch ""));
            panel.clearing = null;
            panel.page[@intFromEnum(whose)] = 0;
        }
        if (actions.button("Keep them", "Keep", t.blue)) panel.clearing = null;
        y = actions.y + t.BTN_MD + t.GAP;
    }
    if (n == 0) y = helpPara(if (s.cleared > 0) "No new cases since you cleared the list." else "No cases yet.", x, y, colw) + 4;

    const page = garrett_setup.Page.of(list.len, CASES_PAGE, panel.page[@intFromEnum(whose)]);
    y = drawSentinelCases(store, list[page.from..page.to], x, y, colw, whose);
    if (page.pages > 1) {
        const prev = "Previous";
        const next = "Next";
        const pw = t.btnW(prev, 28);
        const nw = t.btnW(next, 28);
        const at = t.z("Page {d} of {d}", .{ page.at + 1, page.pages });
        const aw: f32 = @floatFromInt(t.measure(at, 12));
        var go = page.at;
        if (t.button(.{ .x = x, .y = y, .width = pw, .height = 28 }, prev, t.blue, page.at > 0)) go -= 1;
        t.text(at, @intFromFloat(x + pw + 14), @intFromFloat(y + (28 - t.textH(12)) / 2), 12, t.fg_dim);
        if (t.button(.{ .x = x + pw + 14 + aw + 14, .y = y, .width = nw, .height = 28 }, next, t.blue, page.at + 1 < page.pages)) go += 1;
        panel.page[@intFromEnum(whose)] = go;
        y += 28 + t.GAP;
        if (page.at + 1 == page.pages and n > list.len) y = helpPara(t.z("These are the newest {d} of {d}.", .{ list.len, n }), x, y, colw) + 4;
    } else panel.page[@intFromEnum(whose)] = 0;
    if (s.cleared > 0) {
        const back = if (s.cleared == 1) t.z("Show 1 cleared case", .{}) else t.z("Show {d} cleared cases", .{s.cleared});
        if (t.buttonGhost(.{ .x = x, .y = y, .width = @min(colw, t.btnW(back, 28)), .height = 28 }, back, t.blue, true)) store.pushCmd(store_mod.mkCmd(.sentinel_clear, @tagName(whose), "show"));
        y += 28 + t.GAP;
    }
    return y + t.GAP;
}

/// Case cards: what was caught and what became of it, and for one that waits for the owner, its buttons.
fn drawSentinelCases(store: *Store, rows: []const garrett_setup.LocalSentinel.Row, x: f32, y0: f32, colw: f32, whose: CaseList) f32 {
    var y = y0;
    var pressed: ?usize = null;
    var answer: []const u8 = "";
    for (rows, 0..) |*r, i| {
        const waiting = r.waiting;
        const state = r.state();
        const has_summary = r.summary.len > 0;
        const h: f32 = 50 + @as(f32, if (has_summary) 18 else 0) + @as(f32, if (waiting) 32 else 0);
        const card: t.Rect = .{ .x = x, .y = y, .width = colw, .height = h };
        t.panelBordered(card, t.bg_dark, if (waiting) t.orange else t.border);
        const tx: i32 = @intFromFloat(x + 10);
        const tw: i32 = @intFromFloat(colw - 20);
        t.textClip(t.z("{s}{s}{s}  ({s})  {s}", .{ r.name.str(), if (r.computer.len > 0) " on " else "", r.computer.str(), r.level.str(), state }), tx, @intFromFloat(y + 8), 13, if (waiting) t.fg else t.fg_dim, tw);
        t.textClip(r.signals.str(), tx, @intFromFloat(y + 28), 11, t.comment, tw);
        var ky = y + 46;
        if (has_summary) {
            t.textClip(r.summary.str(), tx, @intFromFloat(ky), 11, t.fg_dim, tw);
            ky += 18;
        }
        if (waiting) {
            var bx = x + 10;
            const end = t.z("End it", .{});
            const go = t.z("Let it continue", .{});
            const mine = t.z("It is mine", .{});
            if (t.button(.{ .x = bx, .y = ky, .width = t.btnW(end, 24), .height = 24 }, end, t.red, true)) {
                pressed = i;
                answer = "stop";
            }
            bx += t.btnW(end, 24) + 8;
            if (t.button(.{ .x = bx, .y = ky, .width = t.btnW(go, 24), .height = 24 }, go, t.blue, true)) {
                pressed = i;
                answer = "release";
            }
            bx += t.btnW(go, 24) + 8;
            if (t.buttonGhost(.{ .x = bx, .y = ky, .width = t.btnW(mine, 24), .height = 24 }, mine, t.green, true)) {
                pressed = i;
                answer = "trust";
            }
        }
        y += h + 8;
    }
    if (pressed) |i| store.pushCmd(store_mod.mkCmd(if (whose == .account) .sentinel_cases_decide else .sentinel_local_decide, rows[i].key.str(), answer));
    return y + t.GAP;
}

fn drawGarrettSignedIn(store: *Store, g: *const GarrettSnap, x: f32, y0: f32, colw: f32) f32 {
    var y = y0;
    if (g.private) y = helpPara("Local mode is on: your own models do not use this plan or its credits.", x, y, colw) + t.GAP;
    y = drawAccountRows(store, x, y, colw);
    store.lock();
    const import_on = store.garrett_web_sync;
    store.unlock();
    if (t.checkbox(.{ .x = x, .y = y, .width = colw, .height = 26 }, "Import recent web chats on this computer", import_on)) {
        store.pushCmd(store_mod.mkCmd(.garrett_web_sync, "", if (import_on) "false" else "true"));
    }
    y += 30;
    y = helpPara("Saves read-only copies under Dashboard chats. Import stops when you turn it off, sign out or restart the app. Existing copies remain. Reply on the dashboard.", x, y, colw) + t.GAP;
    if (t.button(.{ .x = x, .y = y, .width = @min(colw, 180), .height = t.BTN_MD }, t.z("Open live agent logs", .{}), t.blue, true)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.logs));
    y += t.BTN_MD + t.GAP;
    if (t.button(.{ .x = x, .y = y, .width = @min(colw, 180), .height = t.BTN_MD }, t.z("Sign out", .{}), t.red, !g.busy)) store.pushCmd(store_mod.mkCmd(.garrett_remove, "", ""));
    y += t.BTN_MD + t.GAP;
    if (g.err_len > 0) y = helpPara(g.errStr(), x, y, colw) + t.GAP;
    return y;
}

/// What a frozen program needs from the owner, before anything else on the page.
fn drawSentinelWaiting(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const snap = sentinelSnap(store);
    if (snap.local.waiting + snap.cases.waiting == 0) return y0;
    flabel(x, y0, "WAITING FOR YOU");
    var y = helpPara("The sentinel paused these programs. They stay paused until you answer.", x, y0 + 22, colw) + 4;
    y = drawSentinelCases(store, snap.local.rows[0 .. snap.local.n - snap.local.settled().len], x, y, colw, .here);
    y = drawSentinelCases(store, snap.cases.rows[0 .. snap.cases.n - snap.cases.settled().len], x, y, colw, .account);
    return y;
}

/// Settings > Agent: the account, the sentinel's settings, and what it caught, each on its own sub-tab. The page opens on
/// the cases while a program waits for the owner, and otherwise where it was left.
fn drawAgentPage(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const waiting = sentinelWaiting(store);
    if (ui.agent_enter) {
        ui.agent_enter = false;
        if (waiting > 0) ui.agent_tab = .cases;
    }
    const labels = [_][:0]const u8{ "Account", "Sentinel", waitingLabel("Cases", waiting) };
    var sx = x;
    for (labels, std.enums.values(AgentTab)) |label, tab| {
        const w = t.tabW(label) + 12;
        if (t.tab(.{ .x = sx, .y = y0, .width = w, .height = t.rowH() }, label, ui.agent_tab == tab) and ui.agent_tab != tab) {
            ui.agent_tab = tab;
            ui.settings_scroll = 0;
            ui.sentinel.clearing = null;
        }
        sx += w + 6;
    }
    const y = y0 + t.rowH() + t.GAP;
    return switch (ui.agent_tab) {
        .account => drawGarrettRows(store, x, y, colw),
        .sentinel => drawSentinelTab(store, x, y, colw),
        .cases => drawCasesTab(store, x, y, colw),
    };
}

/// What the sentinels caught: first the programs that wait for an answer, then the rest, by where they were caught.
fn drawCasesTab(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const snap = sentinelSnap(store);
    const y = drawSentinelWaiting(store, x, y0 + 14, colw);
    if (!snap.local.read) return helpPara("Reading the sentinel on this computer...", x, y, colw) + t.GAP;
    const installed = snap.cases.settled().len > 0 or snap.cases.cleared > 0;
    const below = drawCaseList(store, &snap.local, if (installed) "ON THIS COMPUTER" else "CASES", x, y, colw, .here);
    return if (installed) drawCaseList(store, &snap.cases, "WHERE SENTINEL IS INSTALLED", x, below, colw, .account) else below;
}

fn drawSentinelTab(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const g = GarrettSnap.read(store);
    var y = y0 + 14;
    if (g.deployed and g.managed) return drawSentinelRows(store, x, y, colw);
    // Nobody is signed in (local mode): the sentinel this app runs needs no account.
    const snap = sentinelSnap(store);
    ui.sentinel.select(.manual);
    flabel(x, y, "SENTINEL");
    y = helpPara("Sentinel AI comes with an Agent Garrett plan: sign in under Account. Manual protection on this computer works without one.", x, y + 22, colw) + t.GAP;
    return drawManualSentinel(store, &snap.local, x, y, colw);
}

fn drawGarrettRows(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    const g = GarrettSnap.read(store);
    var y = y0 + 14;
    flabel(x, y, "AGENT GARRETT ACCOUNT");
    y += 22;
    t.text(t.z("{s}", .{if (g.busy) "Checking connection..." else if (g.deployed and g.managed) "Signed in to your Agent Garrett account" else if (g.deployed) "Existing connection retained" else "Sign in to your Agent Garrett account"}), @intFromFloat(x), @intFromFloat(y), 14, if (g.deployed) t.green else t.fg);
    y += 26;
    if (g.deployed and g.managed) return drawGarrettSignedIn(store, &g, x, y, colw);
    if (g.private) { // in hosted mode the window itself is this sign-in (drawSignIn)
        y = helpPara("Signing in does not change where your chats run. To run them on your account, switch back to Agent Garrett in Settings > Models.", x, y, colw) + t.GAP;
        y = drawBrowserSignIn(store, x, y, colw) + t.GAP;
    }
    const dash = t.z("Open Garrett dashboard", .{});
    const dw = @min(colw, t.btnW(dash, t.BTN_MD));
    if (t.button(.{ .x = x, .y = y, .width = dw, .height = t.BTN_MD }, dash, t.blue, !g.busy)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.dashboard));
    y += t.BTN_MD + t.GAP;
    y = helpPara("1. Sign in to Garrett with Cloudflare, activate Trial or Agent, and deploy your agent. 2. Generate an API key in the dashboard. 3. Paste the key here and sign in. The app checks access and discovers the tools automatically.", x, y, colw) + t.GAP;
    flabel(x, y, "GARRETT API KEY");
    y += 16;
    textField(.{ .x = x, .y = y, .width = colw, .height = t.FIELD_H }, &ui.s_garrett, ui.focus == .s_garrett, "gtt_... (key stays hidden)", .s_garrett);
    y += t.FIELD_H + t.GAP;
    const paste = t.z("Paste key / MCP config", .{});
    const pw = @min(colw, t.btnW(paste, t.BTN_MD));
    if (t.button(.{ .x = x, .y = y, .width = pw, .height = t.BTN_MD }, paste, t.blue, !g.busy)) {
        const text = clipboardText();
        if (garrett_setup.copiedKey(std.heap.page_allocator, text)) |key| {
            fieldSet(&ui.s_garrett, key);
            std.crypto.secureZero(u8, key);
            std.heap.page_allocator.free(key);
        } else {
            store.pushNotif("Paste your Garrett key", "Copy a generated gtt_ key or the agent-garrett MCP configuration from your dashboard.", 2);
        }
    }
    y += t.BTN_MD + t.GAP;
    const connect = t.zs(if (g.busy) "Checking..." else if (g.deployed) "Verify & replace key" else "Sign in");
    const cw = @min(colw, t.btnW(connect, t.BTN_MD));
    if (t.button(.{ .x = x, .y = y, .width = cw, .height = t.BTN_MD }, connect, t.green, !g.busy and garrett_setup.validKey(ui.s_garrett.str()))) {
        if (store.pushGarrettConnect(ui.s_garrett.str())) {
            std.crypto.secureZero(u8, &ui.s_garrett.buf);
            ui.s_garrett.clear();
            ui.focus = .none;
        } else store.pushNotif("Connection is busy", "Please try connecting again in a moment.", 2);
    }
    y += t.BTN_MD + t.GAP;
    if (g.deployed) {
        if (g.managed) y = helpPara(t.z("{d} tools discovered. Garrett is available to chat and swarms. Chat enables automatically after connecting; each swarm keeps its own opt-in.", .{g.tools}), x, y, colw) + t.GAP;
        if (t.button(.{ .x = x, .y = y, .width = @min(colw, 180), .height = t.BTN_MD }, t.z("Open live agent logs", .{}), t.blue, true)) store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.logs));
        y += t.BTN_MD + t.GAP;
        if (t.button(.{ .x = x, .y = y, .width = @min(colw, 180), .height = t.BTN_MD }, t.z("Sign out", .{}), t.red, !g.busy)) store.pushCmd(store_mod.mkCmd(.garrett_remove, "", ""));
        y += t.BTN_MD + t.GAP;
    }
    y = helpPara("Your plan, deployed agents, persistent memory, API keys, and agent settings stay in Garrett. Signing out here does not delete cloud agents or cancel billing. Website and identity protection keep running with the app closed on eligible plans.", x, y, colw) + t.GAP;
    if (g.err_len > 0) y = helpPara(g.errStr(), x, y, colw) + t.GAP;
    return y;
}

fn drawCfProfileCard(store: *Store, r: t.Rect, now_s: i64) f32 {
    var cfc = false;
    var cfp = false;
    var cfg = false;
    var nb: [96]u8 = undefined;
    var nn: usize = 0;
    var r2_seen = false;
    var r2_ok = false;
    var r2_busy = false;
    var r2_last: i64 = 0;
    var r2_err_n: usize = 0;
    {
        store.lock();
        defer store.unlock();
        cfc = store.cf_oauth_connected;
        cfp = store.cf_oauth_pending;
        cfg = store.cf_oauth_configured;
        nn = @min(store.cf_oauth_name_len, nb.len);
        @memcpy(nb[0..nn], store.cf_oauth_name[0..nn]);
        if (nn == 0) {
            nn = @min(store.cf_oauth_account_len, nb.len);
            @memcpy(nb[0..nn], store.cf_oauth_account[0..nn]);
        }
        r2_seen = store.cf_r2_seen;
        r2_ok = store.cf_r2_bucket_ok;
        r2_busy = store.cf_r2_busy;
        r2_last = store.cf_r2_last_ok;
        r2_err_n = store.cf_r2_err_len;
    }
    if (!cfg or !cfc) return 0; // nothing invites a Cloudflare login any more
    // The R2 line under the name: what the backup is doing, in one glance. Nothing when nothing is true.
    var agob: [24]u8 = undefined;
    var r2b: [64]u8 = undefined;
    var r2_line: []const u8 = "";
    if (cfc and r2_seen) {
        if (r2_busy) {
            r2_line = "backing up to R2...";
        } else if (r2_ok) {
            r2_line = if (r2_last > 0) (std.fmt.bufPrint(&r2b, "backed up to R2 {s}", .{agoStr(&agob, now_s - r2_last)}) catch "backed up to R2") else "first R2 backup pending";
        } else if (r2_err_n > 0) {
            r2_line = "backup: activate R2 on your dashboard";
        }
    }
    const foot_h: f32 = if (r2_line.len > 0) 62 else 48;
    const ca = t.Rect{ .x = r.x + 6, .y = r.y + r.height - foot_h + 4, .width = r.width - 12, .height = foot_h - 10 };
    const chot = t.hovering(ca) and ui.open_dd == .none;
    t.panelBordered(ca, if (chot) t.bg_hl else t.bg, t.border);
    if (cfc) {
        t.text(t.z("cloudflare", .{}), @intFromFloat(ca.x + 10), @intFromFloat(ca.y + 6), 10, t.comment);
        const who: [:0]const u8 = if (nn > 0) t.z("{s}", .{nb[0..nn]}) else t.z("connected", .{});
        t.textClip(who, @intFromFloat(ca.x + 10), @intFromFloat(ca.y + 19), 12, if (chot) t.blue else t.fg_dim, @intFromFloat(ca.width - 20));
        if (r2_line.len > 0) t.textClip(r2_line, @intFromFloat(ca.x + 10), @intFromFloat(ca.y + 34), 10, if (r2_busy) CF_ORANGE else t.comment, @intFromFloat(ca.width - 20));
    } else if (cfp) {
        // Pending stays CLICKABLE: an abandoned browser grant never clears the flag (there is no
        // timeout), so a dead card would wedge the login for the session. Re-issuing the command
        // just mints a fresh consent URL — idempotent server-side.
        t.textClip(t.z("waiting for cloudflare...", .{}), @intFromFloat(ca.x + 10), @intFromFloat(ca.y + 6), 12, t.orange, @intFromFloat(ca.width - 20));
        t.text(t.z("click to retry", .{}), @intFromFloat(ca.x + 10), @intFromFloat(ca.y + 21), 10, t.comment);
    } else {
        t.textClip(t.z("+ log in with cloudflare", .{}), @intFromFloat(ca.x + 10), @intFromFloat(ca.y + (ca.height - 12) / 2), 12, if (chot) t.blue else t.fg_dim, @intFromFloat(ca.width - 20));
    }
    if (chot) t.wantCursor(.pointing_hand);
    if (chot and rl.isMouseButtonPressed(.left)) {
        if (cfc) {
            setTab(.settings);
            ui.settings_page = 1;
            ui.settings_scroll = 0;
            ui.settings_h = 0;
        } else store.pushCmd(store_mod.mkCmd(.oauth_cf_login, "", ""));
    }
    return foot_h;
}

fn toggleDashboard(store: *Store) void {
    store.pushChatCmd(store_mod.mkChatCmd(.toggle_dashboard, "", ""));
    ui.chat_inner = .chat;
    ui.conv_scroll = 0;
    ui.c_renaming = false;
    ui.focus = .none;
    ui.chat_follow = true;
}

fn drawChatLeft(store: *Store, r: t.Rect, convs: []const store_mod.ConvRow, active: []const u8, now_s: i64, copy_n: usize, dashboard_open: bool) void {
    t.panelBordered(r, t.bg_dark, t.border);
    // INNER TABS: Chats | Tasks — the tasks live beside the conversations they mint, so a task's runs
    // are one click away from the chats they produced (the Tasks TOP tab remains the full manager).
    const tl_chats = t.z("Chats", .{});
    const tl_sched = t.z("Tasks", .{});
    var widths = [_]f32{ t.tabW(tl_chats), t.tabW(tl_sched) };
    t.fitTabs(&widths, 6, r.width - t.PAD_IN - 36);
    var tx: f32 = r.x + t.PAD_IN;
    if (t.tab(.{ .x = tx, .y = r.y + 6, .width = widths[0], .height = 26 }, tl_chats, ui.chats_inner == .chats)) ui.chats_inner = .chats;
    tx += widths[0] + 6;
    if (t.tab(.{ .x = tx, .y = r.y + 6, .width = widths[1], .height = 26 }, tl_sched, ui.chats_inner == .sched)) ui.chats_inner = .sched;
    if (t.chevron(.{ .x = r.x + r.width - 32, .y = r.y + 7, .width = CHAT_ARROW_W, .height = 24 }, false, "Hide left panel")) setChatPaneOpen(store, true, false);
    // The profile card claims the pane's bottom edge first (on BOTH inner tabs — it is a pane
    // fixture, not a list row); everything below lays out inside what is left.
    const foot_h = drawCfProfileCard(store, r, now_s);
    if (ui.chats_inner == .sched) {
        var rs = r;
        rs.height -= foot_h;
        drawChatsSchedList(store, rs);
        return;
    }
    const new_chat = t.Rect{ .x = r.x + 10, .y = r.y + 40, .width = r.width - 20, .height = 32 };
    if (dashboard_open) {
        if (t.buttonSolid(new_chat, "Back to chats", t.blue, true)) toggleDashboard(store);
    } else if (t.buttonSolid(new_chat, "+ New chat", t.blue, true)) {
        store.pushChatCmd(store_mod.mkChatCmd(.new_conv, "", ""));
        ui.c_renaming = false;
        ui.chat_follow = true;
    }
    var top: f32 = 79;
    if (copy_n > 0) {
        const toggle = t.Rect{ .x = new_chat.x, .y = r.y + top, .width = new_chat.width, .height = 26 };
        const label = t.z("Dashboard chats ({d})", .{copy_n});
        if (dashboard_open) {
            t.textClip(label, @intFromFloat(toggle.x + 4), @intFromFloat(toggle.y + 6), 13, t.fg, @intFromFloat(toggle.width - 4));
        } else if (t.buttonGhost(toggle, label, t.blue, true)) toggleDashboard(store);
        top += 30;
    }

    // SUB-CHATS never appear as top-level rail rows — they live as TABS inside their primary chat
    // (drawChatCenter's family strip). Filter once; every count/extent/hit walk below uses the same
    // filtered view so rows and pixels stay aligned.
    var shown: [store_mod.MAX_CONVS]store_mod.ConvRow = undefined;
    var shown_n: usize = 0;
    for (convs) |*cv| {
        if (!dashboard_open and store_mod.branchConvParts(cv.idStr()) != null) continue;
        shown[shown_n] = cv.*;
        shown_n += 1;
    }
    const rows = shown[0..shown_n];

    const list = t.Rect{ .x = r.x + 1, .y = r.y + top, .width = r.width - 2, .height = @max(0, r.height - top - 4 - foot_h) };
    const row_h: f32 = 42;
    const head_h: f32 = 22; // a tier heading, inserted ABOVE the first row of each group
    // Dating needs a wall clock, and the UI thread's only one is the poller's. Before its first pass (now_s
    // == 0) every row would land in the same bogus tier, so the rail simply stays undated for those first
    // frames rather than printing a group it would have to take back.
    const tz = localOffsetSecs();
    const dated = now_s > 0;

    // ROW HEIGHTS VARY NOW, so the scroll extent can't be convs.len * row_h. Count the headings first, with the
    // SAME tier walk the draw loop runs, and let both derive from it — the extent, the culling and the hit
    // rects have to agree or a click lands on the wrong chat.
    var heads: usize = 0;
    if (dated) {
        var prev: ?ConvTier = null;
        for (rows) |*cv| {
            const tier = convTier(cv.mtime_s, now_s, tz);
            if (prev == null or prev.? != tier) {
                heads += 1;
                prev = tier;
            }
        }
    }
    const total: f32 = @as(f32, @floatFromInt(rows.len)) * row_h + @as(f32, @floatFromInt(heads)) * head_h;
    const max_scroll = if (total > list.height) total - list.height else 0;
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(list)) ui.conv_scroll -= wheel * row_h;
    if (ui.conv_scroll < 0) ui.conv_scroll = 0;
    if (ui.conv_scroll > max_scroll) ui.conv_scroll = max_scroll;
    // The list's scrollbar: input BEFORE the rows so a drag moves them this frame, drawn AFTER them so the
    // thumb sits on top; while the cursor is on its track the rows under it are not hot (a thumb press is
    // not a row click).
    ui.conv_scroll = vScrollbarInput(list, total, ui.conv_scroll, &ui.conv_sb_drag, &ui.conv_sb_grab);
    const sb_busy = max_scroll > 0 and (ui.conv_sb_drag or t.hovering(vScrollbarTrack(list)));
    defer vScrollbarDraw(list, total, ui.conv_scroll, ui.conv_sb_drag);
    rl.beginScissorMode(@intFromFloat(list.x), @intFromFloat(list.y), @intFromFloat(list.width), @intFromFloat(list.height));
    defer rl.endScissorMode();
    const bot = r.y + r.height - 8 - foot_h;
    var yy: f32 = list.y - ui.conv_scroll;
    var prev_tier: ?ConvTier = null;
    for (rows) |*cv| {
        // The tier walk runs for EVERY row, culled or not — it is what positions everything below it. Only the
        // drawing and the input handling are skipped off-screen, and each advance of yy happens exactly once
        // whether or not its element was drawn, so the hit rects stay aligned with the pixels.
        if (dated) {
            const tier = convTier(cv.mtime_s, now_s, tz);
            if (prev_tier == null or prev_tier.? != tier) {
                prev_tier = tier;
                if (yy + head_h >= list.y and yy <= bot) {
                    t.text(convTierLabel(tier), @intFromFloat(r.x + 15), @intFromFloat(yy + 7), 10, t.comment);
                }
                yy += head_h;
            }
        }
        if (yy + row_h < list.y or yy > bot) { // cull, but keep advancing yy so offsets stay stable
            yy += row_h;
            continue;
        }
        const rr = t.Rect{ .x = r.x + 5, .y = yy, .width = r.width - 10, .height = row_h - 6 };
        const is_active = std.mem.eql(u8, cv.idStr(), active);
        // A row straddling the list edge is scissor-clipped to pixels the user can't see, but its
        // hit rect still extends past `bot` — right over the profile card. Hovering must mean the
        // VISIBLE list, or a click on the card also selects the hidden row beneath it.
        const hot = t.hovering(rr) and t.hovering(list) and !sb_busy;
        if (is_active) {
            t.panelBordered(rr, t.withAlpha(t.blue, 34), t.border);
            t.fillRect(@intFromFloat(rr.x + 1), @intFromFloat(rr.y + 7), 2, @intFromFloat(rr.height - 14), t.blue);
        } else if (hot) t.panel(rr, t.bg_hl);

        if (is_active and ui.c_renaming and !dashboard_open) {
            textField(.{ .x = rr.x + 4, .y = rr.y + 4, .width = rr.width - 8, .height = rr.height - 8 }, &ui.c_rename, ui.focus == .c_rename, "new title - Enter", .c_rename);
            if (ui.focus == .c_rename and rl.isKeyPressed(.enter) and ui.c_rename.len > 0) {
                store.pushChatCmd(store_mod.mkChatCmd(.rename_conv, cv.idStr(), ui.c_rename.str()));
                ui.c_renaming = false;
                ui.focus = .none;
            }
        } else {
            // Never show the raw conv id — it's a storage key, not a name. refreshConvs resolves a real title
            // (or the first message); a still-nameless conv reads as "New chat", not "c6a5a…".
            const title = if (cv.title_len > 0) cv.titleStr() else if (dashboard_open) "Dashboard chat" else "New chat";
            // Two lines, title over stamp. The rail is NARROW and the delete chip owns the right edge on hover,
            // so a right-aligned stamp would either collide with it or vanish under it; stacking keeps the date
            // visible at all times without stealing width from the title.
            var whenb: [16]u8 = undefined;
            const when = if (dated) fmtConvWhen(cv.mtime_s, now_s, tz, &whenb) else "";
            const ty: f32 = if (when.len > 0) rr.y + 5 else rr.y + (rr.height - 13) / 2;
            t.textClip(title, @intFromFloat(rr.x + 10), @intFromFloat(ty), 13, if (is_active) t.fg else t.fg_dim, @intFromFloat(rr.width - 44));
            if (when.len > 0) t.textClip(when, @intFromFloat(rr.x + 10), @intFromFloat(rr.y + 21), 10, t.comment, @intFromFloat(rr.width - 44));
            const xb = t.Rect{ .x = rr.x + rr.width - 28, .y = rr.y + (rr.height - 22) / 2, .width = 22, .height = 22 };
            if (hot and !t.hovering(xb)) t.wantCursor(.pointing_hand);
            if (hot and t.hovering(xb)) t.tip(xb, if (dashboard_open) "Remove the local copy and stop importing it. The dashboard chat stays." else "Delete local chat and branches. Work files, memories and cloud copies can remain.");
            if (hot and t.buttonGhost(xb, t.z("x", .{}), t.red, true)) {
                store.pushChatCmd(store_mod.mkChatCmd(.delete_conv, cv.idStr(), ""));
            } else if (hot and rl.isMouseButtonPressed(.left)) {
                if (dashboard_open) {
                    store.pushChatCmd(store_mod.mkChatCmd(.preview_dashboard, cv.idStr(), ""));
                    ui.chat_follow = true;
                    ui.focus = .none;
                } else if (is_active) {
                    // clicking the active row again edits its title in place
                    ui.c_renaming = true;
                    setField(&ui.c_rename, title);
                    ui.focus = .c_rename;
                } else {
                    store.pushChatCmd(store_mod.mkChatCmd(.select_conv, cv.idStr(), ""));
                    ui.chat_follow = true;
                    ui.c_renaming = false;
                }
            }
        }
        yy += row_h;
    }
    if (rows.len == 0) {
        _ = helpPara("Your conversations will appear here.", r.x + 13, list.y + 8, @max(1, r.width - 26));
    }
}

/// Fixed mono columns for wrapping: the chat body renders in the console font, so wrap width is exact.
fn monoCols(w: f32, size: i32) usize {
    const ten = t.measureMono(t.z("MMMMMMMMMM", .{}), size);
    const per = @as(f32, @floatFromInt(ten)) / 10.0;
    if (per <= 0.1) return 80;
    return @max(10, @as(usize, @intFromFloat(w / per)));
}

// ---- chat markdown: a small block renderer. ONE function does both measuring and drawing (draw flag)
// so the scroll math and the pixels can never disagree. Structure honored: fenced code blocks (panel +
// copy chip), headings, bullets, **bold** markers stripped; body text stays mono so wrap math is exact.

var clip_buf: [65536]u8 = undefined; // 64K: long answers / whole-conversation copies shouldn't truncate
var copy_flash_until: f64 = 0;

fn copyToClipboard(s: []const u8) void {
    const n = @min(s.len, clip_buf.len - 1);
    @memcpy(clip_buf[0..n], s[0..n]);
    clip_buf[n] = 0;
    rl.setClipboardText(clip_buf[0..n :0]);
}

fn markCopied() void {
    copy_flash_until = rl.getTime() + 1.2;
}

fn copyIsFresh() bool {
    return rl.getTime() < copy_flash_until;
}

fn bufAppend(buf: []u8, n: *usize, s: []const u8) void {
    const c = @min(s.len, buf.len - n.*);
    @memcpy(buf[n.*..][0..c], s[0..c]);
    n.* += c;
}

/// Copy the ENTIRE active conversation as plain text ("role: message" blocks) — the keyboard-reachable
/// copy (Ctrl+Shift+C) for people who want the whole chat, not one message. Built under the store lock
/// because the chat thread writes the message ring concurrently; roleLabel is copied immediately so its
/// shared format buffer can't be clobbered before it lands.
var conv_buf: [65536]u8 = undefined;
fn copyConversation(store: *Store) void {
    var n: usize = 0;
    store.lock();
    for (store.visibleMessages()) |*m| {
        bufAppend(&conv_buf, &n, roleLabel(m.role, m.textStr()));
        bufAppend(&conv_buf, &n, ": ");
        bufAppend(&conv_buf, &n, m.textStr());
        bufAppend(&conv_buf, &n, "\n\n");
    }
    store.unlock();
    if (n > 0) copyToClipboard(conv_buf[0..n]);
}

/// A tiny "copy" chip; returns true on click.
fn copyChip(x: f32, y: f32) bool {
    const r = t.Rect{ .x = x, .y = y, .width = 46, .height = 17 };
    const hot = t.hovering(r);
    const copied = copyIsFresh();
    // No background/border — just the bare "copy"/"copied" label that brightens on hover (user request).
    t.text(if (copied) t.z("copied", .{}) else t.z("copy", .{}), @intFromFloat(x + (if (copied) @as(f32, 4) else 9)), @intFromFloat(y + 2), 11, if (hot) t.fg else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// A SMALL copy chip that lives in a code block's top-right corner. Only drawn while the block is hovered
/// (the caller gates on it), so it stays out of the way until wanted. Returns true on click.
fn codeCopyChip(x: f32, y: f32) bool {
    const r = t.Rect{ .x = x, .y = y, .width = 44, .height = 17 };
    const hot = t.hovering(r);
    const copied = copyIsFresh();
    t.panelBordered(r, if (hot) t.bg_sel else t.bg_dark, if (hot) t.blue else t.border);
    t.text(if (copied) t.z("copied", .{}) else t.z("copy", .{}), @intFromFloat(x + (if (copied) @as(f32, 5) else 10)), @intFromFloat(y + 2), 10, if (hot) t.fg else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// The code block's raw content, from just after the opening fence line to the closing fence.
fn codeBlockSlice(text_: []const u8, from: usize, fence: md.Fence) []const u8 {
    var i = from;
    while (i < text_.len) {
        const nl = std.mem.indexOfScalarPos(u8, text_, i, '\n') orelse text_.len;
        const ln = std.mem.trimStart(u8, text_[i..nl], " ");
        if (md.fenceClose(ln, fence)) return text_[from..i];
        i = if (nl == text_.len) text_.len else nl + 1;
    }
    return text_[from..];
}

test "copy code preserves nested fences, indentation and unfinished streaming blocks" {
    const nested = "````markdown\n```zig\n  const n = 1;\n```\n````\nanswer";
    try std.testing.expectEqualStrings("```zig\n  const n = 1;\n```\n", codeBlockSlice(nested, 13, md.fenceOpen("````markdown").?));
    const tilde = "~~~text\r\n\talpha\r\n~~~\r\n";
    try std.testing.expectEqualStrings("\talpha\r\n", codeBlockSlice(tilde, 9, md.fenceOpen("~~~text").?));
    const streaming = "```zig\nconst x =";
    try std.testing.expectEqualStrings("const x =", codeBlockSlice(streaming, 7, md.fenceOpen("```zig").?));
}

// Chat line metrics — VARS, refreshed each frame from the text-scale settings so the reading surface's
// line advance grows with its glyphs (fixed-height chrome elsewhere keeps its constants; it has slack).
var MSG_LINE_H: f32 = 19;
var MSG_HEAD_H: f32 = 18;
const MSG_GAP_H: f32 = 12;
const MSG_HEADING_H: f32 = 24;
const MSG_FENCE_H: f32 = 6;
const MSG_HR_H: f32 = 12;
const MSG_MAX_LINES = 512;
const THUMB_H: f32 = 120; // fixed height of an attached-image thumbnail block reserved at the top of a message body

fn inView(v: t.Rect, y: f32, h: f32) bool {
    return y + h >= v.y and y <= v.y + v.height;
}

fn isConsoleMsg(text_: []const u8) bool {
    return std.mem.startsWith(u8, text_, "[console]\n");
}

const CONSOLE_CAP: usize = 24; // output rows a console card shows before a "+K more lines" footer (bounds a dump)

/// Draw (or, with draw=false, just measure) a folded shell result "[console]\n$ cmd\n<output>" as a styled
/// terminal CARD — the counterpart to the fenced-code panel, for the AI's RUN: door. Reuses the code-panel
/// shell (rounded, bordered, bg_hl@170 fill, mono rows), adding traffic-light dots + a "console" header, a
/// status-colored left accent bar, a "$" prompt + command, dim mono output (capped, with a "+K more lines"
/// footer), and a status dot/pill. `card_top` is the y after renderMsg's reserved MSG_HEAD_H row. Height
/// derives PURELY from the text (scan.parseConsole), so measure and draw never disagree.
fn renderConsole(view: t.Rect, card_top: f32, text_: []const u8, fsz: i32, draw: bool) f32 {
    var out: [MSG_MAX_LINES][]const u8 = undefined;
    const p = scan.parseConsole(text_, &out);
    const shown: usize = if (p.out_n == 0) 1 else @min(p.out_n, CONSOLE_CAP);
    const foot: f32 = if (p.out_n > CONSOLE_CAP) 18 else 0;
    // HDR(24)+PAD(8)+CMD_H(22)+DIV_GAP(8)+PAD_BOT(8) = 70 constant, plus the output rows + optional footer.
    const card_h = 70 + @as(f32, @floatFromInt(shown)) * MSG_LINE_H + foot;
    const advance = card_top + card_h + MSG_GAP_H;
    if (!draw or !inView(view, card_top, card_h)) return advance; // measure-only, or culled off-screen

    const bx = view.x + 8;
    const bw = @max(60, view.width - 16); // floor so a pathologically narrow view can't go negative-width
    const status_col: t.Color = switch (p.status) {
        .ok => t.green,
        .exit_fail => t.red,
        .timeout, .truncated => t.orange,
        .stopped => t.yellow,
    };
    // the code-family panel + a status-colored left accent bar (inset 7px top/bottom to clear the rounded corners)
    t.panelBordered(.{ .x = bx, .y = card_top, .width = bw, .height = card_h }, t.withAlpha(t.bg_hl, 170), t.border);
    t.fillRect(@intFromFloat(bx + 1), @intFromFloat(card_top + 7), 3, @intFromFloat(card_h - 14), t.withAlpha(status_col, 200));
    // header: traffic-light dots (always tri-color — the "this is a terminal" signifier) + a muted "console" label
    const cy: i32 = @intFromFloat(card_top + 12);
    rl.drawCircle(@intFromFloat(bx + 14), cy, 3.0, t.red);
    rl.drawCircle(@intFromFloat(bx + 26), cy, 3.0, t.yellow);
    rl.drawCircle(@intFromFloat(bx + 38), cy, 3.0, t.green);
    t.text(t.z("console", .{}), @intFromFloat(bx + 52), @intFromFloat(card_top + 7), 11, t.comment);
    t.hline(@intFromFloat(bx + 4), @intFromFloat(card_top + 24), @intFromFloat(bw - 8), t.withAlpha(t.border, 140));
    // header-right status: a quiet green dot on success, a labeled colored pill on failure. The pill is
    // clamped to stay right of the "console" header label — a long hex exit code (exit 0xC0000135) on a
    // narrow pane clips inside the pill instead of sliding over the header.
    const pill_max = bw - 114;
    if (p.isFail() and pill_max >= 34) {
        var pill_w: f32 = @floatFromInt(t.measure(t.zs(p.labelStr()), 10) + 26);
        if (pill_w > pill_max) pill_w = pill_max;
        const pill_x = bx + bw - 10 - pill_w;
        t.panel(.{ .x = pill_x, .y = card_top + 4, .width = pill_w, .height = 16 }, t.withAlpha(status_col, 40));
        rl.drawCircle(@intFromFloat(pill_x + 9), @intFromFloat(card_top + 12), 3.0, status_col);
        t.textClip(p.labelStr(), @intFromFloat(pill_x + 16), @intFromFloat(card_top + 6), 10, status_col, @intFromFloat(pill_w - 20));
    } else {
        // success — or a pane too narrow for any pill: the status dot alone (still status-colored)
        rl.drawCircle(@intFromFloat(bx + bw - 14), @intFromFloat(card_top + 12), 3.5, if (p.isFail()) status_col else t.green);
    }
    // command row: green "$" prompt + the bright command (single clipped mono line, the visual focus)
    const cmd_y: i32 = @intFromFloat(card_top + 32);
    t.textMono(t.z("$", .{}), @intFromFloat(bx + 14), cmd_y, fsz, t.green);
    t.textMonoClip(p.cmd, @intFromFloat(bx + 30), cmd_y, fsz, t.fg, @intFromFloat(bw - 44));
    t.hline(@intFromFloat(bx + 10), @intFromFloat(card_top + 58), @intFromFloat(bw - 20), t.withAlpha(t.border, 90));
    // output rows (dim mono, one clipped source-line each), or a "(no output)" placeholder
    const out_top = card_top + 62;
    if (p.out_n == 0) {
        t.textMonoClip("(no output)", @intFromFloat(bx + 14), @intFromFloat(out_top), fsz, t.comment, @intFromFloat(bw - 28));
    } else {
        var k: usize = 0;
        while (k < shown) : (k += 1) {
            t.textMonoClip(std.mem.trimEnd(u8, out[k], "\r"), @intFromFloat(bx + 14), @intFromFloat(out_top + @as(f32, @floatFromInt(k)) * MSG_LINE_H), fsz, t.fg_dim, @intFromFloat(bw - 28));
        }
    }
    if (foot > 0) {
        t.text(t.z("+{d} more lines", .{p.out_n - CONSOLE_CAP}), @intFromFloat(bx + 14), @intFromFloat(out_top + @as(f32, @floatFromInt(CONSOLE_CAP)) * MSG_LINE_H), 11, t.comment);
    }
    return advance;
}

/// Render (or just measure, draw=false) one message with lightweight markdown: fenced code blocks
/// (backdrop + copy chip), GFM tables (aligned columns), headings, horizontal rules, bullets, and inline
/// **bold** / `code` / <br> handled. ONE function measures AND draws (draw flag) so scroll math and pixels
/// can never disagree. Returns the y after the message.
fn isBlankLine(line: []const u8) bool {
    return std.mem.trim(u8, line, " \r\t\n").len == 0;
}

/// The lines of a message that are drawn: from its first line with something on it to its last. The blank ones around
/// them (left where a tool call was cut out of the reply, or written by the model) are no part of what it says, and drawn
/// they pushed the next row down the screen.
fn bodyLines(text: []const u8, buf: [][]const u8) []const []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (n == buf.len) break;
        if (n == 0 and isBlankLine(l)) continue;
        buf[n] = l;
        n += 1;
    }
    while (n > 0 and isBlankLine(buf[n - 1])) n -= 1;
    return buf[0..n];
}

test "blank lines around a message are not drawn; the ones inside it are kept" {
    var buf: [8][]const u8 = undefined;
    const got = bodyLines("\n  \r\nfirst\n\nsecond\n\n \n", &buf);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("first", got[0]);
    try std.testing.expect(isBlankLine(got[1]));
    try std.testing.expectEqualStrings("second", got[2]);
    try std.testing.expectEqual(@as(usize, 0), bodyLines("\n\n \t\n", &buf).len);
    try std.testing.expectEqual(@as(usize, 8), bodyLines("a\nb\nc\nd\ne\nf\ng\nh\ni\nj", &buf).len); // no more than fit
}

fn renderMsg(view: t.Rect, y0: f32, role: store_mod.ChatRole, text_in: []const u8, fsz: i32, draw: bool, cursor: bool, img: []const u8) f32 {
    var yy = y0;
    // A `/goal ...` message is a GOAL row: the label says "goal", its flags sit beside the label, and the body is
    // the goal itself - the slash command never shows. Decided here, so the measure and draw passes agree.
    const gview: ?GoalView = if (role == .user) goalView(text_in) else null;
    const text_ = if (gview) |g| g.body else text_in;
    // A folded shell result ("[console]\n$ cmd\n…") renders as a styled terminal CARD instead of plain prose.
    // renderConsole is reached HERE in BOTH the height-cache/measure pass and the draw pass (renderMsg is called
    // in each), so its height can't diverge. The card carries its own "console" header, so the outer role label
    // is suppressed for it — but the MSG_HEAD_H row is still reserved so the on-hover whole-message copy chip
    // (drawn by the caller at y0) sits clear of the card's status pill.
    const is_console = role == .cast_note and isConsoleMsg(text_);
    // A reply that was only tool calls has nothing to say here once they are drawn as their own rows: no row at all.
    if (role == .veil and !cursor and img.len == 0 and isBlankLine(text_)) return y0;
    if (draw and !is_console and inView(view, yy, MSG_HEAD_H)) {
        // The name stands alone, with no mark beside it. The LIVE reply (cursor=true only on the streaming
        // message) carries the thought dots after the name, paced by real stream activity (see thinkEnergy).
        const lx = view.x + 14;
        if (gview) |g| {
            const gl = t.z("goal", .{});
            t.text(gl, @intFromFloat(lx), @intFromFloat(yy), 11, t.orange);
            if (g.flags.len > 0) t.textClip(g.flags, @intFromFloat(lx + @as(f32, @floatFromInt(t.measure(gl, 11))) + 10), @intFromFloat(yy), 11, t.comment, @intFromFloat(@max(40, view.width - 120)));
        } else t.text(roleLabel(role, text_), @intFromFloat(lx), @intFromFloat(yy), 11, roleColor(role));
        if (cursor and role == .veil) drawThinkingActivity(lx + @as(f32, @floatFromInt(t.measure(roleLabel(role, text_), 11))) + 14, yy);
    }
    yy += MSG_HEAD_H;
    if (is_console) return renderConsole(view, yy, text_, fsz, draw);
    // ATTACHED IMAGE: a FIXED THUMB_H-tall block reserved at the top of the message body. Its reserved height
    // depends ONLY on img.len>0 — NOT on whether a texture actually decoded — so the measure pass (draw=false)
    // and the draw pass advance yy identically and scroll math never drifts. On the DRAW pass only we fetch a
    // cached texture (msgThumb, main/GL thread) and blit it aspect-scaled into the block; a decode failure draws
    // a subtle bordered placeholder of the same reserved size.
    if (img.len > 0) {
        if (draw and inView(view, yy, THUMB_H)) {
            const bx = view.x + 8;
            const maxw = @max(1.0, view.width - 40); // cap thumbnail width to the reading band
            const th = msgThumb(img);
            if (th.tex) |tex| {
                const iw: f32 = @floatFromInt(@max(1, th.w));
                const ih: f32 = @floatFromInt(@max(1, th.h));
                var dw = iw * (THUMB_H / ih);
                if (dw > maxw) dw = maxw;
                const src = t.Rect{ .x = 0, .y = 0, .width = iw, .height = ih };
                const dst = t.Rect{ .x = bx, .y = yy, .width = dw, .height = THUMB_H };
                rl.drawTexturePro(tex, src, dst, .{ .x = 0, .y = 0 }, 0, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
            } else {
                const pw = @min(maxw, THUMB_H * 1.4);
                t.panelBordered(.{ .x = bx, .y = yy, .width = pw, .height = THUMB_H }, t.withAlpha(t.bg_hl, 120), t.border);
                t.text(t.z("image", .{}), @intFromFloat(bx + 10), @intFromFloat(yy + THUMB_H / 2 - 6), 11, t.comment);
            }
        }
        yy += THUMB_H + 6; // advance in BOTH passes (parity) — reserved whenever img.len>0
    }
    const dim = role == .cast_note or role == .thought;

    // split into a line array so multi-line constructs (tables, code) can be grouped with lookahead
    var line_buf: [MSG_MAX_LINES][]const u8 = undefined;
    const lines = bodyLines(text_, &line_buf);
    const n = lines.len;

    // RSVP (draw pass of the row being typed out): the line that holds the anchored word. It is the last line
    // with text when that line's last word is finished. While that word is still being typed the anchored word
    // is the one before it, which is on the line above when the typed word stands alone on its line.
    var rv_line: usize = std.math.maxInt(usize);
    var rv_how: RvMark = .none;
    if (draw and rv_draw != .off) {
        var last = n;
        while (last > 0 and std.mem.trim(u8, lines[last - 1], " \r\t").len == 0) last -= 1;
        if (last > 0) {
            const whole = rv_draw == .whole or last < n or rsvp.isSpace(text_[text_.len - 1]);
            if (whole) {
                rv_line = last - 1;
                rv_how = .last;
            } else {
                var probe: md.Inline = .{};
                md.parseInline(&probe, inlineSrc(std.mem.trim(u8, lines[last - 1], " \r\t")));
                if (rsvp.pick(probe.text[0..probe.text_len], true) != null) {
                    rv_line = last - 1;
                    rv_how = .before_last;
                } else {
                    var prev = last - 1;
                    while (prev > 0 and std.mem.trim(u8, lines[prev - 1], " \r\t").len == 0) prev -= 1;
                    if (prev > 0) {
                        rv_line = prev - 1;
                        rv_how = .last;
                    }
                }
            }
        }
    }
    defer rv_mark = .none;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const raw = lines[i];
        const tl = std.mem.trim(u8, raw, " \r\t");
        rv_mark = if (i == rv_line) rv_how else .none;
        // fenced code block — rendered as ONE padded panel (top/bottom + left inset so text never touches the
        // border) with a small copy chip tucked in the top-right corner that only appears while the block is
        // hovered. The whole block is grouped by lookahead to the closing fence so height is exact in both the
        // measure and draw passes.
        if (md.fenceOpen(tl)) |fence| {
            var j = i + 1;
            while (j < n and !md.fenceClose(lines[j], fence)) : (j += 1) {}
            const pad_v: f32 = 10;
            const header_h = MSG_LINE_H + 8;
            const bx = view.x + 8;
            const bw = @max(1, view.width - 16);
            const code_cols: usize = @intFromFloat(@max(1, @floor(@max(1, bw - 28) / @max(1, t.measureMonoF("M", fsz)))));
            var rows: usize = 0;
            for (lines[i + 1 .. j]) |line| {
                var rest = std.mem.trimEnd(u8, line, "\r");
                rows += 1;
                while (rest.len > 0) {
                    rest = rest[md.codeChunk(rest, code_cols)..];
                    if (rest.len > 0) rows += 1;
                }
            }
            const block_h = header_h + pad_v * 2 + @as(f32, @floatFromInt(rows)) * MSG_LINE_H;
            if (draw and inView(view, yy, block_h)) {
                const block = t.Rect{ .x = bx, .y = yy, .width = bw, .height = block_h };
                t.panelBordered(block, t.withAlpha(t.bg_hl, 170), t.border);
                const lang = std.mem.trim(u8, tl[fence.len..], " \r\t");
                t.textClip(if (lang.len > 0) lang else "code", @intFromFloat(bx + 14), @intFromFloat(yy + 7), 11, t.fg_dim, @intFromFloat(@max(1, bw - 80)));
                t.hline(@intFromFloat(bx + 1), @intFromFloat(yy + header_h), @intFromFloat(@max(1, bw - 2)), t.border);
                var cy = yy + header_h + pad_v;
                for (lines[i + 1 .. j]) |line| {
                    var rest = std.mem.trimEnd(u8, line, "\r");
                    if (rest.len == 0) cy += MSG_LINE_H;
                    while (rest.len > 0) {
                        const take = md.codeChunk(rest, code_cols);
                        if (inView(view, cy, MSG_LINE_H)) t.textMonoClip(rest[0..take], @intFromFloat(bx + 14), @intFromFloat(cy), fsz, t.cyan, @intFromFloat(@max(1, bw - 28)));
                        rest = rest[take..];
                        cy += MSG_LINE_H;
                    }
                }
                if (bw >= 80 and t.hovering(view)) {
                    const off = @intFromPtr(lines[i].ptr) - @intFromPtr(text_.ptr);
                    const from = @min(off + lines[i].len + 1, text_.len);
                    if (codeCopyChip(bx + bw - 46, yy + 6)) {
                        copyToClipboard(codeBlockSlice(text_, from, fence));
                        markCopied();
                    }
                }
            }
            yy += block_h + 6; // a little breathing room below the block
            i = j; // the for-loop's i += 1 resumes after the closing fence
            continue;
        }
        // horizontal rule
        if (md.isHr(tl)) {
            if (draw and inView(view, yy, MSG_HR_H)) t.fillRect(@intFromFloat(view.x + 14), @intFromFloat(yy + MSG_HR_H / 2), @intFromFloat(view.width - 28), 1, t.border);
            yy += MSG_HR_H;
            continue;
        }
        // GFM table: a pipe row whose NEXT line is the |---|---| separator
        if (md.hasPipe(tl) and i + 1 < n and md.isTableSep(std.mem.trim(u8, lines[i + 1], " \r\t"))) {
            var j = i;
            while (j < n and md.hasPipe(std.mem.trim(u8, lines[j], " \r\t"))) : (j += 1) {}
            yy = renderTable(view, yy, lines[i..j], fsz, draw);
            i = j - 1; // for-loop adds 1
            continue;
        }
        // heading — a real hierarchy: bold face, sized by level, wrapped (never clipped), and an anchoring
        // hairline under h1/h2. The whole heading parses through the span grammar, so inline `code` or
        // emphasis inside a heading renders instead of leaking markers.
        if (std.mem.startsWith(u8, tl, "#")) {
            var lvl: u8 = 0;
            var h = tl;
            while (h.len > 0 and h[0] == '#' and lvl < 6) {
                h = h[1..];
                lvl += 1;
            }
            h = std.mem.trimStart(u8, h, " ");
            const hsz: i32 = switch (lvl) {
                1 => 22,
                2 => 19,
                3 => 17,
                else => 15,
            };
            const hlh: f32 = @round((@as(f32, @floatFromInt(hsz)) + 6) * t.uiScale());
            var il: md.Inline = .{};
            md.parseInline(&il, h);
            yy += 9; // top lead separates the section from the prose above
            const hcolor = if (lvl >= 5) t.fg_dim else t.fg;
            yy = renderInline(view, yy, &il, hsz, hlh, draw, hcolor, .strong, 0, 0);
            if (lvl <= 2) {
                if (draw and inView(view, yy, 8)) t.fillRect(@intFromFloat(view.x + 14), @intFromFloat(yy + 2), @intFromFloat(view.width - 28), 1, t.withAlpha(t.border, 200));
                yy += 7;
            } else {
                yy += 2;
            }
            continue;
        }
        // blockquote (used for the model's reasoning): dim text with a left accent bar
        if (std.mem.startsWith(u8, tl, ">")) {
            var il: md.Inline = .{};
            md.parseInline(&il, std.mem.trimStart(u8, tl[1..], " "));
            const y_before = yy;
            yy = renderInline(view, yy, &il, fsz, MSG_LINE_H, draw, t.comment, .ui, 6, 6);
            if (draw and inView(view, y_before, yy - y_before)) t.fillRect(@intFromFloat(view.x + 10), @intFromFloat(y_before - 1), 2, @intFromFloat(yy - y_before - MSG_LINE_H + 2), t.comment);
            continue;
        }
        if (tl.len == 0) {
            // A paragraph break, however many blank lines the model wrote: a run of them left a hole in the chat.
            if (!isBlankLine(lines[i - 1])) yy += @round(MSG_LINE_H * 0.6);
            continue;
        }
        // bullet / task / ordered-list / prose — all through the span grammar, with NESTED indent levels,
        // accent-colored markers, and a hanging indent so wrapped lines align under their own text.
        const is_bullet = std.mem.startsWith(u8, tl, "- ") or std.mem.startsWith(u8, tl, "* ") or std.mem.startsWith(u8, tl, "+ ");
        var ord_len: usize = 0; // "N. " / "N) " (up to a couple of digits)
        if (!is_bullet) {
            var k: usize = 0;
            while (k < tl.len and k < 3 and tl[k] >= '0' and tl[k] <= '9') k += 1;
            if (k > 0 and k + 1 < tl.len and (tl[k] == '.' or tl[k] == ')') and tl[k + 1] == ' ') ord_len = k + 2;
        }
        if (is_bullet or ord_len > 0) {
            // nesting depth from leading whitespace (2 spaces or one tab per level, capped)
            var depth: usize = 0;
            {
                var spaces: usize = 0;
                for (raw) |rc| {
                    if (rc == ' ') spaces += 1 else if (rc == '\t') spaces += 2 else break;
                }
                depth = @min(spaces / 2, 3);
            }
            const dpx: f32 = @floatFromInt(depth * 16);
            var src = if (is_bullet) tl[2..] else md.planStep(tl[ord_len..]);
            // task-list checkbox: "- [ ] " / "- [x] "
            var task: u8 = 0; // 0 = none, 1 = open, 2 = done
            if (is_bullet and src.len >= 3 and src[0] == '[' and src[2] == ']' and (src.len == 3 or src[3] == ' ')) {
                if (src[1] == ' ') task = 1;
                if (src[1] == 'x' or src[1] == 'X') task = 2;
                if (task != 0) src = std.mem.trimStart(u8, src[3..], " ");
            }
            var il: md.Inline = .{};
            md.parseInline(&il, src);
            var marker_w: f32 = 16;
            if (ord_len > 0) {
                const mz = t.zs(tl[0..ord_len]);
                marker_w = @max(16, @as(f32, @floatFromInt(t.measureStyled(mz, fsz, .ui))) + 4);
            }
            const y_row = yy;
            yy = renderInline(view, yy, &il, fsz, MSG_LINE_H, draw, if (dim) t.fg_dim else (if (task == 2) t.fg_dim else t.fg), .ui, dpx + marker_w, dpx + marker_w);
            if (draw and inView(view, y_row, MSG_LINE_H)) {
                const mx = view.x + 14 + dpx;
                if (task != 0) {
                    // a real checkbox: bordered square, filled + checked when done
                    const bx2 = mx;
                    const by2 = y_row + (MSG_LINE_H - 11) / 2;
                    if (task == 2) {
                        t.panel(.{ .x = bx2, .y = by2, .width = 11, .height = 11 }, t.blue);
                        rl.drawLineEx(.{ .x = bx2 + 2.5, .y = by2 + 5.5 }, .{ .x = bx2 + 4.5, .y = by2 + 8 }, 1.6, t.bg);
                        rl.drawLineEx(.{ .x = bx2 + 4.5, .y = by2 + 8 }, .{ .x = bx2 + 8.5, .y = by2 + 3 }, 1.6, t.bg);
                    } else {
                        t.panelBordered(.{ .x = bx2, .y = by2, .width = 11, .height = 11 }, t.withAlpha(t.bg_hl, 120), t.comment);
                    }
                } else if (ord_len > 0) {
                    t.textStyled(t.zs(tl[0..ord_len]), mx, y_row, fsz, t.blue, .ui);
                } else {
                    // marker glyph alternates by depth: • ◦ • ◦ (both in the font atlas)
                    const glyph = if (depth % 2 == 1) t.z("\u{25E6}", .{}) else t.z("\u{2022}", .{});
                    t.textStyled(glyph, mx + 2, y_row, fsz, t.blue, .ui);
                }
            }
            continue;
        }
        // plain prose paragraph
        var il: md.Inline = .{};
        md.parseInline(&il, tl);
        yy = renderInline(view, yy, &il, fsz, MSG_LINE_H, draw, if (dim) t.fg_dim else t.fg, .ui, 0, 0);
    }
    if (cursor and draw and @mod(rl.getTime(), 1.0) < 0.6) {
        t.textMono(t.z("|", .{}), @intFromFloat(view.x + 14), @intFromFloat(yy - MSG_LINE_H + 2), fsz, t.magenta);
    }
    return yy + MSG_GAP_H;
}

/// The chat composer's soft character budget for the current (input) model. A small 8B-class model degrades on
/// long prompts while a frontier one shrugs them off, so the limit is sensed from the model's tier: small → 500,
/// mid → 2000, large/frontier → 4000. It only warns (the [4096]u8 buffer is the hard cap), and it's the reason
/// the composer buffer was grown past the old 1200 — so a big model's budget is actually reachable.
fn inputCharLimit(tier: catalog.Tier) usize {
    return switch (tier) {
        .small => 500,
        .mid => 2000,
        .large => 4000,
    };
}

/// The tier the composer budgets for. A hosted chat runs on the Agent Garrett models, frontier models: the desk's own
/// chat setting is then a leftover the server overrides (a fresh install's says Ollama gpt-oss:20b), so sensing it
/// warned at 500 characters as if a small local model would read the message. In private mode that setting is the model.
fn composerTier(store: *Store) catalog.Tier {
    store.lock();
    defer store.unlock();
    if (!store.mode.private) return .large;
    return catalog.senseModel(store.settings.chatModel(), store.settings.chat_kind == 0).tier;
}

/// The horizontal-scroll offset (px) for chat table `id` — a tiny content-keyed FIFO so each wide table keeps
/// its own scroll across frames (and across vertical scroll / stream-settle). Draw-pass only (mutates ui). A
/// brand-new id evicts the oldest slot.
fn tblScrollOff(id: u64) *f32 {
    for (&ui.tbl_hscroll) |*s| {
        if (s.id == id) return &s.off;
    }
    var k: usize = ui.tbl_hscroll.len - 1;
    while (k > 0) : (k -= 1) ui.tbl_hscroll[k] = ui.tbl_hscroll[k - 1];
    ui.tbl_hscroll[0] = .{ .id = id, .off = 0 };
    return &ui.tbl_hscroll[0].off;
}

/// Fetch (or decode-and-cache) a THUMB_H-tall texture for the image at `path`, for the transcript thumbnail.
/// MAIN/GL THREAD ONLY — raylib texture ops must never run off the render thread, and only renderMsg's DRAW
/// pass calls this. Returns the cached MsgThumb (tex may still be null if the file won't decode → the caller
/// draws a placeholder). Path-keyed FIFO like tblScrollOff: a miss evicts + unloads the oldest slot.
fn msgThumb(path: []const u8) *Ui.MsgThumb {
    const id = std.hash.Wyhash.hash(0, path);
    for (&ui.msg_thumbs) |*s| {
        if (s.id == id) return s;
    }
    // MISS: shift the FIFO down and unload the texture in the slot we're about to reuse (the LRU-oldest).
    const last = ui.msg_thumbs.len - 1;
    if (ui.msg_thumbs[last].tex) |old| rl.unloadTexture(old);
    var k: usize = last;
    while (k > 0) : (k -= 1) ui.msg_thumbs[k] = ui.msg_thumbs[k - 1];
    ui.msg_thumbs[0] = .{ .id = id, .tex = null, .w = 0, .h = 0 };
    const slot = &ui.msg_thumbs[0];
    // decode → resize to THUMB_H tall → upload. A failed load leaves tex=null (cached, so we don't re-decode a
    // bad/missing path every frame); the caller draws the placeholder box.
    var zbuf: [520]u8 = undefined;
    if (path.len == 0 or path.len >= zbuf.len) return slot;
    const zp = std.fmt.bufPrintZ(&zbuf, "{s}", .{path}) catch return slot;
    var img = rl.loadImage(zp) catch return slot;
    if (!rl.isImageValid(img)) {
        rl.unloadImage(img);
        return slot;
    }
    const th: i32 = @intFromFloat(THUMB_H);
    if (img.height > 0 and img.height != th) {
        var tw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(img.width)) * (THUMB_H / @as(f32, @floatFromInt(img.height)))));
        if (tw < 1) tw = 1;
        if (tw > 1024) tw = 1024; // clamp width for a pathologically wide source (drawTexturePro re-caps to the view)
        rl.imageResize(&img, tw, th);
    }
    const tex = rl.loadTextureFromImage(img) catch {
        rl.unloadImage(img);
        return slot;
    };
    rl.unloadImage(img);
    slot.tex = tex;
    slot.w = tex.width;
    slot.h = tex.height;
    return slot;
}

/// Render a GFM table (rows include the |---| separator, which is skipped) as aligned mono columns at their
/// NATURAL width. When the table is wider than the message band it SCROLLS HORIZONTALLY — Shift+wheel over the
/// table pans it, and a draggable scrollbar sits under it — instead of shrinking columns and amputating cells
/// with "..". Each table keeps its own offset (keyed by a content hash). Rows that fit are drawn as before.
fn renderTable(view: t.Rect, y0: f32, rows: []const []const u8, fsz: i32, draw: bool) f32 {
    var yy = y0;
    const MAXC = 10;
    var colw: [MAXC]usize = [_]usize{0} ** MAXC;
    var ncols: usize = 0;
    var header_bytes: []const u8 = "";
    var nrows: usize = 0;
    // pass 1: NATURAL column widths (bytes ~ mono chars). No shrink-to-fit — an over-wide table scrolls.
    for (rows) |row| {
        const tl = std.mem.trim(u8, row, " \r\t");
        if (md.isTableSep(tl)) continue;
        if (header_bytes.len == 0) header_bytes = tl; // the first data row (header) keys this table's scroll
        nrows += 1;
        var it = std.mem.splitScalar(u8, md.tableInner(tl), '|');
        var ci_: usize = 0;
        while (it.next()) |cell| {
            if (ci_ >= MAXC) break;
            var cb: [256]u8 = undefined;
            const cl = md.cleanInline(&cb, cell);
            if (cl > colw[ci_]) colw[ci_] = cl;
            ci_ += 1;
        }
        if (ci_ > ncols) ncols = ci_;
    }
    if (ncols == 0) return yy;
    const char_w = @max(1, t.measureMono("M", fsz));
    const cw_f: f32 = @floatFromInt(char_w);
    // avail_chars = how many mono chars are visible (the horizontal draw window). Overflow is judged in PIXELS
    // against the SAME band the scroll extent uses (view.width - 28), so a table that overflows always gets a
    // real scroll range — no near-fit window where the thumb would fill the track and then travel backwards.
    const avail_chars: usize = @intCast(@max(16, @divTrunc(@as(i32, @intFromFloat(view.width - 40)), char_w)));
    var natural_chars: usize = 3 * (ncols - 1);
    for (colw[0..ncols]) |cw| natural_chars += cw;
    const natural_px: f32 = @as(f32, @floatFromInt(natural_chars)) * cw_f;
    const inner_px: f32 = view.width - 28;
    const h_over = natural_px > inner_px;
    const hmax: f32 = if (h_over) @max(0, natural_px - inner_px + 8) else 0;
    const hbar_h: f32 = if (h_over) 9 else 0;
    const table_h: f32 = @as(f32, @floatFromInt(nrows)) * MSG_LINE_H;
    // Only an ON-SCREEN table touches the scroll FIFO / handles input — else >4 wide tables in one conversation
    // would evict each other's offsets every frame (yy is still y0 here; pass 2 advances it below).
    const tbl_visible = inView(view, yy, table_h + hbar_h);
    const tbl_id: u64 = std.hash.Wyhash.hash(@intCast(ncols), header_bytes);
    var off_ptr: ?*f32 = null;
    var hoff: f32 = 0;
    if (draw and h_over and tbl_visible) {
        off_ptr = tblScrollOff(tbl_id);
        hoff = off_ptr.?.*;
        // Shift+wheel pans the hovered table (plain wheel still scrolls the chat — see drawChat's wheel guard)
        const trect = t.Rect{ .x = view.x + 8, .y = yy - 2, .width = view.width - 16, .height = table_h + hbar_h };
        const shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
        const wheel = rl.getMouseWheelMove();
        if (shift and wheel != 0 and t.hovering(trect)) hoff -= wheel * cw_f * 3;
    }

    // pass 2: draw each non-separator row. Overflowing tables draw only the VISIBLE slice at the h-offset (no
    // per-row scissor: the chat body scissor clips the sides and textMonoClip caps the right edge).
    var header = true;
    var body_row: usize = 0; // zebra counter (data rows only)
    for (rows) |row| {
        const tl = std.mem.trim(u8, row, " \r\t");
        if (md.isTableSep(tl)) continue;
        var lb: [4096]u8 = undefined;
        var w: usize = 0;
        var it = std.mem.splitScalar(u8, md.tableInner(tl), '|');
        var ci_: usize = 0;
        while (it.next()) |cell| {
            if (ci_ >= ncols or w >= lb.len - 4) break;
            if (ci_ > 0) {
                const sep = " | ";
                @memcpy(lb[w .. w + sep.len], sep);
                w += sep.len;
            }
            var cb: [256]u8 = undefined;
            const cl = md.cleanInline(&cb, cell);
            const take = @min(cl, lb.len - w);
            @memcpy(lb[w .. w + take], cb[0..take]);
            w += take;
            // pad to the natural column width (skip padding the final column)
            if (ci_ + 1 < ncols and colw[ci_] > cl) {
                const pad = @min(colw[ci_] - cl, lb.len - w);
                @memset(lb[w .. w + pad], ' ');
                w += pad;
            }
            ci_ += 1;
        }
        if (draw and inView(view, yy, MSG_LINE_H)) {
            if (header) {
                t.fillRect(@intFromFloat(view.x + 8), @intFromFloat(yy - 2), @intFromFloat(view.width - 16), @intFromFloat(MSG_LINE_H), t.withAlpha(t.bg_hl, 130));
            } else if (body_row % 2 == 1) {
                // zebra striping: alternate data rows get a whisper of fill so wide tables stay scannable
                t.fillRect(@intFromFloat(view.x + 8), @intFromFloat(yy - 2), @intFromFloat(view.width - 16), @intFromFloat(MSG_LINE_H), t.withAlpha(t.bg_hl, 55));
            }
            const col = if (header) t.fg else t.fg_dim;
            if (h_over) {
                const start: usize = @min(w, @as(usize, @intFromFloat(@max(0, hoff) / cw_f)));
                const end: usize = @min(w, start + avail_chars + 4);
                const x_draw = view.x + 14 - hoff + @as(f32, @floatFromInt(start)) * cw_f;
                const right = view.x + view.width - 14;
                if (end > start and x_draw < right) t.textMonoClip(lb[start..end], @intFromFloat(x_draw), @intFromFloat(yy), fsz, col, @intFromFloat(@max(0, right - x_draw)));
            } else {
                t.textMonoClip(lb[0..w], @intFromFloat(view.x + 14), @intFromFloat(yy), fsz, col, @intFromFloat(view.width - 26));
            }
        }
        yy += MSG_LINE_H;
        if (!header) body_row += 1;
        header = false;
    }

    // horizontal scrollbar under the table (draw pass, overflow + on-screen only) — click/drag the track to pan
    if (draw and h_over and tbl_visible) {
        const track = t.Rect{ .x = view.x + 8, .y = yy + 1, .width = view.width - 16, .height = 6 };
        const h_hot = t.hovering(track);
        if (h_hot) t.panel(track, t.withAlpha(t.border, t.SB_IDLE_A));
        const thumb_w = @max(28.0, track.width * (inner_px / natural_px));
        const travel = track.width - thumb_w;
        if (rl.isMouseButtonPressed(.left) and t.hovering(track)) ui.tbl_hgrab = tbl_id;
        if (!rl.isMouseButtonDown(.left) and ui.tbl_hgrab == tbl_id) ui.tbl_hgrab = 0;
        if (ui.tbl_hgrab == tbl_id and travel > 0) {
            const rel = std.math.clamp((rl.getMousePosition().x - track.x - thumb_w / 2) / travel, 0.0, 1.0);
            hoff = rel * hmax;
        }
        if (t.hovering(track)) t.wantCursor(.pointing_hand);
        if (hoff < 0) hoff = 0;
        if (hoff > hmax) hoff = hmax;
        const hx = if (hmax > 0) track.x + (hoff / hmax) * travel else track.x;
        t.panel(.{ .x = hx, .y = track.y, .width = thumb_w, .height = track.height }, t.withAlpha(t.fg_dim, if (h_hot) t.SB_HOT_A else t.SB_IDLE_A));
        if (off_ptr) |p| p.* = hoff; // persist the (possibly dragged / clamped) offset
    }
    yy += hbar_h;
    return yy + 4;
}

// ---- the styled-span text engine ------------------------------------------------------------------------
// mdutil.parseInline turns a source line into display bytes + style runs; this lays them out with REAL
// typography: per-span faces (bold/italic/mono), inline-code chips, clickable underlined links, and proper
// word wrap with hanging indents — across every font size and weight. ONE code path measures AND draws
// (draw flag), so scroll math and pixels can never disagree; hostile input (2KB spaceless runs, marker
// storms) char-splits and never crashes.

/// Which face a span renders in. Headings pass base=.strong so every child span stays bold.
fn spanKind(st: md.Style, base: t.FontKind) t.FontKind {
    if (st.code) return .mono;
    if (base == .strong) return .strong;
    if (st.bold) return .strong;
    if (st.italic) return .em;
    return .ui;
}

fn spanColor(st: md.Style, base: t.Color) t.Color {
    if (st.link) return t.blue;
    if (st.code) return t.teal;
    return base;
}

/// Draw one measured piece of a row (a word fragment in a single style) + its decorations. Pure pixels —
/// the caller already did the layout math. `w` is the piece's measured advance.
fn drawPieceDecorated(il: *const md.Inline, sp: md.Span, z: [:0]const u8, x: f32, yy: f32, w: f32, size: i32, line_h: f32, color: t.Color, kind: t.FontKind) void {
    const st = sp.style;
    if (st.code) { // the code chip: a soft rounded backdrop so `inline code` reads at a glance
        t.panel(.{ .x = x - 2, .y = yy - 1, .width = w + 4, .height = line_h - 1 }, t.withAlpha(t.bg_hl, 210));
    }
    t.textStyled(z, x, yy, size, color, kind);
    if (st.strike) t.fillRect(@intFromFloat(x - 1), @intFromFloat(yy + line_h * 0.42), @intFromFloat(w + 2), 1, t.withAlpha(color, 210));
    if (st.link) {
        const r = t.Rect{ .x = x, .y = yy, .width = w, .height = line_h - 2 };
        const hot = t.hovering(r);
        t.fillRect(@intFromFloat(x), @intFromFloat(yy + line_h - 4), @intFromFloat(w), 1, t.withAlpha(t.blue, if (hot) 255 else 140));
        if (hot) {
            t.wantCursor(.pointing_hand);
            if (rl.isMouseButtonPressed(.left)) {
                if (il.urlOf(sp)) |url| {
                    // only real web schemes leave the app — a model can emit anything into an href
                    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://"))
                        rl.openURL(t.zs(url));
                }
            }
        }
    }
}

/// The part of a prose line the span grammar lays out: without the heading, quote or list marker in front.
/// renderMsg strips the same markers as it goes; this is for looking at a line's words ahead of that.
fn inlineSrc(tl: []const u8) []const u8 {
    if (std.mem.startsWith(u8, tl, "#")) {
        var h = tl;
        var lvl: u8 = 0;
        while (h.len > 0 and h[0] == '#' and lvl < 6) {
            h = h[1..];
            lvl += 1;
        }
        return std.mem.trimStart(u8, h, " ");
    }
    if (std.mem.startsWith(u8, tl, ">")) return std.mem.trimStart(u8, tl[1..], " ");
    if (std.mem.startsWith(u8, tl, "- ") or std.mem.startsWith(u8, tl, "* ") or std.mem.startsWith(u8, tl, "+ ")) {
        const src = tl[2..];
        if (src.len >= 3 and src[0] == '[' and src[2] == ']' and (src.len == 3 or src[3] == ' ') and (src[1] == ' ' or src[1] == 'x' or src[1] == 'X'))
            return std.mem.trimStart(u8, src[3..], " ");
        return src;
    }
    var k: usize = 0;
    while (k < tl.len and k < 3 and tl[k] >= '0' and tl[k] <= '9') k += 1;
    if (k > 0 and k + 1 < tl.len and (tl[k] == '.' or tl[k] == ')') and tl[k + 1] == ' ') return md.planStep(tl[k + 2 ..]);
    return tl;
}

test "the words of a prose line are read without its heading, quote or list marker" {
    try std.testing.expectEqualStrings("What I found", inlineSrc("## What I found"));
    try std.testing.expectEqualStrings("quoted words", inlineSrc("> quoted words"));
    try std.testing.expectEqualStrings("an item", inlineSrc("- an item"));
    try std.testing.expectEqualStrings("an item", inlineSrc("* an item"));
    try std.testing.expectEqualStrings("done already", inlineSrc("- [x] done already"));
    try std.testing.expectEqualStrings("first step", inlineSrc("1. first step"));
    try std.testing.expectEqualStrings("tenth step", inlineSrc("10) tenth step"));
    try std.testing.expectEqualStrings("Write the fix", inlineSrc("1. [ ] (inline) Write the fix"));
    try std.testing.expectEqualStrings("plain words", inlineSrc("plain words"));
    try std.testing.expectEqualStrings("3.5 is a number, not a list", inlineSrc("3.5 is a number, not a list"));
    try std.testing.expectEqualStrings("", inlineSrc(""));
}

/// RSVP: the pieces of a line that renderInline laid out but did not draw: the anchored word, then whatever
/// follows it on the line (bare punctuation, the word being typed). drawRsvpHeld draws them once the row is
/// known, the word larger and the rest pushed aside by what it grew.
const RvHeld = struct {
    const Item = struct { off: usize, len: usize, x: f32, y: f32, w: f32, si: usize, mark: bool };
    items: [12]Item = undefined,
    n: usize = 0,

    fn add(h: *RvHeld, it: Item) bool {
        if (h.n >= h.items.len) return false;
        h.items[h.n] = it;
        h.n += 1;
        return true;
    }
};

fn rvz(buf: *[260]u8, s: []const u8) [:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return buf[0..n :0];
}

fn drawHeldPiece(il: *const md.Inline, it: RvHeld.Item, dx: f32, size: i32, line_h: f32, base_color: t.Color, base_kind: t.FontKind) void {
    const sp = il.spans[it.si];
    drawPieceDecorated(il, sp, t.zs(il.text[it.off..][0..it.len]), it.x + dx, it.y, it.w, size, line_h, spanColor(sp.style, base_color), spanKind(sp.style, base_kind));
}

/// Draw what renderInline held back. The anchored word grows from its LEFT edge on its own baseline, so the
/// text before it never moves and no row re-wraps: the layout is the ordinary one, only these pixels differ.
/// What follows it on the same row is drawn further right by exactly what the word grew, so nothing is ever
/// drawn over. Near the right edge the word grows only as far as the room allows. Its anchor letter is red. On a
/// palette whose red is not a colour (the black and white Light one) the word steps back a tone instead, and
/// the anchor letter is the darkest letter in it.
fn drawRsvpHeld(view: t.Rect, il: *const md.Inline, h: *const RvHeld, anchor: rsvp.Range, size: i32, line_h: f32, base_color: t.Color, base_kind: t.FontKind) void {
    var m: usize = 0; // the anchored word's pieces come first
    var covered: usize = 0;
    while (m < h.n and h.items[m].mark) : (m += 1) covered += h.items[m].len;
    const row_y = h.items[0].y;
    // only a word that is whole in the list and sits on one row is drawn larger
    var ok = m > 0 and covered == anchor.end - anchor.start;
    for (h.items[0..m]) |it| {
        if (it.y != row_y) ok = false;
    }
    // the word as it is drawn (zs folds what the fonts do not carry), and where each piece ends in it
    var wb: [256]u8 = undefined;
    var wn: usize = 0;
    var ends: [12]usize = undefined;
    if (ok) {
        for (h.items[0..m], 0..) |it, k| {
            const folded = t.zs(il.text[it.off..][0..it.len]);
            if (wn + folded.len > wb.len) {
                ok = false;
                break;
            }
            @memcpy(wb[wn..][0..folded.len], folded);
            wn += folded.len;
            ends[k] = wn;
        }
    }
    ok = ok and rsvp.readable(wb[0..wn]);

    var zb: [260]u8 = undefined;
    var grow: f32 = 0;
    if (ok) {
        var base_w: f32 = 0;
        for (h.items[0..m]) |it| base_w += it.w;
        var base_end = h.items[0].x + base_w;
        for (h.items[m..h.n]) |it| {
            if (it.y == row_y) base_end = @max(base_end, it.x + it.w);
        }
        const room = view.x + view.width - 3 - base_end;
        // it grows in over GROW_S from the moment it became the anchored word
        const word_key = std.hash.Wyhash.hash(anchor.start, wb[0..wn]);
        const now = rl.getTime();
        if (word_key != ui.rv_key) {
            ui.rv_key = word_key;
            ui.rv_t0 = now;
        }
        const e = std.math.clamp((now - ui.rv_t0) / rsvp.GROW_S, 0.0, 1.0);
        const eased = 1.0 - (1.0 - e) * (1.0 - e);
        const target = rsvp.bigSize(size);
        var big: i32 = size + @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(target - size)) * eased)));
        while (big > size) : (big -= 1) {
            var big_w: f32 = 0;
            var from: usize = 0;
            for (h.items[0..m], 0..) |it, k| {
                big_w += t.measureStyledF(rvz(&zb, wb[from..ends[k]]), big, spanKind(il.spans[it.si].style, base_kind));
                from = ends[k];
            }
            if (big_w - base_w <= room) {
                grow = big_w - base_w;
                break;
            }
        }
        const pv = rsvp.pivot(wb[0..wn]);
        const pv_end = pv + rsvp.charLen(wb[0..wn], pv);
        const hue = t.redHasHue();
        var x = h.items[0].x;
        var from: usize = 0;
        for (h.items[0..m], 0..) |it, k| {
            const to = ends[k];
            const sp = il.spans[it.si];
            const kind = spanKind(sp.style, base_kind);
            const color = spanColor(sp.style, base_color);
            const px_base = t.styledPx(size, kind);
            const px_big = t.styledPx(big, kind);
            const y = row_y - (px_big - px_base) * t.baselineFrac(kind);
            const tall = line_h * px_big / @max(1, px_base);
            const pw = t.measureStyledF(rvz(&zb, wb[from..to]), big, kind);
            if (sp.style.code) t.panel(.{ .x = x - 2, .y = y - 1, .width = pw + 4, .height = tall - 1 }, t.withAlpha(t.bg_hl, 210));
            // up to three runs: before the anchor letter, the letter itself, after it
            const cuts = [4]usize{ from, std.math.clamp(pv, from, to), std.math.clamp(pv_end, from, to), to };
            var cx = x;
            for (0..3) |run| {
                const seg = wb[cuts[run]..cuts[run + 1]];
                if (seg.len == 0) continue;
                const zt = rvz(&zb, seg);
                const c = if (run == 1) t.red else if (hue) color else t.fg_dim;
                t.textStyled(zt, cx, y, big, c, kind);
                if (kind != .strong and (hue or run == 1)) t.textStyled(zt, cx + 0.35, y, big, c, kind); // a touch of weight
                cx += t.measureStyledF(zt, big, kind) + t.styledGap(big, kind);
            }
            if (sp.style.strike) t.fillRect(@intFromFloat(x - 1), @intFromFloat(y + tall * 0.42), @intFromFloat(pw + 2), 1, t.withAlpha(color, 210));
            if (sp.style.link) t.fillRect(@intFromFloat(x), @intFromFloat(y + tall - 4), @intFromFloat(pw), 1, t.withAlpha(t.blue, 140));
            x += pw;
            from = to;
        }
    } else {
        for (h.items[0..m]) |it| drawHeldPiece(il, it, 0, size, line_h, base_color, base_kind);
    }
    for (h.items[m..h.n]) |it| drawHeldPiece(il, it, if (it.y == row_y) grow else 0, size, line_h, base_color, base_kind);
}

/// Lay out one parsed line (`il`) wrapped into `view`, honoring per-span styles. `first_indent` offsets the
/// first row (list markers live in that gap), `hang_indent` every wrapped row — the hanging indent that
/// keeps bullet text aligned under itself. Returns the y after the last row. Measure/draw parity: the one
/// loop runs in both passes; only pixel calls check `draw`.
fn renderInline(view: t.Rect, y0: f32, il: *const md.Inline, size: i32, line_h: f32, draw: bool, base_color: t.Color, base_kind: t.FontKind, first_indent: f32, hang_indent: f32) f32 {
    var yy = y0;
    const x_base = view.x + 14;
    const max_x = view.x + view.width - 12;
    // Fractional advances keep a line of short words from losing space at each seam.
    const space_w = @max(2, t.measureStyledF(" ", size, base_kind));
    // Inline code renders in the MONO face; a proportional space between wide mono glyphs looks cramped and
    // lets adjacent code chips visually merge. Use the (wider) mono space for any gap flanking a code span so
    // `npx tsc --noEmit` reads with terminal-like breathing room. Prose spacing is untouched.
    const code_space_w = @max(2, t.measureStyledF(" ", size, .mono));
    var x = x_base + first_indent;
    var row_x0 = x;
    var row_text: [1024]u8 = undefined; // the row's plain bytes, for the selection/copy capture
    var row_len: usize = 0;
    var rows: u32 = 0;
    var line_start = true;
    var pending_space = false;
    var prev_code = false; // did the previous word's last span render as code? (widens the following space)
    var sidx: usize = 0; // monotone span cursor (spans are ordered by offset)

    const n = il.text_len;
    // RSVP: the anchored word of this line and whatever follows it are laid out here and drawn last
    // (drawRsvpHeld). Draw pass only, and only for the one line renderMsg marked: the layout never changes.
    const anchor: ?rsvp.Range = if (draw and rv_mark != .none) rsvp.pick(il.text[0..n], rv_mark == .before_last) else null;
    var kept: RvHeld = .{};
    var pos: usize = 0;
    while (pos < n) {
        const c = il.text[pos];
        if (c == '\n') { // hard break (<br>)
            if (draw) captureSelLine(inView(view, yy, line_h), yy, row_x0, size, false, row_text[0..row_len]);
            yy += line_h;
            rows += 1;
            x = x_base + hang_indent;
            row_x0 = x;
            row_len = 0;
            line_start = true;
            pending_space = false;
            pos += 1;
            continue;
        }
        if (c == ' ') {
            pending_space = !line_start;
            pos += 1;
            continue;
        }
        // the WORD [pos, wend) — may cross span boundaries
        var wend = pos;
        while (wend < n and il.text[wend] != ' ' and il.text[wend] != '\n') wend += 1;
        // measure it piece-wise (advance the span cursor as offsets pass)
        var ww: f32 = 0;
        {
            var p = pos;
            var si = sidx;
            while (p < wend) {
                while (si + 1 < il.span_count and p >= il.spans[si].off + il.spans[si].len) si += 1;
                const sp = il.spans[si];
                const pe = @min(wend, @as(usize, sp.off) + sp.len);
                if (pe <= p) break; // degenerate span table — never spin
                ww += t.measureStyledF(t.zs(il.text[p..pe]), size, spanKind(sp.style, base_kind));
                p = pe;
            }
        }
        // a space flanked by a code span (previous word ended code, or the next word starts code) gets the
        // wider mono-space width so code doesn't jam against its neighbors
        var next_code = false;
        {
            var si = sidx;
            while (si + 1 < il.span_count and pos >= il.spans[si].off + il.spans[si].len) si += 1;
            if (si < il.span_count and pos >= il.spans[si].off and pos < il.spans[si].off + il.spans[si].len)
                next_code = il.spans[si].style.code;
        }
        const sw: f32 = if (pending_space) (if (prev_code or next_code) @max(space_w, code_space_w) else space_w) else 0;
        if (!line_start and x + sw + ww > max_x) { // wrap BEFORE this word
            if (draw) captureSelLine(inView(view, yy, line_h), yy, row_x0, size, false, row_text[0..row_len]);
            yy += line_h;
            rows += 1;
            x = x_base + hang_indent;
            row_x0 = x;
            row_len = 0;
            line_start = true;
            pending_space = false;
        } else if (pending_space) {
            x += sw;
            if (row_len < row_text.len) {
                row_text[row_len] = ' ';
                row_len += 1;
            }
            pending_space = false;
        }
        // emit the word piece-wise; a piece that STILL overflows an empty row char-splits (long url/path)
        var p = pos;
        while (p < wend) {
            while (sidx + 1 < il.span_count and p >= il.spans[sidx].off + il.spans[sidx].len) sidx += 1;
            const sp = il.spans[sidx];
            const pe = @min(wend, @as(usize, sp.off) + sp.len);
            if (pe <= p) break;
            var piece = il.text[p..pe];
            const kind = spanKind(sp.style, base_kind);
            const color = spanColor(sp.style, base_color);
            while (piece.len > 0) {
                var z = t.zs(piece);
                var w = t.measureStyledF(z, size, kind);
                var taken = piece.len;
                if (x + w > max_x and !line_start) { // no room mid-row: wrap, then retry on the fresh row
                    if (draw) captureSelLine(inView(view, yy, line_h), yy, row_x0, size, false, row_text[0..row_len]);
                    yy += line_h;
                    rows += 1;
                    x = x_base + hang_indent;
                    row_x0 = x;
                    row_len = 0;
                    line_start = true;
                    continue;
                }
                if (x + w > max_x) { // fresh row and STILL too wide: take the longest fitting prefix
                    taken = 1;
                    while (taken < piece.len) : (taken += 1) {
                        const zc = t.zs(piece[0 .. taken + 1]);
                        if (x + t.measureStyledF(zc, size, kind) > max_x) break;
                    }
                    z = t.zs(piece[0..taken]);
                    w = t.measureStyledF(z, size, kind);
                }
                const shown = inView(view, yy, line_h);
                if (draw and shown) {
                    const off = pe - piece.len; // where this piece starts in the line
                    const hold_it = if (anchor) |a| off >= a.start else false;
                    if (!hold_it or !kept.add(.{ .off = off, .len = taken, .x = x, .y = yy, .w = w, .si = sidx, .mark = off < anchor.?.end }))
                        drawPieceDecorated(il, sp, z, x, yy, w, size, line_h, color, kind);
                }
                x += w;
                line_start = false;
                const cn = @min(taken, row_text.len - row_len);
                @memcpy(row_text[row_len..][0..cn], piece[0..cn]);
                row_len += cn;
                piece = piece[taken..];
                if (piece.len > 0) { // the split continues on a new row
                    if (draw) captureSelLine(shown, yy, row_x0, size, false, row_text[0..row_len]);
                    yy += line_h;
                    rows += 1;
                    x = x_base + hang_indent;
                    row_x0 = x;
                    row_len = 0;
                    line_start = true;
                }
            }
            prev_code = sp.style.code; // remember the word's trailing style for the next space's width
            p = pe;
        }
        pos = wend;
    }
    if (kept.n > 0) drawRsvpHeld(view, il, &kept, anchor.?, size, line_h, base_color, base_kind);
    if (row_len > 0 or rows == 0) {
        if (draw) captureSelLine(inView(view, yy, line_h), yy, row_x0, size, false, row_text[0..row_len]);
        yy += line_h;
    }
    return yy;
}

/// How alive the live reply is RIGHT NOW, 0..1: 1.0 while stream bytes are actually landing, easing down
/// to a calm 0.25 floor when the model goes quiet (deep think, tool wait). Drives the thinking mark and
/// dots, so the indicator's tempo mirrors real activity instead of ticking blindly.
fn thinkEnergy() f32 {
    const dt = rl.getTime() - ui.live_change_t;
    if (dt < 0.6) return 1.0;
    return @floatCast(@max(0.25, 1.0 - (dt - 0.6) / 2.4 * 0.75));
}

/// The live reply's header indicator: the BRAND MARK (the real app icon when its texture is loaded)
/// breathing beside the label. Sized + centered to sit inside the MSG_HEAD_H label row with clear margin
/// — only the translucent halo may kiss the edges. Returns the width consumed by icon + breathing room.
fn drawThinkingMark(x: f32, y: f32) f32 {
    t.drawMarkPulse(x + 8, y + 7.5, 6.5, @floatCast(rl.getTime()), thinkEnergy());
    return 26;
}

/// A rotating set of playful gerunds shown while the veil works, so
/// the wait reads as a lively, transforming process rather than a frozen spinner. Cycles on a slow clock,
/// independent of stream energy so the word is legible.
const think_words = [_][:0]const u8{
    "Discombobulating", "Transforming", "Percolating",   "Conjuring",     "Synthesizing",
    "Ruminating",       "Coalescing",   "Weaving",       "Distilling",    "Effervescing",
    "Galvanizing",      "Kindling",     "Marinating",    "Orchestrating", "Simmering",
    "Tessellating",     "Unfurling",    "Whirring",      "Cogitating",    "Shimmering",
    "Manifesting",      "Noodling",     "Crystallizing", "Reticulating",  "Percolating",
};

fn thinkWord() [:0]const u8 {
    const period: f64 = 2.4; // seconds per word
    const n: f64 = @floatFromInt(think_words.len);
    const idx: usize = @intFromFloat(@mod(rl.getTime() / period, n));
    return think_words[@min(idx, think_words.len - 1)];
}

/// A compact spinner built from orbiting dots (not a braille glyph the font atlas might lack): three dots
/// circling a center, brightening as they crest. `tm` is the caller's clock in seconds.
fn drawSpinner(cx: f32, cy: f32, tm: f64, c: t.Color) void {
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const ang = tm * 4.2 + @as(f64, @floatFromInt(i)) * (std.math.tau / 3.0);
        const px = cx + @as(f32, @floatCast(@cos(ang))) * 4.5;
        const py = cy + @as(f32, @floatCast(@sin(ang))) * 4.5;
        const a: u8 = @intFromFloat(80.0 + 150.0 * (0.5 + 0.5 * @sin(ang)));
        rl.drawCircle(@intFromFloat(px), @intFromFloat(py), 2.0, t.withAlpha(c, a));
    }
}

/// The live reply's activity indicator after the "veil" label: a shimmer bar of dots with a traveling bright
/// crest (a "loading bar" pulse) plus a slowly-cycling gerund — both quicker/brighter while tokens land, an
/// ember while the model thinks (see thinkEnergy). Purely decorative, so it never affects message layout.
fn drawThinkingActivity(x: f32, y: f32) void {
    const tm = rl.getTime();
    const e: f64 = thinkEnergy();
    const dots: usize = 9;
    const dw: f32 = 5.5;
    const span: f64 = @floatFromInt(dots + 3);
    const crest = @mod(tm * (1.2 + 2.4 * e), 1.0) * span - 1.5; // traveling bright center
    var i: usize = 0;
    while (i < dots) : (i += 1) {
        const d = @abs(@as(f64, @floatFromInt(i)) - crest);
        const glow = std.math.clamp(1.0 - d / 2.4, 0.0, 1.0);
        const a: u8 = @intFromFloat(40.0 + (150.0 * glow) * (0.55 + 0.45 * e));
        const rad: f32 = @floatCast(1.5 + 1.5 * glow);
        rl.drawCircle(@intFromFloat(x + @as(f32, @floatFromInt(i)) * dw), @intFromFloat(y + 7), rad, t.withAlpha(t.magenta, a));
    }
    const word = thinkWord();
    const wa: u8 = @intFromFloat(120.0 + 90.0 * (0.5 + 0.5 * @sin(tm * 2.0))); // gentle breathing
    t.text(word, @intFromFloat(x + @as(f32, @floatFromInt(dots)) * dw + 8), @intFromFloat(y + 1), 11, t.withAlpha(t.magenta, wa));
}

/// How a `/goal ...` message reads in the transcript: `body` is the goal text (or the command word), `flags` the
/// `--budget N --forever --check ...` tail shown beside the label. Null for any other message. Pure; both slices
/// point into `text` (or a literal).
const GoalView = struct { body: []const u8, flags: []const u8 };

fn goalView(text: []const u8) ?GoalView {
    const tr = std.mem.trim(u8, text, " \r\n\t");
    if (!std.mem.startsWith(u8, tr, "/goal")) return null;
    const rest = tr["/goal".len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\n' and rest[0] != '\t') return null; // "/goals"
    const r = std.mem.trim(u8, rest, " \r\n\t");
    if (r.len == 0) return .{ .body = "status", .flags = "" };
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, r, at, "--")) |i| : (at = i + 2) {
        if (i == 0 or r[i - 1] == ' ') {
            const body = std.mem.trim(u8, r[0..i], " \t");
            if (body.len == 0) break; // flags only ("/goal --forever"): show them as the body
            return .{ .body = body, .flags = r[i..] };
        }
    }
    return .{ .body = r, .flags = "" };
}

test "goal row: the slash command never shows - body is the goal, flags ride beside the label" {
    const g = goalView("/goal make every test pass --budget 6 --check python t.py").?;
    try std.testing.expectEqualStrings("make every test pass", g.body);
    try std.testing.expectEqualStrings("--budget 6 --check python t.py", g.flags);
    try std.testing.expectEqualStrings("status", goalView("/goal").?.body);
    try std.testing.expectEqualStrings("stop", goalView(" /goal stop ").?.body);
    try std.testing.expectEqualStrings("--forever", goalView("/goal --forever").?.body);
    try std.testing.expectEqualStrings("use a pre-commit hook", goalView("/goal use a pre-commit hook").?.body);
    try std.testing.expect(goalView("/goals matter") == null);
    try std.testing.expect(goalView("set a /goal") == null);
}

fn roleLabel(role: store_mod.ChatRole, body: []const u8) [:0]const u8 {
    // The desk persists usage frames and engine messages as cast_note even on turns with no cast.
    if (role == .cast_note) {
        if (std.mem.startsWith(u8, body, "\u{2219} ") and std.mem.indexOf(u8, body, " tokens in ") != null) return "usage";
        if (std.mem.startsWith(u8, body, "engine:")) return "system";
    }
    return switch (role) {
        .user => "You",
        .veil => "Agent Garrett",
        .cast_note => "cast",
        .thought => "reasoning",
    };
}

test "token usage and engine notes do not announce a cast" {
    const usage = "\u{2219} 36348 tokens in · 694 out";
    try std.testing.expectEqualStrings("usage", roleLabel(.cast_note, usage));
    try std.testing.expectEqualStrings("system", roleLabel(.cast_note, "engine: no tool ran."));
    try std.testing.expectEqualStrings("cast", roleLabel(.cast_note, "[cast] started"));
    try std.testing.expectEqualStrings("Agent Garrett", roleLabel(.veil, usage));
}

fn roleColor(role: store_mod.ChatRole) t.Color {
    return switch (role) {
        .user => t.cyan,
        .veil => t.magenta,
        .cast_note => t.yellow,
        .thought => t.comment,
    };
}

/// Is this row expanded? Keyed by the message's stable uid (see Ui.open_uids); uid 0 means a row with no
/// identity — an old in-memory message from before uids — which simply never opens.
fn rowOpen(uid: u32) bool {
    if (uid == 0) return false;
    for (ui.open_uids[0..ui.open_n]) |u| {
        if (u == uid) return true;
    }
    return false;
}

/// Expand (`open`) or collapse one row. The set is capped at the message ring's size; at capacity the oldest
/// entry drops — by then its row has aged off the top of the transcript anyway.
fn rowSetOpen(uid: u32, open: bool) void {
    if (uid == 0) return;
    var i: usize = 0;
    while (i < ui.open_n) : (i += 1) {
        if (ui.open_uids[i] != uid) continue;
        if (open) return; // already open
        std.mem.copyForwards(u32, ui.open_uids[i .. ui.open_n - 1], ui.open_uids[i + 1 .. ui.open_n]);
        ui.open_n -= 1;
        return;
    }
    if (!open) return;
    if (ui.open_n == ui.open_uids.len) {
        std.mem.copyForwards(u32, ui.open_uids[0 .. ui.open_n - 1], ui.open_uids[1..ui.open_n]);
        ui.open_n -= 1;
    }
    ui.open_uids[ui.open_n] = uid;
    ui.open_n += 1;
}

fn rowToggleByUser(uid: u32, open: bool) void {
    rowSetOpen(uid, open);
    ui.chat_reflow = true;
}

/// Small streaming reflows become bottom padding, not a backward camera movement.
/// Large replacements and deliberate layout changes still use their actual bounds.
fn chatScrollLimit(content_h: f32, view_h: f32, previous: f32, follow: bool, reflow: bool, slack: f32) f32 {
    const required = @max(0, content_h - view_h);
    if (!follow or reflow or previous - required > slack) return required;
    return @max(required, previous);
}

test "chat follow does not bounce when streaming markdown briefly loses a line" {
    var offset: f32 = 0;
    for ([_]f32{ 495, 514, 507, 514, 533, 514, 533 }) |height| {
        const next = chatScrollLimit(height, 500, offset, true, false, 38);
        try std.testing.expect(next >= offset);
        try std.testing.expect(next + 500 >= height);
        offset = next;
    }
    try std.testing.expectEqual(@as(f32, 33), offset);
    // A completed reply keeps the same small bottom cushion.
    try std.testing.expectEqual(offset, chatScrollLimit(514, 500, offset, true, false, 38));
}

test "chat follow respects manual scrolling, resizing, collapse and large replacement" {
    try std.testing.expectEqual(@as(f32, 14), chatScrollLimit(514, 500, 33, false, false, 38));
    try std.testing.expectEqual(@as(f32, 14), chatScrollLimit(514, 500, 33, true, true, 38));
    try std.testing.expectEqual(@as(f32, 0), chatScrollLimit(200, 500, 400, true, false, 38));
    try std.testing.expectEqual(@as(f32, 100), chatScrollLimit(600, 500, 33, true, false, 38));
}

// ---- the vertical scrollbar (transcript + Chats list) --------------------------------------------------------
// Until now both scrolled only by wheel: a desk without one (a trackpad with scrolling off, a remote session, a
// tablet) had no way back through a long chat or a long list. The bar is light and translucent so it reads as
// a hint at the edge, not a stripe over the text; it draws only while the content overflows.

/// Thumb geometry: height proportional to the visible share (never under 28 px, so it can be grabbed), travel =
/// what is left of the track, position = the offset's share of the scroll range. Pure, so it is tested.
fn sbThumb(track_h: f32, view_h: f32, content_h: f32, offset: f32) struct { h: f32, y: f32 } {
    const max_scroll = @max(0, content_h - view_h);
    const h = @min(track_h, @max(28.0, track_h * (view_h / @max(content_h, 1))));
    const travel = track_h - h;
    const y = if (max_scroll > 0 and travel > 0) (std.math.clamp(offset, 0, max_scroll) / max_scroll) * travel else 0;
    return .{ .h = h, .y = y };
}

test "scrollbar thumb: proportional, never too small to grab, and the bottom offset lands at the track's end" {
    const half = sbThumb(400, 500, 1000, 0);
    try std.testing.expectEqual(@as(f32, 200), half.h);
    try std.testing.expectEqual(@as(f32, 0), half.y);
    const end = sbThumb(400, 500, 1000, 500);
    try std.testing.expectEqual(@as(f32, 200), end.y);
    const tiny = sbThumb(400, 500, 100000, 0);
    try std.testing.expectEqual(@as(f32, 28), tiny.h);
    // nothing to scroll: a full-height thumb parked at the top
    const none = sbThumb(400, 500, 300, 0);
    try std.testing.expectEqual(@as(f32, 400), none.h);
    try std.testing.expectEqual(@as(f32, 0), none.y);
}

/// The bar's track: a 6 px lane hugging `view`'s right edge. Callers that hit-test rows under it exclude it.
fn vScrollbarTrack(view: t.Rect) t.Rect {
    return .{ .x = view.x + view.width - 10, .y = view.y + 4, .width = 6, .height = @max(1, view.height - 8) };
}

/// The bar's INPUT for this frame: drag the thumb (grabbed where it was pressed, so it never jumps under the
/// cursor), or click the track outside it to move a page toward the click. Returns the offset after this
/// frame's input, clamped to the content; `drag`/`grab` are the caller's per-bar state.
fn vScrollbarInput(view: t.Rect, content_h: f32, offset: f32, drag: *bool, grab: *f32) f32 {
    const max_scroll = @max(0, content_h - view.height);
    if (max_scroll <= 0) {
        drag.* = false;
        return 0;
    }
    const track = vScrollbarTrack(view);
    const th = sbThumb(track.height, view.height, content_h, offset);
    const thumb = t.Rect{ .x = track.x, .y = track.y + th.y, .width = track.width, .height = th.h };
    const mp = rl.getMousePosition();
    var off = std.math.clamp(offset, 0, max_scroll);
    if (rl.isMouseButtonPressed(.left) and t.hovering(track)) {
        if (t.hovering(thumb)) {
            drag.* = true;
            grab.* = mp.y - thumb.y;
        } else {
            off = std.math.clamp(off + (if (mp.y < thumb.y) -view.height else view.height) * 0.9, 0, max_scroll);
        }
    }
    if (!rl.isMouseButtonDown(.left)) drag.* = false;
    const travel = track.height - th.h;
    if (drag.* and travel > 0) off = std.math.clamp((mp.y - grab.* - track.y) / travel, 0.0, 1.0) * max_scroll;
    if (t.hovering(track) or drag.*) t.wantCursor(.pointing_hand);
    return off;
}

/// Draw the bar for `offset` (after the caller stored this frame's input): a faint track, a thumb that brightens
/// under the cursor or while dragged. Nothing while the content fits.
fn vScrollbarDraw(view: t.Rect, content_h: f32, offset: f32, drag: bool) void {
    if (content_h - view.height <= 0) return;
    const track = vScrollbarTrack(view);
    const th = sbThumb(track.height, view.height, content_h, offset);
    const hot = drag or t.hovering(track);
    if (hot) t.panel(track, t.withAlpha(t.border, t.SB_IDLE_A)); // the lane shows only while it is being aimed at
    t.panel(.{ .x = track.x, .y = track.y + th.y, .width = track.width, .height = th.h }, t.withAlpha(t.fg_dim, if (hot) t.SB_HOT_A else t.SB_IDLE_A));
}

/// Input + draw in one call, for a surface that handles nothing else under the bar (the transcript's input
/// runs after its messages, so a drag takes effect next frame — the immediate-mode norm here).
fn vScrollbar(view: t.Rect, content_h: f32, offset: f32, drag: *bool, grab: *f32) f32 {
    const off = vScrollbarInput(view, content_h, offset, drag, grab);
    vScrollbarDraw(view, content_h, off, drag.*);
    return off;
}

/// The collapsed reasoning-trace line — same shape as toolChip but labeled as the veil's own thinking. Shows
/// an inline preview of the first line of the thinking so the user sees WHAT is being reasoned without expanding
/// every trace. Click to expand the full text. Returns true on click (expand/collapse).
fn thoughtChip(view: t.Rect, y0: f32, expanded: bool, preview: []const u8) bool {
    const r = t.Rect{ .x = view.x + 12, .y = y0 + 4, .width = view.width - 24, .height = 20 };
    const hot = t.hovering(r) and t.hovering(view);
    t.fillRect(@intFromFloat(r.x + 2), @intFromFloat(y0 + 11), 6, 6, t.comment); // dim marker dot
    const lbl = t.z("reasoning", .{});
    t.text(lbl, @intFromFloat(r.x + 16), @intFromFloat(y0 + 8), 12, if (hot or expanded) t.fg else t.comment);
    // one-line preview of the thinking, after the label, clipped to leave room for the view/hide affordance
    const first = firstLine(preview);
    if (first.len > 0) {
        const lw: f32 = @floatFromInt(t.measure(lbl, 12));
        const px = r.x + 16 + lw + 12;
        const pmax: i32 = @intFromFloat(@max(20, (r.x + r.width - 42) - px));
        t.textClip(first, @intFromFloat(px), @intFromFloat(y0 + 8), 12, t.comment, pmax);
    }
    t.text(if (expanded) t.z("hide", .{}) else t.z("view", .{}), @intFromFloat(r.x + r.width - 34), @intFromFloat(y0 + 9), 10, if (hot) t.blue else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

/// The first non-empty line of `s`, trimmed — the reasoning preview snippet.
fn firstLine(s: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |ln| {
        const t2 = std.mem.trim(u8, ln, " \r\t");
        if (t2.len > 0) return t2;
    }
    return "";
}

/// A single clean 'the hive is working' status line in the chat flow while a cast runs, so the chat isn't dead
/// air; the detailed grounding/thinking/tool log stays in the Swarm activity pane (the raw event dump is too
/// noisy for the chat). One line only; the % + phase come from `status`.
fn renderCastLive(view: t.Rect, y0: f32, status: []const u8, draw: bool) f32 {
    if (draw and inView(view, y0, MSG_LINE_H + 2)) {
        const bx = view.x + 8;
        const bw = view.width - 16;
        const by = y0 - 2;
        const bh = MSG_LINE_H + 2;
        t.fillRect(@intFromFloat(bx), @intFromFloat(by), @intFromFloat(bw), @intFromFloat(bh), t.withAlpha(t.green, 30));
        // a soft shimmer band sweeping the bar so "working" reads as alive; clamped to the bar rather than
        // scissored, since renderCastLive draws inside the chat body's scissor (endScissorMode would disable it)
        const tm = rl.getTime();
        const sweep: f32 = @floatCast(@mod(tm * 0.5, 1.0));
        const sx = bx + sweep * bw;
        var k: i32 = -4;
        while (k <= 4) : (k += 1) {
            const bxi = sx + @as(f32, @floatFromInt(k)) * 9.0;
            const x1 = @max(bx, bxi);
            const x2 = @min(bx + bw, bxi + 9.0);
            if (x2 <= x1) continue;
            const fade = 1.0 - @abs(@as(f32, @floatFromInt(k))) / 5.0;
            const a: u8 = @intFromFloat(26.0 * fade);
            t.fillRect(@intFromFloat(x1), @intFromFloat(by), @intFromFloat(x2 - x1), @intFromFloat(bh), t.withAlpha(t.green, a));
        }
        drawSpinner(view.x + 17, y0 + 6, tm, t.green);
        t.text(t.z("the hive is working — {s}  (live detail in Activity)", .{if (status.len > 0) status else "casting"}), @intFromFloat(view.x + 32), @intFromFloat(y0), 12, t.green);
    }
    return y0 + MSG_LINE_H + 6 + MSG_GAP_H;
}

const TOOL_CHIP_H: f32 = 30;

/// If a chat message is a tool call — the model's "TOOL: name ..." request or the "[tool:name]\n<result>"
/// result — return the tool name. These are hidden behind a compact clickable chip instead of dumping the raw
/// JSON/result into the chat (the user reads a friendly line; the model still gets the full text).
fn toolName(text: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, text, "[tool:")) {
        const close = std.mem.indexOfScalar(u8, text[6..], ']') orelse return null;
        return text[6 .. 6 + close];
    }
    if (std.mem.startsWith(u8, text, "TOOL:")) {
        const rest = std.mem.trim(u8, text[5..], " \r\t");
        // '(' delimits too: a function-style `TOOL: write_file({...})` chips as "write_file", not "write_file("
        const sp = std.mem.indexOfAny(u8, rest, " \t{(\r\n") orelse rest.len;
        const nm = std.mem.trim(u8, rest[0..sp], " \t:");
        return if (nm.len > 0) nm else null;
    }
    return null;
}

/// A human one-liner for a tool name (the collapsed chip label).
fn toolFriendly(name: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, name, "cf_deploy_worker")) return t.z("deployed to Cloudflare", .{});
    if (std.mem.eql(u8, name, "cf_r2_put")) return t.z("saved to R2", .{});
    if (std.mem.eql(u8, name, "cf_r2_get")) return t.z("fetched from R2", .{});
    if (std.mem.eql(u8, name, "cf_r2_list")) return t.z("listed R2", .{});
    if (std.mem.eql(u8, name, "cf_d1_query")) return t.z("queried D1", .{});
    if (std.mem.eql(u8, name, "cf_api")) return t.z("called Cloudflare", .{});
    if (std.mem.eql(u8, name, "web_search")) return t.z("searched the web", .{});
    if (std.mem.eql(u8, name, "web_fetch")) return t.z("fetched a page", .{});
    if (std.mem.eql(u8, name, "fetch_json")) return t.z("fetched data", .{});
    if (std.mem.eql(u8, name, "read_url")) return t.z("read a page", .{});
    if (std.mem.eql(u8, name, "deep_crawl")) return t.z("crawled the web", .{});
    if (std.mem.eql(u8, name, "list_swarms")) return t.z("checked the swarms", .{});
    if (std.mem.eql(u8, name, "stop_swarm")) return t.z("stopped the swarm", .{});
    if (std.mem.eql(u8, name, "kill_swarm")) return t.z("killed the swarm", .{});
    if (std.mem.eql(u8, name, "swarm_status")) return t.z("checked the swarm's status", .{});
    if (std.mem.eql(u8, name, "swarm_findings")) return t.z("read the swarm's findings", .{});
    if (std.mem.eql(u8, name, "recall_hive")) return t.z("recalled memory", .{});
    if (std.mem.eql(u8, name, "observe")) return t.z("saved a note to memory", .{});
    if (std.mem.eql(u8, name, "share")) return t.z("shared to the hive", .{});
    return t.z("used a tool", .{});
}

/// The tokens a tool call put into context (result bytes / ~4) — the visible "cost" on the chip line. For a
/// `[tool:NAME]\n<result>` message that's the result; for a bare `TOOL:` request, the whole line.
fn tokCostOf(text: []const u8) usize {
    const body = if (std.mem.indexOfScalar(u8, text, '\n')) |nl| text[nl + 1 ..] else text;
    return body.len / 4;
}

/// Draw the collapsed tool line — NO background or border: a colored marker, the tool NAME, and a view/hide
/// affordance. The token cost lives in the expanded dropdown (see drawChatCenter). Returns true on click.
/// The orange the vendor's mark wears everywhere in the desk (the brand button, chip markers, the live link,
/// the titlebar dot). One constant so the shade never drifts between surfaces.
const CF_ORANGE = t.Color{ .r = 0xf6, .g = 0x82, .b = 0x1f, .a = 255 };

/// The live workers.dev URL inside a Cloudflare deploy's result text, or null. cf_deploy_worker answers
/// "… live at https://<name>.<sub>.workers.dev …" — that URL is the whole point of the call.
fn liveUrlIn(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "https://")) |at| {
        var end = at;
        while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != ')' and text[end] != '"' and text[end] != '\'' and text[end] != '>' and text[end] != ',') end += 1;
        const url = text[at..end];
        if (std.mem.indexOf(u8, url, ".workers.dev") != null) return url;
        i = end;
        if (i >= text.len) break;
    }
    return null;
}

/// "open live" beside the copy chip of an expanded Cloudflare deploy — hands the URL to the browser.
fn openChip(x: f32, y: f32) bool {
    const r = t.Rect{ .x = x, .y = y, .width = 58, .height = 17 };
    const hot = t.hovering(r);
    t.text(t.z("open live", .{}), @intFromFloat(x + 2), @intFromFloat(y + 2), 11, if (hot) CF_ORANGE else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

fn toolChip(view: t.Rect, y0: f32, name: []const u8, expanded: bool) bool {
    return toolChipEx(view, y0, name, expanded, null, null);
}

/// The collapsed tool row. A Cloudflare tool (cf_*) wears the orange marker so a transcript reads "this
/// step touched your account" at a glance, and a deploy that returned a live URL grows a "live >" action
/// at the right that hands the URL to the browser — the moment a Worker went on the internet deserves a
/// real control, not a hunt through the expanded JSON. The action owns its own click: pressing it never
/// also toggles the row.
fn toolChipEx(view: t.Rect, y0: f32, name: []const u8, expanded: bool, live: ?[]const u8, store: ?*Store) bool {
    const r = t.Rect{ .x = view.x + 12, .y = y0 + 4, .width = view.width - 24, .height = 20 };
    const is_cf = std.mem.startsWith(u8, name, "cf_");
    const has_live = live != null and store != null;
    const open_r = t.Rect{ .x = r.x + r.width - 34 - 62, .y = y0 + 3, .width = 56, .height = 18 };
    const open_hot = has_live and t.hovering(open_r) and t.hovering(view);
    const hot = t.hovering(r) and t.hovering(view) and !open_hot;
    t.fillRect(@intFromFloat(r.x + 2), @intFromFloat(y0 + 11), 6, 6, if (is_cf) CF_ORANGE else t.blue); // small marker dot
    const nm = t.zs(name); // the actual tool called (read_file, write_file, web_search, …)
    t.text(nm, @intFromFloat(r.x + 16), @intFromFloat(y0 + 8), 12, if (hot or expanded) t.fg else t.fg_dim);
    if (has_live) {
        t.panelBordered(open_r, if (open_hot) CF_ORANGE else t.bg, CF_ORANGE);
        t.text(t.z("live >", .{}), @intFromFloat(open_r.x + 9), @intFromFloat(open_r.y + 3), 10, if (open_hot) t.bg else CF_ORANGE);
        if (open_hot) t.wantCursor(.pointing_hand);
        if (open_hot and rl.isMouseButtonPressed(.left)) store.?.pushCmd(store_mod.mkCmd(.open_url, "", live.?));
    }
    t.text(if (expanded) t.z("hide", .{}) else t.z("view", .{}), @intFromFloat(r.x + r.width - 34), @intFromFloat(y0 + 9), 10, if (hot) t.blue else t.comment);
    if (hot) t.wantCursor(.pointing_hand);
    return hot and rl.isMouseButtonPressed(.left);
}

// ---- chat text selection: drag-select over the DISPLAYED glyphs + Ctrl+C copies the selection ----
// Each frame the message draw loop captures the geometry of every visible text line into sel_lines; a selection
// is a (message, [anchor,cursor) flat-char range) over that message's folded display text. Highlight is drawn
// translucent over the glyphs; the selected text is cached in sel_text for Ctrl+C.
// bytes sized to the draw-path fold cap (theme.nextBuf is [2048]) so a captured line never truncates the glyphs
// that were actually drawn — otherwise a >400-char wrapped line on a wide window would be partly uncopyable.
const SelLine = struct { msg: usize, char0: usize, y: f32, x0: f32, size: i32, mono: bool, drawn: bool = false, bytes: [2048]u8 = undefined, len: usize = 0 };
var sel_lines: [1400]SelLine = undefined;
var sel_line_n: usize = 0;
var cur_sel_msg: usize = std.math.maxInt(usize); // the message index currently being drawn (max = don't capture)
var cur_sel_char0: usize = 0; // running flat offset within the current message (in folded/display bytes)
var sel_text: [1 << 14]u8 = undefined; // the selected text, cached each frame for Ctrl+C
var sel_text_len: usize = 0;

fn captureSelLine(drawn: bool, y: f32, x0: f32, size: i32, mono: bool, raw: []const u8) void {
    if (cur_sel_msg == std.math.maxInt(usize)) return;
    var fb: [2048]u8 = undefined;
    const fl = t.foldAscii(&fb, raw); // capture what's ON SCREEN (folded), so measure + copy match the glyphs
    // Store on-screen lines (for hit-test + highlight) AND every line of the SELECTED message even when scrolled
    // out of view — so Ctrl+C copies the whole selection, not just the visible slice. `drawn` gates the highlight.
    const is_sel = if (ui.sel_msg) |sm| cur_sel_msg == sm else false;
    if ((drawn or is_sel) and sel_line_n < sel_lines.len) {
        const g = &sel_lines[sel_line_n];
        g.msg = cur_sel_msg;
        g.char0 = cur_sel_char0;
        g.y = y;
        g.x0 = x0;
        g.size = size;
        g.mono = mono;
        g.drawn = drawn;
        @memcpy(g.bytes[0..fl], fb[0..fl]);
        g.len = fl;
        sel_line_n += 1;
    }
    cur_sel_char0 += fl + 1; // advance for EVERY line (incl. culled) so offsets stay stable across scroll
}

fn selPrefixPx(g: *const SelLine, c: usize) f32 {
    const n = @min(c, g.len);
    if (n == 0) return 0;
    var b: [2049]u8 = undefined;
    @memcpy(b[0..n], g.bytes[0..n]);
    b[n] = 0;
    return t.measureStyledF(b[0..n :0], g.size, if (g.mono) .mono else .ui);
}

fn selColAt(g: *const SelLine, mx: f32) usize {
    const target = mx - g.x0;
    if (target <= 0) return 0;
    var lo: usize = 0;
    var hi: usize = g.len;
    while (lo < hi) {
        const mid = (lo + hi + 1) / 2;
        if (selPrefixPx(g, mid) <= target) lo = mid else hi = mid - 1;
    }
    return lo;
}

const SelHit = struct { msg: usize, flat: usize };
fn selHit(mx: f32, my: f32) ?SelHit {
    var best: ?usize = null;
    var bestdy: f32 = 1e9;
    var i: usize = 0;
    while (i < sel_line_n) : (i += 1) {
        const g = &sel_lines[i];
        if (!g.drawn) continue; // off-screen lines of the selected msg live in sel_lines for copy, not hit-testing
        if (my >= g.y - 2 and my <= g.y + MSG_LINE_H) return .{ .msg = g.msg, .flat = g.char0 + selColAt(g, mx) };
        const dy = @abs(my - (g.y + MSG_LINE_H / 2));
        if (dy < bestdy) {
            bestdy = dy;
            best = i;
        }
    }
    // Nearest-line fallback ONLY within a line's height of some prose — else a click in the empty area below the
    // last message returns null so the caller's `else` branch can clear the selection (click-to-deselect).
    if (best) |bi| {
        if (bestdy <= MSG_LINE_H) {
            const g = &sel_lines[bi];
            return .{ .msg = g.msg, .flat = g.char0 + selColAt(g, mx) };
        }
    }
    return null;
}

/// Draw the selection highlight over the captured glyphs + cache the selected text for Ctrl+C. Call after the
/// message draw loop (geometry captured), inside the chat scissor.
fn drawSelection() void {
    sel_text_len = 0;
    const sm = ui.sel_msg orelse return;
    const lo = @min(ui.sel_anchor, ui.sel_cursor);
    const hi = @max(ui.sel_anchor, ui.sel_cursor);
    if (hi <= lo) return;
    var i: usize = 0;
    while (i < sel_line_n) : (i += 1) {
        const g = &sel_lines[i];
        if (g.msg != sm) continue;
        const ls = g.char0;
        const le = g.char0 + g.len;
        if (hi <= ls or lo >= le) continue; // >= : a selection anchored exactly at end-of-line adds no leading \n
        const a = if (lo > ls) lo - ls else 0;
        const b = if (hi < le) hi - ls else g.len;
        if (b > a) {
            if (g.drawn) { // highlight only what's on screen; copy (below) still grabs scrolled-off lines
                const xa = g.x0 + selPrefixPx(g, a);
                const xb = g.x0 + selPrefixPx(g, b);
                t.fillRect(@intFromFloat(xa), @intFromFloat(g.y - 1), @intFromFloat(@max(3, xb - xa)), g.size + 4, t.withAlpha(t.blue, 80));
            }
            if (sel_text_len + (b - a) < sel_text.len) {
                @memcpy(sel_text[sel_text_len..][0 .. b - a], g.bytes[a..b]);
                sel_text_len += b - a;
            }
        }
        if (hi > le and sel_text_len < sel_text.len) {
            sel_text[sel_text_len] = '\n';
            sel_text_len += 1;
        }
    }
}

/// Status events remain visible while reading history and before the first model token.
fn drawChatProgress(r: t.Rect, status: []const u8) f32 {
    var lines: [16][]const u8 = undefined;
    const text = if (status.len > 0) status else "Preparing your request...";
    const count = wrapInto(text, @max(1, r.width - 32), &lines);
    const lh = @round(16 * t.uiScale());
    const height = 38 + @as(f32, @floatFromInt(count)) * lh;
    t.panelBordered(.{ .x = r.x, .y = r.y, .width = r.width, .height = height }, t.bg_hl, t.border);
    const mark = drawThinkingMark(r.x + 12, r.y + 10);
    t.textClip("In progress", @intFromFloat(r.x + 18 + mark), @intFromFloat(r.y + 10), 12, t.blue, @intFromFloat(@max(1, r.width - mark - 30)));
    for (lines[0..count], 0..) |line, i| {
        t.textClip(line, @intFromFloat(r.x + 16), @intFromFloat(r.y + 32 + @as(f32, @floatFromInt(i)) * lh), 12, t.fg_dim, @intFromFloat(@max(1, r.width - 32)));
    }
    return height + 8;
}

const subchat_close_size: f32 = 16;

fn subchatCloseRect(tab: t.Rect) t.Rect {
    return .{
        .x = tab.x + tab.width - subchat_close_size - 1,
        .y = tab.y + tab.height - subchat_close_size - 1,
        .width = subchat_close_size,
        .height = subchat_close_size,
    };
}

test "sub-chat close target stays inside the lower right corner and clear of the status dot" {
    for ([_]t.Rect{
        .{ .x = 151, .y = 76, .width = 39 + subchat_close_size, .height = 30 },
        .{ .x = 82, .y = 115, .width = t.TAB_MIN_W + subchat_close_size, .height = 34 },
    }) |tab| {
        const close = subchatCloseRect(tab);
        try std.testing.expect(close.x > tab.x + tab.width / 2);
        try std.testing.expect(close.y > tab.y + 7 + 4); // bottom of the status dot
        try std.testing.expectEqual(tab.x + tab.width - 1, close.x + close.width);
        try std.testing.expectEqual(tab.y + tab.height - 1, close.y + close.height);
    }
}

/// The family view's mark on one chat tab: a status dot in the tab's corner and, under the pointer, what the server last
/// said of that member (status, title, the head of its newest answer) and, with the server's NL_FAMILY_MSG, the newest
/// family ledger record it sent or was sent. Nothing without a reading of the member.
fn famMark(r: t.Rect, close: ?t.Rect, m: ?*const store_mod.FamMember, label: []const u8, logs: []const store_mod.FamLog) void {
    const fm = m orelse return;
    if (fm.status == .none) return;
    const dot_x = if (close) |xr| xr.x + xr.width / 2 else r.x + r.width - 7;
    t.statusDot(@intFromFloat(dot_x), @intFromFloat(r.y + 7), famStatusColor(fm.status));
    if (t.hovering(r)) {
        var newest: ?*const store_mod.FamLog = null;
        for (logs) |*l| {
            if (std.mem.eql(u8, l.fromStr(), fm.convStr()) or std.mem.eql(u8, l.toStr(), fm.convStr())) newest = l;
        }
        var lb: [200]u8 = undefined;
        const log_line: []const u8 = if (newest) |l| std.fmt.bufPrint(&lb, "\nfamily #{d} {s}: {s}", .{ l.seq, l.kindStr(), l.textStr()[0..@min(l.text_len, 120)] }) catch "" else "";
        var tb: [600]u8 = undefined;
        const tip = std.fmt.bufPrint(&tb, "{s} {s}{s}{s}{s}{s}{s}", .{
            label,
            @tagName(fm.status),
            @as([]const u8, if (fm.title_len > 0) ": " else ""),
            fm.titleStr(),
            @as([]const u8, if (fm.answer_len > 0) "\nlast answer: " else ""),
            fm.answerStr(),
            log_line,
        }) catch tb[0..0];
        t.tip(r, tip);
    }
}

fn famStatusColor(st: store_mod.FamStatus) t.Color {
    return switch (st) {
        .running => t.yellow,
        .finished => t.green,
        .failed => t.redMark(), // a dot on the tab: nothing but its colour says it failed
        .interrupted => t.orange,
        .empty, .none => t.comment,
        .unknown => t.fg_dim,
    };
}

/// The member of a family reading whose conv id is `conv`, or null.
fn famFind(fam: []const store_mod.FamMember, conv: []const u8) ?*const store_mod.FamMember {
    for (fam) |*m| if (std.mem.eql(u8, m.convStr(), conv)) return m;
    return null;
}

/// The empty chat shows its heading and one line. The starter cards are kept but not drawn.
const show_starters = false;
const chat_starters = [_]struct { title: [:0]const u8, description: []const u8, prompt: []const u8 }{
    .{ .title = "Explore my project", .description = "See how it fits together", .prompt = "Help me understand this project. Explain the main parts and suggest one useful place to start." },
    .{ .title = "Build something small", .description = "Plan a first feature", .prompt = "I want to build a small feature. Help me clarify the idea and break it into a few achievable steps." },
    .{ .title = "Find an improvement", .description = "Review one practical change", .prompt = "Review this project for one practical improvement. Explain why it matters before making changes." },
};

const ChatWelcome = struct {
    width: f32,
    heading_size: i32,
    heading_wrap: bool,
    intro: [4][]const u8 = undefined,
    intro_count: usize = 0,
    stacked: bool,
    cards_gap: f32,
    card_h: f32,
    content_h: f32 = 0,
    cloud_label: ?[:0]const u8,

    const heading = "What would you like to make?";
    const gap: f32 = 8;

    fn init(view: t.Rect, cloud_label: ?[:0]const u8) ChatWelcome {
        const w = @max(1, @min(690, view.width - 36));
        const compact = view.height < 320;
        const fs: i32 = if (compact) 22 else if (w >= 480) 32 else 24;
        const heading_wrap = @as(f32, @floatFromInt(t.measure(heading, fs))) > w;
        const stacked = w < 557 * @max(1, t.uiScale());
        const padding: f32 = if (compact) 9 else 18;
        const card_min: f32 = if (compact) 37 else if (stacked) 49 else 66;
        const card_h = @max(card_min, t.textH(14) + t.textH(12) + padding);
        var result: ChatWelcome = .{
            .width = w,
            .heading_size = fs,
            .heading_wrap = heading_wrap,
            .stacked = stacked,
            .cards_gap = if (compact) 10 else 22,
            .card_h = card_h,
            .cloud_label = cloud_label,
        };
        result.intro_count = wrapInto("Start with an idea, a question, or one thing you want to improve.", w, &result.intro);
        const lines: f32 = @floatFromInt(result.intro_count);
        result.content_h = t.textH(fs) * (if (heading_wrap) @as(f32, 2) else 1) + 9 +
            lines * (t.textH(13) + 3) + (if (show_starters) result.cards_gap + (if (stacked) card_h * 3 + gap * 2 else card_h) else 0) +
            (if (cloud_label != null) @as(f32, 42) else 0);
        return result;
    }

    fn offset(w: ChatWelcome, view: t.Rect) f32 {
        return @max(12, (view.height - w.content_h) * 0.5);
    }

    fn centerText(s: []const u8, view: t.Rect, y: f32, size: i32, color: t.Color) void {
        const width = @min(@as(f32, @floatFromInt(t.measure(t.zs(s), size))), view.width);
        t.textClip(s, @intFromFloat(view.x + (view.width - width) / 2), @intFromFloat(y), size, color, @intFromFloat(@max(1, width)));
    }

    fn draw(w: ChatWelcome, view: t.Rect, store: *Store) bool {
        const cx = view.x + view.width / 2;
        var y = view.y + w.offset(view) - ui.chat_scroll;
        if (w.heading_wrap) {
            centerText("What would you", view, y, w.heading_size, t.fg);
            y += t.textH(w.heading_size);
            centerText("like to make?", view, y, w.heading_size, t.fg);
        } else {
            centerText(heading, view, y, w.heading_size, t.fg);
        }
        y += t.textH(w.heading_size) + 9;
        for (w.intro[0..w.intro_count]) |line| {
            centerText(std.mem.trimEnd(u8, line, " "), view, y, 13, t.fg_dim);
            y += t.textH(13) + 3;
        }
        y += w.cards_gap;

        t.setInteractionClip(view);
        defer t.setInteractionClip(null);
        const cards_w = if (w.stacked) @min(355, w.width) else w.width;
        const card_w = if (w.stacked) cards_w else (cards_w - gap * 2) / 3;
        const x = cx - cards_w / 2;
        var staged = false;
        if (show_starters) for (chat_starters, 0..) |starter, i| {
            const step: f32 = @floatFromInt(i);
            const card = t.Rect{
                .x = if (w.stacked) x else x + step * (card_w + gap),
                .y = if (w.stacked) y + step * (w.card_h + gap) else y,
                .width = card_w,
                .height = w.card_h,
            };
            if (inView(view, card.y, card.height) and t.chatStarter(card, starter.title, starter.description)) {
                const current = std.mem.trimEnd(u8, ui.c_input.str(), " \t\r\n");
                if (!std.mem.endsWith(u8, current, starter.prompt)) {
                    const sep: []const u8 = if (current.len > 0) "\n\n" else "";
                    if (current.len + sep.len + starter.prompt.len <= ui.c_input.buf.len) {
                        var next: [4096]u8 = undefined;
                        const prompt = std.fmt.bufPrint(&next, "{s}{s}{s}", .{ current, sep, starter.prompt }) catch unreachable;
                        setField(&ui.c_input, prompt);
                    } else {
                        store.pushNotif("Draft is full", "Shorten the draft to add a starter prompt.", 1);
                    }
                }
                ui.focus = .c_input;
                staged = true; // Enter on a focused card fills the draft for review.
            }
        };
        if (w.cloud_label) |label| {
            y += (if (w.stacked) w.card_h * 3 + gap * 2 else w.card_h) + 10;
            const bw = t.btnW(label, 30);
            const button = t.Rect{ .x = cx - bw / 2, .y = y, .width = bw, .height = 30 };
            if (bw <= view.width and inView(view, button.y, button.height) and t.buttonGhost(button, label, CF_ORANGE, true))
                store.pushCmd(store_mod.mkCmd(.oauth_cf_login, "", ""));
        }
        return staged;
    }
};

fn drawDashboardHeader(store: *Store, r: t.Rect, tabs: t.Rect) f32 {
    var x = tabs.x + 14;
    // Keep the way back available if the sidebar is collapsed or showing Tasks.
    if (tabs.x > r.x or ui.chats_inner != .chats) {
        const back = t.Rect{ .x = tabs.x, .y = r.y, .width = t.btnW("Back to chats", 18), .height = tabs.height };
        if (t.buttonGhost(back, "Back to chats", t.blue, true)) toggleDashboard(store);
        x = back.x + back.width + 10;
    }
    t.textClip("Read only. Reply on the dashboard.", @intFromFloat(x), @intFromFloat(r.y + 8), 12, t.fg_dim, @intFromFloat(@max(1, tabs.x + tabs.width - x)));
    return r.y + tabs.height + 6;
}

fn drawChatHeader(store: *Store, r: t.Rect, tabs: t.Rect, msgs: []const store_mod.ChatMsg, conv_title: []const u8, convs: []const store_mod.ConvRow, active: []const u8) ?f32 {
    const tab_h = tabs.height;
    const tab_right = tabs.x + tabs.width;
    // Chat | Metrics | Files inner tabs (Metrics = per-turn perf graphs; Files = this chat's own build dir)
    const tl_chat = t.z("Chat", .{});
    const tl_metrics = t.z("Metrics", .{});
    const tl_files = t.z("Files", .{});
    const task_label = "Make a task";
    const task_width = if (msgs.len > 0 and tabs.width >= 265) t.btnW(task_label, 24) else 0;
    var widths = [_]f32{ t.tabW(tl_chat), t.tabW(tl_metrics), t.tabW(tl_files) };
    t.fitTabs(&widths, 6, tabs.width - task_width - 10);
    var tx = tabs.x;
    if (t.tab(.{ .x = tx, .y = r.y, .width = widths[0], .height = tab_h }, tl_chat, ui.chat_inner == .chat)) ui.chat_inner = .chat;
    tx += widths[0] + 6;
    if (t.tab(.{ .x = tx, .y = r.y, .width = widths[1], .height = tab_h }, tl_metrics, ui.chat_inner == .metrics)) ui.chat_inner = .metrics;
    tx += widths[1] + 6;
    if (t.tab(.{ .x = tx, .y = r.y, .width = widths[2], .height = tab_h }, tl_files, ui.chat_inner == .files)) ui.chat_inner = .files;
    tx += widths[2] + 14;
    var tab_end = r.y + tab_h + 6;
    // ---- SUB-CHAT FAMILY TABS: Main | s1..s5 | +sub (max 5) ----
    // A sub-chat is a full conversation ("<primary>__sN") shown as a TAB here instead of a rail row:
    // same family workspace and shared memory server-side, so an idea branches without forking the work.
    if (active.len > 0) {
        const primary = store_mod.branchConvRoot(active);
        const on_primary = std.mem.eql(u8, active, primary);
        // THE FAMILY VIEW (NL_FAMILY_VIEW): the poller's last reading of THIS family, when there is one. Drawing it
        // raises family_watch, so the poller polls the family on screen and no other.
        var fam: [store_mod.FAMILY_MAX]store_mod.FamMember = undefined;
        var fam_n: usize = 0;
        var fam_log: [store_mod.FAMILY_LOG_MAX]store_mod.FamLog = undefined;
        var fam_log_n: usize = 0;
        {
            store.lock();
            defer store.unlock();
            if (store.family_on) {
                store.family_watch = true;
                if (std.mem.eql(u8, store.family_root[0..store.family_root_len], primary)) {
                    fam_n = store.family_n;
                    @memcpy(fam[0..fam_n], store.family[0..fam_n]);
                    fam_log_n = store.family_log_n;
                    @memcpy(fam_log[0..fam_log_n], store.family_log[0..fam_log_n]);
                }
            }
        }
        var have: [store_mod.MAX_BRANCHES]bool = @splat(false);
        var have_n: usize = 0;
        for (convs) |*cv| {
            if (store_mod.branchConvParts(cv.idStr())) |bp| {
                if (std.mem.eql(u8, bp.parent, primary) and !have[bp.n - 1]) {
                    have[bp.n - 1] = true;
                    have_n += 1;
                }
            }
        }
        // the server's family lists every sub-chat dir it holds, so one the 32-row conv mirror dropped is still a tab
        for (fam[0..fam_n]) |*fm| if (store_mod.branchConvParts(fm.convStr())) |bp| {
            if (!have[bp.n - 1]) {
                have[bp.n - 1] = true;
                have_n += 1;
            }
        };
        // the ACTIVE sub-chat may be brand-new (not yet mirrored into the server list) — still a tab
        if (!on_primary) if (store_mod.branchConvParts(active)) |bp| {
            if (!have[bp.n - 1]) {
                have[bp.n - 1] = true;
                have_n += 1;
            }
        };
        const can_branch = have_n < store_mod.MAX_BRANCHES and msgs.len > 0;
        const plus_label: [:0]const u8 = if (r.width >= 380) "+ Sub-chat" else "+ Sub";
        const plus_w = if (can_branch) t.btnW(plus_label, 22) + 2 else 0;
        const delete_w: f32 = if (!on_primary) subchat_close_size else 0;
        var family_tabs: [store_mod.MAX_BRANCHES + 1]f32 = @splat(t.tabW("s1"));
        family_tabs[0] = t.tabW("Main");
        const family_w = (if (have_n > 0) family_tabs[0] + 4 + @as(f32, @floatFromInt(have_n)) * (family_tabs[1] + 4) + delete_w else 0) + plus_w;
        var family_y = r.y;
        var family_right = tab_right - task_width - 8;
        if (family_w > 0 and tx + family_w > family_right) {
            // Use a second row when the family and the task action need the same space.
            tx = r.x;
            family_y = tab_end;
            family_right = r.x + r.width;
            tab_end += tab_h + 3;
        }
        if (have_n > 0) {
            const limit = family_right - tx - plus_w - delete_w - 4;
            t.fitTabs(family_tabs[0 .. have_n + 1], 4, limit);
            const tl_main = t.z("Main", .{});
            const main_r = t.Rect{ .x = tx, .y = family_y, .width = family_tabs[0], .height = tab_h };
            if (t.tab(main_r, tl_main, on_primary) and !on_primary)
                store.pushChatCmd(store_mod.mkChatCmd(.select_conv, primary, ""));
            famMark(main_r, null, famFind(fam[0..fam_n], primary), "Main", fam_log[0..fam_log_n]);
            tx += family_tabs[0] + 4;
            var bi: u8 = 0;
            var ti: usize = 1;
            while (bi < store_mod.MAX_BRANCHES) : (bi += 1) {
                if (!have[bi]) continue;
                var idb: [72]u8 = undefined;
                const bid = std.fmt.bufPrint(&idb, "{s}__s{d}", .{ primary, bi + 1 }) catch continue;
                const is_on = std.mem.eql(u8, active, bid);
                const lbl = t.z("s{d}", .{bi + 1});
                // Keep the close button inside the active tab, below its status dot.
                const trailing = if (is_on) delete_w else 0;
                const tab_r = t.Rect{ .x = tx, .y = family_y, .width = family_tabs[ti] + trailing, .height = tab_h };
                if (t.tabWithTrailingSpace(tab_r, lbl, is_on, trailing) and !is_on)
                    store.pushChatCmd(store_mod.mkChatCmd(.select_conv, bid, ""));
                const close = if (is_on) subchatCloseRect(tab_r) else null;
                famMark(tab_r, close, famFind(fam[0..fam_n], bid), lbl, fam_log[0..fam_log_n]);
                if (close) |xr| {
                    if (t.hovering(xr)) t.tip(xr, t.z("Delete local sub-chat {s}. Work files and cloud copies can remain.", .{lbl}));
                    if (t.buttonGhost(xr, "X", t.red, true))
                        store.pushChatCmd(store_mod.mkChatCmd(.delete_conv, bid, ""));
                }
                tx += tab_r.width + 4;
                ti += 1;
            }
        }
        if (can_branch) {
            const pb = t.Rect{ .x = tx + 2, .y = family_y + 2, .width = t.btnW(plus_label, 22), .height = 22 };
            if (t.buttonGhost(pb, plus_label, t.blue, true))
                store.pushChatCmd(store_mod.mkChatCmd(.branch_conv, "", ""));
        }
    }
    // right-aligned in the same tab row: seed a task from THIS conversation (its first user ask becomes
    // the prompt, the latest answer the key details). Pure UI-thread prefill — no commands fired.
    if (task_width > 0) {
        const sb = t.Rect{ .x = tab_right - task_width - 2, .y = r.y + 2, .width = task_width, .height = 24 };
        if (t.buttonGhost(sb, task_label, t.blue, true)) {
            schedResetForm(); // a CREATE seed must never inherit a half-open edit's id/provider fields
            setField(&ui.sc_name, if (conv_title.len > 0) conv_title else "chat task");
            for (msgs) |*m| {
                if (m.role == .user) {
                    setField(&ui.sc_prompt, m.textStr()); // the conversation's durable goal (its first ask)
                    break;
                }
            }
            var i: usize = msgs.len;
            while (i > 0) {
                i -= 1;
                if (msgs[i].role == .veil) {
                    setField(&ui.sc_details, msgs[i].textStr()); // setField clips to the field's 1200-byte cap
                    break;
                }
            }
            setTab(.scheduled);
            ui.sched_inner = .build;
        }
    }
    if (ui.chat_inner == .metrics) {
        drawChatMetrics(store, .{ .x = r.x, .y = tab_end, .width = r.width, .height = r.y + r.height - tab_end });
        return null;
    }
    if (ui.chat_inner == .files) {
        drawChatFiles(store, .{ .x = r.x, .y = tab_end, .width = r.width, .height = r.y + r.height - tab_end });
        return null;
    }
    return tab_end;
}

fn drawChatCenter(store: *Store, r: t.Rect, tabs: t.Rect, msgs: []const store_mod.ChatMsg, stream: []const u8, busy: bool, status: []const u8, cast_live: bool, conv_title: []const u8, convs: []const store_mod.ConvRow, active: []const u8) void {
    const read_only = dashboard.readOnly(active);
    const tab_end = if (read_only) drawDashboardHeader(store, r, tabs) else drawChatHeader(store, r, tabs, msgs, conv_title, convs, active) orelse return;
    // Only the text area grows under the resize grip; the toolbar keeps its height.
    const input_min: f32 = 96;
    const input_extra_max = @max(0, r.height * 0.5 - input_min);
    ui.input_extra = std.math.clamp(ui.input_extra, 0, input_extra_max);
    const chip_row_h: f32 = if (ui.c_attach.tex != null) 56 else 0;
    // The box grows with the draft, up to eight rows; dragged taller, it stays as it was put.
    const grown = areaRowH() * @as(f32, @floatFromInt(std.math.clamp(ui.c_input.rows, 2, 8) - 2));
    const input_h: f32 = input_min + @max(ui.input_extra, @min(grown, input_extra_max)) + chip_row_h;
    const status_h: f32 = 22;
    const role_h: f32 = @max(26, t.textH(12) + 10);
    const title_h = t.textH(14) + 15;
    const title_row = t.Rect{ .x = r.x, .y = tab_end, .width = r.width, .height = title_h };
    t.panel(title_row, t.bg_dark);
    const rv_ctl_w: f32 = if (read_only) 0 else drawRsvpControls(store, title_row); // the RSVP box and its speed
    t.textClip(conv_title, @intFromFloat(r.x + 14), @intFromFloat(tab_end + 7), 14, t.fg, @intFromFloat(@max(1, r.width - 28 - rv_ctl_w)));
    const progress_y = tab_end + title_h + 5;
    const progress_h = if (busy or cast_live) drawChatProgress(.{ .x = r.x, .y = progress_y, .width = r.width, .height = 0 }, status) else 0;
    const view_y = progress_y + progress_h;
    const footer_h = if (read_only) 0 else input_h + status_h + role_h + 14;
    const view = t.Rect{ .x = r.x, .y = view_y, .width = r.width, .height = @max(2, r.y + r.height - footer_h - view_y) };
    t.panelBordered(view, t.bg, t.border);
    if (read_only and msgs.len == 0) {
        _ = helpPara("This dashboard copy has no saved messages.", view.x + 14, view.y + 12, @max(1, view.width - 28));
        return;
    }
    const welcome: ?ChatWelcome = if (msgs.len == 0 and !busy and !cast_live and stream.len == 0) blk: {
        const cloud_label: ?[:0]const u8 = null;
        t.grid(view, CHAT_GRID_CELL, t.withAlpha(t.border, CHAT_GRID_ALPHA));
        break :blk ChatWelcome.init(view, cloud_label);
    } else null;

    const fsz: i32 = 14;
    // EXPAND STATE belongs to ONE conversation: uids are per-Store and a switch renumbers every row, so a uid
    // held over from the previous chat would open an unrelated block here. Drop the set and treat everything
    // the switch loaded as already-seen history (no auto-expand on a chat you just opened).
    var conv_key: u64 = 0xcbf29ce484222325;
    for (active) |c| conv_key = (conv_key ^ c) *% 0x100000001b3;
    if (ui.open_conv_key != conv_key) {
        ui.open_conv_key = conv_key;
        ui.sel_msg = null;
        ui.sel_dragging = false;
        sel_text_len = 0;
        ui.mh_width = 0;
        ui.open_n = 0;
        ui.thought_uid_hi = 0;
        if (welcome != null) ui.chat_scroll = 0;
        for (msgs) |*m| ui.thought_uid_hi = @max(ui.thought_uid_hi, m.uid);
    }
    // A reasoning trace the user has not seen yet opens BY ITSELF — it was just streaming live as a blockquote,
    // and folding it to a one-line chip the moment it commits takes away mid-read what the user was following.
    // Compared against the OLD watermark, committed after the pass: a trace is INSERTED above the answer it
    // produced, so array order is not uid order.
    {
        var hi = ui.thought_uid_hi;
        for (msgs) |*m| {
            if (m.uid <= ui.thought_uid_hi) continue;
            if (m.role == .thought) rowSetOpen(m.uid, true);
            hi = @max(hi, m.uid);
        }
        ui.thought_uid_hi = hi;
    }

    // total content height — from the per-message height CACHE (renderMsg word-wrap is expensive on long
    // chats). Rebuild the cache only when the message set or wrap width actually changed; otherwise reuse.
    var fp: u64 = 0;
    for (msgs) |*m| fp = fp *% 1000003 +% m.uid +% m.text_len +% (@as(u64, @intFromEnum(m.role)) << 56);
    for (ui.open_uids[0..ui.open_n]) |u| fp = fp *% 31 +% u; // expand/collapse changes a row's height
    // message set / wrap width changed → drop a stale selection — but NOT mid-drag, or a background message commit
    // (a cast_note row, the finalized veil answer) during an active drag would silently kill the in-progress select.
    const layout_changed = ui.mh_width != view.width or ui.mh_scale != t.uiScale() or ui.mh_mono != t.activeMonoUi();
    // A resize can happen between streams; invalidate even when no preview is drawn.
    if (layout_changed) ui.stream_h_len = std.math.maxInt(usize);
    if ((ui.mh_fp != fp or layout_changed) and !ui.sel_dragging) ui.sel_msg = null;
    if (ui.mh_count != msgs.len or layout_changed or ui.mh_fp != fp) {
        // INCREMENTAL rebuild: only rows whose own fingerprint changed re-measure. A width change isn't caught
        // by the per-row fp, so `wipe` (below) forces every cached height stale.
        const wipe = layout_changed; // wrap width changed → every cached height is stale
        for (msgs, 0..) |*m, i| {
            const open = rowOpen(m.uid);
            // uid is folded in (spread across the word by the golden-ratio multiply) so a row that SHIFTED into
            // this index — the insert/evict case — always re-measures instead of inheriting the old row's height.
            const mfp: u64 = (@as(u64, m.uid) *% 0x9E3779B97F4A7C15) ^ @as(u64, m.text_len) ^ (@as(u64, @intFromEnum(m.role)) << 56) ^ (if (open) @as(u64, 1) << 48 else 0) ^ (if (m.img_len > 0) @as(u64, 1) << 47 else 0); // img presence changes the row height (THUMB_H block)
            if (!wipe and i < ui.mh_count and ui.mh_mfp[i] == mfp) continue; // unchanged row — keep its height
            ui.mh[i] = if ((m.role == .thought or toolName(m.textStr()) != null) and !open)
                TOOL_CHIP_H // collapsed tool call / reasoning trace = a one-line chip
            else
                renderMsg(view, 0, m.role, m.textStr(), fsz, false, false, m.imgStr());
            ui.mh_mfp[i] = mfp;
        }
        ui.mh_count = msgs.len;
        ui.mh_width = view.width;
        ui.mh_scale = t.uiScale();
        ui.mh_mono = t.activeMonoUi();
        ui.mh_fp = fp;
    }
    // RSVP is typing one committed row out (a reply the reader has not finished, or a replay): that row is its
    // part on screen. A reply still being read takes that part's height, so it grows as the live reply did. A
    // replay types into the row's own full height, so nothing else in the chat moves while it runs.
    var rv_i: usize = std.math.maxInt(usize);
    var rv_grow: usize = std.math.maxInt(usize); // the row whose height is its typed part's
    var rv_text: []const u8 = "";
    if (ui.rv_uid != 0) {
        for (msgs, 0..) |*m, i| {
            if (m.uid != ui.rv_uid) continue;
            if ((m.role == .thought or toolName(m.textStr()) != null) and !rowOpen(m.uid)) {
                ui.rv_uid = 0; // folded to a chip under the replay: nothing left to type
                ui.rv_manual = false;
                break;
            }
            rv_i = i;
            // Never less than its first character: a row drawn with no text at all would lose its name for a frame.
            rv_text = m.textStr()[0..@min(@max(ui.rv_show, rsvp.firstInk(m.textStr())), m.text_len)];
            if (!ui.rv_manual) {
                rv_grow = i;
                if (rv_text.len != ui.rv_h_len or layout_changed) {
                    ui.rv_h = renderMsg(view, 0, m.role, rv_text, fsz, false, false, m.imgStr());
                    ui.rv_h_len = rv_text.len;
                }
            }
            break;
        }
    }
    var rv_click: u32 = 0; // a replay chip was clicked on this row (applied after the pass, so one frame agrees with itself)
    // Keep the reading cushion through stream -> committed-message transitions.
    var total: f32 = if (welcome) |w| w.offset(view) + w.content_h + 12 else 14 + MSG_LINE_H;
    for (msgs, 0..) |_, i| total += if (i == rv_grow) ui.rv_h else ui.mh[i];
    if (stream.len > 0) {
        // re-measure the live preview only when it actually grew (it only ever grows within a step)
        const stream_fp = std.hash.Wyhash.hash(0, stream);
        if (stream.len != ui.stream_h_len or layout_changed or stream_fp != ui.stream_h_fp) {
            ui.stream_h = renderMsg(view, 0, .veil, stream, fsz, false, true, ""); // measured as it is drawn: live
            ui.stream_h_len = stream.len;
            ui.stream_h_fp = stream_fp;
        }
        total += ui.stream_h;
    }
    if (cast_live) total += renderCastLive(view, 0, status, false);

    // Release any table-scrollbar drag on mouse-up here, ONCE per frame and unconditionally — renderTable's own
    // release is gated on the table being on-screen, so a table dragged off-screen and released there would
    // otherwise leave tbl_hgrab stuck and hijack a later click when it scrolls back into view.
    if (!rl.isMouseButtonDown(.left)) ui.tbl_hgrab = 0;
    const wheel = rl.getMouseWheelMove();
    // Shift+wheel is reserved for panning a wide markdown table horizontally (renderTable) — so a plain wheel
    // scrolls the conversation, and Shift+wheel over a table pans it instead of also moving the chat.
    if (wheel != 0 and t.hovering(view) and !overCommands() and !(rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift))) {
        ui.chat_scroll -= wheel * 3 * MSG_LINE_H;
        ui.chat_follow = false;
    }
    // Keys page the transcript too (no wheel needed): PageUp/PageDown always on this tab; Home/End only while
    // the composer is not focused, where they move the caret. Each is the user's own scroll, so it parks follow
    // like a wheel tick does — and a PageDown that lands at the bottom re-arms it, like a wheel-down there.
    var paged_down = false;
    if (ui.open_dd == .none) {
        const page_h = @max(MSG_LINE_H * 3, view.height - MSG_LINE_H * 2);
        const caret = ui.focus == .c_input or ui.focus == .c_rename;
        const boxed = ui.focus == .c_input and ui.c_input.rows > ui.c_input.shown; // the draft is longer than its box: its keys
        if (!boxed and rl.isKeyPressed(.page_up)) {
            ui.chat_scroll -= page_h;
            ui.chat_follow = false;
        }
        if (!boxed and rl.isKeyPressed(.page_down)) {
            ui.chat_scroll += page_h;
            paged_down = true;
        }
        if (!caret and rl.isKeyPressed(.home)) {
            ui.chat_scroll = 0;
            ui.chat_follow = false;
        }
        if (!caret and rl.isKeyPressed(.end)) ui.chat_follow = true;
    }
    const max_scroll = chatScrollLimit(total, view.height, ui.chat_scroll, ui.chat_follow, layout_changed or ui.chat_reflow or ui.chat_view_h != view.height, MSG_LINE_H * 2);
    ui.chat_reflow = false;
    ui.chat_view_h = view.height;
    if (ui.chat_follow and welcome == null) ui.chat_scroll = max_scroll;
    if (ui.chat_scroll < 0) ui.chat_scroll = 0;
    if (ui.chat_scroll > max_scroll) ui.chat_scroll = max_scroll;
    // Re-arm follow ONLY on user intent: a wheel-DOWN tick that lands at the bottom (the jump button and
    // message-send re-arm elsewhere). The old rule — "position at bottom ⇒ follow" — re-armed itself whenever
    // max_scroll moved under a parked position: streaming reflow and ring eviction change `total` every few
    // frames mid-turn, so a reader who wheeled up got clamped to the shifting bottom for one frame and then
    // dragged along with it — the reported rubber-band. Being AT the bottom is not the same as having ASKED
    // to follow it.
    if (((wheel < 0 and t.hovering(view)) or paged_down) and ui.chat_scroll >= max_scroll - 1) ui.chat_follow = true;

    // floating "scroll to bottom" (drawn after endScissorMode below): visible only while scrolled away from the
    // bottom — follow re-arms only on a user's own wheel-down/jump/send now, so !chat_follow IS "reading back".
    const show_jump = welcome == null and !ui.chat_follow and max_scroll - ui.chat_scroll > 4;
    const jump_label = "Latest";
    const jump_w = t.btnW(jump_label, 30);
    const jump_r = t.Rect{ .x = view.x + (view.width - jump_w) / 2, .y = view.y + view.height - 39, .width = jump_w, .height = 30 };

    rl.beginScissorMode(@intFromFloat(view.x + 1), @intFromFloat(view.y + 1), @intFromFloat(view.width - 2), @intFromFloat(view.height - 2));
    sel_line_n = 0; // rebuild this frame's selection line-geometry as we draw
    var yy: f32 = view.y + 14 - ui.chat_scroll;
    const vtop = view.y;
    const vbot = view.y + view.height;
    for (msgs, 0..) |*m, i| {
        const y0 = yy;
        yy = y0 + (if (i == rv_grow) ui.rv_h else ui.mh[i]); // cached height (draw + measure share layout, so this matches renderMsg's advance)
        cur_sel_msg = std.math.maxInt(usize); // default: don't capture (tool chips etc. aren't selectable prose)
        // CULL: a message fully above or below the viewport costs nothing — skip the word-wrap+draw entirely.
        // This is the big win on long scrollback (render ~a screenful, not the whole history, every frame).
        if (yy < vtop or y0 > vbot) continue;
        if (m.role == .thought) {
            // The reasoning trace stays OPEN once it is open — a fresh one auto-expands (it was just streaming
            // live) and nothing but the user's own click on the header collapses it. Excluded from the model's
            // history, so leaving it open costs nothing but screen.
            if (rowOpen(m.uid)) {
                rv_draw = if (i != rv_i) .off else if (rv_text.len >= m.text_len) .whole else .live;
                _ = renderMsg(view, y0, m.role, if (i == rv_i) rv_text else m.textStr(), fsz, true, false, m.imgStr());
                rv_draw = .off;
                // copy chip: flush RIGHT and only while the row is hovered (a reasoning block has no token-cost
                // label to its right, so a mid-row chip would read as floating).
                if (t.hovering(t.Rect{ .x = view.x + 2, .y = y0, .width = view.width - 4, .height = yy - y0 }) and t.hovering(view)) {
                    if (copyChip(view.x + view.width - 60, y0 + 3)) {
                        copyToClipboard(m.textStr());
                        markCopied();
                    }
                    // RSVP: type this reasoning out again at the reading speed
                    if (rsvpOn() and m.text_len > 0 and replayChip(view.x + view.width - 110, y0 + 3, i == rv_i)) rv_click = m.uid;
                }
                const hdr = t.Rect{ .x = view.x + 2, .y = y0, .width = view.width - 132, .height = 20 };
                if (t.hovering(hdr) and t.hovering(view) and rl.isMouseButtonPressed(.left)) rowToggleByUser(m.uid, false);
            } else if (thoughtChip(view, y0, false, m.textStr())) {
                rowToggleByUser(m.uid, true);
            }
            continue;
        }
        if (toolName(m.textStr())) |tn| {
            // Tool calls render as a compact chip (raw JSON/result hidden). Click to expand/collapse; the full
            // text is untouched in the message, so the model still receives it and copy still grabs it. Each
            // chip is independent — opening one no longer closes whatever else the user left open.
            if (rowOpen(m.uid)) {
                _ = renderMsg(view, y0, m.role, m.textStr(), fsz, true, false, m.imgStr());
                // the token cost lives in the expanded dropdown (top-right), not the collapsed line
                t.text(t.z("~{d} tok", .{tokCostOf(m.textStr())}), @intFromFloat(view.x + view.width - 76), @intFromFloat(y0 + 6), 11, t.comment);
                // expanded tool text is copyable like any other message
                if (copyChip(view.x + view.width - 126, y0 + 3)) {
                    copyToClipboard(m.textStr());
                    markCopied();
                }
                // …and a Cloudflare deploy's live URL is one click from the browser
                if (liveUrlIn(m.textStr())) |url| {
                    if (openChip(view.x + view.width - 196, y0 + 3)) store.pushCmd(store_mod.mkCmd(.open_url, "", url));
                }
                const hdr = t.Rect{ .x = view.x + 2, .y = y0, .width = view.width - 132, .height = 20 };
                if (t.hovering(hdr) and t.hovering(view) and rl.isMouseButtonPressed(.left)) rowToggleByUser(m.uid, false);
            } else if (toolChipEx(view, y0, tn, false, liveUrlIn(m.textStr()), store)) {
                rowToggleByUser(m.uid, true);
            }
            continue;
        }
        cur_sel_msg = i; // capture THIS message's text-line geometry for selection
        if (i == rv_i) cur_sel_msg = std.math.maxInt(usize); // typed out by RSVP: it changes every frame, like the live reply
        cur_sel_char0 = 0;
        const mrect = t.Rect{ .x = view.x + 2, .y = y0 - 4, .width = view.width - 8, .height = yy - y0 };
        rv_draw = if (i != rv_i) .off else if (rv_text.len >= m.text_len) .whole else .live;
        _ = renderMsg(view, y0, m.role, if (i == rv_i) rv_text else m.textStr(), fsz, true, false, m.imgStr());
        rv_draw = .off;
        // whole-message copy chip on hover (beside the role label)
        if (m.text_len > 0 and t.hovering(mrect) and t.hovering(view)) {
            if (copyChip(view.x + view.width - 60, y0)) {
                copyToClipboard(m.textStr());
                markCopied();
            }
            // RSVP: type this reply out again at the reading speed
            if (rsvpOn() and m.role == .veil and replayChip(view.x + view.width - 110, y0, i == rv_i)) rv_click = m.uid;
        }
    }
    cur_sel_msg = std.math.maxInt(usize); // the streaming/cast-live rows change every frame — not selectable
    if (stream.len > 0) {
        // feed the thinking mark's energy: note whenever the stream actually GREW this frame
        if (stream.len != ui.live_len_prev) {
            ui.live_len_prev = stream.len;
            ui.live_change_t = rl.getTime();
        }
        rv_draw = if (rsvpOn()) .live else .off; // the live reply: its last token may still be on its way
        yy = renderMsg(view, yy, .veil, stream, fsz, true, true, "");
        rv_draw = .off;
    }
    if (cast_live) yy = renderCastLive(view, yy, status, true);
    const staged_starter = if (welcome) |w| w.draw(view, store) else false;
    // TEXT SELECTION: drag over the message text to select; the highlight + cached copy text are computed from the
    // line geometry captured above. A plain click (no drag) clears the selection. Ctrl+C (handled in handleKeys)
    // copies sel_text. Gated on hovering the chat view + not on a tool/copy chip row.
    const mp = rl.getMousePosition();
    // (the jump button owns its press — a click on it must not also set an empty selection; the scrollbar's
    // track likewise, and a thumb drag in progress is not a selection drag)
    if (t.hovering(view) and rl.isMouseButtonPressed(.left) and !(show_jump and t.hovering(jump_r)) and !ui.chat_sb_drag and !t.hovering(vScrollbarTrack(view))) {
        if (selHit(mp.x, mp.y)) |h| {
            ui.sel_msg = h.msg;
            ui.sel_anchor = h.flat;
            ui.sel_cursor = h.flat;
            ui.sel_dragging = true;
        } else ui.sel_msg = null;
    }
    if (ui.sel_dragging) {
        if (rl.isMouseButtonDown(.left)) {
            if (selHit(mp.x, mp.y)) |h| {
                if (ui.sel_msg == h.msg) ui.sel_cursor = h.flat;
            }
        } else ui.sel_dragging = false;
    }
    drawSelection();
    rl.endScissorMode();
    // RSVP replay chip: a click on the row being typed stops it (the whole row shows again); on any other row
    // it types that row from its start.
    if (rv_click != 0) {
        ui.sel_msg = null; // the chip owns its press: no selection starts under it, none is left on a row that restarts
        ui.sel_dragging = false;
        if (ui.rv_uid == rv_click) {
            ui.rv_uid = 0;
            ui.rv_manual = false;
        } else {
            ui.rv_uid = rv_click;
            ui.rv_manual = true;
            ui.rv_show = 0;
            ui.rv_play.reset();
            ui.rv_h_len = std.math.maxInt(usize);
        }
    }

    // floating "scroll to bottom": small, minimal, semi-transparent — only while scrolled away from the bottom.
    // Drawn OUTSIDE the scissor so it floats above the messages; click snaps to the bottom + re-arms sticky
    // follow.
    if (show_jump) {
        t.panelBordered(jump_r, t.bg, t.border);
        if (t.buttonGhost(jump_r, jump_label, t.blue, true)) {
            ui.chat_follow = true;
            ui.chat_scroll = max_scroll;
        }
    }
    // The transcript's scrollbar, outside the scissor at the view's right edge. The wheel, the keys and this all
    // move chat_scroll; a drag that lands at the bottom re-arms follow exactly as a wheel-down tick there does,
    // and one that leaves it parks follow like any other reading-back.
    {
        const sb_before = ui.chat_scroll;
        const sb_after = vScrollbar(view, max_scroll + view.height, ui.chat_scroll, &ui.chat_sb_drag, &ui.chat_sb_grab);
        if (sb_after != sb_before) {
            ui.chat_scroll = sb_after;
            ui.chat_follow = sb_after >= max_scroll - 1;
        }
    }

    if (read_only) return;
    // status line — CLIPPED to leave room for the auto-loop label at the right (a long "subtask 5/6 (inline): ..."
    // status would otherwise run under the toggle). The auto-loop label geometry is computed FIRST so the clip
    // width subtracts it; both sit on the same status row.
    var sy = view.y + view.height + 4;
    const loop_state = blk: {
        store.lock();
        defer store.unlock();
        break :blk [2]bool{ store.chat_loop, store.chat_loop_afk };
    };
    const afk_on = loop_state[1];
    const loop_on = loop_state[0] or afk_on;
    // a running goal loop (the server's `goal` frames) reads as itself; otherwise the auto-loop tier
    const goal_row = blk: {
        store.lock();
        defer store.unlock();
        break :blk .{ store.chat_goal_live and store.chat_server_turn, store.chat_goal_iter, store.chat_goal_improved };
    };
    const ltxt: [:0]const u8 = if (goal_row[0]) t.z("goal: {d} done, {d} better", .{ goal_row[1], goal_row[2] }) else if (afk_on) t.z("running: afk", .{}) else if (loop_on) t.z("running: on", .{}) else t.z("running: off", .{});
    const ltw: f32 = @floatFromInt(t.measure(ltxt, 12));
    const gtw: f32 = 0; // the Agent Garrett on/off label used to sit here
    const status_clip_w: i32 = @intFromFloat(@max(1, r.width - ltw - gtw - 32));
    const private = privateMode(store);
    // Private mode spends nothing of the account: no meter, and no refusal to explain.
    const chat_acct: garrett_setup.Account = if (private) .{} else accountSnap(store);
    if (busy) {
        const dots: usize = @intFromFloat(@mod(rl.getTime() * 2.5, 4.0));
        const dstr = [_][]const u8{ "", ".", "..", "..." };
        var sb: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&sb, "{s}{s}", .{ if (status.len > 0) status else "working", dstr[dots] }) catch "working";
        t.textClip(line, @intFromFloat(r.x + 4), @intFromFloat(sy), 12, t.cyan, status_clip_w);
        // the running task's own "cancel", right after its status ("running poll on this machine... 12s"):
        // ends that one tool and lets the turn go on — Stop, in the send column, is for the whole turn
        if (ui.run_task_len > 0) {
            const cl = t.z("cancel", .{});
            const cw = t.btnW(cl, 18);
            const lw: f32 = @floatFromInt(@min(t.measure(t.zs(line), 12), status_clip_w));
            const cr = t.Rect{ .x = r.x + 4 + lw + 10, .y = sy - 3, .width = cw, .height = 18 };
            if (cr.x + cw < r.x + r.width - ltw - gtw - 28 and t.buttonGhost(cr, cl, t.red, true))
                store.pushChatCmd(store_mod.mkChatCmd(.task_cancel, ui.run_task[0..ui.run_task_len], ""));
        }
    } else if (status.len > 0) {
        t.textClip(status, @intFromFloat(r.x + 4), @intFromFloat(sy), 12, t.comment, status_clip_w);
    } else if (chat_acct.stopDoor()) |door| stop: {
        // The account cannot run hosted work, so a message sent now is refused (the transcript's "server
        // error" line). Say why on the row right under it, with the page that ends it one click away: the
        // same billing link the Settings buttons ask for. Nothing is charged from here.
        var ub: [96]u8 = undefined;
        var mb: [96]u8 = undefined;
        const why = chat_acct.stopLine(&ub) orelse break :stop;
        const up: garrett_setup.Account.Plan = chat_acct.roomier() orelse .{};
        const full: [:0]const u8 = switch (door) {
            .plans => "See plans",
            .upgrade => t.z("Move to {s} ({d} requests a day)", .{ up.name.str(), up.daily }),
            .credits => t.zs(chat_acct.creditLabel(&mb)),
            .billing => "Manage billing",
        };
        const room: f32 = r.width - ltw - gtw - 28 - 4;
        const why_w: f32 = @floatFromInt(t.measure(t.zs(why), 12));
        const label: [:0]const u8 = if (t.btnW(full, 18) + 10 + why_w <= room) full else switch (door) {
            .plans => "Plans",
            .upgrade => "Upgrade",
            .credits => "Buy credits",
            .billing => "Billing",
        };
        const bw = t.btnW(label, 18);
        const text_w: f32 = @min(why_w, @max(0, room - bw - 10));
        if (text_w >= 1) t.textClip(why, @intFromFloat(r.x + 4), @intFromFloat(sy), 12, t.red, @intFromFloat(text_w));
        const br = t.Rect{ .x = r.x + 4 + text_w + (if (text_w >= 1) @as(f32, 10) else 0), .y = sy - 3, .width = bw, .height = 18 };
        if (br.x + bw <= r.x + 4 + room and t.buttonGhost(br, label, t.green, true)) {
            if (door.intent()) |intent| {
                store.pushCmd(store_mod.mkCmd(.garrett_billing, intent, if (door == .upgrade) up.id.str() else ""));
            } else store.pushCmd(store_mod.mkCmd(.open_url, "", garrett_setup.plans));
        }
    }
    // AUTO-LOOP toggle (full-auto: the AI writes + sends its own next message toward the goal until DONE or the
    // 12-step cap). Plain clickable label — no button chrome; the TEXT alone turns green when engaged.
    // DOUBLE-CLICK escalates to the THIRD TIER, auto-loop-afk (orange): the loop NEVER backs itself out —
    // no DONE, no failure, no cap, no cast pause ends it; it runs until the user clicks it off or hits Stop.
    const ltog = t.Rect{ .x = r.x + r.width - ltw - 8, .y = sy - 3, .width = ltw + 10, .height = t.textH(12) + 6 };
    const lhot = t.hovering(ltog) and !overCommands();
    t.text(ltxt, @intFromFloat(ltog.x + 3), @intFromFloat(sy), 12, if (afk_on) t.orange else if (loop_on) t.green else if (lhot) t.fg_dim else t.comment);
    if (lhot) t.wantCursor(.pointing_hand);
    if (lhot and rl.isMouseButtonPressed(.left)) {
        // Manual double-click detection (raylib has none): two presses on the label within 400ms. The first
        // press of the pair still runs the single-click toggle — the second overrides whatever it did with afk.
        const S = struct {
            var last_click: f64 = -1e9;
        };
        const nowt = rl.getTime();
        const dbl = (nowt - S.last_click) < 0.40;
        S.last_click = nowt;
        var mode: u8 = 0; // where this click landed: 0=off 1=on 2=afk
        {
            store.lock();
            defer store.unlock();
            if (dbl) { // double-click = enter afk from ANY state
                store.chat_loop = true;
                store.chat_loop_afk = true;
                mode = 2;
            } else if (store.chat_loop_afk) { // single click while afk = fully off (the way out, besides Stop)
                store.chat_loop_afk = false;
                store.chat_loop = false;
                mode = 0;
            } else {
                store.chat_loop = !store.chat_loop;
                mode = if (store.chat_loop) 1 else 0;
            }
        }
        // Turning it on with an idle, non-empty conversation kicks the first iteration immediately; otherwise it
        // engages after the next turn settles.
        if (mode > 0) store.pushChatCmd(store_mod.mkChatCmd(.loop_kick, "", ""));
        // Turning it OFF: for a LOCAL-engine turn this just stops new iterations (the in-flight turn finishes). But
        // when the SERVER is driving this conv's loop, ONE persistent turn IS the loop — clearing the local flag does
        // nothing to it, so post a Stop to actually halt the server-side loop (Stop is the sole afk exit besides this).
        if (mode == 0) {
            const server_driving = blk_sd: {
                store.lock();
                defer store.unlock();
                break :blk_sd store.chat_server_turn;
            };
            if (server_driving) store.pushChatCmd(store_mod.mkChatCmd(.stop_turn, "", ""));
        }
        if (mode == 2) {
            store.pushNotif("Running: afk", "runs forever - no DONE, failure, or cap stops it; click the toggle (or Stop) to end it", 1);
        } else if (mode == 1) {
            store.pushNotif("Running: on", "Agent Garrett will drive the conversation until it's done (double-click for afk: never stops)", 1);
        } else {
            store.pushNotif("Running: off", "stopping after the current turn", 1);
        }
    }
    sy += status_h;

    // One panel groups the prompt and its actions. The grip adds room for the draft.
    const grab = t.Rect{ .x = r.x, .y = sy - 5, .width = r.width, .height = 8 };
    const grab_hot = (t.hovering(grab) and !overCommands()) or ui.input_dragging;
    if (grab_hot) {
        t.fillRect(@intFromFloat(r.x + r.width / 2 - 24), @intFromFloat(sy - 3), 48, 3, t.withAlpha(t.blue, 170));
        t.wantCursor(.resize_ns);
        ui.input_active = true; // keep the frame rate up while adjusting
    }
    if (grab_hot and rl.isMouseButtonPressed(.left)) ui.input_dragging = true;
    if (ui.input_dragging) {
        if (rl.isMouseButtonDown(.left)) {
            ui.input_extra = std.math.clamp(ui.input_extra - rl.getMouseDelta().y, 0, input_extra_max);
        } else ui.input_dragging = false;
    }
    const composer = t.Rect{ .x = r.x, .y = sy, .width = r.width, .height = input_h };
    ui.cmd_box = composer;
    const input_focused = ui.focus == .c_input;
    t.panelBordered(.{ .x = composer.x, .y = composer.y + 2, .width = composer.width, .height = composer.height }, t.withAlpha(t.fg, 12), t.withAlpha(t.border, 0));
    t.panelBordered(composer, t.bg, if (input_focused) t.blue else t.border);
    const controls_h: f32 = 40;
    const cf = t.Rect{ .x = composer.x + 4, .y = sy, .width = composer.width - 8, .height = input_h - controls_h };
    var model_pickable = false;
    const server_steerable = blk: {
        store.lock();
        defer store.unlock();
        const settings = &store.settings;
        model_pickable = settings.chat_kind != 2; // a custom URL's model is typed in Settings: there is no list to pick from
        break :blk store.chat_server_turn;
    };
    const running = busy or loop_on or server_steerable;
    const placeholder: [:0]const u8 = if (server_steerable) "Steer the running turn..." else "Message Agent Garrett...";
    textArea(cf, &ui.c_input, input_focused, placeholder, .c_input, chip_row_h);
    // ATTACHMENT CHIP: the pending image's thumbnail sits at the composer's top-left (above the first text line),
    // with a ✕ to drop it. drawTexturePro is legal here — drawChatCenter runs on the main/GL thread.
    if (ui.c_attach.tex) |atex| {
        const cpad: f32 = 6;
        const aw: f32 = @floatFromInt(@max(1, ui.c_attach.w));
        const ah: f32 = @floatFromInt(@max(1, ui.c_attach.h));
        const scale = @min(46 / ah, @min(220, @max(1, cf.width - 38)) / aw);
        const chip_w = aw * scale;
        const chip_h = ah * scale;
        const cx = cf.x + cpad;
        const cy = cf.y + cpad;
        // opaque backdrop + border so the thumbnail reads over any typed text behind it
        t.fillRect(@intFromFloat(cx - 2), @intFromFloat(cy - 2), @intFromFloat(chip_w + 4), @intFromFloat(chip_h + 4), t.withAlpha(t.bg, 235));
        t.panelBordered(.{ .x = cx - 2, .y = cy - 2, .width = chip_w + 4, .height = chip_h + 4 }, t.withAlpha(t.bg, 0), t.border);
        const asrc = t.Rect{ .x = 0, .y = 0, .width = aw, .height = ah };
        const adst = t.Rect{ .x = cx, .y = cy, .width = chip_w, .height = chip_h };
        rl.drawTexturePro(atex, asrc, adst, .{ .x = 0, .y = 0 }, 0, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
        const xs: f32 = 18;
        const xr = t.Rect{ .x = cx + chip_w + 5, .y = cy, .width = xs, .height = xs };
        if (t.buttonSolid(xr, t.z("x", .{}), t.red, true)) ui.c_attach.clear();
    }
    // Shift+Enter starts a new line in EVERY turn state (drafting a multi-paragraph message or steer): editField types it,
    // and every send/post key below gates on !shift, so it never doubles with a send.
    const button_h: f32 = 32;
    const send_w = @min(composer.width * 0.41, @max(t.btnW("Send", button_h), t.btnW("Stop", button_h)));
    const sendb = t.Rect{ .x = composer.x + composer.width - send_w - 7, .y = sy + input_h - button_h - 6, .width = send_w, .height = button_h };
    var meta_right = sendb.x - 10;
    const shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
    const enter = !staged_starter and !shift and !ui.cmd_ate_enter and ui.focus == .c_input and (rl.isKeyPressed(.enter) or rl.isKeyPressed(.kp_enter));
    if (running) {
        if (server_steerable) {
            var postb = sendb;
            postb.x -= send_w + 6;
            meta_right = postb.x - 10;
            const can_post = ui.c_input.len > 0;
            const post_click = t.buttonSolid(postb, "Post", t.blue, can_post);
            if (t.button(sendb, "Stop", t.red, true)) store.pushChatCmd(store_mod.mkChatCmd(.stop_turn, "", ""));
            if (can_post and (post_click or enter)) {
                store.pushChatCmd(store_mod.mkChatCmd(.steer_turn, "", ui.c_input.str()));
                ui.c_input.clear();
                if (ui.c_attach.tex != null) store.pushNotif("Image kept for your next message", "The running turn accepts text instructions.", 1);
                ui.chat_follow = true;
            }
        } else {
            if (t.button(sendb, "Stop", t.red, true)) store.pushChatCmd(store_mod.mkChatCmd(.stop_turn, "", ""));
        }
    } else {
        const can_send = ui.c_input.len > 0;
        const clicked = t.buttonSolid(sendb, "Send", t.blue, can_send);
        if (can_send and (clicked or enter)) {
            var cmd = store_mod.mkChatCmd(.send, "", ui.c_input.str());
            const ap = ui.c_attach.pathStr(); // carry the SOURCE image path (not pixels) to the chat thread
            if (ap.len > 0) {
                const an = @min(ap.len, cmd.attach_path.len);
                @memcpy(cmd.attach_path[0..an], ap[0..an]);
                cmd.attach_path_len = @intCast(an);
            }
            store.pushChatCmd(cmd);
            ui.c_input.clear();
            ui.c_attach.clear();
            ui.chat_follow = true;
        }
    }
    const meta_y: i32 = @intFromFloat(sendb.y + (button_h - t.textH(12)) / 2);
    const used = ui.c_input.len;
    if (used > 0 and meta_right - composer.x > 76) {
        const limit = inputCharLimit(composerTier(store));
        const count = t.z("{d}/{d}", .{ used, limit });
        const count_w: f32 = @floatFromInt(t.measure(count, 11));
        const color = if (used > limit) t.red else if (used * 5 > limit * 4) t.orange else t.fg_dim;
        t.text(count, @intFromFloat(meta_right - count_w), meta_y, 11, color);
        meta_right -= count_w + 10;
    }
    const model_x = composer.x + 14;
    // THE MODEL, PICKED IN THE CHAT: the name by the Send button opens the routing styles (flushRouteStyles), or in
    // private mode the same MODEL list Settings shows (flushChatDropdown, role 0), so changing model no longer means
    // leaving the conversation. The pick is saved like a Settings change and the next message is sent on it; a turn
    // already running keeps the model it started with. Raw rl input, like `selector`, so the anchor still toggles
    // while its own list holds the block-clicks overlay.
    var label_buf: [160]u8 = undefined;
    var typed_model = false; // a custom address has no list to pick from: its model is typed in Settings
    const label: []const u8 = if (!private) hostedModels(store, &label_buf) else own: {
        store.lock();
        defer store.unlock();
        typed_model = store.settings.chat_kind == 2;
        const m = store.settings.chatModel();
        if (m.len == 0) break :own "choose a model";
        @memcpy(label_buf[0..m.len], m);
        break :own label_buf[0..m.len];
    };
    if (meta_right > model_x) {
        const avail = meta_right - model_x;
        const pick = true;
        const open = ui.open_dd == .chat_model;
        const lw: f32 = @min(avail, @as(f32, @floatFromInt(t.measure(t.zs(label), 12))) + (if (pick) @as(f32, 16) else 0));
        const anchor = t.Rect{ .x = model_x - 6, .y = sendb.y, .width = lw + 12, .height = button_h };
        const hot = pick and t.hovering(anchor);
        const can_toggle = ui.open_dd == .none or open;
        t.textClip(label, @intFromFloat(model_x), meta_y, 12, if (open or (hot and can_toggle)) t.blue else t.fg_dim, @intFromFloat(@max(1, lw - (if (pick) @as(f32, 16) else 0))));
        if (pick and lw > 24) t.caret(model_x + lw - 6, @as(f32, @floatFromInt(meta_y)) + t.textH(12) / 2, if (open) .up else .down, 8, if (open or (hot and can_toggle)) t.blue else t.comment);
        if (hot and can_toggle) t.wantCursor(.pointing_hand);
        if (hot and can_toggle and rl.isMouseButtonPressed(.left)) {
            if (typed_model) {
                setTab(.settings);
                selectSettingsPage(1);
                return;
            }
            ui.open_dd = if (open) .none else .chat_model;
            ui.dd_rect = .{ .x = anchor.x, .y = anchor.y, .width = @max(300, anchor.width), .height = anchor.height };
            ui.dd_scroll = 0;
        }
    } else if (ui.open_dd == .chat_model) {
        ui.open_dd = .none; // the composer got too narrow to show the anchor: drop its list
    }

    // ROLE PICKER anchor — BELOW the input, in the row reserved by role_h. Idle-only (not busy, not looping,
    // no status) so it never fires mid-turn. Clicking opens the list (flushChatRoleDropdown, drawn on top at
    // the end of drawChat); picking a role SENDS its doctrine as the next message and the turn starts. The
    // list auto-flips ABOVE the anchor since it sits near the pane bottom (drawList handles the cramped case).
    const role_y = sy + input_h + 3;
    // Share the row with the role picker without drawing the balance over it.
    const show_role = !busy and !loop_on and status.len == 0 and roles_mod.all().len > 0;
    var role_label: [:0]const u8 = "+ Give Agent Garrett a role";
    {
        var ub: [96]u8 = undefined;
        if (chat_acct.usageLine(&ub)) |line| {
            const utxt = t.z("{s}", .{line});
            const uw: f32 = @floatFromInt(t.measure(utxt, 12));
            const meter_w: f32 = 54;
            if (uw + meter_w + 8 + @as(f32, @floatFromInt(t.measure(role_label, 12))) + 40 > r.width) role_label = "+ Role";
            const reserved: f32 = if (show_role) @as(f32, @floatFromInt(t.measure(role_label, 12))) + 40 else 16;
            const avail = @max(0, r.width - reserved);
            const left = chat_acct.usage();
            const level: garrett_setup.Account.Level = if (left) |u| u.level else if (chat_acct.active) .fine else .out;
            if (avail >= 1) {
                // THE METER: what is left as a bar and in words, and the way to the page with the history, the credits
                // and the plans. The bar is dropped first where the row is too narrow for both.
                const tint = switch (level) {
                    .fine => t.comment,
                    .low => t.orange,
                    .out => t.red,
                };
                const tx = r.x + r.width - @min(uw, avail) - 8;
                const limit: i64 = if (left) |u| u.limit else 0;
                const bar = limit > 0 and uw + meter_w + 8 <= avail;
                const hit = t.Rect{ .x = if (bar) tx - meter_w - 8 else tx, .y = role_y - 2, .width = @min(uw, avail) + (if (bar) meter_w + 8 else 0) + 8, .height = role_h - 2 };
                const hot = t.hovering(hit) and ui.open_dd == .none;
                if (bar) {
                    const by: i32 = @intFromFloat(role_y + 2 + (t.textH(12) - 6) / 2);
                    const fill = meter_w * @as(f32, @floatFromInt(@min(left.?.left, limit))) / @as(f32, @floatFromInt(limit));
                    t.fillRect(@intFromFloat(hit.x), by, @intFromFloat(meter_w), 6, t.border);
                    if (fill >= 1) t.fillRect(@intFromFloat(hit.x), by, @intFromFloat(fill), 6, if (level == .fine) t.green else tint);
                }
                t.textClip(utxt, @intFromFloat(tx), @intFromFloat(role_y + 2), 12, if (hot) t.blue else tint, @intFromFloat(avail));
                if (hot) {
                    t.wantCursor(.pointing_hand);
                    t.tip(hit, "See your usage, buy credits or change plan");
                    if (rl.isMouseButtonPressed(.left)) {
                        openUsage(store);
                        return;
                    }
                }
            }
        }
    }
    if (show_role) {
        const rlbl = role_label;
        const rw_lbl: f32 = @floatFromInt(t.measure(rlbl, 12));
        const ra = t.Rect{ .x = r.x + 8, .y = role_y, .width = rw_lbl + 16, .height = role_h - 4 };
        const open = ui.open_dd == .chat_role;
        const rhot = t.hovering(ra);
        // Raw rl input (like the `selector` widget), so the anchor toggles even while its own list holds the
        // block-clicks overlay open. can_toggle mirrors selector: only this anchor may act while it is open.
        const can_toggle = ui.open_dd == .none or open;
        t.text(rlbl, @intFromFloat(ra.x + 6), @intFromFloat(role_y + 2), 12, if (open or rhot) t.blue else t.comment);
        if (can_toggle and rhot) t.wantCursor(.pointing_hand);
        if (can_toggle and rhot and rl.isMouseButtonPressed(.left)) {
            ui.open_dd = if (open) .none else .chat_role;
            ui.dd_rect = .{ .x = ra.x, .y = ra.y, .width = @max(260, ra.width), .height = ra.height };
            ui.dd_scroll = 0;
        }
    } else if (ui.open_dd == .chat_role) {
        ui.open_dd = .none; // the row went busy/looping out from under an open list — drop it
    }
    // (The Cloudflare login/profile used to share this row as a chip; it now lives as a card
    // pinned under the chats list — drawCfProfileCard — where it stays visible mid-turn too.)
}

/// A small labeled stat readout (label above, big value below) — compact, borderless, for the Metrics row.
fn metricStat(x: f32, y: f32, label: [:0]const u8, value: [:0]const u8) void {
    t.text(label, @intFromFloat(x), @intFromFloat(y), 11, t.comment);
    t.text(value, @intFromFloat(x), @intFromFloat(y + 15), 18, t.fg);
}

/// A titled bar chart of `vals` (one bar per sample, newest at the right), scaled to its own max. Bars for a
/// failed call are tinted red. Returns the next y below the chart — a fixed 92px below the y it was given, which
/// the caller's block pitch depends on. WHICH samples belong on a chart is the CALLER's decision: the first-byte
/// chart is fed only the streamed subset, because a blocking call has no first byte to plot.
fn barRow(r: t.Rect, label: [:0]const u8, vals: []const f32, samples: []const store_mod.TurnMetric, color: t.Color, y: f32) f32 {
    const pad: f32 = 14;
    t.text(label, @intFromFloat(r.x + pad), @intFromFloat(y), 12, t.fg_dim);
    const gy = y + 18;
    const gh: f32 = 54;
    const gw = r.width - pad * 2;
    const n = vals.len;
    var maxv: f32 = 0.0001;
    for (vals) |v| {
        if (v > maxv) maxv = v;
    }
    // max-value label at the top-right of the chart
    t.text(t.z("{d:.0}", .{maxv}), @intFromFloat(r.x + r.width - pad - 44), @intFromFloat(y), 11, t.comment);
    const slot = if (n > 0) gw / @as(f32, @floatFromInt(n)) else gw;
    const bw = @max(2.0, slot - 1.0);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const h = @max(1.0, vals[i] / maxv * gh);
        const bx = r.x + pad + @as(f32, @floatFromInt(i)) * slot;
        const c = if (samples[i].ok) color else t.redMark();
        t.fillRect(@intFromFloat(bx), @intFromFloat(gy + gh - h), @intFromFloat(bw), @intFromFloat(h), c);
    }
    t.hline(@intFromFloat(r.x + pad), @intFromFloat(gy + gh + 1), @intFromFloat(gw), t.border);
    return gy + gh + 20;
}

/// One model's slice of the metric ring — the unit the Metrics tab renders a block for. Built from the SAMPLES,
/// never from Settings: a role nobody configured produced no samples and therefore gets no block, and a unified
/// single-model setup shows exactly one. Nothing here can invent a model that never ran.
const MetricGroup = struct {
    model: u8 = store_mod.METRIC_MODEL_NONE, // index into the Store's interned model table
    roles: u8 = 0, // bitmask of the trio roles this model served (1 coding | 2 thinking | 4 prompting)
};

fn roleBit(role: u8) u8 {
    return switch (role) {
        1 => 2,
        2 => 4,
        else => 1,
    };
}

/// "coding + thinking" — every role combination a model can have served this session.
fn rolesLabel(bits: u8) [:0]const u8 {
    return switch (bits) {
        2 => t.z("thinking", .{}),
        3 => t.z("coding + thinking", .{}),
        4 => t.z("prompting", .{}),
        5 => t.z("coding + prompting", .{}),
        6 => t.z("thinking + prompting", .{}),
        7 => t.z("coding + thinking + prompting", .{}),
        else => t.z("coding", .{}),
    };
}

/// The provider that served a metric model. METRIC_KIND_SERVER means the SERVER chose it (server-side chat), so
/// no local kind/byok pair describes it — say so rather than guessing a local provider.
fn metricProvLabel(m: *const store_mod.MetricModel) [:0]const u8 {
    if (m.prov_kind == store_mod.METRIC_KIND_SERVER) return t.z("server-side", .{});
    return switch (m.prov_kind) {
        1 => t.zs(catalog.providers[@min(m.prov_byok, catalog.providers.len - 1)].label),
        2 => t.z("custom endpoint", .{}),
        else => t.z("local (Ollama)", .{}),
    };
}

/// The Metrics inner tab — live per-call performance graphs, ONE BLOCK PER MODEL that actually produced samples
/// (tok/s, first-byte latency, turn time + aggregate stats, all computed over that model's own samples). This is
/// both the "how is each of my three models doing" view and the harness for comparing models on the same tasks.
fn drawChatMetrics(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.bg_dark, t.border);
    var samples: [store_mod.METRIC_RING]store_mod.TurnMetric = undefined;
    var models: [store_mod.MAX_METRIC_MODELS]store_mod.MetricModel = undefined;
    store.lock();
    const total = store.turn_metric_count;
    const n = @min(total, store_mod.METRIC_RING);
    const startidx = if (total > store_mod.METRIC_RING) total % store_mod.METRIC_RING else 0;
    var i: usize = 0;
    while (i < n) : (i += 1) samples[i] = store.turn_metrics[(startidx + i) % store_mod.METRIC_RING];
    const model_n = @min(store.metric_model_count, models.len);
    @memcpy(models[0..model_n], store.metric_models[0..model_n]);
    store.unlock();

    const pad: f32 = 14;
    t.text(t.z("Model performance", .{}), @intFromFloat(r.x + pad), @intFromFloat(r.y + 12), 16, t.fg);

    if (n == 0) {
        t.text(t.z("no calls recorded yet - send a message and the graphs populate here.", .{}), @intFromFloat(r.x + pad), @intFromFloat(r.y + 44), 12, t.comment);
        return;
    }

    // GROUP the ring by model, in first-seen (oldest sample) order so the block order is stable frame to frame.
    var groups: [store_mod.MAX_METRIC_MODELS + 1]MetricGroup = undefined; // +1: the unattributed bucket
    var gn: usize = 0;
    for (samples[0..n]) |s| {
        var hit = false;
        for (groups[0..gn]) |*g| {
            if (g.model == s.model) {
                g.roles |= roleBit(s.role);
                hit = true;
                break;
            }
        }
        if (hit) continue;
        if (gn >= groups.len) continue; // unreachable in practice (the intern table bounds distinct models)
        groups[gn] = .{ .model = s.model, .roles = roleBit(s.role) };
        gn += 1;
    }
    // header(22) + roles(18) + stat row(52) + three barRows(92 each) + separator(12). barRow returns the y it
    // finished at, so each block is drawn from its own running y and then SNAPPED to this pitch — the scroll
    // math and the drawing can never drift apart.
    const BLOCK_H: f32 = 22 + 18 + 52 + 3 * 92 + 12;

    // Three blocks do not fit the panel — scroll. Wheel-driven only, with an INDICATOR thumb (not a draggable
    // one): a draggable thumb needs its grab state held across frames FOR THE WHOLE mouse-down, or the release
    // frame recomputes from the pointer and the thumb snaps back — the same trap the pane drag-resize hit.
    const top = r.y + 38;
    const bot = r.y + r.height - 6;
    const visible_h = @max(0, bot - top);
    const content_h = BLOCK_H * @as(f32, @floatFromInt(gn));
    const max_scroll = @max(0, content_h - visible_h);
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and max_scroll > 0 and t.hovering(r)) ui.metrics_scroll -= wheel * 28;
    if (ui.metrics_scroll < 0) ui.metrics_scroll = 0;
    if (ui.metrics_scroll > max_scroll) ui.metrics_scroll = max_scroll;

    {
        rl.beginScissorMode(@intFromFloat(r.x), @intFromFloat(top - 2), @intFromFloat(r.width), @intFromFloat(visible_h + 2));
        defer rl.endScissorMode();
        var gs: [store_mod.METRIC_RING]store_mod.TurnMetric = undefined;
        var vals: [store_mod.METRIC_RING]f32 = undefined;
        var y: f32 = top - ui.metrics_scroll;
        for (groups[0..gn]) |g| {
            const block_top = y;
            defer y = block_top + BLOCK_H;
            if (block_top > bot or block_top + BLOCK_H < top) continue; // cull, but keep the pitch exact
            // THIS MODEL'S SAMPLES ONLY — every number and every bar below is computed over gs[0..gc].
            var gc: usize = 0;
            for (samples[0..n]) |s| {
                if (s.model != g.model) continue;
                gs[gc] = s;
                gc += 1;
            }
            if (gc == 0) continue; // can't happen (a group exists because a sample made it) — but never divide by 0

            const named: ?*const store_mod.MetricModel = if (g.model < model_n) &models[g.model] else null;
            const prov_lbl: [:0]const u8 = if (named) |m| metricProvLabel(m) else t.z("model not recorded", .{});
            t.textClip(if (named) |m| m.nameStr() else "(unattributed)", @intFromFloat(r.x + pad), @intFromFloat(y), 13, t.cyan, @intFromFloat(@max(60, r.width - pad * 2 - @as(f32, @floatFromInt(t.measure(prov_lbl, 12))) - 12)));
            t.text(prov_lbl, @intFromFloat(r.x + r.width - pad - @as(f32, @floatFromInt(t.measure(prov_lbl, 12)))), @intFromFloat(y + 2), 12, t.comment);
            y += 22;
            t.text(if (named == null) t.z("role not recorded", .{}) else t.z("role: {s}", .{rolesLabel(g.roles)}), @intFromFloat(r.x + pad), @intFromFloat(y), 11, t.fg_dim);
            y += 18;

            // aggregates: tok/s over this model's SUCCESSFUL calls; success rate over all of them.
            //
            // FIRST-BYTE IS DIFFERENT — it is averaged over the successful calls that ACTUALLY STREAMED. Exactly
            // one call per server-side inference (the "chat" call) streams; the rest are blocking, and their
            // frames report fb_ms == ms, i.e. total call time wearing a first-byte label. Averaging those in
            // reported a model's whole round trip as its time-to-first-token — off by an order of magnitude and
            // in the flattering-to-nobody direction. TurnMetric.streamed is that qualifier, and a sample without
            // it (an older server, which cannot tell us) counts as NOT streamed. Non-streamed samples still
            // count everywhere else: calls, tok/s, success and call time are all honest for them.
            var sum_toks: f32 = 0;
            var toks_n: usize = 0;
            var sum_fb: f64 = 0;
            var fb_oks: usize = 0; // successful AND streamed — the only samples the average may use
            var oks: usize = 0;
            var fbs: [store_mod.METRIC_RING]store_mod.TurnMetric = undefined; // the chartable (streamed) subset
            var fb_c: usize = 0;
            for (gs[0..gc]) |s| {
                if (s.streamed) {
                    fbs[fb_c] = s; // failures included, exactly as the other charts show them (in red)
                    fb_c += 1;
                }
                if (!s.ok) continue;
                oks += 1;
                if (s.streamed) {
                    sum_fb += @floatFromInt(s.first_byte_ms);
                    fb_oks += 1;
                }
                if (s.tok_per_s > 0) {
                    sum_toks += s.tok_per_s;
                    toks_n += 1;
                }
            }
            const avg_toks: f32 = if (toks_n > 0) sum_toks / @as(f32, @floatFromInt(toks_n)) else 0;
            const avg_fb: f64 = if (fb_oks > 0) sum_fb / @as(f64, @floatFromInt(fb_oks)) else 0;
            const okpct: f32 = @as(f32, @floatFromInt(oks)) / @as(f32, @floatFromInt(gc)) * 100.0;
            // COUNT PER GROUP. This used to print store.turn_metric_count — the all-time, ring-unbounded total —
            // while every other stat was computed over the window, so per-model blocks would all claim the same
            // (wrong) turn count.
            metricStat(r.x + pad, y, t.z("calls", .{}), t.z("{d}", .{gc}));
            metricStat(r.x + pad + 120, y, t.z("avg tok/s", .{}), t.z("{d:.1}", .{avg_toks}));
            // "n/a", never "0 ms": a model with nothing to average has no first-byte time, and a zero here would
            // read as instant — the single most flattering lie this panel could tell.
            metricStat(r.x + pad + 250, y, t.z("avg 1st-byte", .{}), if (fb_oks > 0) t.z("{d:.0} ms", .{avg_fb}) else t.z("n/a", .{}));
            metricStat(r.x + pad + 400, y, t.z("success", .{}), t.z("{d:.0}%", .{okpct}));
            y += 52;

            for (0..gc) |k| vals[k] = gs[k].tok_per_s;
            y = barRow(r, t.z("output tok/s (per call)", .{}), vals[0..gc], gs[0..gc], t.green, y);
            if (fb_c > 0) {
                // The label SAYS how many of the model's calls the chart speaks for, so a chart of 3 bars beside
                // a 30-bar chart above it can't be misread as calls having gone missing.
                const fb_lbl = if (fb_c == gc) t.z("first-byte latency (ms)", .{}) else t.z("first-byte latency (ms) - {d}/{d} calls streamed", .{ fb_c, gc });
                for (0..fb_c) |k| vals[k] = @floatFromInt(fbs[k].first_byte_ms);
                y = barRow(r, fb_lbl, vals[0..fb_c], fbs[0..fb_c], t.cyan, y);
            } else {
                // NOTHING to chart. Say why, in place of the chart — dropping the row silently (or drawing an
                // empty axis labelled 0) both read as "instantaneous", which is the opposite of the truth.
                t.text(t.z("first-byte latency (ms)", .{}), @intFromFloat(r.x + pad), @intFromFloat(y), 12, t.fg_dim);
                t.textClip("no call from this model streamed - a blocking call reports total time, not a first byte", @intFromFloat(r.x + pad), @intFromFloat(y + 24), 11, t.comment, @intFromFloat(r.width - pad * 2));
                y += 92; // barRow's exact pitch (18 label + 54 chart + 20) — the block layout must not shift
            }
            for (0..gc) |k| vals[k] = @floatFromInt(gs[k].total_ms);
            y = barRow(r, t.z("call time (ms)", .{}), vals[0..gc], gs[0..gc], t.blue, y);
            t.hline(@intFromFloat(r.x + pad), @intFromFloat(block_top + BLOCK_H - 7), @intFromFloat(r.width - pad * 2), t.border);
        }
    }
    // vertical scrollbar (only when the blocks overflow) — a thin thumb hugging the panel's right edge
    if (max_scroll > 0 and content_h > 0) {
        const thumb_h = @max(24.0, visible_h * (visible_h / content_h));
        const travel = visible_h - thumb_h;
        const ty = top + (ui.metrics_scroll / max_scroll) * travel;
        const sb_thumb = t.Rect{ .x = r.x + r.width - 5, .y = ty, .width = 4, .height = thumb_h };
        t.panel(sb_thumb, t.withAlpha(t.fg_dim, if (t.hovering(sb_thumb)) t.SB_HOT_A else t.SB_IDLE_A));
    }
}

fn castStatusColor(st: store_mod.CastStatus) t.Color {
    return switch (st) {
        .deploying => t.yellow,
        .running => t.green,
        .collecting => t.cyan,
        .finishing => t.blue,
        .done => t.comment,
        .failed => t.red,
    };
}

fn castStatusWord(st: store_mod.CastStatus) [:0]const u8 {
    return switch (st) {
        .deploying => t.z("deploying", .{}),
        .running => t.z("running", .{}),
        .collecting => t.z("stopping", .{}),
        .finishing => t.z("finishing", .{}),
        .done => t.z("done", .{}),
        .failed => t.z("failed", .{}),
    };
}

// a stable colour per memory category so the chips read at a glance
fn memCatColor(cat: []const u8) t.Color {
    if (std.mem.eql(u8, cat, "key")) return t.red;
    if (std.mem.eql(u8, cat, "login")) return t.yellow;
    if (std.mem.eql(u8, cat, "preference")) return t.cyan;
    return t.blue;
}
// proportional-font char budget per wrapped line (slightly conservative so a chunk never over-runs maxw)
fn memColsPerLine(size: i32, maxw: f32) usize {
    const cw = @as(f32, @floatFromInt(size)) * 0.62;
    return @max(6, @as(usize, @intFromFloat(@max(1, maxw / cw))));
}
fn memLineCount(text_len: usize, size: i32, maxw: f32) usize {
    const cpl = memColsPerLine(size, maxw);
    return @max(1, @min(6, (text_len + cpl - 1) / cpl));
}
// draw `text` char-wrapped (handles long unbroken tokens like API keys) up to 6 lines; returns lines drawn
fn drawMemText(text: []const u8, x: f32, y0: f32, size: i32, color: t.Color, maxw: f32) usize {
    const cpl = memColsPerLine(size, maxw);
    var off: usize = 0;
    var line: usize = 0;
    var y = y0;
    while (off < text.len and line < 6) {
        const end = @min(off + cpl, text.len);
        t.textClip(text[off..end], @intFromFloat(x), @intFromFloat(y), size, color, @intFromFloat(maxw));
        off = end;
        y += 16;
        line += 1;
    }
    return @max(1, line);
}

/// Draw one paragraph word-wrapped to `maxw` pixels at `size`, breaking a word wider than the line by character.
/// Returns the height it took. The right pane's hints use it, so they reflow as the pane is dragged narrower
/// instead of running off its edge.
fn textWrapped(s: []const u8, x: f32, y: f32, size: i32, color: t.Color, maxw: f32) f32 {
    const line_h: f32 = @round(t.textH(size) + 3);
    const w = @max(maxw, 8);
    var yy = y;
    var a: usize = 0;
    while (a < s.len) {
        while (a < s.len and s[a] == ' ') a += 1;
        if (a >= s.len) break;
        var fit = a; // end of the longest run of whole words from `a` that fits
        var i = a;
        while (i < s.len) {
            var we = i;
            while (we < s.len and s[we] == ' ') we += 1;
            while (we < s.len and s[we] != ' ') we += 1;
            if (@as(f32, @floatFromInt(t.measure(t.zs(s[a..we]), size))) > w) break;
            fit = we;
            i = we;
        }
        if (fit == a) { // a single word wider than the line: as many characters as fit, at least one glyph
            fit = a + 1;
            while (fit < s.len and (s[fit] & 0xC0) == 0x80) fit += 1;
            while (fit < s.len and s[fit] != ' ') {
                var nx = fit + 1;
                while (nx < s.len and (s[nx] & 0xC0) == 0x80) nx += 1;
                if (@as(f32, @floatFromInt(t.measure(t.zs(s[a..nx]), size))) > w) break;
                fit = nx;
            }
        }
        t.text(t.zs(s[a..fit]), @intFromFloat(x), @intFromFloat(yy), size, color);
        yy += line_h;
        a = fit;
    }
    return yy - y;
}

/// The Memory tab: the durable facts the chat AI keeps for the user (keys, logins, preferences). Each is a card
/// showing its category chip + the stored text (fully wrapped so a long key is readable) + an × to forget it.
/// The AI writes these via REMEMBER: (stored to neuron-db + memories.jsonl); this is the human-facing view.
fn drawChatMemory(store: *Store, r: t.Rect) void {
    var rows: [128]store_mod.MemRow = undefined;
    var props: [12]store_mod.PropRow = undefined;
    var n: usize = 0;
    var np: usize = 0;
    {
        store.lock();
        defer store.unlock();
        n = @min(store.chat_mem_count, rows.len);
        @memcpy(rows[0..n], store.chat_mem[0..n]);
        np = @min(store.chat_prop_count, props.len);
        @memcpy(props[0..np], store.chat_props[0..np]);
    }
    var yy0: f32 = r.y + 40;
    const hw = r.width - 24;
    yy0 += textWrapped(if (privateMode(store)) "Saved facts may be sent to the model your chats run on." else "Saved facts may be included in hosted chats.", r.x + 12, yy0, 11, t.comment, hw);
    yy0 += textWrapped(t.z("{d} saved locally. Keep passwords and codes out of memory.", .{n}), r.x + 12, yy0, 11, t.comment, hw);
    yy0 += 8;
    if (n == 0 and np == 0) {
        const hy = yy0 + 6 + textWrapped("nothing saved yet", r.x + 12, yy0 + 6, 12, t.fg_dim, hw) + 8;
        _ = textWrapped("Ask Garrett to remember a preference, such as using metric units.", r.x + 12, hy, 11, t.comment, hw);
        return;
    }
    const view = t.Rect{ .x = r.x + 1, .y = yy0, .width = r.width - 2, .height = r.y + r.height - yy0 - 6 };
    const txtw = view.width - 16 - 24; // card padding + the delete button gutter
    // total height for scroll clamping (proposal cards draw first, above the saved memories)
    var total: f32 = 4;
    {
        var pi: usize = 0;
        while (pi < np) : (pi += 1) total += 24 + @as(f32, @floatFromInt(memLineCount(props[pi].text_len, 12, txtw))) * 16 + 30;
        var i: usize = 0;
        while (i < n) : (i += 1) total += 24 + @as(f32, @floatFromInt(memLineCount(rows[i].text_len, 12, txtw))) * 16 + 6;
    }
    const max_scroll = if (total > view.height) total - view.height else 0;
    const wheel = rl.getMouseWheelMove();
    // hover the whole pane below the tab strip, not just the card viewport, so wheeling over the header
    // strip still scrolls
    if (wheel != 0 and t.hovering(.{ .x = r.x, .y = r.y + 32, .width = r.width, .height = r.height - 32 })) ui.mem_scroll -= wheel * 3 * 18;
    if (ui.mem_scroll < 0) ui.mem_scroll = 0;
    if (ui.mem_scroll > max_scroll) ui.mem_scroll = max_scroll;

    rl.beginScissorMode(@intFromFloat(view.x), @intFromFloat(view.y), @intFromFloat(view.width), @intFromFloat(@max(0, view.height)));
    defer rl.endScissorMode();
    var forget_idx: ?usize = null; // capture a delete click; act after the draw loop (don't mutate mid-draw)
    var accept_idx: ?usize = null; // proposal keep/drop clicks — same act-after-draw discipline
    var reject_idx: ?usize = null;
    var y: f32 = view.y - ui.mem_scroll;
    // PROPOSED (judge/curator) — quarantined learning entries awaiting the human's verdict. Accepting
    // promotes into the live scope the veil actually recalls from; rejecting discards. Until then they
    // bind nothing.
    var pi: usize = 0;
    while (pi < np) : (pi += 1) {
        const p = &props[pi];
        const lines = memLineCount(p.text_len, 12, txtw);
        const card_h = 24 + @as(f32, @floatFromInt(lines)) * 16 + 30;
        if (y + card_h >= view.y and y <= view.y + view.height) {
            const card = t.Rect{ .x = view.x + 4, .y = y + 2, .width = view.width - 8, .height = card_h - 4 };
            t.panelBordered(card, t.bg, t.blue);
            const chip: []const u8 = switch (p.scope) {
                1 => "skill?",
                2 => "user?",
                else => "lesson?",
            };
            t.text(t.z("[{s}] proposed - not yet binding", .{chip}), @intFromFloat(card.x + 8), @intFromFloat(card.y + 6), 11, t.blue);
            _ = drawMemText(p.textStr(), card.x + 8, card.y + 24, 12, t.fg, txtw);
            const by = card.y + card_h - 30;
            if (t.button(.{ .x = card.x + 8, .y = by, .width = t.btnW("keep", 22), .height = 22 }, t.z("keep", .{}), t.green, true)) accept_idx = pi;
            if (t.buttonGhost(.{ .x = card.x + 8 + t.btnW("keep", 22) + 8, .y = by, .width = t.btnW("drop", 22), .height = 22 }, t.z("drop", .{}), t.red, true)) reject_idx = pi;
        }
        y += card_h;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const m = &rows[i];
        const lines = memLineCount(m.text_len, 12, txtw);
        const card_h = 24 + @as(f32, @floatFromInt(lines)) * 16 + 6;
        if (y + card_h >= view.y and y <= view.y + view.height) {
            const card = t.Rect{ .x = view.x + 4, .y = y + 2, .width = view.width - 8, .height = card_h - 4 };
            t.panelBordered(card, t.bg, t.border);
            const cat = m.catStr();
            t.text(t.z("[{s}]", .{if (cat.len > 0) cat else "fact"}), @intFromFloat(card.x + 8), @intFromFloat(card.y + 6), 11, memCatColor(cat));
            const del = t.Rect{ .x = card.x + card.width - 26, .y = card.y + 4, .width = 22, .height = 20 };
            if (t.buttonGhost(del, t.z("x", .{}), t.red, true)) forget_idx = i;
            // copy the stored fact (keys/logins live here — copy is the whole point of keeping them)
            if (copyChip(card.x + card.width - 74, card.y + 4)) {
                copyToClipboard(m.textStr());
                markCopied();
            }
            _ = drawMemText(m.textStr(), card.x + 8, card.y + 24, 12, t.fg, txtw);
        }
        y += card_h;
    }
    if (forget_idx) |fi| store.pushChatCmd(store_mod.mkChatCmd(.forget_mem, "", rows[fi].textStr()));
    if (accept_idx) |ai2| {
        const tag = [1]u8{'0' + props[ai2].scope};
        store.pushChatCmd(store_mod.mkChatCmd(.prop_accept, tag[0..1], props[ai2].textStr()));
    }
    if (reject_idx) |ri| {
        const tag = [1]u8{'0' + props[ri].scope};
        store.pushChatCmd(store_mod.mkChatCmd(.prop_reject, tag[0..1], props[ri].textStr()));
    }
}

/// "12s" / "2m 05s" — a task's elapsed time, the way a person reads a wait.
fn fmtElapsed(secs: i64) [:0]const u8 {
    const s = @max(0, secs);
    return if (s < 60) t.z("{d}s", .{s}) else t.z("{d}m {d:0>2}s", .{ @divFloor(s, 60), @mod(s, 60) });
}

/// The right pane's Tasks tab: every program the veil started on this machine and is waiting on — the delegated
/// tool running for a server turn and the ones queued behind it — with what it is doing, how long it has run,
/// and a Cancel for each. Cancel ends THAT tool and lets the turn go on (the model is told it was the user);
/// Stop by the composer ends the whole turn. A poll, a build or a script used to show only as a status-line
/// timer the user could not act on.
fn drawChatTasks(store: *Store, r: t.Rect, tasks: []const store_mod.TaskRow) void {
    var yy: f32 = r.y + 40;
    if (tasks.len == 0) {
        const hw = r.width - 24;
        yy += 6;
        yy += textWrapped("no tasks running", r.x + 12, yy, 13, t.comment, hw) + 8;
        yy += textWrapped("a task is a program Agent Garrett started on this machine and is waiting on: a poll, a build, a script, a fetch.", r.x + 12, yy, 11, t.comment, hw) + 8;
        _ = textWrapped("each shows here with its time and a Cancel; the chat stays yours.", r.x + 12, yy, 11, t.comment, hw);
        return;
    }
    for (tasks) |*task| {
        const card = t.Rect{ .x = r.x + 6, .y = yy, .width = r.width - 12, .height = if (task.foreground) 64 else 78 };
        if (card.y + card.height > r.y + r.height) break; // up to 32 rows now: never draw past the pane
        const accent = if (task.queued) t.border else t.cyan;
        t.panelBordered(card, t.bg, accent);
        t.statusDot(@intFromFloat(card.x + 14), @intFromFloat(card.y + 17), if (task.queued) t.comment else t.cyan);
        const cb_label = t.z("Cancel", .{});
        const cbw = t.btnW(cb_label, t.BTN_SM);
        const cb = t.Rect{ .x = card.x + card.width - cbw - 8, .y = card.y + 8, .width = cbw, .height = t.BTN_SM };
        const when = if (task.queued) t.z("queued", .{}) else fmtElapsed(task.elapsed_s);
        const ww: f32 = @floatFromInt(t.measure(when, 11));
        t.textClip(task.toolStr(), @intFromFloat(card.x + 26), @intFromFloat(card.y + 11), 13, t.fg, @intFromFloat(@max(20, cb.x - ww - 16 - (card.x + 26))));
        t.text(when, @intFromFloat(cb.x - ww - 8), @intFromFloat(card.y + 13), 11, t.comment);
        if (t.button(cb, cb_label, t.red, true)) store.pushChatCmd(store_mod.mkChatCmd(.task_cancel, task.idStr(), ""));
        t.textClip(task.detailStr(), @intFromFloat(card.x + 14), @intFromFloat(card.y + 38), 11, t.fg_dim, @intFromFloat(card.width - 28));
        if (!task.foreground) t.text(t.z("in another chat", .{}), @intFromFloat(card.x + 14), @intFromFloat(card.y + 56), 10, t.comment);
        yy += card.height + 6;
    }
}

/// Whether a starting task brings the Tasks tab forward by itself.
fn tasksTabDue(now: usize, seen: usize, shown: RightTab, picked: bool, cast_live: bool) bool {
    return now > 0 and seen == 0 and shown == .activity and !picked and !cast_live;
}

test "a starting task never moves the right pane off a tab the user picked" {
    try std.testing.expect(tasksTabDue(1, 0, .activity, false, false));
    try std.testing.expect(!tasksTabDue(1, 0, .activity, true, false)); // the next tool of the same turn
    try std.testing.expect(!tasksTabDue(1, 0, .memory, false, false));
    try std.testing.expect(!tasksTabDue(1, 1, .activity, false, false));
    try std.testing.expect(!tasksTabDue(1, 0, .activity, false, true));
}

fn pickRightTab(which: RightTab) void {
    ui.right_tab = which;
    ui.right_tab_picked = true;
}

fn drawChatRight(store: *Store, r: t.Rect, casts: []const store_mod.CastRow, tail: []const scan.Ev, plan: []const store_mod.PlanRow, tasks: []const store_mod.TaskRow) void {
    t.panelBordered(r, t.bg_dark, t.border);
    // collapse chevron + the "Activity | Tasks | Memory" tab strip (Tasks = programs running on this machine for a
    // turn; Memory = durable keys/logins/prefs the AI keeps)
    if (t.chevron(.{ .x = r.x + r.width - 32, .y = r.y + 7, .width = CHAT_ARROW_W, .height = 24 }, true, "Hide right panel")) setChatPaneOpen(store, false, false);
    const tl_act = t.z("Activity", .{});
    const tl_tasks = if (tasks.len > 0) t.z("Tasks ({d})", .{tasks.len}) else t.z("Tasks", .{});
    const tl_mem = t.z("Memory", .{});
    // The row ends before the chevron, whatever the pane's width and the face's (the mono face of a theme like
    // Matrix is wider): too wide, and the three tabs share the squeeze (t.fitTabs).
    var tw = [3]f32{ t.tabW(tl_act), t.tabW(tl_tasks), t.tabW(tl_mem) };
    t.fitTabs(&tw, 6, r.width - 8 - 36);
    var tx = r.x + 8;
    if (t.tab(.{ .x = tx, .y = r.y + 7, .width = tw[0], .height = 24 }, tl_act, ui.right_tab == .activity)) pickRightTab(.activity);
    tx += tw[0] + 6;
    if (t.tab(.{ .x = tx, .y = r.y + 7, .width = tw[1], .height = 24 }, tl_tasks, ui.right_tab == .tasks)) pickRightTab(.tasks);
    tx += tw[1] + 6;
    if (t.tab(.{ .x = tx, .y = r.y + 7, .width = tw[2], .height = 24 }, tl_mem, ui.right_tab == .memory)) pickRightTab(.memory);
    // Everything under the tab strip stays inside the panel. Dragging the console taller, or the centre wider,
    // shrinks this pane, and a hint or a card past its edge drew over the console and kept its clicks there.
    // The Memory list and the hive console narrow this clip to their own viewports.
    const body = t.Rect{ .x = r.x + 1, .y = r.y + 32, .width = @max(0, r.width - 2), .height = @max(0, r.height - 33) };
    rl.beginScissorMode(@intFromFloat(body.x), @intFromFloat(body.y), @intFromFloat(body.width), @intFromFloat(body.height));
    defer rl.endScissorMode();
    t.setInteractionClip(body);
    defer t.setInteractionClip(null);
    if (ui.right_tab == .memory) {
        drawChatMemory(store, r);
        return;
    }
    if (ui.right_tab == .tasks) {
        drawChatTasks(store, r, tasks);
        return;
    }

    var yy: f32 = r.y + 40;

    // ---- PLAN CHECKLIST: the ACTIVE conv's server plan-board, so plan progress is visible throughout the chat
    // (not just in the plan message that scrolls away). Done/active/pending per subtask. ----
    if (plan.len > 0) {
        var done_n: usize = 0;
        for (plan) |*p| {
            if (p.status == .done) done_n += 1;
        }
        t.text(t.z("plan {d}/{d}", .{ done_n, plan.len }), @intFromFloat(r.x + 12), @intFromFloat(yy), 11, t.comment);
        yy += 18;
        const max_rows: usize = 10; // cap so the cast card + console keep room; the tail count says what's hidden
        const shown = @min(plan.len, max_rows);
        for (plan[0..shown]) |*p| {
            const pc = switch (p.status) {
                .done => t.green,
                .active => t.cyan,
                .pending => t.comment,
            };
            t.statusDot(@intFromFloat(r.x + 16), @intFromFloat(yy + 8), pc);
            t.textClip(p.textStr(), @intFromFloat(r.x + 26), @intFromFloat(yy + 1), 12, if (p.status == .done) t.fg_dim else t.fg, @intFromFloat(r.width - 26 - 10));
            yy += 17;
        }
        if (plan.len > shown) {
            t.text(t.z("+{d} more", .{plan.len - shown}), @intFromFloat(r.x + 26), @intFromFloat(yy + 1), 11, t.comment);
            yy += 17;
        }
        t.hline(@intFromFloat(r.x + 8), @intFromFloat(yy + 6), @intFromFloat(r.width - 16), t.border);
        yy += 14;
    }

    if (casts.len == 0) {
        if (plan.len == 0) {
            // wrapped to the pane: in a narrow pane, or a wide (mono) face, the hint reflows instead of running off
            const hw = r.width - 24;
            var hy = yy + 6;
            hy += textWrapped("no casts yet", r.x + 12, hy, 13, t.comment, hw) + 8;
            hy += textWrapped("when a message needs real work", r.x + 12, hy, 11, t.comment, hw);
            hy += textWrapped("- research, current facts, web", r.x + 12, hy, 11, t.comment, hw);
            hy += textWrapped("- building or fixing code", r.x + 12, hy, 11, t.comment, hw) + 8;
            _ = textWrapped("Agent Garrett casts the hive and its live progress appears here.", r.x + 12, hy, 11, t.comment, hw);
        } else {
            t.text(t.z("no casts yet", .{}), @intFromFloat(r.x + 12), @intFromFloat(yy + 6), 11, t.comment);
        }
        return;
    }

    // ---- the newest cast gets a prominent DETAIL card (goal + phase + metrics + Stop) ----
    const c = &casts[casts.len - 1];
    const live = c.status == .deploying or c.status == .running or c.status == .collecting;
    const card = t.Rect{ .x = r.x + 6, .y = yy, .width = r.width - 12, .height = 96 };
    t.panelBordered(card, t.bg, if (live) castStatusColor(c.status) else t.border);
    t.statusDot(@intFromFloat(card.x + 14), @intFromFloat(card.y + 16), castStatusColor(c.status));
    t.text(castStatusWord(c.status), @intFromFloat(card.x + 26), @intFromFloat(card.y + 10), 12, castStatusColor(c.status));
    if (c.run_len > 0) t.textClip(c.runStr(), @intFromFloat(card.x + 96), @intFromFloat(card.y + 11), 10, t.comment, @intFromFloat(card.width - 160));
    if (live) {
        const sb_label = t.z("Stop", .{});
        const sbw = t.btnW(sb_label, 22);
        const sb = t.Rect{ .x = card.x + card.width - sbw - 8, .y = card.y + 7, .width = sbw, .height = 22 };
        if (t.button(sb, sb_label, t.red, true)) store.pushChatCmd(store_mod.mkChatCmd(.stop_cast, c.runStr(), ""));
    }
    // goal, up to two clipped lines
    t.textClip(c.goalStr(), @intFromFloat(card.x + 14), @intFromFloat(card.y + 32), 13, t.fg, @intFromFloat(card.width - 28));
    // metrics row
    const mrt = if (c.pct >= 0) t.z("round {d}   {d}%", .{ c.round, c.pct }) else t.z("round {d}", .{c.round});
    t.text(mrt, @intFromFloat(card.x + 14), @intFromFloat(card.y + 56), 13, if (c.pct >= 100) t.green else if (c.pct >= 50) t.cyan else if (c.pct >= 0) t.yellow else t.comment);
    // open in the full Swarm tab for the complete console/metrics/files
    const ob_label = t.z("open swarm", .{});
    const obw = t.btnW(ob_label, t.BTN_SM);
    const ob = t.Rect{ .x = card.x + card.width - obw - 8, .y = card.y + card.height - t.BTN_SM - 6, .width = obw, .height = t.BTN_SM };
    if (c.run_len > 0 and t.button(ob, ob_label, t.blue, true)) {
        store.pushCmd(store_mod.mkCmd(.select, c.runStr(), ""));
        ui.tab = .swarm;
        ui.inner = .details;
    }
    // ...and the card BODY is the same link (the whole card reads as "this swarm" — clicking it should go
    // there, not just the small button). The Stop + open-swarm buttons keep their own clicks.
    if (c.run_len > 0 and t.hovering(card) and !t.hovering(ob)) {
        const stop_w = t.btnW(t.z("Stop", .{}), 22);
        const stop_rect = t.Rect{ .x = card.x + card.width - stop_w - 8, .y = card.y + 7, .width = stop_w, .height = 22 };
        if (!(live and t.hovering(stop_rect))) {
            t.wantCursor(.pointing_hand);
            if (rl.isMouseButtonPressed(.left)) {
                store.pushCmd(store_mod.mkCmd(.select, c.runStr(), ""));
                ui.tab = .swarm;
                ui.inner = .details;
            }
        }
    }
    yy += 104;

    // older casts, one compact line each (up to 2) — each row is a LINK to that swarm's detail page
    var shown_old: usize = 0;
    var i: usize = casts.len - 1;
    while (i > 0 and shown_old < 2) {
        i -= 1;
        const oc = &casts[i];
        const row = t.Rect{ .x = r.x + 6, .y = yy, .width = r.width - 12, .height = 17 };
        const row_hot = oc.run_len > 0 and t.hovering(row);
        if (row_hot) t.panel(row, t.bg_hl);
        t.statusDot(@intFromFloat(r.x + 14), @intFromFloat(yy + 8), if (oc.status == .failed) t.redMark() else castStatusColor(oc.status));
        t.textClip(oc.goalStr(), @intFromFloat(r.x + 24), @intFromFloat(yy + 2), 11, if (row_hot) t.fg else t.fg_dim, @intFromFloat(r.width - 70));
        t.text(t.z("r{d}", .{oc.round}), @intFromFloat(r.x + r.width - 40), @intFromFloat(yy + 2), 11, t.comment);
        if (row_hot) {
            t.wantCursor(.pointing_hand);
            if (rl.isMouseButtonPressed(.left)) {
                store.pushCmd(store_mod.mkCmd(.select, oc.runStr(), ""));
                ui.tab = .swarm;
                ui.inner = .details;
            }
        }
        yy += 18;
        shown_old += 1;
    }

    // ---- live console: the swarm's own event stream (this is what "shows its progress") ----
    t.hline(@intFromFloat(r.x + 8), @intFromFloat(yy + 4), @intFromFloat(r.width - 16), t.border);
    t.text(t.z("live hive console", .{}), @intFromFloat(r.x + 12), @intFromFloat(yy + 10), 11, t.comment);
    // copy the visible event tail as plain text ("r{d} mind text" lines)
    if (tail.len > 0 and copyChip(r.x + r.width - 58, yy + 7)) {
        var n: usize = 0;
        for (tail) |*ev| {
            if (ev.round >= 0) bufAppend(&conv_buf, &n, t.z("r{d} ", .{ev.round}));
            if (ev.mindStr().len > 0) {
                bufAppend(&conv_buf, &n, ev.mindStr());
                bufAppend(&conv_buf, &n, " ");
            }
            bufAppend(&conv_buf, &n, ev.textStr());
            bufAppend(&conv_buf, &n, "\n");
        }
        if (n > 0) copyToClipboard(conv_buf[0..n]);
        markCopied();
    }
    yy += 28;
    rl.beginScissorMode(@intFromFloat(r.x + 1), @intFromFloat(yy), @intFromFloat(r.width - 2), @intFromFloat(@max(0, r.y + r.height - yy - 4)));
    defer rl.endScissorMode();
    if (tail.len == 0) {
        // the "while it loads" state — a cold local model can take a minute before the first event
        if (live) {
            t.text(t.z("starting the hive...", .{}), @intFromFloat(r.x + 12), @intFromFloat(yy + 2), 12, t.cyan);
            t.textClip(t.z("a local model may be loading;", .{}), @intFromFloat(r.x + 12), @intFromFloat(yy + 22), 11, t.comment, @intFromFloat(r.width - 20));
            t.textClip(t.z("cold starts can take a minute", .{}), @intFromFloat(r.x + 12), @intFromFloat(yy + 38), 11, t.comment, @intFromFloat(r.width - 20));
        } else {
            t.text(t.z("(no console output)", .{}), @intFromFloat(r.x + 12), @intFromFloat(yy + 2), 11, t.comment);
        }
        return;
    }
    const line_h: f32 = 17;
    const avail: usize = if (r.y + r.height - 8 > yy) @intFromFloat((r.y + r.height - 8 - yy) / line_h) else 0;
    // wheel: scroll back through the event tail; 0 = follow
    const con = t.Rect{ .x = r.x + 1, .y = yy, .width = r.width - 2, .height = r.y + r.height - yy - 4 };
    const maxback: usize = if (tail.len > avail) tail.len - avail else 0;
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(con)) ui.cast_scroll += wheel * 3;
    if (ui.cast_scroll < 0) ui.cast_scroll = 0;
    if (ui.cast_scroll > @as(f32, @floatFromInt(maxback))) ui.cast_scroll = @floatFromInt(maxback);
    const back: usize = @intFromFloat(ui.cast_scroll);
    const endk = tail.len - back;
    const start = if (endk > avail) endk - avail else 0;
    var k = start;
    while (k < endk) : (k += 1) {
        const e = &tail[k];
        if (e.round >= 0) t.textMono(t.z("r{d}", .{e.round}), @intFromFloat(r.x + 10), @intFromFloat(yy), 11, t.comment);
        const mind = e.mindStr();
        if (mind.len > 0) t.textMonoClip(mind, @intFromFloat(r.x + 40), @intFromFloat(yy), 11, kindColor(e.kindStr()), 54);
        t.textMonoClip(e.textStr(), @intFromFloat(r.x + 96), @intFromFloat(yy), 11, t.fg_dim, @intFromFloat(r.width - 106));
        yy += line_h;
    }
}

// -------------------------------------------------------------------------------- deploy form

// Snapshot the same account/model state Settings uses; never borrow Store strings after unlocking.
const DeployCloudflare = struct {
    connected: bool = false,
    models: [store_mod.MAX_CF_MODELS][96]u8 = undefined,
    lens: [store_mod.MAX_CF_MODELS]u8 = undefined,
    count: usize = 0,

    fn read(store: *Store) DeployCloudflare {
        store.lock();
        defer store.unlock();
        var cf: DeployCloudflare = .{ .connected = store.cf_oauth_connected };
        if (cf.connected) {
            cf.count = store.cf_model_count;
            @memcpy(cf.models[0..cf.count], store.cf_models[0..cf.count]);
            @memcpy(cf.lens[0..cf.count], store.cf_model_lens[0..cf.count]);
        }
        return cf;
    }

    fn model(cf: *const DeployCloudflare, prov: *const catalog.Provider, index: usize) []const u8 {
        if (prov.needs_account and cf.count > 0) {
            const i = if (index < cf.count) index else 0;
            return cf.models[i][0..cf.lens[i]];
        }
        return prov.models[if (index < prov.models.len) index else 0].id;
    }
};

/// PROVIDER and MODEL of the deploy form in private mode, and the account and key a provider needs. Returns the y below.
fn drawDeployProvider(store: *Store, prov: *const catalog.Provider, x: f32, y0: f32, cw: f32) f32 {
    const fh: f32 = t.formRowH();
    const gap: f32 = t.GAP;
    const cf = DeployCloudflare.read(store);
    const model_count = if (prov.needs_account and cf.count > 0) cf.count else prov.models.len;
    if (ui.d_model >= model_count) ui.d_model = 0;
    var ly = y0;
    // "default" = inherit the CLIENT's configured chat LLM (Settings > Models): the swarm runs on whatever the user
    // already set up, no re-entering providers and keys per deploy.
    selector(.{ .x = x, .y = ly, .width = cw, .height = fh }, t.z("PROVIDER", .{}), if (ui.d_use_default) "default (your chat model)" else if (prov.needs_account and cf.connected) "Cloudflare (connected in Settings)" else prov.label, .provider);
    ly += fh + gap;
    selector(.{ .x = x, .y = ly, .width = cw, .height = fh }, t.z("MODEL", .{}), if (ui.d_use_default) "from Settings - chat model" else if (prov.needs_account and cf.count > 0) cf.model(prov, ui.d_model) else prov.models[ui.d_model].label, .model);
    ly += fh + gap;
    if (ui.d_use_default) return ly;
    if (prov.needs_account and cf.connected) {
        drawModelsHint(store, prov, x, ly);
        return ly + 20;
    }
    if (prov.needs_account) {
        flabel(x, ly, "CLOUDFLARE ACCOUNT ID (or log in with Cloudflare in Settings)");
        textField(.{ .x = x, .y = ly + t.labelH(), .width = cw, .height = t.FIELD_H }, &ui.d_cfacct, ui.focus == .d_cfacct, "account id", .d_cfacct);
        ly += fh + gap;
    }
    if (prov.needs_key) {
        flabel(x, ly, if (prov.needs_account) "CLOUDFLARE API TOKEN" else "API KEY (blank = the key saved for this provider)");
        textField(.{ .x = x, .y = ly + t.labelH(), .width = cw, .height = t.FIELD_H }, &ui.d_key, ui.focus == .d_key, "sk-...", .d_key);
        ly += fh + gap;
    }
    return ly;
}

fn drawDeploy(store: *Store, body: t.Rect) void {
    t.setBlockClicks(ui.open_dd != .none); // same dropdown-overlay guard as Settings (cleared before flushDropdown)
    defer t.setBlockClicks(false);
    const pad: f32 = t.PAD;
    const x: f32 = body.x + pad;
    const colw = @min(body.width - pad * 2, 900);
    var y: f32 = body.y + pad;
    t.text(t.z("Deploy a swarm", .{}), @intFromFloat(x), @intFromFloat(y), 20, t.heading());
    y += 40;

    const prov = &catalog.providers[ui.d_provider];
    const private = privateMode(store);
    if (private and !ui.d_private) ui.d_use_default = true; // the model the chats run on, until another is picked
    ui.d_private = private;

    // two columns
    const cw = (colw - t.PAD) / 2;
    const rx = x + cw + t.PAD;
    var ly = y;
    var ry = y;
    const fh: f32 = t.formRowH(); // one field row: 14px label + 34px input
    const gap: f32 = t.GAP;

    // left column: identity + endpoint
    flabel(x, ly, "NAME");
    textField(.{ .x = x, .y = ly + t.labelH(), .width = cw, .height = t.FIELD_H }, &ui.d_name, ui.focus == .d_name, "swarm name", .d_name);
    ly += fh + gap;

    // A hosted swarm runs on the account's routing table; a private one on the chat's provider or one picked here.
    ly = if (private) drawDeployProvider(store, prov, x, ly, cw) else hostedModelField(store, x, ly, cw) + gap;

    // right column: knobs
    ui.d_minds = t.stepper(.{ .x = rx, .y = ry, .width = cw, .height = fh }, t.z("MINDS", .{}), ui.d_minds, 1, 5);
    ry += fh + gap;
    selector(.{ .x = rx, .y = ry, .width = cw, .height = fh }, t.z("STYLE", .{}), catalog.styles[ui.d_style], .style);
    ry += fh + gap;
    selector(.{ .x = rx, .y = ry, .width = cw, .height = fh }, t.z("RUNTIME (min, 0=until stopped)", .{}), catalog.minutes_lbl[ui.d_minutes], .minutes);
    ry += fh + gap;
    selector(.{ .x = rx, .y = ry, .width = cw / 2 - 6, .height = fh }, t.z("STACK", .{}), catalog.stacks[ui.d_stack], .stack);
    selector(.{ .x = rx + cw / 2 + 6, .y = ry, .width = cw / 2 - 6, .height = fh }, t.z("MODE", .{}), catalog.modes[ui.d_mode], .mode);
    ry += fh + gap;

    // goal spans full width below the columns
    var gy = @max(ly, ry) + 6;
    flabel(x, gy, "GOAL");
    textField(.{ .x = x, .y = gy + t.labelH(), .width = colw, .height = 56 }, &ui.d_goal, ui.focus == .d_goal, "one line: what should the hive build or research?", .d_goal);
    gy += t.labelH() + 56 + gap;

    // lineage: one memory across casts. Existing lineages are offered as chips so a re-cast picks the SAME id.
    flabel(x, gy, "LINEAGE (optional - casts with the same id share one memory and get reviewed lessons)");
    textField(.{ .x = x, .y = gy + t.labelH(), .width = colw, .height = t.FIELD_H }, &ui.d_lineage, ui.focus == .d_lineage, "blank = a fresh memory for this swarm", .d_lineage);
    gy += fh + 2;
    {
        var ids: [store_mod.MAX_LINEAGES][64]u8 = undefined;
        var lens: [store_mod.MAX_LINEAGES]u8 = undefined;
        var nl: usize = 0;
        {
            store.lock();
            defer store.unlock();
            nl = @min(store.lineage_count, ids.len);
            for (store.lineages[0..nl], 0..) |*row, i| {
                ids[i] = row.id;
                lens[i] = row.id_len;
            }
        }
        var cx = x;
        var shown: usize = 0;
        for (0..nl) |i| {
            const lbl = t.z("{s}", .{ids[i][0..lens[i]]});
            const chip_w = t.btnW(lbl, 20);
            if (cx + chip_w > x + colw) break;
            if (t.buttonGhost(.{ .x = cx, .y = gy, .width = chip_w, .height = 20 }, lbl, t.blue, true)) setField(&ui.d_lineage, ids[i][0..lens[i]]);
            cx += chip_w + 6;
            shown += 1;
        }
        if (shown > 0) gy += 26 else gy += 4;
    }

    // RSI DIALS — the same knobs the deploy wizard writes into swarm.json (omitting them makes a
    // desktop-deployed swarm behave differently from a wizard one).
    flabel(x, gy, "RSI DIALS");
    gy += 20;
    const tcw = (colw - 3 * t.GAP) / 4;
    const c0 = x;
    const c1 = x + (tcw + t.GAP);
    const c2 = x + 2 * (tcw + t.GAP);
    const c3 = x + 3 * (tcw + t.GAP);
    if (t.checkbox(.{ .x = c0, .y = gy, .width = tcw, .height = 30 }, t.z("full autonomy", .{}), ui.d_autonomy_full)) ui.d_autonomy_full = !ui.d_autonomy_full;
    if (t.checkbox(.{ .x = c1, .y = gy, .width = tcw, .height = 30 }, t.z("internet research", .{}), ui.d_internet)) ui.d_internet = !ui.d_internet;
    if (t.checkbox(.{ .x = c2, .y = gy, .width = tcw, .height = 30 }, t.z("gap audit", .{}), ui.d_gap)) ui.d_gap = !ui.d_gap;
    if (t.checkbox(.{ .x = c3, .y = gy, .width = tcw, .height = 30 }, t.z("breakout", .{}), ui.d_breakout)) ui.d_breakout = !ui.d_breakout;
    gy += 36;
    if (t.checkbox(.{ .x = c0, .y = gy, .width = tcw, .height = 30 }, t.z("living hive", .{}), ui.d_population)) ui.d_population = !ui.d_population;
    if (t.checkbox(.{ .x = c1, .y = gy, .width = tcw, .height = 30 }, t.z("observe psyche", .{}), ui.d_psyche)) ui.d_psyche = !ui.d_psyche;
    if (t.checkbox(.{ .x = c2, .y = gy, .width = tcw, .height = 30 }, t.z("encrypt memory", .{}), ui.d_encrypt)) ui.d_encrypt = !ui.d_encrypt;
    if (drawGarrettOptIn(store, .{ .x = c3, .y = gy, .width = tcw, .height = 30 }, ui.d_garrett)) ui.d_garrett = !ui.d_garrett;
    gy += 30 + t.PAD;

    // deploy button
    const online = blk: {
        store.lock();
        defer store.unlock();
        break :blk store.server_online;
    };
    const ready = ui.d_goal.len > 0 and online;
    const db_label = t.z("Deploy swarm", .{});
    const db = t.Rect{ .x = x, .y = gy, .width = @max(160, t.btnW(db_label, t.BTN_LG)), .height = t.BTN_LG };
    if (t.buttonSolid(db, db_label, t.blue, ready)) {
        submitDeploy(store, prov);
    }
    const hint = if (!online) t.z("server offline - start it to deploy", .{}) else if (ui.d_goal.len == 0) t.z("enter a goal", .{}) else t.z("ready", .{});
    t.text(hint, @intFromFloat(db.x + db.width + 14), @intFromFloat(gy + (t.BTN_LG - 12) / 2), 12, if (ready) t.comment else t.orange);

    // draw the open dropdown LAST so its list sits on top of the fields below it (unblock so options click).
    t.setBlockClicks(false);
    flushDropdown(store);
}

/// A closed dropdown button (label + current value + chevron). Clicking toggles its option list, which is
/// drawn on top by flushDropdown() after the whole form. `value` is the current selection's display text.
fn selector(r: t.Rect, label: [:0]const u8, value: []const u8, kind: DdKind) void {
    const open = ui.open_dd == kind;
    const hot = t.hovering(r);
    t.panelBordered(r, if (hot and !open) t.bg_hl else t.bg, if (open) t.blue else if (hot) t.fg_dim else t.border);
    t.text(label, @intFromFloat(r.x + 12), @intFromFloat(r.y + 7), 11, t.comment);
    t.textClip(value, @intFromFloat(r.x + 12), @intFromFloat(r.y + 6 + t.textH(11) + 4), 14, t.fg, @intFromFloat(r.width - 34));
    t.caret(r.x + r.width - 17, r.y + r.height / 2, if (open) .up else .down, 9, if (open or hot) t.blue else t.comment);
    // While any dropdown list is open, only its own anchor may toggle; this prevents list clicks from
    // leaking through to a selector drawn underneath the list in the same frame.
    const can_toggle = ui.open_dd == .none or open;
    if (can_toggle and hot) t.wantCursor(.pointing_hand);
    if (can_toggle and hot and rl.isMouseButtonPressed(.left)) {
        ui.open_dd = if (open) .none else kind;
        ui.dd_rect = r;
        ui.dd_scroll = 0;
    }
}

/// Render the currently-open dropdown's option list on top of the form and apply a selection.
fn flushDropdown(store: *Store) void {
    if (ui.open_dd == .none) return;
    switch (ui.open_dd) {
        .chat_provider, .chat_byok, .chat_model, .think_provider, .think_byok, .think_model, .prompt_provider, .prompt_byok, .prompt_model => return, // owned by flushChatDropdown (Settings tab)
        .sched_model => return, // owned by flushSchedDropdown (Tasks tab) — never rendered from the deploy form
        .chat_role => return, // owned by flushChatRoleDropdown (Chat tab composer)
        else => {},
    }
    // Build the option labels + current index for the open kind. The provider and model loops below write
    // unguarded, which is safe only because catalog.zig refuses to compile a catalog bigger than this array.
    const cf = DeployCloudflare.read(store);
    var labels: [@max(catalog.DEPLOY_MENU_ROWS, store_mod.MAX_CF_MODELS)][]const u8 = undefined;
    var count: usize = 0;
    var current: usize = 0;
    const prov = &catalog.providers[ui.d_provider];
    switch (ui.open_dd) {
        .provider => {
            // slot 0 = inherit the client's configured chat LLM; catalog providers shift up one
            labels[0] = "default (your chat model)";
            count = 1;
            for (catalog.providers, 0..) |p, i| {
                labels[i + 1] = if (p.needs_account and cf.connected) "Cloudflare (connected in Settings)" else p.label;
                count += 1;
            }
            current = if (ui.d_use_default) 0 else ui.d_provider + 1;
        },
        .model => {
            if (ui.d_use_default) { // the model comes from Settings; the list is informational only
                labels[0] = "from Settings - chat model";
                count = 1;
                current = 0;
            } else if (prov.needs_account and cf.count > 0) {
                for (0..cf.count) |i| labels[i] = cf.models[i][0..cf.lens[i]];
                count = cf.count;
                current = if (ui.d_model < count) ui.d_model else 0;
            } else {
                for (prov.models, 0..) |m, i| {
                    labels[i] = m.label;
                    count += 1;
                }
                current = ui.d_model;
            }
        },
        .style => {
            for (catalog.styles, 0..) |s, i| {
                labels[i] = s;
                count += 1;
            }
            current = ui.d_style;
        },
        .minutes => {
            for (catalog.minutes_lbl, 0..) |s, i| {
                labels[i] = s;
                count += 1;
            }
            current = ui.d_minutes;
        },
        .stack => {
            for (catalog.stacks, 0..) |s, i| {
                labels[i] = s;
                count += 1;
            }
            current = ui.d_stack;
        },
        .mode => {
            for (catalog.modes, 0..) |s, i| {
                labels[i] = s;
                count += 1;
            }
            current = ui.d_mode;
        },
        .none, .chat_provider, .chat_byok, .chat_model, .think_provider, .think_byok, .think_model, .prompt_provider, .prompt_byok, .prompt_model, .sched_model, .chat_role => return,
    }
    const chosen = drawList(ui.dd_rect, labels[0..count], current);
    if (chosen) |ci| {
        switch (ui.open_dd) {
            .provider => {
                if (ci == 0) {
                    ui.d_use_default = true;
                } else {
                    ui.d_use_default = false;
                    ui.d_provider = ci - 1;
                    ui.d_model = 0;
                }
            },
            .model => {
                if (!ui.d_use_default) ui.d_model = ci;
            },
            .style => ui.d_style = ci,
            .minutes => ui.d_minutes = ci,
            .stack => ui.d_stack = ci,
            .mode => ui.d_mode = ci,
            .none, .chat_provider, .chat_byok, .chat_model, .think_provider, .think_byok, .think_model, .prompt_provider, .prompt_byok, .prompt_model, .sched_model, .chat_role => {},
        }
        ui.open_dd = .none;
    }
}

/// Tasks-form MODEL OVERRIDE dropdown: a flat "Provider - Model" pick list built from the shared catalog.
/// Row 0 clears the override (blank = the task inherits your chat model at run time). Picking a model writes
/// its wire id into ui.sc_model and — only when the base-URL field is still empty — auto-fills that provider's
/// base_url (skipping the {account}-templated Cloudflare base, which the server fills from its own creds), so
/// "pick a cloud model and go" works without hand-typing an endpoint. Never clobbers a base the user typed.
fn flushSchedDropdown() void {
    if (ui.open_dd != .sched_model) return;
    // label backing storage lives for the whole call (drawList borrows these slices) — same stack-buffer
    // idiom flushChatDropdown uses for its live Cloudflare list.
    var namebuf: [catalog.TASKS_MENU_ROWS][96]u8 = undefined;
    var labels: [catalog.TASKS_MENU_ROWS][]const u8 = undefined;
    var pmap: [catalog.TASKS_MENU_ROWS]struct { p: usize, m: usize } = undefined;
    labels[0] = "(your chat model - default)";
    var count: usize = 1;
    var current: usize = 0;
    const cur = ui.sc_model.str();
    outer: for (catalog.providers, 0..) |p, pi| {
        for (p.models, 0..) |m, mi| {
            if (count >= labels.len) break :outer;
            labels[count] = std.fmt.bufPrint(namebuf[count][0..], "{s} - {s}", .{ p.label, m.label }) catch m.label;
            pmap[count] = .{ .p = pi, .m = mi };
            if (cur.len > 0 and std.mem.eql(u8, cur, m.id)) current = count;
            count += 1;
        }
    }
    const chosen = drawList(ui.dd_rect, labels[0..count], current) orelse return;
    if (chosen == 0) {
        ui.sc_model.clear(); // inherit the chat model at run time; leave the base field as the user has it
    } else {
        const prov = &catalog.providers[pmap[chosen].p];
        setField(&ui.sc_model, prov.models[pmap[chosen].m].id);
        // Picking "Provider - Model" is an explicit PROVIDER choice, so keep the base in lockstep with the
        // model — otherwise a re-pick from a different provider leaves a stale base and the server (which
        // infers the provider FROM base_url, no provider field is sent) silently mis-wires the task. A
        // concrete base overwrites; an {account}-templated (Cloudflare) base clears to blank so the server
        // falls back to its own Workers AI creds instead of a URL with an unresolved placeholder.
        if (std.mem.indexOf(u8, prov.base_url, "{account}") == null)
            setField(&ui.sc_base, prov.base_url)
        else
            ui.sc_base.clear();
    }
    ui.open_dd = .none;
}

/// Draw a dropdown option list under `anchor` (or ABOVE it when the window edge is closer than the list);
/// returns the clicked ABSOLUTE index, or null. The list CLAMPS to the window — visible rows shrink to
/// what actually fits and the wheel scrolls through the rest, so an anchor near the bottom of a small
/// window can never strand options outside the window where no scroll could reach them.
fn drawList(anchor: t.Rect, labels: []const []const u8, current: usize) ?usize {
    const ih: f32 = 32;
    const total = labels.len;
    const win_h: f32 = @floatFromInt(rl.getScreenHeight());
    const below = win_h - (anchor.y + anchor.height + 4) - 8; // space under the anchor
    const above = anchor.y - 4 - 8; // space over it (used when below is cramped)
    var fit_below: usize = if (below > ih) @intFromFloat(@divTrunc(below - 8, ih)) else 0;
    var fit_above: usize = if (above > ih) @intFromFloat(@divTrunc(above - 8, ih)) else 0;
    fit_below = @min(fit_below, 9);
    fit_above = @min(fit_above, 9);
    const flip = fit_below < @min(total, 4) and fit_above > fit_below; // cramped below + more room above
    const vis = @max(1, @min(total, if (flip) fit_above else fit_below));
    const list_h = ih * @as(f32, @floatFromInt(vis)) + 8;
    const ly = if (flip) anchor.y - 4 - list_h else anchor.y + anchor.height + 4;
    const lr = t.Rect{ .x = anchor.x, .y = ly, .width = anchor.width, .height = list_h };
    t.panelBordered(lr, t.bg_dark, t.blue);

    var start: usize = 0;
    if (total > vis) {
        const wheel = rl.getMouseWheelMove();
        if (wheel != 0 and t.hovering(lr)) ui.dd_scroll -= wheel;
        const maxoff: f32 = @floatFromInt(total - vis);
        if (ui.dd_scroll < 0) ui.dd_scroll = 0;
        if (ui.dd_scroll > maxoff) ui.dd_scroll = maxoff;
        start = @intFromFloat(ui.dd_scroll);
    }

    var yy = lr.y + 4;
    var clicked: ?usize = null;
    var i: usize = start;
    while (i < total and i < start + vis) : (i += 1) {
        const ir = t.Rect{ .x = lr.x + 4, .y = yy, .width = lr.width - 8, .height = ih };
        const hot = t.hovering(ir);
        if (i == current) t.panel(ir, t.bg_sel) else if (hot) t.panel(ir, t.bg_hl);
        if (hot) t.wantCursor(.pointing_hand);
        t.textClip(labels[i], @intFromFloat(ir.x + 12), @intFromFloat(ir.y + (ih - 13) / 2), 13, t.fg, @intFromFloat(ir.width - 24));
        if (hot and rl.isMouseButtonPressed(.left)) clicked = i;
        yy += ih;
    }
    // a subtle scrollbar thumb when the list overflows its clamped height
    if (total > vis) {
        const track_h = lr.height - 8;
        const thumb_h = @max(12.0, track_h * @as(f32, @floatFromInt(vis)) / @as(f32, @floatFromInt(total)));
        const thumb_y = lr.y + 4 + (track_h - thumb_h) * (ui.dd_scroll / @as(f32, @floatFromInt(total - vis)));
        t.fillRect(@intFromFloat(lr.x + lr.width - 5), @intFromFloat(thumb_y), 3, @intFromFloat(thumb_h), t.withAlpha(t.comment, if (t.hovering(lr)) t.SB_HOT_A else t.SB_IDLE_A));
    }
    // click outside the list AND its anchor button closes it
    if (rl.isMouseButtonPressed(.left) and !t.hovering(lr) and !t.hovering(anchor)) ui.open_dd = .none;
    return clicked;
}

fn flabel(x: f32, y: f32, s: [:0]const u8) void {
    t.text(s, @intFromFloat(x), @intFromFloat(y), 12, t.comment);
}

fn wrap(cur: usize, delta: i32, n: usize) usize {
    const ni: i32 = @as(i32, @intCast(cur)) + delta;
    if (ni < 0) return n - 1;
    if (ni >= @as(i32, @intCast(n))) return 0;
    return @intCast(ni);
}

fn portOf(store: *Store) u16 {
    store.lock();
    defer store.unlock();
    return store.settings.port;
}

/// Build the full DeployReq JSON (mirrors the web UI's POST /api/v1/swarms body) and hand it to the
/// poller as a deploy command; the poller posts it verbatim with the Settings API token.
fn submitDeploy(store: *Store, prov: *const catalog.Provider) void {
    var b: [3072]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    // Resolve the Cloudflare {account} placeholder (no-op for every other provider) before sending.
    var basebuf: [256]u8 = undefined;
    var eff_base = catalog.resolveBase(prov, ui.d_cfacct.str(), &basebuf);
    var eff_provider: []const u8 = prov.key;
    const cf = DeployCloudflare.read(store);
    var eff_model: []const u8 = cf.model(prov, ui.d_model);
    var keybuf: [192]u8 = undefined;
    var modelbuf: [96]u8 = undefined;
    var eff_key: []const u8 = ui.d_key.str();
    if (ui.d_use_default) {
        // DEFAULT provider: the swarm inherits the client's configured chat LLM — the same per-field
        // resolution the task builder snapshots (Settings → CHAT MODEL), so one setup drives everything.
        store.lock();
        const s = &store.settings;
        var acct_scratch: [256]u8 = undefined;
        var bsl: []const u8 = undefined;
        var ksl: []const u8 = "";
        switch (s.chat_kind) {
            1 => {
                const p = &catalog.providers[@min(s.chat_byok, catalog.providers.len - 1)];
                bsl = catalog.resolveBase(p, s.cfAccount(), &acct_scratch);
                ksl = s.chatKey();
                eff_provider = p.key;
            },
            2 => {
                bsl = s.chatBase();
                ksl = s.chatKey();
                eff_provider = "ollama"; // custom endpoint: keyless-tolerant provider tag; base+key travel explicitly
            },
            else => {
                bsl = if (s.chat_base_len > 0) s.chatBase() else "http://127.0.0.1:11434/v1";
                eff_provider = "ollama";
            },
        }
        const bn = @min(bsl.len, basebuf.len);
        @memcpy(basebuf[0..bn], bsl[0..bn]);
        eff_base = basebuf[0..bn];
        const kn = @min(ksl.len, keybuf.len);
        @memcpy(keybuf[0..kn], ksl[0..kn]);
        eff_key = keybuf[0..kn];
        var msl: []const u8 = s.chatModel();
        if (msl.len == 0) msl = if (s.chat_kind == 1) catalog.providers[@min(s.chat_byok, catalog.providers.len - 1)].models[0].id else catalog.defaults.local_model;
        const mn = @min(msl.len, modelbuf.len);
        @memcpy(modelbuf[0..mn], msl[0..mn]);
        eff_model = modelbuf[0..mn];
        store.unlock();
    }
    // The server resolves the authenticated user's OAuth token. Stale manual credentials must not
    // override the account shown as connected in Settings, including when inheriting the chat model.
    if (cf.connected and (std.mem.eql(u8, eff_provider, "workers-ai") or std.mem.eql(u8, eff_provider, "cloudflare"))) {
        eff_base = "cloudflare";
        eff_key = "";
    }
    w.writeAll("{\"name\":\"") catch return;
    jesc(&w, ui.d_name.str());
    w.print("\",\"provider\":\"{s}\",\"model\":\"{s}\",\"style\":\"{s}\",\"stack\":\"{s}\",\"mode\":\"{s}\",\"base_url\":\"{s}\",\"minutes\":{d},\"encrypt\":{s},\"veil_population\":{s},\"autonomy\":\"{s}\",\"internet\":{s},\"gap_assess\":{s},\"breakout\":{s},\"observe_psyche\":{s},\"garrett\":{s},\"api_key\":\"", .{
        eff_provider,           eff_model,                     catalog.styles[ui.d_style], catalog.stacks[ui.d_stack], catalog.modes[ui.d_mode],
        eff_base,               catalog.minutes[ui.d_minutes], boolStr(ui.d_encrypt),      boolStr(ui.d_population),   if (ui.d_autonomy_full) "full" else "bounded",
        boolStr(ui.d_internet), boolStr(ui.d_gap),             boolStr(ui.d_breakout),     boolStr(ui.d_psyche),       boolStr(ui.d_garrett and GarrettSnap.read(store).deployed),
    }) catch return;
    jesc(&w, eff_key);
    w.writeAll("\",\"gateway_model\":\"") catch return;
    jesc(&w, ui.d_gateway.str());
    const lin = std.mem.trim(u8, ui.d_lineage.str(), " \t\r\n");
    if (lin.len > 0) {
        w.writeAll("\",\"lineage\":\"") catch return;
        jesc(&w, lin);
    }
    w.writeAll("\",\"goal\":\"") catch return;
    jesc(&w, ui.d_goal.str());
    w.writeAll("\",\"minds\":[") catch return;
    const names = [_][]const u8{ "nova", "ada", "rex", "lux", "sol" };
    var i: i32 = 0;
    while (i < ui.d_minds) : (i += 1) {
        if (i > 0) w.writeAll(",") catch return;
        const nm = if (i < 5) names[@intCast(i)] else "m";
        w.print("{{\"name\":\"{s}\",\"role\":\"{s}\",\"duty\":\"build\",\"lead\":{s}}}", .{ nm, if (i == 0) "Lead" else "Maker", boolStr(i == 0) }) catch return;
    }
    w.writeAll("]}") catch return;
    const body = w.buffered();
    store.pushCmd(store_mod.mkCmd(.deploy, "", body));
    store.pushNotif("Deploying...", ui.d_goal.str(), 0);
    ui.tab = .dashboard;
}

fn boolStr(v: bool) []const u8 {
    return if (v) "true" else "false";
}

test "a lineage id in the deploy form reaches the deploy body, trimmed, and a blank one sends none" {
    const s = try std.testing.allocator.create(Store);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    defer ui = .{};
    ui = .{};
    const prov = &catalog.providers[WORKERS_AI_IDX];
    ui.d_provider = WORKERS_AI_IDX;
    setField(&ui.d_goal, "build the report");
    setField(&ui.d_lineage, "  acme-books \"q3\" ");
    submitDeploy(s, prov);
    const cmd = s.popCmd().?;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cmd.textStr(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("acme-books \"q3\"", parsed.value.object.get("lineage").?.string);
    try std.testing.expectEqualStrings("build the report", parsed.value.object.get("goal").?.string);

    setField(&ui.d_lineage, "   ");
    submitDeploy(s, prov);
    const none = s.popCmd().?;
    const p2 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, none.textStr(), .{});
    defer p2.deinit();
    try std.testing.expect(p2.value.object.get("lineage") == null);
}

test "the Cloudflare default: on puts the chat on Workers AI as one model, keeps a Workers AI model it already has, and an undecided install reads on only when it is there already" {
    const s = try std.testing.allocator.create(Store);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    // a custom setup: an OpenAI-compatible model, per-role models, nothing decided
    s.settings.chat_kind = 2;
    s.settings.chat_unified = false;
    const custom = "gpt-4.1-mini";
    @memcpy(s.settings.chat_model[0..custom.len], custom);
    s.settings.chat_model_len = custom.len;
    try std.testing.expect(!s.settings.cfDefaultOn(WORKERS_AI_IDX));

    // the live list has landed: the default takes its first model
    const live = "@cf/test/live-first";
    @memcpy(s.cf_models[0][0..live.len], live);
    s.cf_model_lens[0] = live.len;
    s.cf_model_count = 1;
    applyCfDefaultLocked(s, null);
    try std.testing.expectEqual(@as(u8, 1), s.settings.cf_default);
    try std.testing.expectEqual(@as(u8, 1), s.settings.chat_kind);
    try std.testing.expectEqual(WORKERS_AI_IDX, s.settings.chat_byok);
    try std.testing.expect(s.settings.chat_unified);
    try std.testing.expectEqualStrings(live, s.settings.chatModel());
    try std.testing.expect(s.settings.cfDefaultOn(WORKERS_AI_IDX));

    // a Workers AI model the user already picked is kept; a login's model (given) replaces it
    const mine = "@cf/test/my-pick";
    @memcpy(s.settings.chat_model[0..mine.len], mine);
    s.settings.chat_model_len = mine.len;
    applyCfDefaultLocked(s, null);
    try std.testing.expectEqualStrings(mine, s.settings.chatModel());
    applyCfDefaultLocked(s, live);
    try std.testing.expectEqualStrings(live, s.settings.chatModel());

    // turned off: a custom setup, even on the same provider
    s.settings.cf_default = 2;
    try std.testing.expect(!s.settings.cfDefaultOn(WORKERS_AI_IDX));
    // not decided yet: on for Workers AI as one model, off for Workers AI with per-role models or another provider
    s.settings.cf_default = 0;
    try std.testing.expect(s.settings.cfDefaultOn(WORKERS_AI_IDX));
    s.settings.chat_unified = false;
    try std.testing.expect(!s.settings.cfDefaultOn(WORKERS_AI_IDX));
    s.settings.chat_unified = true;
    s.settings.chat_kind = 0;
    try std.testing.expect(!s.settings.cfDefaultOn(WORKERS_AI_IDX));
}

test "swarm deploy shares Cloudflare login and live models with Settings" {
    const s = try std.testing.allocator.create(Store);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    defer ui = .{};
    ui = .{};
    s.cf_oauth_connected = true;
    s.cf_model_count = store_mod.MAX_CF_MODELS;
    const live = "@cf/test/live-account-model";
    for (0..s.cf_model_count) |i| {
        @memcpy(s.cf_models[i][0..live.len], live);
        s.cf_model_lens[i] = live.len;
    }
    const prov = &catalog.providers[WORKERS_AI_IDX];
    ui.d_use_default = false;
    ui.d_provider = WORKERS_AI_IDX;
    ui.d_model = store_mod.MAX_CF_MODELS - 1;
    // A previous manual setup must not win over the connected account.
    @memcpy(ui.d_key.buf[0..5], "stale");
    ui.d_key.len = 5;
    submitDeploy(s, prov);
    const cmd = s.popCmd().?;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cmd.textStr(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(live, parsed.value.object.get("model").?.string);
    try std.testing.expectEqualStrings("cloudflare", parsed.value.object.get("base_url").?.string);
    try std.testing.expectEqualStrings("", parsed.value.object.get("api_key").?.string);

    ui.d_use_default = true;
    s.settings.chat_kind = 1;
    s.settings.chat_byok = WORKERS_AI_IDX;
    submitDeploy(s, prov);
    const inherited = s.popCmd().?;
    try std.testing.expect(std.mem.indexOf(u8, inherited.textStr(), "\"base_url\":\"cloudflare\"") != null);

    s.cf_oauth_connected = false;
    const disconnected = DeployCloudflare.read(s);
    try std.testing.expectEqual(@as(usize, 0), disconnected.count);
    try std.testing.expectEqualStrings(prov.models[0].id, disconnected.model(prov, ui.d_model));
}

/// Escape one JSON string body (the caller writes the surrounding quotes).
///
/// Dropping `\r` and flattening a tab to a space are deliberate — this feeds single-line UI fields,
/// not a lossless channel. Passing every OTHER control byte through untouched was not: a raw byte
/// below 0x20 inside a JSON string is invalid, so one stray character in a pasted field made the
/// whole document unparseable at the far end. Those now become `\uXXXX`, which keeps the output
/// valid without changing what the deliberate cases do.
fn jesc(w: *std.Io.Writer, s: []const u8) void {
    for (s) |c| {
        switch (c) {
            '"' => w.writeAll("\\\"") catch {},
            '\\' => w.writeAll("\\\\") catch {},
            '\n' => w.writeAll("\\n") catch {},
            '\r' => {},
            '\t' => w.writeAll(" ") catch {},
            else => if (c < 0x20) {
                var b: [6]u8 = undefined;
                w.writeAll(std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch "") catch {};
            } else w.writeByte(c) catch {},
        }
    }
}

// -------------------------------------------------------------------------------- swarm view

/// The Swarm tab: inner tabs LIVE (roster + selected swarm's activity/details/files) | DEPLOY (the full
/// deploy form — folded in from its old top tab; every entry point that used to jump to Deploy lands on
/// this inner tab via gotoDeploy).
fn drawSwarm(store: *Store, body: t.Rect) void {
    const pad: f32 = t.PAD;
    const tab_h: f32 = @max(30, t.textH(13) + 12);
    const tl_live = t.z("Live", .{});
    const tl_deploy = t.z("Deploy", .{});
    const tl_lin = t.z("Lineages", .{});
    var tx: f32 = body.x + pad;
    if (t.tab(.{ .x = tx, .y = body.y + pad, .width = t.tabW(tl_live), .height = tab_h }, tl_live, ui.swarm_inner == .live)) ui.swarm_inner = .live;
    tx += t.tabW(tl_live) + 6;
    if (t.tab(.{ .x = tx, .y = body.y + pad, .width = t.tabW(tl_deploy), .height = tab_h }, tl_deploy, ui.swarm_inner == .deploy)) ui.swarm_inner = .deploy;
    tx += t.tabW(tl_deploy) + 6;
    if (t.tab(.{ .x = tx, .y = body.y + pad, .width = t.tabW(tl_lin), .height = tab_h }, tl_lin, ui.swarm_inner == .lineages)) ui.swarm_inner = .lineages;
    const r = t.Rect{ .x = body.x, .y = body.y + pad + tab_h + 2, .width = body.width, .height = body.height - pad - tab_h - 2 };
    switch (ui.swarm_inner) {
        .live => drawSwarmLive(store, r),
        .deploy => drawDeploy(store, r),
        .lineages => drawLineages(store, r),
    }
}

/// Small bars for a per-cast series, oldest left, scaled to the series max (or `fixed_max` when > 0). Returns the
/// height used.
fn miniBars(x: f32, y: f32, w: f32, h: f32, label: []const u8, vals: []const f32, fixed_max: f32, color: t.Color) f32 {
    t.textClip(label, @intFromFloat(x), @intFromFloat(y), 11, t.comment, @intFromFloat(w));
    const by = y + 15;
    t.fillRect(@intFromFloat(x), @intFromFloat(by + h), @intFromFloat(w), 1, t.border);
    if (vals.len == 0) return h + 18;
    var mx: f32 = fixed_max;
    if (mx <= 0) for (vals) |v| {
        mx = @max(mx, v);
    };
    if (mx <= 0) mx = 1;
    const slot = w / @as(f32, @floatFromInt(@max(vals.len, 8)));
    const bw = @max(2, slot - 3);
    for (vals, 0..) |v, i| {
        const bh = @max(1, h * @min(v, mx) / mx);
        t.fillRect(@intFromFloat(x + @as(f32, @floatFromInt(i)) * slot), @intFromFloat(by + h - bh), @intFromFloat(bw), @intFromFloat(bh), if (i + 1 == vals.len) t.green else color);
    }
    return h + 18;
}

/// Swarm tab > Lineages: each lineage's memory, what waits for review, and its casts over time - the place to see
/// whether a lineage is getting better. The history is the engine's own record (history.jsonl): the round score is
/// the swarm's self-assessment, the rounds and tokens are what each cast actually spent.
///
/// What a cast's end-of-run judge and habit miner proposed for the lineage's memory is drawn under that lineage:
/// one keep/drop card per proposal with its whole text word-wrapped (a reviewer has to read what they are judging).
/// Keeping one promotes it into the live scope the NEXT cast of that lineage recalls from; dropping it is remembered
/// so it is not proposed again. Decided by the poller over the server API, not by the chat thread.
fn drawLineages(store: *Store, body: t.Rect) void {
    var rows: [store_mod.MAX_LINEAGES]store_mod.LineageRow = undefined;
    var props: [store_mod.MAX_LIN_PROPS]store_mod.LinPropRow = undefined;
    var n: usize = 0;
    var np: usize = 0;
    var seen = false;
    {
        store.lock();
        defer store.unlock();
        n = @min(store.lineage_count, rows.len);
        @memcpy(rows[0..n], store.lineages[0..n]);
        np = @min(store.lin_prop_count, props.len);
        @memcpy(props[0..np], store.lin_props[0..np]);
        seen = store.lineages_seen;
    }
    const x = body.x + t.PAD;
    const w = body.width - 2 * t.PAD;
    var y0 = body.y + t.PAD;
    t.textClip("a lineage keeps one memory across casts: lessons its runs proved, skills, and the playbook", @intFromFloat(x), @intFromFloat(y0), 12, t.comment, @intFromFloat(w));
    y0 += 22;
    if (n == 0) {
        t.text(t.z("{s}", .{if (seen) "no lineages yet" else "waiting for the server..."}), @intFromFloat(x), @intFromFloat(y0 + 6), 13, t.fg_dim);
        t.textClip("give a swarm a LINEAGE id in Deploy (or `garrett cast ... --lineage <id>`); every cast with that id adds to it.", @intFromFloat(x), @intFromFloat(y0 + 30), 12, t.comment, @intFromFloat(w));
        return;
    }
    const view = t.Rect{ .x = body.x, .y = y0, .width = body.width, .height = body.y + body.height - y0 - 4 };
    const base_h: f32 = 196; // a lineage card with nothing to review
    const cw = w - 24; // inside the card
    const pw = cw - 16; // inside a proposal sub-card: the width its text wraps at
    const lh = @round(16 * t.uiScale()); // one wrapped line of 13px text
    // a card grows by a sub-card per pending proposal, so the heights come first (the scroll range needs them all)
    var card_hs: [store_mod.MAX_LINEAGES]f32 = undefined;
    var total: f32 = 0;
    for (rows[0..n], 0..) |*row, i| {
        var h = base_h;
        for (props[0..np]) |*p| {
            if (!std.mem.eql(u8, p.lineageStr(), row.idStr())) continue;
            var lines: [LIN_PROP_LINES][]const u8 = undefined;
            h += linPropCardH(wrapInto(p.textStr(), pw, &lines), lh) + 6;
        }
        card_hs[i] = h;
        total += h + 10;
    }
    const max_scroll = if (total > view.height) total - view.height else 0;
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(view)) ui.lin_scroll -= wheel * 3 * 18;
    ui.lin_scroll = std.math.clamp(ui.lin_scroll, 0, max_scroll);
    rl.beginScissorMode(@intFromFloat(view.x), @intFromFloat(view.y), @intFromFloat(view.width), @intFromFloat(view.height));
    defer rl.endScissorMode();
    var use_idx: ?usize = null;
    var accept_idx: ?usize = null; // keep/drop clicks on a proposal - acted on after the draw loop, never mid-draw
    var reject_idx: ?usize = null;
    var y = view.y - ui.lin_scroll;
    for (rows[0..n], 0..) |*row, i| {
        const card_h = card_hs[i];
        defer y += card_h + 10;
        if (y + card_h < view.y or y > view.y + view.height) continue;
        const card = t.Rect{ .x = x, .y = y, .width = w, .height = card_h };
        t.panelBordered(card, t.bg, t.border);
        const cx = card.x + 12;
        t.text(t.z("{s}", .{row.idStr()}), @intFromFloat(cx), @intFromFloat(card.y + 10), 15, t.fg);
        t.textClip(t.z("{d} cast(s)   {d} facts   {d} lessons   {d} skills   {d} playbook   {d} rejected   {d} awaiting review", .{ row.casts, row.facts, row.lessons, row.skills, row.playbook, row.rejected, row.pending }), @intFromFloat(cx), @intFromFloat(card.y + 32), 12, t.comment, @intFromFloat(cw));
        // the per-cast trend: score up and cost down is a lineage getting better
        var pct: [store_mod.LINEAGE_HIST]f32 = undefined;
        var rnd: [store_mod.LINEAGE_HIST]f32 = undefined;
        var tok: [store_mod.LINEAGE_HIST]f32 = undefined;
        const hn: usize = row.hist_n;
        for (0..hn) |k| {
            pct[k] = @floatFromInt(row.hist_pct[k]);
            rnd[k] = @floatFromInt(row.hist_rounds[k]);
            tok[k] = @floatFromInt(row.hist_tok_k[k]);
        }
        const third = (cw - 24) / 3;
        const by = card.y + 54;
        _ = miniBars(cx, by, third, 56, "round score % (self-assessed)", pct[0..hn], 100, t.blue);
        _ = miniBars(cx + third + 12, by, third, 56, "rounds per cast", rnd[0..hn], 0, t.orange);
        _ = miniBars(cx + 2 * (third + 12), by, third, 56, "input tokens per cast (k)", tok[0..hn], 0, t.orange);
        const ty = by + 80;
        if (hn >= 2) {
            const h = hn / 2;
            var a_r: f32 = 0;
            var b_r: f32 = 0;
            var a_t: f32 = 0;
            var b_t: f32 = 0;
            for (0..h) |k| {
                a_r += rnd[k];
                a_t += tok[k];
            }
            for (h..hn) |k| {
                b_r += rnd[k];
                b_t += tok[k];
            }
            const fh: f32 = @floatFromInt(h);
            const sh: f32 = @floatFromInt(hn - h);
            t.textClip(t.z("older half -> newer half: {d:.1} -> {d:.1} rounds, {d:.0}k -> {d:.0}k tokens per cast", .{ a_r / fh, b_r / sh, a_t / fh, b_t / sh }), @intFromFloat(cx), @intFromFloat(ty), 12, if (b_t <= a_t and b_r <= a_r) t.green else t.comment, @intFromFloat(cw));
        } else {
            t.textClip(if (hn == 0) "no casts recorded yet - history starts with the next cast" else "one cast so far - the trend starts at the second", @intFromFloat(cx), @intFromFloat(ty), 12, t.comment, @intFromFloat(cw));
        }
        // PROPOSALS awaiting review, under the trend: a bordered sub-card each, the text wrapped in full
        var py = ty + 22;
        for (props[0..np], 0..) |*p, k| {
            if (!std.mem.eql(u8, p.lineageStr(), row.idStr())) continue;
            var lines: [LIN_PROP_LINES][]const u8 = undefined;
            const ln = wrapInto(p.textStr(), pw, &lines);
            const sub = t.Rect{ .x = cx, .y = py, .width = cw, .height = linPropCardH(ln, lh) };
            t.panelBordered(sub, t.bg_dark, t.blue);
            const chip: []const u8 = switch (p.kind) {
                1 => "skill?",
                2 => "habit?",
                3 => "fact?",
                else => "lesson?",
            };
            t.textClip(t.z("[{s}] proposed - not yet binding", .{chip}), @intFromFloat(sub.x + 8), @intFromFloat(sub.y + 6), 11, t.blue, @intFromFloat(pw));
            var ly = sub.y + 22;
            for (lines[0..ln]) |line| {
                t.textClip(line, @intFromFloat(sub.x + 8), @intFromFloat(ly), 13, t.fg, @intFromFloat(pw));
                ly += lh;
            }
            const ky = ly + 4;
            if (t.button(.{ .x = sub.x + 8, .y = ky, .width = t.btnW("keep", 22), .height = 22 }, t.z("keep", .{}), t.green, true)) accept_idx = k;
            if (t.buttonGhost(.{ .x = sub.x + 8 + t.btnW("keep", 22) + 8, .y = ky, .width = t.btnW("drop", 22), .height = 22 }, t.z("drop", .{}), t.red, true)) reject_idx = k;
            py += sub.height + 6;
        }
        const bty = card.y + card_h - 34;
        if (t.button(.{ .x = cx, .y = bty, .width = t.btnW("cast again", 24), .height = 24 }, t.z("cast again", .{}), t.blue, true)) use_idx = i;
    }
    if (use_idx) |i| {
        setField(&ui.d_lineage, rows[i].idStr());
        ui.swarm_inner = .deploy;
    }
    const pick: ?usize = accept_idx orelse reject_idx;
    if (pick) |k| {
        // "<scope>\n<exact text>" - the poller splits it back; the server decides by the exact stored text
        var pk: [1024]u8 = undefined;
        const packed_text = std.fmt.bufPrint(&pk, "{s}\n{s}", .{ props[k].scopeStr(), props[k].textStr() }) catch return;
        store.pushCmd(store_mod.mkCmd(if (accept_idx != null) .lineage_accept else .lineage_reject, props[k].lineageStr(), packed_text));
    }
}

/// Wrapped lines a proposal card can hold: a LinPropRow text (<= 900 bytes) never needs more at any width the
/// Swarm tab can have.
const LIN_PROP_LINES = 64;

/// Height of one proposal sub-card in the Lineages view: its chip line, `lines` wrapped text lines of `lh` each
/// (never fewer than one), and the keep/drop row. Pure.
fn linPropCardH(lines: usize, lh: f32) f32 {
    return 22 + @as(f32, @floatFromInt(@max(lines, 1))) * lh + 32;
}

test "linPropCardH: one line minimum, then one lh per wrapped line" {
    try std.testing.expectEqual(@as(f32, 70), linPropCardH(0, 16));
    try std.testing.expectEqual(@as(f32, 70), linPropCardH(1, 16));
    try std.testing.expectEqual(linPropCardH(1, 16) + 4 * 16, linPropCardH(5, 16));
}

fn drawSwarmLive(store: *Store, body: t.Rect) void {
    const pad: f32 = 12;
    const left_w: f32 = 270;
    const left = t.Rect{ .x = pad, .y = body.y + pad, .width = left_w, .height = body.height - pad * 2 };
    drawRoster(store, left);

    store.lock();
    const sel_n = store.selected_len;
    var sel: [96]u8 = undefined;
    @memcpy(sel[0..sel_n], store.selected[0..sel_n]);
    const m = store.metrics;
    const cfg = store.sel_config; // manifest + blueprint for the Details tab
    const ev_n = store.event_count;
    var evs: [scan.MAX_LOG]scan.Ev = undefined;
    @memcpy(evs[0..ev_n], store.events[0..ev_n]);
    // friendly name for the header (look up the selected swarm in the roster)
    var title: [64]u8 = undefined;
    var title_n: usize = 0;
    var sel_live = false;
    {
        var i: usize = 0;
        while (i < store.swarm_count) : (i += 1) {
            if (std.mem.eql(u8, store.swarms[i].idStr(), sel[0..sel_n])) {
                const nm = store.swarms[i].nameStr();
                title_n = @min(nm.len, title.len);
                @memcpy(title[0..title_n], nm[0..title_n]);
                sel_live = store.swarms[i].live;
                break;
            }
        }
    }
    store.unlock();
    if (title_n == 0) {
        title_n = @min(sel_n, title.len);
        @memcpy(title[0..title_n], sel[0..title_n]);
    }

    const rx = pad * 2 + left_w;
    const rw = body.width - rx - pad;
    if (sel_n == 0) {
        t.text(t.z("select a swarm on the left", .{}), @intFromFloat(rx + 8), @intFromFloat(body.y + 20), 14, t.comment);
        return;
    }

    var y = body.y + pad;
    // inner tabs (Files / Console / Details) — right-aligned in the header row, sized to their labels
    const tl_f = t.z("Files", .{});
    const tl_c = t.z("Console", .{});
    const tl_d = t.z("Details", .{});
    const w_f = t.tabW(tl_f);
    const w_c = t.tabW(tl_c);
    const w_d = t.tabW(tl_d);
    const tabs_w = w_f + w_c + w_d + 12;
    t.textClip(title[0..title_n], @intFromFloat(rx), @intFromFloat(y), 18, t.fg, @intFromFloat(rw - tabs_w - 16));
    const it_files = t.Rect{ .x = rx + rw - tabs_w, .y = y - 2, .width = w_f, .height = 26 };
    const it_console = t.Rect{ .x = rx + rw - tabs_w + w_f + 6, .y = y - 2, .width = w_c, .height = 26 };
    const it_details = t.Rect{ .x = rx + rw - w_d, .y = y - 2, .width = w_d, .height = 26 };
    if (t.tab(it_files, tl_f, ui.inner == .files)) ui.inner = .files;
    if (t.tab(it_console, tl_c, ui.inner == .console)) ui.inner = .console;
    if (t.tab(it_details, tl_d, ui.inner == .details)) ui.inner = .details;
    y += 32;

    // controls + chat row live at the bottom for BOTH inner tabs
    const chat_h: f32 = 38;
    const ctrl_h: f32 = 32;
    const panel_bottom = body.y + body.height - pad - chat_h - 8 - ctrl_h - 8;
    const panel = t.Rect{ .x = rx, .y = y, .width = rw, .height = panel_bottom - y };
    switch (ui.inner) {
        .console => drawConsole(panel, evs[0..ev_n], sel_live),
        .details => drawDetails(panel, m, &cfg),
        .files => drawFiles(store, panel),
    }

    var cy = panel.y + panel.height + 8;
    const stop_lbl = t.z("Stop", .{});
    const goal_lbl = t.z("Set goal->chat", .{});
    const follow_lbl = if (ui.log_follow) t.z("following", .{}) else t.z("follow log", .{});
    var bx = rx;
    const stopb = t.Rect{ .x = bx, .y = cy, .width = t.btnW(stop_lbl, ctrl_h), .height = ctrl_h };
    if (t.button(stopb, stop_lbl, t.red, !m.stopped)) store.pushCmd(store_mod.mkCmd(.stop, sel[0..sel_n], ""));
    bx += stopb.width + 8;
    const goalb = t.Rect{ .x = bx, .y = cy, .width = t.btnW(goal_lbl, ctrl_h), .height = ctrl_h };
    if (t.button(goalb, goal_lbl, t.magenta, ui.chat.len > 0)) {
        store.pushCmd(store_mod.mkCmd(.set_goal, sel[0..sel_n], ui.chat.str()));
        ui.chat.clear();
    }
    bx += goalb.width + 8;
    // fixed slot wide enough for both labels so the row doesn't shift when "follow log" <-> "following"
    const follow_w = @max(t.btnW(t.z("follow log", .{}), ctrl_h), t.btnW(t.z("following", .{}), ctrl_h));
    const followb = t.Rect{ .x = bx, .y = cy, .width = follow_w, .height = ctrl_h };
    if (t.button(followb, follow_lbl, t.blue, true)) ui.log_follow = !ui.log_follow;
    bx += followb.width + 14;
    const stlab = if (m.stopped) t.z("stopped: {s}", .{m.stop_reason[0..m.stop_reason_len]}) else t.z("round {d} - best {d}%", .{ m.round, m.best_pct });
    t.text(stlab, @intFromFloat(bx), @intFromFloat(cy + (ctrl_h - 12) / 2), 12, if (m.stopped) t.comment else t.green);
    cy += ctrl_h + 8;

    const send_w: f32 = 92;
    const cf = t.Rect{ .x = rx, .y = cy, .width = rw - send_w - t.GAP, .height = chat_h };
    textField(cf, &ui.chat, ui.focus == .chat, "message the hive (say) - Enter to send", .chat);
    const sendb = t.Rect{ .x = rx + rw - send_w, .y = cy, .width = send_w, .height = chat_h };
    const send = t.buttonSolid(sendb, t.z("Send", .{}), t.blue, ui.chat.len > 0);
    if (send or (ui.focus == .chat and ui.chat.len > 0 and rl.isKeyPressed(.enter))) {
        store.pushCmd(store_mod.mkCmd(.say, sel[0..sel_n], ui.chat.str()));
        ui.chat.clear();
    }
}

fn drawDetails(r: t.Rect, m: scan.Metrics, cfg: *const scan.SwarmConfig) void {
    t.panelBordered(r, t.bg_dark, t.border);
    rl.beginScissorMode(@intFromFloat(r.x + 1), @intFromFloat(r.y + 1), @intFromFloat(r.width - 2), @intFromFloat(r.height - 2));
    defer rl.endScissorMode();
    const x = r.x + 16;
    var y = r.y + 16 - ui.details_scroll;
    const bottom = r.y + r.height - 8;
    // wheel: the goal + config + blueprint can outgrow the panel — scroll like the console does
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(r)) ui.details_scroll -= wheel * 3 * 19;
    if (ui.details_scroll < 0) ui.details_scroll = 0;
    const cw = (r.width - 48) / 3;
    metricCell(x + 0 * cw, y, "SCORE", t.z("{d}/{d}", .{ m.passed, m.total }), scoreColor(m.pct));
    metricCell(x + 1 * cw, y, "PCT", if (m.pct >= 0) t.z("{d}%", .{m.pct}) else t.z("-", .{}), scoreColor(m.pct));
    metricCell(x + 2 * cw, y, "BEST", t.z("{d}%", .{m.best_pct}), t.green);
    y += 64;
    metricCell(x + 0 * cw, y, "ROUND", t.z("{d}", .{m.round}), t.fg);
    metricCell(x + 1 * cw, y, "FILES", t.z("{d}", .{m.files}), t.cyan);
    const smoke = if (!m.smoke_seen) t.z("-", .{}) else if (m.smoke_ok) t.z("ok", .{}) else t.z("fail", .{});
    metricCell(x + 2 * cw, y, "SMOKE", smoke, if (!m.smoke_seen) t.comment else if (m.smoke_ok) t.green else t.red);
    y += 64;
    metricCell(x + 0 * cw, y, "TOKENS IN", t.z("{d}k", .{@divTrunc(m.tokens_in, 1000)}), t.yellow);
    metricCell(x + 1 * cw, y, "TOKENS OUT", t.z("{d}k", .{@divTrunc(m.tokens_out, 1000)}), t.yellow);
    metricCell(x + 2 * cw, y, "CACHED", t.z("{d}k", .{@divTrunc(m.tokens_cached, 1000)}), t.magenta);
    y += 58;
    if (m.gradient_warn) {
        t.text(t.z("! zero-gradient warning - edits aren't reaching the failing check", .{}), @intFromFloat(x), @intFromFloat(y), 12, t.orange);
        y += 22;
    }
    // ---- everything the run was GIVEN: the exact prompt + configuration (user ask: full transparency) ----
    if (!cfg.loaded) {
        t.hline(@intFromFloat(x), @intFromFloat(y + 4), @intFromFloat(r.width - 32), t.border);
        t.text(t.z("(no swarm.json in this run dir - config unknown)", .{}), @intFromFloat(x), @intFromFloat(y + 14), 12, t.comment);
        return;
    }
    const line_h: f32 = 19;
    const wrap_w: f32 = r.width - 48;
    t.hline(@intFromFloat(x), @intFromFloat(y + 2), @intFromFloat(r.width - 32), t.border);
    y += 12;
    // CONFIGURATION — one compact chips line + the mind roster
    t.text(t.z("CONFIGURATION", .{}), @intFromFloat(x), @intFromFloat(y), 12, t.comment);
    y += 20;
    const conf1 = t.z("{s} · {s}", .{ cfg.provider[0..cfg.provider_len], cfg.model[0..cfg.model_len] });
    t.textClip(conf1, @intFromFloat(x), @intFromFloat(y), 13, t.fg, @intFromFloat(wrap_w));
    y += line_h;
    const conf2 = t.z("mode {s} · style {s} · {d} min · autonomy {s} · internet {s} · gap {s}", .{
        cfg.mode[0..cfg.mode_len],
        cfg.style[0..cfg.style_len],
        cfg.minutes,
        cfg.autonomy[0..cfg.autonomy_len],
        if (cfg.internet) "on" else "off",
        if (cfg.gap_assess) "on" else "off",
    });
    t.textClip(conf2, @intFromFloat(x), @intFromFloat(y), 13, t.fg_dim, @intFromFloat(wrap_w));
    y += line_h;
    if (cfg.minds_len > 0) {
        t.textClip(t.z("minds: {s}", .{cfg.mindsStr()}), @intFromFloat(x), @intFromFloat(y), 13, t.fg_dim, @intFromFloat(wrap_w));
        y += line_h;
    }
    y += 10;
    // GOAL — the full prompt, word-wrapped (mono so the byte-wrap matches the glyphs)
    if (y < bottom) {
        t.text(t.z("GOAL (the exact prompt the swarm was given)", .{}), @intFromFloat(x), @intFromFloat(y), 12, t.comment);
        y += 20;
        const cols = monoCols(wrap_w, 13);
        var rest = cfg.goalStr();
        while (rest.len > 0 and y < bottom) {
            var take = @min(rest.len, cols);
            if (take < rest.len) {
                // break at the last space inside the window so words stay whole
                if (std.mem.lastIndexOfScalar(u8, rest[0..take], ' ')) |sp| {
                    if (sp > cols / 2) take = sp;
                }
            }
            // newlines inside the goal hard-break the line
            if (std.mem.indexOfScalar(u8, rest[0..take], '\n')) |nl| take = nl;
            t.textMonoClip(rest[0..take], @intFromFloat(x), @intFromFloat(y), 13, t.fg, @intFromFloat(wrap_w));
            y += line_h;
            rest = rest[@min(take + 1, rest.len)..];
        }
        if (cfg.goal_len == 0) {
            t.text(t.z("(no goal recorded)", .{}), @intFromFloat(x), @intFromFloat(y), 12, t.comment);
            y += line_h;
        }
        y += 10;
    }
    // DELIVERABLES — the engine's .blueprint rows: the ground truth of what the run is being GRADED on
    if (y < bottom and cfg.blueprint_len > 0) {
        t.text(t.z("DELIVERABLES (the engine's blueprint - what gets graded)", .{}), @intFromFloat(x), @intFromFloat(y), 12, t.comment);
        y += 20;
        var it = std.mem.splitScalar(u8, cfg.blueprintStr(), '\n');
        while (it.next()) |row| {
            if (y >= bottom) break;
            const tr = std.mem.trim(u8, row, " \r\t");
            if (tr.len == 0) continue;
            t.textMonoClip(tr, @intFromFloat(x + 4), @intFromFloat(y), 13, t.cyan, @intFromFloat(wrap_w - 4));
            y += line_h;
        }
    }
}

fn metricCell(x: f32, y: f32, lbl: [:0]const u8, value: [:0]const u8, accent: t.Color) void {
    t.text(lbl, @intFromFloat(x), @intFromFloat(y), 12, t.comment);
    t.text(value, @intFromFloat(x), @intFromFloat(y + 16), 22, accent);
}

fn scoreColor(pct: i32) t.Color {
    return if (pct >= 100) t.green else if (pct >= 50) t.cyan else if (pct >= 0) t.yellow else t.comment;
}

fn drawConsole(r: t.Rect, evs: []const scan.Ev, live: bool) void {
    t.panelBordered(r, t.bg_dark, t.border);
    rl.beginScissorMode(@intFromFloat(r.x + 1), @intFromFloat(r.y + 1), @intFromFloat(r.width - 2), @intFromFloat(r.height - 2));
    defer rl.endScissorMode();
    const line_h: f32 = 21;
    const visible: usize = @intFromFloat((r.height - 12) / line_h);
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(r)) {
        ui.log_scroll -= wheel * 3;
        ui.log_follow = false;
    }
    var start: usize = 0;
    if (ui.log_follow) {
        start = if (evs.len > visible) evs.len - visible else 0;
        ui.log_scroll = @floatFromInt(start);
    } else {
        if (ui.log_scroll < 0) ui.log_scroll = 0;
        const total: f32 = @floatFromInt(evs.len);
        const maxs = if (total > @as(f32, @floatFromInt(visible))) total - @as(f32, @floatFromInt(visible)) else 0;
        if (ui.log_scroll > maxs) ui.log_scroll = maxs;
        start = @intFromFloat(ui.log_scroll);
    }
    var yy: f32 = r.y + 8;
    var i: usize = start;
    // Monospace + fixed pixel columns so round / mind / text line up like a real log. 14px + brighter
    // body color (fg vs fg_dim) for legibility.
    while (i < evs.len and yy < r.y + r.height - 4) : (i += 1) {
        const e = &evs[i];
        const kc = kindColor(e.kindStr());
        if (e.round >= 0) t.textMono(t.z("r{d}", .{e.round}), @intFromFloat(r.x + 10), @intFromFloat(yy), 14, t.comment);
        const mind = e.mindStr();
        if (mind.len > 0) t.textMonoClip(mind, @intFromFloat(r.x + 54), @intFromFloat(yy), 14, kc, 78);
        t.textMonoClip(e.textStr(), @intFromFloat(r.x + 142), @intFromFloat(yy), 14, t.fg, @intFromFloat(r.width - 152));
        yy += line_h;
    }
    if (evs.len == 0) {
        // Distinguish "just launched, worker still booting" from "idle/empty". A local model cold-starts
        // slowly (the 20B has to load), so the setup phase can show nothing for a minute — say so.
        if (live) {
            t.text(t.z("starting worker...", .{}), @intFromFloat(r.x + 14), @intFromFloat(r.y + 14), 14, t.cyan);
            t.text(t.z("waiting for the first events - a local model may be loading (cold-starts are slow); this can take a minute", .{}), @intFromFloat(r.x + 14), @intFromFloat(r.y + 38), 12, t.comment);
        } else {
            t.text(t.z("no events yet", .{}), @intFromFloat(r.x + 14), @intFromFloat(r.y + 14), 13, t.comment);
        }
    }
    // hover copy: the whole event log as plain text ("r{d} mind text" lines)
    if (evs.len > 0 and t.hovering(r)) {
        if (copyChip(r.x + r.width - 58, r.y + 6)) {
            var n: usize = 0;
            for (evs) |*ev| {
                if (ev.round >= 0) bufAppend(&conv_buf, &n, t.z("r{d} ", .{ev.round}));
                if (ev.mindStr().len > 0) {
                    bufAppend(&conv_buf, &n, ev.mindStr());
                    bufAppend(&conv_buf, &n, " ");
                }
                bufAppend(&conv_buf, &n, ev.textStr());
                bufAppend(&conv_buf, &n, "\n");
            }
            if (n > 0) copyToClipboard(conv_buf[0..n]);
            markCopied();
        }
    }
}

// -------------------------------------------------------------------------------- files (swarm outputs)

/// The Files inner tab: a two-pane viewer over the swarm's build workdir — the file list on the left
/// (from .build_manifest), the selected file's content on the right (mono, scrollable). This is where the
/// user sees + inspects what the hive is actually producing. Clicking a file asks the poller to load it.
fn drawFiles(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.bg_dark, t.border);
    const list_w: f32 = @min(280, r.width * 0.38);
    t.fillRect(@intFromFloat(r.x + list_w), @intFromFloat(r.y + 1), 1, @intFromFloat(r.height - 2), t.border);

    store.lock();
    const nfiles = store.file_count;
    var files: [scan.MAX_FILES]scan.FileRow = undefined;
    @memcpy(files[0..nfiles], store.files[0..nfiles]);
    var selfile: [128]u8 = undefined;
    const sfl = store.sel_file_len;
    @memcpy(selfile[0..sfl], store.sel_file[0..sfl]);
    const cl = store.file_content_len;
    var content: [1 << 14]u8 = undefined;
    @memcpy(content[0..cl], store.file_content[0..cl]);
    const trunc = store.file_content_trunc;
    store.unlock();

    // ---- left: file list (scrollable — a node_modules tree runs to hundreds of files) ----
    {
        const list_region = t.Rect{ .x = r.x + 1, .y = r.y + 1, .width = list_w - 2, .height = r.height - 2 };
        rl.beginScissorMode(@intFromFloat(list_region.x), @intFromFloat(list_region.y), @intFromFloat(list_region.width), @intFromFloat(list_region.height));
        defer rl.endScissorMode();
        if (nfiles == 0) {
            t.text(t.z("no files yet", .{}), @intFromFloat(r.x + 12), @intFromFloat(r.y + 12), 13, t.comment);
        }
        const row_h: f32 = 30;
        // wheel scroll (px), clamped so the last rows can always be reached. getMouseWheelMove isn't consumed
        // on read, so the content pane below can read it too — hover gates which one actually moves.
        const list_content_h: f32 = @as(f32, @floatFromInt(nfiles)) * row_h + 12;
        const list_maxs: f32 = if (list_content_h > list_region.height) list_content_h - list_region.height else 0;
        const lwheel = rl.getMouseWheelMove();
        if (lwheel != 0 and t.hovering(list_region)) ui.file_list_scroll -= lwheel * row_h * 3;
        if (ui.file_list_scroll < 0) ui.file_list_scroll = 0;
        if (ui.file_list_scroll > list_maxs) ui.file_list_scroll = list_maxs;
        var yy: f32 = r.y + 6 - ui.file_list_scroll;
        var i: usize = 0;
        while (i < nfiles) : (i += 1) {
            defer yy += row_h;
            if (yy + row_h < r.y or yy > r.y + r.height) continue; // cull rows fully outside the view (draw + hit-test)
            const f = &files[i];
            const rr = t.Rect{ .x = r.x + 5, .y = yy, .width = list_w - 10, .height = row_h - 4 };
            const is_sel = std.mem.eql(u8, f.pathStr(), selfile[0..sfl]);
            const hot = t.hovering(rr);
            if (is_sel) t.panel(rr, t.bg_sel) else if (hot) t.panel(rr, t.bg_hl);
            if (hot) t.wantCursor(.pointing_hand);
            t.textClip(f.pathStr(), @intFromFloat(rr.x + 8), @intFromFloat(rr.y + 3), 13, if (is_sel) t.fg else t.fg_dim, @intFromFloat(rr.width - 62));
            t.textMono(fmtSize(f.size), @intFromFloat(rr.x + rr.width - 50), @intFromFloat(rr.y + 4), 11, t.comment);
            if (hot and rl.isMouseButtonPressed(.left)) {
                store.pushCmd(store_mod.mkCmd(.open_file, "", f.pathStr()));
                ui.file_scroll = 0;
            }
        }
    }

    // ---- right: content ----
    const cx = r.x + list_w + 12;
    const cw = r.width - list_w - 20;
    if (sfl == 0) {
        t.text(t.z("select a file to view its contents", .{}), @intFromFloat(cx), @intFromFloat(r.y + 14), 13, t.comment);
        return;
    }
    t.textClip(selfile[0..sfl], @intFromFloat(cx), @intFromFloat(r.y + 10), 13, t.cyan, @intFromFloat(cw - 260));
    // header, right-to-left: [copy] [open folder] [(first 16 KB) when truncated] — the chip hugs the
    // pane's right edge instead of floating mid-pane where the (usually absent) note reserved room
    if (cl > 0 and copyChip(cx + cw - 44, r.y + 9)) {
        copyToClipboard(content[0..cl]);
        markCopied();
    }
    const ofl = t.z("open folder", .{});
    const ofw = t.btnW(ofl, 20);
    if (t.buttonGhost(.{ .x = cx + cw - 52 - ofw, .y = r.y + 6, .width = ofw, .height = 20 }, ofl, t.blue, true)) {
        var selb: [96]u8 = undefined;
        var seln: usize = 0;
        {
            store.lock();
            defer store.unlock();
            seln = @min(store.selected_len, selb.len);
            @memcpy(selb[0..seln], store.selected[0..seln]);
        }
        if (seln > 0) store.pushCmd(store_mod.mkCmd(.open_folder, selb[0..seln], ""));
    }
    if (trunc) t.text(t.z("(first 16 KB)", .{}), @intFromFloat(cx + cw - 60 - ofw - 100), @intFromFloat(r.y + 11), 11, t.orange);
    const view = t.Rect{ .x = cx, .y = r.y + 30, .width = cw, .height = r.height - 40 };
    rl.beginScissorMode(@intFromFloat(view.x), @intFromFloat(view.y), @intFromFloat(view.width), @intFromFloat(view.height));
    defer rl.endScissorMode();
    const line_h: f32 = 17;
    const visible: usize = @intFromFloat(view.height / line_h);
    // count lines for scroll clamp
    var total_lines: usize = 1;
    for (content[0..cl]) |ch| {
        if (ch == '\n') total_lines += 1;
    }
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(view)) ui.file_scroll -= wheel * 3;
    if (ui.file_scroll < 0) ui.file_scroll = 0;
    const maxs: f32 = if (total_lines > visible) @floatFromInt(total_lines - visible) else 0;
    if (ui.file_scroll > maxs) ui.file_scroll = maxs;
    const skip: usize = @intFromFloat(ui.file_scroll);
    var yy: f32 = view.y;
    var it = std.mem.splitScalar(u8, content[0..cl], '\n');
    var ln: usize = 0;
    while (it.next()) |line| : (ln += 1) {
        if (ln < skip) continue;
        if (yy > view.y + view.height - line_h) break;
        t.textMonoClip(line, @intFromFloat(view.x + 2), @intFromFloat(yy), 13, t.fg_dim, @intFromFloat(view.width - 6));
        yy += line_h;
    }
    if (cl == 0) t.text(t.z("(empty or still being written)", .{}), @intFromFloat(view.x + 2), @intFromFloat(view.y), 12, t.comment);
}

/// Compact human byte size for the file list ("824b" / "12k" / "3.4M").
fn fmtSize(sz: u64) [:0]const u8 {
    if (sz < 1024) return t.z("{d}b", .{sz});
    if (sz < 1024 * 1024) return t.z("{d}k", .{sz / 1024});
    // Tenths by MULTIPLYING first, not by dividing with an approximated tenth-of-a-MiB. The old
    // divisor was `105 * 1024` = 107520 where a tenth of a MiB is 104857.6 — 2.5% high, so the
    // fraction always read LOW and 1.5 MiB rendered as "1.4M" (54 of the tenth-steps under 10 MiB
    // were off by one). The obvious repair, `/ (1024 * 1024 / 10)`, is wrong the other way: integer
    // division gives 104857, and a remainder of 1048575 then yields 10 — "1.10M". `rem * 10 / MiB`
    // is exact and cannot leave [0,9], since rem is always < MiB.
    return t.z("{d}.{d}M", .{ sz / (1024 * 1024), (sz % (1024 * 1024)) * 10 / (1024 * 1024) });
}

/// The Chat FILES inner tab — a two-pane viewer for the files THIS conversation built (its {conv}/work dir),
/// mirroring the Swarm file viewer but fed by the chat worker's Store.chat_files channel. An "Open folder"
/// button reveals the dir in the OS file browser. The chat worker owns the IO; this only reads the Store.
// ---- Files viewer syntax highlighting -------------------------------------------------------------
// A compact, dependency-free highlighter for the chat Files code viewer. One pass per line classifies
// each byte into a color index (keyword / type / string / number / comment / function / default); the
// draw loop coalesces equal-color runs and positions each by character column (monospace, so x = col*charw
// — exact, and horizontal panning is just a base_x shift). Cross-line constructs (block comments, backtick
// templates, python triple-strings) thread through HlState so the caller carries state from the top of the
// file to the first visible line. ASCII-oriented: code is overwhelmingly ASCII, and a rare multibyte glyph
// only nudges a column, never crashes.

const HlLang = enum { generic, zig, web, python, cish, json, css, shell };

const HlState = struct {
    in_block: bool = false, // inside an unclosed /* ... */
    in_str: bool = false, // inside an unclosed multiline string (backtick / python triple-quote)
    str_delim: u8 = '`', // the delimiter that opened it
    str_triple: bool = false, // python ''' / """ (needs three to close)
};

const HL_DEF: u8 = 0;
const HL_KW: u8 = 1;
const HL_TYPE: u8 = 2;
const HL_STR: u8 = 3;
const HL_NUM: u8 = 4;
const HL_COMMENT: u8 = 5;
const HL_FUNC: u8 = 6;

fn hlColor(idx: u8) t.Color {
    return switch (idx) {
        HL_KW => t.magenta,
        HL_TYPE => t.cyan,
        HL_STR => t.green,
        HL_NUM => t.orange,
        HL_COMMENT => t.comment,
        HL_FUNC => t.blue,
        else => t.fg_dim,
    };
}

const KW_ZIG = [_][]const u8{ "fn", "const", "var", "pub", "return", "if", "else", "while", "for", "switch", "struct", "enum", "union", "error", "try", "catch", "errdefer", "defer", "comptime", "inline", "and", "or", "orelse", "unreachable", "break", "continue", "test", "async", "await", "suspend", "resume", "nosuspend", "export", "extern", "packed", "threadlocal", "volatile", "allowzero", "noalias", "anytype", "anyframe", "usingnamespace", "opaque", "asm", "align", "callconv", "linksection" };
const TY_ZIG = [_][]const u8{ "void", "bool", "type", "anyerror", "anyopaque", "noreturn", "comptime_int", "comptime_float", "usize", "isize", "u8", "u16", "u32", "u64", "u128", "i8", "i16", "i32", "i64", "i128", "f16", "f32", "f64", "f80", "f128", "c_int", "c_uint", "c_long", "c_ulong", "c_char" };
const KW_WEB = [_][]const u8{ "const", "let", "var", "function", "return", "if", "else", "for", "while", "do", "switch", "case", "break", "continue", "class", "extends", "implements", "interface", "type", "enum", "import", "export", "from", "as", "default", "new", "this", "super", "async", "await", "yield", "try", "catch", "finally", "throw", "typeof", "instanceof", "in", "of", "delete", "void", "static", "get", "set", "public", "private", "protected", "readonly", "abstract", "namespace", "declare", "keyof", "infer", "satisfies", "require", "module" };
const TY_WEB = [_][]const u8{ "string", "number", "boolean", "any", "unknown", "never", "object", "symbol", "bigint", "Promise", "Array", "Record", "Partial", "Readonly", "Pick", "Omit", "Map", "Set", "Date", "RegExp", "Error", "JSON", "Math", "console", "window", "document", "React" };
const KW_PY = [_][]const u8{ "def", "class", "return", "if", "elif", "else", "for", "while", "import", "from", "as", "with", "try", "except", "finally", "raise", "pass", "break", "continue", "in", "is", "not", "and", "or", "lambda", "yield", "async", "await", "global", "nonlocal", "del", "assert", "print", "self", "cls", "match", "case" };
const TY_PY = [_][]const u8{ "int", "str", "float", "bool", "list", "dict", "tuple", "set", "bytes", "object", "type" };
const KW_CISH = [_][]const u8{ "int", "char", "short", "long", "unsigned", "signed", "float", "double", "void", "struct", "union", "enum", "typedef", "static", "const", "volatile", "extern", "register", "return", "if", "else", "for", "while", "do", "switch", "case", "default", "goto", "sizeof", "fn", "let", "mut", "pub", "impl", "trait", "use", "mod", "match", "func", "package", "import", "type", "interface", "map", "chan", "go", "defer", "class", "public", "private", "protected", "new", "this", "namespace", "template", "using", "auto" };
const KW_SH = [_][]const u8{ "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "function", "in", "return", "export", "local", "readonly", "echo", "cd", "set", "unset", "source", "alias" };
const HL_LITERALS = [_][]const u8{ "true", "false", "null", "undefined", "None", "True", "False", "NaN", "nil" };

fn hlInList(word: []const u8, list: []const []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

fn hlKeywords(lang: HlLang) []const []const u8 {
    return switch (lang) {
        .zig => &KW_ZIG,
        .web => &KW_WEB,
        .python => &KW_PY,
        .cish => &KW_CISH,
        .shell => &KW_SH,
        else => &[_][]const u8{},
    };
}
fn hlTypes(lang: HlLang) []const []const u8 {
    return switch (lang) {
        .zig => &TY_ZIG,
        .web => &TY_WEB,
        .python => &TY_PY,
        else => &[_][]const u8{},
    };
}

fn hlLangFor(path: []const u8) HlLang {
    var dot: usize = path.len;
    var k: usize = path.len;
    while (k > 0) : (k -= 1) {
        const ch = path[k - 1];
        if (ch == '.') {
            dot = k;
            break;
        }
        if (ch == '/' or ch == '\\') break;
    }
    if (dot >= path.len) return .generic;
    const ext = path[dot..];
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(ext, "zig")) return .zig;
    if (eq(ext, "ts") or eq(ext, "tsx") or eq(ext, "js") or eq(ext, "jsx") or eq(ext, "mjs") or eq(ext, "cjs")) return .web;
    if (eq(ext, "py")) return .python;
    if (eq(ext, "json")) return .json;
    if (eq(ext, "css") or eq(ext, "scss")) return .css;
    if (eq(ext, "sh") or eq(ext, "bash") or eq(ext, "ps1")) return .shell;
    if (eq(ext, "c") or eq(ext, "h") or eq(ext, "cpp") or eq(ext, "cc") or eq(ext, "hpp") or eq(ext, "rs") or eq(ext, "go") or eq(ext, "java")) return .cish;
    return .generic;
}

fn hlIdentByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$';
}
fn hlIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
}

fn hlWordClass(lang: HlLang, word: []const u8, line: []const u8, after: usize) u8 {
    if (hlInList(word, &HL_LITERALS)) return HL_NUM;
    if (hlInList(word, hlKeywords(lang))) return HL_KW;
    if (hlInList(word, hlTypes(lang))) return HL_TYPE;
    if (word.len > 0 and word[0] >= 'A' and word[0] <= 'Z') return HL_TYPE; // Capitalized → type / constructor
    var k = after;
    while (k < line.len and (line[k] == ' ' or line[k] == '\t')) : (k += 1) {}
    if (k < line.len and line[k] == '(') return HL_FUNC; // call / definition
    return HL_DEF;
}

var hl_col: [8192]u8 = undefined; // per-line color-index scratch (bytes beyond this render uncolored)

/// Classify one line into hl_col[0..min(len, cap)] and advance the cross-line HlState. Returns the count
/// of classified bytes.
fn hlClassify(lang: HlLang, line: []const u8, st: *HlState) usize {
    const n = @min(line.len, hl_col.len);
    @memset(hl_col[0..n], HL_DEF);
    var i: usize = 0;
    if (st.in_str) { // continue a multiline string opened on a previous line
        while (i < n) {
            hl_col[i] = HL_STR;
            if (st.str_triple) {
                if (i + 2 < n and line[i] == st.str_delim and line[i + 1] == st.str_delim and line[i + 2] == st.str_delim) {
                    hl_col[i + 1] = HL_STR;
                    hl_col[i + 2] = HL_STR;
                    i += 3;
                    st.in_str = false;
                    break;
                }
            } else {
                if (line[i] == '\\' and i + 1 < n) {
                    hl_col[i + 1] = HL_STR;
                    i += 2;
                    continue;
                }
                if (line[i] == st.str_delim) {
                    i += 1;
                    st.in_str = false;
                    break;
                }
            }
            i += 1;
        }
        if (st.in_str) return n;
    }
    if (st.in_block) { // continue an unclosed block comment
        while (i < n) {
            hl_col[i] = HL_COMMENT;
            if (i + 1 < n and line[i] == '*' and line[i + 1] == '/') {
                hl_col[i + 1] = HL_COMMENT;
                i += 2;
                st.in_block = false;
                break;
            }
            i += 1;
        }
        if (st.in_block) return n;
    }
    const slashc = lang == .zig or lang == .web or lang == .cish;
    const hashc = lang == .python or lang == .shell or lang == .generic;
    while (i < n) {
        const c = line[i];
        if ((slashc and c == '/' and i + 1 < n and line[i + 1] == '/') or (hashc and c == '#')) { // line comment
            while (i < n) : (i += 1) hl_col[i] = HL_COMMENT;
            break;
        }
        if ((slashc or lang == .css) and c == '/' and i + 1 < n and line[i + 1] == '*') { // block comment
            hl_col[i] = HL_COMMENT;
            hl_col[i + 1] = HL_COMMENT;
            var j = i + 2;
            var closed = false;
            while (j < n) {
                hl_col[j] = HL_COMMENT;
                if (j + 1 < n and line[j] == '*' and line[j + 1] == '/') {
                    hl_col[j + 1] = HL_COMMENT;
                    j += 2;
                    closed = true;
                    break;
                }
                j += 1;
            }
            if (!closed) st.in_block = true;
            i = j;
            continue;
        }
        if (c == '"' or c == '\'' or c == '`') { // strings
            if (lang == .python and (c == '"' or c == '\'') and i + 2 < n and line[i + 1] == c and line[i + 2] == c) { // triple-quote
                hl_col[i] = HL_STR;
                hl_col[i + 1] = HL_STR;
                hl_col[i + 2] = HL_STR;
                var j = i + 3;
                var closed = false;
                while (j < n) {
                    hl_col[j] = HL_STR;
                    if (j + 2 < n and line[j] == c and line[j + 1] == c and line[j + 2] == c) {
                        hl_col[j + 1] = HL_STR;
                        hl_col[j + 2] = HL_STR;
                        j += 3;
                        closed = true;
                        break;
                    }
                    j += 1;
                }
                if (!closed) {
                    st.in_str = true;
                    st.str_delim = c;
                    st.str_triple = true;
                }
                i = j;
                continue;
            }
            hl_col[i] = HL_STR;
            var j = i + 1;
            var closed = false;
            while (j < n) {
                hl_col[j] = HL_STR;
                if (line[j] == '\\' and j + 1 < n) {
                    hl_col[j + 1] = HL_STR;
                    j += 2;
                    continue;
                }
                if (line[j] == c) {
                    j += 1;
                    closed = true;
                    break;
                }
                j += 1;
            }
            if (!closed and c == '`') {
                st.in_str = true;
                st.str_delim = '`';
                st.str_triple = false;
            }
            i = j;
            continue;
        }
        if (c >= '0' and c <= '9' and (i == 0 or !hlIdentByte(line[i - 1]))) { // number
            var j = i;
            while (j < n) : (j += 1) {
                const d = line[j];
                const exp_sign = (d == '+' or d == '-') and j > i and (line[j - 1] == 'e' or line[j - 1] == 'E');
                if (!(hlIdentByte(d) or d == '.' or exp_sign)) break;
                hl_col[j] = HL_NUM;
            }
            i = j;
            continue;
        }
        if (lang == .css and c == '#') { // css hex color
            var j = i;
            while (j < n and (hlIdentByte(line[j]) or line[j] == '#')) : (j += 1) hl_col[j] = HL_NUM;
            i = j;
            continue;
        }
        if (hlIdentStart(c)) { // identifier / keyword / type / function
            var j = i + 1;
            while (j < n and hlIdentByte(line[j])) : (j += 1) {}
            const cls = hlWordClass(lang, line[i..j], line, j);
            @memset(hl_col[i..j], cls);
            i = j;
            continue;
        }
        i += 1;
    }
    return n;
}

/// Draw one code line syntax-colored at (base_x, y): coalesce equal-color runs, position each by column so
/// horizontal panning is a base_x shift. The caller's scissor clips off-viewport pixels. `st` threads
/// cross-line state; a run longer than the fold buffer is drawn in column-aligned chunks.
fn drawCodeLine(line: []const u8, base_x: f32, y: f32, size: i32, charw: f32, lang: HlLang, st: *HlState) void {
    const n = hlClassify(lang, line, st);
    var buf: [512]u8 = undefined;
    var i: usize = 0;
    while (i < n) {
        const col = hl_col[i];
        var j = i + 1;
        while (j < n and hl_col[j] == col) : (j += 1) {}
        var s = i;
        while (s < j) {
            const e = @min(j, s + 400);
            const rn = t.foldAscii(buf[0 .. buf.len - 1], line[s..e]);
            buf[rn] = 0;
            const rx = base_x + @as(f32, @floatFromInt(s)) * charw;
            t.textMono(buf[0..rn :0], @intFromFloat(rx), @intFromFloat(y), size, hlColor(col));
            s = e;
        }
        i = j;
    }
    if (line.len > n) { // pathologically long line: draw the uncolored tail
        var s = n;
        while (s < line.len) {
            const e = @min(line.len, s + 400);
            const rn = t.foldAscii(buf[0 .. buf.len - 1], line[s..e]);
            buf[rn] = 0;
            const rx = base_x + @as(f32, @floatFromInt(s)) * charw;
            t.textMono(buf[0..rn :0], @intFromFloat(rx), @intFromFloat(y), size, t.fg_dim);
            s = e;
        }
    }
}

fn drawChatFiles(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.bg_dark, t.border);
    const hdr_h: f32 = 30;
    t.text(t.z("files built in this chat", .{}), @intFromFloat(r.x + 12), @intFromFloat(r.y + 9), 13, t.comment);
    const of_label = t.z("Open folder", .{});
    const ofw = t.btnW(of_label, t.BTN_SM);
    if (t.button(.{ .x = r.x + r.width - ofw - 6, .y = r.y + 3, .width = ofw, .height = t.BTN_SM }, of_label, t.blue, true)) {
        store.pushChatCmd(store_mod.mkChatCmd(.chat_open_folder, "", ""));
    }
    const body = t.Rect{ .x = r.x, .y = r.y + hdr_h, .width = r.width, .height = r.height - hdr_h };
    const list_w: f32 = @min(280, body.width * 0.38);
    t.fillRect(@intFromFloat(body.x + list_w), @intFromFloat(body.y + 1), 1, @intFromFloat(body.height - 2), t.border);

    store.lock();
    const nfiles = store.chat_file_count;
    var files: [scan.MAX_FILES]scan.FileRow = undefined;
    @memcpy(files[0..nfiles], store.chat_files[0..nfiles]);
    var selfile: [128]u8 = undefined;
    const sfl = store.chat_sel_file_len;
    @memcpy(selfile[0..sfl], store.chat_sel_file[0..sfl]);
    const cl = store.chat_file_content_len;
    var content: [1 << 14]u8 = undefined;
    @memcpy(content[0..cl], store.chat_file_content[0..cl]);
    const trunc = store.chat_file_content_trunc;
    store.unlock();

    // ---- left: file list (scrollable) ----
    {
        const list_region = t.Rect{ .x = body.x + 1, .y = body.y + 1, .width = list_w - 2, .height = body.height - 2 };
        rl.beginScissorMode(@intFromFloat(list_region.x), @intFromFloat(list_region.y), @intFromFloat(list_region.width), @intFromFloat(list_region.height));
        defer rl.endScissorMode();
        if (nfiles == 0) {
            t.text(t.z("no files built in this chat yet", .{}), @intFromFloat(body.x + 12), @intFromFloat(body.y + 12), 13, t.comment);
        }
        const row_h: f32 = 30;
        const list_content_h: f32 = @as(f32, @floatFromInt(nfiles)) * row_h + 12;
        const list_maxs: f32 = if (list_content_h > list_region.height) list_content_h - list_region.height else 0;
        const lwheel = rl.getMouseWheelMove();
        if (lwheel != 0 and t.hovering(list_region)) ui.chat_file_list_scroll -= lwheel * row_h * 3;
        if (ui.chat_file_list_scroll < 0) ui.chat_file_list_scroll = 0;
        if (ui.chat_file_list_scroll > list_maxs) ui.chat_file_list_scroll = list_maxs;
        var yy: f32 = body.y + 6 - ui.chat_file_list_scroll;
        var i: usize = 0;
        while (i < nfiles) : (i += 1) {
            defer yy += row_h;
            if (yy + row_h < body.y or yy > body.y + body.height) continue; // cull rows outside the view
            const f = &files[i];
            const rr = t.Rect{ .x = body.x + 5, .y = yy, .width = list_w - 10, .height = row_h - 4 };
            const is_sel = std.mem.eql(u8, f.pathStr(), selfile[0..sfl]);
            const hot = t.hovering(rr);
            if (is_sel) t.panel(rr, t.bg_sel) else if (hot) t.panel(rr, t.bg_hl);
            if (hot) t.wantCursor(.pointing_hand);
            t.textClip(f.pathStr(), @intFromFloat(rr.x + 8), @intFromFloat(rr.y + 3), 13, if (is_sel) t.fg else t.fg_dim, @intFromFloat(rr.width - 62));
            t.textMono(fmtSize(f.size), @intFromFloat(rr.x + rr.width - 50), @intFromFloat(rr.y + 4), 11, t.comment);
            if (hot and rl.isMouseButtonPressed(.left)) {
                store.pushChatCmd(store_mod.mkChatCmd(.chat_open_file, "", f.pathStr()));
                ui.chat_file_scroll = 0;
                ui.chat_file_hscroll = 0;
            }
        }
    }

    // ---- right: content ----
    const cx = body.x + list_w + 12;
    const cw = body.width - list_w - 20;
    if (sfl == 0) {
        t.text(t.z("select a file to view its contents", .{}), @intFromFloat(cx), @intFromFloat(body.y + 14), 13, t.comment);
        return;
    }
    t.textClip(selfile[0..sfl], @intFromFloat(cx), @intFromFloat(body.y + 10), 13, t.cyan, @intFromFloat(cw - 170));
    if (trunc) t.text(t.z("(first 16 KB)", .{}), @intFromFloat(cx + cw - 160), @intFromFloat(body.y + 11), 11, t.orange);
    // copy the whole (loaded) file content — hugging the pane's right edge
    if (cl > 0 and copyChip(cx + cw - 44, body.y + 9)) {
        copyToClipboard(content[0..cl]);
        markCopied();
    }
    const view = t.Rect{ .x = cx, .y = body.y + 30, .width = cw, .height = body.height - 40 };
    rl.beginScissorMode(@intFromFloat(view.x), @intFromFloat(view.y), @intFromFloat(view.width), @intFromFloat(view.height));
    defer rl.endScissorMode();
    const line_h: f32 = 17;
    const csz: i32 = 13;
    // exact FRACTIONAL monospace advance (glyph step incl. spacing): the integer measureMono truncates each
    // call by <1px, which compounds into visible drift when multiplied by a column index — so colored runs
    // positioned at col*charw would slide off the text on long lines. measureMonoF keeps it sub-pixel exact.
    const charw: f32 = t.measureMonoF(t.z("MM", .{}), csz) - t.measureMonoF(t.z("M", .{}), csz);
    // one pass: line count + longest line length (drives the horizontal content width)
    var total_lines: usize = 1;
    var max_len: usize = 0;
    {
        var cur: usize = 0;
        for (content[0..cl]) |ch| {
            if (ch == '\n') {
                if (cur > max_len) max_len = cur;
                cur = 0;
                total_lines += 1;
            } else cur += 1;
        }
        if (cur > max_len) max_len = cur;
    }
    const content_w: f32 = @as(f32, @floatFromInt(max_len)) * charw + 4;
    const h_over = content_w > view.width;
    const hbar_h: f32 = if (h_over) 10 else 0;
    const text_h: f32 = view.height - hbar_h;
    const visible: usize = if (text_h > line_h) @intFromFloat(text_h / line_h) else 1; // guard @intFromFloat on a degenerate (short-window) pane
    // scroll input: Shift+wheel pans horizontally, plain wheel scrolls vertically
    const shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(view)) {
        if (shift) ui.chat_file_hscroll -= wheel * charw * 3 else ui.chat_file_scroll -= wheel * 3;
    }
    if (ui.chat_file_scroll < 0) ui.chat_file_scroll = 0;
    const maxs: f32 = if (total_lines > visible) @floatFromInt(total_lines - visible) else 0;
    if (ui.chat_file_scroll > maxs) ui.chat_file_scroll = maxs;
    const hmax: f32 = if (h_over) content_w - view.width + 4 else 0;
    // horizontal scrollbar — click / drag the track to pan (the discoverable control for long lines)
    if (h_over) {
        const track = t.Rect{ .x = view.x, .y = view.y + view.height - 7, .width = view.width - 2, .height = 6 };
        const h_hot = t.hovering(track);
        if (h_hot) t.panel(track, t.withAlpha(t.border, t.SB_IDLE_A));
        const thumb_w = @max(28.0, track.width * (view.width / content_w));
        const travel = track.width - thumb_w;
        if (rl.isMouseButtonPressed(.left) and t.hovering(track)) ui.chat_file_hgrab = true;
        if (!rl.isMouseButtonDown(.left)) ui.chat_file_hgrab = false;
        if (ui.chat_file_hgrab and travel > 0) {
            const rel = std.math.clamp((rl.getMousePosition().x - track.x - thumb_w / 2) / travel, 0.0, 1.0);
            ui.chat_file_hscroll = rel * hmax;
        }
        if (t.hovering(track)) t.wantCursor(.pointing_hand);
        const hx = if (hmax > 0) track.x + (ui.chat_file_hscroll / hmax) * travel else track.x;
        t.panel(.{ .x = hx, .y = track.y, .width = thumb_w, .height = track.height }, t.withAlpha(t.fg_dim, if (h_hot) t.SB_HOT_A else t.SB_IDLE_A));
    }
    if (ui.chat_file_hscroll < 0) ui.chat_file_hscroll = 0;
    if (ui.chat_file_hscroll > hmax) ui.chat_file_hscroll = hmax;
    const skip: usize = @intFromFloat(ui.chat_file_scroll);
    const lang = hlLangFor(selfile[0..sfl]);
    const xoff: f32 = view.x + 2 - ui.chat_file_hscroll;
    var st: HlState = .{};
    var yy: f32 = view.y;
    var it = std.mem.splitScalar(u8, content[0..cl], '\n');
    var ln: usize = 0;
    while (it.next()) |line| : (ln += 1) {
        if (ln < skip) {
            _ = hlClassify(lang, line, &st); // advance cross-line comment/string state without drawing
            continue;
        }
        if (yy > view.y + text_h - line_h) break;
        drawCodeLine(line, xoff, yy, csz, charw, lang, &st);
        yy += line_h;
    }
    if (cl == 0) t.text(t.z("(empty or still being written)", .{}), @intFromFloat(view.x + 2), @intFromFloat(view.y), 12, t.comment);
}

fn kindColor(kind: []const u8) t.Color {
    if (std.mem.eql(u8, kind, "score")) return t.green;
    if (std.mem.eql(u8, kind, "cost")) return t.yellow;
    if (std.mem.eql(u8, kind, "goal") or std.mem.eql(u8, kind, "complete")) return t.magenta;
    if (std.mem.eql(u8, kind, "tick")) return t.blue;
    if (std.mem.eql(u8, kind, "stopped")) return t.red;
    return t.cyan;
}

/// The clipboard's text, or "" when it holds none. raylib answers NULL when the clipboard is empty, holds
/// something that is not text (a screenshot, copied files), or another program has it open; rl.getClipboardText
/// measures that NULL as a string, which is a read of address 0 and the end of the app. It ended it on the
/// Agent Garrett card's paste button (2026-11-13). Every clipboard read in the desk goes through here.
fn clipboardText() [:0]const u8 {
    return clipSpan(rl.cdef.GetClipboardText());
}

/// A C string as a slice, with NULL as "".
fn clipSpan(p: [*c]const u8) [:0]const u8 {
    if (p == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}

test "a clipboard with no text reads as empty, never as a string at address 0" {
    try std.testing.expectEqualStrings("", clipSpan(null));
    try std.testing.expectEqualStrings("gtt_abc", clipSpan("gtt_abc"));
}

fn fieldSet(f: anytype, s: []const u8) void {
    const n = @min(s.len, f.buf.len);
    @memcpy(f.buf[0..n], s[0..n]);
    f.len = n;
    f.cur = n;
    f.sel = null;
}

// -------------------------------------------------------------------------------- hub

fn drawHub(body: t.Rect) void {
    const pad: f32 = t.PAD;
    var y: f32 = body.y + pad;
    const x: f32 = body.x + pad;
    const colw = body.width - pad * 2;
    t.text(t.z("Hub - the fleet console", .{}), @intFromFloat(x), @intFromFloat(y), 20, t.heading());
    y += 38;
    const card = t.Rect{ .x = x, .y = y, .width = colw, .height = 150 };
    t.panelBordered(card, t.bg_dark, t.border);
    t.text(t.z("The running server already aggregates every swarm you own. The `garrett hub`", .{}), @intFromFloat(x + 14), @intFromFloat(y + 14), 13, t.fg_dim);
    t.text(t.z("CLI operates the whole fleet at once, over the same API this dashboard uses:", .{}), @intFromFloat(x + 14), @intFromFloat(y + 34), 13, t.fg_dim);
    t.text(t.z("garrett hub", .{}), @intFromFloat(x + 14), @intFromFloat(y + 62), 13, t.cyan);
    t.text(t.z("roster: fleet summary + every swarm's state", .{}), @intFromFloat(x + 150), @intFromFloat(y + 62), 12, t.comment);
    t.text(t.z("garrett hub all \"...\"", .{}), @intFromFloat(x + 14), @intFromFloat(y + 84), 13, t.cyan);
    t.text(t.z("broadcast a directive to every swarm", .{}), @intFromFloat(x + 150), @intFromFloat(y + 84), 12, t.comment);
    t.text(t.z("garrett hub stopall", .{}), @intFromFloat(x + 14), @intFromFloat(y + 106), 13, t.cyan);
    t.text(t.z("stop the whole fleet", .{}), @intFromFloat(x + 150), @intFromFloat(y + 106), 12, t.comment);
    y += 166;
    const card2 = t.Rect{ .x = x, .y = y, .width = colw, .height = 90 };
    t.panelBordered(card2, t.bg_dark, t.border);
    t.text(t.z("Many servers, one console", .{}), @intFromFloat(x + 14), @intFromFloat(y + 14), 14, t.fg);
    t.text(t.z("Cross-machine aggregation is a planned server endpoint; today the console", .{}), @intFromFloat(x + 14), @intFromFloat(y + 40), 12, t.comment);
    t.text(t.z("operates the local server's fleet. Run `garrett hub help` for the full surface.", .{}), @intFromFloat(x + 14), @intFromFloat(y + 60), 12, t.comment);
}

// -------------------------------------------------------------------------------- settings

// -------------------------------------------------------------------------------- scheduled tasks

/// The Tasks tab: standing instructions the SERVER runs on its own clock — each run lands as a
/// scheduled_* server conversation that the Chat sidebar merges in. Two inner tabs like the Chat pane:
/// the task list and a builder form (which doubles as the EDIT form when a row's "edit" is clicked).
/// Every mutation rides the poller's command ring to the admin-gated /api/v1/sched routes; the poller
/// re-lists every few seconds so the rows track the server.
fn drawScheduled(store: *Store, body: t.Rect) void {
    const pad: f32 = t.PAD;
    const tab_h: f32 = @max(30, t.textH(13) + 12);
    const editing = ui.sc_edit_id_len > 0;
    const tl_tasks = t.z("All tasks", .{});
    const tl_build = if (editing) t.z("Edit task", .{}) else t.z("Build a task", .{});
    var tx: f32 = body.x + pad;
    if (t.tab(.{ .x = tx, .y = body.y + pad, .width = t.tabW(tl_tasks), .height = tab_h }, tl_tasks, ui.sched_inner == .tasks)) ui.sched_inner = .tasks;
    tx += t.tabW(tl_tasks) + 6;
    if (t.tab(.{ .x = tx, .y = body.y + pad, .width = t.tabW(tl_build), .height = tab_h }, tl_build, ui.sched_inner == .build)) ui.sched_inner = .build;
    const r = t.Rect{ .x = pad, .y = body.y + pad + tab_h + 8, .width = body.width - pad * 2, .height = body.height - pad * 2 - tab_h - 8 };
    switch (ui.sched_inner) {
        .tasks => drawSchedTasks(store, r),
        .build => drawSchedBuild(store, r),
    }
}

// Persist only intentional changes. Reposting an unchanged schedule moves a one-off
// relative to the save time, resets failure backoff and can re-enable a completed run.
const SchedTiming = struct {
    kind: usize = 0,
    once_min: i32 = 30,
    every_min: i32 = 30,
    hour: i32 = 9,
    minute: i32 = 0,
    enabled: bool = true,

    fn current() SchedTiming {
        return .{ .kind = ui.sc_kind, .once_min = ui.sc_once_min, .every_min = ui.sc_every_min, .hour = ui.sc_hour, .minute = ui.sc_minute, .enabled = ui.sc_enabled };
    }

    fn append(self: SchedTiming, w: *std.Io.Writer, original: ?SchedTiming, now: i64) !void {
        const changed = original == null or self.kind != original.?.kind;
        if (changed) {
            const kind: []const u8 = switch (self.kind) {
                1 => "every",
                2 => "daily",
                else => "once",
            };
            try w.print(",\"kind\":\"{s}\"", .{kind});
        }
        switch (self.kind) {
            1 => if (changed or self.every_min != original.?.every_min) {
                try w.print(",\"every_min\":{d}", .{self.every_min});
            },
            2 => if (changed or self.hour != original.?.hour or self.minute != original.?.minute) {
                try w.print(",\"hm\":\"{d:0>2}:{d:0>2}\"", .{ @as(u8, @intCast(self.hour)), @as(u8, @intCast(self.minute)) });
            },
            else => if (changed or self.once_min != original.?.once_min) {
                try w.print(",\"at\":{d}", .{now + @as(i64, self.once_min) * 60});
            },
        }
        if (original == null or self.enabled != original.?.enabled)
            try w.print(",\"enabled\":{s}", .{boolStr(self.enabled)});
    }
};

test "editing task content leaves the exact due time, backoff and latest pause state alone" {
    var buf: [200]u8 = undefined;
    for ([_]usize{ 0, 1, 2 }) |kind| {
        const timing = SchedTiming{ .kind = kind, .every_min = 10080, .enabled = false };
        var w = std.Io.Writer.fixed(&buf);
        try timing.append(&w, timing, 3600);
        try std.testing.expectEqualStrings("", w.buffered());
        var resumed = timing;
        resumed.enabled = true;
        try resumed.append(&w, timing, 3600);
        try std.testing.expectEqualStrings(",\"enabled\":true", w.buffered());
    }
    var w = std.Io.Writer.fixed(&buf);
    const once = SchedTiming{};
    try once.append(&w, null, 3600);
    try std.testing.expectEqualStrings(",\"kind\":\"once\",\"at\":5400,\"enabled\":true", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    const weekly = SchedTiming{ .kind = 1, .every_min = 10080 };
    try weekly.append(&w, once, 3600);
    try std.testing.expectEqualStrings(",\"kind\":\"every\",\"every_min\":10080", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    const daily = SchedTiming{ .kind = 2, .hour = 7, .minute = 5 };
    try daily.append(&w, weekly, 3600);
    try std.testing.expectEqualStrings(",\"kind\":\"daily\",\"hm\":\"07:05\"", w.buffered());
}

/// Reset the builder form to a blank CREATE (clears any half-open edit): fields, provider override, and
/// the edit id all drop so the next submit mints a new task instead of overwriting the one last edited.
fn schedResetForm() void {
    ui.sc_name.clear();
    ui.sc_prompt.clear();
    ui.sc_details.clear();
    ui.sc_base.clear();
    ui.sc_model.clear();
    ui.sc_key.clear();
    ui.sc_kind = 0;
    ui.sc_once_min = 30;
    ui.sc_every_min = 30;
    ui.sc_hour = 9;
    ui.sc_minute = 0;
    ui.sc_enabled = true;
    ui.sc_edit_id_len = 0;
}

/// Enter EDIT mode for the task with this id: prefill every builder field from the store's full-fidelity
/// row (prompt/details round-trip verbatim — that is why SchedRow carries them uncut) and flip to the
/// builder tab. The key field stays BLANK: the server never echoes a stored api_key, and a blank key on
/// save means "keep what's stored".
fn schedBeginEdit(store: *Store, id: []const u8) void {
    store.lock();
    defer store.unlock();
    for (store.sched_rows[0..store.sched_count]) |*row| {
        if (!std.mem.eql(u8, row.idStr(), id)) continue;
        schedResetForm();
        setField(&ui.sc_name, row.nameStr());
        setField(&ui.sc_prompt, row.promptStr());
        setField(&ui.sc_details, row.detailsStr());
        setField(&ui.sc_base, row.baseUrlStr());
        setField(&ui.sc_model, row.modelStr());
        ui.sc_key.clear(); // never echoed; blank = keep stored
        ui.sc_kind = @min(row.kind, 2);
        ui.sc_enabled = row.enabled;
        if (row.every_min > 0) ui.sc_every_min = @intCast(@min(row.every_min, 527040));
        if (parseHmUi(row.hmStr())) |hm| {
            ui.sc_hour = hm[0];
            ui.sc_minute = hm[1];
        }
        // This is the starting value for a reschedule, never a replacement for the stored timestamp.
        if (row.kind == 0 and row.at > store.last_refresh_s and store.last_refresh_s > 0) {
            ui.sc_once_min = @intCast(std.math.clamp(@divTrunc(row.at - store.last_refresh_s, 60), 1, 527040));
        }
        ui.sc_original = SchedTiming.current();
        const n = @min(id.len, ui.sc_edit_id.len);
        @memcpy(ui.sc_edit_id[0..n], id[0..n]);
        ui.sc_edit_id_len = @intCast(n);
        ui.sched_inner = .build;
        return;
    }
}

/// Lenient "HH:MM" → {hour, minute} for prefilling the daily steppers (UI twin of the server's parseHm).
fn parseHmUi(hm: []const u8) ?[2]i32 {
    const colon = std.mem.indexOfScalar(u8, hm, ':') orelse return null;
    const h = std.fmt.parseInt(i32, hm[0..colon], 10) catch return null;
    const m = std.fmt.parseInt(i32, hm[colon + 1 ..], 10) catch return null;
    if (h < 0 or h > 23 or m < 0 or m > 59) return null;
    return .{ h, m };
}

/// "every 30m" / "daily 09:00" / "once Jul 15 13:40" — one row's human schedule summary, composed at
/// draw time from the raw fields so it can never go stale against the clock. anytype: the list rows
/// draw from the slim SchedRowView, but any struct with the raw schedule fields works.
fn schedSummary(row: anytype, buf: []u8) []const u8 {
    switch (row.kind) {
        1 => {
            if (row.every_min >= 60 and row.every_min % 60 == 0) return std.fmt.bufPrint(buf, "every {d}h", .{row.every_min / 60}) catch "every ?";
            return std.fmt.bufPrint(buf, "every {d}m", .{row.every_min}) catch "every ?";
        },
        2 => return std.fmt.bufPrint(buf, "daily {s}", .{row.hmStr()}) catch "daily ?",
        else => {
            if (row.at <= 0) return "once";
            const mons = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
            const es = std.time.epoch.EpochSeconds{ .secs = @intCast(row.at) };
            const monday = es.getEpochDay().calculateYearDay().calculateMonthDay(); // (md shadows the mdutil import)
            const ds = es.getDaySeconds();
            return std.fmt.bufPrint(buf, "once {s} {d} {d:0>2}:{d:0>2} UTC", .{ mons[monday.month.numeric() - 1], monday.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour() }) catch "once";
        },
    }
}

/// "due in 12m" / "due in 3h 20m" / "overdue" — countdown against the poller's epoch clock (the UI
/// thread's only wall clock; raylib time is app-relative). Empty when the server gave no next_due.
fn schedDue(next_due: i64, now: i64, buf: []u8) []const u8 {
    if (next_due <= 0 or now <= 0) return "";
    const d = next_due - now;
    if (d <= 0) return "overdue";
    const mins = @divTrunc(d + 59, 60); // round up: "due in 1m" until it actually fires, never "0m"
    if (mins >= 60 * 24) return std.fmt.bufPrint(buf, "due in {d}d {d}h", .{ @divTrunc(mins, 60 * 24), @mod(@divTrunc(mins, 60), 24) }) catch "";
    if (mins >= 60) return std.fmt.bufPrint(buf, "due in {d}h {d}m", .{ @divTrunc(mins, 60), @mod(mins, 60) }) catch "";
    return std.fmt.bufPrint(buf, "due in {d}m", .{mins}) catch "";
}

/// The chat sidebar's Tasks inner tab: a COMPACT task list (name over due + runs). Row click opens the
/// task's newest run conversation right here in Chat; the small "run" fires it now (the poller then auto-opens
/// the minted conv). The Tasks TOP tab remains the full manager (builder form, edit, toggle, delete).
fn drawChatsSchedList(store: *Store, r: t.Rect) void {
    store.lock();
    var rows: [store_mod.MAX_SCHED]store_mod.SchedRowView = undefined;
    const n = store.sched_count;
    for (store.sched_rows[0..n], 0..) |*full, i| rows[i] = store_mod.SchedRowView.of(full);
    const online = store.server_online;
    const now = store.last_refresh_s;
    store.unlock();
    const list = t.Rect{ .x = r.x + 1, .y = r.y + 38, .width = r.width - 2, .height = r.height - 42 };
    if (n == 0) {
        _ = helpPara("No tasks yet. Ask Agent Garrett to schedule one.", r.x + t.PAD_IN, list.y + 6, @max(40, r.width - t.PAD_IN * 2));
        return;
    }
    const row_h: f32 = 42;
    const total: f32 = @as(f32, @floatFromInt(n)) * row_h;
    const max_scroll = if (total > list.height) total - list.height else 0;
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(list)) ui.sched_scroll -= wheel * row_h;
    if (ui.sched_scroll < 0) ui.sched_scroll = 0;
    if (ui.sched_scroll > max_scroll) ui.sched_scroll = max_scroll;
    rl.beginScissorMode(@intFromFloat(list.x), @intFromFloat(list.y), @intFromFloat(list.width), @intFromFloat(list.height));
    defer rl.endScissorMode();
    var yy: f32 = list.y + 4 - ui.sched_scroll;
    for (rows[0..n]) |*row| {
        if (yy + row_h < list.y or yy > list.y + list.height) {
            yy += row_h;
            continue;
        }
        const rr = t.Rect{ .x = r.x + 5, .y = yy, .width = r.width - 10, .height = row_h - 6 };
        // Same reason as the conv rows: a clipped row's hit rect reaches under the profile card.
        const hot = t.hovering(rr) and t.hovering(list);
        if (hot) t.panel(rr, t.bg_hl);
        t.textClip(row.nameStr(), @intFromFloat(rr.x + 8), @intFromFloat(rr.y + 5), 13, if (row.enabled) t.fg else t.fg_dim, @intFromFloat(rr.width - 52));
        var dueb: [48]u8 = undefined;
        var sub: [96]u8 = undefined;
        const due = if (row.enabled) schedDue(row.next_due, now, &dueb) else "paused";
        const line = std.fmt.bufPrint(&sub, "{s} - {d} runs", .{ due, row.runs }) catch "";
        if (line.len > 0) t.textClip(line, @intFromFloat(rr.x + 8), @intFromFloat(rr.y + 22), 11, t.comment, @intFromFloat(rr.width - 52));
        const runb = t.Rect{ .x = rr.x + rr.width - 40, .y = rr.y + (rr.height - 22) / 2, .width = 36, .height = 22 };
        const run_hot = t.hovering(runb);
        // The chip exists only while fully inside the viewport: a clipped edge row's chip is
        // invisible (scissored) yet clickable — through the profile card below, or the tab strip above.
        const run_in = runb.y >= list.y and runb.y + runb.height <= list.y + list.height;
        if (run_in and t.buttonGhost(runb, t.z("run", .{}), t.blue, online)) store.pushCmd(store_mod.mkCmd(.sched_run, row.idStr(), ""));
        if (hot and !run_hot) t.wantCursor(.pointing_hand);
        if (hot and !run_hot and rl.isMouseButtonPressed(.left)) {
            if (row.last_conv_len > 0) {
                store.pushChatCmd(store_mod.mkChatCmd(.select_conv, row.lastConvStr(), ""));
                ui.chats_inner = .chats; // jump back to the conversations list with the run selected
            } else {
                store.pushNotif("No runs yet", "press run to fire it now", 2);
            }
        }
        yy += row_h;
    }
}

/// The full task manager list: one row per task with its enabled toggle, schedule summary + countdown,
/// run count, the newest run's conversation (click → open it in Chat), "edit", "run now", and a hover ✕
/// delete (the conv-row pattern: fire the command, the next list refresh drops the row).
fn drawSchedTasks(store: *Store, r: t.Rect) void {
    t.panelBordered(r, t.bg_dark, t.border);
    store.lock();
    var rows: [store_mod.MAX_SCHED]store_mod.SchedRowView = undefined;
    const n = store.sched_count;
    for (store.sched_rows[0..n], 0..) |*full, i| rows[i] = store_mod.SchedRowView.of(full);
    const seen = store.sched_seen;
    const denied = store.sched_denied;
    const online = store.server_online;
    const now = store.last_refresh_s;
    store.unlock();

    if (n == 0) {
        const msg = if (denied)
            t.z("admin token required - connect the admin key in Settings", .{})
        else if (!online)
            t.z("server offline - start it to see tasks", .{})
        else if (!seen)
            t.z("fetching tasks...", .{})
        else
            t.z("no tasks yet - use Build a task", .{});
        t.text(msg, @intFromFloat(r.x + t.PAD_IN + 2), @intFromFloat(r.y + t.PAD_IN + 2), 13, t.comment);
        return;
    }

    const row_h: f32 = 58;
    const list = t.Rect{ .x = r.x + 1, .y = r.y + 1, .width = r.width - 2, .height = r.height - 2 };
    const total: f32 = @as(f32, @floatFromInt(n)) * row_h + 12;
    const max_scroll = if (total > list.height) total - list.height else 0;
    const wheel = rl.getMouseWheelMove();
    if (wheel != 0 and t.hovering(list)) ui.sched_scroll -= wheel * row_h;
    if (ui.sched_scroll < 0) ui.sched_scroll = 0;
    if (ui.sched_scroll > max_scroll) ui.sched_scroll = max_scroll;
    rl.beginScissorMode(@intFromFloat(list.x), @intFromFloat(list.y), @intFromFloat(list.width), @intFromFloat(list.height));
    defer rl.endScissorMode();
    var yy: f32 = r.y + 6 - ui.sched_scroll;
    for (rows[0..n]) |*row| {
        // cull rows outside the view but keep advancing yy so offsets stay stable (the conv-list pattern)
        if (yy + row_h < list.y or yy > list.y + list.height) {
            yy += row_h;
            continue;
        }
        const rr = t.Rect{ .x = r.x + 6, .y = yy, .width = r.width - 12, .height = row_h - 6 };
        const hot = t.hovering(rr);
        if (hot) t.panel(rr, t.bg_hl);
        // enabled toggle (label-less checkbox): posts the DESIRED state; the ~1s re-list confirms it
        if (t.checkbox(.{ .x = rr.x + 10, .y = rr.y, .width = 18, .height = rr.height }, t.z("", .{}), row.enabled))
            store.pushCmd(store_mod.mkCmd(.sched_toggle, row.idStr(), if (row.enabled) "0" else "1"));
        // name (bold-ish 14) over the schedule summary + countdown + runs subtitle
        const name_w: f32 = @max(60, rr.width - 340);
        t.textClip(row.nameStr(), @intFromFloat(rr.x + 44), @intFromFloat(rr.y + 8), 14, if (row.enabled) t.fg else t.fg_dim, @intFromFloat(name_w));
        var sumb: [48]u8 = undefined;
        var dueb: [48]u8 = undefined;
        var sub: [200]u8 = undefined;
        const due = if (row.enabled) schedDue(row.next_due, now, &dueb) else "paused";
        const line = std.fmt.bufPrint(&sub, "{s}{s}{s}  -  {d} runs{s}", .{
            schedSummary(row, &sumb), if (due.len > 0) "  -  " else "", due, row.runs, if (row.prompt_len > 0) "  -  " else "",
        }) catch "";
        var lw: f32 = 0;
        if (line.len > 0) {
            t.textClip(line, @intFromFloat(rr.x + 44), @intFromFloat(rr.y + 29), 12, if (due.len > 0 and due[0] == 'o') t.orange else t.comment, @intFromFloat(name_w));
            lw = @floatFromInt(t.measure(t.zs(line), 12));
        }
        // the prompt preview trails the subtitle in the quietest color (the row's tooltip-substitute)
        if (row.prompt_len > 0 and lw + 30 < name_w) {
            t.textClip(row.promptStr(), @intFromFloat(rr.x + 44 + lw), @intFromFloat(rr.y + 29), 12, t.withAlpha(t.comment, 170), @intFromFloat(name_w - lw));
        }
        // ✕ delete (right edge, on row hover — the conv-row pattern)
        const xb = t.Rect{ .x = rr.x + rr.width - 30, .y = rr.y + (rr.height - 24) / 2, .width = 24, .height = 24 };
        if (hot and t.buttonGhost(xb, t.z("x", .{}), t.red, true)) {
            store.pushCmd(store_mod.mkCmd(.sched_delete, row.idStr(), ""));
        }
        // run now (always visible — it's the row's primary affordance)
        const run_label = t.z("run now", .{});
        const run_w = t.btnW(run_label, 24);
        const runb = t.Rect{ .x = rr.x + rr.width - 38 - run_w, .y = rr.y + (rr.height - 24) / 2, .width = run_w, .height = 24 };
        if (t.buttonGhost(runb, run_label, t.blue, online)) {
            store.pushCmd(store_mod.mkCmd(.sched_run, row.idStr(), ""));
        }
        // edit — opens the builder prefilled with this task (prompt, schedule, provider, recent runs)
        const edit_label = t.z("edit", .{});
        const edit_w = t.btnW(edit_label, 24);
        const editb = t.Rect{ .x = runb.x - 8 - edit_w, .y = rr.y + (rr.height - 24) / 2, .width = edit_w, .height = 24 };
        if (t.buttonGhost(editb, edit_label, t.cyan, true)) {
            schedBeginEdit(store, row.idStr());
        }
        // the newest run's conversation — click to open it in Chat (a server-side conv mirrors on select)
        var conv_label_hot = false;
        if (row.last_conv_len > 0) {
            const cw: f32 = @min(170, @max(0, editb.x - (rr.x + 44 + name_w) - 12));
            if (cw > 40) {
                const cr = t.Rect{ .x = editb.x - cw - 8, .y = rr.y + (rr.height - 14) / 2, .width = cw, .height = 16 };
                conv_label_hot = t.hovering(cr);
                t.textClip(row.lastConvStr(), @intFromFloat(cr.x), @intFromFloat(cr.y), 12, if (conv_label_hot) t.fg else t.cyan, @intFromFloat(cw));
                if (conv_label_hot) t.wantCursor(.pointing_hand);
                if (conv_label_hot and rl.isMouseButtonPressed(.left)) {
                    store.pushChatCmd(store_mod.mkChatCmd(.select_conv, row.lastConvStr(), ""));
                    setTab(.chat);
                }
            }
        }
        // ROW CLICK → the same jump: the whole row is the natural target (the tiny label alone was missed).
        // Excludes the row's own controls (checkbox / edit / run now / delete / conv label) so their clicks stay theirs.
        const cb_r = t.Rect{ .x = rr.x + 10, .y = rr.y, .width = 18, .height = rr.height };
        const row_hot = hot and !t.hovering(cb_r) and !t.hovering(runb) and !t.hovering(editb) and !t.hovering(xb) and !conv_label_hot;
        if (row_hot and row.last_conv_len > 0) t.wantCursor(.pointing_hand);
        if (row_hot and rl.isMouseButtonPressed(.left)) {
            if (row.last_conv_len > 0) {
                store.pushChatCmd(store_mod.mkChatCmd(.select_conv, row.lastConvStr(), ""));
                setTab(.chat);
            } else {
                store.pushNotif("No runs yet", "this task hasn't produced a chat - press run now", 2);
            }
        }
        yy += row_h;
    }
}

/// The builder form: name + prompt + key details, a click-to-cycle schedule kind with its kind-specific
/// steppers, a per-task PROVIDER OVERRIDE (base URL / model / key), and the create-or-save action. The
/// same form serves CREATE and EDIT (sc_edit_id set → editing); in edit mode a RECENT RUNS panel sits
/// beside the form so a task's last few conversations are one click from the thing that minted them.
fn drawSchedBuild(store: *Store, r: t.Rect) void {
    // While the MODEL dropdown is open, block the form's fields/buttons from eating a click meant for the
    // option list drawn over them (flushSchedDropdown clears this before drawing the list). Mirrors the
    // Settings/Deploy dropdown-overlay guard.
    t.setBlockClicks(ui.open_dd != .none);
    defer t.setBlockClicks(false);
    const x = r.x;
    var y = r.y;
    const editing = ui.sc_edit_id_len > 0;
    // in edit mode reserve a right-hand column for the recent-runs panel when the window allows it
    const runs_w: f32 = 280;
    const want_runs = editing and r.width >= 560 + runs_w;
    const colw = @min(if (want_runs) r.width - runs_w - 24 else r.width, 760);
    const fh: f32 = t.formRowH(); // one field row: 14px label + 34px input
    const area_h: f32 = 88; // a 4-row textArea (8px pad + 4×18px lines + 8px pad)
    const gap: f32 = t.GAP;

    if (editing) {
        var eb: [96]u8 = undefined;
        const el = std.fmt.bufPrint(&eb, "editing: {s}", .{ui.sc_edit_id[0..ui.sc_edit_id_len]}) catch "editing";
        t.text(t.zs(el), @intFromFloat(x), @intFromFloat(y), 12, t.cyan);
        y += 20;
    }

    flabel(x, y, "NAME");
    textField(.{ .x = x, .y = y + t.labelH(), .width = colw, .height = t.FIELD_H }, &ui.sc_name, ui.focus == .sc_name, "what to call this task", .sc_name);
    y += fh + gap;

    flabel(x, y, "PROMPT (the message Agent Garrett receives on every run)");
    textArea(.{ .x = x, .y = y + t.labelH(), .width = colw, .height = area_h }, &ui.sc_prompt, ui.focus == .sc_prompt, "e.g. check the overnight build logs and summarize any failures", .sc_prompt, 0);
    y += 14 + area_h + gap;

    flabel(x, y, "KEY DETAILS / DATA (context every run should carry)");
    textArea(.{ .x = x, .y = y + t.labelH(), .width = colw, .height = area_h }, &ui.sc_details, ui.focus == .sc_details, "paths, hosts, formats, constraints - anything the run needs to know", .sc_details, 0);
    y += 14 + area_h + gap;

    // schedule kind: click-to-cycle (three options — a floating dropdown would be overkill), with the
    // kind's own knobs beside it. once = fire at submit+N; every = repeat on an interval; daily = HH:MM.
    const half = (colw - gap) / 2;
    const kinds = [_][:0]const u8{ t.z("once", .{}), t.z("every N min", .{}), t.z("daily at", .{}) };
    const kd = t.cycle(.{ .x = x, .y = y, .width = half, .height = fh }, t.z("SCHEDULE", .{}), kinds[ui.sc_kind], false);
    if (kd != 0) ui.sc_kind = wrap(ui.sc_kind, kd, kinds.len);
    switch (ui.sc_kind) {
        1 => ui.sc_every_min = t.stepper(.{ .x = x + half + gap, .y = y, .width = half, .height = fh }, t.z("EVERY (minutes)", .{}), ui.sc_every_min, 1, 527040),
        2 => {
            const q = (half - gap) / 2;
            ui.sc_hour = t.stepper(.{ .x = x + half + gap, .y = y, .width = q, .height = fh }, t.z("HOUR (24h)", .{}), ui.sc_hour, 0, 23);
            ui.sc_minute = t.stepper(.{ .x = x + half + gap + q + gap, .y = y, .width = q, .height = fh }, t.z("MINUTE", .{}), ui.sc_minute, 0, 59);
        },
        else => {
            const keep = editing and ui.sc_original.kind == 0 and ui.sc_once_min == ui.sc_original.once_min;
            ui.sc_once_min = t.stepper(.{ .x = x + half + gap, .y = y, .width = half, .height = fh }, if (keep) "KEEP TIME (+/- TO CHANGE)" else "RUN IN (minutes)", ui.sc_once_min, 1, 527040);
        },
    }
    y += fh + gap;

    // A hosted task runs on the account's routing table. In private mode it can have a provider of its own; a field left
    // blank falls back to the chat's (submitSched), and a blank key on an edit keeps the stored one.
    if (privateMode(store)) {
        flabel(x, y, "MODEL OVERRIDE (this task can run on its own provider)");
        textField(.{ .x = x, .y = y + t.labelH(), .width = half, .height = t.FIELD_H }, &ui.sc_base, ui.focus == .sc_base, "base URL - blank = your chat provider's", .sc_base);
        selector(.{ .x = x + half + gap, .y = y, .width = half, .height = fh }, t.z("MODEL", .{}), if (ui.sc_model.len > 0) ui.sc_model.str() else "blank = your chat model", .sched_model);
        y += fh + 4;
        textField(.{ .x = x, .y = y + t.labelH(), .width = colw, .height = t.FIELD_H }, &ui.sc_key, ui.focus == .sc_key, if (editing) "API key - blank = keep the stored key" else "API key - blank = your chat provider's", .sc_key);
        y += fh + gap;
    } else y = hostedModelField(store, x, y, half) + gap;

    if (t.checkbox(.{ .x = x, .y = y, .width = 200, .height = 30 }, t.z("enabled", .{}), ui.sc_enabled)) ui.sc_enabled = !ui.sc_enabled;
    y += 36;

    const online = blk: {
        store.lock();
        defer store.unlock();
        break :blk store.server_online;
    };
    const cb_label = if (editing) t.z("Save changes", .{}) else t.z("Create task", .{});
    const cb = t.Rect{ .x = x, .y = y, .width = @max(160, t.btnW(cb_label, t.BTN_LG)), .height = t.BTN_LG };
    if (t.buttonSolid(cb, cb_label, t.blue, online)) submitSched(store);
    var hx = cb.x + cb.width + 10;
    if (editing) {
        const cancel_label = t.z("Cancel", .{});
        const cancelb = t.Rect{ .x = hx, .y = y, .width = t.btnW(cancel_label, t.BTN_LG), .height = t.BTN_LG };
        if (t.buttonGhost(cancelb, cancel_label, t.comment, true)) {
            schedResetForm();
            ui.sched_inner = .tasks;
        }
        hx = cancelb.x + cancelb.width + 14;
    }
    const hint = if (!online) t.z("server offline - start it first", .{}) else if (editing) t.z("updates the task in place (admin)", .{}) else t.z("ready", .{});
    t.text(hint, @intFromFloat(hx + 4), @intFromFloat(y + (t.BTN_LG - 12) / 2), 12, if (online) t.comment else t.orange);

    if (want_runs) drawSchedRecentRuns(store, .{ .x = x + colw + 24, .y = r.y, .width = runs_w, .height = r.height });

    // draw the open MODEL dropdown LAST so its list sits on top of the fields below it (unblock so options click)
    t.setBlockClicks(false);
    flushSchedDropdown();
}

/// EDIT-mode side panel: the task's recent run conversations (the server keeps the newest five), newest
/// first, each clickable → opens that conversation in Chat. This is the investigation path for "what did
/// this task actually do last night?" — the runs are real chats, so the full transcript is right there.
fn drawSchedRecentRuns(store: *Store, r: t.Rect) void {
    flabel(r.x, r.y, "RECENT RUNS (newest first)");
    // frame-time lookup by the edit id: the poller may refresh recent_convs while the form is open (a
    // run finishing mid-edit), and this stays live where an edit-begin snapshot would go stale.
    var recent: [340]u8 = undefined;
    var recent_len: usize = 0;
    var last: [64]u8 = undefined;
    var last_len: usize = 0;
    {
        store.lock();
        defer store.unlock();
        for (store.sched_rows[0..store.sched_count]) |*row| {
            if (!std.mem.eql(u8, row.idStr(), ui.sc_edit_id[0..ui.sc_edit_id_len])) continue;
            recent_len = @min(row.recent_len, recent.len);
            @memcpy(recent[0..recent_len], row.recent[0..recent_len]);
            last_len = @min(row.last_conv_len, last.len);
            @memcpy(last[0..last_len], row.last_conv[0..last_len]);
            break;
        }
    }
    // tasks from before run history existed have last_conv but an empty recent list — show what we have
    const list = if (recent_len > 0) recent[0..recent_len] else last[0..last_len];
    var y = r.y + 18;
    if (list.len == 0) {
        t.text(t.z("no runs yet - press run now", .{}), @intFromFloat(r.x), @intFromFloat(y), 12, t.comment);
        return;
    }
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |conv| {
        if (conv.len == 0) continue;
        if (y > r.y + r.height - 16) break;
        const cr = t.Rect{ .x = r.x, .y = y, .width = r.width - 4, .height = 16 };
        const hot = t.hovering(cr);
        t.textClip(conv, @intFromFloat(cr.x), @intFromFloat(cr.y), 12, if (hot) t.fg else t.cyan, @intFromFloat(cr.width));
        if (hot) t.wantCursor(.pointing_hand);
        if (hot and rl.isMouseButtonPressed(.left)) {
            store.pushChatCmd(store_mod.mkChatCmd(.select_conv, conv, ""));
            setTab(.chat);
        }
        y += 20;
    }
}

/// Validate + package the builder form and hand it to the poller. The payload rides the store's dedicated
/// slot, NOT Command.text — three 1200-byte fields at worst-case 2x escaping outgrow it. CREATE resolves
/// blank provider fields from the Settings chat provider per-field (all blank = exactly the old snapshot
/// behavior); EDIT sends the form verbatim as a partial update, omitting api_key when blank so the stored
/// key survives an unrelated edit.
fn submitSched(store: *Store) void {
    if (std.mem.trim(u8, ui.sc_name.str(), " \t\r\n").len == 0 or std.mem.trim(u8, ui.sc_prompt.str(), " \t\r\n").len == 0) {
        store.pushNotif("Task incomplete", "give the task a name and a prompt", 2);
        return;
    }
    const editing = ui.sc_edit_id_len > 0;
    var basebuf: [256]u8 = undefined;
    var keybuf: [192]u8 = undefined;
    var modelbuf: [96]u8 = undefined;
    var base: []const u8 = ui.sc_base.str();
    var key: []const u8 = ui.sc_key.str();
    var model: []const u8 = ui.sc_model.str();
    var now: i64 = 0;
    {
        store.lock();
        defer store.unlock();
        const s = &store.settings;
        now = store.last_refresh_s; // the poller's epoch clock — the UI thread's only wall clock
        if (!editing) {
            // CREATE: any blank provider field falls back to the chat provider from Settings, resolved
            // exactly the way the chat thread does — all three blank reproduces the old full snapshot.
            var acct_scratch: [256]u8 = undefined;
            var b: []const u8 = undefined;
            var k: []const u8 = "";
            switch (s.chat_kind) {
                1 => {
                    // resolveBase substitutes the Cloudflare {account} placeholder (no-op for every other provider)
                    b = catalog.resolveBase(&catalog.providers[@min(s.chat_byok, catalog.providers.len - 1)], s.cfAccount(), &acct_scratch);
                    k = s.chatKey();
                },
                2 => {
                    b = s.chatBase();
                    k = s.chatKey();
                },
                else => b = if (s.chat_base_len > 0) s.chatBase() else "http://127.0.0.1:11434/v1",
            }
            if (base.len == 0) {
                const bn = @min(b.len, basebuf.len);
                @memcpy(basebuf[0..bn], b[0..bn]);
                base = basebuf[0..bn];
            }
            if (key.len == 0) {
                const kn = @min(k.len, keybuf.len);
                @memcpy(keybuf[0..kn], k[0..kn]);
                key = keybuf[0..kn];
            }
            if (model.len == 0) {
                var m: []const u8 = s.chatModel();
                if (m.len == 0) m = if (s.chat_kind == 1) catalog.providers[@min(s.chat_byok, catalog.providers.len - 1)].models[0].id else catalog.defaults.local_model;
                const mn = @min(m.len, modelbuf.len);
                @memcpy(modelbuf[0..mn], m[0..mn]);
                model = modelbuf[0..mn];
            }
        }
    }
    if (ui.sc_kind == 0 and now == 0) {
        store.pushNotif("Not ready", "still reading the clock - try again in a second", 2);
        return;
    }

    var b: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    w.writeAll("{\"name\":\"") catch return;
    jesc(&w, ui.sc_name.str());
    w.writeAll("\",\"prompt\":\"") catch return;
    jesc(&w, ui.sc_prompt.str());
    w.writeAll("\",\"details\":\"") catch return;
    jesc(&w, ui.sc_details.str());
    w.writeByte('"') catch return;
    SchedTiming.current().append(&w, if (editing) ui.sc_original else null, now) catch return;
    w.writeAll(",\"base_url\":\"") catch return;
    jesc(&w, base);
    w.writeAll("\",\"model\":\"") catch return;
    jesc(&w, model);
    // EDIT + blank key → OMIT the field entirely: the update route treats "absent" as keep, but an empty
    // STRING as "clear the stored key" — sending "" here would silently strip the task's credentials.
    if (!editing or key.len > 0) {
        w.writeAll("\",\"api_key\":\"") catch return;
        jesc(&w, key);
    }
    w.writeAll("\"}") catch return;
    const body = w.buffered();

    // park the payload + fire the command (the poller consumes and clears the slot)
    {
        store.lock();
        defer store.unlock();
        const bn = @min(body.len, store.sched_create_json.len);
        @memcpy(store.sched_create_json[0..bn], body[0..bn]);
        store.sched_create_len = bn;
    }
    if (editing) {
        store.pushCmd(store_mod.mkCmd(.sched_update, ui.sc_edit_id[0..ui.sc_edit_id_len], ""));
        store.pushNotif("Saving task...", ui.sc_name.str(), 0);
    } else {
        store.pushCmd(store_mod.mkCmd(.sched_create, "", ""));
        store.pushNotif("Scheduling...", ui.sc_name.str(), 0);
    }
    schedResetForm();
    ui.sched_inner = .tasks;
}

/// A Settings SECTION header: a hairline rule + a small-caps label. Returns the y to start the section's body at.
/// Grouping the page into sections (connection / appearance / behavior / model) is what keeps it from reading as
/// one undifferentiated column of controls.
fn settingSection(x: f32, y: f32, colw: f32, title: [:0]const u8) f32 {
    t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(colw), t.border);
    t.text(title, @intFromFloat(x), @intFromFloat(y + 12), 12, t.comment);
    return y + 34;
}

/// A multi-line HELP paragraph for the Settings page: '\n' hard-breaks each sentence onto its own line and the
/// rest is greedy word-wrapped to `maxw` by the SAME wrapInto the multi-line text fields use — no second wrap
/// implementation to keep in sync. Drawn in comment grey at size 11 like the one-line hints around it. Returns
/// the y below the last line.
///
/// OVERFLOW SAFETY (why this exists at all): the one-line `t.text` hints elsewhere in this page are unclipped,
/// so a sentence that outgrows the column just runs off the edge — and it outgrows it at the LARGE text-size
/// settings long before it does at 1.0. wrapInto measures at size 13 while this draws at 11, so every line it
/// emits is strictly NARROWER than the width it was fitted to. Any string passed here fits the column at every
/// text size; the textClip is a belt-and-braces backstop, not the mechanism.
fn helpPara(s: []const u8, x: f32, y_in: f32, maxw: f32) f32 {
    // Generous line budget: nothing enforces a minimum window width, so a narrow window at the largest text
    // size wraps the paragraph far harder than the 720px column suggests. wrapInto TRUNCATES rather than
    // overruns once `out` is full, so an undersized array would silently swallow the last sentences.
    var lines: [40][]const u8 = undefined;
    const n = wrapInto(s, maxw, &lines);
    const lh: f32 = @round(15.0 * t.uiScale());
    var y = y_in;
    for (lines[0..n]) |ln| {
        t.textClip(ln, @intFromFloat(x), @intFromFloat(y), 11, t.comment, @intFromFloat(maxw));
        y += lh;
    }
    return y;
}

/// One Settings toggle row: a FIXED-width state chip + its description. Every toggle passes the SAME `w` (the max
/// over all chip labels), so the chips are flush left and every description starts at the same x — the per-label
/// widths this replaces are why the page read as "all over the place". Returns true on click; the caller flips.
fn settingRow(x: f32, y: *f32, w: f32, label: [:0]const u8, on: bool, desc: [:0]const u8) bool {
    return settingRowIf(x, y, w, label, on, desc, true);
}

/// settingRow, for a setting that cannot be changed right now: `desc` then says why.
fn settingRowIf(x: f32, y: *f32, w: f32, label: [:0]const u8, on: bool, desc: [:0]const u8, enabled: bool) bool {
    const top = y.*;
    const stacked = ui.settings_colw - w < 240;
    const hit = t.button(.{ .x = x, .y = top, .width = @min(w, ui.settings_colw), .height = 34 }, label, if (on) t.blue else t.fg_dim, enabled);
    const dx = if (stacked) x else x + w + 18;
    const dy = if (stacked) top + 42 else top + 6;
    const bottom = helpPara(desc, dx, dy, ui.settings_colw - (dx - x));
    y.* = @max(top + 34, bottom) + 18;
    return hit;
}

/// Why the mode cannot be switched here, or null when it can.
fn modeLocked(m: inference.Mode) ?[:0]const u8 {
    if (!m.known) return "Not available: the local server has not answered yet, or is too old for local mode.";
    if (!m.can_change) return "Only the owner of this server, at its own computer, can switch the mode.";
    return null;
}

test "the mode switch says why it cannot be used" {
    try std.testing.expect(modeLocked(.{ .known = true, .can_change = true }) == null);
    try std.testing.expect(modeLocked(.{ .known = true, .can_change = true, .private = true }) == null);
    try std.testing.expect(std.mem.indexOf(u8, modeLocked(.{ .known = true }).?, "owner") != null);
    try std.testing.expect(std.mem.startsWith(u8, modeLocked(.{}).?, "Not available"));
}

/// Both the splash and Settings wait for the server to accept and remember the change.
fn requestMode(store: *Store, private: bool) void {
    discardModelKeys();
    if (!store.tryPushCmd(store_mod.mkCmd(.garrett_mode, if (private) "private" else "hosted", "")))
        store.pushNotif("Mode unchanged", "The app is busy. Try again in a moment.", 2);
}

fn modeRow(store: *Store, x: f32, y: *f32, w: f32) void {
    store.lock();
    const m = store.mode;
    store.unlock();
    const why = modeLocked(m);
    const what = why orelse if (m.private) "chats run on your own models. turn it off to go back to Agent Garrett." else "chats run on Agent Garrett. turn it on to run them on your own models.";
    if (settingRowIf(x, y, w, if (m.private) "local mode: ON" else "local mode: OFF", m.private, what, why == null)) requestMode(store, !m.private);
}

test "Local mode opens the workspace on confirmation and switching back requires a Garrett sign-in" {
    const s = try std.testing.allocator.create(Store);
    defer std.testing.allocator.destroy(s);
    s.* = .{ .garrett_seen = true, .mode = .{ .known = true, .can_change = true } };
    try std.testing.expect(appLocked(s));
    requestMode(s, true);
    const local = s.popCmd().?;
    try std.testing.expectEqual(store_mod.CmdKind.garrett_mode, local.kind);
    try std.testing.expectEqualStrings("private", local.idStr());
    try std.testing.expect(appLocked(s)); // a failed request must leave the splash in place

    for ([_]bool{ false, true }) |signed_in| {
        s.mode.private = true;
        s.garrett_managed = true;
        s.garrett_deployed = signed_in;
        try std.testing.expect(!appLocked(s));
        requestMode(s, false);
        const hosted = s.popCmd().?;
        try std.testing.expectEqual(store_mod.CmdKind.garrett_mode, hosted.kind);
        try std.testing.expectEqualStrings("hosted", hosted.idStr());
        try std.testing.expect(!appLocked(s));
        s.mode.private = false;
        try std.testing.expectEqual(!signed_in, appLocked(s));
    }
}

fn datasetOn(store: *Store) bool {
    store.lock();
    defer store.unlock();
    return store.ds_recording;
}

/// Settings > Data: recording the owner's own chats and tasks as a training set, off until they turn it on here.
fn drawDatasets(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    store.lock();
    const seen = store.ds_seen;
    const on = store.ds_recording;
    const calls = store.ds_calls;
    const examples = store.ds_examples;
    const tools = store.ds_tools;
    const sets = store.ds_sets;
    const for_s = store.ds_for_s;
    const folder = store.ds_folder;
    store.unlock();
    var y = settingSection(x, y0, colw, "DATASET RECORDING");
    y = helpPara("Records your own chats and tasks as a training set: what was sent to the model, its answers and reasoning, and what its tools did. It works with Agent Garrett and in local mode. Swarms are not recorded.", x, y, colw) + 6;
    y = helpPara("The files stay in your folder on this computer; the app does not upload them. Saved facts, email addresses and common kinds of keys are taken out. Anything else you type or a tool reads is kept, so look through a set before you share it.", x, y, colw) + t.GAP;
    if (!seen) return helpPara("Reading the recorder from the local server...", x, y, colw) + t.GAP;
    if (on) {
        var ab: [32]u8 = undefined;
        y = helpPara(t.z("Recording for {s}. So far: model calls {d}, training examples {d}, tool runs {d}.", .{ spanText(&ab, for_s), calls, examples, tools }), x, y, colw) + t.GAP;
    } else y = helpPara("Recording is off.", x, y, colw) + t.GAP;
    var row = AccountButtons{ .x = x, .y = y, .width = colw };
    if (on) {
        if (row.button("Stop recording", "Stop", t.red)) store.pushCmd(store_mod.mkCmd(.dataset_stop, "", ""));
    } else if (row.button("Start recording", "Start", t.green)) store.pushCmd(store_mod.mkCmd(.dataset_start, "", ""));
    if (sets > 0 and folder.len > 0) {
        const open = if (sets == 1) t.z("Open 1 set", .{}) else t.z("Open {d} sets", .{sets});
        if (row.button(open, "Open", t.blue)) store.pushCmd(store_mod.mkCmd(.open_folder, folder.str(), ""));
    }
    y = row.y + t.BTN_MD + t.GAP;
    return helpPara("It goes on until you stop it, also after a restart.", x, y, colw) + t.GAP;
}

/// "45 s", "12 min", "3 h 5 min", "2 d 4 h".
fn spanText(buf: *[32]u8, secs: i64) []const u8 {
    const s: u64 = @intCast(@max(secs, 0));
    const got = if (s < 60)
        std.fmt.bufPrint(buf, "{d} s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buf, "{d} min", .{s / 60})
    else if (s < 86400)
        std.fmt.bufPrint(buf, "{d} h {d} min", .{ s / 3600, s % 3600 / 60 })
    else
        std.fmt.bufPrint(buf, "{d} d {d} h", .{ s / 86400, s % 86400 / 3600 });
    return got catch "";
}

test "how long a recording has run is said in the largest units that fit" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0 s", spanText(&b, -5));
    try std.testing.expectEqualStrings("59 s", spanText(&b, 59));
    try std.testing.expectEqualStrings("12 min", spanText(&b, 12 * 60 + 30));
    try std.testing.expectEqualStrings("3 h 5 min", spanText(&b, 3 * 3600 + 5 * 60));
    try std.testing.expectEqualStrings("2 d 4 h", spanText(&b, 2 * 86400 + 4 * 3600 + 59));
}

const project_url = "https://github.com/gary23w/agent-garrett";
const credit_links = [_]struct { label: [:0]const u8, description: []const u8, url: []const u8 }{
    .{ .label = "Star on GitHub", .description = "Open the repository and select Star to bookmark Agent Garrett.", .url = project_url },
    .{ .label = "Join Discord", .description = "Meet other users, ask questions and share your setup.", .url = "https://discord.gg/UkYYtJtE49" },
    .{ .label = "Contribute", .description = "Report a bug, suggest an improvement or find an open issue to work on.", .url = project_url ++ "/issues" },
};

fn drawCredits(store: *Store, x: f32, y0: f32, colw: f32) f32 {
    var y = settingSection(x, y0, colw, "PROJECT CREDITS");
    t.drawMark(x + 22, y + 22, 22, false);
    t.textClip("Agent Garrett", @intFromFloat(x + 58), @intFromFloat(y), 20, t.heading(), @intFromFloat(@max(1, colw - 58)));
    const byline_y = y + t.textH(20) + 5;
    y = @max(y + 48, byline_y + textWrapped("Built by gary23w and the open source community.", x + 58, byline_y, 13, t.fg_dim, @max(1, colw - 58))) + 16;
    y = settingSection(x, y, colw, "GET INVOLVED");
    var w: f32 = 0;
    for (credit_links) |link| w = @max(w, t.btnW(link.label, t.BTN_MD) + 16);
    const stacked = colw < w + 240;
    for (credit_links, 0..) |link, i| {
        const box = t.Rect{ .x = x, .y = y, .width = @min(w, colw), .height = t.BTN_MD };
        if (t.buttonEx(box, link.label, t.blue, true, if (i == 0) .solid else .tonal)) {
            if (!store.tryPushCmd(store_mod.mkCmd(.open_url, "", link.url)))
                store.pushNotif("Link not opened", "The app is busy. Please try again.", 2);
        }
        if (t.hovering(box)) t.tip(box, link.url);
        const inset = if (stacked) 0 else w + 16;
        const top = if (stacked) y + t.BTN_MD + 8 else y + (t.BTN_MD - t.textH(13)) / 2;
        y = @max(y + t.BTN_MD, top + textWrapped(link.description, x + inset, top, 13, t.fg_dim, @max(1, colw - inset))) + 16;
    }
    return helpPara("Links open in your browser. The desktop harness is released under the MIT License.", x, y, colw);
}

fn drawSettings(store: *Store, frame: t.Rect) void {
    const pad: f32 = t.PAD;
    const colw = @max(1, @min(frame.width - pad * 2, 800));
    const x = frame.x + (frame.width - colw) / 2;
    ui.settings_colw = colw;
    t.text(t.z("Settings", .{}), @intFromFloat(x), @intFromFloat(frame.y + t.PAD), 24, t.heading());
    t.textClip("Make Agent Garrett feel like yours.", @intFromFloat(x), @intFromFloat(frame.y + t.PAD + t.textH(24) + t.GAP), 13, t.fg_dim, @intFromFloat(colw));
    const pages = [_][:0]const u8{ "General", "Models", "Connection", if (datasetOn(store)) "Data (recording)" else "Data", "Updates", waitingLabel("Agent", sentinelWaiting(store)), "App", "Credits" };
    t.setBlockClicks(ui.open_dd != .none);
    var nx = x;
    var ny = frame.y + t.PAD + t.textH(24) + t.GAP + t.textH(13) + t.GAP;
    for (pages, 0..) |label, index| {
        const width = t.tabW(label) + 12;
        if (nx > x and nx + width > x + colw) {
            nx = x;
            ny += t.rowH() + 6;
        }
        if (t.tab(.{ .x = nx, .y = ny, .width = width, .height = t.rowH() }, label, ui.settings_page == index)) {
            selectSettingsPage(index);
        }
        nx += width + 6;
    }
    const content_y = ny + t.rowH() + t.GAP;
    const body = t.Rect{ .x = x, .y = content_y, .width = colw, .height = @max(1, frame.y + frame.height - content_y - t.PAD) };
    // While a dropdown is open, block the form's buttons/toggles from eating a click meant for the dropdown
    // list drawn over them (flushChatDropdown clears this before drawing the list, so the options still work).
    t.setBlockClicks(ui.open_dd != .none);
    t.setInteractionClip(body);
    defer t.setInteractionClip(null);
    defer t.setBlockClicks(false); // never let it leak to the titlebar/tabbar of the next frame
    // SCROLL: the page outgrows the window (text size XL especially — the report was "we cannot scroll
    // settings"). Wheel scrolls; the clamp comes from the content height measured LAST frame (immediate
    // mode: this frame's total isn't known until it draws). An open dropdown keeps the wheel to itself.
    {
        const wheel = rl.getMouseWheelMove();
        if (wheel != 0 and t.hovering(body) and ui.open_dd == .none) {
            ui.settings_scroll -= wheel * 40;
            ui.input_active = true;
        }
        if (ui.focus == .none and ui.open_dd == .none) {
            if (rl.isKeyPressed(.page_down)) ui.settings_scroll += body.height * 0.8;
            if (rl.isKeyPressed(.page_up)) ui.settings_scroll -= body.height * 0.8;
            if (rl.isKeyPressed(.home)) ui.settings_scroll = 0;
            if (rl.isKeyPressed(.end)) ui.settings_scroll = ui.settings_h;
        }
        ui.settings_scroll = std.math.clamp(ui.settings_scroll, 0, @max(0, ui.settings_h - body.height + 24));
    }
    rl.beginScissorMode(@intFromFloat(body.x), @intFromFloat(body.y), @intFromFloat(body.width), @intFromFloat(body.height));
    var y: f32 = body.y + 8 - ui.settings_scroll;
    if (ui.settings_page == app_page) y = drawAppSettings(store, x, y, @max(1, colw - 14));
    if (ui.settings_page == agent_page) y = drawAgentPage(store, x, y, colw);
    if (ui.settings_page == credits_page) y = drawCredits(store, x, y, colw);
    if (ui.settings_page == 4) {
        y = settingSection(x, y, colw, "APP UPDATES");
        y = drawUpdatePanel(store, x, y, colw);
    }
    store.lock();
    const dd = store.settings.dataDir();
    var ddb: [512]u8 = undefined;
    const ddn = @min(dd.len, ddb.len);
    @memcpy(ddb[0..ddn], dd[0..ddn]);
    const portv = store.settings.port;
    var hostb: [64]u8 = undefined;
    const hostn: usize = store.settings.host_len;
    @memcpy(hostb[0..hostn], store.settings.host[0..hostn]);
    const settings_loaded = store.settings_loaded;
    const tok_n = store.settings.token_len;
    const auto_on = store.settings.auto_update;
    const notify_on = store.settings.notify;
    const speed_on = store.settings.speed_mode;
    const dys_on = store.settings.dyslexia;
    const scale_now = store.settings.font_scale;
    const bold_now = store.settings.font_bold;
    const narr_on = store.settings.narrator; // snapshot under THIS lock (these two were read unlocked below)
    const bh_on = store.settings.browser_headful;
    const fast_on = store.settings.fast_reasoning;
    const tool_map_on = store.settings.tool_map;
    // clef has no row here any more: the network's model carries its own reasoning standards
    const online = store.server_online;
    const chat_kind = store.settings.chat_kind;
    const chat_byok = store.settings.chat_byok;
    const chat_key_n = store.settings.chat_key_len;
    const ol_n = store.ollama_model_count;
    var cmb: [96]u8 = undefined;
    const cmn: usize = store.settings.chat_model_len;
    @memcpy(cmb[0..cmn], store.settings.chat_model[0..cmn]);
    var cbb: [192]u8 = undefined;
    const cbn: usize = store.settings.chat_base_len;
    @memcpy(cbb[0..cbn], store.settings.chat_base[0..cbn]);
    var cfab: [64]u8 = undefined;
    const cfan: usize = store.settings.cf_account_len;
    @memcpy(cfab[0..cfan], store.settings.cf_account[0..cfan]);
    store.unlock();

    if (ui.settings_page == 2) {
        y = settingSection(x, y, colw, "CONNECTION");
        flabel(x, y, "DATA DIRECTORY (read live)");
        y += 20;
        const dr = t.Rect{ .x = x, .y = y, .width = colw, .height = 32 };
        t.panelBordered(dr, t.bg, t.border);
        t.textClip(ddb[0..ddn], @intFromFloat(x + 10), @intFromFloat(y + 9), 13, t.fg, @intFromFloat(colw - 20));
        y += 48;
        flabel(x, y, "LOCAL SERVER - use localhost or 127.0.0.1");
        y += 20;
        // Seed the editable fields from persisted values exactly once, after loadSettings finished — seeding
        // earlier would capture the pre-load defaults and show a stale target until the tab is reopened.
        if (!ui.srv_seeded and settings_loaded) {
            setField(&ui.s_host, hostb[0..hostn]);
            var spb: [8]u8 = undefined;
            setField(&ui.s_port, std.fmt.bufPrint(&spb, "{d}", .{portv}) catch "8787");
            ui.srv_seeded = true;
        }
        const ap_label = t.z("Apply", .{});
        const apw = t.btnW(ap_label, t.BTN_MD);
        const port_w: f32 = 76;
        const host_w = colw - port_w - apw - t.GAP * 2;
        textField(.{ .x = x, .y = y, .width = host_w, .height = t.FIELD_H }, &ui.s_host, ui.focus == .s_host, "127.0.0.1 (default - this machine)", .s_host);
        textField(.{ .x = x + host_w + t.GAP, .y = y, .width = port_w, .height = t.FIELD_H }, &ui.s_port, ui.focus == .s_port, "8787", .s_port);
        const apb = t.Rect{ .x = x + colw - apw, .y = y, .width = apw, .height = t.BTN_MD };
        if (t.button(apb, ap_label, t.blue, true)) {
            const hs = std.mem.trim(u8, ui.s_host.str(), " \t");
            if (!@import("netcli.zig").localHost(hs)) {
                store.pushNotif("Local server required", "Remote HTTP would expose your credentials.", 2);
            } else {
                const p = std.fmt.parseInt(u16, std.mem.trim(u8, ui.s_port.str(), " \t"), 10) catch 0;
                store.lock();
                const s = &store.settings;
                const hn2 = @min(hs.len, s.host.len);
                @memcpy(s.host[0..hn2], hs[0..hn2]);
                s.host_len = @intCast(hn2);
                if (p >= 1) s.port = p; // 0/garbage = keep the current port rather than saving a dead target
                store.desktop_check = .idle;
                s.target_pinned = false; // a target the user typed is theirs: persisted like any other from here on
                store.unlock();
                store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                store.pushNotif("Server target saved", "this machine (localhost)", 1);
                ui.focus = .none;
            }
        }
        y += 42;
        t.text(t.z("{s}:{d}   ({s})", .{ if (hostn == 0) "127.0.0.1" else hostb[0..hostn], portv, if (online) "reachable" else "not reachable" }), @intFromFloat(x), @intFromFloat(y), 12, if (online) t.green else t.comment);
        y += 34;
        flabel(x, y, "API TOKEN - an nlk_ key from the web UI (enables Deploy over the API)");
        y += 20;
        const sv_label = t.z("Save token", .{});
        const svw = t.btnW(sv_label, t.BTN_MD);
        const tf = t.Rect{ .x = x, .y = y, .width = colw - svw - t.GAP, .height = t.FIELD_H };
        textField(tf, &ui.d_key, ui.focus == .d_key, "nlk_... (also used by the Swarm tab's Deploy form)", .d_key);
        const savb = t.Rect{ .x = x + colw - svw, .y = y, .width = svw, .height = t.BTN_MD };
        if (t.button(savb, sv_label, t.blue, ui.d_key.len > 0)) {
            store.lock();
            const n = @min(ui.d_key.len, store.settings.token.len);
            @memcpy(store.settings.token[0..n], ui.d_key.buf[0..n]);
            store.settings.token_len = @intCast(n);
            store.settings.token_manual = true; // stop the poller auto-syncing over the user's own key
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
            store.pushNotif("Token saved", "Deploy is authorized", 1);
            ui.focus = .none;
        }
        y += 42; // clear the 34px field + gap
        if (tok_n > 0) t.text(t.z("connected - a token is set ({d} chars, auto-loaded from the server)", .{tok_n}), @intFromFloat(x), @intFromFloat(y), 12, t.green);
        y += 34;
        y = drawDesktopConnection(store, x, y, colw);
    }
    if (ui.settings_page == 0) {
        // TEXT SIZE label (also feeds the shared chip width below). A global draw-time scale (90/100/112/125%);
        // the chat's line heights follow it. Cycles on click, persists, applies the same frame.
        const size_name: [:0]const u8 = switch (scale_now) {
            90 => "text size: Small",
            112 => "text size: Large",
            125 => "text size: XL",
            else => "text size: Normal",
        };
        // ONE chip width for every toggle, so the column is flush and all descriptions align. (Each toggle used to
        // size itself, which left a ragged left edge and descriptions starting at eight different x positions.)
        var tog_w: f32 = 0;
        tog_w = @max(tog_w, t.btnW("Auto update: OFF", 32));
        tog_w = @max(tog_w, t.btnW(t.z("notifications: OFF", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("speed mode: OFF", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("dyslexia mode: OFF", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("text size: Normal", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("text weight: Normal", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("narrator: OFF", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("browser window: SHOWN", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("reasoning: ADVANCED", .{}), 32));
        tog_w = @max(tog_w, t.btnW(t.z("tool map: OFF", .{}), 32));
        tog_w = @max(tog_w, t.btnW("local mode: OFF", 32));
        tog_w = @max(tog_w, t.btnW(size_name, 32));

        y = settingSection(x, y, colw, "UPDATES");
        const update_text: [:0]const u8 = if (updater.isStore())
            "Check Microsoft Store while Garrett is open. Windows manages installation."
        else if (updater.phase.load(.acquire) == .disabled)
            "Use Settings > Updates for downloads."
        else if (updater.checksOnly())
            "Check at startup and every six hours. Dashboard will let you know when to update this installation."
        else
            "Check at startup and every six hours. Download verified updates and install on Quit. See Dashboard to restart sooner.";
        if (settingRowIf(x, &y, tog_w, if (auto_on) "Auto update: ON" else "Auto update: OFF", auto_on, update_text, settings_loaded)) {
            store.lock();
            store.settings.auto_update = !auto_on;
            store.unlock();
            if (!store.tryPushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""))) {
                store.lock();
                store.settings.auto_update = auto_on;
                store.unlock();
                store.pushNotif("Auto update unchanged", "The app is busy. Try again in a moment.", 2);
            }
        }

        // ---- APPEARANCE & ACCESSIBILITY -------------------------------------------------------------------
        y = settingSection(x, y, colw, "APPEARANCE & ACCESSIBILITY");
        if (settingRow(x, &y, tog_w, size_name, scale_now != 100, t.z("scales every label and message - click to cycle Small / Normal / Large / XL.", .{}))) {
            const next: u8 = switch (scale_now) {
                90 => 100,
                100 => 112,
                112 => 125,
                else => 90,
            };
            store.lock();
            store.settings.font_scale = next;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }

        // Swaps to the face's Bold file (bundled OpenDyslexic Bold in dyslexia mode; the system face's bold otherwise).
        if (settingRow(x, &y, tog_w, if (bold_now) t.z("text weight: Bold", .{}) else t.z("text weight: Normal", .{}), bold_now, t.z("renders the whole app in the typeface's bold cut.", .{}))) {
            store.lock();
            store.settings.font_bold = !store.settings.font_bold;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }

        // OpenDyslexic (bundled, SIL OFL) — heavy-bottomed letterforms many dyslexic readers track more easily.
        // Applies INSTANTLY (the render loop hot-swaps the font atlas next frame) and persists.
        if (settingRow(x, &y, tog_w, if (dys_on) t.z("dyslexia mode: ON", .{}) else t.z("dyslexia mode: OFF", .{}), dys_on, t.z("renders the app in OpenDyslexic, a typeface designed for dyslexic readers.", .{}))) {
            store.lock();
            store.settings.dyslexia = !store.settings.dyslexia;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }

        // The app SPEAKS through the OS's own text-to-speech (no audio code bundled); voice INPUT rides the OS
        // dictation layer (Win+H) into the normal input box.
        if (settingRow(x, &y, tog_w, if (narr_on) t.z("narrator: ON", .{}) else t.z("narrator: OFF", .{}), narr_on, t.z("reads replies and alerts aloud (OS voice). dictate input with Win+H.", .{}))) {
            store.lock();
            store.settings.narrator = !store.settings.narrator;
            const now_on = store.settings.narrator;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
            if (now_on) {
                store.pushNotif("Narrator on", "replies and alerts will be read aloud. press Windows plus H to dictate into the message box", 1);
            }
        }
        y += 10;

        // ---- BEHAVIOR -------------------------------------------------------------------------------------
        y = settingSection(x, y, colw, "BEHAVIOR");
        if (settingRow(x, &y, tog_w, if (notify_on) t.z("notifications: ON", .{}) else t.z("notifications: OFF", .{}), notify_on, t.z("Generic tray alerts. Details stay in the app.", .{}))) {
            store.lock();
            store.settings.notify = !store.settings.notify;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }

        // SPEED MODE: the chat builds projects itself; casts become 2-minute research sub-agents. OFF restores the
        // autonomy posture (the chat may deploy long set-and-forget hiveminds). Persisted with the settings.
        if (settingRow(x, &y, tog_w, if (speed_on) t.z("speed mode: ON", .{}) else t.z("speed mode: OFF", .{}), speed_on, t.z("ON: the chat builds hands-on; swarms are 2-min research strikes.  OFF: long autonomous hiveminds.", .{}))) {
            store.lock();
            store.settings.speed_mode = !store.settings.speed_mode;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }

        // Show the AI's browser window (headful) instead of running it hidden. Persisted, and mirrored to the local
        // browser daemon's prefs so the next session opens in the chosen mode without a restart.
        if (settingRow(x, &y, tog_w, if (bh_on) t.z("browser window: SHOWN", .{}) else t.z("browser window: HIDDEN", .{}), bh_on, t.z("when the AI drives a web browser here, show it on screen instead of running it hidden.", .{}))) {
            store.lock();
            store.settings.browser_headful = !store.settings.browser_headful;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }

        // REASONING MODE. ADVANCED is the default and the recommendation: the veil looks at what is actually
        // there before it commits to a plan, and checks mid-task that the work is still aimed at the goal.
        // FAST reverts to the older, cheaper behaviour — plan straight from the request, never re-examine.
        // Worded as ADVANCED/FAST rather than on/off so neither reads as the broken one.
        if (settingRow(x, &y, tog_w, if (fast_on) t.z("reasoning: FAST", .{}) else t.z("reasoning: ADVANCED", .{}), !fast_on, t.z("advanced: look before planning, and re-check course mid-task. costs an extra model call per turn. fast: skip both.", .{}))) {
            store.lock();
            store.settings.fast_reasoning = !store.settings.fast_reasoning;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }
        if (settingRow(x, &y, tog_w, if (tool_map_on) t.z("tool map: ON", .{}) else t.z("tool map: OFF", .{}), tool_map_on, t.z("experimental (NL_TOOL_MAP=1): let the model explore tools as a tree. applies to the next server chat message.", .{}))) {
            store.lock();
            store.settings.tool_map = !store.settings.tool_map;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
        }
        modeRow(store, x, &y, tog_w);
        y += 10;
    }
    // ---- chat model provider (the Chat tab's brain; casts use the same provider) ----
    // Seed the custom-URL editable fields from the store once (used only for chat_kind==2).
    if (!ui.s_seeded and (cmn > 0 or cbn > 0 or cfan > 0)) {
        setField(&ui.s_model, cmb[0..cmn]);
        setField(&ui.s_url, cbb[0..cbn]);
        setField(&ui.s_cfacct, cfab[0..cfan]);
        ui.s_seeded = true;
    }
    const private = privateMode(store);
    if (ui.settings_page == 1) y = if (private) drawPrivateMode(store, x, y, colw) else drawGarrettModels(store, x, y, colw);
    if (private and ui.settings_page == 1) {
        y = settingSection(x, y, colw, "CHAT MODEL");
        const half = (colw - 10) / 2;

        // THE CLOUDFLARE DEFAULT (Settings.cf_default) and the custom setup beside it. On, the chat runs on Workers AI
        // through the Cloudflare login with one model for every role, and this page shows that model and the login
        // only. Logging in alone never replaces a selected model.
        var unified = true;
        var cf_on = false;
        {
            store.lock();
            defer store.unlock();
            unified = store.settings.chat_unified;
            cf_on = store.settings.cfDefaultOn(WORKERS_AI_IDX);
        }
        // MODEL TRIO master toggle, the custom setup's: one model for all three roles (default) vs a per-role
        // coding/thinking/prompting trio. Turning the trio ON seeds the thinking + prompting roles from the current
        // (coding) model so each panel starts identical, then the user tunes them; saveSettings' loadKey then loads
        // each role's key. The Cloudflare default is one model by definition, so the box is held while it is on.
        if (t.checkboxEx(.{ .x = x, .y = y, .width = colw, .height = 22 }, t.z("Use one model for every role", .{}), unified or cf_on, !cf_on, "The Cloudflare default uses one model for every role. Turn it off below for a custom setup: your own provider, key and per-role models.")) {
            discardModelKeys();
            const nv = !unified;
            store.lock();
            store.settings.chat_unified = nv;
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
            // A role left blank is sent blank, and the SERVER may fill it from its own published trio before
            // falling back to coding (service.zig roleDefault) — so "all use the model below" is only true
            // of a host that publishes nothing. Say what actually decides it rather than overclaiming.
            store.pushNotif(if (nv) "One model for everything" else "Per-role models", if (nv) "coding, thinking and prompting all use the model below, unless your server publishes its own" else "thinking + prompting start on the coding model; pick a provider below to override either", 1);
        }
        y += 30;
        if (cf_on) y = helpPara("All roles use Workers AI. To choose another provider, turn off the Cloudflare option below.", x, y, colw) + t.GAP;
        if (cf_on) {
            const model_disp: []const u8 = if (cmn > 0) cmb[0..cmn] else "(pick a model)";
            selector(.{ .x = x, .y = y, .width = half, .height = 48 }, t.z("MODEL", .{}), model_disp, .chat_model);
            drawModelsHint(store, &catalog.providers[WORKERS_AI_IDX], x + half + 10, y + 18);
            y += 58;
        }
        if (!cf_on and !unified) {
            y = helpPara(
                "Coding writes files, uses tools, and answers you.\n" ++
                    "Thinking plans the work and manages long conversations.\n" ++
                    "Prompting chooses the next step. A smaller model can work well here.\n" ++
                    "Leave a role blank to use your server's default, or the coding model if no default is set.",
                x,
                y,
                colw,
            );
            y += 12;
            t.text(t.z("CODING MODEL", .{}), @intFromFloat(x), @intFromFloat(y), 12, t.comment);

            y += 20;
        }

        // PROVIDER dropdown: Local / BYOK / Custom URL (the custom setup's; the Cloudflare default has its model above)
        if (!cf_on) {
            const kind_lbl = switch (chat_kind) {
                1 => t.z("BYOK (cloud key)", .{}),
                2 => t.z("Custom URL", .{}),
                else => t.z("Local (Ollama)", .{}),
            };
            selector(.{ .x = x, .y = y, .width = half, .height = 48 }, t.z("PROVIDER", .{}), kind_lbl, .chat_provider);
            // BYOK cloud-provider dropdown
            if (chat_kind == 1) {
                const p = &catalog.providers[@min(chat_byok, catalog.providers.len - 1)];
                selector(.{ .x = x + half + 10, .y = y, .width = half, .height = 48 }, t.z("CLOUD PROVIDER", .{}), t.zs(p.label), .chat_byok);
            }
            y += 58;

            // MODEL: a populated dropdown for local/BYOK; a text field for a custom endpoint (models unknown).
            if (chat_kind == 2) {
                flabel(x, y, "MODEL");
                textField(.{ .x = x, .y = y + t.labelH(), .width = half, .height = t.FIELD_H }, &ui.s_model, ui.focus == .s_model, "model id", .s_model);
                flabel(x + half + 10, y, "ENDPOINT URL (OpenAI-compatible /v1)");
                textField(.{ .x = x + half + 10, .y = y + t.labelH(), .width = half, .height = t.FIELD_H }, &ui.s_url, ui.focus == .s_url, "https://host/v1", .s_url);
                y += 58;
                const sem_label = t.z("Save endpoint + model", .{});
                if (t.buttonSolid(.{ .x = x, .y = y, .width = t.btnW(sem_label, t.BTN_MD), .height = t.BTN_MD }, sem_label, t.blue, true)) {
                    store.lock();
                    const s = &store.settings;
                    if (!std.mem.eql(u8, ui.s_url.str(), s.chatBase())) {
                        s.clearKeyFor(0);
                        wipeModelKey(&ui.s_ckey);
                    }
                    const mn = @min(ui.s_model.len, s.chat_model.len);
                    @memcpy(s.chat_model[0..mn], ui.s_model.buf[0..mn]);
                    s.chat_model_len = @intCast(mn);
                    const bn2 = @min(ui.s_url.len, s.chat_base.len);
                    @memcpy(s.chat_base[0..bn2], ui.s_url.buf[0..bn2]);
                    s.chat_base_len = @intCast(bn2);
                    store.unlock();
                    store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                    store.pushNotif("Chat endpoint saved", "custom model config persisted", 1);
                    ui.focus = .none;
                }
                y += 42;
            } else if (chat_kind == 0) {
                // Local (Ollama) defaults to 127.0.0.1:11434, but the box may run Ollama on a different port, or
                // the model may live on another machine on the LAN — let the user override the endpoint.
                const model_disp: []const u8 = if (cmn > 0) cmb[0..cmn] else "(pick a model)";
                selector(.{ .x = x, .y = y, .width = half, .height = 48 }, t.z("MODEL", .{}), model_disp, .chat_model);
                const sv2_label = t.z("Save", .{});
                const sv2w = t.btnW(sv2_label, t.FIELD_H);
                const ew = half - sv2w - 8;
                const fy = y + (48 - t.FIELD_H) / 2;
                textField(.{ .x = x + half + 10, .y = fy, .width = ew, .height = t.FIELD_H }, &ui.s_url, ui.focus == .s_url, "http://127.0.0.1:11434/v1", .s_url);
                if (t.button(.{ .x = x + half + 10 + ew + 8, .y = fy, .width = sv2w, .height = t.FIELD_H }, sv2_label, t.blue, true)) {
                    store.lock();
                    const s = &store.settings;
                    const bn2 = @min(ui.s_url.len, s.chat_base.len);
                    @memcpy(s.chat_base[0..bn2], ui.s_url.buf[0..bn2]);
                    s.chat_base_len = @intCast(bn2);
                    store.unlock();
                    store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                    store.pushNotif("Endpoint saved", if (bn2 > 0) "custom Ollama endpoint set" else "reset to default 127.0.0.1:11434", 1);
                    ui.focus = .none;
                }
                y += 58;
                const hint = if (ol_n > 0) t.z("{d} installed models plus the catalog", .{ol_n}) else t.z("Ollama not detected. Showing the full catalog.", .{});
                t.text(hint, @intFromFloat(x), @intFromFloat(y), 11, t.comment);
                y += 20;
            } else {
                const model_disp: []const u8 = if (cmn > 0) cmb[0..cmn] else "(pick a model)";
                selector(.{ .x = x, .y = y, .width = half, .height = 48 }, t.z("MODEL", .{}), model_disp, .chat_model);
                drawModelsHint(store, &catalog.providers[@min(chat_byok, catalog.providers.len - 1)], x + half + 10, y + 18);
                y += 58;
            }
        }

        if (!cf_on) {
            if (chat_kind != 0)
                y = drawModelKey(store, x, y, colw, 0, chat_kind, chat_byok, cmb[0..cmn], chat_key_n != 0, &ui.s_ckey, .s_ckey);
            if (!unified) {
                y = chatRolePanel(store, x, y, colw, half, ol_n, 1, "THINKING MODEL", "Plans work and summarizes long conversations.", .think_provider, .think_byok, .think_model, &ui.s_tkey, .s_tkey);
                y = chatRolePanel(store, x, y, colw, half, ol_n, 2, "PROMPTING MODEL", "Chooses the next step.", .prompt_provider, .prompt_byok, .prompt_model, &ui.s_pkey, .s_pkey);
            }
        }
        y = drawClearModelKeys(store, x, y, colw);
        y = settingSection(x, y, colw, "CLOUDFLARE");
        if (t.checkbox(.{ .x = x, .y = y, .width = colw, .height = 22 }, t.z("Use my Cloudflare login for every role", .{}), cf_on)) {
            discardModelKeys();
            store.lock();
            if (cf_on) store.settings.cf_default = 2 else applyCfDefaultLocked(store, null);
            store.unlock();
            store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
            store.pushNotif(if (cf_on) "Custom model setup" else "Chat: Cloudflare Workers AI", if (cf_on) "choose a provider, a key and per-role models below" else "one Workers AI model for every role, through your Cloudflare login", 1);
        }
        y += 30;

        // LOG IN WITH CLOUDFLARE (OAuth) — one browser grant buys Workers AI, the live model list, and the
        // R2 chat backup; the token lives server-side and auto-refreshes. Drawn ALWAYS, like the web app's
        // Settings section: this is a top-level account feature, not a provider-specific field, and hiding
        // it behind the workers-ai dropdown selection made the whole login look unbuilt. The manual
        // account-id + token fields below remain the provider-specific fallback.
        var cf_configured = false;
        var cf_connected = false;
        var cf_pending = false;
        var cf_seen = false;
        var acctbuf: [64]u8 = undefined;
        var acct_len: usize = 0;
        var namebuf: [96]u8 = undefined;
        var name_len: usize = 0;
        var blockbuf: [320]u8 = undefined;
        var block_len: usize = 0;
        {
            store.lock();
            block_len = @min(store.cf_oauth_blocked_len, blockbuf.len);
            @memcpy(blockbuf[0..block_len], store.cf_oauth_blocked[0..block_len]);
            cf_configured = store.cf_oauth_configured;
            cf_connected = store.cf_oauth_connected;
            cf_pending = store.cf_oauth_pending;
            cf_seen = store.cf_oauth_seen;
            acct_len = @min(store.cf_oauth_account_len, acctbuf.len);
            @memcpy(acctbuf[0..acct_len], store.cf_oauth_account[0..acct_len]);
            name_len = @min(store.cf_oauth_name_len, namebuf.len);
            @memcpy(namebuf[0..name_len], store.cf_oauth_name[0..name_len]);
            store.unlock();
        }
        // The Agent Garrett account comes first: while the policy (garrett_setup.gate) asks for a sign-in,
        // this page offers that and nothing else, and the Cloudflare login waits behind it.
        const garrett_gate = blk_gate: {
            const gs = GarrettSnap.read(store);
            break :blk_gate garrett_setup.gate(gs.deployed and gs.managed, cf_connected, gs.private);
        };
        if (garrett_gate == .sign_in) {
            y += 12;
            flabel(x, y, "AGENT GARRETT ACCOUNT");
            y += 16;
            const sl = t.z("Sign in to Agent Garrett", .{});
            const sh: f32 = 40;
            const sw = t.btnW(sl, sh) + 28;
            if (t.button(.{ .x = x, .y = y, .width = sw, .height = sh }, sl, t.green, true)) {
                selectSettingsPage(agent_page);
                ui.agent_enter = false;
                ui.agent_tab = .account;
            }
            y = helpPara("Sign in with your Agent Garrett account first. Model providers, Cloudflare among them, are offered after that.", x, y + sh + 10, colw) + 22;
        } else {
            // Its own air, top and bottom: flush against the model row above and the account-id field
            // below, the block read as one more form field instead of the account feature it is.
            y += 12;
            flabel(x, y, "CLOUDFLARE LOGIN");
            y += 16;
            if (cf_connected) {
                // "connected — {who}": the profile name the login fetched, the account id as the detail line.
                if (name_len > 0)
                    t.text(t.z("connected - {s}", .{namebuf[0..name_len]}), @intFromFloat(x), @intFromFloat(y + 8), 14, t.green)
                else
                    t.text(t.z("connected", .{}), @intFromFloat(x), @intFromFloat(y + 8), 14, t.green);
                if (acct_len > 0) t.text(t.z("account {s}", .{acctbuf[0..acct_len]}), @intFromFloat(x), @intFromFloat(y + 26), 12, t.comment);
                const dl = t.z("Disconnect", .{});
                const dw = t.btnW(dl, t.BTN_MD);
                if (t.button(.{ .x = x + colw - dw, .y = y, .width = dw, .height = t.BTN_MD }, dl, t.red, true)) {
                    store.pushCmd(store_mod.mkCmd(.oauth_cf_logout, "", ""));
                }
                y += 44;
            } else if (block_len > 0) {
                // The server moved off the port its OAuth redirect names (src/main.zig): a button here would end on
                // Cloudflare's own error page, so say why and what to do instead.
                t.text(t.z("login unavailable on this port", .{}), @intFromFloat(x), @intFromFloat(y + 6), 13, t.orange);
                y = helpPara(blockbuf[0..block_len], x, y + 26, colw) + 10;
            } else if (cf_configured) {
                // The login is the headline act, so it wears the vendor's own button (cfBrandButton),
                // a size up from the form buttons around it.
                const ll = t.z("Log in with Cloudflare", .{});
                const lh: f32 = 40;
                const lw = t.btnW(ll, lh) + 28;
                // Enabled even while pending — an abandoned browser tab never clears the flag, so a
                // disabled button here would wedge the login until restart. Clicking again just re-opens
                // a fresh consent URL.
                if (cfBrandButton(.{ .x = x, .y = y, .width = lw, .height = lh }, ll, true)) {
                    store.pushCmd(store_mod.mkCmd(.oauth_cf_login, "", ""));
                }
                const sub: [:0]const u8 = if (cf_pending) t.z("waiting for the grant in your browser... (click again to retry)", .{}) else t.z("opens Cloudflare in your browser - one click, no token to paste", .{});
                y = helpPara(sub, x, y + lh + 10, colw) + 10;
            } else if (cf_seen) {
                y = helpPara("Browser login is unavailable on this server. Select Workers AI above to connect with an API token.", x, y + 6, colw) + 12;
            } else {
                t.text(t.z("checking the server...", .{}), @intFromFloat(x), @intFromFloat(y + 6), 12, t.comment);
                y += 30;
            }
            y += 12;
        }

        // The custom setup's account, key and per-role panels: the Cloudflare default rides the login and needs none.
        if (!cf_on) {
            // Cloudflare account id (only when the BYOK provider needs one) — built into the Workers AI base_url.
            if (chat_kind == 1 and catalog.providers[@min(chat_byok, catalog.providers.len - 1)].needs_account) {
                flabel(x, y, "CLOUDFLARE ACCOUNT ID (paste manually - or use the login above)");
                y += 14;
                const sid_label = t.z("Save id", .{});
                const sidw = t.btnW(sid_label, t.BTN_MD);
                textField(.{ .x = x, .y = y, .width = colw - 240, .height = t.FIELD_H }, &ui.s_cfacct, ui.focus == .s_cfacct, "e.g. 0123456789abcdef0123456789abcdef", .s_cfacct);
                if (t.button(.{ .x = x + colw - 240 + t.GAP, .y = y, .width = sidw, .height = t.BTN_MD }, sid_label, t.blue, true)) {
                    store.lock();
                    const s = &store.settings;
                    const n = @min(ui.s_cfacct.len, s.cf_account.len);
                    @memcpy(s.cf_account[0..n], ui.s_cfacct.buf[0..n]);
                    s.cf_account_len = @intCast(n);
                    store.unlock();
                    store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                    store.pushNotif("Account id saved", "used to build the Workers AI endpoint", 1);
                    ui.focus = .none;
                }
                y += 44;
            }
        }
        y = drawModelDiscovery(store, x, y, colw);
        y = settingSection(x, y, colw, "CHAT ENGINE");
        // CHAT ENGINE: the server brain (default + recommended) vs the retired local fallback. IMPORTANT COPY
        // LESSON: in client mode the SERVER brain STILL runs every tool on THIS machine (delegation) — the old
        // label sold "tools in your environment" as the LOCAL option's advantage, which misled the user into
        // opting out of the server path right after it became the primary one.
        {
            const cur = blk_ce: {
                store.lock();
                defer store.unlock();
                break :blk_ce store.settings.server_chat;
            };
            // Full-row hit area: the label sits well past the 18px box, so a 22px-wide rect made only the tiny box
            // clickable — clicking the label did nothing, which read as a "stuck" / policy-blocked switch.
            // CONTRACT: t.checkbox returns TRUE ON CLICK (the caller flips), NOT the new value. The previous
            // shape here (`nv = t.checkbox(...); if (nv != cur)`) treated the click flag as the value — so every
            // UN-clicked frame with the box CHECKED saw nv(false) != cur(true) and FORCED server_chat off:
            // opening Settings silently killed server mode, and turning it on lasted exactly one frame. That
            // was the whole "cannot click the input on or off / stuck in client mode" bug.
            if (t.checkbox(.{ .x = x, .y = y, .width = colw, .height = 22 }, t.z("Use server chat (recommended)", .{}), cur)) {
                const nv = !cur;
                store.lock();
                store.settings.server_chat = nv;
                store.unlock();
                store.pushChatCmd(store_mod.mkChatCmd(.save_settings, "", ""));
                store.pushNotif(if (nv) "Chat: server brain" else "Chat: local fallback engine", if (nv) "the brain runs in the backend; every tool still executes on this machine" else "the RETIRED local engine - use only if the server is unreachable", if (nv) 1 else 0);
            }
            y += 30;
            y = helpPara("Tools run on this machine. Turn this off only to use the legacy local fallback.", x, y, colw) + 16;
        }
        y = helpPara("Local chats appear only in local mode. Both modes share memory and tasks. When you switch back, tasks use Agent Garrett.", x, y, colw);
        y += 8;
    }
    if (ui.settings_page == 3) {
        y = drawDatasets(store, x, y, colw);
    }
    y += 16;
    // content height for next frame's scroll clamp (add back the offset this frame subtracted)
    ui.settings_h = (y + 24 + ui.settings_scroll) - body.y;
    rl.endScissorMode();
    t.setInteractionClip(null);
    if (ui.settings_page == app_page or ui.settings_page == 1 or ui.settings_page == credits_page) {
        var scroll_view = body;
        if (ui.settings_page != app_page) scroll_view.width += 14;
        ui.settings_scroll = vScrollbar(scroll_view, ui.settings_h + 24, ui.settings_scroll, &ui.settings_drag, &ui.settings_grab);
    } else ui.settings_drag = false;

    // draw the open chat dropdown LAST so its option list sits on top of the fields below it (and outside
    // the page scissor — a list flipped upward may poke above the body rect). Unblock first so the option
    // rows themselves are clickable (they were covered by the block during the form above).
    t.setBlockClicks(false);
    flushChatDropdown(store);
}

/// The catalog provider indices usable as a BYOK cloud chat provider: needs a key AND a real https base
/// (skips ollama/local, cloudflare-resolved, and mock). Fills `out`, returns the count.
fn byokProviderList(out: *[catalog.providers.len]usize) usize {
    var n: usize = 0;
    for (catalog.providers, 0..) |p, i| {
        if (n >= out.len) break;
        if (p.needs_key and std.mem.startsWith(u8, p.base_url, "http")) {
            out[n] = i;
            n += 1;
        }
    }
    return n;
}

/// Render one MODEL-TRIO override role's provider/model/key controls (thinking or prompting) below the base
/// (coding) block, reusing the same selector/textField widgets via the role's own DdKinds + key Field. Returns
/// the new y. Supports Local + BYOK (a custom endpoint stays a coding-only option). role is 1 (thinking) or 2.
fn chatRolePanel(store: *Store, x: f32, y_in: f32, colw: f32, half: f32, ol_n: usize, role: u8, title: [:0]const u8, sub: [:0]const u8, dd_prov: DdKind, dd_byok: DdKind, dd_model: DdKind, key_field: *Ui.Field, key_focus: Ui.Focus) f32 {
    var y = y_in;
    var kind: u8 = 0;
    var byok: u8 = 0;
    var modelbuf: [96]u8 = undefined;
    var model_n: usize = 0;
    var keyn: usize = 0;
    var role_set = false;
    {
        store.lock();
        defer store.unlock();
        const s = &store.settings;
        role_set = s.roleSet(role);
        kind = s.kindFor(role);
        byok = s.byokFor(role);
        const m = s.modelStrFor(role);
        model_n = @min(m.len, modelbuf.len);
        @memcpy(modelbuf[0..model_n], m[0..model_n]);
        keyn = s.keyLenFor(role);
    }
    t.hline(@intFromFloat(x), @intFromFloat(y), @intFromFloat(colw), t.border);
    y += 10;
    t.text(title, @intFromFloat(x), @intFromFloat(y), 12, t.comment);
    t.text(sub, @intFromFloat(x + 130), @intFromFloat(y), 11, t.comment);
    y += 20;
    // PROVIDER selector. An UNSET role INHERITS the coding model (whatever it is — including a custom endpoint):
    // shown as "— same as coding". Picking Local or BYOK from the dropdown gives the role its OWN provider
    // (setKindFor marks it configured). kind==2 (Custom URL) is only reachable for a role via a hand-edit; the
    // dropdown offers Local/BYOK only, so a role can never be freshly pointed at an unrepresentable endpoint.
    const kind_lbl: [:0]const u8 = if (!role_set) t.z("— same as coding", .{}) else switch (kind) {
        1 => t.z("BYOK (cloud key)", .{}),
        2 => t.z("Custom URL (from coding)", .{}),
        else => t.z("Local (Ollama)", .{}),
    };
    selector(.{ .x = x, .y = y, .width = half, .height = 48 }, t.z("PROVIDER", .{}), kind_lbl, dd_prov);
    if (!role_set) {
        t.text(t.z("inherits the coding model above — pick a provider to give this role its own", .{}), @intFromFloat(x + half + 10), @intFromFloat(y + 18), 11, t.comment);
        return y + 58;
    }
    if (kind == 1) {
        const p = &catalog.providers[@min(byok, catalog.providers.len - 1)];
        selector(.{ .x = x + half + 10, .y = y, .width = half, .height = 48 }, t.z("CLOUD PROVIDER", .{}), t.zs(p.label), dd_byok);
    }
    y += 58;
    // MODEL dropdown + an availability hint on the right
    const model_disp: []const u8 = if (model_n > 0) modelbuf[0..model_n] else "(pick a model)";
    selector(.{ .x = x, .y = y, .width = half, .height = 48 }, t.z("MODEL", .{}), model_disp, dd_model);
    if (kind == 1) {
        const p = &catalog.providers[@min(byok, catalog.providers.len - 1)];
        drawModelsHint(store, p, x + half + 10, y + 18);
    } else if (kind == 0) {
        const hint = if (ol_n > 0) t.z("{d} installed models plus the catalog", .{ol_n}) else t.z("Ollama not detected. Showing the full catalog.", .{});
        t.text(hint, @intFromFloat(x + half + 10), @intFromFloat(y + 18), 11, t.comment);
    }
    y += 58;
    if (kind == 1) return drawModelKey(store, x, y, colw, role, kind, byok, modelbuf[0..model_n], keyn != 0, key_field, key_focus);
    return y;
}

fn wipeModelKey(f: *Ui.Field) void {
    std.crypto.secureZero(u8, &f.buf);
    f.clear();
}

fn discardModelKeys() void {
    for ([_]*Ui.Field{ &ui.s_ckey, &ui.s_tkey, &ui.s_pkey }) |f| wipeModelKey(f);
    ui.clear_keys_confirm = false;
    switch (ui.focus) {
        .s_ckey, .s_tkey, .s_pkey => ui.focus = .none,
        else => {},
    }
}

fn drawModelKey(store: *Store, x: f32, y0: f32, w: f32, role: u8, kind: u8, byok: u8, model: []const u8, saved: bool, f: *Ui.Field, focus: Ui.Focus) f32 {
    const p = &catalog.providers[@min(byok, catalog.providers.len - 1)];
    const provider = if (kind == 2) "Custom endpoint" else if (std.mem.eql(u8, p.key, "openai")) "OpenAI" else p.label;
    const title = t.z("{s} {s}", .{ provider, if (kind == 1 and p.needs_account) "API token" else "API key" });
    var slot: [40]u8 = undefined;
    store.lock();
    const s = &store.settings;
    const ready = kind == s.kindFor(role) and byok == s.byokFor(role) and
        (kind != 2 or std.mem.eql(u8, ui.s_url.str(), s.chatBase()));
    const slug = chat_mod.roleKeySlug(&slot, s, role);
    store.unlock();
    const label = if (saved) "Replace key" else "Save key";
    const bw = t.btnW(label, t.FIELD_H) + 12;
    const narrow = w < bw + 200;
    const pad: f32 = 12;
    const inner = @max(1, w - 2 * pad);
    var y = y0 + pad;
    const top = y + t.textH(13) + 8;
    const bottom = top + t.FIELD_H + (if (narrow) t.FIELD_H + 6 else 0) + pad;
    const panel = t.Rect{ .x = x, .y = y0, .width = w, .height = bottom - y0 };
    t.panelBordered(panel, t.bg_dark, if (ui.focus == focus) t.blue else t.border);
    const status: [:0]const u8 = if (saved) "Saved" else "Unsaved";
    const status_w: f32 = @floatFromInt(t.measure(status, 12));
    t.textClip(t.z("{s}  /  {s}", .{ title, model }), @intFromFloat(x + pad), @intFromFloat(y), 13, t.fg, @intFromFloat(@max(1, inner - status_w - 8)));
    t.text(status, @intFromFloat(x + w - pad - status_w), @intFromFloat(y), 12, if (saved) t.green else t.comment);
    const fw = if (narrow) inner else inner - bw - 8;
    const hint = if (saved) t.z("Paste a new {s} to replace it", .{title}) else t.z("Paste your {s} here", .{title});
    const input = t.Rect{ .x = x + pad, .y = top, .width = fw, .height = t.FIELD_H };
    if (ready and slug.len > 0) {
        textField(input, f, ui.focus == focus, hint, focus);
    } else {
        t.textClip("Save your endpoint first.", @intFromFloat(input.x), @intFromFloat(top + 8), 13, t.comment, @intFromFloat(fw));
    }
    const key = std.mem.trim(u8, f.str(), " \r\n\t");
    const valid = ready and slug.len > 0 and key.len > 0 and key.len <= s.chat_key.len;
    const action = t.Rect{ .x = if (narrow) x + pad else input.x + fw + 8, .y = if (narrow) top + t.FIELD_H + 6 else top, .width = @min(bw, inner), .height = t.FIELD_H };
    const click = t.buttonSolid(action, label, t.blue, valid);
    if (valid and (click or (ui.focus == focus and rl.isKeyPressed(.enter)))) {
        if (store.tryPushChatCmd(store_mod.mkChatCmd(.save_key, slug, key))) {
            wipeModelKey(f);
            ui.focus = .none;
            ui.clear_keys_confirm = false;
        } else store.pushNotif("Key not saved", "The app is busy. Please try again.", 2);
    }
    y = bottom + 6;
    if (key.len > s.chat_key.len) y = helpPara("This key is too long. The limit is 192 bytes.", x, y, w) + 6;
    if (kind == 1 and std.mem.eql(u8, p.key, "huggingface")) y = helpPara("Use a fine-grained token with Inference Providers access.", x, y, w) + 6;
    return y + 6;
}

fn drawClearModelKeys(store: *Store, x: f32, y0: f32, w: f32) f32 {
    var y = y0;
    if (ui.clear_keys_confirm) {
        y = helpPara("Remove all saved model API keys from this computer, including custom endpoints? Your account logins will stay connected.", x, y, w) + 8;
        var row = ChoiceRow{ .x = x, .y = y, .width = w };
        if (t.buttonSolid(row.next(t.btnW("Confirm clear", t.rowH())), "Confirm clear", t.red, true)) {
            if (store.tryPushChatCmd(store_mod.mkChatCmd(.clear_model_keys, "", ""))) {
                discardModelKeys();
            } else store.pushNotif("Keys not cleared", "The app is busy. Please try again.", 2);
        }
        if (t.button(row.next(t.btnW("Cancel", t.rowH())), "Cancel", t.blue, true)) ui.clear_keys_confirm = false;
        return row.bottom() + 12;
    }
    const bw = @min(w, t.btnW("Clear all keys", t.BTN_MD) + 10);
    if (t.button(.{ .x = x, .y = y, .width = bw, .height = t.BTN_MD }, "Clear all keys", t.red, true))
        ui.clear_keys_confirm = true;
    const stacked = w < bw + 260;
    const dx = if (stacked) 0 else bw + 14;
    const end = helpPara("Model API keys are saved on this computer and shared by roles using the same provider.", x + dx, y + (if (stacked) t.BTN_MD + 6 else 6), @max(1, w - dx));
    return @max(y + t.BTN_MD, end) + 12;
}

fn setChatModel(store: *Store, role: u8, model: []const u8) void {
    store.lock();
    setChatModelLocked(store, role, model);
    store.unlock();
}

/// Caller MUST hold store.lock(). Copies `model` into the given trio role's model field (0 base/coding).
fn setChatModelLocked(store: *Store, role: u8, model: []const u8) void {
    store.settings.setModelFor(role, model);
}

/// Keep the selected model visible across discovery changes, followed by
/// live results and the full catalog. Names point into the caller's snapshot.
fn addModelChoice(labels: [][]const u8, count: *usize, name: []const u8) void {
    if (name.len == 0) return;
    for (labels[0..count.*]) |id| if (std.mem.eql(u8, id, name)) return;
    labels[count.*] = name;
    count.* += 1;
}

test "current, discovered and catalog models are all selectable without duplicate rows" {
    var labels: [4][]const u8 = undefined;
    var count: usize = 0;
    for ([_][]const u8{ "my-saved", "live", "my-saved", "", "catalog", "live" }) |id| addModelChoice(&labels, &count, id);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("my-saved", labels[0]);
    try std.testing.expectEqualStrings("live", labels[1]);
    try std.testing.expectEqualStrings("catalog", labels[2]);
}

/// Render + apply the open chat dropdown (PROVIDER / CLOUD PROVIDER / MODEL) on top of the Settings form, for
/// whichever MODEL-TRIO role owns it (open_dd encodes the role: chat_* = coding/base, think_* = thinking,
/// prompt_* = prompting). Selections apply live AND persist, and switching provider re-selects a valid model —
/// so no role can be left pointing a cloud provider at a local model (the "BYOK breaks" trap).
fn flushChatDropdown(store: *Store) void {
    if (ui.open_dd == .chat_model and !privateMode(store)) return flushRouteStyles(store);
    const role: u8 = switch (ui.open_dd) {
        .chat_provider, .chat_byok, .chat_model => 0,
        .think_provider, .think_byok, .think_model => 1,
        .prompt_provider, .prompt_byok, .prompt_model => 2,
        else => return,
    };
    const Which = enum { provider, byok, model };
    const which: Which = switch (ui.open_dd) {
        .chat_provider, .think_provider, .prompt_provider => .provider,
        .chat_byok, .think_byok, .prompt_byok => .byok,
        else => .model, // one of the three *_model kinds (the switch above already filtered non-chat)
    };
    // snapshot the state the list needs (for the ROLE that owns the open dropdown)
    store.lock();
    const already_set = store.settings.roleSet(role);
    const kind = store.settings.kindFor(role);
    const byok = store.settings.byokFor(role);
    var models: [store_mod.MAX_OLLAMA_MODELS]store_mod.OllamaModel = undefined;
    const ol_n = store.ollama_model_count;
    @memcpy(models[0..ol_n], store.ollama_models[0..ol_n]);
    var cur_model: [96]u8 = undefined;
    const cm = store.settings.modelStrFor(role);
    const cur_model_n = cm.len;
    @memcpy(cur_model[0..cur_model_n], cm[0..cur_model_n]);
    // live Cloudflare model list (stack-local copy, so its slices are valid through drawList below)
    var cf_models: [store_mod.MAX_CF_MODELS][96]u8 = undefined;
    var cf_lens: [store_mod.MAX_CF_MODELS]u8 = undefined;
    const cf_n = store.cf_model_count;
    @memcpy(cf_models[0..cf_n], store.cf_models[0..cf_n]);
    @memcpy(cf_lens[0..cf_n], store.cf_model_lens[0..cf_n]);
    store.unlock();

    var labels: [catalog.CHAT_MENU_ROWS + @max(store_mod.MAX_CF_MODELS, store_mod.MAX_OLLAMA_MODELS) + 1][]const u8 = undefined;
    var count: usize = 0;
    var current: usize = 0;
    var byok_idx: [catalog.providers.len]usize = undefined;
    var byok_n: usize = 0;

    switch (which) {
        .provider => {
            labels[0] = "Local (Ollama)";
            labels[1] = "BYOK (cloud key)";
            labels[2] = "Custom URL";
            count = if (role == 0) 3 else 2; // override roles: Local/BYOK only (a custom endpoint uses the coding model)
            current = @min(kind, if (role == 0) @as(u8, 2) else @as(u8, 1));
        },
        .byok => {
            byok_n = byokProviderList(&byok_idx);
            for (0..byok_n) |i| {
                labels[i] = catalog.providers[byok_idx[i]].label;
                if (byok_idx[i] == byok) current = i;
            }
            count = byok_n;
        },
        .model => {
            addModelChoice(&labels, &count, cur_model[0..cur_model_n]);
            const prov = if (kind == 1) &catalog.providers[@min(byok, catalog.providers.len - 1)] else &catalog.providers[2];
            if (kind == 0) {
                for (0..ol_n) |i| addModelChoice(&labels, &count, models[i].nameStr());
            } else if (prov.needs_account) {
                for (0..cf_n) |i| addModelChoice(&labels, &count, cf_models[i][0..cf_lens[i]]);
            }
            if (kind != 2) for (prov.models) |m| addModelChoice(&labels, &count, m.id);
        },
    }

    const chosen = drawList(ui.dd_rect, labels[0..count], current) orelse return;
    ui.open_dd = .none;
    if (already_set and chosen == current) return;
    if (which != .model) {
        const field = switch (role) {
            1 => &ui.s_tkey,
            2 => &ui.s_pkey,
            else => &ui.s_ckey,
        };
        wipeModelKey(field);
        ui.clear_keys_confirm = false;
        ui.focus = .none;
    }
    // Switching provider re-selects a valid default model so no role can point a cloud provider at a local
    // model (the "BYOK breaks" trap). All model strings below are either catalog-static or slices into the
    // STACK-local `models` snapshot — never a slice into the shared Store held past an unlock. Provider+model
    // must change ATOMICALLY (one lock). Writing an override role's fields marks it configured (set=true).
    switch (which) {
        .provider => {
            const newkind: u8 = @intCast(chosen);
            store.lock();
            store.settings.cf_default = 2;
            store.settings.setKindFor(role, newkind);
            if (role == 0 and (kind == 2 or newkind == 2)) {
                // Ollama and custom servers must never inherit each other's address.
                store.settings.chat_base_len = 0;
                ui.s_url.clear();
                if (newkind == 2) {
                    ui.s_model.clear();
                    store.settings.setModelFor(0, "");
                }
            }
            if (newkind == 0) {
                setChatModelLocked(store, role, if (ol_n > 0) models[0].nameStr() else catalog.defaults.local_model);
            } else if (newkind == 1) {
                const p = &catalog.providers[@min(byok, catalog.providers.len - 1)];
                if (p.needs_account and cf_n > 0) setChatModelLocked(store, role, cf_models[0][0..cf_lens[0]]) else if (p.models.len > 0) setChatModelLocked(store, role, p.models[0].id);
            }
            store.unlock();
        },
        .byok => {
            const newbyok: u8 = @intCast(byok_idx[chosen]);
            store.lock();
            store.settings.cf_default = 2;
            store.settings.setByokFor(role, newbyok);
            const p = &catalog.providers[newbyok];
            if (p.needs_account and cf_n > 0) setChatModelLocked(store, role, cf_models[0][0..cf_lens[0]]) else if (p.models.len > 0) setChatModelLocked(store, role, p.models[0].id);
            store.unlock();
        },
        .model => setChatModel(store, role, labels[chosen]),
    }
    if (!store.tryPushChatCmd(store_mod.mkChatCmd(.save_settings, "", "")))
        store.pushNotif("Model not saved", "The app is busy. Select the model again in a moment.", 2);
}

// -------------------------------------------------------------------------------- shared widgets

/// Greedy word-wrap `s` into `out` display lines at pixel width `maxw` (font size 13). Accumulates single-glyph
/// widths (O(n), no O(n^2) re-measure) and breaks at the last space that fits. Returns the line count.
fn wrapInto(s: []const u8, maxw: f32, out: [][]const u8) usize {
    // HARD newlines first: each '\n' (shift+enter) ends a visual line, and a run of them makes blank lines —
    // the field stores '\n' literally, and splitting here keeps the per-line slices newline-free so the
    // renderer (foldAscii) never folds a '\n' into a space. Each segment is then width-wrapped.
    var n: usize = 0;
    var a: usize = 0; // start of the current hard line
    while (n < out.len) {
        var e = a;
        while (e < s.len and s[e] != '\n') e += 1;
        n += wrapSegment(s, a, e, maxw, out[n..]);
        if (e >= s.len) break; // last hard line consumed
        a = e + 1; // step past the '\n'; a trailing "\n" leaves a == s.len → one more (empty) segment next pass
    }
    return n;
}

/// Width-wrap the hard-line segment s[a..e] into sub-slices of `s`, appending to `out`. Always emits at least
/// one slice — an empty segment (a blank line) becomes a single empty slice pointing at its own offset in `s`
/// (so lineOff's pointer math resolves the caret onto it). Returns the count appended.
fn wrapSegment(s: []const u8, a: usize, e: usize, maxw: f32, out: [][]const u8) usize {
    if (out.len == 0) return 0;
    if (a >= e) {
        out[0] = s[a..a]; // blank line — a real slice into the buffer, not "" (whose ptr is elsewhere)
        return 1;
    }
    var n: usize = 0;
    var ls: usize = a;
    var i: usize = a;
    // Measure whole candidate LINES (word by word), not single chars — t.measure includes inter-char spacing,
    // so summing single-char widths underestimates and lines overflow the box.
    while (i < e and n < out.len) {
        var we = i; // extend through the next word + its trailing spaces
        while (we < e and s[we] != ' ') we += 1;
        while (we < e and s[we] == ' ') we += 1;
        const w: f32 = @floatFromInt(t.measure(t.zs(s[ls..we]), 13));
        if (w <= maxw) {
            i = we;
            continue;
        }
        if (i > ls) { // the line has content before this word — break there, retry the word on the next line
            out[n] = s[ls..i];
            n += 1;
            ls = i;
            continue;
        }
        // a single word is wider than the whole line — hard-break it by character
        var j = ls + 1;
        while (j < e and @as(f32, @floatFromInt(t.measure(t.zs(s[ls .. j + 1]), 13))) <= maxw) j += 1;
        out[n] = s[ls..j];
        n += 1;
        ls = j;
        i = j;
    }
    if (ls < e and n < out.len) {
        out[n] = s[ls..e];
        n += 1;
    }
    return n;
}

/// Pixel width of a raw piece of a field, measured the same way it is DRAWN (t.zs folds non-ASCII), so the caret and
/// the selection line up with the rendered glyphs.
fn fieldPx(s: []const u8) f32 {
    return if (s.len == 0) 0 else @floatFromInt(t.measure(t.zs(s), 13));
}

/// The rows `f` wraps into at `w`. Kept until the text, the width or the typeface changes, for the keys and the drawing
/// alike.
var row_cuts: [textedit.CAP + 1][]const u8 = undefined;
var row_list: [textedit.CAP + 1]textedit.Row = undefined;
var row_key: struct { f: ?*const Ui.Field = null, text: u64 = 0, w: f32 = 0, face: i32 = 0, n: usize = 0 } = .{};

fn rowsOf(f: *const Ui.Field, w: f32) []const textedit.Row {
    const text = std.hash.Wyhash.hash(f.len, f.str());
    const face = t.measure("The quick brown fox jumps over 13", 13);
    if (row_key.f == f and row_key.text == text and row_key.w == w and row_key.face == face) return row_list[0..row_key.n];
    const n = wrapInto(f.str(), w, &row_cuts);
    for (row_cuts[0..n], 0..) |cut, i| {
        const a = @intFromPtr(cut.ptr) - @intFromPtr(&f.buf); // every cut is a slice of the buffer, the empty ones too
        row_list[i] = .{ .a = a, .b = a + cut.len, .soft = false };
        if (i > 0) row_list[i - 1].soft = a > 0 and row_list[i - 1].b == a;
    }
    row_key = .{ .f = f, .text = text, .w = w, .face = face, .n = n };
    return row_list[0..n];
}

/// The mouse in the input that has the keyboard: where the press began, and what it selects by (one input at a time).
var held: textedit.Pick = .{};
var pick_slid: f64 = 0; // when a drag past the edge last moved the view

/// A drag past the edge moves on at a readable pace, not once a frame.
fn pickSlides() bool {
    ui.input_active = true;
    if (rl.getTime() - pick_slid < 0.05) return false;
    pick_slid = rl.getTime();
    return true;
}

/// The mouse button in an input: `at` is the place in the text under the pointer.
fn pickText(r: t.Rect, f: *Ui.Field, which: Ui.Focus, at: usize) void {
    if (t.hovering(r) and rl.isMouseButtonPressed(.left) and ui.open_dd == .none) {
        const had = ui.focus == which;
        ui.focus = which;
        const mp = rl.getMousePosition();
        held.press(f, at, had and (rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift)), .{ mp.x, mp.y }, rl.getTime());
        ui.input_active = true;
    } else if (held.f == f) {
        if (ui.focus == which and rl.isMouseButtonDown(.left)) {
            held.drag(f, at);
            ui.input_active = true;
        } else {
            if (f.selRange() == null) f.sel = null;
            held.f = null;
        }
    }
}

/// When the caret last moved: it shows at once there and blinks from then on.
var caret_since: f64 = 0;
var caret_was: [3]usize = .{ 0, 0, 0 };

fn caretShows(f: *const Ui.Field) bool {
    const now: [3]usize = .{ @intFromPtr(f), f.cur, f.len };
    if (!std.mem.eql(usize, &now, &caret_was)) {
        caret_was = now;
        caret_since = rl.getTime();
    }
    return @mod(rl.getTime() - caret_since, 1.0) < 0.5;
}

/// The height of a row in a box of several.
fn areaRowH() f32 {
    return @max(18, @ceil(t.textH(13)) + 3);
}

/// An input of several rows: it wraps the text, scrolls when there is more than fits (the wheel, or the caret leaving the
/// view), and takes the mouse as any text box does. editField has the keys; this has the pixels. `top_pad` is kept free
/// above the text, for the composer's image.
fn textArea(r: t.Rect, f: *Ui.Field, focused: bool, placeholder: [:0]const u8, which: Ui.Focus, top_pad: f32) void {
    if (which != .c_input) t.panelBordered(r, t.bg, if (focused) t.blue else t.border);
    if (t.hovering(r) and ui.open_dd == .none) t.wantCursor(.ibeam);
    f.clampCur();
    const inner_x: i32 = @intFromFloat(r.x + 10);
    const line_h = areaRowH();
    const text_top: f32 = r.y + 8 + top_pad;
    const shown: usize = @intFromFloat(@max(1, @floor((r.height - top_pad - 12) / line_h)));
    f.wrap_w = @max(1, r.width - 24);
    const rows = rowsOf(f, f.wrap_w);
    if (rows.len > shown and t.hovering(r) and ui.open_dd == .none) {
        const wheel = rl.getMouseWheelMove();
        if (wheel != 0) f.top = @intFromFloat(@max(0, @as(f32, @floatFromInt(f.top)) - @round(wheel * 3)));
    }
    f.follow(rows, shown);
    {
        const mp = rl.getMousePosition();
        var row = @floor((mp.y - text_top) / line_h);
        const last: f32 = @floatFromInt(shown - 1);
        if (held.f == f and (row < 0 or row > last)) {
            row = if (pickSlides()) std.math.clamp(row, -1, last + 1) else std.math.clamp(row, 0, last);
        } else row = std.math.clamp(row, 0, last);
        const i: usize = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(f.top)) + row, 0, @as(f32, @floatFromInt(rows.len - 1))));
        const at = rows[i].a + textedit.colAt(f.buf[rows[i].a..rows[i].b], mp.x - @as(f32, @floatFromInt(inner_x)), fieldPx);
        pickText(r, f, which, @min(at, f.rowEnd(rows[i])));
    }
    f.follow(rows, shown);
    if (f.len == 0) t.textClip(placeholder, inner_x, @intFromFloat(text_top), 13, t.fg_dim, @intFromFloat(@max(1, r.width - 24)));
    var yy: f32 = text_top;
    for (rows[f.top..@min(rows.len, f.top + shown)]) |row| {
        if (focused) if (f.selRange()) |rg| {
            const lo = @max(rg[0], row.a);
            const hi = @min(rg[1], row.b);
            // a selected line end shows as a little width, so an empty line in the selection is seen
            const past: f32 = if (!row.soft and rg[0] <= row.b and rg[1] > row.b) 6 else 0;
            if (lo < hi or past > 0) {
                const x0 = fieldPx(f.buf[row.a..@min(lo, row.b)]);
                const x1 = fieldPx(f.buf[row.a..@max(hi, row.a)]) + past;
                t.fillRect(inner_x + @as(i32, @intFromFloat(x0)), @intFromFloat(yy - 1), @intFromFloat(@max(2, x1 - x0)), @intFromFloat(line_h - 1), t.bg_sel);
            }
        };
        t.text(t.zs(f.buf[row.a..row.b]), inner_x, @intFromFloat(yy), 13, t.fg);
        yy += line_h;
    }
    const caret_row = textedit.rowOf(rows, f.cur);
    if (focused and caretShows(f) and caret_row >= f.top and caret_row < f.top + shown) {
        const advance: i32 = @intFromFloat(fieldPx(f.buf[rows[caret_row].a..f.cur]));
        // At the start of a row, blink in the padding so the placeholder or first letter stays clear.
        const caret_w = 2;
        const caret_x = if (advance == 0) inner_x - caret_w - 1 else inner_x + advance + 1;
        const caret_h: i32 = @intFromFloat(@min(t.textH(13), line_h - 1));
        t.fillRect(caret_x, @intFromFloat(text_top + @as(f32, @floatFromInt(caret_row - f.top)) * line_h), caret_w, caret_h, t.blue);
    }
    if (rows.len > shown) { // how much of the text is in view, and where
        const track = @as(f32, @floatFromInt(shown)) * line_h;
        const all: f32 = @floatFromInt(rows.len);
        const thumb = @max(12, track * @as(f32, @floatFromInt(shown)) / all);
        const at = text_top + (track - thumb) * @as(f32, @floatFromInt(f.top)) / @as(f32, @floatFromInt(rows.len - shown));
        t.fillRect(@intFromFloat(r.x + r.width - 7), @intFromFloat(at), 3, @intFromFloat(thumb), t.withAlpha(t.comment, 140));
    }
}

fn textField(r: t.Rect, f: *Ui.Field, focused: bool, placeholder: [:0]const u8, which: Ui.Focus) void {
    t.panelBordered(r, t.bg, if (focused) t.blue else t.border);
    if (t.hovering(r) and ui.open_dd == .none) t.wantCursor(.ibeam);
    f.clampCur();
    const mask: [textedit.CAP]u8 = @splat('*');
    const shown = switch (which) {
        .s_garrett, .web_password, .s_ckey, .s_tkey, .s_pkey => mask[0..f.len],
        else => f.str(),
    };
    const inner_x: i32 = @intFromFloat(r.x + 10);
    const inner_y: i32 = @intFromFloat(r.y + (r.height - t.textH(13)) / 2);
    const inner_w = @max(1, r.width - 20);
    if (focused) f.slide(shown, inner_w - 3, fieldPx) else f.left = 0;
    // Don't grab focus while a dropdown is open: its option list is drawn OVER the fields below it, so a click
    // meant for a dropdown item would otherwise fall through and focus the input underneath. The open dropdown
    // owns the click; drawList closes it on an outside-click.
    {
        const px = rl.getMousePosition().x - @as(f32, @floatFromInt(inner_x));
        const over = held.f == f and (px < 0 or px > inner_w);
        const at = if (over and !pickSlides()) f.cur else if (px < 0) f.prevCp(f.left) else f.left + textedit.colAt(shown[f.left..], @min(px, inner_w + 12), fieldPx);
        pickText(r, f, which, at);
    }
    if (f.len == 0 and !focused) {
        t.text(placeholder, inner_x, inner_y, 13, t.comment);
    } else if (!focused) {
        t.textClip(shown, inner_x, inner_y, 13, t.fg, @intFromFloat(inner_w));
    } else {
        f.slide(shown, inner_w - 3, fieldPx);
        const view = shown[f.left..];
        const fit = view[0..textedit.colFit(view, inner_w, fieldPx)];
        if (f.selRange()) |rg| {
            const lo = @max(rg[0], f.left) - f.left;
            const hi = @min(@max(rg[1], f.left) - f.left, fit.len);
            if (lo < hi) {
                const x0 = fieldPx(fit[0..lo]);
                t.fillRect(inner_x + @as(i32, @intFromFloat(x0)), inner_y - 1, @intFromFloat(@max(2, fieldPx(fit[0..hi]) - x0)), 17, t.bg_sel);
            }
        }
        t.text(t.zs(fit), inner_x, inner_y, 13, t.fg);
        if (caretShows(f)) t.fillRect(inner_x + @as(i32, @intFromFloat(fieldPx(shown[f.left..f.cur]))) + 1, inner_y, 2, 15, t.blue);
    }
}

fn drawToasts(store: *Store) void {
    store.lock();
    const now = rl.getTime();
    const n = store.notif_count;
    var shown: [4]store_mod.Notif = undefined;
    var sh: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = (store.notif_head + i) % store.notifs.len;
        if (store.notifs[idx].born_s == 0) store.notifs[idx].born_s = now;
        if (now - store.notifs[idx].born_s < 5.0 and sh < shown.len) {
            shown[sh] = store.notifs[idx];
            sh += 1;
        }
    }
    store.unlock();
    const sw: f32 = @floatFromInt(rl.getScreenWidth());
    const shh: f32 = @floatFromInt(rl.getScreenHeight());
    var yy = shh - 16;
    var k: usize = sh;
    while (k > 0) {
        k -= 1;
        const tn = &shown[k];
        const w: f32 = 320;
        const h: f32 = 56;
        yy -= h + 8;
        const r = t.Rect{ .x = sw - w - 16, .y = yy, .width = w, .height = h };
        const accent = switch (tn.accent) {
            1 => t.green,
            2 => t.orange,
            else => t.blue,
        };
        t.panelBordered(r, t.bg_hl, t.withAlpha(accent, 170));
        t.fillRect(@intFromFloat(r.x), @intFromFloat(r.y + 8), 3, @intFromFloat(h - 16), accent);
        t.textClip(tn.titleStr(), @intFromFloat(r.x + 16), @intFromFloat(r.y + 10), 13, t.fg, @intFromFloat(w - 28));
        t.textClip(tn.bodyStr(), @intFromFloat(r.x + 16), @intFromFloat(r.y + 31), 11, t.fg_dim, @intFromFloat(w - 28));
    }
}

// ---------------------------------------------------------------------------
// tests — the FIRST for this file (7.9k lines, zero until now). Most of it genuinely needs a window,
// but the small pure helpers underneath the drawing do not, and they are exactly where quiet bugs
// live: modular index arithmetic, byte/count formatting, and a clock formatter that already had one
// signed-rendering bug fixed in it. See harness/TESTING.md.
// ---------------------------------------------------------------------------

test "fmtSize: the tenths digit is exact, not an approximated divisor" {
    // The bug this pins: the divisor was `105 * 1024` (107520) where a tenth of a MiB is 104857.6,
    // so every fraction read one low and 1.5 MiB showed as "1.4M".
    try std.testing.expectEqualStrings("0b", fmtSize(0));
    try std.testing.expectEqualStrings("512b", fmtSize(512));
    try std.testing.expectEqualStrings("1k", fmtSize(1024));
    try std.testing.expectEqualStrings("1023k", fmtSize(1024 * 1024 - 1024));
    try std.testing.expectEqualStrings("1.0M", fmtSize(1024 * 1024));
    try std.testing.expectEqualStrings("1.5M", fmtSize(1024 * 1024 * 3 / 2)); // was "1.4M"
    try std.testing.expectEqualStrings("2.5M", fmtSize(1024 * 1024 * 5 / 2));

    // The tenths digit stays a SINGLE digit at every boundary — the failure mode of the obvious
    // repair (`/ (1024*1024/10)`), which renders "1.10M" just below 2 MiB.
    var sz: u64 = 1024 * 1024;
    while (sz < 4 * 1024 * 1024) : (sz += 9973) { // a prime-ish stride, so boundaries are not skipped
        const s = fmtSize(sz);
        const dot = std.mem.indexOfScalar(u8, s, '.') orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), s.len - dot - 2); // exactly one digit before 'M'
    }
}

test "fmtCount: k/M thresholds and the single fraction digit" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", fmtCount(0, &b));
    try std.testing.expectEqualStrings("999", fmtCount(999, &b));
    try std.testing.expectEqualStrings("1.0k", fmtCount(1000, &b));
    try std.testing.expectEqualStrings("1.5k", fmtCount(1500, &b));
    try std.testing.expectEqualStrings("999.9k", fmtCount(999_999, &b));
    try std.testing.expectEqualStrings("1.0M", fmtCount(1_000_000, &b));
    try std.testing.expectEqualStrings("12.3M", fmtCount(12_345_678, &b));
    // A buffer too small degrades to "?" rather than writing past it or panicking.
    var tiny: [2]u8 = undefined;
    try std.testing.expectEqualStrings("?", fmtCount(12_345_678, &tiny));
}

test "wrap: cycling an index forward and back, including both edges" {
    try std.testing.expectEqual(@as(usize, 1), wrap(0, 1, 3));
    try std.testing.expectEqual(@as(usize, 2), wrap(1, 1, 3));
    try std.testing.expectEqual(@as(usize, 0), wrap(2, 1, 3)); // past the end -> first
    try std.testing.expectEqual(@as(usize, 2), wrap(0, -1, 3)); // before the start -> last
    try std.testing.expectEqual(@as(usize, 0), wrap(1, -1, 3));
    // NOTE for a future caller: `n` must be non-zero. The only call site passes a comptime 3-element
    // array, so this is not reachable today — but `wrap(0, -1, 0)` would evaluate `n - 1` and
    // underflow. If this helper ever takes a runtime-sized list, guard n == 0 at the call or here.
}

test "fmtConvWhen: today is a clock, this week is a weekday, older is a date" {
    // Clock-anchored: `now_s` and `tz` are parameters, so this cannot drift with the wall clock or
    // the machine's timezone (harness/TESTING.md).
    var b: [32]u8 = undefined;
    const day0 = 19_000 * 86400; // an arbitrary epoch day, UTC midnight
    const now = day0 + 12 * 3600; // midday

    try std.testing.expectEqualStrings("", fmtConvWhen(0, now, 0, &b)); // never-written
    // Same day -> HH:MM, zero-padded and UNSIGNED. A signed render here produced "+8:+0" once.
    try std.testing.expectEqualStrings("08:05", fmtConvWhen(day0 + 8 * 3600 + 5 * 60, now, 0, &b));
    try std.testing.expectEqualStrings("00:00", fmtConvWhen(day0, now, 0, &b));
    // Earlier in the week -> weekday name. Epoch day 0 was a Thursday, so (day + 4) % 7 indexes Sun=0.
    const wd = fmtConvWhen(day0 - 2 * 86400, now, 0, &b);
    try std.testing.expectEqual(@as(usize, 3), wd.len);
    // A tz offset shifts which local day it lands on, so the answer must move with it.
    const utc_late = day0 + 23 * 3600; // 23:00 UTC
    try std.testing.expectEqualStrings("23:00", fmtConvWhen(utc_late, utc_late, 0, &b));
    try std.testing.expectEqualStrings("01:00", fmtConvWhen(utc_late, utc_late, 2 * 3600, &b));
}

test "silentNotice: the whole line renders in the real buffers, and nothing replaces a live worker's status" {
    // Clock-anchored like the tests above: both readings are parameters. The v1.1.0 line overflowed its 96-byte
    // buffer on every frame, which only a test of the rendered TEXT could have caught.
    const t0: i64 = 5 * 86_400_000; // five days of uptime, on nap.nowMs's scale
    var status: @FieldType(Store, "chat_status") = undefined; // drawChat's buffer type
    try std.testing.expect(silentNotice(&status, SILENT_CHAT_FMT, t0 + 900, t0) == null); // ticked 0.9 s ago
    try std.testing.expect(silentNotice(&status, SILENT_CHAT_FMT, t0 + 30_000, t0 + 45_000) == null); // in a declared bound
    try std.testing.expect(silentNotice(&status, SILENT_CHAT_FMT, t0 + 60_000, 0) == null); // not started
    try std.testing.expectEqualStrings("chat thread silent for 7s - restart the desk", silentNotice(&status, SILENT_CHAT_FMT, t0 + 7_400, t0).?);
    var tb: [96]u8 = undefined; // drawTitlebar's buffer
    try std.testing.expectEqualStrings("poller thread silent for 3600s - restart the desk", silentNotice(&tb, SILENT_POLL_FMT, t0 + 3_600_000, t0).?);
    // the widest silence a heartbeat can produce still fits, digits and all
    const wide = silentNotice(&status, SILENT_CHAT_FMT, std.math.maxInt(i64), 1).?;
    try std.testing.expect(std.mem.endsWith(u8, wide, "s - restart the desk"));
}

test "an attaching desk is seeded with the holder's port on the loopback and pinned; every other start keeps the configured default, unpinned" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = std.testing.allocator;
    // a data dir that does not exist: the seed must not need one (no .desktop_key to read), and leaves nothing behind
    const dd = "zig-desk-attach-seed-tmp-nodir";
    const attached = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(attached);
    attached.* = .{};
    seedSettings(attached, gpa, io, dd, .{ .port = 9000 });
    try std.testing.expectEqualStrings(dd, attached.settings.dataDir());
    try std.testing.expectEqual(@as(u16, 9000), attached.settings.port);
    try std.testing.expectEqualStrings("", attached.settings.hostStr()); // the loopback: what an empty host means everywhere
    try std.testing.expect(attached.settings.target_pinned);

    const plain = try gpa.create(Store);
    defer gpa.destroy(plain);
    plain.* = .{};
    seedSettings(plain, gpa, io, dd, null);
    try std.testing.expectEqual(@as(u16, 8787), plain.settings.port); // Settings' own default, for settings.json to override
    try std.testing.expectEqualStrings("", plain.settings.hostStr());
    try std.testing.expect(!plain.settings.target_pinned);
}

test "autoSelect hands the poller the newest run's whole id, even one wider than 64 bytes" {
    // The bug this pins: autoSelect copied swarms[0].id into a [64]u8, but a roster id fills up to
    // scan.SwarmSummary.id's 96 bytes (a chat cast's "u<uid>/_chat/builds/<conv>" carries a server conv
    // id of up to 64). The desk ships ReleaseSafe, so a wider id leading the roster with nothing selected
    // was a bounds panic on the render thread, under the store lock, on the first frame it appeared.
    const gpa = std.testing.allocator;
    const s = try gpa.create(Store); // Store is far too big for a test stack frame
    defer gpa.destroy(s);
    s.* = .{};
    // The widest id the roster can hold, sized from the field itself rather than a remembered 96.
    const row = &s.swarms[0];
    row.* = .{};
    const prefix = "u1/_chat/builds/";
    @memcpy(row.id[0..prefix.len], prefix);
    @memset(row.id[prefix.len..], 'c');
    row.id_len = @intCast(row.id.len);
    s.swarm_count = 1;
    try std.testing.expect(row.idStr().len > 64);

    try std.testing.expect(autoSelect(s));
    const cmd = s.popCmd() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(store_mod.CmdKind.select, cmd.kind);
    try std.testing.expectEqualStrings(row.idStr(), cmd.idStr()); // whole, not cut at 64
    try std.testing.expect(s.popCmd() == null); // one call, one select
}
