//! **A line or a page of text being typed** (docs/UI.md -> "Typing"): the letters,
//! the caret, what is chosen, and the way back to what was there before.
//!
//! Nothing here knows how wide a letter is: what goes by lines and by left and
//! right asks `field_shape.zig`, which does.
const std = @import("std");
const graphemes = @import("graphemes.zig");
const text_rules = @import("text_rules.zig");

/// The most one field holds.
pub const max_bytes: usize = 16 * 1024;
/// The steps back a field remembers, and the bytes they may take together.
const max_steps: usize = 256;
const max_step_bytes: usize = 128 * 1024;

/// Which letter the caret hangs on, where the two beside it are not neighbours on
/// the glass: at the end of a wrapped line, and where a right-to-left word meets a
/// Latin one.
pub const Lean = enum { before, after };

/// Between two letters: a byte of the text.
pub const Caret = struct { index: usize = 0, lean: Lean = .after };

/// What a field lets in.
pub const Rules = struct {
    /// Letters, as a person counts them; 0 is as many as a field holds.
    max_length: usize = 0,
    allow: []const u8 = "",
    is_multiline: bool = false,
};

/// Something half typed, which an input method (Japanese, Chinese, a dead key)
/// still changes: seen at the caret and part of nothing yet.
pub const Composition = struct {
    text: std.ArrayList(u8) = .empty,
    /// The part of it being chosen, in bytes.
    start: usize = 0,
    end: usize = 0,
};

/// One change: at `at`, `removed` made way for `added`.
const Step = struct {
    at: usize,
    removed: []u8,
    added: []u8,
    caret: Caret,
    anchor: usize,
    kind: Kind,

    const Kind = enum { typed, erased, other };

    fn bytes(self: *const Step) usize {
        return self.removed.len + self.added.len;
    }
};

