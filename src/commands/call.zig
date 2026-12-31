//! `woofx3 call`: any method of the engine, for scripts and for what has no
//! command of its own yet.

const std = @import("std");
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Value = std.json.Value;

pub const noun: spec.Noun = .{
    .name = "call",
    .summary = "Call any engine method directly",
    .action = .{ .command = .{
        .name = "call",
        .summary = "Call any engine method directly and print its result as JSON",
        .positionals = &.{
            .{ .name = "method", .summary = "The method, such as getEngineInfo" },
            .{ .name = "args", .summary = "Its arguments as a JSON list, such as '[\"a\", 1]'", .is_required = false },
        },
        .flags = &.{.{ .name = "gateway", .summary = "Call a method that needs no sign-in: ping, registerClient, startPairing, claimPairing or cancelPairing" }},
        .run = call,
    } },
};

fn call(ctx: *Invocation) spec.Error!void {
    const text = ctx.args.positional("args") orelse "[]";
    const args = std.json.parseFromSliceLeaky([]const Value, ctx.arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return ctx.failUsage("the arguments must be a JSON list, such as '[\"a\", 1]'", .{}),
    };
    const method = ctx.args.required("method");
    const result = if (ctx.args.has("gateway")) try ctx.callGateway(method, args) else try ctx.call(method, args);
    try ctx.printJson(result);
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;

test "call sends its JSON arguments and prints the decoded result" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,[[1,[[2]]]]]" }});
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.ok, &.{ "call", "echo", "[[1,[2]]]" });
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "[\"echo\"],[[[1,[[2]]]]]]") != null);
    try harness.expectStdout("[\n  1,\n  [\n    2\n  ]\n]\n");
}

test "call --gateway needs no credential" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",1,{\"status\":\"ok\"}]" }});
    defer harness.deinit();
    try harness.run(.ok, &.{ "call", "--gateway", "ping", "--engine-url", "https://engine.example.com" });
}

test "call refuses arguments that are not a list" {
    for ([_][]const u8{ "", "{}", "\"a\"", "[1", "a" }) |text| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        try harness.run(.usage, &.{ "call", "echo", text });
        try harness.expectStderrHas("must be a JSON list");
    }
}

test "a remote error shows its stack only with --verbose" {
    const reply = "[\"reject\",2,[\"error\",\"Error\",\"boom\",\"Error: boom\\n    at secret.ts\"]]";
    var harness: Harness = undefined;
    try harness.init(&.{ .{ .messages = reply }, .{ .messages = reply } });
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.failure, &.{ "call", "fail" });
    try testing.expectEqualStrings("error: the engine reported Error: boom\n", harness.stderr.written());
    try harness.run(.failure, &.{ "call", "fail", "--verbose" });
    try harness.expectStderrHas("at secret.ts");
}
