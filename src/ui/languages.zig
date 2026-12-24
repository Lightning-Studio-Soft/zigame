//! **The languages a game speaks** (docs/UI.md -> "The strings table"): `strings.json` has
//! the lines in the game's own, and a `strings.<tag>.json` beside it has them in another.
//!
//! ```json
//! strings.json       { "language.name": "English", "play": "Play" }
//! strings.de.json    { "language.name": "Deutsch", "play": "Spielen" }
//! ```
//!
//! A tag is what every machine calls a language: `de`, `pt-BR`, `zh-Hans`. What another
//! language does not say is said in the game's own.
const std = @import("std");

/// The most a game has beside its own; more are not looked at.
pub const max_count: usize = 48;
pub const max_name_len: usize = 47;

/// The line of a table that is what its language calls itself.
pub const name_key = "language.name";
/// The line of `strings.json` that says which language that is, when it is not English.
pub const tag_key = "language.tag";
const usual_tag = "en";

/// Whether a line is about the language and no line of the game.
pub fn isAbout(key: []const u8) bool {
    return std.mem.eql(u8, key, name_key) or std.mem.eql(u8, key, tag_key);
}

/// The table every screen can show: a row for each language, `id` its tag and `name` what it
/// calls itself (`"items": "setting.languages"`, docs/UI.md).
pub const table_name = "setting.languages";

/// What the usual ones call themselves, for a table that does not say it.
const known_names = [_][2][]const u8{
    .{ "ar", "\u{627}\u{644}\u{639}\u{631}\u{628}\u{64A}\u{629}" },                      .{ "bg", "\u{411}\u{44A}\u{43B}\u{433}\u{430}\u{440}\u{441}\u{43A}\u{438}" }, .{ "ca", "Catal\u{E0}" },                                              .{ "cs", "\u{10C}e\u{161}tina" },
    .{ "da", "Dansk" },                                                                  .{ "de", "Deutsch" },                                                         .{ "el", "\u{395}\u{3BB}\u{3BB}\u{3B7}\u{3BD}\u{3B9}\u{3BA}\u{3AC}" }, .{ "en", "English" },
    .{ "es", "Espa\u{F1}ol" },                                                           .{ "et", "Eesti" },                                                           .{ "fi", "Suomi" },                                                    .{ "fr", "Fran\u{E7}ais" },
    .{ "he", "\u{5E2}\u{5D1}\u{5E8}\u{5D9}\u{5EA}" },                                    .{ "hi", "\u{939}\u{93F}\u{928}\u{94D}\u{926}\u{940}" },                      .{ "hr", "Hrvatski" },                                                 .{ "hu", "Magyar" },
    .{ "id", "Indonesia" },                                                              .{ "it", "Italiano" },                                                        .{ "ja", "\u{65E5}\u{672C}\u{8A9E}" },                                 .{ "ko", "\u{D55C}\u{AD6D}\u{C5B4}" },
    .{ "lt", "Lietuvi\u{173}" },                                                         .{ "lv", "Latvie\u{161}u" },                                                  .{ "nb", "Norsk" },                                                    .{ "nl", "Nederlands" },
    .{ "no", "Norsk" },                                                                  .{ "pl", "Polski" },                                                          .{ "pt", "Portugu\u{EA}s" },                                           .{ "pt-BR", "Portugu\u{EA}s (Brasil)" },
    .{ "ro", "Rom\u{E2}n\u{103}" },                                                      .{ "ru", "\u{420}\u{443}\u{441}\u{441}\u{43A}\u{438}\u{439}" },               .{ "sk", "Sloven\u{10D}ina" },                                         .{ "sl", "Sloven\u{161}\u{10D}ina" },
    .{ "sr", "\u{421}\u{440}\u{43F}\u{441}\u{43A}\u{438}" },                             .{ "sv", "Svenska" },                                                         .{ "th", "\u{E44}\u{E17}\u{E22}" },                                    .{ "tr", "T\u{FC}rk\u{E7}e" },
    .{ "uk", "\u{423}\u{43A}\u{440}\u{430}\u{457}\u{43D}\u{441}\u{44C}\u{43A}\u{430}" }, .{ "vi", "Ti\u{1EBF}ng Vi\u{1EC7}t" },                                        .{ "zh-Hans", "\u{7B80}\u{4F53}\u{4E2D}\u{6587}" },                    .{ "zh-Hant", "\u{7E41}\u{9AD4}\u{4E2D}\u{6587}" },
};

