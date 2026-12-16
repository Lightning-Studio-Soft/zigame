//! **The deterministic job system** (docs/SCALE.md → "The job system"):
//! a fixed pool of worker threads that runs one job at a time,
//! split into partitions **by index, never by who is free**.
//!
//! The contract that makes a multithreaded system stay on the simulation path
//! of a lockstep game:
//!
//! - `run(total, partitions, ctx, func)` calls `func(ctx, p, start, end)` once
//!   for every partition `p` of `[0, total)`. The ranges depend on `total` and
//!   `partitions` only (`range`), so they are the same with 1 thread or 8.
//! - A partition writes its OWN output — its slice of a result array, its own
//!   slot of a per-partition reduction — and never reads another partition's
//!   output. Which thread ran it, and when, cannot change what it wrote.
//! - A reduction is folded by the caller **in index order** after `run`
//!   returns (`jobs_tests.zig` holds a sum of floats bit-identical across
//!   thread counts). Never fold on the workers with an atomic: the order would
//!   be the scheduler's.
//!
//! `run` blocks until every partition is done, and the calling thread works
//! too, so a pool of one thread is the plain single-threaded loop — the
//! browser build (`builtin.single_threaded`) takes exactly that path with no
//! thread, no lock and no `Io` call at all.
//!
//! Locking goes through `std.Io.Mutex` / `std.Io.Condition` with the `Io` the
//! pool was built with (`std.Thread.Mutex` is gone on the pinned compiler —
//! `util/thread_pool.zig` says the same); workers park on a condition between
//! jobs rather than spin, so an idle pool costs nothing between frames.
const std = @import("std");
const builtin = @import("builtin");

/// The most threads a pool spawns by default: past eight the crowd's phases
/// are memory-bound, and a game's own threads want the rest.
pub const max_threads: u32 = 8;

/// A half-open index range of one partition.
pub const Range = struct {
    start: usize,
    end: usize,
};

/// Partition `partition` of `total` items split `partitions` ways: equal
/// ranges, the first `total % partitions` one item longer, tiling `total`
/// exactly. Pure — the same answer on every thread and every machine.
pub fn range(partition: u32, total: usize, partitions: u32) Range {
    if (partitions == 0) return .{ .start = 0, .end = 0 };
    const count: usize = partitions;
    const base = total / count;
    const extra = total % count;
    const index: usize = partition;
    const start = index * base + @min(index, extra);
    const length = base + @as(usize, if (index < extra) 1 else 0);
    return .{ .start = start, .end = start + length };
}

/// The partition item `index` falls in (the inverse of `range`).
pub fn partitionOf(index: usize, total: usize, partitions: u32) u32 {
    if (partitions == 0 or total == 0) return 0;
    const count: usize = partitions;
    const base = total / count;
    const extra = total % count;
    const long_items = extra * (base + 1);
    if (index < long_items) return @intCast(index / (base + 1));
    if (base == 0) return @intCast(count - 1);
    return @intCast(extra + (index - long_items) / base);
}

/// How many partitions `total` items make at about `grain` items each: at
/// least one. A grain of a few thousand keeps the per-partition overhead
/// (a lock-free counter step and one cache line) well under the work.
pub fn partitionsFor(total: usize, grain: usize) u32 {
    if (total == 0) return 1;
    const step = @max(grain, 1);
    const count = (total + step - 1) / step;
    return @intCast(@min(count, std.math.maxInt(u32)));
}

/// Threads a pool spawns when the host does not say: the logical processors,
/// capped at `max_threads`; one on a single-threaded target.
pub fn defaultThreadCount() u32 {
    if (builtin.single_threaded) return 1;
    const cores = std.Thread.getCpuCount() catch return 1;
    const count: u32 = std.math.cast(u32, cores) orelse max_threads;
    return @max(1, @min(count, max_threads));
}

/// One published job, type-erased.
const Job = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, partition: u32, start: usize, end: usize) void,
    total: usize,
    partitions: u32,
};

/// Everything the workers touch, at an address that does not move (the pool
/// handle is returned by value).
const Shared = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// Signalled when a job is published or the pool shuts down.
    work: std.Io.Condition = .init,
    /// Signalled when the last partition of a job finishes.
    done: std.Io.Condition = .init,
    /// Signalled when a worker leaves a job: `run` returns only once no
    /// worker still holds the job's context.
    idle: std.Io.Condition = .init,
    /// Bumped under `mutex` at every publish; a worker that sees it move
    /// takes the job.
    generation: u64 = 0,
    job: Job = undefined,
    /// The next partition to hand out (the only cross-thread traffic inside a
    /// job; which thread takes which index never reaches the result).
    next: std.atomic.Value(u32) = .init(0),
    /// Partitions not yet finished.
    remaining: std.atomic.Value(u32) = .init(0),
    /// Workers inside the current job.
    active: u32 = 0,
    shutdown: bool = false,
};

