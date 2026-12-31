//! A transport that answers from a script and keeps what was sent.

const std = @import("std");
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Transport = @import("../rpc/transport.zig").Transport;
const Allocator = std.mem.Allocator;

pub const FakeTransport = struct {
    arena: Allocator,
    replies: []const Transport.Reply,
    requests: std.ArrayList([]const u8) = .empty,
    urls: std.ArrayList([]const u8) = .empty,

    pub fn init(arena: Allocator, replies: []const Transport.Reply) FakeTransport {
        return .{ .arena = arena, .replies = replies };
    }

    pub fn transport(fake: *FakeTransport) Transport {
        return .{ .context = fake, .exchangeFn = exchange };
    }

    fn exchange(context: *anyopaque, _: Allocator, url: EngineUrl, messages: []const u8, _: ?std.Io.Duration) Allocator.Error!Transport.Reply {
        const fake: *FakeTransport = @ptrCast(@alignCast(context));
        const index = fake.requests.items.len;
        if (index >= fake.replies.len) {
            std.debug.panic("the test scripted {d} replies but the code sent: {s}", .{ fake.replies.len, messages });
        }
        try fake.requests.append(fake.arena, try fake.arena.dupe(u8, messages));
        try fake.urls.append(fake.arena, try fake.arena.dupe(u8, url.text));
        return fake.replies[index];
    }
};
