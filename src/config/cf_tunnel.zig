//! Cloudflare Tunnel — this veil, reachable at a Cloudflare URL, through the user's OWN account.
//!
//! One switch. Behind it: the official `cloudflared` connector (found on PATH, or fetched once from
//! Cloudflare's GitHub release into {data}/bin and hash-logged) running as a managed child. BY DEFAULT the
//! address is CONFIDENTIAL: a quick tunnel, a random unlisted trycloudflare.com hostname that changes on every
//! start and puts no record on any domain the user owns — the veil is a personal harness, and a URL nobody can
//! guess or look up is the right default for one. Only when the user asks for "use my domain" is a NAMED tunnel
//! provisioned on the signed-in account through the v4 API (tunnel → remotely-managed ingress → a CNAME on one
//! of the account's zones → a Cloudflare Access application that admits only the login's own email), with the
//! tunnel token in the connector's ENVIRONMENT — never on an argv, never in a file.
//!
//! SECURITY — what makes exposing a local server acceptable, and where each rule lives:
//!   * owner-only. The switch is behind requireAdmin and provisions for the owner's login only. A tunnel
//!     exposes the whole server, so no ordinary user may open one; non-owners see the state, never the switch.
//!   * registration closed. turnOn refuses while open registration is on, and auth_api refuses registration
//!     for ANY request that arrived through a proxy or tunnel, whatever the flag says.
//!   * no loopback trust for tunneled traffic. cloudflared connects from 127.0.0.1, so every "is this caller
//!     local?" decision (the browser relay's `pair`) now also requires the request NOT to carry the headers a
//!     tunnel or proxy adds (http.viaProxy), and the login guard buckets on Cf-Connecting-Ip instead of the one
//!     loopback peer every remote visitor would otherwise share.
//!   * the token stays sealed. The tunnel token lives in the vault under its own provider name, reaches
//!     cloudflared through its environment, and is never logged; the state file holds ids and names only.
//!   * Access in front when the account allows it. With a Zero Trust organization present, the hostname gets an
//!     Access application whose only policy admits the login's email: Cloudflare's own login page stands between
//!     the internet and this server's. Without one, the veil's rate-limited login is the gate — and the status
//!     line says which of the two it is, so nobody mistakes one for the other.
//!   * off means off. The child is killed and reaped; `delete` also removes the DNS record, the Access app and
//!     the tunnel from the account.
//!
//! The switch position is persisted: a tunnel left on comes back on at the next boot, and NL_TUNNEL=1 (or
//! `--tunnel`) turns it on at boot for a server that was configured by hand. Either way the URL is logged.
const std = @import("std");
const vthread = @import("../threads.zig"); // every thread: small Windows stack commit + a name
const builtin = @import("builtin");
const bu = @import("../worker/browser/util.zig"); // sleepMs: a raw-thread sleep, no Io park (see onThread)
const httpz = @import("httpz");
const http = @import("../gateway/http.zig");
const App = http.App;
const cf_oauth = @import("cf_oauth.zig");
const bounded = @import("../worker/bounded.zig"); // runs() and the DoH check: a bound that holds on Windows too
const fakehttp = @import("../worker/fakehttp.zig"); // TEST ONLY: the stand-in v4 API the provisioning tests dial
const requireUser = http.requireUser;
const requireAdmin = http.requireAdmin;
const badReq = http.badReq;
const log = std.log.scoped(.cf_tunnel);

/// The vault provider name the tunnel token is sealed under (one per user, like the OAuth bundle).
pub const TOKEN_PROVIDER = "cf-tunnel";
const RELEASE_BASE = "https://github.com/cloudflare/cloudflared/releases/latest/download/";
const STATE_FILE = "cf_tunnel.json";
const LOG_FILE = "cf_tunnel.log";
const PID_FILE = "cf_tunnel.pid";
/// cloudflared's own line for a connector that is serving — the moment the URL is real.
const LIVE_MARK = "Registered tunnel connection";

fn connectionRegistered(text: []const u8) bool {
    return std.mem.indexOf(u8, text, LIVE_MARK) != null;
}
/// How long a connector may take to register before the switch is declared failed.
const START_BUDGET_S: i64 = 90;
/// How long the URL is held back waiting for Cloudflare's resolver to publish the fresh hostname.
const PUBLISH_BUDGET_S: i64 = 90;
/// Cloudflare's public DNS-over-HTTPS endpoint, asked DIRECTLY so the machine's own resolver never sees the
/// name before it exists (see awaitPublished).
const DOH_URL = "https://cloudflare-dns.com/dns-query";
const LOG_CAP: usize = 512 * 1024;

/// Everything the account side knows about this server's tunnel. Ids and names only — the token is in the
/// vault, and this file is readable by anything that can read the data dir.
pub const State = struct {
    want_on: bool = false,
    /// The user's choice: false (default) = a confidential trycloudflare.com address; true = a hostname on one
    /// of the account's zones (`want_hostname`, or veil.<first zone> when blank).
    use_domain: bool = false,
    want_hostname: []const u8 = "",
    mode: []const u8 = "", // "named" | "quick"
    tunnel_id: []const u8 = "",
    tunnel_name: []const u8 = "",
    zone_id: []const u8 = "",
    zone_name: []const u8 = "",
    hostname: []const u8 = "",
    dns_record_id: []const u8 = "",
    access_app_id: []const u8 = "",
    access_policy_id: []const u8 = "",
    url: []const u8 = "",
    binary: []const u8 = "",
    binary_sha256: []const u8 = "",
    last_error: []const u8 = "",
    created_at: i64 = 0,
};

pub const Phase = enum { off, installing, provisioning, starting, publishing, live, stopping, err };

/// The one live connector this process runs (a tunnel exposes the whole server, so there is one).
const Live = struct {
    phase: Phase = .off,
    uid: u64 = 0,
    child: ?std.process.Child = null,
    child_pid: ?u32 = null,
    signal_handle: ?std.os.windows.HANDLE = null,
    waiter_active: bool = false,
    started_at: i64 = 0,
    busy: bool = false,
    // A start reserves its generation before its thread is launched. Off invalidates it immediately,
    // while busy stays set until late provisioning has been reconciled; a replacement cannot race cleanup.
    generation: u64 = 0,
    worker_generation: u64 = 0,
    stopping: bool = false,
    stop_failed: bool = false,
    delete_pending: bool = false,
    closing: bool = false,
    child_generation: u64 = 0,
    access: bool = false,
    /// Whether Cloudflare's resolver had published the hostname when the URL was shown (see awaitPublished).
    published: bool = false,
    url: [200]u8 = undefined,
    url_len: usize = 0,
    err: [200]u8 = undefined,
    err_len: usize = 0,
    mode: [8]u8 = undefined,
    mode_len: usize = 0,
};
var live: Live = .{};
var mu: std.Io.Mutex = .init;
var exited = std.atomic.Value(bool).init(false);
var environ_ptr: ?*const std.process.Environ.Map = null;
var server_port: u16 = 8787;

/// main() hands over the process environment (the connector inherits it plus TUNNEL_TOKEN) and the port
/// the ingress must point at. Called once, before any route can fire.
pub fn configure(environ: *const std.process.Environ.Map, port: u16) void {
    environ_ptr = environ;
    server_port = port;
}

// ------------------------------------------------------------------------------------------ small helpers
fn nowS(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

fn phaseName(p: Phase) []const u8 {
    return switch (p) {
        .off => "off",
        .installing => "installing",
        .provisioning => "provisioning",
        .starting => "starting",
        .publishing => "publishing",
        .live => "live",
        .stopping => "stopping",
        .err => "error",
    };
}

fn setErrLocked(msg: []const u8) void {
    live.phase = .err;
    const n = @min(msg.len, live.err.len);
    @memcpy(live.err[0..n], msg[0..n]);
    live.err_len = n;
}

fn setUrlLocked(url: []const u8) void {
    const n = @min(url.len, live.url.len);
    @memcpy(live.url[0..n], url[0..n]);
    live.url_len = n;
}

fn localOrigin(buf: []u8, port: u16) ![]const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{port});
}

fn ingressBody(a: std.mem.Allocator, hostname: []const u8, port: u16) ![]const u8 {
    var origin_buf: [40]u8 = undefined;
    const origin = try localOrigin(&origin_buf, port);
    return std.fmt.allocPrint(a, "{{\"config\":{{\"ingress\":[{{\"hostname\":\"{s}\",\"service\":\"{s}\"}},{{\"service\":\"http_status:404\"}}]}}}}", .{ hostname, origin });
}

fn userDir(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/u{d}", .{ app.data, uid }) catch null;
}

fn statePath(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/u{d}/" ++ STATE_FILE, .{ app.data, uid }) catch null;
}

fn logPath(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/u{d}/" ++ LOG_FILE, .{ app.data, uid }) catch null;
}

fn pidPath(app: *App, uid: u64, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/u{d}/" ++ PID_FILE, .{ app.data, uid }) catch null;
}

/// A hostname the user typed: lowercase letters, digits, dots and hyphens, at least one dot, no oddities.
fn hostnameOk(h: []const u8) bool {
    if (h.len < 3 or h.len > 253 or h[0] == '.' or h[h.len - 1] == '.' or h[0] == '-') return false;
    var dots: usize = 0;
    for (h) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '.';
        if (!ok) return false;
        if (c == '.') dots += 1;
    }
    return dots >= 1 and std.mem.indexOf(u8, h, "..") == null;
}

/// Is `host` the zone's apex or a name under it? Matched at a label boundary, never as a bare suffix:
/// `veil.badexample.com` is not on `example.com`.
fn onZone(host: []const u8, zone: []const u8) bool {
    if (zone.len == 0) return false;
    if (std.mem.eql(u8, host, zone)) return true;
    return host.len > zone.len + 1 and std.mem.endsWith(u8, host, zone) and host[host.len - zone.len - 1] == '.';
}

pub fn readState(app: *App, uid: u64, a: std.mem.Allocator) State {
    var pb: [700]u8 = undefined;
    const path = statePath(app, uid, &pb) orelse return .{};
    const data = std.Io.Dir.cwd().readFileAlloc(app.io, path, a, .limited(64 * 1024)) catch return .{};
    return std.json.parseFromSliceLeaky(State, a, data, .{ .ignore_unknown_fields = true }) catch .{};
}

fn writeState(app: *App, uid: u64, st: State) void {
    var db: [700]u8 = undefined;
    if (userDir(app, uid, &db)) |dir| _ = std.Io.Dir.cwd().createDirPathStatus(app.io, dir, .default_dir) catch {};
    var pb: [700]u8 = undefined;
    const path = statePath(app, uid, &pb) orelse return;
    const json = std.json.Stringify.valueAlloc(app.gpa, st, .{ .whitespace = .indent_1 }) catch return;
    defer app.gpa.free(json);
    std.Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = json }) catch {};
}

/// A short random hex suffix for names that must not collide (tunnel names, fallback hostnames).
fn hex4(io: std.Io, buf: *[8]u8) []const u8 {
    var raw: [4]u8 = undefined;
    io.random(&raw);
    const h = std.fmt.bytesToHex(raw, .lower);
    @memcpy(buf[0..8], h[0..8]);
    return buf[0..8];
}

// ------------------------------------------------------------------------------------------ the API
/// One v4 call. The reply is copied into `a` and curl's gpa copy freed here: the ids parsed out of a reply point
/// INTO its bytes (std.json leaves an unescaped string where it found it), so the reply must live exactly as long
/// as the state those ids are written to - the caller's arena.
fn apiJson(app: *App, a: std.mem.Allocator, method: []const u8, url: []const u8, body: []const u8, bearer: []const u8) ?[]u8 {
    const raw = cf_oauth.apiCall(app, method, url, body, bearer, "application/json") orelse return null;
    defer app.gpa.free(raw);
    return a.dupe(u8, raw) catch null;
}

const DeleteResult = enum { confirmed, unconfirmed };

fn deleteReply(a: std.mem.Allocator, raw: []const u8) DeleteResult {
    const at = std.mem.lastIndexOfScalar(u8, raw, '\n') orelse return .unconfirmed;
    const code = raw[at + 1 ..];
    if (code.len != 3) return .unconfirmed;
    const status = std.fmt.parseInt(u16, code, 10) catch return .unconfirmed;
    if (status == 404) return .confirmed;
    const body = std.mem.trim(u8, raw[0..at], " \r\n\t");
    if (status == 204 and body.len == 0) return .confirmed;
    // An asynchronous acceptance or an HTTP error with a success-shaped body is not deletion proof.
    if (status != 200) return .unconfirmed;
    const result = std.json.parseFromSliceLeaky(Envelope, a, body, .{ .ignore_unknown_fields = true }) catch return .unconfirmed;
    return if (result.success) .confirmed else .unconfirmed;
}

fn apiDelete(app: *App, a: std.mem.Allocator, url: []const u8, bearer: []const u8) DeleteResult {
    // Preserve the existing pipe-only credential transport; only the public HTTP status is added to stdout.
    const raw = cf_oauth.curl(.{
        .gpa = app.gpa,
        .io = app.io,
        .scratch = app.data,
        .body_prefix = ".cfoauth-body-",
        .max_time_s = 30,
        .stdout_limit = (1 << 20) + 4,
        .extra = &.{ "--write-out", "\n%{http_code}" },
    }, "DELETE", url, "", bearer, "application/json") orelse return .unconfirmed;
    defer app.gpa.free(raw);
    return deleteReply(a, raw);
}

const RemoteDelete = struct {
    const request = apiDelete;
};

const Envelope = struct {
    success: bool = false,
    errors: []const struct { code: i64 = 0, message: []const u8 = "" } = &.{},
};

/// The first error message of a v4 envelope, or "" when it succeeded / could not be read.
fn firstError(a: std.mem.Allocator, raw: []const u8) []const u8 {
    const p = std.json.parseFromSliceLeaky(Envelope, a, raw, .{ .ignore_unknown_fields = true }) catch return "unreadable reply from the Cloudflare API";
    if (p.success) return "";
    if (p.errors.len == 0) return "the Cloudflare API refused the request";
    return p.errors[0].message;
}

