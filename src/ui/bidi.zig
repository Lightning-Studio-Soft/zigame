//! **Text written from right to left** (docs/UI.md -> "Text"): Hebrew, Arabic and
//! their like, alone or among words that go the other way.
//!
//! A text is kept in the order it is read. What is drawn is one line at a time in
//! the order it stands on the glass, from left to right, which is all a painter
//! knows: letters turned round where the writing turns, brackets turned with them,
//! and Arabic's letters in the form they take beside their neighbours.
//!
//! Unicode's rules (UAX 9) without the codes that nest one direction in another:
//! those are read as nothing. Arabic's forms are the characters Unicode has for
//! them, which most Arabic fonts hold; a font that lacks one shows the letter alone.
const std = @import("std");
const font_metrics = @import("font_metrics.zig");
const graphemes = @import("graphemes.zig");
const ranges = @import("unicode_ranges.zig");
const button_run = @import("button_run.zig");

const Written = ranges.Written;

/// Which way a paragraph begins.
pub const Base = enum { by_first_letter, left_to_right, right_to_left };

/// One letter of a line.
pub const Letter = struct {
    /// Where it is in the text.
    start: u32,
    end: u32,
    /// Where what is drawn of it is in the line's own bytes. Nothing for the second
    /// of two that are drawn as one.
    from: u32 = 0,
    to: u32 = 0,
    /// How deep the writing is turned: odd goes to the left.
    level: u8 = 0,
    /// From the line's left, in pixels.
    x: f32 = 0,
    w: f32 = 0,

    pub fn goesLeft(self: Letter) bool {
        return self.level & 1 == 1;
    }
};

/// Whether any of `text` is written from right to left. Most text is not, and is
/// told so by a look at its bytes.
pub fn isNeeded(text: []const u8) bool {
    var index: usize = 0;
    while (index < text.len) {
        // Hebrew begins at U+0590: two bytes from D6 on, or more.
        if (text[index] < 0xD6) {
            index += 1;
            continue;
        }
        const found = graphemes.decode(text, index);
        switch (found.letter) {
            0x590...0x8FF, 0x200F, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10800...0x10FFF, 0x1E800...0x1EFFF => return true,
            else => index += found.length,
        }
    }
    return false;
}

fn writtenAs(letter: u21) Written {
    if (letter < 0x80 and std.ascii.isAlphabetic(@intCast(letter))) return .left;
    if (graphemes.isMark(letter)) return .mark;
    // The codes that nest directions.
    if ((letter >= 0x202A and letter <= 0x202E) or (letter >= 0x2066 and letter <= 0x2069)) return .nothing;
    var low: usize = 0;
    var high: usize = ranges.written.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const range = ranges.written[middle];
        if (letter < range[0]) high = middle else if (letter > range[1]) low = middle + 1 else return range[2];
    }
    return .left;
}

/// The character at `index` and the way it goes. A button drawn between the letters is
/// one of them, whatever stands on it, and goes the way of those round it.
fn signAt(text: []const u8, index: usize) struct { letter: u21, length: usize, written: Written } {
    if (button_run.first(text[index..])) |button| return .{ .letter = 0xFFFC, .length = button.len, .written = .neutral };
    const found = graphemes.decode(text, index);
    return .{ .letter = found.letter, .length = found.length, .written = writtenAs(found.letter) };
}

/// Whether a paragraph beginning in `text` goes to the left, by its first letter
/// that goes either way.
pub fn beginsLeftward(text: []const u8) bool {
    var index: usize = 0;
    while (index < text.len) {
        const found = signAt(text, index);
        switch (found.written) {
            .left => return false,
            .right, .arabic => return true,
            .paragraph => return false,
            else => index += found.length,
        }
    }
    return false;
}

// ─── Levels ──────────────────────────────────────────────────────────────────

/// One character on its way to a level.
const Sign = struct { letter: u21, start: u32, written: Written, level: u8 = 0 };

/// **How deep a text's letters are turned.** None: they all go to the right.
pub const Levels = struct {
    /// For each byte: even goes to the right, odd to the left. The bytes of one
    /// character say the same.
    of: []const u8 = &.{},
    base: Base = .left_to_right,

    /// The same for the paragraph `text` is.
    fn outer(self: Levels, text: []const u8) u8 {
        return switch (self.base) {
            .by_first_letter => @intFromBool(beginsLeftward(text)),
            .left_to_right => 0,
            .right_to_left => 1,
        };
    }
};

