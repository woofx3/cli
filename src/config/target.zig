//! Which engine a command talks to, and with which credential. A flag beats an
//! environment variable, which beats the saved current context.

const std = @import("std");
const store = @import("store.zig");
const Credential = @import("credential.zig").Credential;
const EngineUrl = @import("engine_url.zig").EngineUrl;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Diagnostic = store.Diagnostic;

/// What the person asked for, before the saved files are consulted.
pub const Request = struct {
    flag_context: ?[]const u8 = null,
    flag_url: ?[]const u8 = null,
    env_context: ?[]const u8 = null,
    env_url: ?[]const u8 = null,
    env_api_key: ?[]const u8 = null,

    /// A variable that is set but blank is refused: it usually is a secret a CI
    /// job failed to fill in, and falling back would pick another engine.
    pub fn init(
        arena: Allocator,
        flag_context: ?[]const u8,
        flag_url: ?[]const u8,
        env: *const Environ.Map,
        diagnostic: *Diagnostic,
    ) store.Error!Request {
        for ([_][]const u8{ "WOOFX3_CONTEXT", "WOOFX3_ENGINE_URL", "WOOFX3_API_KEY" }) |name| {
            const value = env.get(name) orelse continue;
            if (value.len == 0) {
                return diagnostic.set(arena, "{s} is set but empty; give it a value or unset it", .{name});
            }
        }
        return .{
            .flag_context = flag_context,
            .flag_url = flag_url,
            .env_context = env.get("WOOFX3_CONTEXT"),
            .env_url = env.get("WOOFX3_ENGINE_URL"),
            .env_api_key = env.get("WOOFX3_API_KEY"),
        };
    }

    /// The context named by a flag or a variable, if any.
    pub fn namedContext(request: Request) ?[]const u8 {
        return request.flag_context orelse request.env_context;
    }

    /// Whether the saved files have nothing to add, so that a CI job needs none.
    pub fn isSelfContained(request: Request) bool {
        return request.namedContext() == null and request.env_api_key != null and
            (request.flag_url != null or request.env_url != null);
    }
};

pub const Target = struct {
    /// The saved context in use, or null when the engine was given by URL alone.
    context: ?[]const u8,
    url: EngineUrl,
    credential: ?Credential,

    pub fn resolve(
        arena: Allocator,
        request: Request,
        config: store.Config,
        credentials: store.Credentials,
        diagnostic: *Diagnostic,
    ) store.Error!Target {
        const name = request.namedContext() orelse config.currentContext;
        const saved = if (name) |wanted| config.find(wanted) orelse {
            return diagnostic.set(arena, "there is no context named '{s}'; see 'woofx3 context list'", .{wanted});
        } else null;

        const url_text = chooseUrl(request, saved) orelse {
            return diagnostic.set(arena, "no engine selected; run 'woofx3 auth login --engine-url <url>' or pass --engine-url", .{});
        };
        const url = try parseUrl(arena, url_text, diagnostic);

        // A saved secret goes only to the engine it was saved for, whatever URL
        // a flag or a variable names.
        const stored = if (saved) |context| stored: {
            const own_url = EngineUrl.parse(context.engineUrl) catch unreachable; // checked when loaded
            break :stored if (std.mem.eql(u8, own_url.text, url.text)) credentials.find(context.name) else null;
        } else null;
        const from_env = if (request.env_api_key) |key| Credential.fromApiKey(arena, key) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            error.InvalidApiKey => return diagnostic.set(arena, "WOOFX3_API_KEY is not a valid API key (wx3_...)", .{}),
        } else null;

        return .{
            .context = if (saved) |context| context.name else null,
            .url = url,
            .credential = if (request.flag_context != null) stored orelse from_env else from_env orelse stored,
        };
    }

    fn chooseUrl(request: Request, saved: ?store.Config.Context) ?[]const u8 {
        if (request.flag_url) |url| {
            return url;
        }
        const saved_url = if (saved) |context| context.engineUrl else null;
        if (request.flag_context != null) {
            return saved_url;
        }
        return request.env_url orelse saved_url;
    }
};

/// `EngineUrl.parse` with the refusal put in words.
pub fn parseUrl(arena: Allocator, text: []const u8, diagnostic: *Diagnostic) store.Error!EngineUrl {
    return EngineUrl.parse(text) catch |err| {
        // The URL is not quoted when it holds a password.
        const shown = if (err == error.UnexpectedCredentials) "" else text;
        return diagnostic.set(arena, "the engine URL '{s}' {s}", .{ shown, EngineUrl.describe(err) });
    };
}

const testing = std.testing;

