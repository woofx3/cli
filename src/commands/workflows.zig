//! `woofx3 workflows`: the automations on the engine and their runs.

const std = @import("std");
const safe = @import("../safe_text.zig").safe;
const spec = @import("../cli/spec.zig");
const Invocation = @import("../cli/invocation.zig").Invocation;
const Value = std.json.Value;

/// Above any real engine's count, because the engine's own page is short.
const list_page_size = 1000;

const id_argument: spec.Positional = .{ .name = "id", .summary = "The workflow's id, from 'woofx3 workflows list'" };

pub const noun: spec.Noun = .{
    .name = "workflows",
    .summary = "Manage and run the engine's workflows",
    .action = .{ .verbs = &.{
        .{ .name = "list", .summary = "List the workflows", .scopes = &.{"automation:read"}, .run = list },
        .{
            .name = "show",
            .summary = "Show one workflow; --output json includes its steps",
            .positionals = &.{id_argument},
            .scopes = &.{"automation:read"},
            .run = show,
        },
        .{ .name = "enable", .summary = "Turn a workflow on", .positionals = &.{id_argument}, .scopes = &.{"automation:write"}, .run = enable },
        .{ .name = "disable", .summary = "Turn a workflow off", .positionals = &.{id_argument}, .scopes = &.{"automation:write"}, .run = disable },
        .{
            .name = "run",
            .summary = "Run a workflow now",
            .positionals = &.{.{ .name = "workflow", .summary = "The workflow's name or id" }},
            .flags = &.{.{
                .name = "payload",
                .value = "<json>",
                .summary = "Run it as if its trigger had received this JSON object; its conditions apply",
            }},
            .scopes = &.{"stream:control"},
            .run = run,
        },
        .{
            .name = "runs",
            .summary = "List recent runs, newest first",
            .positionals = &.{.{ .name = "id", .summary = "Only runs of the workflow with this id", .is_required = false }},
            .flags = &.{spec.limit_flag},
            .scopes = &.{"automation:read"},
            .run = runs,
        },
    } },
};

fn list(ctx: *Invocation) spec.Error!void {
    const value = try ctx.call("getWorkflows", &.{try ctx.argument(.{ .page = 1, .pageSize = list_page_size })});
    try ctx.printList(value, "workflows", &.{
        .{ .header = "ID", .field = "id" },
        .{ .header = "NAME", .field = "name" },
        .{ .header = "ENABLED", .field = "isEnabled" },
        .{ .header = "UPDATED", .field = "updatedAt" },
    });
}

fn show(ctx: *Invocation) spec.Error!void {
    const id = ctx.args.required("id");
    const value = try ctx.call("getWorkflow", &.{.{ .string = id }});
    if (value == .null) {
        return ctx.fail("there is no workflow with the id '{s}'; see 'woofx3 workflows list'", .{id});
    }
    try ctx.printFields(value, &.{ "id", "name", "description", "isEnabled", "createdAt", "updatedAt", "stats" });
}

fn enable(ctx: *Invocation) spec.Error!void {
    try setEnabled(ctx, true);
}

fn disable(ctx: *Invocation) spec.Error!void {
    try setEnabled(ctx, false);
}

fn setEnabled(ctx: *Invocation, wanted: bool) spec.Error!void {
    const id = ctx.args.required("id");
    const value = try ctx.call("setWorkflowEnabled", &.{ .{ .string = id }, .{ .bool = wanted } });
    const result = try ctx.read(struct { isEnabled: bool }, value, "it does not say whether the workflow is on");
    if (result.isEnabled != wanted) {
        return ctx.fail("the engine left the workflow {s}", .{if (result.isEnabled) "on" else "off"});
    }
    try ctx.printDone(value, "the workflow {s} is {s}", .{ id, if (wanted) "on" else "off" });
}

fn run(ctx: *Invocation) spec.Error!void {
    const workflow: Value = .{ .string = ctx.args.required("workflow") };
    const value = if (ctx.args.flag("payload")) |text| value: {
        const payload = std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            else => .null,
        };
        if (payload != .object) {
            return ctx.failUsage("--payload must be a JSON object, such as '{{\"amount\": 5}}'", .{});
        }
        // Between the name and the options: parameters, user id, trigger id
        // and origin, none of which apply.
        break :value try ctx.call("triggerWorkflowByName", &.{
            workflow, .{ .object = .empty }, .null, .null, .null, try ctx.argument(.{ .triggerData = payload }),
        });
    } else try ctx.call("triggerWorkflowByName", &.{workflow});

    const answer = try ctx.read(struct { status: []const u8, message: []const u8 }, value, "it does not say whether the workflow runs");
    if (std.mem.eql(u8, answer.status, "conditions_not_met")) {
        return ctx.fail("the workflow did not run: {f}", .{safe(answer.message)});
    }
    try ctx.printDone(value, "{f}; 'woofx3 workflows runs' shows how it went", .{safe(answer.message)});
}

fn runs(ctx: *Invocation) spec.Error!void {
    const query = try ctx.argument(.{ .workflowId = ctx.args.positional("id"), .limit = try ctx.limit() });
    try ctx.printList(try ctx.call("getWorkflowRuns", &.{query}), null, &.{
        .{ .header = "ID", .field = "id" },
        .{ .header = "WORKFLOW", .field = "workflowName" },
        .{ .header = "STATUS", .field = "status" },
        .{ .header = "STARTED", .field = "startedAt" },
        .{ .header = "TOOK (MS)", .field = "duration" },
        .{ .header = "TRIGGER", .field = "trigger" },
    });
}

