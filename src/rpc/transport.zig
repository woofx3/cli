//! How a batch of capnweb messages reaches an engine and its reply comes back.

const std = @import("std");
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Failure = @import("failure.zig").Failure;
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;

pub const Transport = struct {
    context: *anyopaque,
    exchangeFn: *const fn (context: *anyopaque, arena: Allocator, url: EngineUrl, messages: []const u8, timeout: ?Duration) Allocator.Error!Reply,

    pub const Reply = union(enum) {
        /// The peer's messages, one per line, allocated in the caller's arena.
        messages: []const u8,
        failure: Failure,
    };

    /// Sends `messages` (one per line, no trailing newline) to the engine at
    /// `url` and waits for its reply, no longer than `timeout`. Null leaves the
    /// limit to the transport.
    pub fn exchange(transport: Transport, arena: Allocator, url: EngineUrl, messages: []const u8, timeout: ?Duration) Allocator.Error!Reply {
        std.debug.assert(messages.len > 0);
        std.debug.assert(messages[messages.len - 1] != '\n'); // the engine answers a blank line with HTTP 500
        return transport.exchangeFn(transport.context, arena, url, messages, timeout);
    }
};
