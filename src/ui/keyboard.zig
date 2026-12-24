//! **The letters of the keyboard a pad types with** (docs/UI.md -> "Typing"): which
//! keys it has, in which rows, for a language, for what a field lets in, and for the
//! letters the game's font can draw.
//!
//! ```
//! keyboard.letters    "de"                                    a language it knows
//!                     "1234567890 qwertzuiopü asdfghjklöä …"  or the rows themselves
//! ```
const std = @import("std");
const font_metrics = @import("font_metrics.zig");
const graphemes = @import("graphemes.zig");
const text_rules = @import("text_rules.zig");

/// The most rows, and keys in one.
pub const max_rows: usize = 6;
pub const max_keys: usize = 14;

/// What the keys say: a page is a press away from the next one.
pub const Page = enum { letters, symbols, accents };

/// The keys of a `type_key` row, as they are written.
pub const Word = enum { Backspace, Delete, Return, Left, Right, Up, Down, Home, End, Clear, Done, Shift, Symbols };

/// The keyboard of a language. `capitals` where Shift is not each letter's own
/// capital.
const Layout = struct { codes: []const u8, letters: []const u8, capitals: []const u8 = "" };

const layouts = [_]Layout{
    .{ .codes = "en", .letters = "1234567890 qwertyuiop asdfghjkl' zxcvbnm,.-" },
    .{ .codes = "de", .letters = "1234567890ß qwertzuiopü asdfghjklöä yxcvbnm,.-" },
    .{ .codes = "fr", .letters = "1234567890 azertyuiop qsdfghjklm wxcvbn,.'- éèêëàâçùûîïôœ" },
    .{ .codes = "es", .letters = "1234567890 qwertyuiop asdfghjklñ zxcvbnm,.- áéíóúü¿?¡!" },
    .{ .codes = "pt", .letters = "1234567890 qwertyuiop asdfghjklç zxcvbnm,.- áâãàéêíóôõú" },
    .{ .codes = "it", .letters = "1234567890 qwertyuiop asdfghjkl' zxcvbnm,.- àèéìòù" },
    .{ .codes = "pl", .letters = "1234567890 qwertyuiop asdfghjkl' zxcvbnm,.- ąćęłńóśźż" },
    .{ .codes = "cs sk", .letters = "1234567890 qwertzuiop asdfghjkl' yxcvbnm,.- áäčďéěíĺľňóôŕř šťúůýž" },
    .{ .codes = "hu", .letters = "1234567890 qwertzuiopő asdfghjkléáű yxcvbnm,.- íöüóú" },
    .{ .codes = "ro", .letters = "1234567890 qwertyuiop asdfghjkl' zxcvbnm,.- ăâîșț" },
    .{ .codes = "tr", .letters = "1234567890 qwertyuıopğü asdfghjklşi zxcvbnmöç,.-", .capitals = "1234567890 QWERTYUIOPĞÜ ASDFGHJKLŞİ ZXCVBNMÖÇ;:_" },
    .{ .codes = "sv fi", .letters = "1234567890 qwertyuiopå asdfghjklöä zxcvbnm,.-" },
    .{ .codes = "da nb no", .letters = "1234567890 qwertyuiopå asdfghjklæø zxcvbnm,.-" },
    .{ .codes = "ru", .letters = "1234567890 йцукенгшщзхъ фывапролджэ ячсмитьбюё ,.-" },
    .{ .codes = "uk", .letters = "1234567890 йцукенгшщзхї фівапролджєґ ячсмитьбю' ,.-" },
    .{ .codes = "el", .letters = "1234567890 ςερτυθιοπ ασδφγηξκλ ζχψωβνμ,.- άέήίόύώ" },
    // Hebrew: qof resh alef tet vav, … as its keyboard has them.
    .{ .codes = "he", .letters = "1234567890 \u{5e7}\u{5e8}\u{5d0}\u{5d8}\u{5d5}\u{5df}\u{5dd}\u{5e4} \u{5e9}\u{5d3}\u{5d2}\u{5db}\u{5e2}\u{5d9}\u{5d7}\u{5dc}\u{5da}\u{5e3} \u{5d6}\u{5e1}\u{5d1}\u{5d4}\u{5e0}\u{5de}\u{5e6}\u{5ea}\u{5e5} ,.-" },
    // Arabic: dad sad theh qaf feh, … as its keyboard has them.
    .{ .codes = "ar", .letters = "1234567890 \u{636}\u{635}\u{62b}\u{642}\u{641}\u{63a}\u{639}\u{647}\u{62e}\u{62d}\u{62c}\u{62f} \u{634}\u{633}\u{64a}\u{628}\u{644}\u{627}\u{62a}\u{646}\u{645}\u{643}\u{637} \u{626}\u{621}\u{624}\u{631}\u{649}\u{629}\u{648}\u{632}\u{638}\u{630} \u{60c}.\u{61f}-" },
};

const symbols = "1234567890 !?@#$%&*() -_+=/\\|:;\" <>[]{}~^'` €£¥§°©®™…•";
const accents = "áàâäãåæç éèêëíìîï óòôöõøœß úùûüýÿñð ąćęłńśźż čďěğňřšťůž";

