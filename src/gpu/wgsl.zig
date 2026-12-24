//! **WGSL as words** (docs/RENDERING.md -> "Custom materials"): what a shader's
//! text declares at module scope, and the same text with some of those names
//! changed. A module has one namespace, so this is what tells whether two texts
//! can be one.
//!
//! It splits a text into words, numbers and marks and knows nothing of types.
//! A project's file is a stranger's: one that is no WGSL gives fewer
//! declarations, and none is read past its end.
const std = @import("std");

const Writer = std.Io.Writer;

pub const Token = struct {
    kind: Kind,
    /// A mark is one character, so `->` is two of them.
    text: []const u8,
    /// Where `text` starts in the whole.
    at: usize,

    pub const Kind = enum { word, number, mark, end };

    pub fn is(self: Token, text: []const u8) bool {
        return std.mem.eql(u8, self.text, text);
    }
};

/// The tokens of `text`, comments left out.
pub const Tokens = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Tokens) Token {
        self.skipBlank();
        const start = self.at;
        if (start == self.text.len) return .{ .kind = .end, .text = "", .at = start };
        const first = self.text[start];
        const is_number = std.ascii.isDigit(first) or (first == '.' and start + 1 < self.text.len and std.ascii.isDigit(self.text[start + 1]));
        const kind: Token.Kind = if (is_number) .number else if (isWordByte(first)) .word else .mark;
        self.at += 1;
        if (kind != .mark) while (self.at < self.text.len) : (self.at += 1) {
            const byte = self.text[self.at];
            if (!isWordByte(byte) and !(is_number and byte == '.')) break;
        };
        return .{ .kind = kind, .text = self.text[start..self.at], .at = start };
    }

    /// The token after this one, which stays where it is.
    pub fn peek(self: Tokens) Token {
        var ahead = self;
        return ahead.next();
    }

    /// On past the `close` that ends what an `open` before here began. What was
    /// between them, or the rest of a text that never closes it.
    pub fn skipPast(self: *Tokens, open: []const u8, close: []const u8) []const u8 {
        const from = self.at;
        var depth: usize = 1;
        while (true) {
            const token = self.next();
            if (token.kind == .end) return self.text[from..];
            if (token.is(open)) depth += 1;
            if (token.is(close)) depth -= 1;
            if (depth == 0) return self.text[from..token.at];
        }
    }

    fn skipBlank(self: *Tokens) void {
        while (self.at < self.text.len) {
            const rest = self.text[self.at..];
            if (std.ascii.isWhitespace(rest[0])) {
                self.at += 1;
            } else if (std.mem.startsWith(u8, rest, "//")) {
                self.at += std.mem.indexOfAny(u8, rest, "\n\r\x0b\x0c") orelse rest.len;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                self.at += blockComment(rest);
            } else return;
        }
    }
};

/// How long the comment is that `text` begins with: WGSL's nest.
fn blockComment(text: []const u8) usize {
    var depth: usize = 0;
    var at: usize = 0;
    while (at + 1 < text.len) {
        const pair = text[at..][0..2];
        if (std.mem.eql(u8, pair, "/*")) {
            depth += 1;
        } else if (std.mem.eql(u8, pair, "*/")) {
            depth -= 1;
            if (depth == 0) return at + 2;
        } else {
            at += 1;
            continue;
        }
        at += 2;
    }
    return text.len;
}

/// A name may hold any letter of any script, so every byte past ASCII is one.
fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

/// One name a module declares.
pub const Declaration = struct {
    kind: Kind,
    name: []const u8,
    /// Where the name stands in the text.
    at: usize,
    /// What says what it is: a function's parameters and result, what is
    /// between a structure's braces, and of the rest all from the name to the `;`.
    detail: []const u8,

    pub const Kind = enum { function, entry_point, structure, constant, override, variable, alias };
};

