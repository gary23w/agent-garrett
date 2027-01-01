//! netcli.zig — a deliberately tiny HTTP/1.1 client for the veil server (the local 127.0.0.1 default, or a
//! remote host set in Settings). Only the few actions that genuinely require the running server go through
//! here: an unauthenticated GET /api/v1/fleet for the dashboard counters, and authenticated POST/DELETE to
//! deploy/cast/remove a swarm. Everything the console/chat/stop needs comes from the filesystem (scan.zig).
//!
//! Transport is httpc.zig (in-process sockets with real HTTP framing and a hard timeout ceiling), so a
//! wedged/slow server surfaces as a clean null — the caller shows "server unreachable" rather than hanging
//! the chat turn that fired the request — and nothing secret ever touches an argv.

const std = @import("std");
const Io = std.Io;
const log = @import("log.zig");
const httpc = @import("httpc.zig");
const nap = @import("nap.zig");

pub const Resp = httpc.Resp;

pub const WebChange = enum { create, moderate, registration };

pub fn webChange(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, change: WebChange, body: []const u8) ?Resp {
    const path: []const u8 = switch (change) {
        .create => "/api/v1/admin/users",
        .moderate => "/api/v1/admin/users/moderate",
        .registration => "/api/v1/admin/web/registration",
    };
    return httpReq(io, gpa, "POST", port, path, token, body, 12);
}

pub fn webLogins(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, page: usize, size: usize) ?Resp {
    var buf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/api/v1/admin/web?page={d}&size={d}", .{ page, size }) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 5);
}

// A momentarily starved server pool (a stranded keep-alive/SSE thread freeing within tens of ms) accepts the
// TCP connection but closes without a full reply. That's transient, not "server down", so retry it a couple
// times for IDEMPOTENT requests before giving up.
const MAX_ATTEMPTS = 3;

// Never pass a stored bearer to a remote plaintext HTTP endpoint. Old remote
// settings are blocked, not silently redirected to a different server.
var local_target = std.atomic.Value(bool).init(true);

