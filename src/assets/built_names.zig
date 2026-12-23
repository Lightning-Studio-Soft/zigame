//! **File names a game puts together itself** (docs/ASSETS.md → "Where-used"):
//! `"assets/levels/level_" .. number .. ".png"` names files that are written
//! down nowhere, and calling one of them unused is the first step to deleting
//! it. A line of code, or a value of a table, is read for such names, and each
//! becomes a pattern: `assets/levels/level_*.png`.
//!
//! It guesses wide: a pattern that fits one file too many keeps that file.
const std = @import("std");
const asset_path = @import("asset_path.zig");
const import_mod = @import("import.zig");

/// Longer names are cut, which makes their pattern wider.
const max_len = asset_path.max_path_len;

/// The names on one line of code: each quoted text, with the ones a `..`
/// (Lua), a `++` (Zig) or a `+` joins to it. `*` stands for what is not
/// written there.
pub const Names = struct {
    line: []const u8,
    at: usize = 0,
    buffer: [max_len]u8 = undefined,
    len: usize = 0,
    /// Where the last one begins.
    from: usize = 0,

    /// The next one, good until the next call.
    pub fn next(self: *Names) ?[]const u8 {
        var part = quotedFrom(self.line, self.at) orelse return null;
        self.len = 0;
        self.from = part.from;
        if (joinsWhatFollows(self.line[self.at..part.from])) self.hole();
        while (true) {
            self.add(part.text);
            self.at = part.until;
            if (!joinsWhatIsBefore(self.line[self.at..])) break;
            const following = quotedFrom(self.line, self.at) orelse {
                self.hole();
                self.at = self.line.len;
                break;
            };
            const between = self.line[self.at..following.from];
            if (!joinsWhatFollows(between) or std.mem.indexOfAny(u8, between, ",;=") != null) {
                self.hole();
                break;
            }
            if (std.mem.trim(u8, between, " \t.+").len != 0) self.hole();
            // `path:gsub("%.png$", "") .. "_n.png"`: what the search gives back
            // is before the name, and not the text it was handed.
            if (std.mem.indexOfScalar(u8, between, ')') != null and isSearch(self.line[0..part.from])) {
                self.len = 0;
                self.hole();
                self.from = following.from;
            }
            part = following;
        }
        self.change();
        return self.name();
    }

    /// `("assets/cards/SUIT.png"):gsub("SUIT", suit)`: the part of the last
    /// one that is changed is put in as the game runs.
    fn change(self: *Names) void {
        const after = self.line[self.at..][0..@min(self.line.len - self.at, near_change)];
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, after, " \t)"), ":gsub") or !isFile(self.name())) return;
        var at: usize = 0;
        const known = for (0..most_changes) |_| {
            const call = std.mem.indexOfPos(u8, after, at, ":gsub") orelse break true;
            const wanted = quotedFrom(after, call) orelse break false;
            // One that is no text here, or a pattern of Lua's, can be any part.
            if (std.mem.trim(u8, after[call + ":gsub".len .. wanted.from], " \t(").len != 0) break false;
            if (std.mem.indexOfAny(u8, wanted.text, "^$()%.[]*+-?") != null) break false;
            self.open(wanted.text);
            at = wanted.until;
        } else false;
        if (known) return;
        self.len = 0;
        self.add(asset_path.assets_dir ++ "/*");
    }

    /// A hole wherever `text` is in the last one.
    fn open(self: *Names, text: []const u8) void {
        if (text.len == 0 or std.mem.indexOf(u8, self.buffer[0..self.len], text) == null) return;
        const before = self.buffer;
        const until = self.len;
        self.len = 0;
        var at: usize = 0;
        while (at < until) {
            if (std.mem.startsWith(u8, before[at..until], text)) {
                self.hole();
                at += text.len;
            } else {
                if (before[at] == '*') self.hole() else self.put(before[at]);
                at += 1;
            }
        }
    }

    /// The files that the last one can be in the name of, when it is what a
    /// call puts in the place of another text: `path:gsub("%.png$", "_n.png")`,
    /// `path:gsub("diffuse", "normal")`. Null when it is not.
    pub fn putIn(self: *const Names, buffer: *[max_put_in]u8) ?[]const u8 {
        const call = callAt(self.line[0..self.from]) orelse return null;
        for ([_][]const u8{ "gsub", "replace", "replaceOwned" }) |known| {
            if (std.mem.eql(u8, call.name, known)) break;
        } else return null;
        // The first text it is handed is the one that is looked for.
        if (std.mem.indexOfScalar(u8, self.line[call.from..self.from], ',') == null) return null;
        const text = self.name();
        buffer[0] = '*';
        var len: usize = 1;
        var letters: usize = 0;
        var at: usize = 0;
        while (at < text.len) : (at += 1) {
            // `%1` is a part of what was found.
            const found = text[at] == '%' and at + 1 < text.len and std.ascii.isDigit(text[at + 1]);
            if (found) at += 1;
            const byte = if (found) '*' else text[at];
            letters += @intFromBool(std.ascii.isAlphanumeric(byte));
            if (byte == '*' and buffer[len - 1] == '*') continue;
            buffer[len] = byte;
            len += 1;
        }
        // `_` and `b` are in the name of every other file.
        if (letters == 0 or len < 3) return null;
        if (buffer[len - 1] != '*') {
            buffer[len] = '*';
            len += 1;
        }
        return buffer[0..len];
    }

    pub const max_put_in = max_len + 2;

    /// Whether the last one is what a text is compared with or looked for in
    /// it: `if path:sub(1, 7) == "assets/"` has no file in mind.
    pub fn isTest(self: *const Names) bool {
        const before = std.mem.trimEnd(u8, self.line[0..self.from], " \t(");
        const after = std.mem.trimStart(u8, self.line[self.at..], " \t)");
        for ([_][]const u8{ "==", "~=", "!=" }) |sign| {
            if (std.mem.endsWith(u8, before, sign) or std.mem.startsWith(u8, after, sign)) return true;
        }
        return isSearch(self.line[0..self.from]);
    }

    /// The texts the last one is joined from, each as a name of its own.
    pub fn parts(self: *const Names) Parts {
        return .{ .line = self.line[0..self.at], .at = self.from };
    }

    pub const Parts = struct {
        line: []const u8,
        at: usize,
        name: Names = undefined,

        /// The next one, good until the next call.
        pub fn next(self: *Parts) ?[]const u8 {
            const part = quotedFrom(self.line, self.at) orelse return null;
            self.at = part.until;
            return read(&self.name, part.text);
        }
    };

    /// What was put together. The `./` before a name says nothing.
    fn name(self: *const Names) []const u8 {
        var start: usize = 0;
        while (std.mem.startsWith(u8, self.buffer[start..self.len], "./")) start += 2;
        return self.buffer[start..self.len];
    }

    fn put(self: *Names, byte: u8) void {
        if (self.len == max_len) {
            self.buffer[max_len - 1] = '*';
            return;
        }
        self.buffer[self.len] = byte;
        self.len += 1;
    }

    fn hole(self: *Names) void {
        if (self.len == 0 or self.buffer[self.len - 1] != '*') self.put('*');
    }

    /// Text as it is written, with a hole for each value a format string or
    /// a template takes: `%s`, `%02d`, `{}`, `{name}`, `${name}`.
    fn add(self: *Names, text: []const u8) void {
        var index: usize = 0;
        while (index < text.len) {
            if (valueAt(text[index..])) |length| {
                self.hole();
                index += length;
                continue;
            }
            switch (text[index]) {
                '*' => self.hole(),
                '\\' => if (self.len == 0 or self.buffer[self.len - 1] != '/') self.put('/'),
                else => |byte| self.put(byte),
            }
            index += 1;
        }
    }
};

