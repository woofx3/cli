//! The two files the tool keeps: `config.json` (named engines) and
//! `credentials.json` (the secrets for them, readable by their owner only).

const std = @import("std");
const builtin = @import("builtin");
const Credential = @import("credential.zig").Credential;
const EngineUrl = @import("engine_url.zig").EngineUrl;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;

pub const file_version = 1;
const max_name_len = 64;
const max_file_bytes = 1024 * 1024;

/// The shape of `config.json`.
pub const Config = struct {
    version: u32 = file_version,
    currentContext: ?[]const u8 = null,
    contexts: []const Context = &.{},

    pub const Context = struct {
        name: []const u8,
        engineUrl: []const u8,
    };

    pub fn find(config: Config, name: []const u8) ?Context {
        for (config.contexts) |context| {
            if (std.mem.eql(u8, context.name, name)) {
                return context;
            }
        }
        return null;
    }

    /// A copy with `context` added, or replacing the one with its name.
    pub fn with(config: Config, arena: Allocator, context: Context) Allocator.Error!Config {
        var changed = config;
        changed.contexts = try upsert(Context, "name", arena, config.contexts, context);
        return changed;
    }

    /// A copy without the context `name`, no longer current if it was.
    pub fn without(config: Config, arena: Allocator, name: []const u8) Allocator.Error!Config {
        var changed = config;
        changed.contexts = try exclude(Context, "name", arena, config.contexts, name);
        if (config.currentContext) |current| {
            if (std.mem.eql(u8, current, name)) {
                changed.currentContext = null;
            }
        }
        return changed;
    }

    /// What makes the file unusable, or null when nothing does.
    fn problem(config: Config) ?[]const u8 {
        for (config.contexts, 0..) |context, index| {
            if (!isContextName(context.name)) {
                return "a context name is not valid";
            }
            _ = EngineUrl.parse(context.engineUrl) catch return "a context's engineUrl is not valid";
            for (config.contexts[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, context.name)) {
                    return "two contexts have the same name";
                }
            }
        }
        if (config.currentContext) |current| {
            if (config.find(current) == null) {
                return "currentContext names a context that does not exist";
            }
        }
        return null;
    }
};

/// The shape of `credentials.json`.
pub const Credentials = struct {
    version: u32 = file_version,
    credentials: []const Entry = &.{},

    pub const Entry = struct {
        context: []const u8,
        clientId: []const u8,
        clientSecret: []const u8,
    };

    pub fn find(file: Credentials, context: []const u8) ?Credential {
        for (file.credentials) |entry| {
            if (std.mem.eql(u8, entry.context, context)) {
                return .{ .client_id = entry.clientId, .client_secret = entry.clientSecret };
            }
        }
        return null;
    }

    pub fn with(file: Credentials, arena: Allocator, context: []const u8, credential: Credential) Allocator.Error!Credentials {
        var changed = file;
        changed.credentials = try upsert(Entry, "context", arena, file.credentials, .{
            .context = context,
            .clientId = credential.client_id,
            .clientSecret = credential.client_secret,
        });
        return changed;
    }

    pub fn without(file: Credentials, arena: Allocator, context: []const u8) Allocator.Error!Credentials {
        var changed = file;
        changed.credentials = try exclude(Entry, "context", arena, file.credentials, context);
        return changed;
    }

    /// What makes the file unusable, or null when nothing does.
    fn problem(file: Credentials) ?[]const u8 {
        for (file.credentials, 0..) |entry, index| {
            const credential: Credential = .{ .client_id = entry.clientId, .client_secret = entry.clientSecret };
            if (!credential.isWellFormed()) {
                return "a credential is blank or holds spaces";
            }
            for (file.credentials[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.context, entry.context)) {
                    return "two credentials are for the same context";
                }
            }
        }
        return null;
    }
};

fn upsert(comptime T: type, comptime key: []const u8, arena: Allocator, items: []const T, item: T) Allocator.Error![]const T {
    var changed: std.ArrayList(T) = try .initCapacity(arena, items.len + 1);
    changed.appendSliceAssumeCapacity(items);
    for (changed.items) |*existing| {
        if (std.mem.eql(u8, @field(existing, key), @field(item, key))) {
            existing.* = item;
            return changed.items;
        }
    }
    changed.appendAssumeCapacity(item);
    return changed.items;
}

