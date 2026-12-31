//! `woofx3 logs`: what the engine's services have logged.

const std = @import("std");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;

/// Must match `LogLevel` in the engine's `shared/clients/typescript/api/logs.ts`.
const Level = enum { trace, debug, info, warn, @"error", fatal, unknown };

pub const noun: spec.Noun = .{
    .name = "logs",
    .summary = "Read the engine's logs",
    .action = .{ .verbs = &.{
        .{ .name = "files", .summary = "List the log files", .scopes = &.{"logs:read"}, .run = files },
        .{
            .name = "query",
            .summary = "Search the logs, newest first",
            .flags = &.{
                .{ .name = "text", .value = "<text>", .summary = "Only records holding this text, in any case" },
                .{ .name = "level", .value = "<level>", .summary = "Only this level, such as warn or error; repeat it for more", .is_repeatable = true },
                .{ .name = "service", .value = "<name>", .summary = "Only this service, such as api; repeat it for more", .is_repeatable = true },
                .{ .name = "from", .value = "<time>", .summary = "Only from this time on, such as 2026-01-31T18:00:00Z" },
                .{ .name = "to", .value = "<time>", .summary = "Only before this time" },
                .{ .name = "cursor", .value = "<cursor>", .summary = "Go on where an earlier search stopped" },
                spec.limit_flag,
            },
            .scopes = &.{"logs:read"},
            .run = query,
        },
    } },
};

fn files(ctx: *Invocation) spec.Error!void {
    try ctx.printList(try ctx.call("listLogFiles", &.{}), null, &.{
        .{ .header = "NAME", .field = "name" },
        .{ .header = "SERVICE", .field = "service" },
        .{ .header = "BYTES", .field = "sizeBytes" },
        .{ .header = "MODIFIED", .field = "modifiedAt" },
    });
}

fn query(ctx: *Invocation) spec.Error!void {
    const levels = try ctx.args.all(ctx.arena, "level");
    for (levels) |level| {
        if (std.meta.stringToEnum(Level, level) == null) {
            return ctx.failUsage("there is no level '{s}'; there are trace, debug, info, warn, error, fatal and unknown", .{level});
        }
    }
    const request = try ctx.argument(.{
        .levels = levels,
        .services = try ctx.args.all(ctx.arena, "service"),
        .text = ctx.args.flag("text"),
        .from = ctx.args.flag("from"),
        .to = ctx.args.flag("to"),
        .cursor = ctx.args.flag("cursor"),
        .limit = try ctx.limit(),
    });
    const value = try ctx.call("queryLogs", &.{request});
    try ctx.printList(value, "records", &.{
        .{ .header = "TIME", .field = "timestamp" },
        .{ .header = "LEVEL", .field = "level" },
        .{ .header = "SERVICE", .field = "service" },
        .{ .header = "MESSAGE", .field = "message" },
    });
    // The engine searches so much at a time and may stop before it has found
    // anything, so this is said even about an empty page.
    const page = try ctx.read(struct { nextCursor: ?[]const u8 }, value, "it does not say whether there is more");
    if (page.nextCursor) |cursor| {
        try ctx.note("there may be older records: repeat this with --cursor '{f}'", .{safe(cursor)});
    }
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const test_url = "https://engine.example.com";

test "files" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,[[{\"name\":\"api_1.log\",\"service\":\"api\",\"sizeBytes\":12,\"modifiedAt\":\"m\"}]]]" },
        .{ .messages = "[\"reject\",2,[\"error\",\"Error\",\"The log store is unavailable\"]]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "logs", "files" });
    try harness.expectCall(0, "listLogFiles", "[]");
    try harness.expectStdout("NAME       SERVICE  BYTES  MODIFIED\napi_1.log  api      12     m\n");
    try harness.run(.failure, &.{ "logs", "files" });
    try harness.expectStderrHas("The log store is unavailable");
}

test "query sends its filters and says how to go on" {
    const record = "{\"cursor\":\"c\",\"timestamp\":\"t\",\"service\":\"api\",\"level\":\"warn\",\"message\":\"hot\",\"metadata\":{}}";
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"records\":[[" ++ record ++ "]],\"nextCursor\":\"api_1.log:5\"}]" },
        .{ .messages = "[\"resolve\",2,{\"records\":[[]],\"nextCursor\":null}]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{
        "logs",   "query", "--level", "warn", "--level",  "error", "--service", "api", "--text", "hot",
        "--from", "a",     "--to",    "b",    "--cursor", "c",     "--limit",   "5",
    });
    try harness.expectCall(0, "queryLogs",
        \\[{"levels":[["warn","error"]],"services":[["api"]],"text":"hot","from":"a","to":"b","cursor":"c","limit":5}]
    );
    try harness.expectStdout("TIME  LEVEL  SERVICE  MESSAGE\nt     warn   api      hot\n");
    try harness.expectStderrHas("--cursor 'api_1.log:5'");
    try harness.run(.ok, &.{ "logs", "query" });
    try harness.expectCall(1, "queryLogs", "[{\"levels\":[[]],\"services\":[[]]}]");
    try testing.expectEqualStrings("", harness.stderr.written());
    try harness.run(.usage, &.{ "logs", "query", "--level", "loud" });
    try harness.expectStderrHas("there is no level 'loud'");
}
