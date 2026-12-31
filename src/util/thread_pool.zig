/// Thread pool — fixed-size worker pool for async chunk generation.
///
/// FVoxelTaskContext concept:
/// - Fixed number of worker threads
/// - Tasks are submitted via a thread-safe queue
/// - Results are polled from a completion queue
/// - Supports cancellation via generation counter
///
/// ⚠ **This file had never been compiled** until 2026-09-06: `util/thread_pool_tests.zig`
/// was in no test root, and `ThreadPool` is generic, so nothing in the tree ever
/// instantiated it either — `zig build test:all` was green over a file naming a
/// `std.ArrayDeque` that does not exist on the pinned compiler and spawning
/// workers on a pointer to a local (docs/TESTING.md -> "A test file nobody
/// imports"). Both are fixed below; the queues are `std.Deque` and the workers
/// point at heap state with a stable address.
const std = @import("std");

/// A unit of work to be executed by a worker thread.
pub fn Task(comptime Context: type, comptime Result: type) type {
    return struct {
        /// User-provided context for the task.
        context: Context,
        /// Generation counter — if pool generation has advanced past this, discard result.
        generation: u64,
        /// The function to execute.
        func: *const fn (Context) Result,
    };
}

/// Completed task result.
pub fn Completion(comptime Context: type, comptime Result: type) type {
    return struct {
        context: Context,
        result: Result,
        generation: u64,
    };
}

