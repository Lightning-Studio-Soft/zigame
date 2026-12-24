//! **Where the text of a field stands** (docs/UI.md -> "Typing"): its lines, the
//! caret between two letters, what is chosen, and which place is under a point.
//!
//! In pixels from the left and top of the text, whatever it is scrolled by. The
//! layout draws from it and the keys and the pointer go by it, so the caret is
//! where the next letter will be, in a wrapped line and in one that goes both ways.
const std = @import("std");
const bidi = @import("bidi.zig");
const edit_mod = @import("edit.zig");
const font_metrics = @import("font_metrics.zig");
const text_lines = @import("text_lines.zig");

const Caret = edit_mod.Caret;
const Error = error{OutOfMemory};

/// How a field's text is drawn.
pub const Look = struct {
    metrics: font_metrics.Metrics,
    size: f32,
    /// The box it is in, and whether its lines break to fit it.
    width: f32,
    wraps: bool = false,
    /// Shown for every letter (a password).
    mask: []const u8 = "",
    /// 0 is left, 1 is right; null is where the writing begins.
    align_x: ?f32 = null,
    /// How wide the caret is: there is room for it behind the last letter.
    caret: f32 = 1,
};

/// One line, as bytes of the text.
pub const Line = struct {
    start: usize,
    /// One past its last letter: the spaces it ends in are its own, its `\n` is not.
    stop: usize,
    /// Where the next line begins.
    next: usize,
    /// Without the spaces it ends in, which hang past an edge.
    words: f32 = 0,
};

/// One line with its letters in their places.
pub const Drawn = struct {
    line: bidi.Line,
    /// Where its first letter from the left is.
    left: f32,

    /// The edge the caret hangs on: a letter, and which side of it. Null on a line
    /// with nothing in it.
    fn hang(self: *const Drawn, caret: Caret) ?struct { letter: usize, at_end: bool } {
        var other: ?usize = null;
        for (self.line.letters, 0..) |letter, place| {
            const is_after = letter.start == caret.index;
            const is_before = letter.end == caret.index;
            if (!is_after and !is_before) continue;
            if (is_after == (caret.lean == .after)) return .{ .letter = place, .at_end = is_before };
            other = place;
        }
        const place = other orelse return null;
        return .{ .letter = place, .at_end = self.line.letters[place].end == caret.index };
    }

    /// How many letters are to the left of the caret.
    fn slot(self: *const Drawn, caret: Caret) usize {
        const hung = self.hang(caret) orelse return 0;
        const is_right = hung.at_end != self.line.letters[hung.letter].goesLeft();
        return hung.letter + @intFromBool(is_right);
    }

    fn xOf(self: *const Drawn, caret: Caret) f32 {
        const place = self.slot(caret);
        const letters = self.line.letters;
        if (letters.len == 0) return self.left;
        return self.left + if (place < letters.len) letters[place].x else letters[place - 1].x + letters[place - 1].w;
    }
};

pub const Way = enum { left, right };
pub const Place = struct { line: usize, x: f32 };
/// A stretch of one line.
pub const Stretch = struct { line: usize, x: f32, w: f32 };