pub const Tag = struct {
    pub const max_len: usize = 15;

    bytes: [max_len]u8 = @splat(0),
    len: u8 = 0,

    /// Null for what is no language's name.
    pub fn of(text: []const u8) ?Tag {
        if (text.len > max_len) return null;
        var parts = std.mem.splitScalar(u8, text, '-');
        const first = parts.next().?;
        if (first.len < 2 or first.len > 3) return null;
        for (first) |byte| if (!std.ascii.isAlphabetic(byte)) return null;
        while (parts.next()) |part| {
            if (part.len == 0 or part.len > 8) return null;
            for (part) |byte| if (!std.ascii.isAlphanumeric(byte)) return null;
        }
        var out = Tag{ .len = @intCast(text.len) };
        @memcpy(out.bytes[0..text.len], text);
        return out;
    }

    pub fn get(self: *const Tag) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn is(self: *const Tag, text: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.get(), text);
    }

    /// `de` of `de-AT`.
    fn language(self: *const Tag) []const u8 {
        return self.get()[0 .. std.mem.indexOfScalar(u8, self.get(), '-') orelse self.len];
    }

    /// Whether somebody who asks for `self` reads `other`: the same language, and in
    /// Chinese the same letters.
    fn reads(self: *const Tag, other: *const Tag) bool {
        if (!std.ascii.eqlIgnoreCase(family(self.language()), family(other.language()))) return false;
        if (!std.ascii.eqlIgnoreCase(self.language(), "zh")) return true;
        return self.isTraditional() == other.isTraditional();
    }

    /// Norwegian goes by three names.
    fn family(name: []const u8) []const u8 {
        for ([_][]const u8{ "nb", "nn" }) |one| if (std.ascii.eqlIgnoreCase(name, one)) return "no";
        return name;
    }

    fn isTraditional(self: *const Tag) bool {
        var parts = std.mem.splitScalar(u8, self.get(), '-');
        while (parts.next()) |part| {
            for ([_][]const u8{ "Hant", "TW", "HK", "MO" }) |one| if (std.ascii.eqlIgnoreCase(part, one)) return true;
        }
        return false;
    }
};

pub const Language = struct {
    tag: Tag,
    /// What it calls itself; empty when its table does not say.
    name: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,

    /// What a player chooses it by.
    pub fn label(self: *const Language) []const u8 {
        if (self.name_len != 0) return self.name[0..self.name_len];
        for (known_names) |known| if (self.tag.is(known[0])) return known[1];
        return self.tag.get();
    }

    pub fn setName(self: *Language, text: []const u8) void {
        var length = @min(text.len, max_name_len);
        while (length > 0 and length < text.len and text[length] & 0xC0 == 0x80) length -= 1;
        @memcpy(self.name[0..length], text[0..length]);
        self.name_len = @intCast(length);
    }
};

/// All of them: the game's own first, the others by their tags.
pub const Languages = struct {
    own: Language = .{ .tag = Tag.of(usual_tag).? },
    others: [max_count]Language = undefined,
    count: usize = 0,

    /// A game that speaks its own alone: what `strings.json` says of that under `tag_key`
    /// and `name_key`.
    pub fn of(tag: ?[]const u8, name: ?[]const u8) Languages {
        var out = Languages{};
        if (tag) |text| if (Tag.of(text)) |known| {
            out.own.tag = known;
        };
        if (name) |text| out.own.setName(text);
        return out;
    }

    pub fn rows(self: *const Languages) []const Language {
        return self.others[0..self.count];
    }

    pub fn total(self: *const Languages) usize {
        return self.count + 1;
    }

    pub fn at(self: *const Languages, index: usize) *const Language {
        return if (index == 0) &self.own else &self.others[index - 1];
    }

    /// The one called `text`; the game's own as well.
    pub fn find(self: *const Languages, text: []const u8) ?*const Language {
        for (0..self.total()) |index| if (self.at(index).tag.is(text)) return self.at(index);
        return null;
    }

    /// Keep the table's order. False when there is no room.
    pub fn add(self: *Languages, one: Language) bool {
        if (self.count == max_count) return false;
        var place = self.count;
        while (place > 0 and std.mem.lessThan(u8, one.tag.get(), self.others[place - 1].tag.get())) : (place -= 1) {
            self.others[place] = self.others[place - 1];
        }
        self.others[place] = one;
        self.count += 1;
        return true;
    }

    /// **What a player gets who has not chosen**: the first language their machine asks for
    /// that the game speaks, else the game's own.
    pub fn answerTo(self: *const Languages, wished: []const Tag) *const Language {
        for (wished) |*wish| {
            for (0..self.total()) |index| if (self.at(index).tag.is(wish.get())) return self.at(index);
            for (0..self.total()) |index| if (wish.reads(&self.at(index).tag)) return self.at(index);
        }
        return &self.own;
    }
};

/// **What a screen must have room for before anybody has translated it**: every line as much
/// longer as other languages say it than English, a short one more than a long one. It is
/// for whoever measures (`long`, docs/UI.md -> "Measuring a screen"), and for no player.
pub const Long = struct {
    arena: std.heap.ArenaAllocator,
    lines: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// A script that says something else in every frame is long for a while and no more.
    const most_bytes: usize = 8 << 20;

    pub fn init(allocator: std.mem.Allocator) Long {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Long) void {
        self.arena.deinit();
    }

    /// `line` made longer. It stays where it is until all of them go.
    pub fn of(self: *Long, line: []const u8) []const u8 {
        if (line.len == 0) return line;
        if (self.lines.get(line)) |known| return known;
        if (self.arena.queryCapacity() > most_bytes) return line;
        return self.make(line) catch line;
    }

    fn make(self: *Long, line: []const u8) error{OutOfMemory}![]const u8 {
        const arena = self.arena.allocator();
        const longer = try stretched(arena, line);
        try self.lines.put(arena, try arena.dupe(u8, line), longer);
        // What was made is not made longer again when it is asked for.
        try self.lines.put(arena, longer, longer);
        return longer;
    }
};

