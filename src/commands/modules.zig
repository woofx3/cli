//! `woofx3 modules`: what is installed on the engine.

const std = @import("std");
const confirm = @import("../cli/confirm.zig");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Value = std.json.Value;

/// What the engine accepts from its own marketplace, so no module is larger.
const max_archive_bytes = 50 * 1024 * 1024;

/// How the engine marks a module that ships with it.
const system_creator = "SYSTEM";

const name_argument: spec.Positional = .{ .name = "name", .summary = "The module's id or name, from 'woofx3 modules list'" };

pub const noun: spec.Noun = .{
    .name = "modules",
    .summary = "Manage the modules installed on the engine",
    .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "List the installed modules", .scopes = &.{"modules:read"}, .run = list },
        .{
            .name = "show",
            .summary = "Show one module; --output json includes its manifest",
            .positionals = &.{name_argument},
            .scopes = &.{"modules:read"},
            .run = show,
        },
        .{
            .name = "install",
            .summary = "Install a module from a zip file. A module runs code on the engine.",
            .flags = &.{.{ .name = "file", .value = "<zip>", .summary = "The module's zip file" }},
            .scopes = &.{"modules:write"},
            .run = install,
        },
        .{
            .name = "uninstall",
            .summary = "Uninstall a module",
            .positionals = &.{name_argument},
            .flags = &.{confirm.yes_flag},
            .scopes = &.{ "modules:read", "modules:write" },
            .run = uninstall,
        },
    } },
};

fn list(ctx: *Invocation) spec.Error!void {
    try ctx.printList(try ctx.call("listEngineModules", &.{}), null, &.{
        .{ .header = "ID", .field = "moduleId" },
        .{ .header = "NAME", .field = "name" },
        .{ .header = "VERSION", .field = "version" },
        .{ .header = "STATE", .field = "state" },
        .{ .header = "INSTALLED BY", .field = "createdByType" },
    });
}

fn show(ctx: *Invocation) spec.Error!void {
    const module = try find(ctx);
    try ctx.printFields(module.value, &.{ "moduleId", "name", "version", "state", "createdByType", "moduleKey", "marketplaceListingId" });
}

fn install(ctx: *Invocation) spec.Error!void {
    const path = ctx.args.flag("file") orelse return ctx.failUsage("--file is missing", .{});
    const archive = try ctx.readFile(path, max_archive_bytes);
    const encoder = std.base64.standard.Encoder;
    const encoded = encoder.encode(try ctx.arena.alloc(u8, encoder.calcSize(archive.len)), archive);

    const value = try ctx.call("installModuleZip", &.{ .{ .string = std.fs.path.basename(path) }, .{ .string = encoded } });
    const Answer = struct { success: bool, message: []const u8 = "no reason given" };
    const answer = try ctx.read(Answer, value, "it does not say whether the install started");
    if (!answer.success) {
        return ctx.fail("the engine did not install the module: {f}", .{safe(answer.message)});
    }
    try ctx.printDone(value, "sent to the engine, which installs it now; 'woofx3 modules list' shows it once that is done", .{});
}

fn uninstall(ctx: *Invocation) spec.Error!void {
    const module = try find(ctx);
    if (std.mem.eql(u8, module.created_by, system_creator)) {
        return ctx.fail("'{f}' ships with the engine and cannot be uninstalled", .{safe(module.name)});
    }
    try confirm.confirm(ctx, "Uninstall '{f}'? What uses it stops working.", .{safe(module.name)});
    const value = try ctx.call("uninstallModule", &.{.{ .string = module.key }});
    try ctx.printDone(value, "asked the engine to uninstall '{f}'; it is gone from 'woofx3 modules list' once that is done", .{safe(module.name)});
}

const Module = struct {
    value: Value,
    name: []const u8,
    key: []const u8,
    created_by: []const u8,
};

/// The installed module the person named. An id wins over a name, which two
/// modules may share.
fn find(ctx: *Invocation) spec.Error!Module {
    const wanted = ctx.args.required("name");
    const value = try ctx.call("listEngineModules", &.{});
    const Summary = struct { moduleId: []const u8, name: []const u8, moduleKey: []const u8, createdByType: []const u8 };
    const summaries = try ctx.read([]const Summary, value, "the result is not a list of modules");
    var found: ?usize = null;
    for (summaries, 0..) |summary, index| {
        if (std.mem.eql(u8, summary.moduleId, wanted)) {
            found = index;
            break;
        }
        if (found == null and std.mem.eql(u8, summary.name, wanted)) {
            found = index;
        }
    }
    const index = found orelse return ctx.fail("there is no module '{s}'; see 'woofx3 modules list'", .{wanted});
    const summary = summaries[index];
    return .{ .value = value.array.items[index], .name = summary.name, .key = summary.moduleKey, .created_by = summary.createdByType };
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const Reply = @import("../rpc/transport.zig").Transport.Reply;
const test_url = "https://engine.example.com";
const installed: Reply = .{ .messages =
    \\["resolve",2,[[{"name":"Core","version":"1.0.0","state":"active","createdByType":"SYSTEM","moduleId":"core","moduleKey":"core:1.0.0:aaaaaaa","manifest":null},{"name":"core","version":"0.1.0","state":"active","createdByType":"USER","moduleId":"other","moduleKey":"other:0.1.0:bbbbbbb","manifest":{"id":"other"}}]]]
};

test "list and show" {
    var harness: Harness = undefined;
    try harness.init(&.{ installed, installed, installed });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "modules", "list" });
    try harness.expectCall(0, "listEngineModules", "[]");
    try harness.expectStdout(
        \\ID     NAME  VERSION  STATE   INSTALLED BY
        \\core   Core  1.0.0    active  SYSTEM
        \\other  core  0.1.0    active  USER
        \\
    );
    try harness.run(.ok, &.{ "modules", "show", "core" });
    try testing.expect(std.mem.find(u8, harness.stdout.written(), "core:1.0.0:aaaaaaa") != null);
    try harness.run(.failure, &.{ "modules", "show", "nope" });
    try harness.expectStderrHas("there is no module 'nope'");
}

test "install sends the file's name and its base64" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"success\":true,\"message\":\"Module uploaded\"}]" },
        .{ .messages = "[\"resolve\",2,{\"success\":false,\"message\":\"no manifest\"}]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "deck.zip", .data = "PK" });
    const path = try harness.configPath("deck.zip");
    try harness.run(.ok, &.{ "modules", "install", "--file", path });
    try harness.expectCall(0, "installModuleZip", "[\"deck.zip\",\"UEs=\"]");
    try harness.run(.failure, &.{ "modules", "install", "--file", path });
    try harness.expectStderrHas("did not install the module: no manifest");
    try harness.run(.failure, &.{ "modules", "install", "--file", try harness.configPath("gone.zip") });
    try harness.expectStderrHas("there is no file");
    try harness.run(.usage, &.{ "modules", "install" });
}

test "uninstall asks, sends the module's key and spares the engine's own" {
    var harness: Harness = undefined;
    try harness.init(&.{ installed, .{ .messages = "[\"resolve\",2,{\"requested\":true}]" }, installed, installed });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    harness.answer = "y";
    try harness.run(.ok, &.{ "modules", "uninstall", "other" });
    try harness.expectCall(1, "uninstallModule", "[\"other:0.1.0:bbbbbbb\"]");
    try harness.run(.failure, &.{ "modules", "uninstall", "core", "--yes" });
    try harness.expectStderrHas("cannot be uninstalled");
    harness.answer = null;
    try harness.run(.failure, &.{ "modules", "uninstall", "other" });
    try harness.expectStderrHas("add --yes");
}
