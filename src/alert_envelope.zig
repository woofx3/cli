//! What an alert was sent with. The engine stores it unread, as JSON inside a
//! string, so everything in it may be missing or in another form.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The event an alert is about.
pub const Event = struct {
    type: []const u8,
    data: Value = .null,
};

/// The event that led to the alert, out of its `payload`. Null for an alert
/// without one, such as one a schedule sent. The form must match
/// `buildAlertEnvelope` in the engine's `workflow/actions.go`.
pub fn readEvent(arena: Allocator, payload: []const u8) Allocator.Error!?Event {
    const Envelope = struct { event: ?Event = null };
    const envelope = std.json.parseFromSliceLeaky(Envelope, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return null,
    };
    return envelope.event;
}

const testing = std.testing;

test readEvent {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const event = (try readEvent(arena,
        \\{"event":{"id":"e1","type":"follow.received","source":"twitch","time":"2026-12-31T13:00:00Z","platform":"twitch",
        \\ "data":{"userId":"42","userName":"ada"}},"id":"n1",
        \\ "parameters":{"layout":{"behaviors":{},"layout":{"height":1080,"width":1920},"widgets":{}},"target":""}}
    )).?;
    try testing.expectEqualStrings("follow.received", event.type);
    try testing.expectEqualStrings("ada", event.data.object.get("userName").?.string);

    const without_event = [_][]const u8{
        "{\"event\":null,\"id\":\"n2\",\"parameters\":{}}",
        "{}",
        "{\"event\":{\"data\":{}}}",
        "[]",
        "not json",
        "",
    };
    for (without_event) |payload| {
        try testing.expect(try readEvent(arena, payload) == null);
    }
}
