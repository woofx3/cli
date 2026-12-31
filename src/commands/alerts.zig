//! `woofx3 alerts`: the alerts on the overlays, past and waiting.

const std = @import("std");
const alert_envelope = @import("../alert_envelope.zig");
const confirm = @import("../cli/confirm.zig");
const output = @import("../cli/output.zig");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const noun: spec.Noun = .{
    .name = "alerts",
    .summary = "Control the alerts on your overlays",
    .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "List past alerts, newest first", .flags = &.{spec.limit_flag}, .scopes = &.{"stream:read"}, .run = list },
        .{ .name = "queue", .summary = "Show the alerts playing and waiting", .scopes = &.{"stream:read"}, .run = queue },
        .{ .name = "skip", .summary = "End the alert that is playing", .scopes = &.{"stream:control"}, .run = skip },
        .{
            .name = "clear",
            .summary = "Drop every alert that is waiting",
            .flags = &.{confirm.yes_flag},
            .scopes = &.{"stream:control"},
            .run = clear,
        },
        .{
            .name = "replay",
            .summary = "Play a past alert again",
            .positionals = &.{.{ .name = "id", .summary = "The alert's id, from 'woofx3 alerts list'" }},
            .scopes = &.{"stream:control"},
            .run = replay,
        },
    } },
};

fn list(ctx: *Invocation) spec.Error!void {
    const query = try ctx.argument(.{ .limit = try ctx.limit() });
    try ctx.printList(try ctx.call("listAlerts", &.{query}), "alerts", &.{
        .{ .header = "ID", .field = "id" },
        .{ .header = "STATUS", .field = "status" },
        .{ .header = "SENT", .field = "dispatchedAt" },
        .{ .header = "EVENT", .field = "payload", .text = eventText },
        .{ .header = "ERROR", .field = "error" },
        .{ .header = "DATA", .field = "payload", .text = dataText },
    });
}

fn eventText(arena: Allocator, item: std.json.ObjectMap, field: []const u8) Allocator.Error![]const u8 {
    const event = try eventOf(arena, item, field) orelse return "-";
    return output.cellText(arena, .{ .string = event.type });
}

fn dataText(arena: Allocator, item: std.json.ObjectMap, field: []const u8) Allocator.Error![]const u8 {
    const event = try eventOf(arena, item, field) orelse return "-";
    return output.cellText(arena, event.data);
}

fn eventOf(arena: Allocator, item: std.json.ObjectMap, field: []const u8) Allocator.Error!?alert_envelope.Event {
    const payload = item.get(field) orelse return null;
    return if (payload == .string) alert_envelope.readEvent(arena, payload.string) else null;
}

fn queue(ctx: *Invocation) spec.Error!void {
    const value = try control(ctx, "getAlertQueue", &.{});
    var rows: std.ArrayList([]const []const u8) = .empty;
    for ([_][]const u8{ "playing", "waiting" }) |state| {
        for (try ctx.objects(value, state)) |alert| {
            try rows.append(ctx.arena, try ctx.arena.dupe([]const u8, &.{
                state,
                try output.fieldText(ctx.arena, alert, "alertId"),
                try output.fieldText(ctx.arena, alert, "startedAt"),
            }));
        }
    }
    try ctx.printTable(value, &.{ "STATE", "ALERT ID", "STARTED" }, rows.items);
}

fn skip(ctx: *Invocation) spec.Error!void {
    const value = try control(ctx, "skipCurrentAlert", &.{});
    const result = try ctx.read(struct { skipped: u32 }, value, "it does not say how many alerts were skipped");
    if (result.skipped == 0) {
        return ctx.printDone(value, "no alert was playing", .{});
    }
    try ctx.printDone(value, "skipped the alert", .{});
}

fn clear(ctx: *Invocation) spec.Error!void {
    try confirm.confirm(ctx, "Drop every alert that is waiting to play?", .{});
    const value = try control(ctx, "clearAlertQueue", &.{});
    const result = try ctx.read(struct { cleared: u32 }, value, "it does not say how many alerts were dropped");
    try ctx.printDone(value, "alerts dropped: {d}", .{result.cleared});
}

