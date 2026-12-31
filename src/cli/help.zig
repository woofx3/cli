//! Help text, generated from the command declarations.

const std = @import("std");
const spec = @import("spec.zig");
const Topic = @import("parse.zig").Topic;
const Writer = std.Io.Writer;

const indent = 2;
const column_gap = 2;

const flags_without_output = flags: {
    var flags: [spec.global_flags.len - 1]spec.Flag = undefined;
    var count = 0;
    for (spec.global_flags) |flag| {
        if (!std.mem.eql(u8, flag.name, "output")) {
            flags[count] = flag;
            count += 1;
        }
    }
    break :flags flags;
};

pub fn write(writer: *Writer, nouns: []const spec.Noun, topic: Topic) Writer.Error!void {
    switch (topic) {
        .root => try writeRoot(writer, nouns),
        .noun => |noun| try writeNoun(writer, noun),
        .verb => |found| try writeVerb(writer, found.noun, found.verb),
    }
    const has_no_output = topic == .verb and topic.verb.verb.has_no_output;
    try writeFlags(writer, "Global options", if (has_no_output) &flags_without_output else &spec.global_flags);
}

fn writeRoot(writer: *Writer, nouns: []const spec.Noun) Writer.Error!void {
    try writer.writeAll(
        \\Manage a WoofX3 engine from the command line.
        \\
        \\Usage: woofx3 <command> [options]
        \\
        \\Commands:
        \\
    );
    try writeSummaries(writer, nouns);
    try writer.writeAll(
        \\
        \\Run 'woofx3 <command> --help' to learn more about a command.
        \\
    );
}

fn writeNoun(writer: *Writer, noun: *const spec.Noun) Writer.Error!void {
    try writer.print("{s}\n\nUsage: woofx3 {s} <command> [options]\n\nCommands:\n", .{ noun.summary, noun.name });
    try writeSummaries(writer, noun.action.verbs);
}

fn writeVerb(writer: *Writer, noun: *const spec.Noun, verb: *const spec.Verb) Writer.Error!void {
    try writer.print("{s}\n\nUsage: woofx3 {s}", .{ verb.summary, noun.name });
    if (noun.action == .verbs) {
        try writer.print(" {s}", .{verb.name});
    }
    for (verb.positionals) |positional| {
        if (positional.is_required) {
            try writer.print(" <{s}>", .{positional.name});
        } else {
            try writer.print(" [{s}]", .{positional.name});
        }
    }
    try writer.writeAll(" [options]\n");
    if (verb.positionals.len > 0) {
        try writer.writeAll("\nArguments:\n");
        try writeSummaries(writer, verb.positionals);
    }
    try writeFlags(writer, "Options", verb.flags);
    for (verb.scopes, 0..) |scope, index| {
        try writer.print("{s}{s}", .{ if (index == 0) "\nScopes an API key needs: " else ", ", scope });
    }
    if (verb.scopes.len > 0) {
        try writer.writeByte('\n');
    }
}

fn writeSummaries(writer: *Writer, items: anytype) Writer.Error!void {
    var width: usize = 0;
    for (items) |item| {
        width = @max(width, item.name.len);
    }
    for (items) |item| {
        try writer.splatByteAll(' ', indent);
        try writer.writeAll(item.name);
        try writer.splatByteAll(' ', width - item.name.len + column_gap);
        try writer.print("{s}\n", .{item.summary});
    }
}

fn writeFlags(writer: *Writer, title: []const u8, flags: []const spec.Flag) Writer.Error!void {
    if (flags.len == 0) {
        return;
    }
    var width: usize = 0;
    for (flags) |flag| {
        width = @max(width, flagWidth(flag));
    }
    try writer.print("\n{s}:\n", .{title});
    for (flags) |flag| {
        try writer.splatByteAll(' ', indent);
        try writer.print("--{s}", .{flag.name});
        if (flag.value) |value| {
            try writer.print(" {s}", .{value});
        }
        try writer.splatByteAll(' ', width - flagWidth(flag) + column_gap);
        try writer.print("{s}\n", .{flag.summary});
    }
}

fn flagWidth(flag: spec.Flag) usize {
    return "--".len + flag.name.len + if (flag.value) |value| " ".len + value.len else 0;
}

const testing = std.testing;
const Invocation = @import("invocation.zig").Invocation;

fn unusedRun(_: *Invocation) spec.Error!void {
    unreachable;
}

const test_nouns = [_]spec.Noun{
    .{ .name = "thing", .summary = "Manage things", .action = .{ .verbs = &.{
        .{
            .name = "add",
            .summary = "Add a thing",
            .positionals = &.{
                .{ .name = "name", .summary = "What to call it" },
                .{ .name = "note", .summary = "Why it is there", .is_required = false },
            },
            .flags = &.{ .{ .name = "size", .value = "<n>", .summary = "How big" }, .{ .name = "new", .summary = "Unused" } },
            .scopes = &.{ "engine:read", "engine:admin" },
            .run = unusedRun,
        },
        .{ .name = "remove", .summary = "Remove a thing", .run = unusedRun },
    } } },
};

fn expectHelp(expected: []const u8, topic: Topic) !void {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try write(&writer, &test_nouns, topic);
    try testing.expectStringStartsWith(writer.buffered(), expected);
    try testing.expect(std.mem.find(u8, writer.buffered(), "\nGlobal options:\n  --context <name>") != null);
}

test write {
    try expectHelp(
        \\Manage a WoofX3 engine from the command line.
        \\
        \\Usage: woofx3 <command> [options]
        \\
        \\Commands:
        \\  thing  Manage things
        \\
    , .root);
    const noun = &test_nouns[0];
    try expectHelp(
        \\Manage things
        \\
        \\Usage: woofx3 thing <command> [options]
        \\
        \\Commands:
        \\  add     Add a thing
        \\  remove  Remove a thing
        \\
    , .{ .noun = noun });
    try expectHelp(
        \\Add a thing
        \\
        \\Usage: woofx3 thing add <name> [note] [options]
        \\
        \\Arguments:
        \\  name  What to call it
        \\  note  Why it is there
        \\
        \\Options:
        \\  --size <n>  How big
        \\  --new       Unused
        \\
        \\Scopes an API key needs: engine:read, engine:admin
        \\
    , .{ .verb = .{ .noun = noun, .verb = &noun.action.verbs[0] } });
}
