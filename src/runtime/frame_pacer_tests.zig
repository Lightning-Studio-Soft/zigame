//! The headless run's pace, on fake clocks: one that sleeps exactly (Linux,
//! macOS, Windows' high-resolution timer) and one that sleeps the way Windows'
//! default timer does — waking on the first 15.625 ms tick after the due time.
//!
//! Found by the Chrome trace (2026-09-24): `zigame run --headless --seconds 2`
//! took 3.4 s of wall time, a median of 30.8 ms between frames, because the
//! loop slept a fixed 16 ms after every frame and Windows rounds that up to two
//! of its ticks. `drive` below is that loop's shape.
const std = @import("std");
const frame_pacer = @import("frame_pacer.zig");

const Pacer = frame_pacer.Pacer;
const period = frame_pacer.period_60hz_ns;
const ms: u64 = std.time.ns_per_ms;
const expect = std.testing.expect;

/// A clock the test moves by hand.
const FakeClock = struct {
    now_ns: i96 = 7 * std.time.ns_per_s,
    /// 0 sleeps exactly (plus `overshoot_ns`); anything else is a timer that
    /// ends a sleep on the first tick of this period AFTER the due time.
    quantum_ns: u64 = 0,
    overshoot_ns: u64 = 0,
    /// How long one `yield` takes.
    yield_ns: u64 = 20_000,
    /// Time spent yielding since the last `takeYielded` — the CPU a wait burns.
    yielded_ns: u64 = 0,
    sleeps: u64 = 0,
    cancel: bool = false,

    fn clock(self: *FakeClock) frame_pacer.Clock {
        return .{ .ctx = self, .nowFn = now, .sleepFn = sleep, .yieldFn = yield };
    }

    fn advance(self: *FakeClock, nanoseconds: u64) void {
        self.now_ns += nanoseconds;
    }

    fn now(ctx: *anyopaque) i96 {
        const self: *FakeClock = @ptrCast(@alignCast(ctx));
        return self.now_ns;
    }

    fn sleep(ctx: *anyopaque, nanoseconds: u64) error{Canceled}!void {
        const self: *FakeClock = @ptrCast(@alignCast(ctx));
        if (self.cancel) return error.Canceled;
        self.sleeps += 1;
        const due = self.now_ns + nanoseconds;
        if (self.quantum_ns == 0) {
            self.now_ns = due + self.overshoot_ns;
            return;
        }
        const quantum: i96 = self.quantum_ns;
        self.now_ns = (@divFloor(due, quantum) + 1) * quantum;
    }

    fn yield(ctx: *anyopaque) void {
        const self: *FakeClock = @ptrCast(@alignCast(ctx));
        self.now_ns += self.yield_ns;
        self.yielded_ns += self.yield_ns;
    }

    fn takeYielded(self: *FakeClock) u64 {
        defer self.yielded_ns = 0;
        return self.yielded_ns;
    }
};

/// Windows' default timer resolution.
const windows_quantum_ns: u64 = 15_625_000;

/// What a run looked like from the outside.
const Run = struct {
    /// From the first tick's start to the last tick's end.
    elapsed_ns: u64,
    /// How late the latest frame started, against `start + index × period`.
    worst_late_ns: u64,
    /// The most CPU any one wait spent yielding.
    worst_yield_ns: u64,
};

/// `runHeadless`'s shape: tick, stop after the last one, else wait out the
/// frame. Each tick costs `tick_ns` of the clock.
fn drive(clock: *FakeClock, frames: usize, tick_ns: u64) !Run {
    const start = clock.now_ns;
    var pacer = Pacer.start(start, period);
    var run = Run{ .elapsed_ns = 0, .worst_late_ns = 0, .worst_yield_ns = 0 };
    for (0..frames) |index| {
        const intended = start + @as(i96, @intCast(index * period));
        run.worst_late_ns = @max(run.worst_late_ns, @as(u64, @intCast(@max(clock.now_ns - intended, 0))));
        clock.advance(tick_ns);
        if (index + 1 == frames) break;
        _ = clock.takeYielded();
        try pacer.wait(clock.clock());
        run.worst_yield_ns = @max(run.worst_yield_ns, clock.takeYielded());
    }
    run.elapsed_ns = @intCast(clock.now_ns - start);
    return run;
}

fn seconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_s;
}

test "a two-second headless run takes two seconds on Windows' 15.6 ms timer" {
    var clock = FakeClock{ .quantum_ns = windows_quantum_ns };
    const run = try drive(&clock, 120, 1 * ms);
    errdefer std.debug.print("120 frames took {d:.3} s of wall time; the latest frame started {d:.1} ms late\n", .{ seconds(run.elapsed_ns), @as(f64, @floatFromInt(run.worst_late_ns)) / ms });
    // 119 periods and the last tick: 1.984 s. A coarse sleep may land a frame
    // up to one timer tick late, but lateness never ADDS UP: the next frame
    // is measured from its own deadline, not from when this one woke.
    try expect(run.elapsed_ns >= 119 * period);
    try expect(run.elapsed_ns <= 119 * period + windows_quantum_ns + 1 * ms);
    try expect(run.worst_late_ns <= windows_quantum_ns);
}

