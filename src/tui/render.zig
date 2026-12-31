//! Draws the model's state. Reads it, never changes it.

const std = @import("std");
const vaxis = @import("vaxis");
const fetching = @import("fetch.zig");
const model = @import("model.zig");
const safe_text = @import("../safe_text.zig");
const view_module = @import("view.zig");
const Allocator = std.mem.Allocator;
const Failure = @import("../rpc/failure.zig").Failure;
const Part = view_module.Part;
const Section = view_module.Section;
const State = model.State;
const Style = vaxis.Style;
const Tab = @import("tabs.zig").Tab;
const Window = vaxis.Window;

/// Below this nothing useful fits.
const min_width = 40;
const min_height = 10;

const ellipsis = "\u{2026}";
const column_gap = 2;
/// Rows above the body: the tab bar and a blank line.
const body_top = 2;
/// Rows below it: a blank line, the status and the key hints.
const footer_height = 3;

const Styles = struct {
    const plain: Style = .{};
    const faint: Style = .{ .dim = true };
    const strong: Style = .{ .bold = true };
    const selected: Style = .{ .reverse = true };
    const good: Style = .{ .fg = .{ .index = 2 } };
    const warning: Style = .{ .fg = .{ .index = 3 } };
    const bad: Style = .{ .fg = .{ .index = 1 } };
};

/// Draws one frame. The window keeps slices of `frame` until it is rendered.
pub fn draw(state: *const State, window: Window, frame: Allocator) Allocator.Error!void {
    window.clear();
    window.hideCursor();
    const canvas: Canvas = .{ .window = window, .frame = frame };
    if (window.width < min_width or window.height < min_height) {
        _ = try canvas.print(0, 0, Styles.plain, "Enlarge to {d}x{d}", .{ min_width, min_height });
        return;
    }
    try drawTabs(state, canvas);
    try drawFooter(state, canvas);
    const body: Canvas = .{
        .window = window.child(.{ .y_off = body_top, .height = window.height - body_top - footer_height }),
        .frame = frame,
    };
    if (state.link == .unauthorized) {
        try drawSignedOut(state, body);
    } else {
        try drawView(state, body);
    }
    switch (state.overlay) {
        .none => {},
        .help => try drawHelp(canvas),
        .contexts => |highlighted| try drawContexts(state, canvas, highlighted),
        .confirm => |*question| try drawQuestion(canvas, question),
    }
}