/// `line` with every word longer by its own first letters, so that it is as wide as words
/// are and breaks where it did. What is in braces and brackets is a value or a style, and stays.
pub fn stretched(allocator: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    var letters: usize = 0;
    var counted = Words{ .line = line };
    while (counted.next()) |piece| if (piece.is_word) {
        letters += lettersIn(piece.text);
    };
    const tenths: usize = if (letters <= 10) 7 else if (letters <= 20) 5 else if (letters <= 50) 4 else 3;
    var out: std.ArrayList(u8) = .empty;
    var words = Words{ .line = line };
    while (words.next()) |piece| {
        try out.appendSlice(allocator, piece.text);
        if (!piece.is_word) continue;
        var left = (lettersIn(piece.text) * tenths + 5) / 10;
        while (left > 0) {
            const taken = firstLetters(piece.text, left);
            const from = out.items.len;
            try out.appendSlice(allocator, taken);
            for (out.items[from..]) |*byte| byte.* = std.ascii.toLower(byte.*);
            left -= lettersIn(taken);
        }
    }
    return out.items;
}

fn lettersIn(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| if (byte & 0xC0 != 0x80) {
        count += 1;
    };
    return count;
}

/// Up to `count` letters from the beginning of `text`, whole ones.
fn firstLetters(text: []const u8, count: usize) []const u8 {
    var seen: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte & 0xC0 == 0x80) continue;
        if (seen == count) return text[0..index];
        seen += 1;
    }
    return text;
}

/// A line as words and what is between them.
const Words = struct {
    line: []const u8,
    at: usize = 0,

    const Piece = struct { text: []const u8, is_word: bool };

    fn next(self: *Words) ?Piece {
        const start = self.at;
        if (start >= self.line.len) return null;
        const first = self.line[start];
        const closing: ?u8 = switch (first) {
            '{' => '}',
            '[' => ']',
            else => null,
        };
        if (closing) |end| {
            const found = std.mem.indexOfScalarPos(u8, self.line, start, end) orelse self.line.len - 1;
            self.at = found + 1;
            return .{ .text = self.line[start..self.at], .is_word = false };
        }
        const is_word = isLetter(first);
        while (self.at < self.line.len) : (self.at += 1) {
            const byte = self.line[self.at];
            if (isLetter(byte) != is_word or byte == '{' or byte == '[') break;
        }
        return .{ .text = self.line[start..self.at], .is_word = is_word };
    }

    fn isLetter(byte: u8) bool {
        return byte >= 0x80 or std.ascii.isAlphabetic(byte);
    }
};

const file_start = "strings.";
const file_end = ".json";

/// Whether a file is called like one: `strings.<something>.json`.
pub fn isLikeFile(file: []const u8) bool {
    return file.len > file_start.len + file_end.len and std.mem.startsWith(u8, file, file_start) and std.mem.endsWith(u8, file, file_end);
}

/// The tag of `strings.<tag>.json`; null for any other file, `strings.json` too.
pub fn tagOfFile(file: []const u8) ?Tag {
    return if (isLikeFile(file)) Tag.of(file[file_start.len .. file.len - file_end.len]) else null;
}

pub const max_file_len: usize = file_start.len + Tag.max_len + file_end.len;

pub fn fileOf(tag: *const Tag, buffer: *[max_file_len]u8) []const u8 {
    return std.fmt.bufPrint(buffer, file_start ++ "{s}" ++ file_end, .{tag.get()}) catch unreachable;
}

/// `en-US, de;q=0.8 pt_BR.UTF-8` as tags, the wish that comes first first: how machines and
/// browsers write what a person reads.
pub fn wishesOf(text: []const u8, out: []Tag) []Tag {
    var count: usize = 0;
    var words = std.mem.tokenizeAny(u8, text, ", \t\r\n:");
    while (words.next()) |word| {
        if (count == out.len) break;
        var spelled: [Tag.max_len]u8 = undefined;
        const end = std.mem.indexOfAny(u8, word, ";.@") orelse word.len;
        if (end == 0 or end > spelled.len) continue;
        @memcpy(spelled[0..end], word[0..end]);
        std.mem.replaceScalar(u8, spelled[0..end], '_', '-');
        out[count] = Tag.of(spelled[0..end]) orelse continue;
        count += 1;
    }
    return out[0..count];
}

test {
    _ = @import("languages_tests.zig");
}