pub fn localHost(host: []const u8) bool {
    return host.len == 0 or std.mem.eql(u8, host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost");
}

pub fn setHost(h: []const u8) void {
    local_target.store(localHost(h), .release);
}

test "privacy: only loopback can receive desktop credentials" {
    try std.testing.expect(localHost("127.0.0.1"));
    try std.testing.expect(localHost("localhost"));
    try std.testing.expect(!localHost("192.0.2.15"));
    try std.testing.expect(!localHost("example.org"));
}

/// One HTTP round-trip to the local veil server. `timeout_s` is a hard ceiling on the whole round trip:
/// a healthy localhost server answers in milliseconds, so a call that hits the ceiling means the server is
/// wedged/slow — we return null and let the caller report it rather than blocking the thread indefinitely.
/// Transient failures are retried for GET/DELETE; a POST is tried once (an empty reply might mean the server
/// already processed it, and a retry would deploy a duplicate swarm).
fn httpReq(io: Io, gpa: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, token: []const u8, body_json: ?[]const u8, timeout_s: u32) ?Resp {
    return httpReqTries(io, gpa, method, port, path, token, body_json, timeout_s, MAX_ATTEMPTS);
}

/// httpReq with its own attempt count: `tries` 1 is one round trip and no retry, for a poll whose next tick is the retry.
fn httpReqTries(io: Io, gpa: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, token: []const u8, body_json: ?[]const u8, timeout_s: u32, tries: u8) ?Resp {
    log.trace("netcli.httpReq {s} {s} timeout={d}s has_body={}", .{ method, path, timeout_s, body_json != null });

    // POST has side effects (deploy/cast); only idempotent GET/DELETE are retried on a transient failure.
    const idempotent = !std.mem.eql(u8, method, "POST");
    // HEARTBEAT (nap.zig): the poller and chat threads call this, and a slow server can hold each attempt up to
    // its full ceiling. Declared per attempt, so the UI's silent-worker line waits for a real overrun instead of
    // calling a thread stuck on every poll that ran into its timeout; the beat on the way out ends the bound.
    defer nap.beat();
    var attempt: u8 = 0;
    while (attempt < tries) : (attempt += 1) {
        if (attempt > 0) {
            // Linear backoff (120ms, 240ms): long enough for a starved worker thread to free, short enough
            // that a healthy call (which never reaches here) is unaffected. NOT io.sleep: this runs on the
            // poller and chat threads, which must never park on the runtime (nap.zig).
            nap.ms(@as(u64, attempt) * 120);
        }
        nap.expect(@as(u64, timeout_s) * 1000);

        // `Connection: close` (inside httpc): the poller opens a fresh connection every few seconds, so we
        // want the server to CLOSE each one right after replying rather than hold it half-open (keep-alive ->
        // CLOSE_WAIT pile-up that exhausts a small local server).
        if (!local_target.load(.acquire)) return null;
        switch (httpc.request(io, gpa, .{
            .method = method,
            .host = "", // literal loopback on every platform
            .port = port,
            .path = path,
            .bearer = token,
            .body = body_json,
            .timeout_s = timeout_s,
        })) {
            .ok => |resp| {
                log.dbg("http: {s} {s} -> {d} ({d}b)", .{ method, path, resp.status, resp.body.len });
                return resp;
            },
            // nothing listening: the server really is down — fail fast, retrying won't help
            .refused => {
                log.err("http: {s} {s} connect refused — server not running", .{ method, path });
                return null;
            },
            // hard ceiling hit: the server is wedged; retrying just multiplies the stall — fail fast
            .timed_out => {
                log.warn("http: {s} {s} timed out after {d}s — server wedged/slow", .{ method, path, timeout_s });
                return null;
            },
            // reset/short reply/unparseable: a starved pool freeing in tens of ms — worth a retry
            .failed => log.warn("http: {s} {s} did not complete — server busy (attempt {d}/{d})", .{ method, path, attempt + 1, tries }),
        }

        if (!idempotent) return null; // side-effecting POST: one shot only, never retry
    }
    log.err("http: {s} {s} failed after {d} attempts — server busy or down", .{ method, path, tries });
    return null;
}

/// GET /api/v1/fleet — unauthenticated; returns the raw JSON body for the caller to scan. Short timeout:
/// the poller calls this on every refresh, so a slow server must not stall the poller for long.
pub fn fleet(io: Io, gpa: std.mem.Allocator, port: u16) ?Resp {
    log.trace("netcli.fleet port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/fleet", "", null, 6);
}

/// POST /api/v1/swarms — the full deploy the Deploy button fires. `token` (if non-empty) is the bearer key;
/// with no token the server 401s and the caller surfaces "connect a token in Settings".
pub fn deploy(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.deploy port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/swarms", token, body_json, 15);
}

/// POST /api/v1/cast — the chat's cast door: a small {goal, provider, model, ...} body deploys a bounded
/// swarm with the SERVER's cast defaults and returns {ok,id,...} at once. Bounded so a slow server can never
/// freeze the chat turn that fired the cast.
pub fn cast(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.cast port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/cast", token, body_json, 15);
}

/// POST /api/v1/chat/tool — run ONE shared tool (mind tool or orchestration verb) exactly the way a
/// hive mind would. body_json = {"tool":..,"args":<json-string>,"id":..}. Generous timeout: a web_search
/// mind tool can spend ~30s fetching before it answers.
pub fn chatTool(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatTool port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/chat/tool", token, body_json, 45);
}

/// POST /api/v1/chat/convs/<conv>/messages — run ONE server-side chat turn for this conversation.
/// body_json = {"text":..,"base_url":..,"model":..,"api_key":..}. The turn runs
/// SYNCHRONOUSLY server-side, so this blocks until it finishes or the ceiling is hit — the turn's frames are
/// written to the conv's events.jsonl incrementally either way, and chatEvents renders them. `conv` is the
/// safeSeg-clean conversation id (no URL-escaping needed). Generous ceiling: a full agentic turn (several tool
/// calls) can run well past a single tool's time.
pub fn chatSend(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatSend port={d} conv={s} body_len={d}", .{ port, conv, body_json.len });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/messages", .{conv}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 180);
}

/// GET /api/v1/chat/convs/<conv>/events?from=<from> — byte-cursor poll over the conv's events.jsonl: returns the
/// bytes from offset `from` to end (so the NEXT offset = from + returned_body.len). Idempotent + short ceiling:
/// the desk poller calls this ~1Hz while a server turn runs, so a slow server must not stall it for long.
pub fn chatEvents(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, from: usize) ?Resp {
    log.trace("netcli.chatEvents port={d} conv={s} from={d}", .{ port, conv, from });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/events?from={d}", .{ conv, from }) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 8);
}