/// A text that is no code, as `Names` reads what is between two quotes.
pub fn read(names: *Names, text: []const u8) []const u8 {
    names.* = .{ .line = text, .at = text.len };
    names.add(text);
    return names.name();
}

/// The files a text names that is no file's name itself, and those names with
/// a part put in as the game runs: `Take <img src=assets/key_*.png> along`.
pub const Words = struct {
    parts: std.mem.TokenIterator(u8, .any),
    /// The text can be a file's name itself: the `crate.png` of `assets/my
    /// crate.png` is none.
    with_folder: bool,

    pub fn next(self: *Words) ?[]const u8 {
        while (self.parts.next()) |part| {
            const word = std.mem.trimEnd(u8, part, ".:!?");
            if (self.with_folder and std.mem.indexOfScalar(u8, word, '/') == null) continue;
            if (isWhole(word) or (isPattern(word) and isFile(word))) return word;
        }
        return null;
    }
};

/// What stands between two words of a text.
const between_words = " \t\r\n\"'`<>=()[]{},;|";

/// The words of `text`, or none where it is a single one.
pub fn wordsOf(text: []const u8) Words {
    const several = std.mem.indexOfAny(u8, text, between_words) != null;
    return .{ .parts = std.mem.tokenizeAny(u8, if (several) text else "", between_words), .with_folder = isFile(text) };
}

