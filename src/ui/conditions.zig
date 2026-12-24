//! **What a line asks of a row, or of the game** (docs/UI.md -> "Lists", "Shown
//! when"):
//!
//! ```
//! "name ~ {search}; level >= {lowest}; slot != ring"     a list's filter
//! "{item.count} > 1"                                     when a widget is shown
//! "{gold}"                                               …when it is not nothing
//! ```
//!
//! Clauses go between `;`, and every one of them must hold. A clause is a value,
//! `=` (or `==`) `!=` `<` `<=` `>` `>=` or `~` (contains), and what it is held
//! against; a value on its own asks whether it is something (not 0, not false,
//! not empty).
//! Two numbers are compared as numbers, anything else as words, whatever their
//! case and accents.
//!
//! In a filter a bare name on the left is a value of the row, a clause held
//! against nothing lets every row through (an empty search box shows the whole
//! list), and a clause with no comparison is a search of every word the row has.
const std = @import("std");
const data = @import("data.zig");
const words = @import("words.zig");
const letters = @import("letters.zig");

/// The most clauses one line has; what is past them is not asked.
pub const max_clauses: usize = 8;

pub const Compare = enum {
    /// No comparison: a value on its own.
    is,
    equal,
    not_equal,
    less,
    at_most,
    more,
    at_least,
    contains,

    /// Two-letter ones first, so `<=` is not read as `<`.
    const spelled = [_]struct { []const u8, Compare }{
        .{ "!=", .not_equal }, .{ "<=", .at_most }, .{ ">=", .at_least },
        .{ "==", .equal },     .{ "=", .equal },    .{ "<", .less },
        .{ ">", .more },       .{ "~", .contains },
    };
};

/// One clause as it is written.
pub const Clause = struct {
    left: []const u8,
    compare: Compare = .is,
    right: []const u8 = "",

    /// The clause `text` is: the first comparison outside a `{name}` splits it.
    pub fn of(text: []const u8) Clause {
        var inside = false;
        for (text, 0..) |char, index| {
            if (char == '{') inside = true;
            if (char == '}') inside = false;
            if (inside) continue;
            for (Compare.spelled) |entry| {
                if (!std.mem.startsWith(u8, text[index..], entry[0])) continue;
                return .{
                    .left = std.mem.trim(u8, text[0..index], " \t"),
                    .compare = entry[1],
                    .right = std.mem.trim(u8, text[index + entry[0].len ..], " \t"),
                };
            }
        }
        return .{ .left = std.mem.trim(u8, text, " \t") };
    }
};

/// The clauses of a line, one after the other.
pub const Clauses = struct {
    parts: std.mem.SplitIterator(u8, .scalar),
    given: usize = 0,

    pub fn of(line: []const u8) Clauses {
        return .{ .parts = std.mem.splitScalar(u8, line, ';') };
    }

    pub fn next(self: *Clauses) ?Clause {
        while (self.parts.next()) |part| {
            if (std.mem.trim(u8, part, " \t").len == 0) continue;
            if (self.given == max_clauses) return null;
            self.given += 1;
            return Clause.of(part);
        }
        return null;
    }
};

/// Whether `value` stands so to `other`.
pub fn holds(value: data.Value, compare: Compare, other: data.Value) bool {
    if (compare == .is) return value.truthy();
    if (compare == .contains) {
        var left_buffer: [64]u8 = undefined;
        var right_buffer: [64]u8 = undefined;
        return letters.contains(wordsOf(value, &left_buffer), wordsOf(other, &right_buffer));
    }
    const order = blk: {
        if (value.asNumber()) |first| if (other.asNumber()) |second| {
            break :blk if (first < second) std.math.Order.lt else if (first > second) std.math.Order.gt else .eq;
        };
        var left_buffer: [64]u8 = undefined;
        var right_buffer: [64]u8 = undefined;
        const first = wordsOf(value, &left_buffer);
        const second = wordsOf(other, &right_buffer);
        break :blk if (letters.same(first, second)) .eq else letters.order(first, second);
    };
    return switch (compare) {
        .equal => order == .eq,
        .not_equal => order != .eq,
        .less => order == .lt,
        .at_most => order != .gt,
        .more => order == .gt,
        .at_least => order != .lt,
        .is, .contains => unreachable, // answered above
    };
}

