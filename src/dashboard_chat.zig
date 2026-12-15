//! The desktop and server share this ID rule. Browser clients also mint
//! web-YYYYMMDD-HHMMSS-xxxx IDs for ordinary, writable harness chats.
const std = @import("std");

fn uuid(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

pub fn validId(id: []const u8) bool {
    if (!uuid(id)) return false;
    for (id) |c| if (std.ascii.isUpper(c)) return false;
    return true;
}

/// Match case aliases too, since they address the same directory on Windows.
/// A branch must never turn a dashboard copy into an interactive workspace.
pub fn readOnly(conv: []const u8) bool {
    if (conv.len < 40 or !std.ascii.eqlIgnoreCase(conv[0..4], "web-") or !uuid(conv[4..40])) return false;
    var suffix = conv[40..];
    while (suffix.len != 0) {
        if (suffix.len < 4 or !std.ascii.eqlIgnoreCase(suffix[0..3], "__s") or suffix[3] < '1' or suffix[3] > '5') return false;
        suffix = suffix[4..];
    }
    return true;
}
