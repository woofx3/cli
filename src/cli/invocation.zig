//! Everything a command handler may use. Handlers get it all from here and
//! touch no globals, so a test can run one against fakes.

const std = @import("std");
const builtin = @import("builtin");
const output = @import("output.zig");
const spec = @import("spec.zig");
const store_module = @import("../config/store.zig");
const target_module = @import("../config/target.zig");
const Answers = @import("confirm.zig").Answers;
const Args = @import("parse.zig").Args;
const Client = @import("../rpc/client.zig").Client;
const Credential = @import("../config/credential.zig").Credential;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Failure = @import("../rpc/failure.zig").Failure;
const Result = @import("../rpc/client.zig").Result;
const SecretReader = @import("secret_reader.zig").SecretReader;
const Transport = @import("../rpc/transport.zig").Transport;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Error = spec.Error;
const Store = store_module.Store;
const Target = target_module.Target;
const Value = std.json.Value;
const Writer = std.Io.Writer;

/// The time of day and the passing of time, so a test can choose both.
pub const Clock = struct {
    context: *anyopaque,
    nowMsFn: *const fn (context: *anyopaque) i64,
    sleepMsFn: *const fn (context: *anyopaque, ms: u32) error{Canceled}!void,
    catchInterruptFn: *const fn (context: *anyopaque) void,

    /// Milliseconds since the Unix epoch.
    pub fn nowMs(clock: Clock) i64 {
        return clock.nowMsFn(clock.context);
    }

    /// Waits. Canceled when the command should stop instead of going on.
    pub fn sleepMs(clock: Clock, ms: u32) error{Canceled}!void {
        return clock.sleepMsFn(clock.context, ms);
    }

    /// From here on Ctrl-C ends the current or the next wait as canceled,
    /// instead of ending the process, for a command that has to tidy up. A
    /// second Ctrl-C still ends the process.
    pub fn catchInterrupt(clock: Clock) void {
        clock.catchInterruptFn(clock.context);
    }
};

/// Random bytes fit for a secret, so a test can choose them.
pub const Entropy = struct {
    context: *anyopaque,
    fillFn: *const fn (context: *anyopaque, buffer: []u8) error{Unavailable}!void,

    pub fn fill(entropy: Entropy, buffer: []u8) error{Unavailable}!void {
        return entropy.fillFn(entropy.context, buffer);
    }
};

/// What a process has, as opposed to what one command line asks for.
pub const Host = struct {
    io: std.Io,
    /// For memory to free before the command ends, as in a loop without an end.
    /// Thread-safe.
    gpa: Allocator,
    env: *const Environ.Map,
    /// What this computer is called. Null when it does not say.
    host_name: ?[]const u8,
    /// Results only, so that they can be piped.
    stdout: *Writer,
    /// Everything said to the person: errors, warnings, confirmations.
    stderr: *Writer,
    secrets: SecretReader,
    answers: Answers,
    clock: Clock,
    entropy: Entropy,
    transport: Transport,
};

