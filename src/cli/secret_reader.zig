//! Reading a secret without leaving it in the shell history or on the screen.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;

/// Far above any key or token, and small enough to notice a wrong file.
const max_secret_len = 4096;

pub const Error = Allocator.Error || Writer.Error || error{ Blank, TooLong, Interrupted, ReadFailed };

pub const SecretReader = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, arena: Allocator, stderr: *Writer, prompt: []const u8) Error![]const u8,

    pub fn read(reader: SecretReader, arena: Allocator, stderr: *Writer, prompt: []const u8) Error![]const u8 {
        const secret = try reader.readFn(reader.context, arena, stderr, prompt);
        return if (secret.len == 0) error.Blank else secret;
    }
};

/// Standard input: a pipe is read up to its first line break, a terminal is
/// prompted with echo off.
pub const StdinSecrets = struct {
    io: Io,

    pub fn reader(self: *StdinSecrets) SecretReader {
        return .{ .context = self, .readFn = read };
    }

    fn read(context: *anyopaque, arena: Allocator, stderr: *Writer, prompt: []const u8) Error![]const u8 {
        const self: *StdinSecrets = @ptrCast(@alignCast(context));
        const stdin: Io.File = .stdin();
        var buffer: [max_secret_len]u8 = undefined;
        var file_reader = stdin.readerStreaming(self.io, &buffer);
        const input = &file_reader.interface;

        if (!(stdin.isTty(self.io) catch return error.ReadFailed)) {
            return readLine(arena, input);
        }
        try stderr.print("{s}: ", .{prompt});
        try stderr.flush();
        const terminal = Terminal.enterRaw(stdin) catch return error.ReadFailed;
        defer terminal.restore();
        const typed = readKeys(arena, input);
        try stderr.writeByte('\n');
        return typed;
    }
};

fn readLine(arena: Allocator, input: *Reader) Error![]const u8 {
    const line = input.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.TooLong,
        error.ReadFailed => return error.ReadFailed,
    };
    return arena.dupe(u8, std.mem.trimEnd(u8, line orelse "", "\r"));
}

const control_c = 0x03;
const control_d = 0x04;
const backspace = 0x08;
const delete = 0x7f;

/// Edits a line key by key, because a terminal that does not echo here does not
/// handle Ctrl-C either: a signal would end the tool with echo still off.
fn readKeys(arena: Allocator, input: *Reader) Error![]const u8 {
    var typed: std.ArrayList(u8) = .empty;
    while (true) {
        const key = input.takeByte() catch |err| switch (err) {
            error.EndOfStream => return typed.items,
            error.ReadFailed => return error.ReadFailed,
        };
        switch (key) {
            '\r', '\n', control_d => return typed.items,
            control_c => return error.Interrupted,
            backspace, delete => _ = typed.pop(),
            else => {
                if (typed.items.len == max_secret_len) {
                    return error.TooLong;
                }
                try typed.append(arena, key);
            },
        }
    }
}

const Terminal = if (builtin.os.tag == .windows) WindowsTerminal else PosixTerminal;

const PosixTerminal = struct {
    handle: std.posix.fd_t,
    original: std.posix.termios,

    fn enterRaw(stdin: Io.File) !PosixTerminal {
        const original = try std.posix.tcgetattr(stdin.handle);
        var raw = original;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(stdin.handle, .FLUSH, raw);
        return .{ .handle = stdin.handle, .original = original };
    }

    fn restore(terminal: PosixTerminal) void {
        // Nothing can be done if the terminal is gone, and nobody would see it.
        std.posix.tcsetattr(terminal.handle, .FLUSH, terminal.original) catch {};
    }
};

const WindowsTerminal = struct {
    handle: windows.HANDLE,
    original: windows.DWORD,

    const windows = std.os.windows;
    /// ENABLE_PROCESSED_INPUT, ENABLE_LINE_INPUT and ENABLE_ECHO_INPUT.
    const cooked_modes: windows.DWORD = 0x1 | 0x2 | 0x4;

    extern "kernel32" fn GetConsoleMode(console: windows.HANDLE, mode: *windows.DWORD) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetConsoleMode(console: windows.HANDLE, mode: windows.DWORD) callconv(.winapi) windows.BOOL;

    fn enterRaw(stdin: Io.File) !WindowsTerminal {
        var original: windows.DWORD = 0;
        if (!GetConsoleMode(stdin.handle, &original).toBool()) {
            return error.NotATerminal;
        }
        if (!SetConsoleMode(stdin.handle, original & ~cooked_modes).toBool()) {
            return error.NotATerminal;
        }
        return .{ .handle = stdin.handle, .original = original };
    }

    fn restore(terminal: WindowsTerminal) void {
        // Nothing can be done if the console is gone, and nobody would see it.
        _ = SetConsoleMode(terminal.handle, terminal.original);
    }
};

const testing = std.testing;

test readLine {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "secret", .expected = "secret" },
        .{ .input = "secret\n", .expected = "secret" },
        .{ .input = "secret\r\nmore", .expected = "secret" },
        .{ .input = "\n", .expected = "" },
        .{ .input = "", .expected = "" },
    };
    for (cases) |case| {
        var input: Reader = .fixed(case.input);
        try testing.expectEqualStrings(case.expected, try readLine(arena_state.allocator(), &input));
    }
}

test readKeys {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "secret\r", .expected = "secret" },
        .{ .input = "\x7fsecx\x7fret\n", .expected = "secret" },
        .{ .input = "secret\x04more", .expected = "secret" },
        .{ .input = "secret", .expected = "secret" },
    };
    for (cases) |case| {
        var input: Reader = .fixed(case.input);
        try testing.expectEqualStrings(case.expected, try readKeys(arena, &input));
    }
    var interrupted: Reader = .fixed("sec\x03ret\n");
    try testing.expectError(error.Interrupted, readKeys(arena, &interrupted));
    const long: [max_secret_len + 1]u8 = @splat('a');
    var too_long: Reader = .fixed(&long);
    try testing.expectError(error.TooLong, readKeys(arena, &too_long));
}
