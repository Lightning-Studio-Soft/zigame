//! The span ring behind the Chrome trace, and how `SystemTimings` feeds it.
const std = @import("std");
const frame_spans = @import("frame_spans.zig");
const bench = @import("bench.zig");

const FrameSpans = frame_spans.FrameSpans;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

test "a frame's systems are placed where the clock says they ran" {
    var ring = try FrameSpans.init(allocator, 4);
    defer ring.deinit(allocator);

    ring.begin(0, 1_000);
    ring.record(.ui, 1_010, 5);
    ring.record(.physics, 1_015, 20);
    ring.end(40, 3);
    ring.begin(1, 2_000);
    ring.record(.ui, 2_004, 1);
    ring.end(12, 0);

    try expectEqual(@as(usize, 2), ring.count);
    const first = ring.get(0);
    try expectEqual(@as(u64, 0), first.number);
    try expectEqual(@as(u64, 0), first.start_ns);
    try expectEqual(@as(u64, 40), first.duration_ns);
    try expectEqual(@as(u64, 3), first.allocations);
    try expectEqual(@as(u64, 10), first.span(.ui).offset_ns);
    try expectEqual(@as(u64, 5), first.span(.ui).duration_ns);
    try expectEqual(@as(u64, 15), first.span(.physics).offset_ns);
    try expectEqual(@as(u64, 35), first.span(.physics).endNs());
    // `render` runs outside the tick: never recorded, never claimed.
    try std.testing.expect(!first.span(.render).ran);
    // The second frame is placed on the same timeline, 1000 ns later.
    try expectEqual(@as(u64, 1_000), ring.get(1).start_ns);
    try expectEqual(@as(u64, 4), ring.get(1).span(.ui).offset_ns);
    try std.testing.expect(!ring.get(1).span(.physics).ran);
}

test "outside a frame nothing is recorded" {
    var ring = try FrameSpans.init(allocator, 2);
    defer ring.deinit(allocator);
    ring.record(.physics, 10, 10);
    ring.end(50, 1);
    try expectEqual(@as(usize, 0), ring.count);
    // A frame opened again before it was closed (a tick that never finished)
    // is replaced, not half-kept.
    ring.begin(0, 100);
    ring.record(.scripts, 110, 5);
    ring.begin(1, 200);
    ring.end(10, 0);
    try expectEqual(@as(usize, 1), ring.count);
    try expectEqual(@as(u64, 1), ring.get(0).number);
    try std.testing.expect(!ring.get(0).span(.scripts).ran);
}

test "a frame is never shorter than the last system in it" {
    var ring = try FrameSpans.init(allocator, 1);
    defer ring.deinit(allocator);
    ring.begin(0, 0);
    ring.record(.audio, 10, 50);
    // A clock that stepped back makes `Stopwatch.lap` read 0: the frame must
    // still hold its systems, or the trace would draw a span outside its frame.
    ring.end(30, 0);
    try expectEqual(@as(u64, 60), ring.get(0).duration_ns);
}

test "a system that runs twice in one frame covers both runs" {
    var ring = try FrameSpans.init(allocator, 1);
    defer ring.deinit(allocator);
    ring.begin(0, 0);
    ring.record(.scripts, 10, 5);
    ring.record(.scripts, 30, 5);
    ring.end(40, 0);
    try expectEqual(@as(u64, 10), ring.get(0).span(.scripts).offset_ns);
    try expectEqual(@as(u64, 35), ring.get(0).span(.scripts).endNs());
}

test "a full ring keeps the newest frames and counts the ones it dropped" {
    var ring = try FrameSpans.init(allocator, 3);
    defer ring.deinit(allocator);
    for (0..5) |number| {
        const started: i96 = @intCast(number * 100);
        ring.begin(number, started);
        ring.end(50, 0);
    }
    try expectEqual(@as(usize, 3), ring.count);
    try expectEqual(@as(u64, 2), ring.dropped);
    try expectEqual(@as(u64, 2), ring.get(0).number);
    try expectEqual(@as(u64, 4), ring.get(2).number);
    // The timeline keeps its origin: the kept frames are where they were.
    try expectEqual(@as(u64, 200), ring.get(0).start_ns);

    ring.clear();
    try expectEqual(@as(usize, 0), ring.count);
    try expectEqual(@as(u64, 0), ring.dropped);
    ring.begin(9, 5_000);
    ring.end(1, 0);
    try expectEqual(@as(u64, 0), ring.get(0).start_ns);
}

test "SystemTimings fills an attached ring from the clock, and only then" {
    var timings = bench.SystemTimings{};
    // No ring: the accumulator works exactly as it always has.
    var frame_clock = bench.Stopwatch.start(std.testing.io);
    timings.beginFrame(0, &frame_clock);
    var clock = bench.Stopwatch.start(std.testing.io);
    timings.lap(.ui, &clock);
    timings.lap(.physics, &clock);
    timings.endFrame(frame_clock.lap());
    try expectEqual(@as(u64, 1), timings.frames);

    var ring = try FrameSpans.init(allocator, 8);
    defer ring.deinit(allocator);
    timings.spans = &ring;
    // Stop resets the timings; the ring is the host's and stays attached.
    timings.reset();
    try expectEqual(@as(?*FrameSpans, &ring), timings.spans);
    try expectEqual(@as(u64, 0), timings.frames);

    for (0..3) |number| {
        frame_clock = bench.Stopwatch.start(std.testing.io);
        timings.beginFrame(number, &frame_clock);
        clock = bench.Stopwatch.start(std.testing.io);
        timings.lap(.ui, &clock);
        timings.lap(.physics, &clock);
        timings.lap(.scripts, &clock);
        timings.addAllocations(2);
        timings.endFrame(frame_clock.lap());
    }
    try expectEqual(@as(usize, 3), ring.count);
    var summed: [frame_spans.system_count]u64 = @splat(0);
    for (0..ring.count) |index| {
        const frame = ring.get(index);
        try expectEqual(@as(u64, index), frame.number);
        try expectEqual(@as(u64, 2), frame.allocations);
        // One stopwatch, lapped in tick order: each system starts where the
        // previous one ended, and the frame's own clock holds all of them.
        const ui = frame.span(.ui);
        const physics = frame.span(.physics);
        const scripts = frame.span(.scripts);
        try expectEqual(ui.endNs(), physics.offset_ns);
        try expectEqual(physics.endNs(), scripts.offset_ns);
        try std.testing.expect(scripts.endNs() <= frame.duration_ns);
        for (&summed, frame.systems) |*total, span| total.* += span.duration_ns;
    }
    // The spans ARE the accumulator's numbers, not a second measurement.
    try std.testing.expectEqualSlices(u64, &timings.totals, &summed);
}