test "Target.resolve precedence" {
    const env_id: [32]u8 = @splat('0');
    const env_secret: [64]u8 = @splat('e');
    const key = "wx3_" ++ env_id ++ "_" ++ env_secret;
    const config: store.Config = .{
        .currentContext = "home",
        .contexts = &.{
            .{ .name = "home", .engineUrl = "https://home.example.com/" },
            .{ .name = "work", .engineUrl = "https://work.example.com" },
            .{ .name = "bare", .engineUrl = "https://bare.example.com" },
        },
    };
    const credentials: store.Credentials = .{ .credentials = &.{
        .{ .context = "home", .clientId = "h", .clientSecret = "home-secret" },
        .{ .context = "work", .clientId = "w", .clientSecret = "work-secret" },
    } };

    const Expected = struct { context: ?[]const u8, url: []const u8, secret: ?[]const u8 };
    const cases = [_]struct { request: Request, expected: Expected }{
        .{
            .request = .{},
            .expected = .{ .context = "home", .url = "https://home.example.com", .secret = "home-secret" },
        },
        .{
            .request = .{ .env_context = "work" },
            .expected = .{ .context = "work", .url = "https://work.example.com", .secret = "work-secret" },
        },
        .{
            .request = .{ .flag_context = "work", .env_context = "home" },
            .expected = .{ .context = "work", .url = "https://work.example.com", .secret = "work-secret" },
        },
        .{
            .request = .{ .flag_context = "work", .env_url = "https://env.example.com", .env_api_key = key },
            .expected = .{ .context = "work", .url = "https://work.example.com", .secret = "work-secret" },
        },
        .{
            .request = .{ .flag_context = "bare", .env_api_key = key },
            .expected = .{ .context = "bare", .url = "https://bare.example.com", .secret = &env_secret },
        },
        .{
            .request = .{ .env_api_key = key },
            .expected = .{ .context = "home", .url = "https://home.example.com", .secret = &env_secret },
        },
        .{
            .request = .{ .flag_url = "https://flag.example.com", .env_url = "https://env.example.com" },
            .expected = .{ .context = "home", .url = "https://flag.example.com", .secret = null },
        },
        .{
            .request = .{ .flag_context = "work", .flag_url = "https://flag.example.com" },
            .expected = .{ .context = "work", .url = "https://flag.example.com", .secret = null },
        },
        .{
            .request = .{ .env_url = "https://env.example.com" },
            .expected = .{ .context = "home", .url = "https://env.example.com", .secret = null },
        },
        .{
            .request = .{ .flag_url = "https://home.example.com" },
            .expected = .{ .context = "home", .url = "https://home.example.com", .secret = "home-secret" },
        },
        .{
            .request = .{ .env_url = "https://env.example.com", .env_api_key = key },
            .expected = .{ .context = "home", .url = "https://env.example.com", .secret = &env_secret },
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var diagnostic: Diagnostic = .{};
        const target = try Target.resolve(arena_state.allocator(), case.request, config, credentials, &diagnostic);
        try testing.expectEqualDeep(case.expected, Expected{
            .context = target.context,
            .url = target.url.text,
            .secret = if (target.credential) |credential| credential.client_secret else null,
        });
    }
}

test "Target.resolve refusals" {
    const cases = [_]struct { request: Request, reason: []const u8 }{
        .{ .request = .{}, .reason = "no engine selected" },
        .{ .request = .{ .env_context = "gone" }, .reason = "no context named 'gone'" },
        .{ .request = .{ .flag_url = "engine" }, .reason = "'engine' is not a valid URL" },
        .{ .request = .{ .flag_url = "https://id:hunter2@example.com" }, .reason = "must not contain a user name" },
        .{ .request = .{ .env_url = "https://a.example.com", .env_api_key = "hunter2" }, .reason = "WOOFX3_API_KEY" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        var diagnostic: Diagnostic = .{};
        try testing.expectError(error.Unusable, Target.resolve(arena_state.allocator(), case.request, .{}, .{}, &diagnostic));
        try testing.expect(std.mem.find(u8, diagnostic.message, case.reason) != null);
        try testing.expect(std.mem.find(u8, diagnostic.message, "hunter2") == null);
    }
}

test "Request.init refuses a blank variable" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};

    try env.put("WOOFX3_ENGINE_URL", "https://a.example.com");
    const partial = try Request.init(arena_state.allocator(), null, null, &env, &diagnostic);
    try testing.expect(!partial.isSelfContained());

    try env.put("WOOFX3_API_KEY", "");
    try testing.expectError(error.Unusable, Request.init(arena_state.allocator(), null, null, &env, &diagnostic));
    try testing.expectStringStartsWith(diagnostic.message, "WOOFX3_API_KEY is set but empty");

    try env.put("WOOFX3_API_KEY", "key");
    const complete = try Request.init(arena_state.allocator(), null, null, &env, &diagnostic);
    try testing.expect(complete.isSelfContained());
}