/// A window, and memory for the texts put on it. Every text goes through here,
/// which is where control characters from an engine are stopped.
const Canvas = struct {
    window: Window,
    frame: Allocator,

    /// Puts one line at `col`, cut with an ellipsis at `limit` columns or the
    /// window's edge. Returns the columns it took.
    fn put(canvas: Canvas, col: usize, row: usize, limit: usize, style: Style, text: []const u8) Allocator.Error!usize {
        const window = canvas.window;
        const room = @min(limit, @as(usize, window.width) -| col);
        if (room == 0 or row >= window.height) {
            return 0;
        }
        const method = window.screen.width_method;
        // Every column shown takes at least a byte, so reading on past a long
        // text's visible part would be wasted.
        const safe = try canvas.clean(text[0..@min(text.len, max_bytes_per_column * (room + 1))]);
        const is_cut = vaxis.gwidth.gwidth(safe, method) > room;
        var clip: vaxis.gwidth.ClipIterator = .init(safe, if (is_cut) room - 1 else room, method);
        var used: usize = 0;
        while (clip.next()) |piece| {
            if (piece.width == 0) {
                continue;
            }
            window.writeCell(@intCast(col + used), @intCast(row), .{
                .char = .{ .grapheme = piece.text, .width = @intCast(piece.width) },
                .style = style,
            });
            used += piece.width;
        }
        if (is_cut) {
            window.writeCell(@intCast(col + used), @intCast(row), .{ .char = .{ .grapheme = ellipsis, .width = 1 }, .style = style });
            used += 1;
        }
        return used;
    }

    /// Generous for one character and the marks combined with it.
    const max_bytes_per_column = 64;

    fn print(canvas: Canvas, col: usize, row: usize, style: Style, comptime format: []const u8, args: anytype) Allocator.Error!usize {
        const text = try std.fmt.allocPrint(canvas.frame, format, args);
        return canvas.put(col, row, canvas.window.width, style, text);
    }

    /// Puts a text on as many lines as it needs. Returns how many that were.
    fn wrap(canvas: Canvas, row: usize, style: Style, text: []const u8) Allocator.Error!usize {
        if (row >= canvas.window.height) {
            return 0;
        }
        const segments = [_]vaxis.Segment{.{ .text = try canvas.clean(text), .style = style }};
        const end = canvas.window.print(&segments, .{ .row_offset = @intCast(row), .wrap = .word });
        return end.row - row + @intFromBool(end.col > 0);
    }

    fn fillRow(canvas: Canvas, row: usize, style: Style) void {
        for (0..canvas.window.width) |col| {
            canvas.window.writeCell(@intCast(col), @intCast(row), .{ .style = style });
        }
    }

    fn clean(canvas: Canvas, text: []const u8) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = try .initCapacity(canvas.frame, text.len);
        safe_text.write(&out.writer, text) catch return error.OutOfMemory;
        return out.written();
    }

    fn width(canvas: Canvas, text: []const u8) Allocator.Error!usize {
        const visible = text[0..@min(text.len, max_bytes_per_column * @as(usize, canvas.window.width))];
        return vaxis.gwidth.gwidth(try canvas.clean(visible), canvas.window.screen.width_method);
    }

    /// A bordered box in the middle, with blank insides of the given size.
    fn box(canvas: Canvas, wanted_width: usize, wanted_height: usize) Canvas {
        const window = canvas.window;
        const outer_width: u16 = @intCast(@min(wanted_width + 4, window.width));
        const outer_height: u16 = @intCast(@min(wanted_height + 2, window.height));
        const outer = window.child(.{
            .x_off = @intCast((window.width - outer_width) / 2),
            .y_off = @intCast((window.height - outer_height) / 2),
            .width = outer_width,
            .height = outer_height,
        });
        outer.clear();
        const inner = outer.child(.{ .border = .{ .where = .all } });
        return .{
            .window = inner.child(.{ .x_off = 1, .width = inner.width - 2 }),
            .frame = canvas.frame,
        };
    }
};

fn drawTabs(state: *const State, canvas: Canvas) Allocator.Error!void {
    var full_width: usize = 0;
    for (Tab.all) |tab| {
        full_width += tab.view().title.len + tab_padding;
    }
    var col: usize = 0;
    for (Tab.all, 1..) |tab, number| {
        const is_active = tab == state.active;
        const style = if (is_active) Styles.selected else Styles.plain;
        if (is_active or full_width <= canvas.window.width) {
            col += try canvas.print(col, 0, style, " {d} {s} ", .{ number, tab.view().title });
        } else {
            col += try canvas.print(col, 0, style, " {d} ", .{number});
        }
    }
}

/// The number and the spaces around a tab's title.
const tab_padding = " 1  ".len;