/// A refusal that means the login never granted the tunnel scopes — the one error a user can fix.
fn isPermissionError(msg: []const u8) bool {
    return std.mem.indexOf(u8, msg, "Authentication error") != null or std.mem.indexOf(u8, msg, "insufficient") != null or
        std.mem.indexOf(u8, msg, "not authorized") != null or std.mem.indexOf(u8, msg, "permission") != null;
}

fn explain(a: std.mem.Allocator, what: []const u8, msg: []const u8) []const u8 {
    if (isPermissionError(msg))
        return std.fmt.allocPrint(a, "{s}: your Cloudflare login has not granted the tunnel permissions (Cloudflare Tunnel, DNS, Zone, Access) - Disconnect and log in with Cloudflare again to grant them", .{what}) catch what;
    return std.fmt.allocPrint(a, "{s}: {s}", .{ what, msg }) catch what;
}

// ------------------------------------------------------------------------------------------ the connector
/// Where a fetched connector lives: {data}/bin/cloudflared[.exe].
fn binDir(app: *App, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/bin", .{app.data}) catch null;
}

fn localBinary(app: *App, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/bin/cloudflared{s}", .{ app.data, if (builtin.os.tag == .windows) ".exe" else "" }) catch null;
}

/// Whether `argv` ran and exited 0 within `bound_s` (bounded.run). It used to have no bound at all, so a download that
/// stalled held the tunnel's start forever; stdout past 16 KiB is still a failure, and stderr is kept as a tail only.
fn runs(app: *App, argv: []const []const u8, bound_s: u32) bool {
    var r = bounded.run(app.gpa, app.io, .{ .argv = argv, .bound_ms = @as(u64, bound_s) * 1000, .stdout_limit = 16 << 10, .stderr_limit = 16 << 10, .stderr_tail = true });
    defer r.deinit(app.gpa);
    return r.ok();
}

/// runs()'s bound for a command that reports and exits (a --version, a kill, a chmod).
const QUICK_S: u32 = 15;

/// The release asset for this OS/arch, or null on a platform Cloudflare does not ship for.
fn releaseAsset() ?[]const u8 {
    return connectorAsset(builtin.os.tag, builtin.cpu.arch);
}

fn connectorAsset(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?[]const u8 {
    return switch (os) {
        .windows => switch (arch) {
            .x86_64 => "cloudflared-windows-amd64.exe",
            // Cloudflare ships no Windows ARM64 connector. Both Windows 10 and
            // Windows 11 on ARM can run its x86 executable as a separate process.
            .x86, .aarch64 => "cloudflared-windows-386.exe",
            else => null,
        },
        .linux => switch (arch) {
            .x86_64 => "cloudflared-linux-amd64",
            .aarch64 => "cloudflared-linux-arm64",
            .x86 => "cloudflared-linux-386",
            .arm => "cloudflared-linux-arm",
            else => null,
        },
        .macos => switch (arch) {
            .x86_64 => "cloudflared-darwin-amd64.tgz",
            .aarch64 => "cloudflared-darwin-arm64.tgz",
            else => null,
        },
        else => null,
    };
}

test "the tunnel connector has a runnable asset on each desktop architecture" {
    const expect = std.testing.expectEqualStrings;
    try expect("cloudflared-windows-386.exe", connectorAsset(.windows, .aarch64).?);
    try expect("cloudflared-windows-amd64.exe", connectorAsset(.windows, .x86_64).?);
    try expect("cloudflared-linux-arm64", connectorAsset(.linux, .aarch64).?);
    try expect("cloudflared-linux-amd64", connectorAsset(.linux, .x86_64).?);
    try expect("cloudflared-darwin-arm64.tgz", connectorAsset(.macos, .aarch64).?);
    try expect("cloudflared-darwin-amd64.tgz", connectorAsset(.macos, .x86_64).?);
    try std.testing.expect(connectorAsset(.linux, .riscv64) == null);
}

/// Streaming sha256 of a file, hex into `out` (64 bytes). Null if unreadable.
fn sha256HexOfFile(io: std.Io, path: []const u8, out: *[64]u8) ?[]const u8 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [256 << 10]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = f.readPositionalAll(io, &buf, off) catch return null;
        if (n == 0) break;
        h.update(buf[0..n]);
        off += n;
        if (n < buf.len) break;
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const hex = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
    return out[0..64];
}

/// The cloudflared to run: on PATH, or already fetched, or fetched now from Cloudflare's GitHub release
/// (TLS via curl, hash recorded in the state and the log). Returns the path, or an error message.
const BinaryResult = union(enum) { path: []const u8, fail: []const u8 };

fn ensureBinary(app: *App, a: std.mem.Allocator, st: *State) BinaryResult {
    if (runs(app, &.{ "cloudflared", "--version" }, QUICK_S)) return .{ .path = "cloudflared" };
    var lb: [700]u8 = undefined;
    const local = localBinary(app, &lb) orelse return .{ .fail = "data dir path too long" };
    if (std.Io.Dir.cwd().statFile(app.io, local, .{})) |_| {
        return .{ .path = a.dupe(u8, local) catch local };
    } else |_| {}
    const asset = releaseAsset() orelse return .{ .fail = "cloudflared has no release for this platform - install it yourself and put it on PATH" };
    var db: [700]u8 = undefined;
    const dir = binDir(app, &db) orelse return .{ .fail = "data dir path too long" };
    _ = std.Io.Dir.cwd().createDirPathStatus(app.io, dir, .default_dir) catch {};
    const url = std.fmt.allocPrint(a, RELEASE_BASE ++ "{s}", .{asset}) catch return .{ .fail = "oom" };
    const is_tgz = std.mem.endsWith(u8, asset, ".tgz");
    const dest = if (is_tgz) (std.fmt.allocPrint(a, "{s}/cloudflared.tgz", .{dir}) catch return .{ .fail = "oom" }) else local;
    // Fetched to `<dest>.part` and renamed into place only once curl succeeds: the file at `local` is trusted from then
    // on with no check (above), so a download cut at its bound or failed part-way must never be left under that name.
    const part = std.fmt.allocPrint(a, "{s}.part", .{dest}) catch return .{ .fail = "oom" };
    std.Io.Dir.cwd().deleteFile(app.io, part) catch {};
    log.info("fetching the Cloudflare Tunnel connector from {s}", .{url});
    // 10 minutes for a ~60 MB binary: a slow line still finishes, and a transfer that stalls gives the start back.
    // --speed-limit/--speed-time: under 1 KB/s for a minute, curl gives up on its own rather than riding the bound.
    if (!runs(app, &.{ "curl", "-sSL", "--fail", "--connect-timeout", "20", "--speed-limit", "1024", "--speed-time", "60", "--retry", "2", "--retry-delay", "2", "-o", part, url }, 600)) {
        std.Io.Dir.cwd().deleteFile(app.io, part) catch {};
        return .{ .fail = "could not download cloudflared from Cloudflare's GitHub release (no network or no curl, an HTTP error, or a transfer that stalled or ran past 10 minutes) - install it yourself and put it on PATH" };
    }
    std.Io.Dir.cwd().rename(part, std.Io.Dir.cwd(), dest, app.io) catch {
        std.Io.Dir.cwd().deleteFile(app.io, part) catch {};
        return .{ .fail = "could not move the downloaded cloudflared into place" };
    };
    if (is_tgz) {
        if (!runs(app, &.{ "tar", "-xzf", dest, "-C", dir }, 120)) {
            // a cut unpack can leave part of the binary at `local`, which would be trusted from then on as well
            std.Io.Dir.cwd().deleteFile(app.io, local) catch {};
            return .{ .fail = "could not unpack the cloudflared release archive" };
        }
        std.Io.Dir.cwd().deleteFile(app.io, dest) catch {};
    }
    if (builtin.os.tag != .windows) _ = runs(app, &.{ "chmod", "+x", local }, QUICK_S);
    var hx: [64]u8 = undefined;
    if (sha256HexOfFile(app.io, local, &hx)) |h| {
        st.binary_sha256 = a.dupe(u8, h) catch "";
        log.info("cloudflared fetched: {s} sha256={s}", .{ local, h });
    }
    if (!runs(app, &.{ local, "--version" }, QUICK_S)) return .{ .fail = "the fetched cloudflared does not run on this machine" };
    return .{ .path = a.dupe(u8, local) catch local };
}

// ------------------------------------------------------------------------------------------ provisioning
const Tok = struct { key: []const u8, base_url: []const u8, account_id: []const u8 };

