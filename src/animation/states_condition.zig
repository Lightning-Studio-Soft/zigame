//! **A transition's `when`** (docs/RENDERING.md → "Animation" → "State
//! machines"): conditions, all of which must hold, separated by commas (or
//! `&&`). Each is one of
//!
//! | written | holds when |
//! | --- | --- |
//! | `grounded` | the bool parameter is true, or the trigger was fired |
//! | `!grounded` | the bool parameter is false (`not grounded` too) |
//! | `speed > 2` | the parameter compared with a number: `<` `<=` `>` `>=` `==` `!=` (`=` is `==`); `true` and `false` are 1 and 0 |
//! | `time > 0.5` | seconds in the state |
//! | `progress >= 0.9` | how much of the state's clip has played: 1 is once through |
//! | `finished` | the state's clip has played to its end (once round, for one that loops) |
//!
//! `time`, `progress` and `finished` are the machine's own words: a parameter
//! may not be called that. Two transitions to one state are an "or". Read
//! from the text every time with no memory asked for, so a file and a hot
//! reload need nothing compiled.
const std = @import("std");

/// How many conditions one `when` holds.
pub const max_conditions: usize = 8;

pub const Op = enum {
    /// `name`: true, or a trigger fired.
    truthy,
    /// `!name`.
    falsy,
    lt,
    le,
    gt,
    ge,
    eq,
    ne,

    pub fn text(self: Op) []const u8 {
        return switch (self) {
            .truthy => "",
            .falsy => "!",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .eq => "==",
            .ne => "!=",
        };
    }
};

/// What a condition reads.
pub const Subject = enum {
    /// A parameter, by `Condition.name`.
    parameter,
    /// Seconds in the state.
    time,
    /// How much of the clip has played.
    progress,
    /// The clip has played to its end.
    finished,
};

pub const Condition = struct {
    subject: Subject,
    /// The parameter's name (or the reserved word), as written.
    name: []const u8,
    op: Op,
    /// What it is compared with (`truthy`/`falsy`: unused).
    value: f32 = 0,
};

pub const ParseError = error{
    /// A condition with no name: `> 2`, `,,`.
    MissingName,
    /// A name with a character a name cannot have.
    BadName,
    /// `speed >` or `speed > fast`.
    BadValue,
    /// `finished > 2`: `finished` is true or false.
    FinishedCompared,
    /// `time` or `progress` alone: they are numbers.
    NumberAlone,
    /// More than `max_conditions`.
    TooMany,
};

/// A sentence for a `ParseError`, for `zigame check` and a script's error.
pub fn describe(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingName => "a condition has no name (write speed > 2, grounded, or jump, separated by commas)",
        error.BadName => "a name may hold only letters, digits and _",
        error.BadValue => "a comparison needs a number, true or false after it",
        error.FinishedCompared => "finished is true or false: write finished or !finished",
        error.NumberAlone => "time and progress are numbers: compare them (time > 0.5)",
        error.TooMany => "more than 8 conditions",
    };
}

/// The conditions of `text`, one at a time.
pub const Iterator = struct {
    rest: []const u8,

    pub fn init(text: []const u8) Iterator {
        return .{ .rest = text };
    }

    /// The next condition, null at the end; an error for one that does not read.
    pub fn next(self: *Iterator) ParseError!?Condition {
        while (true) {
            const piece = self.take() orelse return null;
            const trimmed = std.mem.trim(u8, piece, " \t\r\n");
            if (trimmed.len == 0) {
                // A trailing comma is forgiven; two in a row are not.
                if (std.mem.trim(u8, self.rest, " \t\r\n").len == 0) return null;
                return error.MissingName;
            }
            return try parseOne(trimmed);
        }
    }

    fn take(self: *Iterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var index: usize = 0;
        while (index < self.rest.len) : (index += 1) {
            if (self.rest[index] == ',') {
                const piece = self.rest[0..index];
                self.rest = self.rest[index + 1 ..];
                return piece;
            }
            if (self.rest[index] == '&' and index + 1 < self.rest.len and self.rest[index + 1] == '&') {
                const piece = self.rest[0..index];
                self.rest = self.rest[index + 2 ..];
                return piece;
            }
        }
        const piece = self.rest;
        self.rest = self.rest[self.rest.len..];
        return piece;
    }
};

