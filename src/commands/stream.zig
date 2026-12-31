//! `woofx3 stream`: what is happening on the stream, and what happened.

const std = @import("std");
const output = @import("../cli/output.zig");
const spec = @import("../cli/spec.zig");
const Failure = @import("../rpc/failure.zig").Failure;
const Invocation = @import("../cli/invocation.zig").Invocation;
const Session = @import("../cli/invocation.zig").Session;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// How `events --follow` reads the event log.
const FollowConfig = struct {
    poll_interval_ms: u32 = 3_000,
    /// Events asked for at a time: the most the engine allows, so that a busy
    /// interval still fits one call.
    page_size: u32 = 100,
    /// Past events shown before the new ones, without --limit.
    history: u32 = 10,
};

const follow_config: FollowConfig = .{};

pub const noun: spec.Noun = .{
    .name = "stream",
    .summary = "See what is happening on the stream",
    .action = .{ .verbs = &.{
        .{ .name = "status", .summary = "Show whether the stream is live", .scopes = &.{"stream:read"}, .run = status },
        .{ .name = "sessions", .summary = "List the streams so far, newest first", .flags = &.{spec.limit_flag}, .scopes = &.{"stream:read"}, .run = sessions },
        .{
            .name = "session",
            .summary = "Show one stream and its totals",
            .positionals = &.{.{ .name = "id", .summary = "The session's id, from 'woofx3 stream sessions'" }},
            .scopes = &.{"stream:read"},
            .run = session,
        },
        .{
            .name = "events",
            .summary = "List recent events, newest first",
            .flags = &.{
                spec.limit_flag,
                .{ .name = "follow", .summary = "Keep going: print new events as they happen, newest last, until Ctrl-C" },
            },
            .scopes = &.{"stream:read"},
            .run = events,
        },
    } },
};

fn status(ctx: *Invocation) spec.Error!void {
    try ctx.printObject(try ctx.call("getStreamStatus", &.{}));
}

fn sessions(ctx: *Invocation) spec.Error!void {
    const query = try ctx.argument(.{ .limit = try ctx.limit() });
    try ctx.printList(try ctx.call("listStreamSessions", &.{query}), "sessions", &.{
        .{ .header = "ID", .field = "id" },
        .{ .header = "STATUS", .field = "status" },
        .{ .header = "STARTED", .field = "startedAt" },
        .{ .header = "ENDED", .field = "endedAt" },
    });
}

/// Prints the session and its totals as one object: they share no field.
fn session(ctx: *Invocation) spec.Error!void {
    const id: Value = .{ .string = ctx.args.required("id") };
    var shown = try ctx.call("getStreamSession", &.{id});
    if (shown == .null) {
        return ctx.fail("there is no stream session with the id '{s}'; see 'woofx3 stream sessions'", .{id.string});
    }
    const totals = try ctx.call("getStreamSessionTotals", &.{id});
    if (shown == .object and totals == .object) {
        for (totals.object.keys(), totals.object.values()) |key, value| {
            try shown.object.put(ctx.arena, key, value);
        }
    }
    try ctx.printFields(shown, &.{
        "id",   "status",     "startedAt", "endedAt", "peakViewers", "averageViewers", "follows",
        "subs", "giftedSubs", "bits",      "cheers",  "raids",       "raiders",
    });
}

const event_columns = [_]output.Column{
    .{ .header = "TIME", .field = "time" },
    .{ .header = "EVENT", .field = "type" },
    .{ .header = "FROM", .field = "platform", .text = originText },
    .{ .header = "DATA", .field = "data" },
};

/// An event of a module that is not part of a platform names the module.
fn originText(arena: Allocator, item: std.json.ObjectMap, field: []const u8) Allocator.Error![]const u8 {
    return output.fieldText(arena, item, if (item.contains(field)) field else "moduleName");
}

