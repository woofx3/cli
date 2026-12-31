//! `woofx3 auth`: signing in to an engine and out again.

const std = @import("std");
const date = @import("../date.zig");
const device_login = @import("device_login.zig");
const scope_flags = @import("../cli/scope_flags.zig");
const spec = @import("../cli/spec.zig");
const store = @import("../config/store.zig");
const Credential = @import("../config/credential.zig").Credential;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Failure = @import("../rpc/failure.zig").Failure;
const Invocation = @import("../cli/invocation.zig").Invocation;
const Error = spec.Error;
const Value = std.json.Value;

/// The context a first sign-in creates when none is named.
const default_context = "default";

const device_scope_flags = flags: {
    var flags = scope_flags.flags;
    for (&flags) |*flag| {
        flag.summary = flag.summary ++ "; only with --device";
    }
    break :flags flags;
};

pub const noun: spec.Noun = .{
    .name = "auth",
    .summary = "Sign in to an engine and out again",
    .action = .{ .verbs = &.{
        .{
            .name = "login",
            .summary = "Sign in to an engine and remember it. Choose one way to sign in.",
            .flags = &([_]spec.Flag{
                .{ .name = "device", .summary = "Show a code to approve where you are signed in already" },
                .{ .name = "key-stdin", .summary = "Read an API key from the terminal or a pipe" },
                .{ .name = "key", .value = "<wx3_...>", .summary = "Use this API key; it stays in your shell history" },
                .{ .name = "client-id", .value = "<id>", .summary = "Use this client id, with --client-secret-stdin" },
                .{ .name = "client-secret-stdin", .summary = "Read the client secret from the terminal or a pipe" },
                .{ .name = "registration-token-stdin", .summary = "Register with the engine's registration token, read from the terminal or a pipe" },
                .{ .name = "description", .value = "<text>", .summary = "How the engine lists this sign-in, with --device or --registration-token-stdin" },
            } ++ device_scope_flags),
            .run = login,
        },
        .{ .name = "logout", .summary = "Forget the sign-in for an engine", .run = logout },
        .{ .name = "status", .summary = "Check the engine and your sign-in", .run = status },
    } },
};

const LoginMethod = enum {
    api_key,
    client_secret,
    registration_token,
    device,

    /// The flags that choose each method.
    fn isChosen(method: LoginMethod, ctx: *Invocation) bool {
        return switch (method) {
            .api_key => ctx.args.has("key") or ctx.args.has("key-stdin"),
            .client_secret => ctx.args.has("client-id") or ctx.args.has("client-secret-stdin"),
            .registration_token => ctx.args.has("registration-token-stdin"),
            .device => ctx.args.has("device"),
        };
    }

    fn choose(ctx: *Invocation) Error!LoginMethod {
        var chosen: ?LoginMethod = null;
        for (std.enums.values(LoginMethod)) |method| {
            if (!method.isChosen(ctx)) {
                continue;
            }
            if (chosen != null) {
                return ctx.failUsage("choose only one way to sign in", .{});
            }
            chosen = method;
        }
        const method = chosen orelse return ctx.failUsage("choose a way to sign in, such as --device or --key-stdin", .{});
        if (ctx.args.has("description") and method != .registration_token and method != .device) {
            return ctx.failUsage("--description only goes with --device or --registration-token-stdin", .{});
        }
        if (scope_flags.isGiven(ctx) and method != .device) {
            return ctx.failUsage("--scope, --read-only and --all-scopes only go with --device", .{});
        }
        return method;
    }
};

fn login(ctx: *Invocation) Error!void {
    const method = try LoginMethod.choose(ctx);
    var destination = try Destination.find(ctx);
    // Read before anything is sent, so that a file that cannot be used stops
    // the sign-in while there is nothing to lose.
    const credentials = try ctx.loadCredentials();

    const credential = switch (method) {
        .api_key => try readApiKey(ctx),
        .client_secret => try readClientSecret(ctx),
        .registration_token => {
            // The engine hands out a registration's secret once. It is saved
            // before it is tried, and the files are proven writable before it
            // exists.
            try ctx.saveCredentials(credentials);
            const registered = try register(ctx, destination.url);
            try destination.save(ctx, credentials, registered);
            try ctx.note("registered with the engine; the credential is saved", .{});
            try verify(ctx, destination.url, registered);
            return destination.announce(ctx);
        },
        .device => {
            const scopes = try scope_flags.choose(ctx);
            // The engine gives the key once too.
            try ctx.saveCredentials(credentials);
            const granted = try device_login.obtainCredential(ctx, destination.url, scopes);
            // Approving takes minutes, in which another sign-in may have been
            // saved: writing back what was read before would forget it.
            destination.config = try ctx.loadConfig();
            try destination.save(ctx, try ctx.loadCredentials(), granted);
            try ctx.note("approved; the sign-in is saved", .{});
            try verify(ctx, destination.url, granted);
            try destination.announce(ctx);
            return ctx.note("it may: {s}", .{try std.mem.join(ctx.arena, ", ", scopes)});
        },
    };
    try verify(ctx, destination.url, credential);
    try destination.save(ctx, credentials, credential);
    try destination.announce(ctx);
}

