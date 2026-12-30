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

test "a part of n jobs runs every n-th shard from its own number, and the parts run each shard once" {
    // -Dtest-jobs=12 -Dtest-part=2/3: one of three CI jobs, four processes on its runner.
    const part = try Shard.parse("2/3");
    var held: [12]bool = undefined;
    for (&held, 1..) |*slot, number| slot.* = shard.inPart(part, @intCast(number));
    try expectEqualSlices(bool, &.{ false, true, false, false, true, false, false, true, false, false, true, false }, &held);
    var times: [12]u32 = @splat(0);
    for (1..4) |number| {
        const each: Shard = .{ .number = @intCast(number), .count = 3 };
        for (&times, 1..) |*count, shard_number| {
            if (shard.inPart(each, @intCast(shard_number))) count.* += 1;
        }
    }
    for (times) |count| try expectEqual(@as(u32, 1), count);
    // The whole binary is one part that holds every shard.
    for (1..5) |number| try testing.expect(shard.inPart(Shard.whole, @intCast(number)));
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
        const picked = try shard.select(testing.allocator, names, .{ .number = number, .count = count }, weights, .{});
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
    const second = try shard.select(testing.allocator, &ten, .{ .number = 2, .count = 3 }, null, .{});
    defer testing.allocator.free(second);
    try expectEqualSlices(u32, &.{ 1, 4, 7 }, second);
    try expectPartition(&ten, 3, null);
    try expectPartition(&ten, 1, null);
    // More shards than tests: some shards are empty, none is lost.
    try expectPartition(&ten, 16, null);
}

test "one shard is the whole binary in its order" {
    const all = try shard.select(testing.allocator, &ten, Shard.whole, null, .{});
    defer testing.allocator.free(all);
    try expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, all);
}