/// Create (or reuse) the named tunnel, point it at this server, give it a hostname on one of the account's
/// zones, and put Access in front when the account has a Zero Trust organization. Returns the tunnel token
/// on success (caller seals it), or null with st.last_error set. Every step is idempotent against the ids
/// already in `st`, so a second flip reuses what the first one made.
fn provisionNamed(app: *App, a: std.mem.Allocator, uid: u64, st: *State, tok: Tok, email: []const u8, generation: ?u64) ?[]const u8 {
    _ = uid; // the state is already this user's; kept in the signature for symmetry with startChild
    if (!provisionCurrent(app.io, generation)) return null;
    const root = app.cf_api_root;
    const acct = tok.account_id;

    // ---- 1. the zone: the one the requested hostname belongs to (the most specific, when one zone sits inside
    // another), else the account's first. A hostname on no zone of this account is an error the user can act
    // on, never a silent fallback.
    if (st.zone_id.len == 0 or (st.want_hostname.len > 0 and !onZone(st.want_hostname, st.zone_name))) {
        const url = std.fmt.allocPrint(a, "{s}/zones?account.id={s}&status=active&per_page=50", .{ root, acct }) catch return null;
        const raw = apiJson(app, a, "GET", url, "", tok.key) orelse {
            st.last_error = "could not reach the Cloudflare API";
            return null;
        };
        const Z = struct { success: bool = false, result: []const struct { id: []const u8 = "", name: []const u8 = "" } = &.{} };
        const z = std.json.parseFromSliceLeaky(Z, a, raw, .{ .ignore_unknown_fields = true }) catch {
            st.last_error = "unreadable zone list from the Cloudflare API";
            return null;
        };
        if (!z.success) {
            st.last_error = explain(a, "listing your zones failed", firstError(a, raw));
            return null;
        }
        if (z.result.len == 0) {
            st.last_error = "this Cloudflare account has no domain (zone) - add one, or switch off 'use my domain' for a confidential address";
            return null;
        }
        var pick: ?usize = null;
        if (st.want_hostname.len > 0) {
            for (z.result, 0..) |zn, i| {
                if (onZone(st.want_hostname, zn.name) and (pick == null or zn.name.len > z.result[pick.?].name.len)) pick = i;
            }
            if (pick == null) {
                st.last_error = std.fmt.allocPrint(a, "{s} is not on any domain of this Cloudflare account ({d} zone(s) checked)", .{ st.want_hostname, z.result.len }) catch "the hostname is not on any domain of this account";
                return null;
            }
        } else pick = 0;
        // A MOVE to another zone. The old hostname's DNS record and Access app live on the old zone, and nothing
        // would ever name them again: they come off the account before the zone id they are filed under goes.
        if (!provisionCurrent(app.io, generation)) return null;
        if (!retireHostname(app, a, st, tok)) return null;
        st.zone_id = z.result[pick.?].id;
        st.zone_name = z.result[pick.?].name;
        st.hostname = "";
    }

    // ---- 2. the tunnel itself
    if (!provisionCurrent(app.io, generation)) return null;
    if (st.tunnel_id.len == 0) {
        var hb: [8]u8 = undefined;
        st.tunnel_name = std.fmt.allocPrint(a, "veil-{s}", .{hex4(app.io, &hb)}) catch return null;
        const url = std.fmt.allocPrint(a, "{s}/accounts/{s}/cfd_tunnel", .{ root, acct }) catch return null;
        const body = std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"config_src\":\"cloudflare\"}}", .{st.tunnel_name}) catch return null;
        const raw = apiJson(app, a, "POST", url, body, tok.key) orelse {
            st.last_error = "could not reach the Cloudflare API";
            return null;
        };
        const T = struct { success: bool = false, result: ?struct { id: []const u8 = "" } = null };
        const t = std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true }) catch {
            st.last_error = "unreadable tunnel reply from the Cloudflare API";
            return null;
        };
        if (!t.success or t.result == null or t.result.?.id.len == 0) {
            st.last_error = explain(a, "creating the tunnel failed", firstError(a, raw));
            return null;
        }
        st.tunnel_id = t.result.?.id;
        st.created_at = nowS(app.io);
    }

    // ---- 3. a hostname: the one asked for, else veil.<zone>, else veil-<hex>.<zone> when that is taken
    if (!provisionCurrent(app.io, generation)) return null;
    if (st.hostname.len == 0) {
        const want = if (st.want_hostname.len > 0) st.want_hostname else (std.fmt.allocPrint(a, "veil.{s}", .{st.zone_name}) catch return null);
        const url = std.fmt.allocPrint(a, "{s}/zones/{s}/dns_records?name={s}", .{ root, st.zone_id, want }) catch return null;
        var taken = false;
        var ours: []const u8 = ""; // a record for `want` that already points at this tunnel, from an earlier run
        if (apiJson(app, a, "GET", url, "", tok.key)) |raw| {
            const D = struct { success: bool = false, result: []const struct { id: []const u8 = "", content: []const u8 = "" } = &.{} };
            if (std.json.parseFromSliceLeaky(D, a, raw, .{ .ignore_unknown_fields = true })) |d| {
                for (d.result) |rec| {
                    if (std.mem.indexOf(u8, rec.content, st.tunnel_id) != null) ours = rec.id else taken = true;
                }
            } else |_| {}
        }
        // A HOSTNAME CHANGE: tunnelSet clears the hostname when the request moves, so ids still in the state
        // belong to the OLD name, and steps 5 and 6 create a record and an Access app only where no id is held.
        // Unless the lookup just found that very record under the new name (the name did not really change),
        // both come off the account here - the old name stops pointing at this tunnel, and the new one gets its
        // own record and its own Access app instead of borrowing the old name's.
        if (st.dns_record_id.len > 0 or st.access_app_id.len > 0) {
            const same = !taken and ours.len > 0 and std.mem.eql(u8, ours, st.dns_record_id);
            if (!same) {
                if (!provisionCurrent(app.io, generation)) return null;
                if (!retireHostname(app, a, st, tok)) return null;
            }
        }
        if (taken) {
            var hb: [8]u8 = undefined;
            st.hostname = std.fmt.allocPrint(a, "veil-{s}.{s}", .{ hex4(app.io, &hb)[0..4], st.zone_name }) catch return null;
        } else {
            st.hostname = want;
            if (ours.len > 0) st.dns_record_id = ours;
        }
    }

    // ---- 4. ingress: the hostname → this server, everything else → 404
    if (!provisionCurrent(app.io, generation)) return null;
    {
        const url = std.fmt.allocPrint(a, "{s}/accounts/{s}/cfd_tunnel/{s}/configurations", .{ root, acct, st.tunnel_id }) catch return null;
        const body = ingressBody(a, st.hostname, server_port) catch return null;
        const raw = apiJson(app, a, "PUT", url, body, tok.key) orelse {
            st.last_error = "could not reach the Cloudflare API";
            return null;
        };
        const msg = firstError(a, raw);
        if (msg.len > 0) {
            st.last_error = explain(a, "configuring the tunnel's ingress failed", msg);
            return null;
        }
    }

    // ---- 5. DNS: hostname → <tunnel>.cfargotunnel.com, proxied
    if (!provisionCurrent(app.io, generation)) return null;
    if (st.dns_record_id.len == 0) {
        const url = std.fmt.allocPrint(a, "{s}/zones/{s}/dns_records", .{ root, st.zone_id }) catch return null;
        const body = std.fmt.allocPrint(a, "{{\"type\":\"CNAME\",\"name\":\"{s}\",\"content\":\"{s}.cfargotunnel.com\",\"proxied\":true,\"ttl\":1,\"comment\":\"veil tunnel\"}}", .{ st.hostname, st.tunnel_id }) catch return null;
        const raw = apiJson(app, a, "POST", url, body, tok.key) orelse {
            st.last_error = "could not reach the Cloudflare API";
            return null;
        };
        const R = struct { success: bool = false, result: ?struct { id: []const u8 = "" } = null };
        const r = std.json.parseFromSliceLeaky(R, a, raw, .{ .ignore_unknown_fields = true }) catch {
            st.last_error = "unreadable DNS reply from the Cloudflare API";
            return null;
        };
        if (!r.success or r.result == null) {
            st.last_error = explain(a, "creating the DNS record failed", firstError(a, raw));
            return null;
        }
        st.dns_record_id = r.result.?.id;
    }
    st.url = std.fmt.allocPrint(a, "https://{s}", .{st.hostname}) catch return null;
    st.mode = "named";

    // ---- 6. Access in front: only the login's own email may pass. Best-effort — an account without a
    // Zero Trust organization simply reports "protected by your veil login" instead.
    if (st.access_app_id.len == 0 and email.len > 0) access: {
        if (!provisionCurrent(app.io, generation)) return null;
        const ourl = std.fmt.allocPrint(a, "{s}/accounts/{s}/access/organizations", .{ root, acct }) catch break :access;
        const oraw = apiJson(app, a, "GET", ourl, "", tok.key) orelse break :access;
        const O = struct { success: bool = false, result: ?struct { auth_domain: []const u8 = "" } = null };
        const o = std.json.parseFromSliceLeaky(O, a, oraw, .{ .ignore_unknown_fields = true }) catch break :access;
        if (!o.success or o.result == null or o.result.?.auth_domain.len == 0) break :access;
        if (!provisionCurrent(app.io, generation)) return null;
        // ZONE-level Access apps: the login carries zone-access.* (the account-level access.* ids are not
        // grantable to this client - probed live), and a named tunnel always has a zone.
        const aurl = std.fmt.allocPrint(a, "{s}/zones/{s}/access/apps", .{ root, st.zone_id }) catch break :access;
        const abody = std.fmt.allocPrint(a, "{{\"name\":\"veil ({s})\",\"domain\":\"{s}\",\"type\":\"self_hosted\",\"session_duration\":\"24h\",\"app_launcher_visible\":false}}", .{ st.hostname, st.hostname }) catch break :access;
        const araw = apiJson(app, a, "POST", aurl, abody, tok.key) orelse break :access;
        const A = struct { success: bool = false, result: ?struct { id: []const u8 = "" } = null };
        const ap = std.json.parseFromSliceLeaky(A, a, araw, .{ .ignore_unknown_fields = true }) catch break :access;
        if (!ap.success or ap.result == null) {
            log.warn("Access application not created ({s}) - the tunnel is protected by the veil login only", .{firstError(a, araw)});
            break :access;
        }
        st.access_app_id = ap.result.?.id;
        if (!provisionCurrent(app.io, generation)) return null;
        const purl = std.fmt.allocPrint(a, "{s}/zones/{s}/access/apps/{s}/policies", .{ root, st.zone_id, st.access_app_id }) catch break :access;
        var eb: std.ArrayListUnmanaged(u8) = .empty;
        eb.appendSlice(a, "{\"name\":\"owner only\",\"decision\":\"allow\",\"precedence\":1,\"include\":[{\"email\":{\"email\":") catch break :access;
        http.jstr(a, &eb, email) catch break :access;
        eb.appendSlice(a, "}}]}") catch break :access;
        const praw = apiJson(app, a, "POST", purl, eb.items, tok.key) orelse break :access;
        const pp = std.json.parseFromSliceLeaky(A, a, praw, .{ .ignore_unknown_fields = true }) catch break :access;
        if (pp.success and pp.result != null) st.access_policy_id = pp.result.?.id;
    }

    // ---- 7. the connector's token
    if (!provisionCurrent(app.io, generation)) return null;
    const turl = std.fmt.allocPrint(a, "{s}/accounts/{s}/cfd_tunnel/{s}/token", .{ root, acct, st.tunnel_id }) catch return null;
    const traw = apiJson(app, a, "GET", turl, "", tok.key) orelse {
        st.last_error = "could not reach the Cloudflare API";
        return null;
    };
    const K = struct { success: bool = false, result: []const u8 = "" };
    const k = std.json.parseFromSliceLeaky(K, a, traw, .{ .ignore_unknown_fields = true }) catch {
        st.last_error = "unreadable token reply from the Cloudflare API";
        return null;
    };
    if (!k.success or k.result.len == 0) {
        st.last_error = explain(a, "fetching the tunnel token failed", firstError(a, traw));
        return null;
    }
    return k.result;
}

fn provisionCurrent(io: std.Io, generation: ?u64) bool {
    return if (generation) |g| startupCurrent(io, g) else true;
}

/// Take the current hostname off the account: its Access application, then its DNS record, both filed under
/// `st.zone_id`. Only confirmed removals clear their ids; a partial failure keeps the remaining ids for retry.
fn retireHostname(app: *App, a: std.mem.Allocator, st: *State, tok: Tok) bool {
    return retireHostnameWith(RemoteDelete, app, a, st, tok);
}

fn retireHostnameWith(comptime Remote: type, app: *App, a: std.mem.Allocator, st: *State, tok: Tok) bool {
    const root = app.cf_api_root;
    if (st.zone_id.len == 0 and (st.access_app_id.len > 0 or st.dns_record_id.len > 0)) {
        st.last_error = "the hostname's Cloudflare zone is missing; its saved resource ids were retained for review";
        return false;
    }
    var confirmed = true;
    if (st.access_app_id.len > 0) {
        const url = std.fmt.allocPrint(a, "{s}/zones/{s}/access/apps/{s}", .{ root, st.zone_id, st.access_app_id }) catch return false;
        if (Remote.request(app, a, url, tok.key) == .confirmed) {
            st.access_app_id = "";
            st.access_policy_id = "";
        } else confirmed = false;
    }
    if (st.dns_record_id.len > 0) {
        const url = std.fmt.allocPrint(a, "{s}/zones/{s}/dns_records/{s}", .{ root, st.zone_id, st.dns_record_id }) catch return false;
        if (Remote.request(app, a, url, tok.key) == .confirmed) st.dns_record_id = "" else confirmed = false;
    }
    if (!confirmed) st.last_error = "Cloudflare did not confirm removal of every hostname resource; remaining ids and credentials were retained for retry";
    return confirmed;
}

/// Tear the account side down in dependency order. Failed or unknown steps retain their ids and credentials.
fn deprovision(app: *App, a: std.mem.Allocator, st: *State, tok: Tok) bool {
    return deprovisionWith(RemoteDelete, app, a, st, tok);
}

fn deprovisionWith(comptime Remote: type, app: *App, a: std.mem.Allocator, st: *State, tok: Tok) bool {
    if (!retireHostnameWith(Remote, app, a, st, tok)) return false;
    const root = app.cf_api_root;
    const acct = tok.account_id;
    if (st.tunnel_id.len > 0) {
        const connections = std.fmt.allocPrint(a, "{s}/accounts/{s}/cfd_tunnel/{s}/connections", .{ root, acct, st.tunnel_id }) catch return false;
        if (Remote.request(app, a, connections, tok.key) != .confirmed) {
            st.last_error = "Cloudflare did not confirm removal of the tunnel connections; ids and credentials were retained for retry";
            return false;
        }
        const tunnel = std.fmt.allocPrint(a, "{s}/accounts/{s}/cfd_tunnel/{s}", .{ root, acct, st.tunnel_id }) catch return false;
        if (Remote.request(app, a, tunnel, tok.key) != .confirmed) {
            st.last_error = "Cloudflare did not confirm removal of the tunnel; ids and credentials were retained for retry";
            return false;
        }
        st.tunnel_id = "";
        st.tunnel_name = "";
    }
    return true;
}

// ------------------------------------------------------------------------------------------ the child
/// The hostname the world will ask DNS for: the named hostname, or the quick tunnel's trycloudflare host.
fn publicHost(st: *const State) []const u8 {
    if (std.mem.eql(u8, st.mode, "named") and st.hostname.len > 0) return st.hostname;
    return hostOf(st.url);
}

/// Does Cloudflare Access stand in front of the address being served? Only a named tunnel's hostname has an
/// Access application. A quick tunnel keeps the named ids in its state for the next "use my domain" flip, and
/// they say nothing about a trycloudflare.com address, so a policy id alone must never claim protection.
fn accessGuarded(st: *const State) bool {
    return std.mem.eql(u8, st.mode, "named") and st.access_policy_id.len > 0;
}

/// `https://host[/...]` -> `host`; "" when there is no host.
fn hostOf(url: []const u8) []const u8 {
    const rest = if (std.mem.startsWith(u8, url, "https://")) url["https://".len..] else if (std.mem.startsWith(u8, url, "http://")) url["http://".len..] else url;
    const end = std.mem.indexOfAny(u8, rest, "/:?#") orelse rest.len;
    return rest[0..end];
}

/// The dns-json verdict: NOERROR (Status 0) with at least one answer means published. NXDOMAIN is Status 3.
fn dohSaysPublished(a: std.mem.Allocator, body: []const u8) bool {
    const Reply = struct { Status: i64 = -1, Answer: ?[]const struct { data: []const u8 = "" } = null };
    const rep = std.json.parseFromSliceLeaky(Reply, a, body, .{ .ignore_unknown_fields = true }) catch return false;
    if (rep.Status != 0) return false;
    const ans = rep.Answer orelse return false;
    return ans.len > 0;
}

/// Ask Cloudflare's own resolver (DNS over HTTPS) whether `host` is published. Never the machine's resolver.
fn publishedAtCloudflare(app: *App, a: std.mem.Allocator, host: []const u8) bool {
    const url = std.fmt.allocPrint(a, DOH_URL ++ "?name={s}&type=A", .{host}) catch return false;
    // bounded.run: an answer past 16 KiB can hang std.process.run on Windows (see bounded.zig)
    var r = bounded.run(app.gpa, app.io, .{ .argv = &.{ "curl", "-sS", "--max-time", "10", "-H", "accept: application/dns-json", url }, .bound_ms = 25_000, .stdout_limit = 16 << 10, .stderr_limit = 4096, .stderr_tail = true });
    defer r.deinit(app.gpa);
    if (!r.ok()) return false;
    return dohSaysPublished(a, r.stdout);
}

/// Wait, up to PUBLISH_BUDGET_S, for Cloudflare's resolver to publish the hostname. Returns whether it did;
/// after the budget the URL is shown anyway, flagged `published:false`.
///
/// WHY: a quick tunnel's hostname is minted when the connector registers and reaches Cloudflare's
/// authoritative servers some seconds later. Any query from this network in that window - the owner's
/// browser, a phone on the same wifi - gets NXDOMAIN from the local resolver, which then caches the miss
/// for trycloudflare.com's negative TTL: 1800 seconds. Measured on the dev machine: a probe 4 s after
/// registration left the address unreachable for half an hour; the next address, published 9 s in and
/// asked by nobody until then, resolved everywhere at once. So nothing asks until Cloudflare says yes.
fn awaitPublished(app: *App, a: std.mem.Allocator, host: []const u8, generation: u64) bool {
    if (host.len == 0) return false;
    const t0 = nowS(app.io);
    while (nowS(app.io) - t0 < PUBLISH_BUDGET_S) {
        if (!startupCurrent(app.io, generation) or exited.load(.monotonic)) return false;
        if (publishedAtCloudflare(app, a, host)) return true;
        bu.sleepMs(3000);
    }
    return false;
}

fn childMatchesLocked(generation: u64) bool {
    return live.child_generation == generation and live.child != null;
}

fn releaseChildLocked(generation: u64) void {
    if (!childMatchesLocked(generation)) return;
    if (builtin.os.tag == .windows) if (live.signal_handle) |handle| std.os.windows.CloseHandle(handle);
    live.signal_handle = null;
    live.child = null;
    live.child_pid = null;
    live.waiter_active = false;
    exited.store(true, .monotonic);
    if (live.generation == generation and (live.phase == .live or live.phase == .starting or live.phase == .publishing)) {
        setErrLocked("cloudflared exited - see cf_tunnel.log in the user's data dir");
    }
}

const ProcessState = enum { alive, dead, unknown };

