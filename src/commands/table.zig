//! Every command of the tool. A new noun is a file beside this one and a line
//! here; parsing, dispatch and help follow from its declaration.

const std = @import("std");
const Noun = @import("../cli/spec.zig").Noun;

pub const nouns = [_]Noun{
    @import("auth.zig").noun,
    @import("context.zig").noun,
    @import("engine.zig").noun,
    @import("keys.zig").noun,
    @import("pairing.zig").noun,
    @import("modules.zig").noun,
    @import("workflows.zig").noun,
    @import("stream.zig").noun,
    @import("alerts.zig").noun,
    @import("chat.zig").noun,
    @import("config.zig").noun,
    @import("logs.zig").noun,
    @import("tui.zig").noun,
    @import("call.zig").noun,
};

test "every scope a command names exists" {
    const scopes = @import("../rpc/scopes.zig");
    for (nouns) |noun| {
        const verbs = switch (noun.action) {
            .verbs => |verbs| verbs,
            .command => |*verb| verb[0..1],
        };
        for (verbs) |verb| {
            for (verb.scopes) |scope| {
                try std.testing.expect(scopes.isKnown(scope));
            }
        }
    }
}