/// One engine and the credential to call it with.
pub const Session = struct {
    client: Client,
    credential: Credential,

    pub fn call(self: Session, arena: Allocator, method: []const u8, args: []const Value) Allocator.Error!Result {
        return self.client.callSession(arena, self.credential, method, args);
    }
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
        return switch (try ctx.tryCall(method, args)) {
            .ok => |value| value,
            .failure => |failure| ctx.failCall(failure),
        };
    }

    /// Calls a method as `call` does, for a command with its own words for a failure.
    pub fn tryCall(ctx: *Invocation, method: []const u8, args: []const Value) Error!Result {
        const current = try ctx.session();
        return current.call(ctx.arena, method, args);
    }

    /// The active engine and credential, for a command that calls repeatedly.
    pub fn session(ctx: *Invocation) Error!Session {
        const target = try ctx.resolveTarget();
        const credential = target.credential orelse return ctx.failNotSignedIn(target);
        return .{ .client = try ctx.client(target.url, credential), .credential = credential };
    }

    /// `fields`, a struct, as an argument for a call. Null fields are left out.
    pub fn argument(ctx: *Invocation, fields: anytype) Error!Value {
        const text = try std.json.Stringify.valueAlloc(ctx.arena, fields, .{ .emit_null_optional_fields = false });
        return std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => |oom| oom,
            else => unreachable, // written just above
        };
    }

    /// Reads a result as `T`, which names the fields the command relies on.
    /// `problem` says what is wrong with a result that is anything else.
    pub fn read(ctx: *Invocation, comptime T: type, value: Value, problem: []const u8) Error!T {
        return std.json.parseFromValueLeaky(T, ctx.arena, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => |oom| oom,
            else => ctx.failCall(.{ .protocol = problem }),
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

    // Reading what the person gave.

    /// The value of `spec.limit_flag`. The engine checks its upper bound.
    pub fn limit(ctx: *Invocation) Error!?u32 {
        const text = ctx.args.flag(spec.limit_flag.name) orelse return null;
        const number = std.fmt.parseInt(u32, text, 10) catch 0;
        return if (number > 0) number else ctx.failUsage("--limit must be a whole number above 0", .{});
    }

    /// Reads a file the person named, of at most `max_bytes`.
    pub fn readFile(ctx: *Invocation, path: []const u8, max_bytes: usize) Error![]const u8 {
        // A file as large as the limit already counts as too long.
        return std.Io.Dir.cwd().readFileAlloc(ctx.host.io, path, ctx.arena, .limited(max_bytes + 1)) catch |err| switch (err) {
            error.OutOfMemory => |oom| oom,
            error.FileNotFound => ctx.fail("there is no file '{s}'", .{path}),
            error.StreamTooLong => ctx.fail("'{s}' is larger than {d} MiB, the most this command sends", .{ path, max_bytes / (1024 * 1024) }),
            else => ctx.fail("cannot read '{s}': {s}", .{ path, @errorName(err) }),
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

    /// Prints the named fields of one object as `printObject` does, leaving out
    /// those it lacks. All of them with `--output json`.
    pub fn printFields(ctx: *Invocation, value: Value, fields: []const []const u8) Error!void {
        if (value != .object) {
            return ctx.failCall(.{ .protocol = "the result is not an object" });
        }
        var rows: std.ArrayList([]const []const u8) = .empty;
        for (fields) |field| {
            const item = value.object.get(field) orelse continue;
            try rows.append(ctx.arena, try ctx.arena.dupe([]const u8, &.{ field, try output.cellText(ctx.arena, item) }));
        }
        return ctx.printTable(value, &.{ "FIELD", "VALUE" }, rows.items);
    }

    /// Prints a list of objects as a table. The list is the result itself, or
    /// its field `list_field`.
    pub fn printList(ctx: *Invocation, value: Value, list_field: ?[]const u8, columns: []const output.Column) Error!void {
        const items = try ctx.objects(value, list_field);
        const headers = try ctx.arena.alloc([]const u8, columns.len);
        for (headers, columns) |*header, column| {
            header.* = column.header;
        }
        const rows = try ctx.arena.alloc([]const []const u8, items.len);
        for (rows, items) |*row, item| {
            row.* = try output.columnRow(ctx.arena, item, columns);
        }
        return ctx.printTable(value, headers, rows);
    }

    /// The objects in a result that is a list, or in its field `list_field`.
    pub fn objects(ctx: *Invocation, value: Value, list_field: ?[]const u8) Error![]const std.json.ObjectMap {
        const list = if (list_field) |field| list: {
            break :list if (value == .object) value.object.get(field) orelse .null else .null;
        } else value;
        if (list != .array) {
            return ctx.failCall(.{ .protocol = "the result is not a list" });
        }
        const items = try ctx.arena.alloc(std.json.ObjectMap, list.array.items.len);
        for (items, list.array.items) |*object, item| {
            if (item != .object) {
                return ctx.failCall(.{ .protocol = "the result is not a list of objects" });
            }
            object.* = item.object;
        }
        return items;
    }

    /// Says what a command changed, or prints the engine's own answer with
    /// `--output json`.
    pub fn printDone(ctx: *Invocation, value: Value, comptime format: []const u8, args: anytype) Error!void {
        switch (ctx.format) {
            .json => try ctx.printJson(value),
            .table => try ctx.note(format, args),
        }
    }

    // Talking to the person. Text from an engine goes in as "{f}" of
    // `safe_text.safe`.

    /// Confirms something done. Goes to stderr, so results stay clean.
    pub fn note(ctx: *Invocation, comptime format: []const u8, args: anytype) Error!void {
        try ctx.host.stderr.print(format ++ "\n", args);
    }

    pub fn warn(ctx: *Invocation, comptime format: []const u8, args: anytype) Error!void {
        try ctx.host.stderr.print("warning: " ++ format ++ "\n", args);
    }

    /// Says that a command which calls repeatedly goes on after `failure`. The
    /// caller says it once, not at every try while the engine is away.
    pub fn warnStillTrying(ctx: *Invocation, failure: Failure) Error!void {
        try ctx.host.stderr.writeAll("warning: ");
        try failure.write(ctx.host.stderr, false);
        try ctx.host.stderr.writeAll("; still trying\n");
        try ctx.host.stderr.flush();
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
