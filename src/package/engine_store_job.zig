//! **An engine downloading off the frame** (`engine_store.zig`): what the
//! editor's card and the agent's `fetch_engine` start after a person said
//! yes. One version on one thread, with its own `Io`; the frame that started
//! it asks how far it is and what came of it.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const store_mod = @import("engine_store.zig");
const engine_release = @import("engine_release.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.engine);

/// Whether this build can run one: the browser's has no threads and no store.
pub const possible = !builtin.single_threaded;

pub const Job = struct {
    gpa: Allocator,
    version: engine_release.Version,
    /// What the person was told it weighs.
    bytes: u64,
    /// The store, with its folder owned by this job.
    store: store_mod.Store,
    dir: ?[]u8,
    /// A test's network; null is the real one.
    fetcher: ?update.Fetcher,
    now_seconds: ?i64,
    watch: update.Watch = .{},
    finished: std.atomic.Value(bool) = .init(false),
    /// Written by the thread before `finished`, read after it.
    result: store_mod.Outcome = .download_failed,
    thread: if (possible) ?std.Thread else void = if (possible) null else {},

    pub const Options = struct {
        version: []const u8,
        bytes: u64 = 0,
        fetcher: ?update.Fetcher = null,
        now_seconds: ?i64 = null,
    };

    /// Start fetching. The owner calls `destroy`, which stops it if it runs.
    pub fn start(gpa: Allocator, store: store_mod.Store, options: Options) error{ OutOfMemory, NotStarted }!*Job {
        if (comptime !possible) return error.NotStarted;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        const dir = if (store.dir) |path| try gpa.dupe(u8, path) else null;
        errdefer if (dir) |path| gpa.free(path);
        job.* = .{
            .gpa = gpa,
            .version = .of(options.version),
            .bytes = options.bytes,
            .store = store,
            .dir = dir,
            .fetcher = options.fetcher,
            .now_seconds = options.now_seconds,
        };
        job.store.dir = dir;
        job.thread = std.Thread.spawn(.{}, run, .{job}) catch |err| {
            log.warn("the download of zigame {s} was not started: {s}", .{ options.version, @errorName(err) });
            return error.NotStarted;
        };
        return job;
    }

    /// What came of it, or null while it runs.
    pub fn outcome(self: *const Job) ?store_mod.Outcome {
        return if (self.finished.load(.acquire)) self.result else null;
    }

    pub fn cancel(self: *Job) void {
        self.watch.cancel();
    }

    /// Stop it when it still runs, and wait for its thread.
    pub fn destroy(self: *Job) void {
        if (comptime possible) {
            self.cancel();
            if (self.thread) |thread| thread.join();
        }
        if (self.dir) |path| self.gpa.free(path);
        const gpa = self.gpa;
        self.* = undefined;
        gpa.destroy(self);
    }

    fn run(self: *Job) void {
        self.result = self.fetch() catch .write_failed;
        self.finished.store(true, .release);
    }

    fn fetch(self: *Job) Allocator.Error!store_mod.Outcome {
        // The thread's own memory and `Io`: the starting thread's are single-caller.
        const gpa = std.heap.page_allocator;
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        blocking_io.inheritProcessEnviron(&threaded);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        self.store.allocator = gpa;
        self.store.io = threaded.io();
        var http: update.HttpFetcher = .{ .allocator = gpa, .io = threaded.io(), .budget_ms = store_mod.budget_ms, .user_agent = store_mod.user_agent };
        const fetcher = self.fetcher orelse if (builtin.is_test) return .download_failed else http.fetcher();
        const done = try self.store.fetch(arena.allocator(), .{
            .fetcher = fetcher,
            .version = self.version.slice(),
            .now_seconds = self.now_seconds,
            .watch = &self.watch,
        });
        return done.outcome;
    }
};
