//! capnweb expressions to and from `std.json.Value`.
//!
//! capnweb is JSON with one twist: an array starting with a string is a tagged
//! value (`["date", 0]`), so a literal array is wrapped in a second array at
//! every depth (`[1,[2]]` travels as `[[1,[[2]]]]`).

const std = @import("std");
const date = @import("../date.zig");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

/// The depth at which capnweb itself refuses to serialize a value.
pub const max_depth = 64;

pub const EncodeError = std.Io.Writer.Error || error{TooDeep};

pub const DecodeError = Allocator.Error || error{
    /// An array that is neither a literal array nor a known tagged value.
    UnknownTag,
    /// A known tag with the wrong operands.
    MalformedTag,
    /// A live object (a session or a callback), which has no value to show.
    LiveObject,
    TooDeep,
};

pub fn encode(value: Value, json: *Stringify) EncodeError!void {
    return encodeAt(value, json, 0);
}

fn encodeAt(value: Value, json: *Stringify, depth: usize) EncodeError!void {
    if (depth >= max_depth) {
        return error.TooDeep;
    }
    switch (value) {
        .array => |array| {
            try json.beginArray();
            try json.beginArray();
            for (array.items) |item| {
                try encodeAt(item, json, depth + 1);
            }
            try json.endArray();
            try json.endArray();
        },
        .object => |object| {
            try json.beginObject();
            for (object.keys(), object.values()) |key, item| {
                try json.objectField(key);
                try encodeAt(item, json, depth + 1);
            }
            try json.endObject();
        },
        .float => |number| {
            if (std.math.isNan(number)) {
                try json.write(.{"nan"});
            } else if (std.math.isInf(number)) {
                try json.write(.{if (number > 0) "inf" else "-inf"});
            } else {
                try json.write(number);
            }
        },
        .null, .bool, .integer, .number_string, .string => try json.write(value),
    }
}

/// Decodes `expression` into plain JSON. Values JSON has no word for become
/// the nearest thing it has: undefined is null, a date is its ISO 8601 text, a
/// bigint its digits, bytes their padded base64, a non-finite number its
/// JavaScript name, and an error an object with `name` and `message`.
///
/// The result shares strings with `expression`; both live in `arena`.
pub fn decode(arena: Allocator, expression: Value) DecodeError!Value {
    return decodeAt(arena, expression, 0);
}

fn decodeAt(arena: Allocator, expression: Value, depth: usize) DecodeError!Value {
    if (depth >= max_depth) {
        return error.TooDeep;
    }
    switch (expression) {
        .object => |object| {
            var decoded: std.json.ObjectMap = .empty;
            try decoded.ensureTotalCapacity(arena, object.count());
            for (object.keys(), object.values()) |key, item| {
                decoded.putAssumeCapacityNoClobber(key, try decodeAt(arena, item, depth + 1));
            }
            return .{ .object = decoded };
        },
        .array => |array| {
            const items = array.items;
            if (items.len == 1 and items[0] == .array) {
                const elements = items[0].array.items;
                var decoded: std.json.Array = try .initCapacity(arena, elements.len);
                for (elements) |element| {
                    decoded.appendAssumeCapacity(try decodeAt(arena, element, depth + 1));
                }
                return .{ .array = decoded };
            }
            return decodeTagged(arena, items);
        },
        else => return expression,
    }
}

const Tag = enum { undefined, inf, @"-inf", nan, date, bigint, bytes, @"error", @"export", promise, import, pipeline };

fn decodeTagged(arena: Allocator, items: []const Value) DecodeError!Value {
    if (items.len == 0 or items[0] != .string) {
        return error.UnknownTag;
    }
    const tag = std.meta.stringToEnum(Tag, items[0].string) orelse return error.UnknownTag;
    const operands = items[1..];
    switch (tag) {
        .undefined => {
            try expectOperands(operands, 0);
            return .null;
        },
        .inf => {
            try expectOperands(operands, 0);
            return .{ .string = "Infinity" };
        },
        .@"-inf" => {
            try expectOperands(operands, 0);
            return .{ .string = "-Infinity" };
        },
        .nan => {
            try expectOperands(operands, 0);
            return .{ .string = "NaN" };
        },
        .date => {
            try expectOperands(operands, 1);
            return decodeDate(arena, operands[0]);
        },
        .bigint => {
            try expectOperands(operands, 1);
            const digits = try stringOperand(operands[0]);
            if (!isInteger(digits)) {
                return error.MalformedTag;
            }
            return .{ .string = digits };
        },
        .bytes => {
            try expectOperands(operands, 1);
            return .{ .string = try normalizeBase64(arena, try stringOperand(operands[0])) };
        },
        .@"error" => {
            const remote = try decodeError(items);
            var object: std.json.ObjectMap = .empty;
            try object.put(arena, "name", .{ .string = remote.name });
            try object.put(arena, "message", .{ .string = remote.message });
            return .{ .object = object };
        },
        .@"export", .promise, .import, .pipeline => return error.LiveObject,
    }
}

