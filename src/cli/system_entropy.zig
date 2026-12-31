//! The operating system's random source, for the secrets the tool makes.

const std = @import("std");
const Entropy = @import("invocation.zig").Entropy;

pub const SystemEntropy = struct {
    io: std.Io,

    pub fn entropy(self: *SystemEntropy) Entropy {
        return .{ .context = self, .fillFn = fill };
    }

    fn fill(context: *anyopaque, buffer: []u8) error{Unavailable}!void {
        const self: *SystemEntropy = @ptrCast(@alignCast(context));
        self.io.randomSecure(buffer) catch return error.Unavailable;
    }
};
