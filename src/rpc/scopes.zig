//! What an API key can be allowed to do.

const std = @import("std");

pub const Scope = struct {
    name: []const u8,
    summary: []const u8,

    /// Whether the scope only lets a key look, never change anything.
    pub fn isReadOnly(scope: Scope) bool {
        return std.mem.endsWith(u8, scope.name, ":read");
    }
};

/// Must match `ENGINE_SCOPES` in the engine's
/// `shared/clients/typescript/api/api-keys.ts`.
pub const all = [_]Scope{
    .{ .name = "engine:read", .summary = "Read the engine's version, features and statistics, and which accounts are linked" },
    .{ .name = "engine:admin", .summary = "Change storage, platform links and analytics, and export and import the configuration" },
    .{ .name = "clients:admin", .summary = "Create and revoke API keys and approve sign-in codes: as good as full access" },
    .{ .name = "logs:read", .summary = "Read and export the engine's logs" },
    .{ .name = "modules:read", .summary = "Read modules, their settings and resources, and the marketplace" },
    .{ .name = "modules:write", .summary = "Install, configure and uninstall modules" },
    .{ .name = "automation:read", .summary = "Read workflows, their runs, commands and groups" },
    .{ .name = "automation:write", .summary = "Change workflows, commands and groups" },
    .{ .name = "scenes:read", .summary = "Read scenes, alert designs and widgets" },
    .{ .name = "scenes:write", .summary = "Change scenes and alert designs, and manage overlay links" },
    .{ .name = "files:read", .summary = "Read uploaded files and folders" },
    .{ .name = "files:write", .summary = "Upload, change and delete files and folders" },
    .{ .name = "data:read", .summary = "Read database records, dashboard settings and viewers" },
    .{ .name = "data:write", .summary = "Change database records, dashboard settings and viewers" },
    .{ .name = "stream:read", .summary = "Read the stream, its sessions, events, alerts and chatters" },
    .{ .name = "stream:control", .summary = "Run workflows, control alerts, send chat and change the stream" },
    .{ .name = "chat:moderate", .summary = "Ban viewers, block terms and change chat settings" },
};

pub fn isKnown(name: []const u8) bool {
    for (all) |scope| {
        if (std.mem.eql(u8, scope.name, name)) {
            return true;
        }
    }
    return false;
}

test isKnown {
    const cases = [_]struct { name: []const u8, expected: bool }{
        .{ .name = "engine:read", .expected = true },
        .{ .name = "chat:moderate", .expected = true },
        .{ .name = "chat:read", .expected = false },
        .{ .name = "ENGINE:READ", .expected = false },
        .{ .name = "engine", .expected = false },
        .{ .name = "", .expected = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, isKnown(case.name));
    }
}
