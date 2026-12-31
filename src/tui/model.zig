//! The state of the terminal UI and everything that changes it. Nothing here
//! touches a terminal, a clock or the network: `update` takes what happened and
//! answers with what should be done.

const std = @import("std");
const vaxis = @import("vaxis");
const fetching = @import("fetch.zig");
const view_module = @import("view.zig");
const Action = view_module.Action;
const Failure = @import("../rpc/failure.zig").Failure;
const Fetched = fetching.Fetched;
const Io = std.Io;
const Key = vaxis.Key;
const Message = fetching.Message;
const Outcome = fetching.Outcome;
const Subject = view_module.Subject;
const Tab = @import("tabs.zig").Tab;

/// Everything about how often and how long.
pub const Options = struct {
    /// How often the model is told the time.
    tick: Io.Duration = .fromMilliseconds(250),
    /// Between two fetches of the view on screen.
    refresh_ms: i64 = 5_000,
    /// For each engine call.
    request_timeout: Io.Duration = .fromSeconds(10),
    /// The wait after a first failure, before jitter. It doubles with each more.
    backoff_first_ms: i64 = 1_000,
    backoff_max_ms: i64 = 30_000,
};

/// An engine the person can look at.
pub const Context = struct {
    name: []const u8,
    /// Host and port.
    address: []const u8,
    /// Credentials cross a network unencrypted.
    is_exposed: bool = false,
    is_signed_in: bool = true,
};

pub const Event = union(enum) {
    key: Key,
    /// Time has passed.
    tick,
    fetched: struct { tab: Tab, generation: u32, fetched: Fetched },
    acted: struct { tab: Tab, generation: u32, outcome: Outcome },
};

/// What the caller is to do, and answer with an event once done.
pub const Effect = union(enum) {
    none,
    quit,
    fetch: struct { context: usize, tab: Tab, generation: u32 },
    act: struct { context: usize, tab: Tab, generation: u32, action: *const Action, subject: Subject },
};

pub const Link = enum { connecting, ok, retrying, unauthorized };

pub const Overlay = union(enum) {
    none,
    help,
    /// Choosing a context. Payload: the highlighted one.
    contexts: usize,
    confirm: Question,
};

pub const Question = struct {
    action: *const Action,
    subject: Subject,
};

pub const TabState = struct {
    /// The last result, kept on screen while the engine cannot be reached.
    fetched: ?Fetched = null,
    fetched_at_ms: i64 = 0,
    /// Of the selected row, counted through all sections.
    cursor: usize = 0,
    next_fetch_ms: i64 = 0,
    is_loading: bool = false,
    /// Something changed after the request in flight was sent.
    is_outdated: bool = false,
};