/// Judge `text`. Paragraphs end at a new line, and each is judged alone.
pub fn levelsOf(arena: std.mem.Allocator, text: []const u8, base: Base) error{OutOfMemory}!Levels {
    if (base != .right_to_left and !isNeeded(text)) return .{};
    const levels = try arena.alloc(u8, text.len);
    const out = Levels{ .of = levels, .base = base };
    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |line| line + 1 else text.len;
        try levelParagraph(arena, text[start..end], out.outer(text[start..end]), levels[start..end]);
        start = end;
    }
    return out;
}

fn levelParagraph(arena: std.mem.Allocator, text: []const u8, turned: u8, levels: []u8) error{OutOfMemory}!void {
    if (turned == 0 and !isNeeded(text)) return @memset(levels, 0);
    const signs = try arena.alloc(Sign, text.len);
    var count: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (count += 1) {
        const found = signAt(text, index);
        signs[count] = .{ .letter = found.letter, .start = @intCast(index), .written = found.written };
        index += found.length;
    }
    const line = signs[0..count];
    const outer: Written = if (turned == 1) .right else .left;
    judgeWeak(line, outer);
    try judgeBrackets(arena, line, outer);
    judgeNeutral(line, outer);
    for (line, 0..) |*sign, place| {
        sign.level = turned + @as(u8, switch (sign.written) {
            .right => if (turned == 0) 1 else 0,
            .arabic_digit, .digit => if (turned == 0) 2 else 1,
            .left => if (turned == 0) 0 else 1,
            else => 0,
        });
        const end = if (place + 1 < line.len) line[place + 1].start else text.len;
        @memset(levels[sign.start..end], sign.level);
    }
}

/// Numbers and the signs in them (W1 to W7).
fn judgeWeak(line: []Sign, outer: Written) void {
    var strong = outer;
    var before = outer;
    for (line) |*sign| {
        if (sign.written == .mark) sign.written = before;
        switch (sign.written) {
            .left, .right, .arabic => strong = sign.written,
            .digit => if (strong == .arabic) {
                sign.written = .arabic_digit;
            },
            else => {},
        }
        if (sign.written != .nothing) before = sign.written;
    }
    for (line) |*sign| {
        if (sign.written == .arabic) sign.written = .right;
    }
    // One separator between two numbers of a kind is part of them.
    for (line, 0..) |*sign, place| {
        if (sign.written != .sign and sign.written != .separator) continue;
        const left = if (place == 0) outer else line[place - 1].written;
        const right = if (place + 1 == line.len) outer else line[place + 1].written;
        if (left != right) continue;
        if (left == .digit or (left == .arabic_digit and sign.written == .separator)) sign.written = left;
    }
    // Currency, percent and their like go with the number they touch.
    var place: usize = 0;
    while (place < line.len) {
        if (line[place].written != .unit) {
            place += 1;
            continue;
        }
        var end = place;
        while (end < line.len and (line[end].written == .unit or line[end].written == .nothing)) end += 1;
        const touches = (place > 0 and line[place - 1].written == .digit) or (end < line.len and line[end].written == .digit);
        for (line[place..end]) |*sign| sign.written = if (touches) .digit else .neutral;
        place = end;
    }
    strong = outer;
    for (line) |*sign| switch (sign.written) {
        .sign, .separator => sign.written = .neutral,
        .left, .right => strong = sign.written,
        .digit => if (strong == .left) {
            sign.written = .left;
        },
        else => {},
    };
}

/// What a sign says of the direction round it, once numbers are judged.
fn wayOf(written: Written) ?Written {
    return switch (written) {
        .left => .left,
        .right, .digit, .arabic_digit => .right,
        else => null,
    };
}

