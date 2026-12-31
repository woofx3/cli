//! `woofx3 config`: the engine's workflows, commands, groups and resources as
//! a file, to back up or to move.

const std = @import("std");
const confirm = @import("../cli/confirm.zig");
const output = @import("../cli/output.zig");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

/// Must match `MAX_CONFIG_BUNDLE_BYTES` in the engine's `api/src/config-bundle/schema.ts`.
const max_bundle_bytes = 5 * 1024 * 1024;

const needed_scopes = [_][]const u8{"engine:admin"};

pub const noun: spec.Noun = .{
    .name = "config",
    .summary = "Back up and restore the engine's configuration",
    .action = .{ .verbs = &.{
        .{
            .name = "export",
            .summary = "Write the workflows, commands, groups and resources as JSON",
            .flags = &.{.{ .name = "file", .value = "<path>", .summary = "Write to this new file instead of the terminal" }},
            .scopes = &needed_scopes,
            .run = exportConfig,
        },
        .{
            .name = "import",
            .summary = "Add what an exported file holds. What the engine already has by the same name is kept.",
            .positionals = &.{.{ .name = "file", .summary = "A file from 'woofx3 config export'" }},
            .flags = &.{ .{ .name = "preview", .summary = "Show what would happen and change nothing" }, confirm.yes_flag },
            .scopes = &needed_scopes,
            .run = importConfig,
        },
    } },
};

fn exportConfig(ctx: *Invocation) spec.Error!void {
    const bundle = try ctx.call("exportConfig", &.{});
    const path = ctx.args.flag("file") orelse return ctx.printJson(bundle);
    const text = try std.json.Stringify.valueAlloc(ctx.arena, bundle, .{ .whitespace = .indent_2 });
    writeNewFile(ctx.host.io, path, text) catch |err| switch (err) {
        error.PathAlreadyExists => return ctx.fail("'{s}' already exists; choose another name or remove it first", .{path}),
        else => return ctx.fail("cannot write '{s}': {s}", .{ path, @errorName(err) }),
    };
    try ctx.note("wrote {s}", .{path});
}

/// Leaves no partial file behind, and never replaces an earlier backup.
fn writeNewFile(io: Io, path: []const u8, text: []const u8) !void {
    var pending = try Io.Dir.cwd().createFileAtomic(io, path, .{});
    defer pending.deinit(io);
    try pending.file.writeStreamingAll(io, text);
    try pending.file.sync(io);
    try pending.link(io);
}

fn importConfig(ctx: *Invocation) spec.Error!void {
    const path = ctx.args.required("file");
    const text = try ctx.readFile(path, max_bundle_bytes);
    const bundle = std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return ctx.fail("'{s}' is not JSON", .{path}),
    };
    if (ctx.args.has("preview")) {
        const plan = try ctx.call("previewImport", &.{bundle});
        try ctx.printList(plan, "items", &.{
            .{ .header = "KIND", .field = "kind" },
            .{ .header = "NAME", .field = "key" },
            .{ .header = "ACTION", .field = "action" },
            .{ .header = "WHY", .field = "reasons", .text = reasonText },
        });
        return noteSummary(ctx, plan);
    }
    try confirm.confirm(ctx, "Import '{s}' into the engine?", .{path});
    const result = try ctx.call("importConfig", &.{bundle});
    try ctx.printList(result, "items", &.{
        .{ .header = "KIND", .field = "kind" },
        .{ .header = "NAME", .field = "key" },
        .{ .header = "OUTCOME", .field = "outcome" },
        .{ .header = "ERROR", .field = "error" },
        .{ .header = "WARNING", .field = "warning" },
    });
    try noteSummary(ctx, result);
    const Counts = struct { summary: struct { failed: u32 } };
    const counts = try ctx.read(Counts, result, "it does not say how many items failed");
    if (counts.summary.failed > 0) {
        return ctx.fail("{d} of the items could not be imported", .{counts.summary.failed});
    }
}

/// The messages of an item's `reasons`.
fn reasonText(arena: Allocator, item: std.json.ObjectMap, field: []const u8) Allocator.Error![]const u8 {
    const Reason = struct { message: []const u8 };
    const reasons = std.json.parseFromValueLeaky([]const Reason, arena, item.get(field) orelse .null, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return output.fieldText(arena, item, field),
    };
    const messages = try arena.alloc([]const u8, reasons.len);
    for (messages, reasons) |*message, reason| {
        message.* = reason.message;
    }
    return if (messages.len == 0) "-" else std.mem.join(arena, "; ", messages);
}

