//! `woofx3 engine`: is it there, what is it, what can it do.

const std = @import("std");
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;

pub const noun: spec.Noun = .{
    .name = "engine",
    .summary = "Look at the engine itself",
    .action = .{ .verbs = &.{
        .{ .name = "ping", .summary = "Check that the engine answers; needs no sign-in", .run = ping },
        .{ .name = "info", .summary = "Show the engine's version and addresses", .run = info },
        .{ .name = "capabilities", .summary = "List the features the engine supports", .run = capabilities },
    } },
};

fn ping(ctx: *Invocation) spec.Error!void {
    try ctx.printObject(try ctx.callGateway("ping", &.{}));
}

fn info(ctx: *Invocation) spec.Error!void {
    try ctx.printObject(try ctx.call("getEngineInfo", &.{}));
}

fn capabilities(ctx: *Invocation) spec.Error!void {
    const value = try ctx.call("getEngineCapabilities", &.{});
    const Capabilities = struct { capabilities: []const []const u8 };
    const parsed = std.json.parseFromValueLeaky(Capabilities, ctx.arena, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return ctx.failCall(.{ .protocol = "the capabilities are not a list of names" }),
    };
    const rows = try ctx.arena.alloc([]const []const u8, parsed.capabilities.len);
    for (rows, parsed.capabilities) |*row, *capability| {
        row.* = capability[0..1];
    }
    try ctx.printTable(value, &.{"CAPABILITY"}, rows);
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;

test "ping needs no credential" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",1,{\"status\":\"ok\"}]" }});
    defer harness.deinit();
    try harness.run(.ok, &.{ "engine", "ping", "--engine-url", "https://engine.example.com" });
    try harness.expectStdout("FIELD   VALUE\nstatus  ok\n");
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "authenticate") == null);
}

test "info uses the saved credential" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,{\"version\":\"v1\",\"overlayPublicUrl\":\"\"}]" }});
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.ok, &.{ "engine", "info", "--output", "json" });
    try harness.expectStdout("{\n  \"version\": \"v1\",\n  \"overlayPublicUrl\": \"\"\n}\n");
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "[\"client-1\",\"secret-1\"]") != null);
}

test "info without a credential asks to sign in" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.run(.failure, &.{ "engine", "info", "--engine-url", "https://engine.example.com" });
    try harness.expectStderrHas("not signed in to https://engine.example.com");
}

test "a credential sent in the clear is warned about" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,{}]" }});
    defer harness.deinit();
    try harness.signIn("home", "http://engine.example.com");
    try harness.run(.ok, &.{ "engine", "info" });
    try harness.expectStderrHas("warning: http://engine.example.com is not encrypted");
}

test "capabilities lists one name per line" {
    const reply = "[\"resolve\",2,{\"schema\":1,\"capabilities\":[[\"alerts.replay\",\"clients.apiKeys\"]]}]";
    var harness: Harness = undefined;
    try harness.init(&.{ .{ .messages = reply }, .{ .messages = "[\"resolve\",2,{\"schema\":2}]" } });
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.ok, &.{ "engine", "capabilities" });
    try harness.expectStdout("CAPABILITY\nalerts.replay\nclients.apiKeys\n");
    try harness.run(.failure, &.{ "engine", "capabilities" });
    try harness.expectStderrHas("unexpected reply from the engine");
}
