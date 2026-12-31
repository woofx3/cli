//! What the engine is and how it is doing.

const std = @import("std");
const stream = @import("stream.zig");
const view_module = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const view: view_module.View = .{
    .title = "Overview",
    .parts = &.{
        .{ .title = "Engine", .method = "getEngineInfo", .read = readInfo },
        stream.status,
        .{ .title = "Activity", .method = "getDashboardStats", .read = readStats },
        .{ .title = "Features", .method = "getEngineCapabilities", .read = readCapabilities },
    },
};

fn readInfo(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Info = struct {
        version: []const u8,
        hosting: ?[]const u8 = null,
        overlayPublicUrl: []const u8 = "",
    };
    const info = try view_module.parse(Info, arena, result);
    return .{ .rows = try arena.dupe(view_module.Row, &.{
        try view_module.field(arena, "Version", info.version),
        try view_module.field(arena, "Hosting", info.hosting orelse "-"),
        try view_module.field(arena, "Overlay URL", if (info.overlayPublicUrl.len > 0) info.overlayPublicUrl else "-"),
    }) };
}

fn readStats(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Stats = struct {
        activeWorkflows: u64,
        totalWorkflows: u64,
        installedModules: u64,
        recentEvents: u64,
    };
    const stats = try view_module.parse(Stats, arena, result);
    return .{ .rows = try arena.dupe(view_module.Row, &.{
        try view_module.field(arena, "Workflows", try std.fmt.allocPrint(arena, "{d} on, {d} in all", .{ stats.activeWorkflows, stats.totalWorkflows })),
        try view_module.field(arena, "Modules", try std.fmt.allocPrint(arena, "{d}", .{stats.installedModules})),
        try view_module.field(arena, "Viewer events, 24 h", try std.fmt.allocPrint(arena, "{d}", .{stats.recentEvents})),
    }) };
}

/// The features that decide what this tool can do with the engine. The ids must
/// match `shared/clients/typescript/api/capabilities.ts` in the engine.
const notable = [_]struct { id: []const u8, name: []const u8 }{
    .{ .id = "clients.apiKeys", .name = "API keys" },
    .{ .id = "clients.pairing", .name = "Sign-in codes" },
};

fn readCapabilities(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Capabilities = struct { capabilities: []const []const u8 };
    const ids = (try view_module.parse(Capabilities, arena, result)).capabilities;
    const rows = try arena.alloc(view_module.Row, 1 + notable.len);
    rows[0] = try view_module.field(arena, "Supported", try std.fmt.allocPrint(arena, "{d}", .{ids.len}));
    for (rows[1..], notable) |*row, feature| {
        const is_supported = for (ids) |id| {
            if (std.mem.eql(u8, id, feature.id)) {
                break true;
            }
        } else false;
        row.* = try view_module.field(arena, feature.name, if (is_supported) "yes" else "no");
    }
    return .{ .rows = rows };
}

const expectCells = @import("../testing.zig").expectCells;

test readInfo {
    try expectCells(readInfo,
        \\{"version":"v1.2.3","overlayPublicUrl":"https://engine.example.com","hosting":"self"}
    , "Version|v1.2.3\nHosting|self\nOverlay URL|https://engine.example.com\n");
    try expectCells(readInfo, "{\"version\":\"dev\",\"overlayPublicUrl\":\"\"}", "Version|dev\nHosting|-\nOverlay URL|-\n");
}

test readStats {
    try expectCells(readStats,
        \\{"activeWorkflows":2,"totalWorkflows":3,"installedModules":4,"totalModules":4,"recentEvents":17}
    , "Workflows|2 on, 3 in all\nModules|4\nViewer events, 24 h|17\n");
}

test readCapabilities {
    try expectCells(readCapabilities,
        \\{"schema":1,"capabilities":["alerts.replay","clients.apiKeys"]}
    , "Supported|2\nAPI keys|yes\nSign-in codes|no\n");
}
