//! **What may be typed in a field, and what it must look like** (docs/UI.md ->
//! "Typing"): `allow` keeps a character out as it is typed, `pattern` says whether
//! the whole is right.
//!
//! ```
//! allow     0-9            digits                a-zA-Z0-9_    a name
//!           ^<>            anything but these    \w\s          letters, digits, spaces
//! pattern   \w{3,16}       3 to 16 of them       [A-Z]{4}      a room's code
//!           .+@.+\..+      an address            \d{1,3}|max   a number, or a word
//! ```
//!
//! Classes, `.`, `* + ? {2} {2,} {2,5}` and `|` between whole patterns; no groups.
//! A pattern is walked once with every place it could be at, so none of them can
//! make a game wait, whatever is typed.
const std = @import("std");
const graphemes = @import("graphemes.zig");

/// The most single steps a pattern comes to, `{2,5}` counted out.
pub const max_steps: usize = 512;
const max_repeat: usize = 256;

/// Whether `letter` may be typed where `allow` says what may. Nothing said: all.
pub fn allows(allow: []const u8, letter: u21) bool {
    if (allow.len == 0) return true;
    return holds(allow, letter);
}

/// Whether the inside of a class (`a-z0-9_`, `^<>`) has `letter` in it.
fn holds(class: []const u8, letter: u21) bool {
    const turned = class.len > 1 and class[0] == '^';
    var index: usize = @intFromBool(turned);
    while (index < class.len) {
        const first = one(class, &index);
        if (first.kind != 0) {
            if (isKind(first.kind, letter)) return !turned;
            continue;
        }
        // A range, unless the dash is the last thing there is.
        if (index + 1 < class.len and class[index] == '-') {
            var after = index + 1;
            const last = one(class, &after);
            if (last.kind == 0) {
                index = after;
                if (letter >= first.letter and letter <= last.letter) return !turned;
                continue;
            }
        }
        if (letter == first.letter) return !turned;
    }
    return turned;
}

/// One character of a pattern: itself, or a kind (`\d`).
const One = struct { letter: u21 = 0, kind: u8 = 0 };

fn one(text: []const u8, index: *usize) One {
    if (text[index.*] == '\\' and index.* + 1 < text.len) {
        index.* += 1;
        switch (text[index.*]) {
            'd', 'D', 'w', 'W', 's', 'S' => |kind| {
                index.* += 1;
                return .{ .kind = kind };
            },
            else => {},
        }
    }
    const found = graphemes.decode(text, index.*);
    index.* += found.length;
    return .{ .letter = found.letter };
}

fn isKind(kind: u8, letter: u21) bool {
    return switch (kind) {
        'd' => letter >= '0' and letter <= '9',
        'D' => !isKind('d', letter),
        // A letter or a digit of any language.
        'w' => letter == '_' or graphemes.isWord(letter),
        'W' => !isKind('w', letter),
        's' => letter == ' ' or letter == '\t' or letter == '\n' or letter == 0xA0 or letter == 0x3000,
        'S' => !isKind('s', letter),
        else => false,
    };
}

// ─── A whole pattern ─────────────────────────────────────────────────────────

const Times = enum { once, maybe, any };

/// One step of a pattern: what it takes, and how often.
const Step = struct {
    what: union(enum) { anything, class: []const u8, single: One },
    times: Times,

    fn takes(self: *const Step, letter: u21) bool {
        return switch (self.what) {
            .anything => letter != '\n',
            .class => |class| holds(class, letter),
            .single => |single| if (single.kind != 0) isKind(single.kind, letter) else single.letter == letter,
        };
    }
};

const Steps = struct {
    items: [max_steps]Step = undefined,
    len: usize = 0,

    fn add(self: *Steps, step: Step, count: usize) error{TooLong}!void {
        if (count > max_steps - self.len) return error.TooLong;
        @memset(self.items[self.len..][0..count], step);
        self.len += count;
    }
};

const Error = error{ NoEnd, NoStart, NothingToRepeat, BadCount, TooLong };

/// What is wrong with a pattern, in words that follow it; null when nothing is.
pub fn problem(pattern: []const u8) ?[]const u8 {
    var rest = pattern;
    while (true) {
        var steps: Steps = .{};
        read(alternative(&rest), &steps) catch |err| return switch (err) {
            error.NoEnd => "has a [ with no ] after it",
            error.NoStart => "has a ( or a ): there are no groups, only | between whole patterns",
            error.NothingToRepeat => "repeats nothing: * + ? and { follow what they repeat",
            error.BadCount => "has a count that is none: {3}, {3,} or {3,16}, up to 256",
            error.TooLong => "is too long",
        };
        if (rest.len == 0) return null;
        rest = rest[1..];
    }
}

