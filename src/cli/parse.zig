//! Command lines to the command they name and its arguments.

const std = @import("std");
const spec = @import("spec.zig");
const Allocator = std.mem.Allocator;
const Noun = spec.Noun;
const Verb = spec.Verb;

/// Where help should open: the whole tool, a noun, or one verb.
pub const Topic = union(enum) {
    root,
    noun: *const Noun,
    verb: struct { noun: *const Noun, verb: *const Verb },
};

pub const Parsed = union(enum) {
    help: Topic,
    version,
    command: Command,
    invalid: Problem,

    pub const Command = struct {
        noun: *const Noun,
        args: Args,
    };

    pub const Problem = struct {
        message: []const u8,
        topic: Topic,
    };
};

/// The arguments of one command. Asking for a name its verb does not declare is
/// a bug in the command, not in the command line, so it panics.
pub const Args = struct {
    verb: *const Verb,
    positionals: []const []const u8,
    flags: []const Given,

    pub const Given = struct { name: []const u8, value: []const u8 };

    pub fn positional(args: Args, name: []const u8) ?[]const u8 {
        for (args.verb.positionals, 0..) |declared, index| {
            if (std.mem.eql(u8, declared.name, name)) {
                return if (index < args.positionals.len) args.positionals[index] else null;
            }
        }
        std.debug.panic("'{s}' declares no argument '{s}'", .{ args.verb.name, name });
    }

    /// A positional the verb declares as required.
    pub fn required(args: Args, name: []const u8) []const u8 {
        return args.positional(name).?;
    }

    /// The value of a flag, or null when it was not given.
    pub fn flag(args: Args, name: []const u8) ?[]const u8 {
        const declared = spec.findFlag(args.verb.flags, name) orelse spec.findFlag(&spec.global_flags, name);
        if (declared == null) {
            std.debug.panic("'{s}' declares no flag '--{s}'", .{ args.verb.name, name });
        }
        for (args.flags) |given| {
            if (std.mem.eql(u8, given.name, name)) {
                return given.value;
            }
        }
        return null;
    }

    /// Every value of a repeatable flag, in the order given.
    pub fn all(args: Args, arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
        const declared = spec.findFlag(args.verb.flags, name);
        std.debug.assert(declared != null and declared.?.is_repeatable);
        var values: std.ArrayList([]const u8) = .empty;
        for (args.flags) |given| {
            if (std.mem.eql(u8, given.name, name)) {
                try values.append(arena, given.value);
            }
        }
        return values.items;
    }

    pub fn has(args: Args, name: []const u8) bool {
        return args.flag(name) != null;
    }
};

/// Reads `argv`, without the program's own name.
pub fn parse(arena: Allocator, nouns: []const Noun, argv: []const []const u8) Allocator.Error!Parsed {
    var parser: Parser = .{ .arena = arena, .nouns = nouns, .argv = argv };
    return parser.run() catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.Invalid => return .{ .invalid = .{ .message = parser.message, .topic = parser.topic } },
    };
}

