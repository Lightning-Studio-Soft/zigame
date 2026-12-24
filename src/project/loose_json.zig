//! **Every text a JSON file gives one key, read as loosely as a CLI reads it.**
//! Antigravity CLI takes more than JSON (tried with 1.6.3): `//` and `/* */`,
//! a comma too many, a key there twice or in other letters, a broken letter,
//! anything behind the end. What it takes the trust card has to see
//! (`trust.zig`), and a strict reader sees nothing there.
//!
//! So nothing is refused here, and a key counts wherever it stands: a text too
//! many only names a folder that is not there.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The texts behind the key `name` in `json`, one after the other.
pub const Texts = struct {
    json: []const u8,
    /// ASCII, in lower case.
    name: []const u8,
    at: usize = 0,
    /// What stood last, with blanks and comments passed over.
    last: enum { key, colon, other } = .other,

    /// The next one, as it stands between its quotes (`plain` reads it); null
    /// at the end of the file.
    pub fn next(self: *Texts) ?[]const u8 {
        while (self.at < self.json.len) {
            const rest = self.json[self.at..];
            if (std.mem.startsWith(u8, rest, "//")) {
                self.at += std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                self.at += if (std.mem.indexOfPos(u8, rest, 2, "*/")) |end| end + 2 else rest.len;
            } else if (rest[0] == '"') {
                const text = quoted(rest);
                self.at += @min(text.len + 2, rest.len);
                const is_value = self.last == .colon;
                self.last = if (says(text, self.name)) .key else .other;
                if (is_value) return text;
            } else {
                self.at += 1;
                if (std.ascii.isWhitespace(rest[0])) continue;
                self.last = if (rest[0] == ':' and self.last == .key) .colon else .other;
            }
        }
        return null;
    }
};

/// What stands between the quote `from` begins with and the next one.
fn quoted(from: []const u8) []const u8 {
    var end: usize = 1;
    while (end < from.len and from[end] != '"') end += if (from[end] == '\\') 2 else 1;
    return from[1..@min(end, from.len)];
}

/// A text of a file, as its reader has it; `arena` owns it.
pub fn plain(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var whole: std.ArrayList(u8) = .empty;
    var letters: Letters = .{ .text = text };
    while (letters.next()) |letter| {
        var bytes: [4]u8 = undefined;
        // `Letters` gives no half letter and none past the last one.
        const length = std.unicode.utf8Encode(letter, &bytes) catch unreachable;
        try whole.appendSlice(arena, bytes[0..length]);
    }
    return whole.items;
}

/// Whether `text` says `name`, in whatever letters.
fn says(text: []const u8, name: []const u8) bool {
    var letters: Letters = .{ .text = text };
    for (name) |wanted| {
        const letter = letters.next() orelse return false;
        const small: u21 = switch (letter) {
            'A'...'Z' => letter - 'A' + 'a',
            // Go takes a long s and the sign for kelvin for these too.
            0x17f => 's',
            0x212a => 'k',
            else => letter,
        };
        if (small != wanted) return false;
    }
    return letters.next() == null;
}

/// What a broken letter is to Go.
const broken = std.unicode.replacement_character;

/// The letters of a text in a file.
const Letters = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Letters) ?u21 {
        const rest = self.text[self.at..];
        if (rest.len == 0) return null;
        if (rest[0] != '\\') {
            const length = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
            const letter = if (length > 0 and length <= rest.len) std.unicode.utf8Decode(rest[0..length]) catch null else null;
            self.at += if (letter == null) 1 else length;
            return letter orelse broken;
        }
        const first = unit(rest) orelse {
            self.at += @min(2, rest.len);
            return switch (if (rest.len > 1) rest[1] else '\\') {
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => |letter| letter,
            };
        };
        self.at += 6;
        if (std.unicode.utf16IsLowSurrogate(first)) return broken;
        if (!std.unicode.utf16IsHighSurrogate(first)) return first;
        // One letter in two halves.
        const second = unit(rest[6..]) orelse return broken;
        if (!std.unicode.utf16IsLowSurrogate(second)) return broken;
        self.at += 6;
        return std.unicode.utf16DecodeSurrogatePair(&.{ first, second }) catch unreachable;
    }

    /// The number that `from` begins with as `\u` and four digits.
    fn unit(from: []const u8) ?u16 {
        if (from.len < 6 or from[0] != '\\' or from[1] != 'u') return null;
        return std.fmt.parseInt(u16, from[2..6], 16) catch null;
    }
};

test {
    _ = @import("loose_json_tests.zig");
}
