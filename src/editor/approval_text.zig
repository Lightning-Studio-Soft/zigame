//! **The words of an approval: everything the agent asked for, with nothing
//! that can hide**. Run 7
//! (2026-12-06): the card cut a command to 96 characters, so what followed the
//! cut, a newline or some padding ran unseen.
//!
//! - `visible` writes any text so a person sees all of it: a newline is "↵" and
//!   a new line, a tab "⇥", a long run of spaces "… 300 spaces …", many blank
//!   lines "… 40 blank lines …", and every character that draws nothing, draws
//!   something else, or that the card's font has no shape for is its code
//!   (`<U+202E>`).
//! - `request` writes a tool call's whole input: the command, path or address
//!   first, then every other field by its name.
//! - `wrap` and `row` lay that out in rows of a monospaced font.
//!
//! Pure: no window, no session.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// A run of spaces and tabs longer than this is written as its count.
pub const max_spaces = 32;
/// More blank lines in a row than this are written as their count.
pub const max_blank_lines = 3;
/// A field's value this long, or with a newline, goes under its name.
const inline_max_len = 100;

// ─── One text, with nothing hidden ───────────────────────────────────────

pub const Breaks = enum {
    /// A newline is "↵" and starts a new line.
    lines,
    /// A newline is " ↵ ": for a title or a row of one line.
    one_line,
};

pub fn visible(arena: Allocator, text: []const u8, breaks: Breaks) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeVisible(&out.writer, text, breaks) catch return error.OutOfMemory;
    return out.written();
}

