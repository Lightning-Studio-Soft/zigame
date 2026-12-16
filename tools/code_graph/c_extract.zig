//! One C header's outline, for the libraries our code calls through
//! translate-c (wgpu, box2d, miniaudio, JoltC): its fns, types with their
//! fields, enum values and `#define`s, each with its comment. A scan of the
//! text at the top level, not a C parser: what a macro makes is not seen.
const std = @import("std");
const extract = @import("extract.zig");
const Allocator = std.mem.Allocator;
const none = extract.none;

pub fn outline(arena: Allocator, gpa: Allocator, source: [:0]const u8) Allocator.Error!extract.Outline {
    const lines = try extract.Lines.init(gpa, source);
    defer lines.deinit(gpa);
    var s: Scanner = .{ .arena = arena, .source = source, .lines = lines };
    try s.run();
    return .{ .decls = s.decls.items, .imports = &.{}, .parse_errors = 0 };
}

const Comment = struct { start: u32 = 0, end: u32 = 0 };

const Scanner = struct {
    arena: Allocator,
    source: [:0]const u8,
    lines: extract.Lines,
    at: usize = 0,
    /// The comment that ended right above what comes next.
    comment: Comment = .{},
    decls: std.ArrayList(extract.Decl) = .empty,

    fn run(s: *Scanner) !void {
        while (true) {
            s.skipSpace();
            if (s.at >= s.source.len) return;
            switch (s.source[s.at]) {
                '#' => try s.directive(),
                // A `}` here closes an `extern "C" {`.
                '}', ';' => {
                    s.at += 1;
                    s.comment = .{};
                },
                else => try s.statement(),
            }
        }
    }

    /// Whitespace and comments, remembering the comment next to what follows.
    fn skipSpace(s: *Scanner) void {
        const text = s.source;
        while (s.at < text.len) {
            if (std.ascii.isWhitespace(text[s.at])) {
                // A blank line parts a comment from what follows.
                if (text[s.at] == '\n' and s.comment.end != 0 and blankLineAfter(text, s.at)) s.comment = .{};
                s.at += 1;
                continue;
            }
            const start = s.at;
            if (!s.skipComment()) return;
            // `///<` is about what stands before it.
            if (std.mem.startsWith(u8, text[start..], "///<")) continue;
            const joined = s.comment.end != 0 and std.mem.startsWith(u8, text[start..], "//");
            s.comment = .{ .start = if (joined) s.comment.start else @intCast(start), .end = @intCast(s.at) };
        }
    }

    fn blankLineAfter(text: []const u8, newline: usize) bool {
        var i = newline + 1;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\n') return true;
            if (text[i] != ' ' and text[i] != '\t' and text[i] != '\r') return false;
        }
        return true;
    }

    fn skipComment(s: *Scanner) bool {
        const text = s.source[s.at..];
        if (std.mem.startsWith(u8, text, "//")) {
            s.at += std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
            return true;
        }
        if (std.mem.startsWith(u8, text, "/*")) {
            s.at += if (std.mem.indexOfPos(u8, text, 2, "*/")) |end| end + 2 else text.len;
            return true;
        }
        return false;
    }

    /// A string, a character or a comment at `at`: past it.
    fn skipQuoted(s: *Scanner) bool {
        const quote = s.source[s.at];
        if (quote != '"' and quote != '\'') return s.skipComment();
        s.at += 1;
        while (s.at < s.source.len and s.source[s.at] != quote and s.source[s.at] != '\n') {
            s.at += if (s.source[s.at] == '\\') 2 else 1;
        }
        s.at = @min(s.at + 1, s.source.len);
        return true;
    }

    /// `#define NAME …`, its continued lines included; the others are passed.
    fn directive(s: *Scanner) !void {
        const start = s.at;
        while (s.at < s.source.len and s.source[s.at] != '\n') {
            if (s.source[s.at] == '\\' and s.at + 1 < s.source.len) {
                s.at += if (s.source[s.at + 1] == '\r') 3 else 2;
            } else if (!s.skipComment()) s.at += 1;
        }
        s.at = @min(s.at, s.source.len);
        const text = s.source[start..s.at];
        var words = std.mem.tokenizeAny(u8, text[1..], " \t");
        if (!std.mem.eql(u8, words.next() orelse "", "define")) {
            s.comment = .{};
            return;
        }
        const word = words.next() orelse return;
        const name = word[0..identifier(word)];
        // An include guard defines nothing.
        const bare = std.mem.trim(u8, words.rest(), " \t\r").len == 0 and name.len == word.len;
        if (name.len > 0 and !bare) _ = try s.add(name, .constant, none, start, s.at, firstLineEnd(s.source, start, s.at));
        s.comment = .{};
    }

    /// A declaration up to its `;`, or its `}` for a fn with a body.
    fn statement(s: *Scanner) !void {
        const text = s.source;
        const start = s.at;
        // `extern "C" {`: what it holds is at the top level.
        if (std.mem.startsWith(u8, text[start..], "extern \"C\"")) {
            s.at += "extern \"C\"".len;
            const brace = s.at + (std.mem.indexOfNone(u8, text[s.at..], " \t\r\n") orelse 0);
            if (brace < text.len and text[brace] == '{') s.at = brace + 1;
            s.comment = .{};
            return;
        }
        var paren: usize = 0;
        var name_before_paren: []const u8 = "";
        var body: ?[2]usize = null;
        const is_typedef = std.mem.startsWith(u8, text[start..], "typedef");
        while (s.at < text.len) {
            if (s.skipQuoted()) continue;
            switch (text[s.at]) {
                '(' => {
                    if (paren == 0 and name_before_paren.len == 0 and body == null) name_before_paren = identifierBefore(text[start..s.at]);
                    paren += 1;
                },
                ')' => paren -|= 1,
                '{' => if (paren == 0) {
                    const open = s.at;
                    s.skipBraces();
                    // A fn's body ends it; an initialiser or a type does not.
                    const is_fn = !is_typedef and name_before_paren.len > 0 and std.mem.indexOfScalar(u8, text[start..open], '=') == null;
                    if (is_fn) return s.function(name_before_paren, start, s.at, open);
                    if (body == null) body = .{ open, s.at };
                    continue;
                },
                ';' => if (paren == 0) break,
                // A directive in the middle of a macro-made declaration.
                '#' => if (paren == 0 and body == null and lineStart(text, s.at)) break,
                else => {},
            }
            s.at += 1;
        }
        const end = @min(s.at + @intFromBool(s.at < text.len and text[s.at] == ';'), text.len);
        s.at = @max(end, start + 1);
        if (body) |range| return s.container(start, end, range, is_typedef);
        if (is_typedef) {
            // `typedef void (*Name)(…)`, or the last name that is no attribute.
            const declared = text[start..end];
            const name = if (std.mem.indexOf(u8, declared, "(*")) |star| blk: {
                const after = std.mem.trimStart(u8, declared[star + 2 ..], " ");
                break :blk after[0..identifier(after)];
            } else lastName(declared);
            if (name.len > 0) _ = try s.add(name, .type, none, start, end, end);
        } else if (name_before_paren.len > 0) {
            return s.function(name_before_paren, start, end, end);
        }
        s.comment = .{};
    }

    fn function(s: *Scanner, name: []const u8, start: usize, end: usize, sig_end: usize) !void {
        const index = try s.add(name, .function, none, start, end, sig_end);
        const text = s.source[start..];
        s.decls.items[index].is_pub = !std.mem.startsWith(u8, text, "static ") or std.mem.startsWith(u8, text, "static inline");
        s.comment = .{};
    }

    /// `typedef struct X { … } Y;`, `enum X { … };`: the type, its fields or
    /// values.
    fn container(s: *Scanner, start: usize, end: usize, body: [2]usize, is_typedef: bool) !void {
        const text = s.source;
        const head = text[start..body[0]];
        const name = if (is_typedef) lastName(text[body[1]..end]) else lastName(head);
        const is_type = is_typedef or std.mem.indexOf(u8, head, "struct") != null or std.mem.indexOf(u8, head, "enum") != null or std.mem.indexOf(u8, head, "union") != null;
        if (name.len == 0 or !is_type) {
            s.comment = .{};
            return;
        }
        const index = try s.add(name, .type, none, start, end, body[0]);
        s.decls.items[index].has_members = true;
        const is_enum = std.mem.indexOf(u8, head, "enum") != null;
        const after = s.at;
        defer s.at = after;
        s.at = body[0] + 1;
        s.comment = .{};
        const limit = body[1] - 1;
        while (true) {
            s.skipSpace();
            if (s.at >= limit) break;
            if (text[s.at] == '#') {
                while (s.at < limit and text[s.at] != '\n') s.at += 1;
                s.comment = .{};
                continue;
            }
            const first = s.at;
            var paren: usize = 0;
            while (s.at < limit) {
                if (s.skipQuoted()) continue;
                const c = text[s.at];
                if (c == '{') {
                    s.skipBraces();
                    continue;
                }
                if (c == '(') paren += 1;
                if (c == ')') paren -|= 1;
                if (paren == 0 and c == (if (is_enum) @as(u8, ',') else ';')) break;
                s.at += 1;
            }
            const last = @min(s.at, limit);
            s.at = @min(s.at + 1, limit);
            const member = std.mem.trimEnd(u8, text[first..last], " \t\r\n");
            const member_name = if (is_enum) member[0..identifier(member)] else if (std.mem.indexOf(u8, member, "(*")) |star| blk: {
                const rest = std.mem.trimStart(u8, member[star + 2 ..], " ");
                break :blk rest[0..identifier(rest)];
            } else lastName(if (std.mem.indexOfScalar(u8, member, '[')) |open| member[0..open] else member);
            if (member_name.len > 0) _ = try s.add(member_name, .field, index, first, first + member.len, first + member.len);
            s.comment = .{};
        }
        s.comment = .{};
    }

    /// Past the `}` that closes the `{` at `at`.
    fn skipBraces(s: *Scanner) void {
        var depth: usize = 0;
        while (s.at < s.source.len) {
            if (s.skipQuoted()) continue;
            const c = s.source[s.at];
            s.at += 1;
            if (c == '{') depth += 1;
            if (c == '}') {
                depth -= 1;
                if (depth == 0) return;
            }
        }
    }

    fn add(s: *Scanner, name: []const u8, kind: extract.Kind, parent: u32, start: usize, end: usize, sig_end: usize) !u32 {
        var decl: extract.Decl = .{
            .name = try s.arena.dupe(u8, name),
            .parent = parent,
            .kind = kind,
            .is_pub = true,
            .line = s.lines.lineOf(start),
            .end_line = s.lines.lineOf(end -| 1),
            .sig_start = @intCast(start),
            .sig_end = @intCast(std.mem.trimEnd(u8, s.source[0..sig_end], " \t\r\n").len),
        };
        if (s.comment.end != 0) {
            // The first line that says something.
            var it = std.mem.splitScalar(u8, s.source[s.comment.start..s.comment.end], '\n');
            while (it.next()) |line| {
                const text = std.mem.trim(u8, line, " \t\r/*!");
                if (text.len == 0) continue;
                decl.doc_start = @intCast(@intFromPtr(text.ptr) - @intFromPtr(s.source.ptr));
                decl.doc_end = @intCast(decl.doc_start + text.len);
                decl.doc_line = s.lines.lineOf(s.comment.start);
                break;
            }
        }
        const index: u32 = @intCast(s.decls.items.len);
        try s.decls.append(s.arena, decl);
        return index;
    }
};

