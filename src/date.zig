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

/// The inverse of `formatIso`. Null for anything it would not have written.
pub fn parseIso(text: []const u8) ?i64 {
    const pattern = "dddd-dd-ddTdd:dd:dd.dddZ";
    if (text.len != pattern.len) {
        return null;
    }
    for (text, pattern) |byte, expected| {
        const matches = if (expected == 'd') std.ascii.isDigit(byte) else byte == expected;
        if (!matches) {
            return null;
        }
    }
    const year = number(text[0..4]);
    const month = std.enums.fromInt(std.time.epoch.Month, number(text[5..7])) orelse return null;
    const day = number(text[8..10]);
    const hour = number(text[11..13]);
    const minute = number(text[14..16]);
    const second = number(text[17..19]);
    if (year < std.time.epoch.epoch_year or day < 1 or day > std.time.epoch.getDaysInMonth(year, month) or
        hour > 23 or minute > 59 or second > 59)
    {
        return null;
    }
    var days: i64 = day - 1;
    for (std.time.epoch.epoch_year..year) |past| {
        days += std.time.epoch.getDaysInYear(@intCast(past));
    }
    for (1..month.numeric()) |past| {
        days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(past)));
    }
    const seconds = ((days * 24 + hour) * 60 + minute) * 60 + second;
    return seconds * std.time.ms_per_s + number(text[20..23]);
}

/// `digits` as a number: at most four, and digits only.
fn number(digits: []const u8) u16 {
    return std.fmt.parseInt(u16, digits, 10) catch unreachable;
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

test parseIso {
    const cases = [_]struct { text: []const u8, expected: ?i64 }{
        .{ .text = "1970-01-01T00:00:00.000Z", .expected = 0 },
        .{ .text = "2000-02-29T00:00:00.007Z", .expected = 951_782_400_007 },
        .{ .text = "2026-12-31T23:59:59.999Z", .expected = 1_798_761_599_999 },
        .{ .text = "9999-12-31T23:59:59.999Z", .expected = max_iso_ms },
        .{ .text = "1969-12-31T23:59:59.999Z", .expected = null },
        .{ .text = "2026-02-29T00:00:00.000Z", .expected = null },
        .{ .text = "2026-13-01T00:00:00.000Z", .expected = null },
        .{ .text = "2026-01-00T00:00:00.000Z", .expected = null },
        .{ .text = "2026-01-01T24:00:00.000Z", .expected = null },
        .{ .text = "2026-01-01T00:00:00.000+", .expected = null },
        .{ .text = "2026-01-01T00:00:00Z", .expected = null },
        .{ .text = "+026-01-01T00:00:00.000Z", .expected = null },
        .{ .text = "", .expected = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, parseIso(case.text));
    }
}