pub const State = struct {
    options: Options,
    /// For the jitter of retries.
    random: std.Random,
    /// Not empty.
    contexts: []const Context,
    context: usize,
    /// Counts changes of context. A result from before the last one is dropped.
    generation: u32 = 0,
    now_ms: i64,
    active: Tab = .overview,
    tabs: std.EnumArray(Tab, TabState) = .initFill(.{}),
    overlay: Overlay = .none,
    link: Link = .connecting,
    failure_count: u32 = 0,
    /// Why `link` is `retrying`.
    problem: Message = .{},
    /// What came of the last action, until the next key.
    notice: Message = .{},
    is_acting: bool = false,

    pub fn init(options: Options, random: std.Random, contexts: []const Context, context: usize, now_ms: i64) State {
        std.debug.assert(context < contexts.len);
        std.debug.assert(options.refresh_ms > 0);
        std.debug.assert(options.backoff_first_ms > 0 and options.backoff_first_ms <= options.backoff_max_ms);
        var state: State = .{
            .options = options,
            .random = random,
            .contexts = contexts,
            .context = context,
            .now_ms = now_ms,
        };
        state.link = state.initialLink();
        return state;
    }

    pub fn deinit(state: *State) void {
        state.dropResults();
    }

    pub fn update(state: *State, event: Event, now_ms: i64) Effect {
        state.now_ms = now_ms;
        switch (event) {
            .tick => {},
            .key => |key| switch (state.press(key)) {
                .none => {},
                else => |effect| return effect,
            },
            .fetched => |reply| state.receive(reply.tab, reply.generation, reply.fetched),
            .acted => |reply| state.finish(reply.tab, reply.generation, reply.outcome),
        }
        return state.poll();
    }

    /// The selected row's place, or 0 without rows.
    pub fn cursor(state: *const State, tab: Tab) usize {
        return state.tabs.getPtrConst(tab).cursor;
    }

    // Keys.

    fn press(state: *State, key: Key) Effect {
        if (key.matches('c', .{ .ctrl = true })) {
            return .quit;
        }
        state.notice = .{};
        switch (state.overlay) {
            .none => return state.pressInView(key),
            .help => state.overlay = .none,
            .contexts => |*highlighted| {
                if (isUp(key)) {
                    highlighted.* -|= 1;
                } else if (isDown(key)) {
                    highlighted.* = @min(highlighted.* + 1, state.contexts.len - 1);
                } else if (key.matches(Key.enter, .{})) {
                    state.switchContext(highlighted.*);
                } else if (key.matchesAny(&.{ Key.escape, 'c', 'q' }, .{})) {
                    state.overlay = .none;
                }
            },
            .confirm => |question| {
                // Anything but a clear yes is a no.
                state.overlay = .none;
                if (!key.matches('y', .{})) {
                    state.say("Canceled, nothing was changed.");
                    return .none;
                }
                state.is_acting = true;
                return .{ .act = .{
                    .context = state.context,
                    .tab = state.active,
                    .generation = state.generation,
                    .action = question.action,
                    .subject = question.subject,
                } };
            },
        }
        return .none;
    }

    fn pressInView(state: *State, key: Key) Effect {
        if (key.matches('q', .{})) {
            return .quit;
        }
        if (key.matches('?', .{})) {
            state.overlay = .help;
        } else if (key.matches('c', .{})) {
            state.overlay = .{ .contexts = state.context };
        } else if (key.matches('r', .{})) {
            state.refresh();
        } else if (key.matches(Key.tab, .{})) {
            state.activate((@backingInt(state.active) + 1) % Tab.all.len);
        } else if (key.matches(Key.tab, .{ .shift = true })) {
            state.activate((@backingInt(state.active) + Tab.all.len - 1) % Tab.all.len);
        } else if (isUp(key)) {
            state.tabs.getPtr(state.active).cursor -|= 1;
        } else if (isDown(key)) {
            const tab = state.tabs.getPtr(state.active);
            const count = if (tab.fetched) |*fetched| fetched.rowCount() else 0;
            tab.cursor = @min(tab.cursor + 1, count -| 1);
        } else {
            for (0..Tab.all.len) |index| {
                if (key.matches(@intCast('1' + index), .{})) {
                    state.activate(index);
                    return .none;
                }
            }
            for (state.active.view().actions) |*action| {
                if (key.matches(action.key, .{})) {
                    state.propose(action);
                    return .none;
                }
            }
        }
        return .none;
    }

    fn activate(state: *State, index: usize) void {
        state.active = Tab.all[index];
        state.tabs.getPtr(state.active).next_fetch_ms = state.now_ms;
    }

    fn refresh(state: *State) void {
        state.tabs.getPtr(state.active).next_fetch_ms = state.now_ms;
        if (state.link == .unauthorized) {
            state.link = state.initialLink();
        }
    }

    fn propose(state: *State, action: *const Action) void {
        if (state.link == .unauthorized) {
            return;
        }
        if (state.is_acting) {
            return state.say("Still waiting for the last action to finish.");
        }
        if (!action.needs_row) {
            state.overlay = .{ .confirm = .{ .action = action, .subject = .{} } };
            return;
        }
        const tab = state.tabs.getPtrConst(state.active);
        const fetched = if (tab.fetched) |*fetched| fetched else return state.say("Nothing is selected.");
        const row = fetched.row(tab.cursor) orelse return state.say("Nothing is selected.");
        const subject = row.subject orelse return state.say("This one cannot be changed from here.");
        state.overlay = .{ .confirm = .{ .action = action, .subject = subject } };
    }

    fn switchContext(state: *State, index: usize) void {
        state.overlay = .none;
        state.dropResults();
        state.context = index;
        state.generation += 1;
        state.failure_count = 0;
        state.link = state.initialLink();
    }

    fn initialLink(state: *const State) Link {
        return if (state.contexts[state.context].is_signed_in) .connecting else .unauthorized;
    }

    fn dropResults(state: *State) void {
        for (&state.tabs.values) |*tab| {
            if (tab.fetched) |fetched| {
                fetched.deinit();
            }
            tab.* = .{};
        }
    }

    // Results.

    fn receive(state: *State, tab_name: Tab, generation: u32, fetched: Fetched) void {
        if (generation != state.generation) {
            fetched.deinit();
            return;
        }
        const tab = state.tabs.getPtr(tab_name);
        std.debug.assert(tab.is_loading);
        tab.is_loading = false;
        tab.next_fetch_ms = state.now_ms + state.options.refresh_ms;

        const failure: ?Failure = switch (fetched.content) {
            .sections => null,
            .failure => |failure| failure,
        };
        if (failure != null and failure.? == .authentication_refused) {
            state.link = .unauthorized;
            fetched.deinit();
            return;
        }
        // A reply that cannot be read usually comes from a proxy in front of an
        // engine that is down, so it is retried the same way.
        const is_unreachable = if (failure) |known| fetching.isAboutEngine(known) or known == .protocol else false;
        if (is_unreachable) {
            state.link = .retrying;
            state.problem = describe(failure.?);
            tab.next_fetch_ms = state.now_ms + state.backoff();
            if (tab.fetched != null and tab.fetched.?.content == .sections) {
                fetched.deinit();
                return;
            }
        } else {
            state.link = .ok;
            state.failure_count = 0;
            tab.fetched_at_ms = state.now_ms;
        }
        if (tab.is_outdated and !is_unreachable) {
            tab.is_outdated = false;
            tab.next_fetch_ms = state.now_ms;
        }
        tab.cursor = followRow(tab, &fetched);
        if (tab.fetched) |old| {
            old.deinit();
        }
        tab.fetched = fetched;
    }

    /// Where the selection goes when `fetched` replaces the tab's rows: with its
    /// row when that can be told, so that a refresh never puts another one under
    /// a finger about to press a key.
    fn followRow(tab: *const TabState, fetched: *const Fetched) usize {
        const count = fetched.rowCount();
        const clamped = @min(tab.cursor, count -| 1);
        const old = if (tab.fetched) |*old| old else return clamped;
        const row = old.row(tab.cursor) orelse return clamped;
        const subject = if (row.subject) |*subject| subject else return clamped;
        for (0..count) |index| {
            const candidate = if (fetched.row(index).?.subject) |*candidate| candidate else continue;
            if (std.mem.eql(u8, candidate.id.slice(), subject.id.slice())) {
                return index;
            }
        }
        return clamped;
    }

    fn finish(state: *State, tab_name: Tab, generation: u32, outcome: Outcome) void {
        state.is_acting = false;
        state.notice = outcome.message;
        // The action was sent to the engine of an earlier context.
        if (generation != state.generation) {
            return;
        }
        if (outcome.kind == .signed_out) {
            state.link = .unauthorized;
        }
        const tab = state.tabs.getPtr(tab_name);
        tab.next_fetch_ms = state.now_ms;
        tab.is_outdated = tab.is_loading;
    }

    fn describe(failure: Failure) Message {
        var buffer: [@sizeOf(Message)]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        // Running out of room only cuts the sentence short.
        fetching.writeFailure(&writer, failure) catch {};
        return .cut(writer.buffered());
    }

    fn say(state: *State, text: []const u8) void {
        state.notice = .cut(text);
    }

    // Polling.

    /// Fetches the view on screen when its time has come.
    fn poll(state: *State) Effect {
        const tab = state.tabs.getPtr(state.active);
        if (state.link == .unauthorized or tab.is_loading) {
            return .none;
        }
        const wait_ms = tab.next_fetch_ms - state.now_ms;
        // A wait longer than any this model sets means the clock was set back.
        if (wait_ms > 0 and wait_ms <= @max(state.options.refresh_ms, state.options.backoff_max_ms)) {
            return .none;
        }
        tab.is_loading = true;
        return .{ .fetch = .{ .context = state.context, .tab = state.active, .generation = state.generation } };
    }

    /// The wait before the next try: half of it fixed, half of it random, so
    /// that many clients do not return to a restarted engine all at once.
    fn backoff(state: *State) i64 {
        const doublings: u6 = @intCast(@min(state.failure_count, 20));
        state.failure_count +|= 1;
        const ceiling = @min(state.options.backoff_first_ms *| (@as(i64, 1) << doublings), state.options.backoff_max_ms);
        const fixed = @divFloor(ceiling, 2);
        return fixed + state.random.intRangeAtMost(i64, 0, ceiling - fixed);
    }
};