fn events(ctx: *Invocation) spec.Error!void {
    if (ctx.args.has("follow")) {
        return follow(ctx);
    }
    const query = try ctx.argument(.{ .limit = try ctx.limit() });
    try ctx.printList(try ctx.call("listEvents", &.{query}), "events", &event_columns);
}

/// Prints past events and then each new one, once. It ends when the wait
/// between two polls is canceled; Ctrl-C ends the process, which holds nothing
/// that needs cleaning up.
fn follow(ctx: *Invocation) spec.Error!void {
    const history = try ctx.limit() orelse follow_config.history;
    const engine = try ctx.session();

    // A poll is compared with the one before it, so two are kept at a time.
    var arenas: [2]std.heap.ArenaAllocator = .{ .init(ctx.host.gpa), .init(ctx.host.gpa) };
    defer for (&arenas) |*arena| {
        arena.deinit();
    };
    var current: usize = 0;
    var seen = switch (try Poll.fetch(arenas[current].allocator(), engine, null)) {
        .ok => |poll| poll,
        .failure => |failure| return ctx.failCall(failure),
    };
    const shown = seen.events[0..@min(history, seen.events.len)];
    try printNew(ctx, arenas[current].allocator(), shown, null);

    var is_interrupted = false;
    while (true) {
        ctx.host.clock.sleepMs(follow_config.poll_interval_ms) catch |err| switch (err) {
            error.Canceled => return,
        };
        const next = 1 - current;
        _ = arenas[next].reset(.retain_capacity); // false only means it starts out smaller
        const arena = arenas[next].allocator();
        switch (try Poll.fetch(arena, engine, &seen)) {
            .ok => |poll| {
                is_interrupted = false;
                try printNew(ctx, arena, poll.events, &seen);
                seen = poll;
                current = next;
            },
            .failure => |failure| {
                if (!failure.isRetryable()) {
                    return ctx.failCall(failure);
                }
                // Said once, not at every poll while the engine is away.
                if (!is_interrupted) {
                    is_interrupted = true;
                    try ctx.host.stderr.writeAll("warning: ");
                    try failure.write(ctx.host.stderr, false);
                    try ctx.host.stderr.writeAll("; still trying\n");
                    try ctx.host.stderr.flush();
                }
            },
        }
    }
}

/// Prints the events `seen` does not have, oldest first.
fn printNew(ctx: *Invocation, arena: Allocator, found: []const Poll.Event, seen: ?*const Poll) spec.Error!void {
    var index = found.len;
    while (index > 0) {
        index -= 1;
        const event = found[index];
        if (seen != null and seen.?.has(event.id)) {
            continue;
        }
        switch (ctx.format) {
            .table => try output.writeLine(ctx.host.stdout, try output.columnRow(arena, event.item, &event_columns)),
            .json => {
                try std.json.Stringify.value(Value{ .object = event.item }, .{}, ctx.host.stdout);
                try ctx.host.stdout.writeByte('\n');
            },
        }
    }
    try ctx.host.stdout.flush();
}

/// The newest stretch of the event log.
const Poll = struct {
    /// Newest first, as the engine lists them.
    events: []const Event,
    ids: std.StringHashMapUnmanaged(void),

    const Event = struct { id: []const u8, item: std.json.ObjectMap };

    const Result = union(enum) { ok: Poll, failure: Failure };

    fn has(poll: *const Poll, id: []const u8) bool {
        return poll.ids.contains(id);
    }

    /// Reads one page, and further back until it meets an event `previous`
    /// has, so that a burst larger than a page is not cut short. Everything in
    /// the result that `previous` lacks is new, because both start at the
    /// newest event and leave no gap.
    fn fetch(arena: Allocator, engine: Session, previous: ?*const Poll) Allocator.Error!Result {
        var found: std.ArrayList(Event) = .empty;
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        var cursor: ?[]const u8 = null;
        while (true) {
            var query: std.json.ObjectMap = .empty;
            try query.put(arena, "limit", .{ .integer = follow_config.page_size });
            if (cursor) |text| {
                try query.put(arena, "cursor", .{ .string = text });
            }
            const value = switch (try engine.call(arena, "listEvents", &.{.{ .object = query }})) {
                .ok => |value| value,
                .failure => |failure| return .{ .failure = failure },
            };
            const Page = struct { events: []const struct { id: []const u8 }, nextCursor: ?[]const u8 = null };
            const page = std.json.parseFromValueLeaky(Page, arena, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => |oom| return oom,
                else => return .{ .failure = .{ .protocol = "the result is not a page of events" } },
            };
            var is_joined = previous == null;
            for (page.events, value.object.get("events").?.array.items) |event, item| {
                is_joined = is_joined or previous.?.has(event.id);
                if (!(try ids.getOrPut(arena, event.id)).found_existing) {
                    try found.append(arena, .{ .id = event.id, .item = item.object });
                }
            }
            cursor = page.nextCursor;
            if (is_joined or cursor == null) {
                return .{ .ok = .{ .events = found.items, .ids = ids } };
            }
        }
    }
};

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const Reply = @import("../rpc/transport.zig").Transport.Reply;
const test_url = "https://engine.example.com";

