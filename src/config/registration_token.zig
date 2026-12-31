//! The registration token a self-hosted engine keeps in a file on its own
//! server. The engine reads the file again at every registration, so what is
//! written here takes effect at once.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;

/// As much entropy, and the same spelling, as the engine generates.
pub const entropy_len = 32;
pub const token_len = std.base64.url_safe_no_pad.Encoder.calcSize(entropy_len);

/// Far longer than any token, so anything past it is some other file.
const max_file_bytes = 4096;

/// Must match the engine's default token file.
const default_path = "data/secrets/registration-token";

const has_owners = builtin.os.tag != .windows;
const private_file: Io.File.Permissions = if (has_owners) .fromMode(0o600) else .default_file;

/// The file named by `--file`, else by `WOOFX3_REGISTRATION_TOKEN_FILE`, else
/// the engine's own place under `WOOFX3_DATA_DIR` or the current directory.
pub fn path(arena: Allocator, flag: ?[]const u8, env: *const Environ.Map) (Allocator.Error || error{RelativeDataDir})![]const u8 {
    if (flag) |named| {
        return named;
    }
    if (nonBlank(env, "WOOFX3_REGISTRATION_TOKEN_FILE")) |named| {
        return named;
    }
    const dir = nonBlank(env, "WOOFX3_DATA_DIR") orelse return default_path;
    // The engine refuses a relative one, so it names no engine's data.
    if (!std.fs.path.isAbsolute(dir)) {
        return error.RelativeDataDir;
    }
    return std.fs.path.join(arena, &.{ dir, default_path });
}

fn nonBlank(env: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = std.mem.trim(u8, env.get(name) orelse return null, &std.ascii.whitespace);
    return if (value.len == 0) null else value;
}

/// The token in a file's content, trimmed as the engine trims it. An operator
/// may have chosen their own, so its length is not checked.
pub fn parse(content: []const u8) error{ Blank, NotAToken }![]const u8 {
    const token = std.mem.trim(u8, content, &std.ascii.whitespace);
    if (token.len == 0) {
        return error.Blank;
    }
    for (token) |byte| {
        // Spaces and control characters; the latter would also reach the terminal.
        if (byte <= ' ' or byte == std.ascii.control_code.del) {
            return error.NotAToken;
        }
    }
    return token;
}

pub fn read(arena: Allocator, io: Io, file_path: []const u8) ![]const u8 {
    // Before opening: opening a pipe would wait for someone to write to it.
    if ((try Io.Dir.cwd().statFile(io, file_path, .{})).kind != .file) {
        return error.NotAFile;
    }
    const content = Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(max_file_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.NotAToken,
        else => |other| return other,
    };
    return parse(content);
}

/// Fails unless `file_path` is a file that `replace` can stand in for.
pub fn checkReplaceable(io: Io, file_path: []const u8) !void {
    const stat = try Io.Dir.cwd().statFile(io, file_path, .{ .follow_symlinks = false });
    switch (stat.kind) {
        .file => {},
        // Replacing a link would leave the file it points to as it was.
        .sym_link => return error.IsLink,
        else => return error.NotAFile,
    }
}

pub fn generate(entropy: [entropy_len]u8) [token_len]u8 {
    var token: [token_len]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&token, &entropy);
    return token;
}

/// Writes `token` over an existing file, atomically and with the owner and group
/// the file has: an engine that can no longer read it admits nobody. Nothing is
/// changed when this fails; `error.OwnerNotKept` says why in particular.
pub fn replace(io: Io, file_path: []const u8, token: []const u8) !void {
    const cwd = Io.Dir.cwd();
    // Read and closed first: Windows will not rename over an open file.
    const owner: ?Owner = if (has_owners) owner: {
        const original = try cwd.openFile(io, file_path, .{});
        defer original.close(io);
        break :owner try ownerOf(original);
    } else null;

    var pending = try cwd.createFileAtomic(io, file_path, .{ .permissions = private_file, .replace = true });
    defer pending.deinit(io);
    var line: [max_file_bytes]u8 = undefined;
    try pending.file.writeStreamingAll(io, try std.fmt.bufPrint(&line, "{s}\n", .{token}));
    if (owner) |kept| {
        // The mode asked for above is narrowed by the umask.
        try pending.file.setPermissions(io, private_file);
        applyOwner(io, pending.file, kept) catch return error.OwnerNotKept;
    }
    try pending.file.sync(io);
    try pending.replace(io);
}

