//! What the overlays are playing, what waits behind it, and how alerts went.

const std = @import("std");
const view_module = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Subject = view_module.Subject;
const Value = std.json.Value;
const Writer = std.Io.Writer;

pub const view: view_module.View = .{
    .title = "Alerts",
    .parts = &.{
        .{ .title = "Queue", .method = "getAlertQueue", .read = readQueue },
        .{ .title = "Recent alerts", .method = "listAlerts", .args = "[{\"limit\":50}]", .read = readAlerts },
    },
    .actions = &.{ skip, clear },
};

const skip: view_module.Action = .{
    .key = 's',
    .label = "skip current",
    .method = "skipCurrentAlert",
    .ask = askSkip,
    .report = reportSkip,
};

const clear: view_module.Action = .{
    .key = 'x',
    .label = "clear queue",
    .method = "clearAlertQueue",
    .ask = askClear,
    .report = reportClear,
};

fn readQueue(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Entry = struct {
        alertId: []const u8,
        envelopeId: []const u8,
        startedAt: ?[]const u8 = null,
    };
    const Queue = struct {
        ok: bool,
        playing: []const Entry,
        waiting: []const Entry,
        reason: ?[]const u8 = null,
    };
    const queue = try view_module.parse(Queue, arena, result);
    const rows = try arena.alloc(view_module.Row, queue.playing.len + queue.waiting.len);
    for (rows, 0..) |*row, index| {
        const is_playing = index < queue.playing.len;
        const entry = if (is_playing) queue.playing[index] else queue.waiting[index - queue.playing.len];
        row.* = .{ .cells = try arena.dupe([]const u8, &.{
            if (is_playing) "playing" else "waiting",
            if (entry.startedAt) |started| try view_module.utcTime(arena, started) else "-",
            if (entry.alertId.len > 0) entry.alertId else entry.envelopeId,
        }) };
    }
    return .{
        .columns = &.{ "STATE", "STARTED (UTC)", "ALERT" },
        .rows = rows,
        .empty = if (queue.ok) "Nothing is playing or waiting." else queue.reason orelse "The queue could not be read.",
    };
}

fn readAlerts(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Page = struct {
        alerts: []const struct {
            createdAt: []const u8,
            status: []const u8,
            payload: []const u8,
            @"error": ?[]const u8 = null,
        },
        totalCount: u64,
    };
    const page = try view_module.parse(Page, arena, result);
    const rows = try arena.alloc(view_module.Row, page.alerts.len);
    for (rows, page.alerts) |*row, alert| {
        row.* = .{ .cells = try arena.dupe([]const u8, &.{
            try view_module.utcTime(arena, alert.createdAt),
            alert.status,
            alert.@"error" orelse try alertText(arena, alert.payload),
        }) };
    }
    return .{
        .columns = &.{ "TIME (UTC)", "STATUS", "DETAILS" },
        .rows = rows,
        .total = page.totalCount,
        .empty = "No alert has been sent yet.",
    };
}

/// The words an alert shows, out of its payload. The engine passes the payload
/// on unread, so one without words, or in another form, is not an error.
fn alertText(arena: Allocator, payload: []const u8) Allocator.Error![]const u8 {
    const Payload = struct { parameters: struct { text: []const u8 } };
    const parsed = std.json.parseFromSliceLeaky(Payload, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return "-",
    };
    return parsed.parameters.text;
}

fn askSkip(writer: *Writer, _: *const Subject) Writer.Error!void {
    try writer.writeAll("End the alert that is playing now, on every open overlay? The next one in the queue starts.");
}

fn askClear(writer: *Writer, _: *const Subject) Writer.Error!void {
    try writer.writeAll("Drop every alert that is waiting to play, on every open overlay? The one playing now keeps playing.");
}

fn reportSkip(arena: Allocator, writer: *Writer, _: *const Subject, result: Value) (Writer.Error || view_module.ReadError)!void {
    const Outcome = struct { ok: bool, skipped: u64 = 0, reason: ?[]const u8 = null };
    const outcome = try view_module.parse(Outcome, arena, result);
    if (!outcome.ok) {
        try writer.print("Nothing was skipped: {s}", .{outcome.reason orelse "the engine gave no reason"});
    } else if (outcome.skipped == 0) {
        try writer.writeAll("Nothing was playing.");
    } else {
        try writer.print("Alerts skipped: {d}.", .{outcome.skipped});
    }
}

fn reportClear(arena: Allocator, writer: *Writer, _: *const Subject, result: Value) (Writer.Error || view_module.ReadError)!void {
    const Outcome = struct { ok: bool, cleared: u64 = 0, reason: ?[]const u8 = null };
    const outcome = try view_module.parse(Outcome, arena, result);
    if (!outcome.ok) {
        try writer.print("Nothing was cleared: {s}", .{outcome.reason orelse "the engine gave no reason"});
    } else {
        try writer.print("Waiting alerts dropped: {d}.", .{outcome.cleared});
    }
}

const expectAction = @import("../testing.zig").expectAction;
const expectCells = @import("../testing.zig").expectCells;

test readQueue {
    try expectCells(readQueue,
        \\{"ok":true,"playing":[{"alertId":"a1","envelopeId":"e1","startedAt":"2026-12-31T10:00:00.000Z"}],
        \\ "waiting":[{"alertId":"","envelopeId":"e2"}]}
    , "playing|2026-12-31 10:00:00|a1\nwaiting|-|e2\n");
    try expectCells(readQueue, "{\"ok\":true,\"playing\":[],\"waiting\":[]}", "Nothing is playing or waiting.");
    try expectCells(readQueue,
        \\{"ok":false,"playing":[],"waiting":[],"reason":"no overlay is open"}
    , "no overlay is open");
}

test readAlerts {
    try expectCells(readAlerts,
        \\{"alerts":[
        \\  {"createdAt":"2026-12-31T10:00:00.000000000Z","status":"completed","payload":"{\"parameters\":{\"text\":\"ada followed\"}}"},
        \\  {"createdAt":"2026-12-31T09:00:00.000000000Z","status":"failed","payload":"{}","error":"no overlay"},
        \\  {"createdAt":"2026-12-31T08:00:00.000000000Z","status":"sent","payload":"not json"}
        \\],"totalCount":3,"limit":50,"offset":0}
    , "2026-12-31 10:00:00|completed|ada followed\n2026-12-31 09:00:00|failed|no overlay\n2026-12-31 08:00:00|sent|-\n");
}

test "alert actions" {
    const ask_skip = "End the alert that is playing now, on every open overlay? The next one in the queue starts.";
    try expectAction(skip, .{}, ask_skip, "[]", "{\"ok\":true,\"skipped\":1}", "Alerts skipped: 1.");
    try expectAction(skip, .{}, ask_skip, "[]", "{\"ok\":true,\"skipped\":0}", "Nothing was playing.");
    try expectAction(skip, .{}, ask_skip, "[]", "{\"ok\":false,\"skipped\":0,\"reason\":\"no overlay\"}", "Nothing was skipped: no overlay");
    const ask_clear = "Drop every alert that is waiting to play, on every open overlay? The one playing now keeps playing.";
    try expectAction(clear, .{}, ask_clear, "[]", "{\"ok\":true,\"cleared\":3}", "Waiting alerts dropped: 3.");
    try expectAction(clear, .{}, ask_clear, "[]", "{\"ok\":false,\"cleared\":0}", "Nothing was cleared: the engine gave no reason");
}