pub const RemoteError = struct {
    name: []const u8,
    message: []const u8,
    stack: ?[]const u8 = null,
};

/// Reads the `["error", name, message, stack?]` expression a reject carries.
pub fn decodeError(items: []const Value) error{ UnknownTag, MalformedTag }!RemoteError {
    if (items.len == 0 or items[0] != .string or !std.mem.eql(u8, items[0].string, "error")) {
        return error.UnknownTag;
    }
    if (items.len < 3 or items.len > 4) {
        return error.MalformedTag;
    }
    return .{
        .name = try stringOperand(items[1]),
        .message = try stringOperand(items[2]),
        // capnweb ignores a stack that is not text, so it is not a violation.
        .stack = if (items.len == 4 and items[3] == .string) items[3].string else null,
    };
}

fn expectOperands(operands: []const Value, count: usize) error{MalformedTag}!void {
    if (operands.len != count) {
        return error.MalformedTag;
    }
}

fn stringOperand(value: Value) error{MalformedTag}![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.MalformedTag,
    };
}

fn decodeDate(arena: Allocator, operand: Value) DecodeError!Value {
    const ms: i64 = switch (operand) {
        .integer => |integer| integer,
        .float => |float| std.math.lossyCast(i64, float),
        // An invalid JavaScript date has the time NaN, which JSON writes as null.
        .null => return .null,
        else => return error.MalformedTag,
    };
    const text = try date.formatIso(arena, ms) orelse return .{ .integer = ms };
    return .{ .string = text };
}

fn isInteger(text: []const u8) bool {
    const digits = std.mem.cutPrefix(u8, text, "-") orelse text;
    if (digits.len == 0) {
        return false;
    }
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) {
            return false;
        }
    }
    return true;
}

/// The server omits base64 padding; other capnweb peers send it.
fn normalizeBase64(arena: Allocator, text: []const u8) DecodeError![]const u8 {
    const codec = std.base64.standard_no_pad;
    const unpadded = std.mem.trimEnd(u8, text, "=");
    const size = codec.Decoder.calcSizeForSlice(unpadded) catch return error.MalformedTag;
    const bytes = try arena.alloc(u8, size);
    codec.Decoder.decode(bytes, unpadded) catch return error.MalformedTag;
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(size)), bytes);
}

const testing = std.testing;

fn encodeText(arena: Allocator, value: Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    try encode(value, &json);
    return out.written();
}

fn nestedArrays(arena: Allocator, depth: usize) !Value {
    var value: Value = .null;
    for (0..depth) |_| {
        var array: std.json.Array = .init(arena);
        try array.append(value);
        value = .{ .array = array };
    }
    return value;
}

test encode {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { json: []const u8, wire: []const u8 }{
        .{ .json = "null", .wire = "null" },
        .{ .json = "true", .wire = "true" },
        .{ .json = "-12", .wire = "-12" },
        .{ .json = "1.5", .wire = "1.5" },
        .{ .json = "123456789012345678901234567890", .wire = "123456789012345678901234567890" },
        .{ .json = "\"date\"", .wire = "\"date\"" },
        .{ .json = "[]", .wire = "[[]]" },
        .{ .json = "[1,2]", .wire = "[[1,2]]" },
        .{ .json = "[1,[2]]", .wire = "[[1,[[2]]]]" },
        .{ .json = "[\"date\",0]", .wire = "[[\"date\",0]]" },
        .{ .json = "{}", .wire = "{}" },
        .{ .json = "{\"a\":[1,{\"b\":[]}]}", .wire = "{\"a\":[[1,{\"b\":[[]]}]]}" },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(Value, arena, case.json, .{});
        try testing.expectEqualStrings(case.wire, try encodeText(arena, value));
    }

    try testing.expectEqualStrings("[\"nan\"]", try encodeText(arena, .{ .float = std.math.nan(f64) }));
    try testing.expectEqualStrings("[\"inf\"]", try encodeText(arena, .{ .float = std.math.inf(f64) }));
    try testing.expectEqualStrings("[\"-inf\"]", try encodeText(arena, .{ .float = -std.math.inf(f64) }));
}