/// Where a login is saved.
const Destination = struct {
    config: store.Config,
    context: []const u8,
    url: EngineUrl,

    fn find(ctx: *Invocation) Error!Destination {
        const request = try ctx.targetRequest();
        const config = try ctx.loadConfig();
        const named = request.namedContext();
        const context = named orelse config.currentContext orelse default_context;
        if (!store.isContextName(context)) {
            return ctx.fail("a context name may hold letters, digits, '.', '-' and '_', and must not start with '-'", .{});
        }
        const saved = config.find(context);
        const given_url = request.flag_url orelse if (request.flag_context != null and saved != null) null else request.env_url;
        const url_text = given_url orelse if (saved) |existing| existing.engineUrl else {
            return ctx.failUsage("--engine-url is missing: context '{s}' is not saved yet", .{context});
        };
        const url = try ctx.parseUrl(url_text);
        if (saved) |existing| {
            const saved_url = try ctx.parseUrl(existing.engineUrl);
            if (named == null and !std.mem.eql(u8, saved_url.text, url.text)) {
                return ctx.fail(
                    "the current context '{s}' is for {s}; name one for the new engine with --context <name>",
                    .{ context, saved_url.text },
                );
            }
        }
        return .{ .config = config, .context = context, .url = url };
    }

    fn save(destination: Destination, ctx: *Invocation, credentials: store.Credentials, credential: Credential) Error!void {
        var config = try destination.config.with(ctx.arena, .{ .name = destination.context, .engineUrl = destination.url.text });
        config.currentContext = config.currentContext orelse destination.context;
        try ctx.saveCredentials(try credentials.with(ctx.arena, destination.context, credential));
        try ctx.saveConfig(config);
    }

    fn announce(destination: Destination, ctx: *Invocation) Error!void {
        try ctx.note("signed in to {s} as context '{s}'", .{ destination.url.text, destination.context });
    }
};

fn readApiKey(ctx: *Invocation) Error!Credential {
    if (ctx.args.has("key") and ctx.args.has("key-stdin")) {
        return ctx.failUsage("choose either --key or --key-stdin", .{});
    }
    const key = if (ctx.args.flag("key")) |key| key: {
        try ctx.warn("--key leaves the key in your shell history; --key-stdin does not", .{});
        break :key key;
    } else try ctx.readSecret("API key");
    return Credential.fromApiKey(ctx.arena, key) catch |err| switch (err) {
        error.OutOfMemory => |oom| oom,
        error.InvalidApiKey => ctx.fail("this is not a valid API key; it starts with 'wx3_'", .{}),
    };
}

fn readClientSecret(ctx: *Invocation) Error!Credential {
    const client_id = ctx.args.flag("client-id") orelse return ctx.failUsage("--client-id is missing", .{});
    if (!ctx.args.has("client-secret-stdin")) {
        return ctx.failUsage("--client-secret-stdin is missing", .{});
    }
    const credential: Credential = .{ .client_id = client_id, .client_secret = try ctx.readSecret("Client secret") };
    if (!credential.isWellFormed()) {
        return ctx.fail("the client id and secret must not hold spaces or be empty", .{});
    }
    return credential;
}

fn register(ctx: *Invocation, url: EngineUrl) Error!Credential {
    const token = try ctx.readSecret("Registration token");
    const description = ctx.args.flag("description") orelse try defaultDescription(ctx);
    var options: std.json.ObjectMap = .empty;
    try options.put(ctx.arena, "registrationToken", .{ .string = token });

    if (url.is_exposed) {
        try ctx.warn("{s} is not encrypted: others on the network can read the registration token", .{url.text});
    }
    const engine = try ctx.client(url, null);
    const value = switch (try engine.callGateway(ctx.arena, "registerClient", &.{ .{ .string = description }, .{ .object = options } })) {
        .ok => |value| value,
        .failure => |failure| return ctx.failCall(failure),
    };
    const Registered = struct { clientId: []const u8, clientSecret: []const u8 };
    const registered = try ctx.read(Registered, value, "the registration holds no credential");
    const credential: Credential = .{ .client_id = registered.clientId, .client_secret = registered.clientSecret };
    if (!credential.isWellFormed()) {
        return ctx.failCall(.{ .protocol = "the registration holds no usable credential" });
    }
    return credential;
}