/// The keys of a page, row by row.
pub const Rows = struct {
    letters: [max_rows][max_keys]u21 = undefined,
    counts: [max_rows]usize = @splat(0),
    len: usize = 0,

    pub fn row(self: *const Rows, index: usize) []const u21 {
        return self.letters[index][0..self.counts[index]];
    }

    pub fn count(self: *const Rows) usize {
        var all: usize = 0;
        for (self.counts[0..self.len]) |many| all += many;
        return all;
    }

    pub fn has(self: *const Rows, letter: u21) bool {
        for (0..self.len) |index| if (std.mem.indexOfScalar(u21, self.row(index), letter) != null) return true;
        return false;
    }

    /// Whether every row has as many keys as `other`'s: then they only say other
    /// letters.
    pub fn isAlike(self: *const Rows, other: *const Rows) bool {
        return self.len == other.len and std.mem.eql(usize, self.counts[0..self.len], other.counts[0..other.len]);
    }
};

/// What the keys are asked for.
pub const Ask = struct {
    page: Page = .letters,
    is_shifted: bool = false,
    /// `keyboard.letters` and `keyboard.capitals` of the game's strings; empty is
    /// English.
    letters: []const u8 = "",
    capitals: []const u8 = "",
    /// What the field lets in (`TextField.allow`).
    allow: []const u8 = "",
    /// What draws them: a letter the font does not have is no key.
    metrics: ?font_metrics.Metrics = null,
};

/// The keys that answer `ask`. A letter the field does not let in is there as its
/// capital, or as its small one, when that is let in; else it is left out, and so is
/// a row with none.
pub fn rowsOf(ask: Ask) Rows {
    const layout = layoutOf(ask.letters);
    const small = switch (ask.page) {
        .letters => if (layout) |known| known.letters else ask.letters,
        .symbols => symbols,
        .accents => accents,
    };
    const large = if (ask.page != .letters) "" else if (ask.capitals.len != 0) ask.capitals else if (layout) |known| known.capitals else "";
    var out: Rows = .{};
    var capitals = std.mem.tokenizeAny(u8, large, " \n");
    var rows = std.mem.tokenizeAny(u8, small, " \n");
    while (rows.next()) |given| {
        var beside = Letters{ .text = capitals.next() orelse "" };
        var each = Letters{ .text = given };
        const at = out.len;
        if (at == max_rows) break;
        out.counts[at] = 0;
        while (each.next()) |letter| {
            const capital = beside.next() orelse capitalOf(letter);
            const wanted = if (ask.is_shifted) capital else letter;
            const other = if (ask.is_shifted) letter else capital;
            const key = if (isKey(ask, wanted)) wanted else if (isKey(ask, other)) other else continue;
            if (out.counts[at] == max_keys) break;
            out.letters[at][out.counts[at]] = key;
            out.counts[at] += 1;
        }
        if (out.counts[at] != 0) out.len += 1;
    }
    return out;
}

/// The page after this one that has a letter this one lacks; this one when none has.
pub fn after(ask: Ask) Page {
    const pages = std.enums.values(Page);
    const own = rowsOf(ask);
    var next = ask;
    for (1..pages.len) |_| {
        next.page = pages[(@as(usize, @backingInt(next.page)) + 1) % pages.len];
        const rows = rowsOf(next);
        for (0..rows.len) |index| for (rows.row(index)) |letter| if (!own.has(letter)) return next.page;
    }
    return ask.page;
}

/// A language's own keyboard; null when `given` is no code of one.
fn layoutOf(given: []const u8) ?*const Layout {
    if (given.len == 0) return &layouts[0];
    // `de-AT` is `de`.
    const code = given[0 .. std.mem.indexOfAny(u8, given, "-_") orelse given.len];
    if (code.len != 2) return null;
    for (&layouts) |*layout| {
        var codes = std.mem.tokenizeScalar(u8, layout.codes, ' ');
        while (codes.next()) |known| if (std.ascii.eqlIgnoreCase(known, code)) return layout;
    }
    return null;
}

fn isKey(ask: Ask, letter: u21) bool {
    if (!text_rules.allows(ask.allow, letter)) return false;
    const metrics = ask.metrics orelse return true;
    return metrics.glyph(letter).index != 0;
}

const Letters = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *Letters) ?u21 {
        if (self.index >= self.text.len) return null;
        const found = graphemes.decode(self.text, self.index);
        self.index += found.length;
        return found.letter;
    }
};

/// The capital of a letter, and what Shift makes of the marks beside the letters.
pub fn capitalOf(letter: u21) u21 {
    return switch (letter) {
        'a'...'z' => letter - 32,
        '\'' => '"',
        ',' => ';',
        '.' => ':',
        '-' => '_',
        0xE0...0xF6, 0xF8...0xFE => letter - 32,
        0xFF => 0x178,
        // Latin Extended-A and the comma letters of Romanian: a capital, then its
        // small one. Four stretches begin on the odd number.
        0x100...0x130, 0x132...0x137, 0x14A...0x177, 0x218...0x21B => letter & ~@as(u21, 1),
        0x131 => 'I',
        0x139...0x148, 0x179...0x17E => if (letter & 1 == 0) letter - 1 else letter,
        // Greek.
        0x3AC => 0x386,
        0x3AD...0x3AF => letter - 37,
        0x3B1...0x3C1, 0x3C3...0x3CB => letter - 32,
        0x3C2 => 0x3A3,
        0x3CC => 0x38C,
        0x3CD, 0x3CE => letter - 63,
        // Cyrillic.
        0x430...0x44F => letter - 32,
        0x450...0x45F => letter - 80,
        0x490, 0x491 => 0x490,
        else => letter,
    };
}

test {
    _ = @import("keyboard_tests.zig");
}
