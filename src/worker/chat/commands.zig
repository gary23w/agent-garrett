//! commands.zig — THE CHAT COMMANDS, in one table: what the desk lists above the message box when a message starts
//! with a slash, and what `/help` answers in every client.
//!
//! goal.zig and loop.zig own the grammar; this file only names the forms a person types. It is a build module of its
//! own (build.zig, desk/build.zig), so the engine and the desk read the same table. A test in the engine
//! ("commands: every listed command is one the engine answers") parses each row, so a row cannot name a command that
//! does not exist.
//!
//! Pure: no I/O, no allocation.

const std = @import("std");

/// One form of a command: the words to put in the message box, what the person fills in after them ("" when the
/// command is complete as it stands), and what it does.
pub const Command = struct {
    text: []const u8,
    args: []const u8 = "",
    about: []const u8,
};

pub const all = [_]Command{
    .{ .text = "/loop", .args = "<task>", .about = "Keep working on a task until you stop it, at its own pace" },
    .{ .text = "/loop 5m", .args = "<task>", .about = "The same, every 5 minutes (or 30s, 2h, 1d)" },
    .{ .text = "/loop status", .about = "Show this chat's loop and when it runs next" },
    .{ .text = "/loop now", .about = "Run the loop now" },
    .{ .text = "/loop stop", .about = "Stop the loop" },
    .{ .text = "/loop resume", .about = "Start a stopped loop again" },
    .{ .text = "/loop every", .args = "<10m>", .about = "Change how often it runs (auto lets it choose)" },
    .{ .text = "/goal", .args = "<goal>", .about = "Work toward a goal, step after step, until it is reached" },
    .{ .text = "/goal status", .about = "Show the goal and what has been done" },
    .{ .text = "/goal stop", .about = "Stop working on the goal" },
    .{ .text = "/goal resume", .about = "Go on with the goal" },
    .{ .text = "/goal forever", .about = "Keep improving after the goal is reached" },
    .{ .text = "/goal budget", .args = "<number>", .about = "Set how many steps the goal may take" },
    .{ .text = "/goal check", .args = "<command>", .about = "Set the command that measures the goal" },
    .{ .text = "/help", .about = "List these commands" },
};

/// Whether `text` asks for the list: `/help` or `/commands` alone.
pub fn isHelp(text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \r\n\t");
    return std.ascii.eqlIgnoreCase(t, "/help") or std.ascii.eqlIgnoreCase(t, "/commands");
}

/// The rows to offer while `typed` is in the message box, as indexes into `all`, in table order. "/" and "/help" ask
/// for everything; anything else keeps the rows it is the beginning of. None once the person is past the command and
/// writing their own words, and none for an ordinary message.
pub fn matches(typed: []const u8, out: *[all.len]u8) []const u8 {
    const q = std.mem.trimStart(u8, typed, " ");
    if (q.len == 0 or q[0] != '/') return out[0..0];
    const every = q.len == 1 or isHelp(q);
    var n: usize = 0;
    for (all, 0..) |c, i| {
        if (!every and !begins(c, q)) continue;
        out[n] = @intCast(i);
        n += 1;
    }
    return out[0..n];
}

fn begins(c: Command, q: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(c.text, q)) return true;
    // the space before the part the person fills in
    return c.args.len > 0 and q.len == c.text.len + 1 and q[q.len - 1] == ' ' and std.ascii.startsWithIgnoreCase(q, c.text);
}

/// Whether `typed` can be sent as it stands: it is a whole command with nothing left to fill in. `/loop` and `/goal`
/// alone count: each shows its status.
pub fn complete(typed: []const u8) bool {
    const q = std.mem.trim(u8, typed, " ");
    if (isHelp(q)) return true;
    for (all) |c| if (std.ascii.eqlIgnoreCase(q, c.text)) return c.args.len == 0 or std.mem.indexOfScalar(u8, c.text, ' ') == null;
    return false;
}

/// What choosing a row puts in the message box: the command, with a space after it when there is more to type.
pub fn insertion(c: Command, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}", .{ c.text, if (c.args.len > 0) " " else "" }) catch c.text;
}

/// The answer to `/help`: one line a command.
pub const HELP = blk: {
    var s: []const u8 = "Commands you can type in the message box:\n";
    for (all) |c| s = s ++ "\n- `" ++ c.text ++ (if (c.args.len > 0) " " ++ c.args else "") ++ "`: " ++ c.about;
    break :blk s ++ "\n\n`/loop` also takes `--until <condition>` (ends it when that is true), `--max <number>` (how many runs), " ++
        "`--for 30d` (how long it lives; 7 days unless you say) and `--watch <file, folder or address>` (runs when that changes). " ++
        "`/goal` also takes `--budget <number>`, `--check <command>` and `--forever`.";
};

const tt = std.testing;

test "commands: a slash or /help lists everything, more letters narrow it, and the person's own words close it" {
    var b: [all.len]u8 = undefined;
    try tt.expectEqual(all.len, matches("/", &b).len);
    try tt.expectEqual(all.len, matches("/help", &b).len);
    try tt.expectEqual(all.len, matches(" /help ", &b).len);
    const h = matches("/h", &b);
    try tt.expectEqual(@as(usize, 1), h.len);
    try tt.expectEqualStrings("/help", all[h[0]].text);
    try tt.expectEqual(@as(usize, 7), matches("/loop", &b).len);
    try tt.expectEqual(@as(usize, 7), matches("/LOOP ", &b).len); // "/loop <task>" stays listed after the space
    const s = matches("/loop s", &b);
    try tt.expectEqual(@as(usize, 2), s.len);
    try tt.expectEqualStrings("/loop status", all[s[0]].text);
    try tt.expectEqualStrings("/loop stop", all[s[1]].text);
    for ([_][]const u8{ "", "hello", "/loop check the deploy", "/loop 5m check", "/loop every 10m", "/loops", "/etc/hosts", "see /help", "/help me with this" }) |x|
        try tt.expectEqual(@as(usize, 0), matches(x, &b).len);
}

test "commands: Enter sends a whole command and completes a part of one" {
    for ([_][]const u8{ "/help", "/loop", "/goal", "/loop stop", "/goal status " }) |x| try tt.expect(complete(x));
    for ([_][]const u8{ "/", "/lo", "/loop 5m", "/loop every", "/goal budget", "/goal check ", "/loop st", "hello" }) |x| try tt.expect(!complete(x));
}

test "commands: choosing a row leaves the caret where the person types next" {
    var b: [64]u8 = undefined;
    for (all) |c| {
        const s = insertion(c, &b);
        try tt.expectEqual(c.args.len > 0, s[s.len - 1] == ' ');
        var m: [all.len]u8 = undefined;
        try tt.expect(matches(s, &m).len > 0);
    }
}

test "commands: the help text has every command and no arrow glyphs" {
    for (all) |c| try tt.expect(std.mem.indexOf(u8, HELP, c.about) != null);
    for (HELP) |ch| try tt.expect(ch < 128);
}
