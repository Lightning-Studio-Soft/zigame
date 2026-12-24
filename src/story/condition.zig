//! **When something in a story holds** (docs/STORY.md → "Conditions"): the
//! `if` of a line or a choice, the `when` of a quest's step.
//!
//! | written | holds when |
//! | --- | --- |
//! | `has_key` | it is true, or a number that is not 0, or a word |
//! | `not has_key`, `!has_key` | the opposite |
//! | `coins >= 3` | compared: `<` `<=` `>` `>=` `==` `!=` (`=` is `==`) |
//! | `hero == "Mira"` | the word is this one |
//! | `coins >= 3 and has_key` | both (`,` and `&&` too) |
//! | `has_key or strength > 5` | either (`||` too); `and` binds closer |
//! | `quest.harbour` | that quest was started, whatever became of it |
//! | `quest.harbour == done` | it is `off`, `on`, `done` or `failed` |
//! | `quest.harbour.key` | that step of it is done |
//!
//! Any other name is a variable of the game's `Variables` (`facts.zig`). A name
//! nobody knows makes its part false, whichever way it is asked.
//!
//! It is read once, with the file it is in; asking costs no memory.
const std = @import("std");
const story_json = @import("story_json.zig");

const Allocator = std.mem.Allocator;

/// Longest text of one condition.
pub const max_len: usize = 400;

/// What a name stands for right now.
pub const Fact = union(enum) {
    number: f64,
    flag: bool,
    text: []const u8,
    /// What a quest is: a word, true once it is no longer `off`.
    state: []const u8,

    fn isTrue(self: Fact) bool {
        return switch (self) {
            .number => |number| number != 0,
            .flag => |flag| flag,
            .text => |text| text.len > 0,
            .state => |state| !std.mem.eql(u8, state, "off"),
        };
    }

    fn asText(self: Fact) ?[]const u8 {
        return switch (self) {
            .text, .state => |text| text,
            .number, .flag => null,
        };
    }

    fn asNumber(self: Fact) ?f64 {
        return switch (self) {
            .number => |number| number,
            .flag => |flag| if (flag) 1 else 0,
            .text, .state => null,
        };
    }
};

/// Whoever knows what the names stand for.
pub const Facts = struct {
    ctx: *const anyopaque,
    lookup: *const fn (ctx: *const anyopaque, name: []const u8) ?Fact,

    pub fn get(self: Facts, name: []const u8) ?Fact {
        return self.lookup(self.ctx, name);
    }
};

pub const Op = enum { truthy, falsy, less, at_most, more, at_least, same, other };

/// One name, asked about.
pub const Test = struct {
    name: []const u8,
    op: Op,
    value: Fact = .{ .number = 0 },
    /// Whether the test before this one belongs to another way it can hold.
    either: bool = false,

    fn holds(self: *const Test, facts: Facts) bool {
        const fact = facts.get(self.name) orelse return false;
        switch (self.op) {
            .truthy => return fact.isTrue(),
            .falsy => return !fact.isTrue(),
            .same, .other => {
                const alike = if (fact.asText() != null and self.value.asText() != null)
                    std.mem.eql(u8, fact.asText().?, self.value.asText().?)
                else if (fact.asNumber() != null and self.value.asNumber() != null)
                    fact.asNumber().? == self.value.asNumber().?
                else
                    false;
                return alike == (self.op == .same);
            },
            .less, .at_most, .more, .at_least => {
                const left = fact.asNumber() orelse return false;
                const right = self.value.asNumber() orelse return false;
                return switch (self.op) {
                    .less => left < right,
                    .at_most => left <= right,
                    .more => left > right,
                    .at_least => left >= right,
                    else => unreachable,
                };
            },
        }
    }
};

/// A whole condition; an empty one always holds.
pub const Condition = struct {
    text: []const u8 = "",
    tests: []const Test = &.{},

    pub const kind_words = "\"coins >= 3 and not met_guard\"";

    pub fn isEmpty(self: *const Condition) bool {
        return self.tests.len == 0;
    }

    pub fn holds(self: *const Condition, facts: Facts) bool {
        if (self.tests.len == 0) return true;
        var way = true;
        for (self.tests) |*one| {
            if (one.either) {
                if (way) return true;
                way = true;
            }
            if (way and !one.holds(facts)) way = false;
        }
        return way;
    }

    pub fn readJson(reader: *story_json.Reader, value: story_json.Value) story_json.Error!Condition {
        const text = try reader.readValue([]const u8, value, null);
        return parse(reader.arena, text, reader);
    }
};

/// Read a condition; the names and words in it point into `text`.
fn parse(arena: Allocator, text: []const u8, reader: *story_json.Reader) story_json.Error!Condition {
    if (text.len > max_len) return reader.refuse("is {d} letters long; at most {d}", .{ text.len, max_len });
    var tests: std.ArrayList(Test) = .empty;
    var scanner: Scanner = .{ .text = text };
    if (scanner.atEnd()) return .{ .text = text };
    var either = false;
    while (true) {
        var one = try readTest(&scanner, reader);
        one.either = either;
        try tests.append(arena, one);
        const joint = scanner.joint() orelse {
            if (scanner.atEnd()) break;
            return reader.refuse("\"{s}\" stops making sense at \"{s}\": join parts with and, or", .{ text, scanner.rest() });
        };
        either = joint == .either;
        if (scanner.atEnd()) {
            // A comma at the end is forgiven.
            if (joint == .comma) break;
            return reader.refuse("\"{s}\" ends in the middle", .{text});
        }
    }
    return .{ .text = text, .tests = try tests.toOwnedSlice(arena) };
}