/// Whether the whole of `text` is what `pattern` says. Nothing said, and a pattern
/// that is none: it is.
pub fn matches(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return true;
    var rest = pattern;
    while (true) {
        var steps: Steps = .{};
        read(alternative(&rest), &steps) catch return true;
        if (walk(steps.items[0..steps.len], text)) return true;
        if (rest.len == 0) return false;
        rest = rest[1..];
    }
}

/// The fewest letters that can be right. 0 for a pattern that is none.
pub fn shortest(pattern: []const u8) usize {
    var rest = pattern;
    var least: usize = std.math.maxInt(usize);
    while (true) {
        var steps: Steps = .{};
        read(alternative(&rest), &steps) catch return 0;
        var many: usize = 0;
        for (steps.items[0..steps.len]) |*step| many += @intFromBool(step.times == .once);
        least = @min(least, many);
        if (rest.len == 0) return least;
        rest = rest[1..];
    }
}

/// The next of the patterns `|` stands between; `rest` is left at the `|`, or empty.
fn alternative(rest: *[]const u8) []const u8 {
    const whole = rest.*;
    var index: usize = 0;
    var in_class = false;
    while (index < whole.len) : (index += 1) switch (whole[index]) {
        '\\' => index += 1,
        '[' => in_class = true,
        ']' => in_class = false,
        '|' => if (!in_class) break,
        else => {},
    };
    index = @min(index, whole.len);
    rest.* = whole[index..];
    return whole[0..index];
}

fn read(pattern: []const u8, steps: *Steps) Error!void {
    var index: usize = 0;
    while (index < pattern.len) {
        const what: @FieldType(Step, "what") = switch (pattern[index]) {
            '.' => blk: {
                index += 1;
                break :blk .anything;
            },
            '[' => blk: {
                const start = index + 1;
                var end = start;
                while (end < pattern.len and (pattern[end] != ']' or end == start)) : (end += 1) {
                    if (pattern[end] == '\\') end += 1;
                }
                if (end >= pattern.len) return error.NoEnd;
                index = end + 1;
                break :blk .{ .class = pattern[start..end] };
            },
            '(', ')' => return error.NoStart,
            '*', '+', '?', '{' => return error.NothingToRepeat,
            else => .{ .single = one(pattern, &index) },
        };
        if (index == pattern.len) return steps.add(.{ .what = what, .times = .once }, 1);
        switch (pattern[index]) {
            '*' => try steps.add(.{ .what = what, .times = .any }, 1),
            '?' => try steps.add(.{ .what = what, .times = .maybe }, 1),
            '+' => {
                try steps.add(.{ .what = what, .times = .once }, 1);
                try steps.add(.{ .what = what, .times = .any }, 1);
            },
            '{' => {
                const end = std.mem.indexOfScalarPos(u8, pattern, index, '}') orelse return error.BadCount;
                try addCounted(what, pattern[index + 1 .. end], steps);
                index = end;
            },
            else => {
                try steps.add(.{ .what = what, .times = .once }, 1);
                continue;
            },
        }
        index += 1;
    }
}

fn addCounted(what: @FieldType(Step, "what"), count: []const u8, steps: *Steps) Error!void {
    const comma = std.mem.indexOfScalar(u8, count, ',') orelse count.len;
    const least = std.fmt.parseInt(usize, count[0..comma], 10) catch return error.BadCount;
    if (least > max_repeat) return error.BadCount;
    try steps.add(.{ .what = what, .times = .once }, least);
    if (comma == count.len) return if (least == 0) error.BadCount else {};
    const after = count[comma + 1 ..];
    if (after.len == 0) return steps.add(.{ .what = what, .times = .any }, 1);
    const most = std.fmt.parseInt(usize, after, 10) catch return error.BadCount;
    if (most < least or most == 0 or most > max_repeat) return error.BadCount;
    try steps.add(.{ .what = what, .times = .maybe }, most - least);
}

/// Every place the pattern could be at, letter by letter.
fn walk(steps: []const Step, text: []const u8) bool {
    var at: std.StaticBitSet(max_steps + 1) = .empty;
    reach(steps, &at, 0);
    var index: usize = 0;
    while (index < text.len) {
        const found = graphemes.decode(text, index);
        index += found.length;
        var next: @TypeOf(at) = .empty;
        var places = at.iterator(.{});
        while (places.next()) |place| {
            if (place == steps.len or !steps[place].takes(found.letter)) continue;
            reach(steps, &next, if (steps[place].times == .any) place else place + 1);
        }
        if (next.findFirstSet() == null) return false;
        at = next;
    }
    return at.isSet(steps.len);
}

/// `place`, and all that can be reached from it for nothing.
fn reach(steps: []const Step, at: *std.StaticBitSet(max_steps + 1), place: usize) void {
    var index = place;
    while (!at.isSet(index)) : (index += 1) {
        at.set(index);
        if (index == steps.len or steps[index].times == .once) return;
    }
}

test {
    _ = @import("text_rules_tests.zig");
}
