//! `woofx3 chat`: speaking in the channel's Twitch chat as the broadcaster.

const std = @import("std");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Value = std.json.Value;

const message_argument: spec.Positional = .{ .name = "message", .summary = "What to say; put it in quotes" };

pub const noun: spec.Noun = .{
    .name = "chat",
    .summary = "Speak in your Twitch chat",
    .action = .{ .verbs = &.{
        .{ .name = "send", .summary = "Send a chat message", .positionals = &.{message_argument}, .scopes = &.{"stream:control"}, .run = send },
        .{ .name = "announce", .summary = "Send a highlighted announcement", .positionals = &.{message_argument}, .scopes = &.{"stream:control"}, .run = announce },
        .{
            .name = "shoutout",
            .summary = "Give another channel a shoutout",
            .positionals = &.{.{ .name = "login", .summary = "The channel's Twitch user name" }},
            .scopes = &.{ "stream:read", "stream:control" },
            .run = shoutout,
        },
    } },
};

fn send(ctx: *Invocation) spec.Error!void {
    const value = try callTwitch(ctx, "twitchSendChatMessage", try ctx.argument(.{ .message = ctx.args.required("message") }));
    // Twitch accepts a message and may still drop it, which only its answer says.
    const Dropped = struct { message: []const u8 };
    const Row = struct { is_sent: bool, drop_reason: ?Dropped = null };
    const rows = try readRows(Row, ctx, value);
    if (rows.len == 0 or !rows[0].is_sent) {
        const reason = if (rows.len > 0 and rows[0].drop_reason != null) rows[0].drop_reason.?.message else "no reason given";
        return ctx.fail("Twitch did not show the message: {f}", .{safe(reason)});
    }
    try ctx.printDone(value, "sent", .{});
}

fn announce(ctx: *Invocation) spec.Error!void {
    const value = try callTwitch(ctx, "twitchSendChatAnnouncement", try ctx.argument(.{ .message = ctx.args.required("message") }));
    try ctx.printDone(value, "announced", .{});
}

fn shoutout(ctx: *Invocation) spec.Error!void {
    const login = std.mem.trimStart(u8, ctx.args.required("login"), "@");
    const found = try callTwitch(ctx, "twitchGetUsers", try ctx.argument(.{ .login = login }));
    const users = try readRows(struct { id: []const u8 }, ctx, found);
    if (users.len == 0) {
        return ctx.fail("there is no Twitch channel named '{s}'", .{login});
    }
    const value = try callTwitch(ctx, "twitchSendShoutout", try ctx.argument(.{ .to_broadcaster_id = users[0].id }));
    try ctx.printDone(value, "gave '{s}' a shoutout", .{login});
}

/// Calls a method that passes a request on to Twitch, and fails unless Twitch
/// took it. The result is the engine's answer, with Twitch's in `body`.
fn callTwitch(ctx: *Invocation, method: []const u8, params: Value) spec.Error!Value {
    const value = try ctx.call(method, &.{params});
    const Answer = struct { ok: bool, @"error": []const u8 = "no reason given" };
    const answer = try ctx.read(Answer, value, "it does not say whether Twitch took the request");
    return if (answer.ok) value else ctx.fail("Twitch could not do that: {f}", .{safe(answer.@"error")});
}

/// The rows of a Twitch answer that has some.
fn readRows(comptime Row: type, ctx: *Invocation, value: Value) spec.Error![]const Row {
    const Answer = struct { body: struct { data: []const Row } };
    return (try ctx.read(Answer, value, "Twitch's answer is not a list")).body.data;
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const Reply = @import("../rpc/transport.zig").Transport.Reply;
const test_url = "https://engine.example.com";
const accepted: Reply = .{ .messages = "[\"resolve\",2,{\"ok\":true,\"body\":null}]" };

test "send tells a sent message from a dropped one" {
    const cases = [_]struct { answer: []const u8, exit: @import("../cli/app.zig").ExitCode, said: []const u8 }{
        .{ .answer = "{\"ok\":true,\"body\":{\"data\":[[{\"message_id\":\"m\",\"is_sent\":true}]]}}", .exit = .ok, .said = "sent\n" },
        .{
            .answer = "{\"ok\":true,\"body\":{\"data\":[[{\"is_sent\":false,\"drop_reason\":{\"code\":\"c\",\"message\":\"held\"}}]]}}",
            .exit = .failure,
            .said = "error: Twitch did not show the message: held\n",
        },
        .{
            .answer = "{\"ok\":true,\"body\":{\"data\":[[{\"is_sent\":false,\"drop_reason\":null}]]}}",
            .exit = .failure,
            .said = "error: Twitch did not show the message: no reason given\n",
        },
        .{
            .answer = "{\"ok\":false,\"code\":\"not_linked\",\"error\":\"no Twitch account is linked\"}",
            .exit = .failure,
            .said = "error: Twitch could not do that: no Twitch account is linked\n",
        },
    };
    for (cases) |case| {
        var buffer: [192]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buffer, "[\"resolve\",2,{s}]", .{case.answer});
        var harness: Harness = undefined;
        try harness.init(&.{.{ .messages = reply }});
        defer harness.deinit();
        try harness.signIn("home", test_url);
        try harness.run(case.exit, &.{ "chat", "send", "hello all" });
        try harness.expectCall(0, "twitchSendChatMessage", "[{\"message\":\"hello all\"}]");
        try testing.expectEqualStrings(case.said, harness.stderr.written());
    }
}

test "announce" {
    var harness: Harness = undefined;
    try harness.init(&.{ accepted, .{ .messages = "[\"reject\",2,[\"error\",\"Error\",\"ScopeRefused: twitchSendChatAnnouncement requires the scope stream:control\"]]" } });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "chat", "announce", "back soon" });
    try harness.expectCall(0, "twitchSendChatAnnouncement", "[{\"message\":\"back soon\"}]");
    try harness.run(.failure, &.{ "chat", "announce", "back soon" });
    try harness.expectStderrHas("twitchSendChatAnnouncement requires the scope stream:control");
}

test "shoutout finds the channel by name" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"ok\":true,\"body\":{\"data\":[[{\"id\":\"42\",\"login\":\"friend\"}]]}}]" },
        accepted,
        .{ .messages = "[\"resolve\",2,{\"ok\":true,\"body\":{\"data\":[[]]}}]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "chat", "shoutout", "@friend" });
    try harness.expectCall(0, "twitchGetUsers", "[{\"login\":\"friend\"}]");
    try harness.expectCall(1, "twitchSendShoutout", "[{\"to_broadcaster_id\":\"42\"}]");
    try harness.run(.failure, &.{ "chat", "shoutout", "nobody" });
    try harness.expectStderrHas("there is no Twitch channel named 'nobody'");
}