fn waitHandle(handle: std.os.windows.HANDLE) ProcessState {
    return switch (WindowsProcess.WaitForSingleObject(handle, 0)) {
        0 => .dead,
        0x102 => .alive,
        else => .unknown,
    };
}

// On POSIX, a nonblocking wait and the following signal share mu. An owned child cannot be
// reaped between them, so the pid still names that child. No other code waits for this POSIX child.
// On Windows, the duplicate handle stays pinned even after Child.wait closes its original handle.
fn pollChildLocked(io: std.Io, generation: u64) ProcessState {
    if (!childMatchesLocked(generation)) return .dead;
    const child = &live.child.?;
    if (builtin.os.tag == .windows) {
        const handle = live.signal_handle orelse if (!live.waiter_active) child.id else null;
        const state = waitHandle(handle orelse return .unknown);
        if (state != .dead) return state;
        if (live.waiter_active) return .alive; // the sole Windows reaper has not released its slot yet
        if (child.id != null) _ = child.wait(io) catch return .unknown;
        releaseChildLocked(generation);
        return .dead;
    } else {
        // startChild ignores all three streams and does not request rusage. Native waitpid therefore
        // owns the entire POSIX cleanup; calling Child.wait after this would be a second reap.
        std.debug.assert(child.stdin == null and child.stdout == null and child.stderr == null and !child.request_resource_usage_statistics);
        const pid = child.id orelse return .unknown;
        var status: c_int = 0;
        const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (result == 0) return .alive;
        if (result == pid) {
            child.id = null;
            releaseChildLocked(generation);
            return .dead;
        }
        // ECHILD or any other failure is not ownership evidence. In particular, never signal a
        // potentially reused pid after losing the wait relationship.
        return .unknown;
    }
}

const ProcessSignals = struct {
    fn send(child: *std.process.Child, handle: ?std.os.windows.HANDLE, watcher: bool, force: bool) void {
        if (builtin.os.tag == .windows) {
            const stable = handle orelse if (!watcher) child.id else null;
            if (stable) |h| _ = WindowsProcess.TerminateProcess(h, 1);
        } else {
            _ = std.c.kill(child.id.?, if (force) .KILL else .TERM);
        }
    }
};

fn signalChildLocked(comptime Signals: type, generation: u64, force: bool) void {
    if (!childMatchesLocked(generation)) return;
    Signals.send(&live.child.?, live.signal_handle, live.waiter_active, force);
}

fn waiter(io: std.Io, generation: u64) void {
    if (builtin.os.tag == .windows) {
        mu.lockUncancelable(io);
        const child = if (childMatchesLocked(generation)) &live.child.? else null;
        mu.unlock(io);
        if (child) |c| {
            while (true) {
                _ = c.wait(io) catch {
                    bu.sleepMs(100);
                    continue;
                };
                break;
            }
        }
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        releaseChildLocked(generation);
    } else {
        while (true) {
            mu.lockUncancelable(io);
            const state = pollChildLocked(io, generation);
            mu.unlock(io);
            if (state == .dead) return;
            bu.sleepMs(100);
        }
    }
}

/// Spawn the connector and watch its log until it registers (named: the LIVE_MARK line; quick: the
/// trycloudflare address) or the budget runs out. Returns null on success, else the error.
fn startChild(app: *App, a: std.mem.Allocator, uid: u64, st: *State, token: ?[]const u8, generation: u64) ?[]const u8 {
    const io = app.io;
    var lb: [700]u8 = undefined;
    const logp = logPath(app, uid, &lb) orelse return "data dir path too long";
    var port_b: [40]u8 = undefined;
    const origin = localOrigin(&port_b, server_port) catch return "oom";
    const base = environ_ptr orelse return "the tunnel was not configured at boot (no environment)";
    var env = base.clone(app.gpa) catch return "oom";
    defer env.deinit();
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(app.gpa);
    var pb2: [700]u8 = undefined;
    const pidp = pidPath(app, uid, &pb2) orelse return "data dir path too long";
    argv.appendSlice(app.gpa, &.{ st.binary, "tunnel", "--no-autoupdate", "--logfile", logp, "--pidfile", pidp }) catch return "oom";
    if (token) |t| {
        // THE TOKEN RIDES THE ENVIRONMENT. `--token` on the argv would show it to every process on the
        // machine (ps, Task Manager, the agent's own run_python); cloudflared reads TUNNEL_TOKEN itself.
        env.put("TUNNEL_TOKEN", t) catch return "oom";
        argv.append(app.gpa, "run") catch return "oom";
    } else {
        argv.appendSlice(app.gpa, &.{ "--url", origin }) catch return "oom";
    }
    {
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        // The last cancellation check and the actual spawn share Off's mutex. Once Off returns,
        // this generation cannot create a connector, even if an install/provision call finished late.
        if (!startupCurrentLocked(generation)) return "tunnel start cancelled";
        if (live.child != null) return "the previous cloudflared connector has not stopped";
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = logp, .data = "" }) catch {};
        std.Io.Dir.cwd().deleteFile(io, pidp) catch {};
        live.child = std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = &env,
            .create_no_window = true,
        }) catch return "could not start cloudflared";
        exited.store(false, .monotonic);
        live.child_generation = generation;
        live.child_pid = childPid(&live.child.?);
        if (builtin.os.tag == .windows) {
            live.signal_handle = duplicateChildHandle(&live.child.?) orelse return "could not pin the connector process handle";
        }
        live.started_at = nowS(io);
        live.uid = uid;
        live.phase = .starting;
        live.waiter_active = true;
        const th = vthread.spawn("tunnel-wait", waiter, .{ io, generation }) catch {
            live.waiter_active = false;
            // The caller's bounded stop owns cleanup when no watcher was launched. Keep the stable
            // process identity; neither a raw pid nor Child.kill may race a Windows watcher.
            return "could not start the connector watcher thread";
        };
        th.detach();
    }

    // watch the log
    const t0 = nowS(io);
    while (nowS(io) - t0 < START_BUDGET_S) {
        if (!startupCurrent(io, generation)) return "tunnel start cancelled";
        if (exited.load(.monotonic)) break;
        if (std.Io.Dir.cwd().readFileAlloc(io, logp, a, .limited(LOG_CAP))) |text| {
            if (token != null) {
                if (connectionRegistered(text)) return null;
            } else if (std.mem.indexOf(u8, text, ".trycloudflare.com")) |at| {
                // walk back to the scheme, forward to the end of the host
                var s = at;
                while (s > 0 and text[s - 1] != ' ' and text[s - 1] != '|' and text[s - 1] != '"') : (s -= 1) {}
                var e = at;
                while (e < text.len and text[e] != ' ' and text[e] != '|' and text[e] != '"' and text[e] != '\n' and text[e] != '\r') : (e += 1) {}
                const url = text[s..e];
                if (std.mem.startsWith(u8, url, "https://") and connectionRegistered(text)) {
                    st.url = a.dupe(u8, url) catch url;
                    return null;
                }
            }
            if (std.mem.indexOf(u8, text, "Unauthorized") != null or std.mem.indexOf(u8, text, "failed to run tunnel") != null or std.mem.indexOf(u8, text, "ERR ") != null and std.mem.indexOf(u8, text, "authenticat") != null) {
                return "cloudflared could not authenticate with this tunnel token - flip the switch off and on to re-provision";
            }
        } else |_| {}
        bu.sleepMs(700);
    }
    if (exited.load(.monotonic)) return "cloudflared exited before connecting. Check cf_tunnel.log and OS app approval; allow cloudflared outbound TCP/UDP 7844. No inbound firewall rule is needed.";
    return "Tunnel connection timed out. Check cf_tunnel.log; allow cloudflared outbound UDP 7844 (QUIC) or TCP 7844 (HTTP/2 fallback) in your firewall/VPN/network policy. HTTPS 443 alone is insufficient.";
}

test "a quick tunnel hostname alone does not establish Cloudflare connectivity" {
    try std.testing.expect(!connectionRegistered("Your quick Tunnel has been created! https://example.trycloudflare.com\n"));
    try std.testing.expect(!connectionRegistered("ERR failed to dial to edge with quic: timeout\n"));
    try std.testing.expect(connectionRegistered("INF Registered tunnel connection connIndex=0 protocol=http2\n"));
}

const PidRecord = union(enum) { absent, unknown, pid: u32 };

fn readPidRecord(app: *App, uid: u64) PidRecord {
    var pb: [700]u8 = undefined;
    const pidp = pidPath(app, uid, &pb) orelse return .unknown;
    const raw = std.Io.Dir.cwd().readFileAlloc(app.io, pidp, app.gpa, .limited(64)) catch |err| return if (err == error.FileNotFound) .absent else .unknown;
    defer app.gpa.free(raw);
    const pid = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \r\n\t"), 10) catch return .unknown;
    return if (pid == 0) .unknown else .{ .pid = pid };
}

fn readPid(app: *App, uid: u64) ?u32 {
    return switch (readPidRecord(app, uid)) {
        .pid => |pid| pid,
        else => null,
    };
}

const WindowsProcess = struct {
    extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) std.os.windows.HANDLE;
    extern "kernel32" fn DuplicateHandle(source_process: std.os.windows.HANDLE, source: std.os.windows.HANDLE, target_process: std.os.windows.HANDLE, target: *std.os.windows.HANDLE, access: u32, inherit: i32, options: u32) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, timeout: u32) callconv(.winapi) u32;
    extern "kernel32" fn TerminateProcess(handle: std.os.windows.HANDLE, code: u32) callconv(.winapi) i32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};

fn childPid(child: *const std.process.Child) ?u32 {
    const id = child.id orelse return null;
    const pid: u32 = if (builtin.os.tag == .windows) WindowsProcess.GetProcessId(id) else @intCast(id);
    return if (pid == 0) null else pid;
}

fn duplicateChildHandle(child: *const std.process.Child) ?std.os.windows.HANDLE {
    const process = WindowsProcess.GetCurrentProcess();
    var duplicate: std.os.windows.HANDLE = undefined;
    if (WindowsProcess.DuplicateHandle(process, child.id orelse return null, process, &duplicate, 0, 0, 2) == 0) return null;
    return duplicate;
}

// A legacy pidfile is not proof of ownership. It may be stale or name a reused pid; only positively
// absent processes can be forgotten. Never send a destructive signal through this path.
fn legacyPidState(pid: u32) ProcessState {
    if (pid == 0) return .unknown;
    if (builtin.os.tag == .windows) {
        const handle = WindowsProcess.OpenProcess(0x00100000, 0, pid) orelse
            return if (WindowsProcess.GetLastError() == 87) .dead else .unknown;
        defer std.os.windows.CloseHandle(handle);
        return waitHandle(handle);
    } else {
        const native_pid = std.math.cast(std.c.pid_t, pid) orelse return .unknown;
        return switch (std.c.errno(std.c.kill(native_pid, @enumFromInt(0)))) {
            .SUCCESS => .alive,
            .SRCH => .dead,
            else => .unknown,
        };
    }
}

/// Stop only this generation's owned child and positively verify its exit. A pidfile from a previous
/// process is never enough authority to kill a process. Unknown status preserves it and reports an error.
fn killChild(app: *App, uid: u64) ?u32 {
    return stopChildWith(struct {
        const state = legacyPidState;
    }, app, uid);
}

fn stopChildWith(comptime Legacy: type, app: *App, uid: u64) ?u32 {
    const io = app.io;
    mu.lockUncancelable(io);
    const generation: ?u64 = if (live.child != null) live.child_generation else null;
    const managed_pid = live.child_pid orelse 0;
    mu.unlock(io);
    if (generation) |g| {
        var tries: usize = 0;
        while (tries < 50) : (tries += 1) {
            mu.lockUncancelable(io);
            const state = pollChildLocked(io, g);
            if (state == .alive and (tries == 0 or tries == 20)) signalChildLocked(ProcessSignals, g, tries >= 20);
            mu.unlock(io);
            if (state == .dead) break;
            if (state == .unknown) return managed_pid;
            bu.sleepMs(100);
        }
        mu.lockUncancelable(io);
        const state = pollChildLocked(io, g);
        mu.unlock(io);
        if (state != .dead) return managed_pid;
    } else switch (readPidRecord(app, uid)) {
        .absent => {},
        .unknown => return 0,
        .pid => |saved| if (Legacy.state(saved) != .dead) return saved,
    }
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    live.url_len = 0;
    var pb: [700]u8 = undefined;
    if (pidPath(app, uid, &pb)) |pp| std.Io.Dir.cwd().deleteFile(io, pp) catch {};
    return null;
}

// ------------------------------------------------------------------------------------------ on / off
fn startupCurrentLocked(generation: u64) bool {
    return live.busy and live.worker_generation == generation and live.generation == generation and !live.closing;
}

fn startupCurrent(io: std.Io, generation: u64) bool {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    return startupCurrentLocked(generation);
}

fn reserveStartLocked(uid: u64) ?u64 {
    if (live.busy or live.stopping or live.closing) return null;
    live.generation +%= 1;
    live.worker_generation = live.generation;
    live.busy = true;
    live.uid = uid;
    live.delete_pending = false;
    live.stop_failed = false;
    live.phase = .installing;
    live.err_len = 0;
    live.url_len = 0;
    live.published = false;
    live.access = false;
    return live.generation;
}

fn saveStartup(app: *App, uid: u64, generation: u64, st: State, phase: ?Phase) bool {
    mu.lockUncancelable(app.io);
    defer mu.unlock(app.io);
    if (!startupCurrentLocked(generation)) return false;
    writeState(app, uid, st);
    if (phase) |p| live.phase = p;
    if (st.last_error.len > 0) setErrLocked(st.last_error);
    return true;
}

const ProductionStart = struct {
    const token = cf_oauth.resolveToken;
    const profile = cf_oauth.readProfile;
    const provision = provisionNamed;
    const start = startChild;
    const published = awaitPublished;
    const remove = deprovision;
    const stop = killChild;

    fn binary(app: *App, a: std.mem.Allocator, _: u64, st: *State) BinaryResult {
        return ensureBinary(app, a, st);
    }

    fn saveToken(app: *App, uid: u64, credential: []const u8) void {
        app.vault.put(uid, TOKEN_PROVIDER, credential, "") catch |e| log.warn("tunnel token could not be sealed into the vault ({t}); it is not persisted", .{e});
    }

    fn forgetToken(app: *App, uid: u64) bool {
        app.vault.del(uid, TOKEN_PROVIDER) catch return false;
        return true;
    }
};

