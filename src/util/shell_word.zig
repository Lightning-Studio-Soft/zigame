//! **A folder or a name as one word of a command that a person is told to type.**
//! What zigame prints (`Undo it with ...`) is copied and run, and a shell takes
//! `zigame undo My Game` for two arguments. Print it with `{f}`:
//! `out.print("Undo it with `zigame undo {f}`.\n", .{shell_word.of(dir)})`.
//! `shell_word_tests.zig` finds a printed command in `src/cli/` that does not.
const std = @import("std");
const builtin = @import("builtin");

/// `text` as one word: as it is, or in quotes where a shell would take it apart.
pub fn of(text: []const u8) Word {
    return .{ .text = text };
}

pub const Word = struct {
    text: []const u8,
    /// For cmd and PowerShell, not for a POSIX shell.
    windows: bool = builtin.os.tag == .windows,

    pub fn format(self: Word, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.isPlain()) return writer.writeAll(self.text);
        if (self.windows or std.mem.indexOfAny(u8, self.text, "\"$`\\!") == null) {
            try writer.print("\"{s}", .{self.text});
            // There a program reads `\"` as a quote, not as the end of the word.
            const ends_in = self.text.len - std.mem.trimEnd(u8, self.text, "\\").len;
            if (self.windows) try writer.splatByteAll('\\', ends_in);
            return writer.writeByte('"');
        }
        // These mean something to a POSIX shell in double quotes too.
        var parts = std.mem.splitScalar(u8, self.text, '\'');
        try writer.print("'{s}", .{parts.first()});
        while (parts.next()) |part| try writer.print("'\\''{s}", .{part});
        try writer.writeByte('\'');
    }

    fn isPlain(self: Word) bool {
        if (self.text.len == 0 or self.text[0] == '~') return false;
        for (self.text) |byte| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', 0x80...0xff, '_', '-', '.', '/', ':', '+', '~' => {},
            '\\' => if (!self.windows) return false,
            else => return false,
        };
        return true;
    }
};

test {
    _ = @import("shell_word_tests.zig");
}
