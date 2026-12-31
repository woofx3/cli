//! Whether the stream is live, and what has happened on it.

const std = @import("std");
const output = @import("../../cli/output.zig");
const view_module = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const view: view_module.View = .{
    .title = "Stream",
    .parts = &.{
        status,
        .{ .title = "Recent events", .method = "listEvents", .args = "[{\"limit\":50}]", .read = readEvents },
    },
};

pub const status: view_module.Part = .{ .title = "Stream", .method = "getStreamStatus", .read = readStatus };

fn readStatus(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Status = struct {
        isLive: bool,
        uptime: []const u8 = "",
        viewerCount: i64 = 0,
        streamTitle: ?[]const u8 = null,
        gameName: ?[]const u8 = null,
    };
    const stream = try view_module.parse(Status, arena, result);
    if (!stream.isLive) {
        return .{ .rows = try arena.dupe(view_module.Row, &.{try view_module.field(arena, "Status", "offline")}) };
    }
    return .{ .rows = try arena.dupe(view_module.Row, &.{
        try view_module.field(arena, "Status", "live"),
        try view_module.field(arena, "Uptime", stream.uptime),
        try view_module.field(arena, "Viewers", try std.fmt.allocPrint(arena, "{d}", .{stream.viewerCount})),
        try view_module.field(arena, "Title", stream.streamTitle orelse "-"),
        try view_module.field(arena, "Category", stream.gameName orelse "-"),
    }) };
}

fn readEvents(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Page = struct {
        events: []const struct {
            type: []const u8,
            time: []const u8,
            source: []const u8 = "",
            platform: ?[]const u8 = null,
            moduleName: ?[]const u8 = null,
            data: Value = .null,
        },
    };
    const page = try view_module.parse(Page, arena, result);
    const rows = try arena.alloc(view_module.Row, page.events.len);
    for (rows, page.events) |*row, event| {
        row.* = .{ .cells = try arena.dupe([]const u8, &.{
            try view_module.utcTime(arena, event.time),
            event.type,
            event.platform orelse event.moduleName orelse event.source,
            try output.cellText(arena, event.data),
        }) };
    }
    return .{
        .columns = &.{ "TIME (UTC)", "EVENT", "FROM", "DETAILS" },
        .rows = rows,
        .empty = "Nothing has happened yet.",
    };
}

const testing = std.testing;
const expectCells = @import("../testing.zig").expectCells;

test readStatus {
    try expectCells(readStatus, "{\"isLive\":false,\"uptime\":\"00:00:00\",\"viewerCount\":0}", "Status|offline\n");
    try expectCells(readStatus,
        \\{"isLive":true,"uptime":"01:02:03","viewerCount":42,"streamTitle":"Building","startedAt":"x"}
    , "Status|live\nUptime|01:02:03\nViewers|42\nTitle|Building\nCategory|-\n");
    try testing.expectError(error.UnexpectedShape, expectCells(readStatus, "{\"isLive\":\"yes\"}", ""));
}

test readEvents {
    try expectCells(readEvents,
        \\{"events":[
        \\  {"id":"1","type":"follow.received","source":"twitch","time":"2026-12-31T10:00:00Z","platform":"twitch","data":{"userName":"ada"}},
        \\  {"type":"tip.received","source":"m","time":"2026-12-31T09:00:00Z","moduleName":"Tips"},
        \\  {"type":"x","source":"engine","time":"later","data":null}
        \\],"nextCursor":null}
    ,
        \\2026-12-31 10:00:00|follow.received|twitch|{"userName":"ada"}
        \\2026-12-31 09:00:00|tip.received|Tips|-
        \\later|x|engine|-
        \\
    );
    try expectCells(readEvents, "{\"events\":[]}", "Nothing has happened yet.");
}