fn drawFooter(state: *const State, canvas: Canvas) Allocator.Error!void {
    const row = canvas.window.height - 2;
    const context = state.contexts[state.context];
    var col = try canvas.print(0, row, Styles.strong, "{s}", .{context.name});
    col += try canvas.print(col, row, Styles.plain, "  {s}", .{context.address});
    if (context.is_exposed) {
        col += try canvas.print(col, row, Styles.warning, " (not encrypted)", .{});
    }
    const tab = state.tabs.getPtrConst(state.active);
    switch (state.link) {
        .connecting => col += try canvas.print(col, row, Styles.faint, "  connecting", .{}),
        .ok => col += try canvas.print(col, row, Styles.good, "  ok", .{}),
        .unauthorized => col += try canvas.print(col, row, Styles.bad, "  unauthorized", .{}),
        .retrying => {
            col += try canvas.print(col, row, Styles.bad, "  retrying", .{});
            const wait_ms = tab.next_fetch_ms - state.now_ms;
            if (!tab.is_loading and wait_ms > 0) {
                col += try canvas.print(col, row, Styles.bad, " in {d}s", .{secondsUp(wait_ms)});
            }
        },
    }
    if (tab.fetched_at_ms > 0) {
        const age_s = @divFloor(@max(state.now_ms - tab.fetched_at_ms, 0), std.time.ms_per_s);
        col += try canvas.print(col, row, Styles.faint, "  updated {d}s ago", .{age_s});
    }
    if (state.link == .retrying and state.notice.len == 0) {
        _ = try canvas.put(0, row + 1, canvas.window.width, Styles.bad, state.problem.slice());
    } else if (state.notice.len > 0) {
        _ = try canvas.put(0, row + 1, canvas.window.width, Styles.warning, state.notice.slice());
    } else {
        try drawHints(state, canvas, row + 1);
    }
}

fn secondsUp(ms: i64) i64 {
    return @divFloor(ms + std.time.ms_per_s - 1, std.time.ms_per_s);
}

fn drawHints(state: *const State, canvas: Canvas, row: usize) Allocator.Error!void {
    var col: usize = 0;
    if (state.is_acting) {
        col += try canvas.print(col, row, Styles.warning, "working...  ", .{});
    }
    for (state.active.view().actions) |action| {
        col += try canvas.print(col, row, Styles.strong, "{c} {s}  ", .{ action.key, action.label });
    }
    _ = try canvas.print(col, row, Styles.faint, "r refresh  c context  ? help  q quit", .{});
}

fn drawSignedOut(state: *const State, canvas: Canvas) Allocator.Error!void {
    const context = state.contexts[state.context];
    var row: usize = 1;
    row += try canvas.wrap(row, Styles.bad, try std.fmt.allocPrint(canvas.frame, "Signed out of {s}.", .{context.address}));
    row += 1;
    row += try canvas.wrap(row, Styles.plain, "Quit and run: woofx3 auth login");
    _ = try canvas.wrap(row, Styles.faint, "Or press c to choose another engine, or r to try again.");
}

// The view.

/// One line of a view's body. A view longer than the window is scrolled by line.
const Line = union(enum) {
    blank,
    title: usize,
    header: usize,
    row: struct { section: usize, row: usize, is_selected: bool },
    /// A remark in place of a section's rows.
    remark: struct { text: []const u8, style: Style },
};

