//! One engine call per round trip: authenticate and the method go out in the
//! same batch, the method pipelined on a session the client never sees.

const std = @import("std");
const wire = @import("wire.zig");
const Credential = @import("../config/credential.zig").Credential;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Failure = @import("failure.zig").Failure;
const Transport = @import("transport.zig").Transport;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

pub const Result = union(enum) {
    ok: Value,
    failure: Failure,
};

pub const Client = struct {
    transport: Transport,
    url: EngineUrl,
    /// For each call; null for the transport's own limit.
    timeout: ?std.Io.Duration = null,

    /// Calls a method of the engine's API with a session for `credential`.
    pub fn callSession(client: Client, arena: Allocator, credential: Credential, method: []const u8, args: []const Value) Allocator.Error!Result {
        return client.call(arena, credential, method, args);
    }

    /// Calls a method of the gateway, which needs no credential.
    pub fn callGateway(client: Client, arena: Allocator, method: []const u8, args: []const Value) Allocator.Error!Result {
        return client.call(arena, null, method, args);
    }

    fn call(client: Client, arena: Allocator, credential: ?Credential, method: []const u8, args: []const Value) Allocator.Error!Result {
        var out: std.Io.Writer.Allocating = .init(arena);
        const pulled_id = writeBatch(&out.writer, credential, method, args) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.TooDeep => return .{ .failure = .{ .protocol = "the arguments are nested too deeply to send" } },
        };
        return switch (try client.transport.exchange(arena, client.url, out.written(), client.timeout)) {
            .messages => |messages| readReply(arena, messages, pulled_id),
            .failure => |failure| .{ .failure = failure },
        };
    }
};

/// Id 0 is the gateway. The engine numbers pushes from 1 in arrival order and
/// puts no id on the wire, so the ids here are a count of what was pushed.
const gateway_id = 0;

fn writeBatch(writer: *std.Io.Writer, credential: ?Credential, method: []const u8, args: []const Value) wire.EncodeError!u32 {
    var target_id: u32 = gateway_id;
    if (credential) |known| {
        try writePush(writer, target_id, "authenticate", &.{
            .{ .string = known.client_id },
            .{ .string = known.client_secret },
        });
        try writer.writeByte('\n');
        target_id += 1;
    }
    try writePush(writer, target_id, method, args);
    const pulled_id = target_id + 1;
    try writer.print("\n[\"pull\",{d}]", .{pulled_id});
    return pulled_id;
}

fn writePush(writer: *std.Io.Writer, target_id: u32, method: []const u8, args: []const Value) wire.EncodeError!void {
    var json: Stringify = .{ .writer = writer };
    try json.beginArray();
    try json.write("push");
    try json.beginArray();
    try json.write("pipeline");
    try json.write(target_id);
    try json.write(.{method});
    // The argument list is the one array capnweb does not wrap.
    try json.beginArray();
    for (args) |arg| {
        try wire.encode(arg, &json);
    }
    try json.endArray();
    try json.endArray();
    try json.endArray();
}

const Message = enum { resolve, reject, abort };

/// Finds the answer to `pulled_id`. The engine answers in completion order.
fn readReply(arena: Allocator, messages: []const u8, pulled_id: u32) Allocator.Error!Result {
    var lines = std.mem.splitScalar(u8, messages, '\n');
    while (lines.next()) |line| {
        const parsed = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            else => return protocolFailure("it is not an engine's answer (invalid JSON)"),
        };
        if (parsed != .array) {
            return protocolFailure("a message is not a list");
        }
        const items = parsed.array.items;
        if (items.len < 2 or items[0] != .string) {
            return protocolFailure("a message has no type");
        }
        const kind = std.meta.stringToEnum(Message, items[0].string) orelse continue;
        switch (kind) {
            .abort => return rejection(items[1]),
            .resolve, .reject => {
                if (items.len != 3 or items[1] != .integer) {
                    return protocolFailure("a result is malformed");
                }
                if (items[1].integer != pulled_id) {
                    continue;
                }
                return if (kind == .resolve) resolution(arena, items[2]) else rejection(items[2]);
            },
        }
    }
    return protocolFailure("it holds no answer to the call");
}

fn resolution(arena: Allocator, expression: Value) Allocator.Error!Result {
    const value = wire.decode(arena, expression) catch |err| return switch (err) {
        error.OutOfMemory => |oom| oom,
        error.LiveObject => protocolFailure("the method returns a live object, which cannot be shown"),
        error.UnknownTag => protocolFailure("a value has a type this version does not know"),
        error.MalformedTag => protocolFailure("a value is malformed"),
        error.TooDeep => protocolFailure("a value is nested too deeply"),
    };
    return .{ .ok = value };
}

fn rejection(expression: Value) Result {
    if (expression != .array) {
        return protocolFailure("the call failed without a readable error");
    }
    const remote = wire.decodeError(expression.array.items) catch {
        return protocolFailure("the call failed without a readable error");
    };
    return .{ .failure = .fromRemote(remote) };
}

fn protocolFailure(detail: []const u8) Result {
    return .{ .failure = .{ .protocol = detail } };
}

