//! `woofx3 tui`: the engine on a full screen that keeps itself up to date.

const std = @import("std");
const model = @import("../tui/model.zig");
const spec = @import("../cli/spec.zig");
const tui = @import("../tui/app.zig");
const Credential = @import("../config/credential.zig").Credential;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Invocation = @import("../cli/invocation.zig").Invocation;
const Target = @import("../config/target.zig").Target;

pub const noun: spec.Noun = .{
    .name = "tui",
    .summary = "Watch and control the engine on a full screen",
    .action = .{ .command = .{
        .name = "tui",
        .summary = "Watch and control the engine on a full screen; press ? in it for the keys",
        .has_no_output = true,
        .run = run,
    } },
};

fn run(ctx: *Invocation) spec.Error!void {
    const io = ctx.host.io;
    const is_terminal = std.Io.File.stdout().isTty(io) catch false;
    if (!is_terminal) {
        return ctx.fail("'woofx3 tui' needs a terminal, and standard output is not one", .{});
    }
    const target = try ctx.resolveTarget();
    const choices, const choice = try listChoices(ctx, target, .{});
    const random: std.Random.IoSource = .{ .io = io };
    tui.run(.{
        .gpa = ctx.host.gpa,
        .io = io,
        .env = ctx.host.env,
        .clock = ctx.host.clock,
        .random = random.interface(),
        .options = .{},
        .choices = choices,
        .choice = choice,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("the terminal UI stopped: {s}", .{@errorName(err)}),
    };
}

/// The saved contexts, and which of them is `target`. A target that is no saved
/// context comes first, under a name no context can have.
fn listChoices(ctx: *Invocation, target: Target, options: model.Options) spec.Error!struct { []const tui.Choice, usize } {
    const request = try ctx.targetRequest();
    var choices: std.ArrayList(tui.Choice) = .empty;
    var chosen: ?usize = null;
    if (!request.isSelfContained()) {
        const config = try ctx.loadConfig();
        const credentials = try ctx.loadCredentials();
        for (config.contexts) |context| {
            const is_target = target.context != null and std.mem.eql(u8, target.context.?, context.name);
            if (is_target) {
                chosen = choices.items.len;
            }
            // Flags and variables speak for the engine asked for on the command
            // line. Another gets only its own credential, never WOOFX3_API_KEY.
            const url = if (is_target) target.url else try ctx.parseUrl(context.engineUrl);
            const credential = if (is_target) target.credential else credentials.find(context.name);
            try choices.append(ctx.arena, makeChoice(ctx, context.name, url, credential, options));
        }
    }
    const index = chosen orelse index: {
        try choices.insert(ctx.arena, 0, makeChoice(ctx, "(not saved)", target.url, target.credential, options));
        break :index 0;
    };
    return .{ choices.items, index };
}

fn makeChoice(ctx: *Invocation, name: []const u8, url: EngineUrl, credential: ?Credential, options: model.Options) tui.Choice {
    return .{
        .context = .{
            .name = name,
            .address = std.mem.cut(u8, url.text, "://").?[1],
            .is_exposed = url.is_exposed,
            .is_signed_in = credential != null,
        },
        .session = if (credential) |known| .{
            .client = .{ .transport = ctx.host.transport, .url = url, .timeout = options.request_timeout },
            .credential = known,
        } else null,
    };
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const parsing = @import("../cli/parse.zig");

fn expectChoices(harness: *Harness, argv: []const []const u8, chosen: usize, expected: []const u8) !void {
    const parsed = try parsing.parse(harness.arena(), &.{noun}, argv);
    var ctx: Invocation = .{ .arena = harness.arena(), .host = harness.host(), .args = parsed.command.args, .format = .table };
    const choices, const choice = try listChoices(&ctx, try ctx.resolveTarget(), .{});
    var text: std.Io.Writer.Allocating = .init(harness.arena());
    for (choices) |item| {
        const id = if (item.session) |session| session.credential.client_id else "-";
        try text.writer.print("{s} {s} {s}\n", .{ item.context.name, item.context.address, id });
    }
    try testing.expectEqualStrings(expected, text.written());
    try testing.expectEqual(chosen, choice);
}

test listChoices {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.signIn("home", "https://home.example.com");
    try harness.run(.ok, &.{ "context", "add", "work", "--engine-url", "http://127.0.0.1:5050" });
    try expectChoices(&harness, &.{"tui"}, 0, "home home.example.com client-1\nwork 127.0.0.1:5050 -\n");
    try expectChoices(&harness, &.{ "tui", "--context", "work" }, 1, "home home.example.com client-1\nwork 127.0.0.1:5050 -\n");

    // A key from the environment is for the engine asked for, and no other.
    const id: [32]u8 = @splat('0');
    const secret: [64]u8 = @splat('e');
    try harness.env.put("WOOFX3_API_KEY", "wx3_" ++ id ++ "_" ++ secret);
    const env_id = "00000000-0000-0000-0000-000000000000";
    try expectChoices(&harness, &.{"tui"}, 0, "home home.example.com " ++ env_id ++ "\nwork 127.0.0.1:5050 -\n");
    try harness.env.put("WOOFX3_ENGINE_URL", "https://ci.example.com");
    try expectChoices(&harness, &.{"tui"}, 0, "(not saved) ci.example.com " ++ env_id ++ "\n");
}

test "tui help leaves out --output, which it ignores" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.run(.ok, &.{ "tui", "--help" });
    try testing.expect(std.mem.find(u8, harness.stdout.written(), "--engine-url") != null);
    try testing.expect(std.mem.find(u8, harness.stdout.written(), "--output") == null);
}

test "tui refuses to start without a terminal" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.failure, &.{"tui"});
    try harness.expectStderrHas("standard output is not one");
}
