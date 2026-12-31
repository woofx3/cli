//! `woofx3 engine`: is it there, what is it, what can it do.

const std = @import("std");
const builtin = @import("builtin");
const confirm = @import("../cli/confirm.zig");
const registration_token = @import("../config/registration_token.zig");
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;

const file_flag: spec.Flag = .{ .name = "file", .value = "<path>", .summary = "The token file on this server" };

pub const noun: spec.Noun = .{
    .name = "engine",
    .summary = "Look at the engine itself",
    .action = .{ .verbs = &.{
        .{ .name = "ping", .summary = "Check that the engine answers; needs no sign-in", .run = ping },
        .{ .name = "info", .summary = "Show the engine's version and addresses", .scopes = &.{"engine:read"}, .run = info },
        .{ .name = "capabilities", .summary = "List the features the engine supports", .scopes = &.{"engine:read"}, .run = capabilities },
        .{
            .name = "token show",
            .summary = "Show the registration token; run on the engine's server",
            .flags = &.{file_flag},
            .run = showToken,
        },
        .{
            .name = "token rotate",
            .summary = "Replace the registration token; run on the engine's server",
            .flags = &.{ file_flag, confirm.yes_flag },
            .run = rotateToken,
        },
    } },
};

fn ping(ctx: *Invocation) spec.Error!void {
    try ctx.printObject(try ctx.callGateway("ping", &.{}));
}

fn info(ctx: *Invocation) spec.Error!void {
    try ctx.printObject(try ctx.call("getEngineInfo", &.{}));
}

fn capabilities(ctx: *Invocation) spec.Error!void {
    const value = try ctx.call("getEngineCapabilities", &.{});
    const Capabilities = struct { capabilities: []const []const u8 };
    const parsed = try ctx.read(Capabilities, value, "the capabilities are not a list of names");
    const rows = try ctx.arena.alloc([]const []const u8, parsed.capabilities.len);
    for (rows, parsed.capabilities) |*row, *capability| {
        row.* = capability[0..1];
    }
    try ctx.printTable(value, &.{"CAPABILITY"}, rows);
}

fn showToken(ctx: *Invocation) spec.Error!void {
    const path = try tokenPath(ctx);
    const token = registration_token.read(ctx.arena, ctx.host.io, path) catch |err| return failToken(ctx, path, err);
    try noteTokenFile(ctx, path);
    try printToken(ctx, token);
}

fn rotateToken(ctx: *Invocation) spec.Error!void {
    const path = try tokenPath(ctx);
    registration_token.checkReplaceable(ctx.host.io, path) catch |err| return failToken(ctx, path, err);
    try noteTokenFile(ctx, path);
    try confirm.confirm(ctx, "Replace the registration token? The old one stops working.", .{});

    var entropy: [registration_token.entropy_len]u8 = undefined;
    ctx.host.entropy.fill(&entropy) catch return ctx.fail("the system has no random numbers to make a token with", .{});
    const token = registration_token.generate(entropy);
    // Widened: Windows has no owner to keep, so no way to fail at it.
    registration_token.replace(ctx.host.io, path, &token) catch |err| return switch (@as(anyerror, err)) {
        error.OwnerNotKept => ctx.fail(
            "nothing was changed: the new file could not be given the owner of '{s}', so the engine might not read it; " ++
                "run this as that user, or with sudo",
            .{path},
        ),
        error.AccessDenied, error.PermissionDenied => ctx.fail(
            "nothing was changed: you may not replace '{s}'; run this as the user that owns it, or with sudo",
            .{path},
        ),
        else => ctx.fail("nothing was changed: cannot write '{s}': {s}", .{ path, @errorName(err) }),
    };
    try printToken(ctx, &token);
    try ctx.note("tools already connected keep working; new ones need this token", .{});
}