fn exclude(comptime T: type, comptime key: []const u8, arena: Allocator, items: []const T, name: []const u8) Allocator.Error![]const T {
    var kept: std.ArrayList(T) = try .initCapacity(arena, items.len);
    for (items) |item| {
        if (!std.mem.eql(u8, @field(item, key), name)) {
            kept.appendAssumeCapacity(item);
        }
    }
    return kept.items;
}

/// Names are typed on a command line and shown in tables, so they stay short
/// and need no quoting.
pub fn isContextName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len or name[0] == '-') {
        return false;
    }
    for (name) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
            else => return false,
        }
    }
    return true;
}

/// Where the files live: `$WOOFX3_CONFIG_DIR`, else the platform's place for
/// settings. Null when the environment names none.
pub fn configDir(arena: Allocator, env: *const Environ.Map, os: std.Target.Os.Tag) Allocator.Error!?[]const u8 {
    if (nonBlank(env, "WOOFX3_CONFIG_DIR")) |dir| {
        return dir;
    }
    if (os == .windows) {
        const app_data = nonBlank(env, "APPDATA") orelse return null;
        return try std.mem.concat(arena, u8, &.{ app_data, "\\woofx3" });
    }
    if (nonBlank(env, "XDG_CONFIG_HOME")) |dir| {
        // The XDG specification has relative paths ignored.
        if (std.fs.path.isAbsolutePosix(dir)) {
            return try std.mem.concat(arena, u8, &.{ dir, "/woofx3" });
        }
    }
    const home = nonBlank(env, "HOME") orelse return null;
    return try std.mem.concat(arena, u8, &.{ home, "/.config/woofx3" });
}

fn nonBlank(env: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = env.get(name) orelse return null;
    return if (value.len == 0) null else value;
}

/// Receives the sentence that explains an `error.Unusable`.
pub const Diagnostic = struct {
    message: []const u8 = "",

    pub fn set(diagnostic: *Diagnostic, arena: Allocator, comptime format: []const u8, args: anytype) (Allocator.Error || error{Unusable}) {
        diagnostic.message = std.fmt.allocPrint(arena, format, args) catch |err| return err;
        return error.Unusable;
    }
};

pub const Error = Allocator.Error || error{Unusable};