/// POST /api/v1/chat/convs/<conv>/control — write a cooperative control op (e.g. {"op":"stop"}) the running
/// server turn reads BETWEEN steps + before each inference. Fire-and-return; the turn aborts at its next check.
pub fn chatControl(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatControl port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/control", .{conv}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 8);
}

/// POST /api/v1/chat/convs/<conv>/tool_result — client-mode delegation: hand the server the result of a tool it
/// asked us to run (a `tool_request` frame). Body is {"id":..,"result":..}. The blocked server turn is polling
/// tool_results.jsonl for this id, so answer promptly; generous ceiling since the write is small but the server's
/// awaiting turn must not be starved by a slow loopback.
pub fn chatToolResult(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.chatToolResult port={d} conv={s} body_len={d}", .{ port, conv, body_json.len });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/tool_result", .{conv}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 15);
}

/// GET /api/v1/chat/convs — the SERVER's conversation list (scheduled_* runs live only there). Short
/// ceiling: the chat worker folds this into its ~5s sidebar refresh, so a slow server must not stall it.
pub fn chatConvs(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, dashboard_open: bool) ?Resp {
    log.trace("netcli.chatConvs port={d}", .{port});
    return httpReq(io, gpa, "GET", port, if (dashboard_open) "/api/v1/chat/convs" else "/api/v1/chat/convs?dashboard=ids", token, null, 6);
}

/// GET /api/v1/chat/convs/<conv> — one server conversation's full message log ({role,content,kind,ts}
/// objects), fetched once to mirror a server-born conv into the local chats dir when it's selected.
pub fn chatConv(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8) ?Resp {
    log.trace("netcli.chatConv port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}", .{conv}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 8);
}

/// GET /api/v1/chat/convs/<conv>/family — the server's family view of `conv` (its primary and every sub-chat, each with a
/// status, a title and its newest answer; 404 while the server's NL_FAMILY_VIEW is off). The POLLER calls it every few
/// seconds while a chat is on screen, and that thread also runs Deploy/Stop and every other refresh, so it is ONE
/// attempt under a short ceiling: a busy server costs one skipped poll, never a held poller. The next tick is the retry.
pub fn chatFamily(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8) ?Resp {
    log.trace("netcli.chatFamily port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}/family", .{conv}) catch return null;
    return httpReqTries(io, gpa, "GET", port, path, token, null, FAMILY_TIMEOUT_S, 1);
}
/// The family poll's ceiling. A starting value, not a measurement.
const FAMILY_TIMEOUT_S: u32 = 2;

/// GET /api/v1/metrics/llm — the caller's per-model LLM usage aggregates + 14-day activity series
/// (server worker/metrics.zig). Feeds the Dashboard's breakdown table and activity bars.
pub fn metricsLlm(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.metricsLlm port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/metrics/llm", token, null, 6);
}

/// GET /api/v1/sched — the scheduled-task list (admin-gated: a non-admin token 403s and the caller
/// surfaces it). Short ceiling: the poller refreshes this every few seconds beside the fleet poll.
pub fn schedList(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.schedList port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/sched", token, null, 6);
}

/// POST /api/v1/sched — create one scheduled task. `body_json` is the complete task the UI built
/// (name/prompt/details/kind/at/every_min/hm/enabled + the provider snapshot incl. api_key, which the
/// server stores write-only). One shot like every POST here — a duplicate task beats a lost one never.
pub fn schedCreate(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.schedCreate port={d} body_len={d}", .{ port, body_json.len });
    return httpReq(io, gpa, "POST", port, "/api/v1/sched", token, body_json, 15);
}

/// POST /api/v1/sched/<id> — update any subset of a task's fields (commonly {"enabled":false}).
pub fn schedUpdate(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.schedUpdate port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/sched/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 15);
}

/// GET /api/v1/lineages — this account's swarm lineages with their live and pending-review counts.
pub fn lineageList(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    return httpReq(io, gpa, "GET", port, "/api/v1/lineages", token, null, 15);
}

/// GET /api/v1/lineages/<slug> — one lineage's counts and its cast history.
pub fn lineageDetail(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, slug: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/lineages/{s}", .{slug}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 15);
}

/// GET /api/v1/lineages/<slug>/proposals — one lineage's quarantined proposals.
pub fn lineageProposals(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, slug: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/lineages/{s}/proposals", .{slug}) catch return null;
    return httpReq(io, gpa, "GET", port, path, token, null, 15);
}