/// A pair of brackets goes the way of what is in it (N0).
fn judgeBrackets(arena: std.mem.Allocator, line: []Sign, outer: Written) error{OutOfMemory}!void {
    const Pair = struct { open: usize, close: usize };
    var pairs: std.ArrayList(Pair) = .empty;
    var open: [63]struct { closing: u21, place: usize } = undefined;
    var depth: usize = 0;
    for (line, 0..) |*sign, place| {
        if (sign.written != .neutral) continue;
        for (ranges.brackets) |bracket| {
            if (sign.letter == bracket[0]) {
                if (depth == open.len) return;
                open[depth] = .{ .closing = @intCast(bracket[1]), .place = place };
                depth += 1;
                break;
            }
            if (sign.letter != bracket[1]) continue;
            var at = depth;
            while (at > 0) {
                at -= 1;
                if (open[at].closing != sign.letter) continue;
                try pairs.append(arena, .{ .open = open[at].place, .close = place });
                depth = at;
                break;
            }
            break;
        }
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn before(_: void, left: Pair, right: Pair) bool {
            return left.open < right.open;
        }
    }.before);
    for (pairs.items) |pair| {
        var other = false;
        const same = for (line[pair.open + 1 .. pair.close]) |*sign| {
            const way = wayOf(sign.written) orelse continue;
            if (way == outer) break true;
            other = true;
        } else false;
        if (!same and !other) continue;
        const way = if (same) outer else blk: {
            var place = pair.open;
            while (place > 0) {
                place -= 1;
                if (wayOf(line[place].written)) |found| break :blk found;
            }
            break :blk outer;
        };
        line[pair.open].written = way;
        line[pair.close].written = way;
    }
}

/// Spaces and signs between two that go one way go with them, others with the
/// paragraph (N1, N2).
fn judgeNeutral(line: []Sign, outer: Written) void {
    var before = outer;
    var place: usize = 0;
    while (place < line.len) {
        if (wayOf(line[place].written)) |way| {
            before = way;
            place += 1;
            continue;
        }
        var end = place;
        while (end < line.len and wayOf(line[end].written) == null) end += 1;
        const after = if (end < line.len) wayOf(line[end].written).? else outer;
        for (line[place..end]) |*sign| sign.written = if (before == after) before else outer;
        place = end;
    }
}

// ─── A line as it is drawn ───────────────────────────────────────────────────

/// One line ready to be drawn.
pub const Line = struct {
    /// Its letters as they stand, from left to right.
    letters: []Letter = &.{},
    /// What a painter is given: characters from left to right.
    drawn: []const u8 = "",
    width: f32 = 0,
    /// The writing begins at the right.
    goes_left: bool = false,
};

/// How a line's letters are shown and measured.
pub const Look = struct {
    metrics: font_metrics.Metrics,
    size: f32,
    /// Shown for every letter instead of itself (a password's dots).
    mask: []const u8 = "",
};

/// **`text[start..end]` as it is drawn.** `levels` is `levelsOf` the whole text.
pub fn lineOf(arena: std.mem.Allocator, text: []const u8, start: usize, end: usize, levels: Levels, look: Look) error{OutOfMemory}!Line {
    return drawnOf(arena, text, start, end, levels, look, true);
}

/// **All of `text` as it stands**, for whoever only draws it: each of its lines from left
/// to right. One that needs nothing of it comes back as it is.
pub fn standing(arena: std.mem.Allocator, text: []const u8, look: Look) error{OutOfMemory}![]const u8 {
    if (!isNeeded(text)) return text;
    const levels = try levelsOf(arena, text, .by_first_letter);
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        try out.appendSlice(arena, (try lineOf(arena, text, start, end, levels, look)).drawn);
        if (end == text.len) return out.items;
        try out.append(arena, '\n');
        start = end + 1;
    }
}

/// A stretch of a line whose letters all go one way: what stands beside it is laid out
/// by whoever asks (`stretchesOf`).
pub fn stretchOf(arena: std.mem.Allocator, text: []const u8, stretch: Stretch, levels: Levels, look: Look) error{OutOfMemory}!Line {
    return drawnOf(arena, text, stretch.start, stretch.end, levels, look, false);
}

/// A part of a line, and how deep the writing in it is turned.
pub const Stretch = struct {
    start: u32,
    end: u32,
    level: u8 = 0,
};

/// Put the stretches of a line, given in reading order, in the order they stand.
pub fn turnStretches(comptime T: type, line: []T) void {
    turn(T, line);
}

/// Where the letters from `start` on stop going the way the first one goes.
pub fn sameWay(levels: Levels, start: usize, end: usize) usize {
    if (levels.of.len == 0) return end;
    var index = start;
    while (index < end and levels.of[index] == levels.of[start]) index += 1;
    return index;
}

