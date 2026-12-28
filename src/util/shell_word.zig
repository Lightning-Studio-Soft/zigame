//! **A folder or a name as one word of a command that somebody is told to run.**
//! What zigame prints (`Undo it with ...`) is copied and run, by a person or by an
//! agent, and a shell takes `zigame undo My Game` for two arguments. Print it with
//! `{f}`, `of` what the person gave this command or zigame itself wrote:
//! `out.print("Undo it with `zigame undo {f}`.\n", .{shell_word.of(dir)})`,
//! and `ofProject` what a file of the project says, which a stranger may have written.
//! `shell_word_tests.zig` finds a suggested command that does neither.
const std = @import("std");
const builtin = @import("builtin");

/// `text` as one word: as it is, or in quotes where a shell would take it apart.
pub fn of(text: []const u8) Word {
    return .{ .text = text };
}

/// `text` out of a project as one word, or `instead`, such as `<name>`, where one of
/// the shells would make something else of it.
pub fn ofProject(text: []const u8, instead: []const u8) ProjectWord {
    return .{ .text = text, .instead = instead };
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

/// The same on every system: whoever is told the command may run it in sh, bash, zsh
/// or fish, in cmd or in PowerShell, and an agent on Windows often has bash.
pub const ProjectWord = struct {
    text: []const u8,
    instead: []const u8,

    pub fn format(self: ProjectWord, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!self.fitsEveryShell()) return writer.writeAll(self.instead);
        for (self.text) |byte| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', ':', '+' => {},
            else => return writer.print("\"{s}\"", .{self.text}),
        };
        try writer.writeAll(self.text);
    }

    /// Whether each of them reads it, in double quotes, as this text and nothing more,
    /// and the program as no option.
    fn fitsEveryShell(self: ProjectWord) bool {
        const text = self.text;
        // A `\` at the end would take the quote with it.
        if (text.len == 0 or text[0] == '-' or text[text.len - 1] == '\\') return false;
        const letters = std.unicode.Utf8View.init(text) catch return false;
        var iterator = letters.iterator();
        while (iterator.nextCodepoint()) |letter| switch (letter) {
            // Each of these means something there to one of them. PowerShell takes the
            // curly quotes for straight ones, and cmd fills in a `%NAME%`.
            '"', '$', '`', '!', '%', 0x201c...0x201f => return false,
            // The end of a line, which ends a command in cmd, and what can't be seen.
            0...0x1f, 0x7f...0x9f, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => return false,
            else => {},
        };
        return true;
    }
};

test {
    _ = @import("shell_word_tests.zig");
}
