//! Frame timings, the baseline file and the regression rule.
const builtin = @import("builtin");
const std = @import("std");
const bench = @import("bench.zig");

test "system times average over the frames they were folded into" {
    var timings = bench.SystemTimings{};
    timings.add(.physics, 2_000_000); // 2 ms
    timings.add(.scripts, 1_000_000);
    timings.endFrame(4_000_000);
    timings.add(.physics, 4_000_000);
    timings.endFrame(6_000_000);

    try std.testing.expectEqual(@as(u64, 2), timings.frames);
    try std.testing.expectApproxEqAbs(@as(f64, 3), timings.msPerFrame(.physics), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), timings.msPerFrame(.scripts), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 5), timings.frameMs(), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 6), timings.worstFrameMs(), 1e-9);
    // The current frame's buckets are cleared by endFrame, not accumulated.
    try std.testing.expectEqual(@as(u64, 0), timings.current[@backingInt(bench.System.physics)]);
}

test "an empty measurement reports zero rather than dividing by it" {
    const timings = bench.SystemTimings{};
    try std.testing.expectEqual(@as(f64, 0), timings.frameMs());
    try std.testing.expectEqual(@as(f64, 0), timings.msPerFrame(.render));
    try std.testing.expectEqual(@as(f64, 0), timings.allocationsPerFrame());
}

test "the baseline round-trips through its JSON" {
    var timings = bench.SystemTimings{};
    timings.add(.physics, 3_000_000);
    timings.add(.render, 1_500_000);
    timings.entities = 42;
    timings.endFrame(5_000_000);

    const measured = bench.toBaseline(&timings);
    const text = try bench.encodeBaseline(std.testing.allocator, measured);
    defer std.testing.allocator.free(text);
    const parsed = try bench.parseBaseline(std.testing.allocator, text);
    try std.testing.expectApproxEqAbs(measured.ms_per_frame, parsed.ms_per_frame, 1e-9);
    try std.testing.expectApproxEqAbs(measured.allocations_per_frame, parsed.allocations_per_frame, 1e-9);
    try std.testing.expectEqual(measured.draw_calls, parsed.draw_calls);
    try std.testing.expectApproxEqAbs(@as(f64, 3), parsed.system(.physics), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), parsed.system(.render), 1e-9);
    try std.testing.expectEqual(@as(u32, 42), parsed.entities);
}

test "a baseline naming a system this build does not have still compares" {
    const text =
        \\{"ms_per_frame":4,"entities":10,"frames":600,
        \\ "systems":{"physics":2,"telepathy":9}}
    ;
    const parsed = try bench.parseBaseline(std.testing.allocator, text);
    try std.testing.expectApproxEqAbs(@as(f64, 2), parsed.system(.physics), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4), parsed.ms_per_frame, 1e-9);
}

/// Compare with the clock trusted, so these tests behave the same on a
/// developer machine and on CI.
fn strict(measured: bench.Baseline, baseline: bench.Baseline) bench.Comparison {
    return bench.compareWith(measured, baseline, .trusted);
}

test "a 20 per cent regression fails and a small one does not" {
    var baseline = bench.Baseline{ .ms_per_frame = 10 };
    baseline.systems[@backingInt(bench.System.physics)] = 4;

    var same = baseline;
    try std.testing.expect(strict(same, baseline).ok);

    same.ms_per_frame = 11.5; // 15 % slower: noise, not a regression
    try std.testing.expect(strict(same, baseline).ok);

    same.ms_per_frame = 13; // 30 % slower
    const bad = strict(same, baseline);
    try std.testing.expect(!bad.ok);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), bad.worst_ratio, 1e-9);

    var slow_physics = baseline;
    slow_physics.systems[@backingInt(bench.System.physics)] = 8;
    const named = strict(slow_physics, baseline);
    try std.testing.expect(!named.ok);
    try std.testing.expectEqual(bench.System.physics, named.worst_system.?);
}

test "a system too fast to measure honestly is not compared" {
    var baseline = bench.Baseline{ .ms_per_frame = 10 };
    baseline.systems[@backingInt(bench.System.ui)] = 0.01; // 10 microseconds
    var measured = baseline;
    measured.systems[@backingInt(bench.System.ui)] = 0.03; // 3x, still noise
    try std.testing.expect(strict(measured, baseline).ok);
}

