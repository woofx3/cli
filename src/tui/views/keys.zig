//! The engine's API keys.

const std = @import("std");
const view_module = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Subject = view_module.Subject;
const Value = std.json.Value;
const Writer = std.Io.Writer;

pub const view: view_module.View = .{
    .title = "Keys",
    .parts = &.{.{
        .title = "API keys",
        .method = "listApiKeys",
        .read = readKeys,
        .unsupported = "This engine does not support API keys yet. Update it to use them.",
    }},
    .actions = &.{revoke},
};

const revoke: view_module.Action = .{
    .key = 'd',
    .label = "revoke",
    .method = "revokeApiKey",
    .needs_row = true,
    .args = revokeArgs,
    .ask = askRevoke,
    .report = reportRevoke,
};

fn readKeys(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Key = struct {
        clientId: []const u8,
        name: []const u8,
        scopes: []const []const u8,
        createdAt: []const u8,
        lastUsedAt: ?[]const u8 = null,
    };
    const keys = try view_module.parse([]const Key, arena, result);
    const rows = try arena.alloc(view_module.Row, keys.len);
    for (rows, keys) |*row, key| {
        row.* = .{
            .cells = try arena.dupe([]const u8, &.{
                key.name,
                if (key.lastUsedAt) |used| try view_module.utcTime(arena, used) else "never",
                try view_module.utcTime(arena, key.createdAt),
                try std.mem.join(arena, " ", key.scopes),
            }),
            .subject = .init(key.clientId, key.name),
        };
    }
    return .{
        .columns = &.{ "NAME", "LAST USED (UTC)", "CREATED (UTC)", "SCOPES" },
        .rows = rows,
        .empty = "This engine has no API keys.",
    };
}

fn revokeArgs(arena: Allocator, subject: *const Subject) Allocator.Error![]const Value {
    return arena.dupe(Value, &.{.{ .string = subject.id.slice() }});
}

fn askRevoke(writer: *Writer, subject: *const Subject) Writer.Error!void {
    try writer.print(
        "Revoke the API key '{s}' ({s})? Everything that uses it is signed out. This cannot be undone.",
        .{ subject.name.slice(), subject.id.slice() },
    );
}

fn reportRevoke(arena: Allocator, writer: *Writer, subject: *const Subject, result: Value) (Writer.Error || view_module.ReadError)!void {
    const outcome = try view_module.parse(struct { revoked: bool }, arena, result);
    if (outcome.revoked) {
        try writer.print("The API key '{s}' is revoked.", .{subject.name.slice()});
    } else {
        try writer.print("There is no API key '{s}' any more.", .{subject.name.slice()});
    }
}

const expectAction = @import("../testing.zig").expectAction;
const expectCells = @import("../testing.zig").expectCells;

test readKeys {
    try expectCells(readKeys,
        \\[{"clientId":"k1","name":"bot","scopes":["engine:read","stream:read"],"createdAt":"2026-12-30T10:00:00.000Z","lastUsedAt":null},
        \\ {"clientId":"k2","name":"deck","scopes":["stream:control"],"createdAt":"2026-12-30T10:00:00.000Z","lastUsedAt":"2026-12-31T10:00:00.000Z"}]
    , "bot|never|2026-12-30 10:00:00|engine:read stream:read\ndeck|2026-12-31 10:00:00|2026-12-30 10:00:00|stream:control\n");
    try expectCells(readKeys, "[]", "This engine has no API keys.");
}

test revoke {
    const subject = Subject.init("k1", "bot").?;
    const question = "Revoke the API key 'bot' (k1)? Everything that uses it is signed out. This cannot be undone.";
    try expectAction(revoke, subject, question, "[\"k1\"]", "{\"revoked\":true}", "The API key 'bot' is revoked.");
    try expectAction(revoke, subject, question, "[\"k1\"]", "{\"revoked\":false}", "There is no API key 'bot' any more.");
}