fn tokenPath(ctx: *Invocation) spec.Error![]const u8 {
    const flag = ctx.args.flag(file_flag.name);
    if (flag != null and flag.?.len == 0) {
        return ctx.failUsage("--file needs a path", .{});
    }
    return registration_token.path(ctx.arena, flag, ctx.host.env) catch |err| switch (err) {
        error.OutOfMemory => |oom| oom,
        error.RelativeDataDir => ctx.fail("WOOFX3_DATA_DIR must be a full path", .{}),
    };
}

/// Names the file in full, so nobody changes another engine's by being in the
/// wrong directory.
fn noteTokenFile(ctx: *Invocation, path: []const u8) spec.Error!void {
    const full = std.Io.Dir.cwd().realPathFileAlloc(ctx.host.io, path, ctx.arena) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        // Only the wording is lost: the file itself was just used.
        else => path,
    };
    try ctx.note("token file: {s}", .{full});
}

fn printToken(ctx: *Invocation, token: []const u8) spec.Error!void {
    switch (ctx.format) {
        .json => try ctx.printJson(.{ .registrationToken = token }),
        .table => try ctx.host.stdout.print("{s}\n", .{token}),
    }
}

fn failToken(ctx: *Invocation, path: []const u8, err: anyerror) spec.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => ctx.fail(
            "there is no token file '{s}'; the engine creates it when it first starts, and --file names another",
            .{path},
        ),
        error.AccessDenied, error.PermissionDenied => ctx.fail(
            "you may not read '{s}'; run this as the user that owns it, or with sudo",
            .{path},
        ),
        error.Blank => ctx.fail("'{s}' is empty, so the engine accepts no new registration", .{path}),
        error.NotAToken => ctx.fail("'{s}' does not hold a registration token", .{path}),
        error.NotAFile => ctx.fail("'{s}' is not a file", .{path}),
        error.IsLink => ctx.fail("'{s}' is a link; give --file the file it points to", .{path}),
        else => ctx.fail("cannot read '{s}': {s}", .{ path, @errorName(err) }),
    };
}

const testing = std.testing;
const max_token_file_bytes = 4096;
const Harness = @import("../testing/harness.zig").Harness;

test "ping needs no credential" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",1,{\"status\":\"ok\"}]" }});
    defer harness.deinit();
    try harness.run(.ok, &.{ "engine", "ping", "--engine-url", "https://engine.example.com" });
    try harness.expectStdout("FIELD   VALUE\nstatus  ok\n");
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "authenticate") == null);
}

test "info uses the saved credential" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,{\"version\":\"v1\",\"overlayPublicUrl\":\"\"}]" }});
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.ok, &.{ "engine", "info", "--output", "json" });
    try harness.expectStdout("{\n  \"version\": \"v1\",\n  \"overlayPublicUrl\": \"\"\n}\n");
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "[\"client-1\",\"secret-1\"]") != null);
}

test "info without a credential asks to sign in" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.run(.failure, &.{ "engine", "info", "--engine-url", "https://engine.example.com" });
    try harness.expectStderrHas("not signed in to https://engine.example.com");
}

test "a credential sent in the clear is warned about" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages = "[\"resolve\",2,{}]" }});
    defer harness.deinit();
    try harness.signIn("home", "http://engine.example.com");
    try harness.run(.ok, &.{ "engine", "info" });
    try harness.expectStderrHas("warning: http://engine.example.com is not encrypted");
}

test "capabilities lists one name per line" {
    const reply = "[\"resolve\",2,{\"schema\":1,\"capabilities\":[[\"alerts.replay\",\"clients.apiKeys\"]]}]";
    var harness: Harness = undefined;
    try harness.init(&.{ .{ .messages = reply }, .{ .messages = "[\"resolve\",2,{\"schema\":2}]" } });
    defer harness.deinit();
    try harness.signIn("home", "https://engine.example.com");
    try harness.run(.ok, &.{ "engine", "capabilities" });
    try harness.expectStdout("CAPABILITY\nalerts.replay\nclients.apiKeys\n");
    try harness.run(.failure, &.{ "engine", "capabilities" });
    try harness.expectStderrHas("unexpected reply from the engine");
}