test "the CI numbers that failed a build are not a regression" {
    // Verbatim from run 33841167102 on ubuntu-latest: two back-to-back runs of
    // IDENTICAL code, in which the whole frame moved 25 % and physics moved
    // 13 microseconds -- and the old rule called physics a 26 % regression and
    // failed the build.
    var baseline = bench.Baseline{ .ms_per_frame = 6.459, .entities = 22 };
    baseline.systems[@backingInt(bench.System.physics)] = 0.051;
    baseline.systems[@backingInt(bench.System.scripts)] = 6.402;
    var measured = bench.Baseline{ .ms_per_frame = 8.068, .entities = 22 };
    measured.systems[@backingInt(bench.System.physics)] = 0.064;
    measured.systems[@backingInt(bench.System.scripts)] = 7.998;

    // Physics is under 2 % of a 6.459 ms frame AND moved by 13 microseconds,
    // so it is not a candidate at all -- even with the clock fully trusted.
    const strict_result = strict(measured, baseline);
    try std.testing.expect(strict_result.worst_system == null or
        strict_result.worst_system.? != bench.System.physics);
    // The frame and scripts really did move 25 %, so on a machine whose clock
    // means something that IS a regression, and it is named honestly.
    try std.testing.expect(!strict_result.ok);

    // On the runner it is not allowed to fail, which is the whole fix.
    const on_ci = bench.compareWith(measured, baseline, .untrusted_ci);
    try std.testing.expect(on_ci.ok);
    try std.testing.expect(on_ci.timings_informational);
    try std.testing.expectApproxEqAbs(@as(f64, 0.249), on_ci.frame_ratio, 0.001);
}

test "the floor scales with the frame, so the rule travels between machines" {
    // 0.05 ms of physics inside a 6.5 ms frame is 0.8 % of the work: noise.
    var slow_machine = bench.Baseline{ .ms_per_frame = 6.5 };
    slow_machine.systems[@backingInt(bench.System.physics)] = 0.05;
    var doubled = slow_machine;
    doubled.systems[@backingInt(bench.System.physics)] = 0.10;
    try std.testing.expect(strict(doubled, slow_machine).ok);
    try std.testing.expectApproxEqAbs(@as(f64, 0.13), bench.comparisonFloorMs(6.5), 1e-9);

    // The same 0.05 ms inside a 0.5 ms frame is a tenth of everything -- but it
    // still has to move by more than the delta floor before anyone shouts.
    var fast_machine = bench.Baseline{ .ms_per_frame = 0.5 };
    fast_machine.systems[@backingInt(bench.System.physics)] = 0.06;
    var small_delta = fast_machine;
    small_delta.systems[@backingInt(bench.System.physics)] = 0.12; // +60 us
    try std.testing.expect(strict(small_delta, fast_machine).ok);
    var real_delta = fast_machine;
    real_delta.systems[@backingInt(bench.System.physics)] = 0.30; // +240 us
    try std.testing.expect(!strict(real_delta, fast_machine).ok);
    try std.testing.expectEqual(bench.System.physics, strict(real_delta, fast_machine).worst_system.?);
}

test "a Debug build on macOS reports a frame time and never asserts it" {
    // Only that build's clock measures its allocator (`bench.slow_allocator_build`).
    if (!bench.slow_allocator_build) return error.SkipZigTest;
    try std.testing.expect(bench.timingTrust() != .trusted);
    try std.testing.expect(!bench.clockVerdict().trusted);
    try std.testing.expect(std.mem.indexOf(u8, bench.TimingTrust.untrusted_build.reason(), "macOS") != null);
}

/// Three calls, each of which notes where it returns to, and the trace taken in the innermost.
const Calls = struct {
    returns: [3]usize = undefined,
    walked: [4]usize = undefined,
    length: usize = 0,

    noinline fn outer(self: *Calls) void {
        self.returns[2] = @returnAddress();
        self.middle();
        std.mem.doNotOptimizeAway(self);
    }

    noinline fn middle(self: *Calls) void {
        self.returns[1] = @returnAddress();
        self.inner();
        std.mem.doNotOptimizeAway(self);
    }

    noinline fn inner(self: *Calls) void {
        self.returns[0] = @returnAddress();
        self.length = std.debug.captureCurrentStackTrace(.{}, &self.walked).return_addresses.len;
        std.mem.doNotOptimizeAway(self);
    }
};

test "a stack trace of a test holds the calls that led to it, on a Mac read off the frame pointers" {
    // Without the runner's `debug` a compile for a Mac ends here, on Linux too (`zig build mac-check`).
    if (builtin.os.tag.isDarwin()) comptime std.debug.assert(!std.debug.SelfInfo.can_unwind);
    var calls: Calls = .{};
    calls.outer();
    try std.testing.expectEqual(calls.walked.len, calls.length);
    // The first is where in `inner` it was asked for.
    try std.testing.expectEqualSlices(usize, &calls.returns, calls.walked[1..]);
}