test "status, sessions and one session" {
    const stream_session = "{\"id\":\"s1\",\"status\":\"closed\",\"startedAt\":\"a\",\"endedAt\":\"b\",\"segments\":[[]]}";
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"isLive\":true,\"uptime\":\"1h\",\"viewerCount\":7}]" },
        .{ .messages = "[\"resolve\",2,{\"sessions\":[[" ++ stream_session ++ "]],\"total\":1,\"limit\":2,\"offset\":0}]" },
        .{ .messages = "[\"resolve\",2," ++ stream_session ++ "]" },
        .{ .messages = "[\"resolve\",2,{\"sessionId\":\"s1\",\"bits\":100,\"peakViewers\":null}]" },
        .{ .messages = "[\"resolve\",2,null]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "stream", "status" });
    try harness.expectCall(0, "getStreamStatus", "[]");
    try harness.expectStdout("FIELD        VALUE\nisLive       true\nuptime       1h\nviewerCount  7\n");
    try harness.run(.ok, &.{ "stream", "sessions", "--limit", "2" });
    try harness.expectCall(1, "listStreamSessions", "[{\"limit\":2}]");
    try harness.expectStdout("ID  STATUS  STARTED  ENDED\ns1  closed  a        b\n");
    try harness.run(.ok, &.{ "stream", "session", "s1" });
    try harness.expectCall(2, "getStreamSession", "[\"s1\"]");
    try harness.expectCall(3, "getStreamSessionTotals", "[\"s1\"]");
    try harness.expectStdout("FIELD        VALUE\nid           s1\nstatus       closed\nstartedAt    a\nendedAt      b\npeakViewers  -\nbits         100\n");
    try harness.run(.failure, &.{ "stream", "session", "s2" });
    try harness.expectStderrHas("there is no stream session with the id 's2'");
}

/// A page holding the events `ids`, newest first.
fn testPage(comptime ids: []const u8, comptime cursor: []const u8) Reply {
    const messages = comptime messages: {
        var list: []const u8 = "";
        for (ids) |id| {
            const comma = if (list.len == 0) "" else ",";
            list = list ++ comma ++ "{\"id\":\"" ++ .{id} ++ "\",\"type\":\"t\",\"time\":\"" ++ .{id} ++ "\",\"platform\":\"twitch\",\"data\":{}}";
        }
        break :messages "[\"resolve\",2,{\"events\":[[" ++ list ++ "]],\"nextCursor\":" ++ cursor ++ "}]";
    };
    return .{ .messages = messages };
}

test "events lists one page" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages =
        \\["resolve",2,{"events":[[{"id":"1","type":"deck.pressed","time":"t","moduleName":"Deck","data":{"key":1}}]],"nextCursor":null}]
        },
        .{ .messages = "[\"resolve\",2,{\"events\":7}]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "stream", "events" });
    try harness.expectCall(0, "listEvents", "[{}]");
    try harness.expectStdout("TIME  EVENT         FROM  DATA\nt     deck.pressed  Deck  {\"key\":1}\n");
    try harness.run(.failure, &.{ "stream", "events", "--limit", "3" });
    try harness.expectCall(1, "listEvents", "[{\"limit\":3}]");
    try harness.expectStderrHas("the result is not a list");
}