test "on a precise sleeper every frame starts on its deadline, and a wait spins only its last stretch" {
    var clock = FakeClock{ .overshoot_ns = 80_000 };
    const run = try drive(&clock, 600, 2 * ms);
    errdefer std.debug.print("600 frames: {d:.3} s, latest frame {d:.3} ms late, worst spin {d:.3} ms\n", .{
        seconds(run.elapsed_ns),
        @as(f64, @floatFromInt(run.worst_late_ns)) / ms,
        @as(f64, @floatFromInt(run.worst_yield_ns)) / ms,
    });
    // Within one yield of the deadline, at frame 600 as at frame 2: no drift.
    try expect(run.worst_late_ns <= clock.yield_ns);
    try expect(run.elapsed_ns <= 599 * period + 2 * ms + clock.yield_ns);
    // Sleeping covers the frame; only the last stretch before the deadline is
    // yielded, so a waiting run leaves the CPU alone.
    try expect(run.worst_yield_ns <= Pacer.default_spin_ns + clock.yield_ns);
    try expect(clock.sleeps >= 599);
}

test "a frame that overran its period is not waited for, and the next is on time" {
    var clock = FakeClock{};
    var pacer = Pacer.start(clock.now_ns, period);
    const start = clock.now_ns;
    // A 40 ms frame: two deadlines are already gone. Real time is kept, so the
    // pacer lets the frames it owes run back to back…
    clock.advance(40 * ms);
    try pacer.wait(clock.clock());
    try std.testing.expectEqual(start + 40 * ms, clock.now_ns);
    clock.advance(1 * ms);
    try pacer.wait(clock.clock());
    try std.testing.expectEqual(start + 41 * ms, clock.now_ns);
    // …until it has caught up, and then waits for the deadline again.
    clock.advance(1 * ms);
    try pacer.wait(clock.clock());
    try std.testing.expectEqual(start + @as(i96, 3 * period), clock.now_ns);
}

test "a stall is not paid back with a burst of frames" {
    var clock = FakeClock{};
    var pacer = Pacer.start(clock.now_ns, period);
    clock.advance(1 * ms);
    try pacer.wait(clock.clock());
    // A breakpoint, a suspended laptop: a second with no frames. Catching up
    // would run sixty frames with no time between them; the windowed loop
    // drops anything past `max_frame_seconds` for the same reason.
    clock.advance(1 * std.time.ns_per_s);
    const after_stall = clock.now_ns;
    try pacer.wait(clock.clock());
    try std.testing.expectEqual(after_stall, clock.now_ns);
    clock.advance(1 * ms);
    try pacer.wait(clock.clock());
    try std.testing.expectEqual(after_stall + @as(i96, period), clock.now_ns);
}

test "a cancelled sleep ends the wait with the cancellation" {
    var clock = FakeClock{ .cancel = true };
    var pacer = Pacer.start(clock.now_ns, period);
    try std.testing.expectError(error.Canceled, pacer.wait(clock.clock()));
}

test "the system clock holds 60 Hz: never faster, and not the half speed of a fixed sleep" {
    var system = frame_pacer.SystemClock.init(std.testing.io);
    defer system.deinit();
    const clock = system.clock();
    const frames = 30;
    const start = clock.now();
    var pacer = Pacer.start(start, period);
    for (0..frames - 1) |_| try pacer.wait(clock);
    const elapsed: u64 = @intCast(clock.now() - start);
    const per_frame_ms = @as(f64, @floatFromInt(elapsed)) / @as(f64, frames - 1) / ms;
    // A deadline cannot be reached early, on any machine.
    try expect(elapsed >= (frames - 1) * period);
    // How late it is, is the machine's business: asserted only where the
    // clock can be trusted (docs/TESTING.md), printed everywhere. The fixed 16 ms sleep measured 30.8 ms
    // a frame here; the deadline pacer measures 16.7.
    const trust = @import("../harness/bench.zig").timingTrust();
    if (trust != .trusted or std.c.getenv("ZIGAME_BUSY") != null) {
        std.debug.print("pace not asserted here ({s}): {d:.2} ms a frame\n", .{ if (trust != .trusted) trust.reason() else "ZIGAME_BUSY is set", per_frame_ms });
        return;
    }
    errdefer std.debug.print("{d:.2} ms a frame against {d:.2}\n", .{ per_frame_ms, @as(f64, @floatFromInt(period)) / ms });
    try expect(per_frame_ms < 20);
}
