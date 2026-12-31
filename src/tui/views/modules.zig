//! The installed modules.

const std = @import("std");
const view_module = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const view: view_module.View = .{
    .title = "Modules",
    .parts = &.{
        .{ .title = "Modules", .method = "getModules", .args = "[{\"page\":1,\"pageSize\":200}]", .read = readModules },
    },
};

fn readModules(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Page = struct {
        modules: []const struct { name: []const u8, version: []const u8 = "", author: []const u8 = "" },
        total: u64,
    };
    const page = try view_module.parse(Page, arena, result);
    const rows = try arena.alloc(view_module.Row, page.modules.len);
    for (rows, page.modules) |*row, module| {
        row.* = .{ .cells = try arena.dupe([]const u8, &.{ module.name, module.version, module.author }) };
    }
    return .{
        .columns = &.{ "NAME", "VERSION", "AUTHOR" },
        .rows = rows,
        .total = page.total,
        .empty = "This engine has no modules installed.",
    };
}

const expectCells = @import("../testing.zig").expectCells;

test readModules {
    try expectCells(readModules,
        \\{"modules":[{"id":"spotify","name":"spotify","description":"","version":"1.2.0","author":"WoofX3","isInstalled":true,"iconUrl":""}],
        \\ "total":1,"page":1,"pageSize":200}
    , "spotify|1.2.0|WoofX3\n");
    try expectCells(readModules, "{\"modules\":[],\"total\":0}", "This engine has no modules installed.");
}
