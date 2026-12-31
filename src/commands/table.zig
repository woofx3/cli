//! Every command of the tool. A new noun is a file beside this one and a line
//! here; parsing, dispatch and help follow from its declaration.

const Noun = @import("../cli/spec.zig").Noun;

pub const nouns = [_]Noun{
    @import("auth.zig").noun,
    @import("context.zig").noun,
    @import("engine.zig").noun,
    @import("tui.zig").noun,
    @import("call.zig").noun,
};
