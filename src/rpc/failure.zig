//! Every way an engine call can fail, told apart so a command can react to one
//! and a person can act on the message.

const std = @import("std");
const safe_text = @import("../safe_text.zig");
const RemoteError = @import("wire.zig").RemoteError;
const Writer = std.Io.Writer;

pub const Failure = union(enum) {
    /// The engine does not accept this credential. Payload: its reason.
    authentication_refused: []const u8,
    /// The engine will not register this caller. Payload: its reason.
    registration_refused: []const u8,
    /// The credential is good but does not cover this method. Payload: its reason.
    scope_refused: []const u8,
    /// The engine could not check the credential; the same one may work on a retry.
    auth_unavailable,
    /// The engine does not serve this method, usually because it is older.
    missing_method: []const u8,
    /// Any other error a method threw.
    remote: RemoteError,
    /// The reply is not one this client can read. Payload: what is wrong with it.
    protocol: []const u8,
    /// No reply. Payload: why.
    network: []const u8,
    timeout,
    /// HTTP 403 or 421: the engine rejects how it was addressed, before any call runs.
    host_refused: u16,

    /// The engine carries a refusal in the error's message, as "Marker: reason".
    /// The markers must match `shared/clients/typescript/api/rpc.ts` in the engine.
    const authentication_marker = "AuthenticationRefused: ";
    const registration_marker = "RegistrationRefused: ";
    const scope_marker = "ScopeRefused: ";
    /// The one failure the engine marks by error name; its message has no marker.
    const auth_unavailable_name = "AuthUnavailable";

    pub fn fromRemote(remote: RemoteError) Failure {
        if (std.mem.cutPrefix(u8, remote.message, authentication_marker)) |reason| {
            return .{ .authentication_refused = reason };
        }
        if (std.mem.cutPrefix(u8, remote.message, registration_marker)) |reason| {
            return .{ .registration_refused = reason };
        }
        if (std.mem.cutPrefix(u8, remote.message, scope_marker)) |reason| {
            return .{ .scope_refused = reason };
        }
        if (std.mem.eql(u8, remote.name, auth_unavailable_name)) {
            return .auth_unavailable;
        }
        if (missingMethod(remote.message)) |method| {
            return .{ .missing_method = method };
        }
        return .{ .remote = remote };
    }

    /// Whether the same call may work later with nothing changed on this side.
    pub fn isRetryable(failure: Failure) bool {
        return switch (failure) {
            .authentication_refused, .registration_refused, .scope_refused, .missing_method, .host_refused => false,
            .auth_unavailable, .remote, .protocol, .network, .timeout => true,
        };
    }

    /// Reads the method out of capnweb's `'<method>' is not a function.`
    fn missingMethod(message: []const u8) ?[]const u8 {
        const opened = std.mem.cutPrefix(u8, message, "'") orelse return null;
        const method = std.mem.cutSuffix(u8, opened, "' is not a function.") orelse return null;
        return if (std.mem.findScalar(u8, method, '\'') == null) method else null;
    }

    /// Writes the failure as one line, then the engine's stack trace when
    /// `verbose` and there is one. No trailing newline.
    pub fn write(failure: Failure, writer: *Writer, verbose: bool) Writer.Error!void {
        switch (failure) {
            .authentication_refused => |reason| {
                try writer.writeAll("the engine refused the credential: ");
                try safe_text.write(writer, reason);
                try writer.writeAll(" (sign in again with 'woofx3 auth login')");
            },
            .registration_refused => |reason| {
                try writer.writeAll("the engine refused the registration: ");
                try safe_text.write(writer, reason);
            },
            .scope_refused => |reason| {
                try writer.writeAll("the API key does not allow this: ");
                try safe_text.write(writer, reason);
                try writer.writeAll("; sign in with a key that has it ('woofx3 keys create --scope' makes one)");
            },
            .auth_unavailable => try writer.writeAll("the engine could not check the credential right now; try again"),
            .missing_method => |method| {
                try writer.writeAll("this engine does not support '");
                try safe_text.write(writer, method);
                try writer.writeAll("'; it may need an update");
            },
            .remote => |remote| {
                try writer.writeAll("the engine reported ");
                try safe_text.write(writer, remote.name);
                try writer.writeAll(": ");
                try safe_text.write(writer, remote.message);
                if (verbose) {
                    try writeStack(writer, remote.stack orelse return);
                }
            },
            .protocol => |detail| {
                try writer.writeAll("unexpected reply from the engine: ");
                try safe_text.write(writer, detail);
            },
            .network => |detail| {
                try writer.writeAll("could not reach the engine: ");
                try safe_text.write(writer, detail);
            },
            .timeout => try writer.writeAll("the engine did not answer in time"),
            .host_refused => |status| try writer.print(
                "the engine refused the connection (HTTP {d}): it does not accept requests for this host name; " ++
                    "check that the engine URL is the address the engine is configured to answer on",
                .{status},
            ),
        }
    }

    fn writeStack(writer: *Writer, stack: []const u8) Writer.Error!void {
        var lines = std.mem.splitScalar(u8, stack, '\n');
        while (lines.next()) |line| {
            try writer.writeAll("\n  ");
            try safe_text.write(writer, line);
        }
    }
};

