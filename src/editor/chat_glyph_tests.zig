//! **The chat says nothing its fonts cannot draw.** A character none of the
//! design system's faces has is drawn as an empty box: an opened lane row had
//! one before every tool line of its log (`▸`, 2026-12-12). This walks every
//! string literal in `src/` (the chat's own words come from all over it: the
//! ops' answers, the lanes' hooks, the sheets) and asks each face's own
//! character map for it; what a TOOL says goes through `drawable_text.zig`.

const std = @import("std");
const ds = @import("dvui_ds");
const drawable_text = @import("drawable_text.zig");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A face's character map: the TrueType `cmap` table's Unicode subtable,
/// format 4 (the Basic Multilingual Plane) or 12 (all of Unicode).
const Faces = struct {
    fn word(bytes: []const u8, at: usize) u16 {
        return std.mem.readInt(u16, bytes[at..][0..2], .big);
    }

    fn long(bytes: []const u8, at: usize) u32 {
        return std.mem.readInt(u32, bytes[at..][0..4], .big);
    }

    fn has(face: []const u8, point: u21) bool {
        const tables = word(face, 4);
        const cmap: []const u8 = for (0..tables) |index| {
            const record = 12 + index * 16;
            if (std.mem.eql(u8, face[record..][0..4], "cmap")) break face[long(face, record + 8)..];
        } else unreachable;
        for (0..word(cmap, 2)) |index| {
            const subtable = cmap[long(cmap, 4 + index * 8 + 4)..];
            if (switch (word(subtable, 0)) {
                4 => inSegments(subtable, point),
                12 => inGroups(subtable, point),
                else => false,
            }) return true;
        }
        return false;
    }

    fn inSegments(subtable: []const u8, point: u21) bool {
        const twice = word(subtable, 6);
        const ends = 14;
        const starts = ends + twice + 2;
        const deltas = starts + twice;
        const offsets = deltas + twice;
        var at: usize = 0;
        while (at < twice) : (at += 2) {
            if (point > word(subtable, ends + at)) continue;
            const start = word(subtable, starts + at);
            if (point < start) return false;
            const offset = word(subtable, offsets + at);
            if (offset == 0) return @as(u16, @truncate(point)) +% word(subtable, deltas + at) != 0;
            return word(subtable, offsets + at + offset + 2 * (point - start)) != 0;
        }
        return false;
    }

    fn inGroups(subtable: []const u8, point: u21) bool {
        for (0..long(subtable, 12)) |index| {
            const group = 16 + index * 12;
            if (point >= long(subtable, group) and point <= long(subtable, group + 4)) return true;
        }
        return false;
    }

    /// Whether every face the design system embeds has `point`: a string may
    /// be drawn in any of them (the card's name in the mono, its answer in it
    /// too, a label in the other).
    fn allHave(point: u21) bool {
        if (point < 0x20) return point == '\n' or point == '\r' or point == '\t' or point == 0x1b;
        for (ds.tokens.embeddedFonts()) |source| if (!has(source.bytes, point)) return false;
        return true;
    }
};

test "a face's character map is read right: Latin, an arrow and a triangle are in the faces, a tick and an emoji are not" {
    for ([_]u21{ 'a', '~', 0xe9, '…', '—', '·', '→', '▶', '×' }) |point| try expect(Faces.allHave(point));
    for ([_]u21{ '▸', '✓', '⌗', 0x1f600 }) |point| try expect(!Faces.allHave(point));
}

/// Where words a person never sees in a pane live: fuzz inputs, and the
/// browser page's, which draws with the browser's own fonts.
const not_drawn = [_][]const u8{ "fuzz", "web" };

/// Letters of a game and no words of zigame's: the pad keyboard's of every language, which has
/// no key for a letter the game's font lacks, and what languages call themselves.
/// `zigame screen check` names the letters a game shows and its font has none of.
const letters_of_a_game = [_][]const u8{ "ui" ++ std.fs.path.sep_str ++ "keyboard.zig", "ui" ++ std.fs.path.sep_str ++ "languages.zig" };

/// Stands in a line where a picture is drawn (`ui/rich.zig`): no letter of any font.
const picture_mark = 0xFFFC;

/// Every literal of `source` outside its `test` blocks with a character a
/// face lacks, reported. How many there were.
fn missingIn(path: []const u8, source: [:0]const u8) !usize {
    var missing: usize = 0;
    var tokens = std.zig.Tokenizer.init(source);
    var depth: usize = 0;
    // The depth a `test` block was opened at: nothing in it is drawn.
    var test_depth: ?usize = null;
    var test_next = false;
    while (true) {
        const token = tokens.next();
        const spelled = source[token.loc.start..token.loc.end];
        switch (token.tag) {
            .eof => return missing,
            .keyword_test => test_next = true,
            .l_brace => {
                if (test_next and test_depth == null) test_depth = depth;
                test_next = false;
                depth += 1;
            },
            .r_brace => {
                depth -|= 1;
                if (test_depth == depth) test_depth = null;
            },
            .string_literal, .multiline_string_literal_line => {
                if (test_next or test_depth != null) continue;
                const words = if (token.tag == .string_literal)
                    std.zig.string_literal.parseAlloc(allocator, spelled) catch continue
                else
                    try allocator.dupe(u8, spelled[2..]);
                defer allocator.free(words);
                const view = std.unicode.Utf8View.init(words) catch continue;
                var points = view.iterator();
                while (points.nextCodepoint()) |point| {
                    if (point < 0x80 or point == picture_mark or Faces.allHave(point)) continue;
                    missing += 1;
                    const line = std.mem.count(u8, source[0..token.loc.start], "\n") + 1;
                    std.debug.print("src/{s}:{d}: U+{X:0>4} is missing from a bundled face: it draws as an empty box\n", .{ path, line, point });
                }
            },
            else => {},
        }
    }
}

test "every character zigame's own words use is a glyph the bundled fonts have" {
    var dir = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var scanned: usize = 0;
    var missing: usize = 0;
    next: while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        for (not_drawn) |folder| if (std.mem.startsWith(u8, entry.path, folder) and std.fs.path.isSep(entry.path[folder.len])) continue :next;
        for (letters_of_a_game) |file| if (std.mem.eql(u8, entry.path, file)) continue :next;
        const source = try entry.dir.readFileAllocOptions(io, entry.basename, allocator, .limited(4 * 1024 * 1024), .of(u8), 0);
        defer allocator.free(source);
        scanned += 1;
        missing += try missingIn(entry.path, source);
    }
    // A green run that read nothing is not a green run.
    try expect(scanned > 300);
    try expectEqual(@as(usize, 0), missing);
}

test "what a tool says is drawn without an empty glyph box: tabs become spaces, carriage returns and colour codes go" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try drawable_text.append(allocator, &out, "1\tfn main\r\n\x1b[1;32mok\x1b[0m\t\x07done \x1b]0;title\x07— é\x1b");
    try expectEqualStrings("1  fn main\nok  done — é", out.items);
}
