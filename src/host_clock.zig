//! Host time for a chat turn. Take one reading so a search and the review of
//! its answer agree with the question, even if the turn spans midnight.
const std = @import("std");
const builtin = @import("builtin");

const wintz = if (builtin.os.tag == .windows) struct {
    const SYSTEMTIME = extern struct { wYear: u16, wMonth: u16, wDayOfWeek: u16, wDay: u16, wHour: u16, wMinute: u16, wSecond: u16, wMilliseconds: u16 };
    const TIME_ZONE_INFORMATION = extern struct {
        Bias: i32,
        StandardName: [32]u16,
        StandardDate: SYSTEMTIME,
        StandardBias: i32,
        DaylightName: [32]u16,
        DaylightDate: SYSTEMTIME,
        DaylightBias: i32,
    };
    extern "kernel32" fn GetTimeZoneInformation(tzi: *TIME_ZONE_INFORMATION) callconv(.c) u32;
} else struct {};

/// local = UTC + offset. Read the active bias on each call to follow DST.
/// Unsupported hosts and failures retain the scheduler's UTC fallback.
pub fn localOffsetSecs() i64 {
    if (builtin.os.tag != .windows) return 0;
    var tzi: wintz.TIME_ZONE_INFORMATION = undefined;
    const bias: i64 = switch (wintz.GetTimeZoneInformation(&tzi)) {
        0 => @as(i64, tzi.Bias),
        1 => @as(i64, tzi.Bias) + @as(i64, tzi.StandardBias),
        2 => @as(i64, tzi.Bias) + @as(i64, tzi.DaylightBias),
        else => return 0,
    };
    return -bias * 60;
}

pub const Snapshot = struct {
    buf: [80]u8 = undefined,
    len: usize = 0,

    pub fn capture(unix: i64) Snapshot {
        return fromUnix(unix, localOffsetSecs());
    }

    pub fn fromUnix(unix: i64, offset: i64) Snapshot {
        if (unix <= 0 or unix + offset < 0) return .{};
        const local = std.time.epoch.EpochSeconds{ .secs = @intCast(unix + offset) };
        const day = local.getEpochDay();
        const yd = day.calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = local.getDaySeconds();
        const weekdays = [_][]const u8{ "Thursday", "Friday", "Saturday", "Sunday", "Monday", "Tuesday", "Wednesday" };
        const minutes = @abs(offset) / 60;
        var out: Snapshot = .{};
        const line = std.fmt.bufPrint(&out.buf, "{d:0>4}-{d:0>2}-{d:0>2} ({s}) {d:0>2}:{d:0>2} UTC{c}{d:0>2}:{d:0>2}", .{
            yd.year,              md.month.numeric(),      md.day_index + 1,                      weekdays[day.day % 7],
            ds.getHoursIntoDay(), ds.getMinutesIntoHour(), @as(u8, if (offset < 0) '-' else '+'), minutes / 60,
            minutes % 60,
        }) catch return .{};
        out.len = line.len;
        return out;
    }

    pub fn stamp(self: *const Snapshot) []const u8 {
        return if (self.len == 0) "unknown" else self.buf[0..self.len];
    }

    pub fn date(self: *const Snapshot) []const u8 {
        return if (self.len == 0) "unknown" else self.buf[0..10];
    }
};

test "clock at turn start uses the host date with an explicit offset" {
    const turn = Snapshot.fromUnix(1797347220, -5 * 3600);
    try std.testing.expectEqualStrings("2026-12-15 (Tuesday) 10:07 UTC-05:00", turn.stamp());
    try std.testing.expectEqualStrings("2026-12-15", turn.date());
    try std.testing.expectEqualStrings("unknown", Snapshot.fromUnix(0, 0).date());
}

test "local midnight can fall on either side of the UTC year boundary" {
    try std.testing.expectEqualStrings("2026-12-31 (Thursday) 21:30 UTC-05:00", Snapshot.fromUnix(1798770600, -5 * 3600).stamp());
    try std.testing.expectEqualStrings("2027-01-01 (Friday) 01:45 UTC+05:45", Snapshot.fromUnix(1798747200, 345 * 60).stamp());
    try std.testing.expectEqualStrings("2027-01-01 (Friday) 02:30 UTC+00:00", Snapshot.fromUnix(1798770600, 0).stamp());
}