pub const Pool = struct {
    allocator: std.mem.Allocator,
    shared: *Shared,
    workers: []std.Thread,

    /// A pool of `threads` threads counting the caller: `1` spawns nothing and
    /// `run` is the plain loop; `8` spawns seven workers. A single-threaded
    /// build always gets `1`, whatever is asked.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, threads: u32) !Pool {
        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{ .io = io };
        // `std.Thread.spawn` is a compile error in a single-threaded build (the
        // browser game), so that branch never names it: the pool is the caller.
        if (builtin.single_threaded) {
            return .{ .allocator = allocator, .shared = shared, .workers = &.{} };
        }
        const workers = try allocator.alloc(std.Thread, @max(threads, 1) - 1);
        errdefer allocator.free(workers);
        var spawned: usize = 0;
        errdefer {
            shared.mutex.lockUncancelable(io);
            shared.shutdown = true;
            shared.work.broadcast(io);
            shared.mutex.unlock(io);
            for (workers[0..spawned]) |worker| worker.join();
        }
        while (spawned < workers.len) : (spawned += 1) {
            workers[spawned] = try std.Thread.spawn(.{}, workerLoop, .{shared});
        }
        return .{ .allocator = allocator, .shared = shared, .workers = workers };
    }

    /// Stop the workers and free the pool. No job may be running.
    pub fn deinit(self: *Pool) void {
        const shared = self.shared;
        if (!builtin.single_threaded and self.workers.len > 0) {
            shared.mutex.lockUncancelable(shared.io);
            shared.shutdown = true;
            shared.work.broadcast(shared.io);
            shared.mutex.unlock(shared.io);
            for (self.workers) |worker| worker.join();
        }
        if (self.workers.len > 0) self.allocator.free(self.workers);
        self.allocator.destroy(shared);
        self.* = undefined;
    }

    /// Threads that work on a job, the caller included.
    pub fn threadCount(self: *const Pool) u32 {
        return @intCast(self.workers.len + 1);
    }

    /// The `Io` the pool locks with — also the clock a caller times a job on.
    pub fn ioOf(self: *const Pool) std.Io {
        return self.shared.io;
    }

    /// Run `func(ctx, partition, start, end)` for every partition of
    /// `[0, total)` and return when all are done. `ctx` is a pointer; `func`
    /// takes it as its own type. See the module comment for what a partition
    /// may touch.
    pub fn run(self: *Pool, total: usize, partitions: u32, ctx: anytype, comptime func: anytype) void {
        const Ctx = @TypeOf(ctx);
        const Wrapper = struct {
            fn call(erased: *anyopaque, partition: u32, start: usize, end: usize) void {
                const typed: Ctx = @ptrCast(@alignCast(erased));
                func(typed, partition, start, end);
            }
        };
        self.runErased(.{ .ctx = @ptrCast(ctx), .call = Wrapper.call, .total = total, .partitions = partitions });
    }

    fn runErased(self: *Pool, job: Job) void {
        if (job.partitions == 0 or job.total == 0) return;
        const shared = self.shared;
        if (self.workers.len == 0) {
            // The single-threaded path: no lock, no thread, the same ranges.
            var partition: u32 = 0;
            while (partition < job.partitions) : (partition += 1) {
                const bounds = range(partition, job.total, job.partitions);
                job.call(job.ctx, partition, bounds.start, bounds.end);
            }
            return;
        }
        // Publish.
        shared.mutex.lockUncancelable(shared.io);
        shared.job = job;
        shared.next.store(0, .release);
        shared.remaining.store(job.partitions, .release);
        shared.generation +%= 1;
        shared.work.broadcast(shared.io);
        shared.mutex.unlock(shared.io);
        // Work alongside the workers.
        takePartitions(shared, job);
        // Wait for the last partition, then for every worker to have let go
        // of the job (a worker that woke late may still be reading it).
        shared.mutex.lockUncancelable(shared.io);
        while (shared.remaining.load(.acquire) > 0) shared.done.waitUncancelable(shared.io, &shared.mutex);
        while (shared.active > 0) shared.idle.waitUncancelable(shared.io, &shared.mutex);
        shared.mutex.unlock(shared.io);
    }

    /// Take partitions of `job` off the shared counter until none are left.
    /// Every finished partition is counted down; the one that reaches zero
    /// wakes the caller.
    fn takePartitions(shared: *Shared, job: Job) void {
        while (true) {
            const partition = shared.next.fetchAdd(1, .acq_rel);
            if (partition >= job.partitions) return;
            const bounds = range(partition, job.total, job.partitions);
            job.call(job.ctx, partition, bounds.start, bounds.end);
            if (shared.remaining.fetchSub(1, .acq_rel) == 1) {
                shared.mutex.lockUncancelable(shared.io);
                shared.done.signal(shared.io);
                shared.mutex.unlock(shared.io);
            }
        }
    }

    /// ⚠ A worker joins a job UNDER the mutex, and only while the job still
    /// has partitions outstanding. Copying the job after unlocking, or joining
    /// one whose last partition was already done, let a worker that woke late
    /// hold a finished job's context (a dead stack frame by then) and steal a
    /// partition index the NEXT publish had just reset — an out-of-bounds read
    /// on a `[]f32` of length 0 in the crowd's spatial hash on the first run
    /// (2026-09-28). With the check inside the lock, a caller cannot return
    /// (it waits for `active == 0`) while any worker holds its job, and cannot
    /// publish the next one before it returns.
    fn workerLoop(shared: *Shared) void {
        var seen: u64 = 0;
        while (true) {
            shared.mutex.lockUncancelable(shared.io);
            while (shared.generation == seen and !shared.shutdown) shared.work.waitUncancelable(shared.io, &shared.mutex);
            if (shared.shutdown) {
                shared.mutex.unlock(shared.io);
                return;
            }
            seen = shared.generation;
            const live = shared.remaining.load(.acquire) > 0;
            if (live) shared.active += 1;
            const job = shared.job;
            shared.mutex.unlock(shared.io);
            if (!live) continue;

            takePartitions(shared, job);

            shared.mutex.lockUncancelable(shared.io);
            shared.active -= 1;
            if (shared.active == 0) shared.idle.signal(shared.io);
            shared.mutex.unlock(shared.io);
        }
    }
};

test {
    _ = @import("jobs_tests.zig");
}