fn deleteTunnel(comptime Ops: type, app: *App, a: std.mem.Allocator, uid: u64, st: *State, tok: ?Tok) bool {
    const previous = st.*;
    const has_resources = st.tunnel_id.len > 0 or st.dns_record_id.len > 0 or st.access_app_id.len > 0;
    var cleanup_tok = tok;
    if (has_resources and cleanup_tok == null) {
        // Off may cancel a reserved worker before it has resolved the account token at all.
        if (Ops.token(app, uid, a)) |t| cleanup_tok = .{ .key = t.key, .base_url = t.base_url, .account_id = t.account_id };
    }
    if (has_resources) {
        const t = cleanup_tok orelse {
            st.want_on = false;
            st.last_error = "the connector is stopped, but its Cloudflare resources could not be removed; reconnect to Cloudflare and retry Delete";
            return false;
        };
        if (!Ops.remove(app, a, st, t)) {
            st.want_on = false;
            if (st.last_error.len == 0) st.last_error = "Cloudflare resource removal could not be confirmed; ids and credentials were retained for retry";
            return false;
        }
    }
    if (!Ops.forgetToken(app, uid)) {
        st.* = previous;
        st.want_on = false;
        st.last_error = "the connector is stopped, but removal of its saved tunnel token could not be confirmed; retry Delete";
        return false;
    }
    st.* = .{};
    return true;
}

// A cancelled worker owns its partially provisioned state until it finishes. Off does not delete a stale
// on-disk snapshot while an API reply is still adding ids, and a new On cannot reuse those ids mid-cleanup.
fn finishStartup(comptime Ops: type, app: *App, a: std.mem.Allocator, uid: u64, generation: u64, st: *State, tok: ?Tok) void {
    while (true) {
        mu.lockUncancelable(app.io);
        if (!live.busy or live.worker_generation != generation) {
            mu.unlock(app.io);
            return;
        }
        if (live.stopping) {
            mu.unlock(app.io);
            bu.sleepMs(10);
            continue;
        }
        if (live.generation == generation) {
            live.busy = false;
            mu.unlock(app.io);
            return;
        }
        const deleting = live.delete_pending and !live.stop_failed;
        const closing = live.closing;
        mu.unlock(app.io);
        // No replacement can start while busy is held. A delete requested during a late API result uses
        // this worker's complete ids; a normal Off keeps them for reuse rather than deleting an old tunnel.
        const deleted = !deleting or deleteTunnel(Ops, app, a, uid, st, tok);
        mu.lockUncancelable(app.io);
        if (live.stopping or (!deleting and live.delete_pending and !live.stop_failed)) {
            mu.unlock(app.io);
            continue;
        }
        if (!closing) st.want_on = false;
        if (!deleted) {
            live.stop_failed = true;
            setErrLocked(st.last_error);
        } else st.last_error = if (live.stop_failed) live.err[0..live.err_len] else "";
        writeState(app, uid, st.*);
        live.busy = false;
        live.delete_pending = false;
        if (!live.stop_failed and live.child == null) {
            live.phase = .off;
            live.err_len = 0;
        }
        live.url_len = 0;
        live.published = false;
        live.access = false;
        mu.unlock(app.io);
        return;
    }
}

/// Bring the tunnel up for `uid` (the owner). Every refusal is a sentence the status shows.
pub fn turnOn(app: *App, uid: u64) void {
    turnOnAt(app, uid, null);
}

fn turnOnAt(app: *App, uid: u64, expected: ?u64) void {
    mu.lockUncancelable(app.io);
    const generation = if (expected == null or live.generation == expected.?) reserveStartLocked(uid) else null;
    mu.unlock(app.io);
    runStartup(ProductionStart, app, uid, generation orelse return);
}

fn runStartup(comptime Ops: type, app: *App, uid: u64, generation: u64) void {
    const io = app.io;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    mu.lockUncancelable(io);
    var st = readState(app, uid, a);
    mu.unlock(io);
    var saved_tok: ?Tok = null;
    defer finishStartup(Ops, app, a, uid, generation, &st, saved_tok);
    if (!startupCurrent(io, generation)) return;
    st.want_on = true;
    st.last_error = "";

    if (app.open_registration) {
        st.last_error = "open registration is on: anyone who found the URL could create an account. Close it (NL_OPEN_REGISTRATION=0) and flip the switch again";
        _ = saveStartup(app, uid, generation, st, .err);
        return;
    }
    const tok = Ops.token(app, uid, a) orelse {
        st.last_error = "not connected to Cloudflare - log in with Cloudflare first";
        _ = saveStartup(app, uid, generation, st, .err);
        return;
    };
    saved_tok = .{ .key = tok.key, .base_url = tok.base_url, .account_id = tok.account_id };
    const prof = Ops.profile(app, uid, a) orelse cf_oauth.Profile{};

    if (!saveStartup(app, uid, generation, st, .installing)) return;
    switch (Ops.binary(app, a, uid, &st)) {
        .path => |p| st.binary = p,
        .fail => |m| {
            st.last_error = m;
            _ = saveStartup(app, uid, generation, st, .err);
            return;
        },
    }
    if (!saveStartup(app, uid, generation, st, null)) return;

    // a connector left over from a previous server instance must not run beside the new one
    // Stop any current/previous connector, including one not yet able to write its pidfile.
    if (Ops.stop(app, uid) != null) {
        st.last_error = "the previous cloudflared connector could not be stopped";
        _ = saveStartup(app, uid, generation, st, .err);
        return;
    }

    if (!saveStartup(app, uid, generation, st, .provisioning)) return;
    var token: ?[]const u8 = null;
    if (st.use_domain) {
        st.mode = "named";
        if (Ops.provision(app, a, uid, &st, saved_tok.?, prof.email, generation)) |t| {
            token = t;
            mu.lockUncancelable(io);
            if (!startupCurrentLocked(generation)) {
                mu.unlock(io);
                return;
            }
            Ops.saveToken(app, uid, t);
            mu.unlock(io);
        } else {
            if (st.last_error.len == 0) st.last_error = "provisioning the tunnel on your account failed";
            _ = saveStartup(app, uid, generation, st, .err);
            return;
        }
    } else {
        // THE DEFAULT: a confidential address. No tunnel, no DNS, nothing on any domain the user owns - a
        // random trycloudflare.com hostname that only the owner is ever shown, and that changes each start.
        st.mode = "quick";
        st.url = "";
    }
    if (!saveStartup(app, uid, generation, st, null)) return;

    if (Ops.start(app, a, uid, &st, token, generation)) |err| {
        _ = Ops.stop(app, uid);
        st.last_error = err;
        _ = saveStartup(app, uid, generation, st, .err);
        return;
    }
    // HOLD THE ADDRESS BACK until Cloudflare's own resolver publishes it. The first DNS query from this
    // network decides whether the URL works for the next half hour (see awaitPublished) - so nothing, not
    // the status poll, not the owner's browser, gets to ask before Cloudflare answers.
    if (!saveStartup(app, uid, generation, st, .publishing)) return;
    const published = Ops.published(app, a, publicHost(&st), generation);
    if (exited.load(.monotonic)) {
        st.last_error = "cloudflared exited while the address was being published - see cf_tunnel.log in the user's data dir";
        _ = saveStartup(app, uid, generation, st, .err);
        return;
    }
    {
        mu.lockUncancelable(io);
        defer mu.unlock(io);
        if (!startupCurrentLocked(generation) or exited.load(.monotonic)) return;
        live.phase = .live;
        live.published = published;
        live.access = accessGuarded(&st);
        const ml = @min(st.mode.len, live.mode.len);
        @memcpy(live.mode[0..ml], st.mode[0..ml]);
        live.mode_len = ml;
        setUrlLocked(st.url);
    }
    log.info("Cloudflare tunnel: {s}  ({s}{s}{s})", .{ st.url, if (std.mem.eql(u8, st.mode, "quick")) "confidential address" else st.hostname, if (accessGuarded(&st)) ", Access: owner only" else ", veil login only", if (published) "" else "; NOT yet published by Cloudflare's resolver - give it a minute" });
}

/// Stop the connector; with `delete`, also remove the tunnel, its DNS record and its Access app from the
/// account and forget the sealed token.
pub fn turnOff(app: *App, uid: u64, delete: bool) void {
    _ = stopTunnel(app, uid, delete);
}

const StopResult = struct { ok: bool = true, pending: bool = false, deleted: bool = false };

fn stopTunnel(app: *App, uid: u64, delete: bool) StopResult {
    const io = app.io;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    mu.lockUncancelable(io);
    live.generation +%= 1; // cancel even a worker whose thread has not started yet
    live.delete_pending = live.delete_pending or delete;
    if (live.stopping) {
        mu.unlock(io);
        return .{ .pending = true };
    }
    live.stopping = true; // no new start may overlap the kill, state write or remote delete
    live.phase = .stopping;
    const starting = live.busy;
    var st = readState(app, uid, a);
    st.want_on = false;
    st.last_error = "";
    writeState(app, uid, st);
    mu.unlock(io);
    const still = killChild(app, uid);
    mu.lockUncancelable(io);
    live.stop_failed = still != null;
    if (still) |p| {
        // never say "off" over a connector that is still serving the URL
        st.last_error = std.fmt.allocPrint(a, "could not confirm that cloudflared has stopped (recorded pid {d}); inspect the previous connector before retrying. An unowned process is never stopped automatically", .{p}) catch "could not confirm that cloudflared has stopped";
        writeState(app, uid, st);
        setErrLocked(st.last_error);
        live.delete_pending = false;
        live.stopping = false;
        mu.unlock(io);
        return .{ .ok = false, .pending = starting };
    }
    live.phase = .off;
    live.err_len = 0;
    live.url_len = 0;
    live.published = false;
    live.access = false;
    if (starting) {
        // Its in-memory state may still receive ids from an already submitted API request. The worker
        // keeps busy until it has saved those ids or deleted them; Off never cleans an obsolete snapshot.
        live.stopping = false;
        mu.unlock(io);
        return .{ .pending = true };
    }
    const deleting = live.delete_pending;
    mu.unlock(io);
    var delete_ok = true;
    if (deleting) {
        const tok = cf_oauth.resolveToken(app, uid, a);
        delete_ok = deleteTunnel(ProductionStart, app, a, uid, &st, if (tok) |t| .{ .key = t.key, .base_url = t.base_url, .account_id = t.account_id } else null);
    }
    mu.lockUncancelable(io);
    // A second Off may have added delete while the first one was stopping. Carry it out before
    // releasing the operation, rather than letting it delete a later start's state.
    if (!deleting and live.delete_pending) {
        mu.unlock(io);
        const tok = cf_oauth.resolveToken(app, uid, a);
        delete_ok = deleteTunnel(ProductionStart, app, a, uid, &st, if (tok) |t| .{ .key = t.key, .base_url = t.base_url, .account_id = t.account_id } else null);
        mu.lockUncancelable(io);
    }
    writeState(app, uid, st);
    const deleted = live.delete_pending;
    live.delete_pending = false;
    live.stopping = false;
    live.phase = .off;
    live.err_len = 0;
    live.url_len = 0;
    live.access = false;
    if (!delete_ok) setErrLocked(st.last_error);
    mu.unlock(io);
    return .{ .ok = delete_ok, .deleted = deleted and delete_ok };
}

/// The switch flip's own thread. Every wait on it - the connector's log (startChild), Cloudflare's resolver
/// (awaitPublished), a connector being stopped (killChild) - sleeps through bu.sleepMs, never io.sleep, and so
/// does bootThread's start delay. On Windows io.sleep parks the thread on the runtime's per-thread alert
/// (NtWaitForAlertByThreadId), and on a plain std.Thread like this one a wake the runtime did not ask for is
/// `unreachable` - undefined behaviour in the ReleaseFast build. Alerts are sticky, so one stray alert lands in
/// the next park (desk/src/nap.zig has the 2026-09-02 desk freeze it caused). killChild also runs on an httpz
/// worker (turnOff) and at shutdown, plain threads as well. kernel32 Sleep is non-alertable: no alert can end it.
fn onThread(app: *App, uid: u64, generation: u64) void {
    runStartup(ProductionStart, app, uid, generation);
}

// ------------------------------------------------------------------------------------------ boot
/// The owner: the first admin whose login is connected to Cloudflare.
fn ownerUid(app: *App) ?u64 {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const users = app.auth.listUsers(a) catch return null;
    for (users) |ui| {
        const u = app.auth.userById(ui.id) orelse continue;
        if (!app.auth.isAdmin(u)) continue;
        if (cf_oauth.readProfile(app, ui.id, a) != null) return ui.id;
    }
    return null;
}

fn bootThread(app: *App, forced: bool, generation: u64) void {
    bu.sleepMs(1500); // a plain thread: never io.sleep (see onThread)
    const uid = ownerUid(app) orelse {
        if (forced) log.warn("NL_TUNNEL is set but no admin login is connected to Cloudflare - log in with Cloudflare first, then flip the switch (or restart)", .{});
        return;
    };
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const st = readState(app, uid, arena.allocator());
    if (forced or st.want_on) {
        log.info("Cloudflare tunnel: bringing it up{s}", .{if (forced) " (NL_TUNNEL)" else " (the switch was left on)"});
        turnOnAt(app, uid, generation);
    }
}

/// At boot: restore a switch that was left on, or force it on for NL_TUNNEL / --tunnel. Asynchronous — the
/// server must not wait on the Cloudflare API to start listening.
pub fn bootAsync(app: *App, forced: bool) void {
    mu.lockUncancelable(app.io);
    const generation = live.generation;
    mu.unlock(app.io);
    const th = vthread.spawn("tunnel-boot", bootThread, .{ app, forced, generation }) catch return;
    th.detach();
}