const testing = std.testing;
const Harness = @import("../testing/harness.zig").Harness;
const test_url = "https://engine.example.com";

test "list asks for every workflow" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .messages =
        \\["resolve",2,{"workflows":[[{"id":"w1","name":"Hello","isEnabled":true,"updatedAt":"u"}]],"total":1,"page":1,"pageSize":1000}]
    }});
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "workflows", "list" });
    try harness.expectCall(0, "getWorkflows", "[{\"page\":1,\"pageSize\":1000}]");
    try harness.expectStdout("ID  NAME   ENABLED  UPDATED\nw1  Hello  true     u\n");
}

test "show tells an unknown id" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"id\":\"w1\",\"name\":\"Hello\",\"description\":\"\",\"definition\":{\"steps\":[[]]}}]" },
        .{ .messages = "[\"resolve\",2,null]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "workflows", "show", "w1" });
    try harness.expectCall(0, "getWorkflow", "[\"w1\"]");
    try harness.expectStdout("FIELD        VALUE\nid           w1\nname         Hello\ndescription  -\n");
    try harness.run(.failure, &.{ "workflows", "show", "w2" });
    try harness.expectStderrHas("there is no workflow with the id 'w2'");
}

test "enable and disable" {
    const cases = [_]struct { verb: []const u8, args: []const u8, answer: []const u8, exit: @import("../cli/app.zig").ExitCode, stderr: []const u8 }{
        .{ .verb = "enable", .args = "[\"w1\",true]", .answer = "true", .exit = .ok, .stderr = "the workflow w1 is on\n" },
        .{ .verb = "disable", .args = "[\"w1\",false]", .answer = "false", .exit = .ok, .stderr = "the workflow w1 is off\n" },
        .{ .verb = "enable", .args = "[\"w1\",true]", .answer = "false", .exit = .failure, .stderr = "error: the engine left the workflow off\n" },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buffer, "[\"resolve\",2,{{\"id\":\"w1\",\"isEnabled\":{s}}}]", .{case.answer});
        var harness: Harness = undefined;
        try harness.init(&.{.{ .messages = reply }});
        defer harness.deinit();
        try harness.signIn("home", test_url);
        try harness.run(case.exit, &.{ "workflows", case.verb, "w1" });
        try harness.expectCall(0, "setWorkflowEnabled", case.args);
        try testing.expectEqualStrings(case.stderr, harness.stderr.written());
    }
}

test "run sends a payload as the trigger's data" {
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .messages = "[\"resolve\",2,{\"executionId\":\"\",\"status\":\"requested\",\"message\":\"Requested a run\",\"triggerId\":\"t\"}]" },
        .{ .messages = "[\"resolve\",2,{\"executionId\":\"e\",\"status\":\"started\",\"message\":\"Started\",\"triggerId\":\"t\"}]" },
        .{ .messages = "[\"resolve\",2,{\"executionId\":\"\",\"status\":\"conditions_not_met\",\"message\":\"amount gt 9\",\"triggerId\":\"t\"}]" },
    });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "workflows", "run", "Hello" });
    try harness.expectCall(0, "triggerWorkflowByName", "[\"Hello\"]");
    try harness.expectStderrHas("Requested a run; ");
    try harness.run(.ok, &.{ "workflows", "run", "Hello", "--payload", "{\"amount\":5}" });
    try harness.expectCall(1, "triggerWorkflowByName", "[\"Hello\",{},null,null,null,{\"triggerData\":{\"amount\":5}}]");
    try harness.run(.failure, &.{ "workflows", "run", "Hello", "--payload", "{\"amount\":5}" });
    try harness.expectStderrHas("the workflow did not run: amount gt 9");
    for ([_][]const u8{ "", "5", "[]", "{" }) |payload| {
        try harness.run(.usage, &.{ "workflows", "run", "Hello", "--payload", payload });
    }
}

test "runs can be narrowed" {
    const row = "{\"id\":\"e1\",\"workflowId\":\"w1\",\"workflowName\":\"Hello\",\"status\":\"completed\",\"startedAt\":\"s\",\"duration\":12,\"trigger\":\"manual\"}";
    var harness: Harness = undefined;
    try harness.init(&.{ .{ .messages = "[\"resolve\",2,[[" ++ row ++ "]]]" }, .{ .messages = "[\"resolve\",2,[[]]]" } });
    defer harness.deinit();
    try harness.signIn("home", test_url);
    try harness.run(.ok, &.{ "workflows", "runs", "w1", "--limit", "5" });
    try harness.expectCall(0, "getWorkflowRuns", "[{\"workflowId\":\"w1\",\"limit\":5}]");
    try harness.expectStdout("ID  WORKFLOW  STATUS     STARTED  TOOK (MS)  TRIGGER\ne1  Hello     completed  s        12         manual\n");
    try harness.run(.ok, &.{ "workflows", "runs" });
    try harness.expectCall(1, "getWorkflowRuns", "[{}]");
    for ([_][]const u8{ "0", "-1", "x", "" }) |limit| {
        try harness.run(.usage, &.{ "workflows", "runs", try std.fmt.allocPrint(harness.arena(), "--limit={s}", .{limit}) });
    }
}
