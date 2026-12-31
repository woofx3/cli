//! The address of an engine, checked once so the rest of the tool can trust it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const EngineUrl = struct {
    /// Without a trailing slash, so two spellings of one address compare equal.
    text: []const u8,
    /// Plain http to another machine: whatever is sent can be read on the way.
    is_exposed: bool,

    const api_path = "/api";

    pub const ParseError = error{
        InvalidUrl,
        UnsupportedScheme,
        MissingHost,
        InvalidHost,
        UnexpectedCredentials,
        UnexpectedQuery,
    };

    pub fn parse(text: []const u8) ParseError!EngineUrl {
        for (text) |byte| {
            if (!std.ascii.isGraphical(byte)) {
                return error.InvalidUrl;
            }
        }
        const uri = std.Uri.parse(text) catch return error.InvalidUrl;
        const is_https = std.mem.eql(u8, uri.scheme, "https");
        if (!is_https and !std.mem.eql(u8, uri.scheme, "http")) {
            return error.UnsupportedScheme;
        }
        if (uri.user != null or uri.password != null) {
            return error.UnexpectedCredentials;
        }
        if (uri.query != null or uri.fragment != null) {
            return error.UnexpectedQuery;
        }
        var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = std.Io.net.HostName.fromUri(uri, &buffer) catch |err| switch (err) {
            error.UriMissingHost => return error.MissingHost,
            error.NameTooLong, error.InvalidHostName => return error.InvalidHost,
        };
        return .{
            .text = std.mem.trimEnd(u8, text, "/"),
            .is_exposed = !is_https and !isLoopback(host.bytes),
        };
    }

    pub fn describe(err: ParseError) []const u8 {
        return switch (err) {
            error.InvalidUrl => "is not a valid URL; use one like https://engine.example.com",
            error.UnsupportedScheme => "must start with http:// or https://",
            error.MissingHost => "has no host name",
            error.InvalidHost => "has a host this tool cannot use; use a host name or an IPv4 address",
            error.UnexpectedCredentials => "must not contain a user name or password; use 'woofx3 auth login'",
            error.UnexpectedQuery => "must not contain '?' or '#'",
        };
    }

    /// Where the engine serves its RPC interface.
    pub fn endpoint(url: EngineUrl, arena: Allocator) Allocator.Error![]const u8 {
        return std.mem.concat(arena, u8, &.{ url.text, api_path });
    }

    fn isLoopback(host: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(host, "localhost")) {
            return true;
        }
        // Parsed, not matched on "127.", so that 127.example.com is not local.
        const address = std.Io.net.Ip4Address.parse(host, 0) catch return false;
        return address.bytes[0] == 127;
    }
};

test "parse" {
    const Expected = union(enum) { ok: EngineUrl, err: EngineUrl.ParseError };
    const cases = [_]struct { input: []const u8, expected: Expected }{
        .{
            .input = "https://engine.example.com",
            .expected = .{ .ok = .{ .text = "https://engine.example.com", .is_exposed = false } },
        },
        .{
            .input = "https://engine.example.com//",
            .expected = .{ .ok = .{ .text = "https://engine.example.com", .is_exposed = false } },
        },
        .{
            .input = "https://example.com:8443/engines/one/",
            .expected = .{ .ok = .{ .text = "https://example.com:8443/engines/one", .is_exposed = false } },
        },
        .{ .input = "http://127.0.0.1:5050", .expected = .{ .ok = .{ .text = "http://127.0.0.1:5050", .is_exposed = false } } },
        .{ .input = "http://localhost:5050", .expected = .{ .ok = .{ .text = "http://localhost:5050", .is_exposed = false } } },
        .{
            .input = "http://engine.example.com",
            .expected = .{ .ok = .{ .text = "http://engine.example.com", .is_exposed = true } },
        },
        .{
            .input = "http://127.example.com",
            .expected = .{ .ok = .{ .text = "http://127.example.com", .is_exposed = true } },
        },
        .{ .input = "", .expected = .{ .err = error.InvalidUrl } },
        .{ .input = "engine.example.com", .expected = .{ .err = error.InvalidUrl } },
        .{ .input = "https://engine.example.com\r\nX: y", .expected = .{ .err = error.InvalidUrl } },
        .{ .input = "https://engine.example.com:http", .expected = .{ .err = error.InvalidUrl } },
        .{ .input = "ws://engine.example.com", .expected = .{ .err = error.UnsupportedScheme } },
        .{ .input = "localhost:5050", .expected = .{ .err = error.UnsupportedScheme } },
        .{ .input = "https:///path", .expected = .{ .err = error.MissingHost } },
        .{ .input = "https://bad_host", .expected = .{ .err = error.InvalidHost } },
        .{ .input = "http://[::1]:5050", .expected = .{ .err = error.InvalidHost } },
        .{ .input = "https://id:secret@engine.example.com", .expected = .{ .err = error.UnexpectedCredentials } },
        .{ .input = "https://engine.example.com?a=b", .expected = .{ .err = error.UnexpectedQuery } },
        .{ .input = "https://engine.example.com/#a", .expected = .{ .err = error.UnexpectedQuery } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.input});
        switch (case.expected) {
            .ok => |url| try std.testing.expectEqualDeep(url, try EngineUrl.parse(case.input)),
            .err => |err| try std.testing.expectError(err, EngineUrl.parse(case.input)),
        }
    }
}
