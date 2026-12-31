//! `woofx3 keys`: access to the engine for programs, limited to what they need.

const std = @import("std");
const confirm = @import("../cli/confirm.zig");
const scopes_module = @import("../rpc/scopes.zig");
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Value = std.json.Value;

const needed_scopes = [_][]const u8{"clients:admin"};

pub const noun: spec.Noun = .{
    .name = "keys",
    .summary = "Manage API keys, which give a program limited access",
    .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "List the API keys", .scopes = &needed_scopes, .run = list },
        .{
            .name = "create",
            .summary = "Create an API key and print it once. It can only read, unless you choose its scopes.",
            .flags = &.{
                .{ .name = "name", .value = "<text>", .summary = "What the key is for" },
                .{ .name = "scope", .value = "<scope>", .summary = "Allow this; repeat it for more. See 'woofx3 keys scopes'", .is_repeatable = true },
                .{ .name = "read-only", .summary = "Allow reading everything and changing nothing (the default)" },
                .{ .name = "all-scopes", .summary = "Allow everything" },
            },
            .scopes = &needed_scopes,
            .run = create,
        },
        .{
            .name = "revoke",
            .summary = "Revoke an API key; it stops working at once",
            .positionals = &.{.{ .name = "clientId", .summary = "The key's client id, from 'woofx3 keys list'" }},
            .flags = &.{confirm.yes_flag},
            .scopes = &needed_scopes,
            .run = revoke,
        },
        .{ .name = "scopes", .summary = "List what a key can be allowed to do", .run = scopes },
    } },
};

fn list(ctx: *Invocation) spec.Error!void {
    try ctx.printList(try callKeys(ctx, "listApiKeys", &.{}), null, &.{
        .{ .header = "CLIENT ID", .field = "clientId" },
        .{ .header = "NAME", .field = "name" },
        .{ .header = "CREATED", .field = "createdAt" },
        .{ .header = "LAST USED", .field = "lastUsedAt" },
        .{ .header = "SCOPES", .field = "scopes" },
    });
}

fn create(ctx: *Invocation) spec.Error!void {
    const name = ctx.args.flag("name") orelse return ctx.failUsage("--name is missing", .{});
    const request = try ctx.argument(.{ .name = name, .scopes = try chooseScopes(ctx) });
    try ctx.printObject(try callKeys(ctx, "createApiKey", &.{request}));
    try ctx.note("save the key now: it is not stored and will not be shown again", .{});
}

fn chooseScopes(ctx: *Invocation) spec.Error![]const []const u8 {
    const chosen = try ctx.args.all(ctx.arena, "scope");
    const wants_all = ctx.args.has("all-scopes");
    if (@as(u2, @intFromBool(chosen.len > 0)) + @intFromBool(wants_all) + @intFromBool(ctx.args.has("read-only")) > 1) {
        return ctx.failUsage("choose only one of --scope, --read-only and --all-scopes", .{});
    }
    for (chosen) |name| {
        if (!scopes_module.isKnown(name)) {
            return ctx.failUsage("there is no scope '{s}'; see 'woofx3 keys scopes'", .{name});
        }
    }
    if (chosen.len > 0) {
        return chosen;
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (scopes_module.all) |scope| {
        if (wants_all or scope.isReadOnly()) {
            try names.append(ctx.arena, scope.name);
        }
    }
    return names.items;
}

fn revoke(ctx: *Invocation) spec.Error!void {
    const client_id = ctx.args.required("clientId");
    try confirm.confirm(ctx, "Revoke the API key {s}? What uses it stops working.", .{client_id});
    const value = try callKeys(ctx, "revokeApiKey", &.{.{ .string = client_id }});
    const result = try ctx.read(struct { revoked: bool }, value, "it does not say whether the key was revoked");
    if (!result.revoked) {
        return ctx.fail("there is no API key with the client id {s}; it may be revoked already", .{client_id});
    }
    try ctx.printDone(value, "revoked the API key {s}", .{client_id});
}

fn scopes(ctx: *Invocation) spec.Error!void {
    const rows = try ctx.arena.alloc([]const []const u8, scopes_module.all.len);
    for (rows, scopes_module.all) |*row, scope| {
        row.* = try ctx.arena.dupe([]const u8, &.{ scope.name, scope.summary });
    }
    try ctx.printTable(&scopes_module.all, &.{ "SCOPE", "ALLOWS" }, rows);
}

/// Calls one of the API key methods, which an older engine does not have.
fn callKeys(ctx: *Invocation, method: []const u8, args: []const Value) spec.Error!Value {
    return switch (try ctx.tryCall(method, args)) {
        .ok => |value| value,
        .failure => |failure| if (failure == .missing_method)
            ctx.fail("this engine does not support API keys yet", .{})
        else
            ctx.failCall(failure),
    };
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const test_url = "https://engine.example.com";

test "list shows each key and when it was used" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages =
        \\["resolve",2,[[{"clientId":"c1","name":"deck","scopes":[["engine:read","stream:read"]],"createdAt":"2026-12-31T00:00:00.000Z","lastUsedAt":null}]]]
    }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "keys", "list" });
    try harness.expectCall(0, "listApiKeys", "[]");
    try harness.expectStdout(
        \\CLIENT ID  NAME  CREATED                   LAST USED  SCOPES
        \\c1         deck  2026-12-31T00:00:00.000Z  -          engine:read, stream:read
        \\
    );
}