pub const Edit = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    caret: Caret = .{},
    /// Where what is chosen began; at the caret, nothing is.
    anchor: usize = 0,
    /// Where along a line the caret wants to be when it goes from line to line.
    wanted: ?f32 = null,
    composition: Composition = .{},
    /// Moves with every change of the words, the caret or what is chosen.
    revision: u64 = 1,
    /// Moves when the words change, whoever changed them.
    changes: u64 = 1,
    steps: std.ArrayList(Step) = .empty,
    /// How many of `steps` are done; the ones past it can be done again.
    done: usize = 0,
    /// The next letter begins a step of its own.
    is_apart: bool = true,

    pub fn init(allocator: std.mem.Allocator) Edit {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Edit) void {
        self.forget(0);
        self.steps.deinit(self.allocator);
        self.composition.text.deinit(self.allocator);
        self.text.deinit(self.allocator);
        self.* = undefined;
    }

    /// All of it once more, the way back included. The caller's to `deinit`.
    pub fn copy(self: *const Edit) error{OutOfMemory}!Edit {
        var made = self.*;
        made.text = .empty;
        made.composition.text = .empty;
        made.steps = .empty;
        errdefer made.deinit();
        try made.text.appendSlice(self.allocator, self.text.items);
        try made.composition.text.appendSlice(self.allocator, self.composition.text.items);
        try made.steps.ensureTotalCapacityPrecise(self.allocator, self.steps.items.len);
        for (self.steps.items) |step| {
            var again = step;
            again.removed = try self.allocator.dupe(u8, step.removed);
            errdefer self.allocator.free(again.removed);
            again.added = try self.allocator.dupe(u8, step.added);
            made.steps.appendAssumeCapacity(again);
        }
        return made;
    }

    pub fn getText(self: *const Edit) []const u8 {
        return self.text.items;
    }

    /// What is chosen: from, and to one past it.
    pub fn chosen(self: *const Edit) [2]usize {
        return .{ @min(self.anchor, self.caret.index), @max(self.anchor, self.caret.index) };
    }

    pub fn hasChosen(self: *const Edit) bool {
        return self.anchor != self.caret.index;
    }

    pub fn chosenText(self: *const Edit) []const u8 {
        const range = self.chosen();
        return self.text.items[range[0]..range[1]];
    }

    // ─── From a script ───────────────────────────────────────────────────────

    /// These words instead of what is there, as a script says; the caret goes to
    /// their end, and there is no way back past it.
    pub fn setText(self: *Edit, text: []const u8, rules: Rules) error{OutOfMemory}!void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        try self.cleaned(&clean, text, "", 0, 0, rules, .written);
        if (std.mem.eql(u8, clean.items, self.text.items)) return;
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(self.allocator, clean.items);
        self.forget(0);
        self.done = 0;
        self.composition.text.clearRetainingCapacity();
        self.caret = .{ .index = self.text.items.len, .lean = .before };
        self.anchor = self.caret.index;
        self.changes +%= 1;
        self.moved();
    }

    // ─── Typing ──────────────────────────────────────────────────────────────

    /// Letters typed or pasted, in place of what is chosen. True when that changed
    /// the text: what a field does not allow, and what it has no room for, is not
    /// let in.
    pub fn insert(self: *Edit, text: []const u8, rules: Rules) error{OutOfMemory}!bool {
        const range = self.chosen();
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        try self.cleaned(&clean, text, self.text.items[0..range[0]], self.text.items.len - (range[1] - range[0]), self.lettersWithout(range, rules), rules, .typed);
        self.composition.text.clearRetainingCapacity();
        if (clean.items.len == 0) {
            self.revision +%= 1;
            return false;
        }
        const is_typed = graphemes.count(clean.items) == 1 and clean.items[0] != '\n';
        try self.change(range, clean.items, if (is_typed) .typed else .other);
        return true;
    }

    fn lettersWithout(self: *const Edit, range: [2]usize, rules: Rules) usize {
        if (rules.max_length == 0) return 0;
        return graphemes.count(self.text.items[0..range[0]]) + graphemes.count(self.text.items[range[1]..]);
    }

    /// The most bytes one letter holds with everything that is put on it. The longest of any
    /// language and the largest family of an emoji are shorter; a tower of accents is not.
    const max_letter_bytes: usize = 64;
    /// U+200D as it is written: what stands after it belongs to the letter before.
    const joiner = [3]u8{ 0xE2, 0x80, 0x8D };

    /// `text` as this field takes it after `before`: text at all, on one line where there
    /// is one, what is allowed, as long as there is room.
    fn cleaned(
        self: *Edit,
        out: *std.ArrayList(u8),
        text: []const u8,
        before: []const u8,
        bytes_there: usize,
        letters_there: usize,
        rules: Rules,
        by: enum { typed, written },
    ) error{OutOfMemory}!void {
        var index: usize = 0;
        const last = graphemes.previous(before, before.len);
        // What a mark goes on, and how much of that letter there is.
        var under: u21 = if (before.len != 0) graphemes.decode(before, last).letter else 0;
        var letter_bytes: usize = before.len - last;
        // What comes after a joiner is still the same one: a family of emoji.
        var is_joined = std.mem.endsWith(u8, before, &joiner);
        while (index < text.len) {
            const found = graphemes.decode(text, index);
            const start = index;
            index += found.length;
            var letter: []const u8 = text[start..index];
            switch (found.letter) {
                '\r' => {
                    if (index < text.len and text[index] == '\n') continue;
                    letter = if (rules.is_multiline) "\n" else " ";
                },
                '\n' => if (!rules.is_multiline) {
                    letter = " ";
                },
                '\t' => letter = " ",
                0xFFFD => if (found.length == 1) continue,
                // Codes that are no letters, and the ones that turn the writing.
                0...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F...0x9F, 0x2028...0x202E, 0x2066...0x2069, 0xFEFF => continue,
                else => {},
            }
            const is_mark = graphemes.isMark(found.letter);
            // A joiner with nothing to join, the rest of an emoji that was cut apart: no one
            // sees it, and it would take the room of a letter.
            if (is_mark and (under == 0 or under == '\n') and !graphemes.isDrawn(found.letter)) continue;
            if (by == .typed and letter[0] != '\n' and !text_rules.allows(rules.allow, graphemes.decode(letter, 0).letter)) {
                // An accent goes with a letter that is allowed, and is nothing to put on a digit.
                if (!is_mark) under = 0;
                if (!is_mark or !isLetter(under)) continue;
            }
            if (is_mark or is_joined or found.letter == 0x200D) {
                if (letter_bytes + letter.len > max_letter_bytes) continue;
                letter_bytes += letter.len;
            } else {
                under = graphemes.decode(letter, 0).letter;
                letter_bytes = letter.len;
            }
            is_joined = found.letter == 0x200D;
            if (bytes_there + out.items.len + letter.len > max_bytes) break;
            try out.appendSlice(self.allocator, letter);
        }
        if (rules.max_length == 0 or out.items.len == 0) return;
        // What comes in may go on with the letter before it, an accent or one more of a
        // family of emoji: they are counted as they stand there, that letter with them.
        const there = before[last..];
        try out.insertSlice(self.allocator, 0, there);
        const room = (rules.max_length +| @intFromBool(there.len != 0)) -| letters_there;
        const kept = graphemes.beginning(out.items, room).len -| there.len;
        out.replaceRangeAssumeCapacity(0, there.len, "");
        out.items.len = kept;
    }

    /// Whether accents go on it: no digit, sign or space of every keyboard.
    fn isLetter(under: u21) bool {
        return if (under < 0x80) std.ascii.isAlphabetic(@intCast(under)) else true;
    }

    pub const Reach = enum { letter, word, line };
    pub const Side = enum { back, forward };

    /// Backspace, and Delete: what is chosen, else a letter, a word or the rest of
    /// the line. `line` is where the line the caret is on begins and ends.
    pub fn erase(self: *Edit, way: Side, reach: Reach, line: [2]usize) error{OutOfMemory}!bool {
        var range = self.chosen();
        const text = self.text.items;
        if (range[0] == range[1]) switch (way) {
            .back => range[0] = switch (reach) {
                .letter => previousCharacter(text, range[0]),
                .word => graphemes.previousWord(text, range[0]),
                .line => @min(line[0], range[0]),
            },
            .forward => range[1] = switch (reach) {
                .letter => graphemes.next(text, range[1]),
                .word => graphemes.nextWord(text, range[1]),
                .line => @max(line[1], range[1]),
            },
        };
        if (range[0] == range[1]) return false;
        try self.change(range, "", if (self.hasChosen()) .other else .erased);
        return true;
    }

    /// The one way the text changes.
    fn change(self: *Edit, range: [2]usize, added: []const u8, kind: Step.Kind) error{OutOfMemory}!void {
        try self.text.ensureUnusedCapacity(self.allocator, added.len);
        if (self.joins(range, added, kind)) |step| {
            // One word typed is one step back.
            if (kind == .typed) {
                const whole = try self.allocator.alloc(u8, step.added.len + added.len);
                @memcpy(whole[0..step.added.len], step.added);
                @memcpy(whole[step.added.len..], added);
                self.allocator.free(step.added);
                step.added = whole;
            } else {
                const gone = self.text.items[range[0]..range[1]];
                const whole = try self.allocator.alloc(u8, step.removed.len + gone.len);
                const is_back = range[1] == step.at;
                @memcpy(whole[if (is_back) gone.len else 0..][0..step.removed.len], step.removed);
                @memcpy(whole[if (is_back) 0 else step.removed.len..][0..gone.len], gone);
                self.allocator.free(step.removed);
                step.removed = whole;
                step.at = range[0];
            }
        } else {
            const removed = try self.allocator.dupe(u8, self.text.items[range[0]..range[1]]);
            errdefer self.allocator.free(removed);
            const kept = try self.allocator.dupe(u8, added);
            errdefer self.allocator.free(kept);
            try self.steps.ensureUnusedCapacity(self.allocator, 1);
            self.forget(self.done);
            self.steps.appendAssumeCapacity(.{ .at = range[0], .removed = removed, .added = kept, .caret = self.caret, .anchor = self.anchor, .kind = kind });
            self.done = self.steps.items.len;
            self.trim();
        }
        self.text.replaceRangeAssumeCapacity(range[0], range[1] - range[0], added);
        self.is_apart = false;
        self.standAt(range[0] + added.len);
    }

    /// After a change the caret is at `index`, or behind the letter that what came in or
    /// what went away has joined there: never inside one, where Delete would leave a part.
    fn standAt(self: *Edit, index: usize) void {
        const place = graphemes.boundaryAt(self.text.items, index);
        self.caret = .{ .index = place, .lean = self.leanAt(place) };
        self.anchor = place;
        self.changes +%= 1;
        self.moved();
    }

    /// At a line's start there is nothing before the caret to hang on.
    fn leanAt(self: *const Edit, index: usize) Lean {
        return if (index == 0 or self.text.items[index - 1] == '\n') .after else .before;
    }

    /// The last step, when this one goes on with it: the same word typed, or the
    /// same stretch erased.
    fn joins(self: *Edit, range: [2]usize, added: []const u8, kind: Step.Kind) ?*Step {
        if (self.is_apart or kind == .other or self.done == 0 or self.done != self.steps.items.len) return null;
        const last = &self.steps.items[self.done - 1];
        if (last.kind != kind) return null;
        switch (kind) {
            .typed => {
                if (range[0] != range[1] or range[0] != last.at + last.added.len) return null;
                const was_space = last.added.len != 0 and last.added[last.added.len - 1] == ' ';
                return if (was_space and added[0] != ' ') null else last;
            },
            .erased => return if (range[1] == last.at or range[0] == last.at) last else null,
            .other => unreachable,
        }
    }

    /// Drop every step from `from` on.
    fn forget(self: *Edit, from: usize) void {
        for (self.steps.items[from..]) |step| {
            self.allocator.free(step.removed);
            self.allocator.free(step.added);
        }
        self.steps.items.len = from;
    }

    /// Only so much is remembered: the oldest goes first.
    fn trim(self: *Edit) void {
        var bytes: usize = 0;
        for (self.steps.items) |*step| bytes += step.bytes();
        var gone: usize = 0;
        while (gone + 1 < self.steps.items.len and (self.steps.items.len - gone > max_steps or bytes > max_step_bytes)) : (gone += 1) {
            const step = &self.steps.items[gone];
            bytes -= step.bytes();
            self.allocator.free(step.removed);
            self.allocator.free(step.added);
        }
        self.steps.replaceRangeAssumeCapacity(0, gone, &.{});
        self.done -= gone;
    }

    // ─── Back and again ──────────────────────────────────────────────────────

    pub fn undo(self: *Edit) error{OutOfMemory}!bool {
        if (self.done == 0) return false;
        const step = &self.steps.items[self.done - 1];
        try self.text.replaceRange(self.allocator, step.at, step.added.len, step.removed);
        self.done -= 1;
        self.caret = step.caret;
        self.anchor = step.anchor;
        self.changes +%= 1;
        self.moved();
        return true;
    }

    pub fn redo(self: *Edit) error{OutOfMemory}!bool {
        if (self.done == self.steps.items.len) return false;
        const step = &self.steps.items[self.done];
        try self.text.replaceRange(self.allocator, step.at, step.removed.len, step.added);
        self.done += 1;
        self.standAt(step.at + step.added.len);
        return true;
    }

    // ─── The caret ───────────────────────────────────────────────────────────

    /// The caret goes to `caret`, or to the end of the letter that place is inside of;
    /// `keeps` leaves where what is chosen began.
    pub fn moveTo(self: *Edit, caret: Caret, keeps: bool) void {
        const index = graphemes.boundaryAt(self.text.items, caret.index);
        const is_there = self.caret.index == index and self.caret.lean == caret.lean and (keeps or self.anchor == index);
        self.is_apart = true;
        self.wanted = null;
        if (is_there) return;
        self.caret = .{ .index = index, .lean = caret.lean };
        if (!keeps) self.anchor = index;
        self.revision +%= 1;
    }

    /// Choose from `from` to `to`, with the caret at `to`.
    pub fn choose(self: *Edit, from: usize, to: usize) void {
        self.moveTo(.{ .index = to, .lean = .before }, true);
        const anchor = graphemes.boundaryAt(self.text.items, from);
        if (self.anchor == anchor) return;
        self.anchor = anchor;
        self.revision +%= 1;
    }

    pub fn chooseAll(self: *Edit) void {
        self.choose(0, self.text.items.len);
    }

    fn moved(self: *Edit) void {
        self.wanted = null;
        self.revision +%= 1;
    }

    // ─── Half typed ──────────────────────────────────────────────────────────

    /// What an input method has so far, and which part of it is being chosen
    /// (`start` and `length` in characters, as every system says it). Empty is the
    /// end of it.
    pub fn compose(self: *Edit, text: []const u8, start: usize, length: usize) error{OutOfMemory}!void {
        const held = &self.composition;
        if (text.len == 0 and held.text.items.len == 0) return;
        held.text.clearRetainingCapacity();
        if (std.unicode.utf8ValidateSlice(text) and text.len <= max_bytes) try held.text.appendSlice(self.allocator, text);
        held.start = characters(held.text.items, 0, start);
        held.end = characters(held.text.items, held.start, length);
        self.revision +%= 1;
    }

    pub fn isComposing(self: *const Edit) bool {
        return self.composition.text.items.len != 0;
    }
};

/// Backspace takes the mark off a letter before it takes the letter: in the
/// scripts that are typed that way a person mends the last sign, not the whole.
/// A picture made of several goes whole.
fn previousCharacter(text: []const u8, index: usize) usize {
    if (index == 0) return 0;
    const whole = graphemes.previous(text, index);
    var last = index - 1;
    while (last > whole and text[last] & 0xC0 == 0x80) last -= 1;
    const mark = graphemes.decode(text, last).letter;
    // The marks of Hebrew, Arabic and the Indic scripts are signs of their own.
    const is_sign = mark >= 0x591 and mark <= 0xE4E and graphemes.isMark(mark);
    return if (is_sign) last else whole;
}

/// The byte `count` characters after `from`.
fn characters(text: []const u8, from: usize, count: usize) usize {
    var index = from;
    var left = count;
    while (left > 0 and index < text.len) : (left -= 1) index += graphemes.decode(text, index).length;
    return @min(index, text.len);
}

test {
    _ = @import("edit_tests.zig");
}
