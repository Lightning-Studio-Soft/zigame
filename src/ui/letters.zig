//! **Words compared the way a person reads them** (docs/UI.md -> "Lists"): a
//! search for `epee` finds `Épée`, and a list sorted by name puts it under E.
//!
//! Latin with its accents, Greek and Cyrillic; any other script is compared
//! character by character, which is its own alphabet's order closely enough for
//! a list. No table of the whole of Unicode: a game's names, not a library's.
const std = @import("std");

/// A letter with its case and its accent taken off.
pub fn fold(char: u21) u21 {
    return switch (char) {
        'A'...'Z' => char + 32,
        0xC0...0xC5, 0xE0...0xE5, 0x100...0x105 => 'a',
        0xC7, 0xE7, 0x106...0x10D => 'c',
        0xD0, 0xF0, 0x10E...0x111 => 'd',
        0xC8...0xCB, 0xE8...0xEB, 0x112...0x11B => 'e',
        0x11C...0x123 => 'g',
        0x124...0x127 => 'h',
        0xCC...0xCF, 0xEC...0xEF, 0x128...0x131 => 'i',
        0x134, 0x135 => 'j',
        0x136...0x138 => 'k',
        0x139...0x142 => 'l',
        0xD1, 0xF1, 0x143...0x14B => 'n',
        0xD2...0xD6, 0xD8, 0xF2...0xF6, 0xF8, 0x14C...0x151 => 'o',
        0x154...0x159 => 'r',
        0x15A...0x161, 0x218, 0x219 => 's',
        0x162...0x167, 0x21A, 0x21B => 't',
        0xD9...0xDC, 0xF9...0xFC, 0x168...0x173 => 'u',
        0x174, 0x175 => 'w',
        0xDD, 0xFD, 0xFF, 0x176...0x178 => 'y',
        0x179...0x17E => 'z',
        // Letters of their own, which are no accented ones.
        0xC6, 0xDE => char + 32,
        0x152 => 0x153,
        0x18F => 0x259,
        0x1E9E => 0xDF,
        // Vietnamese and Pinyin, and the dots and lines of transcriptions.
        0x1CD, 0x1CE, 0x200...0x203, 0x226, 0x227, 0x1E00, 0x1E01, 0x1EA0...0x1EB7 => 'a',
        0x1E02...0x1E07 => 'b',
        0x1E08, 0x1E09 => 'c',
        0x1E0A...0x1E13 => 'd',
        0x204...0x207, 0x228, 0x229, 0x1E14...0x1E1D, 0x1EB8...0x1EC7 => 'e',
        0x1E1E, 0x1E1F => 'f',
        0x1E6, 0x1E7, 0x1F4, 0x1F5, 0x1E20, 0x1E21 => 'g',
        0x21E, 0x21F, 0x1E22...0x1E2B, 0x1E96 => 'h',
        0x1CF, 0x1D0, 0x208...0x20B, 0x1E2C...0x1E2F, 0x1EC8...0x1ECB => 'i',
        0x1E8, 0x1E9, 0x1E30...0x1E35 => 'k',
        0x1E36...0x1E3D => 'l',
        0x1E3E...0x1E43 => 'm',
        0x1F8, 0x1F9, 0x1E44...0x1E4B => 'n',
        0x1A0, 0x1A1, 0x1D1, 0x1D2, 0x1EA...0x1ED, 0x20C...0x20F, 0x22A...0x231, 0x1E4C...0x1E53, 0x1ECC...0x1EE3 => 'o',
        0x1E54...0x1E57 => 'p',
        0x210...0x213, 0x1E58...0x1E5F => 'r',
        0x1E60...0x1E69 => 's',
        0x1E6A...0x1E71, 0x1E97 => 't',
        0x1AF, 0x1B0, 0x1D3...0x1DC, 0x214...0x217, 0x1E72...0x1E7B, 0x1EE4...0x1EF1 => 'u',
        0x1E7C...0x1E7F => 'v',
        0x1E80...0x1E89, 0x1E98 => 'w',
        0x1E8A...0x1E8D => 'x',
        0x232, 0x233, 0x1E8E, 0x1E8F, 0x1E99, 0x1EF2...0x1EF9 => 'y',
        0x1E90...0x1E95 => 'z',
        // Greek: accented, final sigma, then the capitals.
        0x386, 0x3AC => 0x3B1,
        0x388, 0x3AD => 0x3B5,
        0x389, 0x3AE => 0x3B7,
        0x38A, 0x390, 0x3AA, 0x3AF, 0x3CA => 0x3B9,
        0x38C, 0x3CC => 0x3BF,
        0x38E, 0x3AB, 0x3B0, 0x3CB, 0x3CD => 0x3C5,
        0x38F, 0x3CE => 0x3C9,
        0x3C2 => 0x3C3,
        0x391...0x3A1, 0x3A3...0x3A9 => char + 32,
        // Cyrillic.
        0x401, 0x451 => 0x435,
        0x400, 0x402...0x40F => char + 80,
        0x410...0x42F => char + 32,
        // Of Ukrainian, Kazakh and others: a capital, then its small letter.
        0x4C0 => 0x4CF,
        0x4C1...0x4CE => char + char % 2,
        0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => char | 1,
        else => char,
    };
}

