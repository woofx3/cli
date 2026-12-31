//! What an engine knows a client by, and the one-string form people copy.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Credential = struct {
    client_id: []const u8,
    client_secret: []const u8,

    const key_prefix = "wx3_";
    const id_digits = 32;
    const secret_digits = 64;
    /// Where the hyphens of a UUID go, as offsets into its hex digits.
    const uuid_groups = [_]struct { usize, usize }{ .{ 0, 8 }, .{ 8, 12 }, .{ 12, 16 }, .{ 16, 20 }, .{ 20, 32 } };

    /// Reads `wx3_<client id, 32 hex>_<secret, 64 hex>`, lowercase as the
    /// engine writes it. The error carries no detail: quoting the input would
    /// print a secret.
    pub fn fromApiKey(arena: Allocator, key: []const u8) (Allocator.Error || error{InvalidApiKey})!Credential {
        const body = std.mem.cutPrefix(u8, key, key_prefix) orelse return error.InvalidApiKey;
        const id, const secret = std.mem.cutScalar(u8, body, '_') orelse return error.InvalidApiKey;
        if (id.len != id_digits or secret.len != secret_digits or !isLowerHex(id) or !isLowerHex(secret)) {
            return error.InvalidApiKey;
        }
        var groups: [uuid_groups.len][]const u8 = undefined;
        for (uuid_groups, &groups) |bounds, *group| {
            group.* = id[bounds[0]..bounds[1]];
        }
        return .{
            .client_id = try std.mem.join(arena, "-", &groups),
            .client_secret = try arena.dupe(u8, secret),
        };
    }

    /// The inverse of `fromApiKey`. A registered client whose id or secret has
    /// another shape has no key form.
    pub fn toApiKey(credential: Credential, arena: Allocator) (Allocator.Error || error{NotAnApiKey})![]const u8 {
        const id = try std.mem.replaceOwned(u8, arena, credential.client_id, "-", "");
        const key = try std.fmt.allocPrint(arena, key_prefix ++ "{s}_{s}", .{ id, credential.client_secret });
        const parsed = fromApiKey(arena, key) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            error.InvalidApiKey => return error.NotAnApiKey,
        };
        if (!std.mem.eql(u8, parsed.client_id, credential.client_id)) {
            return error.NotAnApiKey;
        }
        return key;
    }

    /// Whether both parts are non-empty printable ASCII without spaces, which
    /// rules out a pasted line break or a blank value.
    pub fn isWellFormed(credential: Credential) bool {
        return isToken(credential.client_id) and isToken(credential.client_secret);
    }

    fn isLowerHex(text: []const u8) bool {
        for (text) |byte| {
            switch (byte) {
                '0'...'9', 'a'...'f' => {},
                else => return false,
            }
        }
        return true;
    }
};

/// Whether `text` is non-empty printable ASCII without spaces.
fn isToken(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isGraphical(byte)) {
            return false;
        }
    }
    return text.len > 0;
}

const testing = std.testing;
const test_id = "0123456789abcdef0123456789abcdef";
const test_secret: [64]u8 = @splat('f');

test "fromApiKey" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const valid = "wx3_" ++ test_id ++ "_" ++ test_secret;
    const credential = try Credential.fromApiKey(arena, valid);
    try testing.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", credential.client_id);
    try testing.expectEqualStrings(&test_secret, credential.client_secret);
    try testing.expectEqualStrings(valid, try credential.toApiKey(arena));

    const invalid = [_][]const u8{
        "",
        "wx3_",
        "wx3_" ++ test_id,
        "wx3_" ++ test_id ++ "_",
        "wx4_" ++ test_id ++ "_" ++ test_secret,
        "WX3_" ++ test_id ++ "_" ++ test_secret,
        " " ++ valid,
        valid ++ "\n",
        valid ++ "0",
        valid[0 .. valid.len - 1],
        "wx3_" ++ test_id[1..] ++ "_" ++ test_secret,
        "wx3_" ++ "ABCDEF0123456789abcdef0123456789" ++ "_" ++ test_secret,
        "wx3_" ++ @as([32]u8, @splat('g')) ++ "_" ++ test_secret,
        "wx3_" ++ test_id ++ "-" ++ test_secret,
        "wx3_" ++ test_id ++ "_" ++ @as([64]u8, @splat('_')),
    };
    for (invalid) |key| {
        try testing.expectError(error.InvalidApiKey, Credential.fromApiKey(arena, key));
    }
}

test "toApiKey refuses a credential that is not key-shaped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const cases = [_]Credential{
        .{ .client_id = "client-1", .client_secret = &test_secret },
        .{ .client_id = "01234567-89ab-cdef-0123-456789abcdef", .client_secret = "short" },
        .{ .client_id = "0123-4567-89ab-cdef-0123-456789abcdef", .client_secret = &test_secret },
    };
    for (cases) |credential| {
        try testing.expectError(error.NotAnApiKey, credential.toApiKey(arena_state.allocator()));
    }
}
