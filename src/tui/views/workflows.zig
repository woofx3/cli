//! The workflows, and a switch for each.

const std = @import("std");
const view_module = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Subject = view_module.Subject;
const Value = std.json.Value;
const Writer = std.Io.Writer;

pub const view: view_module.View = .{
    .title = "Workflows",
    .parts = &.{
        .{ .title = "Workflows", .method = "getWorkflows", .args = "[{\"page\":1,\"pageSize\":200}]", .read = readWorkflows },
    },
    .actions = &.{toggle},
};

const toggle: view_module.Action = .{
    .key = 'e',
    .label = "enable/disable",
    .method = "setWorkflowEnabled",
    .needs_row = true,
    .args = toggleArgs,
    .ask = askToggle,
    .report = reportToggle,
};

fn readWorkflows(arena: Allocator, result: Value) view_module.ReadError!view_module.Table {
    const Page = struct {
        workflows: []const struct {
            id: []const u8,
            name: []const u8,
            isEnabled: bool,
            stats: struct { runsToday: u64 = 0, successRate: f64 = 0 } = .{},
            updatedAt: []const u8 = "",
        },
        total: u64,
    };
    const page = try view_module.parse(Page, arena, result);
    const rows = try arena.alloc(view_module.Row, page.workflows.len);
    for (rows, page.workflows) |*row, workflow| {
        var subject = Subject.init(workflow.id, workflow.name);
        if (subject) |*known| {
            known.is_enabled = workflow.isEnabled;
        }
        row.* = .{
            .cells = try arena.dupe([]const u8, &.{
                if (workflow.isEnabled) "on" else "off",
                workflow.name,
                try std.fmt.allocPrint(arena, "{d}", .{workflow.stats.runsToday}),
                try view_module.utcTime(arena, workflow.updatedAt),
            }),
            .subject = subject,
        };
    }
    return .{
        .columns = &.{ "STATE", "NAME", "RUNS TODAY", "CHANGED (UTC)" },
        .rows = rows,
        .total = page.total,
        .empty = "This engine has no workflows.",
    };
}

fn toggleArgs(arena: Allocator, subject: *const Subject) Allocator.Error![]const Value {
    return arena.dupe(Value, &.{ .{ .string = subject.id.slice() }, .{ .bool = !subject.is_enabled } });
}

fn askToggle(writer: *Writer, subject: *const Subject) Writer.Error!void {
    if (subject.is_enabled) {
        try writer.print("Disable the workflow '{s}'? It stops running until it is enabled again.", .{subject.name.slice()});
    } else {
        try writer.print("Enable the workflow '{s}'? It runs from now on whenever its trigger fires.", .{subject.name.slice()});
    }
}

fn reportToggle(arena: Allocator, writer: *Writer, subject: *const Subject, result: Value) (Writer.Error || view_module.ReadError)!void {
    const changed = try view_module.parse(struct { isEnabled: bool }, arena, result);
    try writer.print("The workflow '{s}' is {s}.", .{ subject.name.slice(), if (changed.isEnabled) "enabled" else "disabled" });
}

const testing = std.testing;
const expectAction = @import("../testing.zig").expectAction;
const expectCells = @import("../testing.zig").expectCells;

test readWorkflows {
    try expectCells(readWorkflows,
        \\{"workflows":[
        \\  {"id":"w1","name":"Welcome","isEnabled":true,"definition":null,"stats":{"runsToday":3,"successRate":0.5},"updatedAt":"2026-12-31T10:00:00.000Z"},
        \\  {"id":"w2","name":"Raid","isEnabled":false}
        \\],"total":2,"page":1,"pageSize":200}
    , "on|Welcome|3|2026-12-31 10:00:00\noff|Raid|0|\n");
    try expectCells(readWorkflows, "{\"workflows\":[],\"total\":0}", "This engine has no workflows.");
}

test toggle {
    var subject = Subject.init("w1", "Welcome").?;
    const enable = "Enable the workflow 'Welcome'? It runs from now on whenever its trigger fires.";
    try expectAction(toggle, subject, enable, "[\"w1\",true]", "{\"id\":\"w1\",\"isEnabled\":true}", "The workflow 'Welcome' is enabled.");
    subject.is_enabled = true;
    const disable = "Disable the workflow 'Welcome'? It stops running until it is enabled again.";
    try expectAction(toggle, subject, disable, "[\"w1\",false]", "{\"id\":\"w1\",\"isEnabled\":false}", "The workflow 'Welcome' is disabled.");
    try testing.expectError(error.UnexpectedShape, expectAction(toggle, subject, disable, "[\"w1\",false]", "null", ""));
}