pub fn writeVisible(writer: *std.Io.Writer, text: []const u8, breaks: Breaks) std.Io.Writer.Error!void {
    const line_break = switch (breaks) {
        .lines => "\u{21b5}\n",
        .one_line => " \u{21b5} ",
    };
    var index: usize = 0;
    // The word (a run with no blank in it) `index` is in, and whether it has
    // an ASCII letter: a Cyrillic letter beside one is a look-alike.
    var word_end: usize = 0;
    var word_has_ascii = false;
    var at_line_start = true;
    while (index < text.len) {
        const rest = text[index..];
        if (at_line_start) {
            at_line_start = false;
            const blank = blankLines(rest);
            if (blank.count > max_blank_lines) {
                try writer.print("\u{2026} {d} blank lines \u{2026}{s}", .{ blank.count, if (breaks == .lines) "\n" else " " });
                index += blank.len;
                continue;
            }
        }
        const newline = newlineLength(rest);
        if (newline > 0) {
            try writer.writeAll(line_break);
            index += newline;
            at_line_start = true;
            continue;
        }
        if (isBlank(rest[0])) {
            const run = rest[0 .. std.mem.findNonePos(u8, rest, 0, " \t") orelse rest.len];
            if (run.len > max_spaces) {
                const what = if (std.mem.findScalar(u8, run, '\t') == null) "spaces" else if (std.mem.findScalar(u8, run, ' ') == null) "tabs" else "spaces and tabs";
                try writer.print("\u{2026} {d} {s} \u{2026}", .{ run.len, what });
            } else for (run) |byte| try writer.writeAll(if (byte == ' ') " " else "\u{21e5} ");
            index += run.len;
            continue;
        }
        if (index >= word_end) {
            word_end = std.mem.findAnyPos(u8, text, index, " \t\r\n") orelse text.len;
            word_has_ascii = for (text[index..word_end]) |byte| {
                if (std.ascii.isAlphabetic(byte)) break true;
            } else false;
        }
        // 0 for a byte that starts no character.
        const length: usize = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
        const codepoint: ?u21 = if (length == 0 or length > rest.len) null else std.unicode.utf8Decode(rest[0..length]) catch null;
        const point = codepoint orelse {
            try writer.print("<0x{X:0>2}>", .{rest[0]});
            index += 1;
            continue;
        };
        if (isShown(point) and !(isCyrillic(point) and word_has_ascii) and !isOurMark(point, rest[length..])) {
            try writer.writeAll(rest[0..length]);
        } else {
            try writer.print("<U+{X:0>4}>", .{point});
        }
        index += length;
    }
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// The bytes of the newline `text` starts with, 0 for none. A carriage return
/// on its own is not one (a terminal writes over the line): it shows as a code.
fn newlineLength(text: []const u8) usize {
    if (std.mem.startsWith(u8, text, "\n")) return 1;
    if (std.mem.startsWith(u8, text, "\r\n")) return 2;
    return 0;
}

/// The blank lines `text` starts with (spaces and tabs alone count as blank).
fn blankLines(text: []const u8) struct { count: usize, len: usize } {
    var count: usize = 0;
    var len: usize = 0;
    while (true) {
        const at = std.mem.findNonePos(u8, text, len, " \t") orelse break;
        const newline = newlineLength(text[at..]);
        if (newline == 0) break;
        len = at + newline;
        count += 1;
    }
    return .{ .count = count, .len = len };
}

/// Whether the card's monospaced font (Geist Mono) draws `point` as one plain
/// shape of one column: never a control, a joiner, a direction mark, a wide
/// space or a mark that sits on its neighbour.
fn isShown(point: u21) bool {
    return switch (point) {
        0x20...0x7e => true,
        0xa1...0xac, 0xae...0x113, 0x116...0x12b, 0x12e...0x131, 0x134...0x137, 0x139...0x13e => true,
        0x141...0x148, 0x14a...0x14d, 0x150...0x17e, 0x1a0...0x1a1, 0x1af...0x1b0, 0x218...0x21b => true,
        0x400...0x45f, 0x1ea0...0x1ef9 => true,
        0x2013...0x2014, 0x2018...0x201a, 0x201c...0x201e, 0x2020...0x2022, 0x2026, 0x20ac, 0x2122 => true,
        0x2190...0x2199, 0x21b5, 0x21e5, 0x2500...0x259f => true,
        else => false,
    };
}

fn isCyrillic(point: u21) bool {
    return point >= 0x400 and point <= 0x45f;
}

/// Whether the text itself has one of the marks this file writes: shown as its
/// code, so "↵" and "… 300 spaces …" are only ever ours.
fn isOurMark(point: u21, after: []const u8) bool {
    return switch (point) {
        0x21b5, 0x21e5 => true,
        0x2026 => after.len > 1 and after[0] == ' ' and std.ascii.isDigit(after[1]),
        else => false,
    };
}

// ─── A whole request ─────────────────────────────────────────────────────

/// What a person looks for first, so it needs no name of its own.
const lead_keys = [_][]const u8{ "command", "file_path", "notebook_path", "path", "url" };

/// **Everything a tool call was asked with**, from the input the CLI sent.
/// `skip` names a field the card's title already shows whole ("" for none).
pub fn request(arena: Allocator, input_json: []const u8, skip: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var writer: RequestWriter = .{ .arena = arena, .out = &out };
    writer.root(input_json, skip) catch return error.OutOfMemory;
    return out.written();
}

const RequestWriter = struct {
    arena: Allocator,
    out: *std.Io.Writer.Allocating,

    const Error = std.Io.Writer.Error || Allocator.Error;

    fn root(self: *RequestWriter, input_json: []const u8, skip: []const u8) Error!void {
        // JSON that does not parse (a field named twice included) is shown as it came.
        const value = std.json.parseFromSliceLeaky(Value, self.arena, input_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.lines(input_json),
        };
        switch (value) {
            .object => |object| try self.fields(object, skip, 0),
            .string => |text| try self.lines(text),
            .null => {},
            else => try self.json(value),
        }
    }

    /// The lead, then the short fields, then the long ones, each under its name.
    fn fields(self: *RequestWriter, object: std.json.ObjectMap, skip: []const u8, depth: u8) Error!void {
        const lead = leadOf(object, skip);
        if (lead.len > 0) try self.lines(object.get(lead).?.string);
        for ([_]bool{ true, false }) |short| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.mem.eql(u8, key, lead) and lead.len > 0) continue;
                if (std.mem.eql(u8, key, skip) and skip.len > 0 and depth == 0) continue;
                const value = entry.value_ptr.*;
                const text = try self.inlineText(value);
                if ((text != null) != short) continue;
                if (text) |one| {
                    try self.newLine();
                    try writeVisible(&self.out.writer, fieldName(key), .one_line);
                    try self.out.writer.writeAll(": ");
                    try writeVisible(&self.out.writer, one, .one_line);
                } else try self.block(key, value, depth);
            }
        }
    }

    fn block(self: *RequestWriter, key: []const u8, value: Value, depth: u8) Error!void {
        if (value == .array and depth < 2 and allObjects(value.array.items)) {
            for (value.array.items, 1..) |item, number| {
                try self.heading(key, number, value.array.items.len);
                try self.fields(item.object, "", depth + 1);
            }
            return;
        }
        try self.heading(key, 0, 0);
        switch (value) {
            .string => |text| try self.lines(text),
            else => try self.json(value),
        }
    }

    fn heading(self: *RequestWriter, key: []const u8, number: usize, count: usize) Error!void {
        try self.newLine();
        try self.out.writer.writeAll("\u{2014} ");
        try writeVisible(&self.out.writer, fieldName(key), .one_line);
        if (count > 0) try self.out.writer.print(" {d} of {d}", .{ number, count });
        try self.out.writer.writeAll(" \u{2014}");
    }

    /// A value's own text. A last newline keeps its "↵" and starts no line.
    fn lines(self: *RequestWriter, text: []const u8) Error!void {
        try self.newLine();
        try writeVisible(&self.out.writer, text, .lines);
        const written = self.out.written();
        if (std.mem.endsWith(u8, written, "\n")) self.out.shrinkRetainingCapacity(written.len - 1);
    }

    /// Indented JSON. Its line breaks are ours; a text's own are `\n` in it.
    fn json(self: *RequestWriter, value: Value) Error!void {
        const text = try std.json.Stringify.valueAlloc(self.arena, value, .{ .whitespace = .indent_2 });
        var each = std.mem.splitScalar(u8, text, '\n');
        while (each.next()) |line| {
            try self.newLine();
            try writeVisible(&self.out.writer, line, .one_line);
        }
    }

    fn newLine(self: *RequestWriter) Error!void {
        if (self.out.written().len > 0) try self.out.writer.writeByte('\n');
    }

    /// `value` beside its name on one line, or null for one that goes under it.
    fn inlineText(self: *RequestWriter, value: Value) Error!?[]const u8 {
        const text: []const u8 = switch (value) {
            .string => |string| if (string.len == 0) "(empty)" else string,
            .array => |array| if (allObjects(array.items)) return null else try self.nameList(array.items) orelse try self.compact(value),
            else => try self.compact(value),
        };
        if (text.len > inline_max_len or std.mem.findScalar(u8, text, '\n') != null) return null;
        return text;
    }

    fn compact(self: *RequestWriter, value: Value) Error![]const u8 {
        return std.json.Stringify.valueAlloc(self.arena, value, .{});
    }

    /// A list of plain words as "a, b"; null for anything a comma would blur.
    fn nameList(self: *RequestWriter, items: []const Value) Error!?[]const u8 {
        if (items.len == 0) return null;
        var names: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (item != .string or item.string.len == 0) return null;
            if (std.mem.findAny(u8, item.string, " ,\t\r\n\"") != null) return null;
            try names.append(self.arena, item.string);
        }
        return try std.mem.join(self.arena, ", ", names.items);
    }
};

