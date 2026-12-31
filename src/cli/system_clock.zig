//! The real clock, and Ctrl-C as the end of a wait.

const std = @import("std");
const builtin = @import("builtin");
const Clock = @import("invocation.zig").Clock;
const Io = std.Io;
const windows = std.os.windows;

pub const SystemClock = struct {
    io: Io,
    interrupted: Io.Event = .unset,

    /// Where the handler, which the system calls without a context, finds the
    /// clock to tell.
    var catching: std.atomic.Value(?*SystemClock) = .init(null);

    pub fn clock(self: *SystemClock) Clock {
        return .{ .context = self, .nowMsFn = nowMs, .sleepMsFn = sleepMs, .catchInterruptFn = catchInterrupt };
    }

    fn nowMs(context: *anyopaque) i64 {
        const self: *SystemClock = @ptrCast(@alignCast(context));
        return Io.Clock.real.now(self.io).toMilliseconds();
    }

    fn sleepMs(context: *anyopaque, ms: u32) error{Canceled}!void {
        const self: *SystemClock = @ptrCast(@alignCast(context));
        const deadline: Io.Timeout = .{ .deadline = .fromNow(self.io, .{ .raw = .fromMilliseconds(ms), .clock = .awake }) };
        self.interrupted.waitTimeout(self.io, deadline) catch |err| return switch (err) {
            error.Timeout => {},
            error.Canceled => |canceled| canceled,
        };
        return error.Canceled;
    }

    fn catchInterrupt(context: *anyopaque) void {
        catching.store(@ptrCast(@alignCast(context)), .release);
        if (builtin.os.tag == .windows) {
            // Without the handler Ctrl-C still ends the process, only less tidily.
            _ = SetConsoleCtrlHandler(onConsoleEvent, .TRUE);
            return;
        }
        // RESETHAND: a second Ctrl-C ends a process that is slow to stop.
        std.posix.sigaction(.INT, &.{
            .handler = .{ .handler = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESETHAND,
        }, null);
    }

    fn onSignal(_: std.posix.SIG) callconv(.c) void {
        _ = tell();
    }

    fn onConsoleEvent(event: windows.DWORD) callconv(.winapi) windows.BOOL {
        return if (event == ctrl_c_event and tell()) .TRUE else .FALSE;
    }

    /// Whether this is the first interrupt. Safe in a signal handler: it only
    /// sets an atomic and wakes the wait on it.
    fn tell() bool {
        const self = catching.load(.acquire) orelse return false;
        if (self.interrupted.isSet()) {
            return false;
        }
        self.interrupted.set(self.io);
        return true;
    }

    const ctrl_c_event = 0;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: *const fn (event: windows.DWORD) callconv(.winapi) windows.BOOL,
        add: windows.BOOL,
    ) callconv(.winapi) windows.BOOL;
};

const testing = std.testing;

test "a wait passes, and an interrupt ends it" {
    var system: SystemClock = .{ .io = testing.io };
    const clock = system.clock();
    try clock.sleepMs(1);
    clock.catchInterrupt();
    defer SystemClock.catching.store(null, .release);
    if (builtin.os.tag == .windows) {
        try testing.expect(SystemClock.onConsoleEvent(SystemClock.ctrl_c_event).toBool());
        try testing.expect(!SystemClock.onConsoleEvent(SystemClock.ctrl_c_event).toBool());
    } else {
        try std.posix.raise(.INT);
    }
    try testing.expectError(error.Canceled, clock.sleepMs(std.math.maxInt(u32)));
}