/// A text of a line of code, and where its quotes begin and end.
const Quoted = struct { from: usize, text: []const u8, until: usize };

/// The first text in quotes, or in Lua's long brackets, from `from` on. An
/// apostrophe that nothing closes opens none, and neither does an escaped
/// quote: a line of nothing else would be read to its end once for each.
fn quotedFrom(line: []const u8, from: usize) ?Quoted {
    var start = from;
    while (std.mem.indexOfAnyPos(u8, line, start, "\"'[")) |open| : (start = open + 1) {
        if (line[open] == '[') {
            return longFrom(line, open) orelse continue;
        }
        if (open != 0 and line[open - 1] == '\\') continue;
        var end = open + 1;
        while (end < line.len and line[end] != line[open]) end += if (line[end] == '\\') 2 else 1;
        if (end < line.len) return .{ .from = open, .text = line[open + 1 .. end], .until = end + 1 };
    }
    return null;
}

/// The longest text in long brackets that is looked for, for the same reason.
const most_in_brackets = 2 * max_len;

/// `[[text]]` or `[==[text]==]` at `open`, closed on the same line.
fn longFrom(line: []const u8, open: usize) ?Quoted {
    const signs = (std.mem.indexOfNonePos(u8, line, open + 1, "=") orelse return null) - (open + 1);
    const start = open + 2 + signs;
    if (start > line.len or line[start - 1] != '[') return null;
    const near = line[0..@min(line.len, start + most_in_brackets)];
    var end = start;
    while (std.mem.indexOfScalarPos(u8, near, end, ']')) |close| : (end = close + 1) {
        const until = close + 2 + signs;
        if (until > line.len or line[until - 1] != ']') continue;
        if (std.mem.indexOfNone(u8, line[close + 1 .. until - 1], "=") != null) continue;
        return .{ .from = open, .text = line[start..close], .until = until };
    }
    return null;
}

/// The functions that look for a text in another, in Lua and in Zig.
const searches = [_][]const u8{
    "find",       "match",       "gmatch",   "gsub",      "startsWith", "endsWith",
    "startswith", "starts_with", "endswith", "ends_with", "eql",        "indexOf",
    "cutPrefix",  "cutSuffix",
};

/// How far back a function's name is looked for.
const near_call = 256;

/// How far on, and how often, it is looked for what a text is changed in.
const near_change = 512;
const most_changes = 8;

/// Whether a text after `before` is handed to a function that searches.
fn isSearch(before: []const u8) bool {
    const call = callAt(before) orelse return false;
    for (searches) |search| if (std.mem.eql(u8, call.name, search)) return true;
    return false;
}

