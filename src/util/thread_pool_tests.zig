//! The worker pool, exercised on real threads.
//!
//! ⚠ These waited on `std.time.sleep`, which the pinned Zig has not got (and a
//! fixed sleep is a flake either way): every wait here is a bounded spin on the
//! condition it actually cares about, so the tests are as fast as the machine
//! and fail with a number rather than a hang.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const thread_pool_mod = @import("thread_pool.zig");
const blocking_io = @import("blocking_io.zig");

const TestPool = thread_pool_mod.ThreadPool(u32, u64);

fn squareTask(x: u32) u64 {
    return @as(u64, x) * @as(u64, x);
}

/// Spin (yielding) until `pool` reports nothing pending, or give up.
///
/// A worker crossing from the task queue to the completion queue is counted in
/// `in_flight` the whole way, so zero pending means every submitted task has
/// landed — no sleep long enough to "probably" be done.
fn drain(pool: *TestPool) !void {
    var spins: usize = 0;
    while (pool.pendingCount() > 0) : (spins += 1) {
        if (spins > 5_000_000) return error.PoolNeverDrained;
        std.Thread.yield() catch {};
    }
}

test "thread pool basic submit and poll" {
    var pool = try TestPool.init(blocking_io.io(), std.testing.allocator, 2, 16);
    defer pool.deinit();

    try expect(pool.submit(5, squareTask));
    try expect(pool.submit(7, squareTask));
    try drain(&pool);

    var results: [2]u64 = .{ 0, 0 };
    var count: usize = 0;
    while (pool.poll()) |completion| {
        try expect(count < results.len);
        results[count] = completion.result;
        count += 1;
    }

    try expectEqual(@as(usize, 2), count);
    // Results may arrive in any order
    var found_25 = false;
    var found_49 = false;
    for (results[0..count]) |r| {
        if (r == 25) found_25 = true;
        if (r == 49) found_49 = true;
    }
    try expect(found_25);
    try expect(found_49);
}

test "a pool handed back by value still has live workers" {
    // The pool is a HANDLE: `init` returns it by value and callers store it in
    // their own struct (`VolumetricChunkManager.init` does). The workers used
    // to hold `&self` of the local inside `init`, so every one of them wrote
    // through a dead stack frame from the first submit. Building it behind a
    // function and moving it twice is what that defect looks like from outside.
    var pool = try makePool();
    var moved = pool;
    pool = undefined;
    defer moved.deinit();

    try expect(moved.submit(9, squareTask));
    try drain(&moved);
    const completion = moved.poll() orelse return error.NoCompletion;
    try expectEqual(@as(u64, 81), completion.result);
    try expect(moved.poll() == null);
}

fn makePool() !TestPool {
    return TestPool.init(blocking_io.io(), std.testing.allocator, 2, 16);
}

test "thread pool cancel discards pending" {
    var pool = try TestPool.init(blocking_io.io(), std.testing.allocator, 1, 32);
    defer pool.deinit();

    // Fill queue with tasks
    for (0..10) |i| {
        _ = pool.submit(@intCast(i), squareTask);
    }

    // Cancel all
    pool.cancelAll();
    try drain(&pool);

    // Poll — at most the one that was already in flight when cancel happened
    // survives; the other nine were dropped from the queue.
    var count: usize = 0;
    while (pool.poll()) |_| {
        count += 1;
    }
    try expect(count <= 1);
}

test "thread pool pending count" {
    var pool = try TestPool.init(blocking_io.io(), std.testing.allocator, 1, 32);
    defer pool.deinit();

    // One worker, so the queue is the only place three tasks can be. The count
    // is queued + in flight, and it never reads zero while work is outstanding
    // — the number a streamer throttles on.
    _ = pool.submit(1, squareTask);
    _ = pool.submit(2, squareTask);
    _ = pool.submit(3, squareTask);
    try expect(pool.pendingCount() > 0);

    try drain(&pool);
    try expectEqual(@as(u32, 0), pool.pendingCount());

    var count: usize = 0;
    while (pool.poll()) |_| count += 1;
    try expectEqual(@as(usize, 3), count);
}

test "a full queue refuses work rather than growing" {
    // Bounded on purpose: a backlog a chunk streamer cannot keep up with is a
    // frame-rate decision, not an allocation. One worker and a capacity of two,
    // with the first task blocked, so the queue is provably full.
    var pool = try TestPool.init(blocking_io.io(), std.testing.allocator, 1, 2);
    defer pool.deinit();

    started.store(0, .release);
    blocked.store(true, .release);
    defer blocked.store(false, .release);
    try expect(pool.submit(1, blockingTask));

    // Wait for the worker to have taken it, so the two queue slots are ours.
    var spins: usize = 0;
    while (started.load(.acquire) == 0) : (spins += 1) {
        if (spins > 5_000_000) return error.WorkerNeverStarted;
        std.Thread.yield() catch {};
    }

    try expect(pool.submit(2, squareTask));
    try expect(pool.submit(3, squareTask));
    try expect(!pool.submit(4, squareTask)); // full: refused, not grown

    blocked.store(false, .release);
    try drain(&pool);
}

var blocked = std.atomic.Value(bool).init(false);
var started = std.atomic.Value(u32).init(0);

fn blockingTask(x: u32) u64 {
    _ = started.fetchAdd(1, .release);
    var spins: usize = 0;
    while (blocked.load(.acquire)) : (spins += 1) {
        if (spins > 5_000_000) break;
        std.Thread.yield() catch {};
    }
    return @as(u64, x) * @as(u64, x);
}
