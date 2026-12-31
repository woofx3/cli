//! capnweb's HTTP batch transport: one POST carries the messages, its response
//! carries the answers, and the session ends there.

const std = @import("std");
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Transport = @import("transport.zig").Transport;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reply = Transport.Reply;

pub const HttpTransport = struct {
    io: Io,
    http: std.http.Client,
    options: Options,

    pub const Options = struct {
        user_agent: []const u8,
        /// Covers the whole exchange: name lookup, connecting, TLS, waiting and reading.
        /// Used when a call sets no limit of its own.
        timeout: Io.Duration = .fromSeconds(60),
        max_response_bytes: usize = 64 * 1024 * 1024,
    };

    /// `gpa` must be thread-safe: the request runs on its own unit of concurrency.
    pub fn init(gpa: Allocator, io: Io, options: Options) HttpTransport {
        return .{ .io = io, .http = .{ .allocator = gpa, .io = io }, .options = options };
    }

    pub fn deinit(self: *HttpTransport) void {
        self.http.deinit();
    }

    pub fn transport(self: *HttpTransport) Transport {
        return .{ .context = self, .exchangeFn = exchange };
    }

    fn exchange(context: *anyopaque, arena: Allocator, url: EngineUrl, messages: []const u8, timeout: ?Io.Duration) Allocator.Error!Reply {
        const self: *HttpTransport = @ptrCast(@alignCast(context));
        const io = self.io;
        const endpoint = try url.endpoint(arena);

        // std.http.Client has no deadline of its own, so the request runs
        // beside this wait and is canceled when time is up.
        var finished: Io.Event = .unset;
        const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = timeout orelse self.options.timeout, .clock = .awake }) };
        var request = io.concurrent(send, .{ self, arena, endpoint, messages, &finished }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return networkFailure("the system has no resources left for a connection"),
        };
        finished.waitTimeout(io, deadline) catch |err| {
            _ = try request.cancel(io);
            switch (err) {
                error.Timeout => return .{ .failure = .timeout },
                error.Canceled => {
                    // Keeps the caller's own cancelation in force past this call.
                    io.recancel();
                    return networkFailure("the call was canceled");
                },
            }
        };
        return request.await(io);
    }

    fn send(self: *HttpTransport, arena: Allocator, endpoint: []const u8, messages: []const u8, finished: *Io.Event) Allocator.Error!Reply {
        defer finished.set(self.io);
        return self.post(arena, endpoint, messages) catch |err| switch (err) {
            error.OutOfMemory => |oom| oom,
            error.StreamTooLong => .{ .failure = .{ .protocol = "it is larger than this tool accepts" } },
            error.UnknownHostName, error.NoAddressReturned => networkFailure("the host name does not resolve"),
            error.ConnectionRefused => networkFailure("connection refused; is the engine running?"),
            error.TlsInitializationFailed => networkFailure("the secure connection failed; check the certificate and the URL"),
            error.CertificateBundleLoadFailure => networkFailure("no system certificates were found"),
            error.ReadFailed, error.WriteFailed, error.HttpConnectionClosing => networkFailure("the connection was cut off"),
            else => networkFailure(@errorName(err)),
        };
    }

    fn post(self: *HttpTransport, arena: Allocator, endpoint: []const u8, messages: []const u8) !Reply {
        // The engine answers an unknown Origin with 403, so none is sent. A
        // redirect is reported, not followed: it would carry the credential to
        // an address nobody chose.
        var request = try self.http.request(.POST, try .parse(endpoint), .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .user_agent = .{ .override = self.options.user_agent },
                .content_type = .{ .override = "text/plain;charset=UTF-8" },
            },
        });
        defer request.deinit();

        request.transfer_encoding = .{ .content_length = messages.len };
        var body = try request.sendBodyUnflushed(&.{});
        try body.writer.writeAll(messages);
        try body.end();
        try request.connection.?.flush();

        var response = try request.receiveHead(&.{});
        const status = response.head.status;
        var transfer_buffer: [transfer_buffer_len]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const decompress_buffer = try arena.alloc(u8, response.head.content_encoding.minBufferCapacity());
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
        const text = try reader.allocRemaining(arena, .limited(self.options.max_response_bytes));
        return interpret(arena, status, text);
    }

    const transfer_buffer_len = 4096;
};

fn networkFailure(detail: []const u8) Reply {
    return .{ .failure = .{ .network = detail } };
}

fn interpret(arena: Allocator, status: std.http.Status, text: []const u8) Allocator.Error!Reply {
    return switch (status) {
        .ok => .{ .messages = text },
        .forbidden, .misdirected_request => .{ .failure = .{ .host_refused = @backingInt(status) } },
        .not_found => .{ .failure = .{ .protocol = "HTTP 404; no engine answers at this URL" } },
        .internal_server_error => .{ .failure = .{ .protocol = try violation(arena, text) } },
        else => .{ .failure = .{ .protocol = try std.fmt.allocPrint(arena, "HTTP {d}{s}", .{
            @backingInt(status),
            if (status.class() == .redirect) "; the engine URL redirects, use the address it leads to" else "",
        }) } },
    };
}