const Parser = struct {
    arena: Allocator,
    nouns: []const Noun,
    argv: []const []const u8,
    index: usize = 0,
    topic: Topic = .root,
    positionals: std.ArrayList([]const u8) = .empty,
    flags: std.ArrayList(Args.Given) = .empty,
    /// The first word of a verb that is two, such as "token show".
    first_word: ?[]const u8 = null,
    message: []const u8 = "",

    const Error = Allocator.Error || error{Invalid};

    fn run(parser: *Parser) Error!Parsed {
        var flags_ended = false;
        while (parser.next()) |argument| {
            if (!flags_ended and std.mem.eql(u8, argument, "--")) {
                flags_ended = true;
            } else if (!flags_ended and std.mem.eql(u8, argument, "-h")) {
                return .{ .help = parser.topic };
            } else if (!flags_ended and std.mem.startsWith(u8, argument, "--")) {
                const name = try parser.takeFlag(argument["--".len..]);
                if (std.mem.eql(u8, name, "help")) {
                    return .{ .help = parser.topic };
                }
                if (std.mem.eql(u8, name, "version")) {
                    return .version;
                }
            } else if (!flags_ended and argument.len > 1 and argument[0] == '-') {
                return parser.fail("unknown flag '{s}'", .{argument});
            } else {
                try parser.takeWord(argument);
            }
        }
        return parser.finish();
    }

    fn next(parser: *Parser) ?[]const u8 {
        if (parser.index == parser.argv.len) {
            return null;
        }
        defer parser.index += 1;
        return parser.argv[parser.index];
    }

    fn takeFlag(parser: *Parser, text: []const u8) Error![]const u8 {
        const name, const inline_value = if (std.mem.cutScalar(u8, text, '=')) |parts| .{ parts[0], parts[1] } else .{ text, null };
        const verb_flags = switch (parser.topic) {
            .verb => |topic| topic.verb.flags,
            .root, .noun => &.{},
        };
        const flag = spec.findFlag(verb_flags, name) orelse spec.findFlag(&spec.global_flags, name) orelse {
            return parser.fail("unknown flag '--{s}'", .{name});
        };
        for (parser.flags.items) |given| {
            if (!flag.is_repeatable and std.mem.eql(u8, given.name, flag.name)) {
                return parser.fail("--{s} was given twice", .{name});
            }
        }
        const value = if (flag.value) |placeholder|
            inline_value orelse try parser.takeFlagValue(name, placeholder)
        else if (inline_value != null)
            return parser.fail("--{s} takes no value", .{name})
        else
            "";
        try parser.flags.append(parser.arena, .{ .name = flag.name, .value = value });
        return flag.name;
    }

    fn takeFlagValue(parser: *Parser, name: []const u8, placeholder: []const u8) Error![]const u8 {
        const value = parser.next() orelse return parser.fail("--{s} needs a value: --{s} {s}", .{ name, name, placeholder });
        // More likely a forgotten value than one that looks like a flag.
        if (std.mem.startsWith(u8, value, "--")) {
            return parser.fail("--{s} needs a value; if it is '{s}', write --{s}={s}", .{ name, value, name, value });
        }
        return value;
    }

    fn takeWord(parser: *Parser, word: []const u8) Error!void {
        switch (parser.topic) {
            .root => {
                const noun = spec.findNoun(parser.nouns, word) orelse return parser.fail("unknown command '{s}'", .{word});
                parser.topic = switch (noun.action) {
                    .verbs => .{ .noun = noun },
                    .command => |*verb| .{ .verb = .{ .noun = noun, .verb = verb } },
                };
            },
            .noun => |noun| {
                const name = if (parser.first_word) |first| try std.mem.join(parser.arena, " ", &.{ first, word }) else word;
                const verb = spec.findVerb(noun.action.verbs, name) orelse {
                    if (parser.first_word == null and startsVerb(noun.action.verbs, word)) {
                        parser.first_word = word;
                        return;
                    }
                    return parser.fail("unknown command '{s} {s}'", .{ noun.name, name });
                };
                parser.topic = .{ .verb = .{ .noun = noun, .verb = verb } };
            },
            .verb => |topic| {
                if (parser.positionals.items.len == topic.verb.positionals.len) {
                    // Not quoted: it may be a secret pasted in the wrong place.
                    return parser.fail("there are too many arguments", .{});
                }
                try parser.positionals.append(parser.arena, word);
            },
        }
    }

    fn startsVerb(verbs: []const Verb, word: []const u8) bool {
        for (verbs) |verb| {
            const first, _ = std.mem.cutScalar(u8, verb.name, ' ') orelse continue;
            if (std.mem.eql(u8, first, word)) {
                return true;
            }
        }
        return false;
    }

    fn finish(parser: *Parser) Error!Parsed {
        const topic = switch (parser.topic) {
            .root => {
                return if (parser.argv.len == 0) .{ .help = .root } else parser.fail("a command is missing", .{});
            },
            .noun => |noun| {
                if (parser.first_word) |first| {
                    return parser.fail("'{s} {s}' needs a command", .{ noun.name, first });
                }
                return parser.fail("'{s}' needs a command", .{noun.name});
            },
            .verb => |topic| topic,
        };
        const given = parser.positionals.items.len;
        if (given < topic.verb.positionals.len and topic.verb.positionals[given].is_required) {
            return parser.fail("<{s}> is missing", .{topic.verb.positionals[given].name});
        }
        return .{ .command = .{
            .noun = topic.noun,
            .args = .{ .verb = topic.verb, .positionals = parser.positionals.items, .flags = parser.flags.items },
        } };
    }

    fn fail(parser: *Parser, comptime format: []const u8, args: anytype) Error {
        parser.message = try std.fmt.allocPrint(parser.arena, format, args);
        return error.Invalid;
    }
};

const testing = std.testing;
const Invocation = @import("invocation.zig").Invocation;

fn unusedRun(_: *Invocation) spec.Error!void {
    unreachable;
}

