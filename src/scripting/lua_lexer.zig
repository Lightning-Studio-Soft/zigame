//! The words of a Lua 5.4 file: names, keywords, strings, numbers and signs,
//! each with where it stands. Comments and spaces are passed over. For a tool
//! that reads a script without running it (`lua_old_names.zig`); running one is
//! Lua's own compiler's.
//!
//! A file is a stranger's: whatever is in it, the end comes, and a text that is
//! no Lua is `error.NotLua`.
const std = @import("std");

pub const Error = error{NotLua};

pub const Kind = enum { name, keyword, string, number, sign, end };

pub const Token = struct {
    kind: Kind,
    /// The bytes of it: `text[start..end]`.
    start: usize,
    end: usize,
    /// From 1.
    line: usize,
    /// A string's bytes between its quotes or its brackets.
    inner_start: usize = 0,
    inner_end: usize = 0,
    /// The string is written as it is: no backslash in it.
    plain: bool = false,

    pub fn of(self: Token, text: []const u8) []const u8 {
        return text[self.start..self.end];
    }

    /// What a string says, null when it has an escape in it or is no string.
    pub fn says(self: Token, text: []const u8) ?[]const u8 {
        return if (self.kind == .string and self.plain) text[self.inner_start..self.inner_end] else null;
    }
};

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"and"},   .{"break"}, .{"do"},       .{"else"},  .{"elseif"}, .{"end"},
    .{"false"}, .{"for"},   .{"function"}, .{"goto"},  .{"if"},     .{"in"},
    .{"local"}, .{"nil"},   .{"not"},      .{"or"},    .{"repeat"}, .{"return"},
    .{"then"},  .{"true"},  .{"until"},    .{"while"},
});

/// Longest first, so `...` is not `..` and a dot.
const signs = [_][]const u8{
    "...", "..", "==", "~=", "<=", ">=", "//", "::", "<<", ">>",
    "+",   "-",  "*",  "/",  "%",  "^",  "#",  "&",  "~",  "|",
    "<",   ">",  "=",  "(",  ")",  "{",  "}",  "[",  "]",  ";",
    ":",   ",",  ".",
};

