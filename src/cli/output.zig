//! How results look on a terminal.

const std = @import("std");
const safe_text = @import("../safe_text.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;

pub const Format = enum { table, json };

const column_gap = 2;

/// Prints aligned columns under their `headers`. Every row has one cell per
/// header. Cells may hold text from an engine: control characters are replaced.
///
/// shortcut: a column is as wide as its code points, so wide characters such as
/// emoji push later columns, use display widths if that gets in the way.
pub fn writeTable(arena: Allocator, writer: *Writer, headers: []const []const u8, rows: []const []const []const u8) (Allocator.Error || Writer.Error)!void {
    std.debug.assert(headers.len > 0);
    const widths = try arena.alloc(usize, headers.len);
    for (widths, headers) |*width, header| {
        width.* = textWidth(header);
    }
    for (rows) |row| {
        std.debug.assert(row.len == headers.len);
        for (widths, row) |*width, cell| {
            width.* = @max(width.*, textWidth(cell));
        }
    }
    try writeRow(writer, widths, headers);
    for (rows) |row| {
        try writeRow(writer, widths, row);
    }
}

fn writeRow(writer: *Writer, widths: []const usize, cells: []const []const u8) Writer.Error!void {
    for (widths, cells, 0..) |width, cell, index| {
        try safe_text.write(writer, cell);
        if (index + 1 < cells.len) {
            try writer.splatByteAll(' ', width - textWidth(cell) + column_gap);
        }
    }
    try writer.writeByte('\n');
}

fn textWidth(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// A decoded result as the text of a table cell: text as it is, null as "-",
/// and a list or an object as compact JSON.
pub fn cellText(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return switch (value) {
        .string => |text| text,
        .null => "-",
        else => std.json.Stringify.valueAlloc(arena, value, .{}),
    };
}

const testing = std.testing;

test writeTable {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var buffer: [256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try writeTable(arena_state.allocator(), &writer, &.{ "NAME", "NOTE" }, &.{
        &.{ "caf\u{e9}s", "a\x1b[0m" },
        &.{ "x", "" },
        &.{ "\xff", "b" },
    });
    try testing.expectEqualStrings("NAME   NOTE\ncaf\u{e9}s  a?[0m\nx      \n?      b\n", writer.buffered());
}

test cellText {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { json: []const u8, expected: []const u8 }{
        .{ .json = "\"text\"", .expected = "text" },
        .{ .json = "null", .expected = "-" },
        .{ .json = "1.5", .expected = "1.5" },
        .{ .json = "false", .expected = "false" },
        .{ .json = "[1, {\"a\": null}]", .expected = "[1,{\"a\":null}]" },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, arena, case.json, .{});
        try testing.expectEqualStrings(case.expected, try cellText(arena, value));
    }
}