fn isUp(key: Key) bool {
    return key.matchesAny(&.{ 'k', Key.up, Key.kp_up }, .{});
}

fn isDown(key: Key) bool {
    return key.matchesAny(&.{ 'j', Key.down, Key.kp_down }, .{});
}

const testing = std.testing;
const Row = view_module.Row;
const Section = view_module.Section;

const test_contexts = [_]Context{
    .{ .name = "home", .address = "home.example.com" },
    .{ .name = "work", .address = "work.example.com" },
    .{ .name = "bare", .address = "bare.example.com", .is_signed_in = false },
};

/// A state with a clock and a seeded random source, driven by hand.
const Driver = struct {
    prng: std.Random.DefaultPrng,
    state: State,
    now_ms: i64,

    fn init(driver: *Driver) void {
        driver.prng = .init(1);
        driver.now_ms = 1_000_000;
        driver.state = .init(.{}, driver.prng.random(), &test_contexts, 0, driver.now_ms);
    }

    fn deinit(driver: *Driver) void {
        driver.state.deinit();
    }

    fn send(driver: *Driver, event: Event) Effect {
        return driver.state.update(event, driver.now_ms);
    }

    fn press(driver: *Driver, codepoint: u21) Effect {
        return driver.send(.{ .key = .{ .codepoint = codepoint } });
    }

    fn wait(driver: *Driver, ms: i64) Effect {
        driver.now_ms += ms;
        return driver.send(.tick);
    }

    fn reply(driver: *Driver, tab: Tab, content: Fetched.Content) Effect {
        return driver.replyFrom(driver.state.generation, tab, content);
    }

    fn replyFrom(driver: *Driver, generation: u32, tab: Tab, content: Fetched.Content) Effect {
        const fetched: Fetched = .{ .arena = .init(testing.allocator), .content = content };
        return driver.send(.{ .fetched = .{ .tab = tab, .generation = generation, .fetched = fetched } });
    }

    fn shown(driver: *const Driver, tab: Tab) ?Fetched.Content {
        const fetched = driver.state.tabs.getPtrConst(tab).fetched orelse return null;
        return fetched.content;
    }
};