/// Stop the connector when the server shuts down in order, so it does not outlive the server it proxies to.
/// main calls it when the desk window closes (app mode) and when `listen` returns (server-only). The switch
/// position is left alone: a tunnel that was on comes back at the next boot. A server that is KILLED runs none
/// of this. A prior-run pidfile is retained for review while its process is present or cannot be verified;
/// in app mode on Windows the connector normally dies with the process tree's kill-on-close job (unless
/// NL_NO_JOB_OBJECT is set).
pub fn shutdown(app: *App) void {
    mu.lockUncancelable(app.io);
    live.generation +%= 1;
    live.closing = true;
    live.stopping = true;
    const uid = live.uid;
    mu.unlock(app.io);
    if (uid != 0) _ = killChild(app, uid);
    mu.lockUncancelable(app.io);
    live.stopping = false;
    mu.unlock(app.io);
}

// ------------------------------------------------------------------------------------------ routes
/// GET /api/v1/oauth/cloudflare/tunnel — the snapshot. Any logged-in user may look; only the owner sees the
/// switch enabled (admin:true), and a non-owner is never shown the URL of a server they do not own.
pub fn tunnelStatus(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireUser(app, req, res) orelse return;
    const admin = app.auth.isAdmin(u);
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var connected = false;
    if (app.vault.resolveOAuth(u.id, cf_oauth.CF_PROVIDER, a)) |b| connected = b.refresh_token.len > 0;
    const st = readState(app, u.id, a);
    var phase: Phase = .off;
    var url: []const u8 = "";
    var err: []const u8 = "";
    var access = false;
    var since: i64 = 0;
    var busy = false;
    var published = false;
    {
        mu.lockUncancelable(app.io);
        defer mu.unlock(app.io);
        phase = live.phase;
        published = live.published;
        url = a.dupe(u8, live.url[0..live.url_len]) catch "";
        err = a.dupe(u8, live.err[0..live.err_len]) catch "";
        access = live.access;
        since = live.started_at;
        busy = live.busy or live.stopping;
    }
    if (err.len == 0) err = st.last_error;
    if (!admin) {
        url = "";
        err = "";
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(app.gpa);
    try out.print(app.gpa, "{{\"ok\":true,\"connected\":{},\"admin\":{},\"state\":\"{s}\",\"on\":{},\"busy\":{},\"live\":{},\"published\":{},\"access\":{},\"since\":{d},\"open_registration\":{},\"use_domain\":{},\"url\":", .{ connected, admin, phaseName(phase), st.want_on, busy, phase == .live, phase == .live and published, access, since, app.open_registration, st.use_domain });
    try http.jstr(app.gpa, &out, url);
    try out.appendSlice(app.gpa, ",\"want_hostname\":");
    try http.jstr(app.gpa, &out, if (admin) st.want_hostname else "");
    try out.appendSlice(app.gpa, ",\"hostname\":");
    try http.jstr(app.gpa, &out, if (admin) st.hostname else "");
    try out.appendSlice(app.gpa, ",\"mode\":");
    try http.jstr(app.gpa, &out, st.mode);
    try out.appendSlice(app.gpa, ",\"zone\":");
    try http.jstr(app.gpa, &out, if (admin) st.zone_name else "");
    try out.appendSlice(app.gpa, ",\"cloudflared\":");
    try http.jstr(app.gpa, &out, st.binary);
    try out.appendSlice(app.gpa, ",\"last_error\":");
    try http.jstr(app.gpa, &out, err);
    try out.append(app.gpa, '}');
    res.content_type = .JSON;
    res.body = try res.arena.dupe(u8, out.items);
}

const SetReq = struct { on: bool, delete: bool = false, use_domain: ?bool = null, hostname: ?[]const u8 = null };

/// POST /api/v1/oauth/cloudflare/tunnel {on[, delete]} — the switch. Owner only. Answers at once; the work
/// runs on its own thread and the status poll reports the phases and then the URL.
pub fn tunnelSet(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const u = requireAdmin(app, req, res) orelse return;
    const body = (req.json(SetReq) catch return badReq(res, "malformed JSON body")) orelse return badReq(res, "bad body");
    if (body.on) {
        if (app.open_registration) return badReq(res, "open registration is on: close it (NL_OPEN_REGISTRATION=0) before exposing this server");
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // the choice rides with the flip and is remembered: confidential (default) or one of the user's domains
        // Validate the input before taking the switch lock; token refresh belongs to the cancellable worker.
        if (body.hostname) |h| {
            const t = std.mem.trim(u8, h, " \r\n\t");
            if (t.len > 0 and !hostnameOk(t)) return badReq(res, "hostname must be lowercase letters, digits, dots and hyphens, like veil.example.com");
        }
        mu.lockUncancelable(app.io);
        if (live.busy or live.stopping or live.closing) {
            mu.unlock(app.io);
            return badReq(res, "a switch flip is already in progress");
        }
        var st = readState(app, u.id, a);
        var changed = false;
        if (body.use_domain) |ud| {
            changed = changed or ud != st.use_domain;
            st.use_domain = ud;
        }
        if (body.hostname) |h| {
            const t = std.mem.trim(u8, h, " \r\n\t");
            if (!std.mem.eql(u8, t, st.want_hostname)) {
                changed = true;
                st.want_hostname = t;
                st.hostname = ""; // re-derive the effective hostname from the new request
            }
        }
        const generation: u64 = blk: {
            // ALREADY ON with the same choice: say so, do not restart it. A restart would mint a new address
            // and drop every open session for nothing - and the old URL was on display while it happened.
            const running = live.phase == .live or live.phase == .starting or live.phase == .publishing;
            if (running and !changed) {
                const phase = live.phase;
                mu.unlock(app.io);
                try res.json(.{ .ok = true, .on = true, .state = phaseName(phase), .already = true }, .{});
                return;
            }
            st.want_on = true;
            st.last_error = "";
            writeState(app, u.id, st);
            break :blk reserveStartLocked(u.id).?;
        };
        mu.unlock(app.io);
        const th = vthread.spawn("tunnel-on", onThread, .{ app, u.id, generation }) catch {
            st.last_error = "could not start the tunnel worker thread";
            _ = saveStartup(app, u.id, generation, st, .err);
            finishStartup(ProductionStart, app, a, u.id, generation, &st, null);
            return badReq(res, "could not start the tunnel worker thread");
        };
        th.detach();
        try res.json(.{ .ok = true, .on = true, .state = "installing" }, .{});
        return;
    }
    const stopped = stopTunnel(app, u.id, body.delete);
    if (!stopped.ok) return badReq(res, "the tunnel stop or deletion could not be confirmed; check the tunnel status before retrying");
    if (stopped.pending) res.status = 202;
    try res.json(.{ .ok = true, .on = false, .state = if (stopped.pending) "stopping" else "off", .busy = stopped.pending, .deleted = stopped.deleted }, .{});
}

// ---------------------------------------------------------------------------
// tests — see harness/TESTING.md (Handlers). The properties worth pinning: the routes are gated, the
// state file round-trips its defaults, the token never appears in the state, Access is never claimed for an
// address it does not guard, and - against a stand-in API (worker/fakehttp.zig) - a hostname change moves the
// DNS record and the Access app with it.
// ---------------------------------------------------------------------------

test "tunnel origins use the actual chosen listener port for quick and named ingress" {
    const previous_port = server_port;
    const previous_environ = environ_ptr;
    defer {
        server_port = previous_port;
        environ_ptr = previous_environ;
    }
    // App mode selected a free port because the requested 8787 belongs to another listener.
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    configure(&environ, 8794);
    var origin_buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("http://127.0.0.1:8794", try localOrigin(&origin_buf, server_port));
    const body = try ingressBody(std.testing.allocator, "veil.example.com", server_port);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const ingress = parsed.value.object.get("config").?.object.get("ingress").?.array.items;
    try std.testing.expectEqualStrings("http://127.0.0.1:8794", ingress[0].object.get("service").?.string);
    try std.testing.expectEqualStrings("http_status:404", ingress[1].object.get("service").?.string);
}

fn syntheticChild() std.process.Child {
    var child: std.process.Child = undefined;
    child.id = if (builtin.os.tag == .windows) @ptrFromInt(424242) else 424242;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    child.request_resource_usage_statistics = false;
    return child;
}

const SyntheticSignals = struct {
    var calls = std.atomic.Value(usize).init(0);
    var entered = std.atomic.Value(bool).init(false);
    var proceed = std.atomic.Value(bool).init(true);
    var reap_attempted = std.atomic.Value(bool).init(false);
    var reaped = std.atomic.Value(bool).init(false);

    fn send(_: *std.process.Child, _: ?std.os.windows.HANDLE, _: bool, _: bool) void {
        _ = calls.fetchAdd(1, .monotonic);
        entered.store(true, .release);
        while (!proceed.load(.acquire)) bu.sleepMs(1);
    }

    fn signal(io: std.Io, generation: u64) void {
        mu.lockUncancelable(io);
        signalChildLocked(SyntheticSignals, generation, false);
        mu.unlock(io);
    }

    fn reap(io: std.Io, generation: u64) void {
        reap_attempted.store(true, .release);
        mu.lockUncancelable(io);
        releaseChildLocked(generation);
        mu.unlock(io);
        reaped.store(true, .release);
    }
};

test "tunnel stale stops and waiters cannot touch a replacement with a reused process id" {
    live = .{ .generation = 1, .child_generation = 1, .child = syntheticChild(), .child_pid = 424242 };
    defer live = .{};
    SyntheticSignals.calls.store(0, .monotonic);
    SyntheticSignals.proceed.store(true, .release);
    releaseChildLocked(1);
    live.generation = 2;
    live.child_generation = 2;
    live.child = syntheticChild(); // same numeric pid, a different process generation
    live.child_pid = 424242;
    live.phase = .starting;
    signalChildLocked(SyntheticSignals, 1, true);
    releaseChildLocked(1);
    try std.testing.expectEqual(@as(usize, 0), SyntheticSignals.calls.load(.monotonic));
    try std.testing.expect(childMatchesLocked(2));
    try std.testing.expectEqual(Phase.starting, live.phase);
}

test "tunnel signaling and POSIX-style reaping serialize across concurrent stop and waiter" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    live = .{ .generation = 1, .child_generation = 1, .child = syntheticChild(), .child_pid = 424242 };
    var stop_thread: ?std.Thread = null;
    var wait_thread: ?std.Thread = null;
    defer {
        SyntheticSignals.proceed.store(true, .release);
        if (stop_thread) |thread| thread.join();
        if (wait_thread) |thread| thread.join();
        live = .{};
    }
    SyntheticSignals.calls.store(0, .monotonic);
    SyntheticSignals.entered.store(false, .release);
    SyntheticSignals.proceed.store(false, .release);
    SyntheticSignals.reap_attempted.store(false, .release);
    SyntheticSignals.reaped.store(false, .release);
    stop_thread = try vthread.spawn("tunnel-signal-test", SyntheticSignals.signal, .{ io, @as(u64, 1) });
    var spins: usize = 0;
    while (!SyntheticSignals.entered.load(.acquire) and spins < 5000) : (spins += 1) bu.sleepMs(1);
    try std.testing.expect(SyntheticSignals.entered.load(.acquire));
    wait_thread = try vthread.spawn("tunnel-reap-test", SyntheticSignals.reap, .{ io, @as(u64, 1) });
    spins = 0;
    while (!SyntheticSignals.reap_attempted.load(.acquire) and spins < 5000) : (spins += 1) bu.sleepMs(1);
    try std.testing.expect(SyntheticSignals.reap_attempted.load(.acquire));
    try std.testing.expect(!SyntheticSignals.reaped.load(.acquire));
    SyntheticSignals.proceed.store(true, .release);
    stop_thread.?.join();
    stop_thread = null;
    wait_thread.?.join();
    wait_thread = null;
    try std.testing.expectEqual(@as(usize, 1), SyntheticSignals.calls.load(.monotonic));
    try std.testing.expect(SyntheticSignals.reaped.load(.acquire));
    try std.testing.expect(live.child == null);
}

test "tunnel legacy pidfile probes preserve alive and unknown records without signaling" {
    const Probe = struct {
        var answer: ProcessState = .unknown;
        fn state(_: u32) ProcessState {
            return answer;
        }
    };
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-legacy-probe-tmp");
    defer ta.deinit();
    live = .{};
    defer live = .{};
    writeState(&ta.app, 1, .{});
    var path_buf: [700]u8 = undefined;
    const path = pidPath(&ta.app, 1, &path_buf).?;
    inline for (.{ ProcessState.alive, .unknown, .dead }) |answer| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "424242\n" });
        Probe.answer = answer;
        const unresolved = stopChildWith(Probe, &ta.app, 1);
        if (answer == .dead) {
            try std.testing.expect(unresolved == null and readPid(&ta.app, 1) == null);
        } else {
            try std.testing.expectEqual(@as(?u32, 424242), unresolved);
            try std.testing.expectEqual(@as(?u32, 424242), readPid(&ta.app, 1));
        }
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "unreadable-pid-record\n" });
    try std.testing.expectEqual(@as(?u32, 0), stopChildWith(Probe, &ta.app, 1));
    try std.testing.expect((try std.Io.Dir.cwd().statFile(io, path, .{})).size > 0);
}

test "tunnel Windows signaling handle remains bound after the child handle is reaped" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    // A disposable local exit, with no tunnel, network, user profile or descendant process.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "cmd.exe", "/D", "/C", "exit", "0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer if (child.id != null) child.kill(io); // this test has one owner and no watcher
    const handle = duplicateChildHandle(&child) orelse return error.TestUnexpectedResult;
    defer std.os.windows.CloseHandle(handle);
    _ = try child.wait(io);
    try std.testing.expect(child.id == null);
    try std.testing.expectEqual(ProcessState.dead, waitHandle(handle));
    _ = WindowsProcess.TerminateProcess(handle, 1);
    try std.testing.expectEqual(ProcessState.dead, waitHandle(handle));
}