/// What `text` declares at module scope, in order: `.{ .tokens = .{ .text = text } }`.
pub const Declarations = struct {
    tokens: Tokens,

    pub fn next(self: *Declarations) ?Declaration {
        var is_entry_point = false;
        while (true) {
            const token = self.tokens.next();
            if (token.kind == .end) return null;
            if (token.is("@")) {
                const attribute = self.tokens.next();
                for ([_][]const u8{ "vertex", "fragment", "compute" }) |stage| {
                    if (attribute.is(stage)) is_entry_point = true;
                }
            } else if (token.is("(")) {
                _ = self.tokens.skipPast("(", ")");
            } else if (token.is("{")) {
                _ = self.tokens.skipPast("{", "}");
            } else if (kindOf(token)) |kind| {
                if (kind == .variable and self.tokens.peek().is("<")) {
                    _ = self.tokens.next();
                    _ = self.tokens.skipPast("<", ">");
                }
                if (self.tokens.peek().kind != .word) continue;
                const name = self.tokens.next();
                return .{
                    .kind = if (is_entry_point) .entry_point else kind,
                    .name = name.text,
                    .at = name.at,
                    .detail = self.detailOf(kind),
                };
            }
        }
    }

    /// From after the name on past the whole declaration.
    fn detailOf(self: *Declarations, kind: Declaration.Kind) []const u8 {
        const from = self.tokens.at;
        const stop: []const u8 = if (kind == .function or kind == .structure) "{" else ";";
        while (true) {
            const token = self.tokens.next();
            if (token.kind == .end) return self.tokens.text[from..];
            if (!token.is(stop)) continue;
            const before = self.tokens.text[from..token.at];
            if (token.is(";")) return before;
            const inside = self.tokens.skipPast("{", "}");
            return if (kind == .structure) inside else before;
        }
    }
};

fn kindOf(token: Token) ?Declaration.Kind {
    const words = std.StaticStringMap(Declaration.Kind).initComptime(.{
        .{ "fn", .function },
        .{ "struct", .structure },
        .{ "const", .constant },
        .{ "override", .override },
        .{ "var", .variable },
        .{ "alias", .alias },
    });
    return if (token.kind == .word) words.get(token.text) else null;
}

/// `text` without the byte order mark that some editors write at the start of a
/// file. It is no part of WGSL: a compiler refuses a whole file for these three
/// bytes, which no editor shows.
pub fn withoutByteOrderMark(text: []const u8) []const u8 {
    return std.mem.cutPrefix(u8, text, &.{ 0xef, 0xbb, 0xbf }) orelse text;
}

/// What the line numbers of a compiler and of `zigame check` count, from 1.
pub fn lineAt(text: []const u8, at: usize) usize {
    return 1 + std.mem.count(u8, text[0..at], "\n");
}

pub const Rename = struct { from: []const u8, to: []const u8 };

/// `text` with each of `renames` made: where the name is declared, and wherever
/// a word is one a module's names are looked up by. Not in a comment, not a
/// member (`.density`, or `density:` in a structure), not an attribute or a word
/// that only means something to one (`@builtin(position)`). Every line stays
/// where it was.
///
/// A parameter or a variable of a function that has the name goes with it, so
/// what it hid it still hides.
pub fn writeRenamed(writer: *Writer, text: []const u8, renames: []const Rename) Writer.Error!void {
    var declared: Declarations = .{ .tokens = .{ .text = text } };
    var written: usize = 0;
    while (declared.next()) |each| {
        try writeWords(writer, text[written..each.at], renames, false);
        try writer.writeAll(newName(renames, each.name) orelse each.name);
        // Its types and its body, on past the `;` or the brace that ends it.
        written = declared.tokens.at;
        try writeWords(writer, text[each.at + each.name.len .. written], renames, each.kind == .structure);
    }
    try writeWords(writer, text[written..], renames, false);
}

/// The words of a part of a text that declares nothing itself.
fn writeWords(writer: *Writer, text: []const u8, renames: []const Rename, in_structure: bool) Writer.Error!void {
    var tokens: Tokens = .{ .text = text };
    var copied: usize = 0;
    var before: Token = .{ .kind = .end, .text = "", .at = 0 };
    while (true) {
        const token = tokens.next();
        defer before = token;
        if (token.kind == .end) break;
        if (token.kind != .word or before.is(".")) continue;
        if (before.is("@")) {
            if (hasWordsOfItsOwn(token) and tokens.peek().is("(")) {
                _ = tokens.next();
                _ = tokens.skipPast("(", ")");
            }
            continue;
        }
        if (in_structure and tokens.peek().is(":")) continue;
        const name = newName(renames, token.text) orelse continue;
        try writer.writeAll(text[copied..token.at]);
        try writer.writeAll(name);
        copied = tokens.at;
    }
    try writer.writeAll(text[copied..]);
}

fn newName(renames: []const Rename, name: []const u8) ?[]const u8 {
    for (renames) |rename| if (std.mem.eql(u8, rename.from, name)) return rename.to;
    return null;
}

/// Attributes whose arguments are words of WGSL's, never a name of the module.
fn hasWordsOfItsOwn(attribute: Token) bool {
    return attribute.is("builtin") or attribute.is("interpolate") or attribute.is("diagnostic");
}

test {
    _ = @import("wgsl_tests.zig");
}
