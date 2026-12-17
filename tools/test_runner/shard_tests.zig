//! The split of a test binary into shards (`shard.zig`), without a process.
const std = @import("std");
const shard = @import("shard.zig");

const testing = std.testing;
const expectEqual = testing.expectEqual;
const expectEqualSlices = testing.expectEqualSlices;
const expectError = testing.expectError;

const Shard = shard.Shard;
const Weights = shard.Weights;

test "a shard reads as i/n counted from one" {
    try expectEqual(Shard{ .number = 3, .count = 8 }, try Shard.parse("3/8"));
    try expectEqual(Shard.whole, try Shard.parse("1/1"));
    for ([_][]const u8{ "0/4", "5/4", "1/0", "3", "/4", "a/4", "1/4/2", "", "-1/4" }) |text| {
        try expectError(error.InvalidShard, Shard.parse(text));
    }
}

/// Every test lands in exactly one of `count` shards, and the shards' sizes
/// add up to the binary's.
fn expectPartition(names: []const []const u8, count: u32, weights: ?*const Weights) !void {
    const seen = try testing.allocator.alloc(u32, names.len);
    defer testing.allocator.free(seen);
    @memset(seen, 0);
    var total: usize = 0;
    var number: u32 = 1;
    while (number <= count) : (number += 1) {
        const picked = try shard.select(testing.allocator, names, .{ .number = number, .count = count }, weights);
        defer testing.allocator.free(picked);
        for (picked, 0..) |index, place| {
            seen[index] += 1;
            // Ascending: a shard keeps the binary's order.
            if (place > 0) try testing.expect(picked[place - 1] < index);
        }
        total += picked.len;
    }
    try expectEqual(names.len, total);
    for (seen) |times| try expectEqual(@as(u32, 1), times);
}

const ten = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" };

test "with no weights the shards deal the tests round-robin" {
    const second = try shard.select(testing.allocator, &ten, .{ .number = 2, .count = 3 }, null);
    defer testing.allocator.free(second);
    try expectEqualSlices(u32, &.{ 1, 4, 7 }, second);
    try expectPartition(&ten, 3, null);
    try expectPartition(&ten, 1, null);
    // More shards than tests: some shards are empty, none is lost.
    try expectPartition(&ten, 16, null);
}

test "one shard is the whole binary in its order" {
    const all = try shard.select(testing.allocator, &ten, Shard.whole, null);
    defer testing.allocator.free(all);
    try expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, all);
}

test "the slow tests a weights file names are dealt out first, longest first, to the lightest shard" {
    // Round-robin would give shard 1 all three (a, c and e: places 0, 2 and 4
    // of two shards).
    var weights = try Weights.parse(testing.allocator, "# measured\n900\ta\n800\tc\n100\te\n\n");
    defer weights.deinit(testing.allocator);
    const first = try shard.select(testing.allocator, &ten, .{ .number = 1, .count = 2 }, &weights);
    defer testing.allocator.free(first);
    const second = try shard.select(testing.allocator, &ten, .{ .number = 2, .count = 2 }, &weights);
    defer testing.allocator.free(second);
    // a (900) to shard 1, c (800) to shard 2, e (100) to shard 2 (800 < 900);
    // the other seven round-robin: b f h j to 1, d g i to 2.
    try expectEqualSlices(u32, &.{ 0, 1, 5, 7, 9 }, first);
    try expectEqualSlices(u32, &.{ 2, 3, 4, 6, 8 }, second);
    try expectPartition(&ten, 2, &weights);
    try expectPartition(&ten, 4, &weights);
}

test "a weights file names a test it does not know without harm, keeps a name's larger time, and refuses a malformed line" {
    var weights = try Weights.parse(testing.allocator, "5\tgone\r\n7\ta\n3\ta\n");
    defer weights.deinit(testing.allocator);
    try expectEqual(@as(u64, 7), weights.map.get("a").?);
    try expectPartition(&ten, 3, &weights);
    try expectError(error.InvalidWeights, Weights.parse(testing.allocator, "12 a\n"));
    try expectError(error.InvalidWeights, Weights.parse(testing.allocator, "x\ta\n"));
    try expectError(error.InvalidWeights, Weights.parse(testing.allocator, "4\t\n"));
}

test "the checked-in weights parse, and split the tests they name evenly" {
    var weights = try Weights.parse(testing.allocator, @embedFile("slow-tests.tsv"));
    defer weights.deinit(testing.allocator);
    try testing.expect(weights.map.count() > 0);

    // Its own names, alone, dealt to four shards: no shard carries more than
    // the longest test over an even share.
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(testing.allocator);
    var total: u64 = 0;
    var longest: u64 = 0;
    var entries = weights.map.iterator();
    while (entries.next()) |entry| {
        try names.append(testing.allocator, entry.key_ptr.*);
        total += entry.value_ptr.*;
        longest = @max(longest, entry.value_ptr.*);
    }
    const count = 4;
    for (1..count + 1) |number| {
        const picked = try shard.select(testing.allocator, names.items, .{ .number = @intCast(number), .count = count }, &weights);
        defer testing.allocator.free(picked);
        var load: u64 = 0;
        for (picked) |index| load += weights.map.get(names.items[index]).?;
        try testing.expect(load <= total / count + longest);
    }
}