/// The function that a text after `before` is handed to, and where what it is
/// handed begins.
fn callAt(before: []const u8) ?struct { name: []const u8, from: usize } {
    const skipped = before.len -| near_call;
    const near = before[skipped..];
    var at = near.len;
    while (true) {
        // `path:find "assets/"` has no brackets.
        const end = std.mem.trimEnd(u8, near[0..at], " \t").len;
        var start = end;
        while (start != 0 and isNameByte(near[start - 1])) start -= 1;
        const called = near[start..end];
        const joins = for ([_][]const u8{ "and", "or", "not", "orelse", "else" }) |word| {
            if (std.mem.eql(u8, called, word)) break true;
        } else called.len == 0;
        if (!joins) return .{ .name = called, .from = skipped + end };
        // Out of the brackets it is in. Some are there for their own sake.
        at = start;
        var closed: usize = 0;
        at = while (at != 0) {
            at -= 1;
            switch (near[at]) {
                ')' => closed += 1,
                '(' => if (closed == 0) break at else {
                    closed -= 1;
                },
                else => {},
            }
        } else return null;
    }
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn joinsWhatIsBefore(text: []const u8) bool {
    const rest = std.mem.trimStart(u8, text, " \t)");
    return std.mem.startsWith(u8, rest, "..") or std.mem.startsWith(u8, rest, "+");
}

fn joinsWhatFollows(text: []const u8) bool {
    const before = std.mem.trimEnd(u8, text, " \t(");
    return std.mem.endsWith(u8, before, "..") or std.mem.endsWith(u8, before, "+");
}

/// The longest value between braces that is looked for: a line of braces that
/// nothing closes would be read to its end once for each.
const most_between_braces = 256;

/// How long the place of a value is that `text` begins with, or null.
fn valueAt(text: []const u8) ?usize {
    switch (text[0]) {
        '$' => return if (text.len > 1 and text[1] == '{') 1 + (valueAt(text[1..]) orelse return null) else null,
        '{' => return if (std.mem.indexOfScalar(u8, text[0..@min(text.len, most_between_braces)], '}')) |end| end + 1 else null,
        '%' => {
            const kind = std.mem.indexOfNonePos(u8, text, 1, "0123456789.-+# ") orelse return null;
            return if (std.mem.indexOfScalar(u8, "diouxXeEfgGqscaA", text[kind]) != null) kind + 1 else null;
        },
        else => return null,
    }
}

/// Whether `name`, as `Names` or `read` gave it, is a file's rather than any
/// text: it is in the assets' folder or a package, it ends as a file does
/// that the engine reads, or it has a folder in it.
pub fn isFile(name: []const u8) bool {
    if (asset_path.isAssetRef(name) or import_mod.classify(asset_path.parseRef(name).path) != null) return true;
    if (std.mem.startsWith(u8, name, "packages/")) return true;
    if (!isPattern(name)) return false;
    var parts = std.mem.splitScalar(u8, name, '*');
    while (parts.next()) |part| {
        if (std.mem.indexOfScalar(u8, part, '/') == null) continue;
        // `hp .. "/" .. most` has no folder.
        var letters: usize = 0;
        for (part) |byte| letters += @intFromBool(std.ascii.isAlphanumeric(byte));
        if (letters >= 3) return true;
    }
    return false;
}

/// Whether `name` is a file's from its beginning to its end: no part of it is
/// put in as the game runs, and none is written elsewhere.
pub fn isWhole(name: []const u8) bool {
    return isFile(name) and !isPattern(name) and std.fs.path.extension(asset_path.parseRef(name).path).len != 0;
}

pub fn isPattern(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '*') != null;
}

/// Whether the file at `path` (`assets/…`) can be one that `pattern` means.
/// The folder `assets/` may be left out of a name, and a name without any
/// folder may get one elsewhere.
pub fn fits(pattern: []const u8, path: []const u8) bool {
    if (like(pattern, path)) return true;
    const prefix = asset_path.assets_dir ++ "/";
    if (std.mem.startsWith(u8, path, prefix) and like(pattern, path[prefix.len..])) return true;
    return std.mem.indexOfScalar(u8, pattern, '/') == null and like(pattern, std.fs.path.basenamePosix(path));
}

/// `*` is any text, folders too.
fn like(pattern: []const u8, text: []const u8) bool {
    var at: usize = 0;
    var place: usize = 0;
    // Where the last `*` was, and how much of the text it has taken.
    var star: ?usize = null;
    var taken: usize = 0;
    while (place < text.len) {
        if (at < pattern.len and pattern[at] == '*') {
            star = at;
            taken = place;
            at += 1;
        } else if (at < pattern.len and pattern[at] == text[place]) {
            at += 1;
            place += 1;
        } else if (star) |last| {
            taken += 1;
            place = taken;
            at = last + 1;
        } else return false;
    }
    while (at < pattern.len and pattern[at] == '*') at += 1;
    return at == pattern.len;
}

test {
    _ = @import("built_names_tests.zig");
}