test "encode and decode stop at the depth capnweb allows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deepest = try encodeText(arena, try nestedArrays(arena, max_depth - 1));
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, deepest, .{});
    _ = try decode(arena, parsed);

    try testing.expectError(error.TooDeep, encodeText(arena, try nestedArrays(arena, max_depth)));
    var wrapped: std.json.Array = .init(arena);
    try wrapped.append(parsed);
    var too_deep: std.json.Array = .init(arena);
    try too_deep.append(.{ .array = wrapped });
    try testing.expectError(error.TooDeep, decode(arena, .{ .array = too_deep }));
}

test decode {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Expected = union(enum) { json: []const u8, err: DecodeError };
    const cases = [_]struct { wire: []const u8, expected: Expected }{
        .{ .wire = "null", .expected = .{ .json = "null" } },
        .{ .wire = "\"undefined\"", .expected = .{ .json = "\"undefined\"" } },
        .{ .wire = "1.5", .expected = .{ .json = "1.5" } },
        .{ .wire = "[[]]", .expected = .{ .json = "[]" } },
        .{ .wire = "[[[[]]]]", .expected = .{ .json = "[[]]" } },
        .{ .wire = "[[1,[[2]]]]", .expected = .{ .json = "[1,[2]]" } },
        .{ .wire = "{\"list\":[[1,{\"u\":[\"undefined\"]}]]}", .expected = .{ .json = "{\"list\":[1,{\"u\":null}]}" } },
        .{ .wire = "[\"undefined\"]", .expected = .{ .json = "null" } },
        .{ .wire = "[\"inf\"]", .expected = .{ .json = "\"Infinity\"" } },
        .{ .wire = "[\"-inf\"]", .expected = .{ .json = "\"-Infinity\"" } },
        .{ .wire = "[\"nan\"]", .expected = .{ .json = "\"NaN\"" } },
        .{ .wire = "[\"date\",1500]", .expected = .{ .json = "\"1970-01-01T00:00:01.500Z\"" } },
        .{ .wire = "[\"date\",1500.5]", .expected = .{ .json = "\"1970-01-01T00:00:01.500Z\"" } },
        .{ .wire = "[\"date\",-1]", .expected = .{ .json = "-1" } },
        .{ .wire = "[\"date\",null]", .expected = .{ .json = "null" } },
        .{ .wire = "[\"bigint\",\"-7\"]", .expected = .{ .json = "\"-7\"" } },
        .{ .wire = "[\"bytes\",\"aGk\"]", .expected = .{ .json = "\"aGk=\"" } },
        .{ .wire = "[\"bytes\",\"aGk=\"]", .expected = .{ .json = "\"aGk=\"" } },
        .{ .wire = "[\"bytes\",\"\"]", .expected = .{ .json = "\"\"" } },
        .{ .wire = "[\"error\",\"TypeError\",\"no\"]", .expected = .{ .json = "{\"name\":\"TypeError\",\"message\":\"no\"}" } },
        .{ .wire = "[\"error\",\"E\",\"no\",\"at x\"]", .expected = .{ .json = "{\"name\":\"E\",\"message\":\"no\"}" } },
        .{ .wire = "[]", .expected = .{ .err = error.UnknownTag } },
        .{ .wire = "[1]", .expected = .{ .err = error.UnknownTag } },
        .{ .wire = "[[1],2]", .expected = .{ .err = error.UnknownTag } },
        .{ .wire = "[\"regexp\",\"a\"]", .expected = .{ .err = error.UnknownTag } },
        .{ .wire = "{\"a\":[[[\"what\"]]]}", .expected = .{ .err = error.UnknownTag } },
        .{ .wire = "[\"undefined\",1]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"date\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"date\",\"today\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"bigint\",7]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"bigint\",\"-\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"bigint\",\"7x\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"bytes\",\"a\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"bytes\",\"a!!!\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"error\",\"E\"]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"error\",\"E\",1]", .expected = .{ .err = error.MalformedTag } },
        .{ .wire = "[\"export\",-1]", .expected = .{ .err = error.LiveObject } },
        .{ .wire = "[\"promise\",-1]", .expected = .{ .err = error.LiveObject } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.wire});
        const expression = try std.json.parseFromSliceLeaky(Value, arena, case.wire, .{});
        switch (case.expected) {
            .json => |json| {
                const decoded = try decode(arena, expression);
                try testing.expectEqualStrings(json, try Stringify.valueAlloc(arena, decoded, .{}));
            },
            .err => |err| try testing.expectError(err, decode(arena, expression)),
        }
    }
}
