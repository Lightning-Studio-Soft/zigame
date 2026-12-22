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

    /// The next one, good until the next call.
    pub fn next(self: *Names) ?[]const u8 {
        var part = quotedFrom(self.line, self.at) orelse return null;
        self.len = 0;
        if (joinsWhatFollows(self.line[self.at..part.start])) self.hole();
        while (true) {
            self.add(self.line[part.start + 1 .. part.end]);
            self.at = part.end + 1;
            if (!joinsWhatIsBefore(self.line[self.at..])) break;
            const following = quotedFrom(self.line, self.at) orelse {
                self.hole();
                self.at = self.line.len;
                break;
            };
            const between = self.line[self.at..following.start];
            if (!joinsWhatFollows(between) or std.mem.indexOfAny(u8, between, ",;=") != null) {
                self.hole();
                break;
            }
            if (std.mem.trim(u8, between, " \t.+").len != 0) self.hole();
            part = following;
        }
        return self.buffer[0..self.len];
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
    return names.buffer[0..names.len];
}

const Quoted = struct { start: usize, end: usize };

/// The first text in quotes from `from` on. An apostrophe that nothing
/// closes opens none.
fn quotedFrom(line: []const u8, from: usize) ?Quoted {
    var start = from;
    while (std.mem.indexOfAnyPos(u8, line, start, "\"'")) |open| : (start = open + 1) {
        var end = open + 1;
        while (end < line.len and line[end] != line[open]) end += if (line[end] == '\\') 2 else 1;
        if (end < line.len) return .{ .start = open, .end = end };
    }
    return null;
}

fn joinsWhatIsBefore(text: []const u8) bool {
    const rest = std.mem.trimStart(u8, text, " \t)");
    return std.mem.startsWith(u8, rest, "..") or std.mem.startsWith(u8, rest, "+");
}

fn joinsWhatFollows(text: []const u8) bool {
    const before = std.mem.trimEnd(u8, text, " \t(");
    return std.mem.endsWith(u8, before, "..") or std.mem.endsWith(u8, before, "+");
}

/// How long the place of a value is that `text` begins with, or null.
fn valueAt(text: []const u8) ?usize {
    switch (text[0]) {
        '$' => return if (text.len > 1 and text[1] == '{') 1 + (valueAt(text[1..]) orelse return null) else null,
        '{' => return if (std.mem.indexOfScalar(u8, text, '}')) |end| end + 1 else null,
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