/// Check every condition of `text` reads, and count them.
pub fn validate(text: []const u8) ParseError!usize {
    var conditions = Iterator.init(text);
    var count: usize = 0;
    while (try conditions.next()) |_| {
        count += 1;
        if (count > max_conditions) return error.TooMany;
    }
    return count;
}

/// One condition, already trimmed.
pub fn parseOne(text: []const u8) ParseError!Condition {
    var body = text;
    var negated = false;
    if (body[0] == '!' and !(body.len > 1 and body[1] == '=')) {
        negated = true;
        body = std.mem.trimStart(u8, body[1..], " \t");
    } else if (std.mem.startsWith(u8, body, "not ") or std.mem.startsWith(u8, body, "not\t")) {
        negated = true;
        body = std.mem.trimStart(u8, body[4..], " \t");
    }
    var name_end: usize = 0;
    while (name_end < body.len and isNameByte(body[name_end])) name_end += 1;
    const name = body[0..name_end];
    if (name.len == 0) return if (body.len == 0 or isOpByte(body[0])) error.MissingName else error.BadName;
    const subject = subjectOf(name);
    const after = std.mem.trimStart(u8, body[name_end..], " \t");
    if (after.len == 0) {
        if (subject == .time or subject == .progress) return error.NumberAlone;
        return .{ .subject = subject, .name = name, .op = if (negated) .falsy else .truthy };
    }
    if (negated) return error.BadName;
    if (subject == .finished) return error.FinishedCompared;
    const op, const width = opOf(after) orelse return error.BadName;
    const value_text = std.mem.trim(u8, after[width..], " \t");
    return .{ .subject = subject, .name = name, .op = op, .value = try valueOf(value_text) };
}

/// Whether `name` is one of the machine's own words (a parameter may not be).
pub fn isReserved(name: []const u8) bool {
    return subjectOf(name) != .parameter;
}

fn subjectOf(name: []const u8) Subject {
    if (std.mem.eql(u8, name, "time")) return .time;
    if (std.mem.eql(u8, name, "progress")) return .progress;
    if (std.mem.eql(u8, name, "finished")) return .finished;
    return .parameter;
}

fn opOf(text: []const u8) ?struct { Op, usize } {
    const two = [_]struct { []const u8, Op }{ .{ "<=", .le }, .{ ">=", .ge }, .{ "==", .eq }, .{ "!=", .ne } };
    for (two) |entry| if (std.mem.startsWith(u8, text, entry[0])) return .{ entry[1], 2 };
    return switch (text[0]) {
        '<' => .{ .lt, 1 },
        '>' => .{ .gt, 1 },
        '=' => .{ .eq, 1 },
        else => null,
    };
}

fn valueOf(text: []const u8) ParseError!f32 {
    if (text.len == 0) return error.BadValue;
    if (std.mem.eql(u8, text, "true")) return 1;
    if (std.mem.eql(u8, text, "false")) return 0;
    const number = std.fmt.parseFloat(f32, text) catch return error.BadValue;
    if (!std.math.isFinite(number)) return error.BadValue;
    return number;
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn isOpByte(byte: u8) bool {
    return byte == '<' or byte == '>' or byte == '=' or byte == '!';
}

/// Whether `condition` holds for a subject whose value is `value` (a
/// parameter's, the time, the progress; 1 or 0 for `finished`).
pub fn holds(condition: Condition, value: f32) bool {
    return switch (condition.op) {
        .truthy => value != 0,
        .falsy => value == 0,
        .lt => value < condition.value,
        .le => value <= condition.value,
        .gt => value > condition.value,
        .ge => value >= condition.value,
        .eq => value == condition.value,
        .ne => value != condition.value,
    };
}

test {
    _ = @import("states_condition_tests.zig");
}