pub const Store = struct {
    io: Io,
    dir_path: []const u8,

    const config_name = "config.json";
    const credentials_name = "credentials.json";
    const has_posix_modes = builtin.os.tag != .windows;

    // On Windows these keep their defaults: %APPDATA% sits in the user's
    // profile, whose ACL already shuts other users out.
    const private_file: Io.File.Permissions = if (has_posix_modes) .fromMode(0o600) else .default_file;
    const private_dir: Io.File.Permissions = if (has_posix_modes) .fromMode(0o700) else .default_dir;

    /// The saved config, or an empty one when none was saved yet.
    pub fn loadConfig(store: Store, arena: Allocator, diagnostic: *Diagnostic) Error!Config {
        return store.load(Config, config_name, arena, diagnostic);
    }

    /// The saved credentials, or none. Refuses a file other users can read:
    /// its secrets must be taken as known to them.
    pub fn loadCredentials(store: Store, arena: Allocator, diagnostic: *Diagnostic) Error!Credentials {
        return store.load(Credentials, credentials_name, arena, diagnostic);
    }

    pub fn saveConfig(store: Store, arena: Allocator, config: Config, diagnostic: *Diagnostic) Error!void {
        std.debug.assert(config.problem() == null);
        return store.save(config_name, arena, config, diagnostic);
    }

    pub fn saveCredentials(store: Store, arena: Allocator, credentials: Credentials, diagnostic: *Diagnostic) Error!void {
        std.debug.assert(credentials.problem() == null);
        return store.save(credentials_name, arena, credentials, diagnostic);
    }

    fn load(store: Store, comptime T: type, comptime name: []const u8, arena: Allocator, diagnostic: *Diagnostic) Error!T {
        const path = try std.fs.path.join(arena, &.{ store.dir_path, name });
        const text = store.read(arena, path, T == Credentials) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            error.FileNotFound => return .{},
            error.Exposed => return diagnostic.set(
                arena,
                "{s} can be read by other users of this machine; run 'chmod 600 {s}'",
                .{ path, path },
            ),
            else => return diagnostic.set(arena, "cannot read {s}: {s}", .{ path, @errorName(err) }),
        };

        const Versioned = struct { version: u32 };
        const versioned = try parse(Versioned, arena, path, text, .{ .ignore_unknown_fields = true }, diagnostic);
        if (versioned.version != file_version) {
            return diagnostic.set(arena, "{s} has version {d}, but this woofx3 reads version {d}", .{ path, versioned.version, file_version });
        }
        const file = try parse(T, arena, path, text, .{}, diagnostic);
        if (file.problem()) |problem| {
            return diagnostic.set(arena, "{s} is not valid: {s}", .{ path, problem });
        }
        return file;
    }

    fn parse(
        comptime T: type,
        arena: Allocator,
        path: []const u8,
        text: []const u8,
        options: std.json.ParseOptions,
        diagnostic: *Diagnostic,
    ) Error!T {
        var scanner: std.json.Scanner = .initCompleteInput(arena, text);
        defer scanner.deinit();
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);
        return std.json.parseFromTokenSourceLeaky(T, arena, &scanner, options) catch |err| switch (err) {
            error.OutOfMemory => |oom| oom,
            else => diagnostic.set(arena, "{s} is not valid: {s} at line {d}", .{ path, @errorName(err), position.getLine() }),
        };
    }

    /// Named rather than inferred: on Windows no code path returns `Exposed`.
    const ReadError = Allocator.Error || Io.File.OpenError || Io.File.StatError || Io.File.Reader.Error ||
        error{ Exposed, StreamTooLong };

    fn read(store: Store, arena: Allocator, path: []const u8, is_secret: bool) ReadError![]const u8 {
        const file = try Io.Dir.cwd().openFile(store.io, path, .{});
        defer file.close(store.io);
        if (has_posix_modes and is_secret) {
            const others = 0o077;
            const stat = try file.stat(store.io);
            if (stat.permissions.toMode() & others != 0) {
                return error.Exposed;
            }
        }
        var reader = file.reader(store.io, &.{});
        return reader.interface.allocRemaining(arena, .limited(max_file_bytes)) catch |err| switch (err) {
            error.ReadFailed => reader.err.?,
            else => |other| other,
        };
    }

    /// shortcut: two commands saving at once keep only the last one's change,
    /// add a lock file if anything ever saves without a person typing.
    fn save(store: Store, comptime name: []const u8, arena: Allocator, file: anytype, diagnostic: *Diagnostic) Error!void {
        const text = try std.json.Stringify.valueAlloc(arena, file, .{ .whitespace = .indent_2 });
        store.replace(name, text) catch |err| {
            return diagnostic.set(arena, "cannot write {s} in {s}: {s}", .{ name, store.dir_path, @errorName(err) });
        };
    }

    /// Readers see the old file or the new one, never half of either.
    fn replace(store: Store, name: []const u8, text: []const u8) !void {
        const io = store.io;
        _ = try Io.Dir.cwd().createDirPathStatus(io, store.dir_path, private_dir);
        var dir = try Io.Dir.cwd().openDir(io, store.dir_path, .{});
        defer dir.close(io);
        var pending = try dir.createFileAtomic(io, name, .{ .permissions = private_file, .replace = true });
        defer pending.deinit(io);
        try pending.file.writeStreamingAll(io, text);
        try pending.file.sync(io);
        try pending.replace(io);
    }
};

const testing = std.testing;

const TestStore = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    store: Store,
    diagnostic: Diagnostic = .{},

    fn init(self: *TestStore) !void {
        self.* = .{ .arena_state = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .store = undefined };
        const path = try std.fs.path.join(self.arena(), &.{ testing.TmpDir.parent_dir_path, &self.tmp.sub_path, "nested", "woofx3" });
        self.store = .{ .io = testing.io, .dir_path = path };
    }

    fn deinit(self: *TestStore) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *TestStore) Allocator {
        return self.arena_state.allocator();
    }

    fn write(self: *TestStore, name: []const u8, text: []const u8) !void {
        try self.store.replace(name, text);
    }
};