fn drawView(state: *const State, canvas: Canvas) Allocator.Error!void {
    const view = state.active.view();
    const tab = state.tabs.getPtrConst(state.active);
    const fetched = if (tab.fetched) |*fetched| fetched else {
        _ = try canvas.put(0, 1, canvas.window.width, Styles.faint, "Loading...");
        return;
    };
    const sections = switch (fetched.content) {
        .sections => |sections| sections,
        .failure => |failure| {
            _ = try canvas.wrap(1, failureStyle(failure), try failureText(canvas.frame, view.parts[0], failure));
            return;
        },
    };

    var lines: std.ArrayList(Line) = .empty;
    var selected_line: usize = 0;
    var rows_before: usize = 0;
    for (sections, view.parts, 0..) |section, part, index| {
        if (index > 0) {
            try lines.append(canvas.frame, .blank);
        }
        try lines.append(canvas.frame, .{ .title = index });
        const table = switch (section) {
            .table => |table| table,
            .failure => |failure| {
                const text = try failureText(canvas.frame, part, failure);
                try lines.append(canvas.frame, .{ .remark = .{ .text = text, .style = failureStyle(failure) } });
                continue;
            },
        };
        if (table.rows.len == 0) {
            try lines.append(canvas.frame, .{ .remark = .{ .text = table.empty, .style = Styles.faint } });
            continue;
        }
        if (table.columns.len > 0) {
            try lines.append(canvas.frame, .{ .header = index });
        }
        for (0..table.rows.len) |row| {
            const is_selected = rows_before + row == tab.cursor;
            if (is_selected) {
                selected_line = lines.items.len;
            }
            try lines.append(canvas.frame, .{ .row = .{ .section = index, .row = row, .is_selected = is_selected } });
        }
        rows_before += table.rows.len;
    }

    const widths = try canvas.frame.alloc([]const usize, sections.len);
    for (widths, sections) |*section_widths, section| {
        section_widths.* = switch (section) {
            .table => |table| try columnWidths(canvas, table),
            .failure => &.{},
        };
    }

    const height = canvas.window.height;
    // The first row shows everything above it, the last one nothing below.
    const top = if (tab.cursor == 0) 0 else (selected_line + 1) -| height;
    for (0..height) |screen_row| {
        const index = top + screen_row;
        if (index >= lines.items.len) {
            break;
        }
        const line = if (screen_row == 0) pinned(lines.items[index], sections) else lines.items[index];
        try drawLine(canvas, screen_row, line, view.parts, sections, widths);
    }
}

/// Column names stay in sight when the rows under them are scrolled.
fn pinned(line: Line, sections: []const Section) Line {
    return switch (line) {
        .row => |row| if (!row.is_selected and sections[row.section].table.columns.len > 0) .{ .header = row.section } else line,
        else => line,
    };
}

fn drawLine(canvas: Canvas, screen_row: usize, line: Line, parts: []const Part, sections: []const Section, widths: []const []const usize) Allocator.Error!void {
    switch (line) {
        .blank => {},
        .title => |index| {
            const col = try canvas.put(0, screen_row, canvas.window.width, Styles.strong, parts[index].title);
            const table = switch (sections[index]) {
                .table => |table| table,
                .failure => return,
            };
            const total = table.total orelse return;
            if (total > table.rows.len) {
                _ = try canvas.print(col, screen_row, Styles.faint, " (first {d} of {d})", .{ table.rows.len, total });
            } else {
                _ = try canvas.print(col, screen_row, Styles.faint, " ({d})", .{total});
            }
        },
        .header => |index| try drawCells(canvas, screen_row, Styles.faint, widths[index], sections[index].table.columns),
        .row => |row| {
            const style = if (row.is_selected) Styles.selected else Styles.plain;
            canvas.fillRow(screen_row, style);
            try drawCells(canvas, screen_row, style, widths[row.section], sections[row.section].table.rows[row.row].cells);
        },
        .remark => |remark| _ = try canvas.put(0, screen_row, canvas.window.width, remark.style, remark.text),
    }
}

fn drawCells(canvas: Canvas, screen_row: usize, style: Style, widths: []const usize, cells: []const []const u8) Allocator.Error!void {
    var col: usize = 0;
    for (widths, cells) |width, cell| {
        _ = try canvas.put(col, screen_row, width, style, cell);
        col += width + column_gap;
    }
}

/// As wide as each column's longest cell. When that is too much, the widest
/// column gives way first, so short columns stay whole the longest.
fn columnWidths(canvas: Canvas, table: view_module.Table) Allocator.Error![]const usize {
    if (table.rows.len == 0) {
        return &.{};
    }
    const widths = try canvas.frame.alloc(usize, table.rows[0].cells.len);
    @memset(widths, 1);
    for (widths[0..table.columns.len], table.columns) |*width, column| {
        width.* = @max(width.*, column.len);
    }
    for (table.rows) |row| {
        for (widths, row.cells) |*width, cell| {
            width.* = @max(width.*, @min(try canvas.width(cell), canvas.window.width));
        }
    }
    const room = canvas.window.width - column_gap * (widths.len - 1);
    while (sum(widths) > room) {
        widths[std.mem.findMax(usize, widths)] -= 1;
    }
    return widths;
}

