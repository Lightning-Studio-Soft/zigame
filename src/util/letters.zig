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

/// Whether a letter stands on or under the one before it: an accent of its
/// own, a vowel or a tone of Thai and Lao.
pub fn isMark(letter: []const u8) bool {
    return switch (charOf(letter)) {
        0x0300...0x036F, 0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E, 0x0EB1, 0x0EB4...0x0EBC, 0x0EC8...0x0ECE => true,
        else => false,
    };
}

/// Whether a letter is of a script that writes no space between two words and
/// has letters no wider than ours: Thai, Lao, Tibetan, Burmese, Khmer.
pub fn hasNoSpaces(letter: []const u8) bool {
    return switch (charOf(letter)) {
        0x0E00...0x0FFF, 0x1000...0x109F, 0x1780...0x17FF => true,
        else => false,
    };
}

/// The letter's number, 0 for bytes that are none.
fn charOf(letter: []const u8) u21 {
    if (letter.len == 0) return 0;
    const length = std.unicode.utf8ByteSequenceLength(letter[0]) catch return 0;
    if (length != letter.len) return 0;
    return std.unicode.utf8Decode(letter) catch 0;
}

test {
    _ = @import("letters_tests.zig");
}