/// Says how many items met each fate, such as "create: 2, skip: 1".
fn noteSummary(ctx: *Invocation, result: Value) spec.Error!void {
    const Summary = struct { summary: std.json.ArrayHashMap(u32) };
    const summary = (try ctx.read(Summary, result, "it holds no summary")).summary.map;
    for (summary.keys(), summary.values(), 0..) |name, count, index| {
        try ctx.host.stderr.print("{s}{f}: {d}", .{ if (index == 0) "" else ", ", safe(name), count });
    }
    try ctx.host.stderr.writeByte('\n');
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const test_url = "https://engine.example.com";

test "export prints the bundle or writes a new file" {
    const reply = "[\"resolve\",2,{\"format\":\"woofx3.config\",\"workflows\":[[]]}]";
    const bundle = "{\n  \"format\": \"woofx3.config\",\n  \"workflows\": []\n}";
    var harness: Harness = undefined;
    try harness.init(&.{ .{ .messages = reply }, .{ .messages = reply }, .{ .messages = reply } });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "config", "export" });
    try harness.expectCall(0, "exportConfig", "[]");
    try harness.expectStdout(bundle ++ "\n");

    const path = try harness.configPath("backup.json");
    try harness.run(.ok, &.{ "config", "export", "--file", path });
    try harness.expectStdout("");
    try testing.expectEqualStrings(bundle, try harness.tmp.dir.readFileAlloc(testing.io, "backup.json", harness.arena(), .unlimited));
    try harness.run(.failure, &.{ "config", "export", "--file", path });
    try harness.expectStderrHas("already exists");
}

test "import previews, then asks and reports each item" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages =
        \\["resolve",2,{"items":[[{"kind":"workflow","key":"Hello","action":"conflict","reasons":[[{"code":"name_collision","message":"taken","blocking":true}]]},{"kind":"group","key":"vip","action":"create","reasons":[[]]}]],"summary":{"create":1,"conflict":1}}]
        },
        .{ .messages =
        \\["resolve",2,{"items":[[{"kind":"workflow","key":"Hello","outcome":"created"}]],"summary":{"created":1,"failed":0}}]
        },
        .{ .messages =
        \\["resolve",2,{"items":[[{"kind":"workflow","key":"Hello","outcome":"failed","error":"no"}]],"summary":{"created":0,"failed":1}}]
        },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "backup.json", .data = "{\"workflows\":[1]}" });
    const path = try harness.configPath("backup.json");

    try harness.run(.ok, &.{ "config", "import", path, "--preview" });
    try harness.expectCall(0, "previewImport", "[{\"workflows\":[[1]]}]");
    try harness.expectStdout("KIND      NAME   ACTION    WHY\nworkflow  Hello  conflict  taken\ngroup     vip    create    -\n");
    try testing.expectEqualStrings("create: 1, conflict: 1\n", harness.stderr.written());

    harness.answer = "n";
    try harness.run(.failure, &.{ "config", "import", path });
    harness.answer = "y";
    try harness.run(.ok, &.{ "config", "import", path });
    try harness.expectCall(1, "importConfig", "[{\"workflows\":[[1]]}]");
    try harness.run(.failure, &.{ "config", "import", path, "--yes" });
    try harness.expectStderrHas("1 of the items could not be imported");
}

test "import refuses a file it cannot send" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    const large = try harness.arena().alloc(u8, max_bundle_bytes + 1);
    @memset(large, ' ');
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "large.json", .data = large });
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "text.json", .data = "hello" });
    const cases = [_]struct { name: []const u8, reason: []const u8 }{
        .{ .name = "gone.json", .reason = "there is no file" },
        .{ .name = "large.json", .reason = "is larger than 5 MiB" },
        .{ .name = "text.json", .reason = "is not JSON" },
    };
    for (cases) |case| {
        try harness.run(.failure, &.{ "config", "import", try harness.configPath(case.name), "--yes" });
        try harness.expectStderrHas(case.reason);
    }
}