fn sum(widths: []const usize) usize {
    var total: usize = 0;
    for (widths) |width| {
        total += width;
    }
    return total;
}

fn failureText(frame: Allocator, part: Part, failure: Failure) Allocator.Error![]const u8 {
    if (failure == .missing_method) {
        if (part.unsupported) |remark| {
            return remark;
        }
    }
    var text: std.Io.Writer.Allocating = .init(frame);
    fetching.writeFailure(&text.writer, failure) catch return error.OutOfMemory;
    return text.written();
}

/// What the key or the engine cannot do is a fact, not a fault.
fn failureStyle(failure: Failure) Style {
    return switch (failure) {
        .scope_refused, .missing_method => Styles.warning,
        else => Styles.bad,
    };
}

// Overlays.

const help_lines = [_][2][]const u8{
    .{ "1-6, Tab, Shift-Tab", "switch tabs" },
    .{ "j k, arrows", "move" },
    .{ "r", "refresh now" },
    .{ "c", "choose another engine" },
    .{ "q, Ctrl-C", "quit" },
    .{ "", "" },
    .{ "Alerts: s", "skip the current alert" },
    .{ "Alerts: x", "clear the queue" },
    .{ "Workflows: e", "enable or disable" },
    .{ "Keys: d", "revoke the key" },
};

fn drawHelp(canvas: Canvas) Allocator.Error!void {
    const key_width = 21;
    const box = canvas.box(key_width + 23, help_lines.len);
    for (help_lines, 0..) |line, row| {
        _ = try box.put(0, row, key_width, Styles.strong, line[0]);
        _ = try box.put(key_width, row, box.window.width, Styles.plain, line[1]);
    }
}

fn drawContexts(state: *const State, canvas: Canvas, highlighted: usize) Allocator.Error!void {
    var name_width: usize = 0;
    for (state.contexts) |context| {
        name_width = @max(name_width, context.name.len);
    }
    const box = canvas.box(canvas.window.width * 3 / 4, state.contexts.len + 2);
    _ = try box.put(0, 0, box.window.width, Styles.strong, "Choose an engine (Enter, or Escape to stay)");
    const height = box.window.height -| 2;
    const top = (highlighted + 1) -| height;
    for (state.contexts[top..], top..) |context, index| {
        const row = index - top + 2;
        if (row >= box.window.height) {
            break;
        }
        const style = if (index == highlighted) Styles.selected else Styles.plain;
        box.fillRow(row, style);
        const name = try box.put(0, row, box.window.width / 2, style, context.name);
        const col = @max(name, @min(name_width, box.window.width / 2)) + column_gap;
        const suffix = if (context.is_signed_in) "" else " (signed out)";
        _ = try box.print(col, row, style, "{s}{s}", .{ context.address, suffix });
    }
}

fn drawQuestion(canvas: Canvas, question: *const model.Question) Allocator.Error!void {
    var text: std.Io.Writer.Allocating = .init(canvas.frame);
    question.action.ask(&text.writer, &question.subject) catch return error.OutOfMemory;
    const width: usize = @min(60, canvas.window.width - 4);
    // Words are not split, so a line may end early: room for one more of those
    // than the text would fill.
    const height = try canvas.width(text.written()) / width + 2;
    const box = canvas.box(width, height + 2);
    const used = try box.wrap(0, Styles.plain, text.written());
    _ = try box.put(0, used + 1, box.window.width, Styles.strong, "y yes   n no (default)");
}

const testing = std.testing;
const Fetched = fetching.Fetched;
const Row = view_module.Row;