fn rowsOf(comptime ids: []const []const u8) Fetched.Content {
    const rows = comptime rows: {
        @setEvalBranchQuota(10_000);
        var list: [ids.len]Row = undefined;
        for (&list, ids) |*row, id| {
            row.* = .{ .cells = &.{id}, .subject = Subject.init(id, id) };
        }
        break :rows list;
    };
    const sections = comptime [_]Section{.{ .table = .{ .rows = &rows } }};
    return .{ .sections = &sections };
}

test "tabs are switched by number and in turn, and fetched when shown" {
    const cases = [_]struct { key: Key, expected: Tab }{
        .{ .key = .{ .codepoint = Key.tab }, .expected = .stream },
        .{ .key = .{ .codepoint = Key.tab, .mods = .{ .shift = true } }, .expected = .overview },
        .{ .key = .{ .codepoint = Key.tab, .mods = .{ .shift = true } }, .expected = .keys },
        .{ .key = .{ .codepoint = Key.tab }, .expected = .overview },
        .{ .key = .{ .codepoint = '4' }, .expected = .workflows },
        .{ .key = .{ .codepoint = '6' }, .expected = .keys },
        .{ .key = .{ .codepoint = '7' }, .expected = .keys },
        .{ .key = .{ .codepoint = '1' }, .expected = .overview },
    };
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    try testing.expectEqual(Tab.overview, driver.send(.tick).fetch.tab);
    for (cases) |case| {
        const was_loading = driver.state.tabs.get(case.expected).is_loading;
        const effect = driver.send(.{ .key = case.key });
        try testing.expectEqual(case.expected, driver.state.active);
        if (was_loading) {
            try testing.expectEqual(Effect.none, effect); // one request in flight for each view
        } else {
            try testing.expectEqual(case.expected, effect.fetch.tab);
        }
    }
}

