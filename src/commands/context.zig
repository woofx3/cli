//! `woofx3 context`: the engines this tool knows by name.

const std = @import("std");
const spec = @import("../cli/spec.zig");
const store = @import("../config/store.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;

const name_argument: spec.Positional = .{ .name = "name", .summary = "The name of the saved engine" };

pub const noun: spec.Noun = .{
    .name = "context",
    .summary = "Manage the engines you have saved",
    .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "List the saved engines", .run = list },
        .{ .name = "add", .summary = "Save an engine under a name; needs --engine-url <url>", .positionals = &.{name_argument}, .run = add },
        .{ .name = "use", .summary = "Make a saved engine the current one", .positionals = &.{name_argument}, .run = use },
        .{ .name = "remove", .summary = "Forget a saved engine and its sign-in", .positionals = &.{name_argument}, .run = remove },
        .{ .name = "show", .summary = "Show which engine commands go to", .run = show },
    } },
};

fn list(ctx: *Invocation) spec.Error!void {
    const config = try ctx.loadConfig();
    const Entry = struct { name: []const u8, engineUrl: []const u8, current: bool };
    const entries = try ctx.arena.alloc(Entry, config.contexts.len);
    const rows = try ctx.arena.alloc([]const []const u8, config.contexts.len);
    for (config.contexts, entries, rows) |context, *entry, *row| {
        const is_current = if (config.currentContext) |current| std.mem.eql(u8, current, context.name) else false;
        entry.* = .{ .name = context.name, .engineUrl = context.engineUrl, .current = is_current };
        row.* = try ctx.arena.dupe([]const u8, &.{ if (is_current) "*" else "", context.name, context.engineUrl });
    }
    try ctx.printTable(entries, &.{ "CURRENT", "NAME", "ENGINE URL" }, rows);
}

fn add(ctx: *Invocation) spec.Error!void {
    const name = ctx.args.required("name");
    if (!store.isContextName(name)) {
        return ctx.fail("a name may hold letters, digits, '.', '-' and '_', and must not start with '-'", .{});
    }
    const url_text = ctx.args.flag("engine-url") orelse return ctx.failUsage("--engine-url is missing", .{});
    const url = try ctx.parseUrl(url_text);
    const config = try ctx.loadConfig();
    if (config.find(name) != null) {
        return ctx.fail("there already is a context named '{s}'; remove it first", .{name});
    }
    var changed = try config.with(ctx.arena, .{ .name = name, .engineUrl = url.text });
    changed.currentContext = config.currentContext orelse name;
    try ctx.saveConfig(changed);
    try ctx.note("added context '{s}'; sign in with 'woofx3 auth login --context {s}'", .{ name, name });
}

fn use(ctx: *Invocation) spec.Error!void {
    var config = try ctx.loadConfig();
    const context = try findContext(ctx, config);
    config.currentContext = context.name;
    try ctx.saveConfig(config);
    try ctx.note("now using '{s}' ({s})", .{ context.name, context.engineUrl });
}

fn remove(ctx: *Invocation) spec.Error!void {
    const config = try ctx.loadConfig();
    const context = try findContext(ctx, config);
    const credentials = try ctx.loadCredentials();
    // The secret goes first, so that a failure in between leaves none behind.
    try ctx.saveCredentials(try credentials.without(ctx.arena, context.name));
    try ctx.saveConfig(try config.without(ctx.arena, context.name));
    try ctx.note("removed context '{s}'", .{context.name});
}

fn show(ctx: *Invocation) spec.Error!void {
    const target = try ctx.resolveTarget();
    const shown = .{ .context = target.context, .engineUrl = target.url.text, .signedIn = target.credential != null };
    try ctx.printTable(shown, &.{ "FIELD", "VALUE" }, &.{
        &.{ "context", shown.context orelse "-" },
        &.{ "engineUrl", shown.engineUrl },
        &.{ "signedIn", if (shown.signedIn) "true" else "false" },
    });
}

fn findContext(ctx: *Invocation, config: store.Config) spec.Error!store.Config.Context {
    const name = ctx.args.required("name");
    return config.find(name) orelse ctx.fail("there is no context named '{s}'; see 'woofx3 context list'", .{name});
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;

test "contexts are added, listed, switched and removed" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();

    try harness.run(.ok, &.{ "context", "list" });
    try harness.expectStdout("CURRENT  NAME  ENGINE URL\n");
    try harness.run(.ok, &.{ "context", "add", "home", "--engine-url", "https://home.example.com/" });
    try harness.run(.ok, &.{ "context", "add", "work", "--engine-url", "https://work.example.com" });
    try harness.run(.ok, &.{ "context", "use", "work" });
    try harness.run(.ok, &.{ "context", "list" });
    try harness.expectStdout(
        \\CURRENT  NAME  ENGINE URL
        \\         home  https://home.example.com
        \\*        work  https://work.example.com
        \\
    );
    try harness.run(.ok, &.{ "context", "show", "--output=json" });
    try harness.expectStdout(
        \\{
        \\  "context": "work",
        \\  "engineUrl": "https://work.example.com",
        \\  "signedIn": false
        \\}
        \\
    );
    try harness.run(.ok, &.{ "context", "remove", "work" });
    try harness.run(.failure, &.{ "context", "show" });
    try harness.expectStderrHas("no engine selected");
}

test "removing a context forgets its credential" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.signIn("home", "https://home.example.com");
    try harness.run(.ok, &.{ "context", "remove", "home" });
    const path = try harness.configPath("config/credentials.json");
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, harness.arena(), .limited(4096));
    try testing.expect(std.mem.find(u8, text, "secret-1") == null);
}

test "context refuses what it cannot save" {
    const cases = [_]struct { argv: []const []const u8, exit: @import("../cli/app.zig").ExitCode, reason: []const u8 }{
        .{ .argv = &.{ "context", "add", "b" }, .exit = .usage, .reason = "--engine-url is missing" },
        .{ .argv = &.{ "context", "add", "b c", "--engine-url", "https://a.example.com" }, .exit = .failure, .reason = "a name may hold" },
        .{ .argv = &.{ "context", "add", "b", "--engine-url", "a" }, .exit = .failure, .reason = "is not a valid URL" },
        .{ .argv = &.{ "context", "add", "home", "--engine-url", "https://a.example.com" }, .exit = .failure, .reason = "already is" },
        .{ .argv = &.{ "context", "use", "gone" }, .exit = .failure, .reason = "no context named 'gone'" },
        .{ .argv = &.{ "context", "remove", "gone" }, .exit = .failure, .reason = "no context named 'gone'" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        try harness.signIn("home", "https://home.example.com");
        try harness.run(case.exit, case.argv);
        try harness.expectStderrHas(case.reason);
    }
}