fn identifier(text: []const u8) usize {
    var n: usize = 0;
    while (n < text.len and (std.ascii.isAlphanumeric(text[n]) or text[n] == '_')) n += 1;
    return n;
}

/// The identifier `text` ends with: what a `(` right after it calls.
fn identifierBefore(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, " \t\r\n");
    var start = trimmed.len;
    while (start > 0 and (std.ascii.isAlphanumeric(trimmed[start - 1]) or trimmed[start - 1] == '_')) start -= 1;
    return trimmed[start..];
}

/// The last name in a declaration that is not an attribute macro
/// (`typedef struct AImpl* A OBJECT_ATTRIBUTE;` declares `A`).
fn lastName(text: []const u8) []const u8 {
    var last: []const u8 = "";
    var i: usize = 0;
    while (i < text.len) {
        const len = identifier(text[i..]);
        if (len == 0) {
            i += 1;
            continue;
        }
        const word = text[i..][0..len];
        i += len;
        if (std.ascii.isDigit(word[0])) continue;
        const is_macro = for (word) |c| {
            if (std.ascii.isLower(c)) break false;
        } else word.len > 2 and std.mem.indexOfScalar(u8, word, '_') != null;
        if (!is_macro or last.len == 0) last = word;
    }
    return last;
}

fn lineStart(text: []const u8, at: usize) bool {
    var i = at;
    while (i > 0 and text[i - 1] != '\n') : (i -= 1) {
        if (text[i - 1] != ' ' and text[i - 1] != '\t') return false;
    }
    return true;
}

