//! Everything a command handler may use. Handlers get it all from here and
//! touch no globals, so a test can run one against fakes.

const std = @import("std");
const builtin = @import("builtin");
const output = @import("output.zig");
const spec = @import("spec.zig");
const store_module = @import("../config/store.zig");
const target_module = @import("../config/target.zig");
const Args = @import("parse.zig").Args;
const Client = @import("../rpc/client.zig").Client;
const Credential = @import("../config/credential.zig").Credential;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Failure = @import("../rpc/failure.zig").Failure;
const SecretReader = @import("secret_reader.zig").SecretReader;
const Transport = @import("../rpc/transport.zig").Transport;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Error = spec.Error;
const Store = store_module.Store;
const Target = target_module.Target;
const Value = std.json.Value;
const Writer = std.Io.Writer;

/// The time of day, so a test can choose it.
pub const Clock = struct {
    context: *const anyopaque,
    nowMsFn: *const fn (context: *const anyopaque) i64,

    /// Milliseconds since the Unix epoch.
    pub fn nowMs(clock: Clock) i64 {
        return clock.nowMsFn(clock.context);
    }
};

/// What a process has, as opposed to what one command line asks for.
pub const Host = struct {
    /// Thread-safe, for a command that runs on and must free as it goes.
    gpa: Allocator,
    io: std.Io,
    env: *const Environ.Map,
    /// Results only, so that they can be piped.
    stdout: *Writer,
    /// Everything said to the person: errors, warnings, confirmations.
    stderr: *Writer,
    secrets: SecretReader,
    clock: Clock,
    transport: Transport,
};

