//! What a command is. Parsing, dispatch and help all read these declarations,
//! so a command is described once.

const std = @import("std");
const Invocation = @import("invocation.zig").Invocation;

pub const Flag = struct {
    /// Without the leading dashes.
    name: []const u8,
    /// How help names the flag's value, such as "<url>". Null for a switch.
    value: ?[]const u8 = null,
    summary: []const u8,
    /// May be given more than once; read it with `Args.all`.
    is_repeatable: bool = false,
};

pub const Positional = struct {
    name: []const u8,
    summary: []const u8,
    is_required: bool = true,
};

pub const Verb = struct {
    name: []const u8,
    summary: []const u8,
    positionals: []const Positional = &.{},
    flags: []const Flag = &.{},
    /// The scopes an API key needs for every engine call the verb makes.
    scopes: []const []const u8 = &.{},
    /// Prints no result for `--output` to shape, so help leaves that option out.
    has_no_output: bool = false,
    run: *const fn (ctx: *Invocation) Error!void,
};

pub const Noun = struct {
    name: []const u8,
    summary: []const u8,
    action: Action,

    pub const Action = union(enum) {
        /// `woofx3 <noun> <verb>`
        verbs: []const Verb,
        /// `woofx3 <noun>`, for a noun that is a command by itself. Its verb's
        /// name is the noun's.
        command: Verb,
    };
};

pub const Error = error{
    /// The command failed and has said why.
    Failed,
    /// The command line was wrong and the reason has been given.
    Usage,
    /// The person stopped the command, which has tidied up.
    Interrupted,
    OutOfMemory,
    /// Standard output or standard error went away.
    WriteFailed,
};

/// For a verb that lists; `Invocation.limit` reads it.
pub const limit_flag: Flag = .{ .name = "limit", .value = "<n>", .summary = "Show at most this many" };

/// Accepted by every command, before or after its name.
pub const global_flags = [_]Flag{
    .{ .name = "context", .value = "<name>", .summary = "Use this saved engine instead of the current one" },
    .{ .name = "engine-url", .value = "<url>", .summary = "Use the engine at this address" },
    .{ .name = "output", .value = "<format>", .summary = "Print results as 'table' (the default) or 'json'" },
    .{ .name = "verbose", .summary = "Show more detail when something fails" },
    .{ .name = "help", .summary = "Show help for a command" },
    .{ .name = "version", .summary = "Show the version of this tool" },
};

pub fn findNoun(nouns: []const Noun, name: []const u8) ?*const Noun {
    return find(Noun, nouns, name);
}

pub fn findVerb(verbs: []const Verb, name: []const u8) ?*const Verb {
    return find(Verb, verbs, name);
}

pub fn findFlag(flags: []const Flag, name: []const u8) ?*const Flag {
    return find(Flag, flags, name);
}

fn find(comptime T: type, items: []const T, name: []const u8) ?*const T {
    for (items) |*item| {
        if (std.mem.eql(u8, item.name, name)) {
            return item;
        }
    }
    return null;
}

/// Panics on a table that would make a command unreachable or ambiguous.
pub fn check(nouns: []const Noun) void {
    checkUnique(Noun, nouns);
    checkUnique(Flag, &global_flags);
    for (nouns) |noun| {
        switch (noun.action) {
            .verbs => |verbs| {
                std.debug.assert(verbs.len > 0);
                checkUnique(Verb, verbs);
                for (verbs) |verb| {
                    checkVerb(verb);
                }
            },
            .command => |verb| {
                std.debug.assert(std.mem.eql(u8, verb.name, noun.name));
                checkVerb(verb);
            },
        }
    }
}

fn checkVerb(verb: Verb) void {
    checkUnique(Flag, verb.flags);
    checkUnique(Positional, verb.positionals);
    for (verb.flags) |flag| {
        std.debug.assert(findFlag(&global_flags, flag.name) == null);
    }
    var is_optional = false;
    for (verb.positionals) |positional| {
        std.debug.assert(!(is_optional and positional.is_required)); // could never be told apart
        is_optional = !positional.is_required;
    }
}

fn checkUnique(comptime T: type, items: []const T) void {
    for (items, 0..) |item, index| {
        std.debug.assert(item.name.len > 0);
        std.debug.assert(find(T, items[0..index], item.name) == null);
    }
}
