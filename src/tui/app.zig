//! Runs the terminal UI: carries events to the model, its effects to workers,
//! and its state to the screen.

const std = @import("std");
const vaxis = @import("vaxis");
const fetching = @import("fetch.zig");
const model = @import("model.zig");
const render = @import("render.zig");
const Allocator = std.mem.Allocator;
const Clock = @import("../cli/invocation.zig").Clock;
const Environ = std.process.Environ;
const Io = std.Io;
const Session = @import("../cli/invocation.zig").Session;
const Terminal = @import("terminal.zig").Terminal(Event);

const Event = union(enum) {
    // Posted by vaxis, which goes by these names.
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    /// Posted by the workers.
    model: model.Event,
    out_of_memory,
};

/// An engine to choose from. Without a `session` it is known but signed out.
pub const Choice = struct {
    context: model.Context,
    session: ?Session,
};

pub const Setup = struct {
    /// Must be thread-safe.
    gpa: Allocator,
    io: Io,
    env: *const Environ.Map,
    clock: Clock,
    random: std.Random,
    options: model.Options,
    /// Not empty.
    choices: []const Choice,
    /// The one to start with.
    choice: usize,
};

/// Returns when the person quits. On an error the terminal is given back too.
pub fn run(setup: Setup) !void {
    const gpa = setup.gpa;
    const io = setup.io;
    const contexts = try gpa.alloc(model.Context, setup.choices.len);
    defer gpa.free(contexts);
    for (contexts, setup.choices) |*context, choice| {
        context.* = choice.context;
    }
    var state: model.State = .init(setup.options, setup.random, contexts, setup.choice, setup.clock.nowMs());
    defer state.deinit();
    var frame: std.heap.ArenaAllocator = .init(gpa);
    defer frame.deinit();

    const terminal = try Terminal.open(gpa, io, setup.env);
    defer terminal.close();
    var workers: Workers = .{ .setup = &setup, .terminal = terminal };
    defer workers.stop();
    try workers.group.concurrent(io, Workers.tick, .{&workers});

    while (true) {
        _ = frame.reset(.retain_capacity);
        try render.draw(&state, terminal.vx.window(), frame.allocator());
        try terminal.render();
        const event: model.Event = switch (try terminal.loop.nextEvent()) {
            .key_press => |key| .{ .key = key },
            .winsize => |winsize| {
                try terminal.resize(winsize);
                continue;
            },
            .model => |event| event,
            .out_of_memory => return error.OutOfMemory,
        };
        switch (state.update(event, setup.clock.nowMs())) {
            .none => {},
            .quit => return,
            .fetch => |wanted| try workers.fetch(wanted),
            .act => |wanted| try workers.act(wanted),
        }
    }
}

/// The tasks beside the input loop. Each posts what came of it as an event.
const Workers = struct {
    setup: *const Setup,
    terminal: *Terminal,
    group: Io.Group = .init,

    const Fetch = @FieldType(model.Effect, "fetch");
    const Act = @FieldType(model.Effect, "act");

    /// Ends every task, then frees the results nobody took.
    fn stop(workers: *Workers) void {
        workers.group.cancel(workers.setup.io);
        while (workers.terminal.loop.tryEvent() catch null) |event| {
            discard(event);
        }
    }

    fn fetch(workers: *Workers, wanted: Fetch) Io.ConcurrentError!void {
        try workers.group.concurrent(workers.setup.io, runFetch, .{ workers, wanted });
    }

    fn act(workers: *Workers, wanted: Act) Io.ConcurrentError!void {
        try workers.group.concurrent(workers.setup.io, runAct, .{ workers, wanted });
    }

    fn runFetch(workers: *Workers, wanted: Fetch) Io.Cancelable!void {
        const fetched = fetching.fetch(workers.setup.gpa, workers.session(wanted.context), wanted.tab.view()) catch |err| switch (err) {
            error.OutOfMemory => return workers.post(.out_of_memory),
        };
        workers.post(.{ .model = .{ .fetched = .{ .tab = wanted.tab, .generation = wanted.generation, .fetched = fetched } } });
    }

    fn runAct(workers: *Workers, wanted: Act) Io.Cancelable!void {
        const outcome = fetching.act(workers.setup.gpa, workers.session(wanted.context), wanted.action, &wanted.subject) catch |err| switch (err) {
            error.OutOfMemory => return workers.post(.out_of_memory),
        };
        workers.post(.{ .model = .{ .acted = .{ .tab = wanted.tab, .generation = wanted.generation, .outcome = outcome } } });
    }

    /// The model asks nothing of a context that is signed out.
    fn session(workers: *const Workers, context: usize) Session {
        return workers.setup.choices[context].session.?;
    }

    fn tick(workers: *Workers) Io.Cancelable!void {
        while (true) {
            try workers.setup.io.sleep(workers.setup.options.tick, .awake);
            // A full queue has events in it that tell the time just as well.
            _ = workers.terminal.loop.tryPostEvent(.{ .model = .tick }) catch return;
        }
    }

    /// Fails only once the terminal is being given back, when nobody is left to tell.
    fn post(workers: *Workers, event: Event) void {
        workers.terminal.loop.postEvent(event) catch discard(event);
    }

    fn discard(event: Event) void {
        switch (event) {
            .model => |known| switch (known) {
                .fetched => |reply| reply.fetched.deinit(),
                .key, .tick, .acted => {},
            },
            .key_press, .winsize, .out_of_memory => {},
        }
    }
};
