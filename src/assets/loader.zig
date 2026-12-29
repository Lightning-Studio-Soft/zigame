//! **The background loader**: worker threads that run decode jobs off the
//! frame (docs/ASSETS.md → "Loading in the background").
//!
//! A job is an intrusive node its owner embeds in its own struct (the asset
//! cache's `LoadJob`), so the loader never allocates for one and never knows
//! what it decodes. The owner `submit`s it, a worker calls `run` with the
//! worker's own `std.Io` (the process-wide blocking one is single-caller,
//! `util/blocking_io.zig`), and the finished node waits on the done list until
//! the owner's frame takes it with `takeDone` — so every GPU upload, every
//! cache insert and every pointer a frame hands out happens on the owner's
//! thread, between frames.
//!
//! **The asset cache runs several workers** (`workersFor`): a scene asks for
//! its models and textures all at once, and decoding them one after another
//! left a newly opened game on placeholders for as long as they all took
//! together. Jobs start in the order they were queued and may finish in any.
//! The sky has a loader of its own with one worker.
//!
//! **`claim` is the synchronous door.** A host that must not see a placeholder
//! (a screenshot, a test, `bench`, a replay) claims the job it is waiting for:
//! a job still queued is taken off the queue and run right there on the
//! caller's thread, a job the worker is running is waited for, a finished one
//! is simply taken. Either way the caller owns it afterwards and nothing is
//! decoded twice.
//!
//! Core tier (no GPU): what runs in a job is the owner's business. A build
//! without threads (the web game) has no loader at all — `create`
//! answers `error.Unavailable` and the owner stays synchronous.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// Whether this build can run a loader thread at all.
pub const available = !builtin.single_threaded;

/// One unit of work, embedded in the struct that holds it (recover that struct
/// with `@fieldParentPtr`). Every field but `run` is the loader's.
pub const Job = struct {
    /// The work. Called exactly once, on the loader's thread or — through
    /// `claim` — on the caller's, with that thread's `std.Io`.
    run: *const fn (job: *Job, io: std.Io) void,
    /// Written through `become`, and read under the loader's lock or through `isIdle`.
    state: State = .idle,
    next: ?*Job = null,

    pub const State = enum(u8) { idle, queued, running, done };

    /// Whether no loader has it: never submitted, or taken back. For the thread that
    /// submits it and takes it back, without the lock: a worker may write `running` or
    /// `done` meanwhile, but `idle` is only ever that thread's own word.
    pub fn isIdle(self: *const Job) bool {
        return @atomicLoad(State, &self.state, .monotonic) == .idle;
    }

    fn become(self: *Job, state: State) void {
        @atomicStore(State, &self.state, state, .monotonic);
    }
};

/// The most workers a loader runs: a decoded 4K texture and its chain is 85 MB,
/// and each worker holds one.
pub const max_workers = 4;

/// How many workers decode a game's assets on a machine with `cores`: half of
/// them, for the frame keeps going meanwhile.
pub fn workersFor(cores: usize) usize {
    return std.math.clamp(cores / 2, 1, max_workers);
}