pub const Lexer = struct {
    text: []const u8,
    at: usize = 0,
    line: usize = 1,

    pub fn next(self: *Lexer) Error!Token {
        try self.skipBlank();
        const text = self.text;
        const start = self.at;
        const line = self.line;
        if (start == text.len) return .{ .kind = .end, .start = start, .end = start, .line = line };
        const char = text[start];
        if (isNameByte(char) and !std.ascii.isDigit(char)) {
            while (self.at < text.len and isNameByte(text[self.at])) self.at += 1;
            const word = text[start..self.at];
            return .{ .kind = if (keywords.has(word)) .keyword else .name, .start = start, .end = self.at, .line = line };
        }
        if (std.ascii.isDigit(char) or (char == '.' and start + 1 < text.len and std.ascii.isDigit(text[start + 1]))) {
            self.number();
            return .{ .kind = .number, .start = start, .end = self.at, .line = line };
        }
        if (char == '"' or char == '\'') return self.quoted(char);
        if (char == '[') if (try self.long()) |inner| {
            // A long string has no escapes, but its first line break is not in it.
            const first = text[inner[0]..inner[1]];
            return .{ .kind = .string, .start = start, .end = self.at, .line = line, .inner_start = inner[0], .inner_end = inner[1], .plain = first.len == 0 or (first[0] != '\n' and first[0] != '\r') };
        };
        for (signs) |sign| {
            if (!std.mem.startsWith(u8, text[start..], sign)) continue;
            self.at += sign.len;
            return .{ .kind = .sign, .start = start, .end = self.at, .line = line };
        }
        return error.NotLua;
    }

    fn skipBlank(self: *Lexer) Error!void {
        while (self.at < self.text.len) {
            switch (self.text[self.at]) {
                '\n', '\r' => {
                    self.lineBreak();
                    continue;
                },
                ' ', '\t', 0x0b, 0x0c => {},
                '-' => {
                    if (!std.mem.startsWith(u8, self.text[self.at..], "--")) return;
                    self.at += 2;
                    if (self.at < self.text.len and self.text[self.at] == '[' and try self.long() != null) continue;
                    self.at = std.mem.indexOfAnyPos(u8, self.text, self.at, "\r\n") orelse self.text.len;
                    continue;
                },
                else => return,
            }
            self.at += 1;
        }
    }

    /// Over the line break that is here: `\r\n` and `\n\r` are one, as in Lua.
    fn lineBreak(self: *Lexer) void {
        const first = self.text[self.at];
        self.at += 1;
        self.line += 1;
        if (self.at == self.text.len) return;
        const second = self.text[self.at];
        if ((second == '\n' or second == '\r') and second != first) self.at += 1;
    }

    /// `[[…]]` or `[==[…]==]` from here: what is between the brackets, or null
    /// when a plain `[` stands here.
    fn long(self: *Lexer) Error!?[2]usize {
        const text = self.text;
        var level: usize = 0;
        while (self.at + 1 + level < text.len and text[self.at + 1 + level] == '=') level += 1;
        const open = self.at + 1 + level;
        if (open >= text.len or text[open] != '[') return null;
        const from = open + 1;
        var search = from;
        while (std.mem.indexOfScalarPos(u8, text, search, ']')) |close| : (search = close + 1) {
            var equals: usize = 0;
            while (close + 1 + equals < text.len and text[close + 1 + equals] == '=') equals += 1;
            const last = close + 1 + equals;
            if (equals != level or last >= text.len or text[last] != ']') continue;
            while (std.mem.indexOfAnyPos(u8, text[0..last], self.at, "\r\n")) |at| {
                self.at = at;
                self.lineBreak();
            }
            self.at = last + 1;
            return .{ from, close };
        }
        return error.NotLua;
    }

    fn quoted(self: *Lexer, quote: u8) Error!Token {
        const text = self.text;
        const start = self.at;
        const line = self.line;
        var plain = true;
        self.at += 1;
        while (self.at < text.len) {
            const char = text[self.at];
            if (char == '\n' or char == '\r') return error.NotLua;
            self.at += 1;
            if (char == quote) return .{ .kind = .string, .start = start, .end = self.at, .line = line, .inner_start = start + 1, .inner_end = self.at - 1, .plain = plain };
            if (char != '\\') continue;
            plain = false;
            if (self.at == text.len) break;
            switch (text[self.at]) {
                '\n', '\r' => self.lineBreak(),
                // `\z` passes over the spaces and the line breaks after it.
                'z' => {
                    self.at += 1;
                    while (self.at < text.len) switch (text[self.at]) {
                        '\n', '\r' => self.lineBreak(),
                        ' ', '\t', 0x0b, 0x0c => self.at += 1,
                        else => break,
                    };
                },
                else => self.at += 1,
            }
        }
        return error.NotLua;
    }

    /// Digits, letters and dots, and a sign after an exponent: what Lua takes
    /// for one number, right or wrong.
    fn number(self: *Lexer) void {
        const text = self.text;
        const hex = std.ascii.startsWithIgnoreCase(text[self.at..], "0x");
        while (self.at < text.len) : (self.at += 1) {
            const char = text[self.at];
            if (std.ascii.isAlphanumeric(char) or char == '.' or char == '_') continue;
            const before = std.ascii.toLower(text[self.at - 1]);
            if ((char == '+' or char == '-') and before == @as(u8, if (hex) 'p' else 'e')) continue;
            return;
        }
    }
};

/// Whether `byte` can stand in a name.
pub fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Every word of `text`, the end last.
pub fn all(arena: std.mem.Allocator, text: []const u8) (Error || error{OutOfMemory})![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var lexer: Lexer = .{ .text = text };
    while (true) {
        const token = try lexer.next();
        try tokens.append(arena, token);
        if (token.kind == .end) return tokens.items;
    }
}

test {
    _ = @import("lua_lexer_tests.zig");
}