test "the selection stays within the rows and follows its row" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.press('4');
    _ = driver.press('j');
    try testing.expectEqual(0, driver.state.cursor(.workflows)); // nothing is loaded
    _ = driver.reply(.workflows, rowsOf(&.{ "a", "b", "c" }));
    const moves = [_]struct { key: u21, expected: usize }{
        .{ .key = 'k', .expected = 0 },
        .{ .key = 'j', .expected = 1 },
        .{ .key = Key.down, .expected = 2 },
        .{ .key = 'j', .expected = 2 },
        .{ .key = Key.up, .expected = 1 },
    };
    for (moves) |move| {
        _ = driver.press(move.key);
        try testing.expectEqual(move.expected, driver.state.cursor(.workflows));
    }
    const refreshes = [_]struct { content: Fetched.Content, expected: usize }{
        .{ .content = rowsOf(&.{ "x", "a", "c", "b" }), .expected = 3 },
        .{ .content = rowsOf(&.{ "x", "a" }), .expected = 1 },
        .{ .content = rowsOf(&.{}), .expected = 0 },
    };
    for (refreshes) |refresh| {
        try testing.expect(driver.press('r') == .fetch);
        _ = driver.reply(.workflows, refresh.content);
        try testing.expectEqual(refresh.expected, driver.state.cursor(.workflows));
    }
}

test "an action runs only after a yes" {
    const cases = [_]struct { key: u21, is_confirmed: bool }{
        .{ .key = 'y', .is_confirmed = true },
        .{ .key = 'n', .is_confirmed = false },
        .{ .key = Key.escape, .is_confirmed = false },
        .{ .key = Key.enter, .is_confirmed = false },
        .{ .key = 'e', .is_confirmed = false },
    };
    for (cases) |case| {
        var driver: Driver = undefined;
        driver.init();
        defer driver.deinit();
        _ = driver.press('4');
        _ = driver.reply(.workflows, rowsOf(&.{ "a", "b" }));
        _ = driver.press('j');
        try testing.expectEqual(Effect.none, driver.press('e'));
        try testing.expectEqualStrings("b", driver.state.overlay.confirm.subject.id.slice());
        const effect = driver.press(case.key);
        try testing.expect(driver.state.overlay == .none);
        if (case.is_confirmed) {
            try testing.expectEqualStrings("setWorkflowEnabled", effect.act.action.method);
            try testing.expectEqualStrings("b", effect.act.subject.id.slice());
        } else {
            try testing.expectEqual(Effect.none, effect);
            try testing.expectEqualStrings("Canceled, nothing was changed.", driver.state.notice.slice());
        }
    }
}

test "a question keeps its subject when the rows change under it" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.press('4');
    _ = driver.reply(.workflows, rowsOf(&.{"a"}));
    try testing.expect(driver.wait(5_000) == .fetch);
    _ = driver.press('e');
    _ = driver.reply(.workflows, rowsOf(&.{"b"}));
    try testing.expectEqualStrings("a", driver.press('y').act.subject.id.slice());
}

test "actions need a row, and wait for each other" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.press('4');
    _ = driver.press('e');
    try testing.expectEqualStrings("Nothing is selected.", driver.state.notice.slice());
    _ = driver.press('3');
    _ = driver.press('s');
    try testing.expect(driver.press('y') == .act);
    _ = driver.press('x');
    try testing.expectEqualStrings("Still waiting for the last action to finish.", driver.state.notice.slice());
    try testing.expect(driver.state.overlay == .none);
}

test "a finished action is reported and its view fetched again" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.press('3');
    _ = driver.press('s');
    const act = driver.press('y').act;
    const done: Event = .{ .acted = .{ .tab = act.tab, .generation = act.generation, .outcome = .{ .kind = .done, .message = .cut("Skipped.") } } };
    // The view's first request is still in flight and may miss the change.
    try testing.expectEqual(Effect.none, driver.send(done));
    try testing.expectEqualStrings("Skipped.", driver.state.notice.slice());
    try testing.expectEqual(Tab.alerts, driver.reply(.alerts, rowsOf(&.{})).fetch.tab);
    try testing.expectEqual(Effect.none, driver.reply(.alerts, rowsOf(&.{})));
    try testing.expect(driver.send(done) == .fetch);
}

test "a result from another context is dropped" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    const before = driver.send(.tick).fetch;
    _ = driver.press('c');
    try testing.expectEqual(0, driver.state.overlay.contexts);
    _ = driver.press('k');
    _ = driver.press('j');
    const after = driver.press(Key.enter).fetch;
    try testing.expectEqual(1, after.context);
    try testing.expect(after.generation != before.generation);
    try testing.expectEqual(Effect.none, driver.replyFrom(before.generation, .overview, rowsOf(&.{"old"})));
    try testing.expect(driver.shown(.overview) == null);
    _ = driver.replyFrom(after.generation, .overview, rowsOf(&.{"new"}));
    try testing.expectEqualStrings("new", driver.state.tabs.get(.overview).fetched.?.row(0).?.cells[0]);

    const signed_out: Event = .{ .acted = .{ .tab = .alerts, .generation = before.generation, .outcome = .{ .kind = .signed_out } } };
    _ = driver.send(signed_out);
    try testing.expectEqual(Link.ok, driver.state.link);
}