/// POST /api/v1/lineages/<slug>/proposals {"action","scope","text"} — accept (promote) or reject one proposal.
pub fn lineageDecide(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, slug: []const u8, body_json: []const u8) ?Resp {
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/lineages/{s}/proposals", .{slug}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, body_json, 15);
}

/// DELETE /api/v1/sched/<id> — remove one scheduled task.
pub fn schedDelete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    log.trace("netcli.schedDelete port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/sched/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 15);
}

/// POST /api/v1/sched/<id>/run — fire one task NOW; the server answers {ok,conv:"scheduled_..."}. The
/// body is an empty object (the server wants none, but a bodyless POST is ambiguous to some stacks).
pub fn schedRun(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    log.trace("netcli.schedRun port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/sched/{s}/run", .{id}) catch return null;
    return httpReq(io, gpa, "POST", port, path, token, "{}", 15);
}

/// POST /api/v1/oauth/cloudflare/start — begin a Cloudflare login; the server answers {authorize_url,state}.
/// The desk opens that URL in the system browser; the callback lands back on the server.
pub fn oauthCfStart(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfStart port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/cloudflare/start", token, "{}", 8);
}

/// GET /api/v1/oauth/cloudflare/status — {configured,connected,account_id,expires_at}. Polled while the
/// Settings tab shows the Cloudflare provider so the login state stays live.
pub fn oauthCfStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfStatus port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/status", token, null, 6);
}

/// GET /api/v1/oauth/cloudflare/models — the account's live Workers AI text-generation models
/// ({connected, models:[...]}). Polled while connected so the model dropdown reflects the live catalog.
pub fn oauthCfModels(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfModels port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/models", token, null, 15);
}

/// POST /api/v1/oauth/cloudflare/logout — forget this user's stored Cloudflare credential.
pub fn oauthCfLogout(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfLogout port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/cloudflare/logout", token, "{}", 8);
}

/// GET /api/v1/oauth/cloudflare/r2 — the R2 backup snapshot ({bucket_ok,busy,last_ok,files,last_error,…})
/// the chat profile card renders under the account name. Polled only while connected.
pub fn oauthCfR2(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfR2 port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/r2", token, null, 6);
}

/// GET /api/v1/oauth/cloudflare/tunnel — the tunnel snapshot (state, url, last error) the Settings card
/// renders. Cheap authed GET beside the R2 poll.
pub fn oauthCfTunnel(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.oauthCfTunnel port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/oauth/cloudflare/tunnel", token, null, 6);
}

/// POST /api/v1/oauth/cloudflare/tunnel {on} — flip the switch. The reply is immediate; provisioning and
/// the URL ride the status poll.
pub fn oauthCfTunnelSet(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.oauthCfTunnelSet port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/cloudflare/tunnel", token, body, 20);
}

/// GET /api/v1/garrett/connection — Agent Garrett as the server knows it (deployed, its address, the runtime's word).
/// The Settings card and every "use Agent Garrett" box read the snapshot this fills.
pub fn garrettStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettStatus port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/garrett/connection", token, null, 20);
}

/// POST /api/v1/oauth/garrett/start: the server registers this install with Agent Garrett and answers the
/// sign-in URL to open in the browser.
pub fn garrettLoginStart(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettLoginStart port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/oauth/garrett/start", token, "{}", 40);
}

/// Never put the response in request traces, process arguments or retries.
/// httpc with an empty host goes directly to 127.0.0.1 and follows no redirects.
pub fn privateLoginFinish(io: Io, gpa: std.mem.Allocator, port: u16, pending: *const @import("private_login.zig").Pending, reply: []const u8) bool {
    if (!local_target.load(.acquire)) return false;
    var buf: [200]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const path = pending.callback(reply, port, &buf) orelse return false;
    switch (httpc.request(io, gpa, .{ .method = "GET", .port = port, .path = path, .timeout_s = 55 })) {
        .ok => |resp| {
            defer if (resp.body.len > 0) gpa.free(resp.body);
            return resp.status == 200;
        },
        else => return false,
    }
}

pub fn garrettWebSync(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, on: bool) ?Resp {
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/chats/sync", token, if (on) "{\"enabled\":true}" else "{\"enabled\":false}", 20);
}

/// POST /api/v1/garrett/billing: the link to buy credits, change plan or manage billing.
pub fn garrettBilling(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.garrettBilling port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/billing", token, body, 70);
}

/// GET /api/v1/garrett/sentinel: Sentinel for the signed-in account.
pub fn garrettSentinel(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettSentinel port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/garrett/sentinel", token, null, 70);
}