test "the slow tests a weights file names are dealt out first, longest first, to the lightest shard" {
    // Round-robin would give shard 1 all three (a, c and e: places 0, 2 and 4
    // of two shards).
    var weights = try Weights.parse(testing.allocator, "# measured\n900\ta\n800\tc\n100\te\n\n");
    defer weights.deinit(testing.allocator);
    const first = try shard.select(testing.allocator, &ten, .{ .number = 1, .count = 2 }, &weights, .{});
    defer testing.allocator.free(first);
    const second = try shard.select(testing.allocator, &ten, .{ .number = 2, .count = 2 }, &weights, .{});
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

test "the checked-in weights parse, and split the tests they name evenly: a GPU machine's, lavapipe's, WARP's and a Mac's" {
    for ([_][]const u8{ @embedFile("slow-tests.tsv"), @embedFile("slow-tests-lavapipe.tsv"), @embedFile("slow-tests-warp.tsv"), @embedFile("slow-tests-mac.tsv") }) |bytes| {
        try expectEvenSplit(bytes);
    }
}

/// `bytes` parses as weights, and its own names, dealt to four shards, leave
/// no shard more than the heaviest file over an even share.
fn expectEvenSplit(bytes: []const u8) !void {
    var weights = try Weights.parse(testing.allocator, bytes);
    defer weights.deinit(testing.allocator);
    try testing.expect(weights.map.count() > 0);

    // Its own names, alone, dealt to four shards: no shard carries more than
    // the heaviest file over an even share.
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(testing.allocator);
    var file_ns: std.StringHashMapUnmanaged(u64) = .empty;
    defer file_ns.deinit(testing.allocator);
    var total: u64 = 0;
    var entries = weights.map.iterator();
    while (entries.next()) |entry| {
        try names.append(testing.allocator, entry.key_ptr.*);
        total += entry.value_ptr.*;
        const file = try file_ns.getOrPutValue(testing.allocator, shard.fileOf(entry.key_ptr.*), 0);
        file.value_ptr.* += entry.value_ptr.*;
    }
    var longest: u64 = 0;
    var files_seen = file_ns.valueIterator();
    while (files_seen.next()) |ns| longest = @max(longest, ns.*);
    const count = 4;
    for (1..count + 1) |number| {
        const picked = try shard.select(testing.allocator, names.items, .{ .number = @intCast(number), .count = count }, &weights, .{});
        defer testing.allocator.free(picked);
        var load: u64 = 0;
        for (picked) |index| load += weights.map.get(names.items[index]).?;
        try testing.expect(load <= total / count + longest);
    }
}

const files = [_][]const u8{
    "editor.gate_tests.test.step one",
    "editor.gate_tests.test.step two",
    "editor.gate_tests.test.step three",
    "editor.other_tests.test.alone",
    "ops.small_tests.test.one",
    "ops.small_tests.test.two",
    "ops.small_tests.decltest.three",
    "core.test_0",
};

/// The shard that runs `index` of `names`, of `count`.
fn shardOf(names: []const []const u8, index: u32, count: u32, weights: ?*const Weights) !u32 {
    var number: u32 = 1;
    while (number <= count) : (number += 1) {
        const picked = try shard.select(testing.allocator, names, .{ .number = number, .count = count }, weights, .{});
        defer testing.allocator.free(picked);
        if (std.mem.indexOfScalar(u32, picked, index) != null) return number;
    }
    return error.TestNotDealt;
}

test "a file's tests share one shard, so a run they share is made once and not once a shard" {
    // gate7_tests' eighteen step tests read one run of the gate, made by the
    // first of them in a process: dealt one by one, every shard made it again.
    for ([_]u32{ 2, 3, 4, 16 }) |count| {
        try expectPartition(&files, count, null);
        const gate = try shardOf(&files, 0, count, null);
        try expectEqual(gate, try shardOf(&files, 1, count, null));
        try expectEqual(gate, try shardOf(&files, 2, count, null));
        const small = try shardOf(&files, 4, count, null);
        try expectEqual(small, try shardOf(&files, 5, count, null));
        try expectEqual(small, try shardOf(&files, 6, count, null));
    }
    // With no weights, the files go round-robin in the binary's order: gate,
    // other, small and core to shards 1, 2, 3 and 1 of three.
    const first = try shard.select(testing.allocator, &files, .{ .number = 1, .count = 3 }, null, .{});
    defer testing.allocator.free(first);
    try expectEqualSlices(u32, &.{ 0, 1, 2, 7 }, first);
}

test "a file is weighed by all its named tests together, and the heaviest files are dealt first" {
    // small_tests' 700 + 400 outweighs gate_tests' 1000: small goes first, to
    // shard 1, gate to shard 2; other and core, unweighed, round-robin.
    var weights = try Weights.parse(testing.allocator, "1000\teditor.gate_tests.test.step two\n700\tops.small_tests.test.one\n400\tops.small_tests.decltest.three\n");
    defer weights.deinit(testing.allocator);
    const first = try shard.select(testing.allocator, &files, .{ .number = 1, .count = 2 }, &weights, .{});
    defer testing.allocator.free(first);
    try expectEqualSlices(u32, &.{ 3, 4, 5, 6 }, first);
    try expectPartition(&files, 2, &weights);
    try expectPartition(&files, 5, &weights);
}

test "a weights line may name a whole file, which then weighs that and not its tests' lines" {
    // other_tests (a file line, 900) outweighs gate_tests (a test line, 800):
    // other goes to shard 1, gate to shard 2. small_tests' file line (100)
    // stands for the file, though one of its tests is named at 1000.
    var weights = try Weights.parse(testing.allocator, "900\teditor.other_tests\n800\teditor.gate_tests.test.step one\n100\tops.small_tests\n1000\tops.small_tests.test.one\n");
    defer weights.deinit(testing.allocator);
    const first = try shard.select(testing.allocator, &files, .{ .number = 1, .count = 2 }, &weights, .{});
    defer testing.allocator.free(first);
    // other (900) to 1, gate (800) to 2, small (100) to 2; core round-robin to 1.
    try expectEqualSlices(u32, &.{ 3, 7 }, first);
    try expectPartition(&files, 3, &weights);
}

test "with words, a shard runs the files in the words' order, and a file that holds none last" {
    // small is nearest, then core, then gate; other holds no word.
    const words = [_][]const u8{ "small_tests", "core.test", "editor.gate_tests.test" };
    const all = try shard.select(testing.allocator, &files, Shard.whole, null, .{ .first = &words });
    defer testing.allocator.free(all);
    try expectEqualSlices(u32, &.{ 4, 5, 6, 7, 0, 1, 2, 3 }, all);
}

test "with words, the nearest files are dealt first, each to the shard with the least so far, whatever they weigh" {
    // core (a second) to 1; other (20 ms, by no line of the weights) to 2; gate,
    // the heaviest, to 2, which had less; small, with no word, to 1.
    var weights = try Weights.parse(testing.allocator, "1000000000\tcore.test_0\n9000000000\teditor.gate_tests\n");
    defer weights.deinit(testing.allocator);
    const words = [_][]const u8{ "core.test", "other_tests", "gate_tests" };
    const first = try shard.select(testing.allocator, &files, .{ .number = 1, .count = 2 }, &weights, .{ .first = &words });
    defer testing.allocator.free(first);
    try expectEqualSlices(u32, &.{ 7, 4, 5, 6 }, first);
    const second = try shard.select(testing.allocator, &files, .{ .number = 2, .count = 2 }, &weights, .{ .first = &words });
    defer testing.allocator.free(second);
    try expectEqualSlices(u32, &.{ 3, 0, 1, 2 }, second);
}

test "a change's own tests run before every file, each dealt by itself, and the rest of their files where the words put them" {
    // gate's second test and small's last are the change's, and other is the nearest file. gate's
    // first takes nine seconds: it keeps its place, behind other.
    var weights = try Weights.parse(testing.allocator, "9000000000\teditor.gate_tests\n");
    defer weights.deinit(testing.allocator);
    const own = [_][]const u8{ files[1], files[6], "gone_tests.test.not in this binary" };
    const words = [_][]const u8{ "other_tests", "gate_tests" };
    const all = try shard.select(testing.allocator, &files, Shard.whole, &weights, .{ .own = &own, .first = &words });
    defer testing.allocator.free(all);
    try expectEqual(files.len, all.len);
    try expectEqualSlices(u32, &.{ 1, 6, 3 }, all[0..3]);

    // Two processes take one each.
    for ([_]u32{ 1, 2 }, [_]u32{ 1, 6 }) |number, mine| {
        const picked = try shard.select(testing.allocator, &files, .{ .number = number, .count = 2 }, &weights, .{ .own = &own, .first = &words });
        defer testing.allocator.free(picked);
        try expectEqual(mine, picked[0]);
    }

    // Without words the other files keep the binary's order.
    const alone = try shard.select(testing.allocator, &files, Shard.whole, null, .{ .own = &own });
    defer testing.allocator.free(alone);
    try expectEqualSlices(u32, &.{ 1, 6, 0 }, alone[0..3]);
}

test "a test has a name when somebody gave it words, and an unnamed block has none" {
    for ([_][]const u8{ "nav.mesh_tests.test.a hill is walked over", "probe.decltest.declared", "probe.test.test_0" }) |name| try std.testing.expect(shard.isNamed(name));
    for ([_][]const u8{ "nav.mesh_tests.test_0", "test_0" }) |name| try std.testing.expect(!shard.isNamed(name));
}
