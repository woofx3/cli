//! How results look on a terminal.

const std = @import("std");
const safe_text = @import("../safe_text.zig");
const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;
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

/// Prints one row outside a table, for output that never ends and so has no
/// column widths.
pub fn writeLine(writer: *Writer, cells: []const []const u8) Writer.Error!void {
    for (cells, 0..) |cell, index| {
        if (index > 0) {
            try writer.splatByteAll(' ', column_gap);
        }
        try safe_text.write(writer, cell);
    }
    try writer.writeByte('\n');
}

/// One column of a table of decoded objects.
pub const Column = struct {
    header: []const u8,
    /// The field shown. Its absence shows as "-".
    field: []const u8,
    /// Replaces the field's own text, for a column that has to be worked out.
    text: *const fn (arena: Allocator, item: ObjectMap, field: []const u8) Allocator.Error![]const u8 = fieldText,
};

pub fn fieldText(arena: Allocator, item: ObjectMap, field: []const u8) Allocator.Error![]const u8 {
    return cellText(arena, item.get(field) orelse .null);
}

/// The cells of `item`, one per column.
pub fn columnRow(arena: Allocator, item: ObjectMap, columns: []const Column) Allocator.Error![]const []const u8 {
    const row = try arena.alloc([]const u8, columns.len);
    for (row, columns) |*cell, column| {
        cell.* = try column.text(arena, item, column.field);
    }
    return row;
}

/// A decoded result as the text of a table cell: text as it is, null, blank
/// text and an empty list as "-", a list of texts joined with commas, and any
/// other list or object as compact JSON.
pub fn cellText(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return switch (value) {
        .string => |text| if (text.len == 0) "-" else text,
        .null => "-",
        .array => |array| {
            const texts = try arena.alloc([]const u8, array.items.len);
            for (texts, array.items) |*text, item| {
                if (item != .string) {
                    return std.json.Stringify.valueAlloc(arena, value, .{});
                }
                text.* = item.string;
            }
            return if (texts.len == 0) "-" else std.mem.join(arena, ", ", texts);
        },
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
        .{ .json = "\"\"", .expected = "-" },
        .{ .json = "[]", .expected = "-" },
        .{ .json = "[\"a\", \"b\"]", .expected = "a, b" },
        .{ .json = "[\"a\", 1]", .expected = "[\"a\",1]" },
        .{ .json = "1.5", .expected = "1.5" },
        .{ .json = "false", .expected = "false" },
        .{ .json = "[1, {\"a\": null}]", .expected = "[1,{\"a\":null}]" },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, arena, case.json, .{});
        try testing.expectEqualStrings(case.expected, try cellText(arena, value));
    }
}