const Owner = struct { uid: std.posix.uid_t, gid: std.posix.gid_t };

fn ownerOf(file: Io.File) error{Unexpected}!Owner {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const result = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &stat);
        if (linux.errno(result) != .SUCCESS or !stat.mask.UID or !stat.mask.GID) {
            return error.Unexpected;
        }
        return .{ .uid = stat.uid, .gid = stat.gid };
    }
    var stat: std.c.Stat = undefined;
    if (std.c.fstat(file.handle, &stat) != 0) {
        return error.Unexpected;
    }
    return .{ .uid = stat.uid, .gid = stat.gid };
}

fn applyOwner(io: Io, file: Io.File, owner: Owner) Io.File.SetOwnerError!void {
    try file.setOwner(io, owner.uid, owner.gid);
}

const testing = std.testing;

test path {
    const Variable = struct { []const u8, []const u8 };
    const cases = [_]struct { flag: ?[]const u8 = null, env: []const Variable = &.{}, expected: []const u8 }{
        .{ .expected = default_path },
        .{ .env = &.{.{ "WOOFX3_DATA_DIR", "/srv/engine" }}, .expected = "/srv/engine" ++ std.fs.path.sep_str ++ default_path },
        .{ .env = &.{.{ "WOOFX3_DATA_DIR", "  " }}, .expected = default_path },
        .{ .env = &.{ .{ "WOOFX3_REGISTRATION_TOKEN_FILE", "/t" }, .{ "WOOFX3_DATA_DIR", "/srv" } }, .expected = "/t" },
        .{ .env = &.{ .{ "WOOFX3_REGISTRATION_TOKEN_FILE", "" }, .{ "WOOFX3_DATA_DIR", "" } }, .expected = default_path },
        .{ .flag = "mine", .env = &.{.{ "WOOFX3_REGISTRATION_TOKEN_FILE", "/t" }}, .expected = "mine" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        var env: Environ.Map = .init(arena);
        for (case.env) |variable| {
            try env.put(variable[0], variable[1]);
        }
        try testing.expectEqualStrings(case.expected, try path(arena, case.flag, &env));
    }
    var env: Environ.Map = .init(arena);
    try env.put("WOOFX3_DATA_DIR", "relative");
    try testing.expectError(error.RelativeDataDir, path(arena, null, &env));
}

test parse {
    const cases = [_]struct { content: []const u8, expected: error{ Blank, NotAToken }![]const u8 }{
        .{ .content = "abc-_123", .expected = "abc-_123" },
        .{ .content = "abc\n", .expected = "abc" },
        .{ .content = "abc\r\n", .expected = "abc" },
        .{ .content = "  abc \t\n", .expected = "abc" },
        .{ .content = "", .expected = error.Blank },
        .{ .content = " \r\n\t", .expected = error.Blank },
        .{ .content = "ab cd\n", .expected = error.NotAToken },
        .{ .content = "abc\ndef\n", .expected = error.NotAToken },
        .{ .content = "ab\x1b[2J", .expected = error.NotAToken },
        .{ .content = "ab\x00", .expected = error.NotAToken },
    };
    for (cases) |case| {
        if (case.expected) |expected| {
            try testing.expectEqualStrings(expected, try parse(case.content));
        } else |expected| {
            try testing.expectError(expected, parse(case.content));
        }
    }
}

test generate {
    try testing.expectEqualStrings(&@as([token_len]u8, @splat('A')), &generate(@splat(0)));
    try testing.expectEqual(43, token_len);
}

test "the owner of one file is given to another" {
    if (!has_owners) {
        return error.SkipZigTest;
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try tmp.dir.createFile(testing.io, "source", .{ .read = true });
    defer source.close(testing.io);
    const target = try tmp.dir.createFile(testing.io, "target", .{ .read = true });
    defer target.close(testing.io);

    const owner = try ownerOf(source);
    try applyOwner(testing.io, target, owner);
    try testing.expectEqualDeep(owner, try ownerOf(target));
    // Only root may give a file away, which is what stops a rotation by another user.
    if (owner.uid != 0) {
        try testing.expectError(error.PermissionDenied, applyOwner(testing.io, target, .{ .uid = 0, .gid = 0 }));
    }
}
