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
        else => char,
    };
}

/// The letters of a text, folded, one at a time. A byte that is not UTF-8 is a
/// letter of its own, equal to that byte alone.
const Letters = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Letters) ?u21 {
        if (self.at >= self.text.len) return null;
        const length = std.unicode.utf8ByteSequenceLength(self.text[self.at]) catch return self.broken();
        if (length > self.text.len - self.at) return self.broken();
        const char = std.unicode.utf8Decode(self.text[self.at..][0..length]) catch return self.broken();
        self.at += length;
        return fold(char);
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

/// Whether `text` holds `part`; an empty part is in every text.
pub fn contains(text: []const u8, part: []const u8) bool {
    var wanted = Letters{ .text = part };
    const first = wanted.next() orelse return true;
    var start = Letters{ .text = text };
    while (start.next()) |letter| {
        if (letter != first) continue;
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
