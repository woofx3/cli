//! Turns what the model wants into engine calls. Runs beside the input loop, so
//! it shares nothing with the model: results are handed over whole.

const std = @import("std");
const view_module = @import("view.zig");
const Action = view_module.Action;
const Client = @import("../rpc/client.zig").Client;
const Credential = @import("../config/credential.zig").Credential;
const Failure = @import("../rpc/failure.zig").Failure;
const Part = view_module.Part;
const Row = view_module.Row;
const Section = view_module.Section;
const Subject = view_module.Subject;
const Text = view_module.Text;
const View = view_module.View;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;

/// A signed-in engine.
pub const Engine = struct {
    client: Client,
    credential: Credential,
};

/// What came of fetching a view. Whoever holds it frees it.
pub const Fetched = struct {
    arena: std.heap.ArenaAllocator,
    content: Content,

    pub const Content = union(enum) {
        /// One per part of the view.
        sections: []const Section,
        /// The view as a whole failed.
        failure: Failure,
    };

    pub fn deinit(fetched: Fetched) void {
        fetched.arena.deinit();
    }

    /// Rows are counted through all the sections.
    pub fn rowCount(fetched: *const Fetched) usize {
        var count: usize = 0;
        for (fetched.sectionsOrNone()) |section| {
            count += sectionRows(section).len;
        }
        return count;
    }

    pub fn row(fetched: *const Fetched, index: usize) ?*const Row {
        var remaining = index;
        for (fetched.sectionsOrNone()) |section| {
            const rows = sectionRows(section);
            if (remaining < rows.len) {
                return &rows[remaining];
            }
            remaining -= rows.len;
        }
        return null;
    }

    fn sectionsOrNone(fetched: *const Fetched) []const Section {
        return switch (fetched.content) {
            .sections => |sections| sections,
            .failure => &.{},
        };
    }
};

fn sectionRows(section: Section) []const Row {
    return switch (section) {
        .table => |table| table.rows,
        .failure => &.{},
    };
}

/// How an action ended, held by value.
pub const Outcome = struct {
    kind: Kind,
    message: Message = .{},

    pub const Kind = enum { done, failed, signed_out };
};

/// One line for the person, cut to a length no terminal needs more than.
pub const Message = Text(300);

pub fn fetch(gpa: Allocator, engine: Engine, view: *const View) Allocator.Error!Fetched {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const content = try fetchContent(arena_state.allocator(), engine, view);
    return .{ .arena = arena_state, .content = content };
}

fn fetchContent(arena: Allocator, engine: Engine, view: *const View) Allocator.Error!Fetched.Content {
    const sections = try arena.alloc(Section, view.parts.len);
    var first_failure: ?Failure = null;
    var is_all_failed = true;
    for (sections, view.parts) |*section, part| {
        section.* = try fetchPart(arena, engine, part);
        switch (section.*) {
            .table => is_all_failed = false,
            .failure => |failure| {
                // The other calls would only fail the same way, each after its own wait.
                if (isAboutEngine(failure)) {
                    return .{ .failure = failure };
                }
                first_failure = first_failure orelse failure;
            },
        }
    }
    return if (is_all_failed) .{ .failure = first_failure.? } else .{ .sections = sections };
}

/// Whether a failure says something about the engine or the credential, not
/// about the one method that was called.
pub fn isAboutEngine(failure: Failure) bool {
    return switch (failure) {
        .authentication_refused, .registration_refused, .auth_unavailable, .network, .timeout, .host_refused => true,
        .scope_refused, .missing_method, .remote, .protocol => false,
    };
}

fn fetchPart(arena: Allocator, engine: Engine, part: Part) Allocator.Error!Section {
    const args = std.json.parseFromSliceLeaky([]const Value, arena, part.args, .{}) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => unreachable, // the declarations are checked by a test below
    };
    const result = switch (try engine.client.callSession(arena, engine.credential, part.method, args)) {
        .ok => |result| result,
        .failure => |failure| return .{ .failure = failure },
    };
    const table = part.read(arena, result) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.UnexpectedShape => return .{ .failure = unexpected_shape },
    };
    return .{ .table = table };
}