/// The letters of a text, folded, one at a time. An accent that stands behind its letter
/// (how some systems spell a file's name) is left out. A byte that is not UTF-8 is a
/// letter of its own, equal to that byte alone.
pub const Letters = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Letters) ?u21 {
        while (self.at < self.text.len) {
            // A to Z the short way: most of what is read.
            const byte = self.text[self.at];
            if (byte < 0x80) {
                self.at += 1;
                return std.ascii.toLower(byte);
            }
            const length = std.unicode.utf8ByteSequenceLength(self.text[self.at]) catch return self.broken();
            if (length > self.text.len - self.at) return self.broken();
            const char = std.unicode.utf8Decode(self.text[self.at..][0..length]) catch return self.broken();
            self.at += length;
            if (char < 0x300 or char > 0x36F) return fold(char);
        }
        return null;
    }

    /// Goes on behind the next `letter`; false when there is none. A search does this with
    /// every text of a list in every frame, so it steps over what can't be the letter, sixteen
    /// bytes at a time: all from A to Z but its small and its large one.
    fn passes(self: *Letters, letter: u21) bool {
        const wide = 16;
        const Bytes = @Vector(wide, u8);
        const small: u8 = if (letter < 0x80) @intCast(letter) else 0xFF;
        const large = std.ascii.toUpper(small);
        while (true) {
            while (self.at + wide <= self.text.len) : (self.at += wide) {
                const bytes: Bytes = self.text[self.at..][0..wide].*;
                const possible = @as(u16, @bitCast(bytes == @as(Bytes, @splat(small)))) |
                    @as(u16, @bitCast(bytes == @as(Bytes, @splat(large)))) |
                    @as(u16, @bitCast(bytes >= @as(Bytes, @splat(0x80))));
                if (possible == 0) continue;
                self.at += @ctz(possible);
                break;
            }
            const found = self.next() orelse return false;
            if (found == letter) return true;
        }
    }

    fn broken(self: *Letters) u21 {
        defer self.at += 1;
        return 0x110000 | @as(u21, self.text[self.at]);
    }
};

/// The letters of `text`, folded, as bytes that sort as the letters do: whole
/// letters, as many as `buffer` holds. Two texts whose bytes differ need no other
/// look, unless one's are the beginning of the other's and stop at the buffer's
/// end.
pub fn folded(text: []const u8, buffer: []u8) []const u8 {
    var letters = Letters{ .text = text };
    var end: usize = 0;
    while (letters.next()) |letter| {
        if (letter < 0x80) {
            if (end == buffer.len) break;
            buffer[end] = @intCast(letter);
            end += 1;
            continue;
        }
        var bytes: [4]u8 = undefined;
        // UTF-8 sorts as its letters do. A byte that is none comes after them all.
        const length: usize = std.unicode.utf8Encode(letter, &bytes) catch blk: {
            bytes[0] = 0xF8;
            bytes[1] = @truncate(letter);
            break :blk 2;
        };
        if (length > buffer.len - end) break;
        @memcpy(buffer[end..][0..length], bytes[0..length]);
        end += length;
    }
    return buffer[0..end];
}

/// Which of two comes first by letter; two that differ only in case or accent
/// come in the order of their bytes, so a sort has one answer.
pub fn order(first: []const u8, second: []const u8) std.math.Order {
    var left = Letters{ .text = first };
    var right = Letters{ .text = second };
    while (true) {
        const one = left.next() orelse {
            if (right.next() != null) return .lt;
            return std.mem.order(u8, first, second);
        };
        const other = right.next() orelse return .gt;
        if (one != other) return std.math.order(one, other);
    }
}

/// Whether two texts are the same words, whatever their case and accents.
pub fn same(first: []const u8, second: []const u8) bool {
    var left = Letters{ .text = first };
    var right = Letters{ .text = second };
    while (true) {
        const one = left.next();
        const other = right.next();
        if (one != other) return false;
        if (one == null) return true;
    }
}

/// Whether `text` begins with `part`; every text begins with an empty one.
pub fn startsWith(text: []const u8, part: []const u8) bool {
    var here = Letters{ .text = text };
    var wanted = Letters{ .text = part };
    while (wanted.next()) |letter| {
        if (here.next() != letter) return false;
    }
    return true;
}

/// Whether `text` holds `part`; an empty part is in every text.
pub fn contains(text: []const u8, part: []const u8) bool {
    var wanted = Letters{ .text = part };
    const first = wanted.next() orelse return true;
    var start = Letters{ .text = text };
    while (start.passes(first)) {
        var here = start;
        var rest = wanted;
        while (rest.next()) |next| {
            if (here.next() != next) break;
        } else return true;
    }
    return false;
}

test {
    _ = @import("letters_tests.zig");
}
