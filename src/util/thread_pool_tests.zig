//! The worker pool, exercised on real threads.
//!
//! ⚠ These waited on `std.time.sleep`, which the pinned Zig has not got (and a
//! fixed sleep is a flake either way): every wait here spins on the condition
//! it actually cares about, with no deadline and no cap on the spins (a count
//! of spins is a clock too), so the tests are as fast as the machine and a
//! wait that never ends is a hang CI's hang stop names.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const thread_pool_mod = @import("thread_pool.zig");
const blocking_io = @import("blocking_io.zig");
const Patience = @import("../harness/patience.zig").Patience;

const TestPool = thread_pool_mod.ThreadPool(u32, u64);

fn squareTask(x: u32) u64 {
    return @as(u64, x) * @as(u64, x);
}

/// Spin (yielding) until `pool` reports nothing pending.
///
/// A worker crossing from the task queue to the completion queue is counted in
/// `in_flight` the whole way, so zero pending means every submitted task has
/// landed — no sleep long enough to "probably" be done.
fn drain(pool: *TestPool) void {
    var patience: Patience = .start(std.testing.io, "the pool to drain");
    while (pool.pendingCount() > 0) {
        if (patience.due()) std.debug.print("  {d} pending\n", .{pool.pendingCount()});
        std.Thread.yield() catch {};
    }
}

test "thread pool basic submit and poll" {
    var pool = try TestPool.init(blocking_io.io(), std.testing.allocator, 2, 16);
    defer pool.deinit();

    try expect(pool.submit(5, squareTask));
    try expect(pool.submit(7, squareTask));
    drain(&pool);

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

test "a task is pending until its result can be polled" {
    var pool = try TestPool.init(blocking_io.io(), std.testing.allocator, 1, 4);
    defer pool.deinit();
    defer blocked.store(false, .release);
    try startBlocked(&pool, 3);
    {
        // As long as this is held the worker can't hand its result in.
        const shared = pool.shared;
        shared.completion_mutex.lockUncancelable(shared.io);
        defer shared.completion_mutex.unlock(shared.io);
        blocked.store(false, .release);
        for (0..20_000) |_| {
            try expectEqual(@as(u32, 1), pool.pendingCount());
            std.Thread.yield() catch {};
        }
    }
    drain(&pool);
    try expectEqual(@as(u64, 9), pool.poll().?.result);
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
    drain(&moved);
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
    drain(&pool);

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

    drain(&pool);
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

    defer blocked.store(false, .release);
    // The two queue slots are ours.
    try startBlocked(&pool, 1);
    try expect(pool.submit(2, squareTask));
    try expect(pool.submit(3, squareTask));
    try expect(!pool.submit(4, squareTask)); // full: refused, not grown

    blocked.store(false, .release);
    drain(&pool);
    // The three results have all the room there is: they wait, and nothing is taken that could push one out.
    try expect(!pool.submit(5, squareTask));
    for ([_]u64{ 1, 4, 9 }) |result| try expectEqual(result, pool.poll().?.result);
    try expect(pool.poll() == null);
    try expect(pool.submit(5, squareTask));
    drain(&pool);
    try expectEqual(@as(u64, 25), pool.poll().?.result);
}

var blocked = std.atomic.Value(bool).init(false);
var started = std.atomic.Value(u32).init(0);

/// Give `pool`'s one worker a task it is held up by, and wait until it has it.
fn startBlocked(pool: *TestPool, x: u32) !void {
    started.store(0, .release);
    blocked.store(true, .release);
    try expect(pool.submit(x, blockingTask));
    var patience: Patience = .start(std.testing.io, "the worker to take the blocking task");
    while (started.load(.acquire) == 0) {
        _ = patience.due();
        std.Thread.yield() catch {};
    }
}

/// Held until the test lets it go (its `defer` does on every path): a task
/// that gave up on its own could free the queue before the test filled it.
fn blockingTask(x: u32) u64 {
    _ = started.fetchAdd(1, .release);
    while (blocked.load(.acquire)) std.Thread.yield() catch {};
    return @as(u64, x) * @as(u64, x);
}
