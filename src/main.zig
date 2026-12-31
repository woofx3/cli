const std = @import("std");
const builtin = @import("builtin");
const app = @import("cli/app.zig");
const build_options = @import("build_options");
const commands = @import("commands/table.zig");
const HttpTransport = @import("rpc/http_transport.zig").HttpTransport;
const StdinAnswers = @import("cli/confirm.zig").StdinAnswers;
const StdinSecrets = @import("cli/secret_reader.zig").StdinSecrets;
const SystemClock = @import("cli/system_clock.zig").SystemClock;
const SystemEntropy = @import("cli/system_entropy.zig").SystemEntropy;

const stream_buffer_len = 4096;

pub const panic = @import("tui/terminal.zig").Panic;

pub const std_options: std.Options = .{
    // vaxis logs to standard error, in the middle of the screen it draws.
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .err }},
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [stream_buffer_len]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_buffer: [stream_buffer_len]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);

    var http: HttpTransport = .init(init.gpa, io, .{ .user_agent = "woofx3-cli/" ++ build_options.version });
    defer http.deinit();
    var secrets: StdinSecrets = .{ .io = io };
    var answers: StdinAnswers = .{ .io = io };
    var clock: SystemClock = .{ .io = io };
    var entropy: SystemEntropy = .{ .io = io };
    var host_name_buffer: HostNameBuffer = undefined;

    const argv = try init.minimal.args.toSlice(arena);
    const words = try arena.alloc([]const u8, argv.len -| 1);
    for (words, 1..) |*word, index| {
        word.* = argv[index];
    }
    const outcome = app.run(arena, .{
        .io = io,
        .gpa = init.gpa,
        .env = init.environ_map,
        .host_name = hostName(init.environ_map, &host_name_buffer),
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
        .secrets = secrets.reader(),
        .answers = answers.answers(),
        .clock = clock.clock(),
        .entropy = entropy.entropy(),
        .transport = http.transport(),
    }, &commands.nouns, words);

    const exit_code = outcome catch |err| switch (err) {
        // The reader went away, as in 'woofx3 ... | head'; nobody is left to tell.
        error.WriteFailed => return @backingInt(app.ExitCode.failure),
        error.OutOfMemory => |oom| return oom,
    };
    stdout.interface.flush() catch return @backingInt(app.ExitCode.failure);
    stderr.interface.flush() catch return @backingInt(app.ExitCode.failure);
    return @backingInt(exit_code);
}

fn hostName(env: *const std.process.Environ.Map, buffer: *HostNameBuffer) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        return env.get("COMPUTERNAME");
    }
    return std.posix.gethostname(buffer) catch null; // only a label is lost
}

const HostNameBuffer = if (builtin.os.tag == .windows) void else [std.posix.HOST_NAME_MAX]u8;

// Zig runs the tests of the files a test block names, so a new file with tests
// is added here.
test {
    _ = @import("cli/app.zig");
    _ = @import("cli/confirm.zig");
    _ = @import("cli/help.zig");
    _ = @import("cli/output.zig");
    _ = @import("cli/parse.zig");
    _ = @import("cli/secret_reader.zig");
    _ = @import("cli/system_clock.zig");
    _ = @import("commands/alerts.zig");
    _ = @import("commands/auth.zig");
    _ = @import("commands/call.zig");
    _ = @import("commands/chat.zig");
    _ = @import("commands/config.zig");
    _ = @import("commands/context.zig");
    _ = @import("commands/device_login.zig");
    _ = @import("commands/engine.zig");
    _ = @import("commands/keys.zig");
    _ = @import("commands/logs.zig");
    _ = @import("commands/modules.zig");
    _ = @import("commands/pairing.zig");
    _ = @import("commands/stream.zig");
    _ = @import("commands/table.zig");
    _ = @import("commands/tui.zig");
    _ = @import("commands/workflows.zig");
    _ = @import("config/credential.zig");
    _ = @import("config/engine_url.zig");
    _ = @import("config/registration_token.zig");
    _ = @import("config/store.zig");
    _ = @import("config/target.zig");
    _ = @import("date.zig");
    _ = @import("rpc/client.zig");
    _ = @import("rpc/failure.zig");
    _ = @import("rpc/http_transport.zig");
    _ = @import("rpc/scopes.zig");
    _ = @import("rpc/wire.zig");
    _ = @import("safe_text.zig");
    _ = @import("tui/fetch.zig");
    _ = @import("tui/model.zig");
    _ = @import("tui/render.zig");
    _ = @import("tui/tabs.zig");
    _ = @import("tui/view.zig");
    _ = @import("tui/views/alerts.zig");
    _ = @import("tui/views/keys.zig");
    _ = @import("tui/views/modules.zig");
    _ = @import("tui/views/overview.zig");
    _ = @import("tui/views/stream.zig");
    _ = @import("tui/views/workflows.zig");
}
