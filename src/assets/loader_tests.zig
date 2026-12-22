//! The background loader (`assets/loader.zig`) in the fast tier: jobs run off
//! the caller's thread and come back through `takeDone`; `claim` runs a queued
//! job on the caller's thread, waits for a running one and takes a finished
//! one; `stop` leaves queued jobs for their owner. No GPU, no files — a job
//! here is a counter and a gate.
const std = @import("std");
const loader_mod = @import("loader.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Loader = loader_mod.Loader;
const Job = loader_mod.Job;
const allocator = std.testing.allocator;

/// A job that records which thread ran it and can be held until released.
const Probe = struct {
    job: Job = .{ .run = run },
    /// While false the job spins (it has started; see `started`).
    gate: *std.atomic.Value(bool),
    started: std.atomic.Value(bool) = .init(false),
    runs: std.atomic.Value(u32) = .init(0),
    thread: std.atomic.Value(std.Thread.Id) = .init(0),

    fn run(job: *Job, io: std.Io) void {
        _ = io;
        const self: *Probe = @fieldParentPtr("job", job);
        self.thread.store(std.Thread.getCurrentId(), .release);
        self.started.store(true, .release);
        while (!self.gate.load(.acquire)) std.Thread.yield() catch {};
        _ = self.runs.fetchAdd(1, .acq_rel);
    }
};

/// Spin (yielding) until `condition` holds, however long the loader's threads
/// take: no deadline and no count of spins, which is a clock too (CI's hang
/// stop names a wait that never ends).
fn waitFor(context: anytype, comptime condition: fn (@TypeOf(context)) bool, what: []const u8) void {
    var patience: Patience = .start(std.testing.io, what);
    while (!condition(context)) {
        _ = patience.due();
        std.Thread.yield() catch {};
    }
}

fn hasStarted(probe: *Probe) bool {
    return probe.started.load(.acquire);
}

test "a submitted job runs on the loader's thread and comes back through takeDone" {
    if (!loader_mod.available) return error.SkipZigTest;
    var open = std.atomic.Value(bool).init(true);
    const loader = try Loader.create(allocator);
    defer loader.destroy();

    var probes: [8]Probe = undefined;
    for (&probes) |*probe| probe.* = .{ .gate = &open };
    for (&probes) |*probe| loader.submit(&probe.job);

    var taken: usize = 0;
    var patience: Patience = .start(std.testing.io, "every job back through takeDone");
    while (taken < probes.len) {
        if (loader.takeDone()) |job| {
            try std.testing.expectEqual(Job.State.idle, job.state);
            taken += 1;
            continue;
        }
        if (patience.due()) std.debug.print("  {d} of {d} back\n", .{ taken, probes.len });
        std.Thread.yield() catch {};
    }
    for (&probes) |*probe| {
        try std.testing.expectEqual(@as(u32, 1), probe.runs.load(.acquire));
        try std.testing.expect(probe.thread.load(.acquire) != std.Thread.getCurrentId());
    }
    try std.testing.expectEqual(@as(u64, probes.len), loader.completed);
    try std.testing.expectEqual(@as(usize, 0), loader.outstanding());
}

test "claim runs a queued job on the caller's thread, and waits for a running one" {
    if (!loader_mod.available) return error.SkipZigTest;
    var held = std.atomic.Value(bool).init(false);
    var open = std.atomic.Value(bool).init(true);
    const loader = try Loader.create(allocator);
    defer loader.destroy();

    // The worker is busy with `blocker` until the gate opens, so `queued`
    // cannot have started when it is claimed.
    var blocker = Probe{ .gate = &held };
    var queued = Probe{ .gate = &open };
    loader.submit(&blocker.job);
    waitFor(&blocker, hasStarted, "the blocker to start");
    loader.submit(&queued.job);

    loader.claim(&queued.job, std.testing.io);
    try std.testing.expectEqual(@as(u32, 1), queued.runs.load(.acquire));
    try std.testing.expectEqual(std.Thread.getCurrentId(), queued.thread.load(.acquire));
    try std.testing.expectEqual(Job.State.idle, queued.job.state);

    // Claiming the running one waits until the worker finishes it.
    const Releaser = struct {
        fn release(gate: *std.atomic.Value(bool)) void {
            var spins: usize = 0;
            while (spins < 1000) : (spins += 1) std.Thread.yield() catch {};
            gate.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Releaser.release, .{&held});
    loader.claim(&blocker.job, std.testing.io);
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), blocker.runs.load(.acquire));
    try std.testing.expect(blocker.thread.load(.acquire) != std.Thread.getCurrentId());
    // Claimed means taken back: nothing is waiting on the done list.
    try std.testing.expect(loader.takeDone() == null);
    try std.testing.expectEqual(@as(usize, 0), loader.outstanding());
}