test "a store that was never written is empty" {
    var context: TestStore = undefined;
    try context.init();
    defer context.deinit();
    const config = try context.store.loadConfig(context.arena(), &context.diagnostic);
    try testing.expectEqualDeep(Config{}, config);
    const credentials = try context.store.loadCredentials(context.arena(), &context.diagnostic);
    try testing.expectEqualDeep(Credentials{}, credentials);
}

test "saved files are read back and private" {
    var context: TestStore = undefined;
    try context.init();
    defer context.deinit();
    const arena = context.arena();

    var config = try (Config{}).with(arena, .{ .name = "home", .engineUrl = "https://engine.example.com" });
    config.currentContext = "home";
    try context.store.saveConfig(arena, config, &context.diagnostic);
    try testing.expectEqualDeep(config, try context.store.loadConfig(arena, &context.diagnostic));

    const credentials = try (Credentials{}).with(arena, "home", .{ .client_id = "id", .client_secret = "secret" });
    try context.store.saveCredentials(arena, credentials, &context.diagnostic);
    try testing.expectEqualDeep(credentials, try context.store.loadCredentials(arena, &context.diagnostic));

    if (Store.has_posix_modes) {
        const file = try context.tmp.dir.statFile(testing.io, "nested/woofx3/credentials.json", .{});
        try testing.expectEqual(0o600, file.permissions.toMode() & 0o777);
        const dir = try context.tmp.dir.statFile(testing.io, "nested/woofx3", .{});
        try testing.expectEqual(0o700, dir.permissions.toMode() & 0o777);
    }

    // A leftover temporary file would hold a secret.
    var dir = try context.tmp.dir.openDir(testing.io, "nested/woofx3", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(testing.io)) |_| {
        count += 1;
    }
    try testing.expectEqual(2, count);
}

test "credentials other users can read are refused" {
    if (!Store.has_posix_modes) {
        return error.SkipZigTest;
    }
    var context: TestStore = undefined;
    try context.init();
    defer context.deinit();
    const arena = context.arena();
    try context.store.saveCredentials(arena, .{}, &context.diagnostic);

    for ([_]std.posix.mode_t{ 0o640, 0o604, 0o620, 0o666 }) |mode| {
        try context.tmp.dir.setFilePermissions(testing.io, "nested/woofx3/credentials.json", .fromMode(mode), .{});
        try testing.expectError(error.Unusable, context.store.loadCredentials(arena, &context.diagnostic));
        try testing.expect(std.mem.find(u8, context.diagnostic.message, "chmod 600 ") != null);
    }
    try context.tmp.dir.setFilePermissions(testing.io, "nested/woofx3/credentials.json", .fromMode(0o600), .{});
    _ = try context.store.loadCredentials(arena, &context.diagnostic);
}