fn firstLineEnd(text: []const u8, start: usize, end: usize) usize {
    return @min(end, std.mem.indexOfScalarPos(u8, text, start, '\n') orelse end);
}

test "graph c: a header's fns, types, values and macros, each with its comment" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source =
        \\#ifndef THING_H
        \\#define THING_H
        \\#define THING_MAX 8
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
        \\/** A device. "{" is no brace. */
        \\typedef struct ThingDeviceImpl* ThingDevice THING_OBJECT_ATTRIBUTE;
        \\typedef void (*ThingProc)(void) THING_FUNCTION_ATTRIBUTE;
        \\
        \\/// A use.
        \\typedef enum ThingUsage {
        \\    ThingUsage_None = 0,
        \\    /** For vertices. */
        \\    ThingUsage_Vertex = 1 << 5,
        \\} ThingUsage;
        \\
        \\typedef struct ThingDesc {
        \\    /// Its size in bytes.
        \\    uint64_t size;
        \\    float color[4];
        \\    void (*callback)(int a, int b);
        \\} ThingDesc THING_STRUCTURE_ATTRIBUTE;
        \\
        \\// Not about what follows.
        \\
        \\THING_EXPORT ThingDevice thingCreateDevice(
        \\    ThingDesc const * descriptor);
        \\static inline float thingMin( float a, float b )
        \\{
        \\    return a < b ? a : b;
        \\}
        \\static int secret(void) { return 1; }
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\#endif
        \\
    ;
    const result = try outline(arena.allocator(), gpa, source);
    var text: std.ArrayList(u8) = .empty;
    for (result.decls) |decl| {
        if (decl.parent != none) try text.print(arena.allocator(), "  ", .{});
        try text.print(arena.allocator(), "{s} {d}-{d} {s}{s} [{s}]", .{ decl.kind.label(), decl.line, decl.end_line, decl.name, if (decl.is_pub) "" else " private", source[decl.doc_start..decl.doc_end] });
        try text.append(arena.allocator(), '\n');
    }
    try std.testing.expectEqualStrings(
        \\const 3-3 THING_MAX []
        \\type 9-9 ThingDevice [A device. "{" is no brace.]
        \\type 10-10 ThingProc []
        \\type 13-17 ThingUsage [A use.]
        \\  field 14-14 ThingUsage_None []
        \\  field 16-16 ThingUsage_Vertex [For vertices.]
        \\type 19-24 ThingDesc []
        \\  field 21-21 size [Its size in bytes.]
        \\  field 22-22 color []
        \\  field 23-23 callback []
        \\fn 28-29 thingCreateDevice []
        \\fn 30-33 thingMin []
        \\fn 34-34 secret private []
        \\
    , text.items);
    const create = result.decls[result.decls.len - 3];
    try std.testing.expectEqualStrings("THING_EXPORT ThingDevice thingCreateDevice(\n    ThingDesc const * descriptor);", source[create.sig_start..create.sig_end]);
}