/// A value's words: its own, or a number written into `buffer`.
fn wordsOf(value: data.Value, buffer: []u8) []const u8 {
    if (value == .text) return value.text;
    var writer: std.Io.Writer = .fixed(buffer);
    value.write(&writer) catch {};
    return writer.buffered();
}

/// Whether everything `line` asks holds where `scope` is. An empty line asks
/// nothing.
pub fn met(line: []const u8, scope: *const words.Scope) bool {
    var clauses = Clauses.of(line);
    while (clauses.next()) |clause| {
        var left_buffer: [words.value_room]u8 = undefined;
        var right_buffer: [words.value_room]u8 = undefined;
        const left = valueOf(clause.left, scope, &left_buffer);
        const right = valueOf(clause.right, scope, &right_buffer);
        if (!holds(left, clause.compare, right)) return false;
    }
    return true;
}

/// One side of a clause: the value itself when the side is one `{name}`, else its
/// words. A name nobody knows is nothing.
fn valueOf(side: []const u8, scope: *const words.Scope, buffer: []u8) data.Value {
    if (words.single(side, scope, buffer)) |value| return value;
    if (!words.hasValues(side)) return scalarOf(side);
    if (side[0] == '{' and std.mem.indexOfScalar(u8, side, '}') == side.len - 1) return .none;
    return .{ .text = words.into(buffer, side, scope) };
}

/// A word written in a clause: `true` and `false` are flags.
fn scalarOf(text: []const u8) data.Value {
    if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
    return .{ .text = text };
}

/// **A filter made ready**: what its clauses are held against is read once, not
/// once a row. Borrows from `line` and from the buffer it was made with.
pub const Filter = struct {
    clauses: [max_clauses]Ready = undefined,
    count: usize = 0,

    const Ready = struct { name: []const u8, compare: Compare, against: data.Value };

    /// `scope` is the screen's, with no row: a filter's right sides are the same
    /// for every row. `arena` holds what they say.
    pub fn of(arena: std.mem.Allocator, line: []const u8, scope: *const words.Scope) error{OutOfMemory}!Filter {
        var out: Filter = .{};
        var clauses = Clauses.of(line);
        while (clauses.next()) |clause| {
            var buffer: [words.value_room]u8 = undefined;
            // A search is what the line says, not a row's value.
            const side = if (clause.compare == .is) clause.left else clause.right;
            const said = valueOf(side, scope, &buffer);
            var against = said;
            if (said == .text) {
                const text = std.mem.trim(u8, said.text, " \t");
                if (text.len == 0) continue;
                against = .{ .text = try arena.dupe(u8, text) };
            }
            if (against == .none) continue;
            out.clauses[out.count] = .{
                .name = if (clause.compare == .is) "" else fieldOf(clause.left),
                .compare = clause.compare,
                .against = against,
            };
            out.count += 1;
        }
        return out;
    }

    /// `{item.level}` and `level` are the same value of a row.
    fn fieldOf(left: []const u8) []const u8 {
        var name = left;
        if (name.len > 2 and name[0] == '{' and name[name.len - 1] == '}') name = name[1 .. name.len - 1];
        if (std.mem.startsWith(u8, name, "item.")) name = name["item.".len..];
        return if (std.mem.eql(u8, name, "item")) "value" else name;
    }

    pub fn passes(self: *const Filter, row: *const data.Row) bool {
        for (self.clauses[0..self.count]) |clause| {
            if (clause.compare == .is) {
                if (!isFoundIn(row, clause.against)) return false;
                continue;
            }
            if (!holds(row.get(clause.name), clause.compare, clause.against)) return false;
        }
        return true;
    }

    /// Whether any word of the row holds what is searched for.
    fn isFoundIn(row: *const data.Row, wanted: data.Value) bool {
        var buffer: [64]u8 = undefined;
        const text = wordsOf(wanted, &buffer);
        for (row.fields()) |field| {
            if (field.value == .text and letters.contains(field.value.text, text)) return true;
        }
        return false;
    }
};

test {
    _ = @import("conditions_tests.zig");
}
