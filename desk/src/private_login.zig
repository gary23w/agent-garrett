//! Private desktop sign-in. Only the locally issued start carries the callback
//! state. The clipboard supplies a fixed-format, single-use reply, never a URL.
const std = @import("std");

pub const Pending = struct {
    address: [1320:0]u8 = @splat(0),
    len: usize = 0,
    port: u16 = 0,
    state: [32]u8 = @splat(0),
    challenge: [43]u8 = @splat(0),

    pub fn fromStart(url: []const u8, port: u16) ?Pending {
        if (!std.mem.startsWith(u8, url, "https://") or std.mem.indexOfScalar(u8, url, '#') != null or std.mem.indexOfScalar(u8, url, '\\') != null) return null;
        const path = std.mem.indexOf(u8, url, "/oauth/desktop/authorize?") orelse return null;
        if (path <= 8 or std.mem.indexOfAny(u8, url[8..path], "/@?") != null) return null;
        for (url) |c| if (c <= ' ' or c > '~') return null;
        var p = Pending{ .port = port };
        var fields = std.mem.splitScalar(u8, url[path + "/oauth/desktop/authorize?".len ..], '&');
        var got_state = false;
        var got_challenge = false;
        while (fields.next()) |field| {
            if (std.mem.startsWith(u8, field, "state=")) {
                const v = field["state=".len..];
                if (got_state or v.len != p.state.len or !base64url(v)) return null;
                @memcpy(&p.state, v);
                got_state = true;
            } else if (std.mem.startsWith(u8, field, "code_challenge=")) {
                const v = field["code_challenge=".len..];
                if (got_challenge or v.len != p.challenge.len or !base64url(v)) return null;
                @memcpy(&p.challenge, v);
                got_challenge = true;
            } else if (std.mem.startsWith(u8, field, "garrett_reply=")) return null;
        }
        if (!got_state or !got_challenge or port == 0) return null;
        const link = std.fmt.bufPrintZ(&p.address, "{s}&garrett_reply=copy", .{url}) catch return null;
        p.len = link.len;
        return p;
    }

    pub fn accepts(p: *const Pending, reply: []const u8) bool {
        if (p.len == 0 or reply.len != 5 + 43 + 1 + 64 or !std.mem.startsWith(u8, reply, "GAC1.") or
            !std.mem.eql(u8, reply[5..48], &p.challenge) or reply[48] != '.') return false;
        for (reply[49..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
        return true;
    }

    pub fn callback(p: *const Pending, reply: []const u8, port: u16, buf: []u8) ?[]const u8 {
        if (p.port != port or !p.accepts(reply)) return null;
        return std.fmt.bufPrint(buf, "/api/v1/oauth/garrett/callback?state={s}&code=gtc_{s}", .{ &p.state, reply[49..] }) catch null;
    }
};

fn base64url(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

test "private replies require the pending challenge, exact hex and the same local port" {
    const start = "https://agent.example/oauth/desktop/authorize?state=" ++ "A" ** 32 ++ "&code_challenge=" ++ "B" ** 43;
    const p = Pending.fromStart(start, 8787).?;
    const reply = "GAC1." ++ "B" ** 43 ++ "." ++ "a" ** 64;
    var buf: [200]u8 = undefined;
    try std.testing.expectEqualStrings(start ++ "&garrett_reply=copy", p.address[0..p.len]);
    try std.testing.expectEqualStrings("/api/v1/oauth/garrett/callback?state=" ++ "A" ** 32 ++ "&code=gtc_" ++ "a" ** 64, p.callback(reply, 8787, &buf).?);
    try std.testing.expect(p.callback(reply, 9999, &buf) == null);
    for ([_][]const u8{ "", "GK-test", "GR-test", "https://example.test", reply ++ "x", reply[0..112], "GAC1." ++ "C" ** 43 ++ "." ++ "a" ** 64, "GAC1." ++ "B" ** 43 ++ "." ++ "a" ** 63 ++ "&" }) |bad|
        try std.testing.expect(!p.accepts(bad));
    try std.testing.expect(Pending.fromStart(start ++ "&state=" ++ "A" ** 32, 8787) == null);
    try std.testing.expect(Pending.fromStart(start ++ "#fragment", 8787) == null);
    try std.testing.expect(Pending.fromStart(start ++ "&garrett_reply=copy", 8787) == null);
}
