//! Taking over the terminal and, on every way out, giving it back.

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const ctlseqs = vaxis.ctlseqs;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;

/// How long a terminal gets to say what it can do.
const query_timeout: Io.Duration = .fromSeconds(1);
const buffer_len = 4096;

const has_signals = builtin.os.tag != .windows and !builtin.is_test;
const fatal_signals = [_]posix.SIG{ .HUP, .INT, .TERM };

/// A terminal in raw mode on its alternate screen. `T` is a union of events
/// with vaxis' names for those vaxis posts.
pub fn Terminal(comptime T: type) type {
    return struct {
        gpa: Allocator,
        env: Environ.Map,
        buffer: [buffer_len]u8,
        tty: vaxis.Tty,
        vx: vaxis.Vaxis,
        loop: vaxis.Loop(T),

        const Self = @This();

        /// The result points into itself and must not move. On an error the
        /// terminal is as it was.
        pub fn open(gpa: Allocator, io: Io, env: *const Environ.Map) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.gpa = gpa;
            self.env = try env.clone(gpa);
            errdefer self.env.deinit();
            self.tty = try .init(io, &self.buffer);
            errdefer self.closeTty();
            catchSignals();
            self.vx = try vaxis.init(io, gpa, &self.env, .{});
            errdefer self.vx.deinit(gpa, self.tty.writer());
            self.loop = .init(io, &self.tty, &self.vx);
            try self.loop.start();
            errdefer self.loop.stop();
            try self.vx.enterAltScreen(self.tty.writer());
            try self.vx.queryTerminal(self.tty.writer(), query_timeout);
            try self.vx.resize(gpa, self.tty.writer(), try self.tty.getWinsize());
            try self.loop.installResizeHandler();
            return self;
        }

        /// Gives the terminal back. Events still queued must be taken before.
        pub fn close(self: *Self) void {
            const gpa = self.gpa;
            self.loop.stop();
            self.loop.uninstallResizeHandler();
            self.vx.deinit(gpa, self.tty.writer());
            self.closeTty();
            self.env.deinit();
            gpa.destroy(self);
        }

        fn closeTty(self: *Self) void {
            releaseSignals();
            self.tty.deinit();
            // vaxis leaves this set, and a later panic would restore the
            // terminal through a file that is closed.
            vaxis.tty.global_tty = null;
        }

        pub fn resize(self: *Self, winsize: vaxis.Winsize) !void {
            try self.vx.resize(self.gpa, self.tty.writer(), winsize);
        }

        pub fn render(self: *Self) !void {
            try self.vx.render(self.tty.writer());
            try self.tty.writer().flush();
        }
    };
}

/// What `vaxis.recover` leaves out.
const reset_rest = ctlseqs.sync_reset ++ ctlseqs.sgr_reset ++ ctlseqs.in_band_resize_reset ++ ctlseqs.show_cursor;

/// The root file's `panic`: the message must land on a terminal that shows it.
pub const Panic = std.debug.FullPanic(restoreThenPanic);

fn restoreThenPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    if (vaxis.tty.global_tty) |*tty| {
        // Nothing is left to do about an error on the way down.
        tty.writer().writeAll(reset_rest) catch {};
        vaxis.recover();
    }
    std.debug.defaultPanic(message, first_trace_address);
}

/// Ctrl-C is a key in raw mode, so these come from outside: a kill, a closed
/// window, a shutdown.
fn catchSignals() void {
    if (!has_signals) {
        return;
    }
    const action: posix.Sigaction = .{
        .handler = .{ .handler = restoreThenDie },
        .mask = posix.sigemptyset(),
        // The default action is back in place when the handler raises the signal again.
        .flags = posix.SA.RESETHAND,
    };
    for (fatal_signals) |signal| {
        posix.sigaction(signal, &action, null);
    }
}

fn releaseSignals() void {
    if (!has_signals) {
        return;
    }
    const action: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for (fatal_signals) |signal| {
        posix.sigaction(signal, &action, null);
    }
}

/// Makes only calls that are safe in a signal handler.
fn restoreThenDie(signal: posix.SIG) callconv(.c) void {
    if (vaxis.tty.global_tty) |tty| {
        const reset = reset_rest ++ ctlseqs.csi_u_pop ++ ctlseqs.rmcup;
        _ = posix.system.write(tty.fd.handle, reset, reset.len);
        // Nothing is left to do about an error on the way down.
        posix.tcsetattr(tty.fd.handle, .NOW, tty.termios) catch {};
    }
    posix.raise(signal) catch {};
}