pub const Shape = struct {
    text: []const u8,
    look: Look,
    lines: []const Line,
    levels: bidi.Levels,
    /// How wide the whole is: as its box, or more.
    width: f32,
    line_height: f32,

    pub fn of(arena: std.mem.Allocator, text: []const u8, look: Look) Error!Shape {
        var self = Shape{
            .text = text,
            .look = look,
            .lines = &.{},
            .levels = try bidi.levelsOf(arena, text, .by_first_letter),
            .width = look.width,
            .line_height = look.metrics.lineHeight(look.size),
        };
        var lines: std.ArrayList(Line) = .empty;
        if (look.mask.len != 0) {
            try lines.append(arena, .{ .start = 0, .stop = text.len, .next = text.len });
        } else {
            var found: std.ArrayList(text_lines.Line) = .empty;
            try text_lines.wrap(arena, look.metrics, text, look.size, if (look.wraps) look.width else std.math.inf(f32), &found);
            try lines.ensureTotalCapacity(arena, found.items.len + 1);
            for (found.items) |line| {
                const has_end = line.next > line.start and text[line.next - 1] == '\n';
                lines.appendAssumeCapacity(.{ .start = line.start, .stop = line.next - @intFromBool(has_end), .next = line.next, .words = line.width });
            }
            // After the last new line there is a line, with nothing on it yet.
            if (text.len == 0 or text[text.len - 1] == '\n') lines.appendAssumeCapacity(.{ .start = text.len, .stop = text.len, .next = text.len });
        }
        self.lines = lines.items;
        if (!look.wraps) for (lines.items) |*line| {
            const whole = try bidi.lineOf(arena, text, line.start, line.stop, self.levels, self.painted());
            if (look.mask.len != 0) line.words = whole.width;
            self.width = @max(self.width, whole.width + look.caret);
        };
        return self;
    }

    pub fn height(self: *const Shape) f32 {
        return self.line_height * @as(f32, @floatFromInt(self.lines.len));
    }

    fn painted(self: *const Shape) bidi.Look {
        return .{ .metrics = self.look.metrics, .size = self.look.size, .mask = self.look.mask };
    }

    /// Line `number` with its letters in their places.
    pub fn drawn(self: *const Shape, arena: std.mem.Allocator, number: usize) Error!Drawn {
        const line = &self.lines[number];
        const found = try bidi.lineOf(arena, self.text, line.start, line.stop, self.levels, self.painted());
        const goes_left = found.goes_left or (line.start == line.stop and self.beginsLeftward(number));
        const where = self.look.align_x orelse @as(f32, if (goes_left) 1 else 0);
        const spaces = found.width - line.words;
        var left = where * (self.width - line.words - self.look.caret);
        if (goes_left) left -= spaces;
        // On its one line the whole of it is in the field, spaces and all.
        if (!self.look.wraps) left = @min(left, @max(self.width - self.look.caret - found.width, 0));
        return .{ .line = found, .left = @round(left) };
    }

    /// A line with nothing on it goes as the one before it does.
    fn beginsLeftward(self: *const Shape, number: usize) bool {
        if (self.levels.of.len == 0 or number == 0) return false;
        const before = self.lines[number - 1];
        return bidi.beginsLeftward(self.text[before.start..before.stop]);
    }

    /// The line the caret is on: where one is broken, the end of the first and the
    /// start of the next are the same place in the text.
    pub fn lineAt(self: *const Shape, caret: Caret) usize {
        var low: usize = 0;
        var high: usize = self.lines.len;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (self.lines[middle].start <= caret.index) low = middle else high = middle;
        }
        if (caret.lean == .before and low > 0 and self.lines[low].start == caret.index and self.lines[low - 1].stop == caret.index) return low - 1;
        return low;
    }

    pub fn place(self: *const Shape, arena: std.mem.Allocator, caret: Caret) Error!Place {
        const number = self.lineAt(caret);
        const line = try self.drawn(arena, number);
        return .{ .line = number, .x = std.math.clamp(line.xOf(caret), 0, @max(self.width - self.look.caret, 0)) };
    }

    /// The place between two letters nearest to a point.
    pub fn nearest(self: *const Shape, arena: std.mem.Allocator, x: f32, y: f32) Error!Caret {
        const last: f32 = @floatFromInt(self.lines.len - 1);
        const number: usize = @intFromFloat(std.math.clamp(@floor(y / self.line_height), 0, last));
        return self.nearestOn(arena, number, x);
    }

    fn nearestOn(self: *const Shape, arena: std.mem.Allocator, number: usize, x: f32) Error!Caret {
        const line = try self.drawn(arena, number);
        const letters = line.line.letters;
        for (letters) |letter| {
            if (x - line.left >= letter.x + letter.w / 2) continue;
            return if (letter.goesLeft()) .{ .index = letter.end, .lean = .before } else .{ .index = letter.start };
        }
        if (letters.len == 0) return .{ .index = self.lines[number].start };
        const letter = letters[letters.len - 1];
        return if (letter.goesLeft()) .{ .index = letter.start } else .{ .index = letter.end, .lean = .before };
    }

    /// One letter to the left or to the right on the glass, and at a line's edge to
    /// the line the reading goes on with.
    pub fn beside(self: *const Shape, arena: std.mem.Allocator, caret: Caret, way: Way) Error!Caret {
        const number = self.lineAt(caret);
        const line = try self.drawn(arena, number);
        const letters = line.line.letters;
        const at = line.slot(caret);
        if (way == .right and at < letters.len) {
            const letter = letters[at];
            return if (letter.goesLeft()) .{ .index = letter.start } else .{ .index = letter.end, .lean = .before };
        }
        if (way == .left and at > 0) {
            const letter = letters[at - 1];
            return if (letter.goesLeft()) .{ .index = letter.end, .lean = .before } else .{ .index = letter.start };
        }
        if ((way == .right) != line.line.goes_left) {
            return if (number + 1 < self.lines.len) .{ .index = self.lines[number + 1].start } else caret;
        }
        return if (number > 0) .{ .index = self.lines[number - 1].stop, .lean = .before } else caret;
    }

    /// `by` lines down (or up), as near to `x` as it goes; past the first line is
    /// the start of the text, past the last its end.
    pub fn beyond(self: *const Shape, arena: std.mem.Allocator, caret: Caret, by: isize, x: f32) Error!Caret {
        const number = @as(isize, @intCast(self.lineAt(caret))) + by;
        if (number < 0) return .{};
        if (number >= self.lines.len) return .{ .index = self.text.len, .lean = .before };
        return self.nearestOn(arena, @intCast(number), x);
    }

    /// The two ends of the line the caret is on.
    pub fn ends(self: *const Shape, caret: Caret) [2]usize {
        const line = &self.lines[self.lineAt(caret)];
        return .{ line.start, line.stop };
    }

    /// Whether the writing under the caret goes to the left: Ctrl and an arrow go
    /// by words the way the arrow points.
    pub fn goesLeft(self: *const Shape, caret: Caret) bool {
        const levels = self.levels.of;
        if (levels.len == 0) return false;
        const index = if (caret.lean == .before and caret.index > 0) caret.index - 1 else caret.index;
        return levels[@min(index, levels.len - 1)] & 1 == 1;
    }

    /// The boxes behind `text[from..to]` on line `number`, appended to `out`. A new
    /// line that is chosen shows as a space.
    pub fn stretches(self: *const Shape, arena: std.mem.Allocator, number: usize, from: usize, to: usize, out: *std.ArrayList(Stretch)) Error!void {
        const line = &self.lines[number];
        if (from >= to or to <= line.start or from > line.stop) return;
        const found = try self.drawn(arena, number);
        const first = out.items.len;
        for (found.line.letters) |letter| {
            if (letter.start < from or letter.end > to) continue;
            const x = found.left + letter.x;
            if (out.items.len > first) {
                const last = &out.items[out.items.len - 1];
                if (@abs(last.x + last.w - x) < 0.01) {
                    last.w = x + letter.w - last.x;
                    continue;
                }
            }
            try out.append(arena, .{ .line = number, .x = x, .w = letter.w });
        }
        if (from > line.stop or to <= line.stop or line.next == line.stop) return;
        const wide = self.look.metrics.width(" ", self.look.size);
        const end = if (found.line.goes_left) found.left - wide else found.left + found.line.width;
        try out.append(arena, .{ .line = number, .x = end, .w = wide });
    }
};

/// What a field shows while an input method is at work: the text with what is half
/// typed in it.
pub const Shown = struct {
    text: []const u8,
    caret: Caret,
    chosen: [2]usize,
    /// What is half typed.
    composed: [2]usize = .{ 0, 0 },

    pub fn of(arena: std.mem.Allocator, edit: *const edit_mod.Edit) Error!Shown {
        const text = edit.getText();
        if (!edit.isComposing()) return .{ .text = text, .caret = edit.caret, .chosen = edit.chosen() };
        const range = edit.chosen();
        const half = &edit.composition;
        const whole = try std.mem.concat(arena, u8, &.{ text[0..range[0]], half.text.items, text[range[1]..] });
        return .{
            .text = whole,
            .caret = .{ .index = range[0] + half.end, .lean = if (range[0] + half.end == 0) .after else .before },
            // The part of it being chosen, where the system says one.
            .chosen = .{ range[0] + half.start, range[0] + half.end },
            .composed = .{ range[0], range[0] + half.text.items.len },
        };
    }
};

test {
    _ = @import("field_shape_tests.zig");
}