fn allObjects(items: []const Value) bool {
    for (items) |item| if (item != .object) return false;
    return items.len > 0;
}

/// The field that needs no name: the command, path or address, or the only one.
fn leadOf(object: std.json.ObjectMap, skip: []const u8) []const u8 {
    for (lead_keys) |key| {
        if (object.get(key)) |value| if (value == .string and value.string.len > 0) return key;
    }
    var only: []const u8 = "";
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, skip)) continue;
        if (only.len > 0) return "";
        only = entry.key_ptr.*;
        if (entry.value_ptr.* != .string or entry.value_ptr.string.len == 0) return "";
    }
    return only;
}

/// An edit's two texts in plain words; any other field by its own name.
fn fieldName(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "old_string")) return "before";
    if (std.mem.eql(u8, key, "new_string")) return "after";
    return key;
}

// ─── Rows ────────────────────────────────────────────────────────────────

/// The byte each row of `text` starts at, `columns` characters wide: broken at
/// a newline, else after the last space of the row's second half, else where
/// the row is full. `starts` is emptied first and keeps its memory.
pub fn wrap(allocator: Allocator, starts: *std.ArrayList(u32), text: []const u8, columns: u32) Allocator.Error!void {
    const width = @max(1, columns);
    starts.clearRetainingCapacity();
    if (text.len == 0) return;
    try starts.append(allocator, 0);
    var row_start: usize = 0;
    var column: u32 = 0;
    var after_space: ?usize = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\n') {
            index += 1;
            if (index < text.len) try starts.append(allocator, @intCast(index));
            row_start = index;
            column = 0;
            after_space = null;
            continue;
        }
        if (column == width) {
            const at = if (after_space) |space| if ((space - row_start) * 2 >= width) space else index else index;
            try starts.append(allocator, @intCast(at));
            row_start = at;
            column = @intCast(characters(text[at..index]));
            after_space = null;
            if (column == width) continue;
        }
        index = @min(text.len, index + (std.unicode.utf8ByteSequenceLength(text[index]) catch 1));
        column += 1;
        if (text[index - 1] == ' ') after_space = index;
    }
}

/// Row `index` of `text`, without the newline that ends it.
pub fn row(text: []const u8, starts: []const u32, index: usize) []const u8 {
    const end = if (index + 1 < starts.len) starts[index + 1] else text.len;
    const whole = text[starts[index]..end];
    return if (std.mem.endsWith(u8, whole, "\n")) whole[0 .. whole.len - 1] else whole;
}