/// Dated, so that one registration can be told from another in the engine's list.
fn defaultDescription(ctx: *Invocation) Error![]const u8 {
    const now = try date.formatIso(ctx.arena, ctx.host.clock.nowMs()) orelse return "woofx3 CLI";
    return std.fmt.allocPrint(ctx.arena, "woofx3 CLI, {s}", .{now[0.."YYYY-MM-DD".len]});
}

fn verify(ctx: *Invocation, url: EngineUrl, credential: Credential) Error!void {
    const engine = try ctx.client(url, credential);
    switch (try engine.callSession(ctx.arena, credential, "getEngineInfo", &.{})) {
        .ok => {},
        // The engine only weighs a key's permissions once it has accepted the key.
        .failure => |failure| if (failure != .scope_refused) {
            return ctx.failCall(failure);
        },
    }
}

fn logout(ctx: *Invocation) Error!void {
    const request = try ctx.targetRequest();
    const config = try ctx.loadConfig();
    const context = request.namedContext() orelse config.currentContext orelse {
        return ctx.fail("no context is selected; name one with --context", .{});
    };
    const credentials = try ctx.loadCredentials();
    if (credentials.find(context) == null) {
        return ctx.note("not signed in as context '{s}'", .{context});
    }
    try ctx.saveCredentials(try credentials.without(ctx.arena, context));
    try ctx.note("signed out of context '{s}'; the engine still accepts the credential until it is revoked there", .{context});
}

const SignIn = enum { accepted, refused, missing, unknown };

fn status(ctx: *Invocation) Error!void {
    const target = try ctx.resolveTarget();
    const engine = try ctx.client(target.url, target.credential);

    var version: ?[]const u8 = null;
    var sign_in: SignIn = if (target.credential == null) .missing else .unknown;
    const ping = try engine.callGateway(ctx.arena, "ping", &.{});
    var problem: ?Failure = if (ping == .failure) ping.failure else null;
    if (problem == null) {
        if (target.credential) |credential| {
            switch (try engine.callSession(ctx.arena, credential, "getEngineInfo", &.{})) {
                .ok => |info| {
                    sign_in = .accepted;
                    version = versionOf(info);
                },
                .failure => |failure| switch (failure) {
                    .scope_refused => sign_in = .accepted,
                    .authentication_refused => {
                        sign_in = .refused;
                        problem = failure;
                    },
                    else => problem = failure,
                },
            }
        }
    }

    const shown = .{
        .context = target.context,
        .engineUrl = target.url.text,
        .reachable = ping == .ok,
        .version = version,
        .signIn = sign_in,
    };
    try ctx.printTable(shown, &.{ "FIELD", "VALUE" }, &.{
        &.{ "context", shown.context orelse "-" },
        &.{ "engineUrl", shown.engineUrl },
        &.{ "reachable", if (shown.reachable) "true" else "false" },
        &.{ "version", shown.version orelse "-" },
        &.{ "signIn", @tagName(shown.signIn) },
    });
    if (problem) |failure| {
        return ctx.failCall(failure);
    }
    if (sign_in == .missing) {
        return ctx.fail("not signed in; run 'woofx3 auth login'", .{});
    }
}

