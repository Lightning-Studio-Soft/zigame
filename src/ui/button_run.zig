//! **A picture of a button inside a line of words** (docs/CONTROLS.md →
//! "Button prompts"): how `{action:jump}` in any text becomes the key or the
//! button this player presses, drawn between the letters.
//!
//! The line stays text. A picture in it is a few characters: one of Unicode's
//! private range that says its shape, one for the sign on it if it has one,
//! the letters printed on it, and an end. So it goes wherever a line goes, a
//! widget's text, a label, a script's string, a frame sent to the browser, and
//! only the painters know more of it (`button_picture.zig` has the drawing).
//! Whoever reads the line as words, the dump and the reader for people who do
//! not see, gets `[Space]` from `plain`.
//!
//! A line without one costs a look for one byte.
const std = @import("std");
const button_picture = @import("button_picture.zig");
const action_map = @import("../runtime/action_map.zig");
const action_shape = @import("../runtime/action_shape.zig");
const button_names = @import("../runtime/button_names.zig");
const player_options = @import("../runtime/player_options.zig");
const letters = @import("../util/letters.zig");

const Binding = action_map.Binding;
const Family = button_names.Family;
const Look = button_names.Look;
const Mark = button_names.Mark;
const Shape = button_names.Shape;
const Words = player_options.Words;

/// The private characters: U+E0A0 + a `Shape`, U+E0C0 + a `Mark`, U+E0BF ends
/// a picture. All of them are three bytes that begin with 0xEE.
const first_shape: u21 = 0xE0A0;
const last_char: u21 = 0xE0BF;
const first_mark: u21 = 0xE0C0;
const lead_byte: u8 = 0xEE;
const char_len = 3;

/// The most bytes one picture takes.
pub const max_len = 3 * char_len + max_legend;
/// The longest legend kept.
pub const max_legend = 24;

/// A picture as a painter needs it.
pub const Picture = struct {
    shape: Shape,
    /// The sign on it, if it has one.
    mark: Mark = .none,
    /// The letters on it, if it has some; a part of the line it was read from.
    legend: []const u8 = "",

    /// How wide it is in letters' heights, a byte of its legend being `advance`
    /// wide.
    pub fn width(self: *const Picture, advance: f32) f32 {
        return button_picture.of(self.shape, self.mark).advance(@as(f32, @floatFromInt(self.legend.len)) * advance);
    }
};

/// A piece of a line.
pub const Run = union(enum) {
    words: []const u8,
    picture: Picture,
};

/// Whether `line` has a picture in it.
pub fn has(line: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, from, lead_byte)) |at| : (from = at + 1) {
        if (read(line[at..]) != null) return true;
    }
    return false;
}

/// A picture and how many bytes of the line it is.
pub const Read = struct { picture: Picture, len: usize };

/// The picture `line` begins with, if it begins with one.
pub fn first(line: []const u8) ?Read {
    if (line.len == 0 or line[0] != lead_byte) return null;
    return read(line);
}

/// The picture `line` begins with. Null for anything else, so a private
/// character that is none of ours (an icon in a project's own font) stays one.
fn read(line: []const u8) ?Read {
    const shape = std.enums.fromInt(Shape, (charAt(line, 0) orelse return null) -% first_shape) orelse return null;
    const mark = markAt(line, char_len) orelse Mark.none;
    const from: usize = if (mark == .none) char_len else 2 * char_len;
    const end = std.mem.indexOfPos(u8, line, from, &encoded(last_char)) orelse return null;
    // Letters are letters: no second picture in one, and no more than fit.
    if (end - from > max_legend or std.mem.indexOfScalar(u8, line[from..end], lead_byte) != null) return null;
    if (isBare(shape, mark, line[from..end])) return null;
    return .{ .picture = .{ .shape = shape, .mark = mark, .legend = line[from..end] }, .len = end + char_len };
}

/// Whether there is nothing on a button to know it by. A mouse with none of
/// its buttons lit is one that is moved, a stick with no letter the one on the
/// glass.
fn isBare(shape: Shape, mark: Mark, legend: []const u8) bool {
    return mark == .none and legend.len == 0 and shape != .mouse and shape != .stick;
}

