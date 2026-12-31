//! Runs real command lines against a scripted engine, a temporary config
//! directory and a fixed clock.

const std = @import("std");
const app = @import("../cli/app.zig");
const commands = @import("../commands/table.zig");
const Clock = @import("../cli/invocation.zig").Clock;
const FakeTransport = @import("fake_transport.zig").FakeTransport;
const Host = @import("../cli/invocation.zig").Host;
const secret_reader = @import("../cli/secret_reader.zig");
const Transport = @import("../rpc/transport.zig").Transport;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

pub const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    /// `WOOFX3_CONFIG_DIR` points into `tmp`; add variables as a test needs.
    env: std.process.Environ.Map,
    /// What the last `run` printed.
    stdout: Writer.Allocating,
    stderr: Writer.Allocating,
    engine: FakeTransport,
    /// What a secret prompt or a piped stdin yields.
    secret: []const u8 = "",
    now_ms: i64 = 1_798_675_200_000,

    /// `replies` answer the engine calls in order; a call beyond them panics.
    pub fn init(harness: *Harness, replies: []const Transport.Reply) !void {
        harness.* = .{
            .arena_state = .init(testing.allocator),
            .tmp = testing.tmpDir(.{}),
            .env = undefined,
            .stdout = undefined,
            .stderr = undefined,
            .engine = undefined,
        };
        harness.env = .init(harness.arena());
        harness.stdout = .init(harness.arena());
        harness.stderr = .init(harness.arena());
        harness.engine = .init(harness.arena(), replies);
        try harness.env.put("WOOFX3_CONFIG_DIR", try harness.configPath("config"));
    }

    pub fn deinit(harness: *Harness) void {
        harness.tmp.cleanup();
        harness.arena_state.deinit();
    }

    pub fn arena(harness: *Harness) Allocator {
        return harness.arena_state.allocator();
    }

    pub fn configPath(harness: *Harness, name: []const u8) ![]const u8 {
        return std.fs.path.join(harness.arena(), &.{ testing.TmpDir.parent_dir_path, &harness.tmp.sub_path, name });
    }

    pub fn host(harness: *Harness) Host {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .env = &harness.env,
            .stdout = &harness.stdout.writer,
            .stderr = &harness.stderr.writer,
            .secrets = .{ .context = harness, .readFn = readSecret },
            .clock = .{ .context = harness, .nowMsFn = nowMs },
            .transport = harness.engine.transport(),
        };
    }

    /// Runs one command line of the real tool, and expects this exit code.
    pub fn run(harness: *Harness, expected: app.ExitCode, argv: []const []const u8) !void {
        harness.stdout.clearRetainingCapacity();
        harness.stderr.clearRetainingCapacity();
        const actual = try app.run(harness.arena(), harness.host(), &commands.nouns, argv);
        testing.expectEqual(expected, actual) catch |err| {
            std.debug.print("stderr: {s}\n", .{harness.stderr.written()});
            return err;
        };
    }

    pub fn expectStdout(harness: *Harness, expected: []const u8) !void {
        try testing.expectEqualStrings(expected, harness.stdout.written());
    }

    pub fn expectStderrHas(harness: *Harness, part: []const u8) !void {
        if (std.mem.find(u8, harness.stderr.written(), part) == null) {
            std.debug.print("missing: {s}\nstderr: {s}\n", .{ part, harness.stderr.written() });
            return error.TestExpectedText;
        }
    }

    /// Saves a signed-in context and makes it current.
    pub fn signIn(harness: *Harness, name: []const u8, url: []const u8) !void {
        const store_module = @import("../config/store.zig");
        const store: store_module.Store = .{ .io = testing.io, .dir_path = harness.env.get("WOOFX3_CONFIG_DIR").? };
        var diagnostic: store_module.Diagnostic = .{};
        var config = try (store_module.Config{}).with(harness.arena(), .{ .name = name, .engineUrl = url });
        config.currentContext = name;
        try store.saveConfig(harness.arena(), config, &diagnostic);
        const credential: @import("../config/credential.zig").Credential = .{ .client_id = "client-1", .client_secret = "secret-1" };
        const credentials = try (store_module.Credentials{}).with(harness.arena(), name, credential);
        try store.saveCredentials(harness.arena(), credentials, &diagnostic);
    }

    fn readSecret(context: *anyopaque, _: Allocator, _: *Writer, _: []const u8) secret_reader.Error![]const u8 {
        const harness: *Harness = @ptrCast(@alignCast(context));
        return harness.secret;
    }

    fn nowMs(context: *const anyopaque) i64 {
        const harness: *const Harness = @ptrCast(@alignCast(context));
        return harness.now_ms;
    }
};
