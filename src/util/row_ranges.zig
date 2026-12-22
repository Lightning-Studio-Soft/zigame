//! **Rows side by side in a table that others share**: hands out ranges of any
//! length, the first that is free and long enough, and joins what comes back
//! with what is free beside it. Knows nothing of what the rows hold
//! (`gpu/kept_growth.zig` keeps a cell's trees in them).
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const RowRanges = struct {
    /// What is free, by place; no two touch.
    free: std.ArrayList(Range) = .empty,
    /// How many rows there are.
    size: u32 = 0,
    /// How many are given out, and in how many ranges.
    used: u32 = 0,
    ranges: u32 = 0,

    pub const Range = struct {
        first: u32,
        count: u32,

        fn order(first: u32, range: Range) std.math.Order {
            return std.math.order(first, range.first);
        }
    };

    pub fn deinit(self: *RowRanges, allocator: Allocator) void {
        self.free.deinit(allocator);
        self.* = .{};
    }

    /// From now on there are `size` rows, no fewer than before; the new ones are free.
    pub fn grow(self: *RowRanges, allocator: Allocator, size: u32) Allocator.Error!void {
        std.debug.assert(size >= self.size);
        if (size == self.size) return;
        const added = Range{ .first = self.size, .count = size - self.size };
        const free = self.free.items;
        if (free.len > 0 and free[free.len - 1].first + free[free.len - 1].count == added.first) {
            free[free.len - 1].count += added.count;
        } else {
            try self.free.append(allocator, added);
        }
        self.size = size;
    }

    /// The first of `count` rows side by side, now the caller's; null when no
    /// so many are free together.
    pub fn take(self: *RowRanges, allocator: Allocator, count: u32) Allocator.Error!?u32 {
        std.debug.assert(count > 0);
        // One free range between each two that are given out, one before them
        // and one after: `give` never needs memory.
        try self.free.ensureTotalCapacity(allocator, self.ranges + 2);
        for (self.free.items, 0..) |*range, index| {
            if (range.count < count) continue;
            const first = range.first;
            range.first += count;
            range.count -= count;
            if (range.count == 0) _ = self.free.orderedRemove(index);
            self.used += count;
            self.ranges += 1;
            return first;
        }
        return null;
    }

    /// Take back what `take` gave for `count`.
    pub fn give(self: *RowRanges, first: u32, count: u32) void {
        const index = std.sort.lowerBound(Range, self.free.items, first, Range.order);
        const free = self.free.items;
        const after_one = index > 0 and free[index - 1].first + free[index - 1].count == first;
        const before_one = index < free.len and first + count == free[index].first;
        if (after_one and before_one) {
            free[index - 1].count += count + free[index].count;
            _ = self.free.orderedRemove(index);
        } else if (after_one) {
            free[index - 1].count += count;
        } else if (before_one) {
            free[index].first = first;
            free[index].count += count;
        } else {
            self.free.insertAssumeCapacity(index, .{ .first = first, .count = count });
        }
        self.used -= count;
        self.ranges -= 1;
    }
};

test {
    _ = @import("row_ranges_tests.zig");
}