test "create asks for the chosen scopes and prints the key once" {
    const read_only =
        \\"engine:read","logs:read","modules:read","automation:read","scenes:read","files:read","data:read","stream:read"
    ;
    const cases = [_]struct { flags: []const []const u8, scopes: []const u8 }{
        .{ .flags = &.{}, .scopes = read_only },
        .{ .flags = &.{"--read-only"}, .scopes = read_only },
        .{ .flags = &.{ "--scope", "stream:control", "--scope=stream:read" }, .scopes = "\"stream:control\",\"stream:read\"" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{.{ .messages = "[\"resolve\",2,{\"clientId\":\"c1\",\"apiKey\":\"wx3_the_key\"}]" }});
        defer harness.deinit();
        try harness.signIn("home", test_url);
        const argv = try std.mem.concat(harness.arena(), []const u8, &.{ &.{ "keys", "create", "--name", "deck" }, case.flags });
        try harness.run(.ok, argv);
        const args = try std.fmt.allocPrint(harness.arena(), "[{{\"name\":\"deck\",\"scopes\":[[{s}]]}}]", .{case.scopes});
        try harness.expectCall(0, "createApiKey", args);
        try harness.expectStdout("FIELD     VALUE\nclientId  c1\napiKey    wx3_the_key\n");
        try testing.expectEqualStrings("save the key now: it is not stored and will not be shown again\n", harness.stderr.written());
    }
}

test "create with every scope sends the whole list" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,{\"clientId\":\"c1\",\"apiKey\":\"wx3_the_key\"}]" }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "keys", "create", "--name", "deck", "--all-scopes" });
    for (scopes_module.all) |scope| {
        try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], scope.name) != null);
    }
}

test "create refuses an unclear command line before calling" {
    const cases = [_]struct { flags: []const []const u8, reason: []const u8 }{
        .{ .flags = &.{}, .reason = "--name is missing" },
        .{ .flags = &.{ "--name", "deck", "--scope", "stream:write" }, .reason = "no scope 'stream:write'" },
        .{ .flags = &.{ "--name", "deck", "--scope", "stream:read", "--all-scopes" }, .reason = "choose only one of" },
        .{ .flags = &.{ "--name", "deck", "--read-only", "--all-scopes" }, .reason = "choose only one of" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        try harness.signIn("home", test_url);
        try harness.run(.usage, try std.mem.concat(harness.arena(), []const u8, &.{ &.{ "keys", "create" }, case.flags }));
        try harness.expectStderrHas(case.reason);
    }
}

test "revoke asks first and tells an unknown key" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"revoked\":true}]" },
        .{ .messages = "[\"resolve\",2,{\"revoked\":false}]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.failure, &.{ "keys", "revoke", "c1" });
    try harness.expectStderrHas("add --yes");
    harness.answer = "y";
    try harness.run(.ok, &.{ "keys", "revoke", "c1" });
    try harness.expectCall(0, "revokeApiKey", "[\"c1\"]");
    try harness.expectStderrHas("revoked the API key c1");
    try harness.run(.failure, &.{ "keys", "revoke", "c1", "--yes" });
    try harness.expectStderrHas("there is no API key with the client id c1");
}

test "an engine without API keys is told apart" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"reject\",2,[\"error\",\"TypeError\",\"'listApiKeys' is not a function.\"]]" }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.failure, &.{ "keys", "list" });
    try testing.expectEqualStrings("error: this engine does not support API keys yet\n", harness.stderr.written());
}

test "scopes needs no engine" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.run(.ok, &.{ "keys", "scopes" });
    try testing.expect(std.mem.find(u8, harness.stdout.written(), "chat:moderate") != null);
}