pub const Invocation = struct {
    /// Freed when the command ends; nothing in it needs freeing before.
    arena: Allocator,
    host: Host,
    args: Args,
    format: output.Format,

    // Talking to the engine.

    /// Calls a method of the engine's API with the active credential. A failed
    /// call is reported and ends the command.
    pub fn call(ctx: *Invocation, method: []const u8, args: []const Value) Error!Value {
        const target = try ctx.resolveTarget();
        const credential = target.credential orelse return ctx.failNotSignedIn(target);
        const engine = try ctx.client(target.url, credential);
        return switch (try engine.callSession(ctx.arena, credential, method, args)) {
            .ok => |value| value,
            .failure => |failure| ctx.failCall(failure),
        };
    }

    /// Calls a method of the engine's gateway, which needs no credential.
    pub fn callGateway(ctx: *Invocation, method: []const u8, args: []const Value) Error!Value {
        const target = try ctx.resolveTarget();
        const engine = try ctx.client(target.url, null);
        return switch (try engine.callGateway(ctx.arena, method, args)) {
            .ok => |value| value,
            .failure => |failure| ctx.failCall(failure),
        };
    }

    /// A client for a command that handles failures itself. Warns when
    /// `credential` would cross the network unencrypted.
    pub fn client(ctx: *Invocation, url: EngineUrl, credential: ?Credential) Error!Client {
        if (credential != null and url.is_exposed) {
            try ctx.warn("{s} is not encrypted: others on the network can read your credential; use https if you can", .{url.text});
        }
        return .{ .transport = ctx.host.transport, .url = url };
    }

    /// The engine and credential selected by flags, environment and config.
    pub fn resolveTarget(ctx: *Invocation) Error!Target {
        const request = try ctx.targetRequest();
        // A job that brings its own URL and key must not trip over a missing
        // home directory or somebody else's config.
        const is_self_contained = request.isSelfContained();
        const config: store_module.Config = if (is_self_contained) .{} else try ctx.loadConfig();
        const credentials: store_module.Credentials = if (is_self_contained) .{} else try ctx.loadCredentials();
        var diagnostic: store_module.Diagnostic = .{};
        return Target.resolve(ctx.arena, request, config, credentials, &diagnostic) catch |err| ctx.failStore(err, diagnostic);
    }

    pub fn targetRequest(ctx: *Invocation) Error!target_module.Request {
        var diagnostic: store_module.Diagnostic = .{};
        return target_module.Request.init(
            ctx.arena,
            ctx.args.flag("context"),
            ctx.args.flag("engine-url"),
            ctx.host.env,
            &diagnostic,
        ) catch |err| ctx.failStore(err, diagnostic);
    }

    pub fn parseUrl(ctx: *Invocation, text: []const u8) Error!EngineUrl {
        var diagnostic: store_module.Diagnostic = .{};
        return target_module.parseUrl(ctx.arena, text, &diagnostic) catch |err| ctx.failStore(err, diagnostic);
    }

    // Saved engines and credentials.

    pub fn loadConfig(ctx: *Invocation) Error!store_module.Config {
        var diagnostic: store_module.Diagnostic = .{};
        const store = try ctx.openStore();
        return store.loadConfig(ctx.arena, &diagnostic) catch |err| ctx.failStore(err, diagnostic);
    }

    pub fn loadCredentials(ctx: *Invocation) Error!store_module.Credentials {
        var diagnostic: store_module.Diagnostic = .{};
        const store = try ctx.openStore();
        return store.loadCredentials(ctx.arena, &diagnostic) catch |err| ctx.failStore(err, diagnostic);
    }

    pub fn saveConfig(ctx: *Invocation, config: store_module.Config) Error!void {
        var diagnostic: store_module.Diagnostic = .{};
        const store = try ctx.openStore();
        store.saveConfig(ctx.arena, config, &diagnostic) catch |err| return ctx.failStore(err, diagnostic);
    }

    pub fn saveCredentials(ctx: *Invocation, credentials: store_module.Credentials) Error!void {
        var diagnostic: store_module.Diagnostic = .{};
        const store = try ctx.openStore();
        store.saveCredentials(ctx.arena, credentials, &diagnostic) catch |err| return ctx.failStore(err, diagnostic);
    }

    fn openStore(ctx: *Invocation) Error!Store {
        const dir_path = try store_module.configDir(ctx.arena, ctx.host.env, builtin.os.tag) orelse {
            return ctx.fail("cannot tell where to keep settings; set WOOFX3_CONFIG_DIR", .{});
        };
        return .{ .io = ctx.host.io, .dir_path = dir_path };
    }

    /// Reads one secret from a pipe, or asks for it without echo on a terminal.
    pub fn readSecret(ctx: *Invocation, prompt: []const u8) Error![]const u8 {
        return ctx.host.secrets.read(ctx.arena, ctx.host.stderr, prompt) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => |known| known,
            error.Blank => ctx.fail("nothing was entered", .{}),
            error.TooLong => ctx.fail("the input is too long", .{}),
            error.Interrupted => ctx.fail("canceled", .{}),
            error.ReadFailed => ctx.fail("cannot read the input", .{}),
        };
    }

    // Printing results.

    /// Prints any value as JSON, whatever the output format.
    pub fn printJson(ctx: *Invocation, value: anytype) Error!void {
        try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, ctx.host.stdout);
        try ctx.host.stdout.writeByte('\n');
    }

    /// Prints `rows` as a table, or `value` with `--output json`.
    pub fn printTable(ctx: *Invocation, value: anytype, headers: []const []const u8, rows: []const []const []const u8) Error!void {
        switch (ctx.format) {
            .json => try ctx.printJson(value),
            .table => try output.writeTable(ctx.arena, ctx.host.stdout, headers, rows),
        }
    }

    /// Prints the fields of one object, one per line. A result that is not an
    /// object is printed as JSON.
    pub fn printObject(ctx: *Invocation, value: Value) Error!void {
        if (value != .object) {
            return ctx.printJson(value);
        }
        const object = value.object;
        const rows = try ctx.arena.alloc([]const []const u8, object.count());
        for (rows, object.keys(), object.values()) |*row, key, item| {
            row.* = try ctx.arena.dupe([]const u8, &.{ key, try output.cellText(ctx.arena, item) });
        }
        return ctx.printTable(value, &.{ "FIELD", "VALUE" }, rows);
    }

    // Talking to the person.

    /// Confirms something done. Goes to stderr, so results stay clean.
    pub fn note(ctx: *Invocation, comptime format: []const u8, args: anytype) Error!void {
        try ctx.host.stderr.print(format ++ "\n", args);
    }

    pub fn warn(ctx: *Invocation, comptime format: []const u8, args: anytype) Error!void {
        try ctx.host.stderr.print("warning: " ++ format ++ "\n", args);
    }

    /// Reports why the command failed. Use as `return ctx.fail(...)`.
    pub fn fail(ctx: *Invocation, comptime format: []const u8, args: anytype) Error {
        try ctx.host.stderr.print("error: " ++ format ++ "\n", args);
        return error.Failed;
    }

    /// Reports a wrong command line the parser could not see was wrong.
    pub fn failUsage(ctx: *Invocation, comptime format: []const u8, args: anytype) Error {
        try ctx.host.stderr.print("error: " ++ format ++ "\n", args);
        return error.Usage;
    }

    pub fn failCall(ctx: *Invocation, failure: Failure) Error {
        try ctx.host.stderr.writeAll("error: ");
        try failure.write(ctx.host.stderr, ctx.args.has("verbose"));
        try ctx.host.stderr.writeByte('\n');
        return error.Failed;
    }

    fn failNotSignedIn(ctx: *Invocation, target: Target) Error {
        if (target.context) |name| {
            return ctx.fail("not signed in to {s} as context '{s}'; run 'woofx3 auth login'", .{ target.url.text, name });
        }
        return ctx.fail("not signed in to {s}; run 'woofx3 auth login' or set WOOFX3_API_KEY", .{target.url.text});
    }

    fn failStore(ctx: *Invocation, err: store_module.Error, diagnostic: store_module.Diagnostic) Error {
        return switch (err) {
            error.OutOfMemory => |oom| oom,
            error.Unusable => ctx.fail("{s}", .{diagnostic.message}),
        };
    }
};
