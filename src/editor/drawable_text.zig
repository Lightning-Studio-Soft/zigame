//! **A tool's words as the chat's fonts can draw them**.
//! A terminal acts on a tab, a carriage return
//! or a colour code; a font has no glyph for any of them and draws an empty
//! box. The chat's own literals are held to the bundled faces by
//! `chat_glyph_tests.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Append `text` to `out`: each tab as two spaces, each newline as it is, and
/// nothing of the other control characters or a terminal's escape sequences.
pub fn append(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(allocator, text.len + std.mem.countScalar(u8, text, '\t'));
    var at: usize = 0;
    while (at < text.len) {
        const byte = text[at];
        switch (byte) {
            '\t' => out.appendSliceAssumeCapacity("  "),
            0x1b => {
                at += escapeLength(text[at..]);
                continue;
            },
            '\n' => out.appendAssumeCapacity(byte),
            0...0x08, 0x0b...0x1a, 0x1c...0x1f, 0x7f => {},
            else => out.appendAssumeCapacity(byte),
        }
        at += 1;
    }
}

/// How long the escape sequence at the start of `text` is: `ESC [ … letter`
/// (colours, the cursor), `ESC ] … BEL` or `… ESC \` (a window's title),
/// `ESC ( letter` (a character set), or the ESC alone.
fn escapeLength(text: []const u8) usize {
    if (text.len < 2) return text.len;
    switch (text[1]) {
        '[' => for (text[2..], 2..) |byte, index| {
            if (byte >= 0x40 and byte <= 0x7e) return index + 1;
            if (byte < 0x20) return index;
        },
        ']' => for (text[2..], 2..) |byte, index| {
            if (byte == 0x07) return index + 1;
            if (byte == 0x1b) return @min(text.len, index + 2);
            if (byte == '\n') return index;
        },
        '(', ')' => return @min(text.len, 3),
        else => return 1,
    }
    return text.len;
}
