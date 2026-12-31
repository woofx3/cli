//! One run of the tool: a command line in, an exit code out.

const std = @import("std");
const build_options = @import("build_options");
const help = @import("help.zig");
const output = @import("output.zig");
const spec = @import("spec.zig");
const Host = @import("invocation.zig").Host;
const Invocation = @import("invocation.zig").Invocation;
const parsing = @import("parse.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const ExitCode = enum(u8) {
    ok = 0,
    failure = 1,
    usage = 2,
    /// What a shell reports for a command that Ctrl-C ended.
    interrupted = 130,
};

/// Runs the command `argv` names (without the program's own name). The caller
/// flushes `host.stdout` and `host.stderr`.
pub fn run(arena: Allocator, host: Host, nouns: []const spec.Noun, argv: []const []const u8) (Allocator.Error || Writer.Error)!ExitCode {
    spec.check(nouns);
    switch (try parsing.parse(arena, nouns, argv)) {
        .help => |topic| {
            try help.write(host.stdout, nouns, topic);
            return .ok;
        },
        .version => {
            try host.stdout.print("woofx3 {s}\n", .{build_options.version});
            return .ok;
        },
        .invalid => |problem| {
            try host.stderr.print("error: {s}\n\n", .{problem.message});
            try help.write(host.stderr, nouns, problem.topic);
            return .usage;
        },
        .command => |command| {
            const format = parseFormat(command.args.flag("output")) orelse {
                try host.stderr.writeAll("error: --output must be 'table' or 'json'\n");
                return .usage;
            };
            var invocation: Invocation = .{ .arena = arena, .host = host, .args = command.args, .format = format };
            command.args.verb.run(&invocation) catch |err| switch (err) {
                error.Failed => return .failure,
                error.Interrupted => return .interrupted,
                error.Usage => {
                    try host.stderr.writeByte('\n');
                    try help.write(host.stderr, nouns, .{ .verb = .{ .noun = command.noun, .verb = command.args.verb } });
                    return .usage;
                },
                error.OutOfMemory, error.WriteFailed => |known| return known,
            };
            return .ok;
        },
    }
}

fn parseFormat(text: ?[]const u8) ?output.Format {
    return std.meta.stringToEnum(output.Format, text orelse return .table);
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;

fn succeed(ctx: *Invocation) spec.Error!void {
    try ctx.host.stdout.print("format {s}\n", .{@tagName(ctx.format)});
}

fn failRun(ctx: *Invocation) spec.Error!void {
    return ctx.fail("it broke", .{});
}

fn failUsageRun(ctx: *Invocation) spec.Error!void {
    return ctx.failUsage("pick one", .{});
}

const test_nouns = [_]spec.Noun{
    .{ .name = "thing", .summary = "Manage things", .action = .{ .verbs = &.{
        .{ .name = "ok", .summary = "Works", .run = succeed },
        .{ .name = "fail", .summary = "Breaks", .run = failRun },
        .{ .name = "usage", .summary = "Is picky", .run = failUsageRun },
    } } },
};

test "run dispatches and maps outcomes to exit codes" {
    const cases = [_]struct {
        argv: []const []const u8,
        exit: ExitCode,
        stdout: []const u8 = "",
        stderr: []const u8 = "",
    }{
        .{ .argv = &.{ "thing", "ok" }, .exit = .ok, .stdout = "format table\n" },
        .{ .argv = &.{ "thing", "ok", "--output", "json" }, .exit = .ok, .stdout = "format json\n" },
        .{ .argv = &.{ "thing", "ok", "--output=xml" }, .exit = .usage, .stderr = "error: --output must be" },
        .{ .argv = &.{ "thing", "fail" }, .exit = .failure, .stderr = "error: it broke\n" },
        .{ .argv = &.{ "thing", "usage" }, .exit = .usage, .stderr = "error: pick one\n\nIs picky\n\nUsage: woofx3 thing usage" },
        .{ .argv = &.{ "thing", "nope" }, .exit = .usage, .stderr = "error: unknown command 'thing nope'\n\nManage things\n" },
        .{ .argv = &.{"nope"}, .exit = .usage, .stderr = "error: unknown command 'nope'\n\nManage a WoofX3 engine" },
        .{ .argv = &.{"--help"}, .exit = .ok, .stdout = "Manage a WoofX3 engine" },
        .{ .argv = &.{ "thing", "--help" }, .exit = .ok, .stdout = "Manage things\n" },
        .{ .argv = &.{"--version"}, .exit = .ok, .stdout = "woofx3 " ++ build_options.version ++ "\n" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        try testing.expectEqual(case.exit, try run(harness.arena(), harness.host(), &test_nouns, case.argv));
        try testing.expectStringStartsWith(harness.stdout.written(), case.stdout);
        try testing.expectStringStartsWith(harness.stderr.written(), case.stderr);
        try testing.expectEqual(case.stdout.len == 0, harness.stdout.written().len == 0);
        try testing.expectEqual(case.stderr.len == 0, harness.stderr.written().len == 0);
    }
}