fn replay(ctx: *Invocation) spec.Error!void {
    const id = ctx.args.required("id");
    const value = try control(ctx, "replayAlert", &.{.{ .string = id }});
    try ctx.printDone(value, "playing the alert {s} again", .{id});
}

/// Calls a method that answers `{ ok, reason }`, and fails unless it is ok.
fn control(ctx: *Invocation, method: []const u8, args: []const Value) spec.Error!Value {
    const value = try ctx.call(method, args);
    const Answer = struct { ok: bool, reason: []const u8 = "no reason given" };
    const answer = try ctx.read(Answer, value, "it does not say whether the call worked");
    return if (answer.ok) value else ctx.fail("the engine could not do that: {f}", .{safe(answer.reason)});
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const test_url = "https://engine.example.com";

test "list shows what led to each alert" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages =
        \\["resolve",2,{"alerts":[[{"id":"a1","status":"completed","dispatchedAt":"d","payload":"{\"event\":{\"type\":\"follow.received\",\"data\":{\"userName\":\"ada\"}},\"id\":\"n1\",\"parameters\":{\"layout\":{}}}"},{"id":"a2","status":"failed","dispatchedAt":"d","payload":"{\"event\":null}","error":"no overlay"},{"id":"a3","status":"sent","payload":"oops"}]],"totalCount":3}]
    }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "alerts", "list", "--limit", "3" });
    try harness.expectCall(0, "listAlerts", "[{\"limit\":3}]");
    try harness.expectStdout(
        \\ID  STATUS     SENT  EVENT            ERROR       DATA
        \\a1  completed  d     follow.received  -           {"userName":"ada"}
        \\a2  failed     d     -                no overlay  -
        \\a3  sent       -     -                -           -
        \\
    );
}

test "queue shows what plays before what waits" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages =
        \\["resolve",2,{"ok":true,"playing":[[{"alertId":"a1","envelopeId":"e1","startedAt":"s"}]],"waiting":[[{"alertId":"a2","envelopeId":"e2"}]]}]
    }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "alerts", "queue" });
    try harness.expectCall(0, "getAlertQueue", "[]");
    try harness.expectStdout("STATE    ALERT ID  STARTED\nplaying  a1        s\nwaiting  a2        -\n");
}

test "controls send their call and say what happened" {
    const cases = [_]struct { argv: []const []const u8, method: []const u8, args: []const u8 = "[]", answer: []const u8, said: []const u8 }{
        .{ .argv = &.{ "alerts", "skip" }, .method = "skipCurrentAlert", .answer = "\"skipped\":1", .said = "skipped the alert\n" },
        .{ .argv = &.{ "alerts", "skip" }, .method = "skipCurrentAlert", .answer = "\"skipped\":0", .said = "no alert was playing\n" },
        .{ .argv = &.{ "alerts", "clear", "--yes" }, .method = "clearAlertQueue", .answer = "\"cleared\":3", .said = "alerts dropped: 3\n" },
        .{
            .argv = &.{ "alerts", "replay", "a1" },
            .method = "replayAlert",
            .args = "[\"a1\"]",
            .answer = "\"replayEnvelopeId\":\"e2\"",
            .said = "playing the alert a1 again\n",
        },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buffer, "[\"resolve\",2,{{\"ok\":true,{s}}}]", .{case.answer});
        var harness: Harness = undefined;
        try harness.init(&.{ .{ .messages = reply }, .{ .messages = "[\"resolve\",2,{\"ok\":false,\"reason\":\"no overlay\"}]" } });
        defer harness.deinit();
        try harness.signIn("home", test_url);
        try harness.run(.ok, case.argv);
        try harness.expectCall(0, case.method, case.args);
        try testing.expectEqualStrings(case.said, harness.stderr.written());
        try harness.run(.failure, case.argv);
        try harness.expectStderrHas("the engine could not do that: no overlay");
    }
}

test "clear asks first" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    harness.answer = "n";
    try harness.run(.failure, &.{ "alerts", "clear" });
    try harness.expectStderrHas("canceled");
}
