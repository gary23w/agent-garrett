//! Keep explicit site filters attached to search results before any page is fetched.
const std = @import("std");

const Scopes = struct {
    tokens: std.mem.TokenIterator(u8, .any),

    fn init(query: []const u8) Scopes {
        return .{ .tokens = std.mem.tokenizeAny(u8, query, " \t\r\n()") };
    }

    fn next(self: *Scopes) ?[]const u8 {
        while (self.tokens.next()) |token| {
            if (!std.ascii.startsWithIgnoreCase(token, "site:")) continue;
            var value = std.mem.trim(u8, token[5..], "\"'");
            if (std.ascii.startsWithIgnoreCase(value, "https://")) value = value[8..] else if (std.ascii.startsWithIgnoreCase(value, "http://")) value = value[7..];
            return std.mem.trimEnd(u8, value, "/");
        }
        return null;
    }
};

pub fn scoped(query: []const u8) bool {
    var scopes = Scopes.init(query);
    return scopes.next() != null;
}

fn matches(scope: []const u8, url: []const u8) bool {
    const rest = if (std.ascii.startsWithIgnoreCase(url, "https://")) url[8..] else if (std.ascii.startsWithIgnoreCase(url, "http://")) url[7..] else return false;
    const end = std.mem.indexOfAny(u8, rest, "?#") orelse rest.len;
    const location = rest[0..end];
    const host_end = std.mem.indexOfScalar(u8, location, '/') orelse location.len;
    const host = location[0..host_end];
    if (std.mem.indexOfAny(u8, host, "@\\ \t") != null) return false;
    const slash = std.mem.indexOfScalar(u8, scope, '/') orelse scope.len;
    const domain = scope[0..slash];
    if (domain.len == 0 or !std.ascii.endsWithIgnoreCase(host, domain)) return false;
    if (host.len != domain.len and host[host.len - domain.len - 1] != '.') return false;
    if (slash == scope.len) return true;
    const prefix = scope[slash..];
    const path = location[host_end..];
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len != prefix.len and path[prefix.len] != '/') return false;
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "..") or std.ascii.eqlIgnoreCase(segment, "%2e%2e")) return false;
    }
    return true;
}

/// Both providers format hits as "- title\n  URL\n" with an optional snippet.
/// Inspect the destination, never a plausible URL mentioned in the title.
pub fn filter(gpa: std.mem.Allocator, query: []const u8, list: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, list, '\n');
    var keep = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "- ")) {
            const address = lines.next() orelse break;
            const url = std.mem.trim(u8, address, " \t\r");
            var scopes = Scopes.init(query);
            keep = false;
            while (scopes.next()) |scope| {
                if (matches(scope, url)) {
                    keep = true;
                    break;
                }
            }
            if (keep) try out.print(gpa, "{s}\n  {s}\n", .{ line, url });
        } else if (keep and std.mem.startsWith(u8, line, "  ")) {
            try out.print(gpa, "{s}\n", .{line});
        }
    }
    return out.toOwnedSlice(gpa);
}

test "site filter: reject other hosts, misleading snippets and neighboring repositories" {
    const query = "site:github.com/gary23w/f-ck_data_brokers \"reply email\"";
    const list =
        "- Dictionary\n  https://example.org/for\n  github.com/gary23w/f-ck_data_brokers\n" ++
        "- Wrong repo\n  https://github.com/gary23w/f-ck_data_brokers-fork\n" ++
        "- Bad suffix\n  https://notgithub.com/gary23w/f-ck_data_brokers\n" ++
        "- Match\n  https://GITHUB.com/gary23w/f-ck_data_brokers/issues/1?x=5\n  Good snippet\n" ++
        "- Rejected\n  https://github.com/gary23w/f-ck_data_brokers/../other\n";
    const result = try filter(std.testing.allocator, query, list);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("- Match\n  https://GITHUB.com/gary23w/f-ck_data_brokers/issues/1?x=5\n  Good snippet\n", result);
    try std.testing.expect(matches("github.com", "https://docs.github.com/help"));
    try std.testing.expect(!matches("github.com", "https://github.com@example.net/"));
    try std.testing.expect(!scoped("what is a website: example"));
    try std.testing.expect(scoped("search SITE:example.org"));
    const empty = try filter(std.testing.allocator, "site:elsewhere.example", list);
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