test "a context without a credential is signed out until another is chosen" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.press('c');
    for (0..5) |_| {
        _ = driver.press('j');
    }
    try testing.expectEqual(2, driver.state.overlay.contexts);
    try testing.expectEqual(Effect.none, driver.press(Key.enter));
    try testing.expectEqual(Link.unauthorized, driver.state.link);
    try testing.expectEqual(Effect.none, driver.wait(60_000));
    try testing.expectEqual(Effect.none, driver.press('r'));
    _ = driver.press('c');
    _ = driver.press('k');
    try testing.expectEqual(1, driver.press(Key.enter).fetch.context);
}

test "a failure decides the state of the link" {
    const cases = [_]struct { failure: Failure, link: Link, is_shown: bool = true }{
        .{ .failure = .{ .scope_refused = "x requires the scope y" }, .link = .ok },
        .{ .failure = .{ .missing_method = "listApiKeys" }, .link = .ok },
        .{ .failure = .{ .remote = .{ .name = "Error", .message = "boom" } }, .link = .ok },
        .{ .failure = .{ .authentication_refused = "revoked" }, .link = .unauthorized, .is_shown = false },
        .{ .failure = .{ .network = "refused" }, .link = .retrying },
        .{ .failure = .timeout, .link = .retrying },
        .{ .failure = .auth_unavailable, .link = .retrying },
        .{ .failure = .{ .host_refused = 421 }, .link = .retrying },
        .{ .failure = .{ .protocol = "HTTP 502" }, .link = .retrying },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {t}\n", .{case.failure});
        var driver: Driver = undefined;
        driver.init();
        defer driver.deinit();
        _ = driver.send(.tick);
        _ = driver.reply(.overview, .{ .failure = case.failure });
        try testing.expectEqual(case.link, driver.state.link);
        try testing.expectEqual(case.is_shown, driver.shown(.overview) != null);
        // Only a refused credential ends the polling.
        try testing.expectEqual(case.link != .unauthorized, driver.wait(5_000) == .fetch);
    }
}

test "retries back off to a cap, keep the last result, and reset on success" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.send(.tick);
    _ = driver.reply(.overview, rowsOf(&.{"kept"}));
    try testing.expectEqual(Effect.none, driver.wait(4_999));
    try testing.expect(driver.wait(1) == .fetch);
    for ([_]i64{ 1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000 }) |ceiling| {
        try testing.expectEqual(Effect.none, driver.reply(.overview, .{ .failure = .timeout }));
        try testing.expectEqualStrings("the engine did not answer in time", driver.state.problem.slice());
        try testing.expect(driver.shown(.overview).? == .sections);
        try testing.expectEqual(Effect.none, driver.wait(@divExact(ceiling, 2) - 1));
        try testing.expect(driver.wait(@divExact(ceiling, 2) + 1) == .fetch);
    }
    _ = driver.reply(.overview, rowsOf(&.{"fresh"}));
    try testing.expectEqual(Link.ok, driver.state.link);
    try testing.expectEqual(0, driver.state.failure_count);
    try testing.expect(driver.wait(5_000) == .fetch);
}

test "a clock set back does not stop the polling" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.send(.tick);
    _ = driver.reply(.overview, rowsOf(&.{}));
    try testing.expect(driver.wait(-900_000) == .fetch);
}

test "only the view on screen is polled" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.send(.tick);
    _ = driver.reply(.overview, rowsOf(&.{}));
    _ = driver.press('5');
    _ = driver.reply(.modules, rowsOf(&.{}));
    try testing.expectEqual(Tab.modules, driver.wait(60_000).fetch.tab);
    try testing.expectEqual(Effect.none, driver.wait(60_000));
}

test "quitting and help" {
    var driver: Driver = undefined;
    driver.init();
    defer driver.deinit();
    _ = driver.send(.tick);
    _ = driver.press('?');
    try testing.expect(driver.state.overlay == .help);
    try testing.expectEqual(Effect.none, driver.press('q')); // closes the help
    try testing.expectEqual(Effect.quit, driver.press('q'));
    _ = driver.press('?');
    try testing.expectEqual(Effect.quit, driver.send(.{ .key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } } }));
}
