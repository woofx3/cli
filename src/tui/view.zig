//! What a tab shows and what can be done in it, as data. Fetching, the model and
//! the renderer all read these declarations, so a view is described once.

const std = @import("std");
const Failure = @import("../rpc/failure.zig").Failure;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;

pub const View = struct {
    title: []const u8,
    /// Shown one below the other, each from its own engine call.
    parts: []const Part,
    actions: []const Action = &.{},
};

pub const Part = struct {
    title: []const u8,
    method: []const u8,
    /// The method's arguments as a JSON list.
    args: []const u8 = "[]",
    read: *const fn (arena: Allocator, result: Value) ReadError!Table,
    /// Said when the engine is too old to have the method; null for a general remark.
    unsupported: ?[]const u8 = null,
};

pub const ReadError = Allocator.Error || error{
    /// The result does not have the shape the engine's contract gives it.
    UnexpectedShape,
};

pub const Table = struct {
    /// Blank for a list of fields that explains itself.
    columns: []const []const u8 = &.{},
    rows: []const Row,
    /// How many there are in the engine, when `rows` may be only the first of them.
    total: ?u64 = null,
    /// Shown instead of the rows when there are none.
    empty: []const u8 = "",
};

pub const Row = struct {
    /// As they came from the engine; drawing replaces control characters.
    cells: []const []const u8,
    /// Set on a row that an action can be about.
    subject: ?Subject = null,
};

/// One part of a fetched view.
pub const Section = union(enum) {
    table: Table,
    failure: Failure,
};

pub const Action = struct {
    key: u8,
    /// After the key in the status line.
    label: []const u8,
    method: []const u8,
    /// Whether it is about the selected row. Without one, `subject` is blank.
    needs_row: bool = false,
    args: *const fn (arena: Allocator, subject: *const Subject) Allocator.Error![]const Value = noArgs,
    /// Asks for a yes, naming exactly what will happen.
    ask: *const fn (writer: *Writer, subject: *const Subject) Writer.Error!void,
    /// Says what the engine did.
    report: *const fn (arena: Allocator, writer: *Writer, subject: *const Subject, result: Value) (Writer.Error || ReadError)!void,
};

/// What an action is about, copied out of its row: the row may be replaced by a
/// refresh while the question is open.
pub const Subject = struct {
    id: Text(max_id_len) = .{},
    name: Text(max_name_len) = .{},
    is_enabled: bool = false,

    const max_id_len = 128;
    const max_name_len = 100;

    /// Null when `id` cannot be held whole, since part of an id names something else.
    pub fn init(id: []const u8, name: []const u8) ?Subject {
        if (id.len == 0 or id.len > max_id_len) {
            return null;
        }
        return .{ .id = .cut(id), .name = .cut(name) };
    }
};

/// A short text held by value.
pub fn Text(comptime capacity: usize) type {
    return struct {
        buffer: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        /// The start of `text`, as much as fits without splitting a character.
        pub fn cut(text: []const u8) Self {
            var len = @min(text.len, capacity);
            if (len < text.len) {
                while (len > 0 and text[len] & 0xc0 == 0x80) {
                    len -= 1;
                }
            }
            var result: Self = .{ .len = len };
            @memcpy(result.buffer[0..len], text[0..len]);
            return result;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buffer[0..self.len];
        }
    };
}

fn noArgs(_: Allocator, _: *const Subject) Allocator.Error![]const Value {
    return &.{};
}

/// Reads an engine's result as a `T`. Fields the engine leaves out need a default.
pub fn parse(comptime T: type, arena: Allocator, result: Value) ReadError!T {
    return std.json.parseFromValueLeaky(T, arena, result, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |oom| oom,
        else => error.UnexpectedShape,
    };
}

/// A row for a list of fields.
pub fn field(arena: Allocator, name: []const u8, value: []const u8) Allocator.Error!Row {
    return .{ .cells = try arena.dupe([]const u8, &.{ name, value }) };
}

/// "2026-12-31T23:59:59.123Z" as "2026-12-31 23:59:59". Columns of these say
/// UTC, so a time in another zone, or in another form, is left as it is.
pub fn utcTime(arena: Allocator, iso: []const u8) Allocator.Error![]const u8 {
    const date_len = "2026-12-31".len;
    const time_len = "2026-12-31T23:59:59".len;
    if (iso.len <= time_len or iso[date_len] != 'T' or iso[iso.len - 1] != 'Z') {
        return iso;
    }
    return std.mem.concat(arena, u8, &.{ iso[0..date_len], " ", iso[date_len + 1 .. time_len] });
}

const testing = std.testing;

test utcTime {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cases = [_]struct { iso: []const u8, expected: []const u8 }{
        .{ .iso = "2026-12-31T23:59:59.123Z", .expected = "2026-12-31 23:59:59" },
        .{ .iso = "2026-12-31T23:59:59Z", .expected = "2026-12-31 23:59:59" },
        .{ .iso = "2026-12-31T23:59:59.123456789Z", .expected = "2026-12-31 23:59:59" },
        .{ .iso = "2026-12-31T23:59:59+02:00", .expected = "2026-12-31T23:59:59+02:00" },
        .{ .iso = "yesterday", .expected = "yesterday" },
        .{ .iso = "", .expected = "" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.expected, try utcTime(arena_state.allocator(), case.iso));
    }
}

test Text {
    const cases = [_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "", .expected = "" },
        .{ .text = "abcd", .expected = "abcd" },
        .{ .text = "abcde", .expected = "abcd" },
        .{ .text = "abc\u{e9}", .expected = "abc" },
        .{ .text = "\u{1f43a}\u{1f43a}", .expected = "\u{1f43a}" },
    };
    for (cases) |case| {
        const cut: Text(4) = .cut(case.text);
        try testing.expectEqualStrings(case.expected, cut.slice());
    }
}

test "a subject is never made from part of an id" {
    const long: [Subject.max_id_len + 1]u8 = @splat('a');
    try testing.expect(Subject.init(&long, "x") == null);
    try testing.expect(Subject.init("", "x") == null);
    try testing.expectEqual(Subject.max_id_len, Subject.init(long[1..], "x").?.id.len);
}