fn readTest(scanner: *Scanner, reader: *story_json.Reader) story_json.Error!Test {
    var negated = false;
    while (scanner.word("not") or scanner.bang()) negated = !negated;
    const name = scanner.name() orelse return reader.refuse("\"{s}\" needs a name at \"{s}\" (coins >= 3, has_key, not has_key)", .{ scanner.text, scanner.rest() });
    const op = scanner.op() orelse return .{ .name = name, .op = if (negated) .falsy else .truthy };
    if (negated) return reader.refuse("\"{s}\": write {s} {s} the other way round instead of not", .{ scanner.text, name, "…" });
    const value = scanner.value() orelse return reader.refuse("\"{s}\" needs a number, true, false or a word after {s}", .{ scanner.text, name });
    return .{ .name = name, .op = op, .value = value };
}

/// Walks one line of the story language: conditions, and what `deed.zig` reads.
pub const Scanner = struct {
    text: []const u8,
    at: usize = 0,

    pub fn skipSpace(self: *Scanner) void {
        while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
    }

    pub fn atEnd(self: *Scanner) bool {
        self.skipSpace();
        return self.at >= self.text.len;
    }

    pub fn rest(self: *Scanner) []const u8 {
        self.skipSpace();
        const left = self.text[self.at..];
        return left[0..@min(left.len, 40)];
    }

    /// Take `wanted` when it is the next whole word.
    pub fn word(self: *Scanner, wanted: []const u8) bool {
        self.skipSpace();
        const left = self.text[self.at..];
        if (!std.mem.startsWith(u8, left, wanted)) return false;
        if (left.len > wanted.len and isNameByte(left[wanted.len])) return false;
        self.at += wanted.len;
        return true;
    }

    fn bang(self: *Scanner) bool {
        self.skipSpace();
        const left = self.text[self.at..];
        if (left.len == 0 or left[0] != '!' or (left.len > 1 and left[1] == '=')) return false;
        self.at += 1;
        return true;
    }

    /// A name: letters, digits, `_` and `.`, not starting with a digit.
    pub fn name(self: *Scanner) ?[]const u8 {
        self.skipSpace();
        const start = self.at;
        if (start < self.text.len and std.ascii.isDigit(self.text[start])) return null;
        while (self.at < self.text.len and isNameByte(self.text[self.at])) self.at += 1;
        return if (self.at > start) self.text[start..self.at] else null;
    }

    /// What a deed is about: an event's or a quest's name, or a file.
    pub fn path(self: *Scanner) ?[]const u8 {
        self.skipSpace();
        const start = self.at;
        while (self.at < self.text.len and (isNameByte(self.text[self.at]) or self.text[self.at] == '/' or self.text[self.at] == '-')) self.at += 1;
        return if (self.at > start) self.text[start..self.at] else null;
    }

    /// Take `wanted` when it is what comes next.
    pub fn symbol(self: *Scanner, wanted: []const u8) bool {
        self.skipSpace();
        if (!std.mem.startsWith(u8, self.text[self.at..], wanted)) return false;
        self.at += wanted.len;
        return true;
    }

    fn op(self: *Scanner) ?Op {
        self.skipSpace();
        const known = [_]struct { []const u8, Op }{
            .{ "<=", .at_most }, .{ ">=", .at_least }, .{ "==", .same }, .{ "!=", .other },
            .{ "<", .less },     .{ ">", .more },      .{ "=", .same },
        };
        for (known) |entry| {
            if (!std.mem.startsWith(u8, self.text[self.at..], entry[0])) continue;
            self.at += entry[0].len;
            return entry[1];
        }
        return null;
    }

    /// A number, true or false, a word in quotes, or a bare word.
    pub fn value(self: *Scanner) ?Fact {
        self.skipSpace();
        const left = self.text[self.at..];
        if (left.len == 0) return null;
        if (left[0] == '"' or left[0] == '\'') {
            const close = std.mem.findScalarPos(u8, left, 1, left[0]) orelse return null;
            self.at += close + 1;
            return .{ .text = left[1..close] };
        }
        if (self.number()) |found| return .{ .number = found };
        if (self.word("true")) return .{ .flag = true };
        if (self.word("false")) return .{ .flag = false };
        return .{ .text = self.name() orelse return null };
    }

    pub fn number(self: *Scanner) ?f64 {
        self.skipSpace();
        var end = self.at;
        if (end < self.text.len and (self.text[end] == '-' or self.text[end] == '+')) end += 1;
        const digits = end;
        while (end < self.text.len and (std.ascii.isDigit(self.text[end]) or self.text[end] == '.')) end += 1;
        if (end == digits) return null;
        const found = std.fmt.parseFloat(f64, self.text[self.at..end]) catch return null;
        // `3rd` is not a number with something behind it.
        if (end < self.text.len and isNameByte(self.text[end])) return null;
        self.at = end;
        return found;
    }

    const Joint = enum { both, comma, either };

    fn joint(self: *Scanner) ?Joint {
        if (self.word("and")) return .both;
        if (self.word("or")) return .either;
        self.skipSpace();
        const left = self.text[self.at..];
        if (std.mem.startsWith(u8, left, "&&")) {
            self.at += 2;
            return .both;
        }
        if (std.mem.startsWith(u8, left, "||")) {
            self.at += 2;
            return .either;
        }
        if (std.mem.startsWith(u8, left, ",")) {
            self.at += 1;
            return .comma;
        }
        return null;
    }

    fn isNameByte(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
    }
};

test {
    _ = @import("condition_tests.zig");
}
