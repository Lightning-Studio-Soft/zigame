//! **What a person calls one letter** (docs/UI.md -> "Typing"): an `é` made of two
//! characters, a flag, a family joined of four pictures, a Korean syllable. The
//! caret stands between two of them, Backspace takes one whole, and a limit of
//! twenty letters counts them.
//!
//! Unicode's own rules (UAX 29, extended grapheme clusters) but for the joined
//! consonants of Indic scripts, and words as an editor moves over them: a run of
//! letters and digits, or a run of signs.
const std = @import("std");
const ranges = @import("unicode_ranges.zig");
const button_run = @import("button_run.zig");

/// The longest stretch looked back over for where a letter begins.
const look_back: usize = 256;

const Class = enum { other, line, control, mark, picture, flag, joiner, lead, vowel, trail, syllable_open, syllable };

/// One character of `text` at `index`, and how many bytes it is. A byte that is no
/// text is a character of its own.
pub fn decode(text: []const u8, index: usize) struct { letter: u21, length: usize } {
    const length = std.unicode.utf8ByteSequenceLength(text[index]) catch return .{ .letter = 0xFFFD, .length = 1 };
    if (length > text.len - index) return .{ .letter = 0xFFFD, .length = 1 };
    const letter = std.unicode.utf8Decode(text[index..][0..length]) catch return .{ .letter = 0xFFFD, .length = 1 };
    return .{ .letter = letter, .length = length };
}

/// Whether a character is part of the letter before it.
pub fn isMark(letter: u21) bool {
    return letter >= 0x300 and isIn(&ranges.marks, letter);
}

pub fn isIn(table: []const ranges.Range, letter: u21) bool {
    var low: usize = 0;
    var high: usize = table.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (letter < table[middle][0]) high = middle else if (letter > table[middle][1]) low = middle + 1 else return true;
    }
    return false;
}

fn classOf(letter: u21) Class {
    if (letter < 0x300) return switch (letter) {
        '\r', '\n' => .line,
        0...9, 11, 12, 14...31, 0x7F...0x9F, 0xAD => .control,
        0xA9, 0xAE => .picture,
        else => .other,
    };
    return switch (letter) {
        0x200D => .joiner,
        0x1100...0x115F, 0xA960...0xA97C => .lead,
        0x1160...0x11A7, 0xD7B0...0xD7C6 => .vowel,
        0x11A8...0x11FF, 0xD7CB...0xD7FB => .trail,
        0xAC00...0xD7A3 => if ((letter - 0xAC00) % 28 == 0) .syllable_open else .syllable,
        0x1F1E6...0x1F1FF => .flag,
        0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2060...0x206F, 0xFEFF => .control,
        else => if (isIn(&ranges.marks, letter)) .mark else if (isIn(&ranges.pictures, letter)) .picture else .other,
    };
}

/// Whether a character is something to see, for which a font has to have a drawing: no
/// space, no joiner, no sign that only says how the others are written.
pub fn isDrawn(letter: u21) bool {
    return switch (letter) {
        ' ', 0xA0, 0x1680, 0x2000...0x200D, 0x202F, 0x205F, 0x3000, 0xFE00...0xFE0F, 0xE0000...0xE0FFF => false,
        else => switch (classOf(letter)) {
            .line, .control, .joiner => false,
            else => true,
        },
    };
}

/// One past the letter that begins at `index`; the end of the text at its end. A
/// button drawn between the letters is one of them, whatever stands on it.
pub fn next(text: []const u8, index: usize) usize {
    if (index >= text.len) return text.len;
    if (button_run.first(text[index..])) |picture| return index + picture.len;
    const first = decode(text, index);
    var at = index + first.length;
    if (first.letter == '\r' and at < text.len and text[at] == '\n') return at + 1;
    var before = classOf(first.letter);
    if (before == .line or before == .control) return at;
    // A picture, with its marks, that a joiner may tie to another.
    var is_picture = before == .picture;
    var flags: usize = @intFromBool(before == .flag);
    while (at < text.len) {
        // Plain letters, which are most of them, are over after one look.
        if (text[at] < 0x80) break;
        const found = decode(text, at);
        const class = classOf(found.letter);
        const goes_on = switch (class) {
            .mark, .joiner => true,
            .picture => before == .joiner and is_picture,
            .flag => before == .flag and flags % 2 == 1,
            .lead => before == .lead,
            .vowel => before == .lead or before == .vowel or before == .syllable_open,
            .trail => before == .vowel or before == .trail or before == .syllable_open or before == .syllable,
            .syllable_open, .syllable => before == .lead,
            .other, .line, .control => false,
        };
        if (!goes_on) break;
        if (class == .flag) flags += 1;
        if (class != .mark and class != .joiner) is_picture = class == .picture;
        before = class;
        at += found.length;
    }
    return at;
}

