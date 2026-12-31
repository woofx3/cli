//! `woofx3 pairing`: answering the sign-in code a browser or a program shows.

const std = @import("std");
const confirm = @import("../cli/confirm.zig");
const output = @import("../cli/output.zig");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const needed_scopes = [_][]const u8{"clients:admin"};
const code_argument: spec.Positional = .{ .name = "code", .summary = "The sign-in code, such as BCDF-GHJK" };

pub const noun: spec.Noun = .{
    .name = "pairing",
    .summary = "Approve or turn away the sign-in code a browser or program shows",
    .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "List the sign-in codes waiting for an answer", .scopes = &needed_scopes, .run = list },
        .{
            .name = "approve",
            .summary = "Approve a sign-in code, after showing you what is asking",
            .positionals = &.{code_argument},
            .flags = &.{confirm.yes_flag},
            .scopes = &needed_scopes,
            .run = approve,
        },
        .{ .name = "deny", .summary = "Turn a sign-in code away", .positionals = &.{code_argument}, .scopes = &needed_scopes, .run = deny },
    } },
};

/// What the engine says about a pairing. A browser has an origin; a program
/// has scopes and the kind "device".
const columns = [_]output.Column{
    .{ .header = "DESCRIPTION", .field = "description" },
    .{ .header = "KIND", .field = "kind", .text = kindText },
    .{ .header = "ORIGIN", .field = "origin" },
    .{ .header = "SCOPES", .field = "scopes" },
    .{ .header = "STATUS", .field = "status" },
    .{ .header = "EXPIRES", .field = "expiresAt" },
};

fn kindText(arena: Allocator, item: std.json.ObjectMap, field: []const u8) Allocator.Error![]const u8 {
    return if (item.contains(field)) output.fieldText(arena, item, field) else "browser";
}

fn list(ctx: *Invocation) spec.Error!void {
    const value = try ctx.call("listPendingPairings", &.{});
    try expectOk(ctx, value);
    try ctx.printList(value, "pairings", &columns);
}

fn approve(ctx: *Invocation) spec.Error!void {
    const pairing = try lookup(ctx);
    try output.writeTable(ctx.arena, ctx.host.stderr, &.{ "FIELD", "VALUE" }, pairing.rows);
    try confirm.confirm(ctx, "Approve it?", .{});
    const value = try decide(ctx, pairing, "approve");
    try ctx.printDone(value, "approved '{f}'", .{safe(pairing.description)});
}

fn deny(ctx: *Invocation) spec.Error!void {
    const pairing = try lookup(ctx);
    const value = try decide(ctx, pairing, "deny");
    try ctx.printDone(value, "turned away '{f}'", .{safe(pairing.description)});
}

const Pairing = struct {
    id: []const u8,
    description: []const u8,
    rows: []const []const []const u8,
};

fn lookup(ctx: *Invocation) spec.Error!Pairing {
    const value = try ctx.call("lookupPairing", &.{try ctx.argument(.{ .userCode = ctx.args.required("code") })});
    try expectOk(ctx, value);
    const Found = struct { pairing: struct { pairingId: []const u8, description: []const u8 } };
    const found = try ctx.read(Found, value, "it does not describe the pairing");
    const item = value.object.get("pairing").?.object; // `read` has just seen it

    const rows = try ctx.arena.alloc([]const []const u8, columns.len);
    for (rows, columns, try output.columnRow(ctx.arena, item, &columns)) |*row, column, cell| {
        row.* = try ctx.arena.dupe([]const u8, &.{ column.header, cell });
    }
    return .{ .id = found.pairing.pairingId, .description = found.pairing.description, .rows = rows };
}

fn decide(ctx: *Invocation, pairing: Pairing, decision: []const u8) spec.Error!Value {
    const value = try ctx.call("decidePairing", &.{try ctx.argument(.{ .pairingId = pairing.id, .decision = decision })});
    try expectOk(ctx, value);
    return value;
}

/// The engine's reasons for a refusal, in words.
const refusals: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "not_available", "this engine does not offer sign-in codes" },
    .{ "not_found", "nothing is waiting with that code; it may have expired" },
    .{ "invalid_code", "that is not a sign-in code; one has 8 letters and digits, such as BCDF-GHJK" },
    .{ "expired", "the sign-in code has expired; start again where it was shown" },
    .{ "already_decided", "somebody has already answered this sign-in code" },
});

