//! The flags that say what a new API key may do.

const std = @import("std");
const scopes = @import("../rpc/scopes.zig");
const spec = @import("spec.zig");
const Invocation = @import("invocation.zig").Invocation;

/// Declared by every verb that calls `choose`.
pub const flags = [_]spec.Flag{
    .{ .name = "scope", .value = "<scope>", .summary = "Allow this; repeat it for more. See 'woofx3 keys scopes'", .is_repeatable = true },
    .{ .name = "read-only", .summary = "Allow reading everything and changing nothing (the default)" },
    .{ .name = "all-scopes", .summary = "Allow everything" },
};

pub fn isGiven(ctx: *Invocation) bool {
    for (flags) |flag| {
        if (ctx.args.has(flag.name)) {
            return true;
        }
    }
    return false;
}

/// The names of the chosen scopes.
pub fn choose(ctx: *Invocation) spec.Error![]const []const u8 {
    const chosen = try ctx.args.all(ctx.arena, "scope");
    const wants_all = ctx.args.has("all-scopes");
    if (@as(u2, @intFromBool(chosen.len > 0)) + @intFromBool(wants_all) + @intFromBool(ctx.args.has("read-only")) > 1) {
        return ctx.failUsage("choose only one of --scope, --read-only and --all-scopes", .{});
    }
    for (chosen) |name| {
        if (!scopes.isKnown(name)) {
            return ctx.failUsage("there is no scope '{s}'; see 'woofx3 keys scopes'", .{name});
        }
    }
    if (chosen.len > 0) {
        return chosen;
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (scopes.all) |scope| {
        if (wants_all or scope.isReadOnly()) {
            try names.append(ctx.arena, scope.name);
        }
    }
    return names.items;
}