const unexpected_shape: Failure = .{ .protocol = "the result does not have the expected form" };

pub fn act(gpa: Allocator, engine: Engine, action: *const Action, subject: *const Subject) Allocator.Error!Outcome {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: Writer.Allocating = .init(arena);
    const kind = actOn(arena, &text.writer, engine, action, subject) catch |err| switch (err) {
        // An allocating writer fails for one reason.
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .kind = kind, .message = .cut(text.written()) };
}

fn actOn(arena: Allocator, writer: *Writer, engine: Engine, action: *const Action, subject: *const Subject) (Allocator.Error || Writer.Error)!Outcome.Kind {
    const args = try action.args(arena, subject);
    const failure: Failure = switch (try engine.client.callSession(arena, engine.credential, action.method, args)) {
        .ok => |result| if (action.report(arena, writer, subject, result)) |_| {
            return .done;
        } else |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => |known| return known,
            error.UnexpectedShape => unexpected_shape,
        },
        .failure => |failure| failure,
    };
    try writeFailure(writer, failure);
    return if (failure == .authentication_refused) .signed_out else .failed;
}

/// A failure in the words of the terminal UI.
pub fn writeFailure(writer: *Writer, failure: Failure) Writer.Error!void {
    if (failure == .scope_refused) {
        if (missingScope(failure.scope_refused)) |scope| {
            return writer.print("This key lacks the scope {s}", .{scope});
        }
    }
    try failure.write(writer, false);
}

/// Reads the scope out of `<method> requires the scope <scope>`. The wording
/// must match `scopeRefusedMessage` in the engine's `api/rpc.ts`.
fn missingScope(reason: []const u8) ?[]const u8 {
    const marker = " requires the scope ";
    const start = std.mem.find(u8, reason, marker) orelse return null;
    return reason[start + marker.len ..];
}

const testing = std.testing;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const FakeTransport = @import("../testing/fake_transport.zig").FakeTransport;
const Reply = @import("../rpc/transport.zig").Transport.Reply;
const Tab = @import("tabs.zig").Tab;

const status_reply: Reply = .{ .messages = "[\"resolve\",2,{\"isLive\":false,\"uptime\":\"\",\"viewerCount\":0}]" };
const events_reply: Reply = .{ .messages = "[\"resolve\",2,{\"events\":[[{\"type\":\"x\",\"time\":\"t\"}]],\"nextCursor\":null}]" };

fn refusedScope(comptime method: []const u8, comptime scope: []const u8) Reply {
    return .{ .messages = "[\"reject\",2,[\"error\",\"ScopeRefused\",\"ScopeRefused: " ++ method ++ " requires the scope " ++ scope ++ "\"]]" };
}

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    fake: FakeTransport,

    fn init(fixture: *Fixture, replies: []const Reply) void {
        fixture.arena_state = .init(testing.allocator);
        fixture.fake = .init(fixture.arena_state.allocator(), replies);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
    }

    fn engine(fixture: *Fixture) Engine {
        const url: EngineUrl = .{ .text = "http://127.0.0.1:5050", .is_exposed = false };
        return .{
            .client = .{ .transport = fixture.fake.transport(), .url = url },
            .credential = .{ .client_id = "id", .client_secret = "secret" },
        };
    }
};

test "every view's arguments are a JSON list" {
    for (Tab.all) |tab| {
        for (tab.view().parts) |part| {
            const parsed = try std.json.parseFromSlice([]const Value, testing.allocator, part.args, .{});
            parsed.deinit();
        }
    }
}

