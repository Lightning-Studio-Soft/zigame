//! **A sentence in a buffer of its own**: what went wrong, or what was done,
//! in words, with nothing to free. A reader of a file hands it out as its `Diag`.
const std = @import("std");

/// Room for `size` bytes.
pub fn Sentence(comptime size: usize) type {
    return struct {
        buffer: [size]u8 = undefined,
        length: usize = 0,

        const Self = @This();

        /// Say this, in place of what was said. Words that do not fit are cut
        /// on a whole character, with "...".
        pub fn set(self: *Self, comptime format: []const u8, args: anytype) void {
            var writer: std.Io.Writer = .fixed(self.buffer[0 .. size - ending.len]);
            self.length = if (writer.print(format, args)) |_| writer.end else |_| endCut(&self.buffer, writer.end);
        }

        /// The sentence, empty when nothing was said.
        pub fn message(self: *const Self) []const u8 {
            return self.buffer[0..self.length];
        }

        /// A sentence made from `format`.
        pub fn of(comptime format: []const u8, args: anytype) Self {
            var sentence = Self{};
            sentence.set(format, args);
            return sentence;
        }
    };
}

const ending = "...";

/// Put `ending` behind the first `written` bytes, less a character that is
/// only half there: a window draws these bytes, and JSON carries them.
fn endCut(buffer: []u8, written: usize) usize {
    var length = written;
    while (length > 0 and buffer[length - 1] & 0xC0 == 0x80) length -= 1;
    if (length > 0 and buffer[length - 1] & 0x80 != 0) length -= 1;
    @memcpy(buffer[length..][0..ending.len], ending);
    return length + ending.len;
}

test {
    _ = @import("sentence_tests.zig");
}