pub const Loader = struct {
    allocator: Allocator,
    /// The `Io` of every lock below. A worker reads files through its own.
    threaded: std.Io.Threaded,
    io: std.Io,
    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    /// Signalled when a job is queued, broadcast when the loader stops.
    wake: std.Io.Condition = .init,
    /// Broadcast when a worker finishes a job (`claim` waits on it).
    finished: std.Io.Condition = .init,
    queue: List = .{},
    done: List = .{},
    /// Jobs a worker is running now.
    running: usize = 0,
    stopping: bool = false,
    /// `thread_count` workers, joined by `stop`.
    threads: [max_workers]std.Thread = undefined,
    thread_count: usize = 0,
    /// Jobs the workers have finished, ever (tests and the perf numbers).
    completed: u64 = 0,

    /// A singly linked FIFO of jobs.
    const List = struct {
        head: ?*Job = null,
        tail: ?*Job = null,
        len: usize = 0,

        fn push(self: *List, job: *Job) void {
            job.next = null;
            if (self.tail) |tail| tail.next = job else self.head = job;
            self.tail = job;
            self.len += 1;
        }

        fn pop(self: *List) ?*Job {
            const job = self.head orelse return null;
            self.head = job.next;
            if (self.head == null) self.tail = null;
            job.next = null;
            self.len -= 1;
            return job;
        }

        fn pushFirst(self: *List, job: *Job) void {
            job.next = self.head;
            self.head = job;
            if (self.tail == null) self.tail = job;
            self.len += 1;
        }

        /// Take `job` out of the list; false when it is not in it.
        fn remove(self: *List, job: *Job) bool {
            var previous: ?*Job = null;
            var cursor = self.head;
            while (cursor) |node| : (cursor = node.next) {
                if (node != job) {
                    previous = node;
                    continue;
                }
                if (previous) |before| before.next = node.next else self.head = node.next;
                if (self.tail == node) self.tail = previous;
                node.next = null;
                self.len -= 1;
                return true;
            }
            return false;
        }
    };

    pub const CreateError = error{ OutOfMemory, Unavailable, SpawnFailed };

    /// Start a loader with one worker thread. Heap-allocated: the thread holds
    /// the address. `allocator` owns only this struct.
    pub fn create(allocator: Allocator) CreateError!*Loader {
        return createWith(allocator, 1);
    }

    /// `create`, with `workers` threads (1 to `max_workers`). A host that
    /// cannot start them all makes do with those it could; none is
    /// `error.SpawnFailed`.
    pub fn createWith(allocator: Allocator, workers: usize) CreateError!*Loader {
        if (comptime !available) return error.Unavailable;
        std.debug.assert(workers >= 1 and workers <= max_workers);
        const self = try allocator.create(Loader);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .threaded = .init_single_threaded, .io = undefined };
        self.threaded.allocator = std.heap.page_allocator;
        self.io = self.threaded.io();
        for (self.threads[0..workers]) |*thread| {
            thread.* = std.Thread.spawn(.{}, workerMain, .{self}) catch break;
            self.thread_count += 1;
        }
        if (self.thread_count == 0) return error.SpawnFailed;
        return self;
    }

    /// Stop the workers (after the jobs they are running) and free the loader.
    /// Every job still queued or done is the caller's to take first
    /// (`stop`, then `takeQueued` / `takeDone` until null) — the loader never
    /// frees a job, because it never allocated one.
    pub fn destroy(self: *Loader) void {
        self.stop();
        std.debug.assert(self.queue.len == 0 and self.done.len == 0);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    /// Stop the workers and join them. A job one was running finishes and lands
    /// on the done list; queued jobs stay queued (never run).
    pub fn stop(self: *Loader) void {
        self.requestStop();
        if (comptime available) {
            for (self.threads[0..self.thread_count]) |thread| thread.join();
        }
        self.thread_count = 0;
    }

    /// Tell the workers to stop without waiting for them: each finishes the job
    /// it is running and takes no other. `stop` is this plus the join; call this
    /// first when the running job cannot finish until the caller does
    /// something, then `stop`.
    pub fn requestStop(self: *Loader) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.wake.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    /// Queue `job` for a worker. It must be idle (never submitted, or taken
    /// back with `takeDone` / `claim` / `takeQueued`).
    pub fn submit(self: *Loader, job: *Job) void {
        std.debug.assert(job.isIdle());
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        job.become(.queued);
        self.queue.push(job);
        self.wake.signal(self.io);
    }

    /// Have `job` run before every other that waits, if it still does.
    pub fn hurry(self: *Loader, job: *Job) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (job.state != .queued) return;
        _ = self.queue.remove(job);
        self.queue.pushFirst(job);
    }

    /// One finished job, oldest first, or null. The caller owns it again
    /// (its state is back to `idle`).
    pub fn takeDone(self: *Loader) ?*Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.done.pop() orelse return null;
        job.become(.idle);
        return job;
    }

    /// One job that was queued and never ran (after `stop`), or null.
    pub fn takeQueued(self: *Loader) ?*Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.queue.pop() orelse return null;
        job.become(.idle);
        return job;
    }

    /// Take `job` back before it ever runs: true when it was still queued
    /// (it is `idle` again and the caller owns it), false when a worker has
    /// started or finished it (it will come back through `takeDone`).
    pub fn cancel(self: *Loader, job: *Job) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (job.state != .queued) return false;
        _ = self.queue.remove(job);
        job.become(.idle);
        return true;
    }

    /// Make sure `job` has run and take it back, now: run it here (with
    /// `io`, the caller's) if no worker has started it, wait for the
    /// worker if one has, take it off the done list if it already finished.
    /// Afterwards the job is `idle` and in no list — the caller owns it.
    pub fn claim(self: *Loader, job: *Job, io: std.Io) void {
        self.mutex.lockUncancelable(self.io);
        switch (job.state) {
            .idle => {
                self.mutex.unlock(self.io);
                return;
            },
            .queued => {
                _ = self.queue.remove(job);
                job.become(.running);
                self.mutex.unlock(self.io);
                job.run(job, io);
                job.become(.idle);
                return;
            },
            .running => {
                while (job.state != .done) self.finished.waitUncancelable(self.io, &self.mutex);
            },
            .done => {},
        }
        _ = self.done.remove(job);
        job.become(.idle);
        self.mutex.unlock(self.io);
    }

    /// Jobs submitted and not yet taken back: queued, running or done.
    pub fn outstanding(self: *Loader) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.len + self.done.len + self.running;
    }

    fn workerMain(self: *Loader) void {
        // The blocking `Io` is single-caller, so each worker reads through its own.
        var threaded: std.Io.Threaded = .init_single_threaded;
        threaded.allocator = std.heap.page_allocator;
        const io = threaded.io();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            while (!self.stopping and self.queue.len == 0) self.wake.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) return;
            const job = self.queue.pop().?;
            job.become(.running);
            self.running += 1;
            self.mutex.unlock(self.io);
            job.run(job, io);
            self.mutex.lockUncancelable(self.io);
            self.running -= 1;
            job.become(.done);
            self.done.push(job);
            self.completed += 1;
            self.finished.broadcast(self.io);
        }
    }
};

test {
    _ = @import("loader_tests.zig");
}