fn versionOf(info: Value) ?[]const u8 {
    if (info != .object) {
        return null;
    }
    const version = info.object.get("version") orelse return null;
    return if (version == .string) version.string else null;
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const Reply = @import("../rpc/transport.zig").Transport.Reply;

const test_url = "https://engine.example.com";
const test_id: [32]u8 = @splat('a');
const test_secret: [64]u8 = @splat('b');
const test_key = "wx3_" ++ test_id ++ "_" ++ test_secret;
const accepted: Reply = .{ .messages = "[\"resolve\",2,{\"version\":\"v1.2.3\"}]" };
const refused: Reply = .{ .messages = "[\"reject\",2,[\"error\",\"Error\",\"AuthenticationRefused: Invalid client credentials\"]]" };
const out_of_scope: Reply = .{ .messages = "[\"reject\",2,[\"error\",\"Error\",\"ScopeRefused: needs engine:read\"]]" };
const pong: Reply = .{ .messages = "[\"resolve\",1,{\"status\":\"ok\"}]" };

fn savedCredentials(harness: *Harness) !store.Credentials {
    const saved: store.Store = .{ .io = testing.io, .dir_path = harness.env.get("WOOFX3_CONFIG_DIR").? };
    var diagnostic: store.Diagnostic = .{};
    return saved.loadCredentials(harness.arena(), &diagnostic);
}

test "login with a key verifies, saves and becomes current" {
    var harness: Harness = undefined;
    try harness.init(&.{ accepted, pong, accepted });
    defer harness.deinit();
    harness.secret = test_key;
    try harness.run(.ok, &.{ "auth", "login", "--engine-url", test_url, "--key-stdin" });
    try harness.expectStderrHas("signed in to https://engine.example.com as context 'default'");
    try testing.expectEqualStrings(&test_secret, (try savedCredentials(&harness)).find("default").?.client_secret);

    try harness.run(.ok, &.{ "auth", "status" });
    try harness.expectStdout(
        \\FIELD      VALUE
        \\context    default
        \\engineUrl  https://engine.example.com
        \\reachable  true
        \\version    v1.2.3
        \\signIn     accepted
        \\
    );
}

test "login never prints the secret" {
    var harness: Harness = undefined;
    try harness.init(&.{refused});
    defer harness.deinit();
    try harness.run(.failure, &.{ "auth", "login", "--engine-url", test_url, "--key", test_key });
    try harness.expectStderrHas("warning: --key leaves the key in your shell history");
    try harness.expectStderrHas("the engine refused the credential");
    try testing.expect(std.mem.find(u8, harness.stderr.written(), &test_secret) == null);
    try testing.expectEqual(null, (try savedCredentials(&harness)).find("default"));
}

test "login accepts a key without permission to read engine info" {
    var harness: Harness = undefined;
    try harness.init(&.{out_of_scope});
    defer harness.deinit();
    harness.secret = test_key;
    try harness.run(.ok, &.{ "auth", "login", "--engine-url", test_url, "--key-stdin" });
}

test "login with a client id and secret" {
    var harness: Harness = undefined;
    try harness.init(&.{accepted});
    defer harness.deinit();
    harness.secret = "client secret";
    const argv = [_][]const u8{ "auth", "login", "--context", "work", "--engine-url", test_url, "--client-id", "c1", "--client-secret-stdin" };
    try harness.run(.failure, &argv);
    try harness.expectStderrHas("must not hold spaces");
    harness.secret = "client-secret";
    try harness.run(.ok, &argv);
    try testing.expectEqualStrings("c1", (try savedCredentials(&harness)).find("work").?.client_id);
}

test "login with a registration token saves the credential before trying it" {
    const registered: Reply = .{ .messages = "[\"resolve\",1,{\"clientId\":\"new-id\",\"clientSecret\":\"new-secret\"}]" };
    var harness: Harness = undefined;
    try harness.init(&.{ registered, .{ .failure = .timeout } });
    defer harness.deinit();
    harness.secret = "token-1";
    try harness.run(.failure, &.{ "auth", "login", "--engine-url", test_url, "--registration-token-stdin" });
    try testing.expectEqualStrings(
        \\["push",["pipeline",0,["registerClient"],["woofx3 CLI, 2026-12-31",{"registrationToken":"token-1"}]]]
        \\["pull",1]
    , harness.engine.requests.items[0]);
    try harness.expectStderrHas("registered with the engine; the credential is saved");
    try testing.expectEqualStrings("new-secret", (try savedCredentials(&harness)).find("default").?.client_secret);
}

test "a refused registration saves nothing" {
    const reply: Reply = .{ .messages = "[\"reject\",1,[\"error\",\"Error\",\"RegistrationRefused: The registration token does not match this engine's.\"]]" };
    var harness: Harness = undefined;
    try harness.init(&.{reply});
    defer harness.deinit();
    harness.secret = "token-1";
    try harness.run(.failure, &.{ "auth", "login", "--engine-url", test_url, "--registration-token-stdin", "--description", "laptop" });
    try harness.expectStderrHas("does not match this engine's");
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "[\"laptop\",") != null);
    try testing.expectEqual(0, (try savedCredentials(&harness)).credentials.len);
}