fn markAt(line: []const u8, at: usize) ?Mark {
    const mark = std.enums.fromInt(Mark, (charAt(line, at) orelse return null) -% first_mark) orelse return null;
    return if (mark == .none) null else mark;
}

/// The private character at byte `at`, or null.
fn charAt(line: []const u8, at: usize) ?u21 {
    if (line.len < at + char_len or line[at] != lead_byte) return null;
    return std.unicode.utf8Decode3(line[at..][0..char_len].*) catch null;
}

fn encoded(char: u21) [char_len]u8 {
    var bytes: [char_len]u8 = undefined;
    _ = std.unicode.utf8Encode(char, &bytes) catch unreachable;
    return bytes;
}

/// **Where the character after byte `at` begins**: past the whole picture
/// when one begins there, so nothing ever breaks a line inside one.
pub fn next(line: []const u8, at: usize) usize {
    if (line[at] == lead_byte) {
        if (read(line[at..])) |found| return at + found.len;
    }
    return @min(line.len, at + (std.unicode.utf8ByteSequenceLength(line[at]) catch 1));
}

/// The pieces of a line, in order.
pub const Iterator = struct {
    line: []const u8,
    at: usize = 0,

    pub fn next(self: *Iterator) ?Run {
        if (self.at >= self.line.len) return null;
        const from = self.at;
        while (std.mem.indexOfScalarPos(u8, self.line, self.at, lead_byte)) |found| {
            const picture = read(self.line[found..]) orelse {
                self.at = found + 1;
                continue;
            };
            if (found > from) {
                self.at = found;
                return .{ .words = self.line[from..found] };
            }
            self.at = found + picture.len;
            return .{ .picture = picture.picture };
        }
        self.at = self.line.len;
        return .{ .words = self.line[from..] };
    }
};

pub fn iterate(line: []const u8) Iterator {
    return .{ .line = line };
}

// ─── Writing them ──────────────────────────────────────────────────────────

/// A `Look` as a picture, into `writer`.
pub fn write(writer: *std.Io.Writer, look: Look) std.Io.Writer.Error!void {
    if (isBare(look.shape, look.mark, look.legend)) return;
    try writer.writeAll(&encoded(first_shape + @as(u21, @backingInt(look.shape))));
    if (look.mark != .none) try writer.writeAll(&encoded(first_mark + @as(u21, @backingInt(look.mark))));
    try writer.writeAll(letters.whole(look.legend, max_legend));
    try writer.writeAll(&encoded(last_char));
}

/// **What a player presses for `binding`**, as pictures: one, or for a chord
/// one for each with a `+` between them. A stick whose tap does something else
/// says that it is held.
pub fn writeBinding(writer: *std.Io.Writer, binding: *const Binding, family: Family, words: Words) std.Io.Writer.Error!void {
    if (binding.isChord()) {
        for (0..binding.cut_count) |index| {
            try write(writer, button_names.lookOf(binding.held(index), false, family, words));
            try writer.writeAll(" + ");
        }
    }
    if (action_shape.heldStick(binding.main()) != null) try writer.print("{s} ", .{words.say("buttons.hold", "hold")});
    try write(writer, button_names.lookOfBinding(binding, family, words));
}

/// How wide a line is in letters' heights, a byte of its words being `advance`
/// wide: for whoever has no font (`layout.syntheticMeasure`).
pub fn width(line: []const u8, advance: f32) f32 {
    var sum: f32 = 0;
    var runs = iterate(line);
    while (runs.next()) |run| {
        sum += switch (run) {
            .words => |text| @as(f32, @floatFromInt(text.len)) * advance,
            .picture => |picture| picture.width(advance),
        };
    }
    return sum;
}

/// **The line as words**: `Press [Space] to jump`. For the dump, a log and the
/// voice that reads menus. Signs have their names (`[Cross]`).
pub fn plain(line: []const u8, words: Words, buffer: []u8) []const u8 {
    if (!has(line)) return line;
    var writer: std.Io.Writer = .fixed(buffer);
    var runs = iterate(line);
    while (runs.next()) |run| {
        switch (run) {
            .words => |text| writer.writeAll(text) catch break,
            .picture => |picture| writer.print("[{s}]", .{button_names.wordOf(picture.shape, picture.mark, picture.legend, words)}) catch break,
        }
    }
    return writer.buffered();
}

test {
    _ = @import("button_run_tests.zig");
}