/// Fixed-size thread pool with typed task/result queues.
///
/// ⚠ Locking goes through `std.Io` (`std.Io.Mutex` / `std.Io.Condition`):
/// `std.Thread.Mutex` is gone on the pinned compiler, and every lock, unlock,
/// wait and signal now takes the `Io` the pool was built with. The
/// uncancelable variants are the ones a worker wants — a cancelled lock inside
/// a worker loop has nowhere to report to.
pub fn ThreadPool(comptime Context: type, comptime Result: type) type {
    const TaskType = Task(Context, Result);
    const CompletionType = Completion(Context, Result);

    return struct {
        const Self = @This();

        /// **Everything a worker touches, at an address that does not move.**
        ///
        /// `init` used to spawn its workers with `&self` — a pointer to the
        /// local it was about to RETURN BY VALUE — so every worker locked a
        /// mutex and pushed into a queue that belonged to a dead stack frame
        /// the moment a caller stored the pool anywhere
        /// (`VolumetricChunkManager.init` does exactly that). Heap state keeps
        /// the handle below free to move.
        const Shared = struct {
            /// The `Io` every lock, wait and signal below goes through.
            io: std.Io,
            /// Current generation — incremented on cancel_all(). Tasks from older generations are discarded.
            generation: std.atomic.Value(u64),
            /// Signals workers to exit.
            shutdown: std.atomic.Value(bool),
            /// Number of tasks currently being processed by workers.
            in_flight: std.atomic.Value(u32),

            // Task queue (producer: submit, consumer: workers)
            task_queue: std.Deque(TaskType),
            task_mutex: std.Io.Mutex,
            task_cond: std.Io.Condition,

            // Completion queue (producer: workers, consumer: poll)
            completion_queue: std.Deque(CompletionType),
            completion_mutex: std.Io.Mutex,
            /// How many tasks there can be from `submit` until their result is polled: a full queue and one
            /// with each worker. The completion queue has room for them all.
            most: usize,
        };

        shared: *Shared,
        threads: []std.Thread,
        allocator: std.mem.Allocator,

        /// Initialize the thread pool with `num_threads` workers and a queue capacity.
        ///
        /// The queues are **bounded**: `submit` answers false rather than
        /// growing, which is what a chunk streamer wants (a backlog it cannot
        /// keep up with is a frame-rate decision, not an allocation).
        pub fn init(io: std.Io, allocator: std.mem.Allocator, num_threads: u32, queue_capacity: u32) !Self {
            const shared = try allocator.create(Shared);
            errdefer allocator.destroy(shared);

            shared.* = .{
                .io = io,
                .generation = std.atomic.Value(u64).init(0),
                .shutdown = std.atomic.Value(bool).init(false),
                .in_flight = std.atomic.Value(u32).init(0),
                .task_queue = try std.Deque(TaskType).initCapacity(allocator, queue_capacity),
                .task_mutex = .init,
                .task_cond = .init,
                .completion_queue = try std.Deque(CompletionType).initCapacity(allocator, queue_capacity + num_threads),
                .completion_mutex = .init,
                .most = queue_capacity + num_threads,
            };
            errdefer {
                shared.task_queue.deinit(allocator);
                shared.completion_queue.deinit(allocator);
            }

            const threads = try allocator.alloc(std.Thread, num_threads);
            errdefer allocator.free(threads);

            // Spawn workers. A spawn that fails leaves the ones already
            // running, so they are told to stop and joined before the error
            // goes out.
            var spawned: usize = 0;
            errdefer {
                shared.shutdown.store(true, .release);
                shared.task_mutex.lockUncancelable(shared.io);
                shared.task_cond.broadcast(shared.io);
                shared.task_mutex.unlock(shared.io);
                for (threads[0..spawned]) |thread| thread.join();
            }
            while (spawned < threads.len) : (spawned += 1) {
                threads[spawned] = try std.Thread.spawn(.{}, workerLoop, .{shared});
            }

            return .{ .shared = shared, .threads = threads, .allocator = allocator };
        }

        /// Submit a task to the pool. Returns false if the queue is full, or if so many results wait to be
        /// polled that this one could find no room: every task that is taken hands its result in.
        pub fn submit(self: *Self, context: Context, func: *const fn (Context) Result) bool {
            self.shared.task_mutex.lockUncancelable(self.shared.io);
            defer self.shared.task_mutex.unlock(self.shared.io);
            // The workers' first: one that hands its result in meanwhile counts twice then, and not never.
            const working = self.shared.in_flight.load(.acquire);
            if (self.shared.task_queue.len + working + self.completedCount() >= self.shared.most) return false;

            const gen = self.shared.generation.load(.acquire);
            self.shared.task_queue.pushBackBounded(.{
                .context = context,
                .generation = gen,
                .func = func,
            }) catch return false;

            self.shared.task_cond.signal(self.shared.io);
            return true;
        }

        /// Poll for completed tasks. Returns null if none available.
        pub fn poll(self: *Self) ?CompletionType {
            self.shared.completion_mutex.lockUncancelable(self.shared.io);
            defer self.shared.completion_mutex.unlock(self.shared.io);
            return self.shared.completion_queue.popFront();
        }

        /// Cancel all pending tasks by advancing the generation.
        /// In-flight tasks will still complete but their results will be discarded by poll().
        pub fn cancelAll(self: *Self) void {
            _ = self.shared.generation.fetchAdd(1, .release);
            // Clear pending tasks
            self.shared.task_mutex.lockUncancelable(self.shared.io);
            defer self.shared.task_mutex.unlock(self.shared.io);
            while (self.shared.task_queue.popFront()) |_| {}
        }

        fn completedCount(self: *Self) usize {
            self.shared.completion_mutex.lockUncancelable(self.shared.io);
            defer self.shared.completion_mutex.unlock(self.shared.io);
            return self.shared.completion_queue.len;
        }

        /// Number of pending + in-flight tasks. None: every result there will be can be polled.
        pub fn pendingCount(self: *Self) u32 {
            self.shared.task_mutex.lockUncancelable(self.shared.io);
            const queued: u32 = @intCast(self.shared.task_queue.len);
            self.shared.task_mutex.unlock(self.shared.io);
            return queued + self.shared.in_flight.load(.acquire);
        }

        /// Shutdown the pool and join all worker threads.
        pub fn deinit(self: *Self) void {
            // Signal shutdown
            self.shared.shutdown.store(true, .release);

            // Wake all workers
            self.shared.task_mutex.lockUncancelable(self.shared.io);
            self.shared.task_cond.broadcast(self.shared.io);
            self.shared.task_mutex.unlock(self.shared.io);

            // Join
            for (self.threads) |thread| {
                thread.join();
            }

            self.shared.task_queue.deinit(self.allocator);
            self.shared.completion_queue.deinit(self.allocator);
            self.allocator.destroy(self.shared);
            self.allocator.free(self.threads);
            self.* = undefined;
        }

        fn workerLoop(shared: *Shared) void {
            while (true) {
                // Wait for a task
                shared.task_mutex.lockUncancelable(shared.io);
                while (shared.task_queue.len == 0 and !shared.shutdown.load(.acquire)) {
                    shared.task_cond.waitUncancelable(shared.io, &shared.task_mutex);
                }

                if (shared.shutdown.load(.acquire)) {
                    shared.task_mutex.unlock(shared.io);
                    return;
                }

                const task = shared.task_queue.popFront() orelse {
                    shared.task_mutex.unlock(shared.io);
                    continue;
                };
                // Counted as in flight BEFORE the queue lock goes: otherwise a
                // task is in neither number for an instant and `pendingCount`
                // reads zero with work still to do.
                _ = shared.in_flight.fetchAdd(1, .release);
                shared.task_mutex.unlock(shared.io);
                // And until its result is in the other queue, or is dropped.
                defer _ = shared.in_flight.fetchSub(1, .release);

                // Check if task is still valid (not cancelled)
                const current_gen = shared.generation.load(.acquire);
                if (task.generation < current_gen) continue;

                // Execute
                const result = task.func(task.context);

                // Check generation again after execution
                const final_gen = shared.generation.load(.acquire);
                if (task.generation < final_gen) {
                    continue; // Result is stale, discard
                }

                // Push completion
                shared.completion_mutex.lockUncancelable(shared.io);
                shared.completion_queue.pushBackBounded(.{
                    .context = task.context,
                    .result = result,
                    .generation = task.generation,
                }) catch unreachable; // `submit` keeps it a place.
                shared.completion_mutex.unlock(shared.io);
            }
        }
    };
}

test {
    _ = @import("thread_pool_tests.zig");
}
