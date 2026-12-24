//! **A Lua file as its words**, for what `zigame check` can say of a script
//! without running it (`net_script_check.zig`): names, numbers, texts and
//! signs, each with its line, the comments left out. Nothing is judged here,
//! and a file that is no Lua is only a longer list of words: whether a script
//! compiles is the runtime's to say.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Kind = enum { name, number, text, sign };

pub const Word = struct {
    kind: Kind,
    /// As written; a text without its quotes.
    text: []const u8,
    line: u32,

    pub fn is(self: Word, sign_or_name: []const u8) bool {
        return self.kind != .text and std.mem.eql(u8, self.text, sign_or_name);
    }
};

/// A line with a comment that says it is meant (`net-ok`); `alone`: the comment
/// has the line to itself, and speaks for the one below it.
pub const Meant = struct { line: u32, alone: bool };

pub const Words = struct {
    list: []const Word,
    /// In the file's order, a line once.
    meant: []const Meant,

    /// The word at `index`, or one that is nothing.
    pub fn at(self: *const Words, index: usize) Word {
        return if (index < self.list.len) self.list[index] else .{ .kind = .sign, .text = "", .line = 0 };
    }

    /// Whether `line` carries a comment that says it is meant, or stands right
    /// below one that has its line to itself.
    pub fn isMeant(self: *const Words, line: u32) bool {
        const from = std.sort.lowerBound(Meant, self.meant, line -| 1, isAbove);
        for (self.meant[from..]) |note| {
            if (note.line > line) return false;
            if (note.line == line or note.alone) return true;
        }
        return false;
    }

    /// Whether `text` stands in it as a text: `"lockstep"`.
    pub fn says(self: *const Words, text: []const u8) bool {
        for (self.list) |word| {
            if (word.kind == .text and std.mem.eql(u8, word.text, text)) return true;
        }
        return false;
    }

    fn isAbove(line: u32, note: Meant) std.math.Order {
        return std.math.order(line, note.line);
    }
};

/// Two and three signs that are one, the longest first.
const long_signs = [_][]const u8{ "...", "==", "~=", "<=", ">=", "..", "//", "::", "<<", ">>" };

/// Every word of `source`, whose bytes they point into, and the lines a comment
/// with `mark` says are meant. `arena` keeps the lists.
pub fn read(arena: Allocator, source: []const u8, mark: []const u8) error{OutOfMemory}!Words {
    var list: std.ArrayList(Word) = .empty;
    var meant: std.ArrayList(Meant) = .empty;
    var line: u32 = 1;
    var index: usize = 0;
    while (index < source.len) {
        const byte = source[index];
        if (byte == '\n') line += 1;
        if (std.ascii.isWhitespace(byte)) {
            index += 1;
            continue;
        }
        const rest = source[index..];
        const began = line;
        if (std.mem.startsWith(u8, rest, "--")) {
            const text = longText(rest[2..]);
            const len = if (text) |long| 2 + long.len else std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            const known = meant.items.len > 0 and meant.items[meant.items.len - 1].line == began;
            if (!known and std.mem.indexOf(u8, rest[0..len], mark) != null) {
                const alone = list.items.len == 0 or list.items[list.items.len - 1].line != began;
                try meant.append(arena, .{ .line = began, .alone = alone });
            }
            line += linesOf(rest[0..len]);
            index += len;
            continue;
        }
        if (byte == '[') {
            if (longText(rest)) |long| {
                try list.append(arena, .{ .kind = .text, .text = long.inside, .line = began });
                line += linesOf(rest[0..long.len]);
                index += long.len;
                continue;
            }
        }
        if (byte == '"' or byte == '\'') {
            const len = quotedLen(rest);
            const closed = len > 1 and rest[len - 1] == byte;
            try list.append(arena, .{ .kind = .text, .text = rest[1..if (closed) len - 1 else len], .line = began });
            line += linesOf(rest[0..len]);
            index += len;
            continue;
        }
        var len: usize = 1;
        var kind: Kind = .sign;
        if (std.ascii.isAlphabetic(byte) or byte == '_') {
            kind = .name;
            while (len < rest.len and (std.ascii.isAlphanumeric(rest[len]) or rest[len] == '_')) len += 1;
        } else if (std.ascii.isDigit(byte) or (byte == '.' and rest.len > 1 and std.ascii.isDigit(rest[1]))) {
            kind = .number;
            // `1..2` is two numbers put together, which nobody writes.
            while (len < rest.len and (std.ascii.isAlphanumeric(rest[len]) or rest[len] == '.')) len += 1;
        } else for (long_signs) |sign| {
            if (!std.mem.startsWith(u8, rest, sign)) continue;
            len = sign.len;
            break;
        }
        try list.append(arena, .{ .kind = kind, .text = rest[0..len], .line = began });
        index += len;
    }
    return .{ .list = list.items, .meant = meant.items };
}

/// A `[[…]]` or `[==[…]==]` at the start of `rest`: all of it, and what is in it.
fn longText(rest: []const u8) ?struct { len: usize, inside: []const u8 } {
    if (rest.len < 2 or rest[0] != '[') return null;
    var level: usize = 0;
    while (1 + level < rest.len and rest[1 + level] == '=') level += 1;
    if (1 + level >= rest.len or rest[1 + level] != '[') return null;
    const start = level + 2;
    var index = start;
    while (index < rest.len) : (index += 1) {
        if (rest[index] != ']') continue;
        var closing: usize = 0;
        while (index + 1 + closing < rest.len and rest[index + 1 + closing] == '=') closing += 1;
        if (closing != level or index + 1 + closing >= rest.len or rest[index + 1 + closing] != ']') continue;
        return .{ .len = index + level + 2, .inside = rest[start..index] };
    }
    return .{ .len = rest.len, .inside = rest[start..] };
}

/// How long the quoted text at the start of `rest` is, its quotes counted: to
/// the closing one, or to the end of its line.
fn quotedLen(rest: []const u8) usize {
    var index: usize = 1;
    while (index < rest.len) : (index += 1) {
        if (rest[index] == '\\') {
            index += 1;
            continue;
        }
        if (rest[index] == rest[0]) return index + 1;
        if (rest[index] == '\n') return index;
    }
    return rest.len;
}

fn linesOf(text: []const u8) u32 {
    return @intCast(std.mem.countScalar(u8, text, '\n'));
}

test {
    _ = @import("lua_words_tests.zig");
}