fn expectOk(ctx: *Invocation, value: Value) spec.Error!void {
    const Answer = struct { ok: bool, code: []const u8 = "", missingScopes: []const []const u8 = &.{} };
    const answer = try ctx.read(Answer, value, "it does not say whether the pairing call worked");
    if (answer.ok) {
        return;
    }
    if (answer.missingScopes.len > 0) {
        return ctx.fail("it asks for scopes your own key does not have: {f}", .{safe(try std.mem.join(ctx.arena, ", ", answer.missingScopes))});
    }
    if (refusals.get(answer.code)) |reason| {
        return ctx.fail("{s}", .{reason});
    }
    return ctx.fail("the engine refused: {f}", .{safe(answer.code)});
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const Reply = @import("../rpc/transport.zig").Transport.Reply;
const test_url = "https://engine.example.com";
const browser =
    \\{"pairingId":"p1","origin":"https://app.example.com","description":"Chrome","startedAt":"s","expiresAt":"e","status":"pending"}
;
const device =
    \\{"pairingId":"p2","kind":"device","scopes":[["stream:read"]],"description":"CLI","startedAt":"s","expiresAt":"e","status":"pending"}
;
const found_browser: Reply = .{ .messages = "[\"resolve\",2,{\"ok\":true,\"pairing\":" ++ browser ++ "}]" };
const found_device: Reply = .{ .messages = "[\"resolve\",2,{\"ok\":true,\"pairing\":" ++ device ++ "}]" };
const decided: Reply = .{ .messages = "[\"resolve\",2,{\"ok\":true}]" };

test "list shows browsers and programs" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,{\"ok\":true,\"pairings\":[[" ++ browser ++ "," ++ device ++ "]]}]" }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "pairing", "list" });
    try harness.expectCall(0, "listPendingPairings", "[]");
    try harness.expectStdout(
        \\DESCRIPTION  KIND     ORIGIN                   SCOPES       STATUS   EXPIRES
        \\Chrome       browser  https://app.example.com  -            pending  e
        \\CLI          device   -                        stream:read  pending  e
        \\
    );
}

test "approve shows what is asking before it asks" {
    const cases = [_]struct { found: Reply, id: []const u8, shown: []const u8 }{
        .{ .found = found_browser, .id = "p1", .shown = "ORIGIN       https://app.example.com" },
        .{ .found = found_device, .id = "p2", .shown = "SCOPES       stream:read" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{ case.found, case.found, decided });
        defer harness.deinit();
        try harness.signIn("home", test_url);
        harness.answer = "n";
        try harness.run(.failure, &.{ "pairing", "approve", "BCDF-GHJK" });
        try harness.expectCall(0, "lookupPairing", "[{\"userCode\":\"BCDF-GHJK\"}]");
        try harness.expectStderrHas(case.shown);
        harness.answer = "y";
        try harness.run(.ok, &.{ "pairing", "approve", "BCDF-GHJK" });
        const args = try std.fmt.allocPrint(harness.arena(), "[{{\"pairingId\":\"{s}\",\"decision\":\"approve\"}}]", .{case.id});
        try harness.expectCall(2, "decidePairing", args);
    }
}

test "deny does not ask" {
    var harness: Harness = undefined;
    try harness.init(&.{ found_browser, decided });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "pairing", "deny", "BCDFGHJK" });
    try harness.expectCall(1, "decidePairing", "[{\"pairingId\":\"p1\",\"decision\":\"deny\"}]");
    try harness.expectStderrHas("turned away 'Chrome'");
}

test "a refusal is put in words" {
    const cases = [_]struct { answer: []const u8, reason: []const u8 }{
        .{ .answer = "{\"ok\":false,\"code\":\"not_available\"}", .reason = "does not offer sign-in codes" },
        .{ .answer = "{\"ok\":false,\"code\":\"not_found\"}", .reason = "nothing is waiting with that code" },
        .{ .answer = "{\"ok\":false,\"code\":\"new_code\"}", .reason = "the engine refused: new_code" },
        .{ .answer = "{\"ok\":false,\"code\":\"scope_not_held\",\"missingScopes\":[[\"engine:admin\"]]}", .reason = "does not have: engine:admin" },
        .{ .answer = "{}", .reason = "unexpected reply from the engine" },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buffer, "[\"resolve\",2,{s}]", .{case.answer});
        var harness: Harness = undefined;
        try harness.init(&.{.{ .messages = reply }});
        defer harness.deinit();
        try harness.signIn("home", test_url);
        try harness.run(.failure, &.{ "pairing", "deny", "BCDFGHJK" });
        try harness.expectStderrHas(case.reason);
    }
}