fn drawnOf(arena: std.mem.Allocator, text: []const u8, start: usize, end: usize, levels: Levels, look: Look, is_line: bool) error{OutOfMemory}!Line {
    var letters: std.ArrayList(Letter) = .empty;
    try letters.ensureTotalCapacity(arena, end - start);
    var index = start;
    while (index < end) {
        const after = @min(graphemes.next(text, index), end);
        letters.appendAssumeCapacity(.{ .start = @intCast(index), .end = @intCast(after), .level = if (levels.of.len == 0) 0 else levels.of[index] });
        index = after;
    }
    const line = letters.items;
    const goes_left = levels.of.len != 0 and levels.outer(paragraphAt(text, start)) == 1;
    var out = Line{ .letters = line, .goes_left = goes_left };
    if (levels.of.len != 0) {
        // Spaces at a line's end stand where the paragraph's writing ends.
        var last = line.len;
        while (is_line and last > 0 and isBlank(text[line[last - 1].start..line[last - 1].end])) {
            last -= 1;
            line[last].level = @intFromBool(goes_left);
        }
        turn(Letter, line);
    }
    var drawn: std.ArrayList(u8) = .empty;
    try drawn.ensureTotalCapacity(arena, (end - start) + 4);
    var pen = font_metrics.Pen{ .metrics = look.metrics, .size = look.size };
    var place: usize = 0;
    while (place < line.len) : (place += 1) {
        const letter = &line[place];
        letter.from = @intCast(drawn.items.len);
        try writeLetter(arena, &drawn, text, start, end, letter.*, look);
        letter.to = @intCast(drawn.items.len);
        letter.x = pen.x;
        var at: usize = letter.from;
        while (at < drawn.items.len) at += pen.step(drawn.items[at..]);
        letter.w = pen.x - letter.x;
        // Two drawn as one share its room, so that a caret can stand between them.
        if (letter.from == letter.to and place + 1 < line.len and look.mask.len == 0) {
            const whole = &line[place + 1];
            whole.from = @intCast(drawn.items.len);
            try writeLetter(arena, &drawn, text, start, end, whole.*, look);
            whole.to = @intCast(drawn.items.len);
            at = whole.from;
            while (at < drawn.items.len) at += pen.step(drawn.items[at..]);
            letter.w = (pen.x - letter.x) / 2;
            whole.x = letter.x + letter.w;
            whole.w = letter.w;
            place += 1;
        }
    }
    out.drawn = drawn.items;
    out.width = pen.x;
    return out;
}

/// The paragraph `index` is in.
fn paragraphAt(text: []const u8, index: usize) []const u8 {
    const from = if (std.mem.lastIndexOfScalar(u8, text[0..index], '\n')) |line| line + 1 else 0;
    return text[from .. std.mem.indexOfScalarPos(u8, text, index, '\n') orelse text.len];
}

fn isBlank(letter: []const u8) bool {
    return letter.len == 1 and (letter[0] == ' ' or letter[0] == '\t' or letter[0] == '\r' or letter[0] == '\n');
}

/// From reading order to standing order: every stretch as deep as `level` is turned
/// round, the deepest first (L2).
fn turn(comptime T: type, line: []T) void {
    var most: u8 = 0;
    for (line) |letter| most = @max(most, letter.level);
    while (most > 0) : (most -= 1) {
        var place: usize = 0;
        while (place < line.len) {
            if (line[place].level < most) {
                place += 1;
                continue;
            }
            var end = place;
            while (end < line.len and line[end].level >= most) end += 1;
            std.mem.reverse(T, line[place..end]);
            place = end;
        }
    }
}

fn writeLetter(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, start: usize, end: usize, letter: Letter, look: Look) error{OutOfMemory}!void {
    if (look.mask.len != 0) return out.appendSlice(arena, look.mask);
    if (letter.level == 0) return out.appendSlice(arena, text[letter.start..letter.end]);
    var index: usize = letter.start;
    while (index < letter.end) {
        const found = graphemes.decode(text, index);
        const shown = if (index == letter.start and letter.goesLeft()) shape(text, start, end, index, found.letter, look.metrics) else found.letter;
        index += found.length;
        if (shown == 0) continue;
        var bytes: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(shown, &bytes) catch continue;
        try out.appendSlice(arena, bytes[0..length]);
    }
}

