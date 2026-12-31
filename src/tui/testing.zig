//! Helpers for the tests of views.

const std = @import("std");
const view_module = @import("view.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const testing = std.testing;

/// Expects what `read` makes of a JSON result: a line per row with `|` between
/// its cells, or the remark shown for no rows.
pub fn expectCells(read: *const fn (Allocator, Value) view_module.ReadError!view_module.Table, json: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try read(arena, try std.json.parseFromSliceLeaky(Value, arena, json, .{}));
    var text: std.Io.Writer.Allocating = .init(arena);
    for (table.rows) |row| {
        if (table.columns.len > 0) {
            try testing.expectEqual(table.columns.len, row.cells.len);
        }
        for (row.cells, 0..) |cell, index| {
            try text.writer.print("{s}{s}", .{ if (index > 0) "|" else "", cell });
        }
        try text.writer.writeByte('\n');
    }
    try testing.expectEqualStrings(expected, if (table.rows.len == 0) table.empty else text.written());
}

/// Expects the question an action asks, the arguments it sends, and what it
/// says of the engine's JSON `result`.
pub fn expectAction(action: view_module.Action, subject: view_module.Subject, question: []const u8, args: []const u8, result: []const u8, report: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var asked: std.Io.Writer.Allocating = .init(arena);
    try action.ask(&asked.writer, &subject);
    try testing.expectEqualStrings(question, asked.written());
    try testing.expectEqualStrings(args, try std.json.Stringify.valueAlloc(arena, try action.args(arena, &subject), .{}));
    var reported: std.Io.Writer.Allocating = .init(arena);
    try action.report(arena, &reported.writer, &subject, try std.json.parseFromSliceLeaky(Value, arena, result, .{}));
    try testing.expectEqualStrings(report, reported.written());
}