/// GET /api/v1/garrett/sentinel/local: the sentinel this app runs on this computer, and its latest cases.
pub fn sentinelLocal(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.sentinelLocal port={d}", .{port});
    return httpReqTries(io, gpa, "GET", port, "/api/v1/garrett/sentinel/local", token, null, 40, 1);
}

/// POST /api/v1/garrett/sentinel/local: the switch, the mode or the judge. The server may stop a child first.
pub fn sentinelLocalSet(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.sentinelLocalSet port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/sentinel/local", token, body, 70);
}

/// POST /api/v1/garrett/sentinel/local/decide: the owner's word on a case.
pub fn sentinelLocalDecide(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.sentinelLocalDecide port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/sentinel/local/decide", token, body, 40);
}

/// GET /api/v1/garrett/sentinel/cases (body null): what the account's computers caught. POST it with the owner's word on one.
pub fn sentinelCases(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, word: ?[]const u8) ?Resp {
    log.trace("netcli.sentinelCases port={d} word={}", .{ port, word != null });
    return httpReq(io, gpa, if (word != null) "POST" else "GET", port, "/api/v1/garrett/sentinel/cases", token, word, 70);
}

/// POST .../clear: clear a list of cases up to a time, or show the cleared ones again. `account`: the account's computers.
pub fn sentinelClear(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, account: bool, body: []const u8) ?Resp {
    log.trace("netcli.sentinelClear port={d} account={}", .{ port, account });
    return httpReq(io, gpa, "POST", port, if (account) "/api/v1/garrett/sentinel/cases/clear" else "/api/v1/garrett/sentinel/local/clear", token, body, 70);
}

/// POST /api/v1/garrett/sentinel/install: a one-hour install command, with the owner's consent.
pub fn garrettSentinelInstall(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ?Resp {
    log.trace("netcli.garrettSentinelInstall port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/sentinel/install", token, body, 70);
}

/// GET /api/v1/garrett/settings (body null) or POST it with one change: the account's setup switches.
pub fn garrettSettings(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, change: ?[]const u8) ?Resp {
    log.trace("netcli.garrettSettings port={d} change={}", .{ port, change != null });
    return httpReq(io, gpa, if (change != null) "POST" else "GET", port, "/api/v1/garrett/settings", token, change, 70);
}

/// GET /api/v1/garrett/account: the signed-in account (plan, allowances, prices). `refresh` asks the
/// server to read it from the service now instead of answering its kept copy.
pub fn garrettAccount(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, refresh: bool) ?Resp {
    log.trace("netcli.garrettAccount port={d} refresh={}", .{ port, refresh });
    return httpReq(io, gpa, "GET", port, if (refresh) "/api/v1/garrett/account?refresh=1" else "/api/v1/garrett/account", token, null, 70);
}

/// GET or POST /api/v1/garrett/mode: hosted, or private mode. `body` null only reads it.
pub fn garrettMode(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: ?[]const u8) ?Resp {
    log.trace("netcli.garrettMode port={d} set={}", .{ port, body != null });
    return httpReq(io, gpa, if (body == null) "GET" else "POST", port, "/api/v1/garrett/mode", token, body, 20);
}

/// GET or POST /api/v1/garrett/routing: which hosted model answers for each role. `body` null only reads it.
pub fn garrettRouting(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body: ?[]const u8) ?Resp {
    log.trace("netcli.garrettRouting port={d} set={}", .{ port, body != null });
    return httpReq(io, gpa, if (body == null) "GET" else "POST", port, "/api/v1/garrett/routing", token, body, 40);
}

/// GET /api/v1/garrett/usage: the account's hosted requests and tokens by day.
pub fn garrettUsage(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, refresh: bool) ?Resp {
    log.trace("netcli.garrettUsage port={d} refresh={}", .{ port, refresh });
    return httpReq(io, gpa, "GET", port, if (refresh) "/api/v1/garrett/usage?refresh=1" else "/api/v1/garrett/usage", token, null, 70);
}

/// GET /api/v1/garrett/inference: the model endpoints found on the server's computer and in its settings.
pub fn garrettSources(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettSources port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/garrett/inference", token, null, 40);
}

/// POST /api/v1/garrett/connection verifies and securely saves a dashboard-generated key.
pub fn garrettConnect(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, key: []const u8) ?Resp {
    const body = std.json.Stringify.valueAlloc(gpa, .{ .api_key = key }, .{}) catch return null;
    defer {
        std.crypto.secureZero(u8, body);
        gpa.free(body);
    }
    return httpReq(io, gpa, "POST", port, "/api/v1/garrett/connection", token, body, 140);
}

/// DELETE disconnects this client; the account and its hosted agent are untouched.
pub fn garrettRemove(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.garrettRemove port={d}", .{port});
    return httpReq(io, gpa, "DELETE", port, "/api/v1/garrett/connection", token, null, 60);
}

/// GET /api/v1/dataset — is a training set recording, what has it captured, what sets exist.
pub fn datasetStatus(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.datasetStatus port={d}", .{port});
    return httpReq(io, gpa, "GET", port, "/api/v1/dataset", token, null, 6);
}

/// POST /api/v1/dataset/start — begin capturing every LLM call and tool run into a new set.
pub fn datasetStart(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, body_json: []const u8) ?Resp {
    log.trace("netcli.datasetStart port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/dataset/start", token, body_json, 10);
}

/// POST /api/v1/dataset/stop — close the set out (marker dropped, meta.json finalized).
pub fn datasetStop(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8) ?Resp {
    log.trace("netcli.datasetStop port={d}", .{port});
    return httpReq(io, gpa, "POST", port, "/api/v1/dataset/stop", token, "{}", 10);
}

/// DELETE /api/v1/chat/convs/<conv> — remove a conversation's whole tree server-side. Without this a
/// server-born conv (a scheduled_* run, or one merged into the sidebar) reappears on the next list refresh.
pub fn chatConvDelete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, conv: []const u8) ?Resp {
    log.trace("netcli.chatConvDelete port={d} conv={s}", .{ port, conv });
    var pbuf: [200]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/chat/convs/{s}", .{conv}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 8);
}

