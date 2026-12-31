//! Asking before doing something that is hard to undo.

const std = @import("std");
const spec = @import("spec.zig");
const Invocation = @import("invocation.zig").Invocation;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;

/// Declared by every verb that calls `confirm`.
pub const yes_flag: spec.Flag = .{ .name = "yes", .summary = "Go ahead without asking" };

/// Far more than a yes or a no.
const max_answer_len = 256;

/// Where a person's answers come from.
pub const Answers = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, arena: Allocator) Error!?[]const u8,

    pub const Error = Allocator.Error || error{ReadFailed};

    /// One line, without its line break. Null when nobody can be asked.
    pub fn read(answers: Answers, arena: Allocator) Error!?[]const u8 {
        return answers.readFn(answers.context, arena);
    }
};

/// Standard input, when it is a terminal. A pipe is never read: what it holds
/// was not written as an answer.
pub const StdinAnswers = struct {
    io: Io,

    pub fn answers(self: *StdinAnswers) Answers {
        return .{ .context = self, .readFn = read };
    }

    fn read(context: *anyopaque, arena: Allocator) Answers.Error!?[]const u8 {
        const self: *StdinAnswers = @ptrCast(@alignCast(context));
        const stdin: Io.File = .stdin();
        if (!(stdin.isTty(self.io) catch return error.ReadFailed)) {
            return null;
        }
        var buffer: [max_answer_len]u8 = undefined;
        var reader = stdin.readerStreaming(self.io, &buffer);
        return try readLine(arena, &reader.interface);
    }
};

fn readLine(arena: Allocator, input: *Reader) Answers.Error![]const u8 {
    const line = input.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return "",
        error.ReadFailed => return error.ReadFailed,
    };
    return arena.dupe(u8, std.mem.trim(u8, line orelse "", " \t\r"));
}

/// Asks the person to agree, unless `--yes` already did. Returns only when they
/// do. Without a terminal to ask at, `--yes` is required.
pub fn confirm(ctx: *Invocation, comptime question: []const u8, args: anytype) spec.Error!void {
    if (ctx.args.has(yes_flag.name)) {
        return;
    }
    const stderr = ctx.host.stderr;
    try stderr.print(question ++ " [y/N] ", args);
    try stderr.flush();
    const answer = ctx.host.answers.read(ctx.arena) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.ReadFailed => return ctx.fail("cannot read the answer", .{}),
    } orelse {
        try stderr.writeByte('\n');
        return ctx.fail("there is no terminal to ask at; add --yes to go ahead", .{});
    };
    if (!isYes(answer)) {
        return ctx.fail("canceled", .{});
    }
}

fn isYes(answer: []const u8) bool {
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

const testing = std.testing;
const app = @import("app.zig");
const Harness = @import("../testing/harness.zig").Harness;

fn askRun(ctx: *Invocation) spec.Error!void {
    try confirm(ctx, "Drop {s}?", .{"it"});
    try ctx.host.stdout.writeAll("dropped\n");
}

const test_nouns = [_]spec.Noun{
    .{ .name = "drop", .summary = "", .action = .{ .command = .{ .name = "drop", .summary = "", .flags = &.{yes_flag}, .run = askRun } } },
};

test confirm {
    const cases = [_]struct { argv: []const []const u8 = &.{"drop"}, answer: ?[]const u8 = null, exit: app.ExitCode, stderr: []const u8 }{
        .{ .answer = "y", .exit = .ok, .stderr = "Drop it? [y/N] " },
        .{ .answer = "YES", .exit = .ok, .stderr = "Drop it? [y/N] " },
        .{ .answer = "", .exit = .failure, .stderr = "Drop it? [y/N] error: canceled\n" },
        .{ .answer = "yep", .exit = .failure, .stderr = "Drop it? [y/N] error: canceled\n" },
        .{ .exit = .failure, .stderr = "Drop it? [y/N] \nerror: there is no terminal to ask at; add --yes to go ahead\n" },
        .{ .argv = &.{ "drop", "--yes" }, .exit = .ok, .stderr = "" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        harness.answer = case.answer;
        try testing.expectEqual(case.exit, try app.run(harness.arena(), harness.host(), &test_nouns, case.argv));
        try testing.expectEqualStrings(case.stderr, harness.stderr.written());
        try testing.expectEqualStrings(if (case.exit == .ok) "dropped\n" else "", harness.stdout.written());
    }
}

test readLine {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const long: [max_answer_len + 1]u8 = @splat('y');
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "y\n", .expected = "y" },
        .{ .input = " yes \r\nmore", .expected = "yes" },
        .{ .input = "", .expected = "" },
        .{ .input = &long, .expected = "" },
    };
    for (cases) |case| {
        // A buffered reader over memory, so that a line can be too long for it.
        var source: Reader = .fixed(case.input);
        var buffer: [max_answer_len]u8 = undefined;
        var limited = source.limited(.unlimited, &buffer);
        try testing.expectEqualStrings(case.expected, try readLine(arena_state.allocator(), &limited.interface));
    }
}