// ─── Letters beside each other ───────────────────────────────────────────────

const tatweel: u21 = 0x640;
const joiner: u21 = 0x200D;
const lam: u21 = 0x644;

/// What stands for a character where the writing goes to the left: a bracket turned
/// round, an Arabic letter in its form. 0 is nothing: it is drawn with the letter
/// before it.
fn shape(text: []const u8, start: usize, end: usize, index: usize, letter: u21, metrics: font_metrics.Metrics) u21 {
    if (letter < 0x600 or letter > 0x6FF) {
        for (ranges.mirrored) |pair| if (pair[0] == letter) return @intCast(pair[1]);
        return letter;
    }
    const before = neighbour(text, start, index, .before);
    const after = neighbour(text, end, index, .after);
    // The alef after a lam is drawn with it.
    if (before == lam) if (ligature(letter)) |forms| {
        if (has(metrics, forms[0])) return 0;
    };
    const own = formsOf(letter) orelse return letter;
    if (letter == lam) if (after) |next| if (ligature(next)) |forms| {
        const form = forms[@intFromBool(joinsAfter(before))];
        if (has(metrics, form)) return form;
    };
    const with_before = own[1] != 0 and joinsAfter(before);
    const with_after = own[2] != 0 and joinsBefore(after);
    const form: u16 = own[@as(usize, @intFromBool(with_before)) + 2 * @as(usize, @intFromBool(with_after))];
    return if (form != 0 and has(metrics, form)) form else letter;
}

/// Move `pen` over the character at `index` as it is drawn there; answers how many
/// bytes it is.
pub fn step(pen: *font_metrics.Pen, text: []const u8, index: usize) usize {
    if (button_run.first(text[index..]) != null) return pen.step(text[index..]);
    const found = graphemes.decode(text, index);
    const shown = shape(text, 0, text.len, index, found.letter, pen.metrics);
    if (shown == 0) return found.length;
    var bytes: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(shown, &bytes) catch return pen.step(text[index..]);
    _ = pen.step(bytes[0..length]);
    return found.length;
}

/// How wide `text[start..end]` is drawn on one line.
pub fn width(metrics: font_metrics.Metrics, text: []const u8, start: usize, end: usize, size: f32) f32 {
    var pen = font_metrics.Pen{ .metrics = metrics, .size = size };
    var index = start;
    while (index < end) index += step(&pen, text, index);
    return pen.x;
}

fn has(metrics: font_metrics.Metrics, letter: u16) bool {
    return metrics.glyph(letter).index != 0;
}

fn formsOf(letter: u21) ?*const [4]u16 {
    for (&ranges.joined) |*row| if (row.letter == letter) return &row.forms;
    return null;
}

fn ligature(letter: u21) ?*const [2]u16 {
    for (&ranges.lam_alef) |*row| if (row.alef == letter) return &row.forms;
    return null;
}

/// Whether the letter holds out a hand to the one after it.
fn joinsAfter(letter: ?u21) bool {
    const found = letter orelse return false;
    if (found == tatweel or found == joiner) return true;
    const forms = formsOf(found) orelse return false;
    return forms[2] != 0;
}

/// …and to the one before it.
fn joinsBefore(letter: ?u21) bool {
    const found = letter orelse return false;
    if (found == tatweel or found == joiner) return true;
    const forms = formsOf(found) orelse return false;
    return forms[1] != 0;
}

/// The nearest character that is no mark, up to `limit`.
fn neighbour(text: []const u8, limit: usize, index: usize, side: enum { before, after }) ?u21 {
    var at = index;
    switch (side) {
        .before => while (at > limit) {
            at -= 1;
            while (at > limit and text[at] & 0xC0 == 0x80) at -= 1;
            const letter = graphemes.decode(text, at).letter;
            if (letter == joiner or !graphemes.isMark(letter)) return letter;
        },
        .after => {
            at += graphemes.decode(text, at).length;
            while (at < limit) {
                const found = graphemes.decode(text, at);
                if (found.letter == joiner or !graphemes.isMark(found.letter)) return found.letter;
                at += found.length;
            }
        },
    }
    return null;
}

test {
    _ = @import("bidi_tests.zig");
}