test "an invalid config file is refused with its reason" {
    var context: TestStore = undefined;
    try context.init();
    defer context.deinit();

    const url = "\"engineUrl\":\"https://engine.example.com\"";
    const cases = [_]struct { text: []const u8, reason: []const u8 }{
        .{ .text = "", .reason = "UnexpectedEndOfInput" },
        .{ .text = "{\n\n,", .reason = "at line 3" },
        .{ .text = "{}", .reason = "MissingField" },
        .{ .text = "{\"version\":2,\"new\":1}", .reason = "has version 2" },
        .{ .text = "{\"version\":1,\"extra\":1}", .reason = "UnknownField" },
        .{ .text = "{\"version\":1,\"contexts\":[{\"name\":\"a\"}]}", .reason = "MissingField" },
        .{ .text = "{\"version\":1,\"contexts\":[{\"name\":\"a b\"," ++ url ++ "}]}", .reason = "context name" },
        .{ .text = "{\"version\":1,\"contexts\":[{\"name\":\"a\",\"engineUrl\":\"ftp://x\"}]}", .reason = "engineUrl" },
        .{
            .text = "{\"version\":1,\"contexts\":[{\"name\":\"a\"," ++ url ++ "},{\"name\":\"a\"," ++ url ++ "}]}",
            .reason = "same name",
        },
        .{ .text = "{\"version\":1,\"currentContext\":\"b\"}", .reason = "does not exist" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\nmessage: {s}\n", .{ case.text, context.diagnostic.message });
        try context.write(Store.config_name, case.text);
        try testing.expectError(error.Unusable, context.store.loadConfig(context.arena(), &context.diagnostic));
        try testing.expect(std.mem.find(u8, context.diagnostic.message, case.reason) != null);
        try testing.expect(std.mem.find(u8, context.diagnostic.message, Store.config_name) != null);
    }
}

test "an invalid credentials file is refused without quoting it" {
    var context: TestStore = undefined;
    try context.init();
    defer context.deinit();

    const entry = "{\"context\":\"a\",\"clientId\":\"id\",\"clientSecret\":\"hunter2\"}";
    const cases = [_][]const u8{
        "{\"version\":1,\"credentials\":[{\"context\":\"a\",\"clientId\":\"\",\"clientSecret\":\"hunter2\"}]}",
        "{\"version\":1,\"credentials\":[{\"context\":\"a\",\"clientId\":\"id\",\"clientSecret\":\"hunter2 \"}]}",
        "{\"version\":1,\"credentials\":[" ++ entry ++ "," ++ entry ++ "]}",
        "{\"version\":1,\"credentials\":[" ++ entry ++ "}",
    };
    for (cases) |text| {
        try context.write(Store.credentials_name, text);
        try testing.expectError(error.Unusable, context.store.loadCredentials(context.arena(), &context.diagnostic));
        try testing.expect(std.mem.find(u8, context.diagnostic.message, "hunter2") == null);
    }
}

test "with and without" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config = try (Config{}).with(arena, .{ .name = "a", .engineUrl = "https://a.example.com" });
    config = try config.with(arena, .{ .name = "b", .engineUrl = "https://b.example.com" });
    config = try config.with(arena, .{ .name = "a", .engineUrl = "https://c.example.com" });
    config.currentContext = "a";
    try testing.expectEqual(2, config.contexts.len);
    try testing.expectEqualStrings("https://c.example.com", config.find("a").?.engineUrl);

    const without_b = try config.without(arena, "b");
    try testing.expectEqualStrings("a", without_b.currentContext.?);
    const without_a = try config.without(arena, "a");
    try testing.expectEqual(null, without_a.currentContext);
    try testing.expectEqual(null, without_a.find("a"));
    try testing.expectEqual(1, without_a.contexts.len);
}

test isContextName {
    for ([_][]const u8{ "home", "Home-2", "a.b_c", &@as([64]u8, @splat('x')) }) |name| {
        try testing.expect(isContextName(name));
    }
    for ([_][]const u8{ "", "-home", "a b", "a/b", "caf\u{e9}", &@as([65]u8, @splat('x')) }) |name| {
        try testing.expect(!isContextName(name));
    }
}

test configDir {
    const Variable = struct { []const u8, []const u8 };
    const cases = [_]struct { os: std.Target.Os.Tag = .linux, env: []const Variable, expected: ?[]const u8 }{
        .{ .env = &.{.{ "HOME", "/h" }}, .expected = "/h/.config/woofx3" },
        .{ .env = &.{ .{ "HOME", "/h" }, .{ "XDG_CONFIG_HOME", "/x" } }, .expected = "/x/woofx3" },
        .{ .env = &.{ .{ "HOME", "/h" }, .{ "XDG_CONFIG_HOME", "" } }, .expected = "/h/.config/woofx3" },
        .{ .env = &.{ .{ "HOME", "/h" }, .{ "XDG_CONFIG_HOME", "x" } }, .expected = "/h/.config/woofx3" },
        .{ .env = &.{ .{ "XDG_CONFIG_HOME", "/x" }, .{ "WOOFX3_CONFIG_DIR", "/w" } }, .expected = "/w" },
        .{ .env = &.{}, .expected = null },
        .{ .os = .windows, .env = &.{ .{ "APPDATA", "C:\\A" }, .{ "HOME", "/h" } }, .expected = "C:\\A\\woofx3" },
        .{ .os = .windows, .env = &.{ .{ "APPDATA", "C:\\A" }, .{ "WOOFX3_CONFIG_DIR", "D:\\w" } }, .expected = "D:\\w" },
        .{ .os = .windows, .env = &.{.{ "HOME", "/h" }}, .expected = null },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        var env: Environ.Map = .init(arena_state.allocator());
        for (case.env) |variable| {
            try env.put(variable[0], variable[1]);
        }
        try testing.expectEqualDeep(case.expected, try configDir(arena_state.allocator(), &env, case.os));
    }
}