test "login refuses an unclear command line before sending anything" {
    const cases = [_]struct { argv: []const []const u8, exit: @import("../cli/app.zig").ExitCode = .usage, reason: []const u8 }{
        .{ .argv = &.{ "--engine-url", test_url }, .reason = "choose a way to sign in" },
        .{ .argv = &.{ "--engine-url", test_url, "--key-stdin", "--registration-token-stdin" }, .reason = "choose only one way" },
        .{ .argv = &.{ "--engine-url", test_url, "--key-stdin", "--key", "k" }, .reason = "either --key or --key-stdin" },
        .{ .argv = &.{ "--engine-url", test_url, "--key-stdin", "--description", "x" }, .reason = "--description only goes with" },
        .{ .argv = &.{ "--engine-url", test_url, "--key-stdin", "--read-only" }, .reason = "only go with --device" },
        .{ .argv = &.{ "--engine-url", test_url, "--device", "--key-stdin" }, .reason = "choose only one way" },
        .{ .argv = &.{ "--device", "--scope", "stream:write" }, .reason = "no scope 'stream:write'" },
        .{ .argv = &.{ "--device", "--description", " \x1b" }, .reason = "--description needs some text" },
        .{ .argv = &.{ "--engine-url", test_url, "--client-secret-stdin" }, .reason = "--client-id is missing" },
        .{ .argv = &.{ "--engine-url", test_url, "--client-id", "c1" }, .reason = "--client-secret-stdin is missing" },
        .{ .argv = &.{ "--context", "new", "--key-stdin" }, .reason = "--engine-url is missing: context 'new'" },
        .{ .argv = &.{ "--key-stdin", "--engine-url", "https://other.example.com" }, .exit = .failure, .reason = "name one for the new engine" },
        .{ .argv = &.{"--key-stdin"}, .exit = .failure, .reason = "nothing was entered" },
        .{ .argv = &.{ "--key", "hunter2" }, .exit = .failure, .reason = "not a valid API key" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        try harness.signIn("home", test_url);
        const argv = try std.mem.concat(harness.arena(), []const u8, &.{ &.{ "auth", "login" }, case.argv });
        try harness.run(case.exit, argv);
        try harness.expectStderrHas(case.reason);
        try testing.expect(std.mem.find(u8, harness.stderr.written(), "hunter2") == null);
    }
}

test "logout forgets the credential and keeps the context" {
    var harness: Harness = undefined;
    try harness.init(&.{pong});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "auth", "logout" });
    try testing.expectEqual(0, (try savedCredentials(&harness)).credentials.len);
    try harness.run(.ok, &.{ "auth", "logout" });
    try harness.expectStderrHas("not signed in as context 'home'");
    try harness.run(.failure, &.{ "auth", "status", "--output", "json" });
    try harness.expectStdout(
        \\{
        \\  "context": "home",
        \\  "engineUrl": "https://engine.example.com",
        \\  "reachable": true,
        \\  "version": null,
        \\  "signIn": "missing"
        \\}
        \\
    );
}

test "status tells a refused sign-in from an unreachable engine" {
    const cases = [_]struct { replies: []const Reply, reachable: []const u8, sign_in: []const u8 }{
        .{ .replies = &.{ pong, refused }, .reachable = "reachable  true", .sign_in = "signIn     refused" },
        .{ .replies = &.{ pong, .{ .failure = .timeout } }, .reachable = "reachable  true", .sign_in = "signIn     unknown" },
        .{ .replies = &.{.{ .failure = .timeout }}, .reachable = "reachable  false", .sign_in = "signIn     unknown" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(case.replies);
        defer harness.deinit();
        try harness.signIn("home", test_url);
        try harness.run(.failure, &.{ "auth", "status" });
        try testing.expect(std.mem.find(u8, harness.stdout.written(), case.reachable) != null);
        try testing.expect(std.mem.find(u8, harness.stdout.written(), case.sign_in) != null);
        try testing.expect(std.mem.find(u8, harness.stdout.written(), "secret-1") == null);
    }
}

test "an environment with a URL and a key needs no saved files" {
    var harness: Harness = undefined;
    try harness.init(&.{accepted});
    defer harness.deinit();
    _ = harness.env.swapRemove("WOOFX3_CONFIG_DIR");
    try harness.env.put("WOOFX3_ENGINE_URL", test_url);
    try harness.env.put("WOOFX3_API_KEY", test_key);
    try harness.run(.ok, &.{ "engine", "info" });
    try harness.run(.failure, &.{ "context", "list" });
    try harness.expectStderrHas("set WOOFX3_CONFIG_DIR");
}
