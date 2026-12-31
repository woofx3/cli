//! Text from an engine on its way to a terminal. Chat messages, user names and
//! error messages can hold escape sequences that would move the cursor, retitle
//! the window or hide output, so control characters never reach the screen.

const std = @import("std");
const Writer = std.Io.Writer;

const replacement = "?";

/// Writes `text` on one line, with every control character replaced.
pub fn write(writer: *Writer, text: []const u8) Writer.Error!void {
    const view = std.unicode.Utf8View.init(text) catch {
        for (text) |byte| {
            try writer.writeAll(if (std.ascii.isPrint(byte)) &.{byte} else replacement);
        }
        return;
    };
    var iterator = view.iterator();
    while (iterator.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch unreachable; // validated above
        try writer.writeAll(if (isControl(codepoint)) replacement else slice);
    }
}

/// `text` for a "{f}" in a format string, written the way `write` does.
pub fn safe(text: []const u8) Safe {
    return .{ .text = text };
}

pub const Safe = struct {
    text: []const u8,

    pub fn format(self: Safe, writer: *Writer) Writer.Error!void {
        return write(writer, self.text);
    }
};

pub fn isControl(codepoint: u21) bool {
    return codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f);
}

test safe {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("'a?b'", try std.fmt.bufPrint(&buffer, "'{f}'", .{safe("a\x1bb")}));
}

test write {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "plain", .expected = "plain" },
        .{ .input = "", .expected = "" },
        .{ .input = "caf\u{e9} \u{1f43a}", .expected = "caf\u{e9} \u{1f43a}" },
        .{ .input = "a\x1b[2Jb", .expected = "a?[2Jb" },
        .{ .input = "two\nlines\t!", .expected = "two?lines?!" },
        .{ .input = "c1 \u{9b}31m", .expected = "c1 ?31m" },
        .{ .input = "bad \xff\x1b", .expected = "bad ??" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        var writer: Writer = .fixed(&buffer);
        try write(&writer, case.input);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}