test "counts gate everywhere, including where the clock does not" {
    const baseline = bench.Baseline{ .ms_per_frame = 10, .entities = 22, .allocations_per_frame = 0, .draw_calls = 4 };
    var allocating = baseline;
    allocating.allocations_per_frame = 3;
    // A count is exact: it fails on a developer machine...
    const strict_alloc = strict(allocating, baseline);
    try std.testing.expect(!strict_alloc.ok);
    try std.testing.expectEqual(bench.Counter.allocations, strict_alloc.counter.?);
    // ...and on the noisiest CI runner there is, which is the point of it.
    const ci_alloc = bench.compareWith(allocating, baseline, .untrusted_ci);
    try std.testing.expect(!ci_alloc.ok);
    try std.testing.expectEqual(bench.Counter.allocations, ci_alloc.counter.?);

    var drawing = baseline;
    drawing.draw_calls = 5;
    try std.testing.expect(!bench.compareWith(drawing, baseline, .untrusted_ci).ok);

    // Fewer is never a regression.
    var better = baseline;
    better.draw_calls = 1;
    better.allocations_per_frame = 0;
    try std.testing.expect(bench.compareWith(better, baseline, .untrusted_ci).ok);
}

test "the scripts' memory gates like the other counts, once a baseline has it" {
    const before = bench.Baseline{ .ms_per_frame = 10, .entities = 22 };
    const recorded = bench.Baseline{ .ms_per_frame = 10, .entities = 22, .script_blocks_per_frame = 40 };
    var greedy = recorded;
    greedy.script_blocks_per_frame = 43;
    const result = bench.compareWith(greedy, recorded, .untrusted_ci);
    try std.testing.expect(!result.ok);
    try std.testing.expectEqual(bench.Counter.script_blocks, result.counter.?);
    // A file written before it was measured says nothing about it.
    try std.testing.expect(bench.compareWith(greedy, before, .untrusted_ci).ok);

    const text = try bench.encodeBaseline(std.testing.allocator, recorded);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(?f64, 40), (try bench.parseBaseline(std.testing.allocator, text)).script_blocks_per_frame);
}

test "a baseline recorded from different content refuses to compare timings" {
    const baseline = bench.Baseline{ .ms_per_frame = 10, .entities = 22 };
    var other_scene = bench.Baseline{ .ms_per_frame = 40, .entities = 900 };
    other_scene.systems[@backingInt(bench.System.physics)] = 20;
    const result = strict(other_scene, baseline);
    try std.testing.expect(result.stale_baseline);
    // Four times slower, and it still does not claim a regression: it cannot
    // know, and saying so is better than saying something false.
    try std.testing.expect(result.ok);
    try std.testing.expect(result.worst_system == null);
}

test "a frame budget names the worst frame" {
    var budget = bench.FrameBudget{ .max_ms = 16 };
    budget.observe(1, 4);
    budget.observe(2, 21);
    budget.observe(3, 9);
    try std.testing.expect(!budget.ok());
    try std.testing.expectEqual(@as(u64, 1), budget.over);
    try std.testing.expectApproxEqAbs(@as(f64, 21), budget.worst_ms, 1e-9);
    try std.testing.expectEqual(@as(u64, 2), budget.worst_frame);
}

test "the counting allocator counts what goes through it" {
    var counting = bench.CountingAllocator{ .child = std.testing.allocator };
    const allocator = counting.allocator();
    const first = try allocator.alloc(u8, 64);
    defer allocator.free(first);
    const second = try allocator.alloc(u32, 8);
    defer allocator.free(second);
    try std.testing.expectEqual(@as(u64, 2), counting.count);
    try std.testing.expectEqual(@as(u64, 64 + 32), counting.bytes);
}

test "system names round-trip through the report spelling" {
    inline for (@typeInfo(bench.System).@"enum".field_names) |field_name| {
        const system = @field(bench.System, field_name);
        try std.testing.expectEqual(system, bench.System.parse(system.name()).?);
    }
    try std.testing.expect(bench.System.parse("telepathy") == null);
}

test "allocations are folded per frame and the frame's own counter is cleared" {
    var timings = bench.SystemTimings{};
    // The first frame of a run is startup: scripts loading, bodies being built.
    timings.addAllocations(1_800);
    timings.endFrame(9_000_000);
    try std.testing.expectEqual(@as(u64, 0), timings.frame_allocations);
    try std.testing.expectEqual(@as(u64, 1_800), timings.allocations);
    try std.testing.expectEqual(@as(u64, 1_800), timings.worst_frame_allocations);

    // Nine frames that allocate nothing at all.
    for (0..9) |_| timings.endFrame(1_000_000);
    try std.testing.expectEqual(@as(u64, 1_800), timings.allocations);
    try std.testing.expectEqual(@as(u64, 1_800), timings.worst_frame_allocations);
    // The mean says 180, which is why the mean alone cannot answer "does the
    // steady state allocate?" -- `worst_frame_allocations` is what does.
    try std.testing.expectApproxEqAbs(@as(f64, 180), timings.allocationsPerFrame(), 1e-9);

    // Two additions inside one frame are one frame's worth.
    timings.addAllocations(3);
    timings.addAllocations(4);
    try std.testing.expectEqual(@as(u64, 7), timings.frame_allocations);
    timings.endFrame(1_000_000);
    try std.testing.expectEqual(@as(u64, 1_807), timings.allocations);
    try std.testing.expectEqual(@as(u64, 0), timings.frame_allocations);

    timings.reset();
    try std.testing.expectEqual(@as(u64, 0), timings.allocations);
    try std.testing.expectEqual(@as(u64, 0), timings.worst_frame_allocations);
}

