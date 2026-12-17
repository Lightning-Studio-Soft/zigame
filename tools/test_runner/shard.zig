//! Which of a test binary's tests one shard runs (docs/TESTING.md -> "Shards").
//!
//! `zig build test -Dtest-jobs=N` runs N processes of the same test binary at
//! once, each given `--shard=i/N`. Every process works out the same split from
//! the same inputs (the binary's test names and the optional weights file), so
//! each test runs in exactly one shard and a shard the build runner restarts
//! after a crash picks the same tests again.
//!
//! The split: tests the weights file names (the slowest ones, measured) are
//! dealt out first, longest first, each to the shard with the least of them so
//! far; every other test goes round-robin by its place in the binary. With no
//! weights it is plain round-robin.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Shard `number` of `count`, counted from 1.
pub const Shard = struct {
    number: u32,
    count: u32,

    /// The whole binary in one process: what an unsharded run is.
    pub const whole: Shard = .{ .number = 1, .count = 1 };

    /// Reads `i/n` with 1 <= i <= n.
    pub fn parse(text: []const u8) error{InvalidShard}!Shard {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidShard;
        const number = std.fmt.parseUnsigned(u32, text[0..slash], 10) catch return error.InvalidShard;
        const count = std.fmt.parseUnsigned(u32, text[slash + 1 ..], 10) catch return error.InvalidShard;
        if (count == 0 or number == 0 or number > count) return error.InvalidShard;
        return .{ .number = number, .count = count };
    }
};

/// How long the slowest tests take: lines of `<nanoseconds>\t<test name>`,
/// as a run with `-Dtest-times` writes them. Blank lines and lines starting
/// with `#` are skipped; a name given twice keeps its larger time.
pub const Weights = struct {
    map: std.StringHashMapUnmanaged(u64) = .empty,

    /// Parses `bytes`, which must outlive the result (names point into it).
    pub fn parse(gpa: Allocator, bytes: []const u8) (Allocator.Error || error{InvalidWeights})!Weights {
        var weights: Weights = .{};
        errdefer weights.deinit(gpa);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 or line[0] == '#') continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidWeights;
            const nanoseconds = std.fmt.parseUnsigned(u64, line[0..tab], 10) catch return error.InvalidWeights;
            const name = line[tab + 1 ..];
            if (name.len == 0) return error.InvalidWeights;
            const entry = try weights.map.getOrPut(gpa, name);
            if (!entry.found_existing or entry.value_ptr.* < nanoseconds) entry.value_ptr.* = nanoseconds;
        }
        return weights;
    }

    pub fn deinit(weights: *Weights, gpa: Allocator) void {
        weights.map.deinit(gpa);
    }
};

/// The indexes into `names` that `shard` runs, ascending (so a shard keeps
/// the binary's order). Caller frees.
pub fn select(gpa: Allocator, names: []const []const u8, shard: Shard, weights: ?*const Weights) Allocator.Error![]u32 {
    std.debug.assert(shard.number >= 1 and shard.number <= shard.count);
    const ours = shard.number - 1;
    const owner = try gpa.alloc(u32, names.len);
    defer gpa.free(owner);

    // The weighed tests, longest first (ties in the binary's order).
    var weighed: std.ArrayList(u32) = .empty;
    defer weighed.deinit(gpa);
    var unweighed_count: u32 = 0;
    for (names, 0..) |name, index| {
        const listed = if (weights) |list| list.map.contains(name) else false;
        if (listed) {
            try weighed.append(gpa, @intCast(index));
        } else {
            owner[index] = unweighed_count % shard.count;
            unweighed_count += 1;
        }
    }
    const Order = struct {
        names: []const []const u8,
        weights: *const Weights,
        fn longerFirst(order: @This(), left: u32, right: u32) bool {
            const left_ns = order.weights.map.get(order.names[left]).?;
            const right_ns = order.weights.map.get(order.names[right]).?;
            if (left_ns != right_ns) return left_ns > right_ns;
            return left < right;
        }
    };
    if (weights) |list| std.mem.sort(u32, weighed.items, Order{ .names = names, .weights = list }, Order.longerFirst);

    // Each to the shard with the least weighed time so far (the lowest
    // number on a tie).
    const loads = try gpa.alloc(u64, shard.count);
    defer gpa.free(loads);
    @memset(loads, 0);
    for (weighed.items) |index| {
        var lightest: u32 = 0;
        for (loads, 0..) |load, candidate| {
            if (load < loads[lightest]) lightest = @intCast(candidate);
        }
        loads[lightest] += weights.?.map.get(names[index]).?;
        owner[index] = lightest;
    }

    var picked: std.ArrayList(u32) = .empty;
    errdefer picked.deinit(gpa);
    for (owner, 0..) |shard_index, index| {
        if (shard_index == ours) try picked.append(gpa, @intCast(index));
    }
    return picked.toOwnedSlice(gpa);
}