/// DELETE /api/v1/swarms/<id> — the server stops the worker and removes its run dir. Needs the bearer key.
pub fn delete(io: Io, gpa: std.mem.Allocator, port: u16, token: []const u8, id: []const u8) ?Resp {
    log.trace("netcli.delete port={d} id={s}", .{ port, id });
    var pbuf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/api/v1/swarms/{s}", .{id}) catch return null;
    return httpReq(io, gpa, "DELETE", port, path, token, null, 15);
}

test "netcli round-trips fleet and cast against an isolated loopback server" {
    // A running desktop can route even a mock cast to a real provider. Bind our
    // own port and use a dummy bearer so this test never touches a user profile.
    const Fixture = struct {
        fn respond(io: Io, server: *Io.net.Server, post: bool) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var rbuf: [1024]u8 = undefined;
            var reader = stream.reader(io, &rbuf);
            const r = &reader.interface;
            const line = try r.takeDelimiter('\n') orelse return error.EndOfStream;
            try std.testing.expectEqualStrings(if (post) "POST /api/v1/cast HTTP/1.1\r" else "GET /api/v1/fleet HTTP/1.1\r", line);
            var auth = false;
            while (true) {
                const header = try r.takeDelimiter('\n') orelse return error.EndOfStream;
                if (std.mem.eql(u8, header, "\r")) break;
                if (std.ascii.startsWithIgnoreCase(header, "authorization:")) {
                    try std.testing.expectEqualStrings("Authorization: Bearer fixture-only\r", header);
                    auth = true;
                }
            }
            try std.testing.expectEqual(post, auth);
            if (post) try std.testing.expectEqualStrings("{}", try r.take(2));
            var wbuf: [128]u8 = undefined;
            var writer = stream.writer(io, &wbuf);
            try writer.interface.writeAll(if (post) "HTTP/1.1 201 Created\r\n" else "HTTP/1.1 200 OK\r\n");
            try writer.interface.writeAll("Content-Length: 2\r\nConnection: close\r\n\r\n{}");
            try writer.interface.flush();
        }
    };

    const gpa = std.testing.allocator;
    var threaded = Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    try std.testing.expect(port != 0);
    for ([_]bool{ false, true }) |post| {
        var peer = try io.concurrent(Fixture.respond, .{ io, &server, post });
        defer peer.cancel(io) catch {};
        const response = (if (post) cast(io, gpa, port, "fixture-only", "{}") else fleet(io, gpa, port)) orelse return error.NoResponse;
        defer gpa.free(response.body);
        try peer.await(io);
        try std.testing.expectEqual(@as(u16, if (post) 201 else 200), response.status);
        try std.testing.expectEqualStrings("{}", response.body);
    }
}