const testing = std.testing;

test "fromRemote tells refusals from other errors" {
    const cases = [_]struct { name: []const u8 = "Error", message: []const u8, expected: Failure }{
        .{
            .name = "AuthenticationRefused",
            .message = "AuthenticationRefused: Invalid client credentials",
            .expected = .{ .authentication_refused = "Invalid client credentials" },
        },
        .{
            .message = "RegistrationRefused: This engine requires a registration token to register.",
            .expected = .{ .registration_refused = "This engine requires a registration token to register." },
        },
        .{
            .message = "ScopeRefused: skipCurrentAlert requires the scope stream:control",
            .expected = .{ .scope_refused = "skipCurrentAlert requires the scope stream:control" },
        },
        .{ .name = "AuthUnavailable", .message = "try again", .expected = .auth_unavailable },
        .{ .name = "TypeError", .message = "'listApiKeys' is not a function.", .expected = .{ .missing_method = "listApiKeys" } },
        .{
            .name = "TypeError",
            .message = "'a' or 'b' is not a function.",
            .expected = .{ .remote = .{ .name = "TypeError", .message = "'a' or 'b' is not a function." } },
        },
        .{
            .message = "NewMarkerRefused: nope",
            .expected = .{ .remote = .{ .name = "Error", .message = "NewMarkerRefused: nope" } },
        },
        .{
            .message = "saw AuthenticationRefused: upstream",
            .expected = .{ .remote = .{ .name = "Error", .message = "saw AuthenticationRefused: upstream" } },
        },
    };
    for (cases) |case| {
        const failure: Failure = .fromRemote(.{ .name = case.name, .message = case.message });
        try testing.expectEqualDeep(case.expected, failure);
    }
}

test "a refused scope is one line that names it" {
    const failure: Failure = .fromRemote(.{
        .name = "Error",
        .message = "ScopeRefused: skipCurrentAlert requires the scope stream:control",
        .stack = "at x",
    });
    var buffer: [256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try failure.write(&writer, false);
    try testing.expectEqualStrings(
        "the API key does not allow this: skipCurrentAlert requires the scope stream:control; " ++
            "sign in with a key that has it ('woofx3 keys create --scope' makes one)",
        writer.buffered(),
    );
}

test "write shows the stack only when verbose" {
    const failure: Failure = .{ .remote = .{ .name = "Error", .message = "boom", .stack = "Error: boom\n at x" } };
    var buffer: [256]u8 = undefined;

    var quiet: Writer = .fixed(&buffer);
    try failure.write(&quiet, false);
    try testing.expectEqualStrings("the engine reported Error: boom", quiet.buffered());

    var verbose: Writer = .fixed(&buffer);
    try failure.write(&verbose, true);
    try testing.expectEqualStrings("the engine reported Error: boom\n  Error: boom\n   at x", verbose.buffered());
}