test "the counting allocator counts a moved block, not one grown where it stood" {
    var counting = bench.CountingAllocator{ .child = std.testing.allocator };
    const allocator = counting.allocator();

    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(allocator);
    try list.ensureTotalCapacity(allocator, 4);
    const after_first = counting.count;
    try std.testing.expectEqual(@as(u64, 1), after_first);

    // Shrinking in place is not an allocation, and neither is growing back
    // into capacity the list already owns.
    list.shrinkRetainingCapacity(0);
    list.appendSliceAssumeCapacity(&.{ 1, 2, 3, 4 });
    try std.testing.expectEqual(after_first, counting.count);

    // Past the capacity the list either grows where it stands (no allocation)
    // or is copied into a new block (one). Either way the count never runs
    // ahead of the number of blocks that were really handed out.
    try list.appendSlice(allocator, &.{ 5, 6, 7, 8, 9 });
    try std.testing.expect(counting.count <= after_first + 1);
    try std.testing.expectEqual(@as(usize, 9), list.items.len);
}

test "the counting allocator knows how much is live and the most there ever was" {
    var counting = bench.CountingAllocator{ .child = std.testing.allocator };
    const allocator = counting.allocator();
    const first = try allocator.alloc(u8, 100);
    const second = try allocator.alloc(u8, 50);
    try std.testing.expectEqual(@as(u64, 150), counting.live_bytes);
    allocator.free(first);
    try std.testing.expectEqual(@as(u64, 50), counting.live_bytes);
    try std.testing.expectEqual(@as(u64, 150), counting.peak_bytes);

    // A grown block is its new size, wherever it ended up.
    var list: std.ArrayList(u8) = .empty;
    try list.ensureTotalCapacityPrecise(allocator, 10);
    try std.testing.expectEqual(@as(u64, 60), counting.live_bytes);
    try list.ensureTotalCapacityPrecise(allocator, 300);
    try std.testing.expectEqual(@as(u64, 50 + list.capacity), counting.live_bytes);
    list.deinit(allocator);
    allocator.free(second);
    try std.testing.expectEqual(@as(u64, 0), counting.live_bytes);
    try std.testing.expect(counting.peak_bytes >= 350);
}

test "a block freed through the counter that it never saw cannot wrap it" {
    // A Session frees some of what the HOST allocated (its event ring, its
    // strings table) through the counting wrapper at teardown.
    var counting = bench.CountingAllocator{ .child = std.testing.allocator };
    const outside = try std.testing.allocator.alloc(u8, 64);
    counting.allocator().free(outside);
    try std.testing.expectEqual(@as(u64, 0), counting.live_bytes);
}

/// A clock a test moves by hand.
const HandClock = struct {
    now: i96 = 1_000,

    fn read(ctx: *anyopaque) i96 {
        const self: *HandClock = @ptrCast(@alignCast(ctx));
        return self.now;
    }

    fn clock(self: *HandClock) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }
};

test "a stopwatch on a virtual clock laps exactly what the clock moved" {
    var hand = HandClock{};
    var watch = bench.Stopwatch.startOn(hand.clock());
    hand.now += 2_500_000;
    try std.testing.expectEqual(@as(u64, 2_500_000), watch.lap());
    try std.testing.expectEqual(@as(u64, 0), watch.lap());
    // A clock that steps back laps 0, never a wrapped huge number.
    hand.now -= 10;
    try std.testing.expectEqual(@as(u64, 0), watch.lap());
}

test "a render is billed to the next frame and is not part of the simulation" {
    var timings = bench.SystemTimings{};
    timings.add(.scripts, 3_000_000);
    timings.addRender(5_000_000);
    timings.endFrame(4_000_000);
    try std.testing.expectApproxEqAbs(@as(f64, 5), timings.msPerFrame(.render), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3), timings.worstSimulationMs(), 1e-9);
    // The tick's own frame is what `worstFrameMs` has always been.
    try std.testing.expectApproxEqAbs(@as(f64, 4), timings.worstFrameMs(), 1e-9);
}