/// A state, and a screen in memory to draw it on.
const Easel = struct {
    arena_state: std.heap.ArenaAllocator,
    prng: std.Random.DefaultPrng,
    state: State,
    screen: vaxis.Screen,

    const contexts = [_]model.Context{
        .{ .name = "home", .address = "engine.example.com" },
        .{ .name = "lan", .address = "engine.lan:5050", .is_exposed = true, .is_signed_in = false },
    };

    fn init(easel: *Easel, cols: u16, rows: u16) !void {
        easel.arena_state = .init(testing.allocator);
        easel.prng = .init(1);
        easel.state = .init(.{}, easel.prng.random(), &contexts, 0, 1_000_000);
        easel.screen = try .init(testing.allocator, .{ .cols = cols, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
    }

    fn deinit(easel: *Easel) void {
        easel.screen.deinit(testing.allocator);
        easel.state.deinit();
        easel.arena_state.deinit();
    }

    fn show(easel: *Easel, tab: Tab, content: Fetched.Content) void {
        easel.state.active = tab;
        easel.state.link = .ok;
        easel.state.tabs.set(tab, .{
            .fetched = .{ .arena = .init(testing.allocator), .content = content },
            .fetched_at_ms = easel.state.now_ms - 3_000,
            .next_fetch_ms = easel.state.now_ms + 2_000,
        });
    }

    /// The screen's text, with the blanks at the end of each line dropped.
    fn lines(easel: *Easel) ![]const []const u8 {
        const arena = easel.arena_state.allocator();
        const window: Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = easel.screen.width,
            .height = easel.screen.height,
            .screen = &easel.screen,
        };
        try draw(&easel.state, window, arena);
        const result = try arena.alloc([]const u8, easel.screen.height);
        for (result, 0..) |*line, row| {
            var text: std.ArrayList(u8) = .empty;
            var col: u16 = 0;
            while (col < easel.screen.width) {
                const cell = easel.screen.readCell(col, @intCast(row)).?;
                try text.appendSlice(arena, cell.char.grapheme);
                col += @max(1, cell.char.width);
            }
            line.* = std.mem.trimEnd(u8, text.items, " ");
        }
        return result;
    }

    fn expect(easel: *Easel, expected: []const u8) !void {
        const text = try std.mem.join(easel.arena_state.allocator(), "\n", try easel.lines());
        try testing.expectEqualStrings(expected, text);
    }

    fn expectHas(easel: *Easel, part: []const u8) !void {
        const text = try std.mem.join(easel.arena_state.allocator(), "\n", try easel.lines());
        if (std.mem.find(u8, text, part) == null) {
            std.debug.print("missing: {s}\nscreen:\n{s}\n", .{ part, text });
            return error.TestExpectedText;
        }
    }
};

const workflow_rows = [_]Row{
    .{ .cells = &.{ "on", "Welcome new followers", "12", "2026-12-31 10:00:00" }, .subject = .init("w1", "Welcome new followers") },
    .{ .cells = &.{ "off", "Raid \u{1f43a} party", "0", "2026-12-30 09:00:00" }, .subject = .init("w2", "Raid party") },
};
const workflow_columns: []const []const u8 = &.{ "STATE", "NAME", "RUNS TODAY", "CHANGED (UTC)" };
const workflows: Fetched.Content = .{ .sections = &.{
    .{ .table = .{ .columns = workflow_columns, .rows = &workflow_rows, .total = 2 } },
} };

test "a view with data" {
    var easel: Easel = undefined;
    try easel.init(80, 12);
    defer easel.deinit();
    easel.show(.workflows, workflows);
    easel.state.tabs.getPtr(.workflows).cursor = 1;
    try easel.expect(
        \\ 1 Overview  2 Stream  3 Alerts  4 Workflows  5 Modules  6 Keys
        \\
        \\Workflows (2)
        \\STATE  NAME                   RUNS TODAY  CHANGED (UTC)
        \\on     Welcome new followers  12          2026-12-31 10:00:00
        \\off    Raid 🐺 party          0           2026-12-30 09:00:00
        \\
        \\
        \\
        \\
        \\home  engine.example.com  ok  updated 3s ago
        \\e enable/disable  r refresh  c context  ? help  q quit
    );
    try testing.expect(easel.screen.readCell(0, 5).?.style.reverse);
    try testing.expect(!easel.screen.readCell(0, 4).?.style.reverse);
    try testing.expect(easel.screen.readCell(42, 0).?.style.reverse);
}

test "a narrow terminal cuts the widest columns first" {
    var easel: Easel = undefined;
    try easel.init(44, 10);
    defer easel.deinit();
    easel.show(.workflows, workflows);
    const lines = try easel.lines();
    try testing.expectEqualStrings(" 1  2  3  4 Workflows  5  6", lines[0]);
    try testing.expectEqualStrings("STATE  NAME         RUNS TODAY  CHANGED (UT\u{2026}", lines[3]);
    try testing.expectEqualStrings("on     Welcome ne\u{2026}  12          2026-12-31 \u{2026}", lines[4]);
    try testing.expectEqualStrings("home  engine.example.com  ok  updated 3s ago", lines[8]);
}

test "a terminal below the least size says so" {
    for ([_][2]u16{ .{ 39, 24 }, .{ 80, 9 }, .{ 5, 1 }, .{ 0, 0 } }) |size| {
        var easel: Easel = undefined;
        try easel.init(size[0], size[1]);
        defer easel.deinit();
        const lines = try easel.lines();
        if (size[0] > 18) {
            try testing.expectEqualStrings("Enlarge to 40x10", lines[0]);
        }
    }
}

test "states of a view" {
    const empty: Fetched.Content = .{ .sections = &.{.{ .table = .{ .rows = &.{}, .total = 0, .empty = "This engine has no workflows." } }} };
    const cases = [_]struct { tab: Tab, content: Fetched.Content, expected: []const u8 }{
        .{ .tab = .workflows, .content = empty, .expected = "\n\nWorkflows (0)\nThis engine has no workflows.\n" },
        .{
            .tab = .alerts,
            .content = .{ .failure = .{ .scope_refused = "getAlertQueue requires the scope stream:read" } },
            .expected = "\n\n\nThis key lacks the scope stream:read\n",
        },
        .{
            .tab = .keys,
            .content = .{ .failure = .{ .missing_method = "listApiKeys" } },
            .expected = "\n\n\nThis engine does not support API keys yet. Update it to use them.\n",
        },
        .{
            .tab = .modules,
            .content = .{ .failure = .{ .remote = .{ .name = "Error", .message = "the database is away" } } },
            .expected = "\n\n\nthe engine reported Error: the database is away\n",
        },
    };
    for (cases) |case| {
        var easel: Easel = undefined;
        try easel.init(80, 12);
        defer easel.deinit();
        easel.show(case.tab, case.content);
        try easel.expectHas(case.expected);
    }
}

test "one part of a view may fail alone" {
    var easel: Easel = undefined;
    try easel.init(80, 14);
    defer easel.deinit();
    easel.show(.stream, .{ .sections = &.{
        .{ .table = .{ .rows = &.{.{ .cells = &.{ "Status", "offline" } }} } },
        .{ .failure = .{ .scope_refused = "listEvents requires the scope stream:read" } },
    } });
    try easel.expectHas("Stream\nStatus  offline\n\nRecent events\nThis key lacks the scope stream:read\n");
}

test "before the first result, and without a credential" {
    var easel: Easel = undefined;
    try easel.init(80, 12);
    defer easel.deinit();
    try easel.expectHas("\n\n\nLoading...\n");
    try easel.expectHas("home  engine.example.com  connecting\n");
    easel.state.link = .unauthorized;
    easel.state.context = 1;
    try easel.expectHas("Signed out of engine.lan:5050.\n\nQuit and run: woofx3 auth login\n");
    try easel.expectHas("lan  engine.lan:5050 (not encrypted)  unauthorized\n");
}

test "a lost engine leaves the last result on screen" {
    var easel: Easel = undefined;
    try easel.init(80, 12);
    defer easel.deinit();
    easel.show(.workflows, workflows);
    easel.state.link = .retrying;
    easel.state.problem = .cut("the engine did not answer in time");
    try easel.expectHas("Welcome new followers");
    try easel.expectHas("home  engine.example.com  retrying in 2s  updated 3s ago\nthe engine did not answer in time");
}

test "a long list scrolls with the selection under its column names" {
    var easel: Easel = undefined;
    try easel.init(80, 12);
    defer easel.deinit();
    const rows = comptime rows: {
        var list: [20]Row = undefined;
        for (&list, 0..) |*row, index| {
            row.* = .{ .cells = &.{std.fmt.comptimePrint("module-{d}", .{index})} };
        }
        break :rows list;
    };
    easel.show(.modules, .{ .sections = &.{.{ .table = .{ .columns = &.{"NAME"}, .rows = &rows, .total = 90 } }} });
    try easel.expectHas("Modules (first 20 of 90)\nNAME\nmodule-0\n");
    easel.state.tabs.getPtr(.modules).cursor = 19;
    const lines = try easel.lines();
    try testing.expectEqualStrings("NAME", lines[2]);
    try testing.expectEqualStrings("module-14", lines[3]);
    try testing.expectEqualStrings("module-19", lines[8]);
    try testing.expect(easel.screen.readCell(0, 8).?.style.reverse);
}

test "text from an engine cannot carry an escape sequence to the terminal" {
    var easel: Easel = undefined;
    try easel.init(80, 12);
    defer easel.deinit();
    const hostile = "a\x1b[2J\x1b]0;owned\x07b\nc\u{9b}31m";
    easel.show(.modules, .{ .sections = &.{.{ .table = .{ .columns = &.{"NAME"}, .rows = &.{.{ .cells = &.{hostile} }} } }} });
    try easel.expectHas("a?[2J?]0;owned?b?c?31m\n");
    easel.state.notice = .cut(hostile);
    try easel.expectHas("a?[2J?]0;owned?b?c?31m");
    easel.show(.modules, .{ .failure = .{ .remote = .{ .name = "Error", .message = hostile } } });
    easel.state.overlay = .{ .confirm = .{ .action = &Tab.keys.view().actions[0], .subject = view_module.Subject.init("k1", hostile).? } };
    _ = try easel.lines();
    for (easel.screen.buf) |cell| {
        for (cell.char.grapheme) |byte| {
            try testing.expect(byte >= 0x20 and byte != 0x7f);
        }
    }
}

test "a question names what it is about" {
    var easel: Easel = undefined;
    try easel.init(80, 16);
    defer easel.deinit();
    easel.show(.workflows, workflows);
    easel.state.overlay = .{ .confirm = .{ .action = &Tab.workflows.view().actions[0], .subject = workflow_rows[1].subject.? } };
    try easel.expectHas("Enable the workflow 'Raid party'? It runs from now on");
    try easel.expectHas("y yes   n no (default)");
}

test "the longest question fits the smallest terminal" {
    var easel: Easel = undefined;
    try easel.init(min_width, min_height);
    defer easel.deinit();
    const subject = view_module.Subject.init("01234567-89ab-cdef-0123-456789abcdef", "a-key-with-quite-a-long-name").?;
    easel.state.overlay = .{ .confirm = .{ .action = &Tab.keys.view().actions[0], .subject = subject } };
    try easel.expectHas("cannot be undone.");
    try easel.expectHas("y yes   n no (default)");
}

test "help and the list of contexts" {
    var easel: Easel = undefined;
    try easel.init(80, 16);
    defer easel.deinit();
    easel.state.overlay = .help;
    try easel.expectHas("Workflows: e         enable or disable");
    easel.state.overlay = .{ .contexts = 1 };
    try easel.expectHas("home  engine.example.com");
    try easel.expectHas("lan   engine.lan:5050 (signed out)");
}