/// The engine explains a protocol violation as `{"error":"..."}`.
fn violation(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const Body = struct { @"error": []const u8 };
    const body = std.json.parseFromSliceLeaky(Body, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return "HTTP 500",
    };
    return std.fmt.allocPrint(arena, "HTTP 500: {s}", .{body.@"error"});
}

const testing = std.testing;

test interpret {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const cases = [_]struct { status: std.http.Status, body: []const u8 = "", expected: Reply }{
        .{ .status = .ok, .body = "[]", .expected = .{ .messages = "[]" } },
        .{ .status = .forbidden, .body = "no", .expected = .{ .failure = .{ .host_refused = 403 } } },
        .{ .status = .misdirected_request, .expected = .{ .failure = .{ .host_refused = 421 } } },
        .{ .status = .not_found, .expected = .{ .failure = .{ .protocol = "HTTP 404; no engine answers at this URL" } } },
        .{ .status = .bad_gateway, .expected = .{ .failure = .{ .protocol = "HTTP 502" } } },
        .{
            .status = .moved_permanently,
            .expected = .{ .failure = .{ .protocol = "HTTP 301; the engine URL redirects, use the address it leads to" } },
        },
        .{
            .status = .internal_server_error,
            .body = "{\"error\":\"no such entry\"}",
            .expected = .{ .failure = .{ .protocol = "HTTP 500: no such entry" } },
        },
        .{ .status = .internal_server_error, .body = "oops", .expected = .{ .failure = .{ .protocol = "HTTP 500" } } },
    };
    for (cases) |case| {
        try testing.expectEqualDeep(case.expected, try interpret(arena_state.allocator(), case.status, case.body));
    }
}

/// Accepts one connection, answers it with `response` once the request's head
/// has arrived, and returns that head. Never answers when `response` is null.
fn serveOnce(server: *Io.net.Server, response: ?[]const u8, release: *Io.Event, head_buffer: []u8) ![]const u8 {
    const io = testing.io;
    const stream = try server.accept(io);
    defer stream.close(io);
    var reader = stream.reader(io, head_buffer);
    while (std.mem.find(u8, reader.interface.buffered(), "\r\n\r\n") == null) {
        try reader.interface.fillMore();
    }
    const head = reader.interface.buffered();
    var writer = stream.writer(io, &.{});
    if (response) |bytes| {
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }
    // Closing with unread input would reset the connection under the client.
    try release.wait(io);
    return head;
}

fn exchangeWith(arena: Allocator, response: ?[]const u8, options: HttpTransport.Options, timeout: ?Io.Duration, head_buffer: []u8) !struct { Reply, []const u8 } {
    const io = testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url_text = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});

    var release: Io.Event = .unset;
    var served = try io.concurrent(serveOnce, .{ &server, response, &release, head_buffer });
    var http: HttpTransport = .init(testing.allocator, io, options);
    defer http.deinit();
    const reply = try http.transport().exchange(arena, try .parse(url_text), "[\"pull\",1]", timeout);
    release.set(io);
    return .{ reply, try served.await(io) };
}

test "a batch is posted to /api without an Origin header" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    var head_buffer: [4096]u8 = undefined;
    const response = "HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n[\"resolve\",1,2]";
    const reply, const head = try exchangeWith(arena_state.allocator(), response, .{ .user_agent = "test/1" }, null, &head_buffer);

    try testing.expectEqualStrings("[\"resolve\",1,2]", reply.messages);
    try testing.expectStringStartsWith(head, "POST /api HTTP/1.1\r\n");
    try testing.expect(std.ascii.findIgnoreCase(head, "\r\norigin:") == null);
    try testing.expect(std.ascii.findIgnoreCase(head, "\r\nuser-agent: test/1\r\n") != null);
    try testing.expect(std.ascii.findIgnoreCase(head, "\r\nhost: 127.0.0.1:") != null);
}

test "an engine that never answers is a timeout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const short: Io.Duration = .fromMilliseconds(100);
    const cases = [_]struct { options: HttpTransport.Options, timeout: ?Io.Duration }{
        .{ .options = .{ .user_agent = "test/1", .timeout = short }, .timeout = null },
        .{ .options = .{ .user_agent = "test/1" }, .timeout = short },
    };
    for (cases) |case| {
        var head_buffer: [4096]u8 = undefined;
        const reply, _ = try exchangeWith(arena_state.allocator(), null, case.options, case.timeout, &head_buffer);
        try testing.expectEqualDeep(Reply{ .failure = .timeout }, reply);
    }
}

test "a response over the size limit is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    var head_buffer: [4096]u8 = undefined;
    const response = "HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n[\"resolve\",1,2]";
    const options: HttpTransport.Options = .{ .user_agent = "test/1", .max_response_bytes = 8 };
    const reply, _ = try exchangeWith(arena_state.allocator(), response, options, null, &head_buffer);
    try testing.expect(reply.failure == .protocol);
}

test "nothing listening is a network failure" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    const url_text = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    server.deinit(io);

    var http: HttpTransport = .init(testing.allocator, io, .{ .user_agent = "test/1" });
    defer http.deinit();
    const reply = try http.transport().exchange(arena, try .parse(url_text), "[\"pull\",1]", null);
    try testing.expect(reply.failure == .network);
}