/// How many characters `text` has (a byte that starts none counts as one).
pub fn characters(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

// ─── Tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

fn expectVisible(expected: []const u8, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try visible(arena_state.allocator(), text, .lines));
}

fn expectRequest(expected: []const u8, input_json: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try request(arena_state.allocator(), input_json, ""));
}

test "approval text: a plain command is itself" {
    try expectVisible("mkdir -p fox && echo \"caf\u{e9} \u{2014} \u{434}\u{430}\"", "mkdir -p fox && echo \"caf\u{e9} \u{2014} \u{434}\u{430}\"");
    try expectRequest("mkdir fox", "{\"command\":\"mkdir fox\"}");
}

test "approval text: newlines, tabs, padding and blank lines are written out" {
    try expectVisible("a\u{21b5}\n\u{21e5} b", "a\r\n\tb");
    var padded: [320]u8 = @splat(' ');
    padded[0] = 'a';
    padded[301] = 'b';
    try expectVisible("a\u{2026} 300 spaces \u{2026}b", padded[0..302]);
    try expectVisible("a\u{21b5}\n\u{2026} 5 blank lines \u{2026}\nb", "a\n\n  \n\n\t\n\nb");
    try expectVisible("a\u{21b5}\n\u{21b5}\n\u{21b5}\nb", "a\n\n\nb");
}

test "approval text: what would hide, reorder or pass for something else is its code" {
    try expectVisible("a<U+202E>b<U+200B>c<U+0007>d<U+000D>e<U+00A0>f<U+00AD>g<U+2028>h<U+FEFF>", "a\u{202e}b\u{200b}c\x07d\re\u{a0}f\u{ad}g\u{2028}h\u{feff}");
    // A Cyrillic look-alike in an English word; a Russian word is itself.
    try expectVisible("<U+0441>url \u{441}\u{43c}", "\u{441}url \u{441}\u{43c}");
    // A shape the font does not have, and bytes that are no text.
    try expectVisible("<U+6F22><U+1F600><0xFF><0xE2>", "\u{6f22}\u{1f600}\xff\xe2");
    // Our own marks, written by the agent.
    try expectVisible("a<U+21B5>b <U+2026> 300 spaces \u{2026} and \u{2026}", "a\u{21b5}b \u{2026} 300 spaces \u{2026} and \u{2026}");
}

test "approval text: a request is every field, the one that matters first" {
    try expectRequest("fox.txt\nreplace_all: true\n\u{2014} before \u{2014}\na\u{21b5}\nb\n\u{2014} after \u{2014}\nc\u{21b5}", "{\"old_string\":\"a\\nb\",\"new_string\":\"c\\n\",\"replace_all\":true,\"file_path\":\"fox.txt\"}");
    try expectRequest("make\nsandbox: false", "{\"sandbox\":false,\"command\":\"make\"}");
    try expectRequest("names: a, b\ncount: 3", "{\"names\":[\"a\",\"b\"],\"count\":3}");
    try expectRequest("to: [\"a b\",\"c\"]\nempty: (empty)", "{\"to\":[\"a b\",\"c\"],\"empty\":\"\"}");
    try expectRequest("x.txt\n\u{2014} edits 1 of 2 \u{2014}\nbefore: a\nafter: b\n\u{2014} edits 2 of 2 \u{2014}\nbefore: c\nafter: d", "{\"file_path\":\"x.txt\",\"edits\":[{\"old_string\":\"a\",\"new_string\":\"b\"},{\"old_string\":\"c\",\"new_string\":\"d\"}]}");
    // Not an object, not JSON, and a field named twice: as it came.
    try expectRequest("hello", "\"hello\"");
    try expectRequest("[\n  1\n]", "[1]");
    try expectRequest("{oops", "{oops");
    try expectRequest("{\"a\":\"1\",\"a\":\"2\"}", "{\"a\":\"1\",\"a\":\"2\"}");
    try expectRequest("", "{}");
}

test "approval text: rows break at a newline, after a space or where they are full, and lose nothing" {
    var starts: std.ArrayList(u32) = .empty;
    defer starts.deinit(testing.allocator);
    const text = "ls -la assets\u{21b5}\nabcdefghijklmnop q";
    try wrap(testing.allocator, &starts, text, 10);
    const expected = [_][]const u8{ "ls -la ", "assets\u{21b5}", "abcdefghij", "klmnop q" };
    try testing.expectEqual(expected.len, starts.items.len);
    for (expected, 0..) |line, index| try testing.expectEqualStrings(line, row(text, starts.items, index));
    try wrap(testing.allocator, &starts, "", 10);
    try testing.expectEqual(@as(usize, 0), starts.items.len);
}
