//! Dates as text. JavaScript dates arrive as milliseconds since the Unix epoch.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// 9999-12-31T23:59:59.999Z, the last instant with a four-digit year.
const max_iso_ms = 253_402_300_799_999;

/// ISO 8601 in UTC, as JavaScript's `Date.toISOString` writes it. Null when
/// `ms` falls outside the years 1970 to 9999.
pub fn formatIso(arena: Allocator, ms: i64) Allocator.Error!?[]const u8 {
    if (ms < 0 or ms > max_iso_ms) {
        return null;
    }
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(ms, std.time.ms_per_s)) };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = seconds.getDaySeconds();
    return try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        @as(u16, @intCast(@mod(ms, std.time.ms_per_s))),
    });
}

test formatIso {
    const cases = [_]struct { ms: i64, expected: ?[]const u8 }{
        .{ .ms = 0, .expected = "1970-01-01T00:00:00.000Z" },
        .{ .ms = 951_782_400_007, .expected = "2000-02-29T00:00:00.007Z" },
        .{ .ms = 1_798_761_599_999, .expected = "2026-12-31T23:59:59.999Z" },
        .{ .ms = max_iso_ms, .expected = "9999-12-31T23:59:59.999Z" },
        .{ .ms = max_iso_ms + 1, .expected = null },
        .{ .ms = -1, .expected = null },
    };
    for (cases) |case| {
        const text = try formatIso(std.testing.allocator, case.ms);
        defer if (text) |owned| {
            std.testing.allocator.free(owned);
        };
        try std.testing.expectEqualDeep(case.expected, text);
    }
}
