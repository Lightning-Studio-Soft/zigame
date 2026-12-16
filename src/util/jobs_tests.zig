//! The deterministic job system, on real threads (docs/SCALE.md → "The job
//! system"). Every wait here is on the pool's own completion, never a sleep.
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("jobs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// A partition writes its own slice of `out` and records which thread ran it.
const Fill = struct {
    out: []u64,
    ran_by: []std.Thread.Id,

    fn run(self: *Fill, partition: u32, start: usize, end: usize) void {
        for (start..end) |index| self.out[index] = @as(u64, index) * 3 + partition;
        self.ran_by[partition] = std.Thread.getCurrentId();
    }
};

test "partitions are by index, never by who is free: every item once, in its own range" {
    const total: usize = 100_003;
    const out = try allocator.alloc(u64, total);
    defer allocator.free(out);
    @memset(out, std.math.maxInt(u64));
    const partitions = jobs.partitionsFor(total, 4096);
    try expectEqual(@as(u32, 25), partitions);
    const ran_by = try allocator.alloc(std.Thread.Id, partitions);
    defer allocator.free(ran_by);

    var pool = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    var fill = Fill{ .out = out, .ran_by = ran_by };
    pool.run(total, partitions, &fill, Fill.run);

    for (out, 0..) |value, index| {
        const partition = jobs.partitionOf(index, total, partitions);
        try expectEqual(@as(u64, index) * 3 + partition, value);
    }
    // The ranges tile `total` exactly: the last partition ends at the end.
    try expectEqual(total, jobs.range(partitions - 1, total, partitions).end);
    try expectEqual(@as(usize, 0), jobs.range(0, total, partitions).start);
}

test "a per-partition reduction merged in index order is the same on 1, 3 and 8 threads" {
    const Sum = struct {
        values: []const f32,
        partial: []f64,

        fn run(self: *@This(), partition: u32, start: usize, end: usize) void {
            var acc: f64 = 0;
            for (self.values[start..end]) |value| acc += value;
            self.partial[partition] = acc;
        }
    };
    const total: usize = 50_000;
    const values = try allocator.alloc(f32, total);
    defer allocator.free(values);
    var rng = std.Random.DefaultPrng.init(9);
    for (values) |*value| value.* = rng.random().float(f32) * 1000 - 500;
    const partitions = jobs.partitionsFor(total, 1000);

    var results: [3]f64 = undefined;
    for ([_]u32{ 1, 3, 8 }, 0..) |threads, run| {
        var pool = try jobs.Pool.init(allocator, std.testing.io, threads);
        defer pool.deinit();
        const partial = try allocator.alloc(f64, partitions);
        defer allocator.free(partial);
        var sum = Sum{ .values = values, .partial = partial };
        pool.run(total, partitions, &sum, Sum.run);
        var folded: f64 = 0;
        for (partial) |part| folded += part;
        results[run] = folded;
    }
    // Bit-identical, not approximately equal: the fold order is the index order.
    try expectEqual(@as(u64, @bitCast(results[0])), @as(u64, @bitCast(results[1])));
    try expectEqual(@as(u64, @bitCast(results[0])), @as(u64, @bitCast(results[2])));
}

test "the workers really run: with 4 threads and enough partitions, more than one thread id appears" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const total: usize = 4_000_000;
    const out = try allocator.alloc(u64, total);
    defer allocator.free(out);
    const partitions: u32 = 64;
    const ran_by = try allocator.alloc(std.Thread.Id, partitions);
    defer allocator.free(ran_by);
    var pool = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    try expectEqual(@as(u32, 4), pool.threadCount());
    var fill = Fill{ .out = out, .ran_by = ran_by };
    // Several runs: a worker that was still parking on the first one gets a
    // second chance, and the pool must be reusable anyway.
    var distinct: usize = 1;
    for (0..4) |_| {
        pool.run(total, partitions, &fill, Fill.run);
        var seen: [64]std.Thread.Id = undefined;
        var count: usize = 0;
        for (ran_by) |id| {
            var known = false;
            for (seen[0..count]) |other| known = known or other == id;
            if (!known) {
                seen[count] = id;
                count += 1;
            }
        }
        distinct = @max(distinct, count);
    }
    try expect(distinct > 1);
}

test "a worker that wakes late never touches a finished job: many short jobs, each on its own stack frame" {
    // The race the first crowd run found (jobs.zig, `workerLoop`): job A is
    // finished by the caller before a worker even wakes; the worker then
    // copies A's context (a dead frame) and steals a partition index job B
    // has just reset. Hundreds of tiny jobs whose contexts are fresh locals
    // each time, checked for exactly their own writes, is what it looks like
    // from outside; a stale call writes through garbage and either faults or
    // leaves a slot unwritten.
    var pool = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    const Tiny = struct {
        out: [8]u64,
        tag: u64,
        fn run(self: *@This(), partition: u32, start: usize, end: usize) void {
            for (start..end) |index| self.out[index] = self.tag + partition;
        }
    };
    var round: u64 = 1;
    while (round <= 400) : (round += 1) {
        var tiny = Tiny{ .out = @splat(0), .tag = round * 1000 };
        pool.run(8, 8, &tiny, Tiny.run);
        for (tiny.out, 0..) |value, index| try expectEqual(round * 1000 + index, value);
    }
}

test "one thread is the caller alone, and a pool of one is the single-threaded path" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 1);
    defer pool.deinit();
    try expectEqual(@as(u32, 1), pool.threadCount());
    const out = try allocator.alloc(u64, 10);
    defer allocator.free(out);
    const ran_by = try allocator.alloc(std.Thread.Id, 3);
    defer allocator.free(ran_by);
    var fill = Fill{ .out = out, .ran_by = ran_by };
    pool.run(10, 3, &fill, Fill.run);
    for (ran_by) |id| try expectEqual(std.Thread.getCurrentId(), id);
    // Nothing to do is fine too.
    pool.run(0, 3, &fill, Fill.run);
    pool.run(10, 0, &fill, Fill.run);
}

test "the default thread count is at least one and at most the cap" {
    const threads = jobs.defaultThreadCount();
    try expect(threads >= 1);
    try expect(threads <= jobs.max_threads);
    if (builtin.single_threaded) try expectEqual(@as(u32, 1), threads);
}