test "a view is fetched part by part" {
    var fixture: Fixture = undefined;
    fixture.init(&.{ status_reply, events_reply });
    defer fixture.deinit();
    const fetched = try fetch(testing.allocator, fixture.engine(), Tab.stream.view());
    defer fetched.deinit();

    try testing.expectEqual(2, fetched.rowCount());
    try testing.expectEqualStrings("offline", fetched.row(0).?.cells[1]);
    try testing.expectEqualStrings("x", fetched.row(1).?.cells[1]);
    try testing.expect(fetched.row(2) == null);
    try testing.expect(std.mem.find(u8, fixture.fake.requests.items[0], "[\"getStreamStatus\"],[]") != null);
    try testing.expect(std.mem.find(u8, fixture.fake.requests.items[1], "[\"listEvents\"],[{\"limit\":50}]") != null);
}

test "a part that fails leaves the others standing" {
    var fixture: Fixture = undefined;
    fixture.init(&.{ status_reply, refusedScope("listEvents", "stream:read") });
    defer fixture.deinit();
    const fetched = try fetch(testing.allocator, fixture.engine(), Tab.stream.view());
    defer fetched.deinit();
    try testing.expect(fetched.content.sections[0] == .table);
    try testing.expect(fetched.content.sections[1].failure == .scope_refused);
}

test "failures of a whole view" {
    const cases = [_]struct { replies: []const Reply, expected: std.meta.Tag(Failure) }{
        // One reply is scripted: a second call would panic.
        .{ .replies = &.{.{ .failure = .timeout }}, .expected = .timeout },
        .{ .replies = &.{.{ .failure = .{ .network = "gone" } }}, .expected = .network },
        .{
            .replies = &.{ refusedScope("getStreamStatus", "stream:read"), refusedScope("listEvents", "stream:read") },
            .expected = .scope_refused,
        },
        .{
            .replies = &.{ .{ .messages = "[\"resolve\",2,[\"undefined\"]]" }, .{ .failure = .{ .protocol = "HTTP 502" } } },
            .expected = .protocol,
        },
    };
    for (cases) |case| {
        var fixture: Fixture = undefined;
        fixture.init(case.replies);
        defer fixture.deinit();
        const fetched = try fetch(testing.allocator, fixture.engine(), Tab.stream.view());
        defer fetched.deinit();
        try testing.expectEqual(case.expected, std.meta.activeTag(fetched.content.failure));
        try testing.expectEqual(0, fetched.rowCount());
    }
}

test act {
    const cases = [_]struct { reply: Reply, kind: Outcome.Kind, message: []const u8 }{
        .{
            .reply = .{ .messages = "[\"resolve\",2,{\"id\":\"w1\",\"isEnabled\":true}]" },
            .kind = .done,
            .message = "The workflow 'Welcome' is enabled.",
        },
        .{
            .reply = refusedScope("setWorkflowEnabled", "automation:write"),
            .kind = .failed,
            .message = "This key lacks the scope automation:write",
        },
        .{
            .reply = .{ .messages = "[\"reject\",2,[\"error\",\"Error\",\"AuthenticationRefused: revoked\"]]" },
            .kind = .signed_out,
            .message = "the engine refused the credential: revoked (sign in again with 'woofx3 auth login')",
        },
        .{
            .reply = .{ .messages = "[\"resolve\",2,7]" },
            .kind = .failed,
            .message = "unexpected reply from the engine: the result does not have the expected form",
        },
    };
    for (cases) |case| {
        var fixture: Fixture = undefined;
        fixture.init(&.{case.reply});
        defer fixture.deinit();
        const outcome = try act(testing.allocator, fixture.engine(), &Tab.workflows.view().actions[0], &Subject.init("w1", "Welcome").?);
        try testing.expectEqual(case.kind, outcome.kind);
        try testing.expectEqualStrings(case.message, outcome.message.slice());
        try testing.expect(std.mem.find(u8, fixture.fake.requests.items[0], "[\"setWorkflowEnabled\"],[\"w1\",true]") != null);
    }
}