/// Where the letter that ends at `index` begins; 0 at the beginning.
pub fn previous(text: []const u8, index: usize) usize {
    if (index == 0) return 0;
    const end = @min(index, text.len);
    // From a place that is surely between two letters: the start of the line, or
    // far enough back.
    var start = if (std.mem.lastIndexOfScalar(u8, text[0 .. end - 1], '\n')) |line| line + 1 else 0;
    if (end - start > look_back) {
        start = end - look_back;
        while (start < end - 1 and (text[start] & 0xC0 == 0x80 or isMark(decode(text, start).letter))) start += 1;
    }
    while (true) {
        const after = next(text, start);
        if (after >= end) return start;
        start = after;
    }
}

/// `index` where it is between two letters, else the end of the one it is in the middle of.
pub fn boundaryAt(text: []const u8, index: usize) usize {
    if (index == 0 or index >= text.len) return @min(index, text.len);
    return next(text, previous(text, index));
}

/// How many letters `text` is.
pub fn count(text: []const u8) usize {
    var letters: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (letters += 1) index = next(text, index);
    return letters;
}

/// The beginning of `text` that is at most `most` letters.
pub fn beginning(text: []const u8, most: usize) []const u8 {
    var index: usize = 0;
    for (0..most) |_| {
        if (index >= text.len) break;
        index = next(text, index);
    }
    return text[0..index];
}

/// As much of the beginning of `text` as goes into `room` bytes, cut between two
/// letters.
pub fn beginningOf(text: []const u8, room: usize) []const u8 {
    if (text.len <= room) return text;
    var end = room;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    // Not in the middle of a letter made of several characters either.
    const start = previous(text, @min(end + 1, text.len));
    return text[0..if (next(text, start) > end) start else end];
}

// ─── Words ───────────────────────────────────────────────────────────────────

const Sort = enum { space, word, sign, line };

fn sortAt(text: []const u8, index: usize) Sort {
    return sortOf(decode(text, index).letter);
}

/// Whether a character is a letter or a digit, of any language, or part of one.
pub fn isWord(letter: u21) bool {
    if (letter < 0x80) return std.ascii.isAlphanumeric(@intCast(letter));
    if (letter < 0xA0 or letter >= 0xFFF0 and letter <= 0xFFFF) return false;
    return sortOf(letter) == .word and !isIn(&ranges.pictures, letter);
}

fn sortOf(letter: u21) Sort {
    return switch (letter) {
        '\n', '\r' => .line,
        ' ', '\t', 0xA0, 0x2000...0x200A, 0x3000 => .space,
        '0'...'9', 'a'...'z', 'A'...'Z', '_' => .word,
        '!'...'/', ':'...'@', '['...'^', '`', '{'...'~', 0xA1...0xA9, 0xAB...0xB4, 0xB6...0xB9, 0xBB...0xBF, 0xD7, 0xF7, 0x2010...0x2060, 0x3001...0x3020, 0xFF01...0xFF0F => .sign,
        else => .word,
    };
}

/// Where the next word begins after `index`: past the rest of this one and the
/// spaces behind it.
pub fn nextWord(text: []const u8, index: usize) usize {
    var at = index;
    if (at >= text.len) return text.len;
    const sort = sortAt(text, at);
    if (sort == .line) return next(text, at);
    if (sort != .space) while (at < text.len and sortAt(text, at) == sort) {
        at = next(text, at);
    };
    while (at < text.len and sortAt(text, at) == .space) at = next(text, at);
    return at;
}

/// Where the word before `index` begins.
pub fn previousWord(text: []const u8, index: usize) usize {
    var at = @min(index, text.len);
    while (at > 0) {
        const before = previous(text, at);
        if (sortAt(text, before) != .space) break;
        at = before;
    }
    if (at == 0) return 0;
    const sort = sortAt(text, previous(text, at));
    if (sort == .line) return previous(text, at);
    while (at > 0) {
        const before = previous(text, at);
        if (sortAt(text, before) != sort) break;
        at = before;
    }
    return at;
}

/// The word, the spaces or the signs around `index`: what two presses choose.
pub fn wordAround(text: []const u8, index: usize) [2]usize {
    if (text.len == 0) return .{ 0, 0 };
    var at = @min(index, text.len);
    if (at == text.len or sortAt(text, at) == .line) {
        if (at == 0 or sortAt(text, previous(text, at)) == .line) return .{ at, at };
        at = previous(text, at);
    }
    const sort = sortAt(text, at);
    var start = at;
    while (start > 0) {
        const before = previous(text, start);
        if (sortAt(text, before) != sort) break;
        start = before;
    }
    var end = at;
    while (end < text.len and sortAt(text, end) == sort) end = next(text, end);
    return .{ start, end };
}

test {
    _ = @import("graphemes_tests.zig");
}
