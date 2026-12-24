//! **Which rows a list shows, and in what order** (docs/UI.md -> "Lists"): the
//! rows its filter lets through, sorted. Pure: a table and two lines in, the rows'
//! places out.
//!
//! What a row is sorted by is read once a row, not once a comparison, so a list
//! of five thousand is put in order in about a millisecond, and only when the
//! table, the filter or the sort has changed (`list_view.zig`).
const std = @import("std");
const data = @import("data.zig");
const letters = @import("letters.zig");
const conditions = @import("conditions.zig");

/// The most values one list is sorted by.
pub const max_sorts: usize = 4;

/// One value a list is sorted by.
pub const Sort = struct {
    field: []const u8,
    down: bool = false,
};

/// `"-price, name"`: by price from the dearest, then by name.
pub const Sorts = struct {
    entries: [max_sorts]Sort = undefined,
    count: usize = 0,

    pub fn of(line: []const u8) Sorts {
        var out: Sorts = .{};
        var parts = std.mem.splitScalar(u8, line, ',');
        while (parts.next()) |part| {
            var field = std.mem.trim(u8, part, " \t");
            if (field.len == 0 or out.count == max_sorts) continue;
            const down = field[0] == '-';
            if (down) field = field[1..];
            if (field.len == 0) continue;
            out.entries[out.count] = .{ .field = field, .down = down };
            out.count += 1;
        }
        return out;
    }

    pub fn slice(self: *const Sorts) []const Sort {
        return self.entries[0..self.count];
    }
};

/// What one row is sorted by, first of all.
const Key = struct {
    /// Numbers, then words, then rows with nothing, whichever way it is sorted.
    rank: u8,
    /// Sorts as the value does; words by their first letters.
    quick: u64,
    /// Words as they sort, so that a thousand rows of one name are told apart
    /// without reading their letters again for every comparison.
    folded: []const u8 = "",
    text: []const u8 = "",
    index: u32,

    fn of(value: data.Value, index: usize) Key {
        return switch (value) {
            .none => .{ .rank = 2, .quick = 0, .index = @intCast(index) },
            .text => |text| .{ .rank = 1, .quick = 0, .text = text, .index = @intCast(index) },
            .boolean, .number => .{ .rank = 0, .quick = ordered(value.asNumber() orelse 0), .index = @intCast(index) },
        };
    }

    /// The same with its words ready to be compared, which live in `arena`.
    fn ready(arena: std.mem.Allocator, value: data.Value, index: usize) error{OutOfMemory}!Key {
        var key = of(value, index);
        if (key.rank != 1) return key;
        var buffer: [max_folded]u8 = undefined;
        key.folded = try arena.dupe(u8, letters.folded(key.text, &buffer));
        for (0..8) |place| key.quick = key.quick << 8 | if (place < key.folded.len) key.folded[place] else 0;
        return key;
    }

    /// Which of two words comes first.
    fn orderOfWords(left: *const Key, right: *const Key) std.math.Order {
        const shared = @min(left.folded.len, right.folded.len);
        const order = std.mem.order(u8, left.folded[0..shared], right.folded[0..shared]);
        if (order != .eq) return order;
        if (!left.isWhole() or !right.isWhole()) return letters.order(left.text, right.text);
        const longer = std.math.order(left.folded.len, right.folded.len);
        // The same but for case and accents: one answer all the same.
        return if (longer != .eq) longer else std.mem.order(u8, left.text, right.text);
    }

    /// Whether every letter of its words is in `folded`: one more would have fitted.
    fn isWhole(self: *const Key) bool {
        return self.folded.len + 4 <= max_folded;
    }
};

/// How much of a row's words is made ready; past it they are read letter by
/// letter.
const max_folded: usize = 96;

/// A number as bits that sort as it does.
fn ordered(number: f64) u64 {
    const bits: u64 = @bitCast(if (number == 0) 0 else number);
    const top: u64 = 1 << 63;
    return if (bits & top != 0) ~bits else bits | top;
}

const Context = struct {
    rows: []const data.Row,
    sorts: []const Sort,

    fn before(self: Context, left: Key, right: Key) bool {
        const first = self.sorts[0];
        if (left.rank != right.rank) return left.rank < right.rank;
        var order = std.math.order(left.quick, right.quick);
        if (order == .eq and left.rank == 1) order = left.orderOfWords(&right);
        if (order != .eq) return (order == .lt) != first.down;
        for (self.sorts[1..]) |sort| {
            const one = self.rows[left.index].get(sort.field);
            const other = self.rows[right.index].get(sort.field);
            const next = compare(one, other);
            if (next.order == .eq) continue;
            return (next.order == .lt) != (sort.down and !next.is_rank);
        }
        // The same by every value: as they are in the table.
        return left.index < right.index;
    }

    /// A row with nothing comes last however a value is sorted.
    fn compare(one: data.Value, other: data.Value) struct { order: std.math.Order, is_rank: bool } {
        const left = Key.of(one, 0);
        const right = Key.of(other, 0);
        if (left.rank != right.rank) return .{ .order = std.math.order(left.rank, right.rank), .is_rank = true };
        if (left.rank == 1) return .{ .order = letters.order(left.text, right.text), .is_rank = false };
        return .{ .order = std.math.order(left.quick, right.quick), .is_rank = false };
    }
};

/// Put the places of the rows a list shows into `out`, which is emptied first.
pub fn arrange(
    allocator: std.mem.Allocator,
    rows: []const data.Row,
    filter: *const conditions.Filter,
    sorts: []const Sort,
    out: *std.ArrayList(u32),
) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(allocator, rows.len);
    if (sorts.len == 0) {
        for (rows, 0..) |*row, index| {
            if (filter.passes(row)) out.appendAssumeCapacity(@intCast(index));
        }
        return;
    }
    var keys: std.ArrayList(Key) = .empty;
    defer keys.deinit(allocator);
    try keys.ensureTotalCapacity(allocator, rows.len);
    var folded = std.heap.ArenaAllocator.init(allocator);
    defer folded.deinit();
    for (rows, 0..) |*row, index| {
        if (filter.passes(row)) keys.appendAssumeCapacity(try .ready(folded.allocator(), row.get(sorts[0].field), index));
    }
    std.sort.pdq(Key, keys.items, Context{ .rows = rows, .sorts = sorts }, Context.before);
    for (keys.items) |key| out.appendAssumeCapacity(key.index);
}

test {
    _ = @import("list_order_tests.zig");
}