test "token show prints only the token on stdout" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    const path = try harness.configPath("token");
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "hunter2-token\r\n" });
    try harness.run(.ok, &.{ "engine", "token", "show", "--file", path });
    try harness.expectStdout("hunter2-token\n");
    try harness.expectStderrHas("token file: ");
    try harness.run(.ok, &.{ "engine", "token", "show", "--file", path, "--output", "json" });
    try harness.expectStdout("{\n  \"registrationToken\": \"hunter2-token\"\n}\n");
    try harness.env.put("WOOFX3_REGISTRATION_TOKEN_FILE", path);
    try harness.run(.ok, &.{ "engine", "token", "show" });
    try harness.expectStdout("hunter2-token\n");
}

test "token show refuses a file without a token, and never quotes it" {
    const cases = [_]struct { data: ?[]const u8, reason: []const u8 }{
        .{ .data = null, .reason = "there is no token file" },
        .{ .data = "\n", .reason = "is empty" },
        .{ .data = "hunter2 hunter2\n", .reason = "does not hold a registration token" },
        .{ .data = "hunter2" ++ &@as([max_token_file_bytes]u8, @splat('x')), .reason = "does not hold a registration token" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{});
        defer harness.deinit();
        if (case.data) |data| {
            try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = data });
        }
        try harness.run(.failure, &.{ "engine", "token", "show", "--file", try harness.configPath("token") });
        try harness.expectStderrHas(case.reason);
        try harness.expectStdout("");
        try testing.expect(std.mem.find(u8, harness.stderr.written(), "hunter2") == null);
    }
}

test "token rotate asks, then replaces the file for its owner only" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    const path = try harness.configPath("secrets" ++ std.fs.path.sep_str ++ "token");
    try harness.tmp.dir.createDirPath(testing.io, "secrets");
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "secrets/token", .data = "hunter2\n" });

    harness.answer = "n";
    try harness.run(.failure, &.{ "engine", "token", "rotate", "--file", path });
    try harness.expectStdout("");

    harness.random_byte = 0xff;
    try harness.run(.ok, &.{ "engine", "token", "rotate", "--file", path, "--yes" });
    const token = &@as([42]u8, @splat('_')) ++ "8";
    try harness.expectStdout(token ++ "\n");
    try harness.expectStderrHas("tools already connected keep working");
    try testing.expect(std.mem.find(u8, harness.stderr.written(), "hunter2") == null);

    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(token ++ "\n", try harness.tmp.dir.readFile(testing.io, "secrets/token", &buffer));
    if (builtin.os.tag != .windows) {
        const stat = try harness.tmp.dir.statFile(testing.io, "secrets/token", .{});
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
    // A leftover temporary file would hold a secret.
    var dir = try harness.tmp.dir.openDir(testing.io, "secrets", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(testing.io)) |_| {
        count += 1;
    }
    try testing.expectEqual(1, count);
}

test "token rotate creates no file and follows no link" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    const path = try harness.configPath("token");
    try harness.run(.failure, &.{ "engine", "token", "rotate", "--file", path, "--yes" });
    try harness.expectStderrHas("there is no token file");
    try testing.expectError(error.FileNotFound, harness.tmp.dir.statFile(testing.io, "token", .{}));

    if (builtin.os.tag == .windows) {
        return;
    }
    try harness.tmp.dir.writeFile(testing.io, .{ .sub_path = "real", .data = "kept\n" });
    try harness.tmp.dir.symLink(testing.io, "real", "token", .{});
    try harness.run(.failure, &.{ "engine", "token", "rotate", "--file", path, "--yes" });
    try harness.expectStderrHas("is a link");
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("kept\n", try harness.tmp.dir.readFile(testing.io, "real", &buffer));
}