const test_nouns = [_]Noun{
    .{ .name = "context", .summary = "", .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "", .run = unusedRun },
        .{
            .name = "add",
            .summary = "",
            .positionals = &.{ .{ .name = "name", .summary = "" }, .{ .name = "note", .summary = "", .is_required = false } },
            .flags = &.{ .{ .name = "label", .value = "<text>", .summary = "" }, .{ .name = "force", .summary = "" }, .{ .name = "tag", .value = "<tag>", .summary = "", .is_repeatable = true } },
            .run = unusedRun,
        },
        .{ .name = "tag show", .summary = "", .run = unusedRun },
    } } },
    .{ .name = "call", .summary = "", .action = .{ .command = .{
        .name = "call",
        .summary = "",
        .positionals = &.{.{ .name = "method", .summary = "" }},
        .run = unusedRun,
    } } },
};

test "parse finds the command and its arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line = [_][]const u8{ "--output", "json", "context", "add", "home", "--label=a=b", "--force", "--", "--note" };
    const args = (try parse(arena, &test_nouns, &line)).command.args;
    try testing.expectEqualStrings("add", args.verb.name);
    try testing.expectEqualStrings("home", args.required("name"));
    try testing.expectEqualStrings("--note", args.positional("note").?);
    try testing.expectEqualStrings("a=b", args.flag("label").?);
    try testing.expectEqualStrings("json", args.flag("output").?);
    try testing.expect(args.has("force"));
    try testing.expect(!args.has("verbose"));

    const two_words = (try parse(arena, &test_nouns, &.{ "context", "tag", "--verbose", "show" })).command.args;
    try testing.expectEqualStrings("tag show", two_words.verb.name);

    const call = (try parse(arena, &test_nouns, &.{ "call", "getEngineInfo" })).command;
    try testing.expectEqualStrings("call", call.noun.name);
    try testing.expectEqualStrings("getEngineInfo", call.args.required("method"));
}

test "a repeatable flag keeps every value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = (try parse(arena, &test_nouns, &.{ "context", "add", "home", "--tag", "a", "--label", "x", "--tag=b" })).command.args;
    const tags = try args.all(arena, "tag");
    try testing.expectEqual(2, tags.len);
    try testing.expectEqualStrings("a", tags[0]);
    try testing.expectEqualStrings("b", tags[1]);
}

test "parse opens help at the command reached" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect((try parse(arena, &test_nouns, &.{})).help == .root);
    try testing.expect((try parse(arena, &test_nouns, &.{"--help"})).help == .root);
    try testing.expectEqualStrings("context", (try parse(arena, &test_nouns, &.{ "context", "-h" })).help.noun.name);
    try testing.expectEqualStrings("add", (try parse(arena, &test_nouns, &.{ "context", "add", "--help" })).help.verb.verb.name);
    try testing.expect(try parse(arena, &test_nouns, &.{"--version"}) == .version);
}

test "parse refuses a wrong command line" {
    const cases = [_]struct { argv: []const []const u8, message: []const u8, topic: std.meta.Tag(Topic) }{
        .{ .argv = &.{"nope"}, .message = "unknown command 'nope'", .topic = .root },
        .{ .argv = &.{"--verbose"}, .message = "a command is missing", .topic = .root },
        .{ .argv = &.{"context"}, .message = "'context' needs a command", .topic = .noun },
        .{ .argv = &.{ "context", "nope" }, .message = "unknown command 'context nope'", .topic = .noun },
        .{ .argv = &.{ "--force", "context", "add" }, .message = "unknown flag '--force'", .topic = .root },
        .{ .argv = &.{ "context", "tag" }, .message = "'context tag' needs a command", .topic = .noun },
        .{ .argv = &.{ "context", "tag", "nope" }, .message = "unknown command 'context tag nope'", .topic = .noun },
        .{ .argv = &.{ "context", "list", "-x" }, .message = "unknown flag '-x'", .topic = .verb },
        .{ .argv = &.{ "context", "list", "wx3_secret" }, .message = "there are too many arguments", .topic = .verb },
        .{ .argv = &.{ "context", "add" }, .message = "<name> is missing", .topic = .verb },
        .{ .argv = &.{ "context", "add", "a", "--label" }, .message = "--label needs a value: --label <text>", .topic = .verb },
        .{
            .argv = &.{ "context", "add", "a", "--label", "--force" },
            .message = "--label needs a value; if it is '--force', write --label=--force",
            .topic = .verb,
        },
        .{ .argv = &.{ "context", "add", "a", "--force=yes" }, .message = "--force takes no value", .topic = .verb },
        .{ .argv = &.{ "context", "add", "a", "--force", "--force" }, .message = "--force was given twice", .topic = .verb },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        const problem = (try parse(arena_state.allocator(), &test_nouns, case.argv)).invalid;
        try testing.expectEqualStrings(case.message, problem.message);
        try testing.expectEqual(case.topic, std.meta.activeTag(problem.topic));
    }
}
