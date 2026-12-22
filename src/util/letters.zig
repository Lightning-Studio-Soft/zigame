//! **Where a text may be cut**: between two letters, never inside one. A
//! component keeps so many bytes of a line, and a letter of most languages has
//! two to four of them: half of one is no text at all, and what draws it stops
//! the game.
const std = @import("std");

/// As much of `text` as fits in `room` bytes and ends with a whole letter. A
/// text that came with half of its last letter (a script cut it by bytes)
/// loses that half too. Bytes that are no letter anywhere else stay.
pub fn whole(text: []const u8, room: usize) []const u8 {
    const kept = text[0..@min(text.len, room)];
    // The last letter begins at one of the last four bytes.
    for (1..@min(kept.len, 4) + 1) |back| {
        const first = kept.len - back;
        if (kept[first] & 0xC0 == 0x80) continue;
        const length = std.unicode.utf8ByteSequenceLength(kept[first]) catch return kept;
        return if (length > back) kept[0..first] else kept;
    }
    return kept;
}

test {
    _ = @import("letters_tests.zig");
}