test "tunnel remote deletion requires HTTP status and API confirmation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(DeleteResult.confirmed, deleteReply(a, "{\"success\":true}\n200"));
    try std.testing.expectEqual(DeleteResult.confirmed, deleteReply(a, "not found\n404"));
    try std.testing.expectEqual(DeleteResult.confirmed, deleteReply(a, "\n204"));
    inline for (.{ "{\"success\":true}\n403", "{\"success\":true}\n500", "{\"success\":true}\n202", "{\"success\":false}\n200", "invalid\n200", "\n000", "{\"success\":true}", "\n20" }) |raw| {
        try std.testing.expectEqual(DeleteResult.unconfirmed, deleteReply(a, raw));
    }
}

const SyntheticRemoteDelete = struct {
    var replies: []const []const u8 = &.{};
    var calls: usize = 0;
    var forgotten: usize = 0;
    var kinds: [8]enum { access, dns, connections, tunnel } = undefined;

    fn reset(values: []const []const u8) void {
        replies = values;
        calls = 0;
        forgotten = 0;
    }

    fn request(_: *App, a: std.mem.Allocator, url: []const u8, _: []const u8) DeleteResult {
        if (calls >= replies.len or calls >= kinds.len) return .unconfirmed;
        kinds[calls] = if (std.mem.indexOf(u8, url, "/access/apps/") != null) .access else if (std.mem.indexOf(u8, url, "/dns_records/") != null) .dns else if (std.mem.endsWith(u8, url, "/connections")) .connections else .tunnel;
        const reply = replies[calls];
        calls += 1;
        return deleteReply(a, reply);
    }

    fn token(_: *App, _: u64, _: std.mem.Allocator) ?Tok {
        return .{ .key = "synthetic-key", .base_url = "", .account_id = "acct" };
    }

    fn remove(app: *App, a: std.mem.Allocator, st: *State, tok: Tok) bool {
        return deprovisionWith(SyntheticRemoteDelete, app, a, st, tok);
    }

    fn forgetToken(_: *App, _: u64) bool {
        forgotten += 1;
        return true;
    }
};

test "tunnel remote Delete retains partial ids and credentials until a successful retry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app: App = undefined;
    app.cf_api_root = "https://stand-in.invalid/client/v4"; // the synthetic transport reads no other App fields
    var st: State = .{ .want_on = true, .zone_id = "zone", .access_app_id = "app", .access_policy_id = "policy", .dns_record_id = "dns", .tunnel_id = "tunnel" };
    const tok: Tok = .{ .key = "synthetic-key", .base_url = "", .account_id = "acct" };
    SyntheticRemoteDelete.reset(&.{ "{\"success\":false}\n403", "{\"success\":true}\n200" });
    try std.testing.expect(!deleteTunnel(SyntheticRemoteDelete, &app, a, 1, &st, tok));
    try std.testing.expect(!st.want_on and st.last_error.len > 0);
    try std.testing.expectEqualStrings("app", st.access_app_id);
    try std.testing.expectEqualStrings("policy", st.access_policy_id);
    try std.testing.expectEqualStrings("", st.dns_record_id); // only the confirmed step is forgotten
    try std.testing.expectEqualStrings("tunnel", st.tunnel_id);
    try std.testing.expectEqual(@as(usize, 0), SyntheticRemoteDelete.forgotten);
    try std.testing.expectEqual(@as(usize, 2), SyntheticRemoteDelete.calls);
    SyntheticRemoteDelete.reset(&.{ "absent\n404", "absent\n404", "absent\n404" });
    try std.testing.expect(deleteTunnel(SyntheticRemoteDelete, &app, a, 1, &st, tok));
    try std.testing.expectEqual(@as(usize, 3), SyntheticRemoteDelete.calls);
    try std.testing.expect(SyntheticRemoteDelete.kinds[0] == .access);
    try std.testing.expect(SyntheticRemoteDelete.kinds[1] == .connections);
    try std.testing.expect(SyntheticRemoteDelete.kinds[2] == .tunnel);
    try std.testing.expectEqual(@as(usize, 1), SyntheticRemoteDelete.forgotten);
    try std.testing.expect(st.tunnel_id.len == 0 and st.access_app_id.len == 0 and !st.want_on);
}

test "tunnel remote Delete retains the tunnel and credentials on an ambiguous final reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app: App = undefined;
    app.cf_api_root = "https://stand-in.invalid/client/v4";
    var st: State = .{ .tunnel_id = "retained-tunnel" };
    const tok: Tok = .{ .key = "synthetic-key", .base_url = "", .account_id = "acct" };
    SyntheticRemoteDelete.reset(&.{ "{\"success\":true}\n200", "\n000" });
    try std.testing.expect(!deleteTunnel(SyntheticRemoteDelete, &app, a, 1, &st, tok));
    try std.testing.expectEqualStrings("retained-tunnel", st.tunnel_id);
    try std.testing.expectEqual(@as(usize, 0), SyntheticRemoteDelete.forgotten);
    SyntheticRemoteDelete.reset(&.{ "{\"success\":true}\n200", "{\"success\":true}\n200" });
    try std.testing.expect(deleteTunnel(SyntheticRemoteDelete, &app, a, 1, &st, tok));
    try std.testing.expectEqual(@as(usize, 1), SyntheticRemoteDelete.forgotten);
}

// The real startup state machine with synthetic external steps: cancellation is injected while an
// install, provisioning call or resolver request is in flight, then that step completes successfully.
// Nothing downloads, contacts an API, starts a process, or binds a socket in these regressions.
const SyntheticStart = struct {
    const CancelAt = enum { none, queued, install, provision, publish };
    var cancel_at: CancelAt = .queued;
    var starts: usize = 0;
    var saves: usize = 0;
    var removals: usize = 0;
    var forgets: usize = 0;
    var forget_ok: bool = true;
    var replacement_blocked: bool = false;
    var removed_id: [80]u8 = undefined;
    var removed_len: usize = 0;

    fn reset(at: CancelAt) void {
        cancel_at = at;
        starts = 0;
        saves = 0;
        removals = 0;
        forgets = 0;
        forget_ok = true;
        replacement_blocked = false;
        removed_len = 0;
    }

    fn token(_: *App, _: u64, _: std.mem.Allocator) ?Tok {
        return .{ .key = "synthetic-key", .base_url = "", .account_id = "synthetic-account" };
    }

    fn profile(_: *App, _: u64, _: std.mem.Allocator) ?cf_oauth.Profile {
        return .{ .email = "owner@example.com" };
    }

    fn binary(app: *App, _: std.mem.Allocator, uid: u64, _: *State) BinaryResult {
        if (cancel_at == .install) {
            turnOff(app, uid, false);
            replacement_blocked = reserveStartLocked(uid) == null;
        }
        return .{ .path = "synthetic-cloudflared" };
    }

    fn provision(app: *App, _: std.mem.Allocator, uid: u64, st: *State, _: Tok, _: []const u8, _: ?u64) ?[]const u8 {
        if (cancel_at == .provision) {
            turnOff(app, uid, true);
            replacement_blocked = reserveStartLocked(uid) == null;
        }
        // The reply arrived after Delete read the previous state from disk.
        st.tunnel_id = "late-created-tunnel";
        st.dns_record_id = "late-created-record";
        st.access_app_id = "late-created-access";
        st.mode = "named";
        st.url = "https://veil.example.com";
        return "synthetic-tunnel-token";
    }

    fn start(_: *App, _: std.mem.Allocator, _: u64, st: *State, _: ?[]const u8, _: u64) ?[]const u8 {
        starts += 1;
        st.url = "https://synthetic.trycloudflare.com";
        exited.store(false, .monotonic);
        return null;
    }

    fn published(app: *App, _: std.mem.Allocator, _: []const u8, _: u64) bool {
        if (cancel_at == .publish) {
            turnOff(app, live.uid, false);
            replacement_blocked = reserveStartLocked(live.uid) == null;
        }
        return true;
    }

    fn stop(_: *App, _: u64) ?u32 {
        return null;
    }

    fn saveToken(_: *App, _: u64, _: []const u8) void {
        saves += 1;
    }

    fn forgetToken(_: *App, _: u64) bool {
        forgets += 1;
        return forget_ok;
    }

    fn remove(_: *App, _: std.mem.Allocator, st: *State, _: Tok) bool {
        removals += 1;
        removed_len = @min(st.tunnel_id.len, removed_id.len);
        @memcpy(removed_id[0..removed_len], st.tunnel_id[0..removed_len]);
        st.* = .{};
        return true;
    }
};

test "tunnel cancellation fences queued workers and successful late install or publication" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-cancel-start-tmp");
    defer ta.deinit();
    defer live = .{};
    inline for (.{ SyntheticStart.CancelAt.queued, .install, .publish }) |at| {
        live = .{};
        SyntheticStart.reset(at);
        writeState(&ta.app, 1, .{});
        const generation = reserveStartLocked(1).?;
        if (at == .queued) {
            turnOff(&ta.app, 1, false);
            SyntheticStart.replacement_blocked = reserveStartLocked(1) == null;
        }
        runStartup(SyntheticStart, &ta.app, 1, generation);
        try std.testing.expectEqual(@as(usize, if (at == .publish) 1 else 0), SyntheticStart.starts);
        try std.testing.expectEqual(Phase.off, live.phase);
        try std.testing.expect(!live.busy and live.url_len == 0 and !live.published);
        try std.testing.expect(SyntheticStart.replacement_blocked);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try std.testing.expect(!readState(&ta.app, 1, arena.allocator()).want_on);
        // An obsolete completion cannot release a replacement reservation or publish its old URL.
        const replacement = reserveStartLocked(1).?;
        var stale: State = .{ .want_on = true, .url = "https://obsolete.trycloudflare.com" };
        try std.testing.expect(!saveStartup(&ta.app, 1, generation, stale, .live));
        finishStartup(SyntheticStart, &ta.app, arena.allocator(), 1, generation, &stale, null);
        try std.testing.expect(startupCurrent(io, replacement));
        try std.testing.expectEqual(@as(usize, 0), SyntheticStart.removals);
    }
}

test "tunnel Delete reconciles late provisioning before permitting a replacement" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-cancel-delete-tmp");
    defer ta.deinit();
    live = .{};
    defer live = .{};
    SyntheticStart.reset(.provision);
    writeState(&ta.app, 1, .{ .use_domain = true, .tunnel_id = "previous-tunnel" });
    const generation = reserveStartLocked(1).?;
    runStartup(SyntheticStart, &ta.app, 1, generation);
    try std.testing.expectEqual(@as(usize, 0), SyntheticStart.starts);
    try std.testing.expectEqual(@as(usize, 0), SyntheticStart.saves);
    try std.testing.expectEqual(@as(usize, 1), SyntheticStart.removals);
    try std.testing.expectEqual(@as(usize, 1), SyntheticStart.forgets);
    try std.testing.expectEqualStrings("late-created-tunnel", SyntheticStart.removed_id[0..SyntheticStart.removed_len]);
    try std.testing.expectEqual(Phase.off, live.phase);
    try std.testing.expect(!live.busy and !live.delete_pending);
    try std.testing.expect(SyntheticStart.replacement_blocked);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const saved = readState(&ta.app, 1, arena.allocator());
    try std.testing.expect(!saved.want_on and saved.tunnel_id.len == 0);
    try std.testing.expect(reserveStartLocked(1) != null);
}

test "tunnel Delete cancels a queued worker and removes its previously provisioned resources" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-cancel-queued-delete-tmp");
    defer ta.deinit();
    live = .{};
    defer live = .{};
    SyntheticStart.reset(.queued);
    writeState(&ta.app, 1, .{ .use_domain = true, .tunnel_id = "queued-previous-tunnel" });
    const generation = reserveStartLocked(1).?;
    const stopped = stopTunnel(&ta.app, 1, true);
    try std.testing.expect(stopped.ok and stopped.pending and !stopped.deleted);
    runStartup(SyntheticStart, &ta.app, 1, generation);
    try std.testing.expectEqual(@as(usize, 0), SyntheticStart.starts);
    try std.testing.expectEqual(@as(usize, 1), SyntheticStart.removals);
    try std.testing.expectEqualStrings("queued-previous-tunnel", SyntheticStart.removed_id[0..SyntheticStart.removed_len]);
    try std.testing.expectEqual(Phase.off, live.phase);
    try std.testing.expect(!live.busy and !live.delete_pending);
}

test "tunnel startup and Off still complete normally without cancellation" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-normal-start-tmp");
    defer ta.deinit();
    live = .{};
    defer live = .{};
    SyntheticStart.reset(.none);
    writeState(&ta.app, 1, .{});
    const generation = reserveStartLocked(1).?;
    runStartup(SyntheticStart, &ta.app, 1, generation);
    try std.testing.expectEqual(@as(usize, 1), SyntheticStart.starts);
    try std.testing.expectEqual(Phase.live, live.phase);
    try std.testing.expect(!live.busy and live.published);
    try std.testing.expectEqualStrings("https://synthetic.trycloudflare.com", live.url[0..live.url_len]);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expect(readState(&ta.app, 1, arena.allocator()).want_on);
    const stopped = stopTunnel(&ta.app, 1, false);
    try std.testing.expect(stopped.ok and !stopped.pending and !stopped.deleted);
    try std.testing.expectEqual(Phase.off, live.phase);
    try std.testing.expect(!readState(&ta.app, 1, arena.allocator()).want_on);
}

test "tunnel Delete retains the resource ids when saved-token removal is unconfirmed" {
    const gpa = std.testing.allocator;
    SyntheticStart.reset(.queued);
    SyntheticStart.forget_ok = false;
    var app: App = undefined; // synthetic remove/forget never access application state
    var st: State = .{ .want_on = true, .tunnel_id = "retained-tunnel", .dns_record_id = "retained-record" };
    try std.testing.expect(!deleteTunnel(SyntheticStart, &app, gpa, 1, &st, .{ .key = "k", .base_url = "", .account_id = "a" }));
    try std.testing.expect(!st.want_on and st.last_error.len > 0);
    try std.testing.expectEqualStrings("retained-tunnel", st.tunnel_id);
    try std.testing.expectEqualStrings("retained-record", st.dns_record_id);
}

test "every tunnel route is gated: an anonymous caller gets 401 and nothing runs" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-tmp");
    defer ta.deinit();
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        try tunnelStatus(&ta.app, web.req, web.res);
        try web.expectStatus(401);
    }
    {
        var web = httpz.testing.init(.{});
        defer web.deinit();
        web.json(.{ .on = true });
        try tunnelSet(&ta.app, web.req, web.res);
        try web.expectStatus(401);
    }
}