test "follow prints each event once, oldest first" {
    const timeout: Reply = .{ .failure = .timeout };
    const Case = struct { replies: []const Reply, limit: []const u8 = "2", printed: []const u8, warnings: usize = 0 };
    const cases = [_]Case{
        // Only the newest events of the past are shown, and none of the older ones later.
        .{ .replies = &.{ testPage("321", "null"), testPage("321", "null"), testPage("4321", "null") }, .printed = "234" },
        // An event can be logged after a newer one.
        .{ .replies = &.{ testPage("31", "null"), testPage("321", "null") }, .printed = "132" },
        // A burst larger than a page is read back to what was already seen.
        .{ .replies = &.{ testPage("1", "null"), testPage("65", "\"c1\""), testPage("43", "\"c2\""), testPage("21", "\"c3\"") }, .printed = "123456" },
        .{ .replies = &.{ testPage("", "null"), testPage("21", "null") }, .printed = "12" },
        // An engine that goes away and comes back loses nothing.
        .{ .replies = &.{ testPage("1", "null"), timeout, timeout, testPage("21", "null"), timeout }, .printed = "12", .warnings = 2 },
        .{ .replies = &.{ testPage("21", "null"), testPage("321", "null") }, .limit = "1", .printed = "23" },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var harness: Harness = undefined;
        try harness.init(case.replies);
        defer harness.deinit();
        try harness.signIn("home", test_url);
        harness.sleeps_left = case.replies.len - 1 - @as(usize, if (number == 2) 2 else 0);
        try harness.run(.ok, &.{ "stream", "events", "--follow", "--limit", case.limit });
        try testing.expectEqual(case.replies.len, harness.engine.requests.items.len);

        var expected: std.ArrayList(u8) = .empty;
        for (case.printed) |id| {
            try expected.print(harness.arena(), "{c}  t  twitch  {{}}\n", .{id});
        }
        try harness.expectStdout(expected.items);
        try testing.expectEqual(case.warnings, std.mem.count(u8, harness.stderr.written(), "still trying"));
    }
}

test "follow waits between polls and reads on from the cursor" {
    var harness: Harness = undefined;
    try harness.init(&.{ testPage("1", "null"), testPage("3", "\"c1\""), testPage("21", "null") });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    harness.sleeps_left = 1;
    const started_ms = harness.now_ms;
    try harness.run(.ok, &.{ "stream", "events", "--follow", "--output", "json" });
    try testing.expectEqual(started_ms + follow_config.poll_interval_ms, harness.now_ms);
    try harness.expectCall(1, "listEvents", "[{\"limit\":100}]");
    try harness.expectCall(2, "listEvents", "[{\"limit\":100,\"cursor\":\"c1\"}]");
    try testing.expectEqual(3, std.mem.count(u8, harness.stdout.written(), "\n"));
    try testing.expectStringStartsWith(harness.stdout.written(), "{\"id\":\"1\",");
}

test "follow stops when trying again cannot help" {
    const refused: Reply = .{ .messages = "[\"reject\",2,[\"error\",\"Error\",\"AuthenticationRefused: Invalid client credentials\"]]" };
    const cases = [_][]const Reply{ &.{.{ .failure = .timeout }}, &.{ testPage("1", "null"), refused } };
    for (cases) |replies| {
        var harness: Harness = undefined;
        try harness.init(replies);
        defer harness.deinit();
        try harness.signIn("home", test_url);
        harness.sleeps_left = 5;
        try harness.run(.failure, &.{ "stream", "events", "--follow" });
        try testing.expectEqual(replies.len, harness.engine.requests.items.len);
    }
}