test "cancel takes back a job that has not started, and only such a job" {
    if (!loader_mod.available) return error.SkipZigTest;
    var held = std.atomic.Value(bool).init(false);
    var open = std.atomic.Value(bool).init(true);
    const loader = try Loader.create(allocator);
    defer loader.destroy();

    var blocker = Probe{ .gate = &held };
    var queued = Probe{ .gate = &open };
    loader.submit(&blocker.job);
    waitFor(&blocker, hasStarted, "the blocker to start");
    loader.submit(&queued.job);
    // Queued: taken back, never runs.
    try std.testing.expect(loader.cancel(&queued.job));
    try std.testing.expectEqual(Job.State.idle, queued.job.state);
    // Running: stays the worker's, and comes back through takeDone.
    try std.testing.expect(!loader.cancel(&blocker.job));
    held.store(true, .release);
    loader.claim(&blocker.job, std.testing.io);
    try std.testing.expectEqual(@as(u32, 0), queued.runs.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), loader.outstanding());
}

test "a job hurried runs before every other that waits, and one that runs or is done stays where it is" {
    if (!loader_mod.available) return error.SkipZigTest;
    var gate = std.atomic.Value(bool).init(false);
    const loader = try Loader.create(allocator);
    defer loader.destroy();
    defer gate.store(true, .release);
    var probes: [4]Probe = undefined;
    for (&probes) |*probe| probe.* = .{ .gate = &gate };
    for (&probes) |*probe| loader.submit(&probe.job);
    waitFor(&probes[0], hasStarted, "the first job to start");
    loader.hurry(&probes[3].job);
    loader.hurry(&probes[0].job);
    gate.store(true, .release);
    for ([_]usize{ 0, 3, 1, 2 }) |expected| {
        var patience: Patience = .start(std.testing.io, "the next job back");
        const job = while (true) {
            if (loader.takeDone()) |found| break found;
            _ = patience.due();
            std.Thread.yield() catch {};
        };
        try std.testing.expectEqual(&probes[expected].job, job);
    }
}

test "stop leaves queued jobs untouched for their owner to take back" {
    if (!loader_mod.available) return error.SkipZigTest;
    var held = std.atomic.Value(bool).init(false);
    var open = std.atomic.Value(bool).init(true);
    const loader = try Loader.create(allocator);

    var blocker = Probe{ .gate = &held };
    var never = Probe{ .gate = &open };
    loader.submit(&blocker.job);
    waitFor(&blocker, hasStarted, "the blocker to start");
    loader.submit(&never.job);
    // Ask to stop BEFORE releasing the blocker: released first, the worker
    // could take the queued job in the gap before `stop` — a crash under load
    // in `test:all` (2026-09-27). The pause gives it every chance to try.
    loader.requestStop();
    held.store(true, .release);
    std.Io.sleep(std.testing.io, .fromMilliseconds(30), .awake) catch {};
    loader.stop();
    // The running job finished; the queued one never ran.
    try std.testing.expectEqual(&blocker.job, loader.takeDone().?);
    try std.testing.expectEqual(&never.job, loader.takeQueued().?);
    try std.testing.expectEqual(@as(u32, 0), never.runs.load(.acquire));
    loader.destroy();
}

test "a loader with several workers runs that many jobs at once, each once" {
    if (!loader_mod.available) return error.SkipZigTest;
    var held = std.atomic.Value(bool).init(false);
    const loader = try Loader.createWith(allocator, 4);
    defer loader.destroy();

    // Four jobs that cannot finish before all four have started, and more
    // behind them: one worker would sit on the first for good.
    var probes: [9]Probe = undefined;
    for (&probes) |*probe| probe.* = .{ .gate = &held };
    for (&probes) |*probe| loader.submit(&probe.job);
    defer held.store(true, .release);
    var at_once: usize = 0;
    var patience: Patience = .start(std.testing.io, "four jobs running at once");
    while (at_once < 4) {
        if (patience.due()) std.debug.print("  {d} running\n", .{at_once});
        at_once = 0;
        for (&probes) |*probe| at_once += @intFromBool(hasStarted(probe));
        std.Thread.yield() catch {};
    }
    held.store(true, .release);
    for (&probes) |*probe| loader.claim(&probe.job, std.testing.io);
    for (&probes) |*probe| try std.testing.expectEqual(@as(u32, 1), probe.runs.load(.acquire));
    try std.testing.expectEqual(@as(usize, 4), at_once);
    try std.testing.expectEqual(@as(usize, 0), loader.outstanding());
}

test "the cache's loader uses half the cores, one worker to four" {
    try std.testing.expectEqual(@as(usize, 1), loader_mod.workersFor(1));
    try std.testing.expectEqual(@as(usize, 1), loader_mod.workersFor(2));
    try std.testing.expectEqual(@as(usize, 2), loader_mod.workersFor(4));
    try std.testing.expectEqual(@as(usize, 4), loader_mod.workersFor(8));
    try std.testing.expectEqual(@as(usize, 4), loader_mod.workersFor(64));
}