test "the resolver verdict: published means NOERROR with an answer; NXDOMAIN and empty answers are not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(dohSaysPublished(a, "{\"Status\":0,\"TC\":false,\"Question\":[{\"name\":\"x.trycloudflare.com\",\"type\":1}],\"Answer\":[{\"name\":\"x.trycloudflare.com\",\"type\":1,\"TTL\":300,\"data\":\"104.16.230.132\"}]}"));
    try std.testing.expect(!dohSaysPublished(a, "{\"Status\":3,\"TC\":false,\"Question\":[{\"name\":\"x.trycloudflare.com\",\"type\":1}],\"Authority\":[{\"name\":\"trycloudflare.com\",\"type\":6,\"TTL\":1800,\"data\":\"soa\"}]}"));
    try std.testing.expect(!dohSaysPublished(a, "{\"Status\":0,\"Answer\":[]}"));
    try std.testing.expect(!dohSaysPublished(a, "not json"));
    try std.testing.expectEqualStrings("a-b-c.trycloudflare.com", hostOf("https://a-b-c.trycloudflare.com"));
    try std.testing.expectEqualStrings("veil.example.com", hostOf("https://veil.example.com/api/v1/health"));
    try std.testing.expectEqualStrings("", hostOf(""));
    // the quick tunnel asks for ITS host even when a named hostname lingers from an earlier provision
    var st: State = .{ .mode = "quick", .hostname = "veil.example.com", .url = "https://q.trycloudflare.com" };
    try std.testing.expectEqualStrings("q.trycloudflare.com", publicHost(&st));
    st.mode = "named";
    try std.testing.expectEqualStrings("veil.example.com", publicHost(&st));
}

test "state round-trips through its JSON with defaults, and carries no token field" {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(State, gpa, "{\"want_on\":true,\"hostname\":\"veil.example.com\"}", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(parsed.value.want_on);
    try std.testing.expectEqualStrings("veil.example.com", parsed.value.hostname);
    try std.testing.expectEqualStrings("", parsed.value.tunnel_id);
    try std.testing.expect(!@hasField(State, "token"));
    try std.testing.expect(!parsed.value.use_domain); // confidential by default
    try std.testing.expect(releaseAsset() != null or builtin.os.tag == .freestanding);
    try std.testing.expect(hostnameOk("veil.example.com"));
    try std.testing.expect(hostnameOk("veil-2.sub.example.co.uk"));
    try std.testing.expect(!hostnameOk("Veil.example.com"));
    try std.testing.expect(!hostnameOk("localhost"));
    try std.testing.expect(!hostnameOk("a..b"));
    try std.testing.expect(!hostnameOk("-x.example.com"));
}

test "the permission explanation names the fix, other errors are quoted verbatim" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const perm = explain(a, "creating the tunnel failed", "Authentication error: insufficient permissions");
    try std.testing.expect(std.mem.indexOf(u8, perm, "log in with Cloudflare again") != null);
    const other = explain(a, "creating the tunnel failed", "tunnel name already exists");
    try std.testing.expectEqualStrings("creating the tunnel failed: tunnel name already exists", other);
    try std.testing.expectEqualStrings("", firstError(a, "{\"success\":true,\"errors\":[],\"result\":{}}"));
    try std.testing.expectEqualStrings("nope", firstError(a, "{\"success\":false,\"errors\":[{\"code\":1,\"message\":\"nope\"}]}"));
}

test "Access is claimed only for a named tunnel's hostname, and a hostname is on a zone only at a label boundary" {
    // a quick tunnel started after a named one: the named policy id is still in the state, and guards nothing here
    var st: State = .{ .mode = "quick", .url = "https://q.trycloudflare.com", .hostname = "veil.example.com", .access_app_id = "app-1", .access_policy_id = "pol-1" };
    try std.testing.expect(!accessGuarded(&st));
    st.mode = "named";
    try std.testing.expect(accessGuarded(&st));
    st.access_policy_id = ""; // an app whose policy was never made admits nobody, but it is not "owner only" either
    try std.testing.expect(!accessGuarded(&st));

    try std.testing.expect(onZone("veil.example.com", "example.com"));
    try std.testing.expect(onZone("example.com", "example.com"));
    try std.testing.expect(onZone("a.b.example.co.uk", "example.co.uk"));
    try std.testing.expect(!onZone("veil.badexample.com", "example.com")); // a suffix, not a subdomain
    try std.testing.expect(!onZone("example.com.evil.net", "example.com"));
    try std.testing.expect(!onZone("veil.example.com", ""));
}

/// TEST ONLY. The replies every provisioning scenario below shares.
const StandIn = struct {
    const w = fakehttp.wire;
    const deleted = w("{\"success\":true,\"errors\":[],\"result\":{\"id\":\"gone\"}}");
    const ingress = w("{\"success\":true,\"errors\":[],\"result\":{}}");
    const token = w("{\"success\":true,\"errors\":[],\"result\":\"tunnel-token\"}");
    const no_records = w("{\"success\":true,\"errors\":[],\"result\":[]}");
    /// What a route the scenario did not expect gets - including GET access/organizations where a scenario
    /// lists no route for it, which reads exactly like an account without a Zero Trust organization.
    const refused = w("{\"success\":false,\"errors\":[{\"code\":7003,\"message\":\"no such route in the stand-in\"}]}");
};

test "a hostname change on the same zone retires the old DNS record and Access app and provisions both for the new name" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-rename-tmp");
    defer ta.deinit();
    if (!runs(&ta.app, &.{ "curl", "--version" }, QUICK_S)) return error.SkipZigTest; // every v4 call rides curl

    const w = fakehttp.wire;
    const routes = [_]fakehttp.Route{
        .{ .method = "GET", .path = "/zones/z1/dns_records?name=chat.example.com", .reply = StandIn.no_records },
        .{ .method = "DELETE", .path = "/zones/z1/access/apps/app-old", .reply = StandIn.deleted },
        .{ .method = "DELETE", .path = "/zones/z1/dns_records/rec-old", .reply = StandIn.deleted },
        .{ .method = "PUT", .path = "/cfd_tunnel/t1/configurations", .reply = StandIn.ingress },
        .{ .method = "POST", .path = "/zones/z1/dns_records", .reply = w("{\"success\":true,\"errors\":[],\"result\":{\"id\":\"rec-new\"}}") },
        .{ .method = "GET", .path = "/accounts/acct/access/organizations", .reply = w("{\"success\":true,\"errors\":[],\"result\":{\"auth_domain\":\"team.cloudflareaccess.com\"}}") },
        .{ .method = "POST", .path = "/access/apps/app-new/policies", .reply = w("{\"success\":true,\"errors\":[],\"result\":{\"id\":\"pol-new\"}}") },
        .{ .method = "POST", .path = "/zones/z1/access/apps", .reply = w("{\"success\":true,\"errors\":[],\"result\":{\"id\":\"app-new\"}}") },
        .{ .method = "GET", .path = "/cfd_tunnel/t1/token", .reply = StandIn.token },
    };
    var srv: fakehttp.Server = undefined;
    try srv.startRouted(io, &routes, StandIn.refused);
    var running = true;
    defer if (running) srv.stop();
    var rb: [64]u8 = undefined;
    ta.app.cf_api_root = try std.fmt.bufPrint(&rb, "http://127.0.0.1:{d}/client/v4", .{srv.port});

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // What tunnelSet leaves when chat.example.com replaces veil.example.com: the hostname cleared, every id kept.
    var st: State = .{ .use_domain = true, .want_hostname = "chat.example.com", .mode = "named", .tunnel_id = "t1", .zone_id = "z1", .zone_name = "example.com", .dns_record_id = "rec-old", .access_app_id = "app-old", .access_policy_id = "pol-old" };
    const token = provisionNamed(&ta.app, arena.allocator(), 1, &st, .{ .key = "k", .base_url = "", .account_id = "acct" }, "owner@example.com", null);
    srv.stop();
    running = false;

    try std.testing.expectEqualStrings("tunnel-token", token orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("chat.example.com", st.hostname);
    try std.testing.expectEqualStrings("https://chat.example.com", st.url);
    // The new name has a record and an Access app of its own. Before, both ids survived the change: no CNAME
    // was made for chat.example.com, and the status claimed Access for a name no Access app covered.
    try std.testing.expectEqualStrings("rec-new", st.dns_record_id);
    try std.testing.expectEqualStrings("app-new", st.access_app_id);
    try std.testing.expectEqualStrings("pol-new", st.access_policy_id);
    try std.testing.expect(accessGuarded(&st));
    // the old name came off the account before the new record was made, and the zone was not listed again
    const retired = srv.firstCall("DELETE", "/zones/z1/dns_records/rec-old") orelse return error.TestUnexpectedResult;
    try std.testing.expect(srv.firstCall("DELETE", "/zones/z1/access/apps/app-old") != null);
    try std.testing.expect(retired < (srv.firstCall("POST", "/zones/z1/dns_records") orelse return error.TestUnexpectedResult));
    try std.testing.expectEqual(@as(usize, 0), srv.countCalls("GET", "/zones?"));
}

test "a move to another zone retires the old name on the OLD zone, and asking by name for the hostname in use changes nothing" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = http.testEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var ta = try http.testApp(gpa, io, "zig-cftun-move-tmp");
    defer ta.deinit();
    if (!runs(&ta.app, &.{ "curl", "--version" }, QUICK_S)) return error.SkipZigTest;
    const w = fakehttp.wire;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const tok: Tok = .{ .key = "k", .base_url = "", .account_id = "acct" };
    var rb: [64]u8 = undefined;

    // ---- veil.example.com -> veil.other.org, a zone of its own on the same account (no Zero Trust org)
    {
        const routes = [_]fakehttp.Route{
            .{ .method = "GET", .path = "/zones?account.id=acct", .reply = w("{\"success\":true,\"errors\":[],\"result\":[{\"id\":\"z1\",\"name\":\"example.com\"},{\"id\":\"z2\",\"name\":\"other.org\"}]}") },
            .{ .method = "DELETE", .path = "/zones/z1/access/apps/app-old", .reply = StandIn.deleted },
            .{ .method = "DELETE", .path = "/zones/z1/dns_records/rec-old", .reply = StandIn.deleted },
            .{ .method = "GET", .path = "/zones/z2/dns_records?name=veil.other.org", .reply = StandIn.no_records },
            .{ .method = "PUT", .path = "/cfd_tunnel/t1/configurations", .reply = StandIn.ingress },
            .{ .method = "POST", .path = "/zones/z2/dns_records", .reply = w("{\"success\":true,\"errors\":[],\"result\":{\"id\":\"rec-2\"}}") },
            .{ .method = "GET", .path = "/cfd_tunnel/t1/token", .reply = StandIn.token },
        };
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, StandIn.refused);
        var running = true;
        defer if (running) srv.stop();
        ta.app.cf_api_root = try std.fmt.bufPrint(&rb, "http://127.0.0.1:{d}/client/v4", .{srv.port});
        var st: State = .{ .use_domain = true, .want_hostname = "veil.other.org", .mode = "named", .tunnel_id = "t1", .zone_id = "z1", .zone_name = "example.com", .hostname = "", .dns_record_id = "rec-old", .access_app_id = "app-old", .access_policy_id = "pol-old" };
        const token = provisionNamed(&ta.app, arena.allocator(), 1, &st, tok, "owner@example.com", null);
        srv.stop();
        running = false;

        try std.testing.expect(token != null);
        try std.testing.expectEqualStrings("z2", st.zone_id);
        try std.testing.expectEqualStrings("other.org", st.zone_name);
        try std.testing.expectEqualStrings("veil.other.org", st.hostname);
        try std.testing.expectEqualStrings("rec-2", st.dns_record_id);
        // the old zone's Access app is gone and the new zone has none: the status must not claim one
        try std.testing.expectEqualStrings("", st.access_app_id);
        try std.testing.expect(!accessGuarded(&st));
        try std.testing.expectEqual(@as(usize, 2), srv.countCalls("DELETE", "/zones/z1/"));
        try std.testing.expectEqual(@as(usize, 0), srv.countCalls("DELETE", "/zones/z2/"));
    }

    // ---- want_hostname moved from "" to veil.example.com, the name the tunnel already has: nothing churns
    {
        const routes = [_]fakehttp.Route{
            .{ .method = "GET", .path = "/zones/z1/dns_records?name=veil.example.com", .reply = w("{\"success\":true,\"errors\":[],\"result\":[{\"id\":\"rec-1\",\"content\":\"t1.cfargotunnel.com\"}]}") },
            .{ .method = "PUT", .path = "/cfd_tunnel/t1/configurations", .reply = StandIn.ingress },
            .{ .method = "GET", .path = "/cfd_tunnel/t1/token", .reply = StandIn.token },
        };
        var srv: fakehttp.Server = undefined;
        try srv.startRouted(io, &routes, StandIn.refused);
        var running = true;
        defer if (running) srv.stop();
        ta.app.cf_api_root = try std.fmt.bufPrint(&rb, "http://127.0.0.1:{d}/client/v4", .{srv.port});
        var st: State = .{ .use_domain = true, .want_hostname = "veil.example.com", .mode = "named", .tunnel_id = "t1", .zone_id = "z1", .zone_name = "example.com", .hostname = "", .dns_record_id = "rec-1", .access_app_id = "app-1", .access_policy_id = "pol-1" };
        const token = provisionNamed(&ta.app, arena.allocator(), 1, &st, tok, "owner@example.com", null);
        srv.stop();
        running = false;

        try std.testing.expect(token != null);
        try std.testing.expectEqualStrings("veil.example.com", st.hostname);
        try std.testing.expectEqualStrings("rec-1", st.dns_record_id);
        try std.testing.expectEqualStrings("app-1", st.access_app_id);
        try std.testing.expectEqualStrings("pol-1", st.access_policy_id);
        try std.testing.expectEqual(@as(usize, 0), srv.countCalls("DELETE", ""));
        try std.testing.expectEqual(@as(usize, 0), srv.countCalls("POST", ""));
    }
}