const testing = std.testing;
const FakeTransport = @import("../testing/fake_transport.zig").FakeTransport;
const test_url: EngineUrl = .{ .text = "http://127.0.0.1:5050", .is_exposed = false };
const test_credential: Credential = .{ .client_id = "id", .client_secret = "se\"cret" };

test "a session call authenticates and pipelines in one batch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeTransport = .init(arena, &.{.{ .messages = "[\"resolve\",2,{\"list\":[[1,[[2]]]]}]" }});
    const client: Client = .{ .transport = fake.transport(), .url = test_url };
    const args = try std.json.parseFromSliceLeaky([]const Value, arena, "[[\"a\",\"b\"],{\"c\":[]}]", .{});
    const result = try client.callSession(arena, test_credential, "echo", args);

    try testing.expectEqualStrings(
        \\["push",["pipeline",0,["authenticate"],["id","se\"cret"]]]
        \\["push",["pipeline",1,["echo"],[[["a","b"]],{"c":[[]]}]]]
        \\["pull",2]
    , fake.requests.items[0]);
    try testing.expectEqualStrings("{\"list\":[1,[2]]}", try Stringify.valueAlloc(arena, result.ok, .{}));
}

test "a gateway call sends no credential" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeTransport = .init(arena, &.{.{ .messages = "[\"resolve\",1,{\"status\":\"ok\"}]" }});
    const client: Client = .{ .transport = fake.transport(), .url = test_url };
    const result = try client.callGateway(arena, "ping", &.{});

    try testing.expectEqualStrings(
        \\["push",["pipeline",0,["ping"],[]]]
        \\["pull",1]
    , fake.requests.items[0]);
    try testing.expectEqualStrings("ok", result.ok.object.get("status").?.string);
}

test "arguments nested too deeply are refused before sending" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeTransport = .init(arena, &.{});
    const client: Client = .{ .transport = fake.transport(), .url = test_url };
    const open: [65]u8 = @splat('[');
    const close: [65]u8 = @splat(']');
    const deep = try std.json.parseFromSliceLeaky(Value, arena, &(open ++ close), .{});
    const result = try client.callGateway(arena, "echo", &.{deep});
    try testing.expect(result.failure == .protocol);
    try testing.expectEqual(0, fake.requests.items.len);
}

test readReply {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { reply: []const u8, expected: Result }{
        .{ .reply = "[\"resolve\",2,7]", .expected = .{ .ok = .{ .integer = 7 } } },
        .{ .reply = "[\"resolve\",1,6]\n[\"resolve\",2,7]", .expected = .{ .ok = .{ .integer = 7 } } },
        .{ .reply = "[\"release\",1,1]\n[\"resolve\",2,7]", .expected = .{ .ok = .{ .integer = 7 } } },
        .{ .reply = "[\"resolve\",2,[\"undefined\"]]", .expected = .{ .ok = .null } },
        .{
            .reply = "[\"reject\",2,[\"error\",\"Error\",\"AuthenticationRefused: Invalid client credentials\"]]",
            .expected = .{ .failure = .{ .authentication_refused = "Invalid client credentials" } },
        },
        .{
            .reply = "[\"reject\",2,[\"error\",\"Error\",\"boom\",\"at x\"]]",
            .expected = .{ .failure = .{ .remote = .{ .name = "Error", .message = "boom", .stack = "at x" } } },
        },
        .{
            .reply = "[\"abort\",[\"error\",\"Error\",\"dead\"]]",
            .expected = .{ .failure = .{ .remote = .{ .name = "Error", .message = "dead" } } },
        },
        .{ .reply = "", .expected = protocolFailure("it is not an engine's answer (invalid JSON)") },
        .{ .reply = "<html>", .expected = protocolFailure("it is not an engine's answer (invalid JSON)") },
        .{ .reply = "{}", .expected = protocolFailure("a message is not a list") },
        .{ .reply = "[1,2]", .expected = protocolFailure("a message has no type") },
        .{ .reply = "[\"resolve\",2]", .expected = protocolFailure("a result is malformed") },
        .{ .reply = "[\"resolve\",1,7]", .expected = protocolFailure("it holds no answer to the call") },
        .{ .reply = "[\"reject\",2,\"no\"]", .expected = protocolFailure("the call failed without a readable error") },
        .{ .reply = "[\"resolve\",2,[\"what\"]]", .expected = protocolFailure("a value has a type this version does not know") },
        .{
            .reply = "[\"resolve\",2,[\"export\",-1]]",
            .expected = protocolFailure("the method returns a live object, which cannot be shown"),
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.reply});
        try testing.expectEqualDeep(case.expected, try readReply(arena, case.reply, 2));
    }
}

test "a transport failure is the call's failure" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeTransport = .init(arena, &.{.{ .failure = .timeout }});
    const client: Client = .{ .transport = fake.transport(), .url = test_url };
    const result = try client.callSession(arena, test_credential, "getEngineInfo", &.{});
    try testing.expectEqualDeep(Result{ .failure = .timeout }, result);
}
