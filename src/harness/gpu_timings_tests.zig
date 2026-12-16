const std = @import("std");
const gpu_timings = @import("gpu_timings.zig");

const Frame = gpu_timings.Frame;
const Timings = gpu_timings.Timings;

fn frameOf(main_ns: u64, shadow_ns: u64, span_ns: u64) Frame {
    var frame = Frame{};
    frame.add(.of("point_shadow"), shadow_ns / 2, 0);
    frame.add(.of("main"), main_ns, 1000);
    frame.add(.of("point_shadow"), shadow_ns / 2, 0);
    frame.span_ns = span_ns;
    return frame;
}

test "passes of one name are one row, in the order they first ran" {
    const frame = frameOf(2_000_000, 600_000, 3_000_000);
    try std.testing.expectEqual(@as(usize, 2), frame.slice().len);
    try std.testing.expectEqualStrings("point_shadow", frame.passes[0].name.slice());
    try std.testing.expectEqual(@as(u32, 2), frame.passes[0].count);
    try std.testing.expectEqual(@as(u64, 600_000), frame.passes[0].ns);
    try std.testing.expectEqual(@as(u64, 1000), frame.passes[1].fragments);
    try std.testing.expectEqual(@as(u32, 3), frame.count);
}

test "a frame with more passes than rows keeps every nanosecond" {
    var frame = Frame{};
    var buffer: [8]u8 = undefined;
    for (0..gpu_timings.max_passes + 5) |index| {
        frame.add(.of(try std.fmt.bufPrint(&buffer, "p{d}", .{index})), 10, 1);
    }
    try std.testing.expectEqual(@as(u32, gpu_timings.max_passes), frame.len);
    var total: u64 = 0;
    for (frame.slice()) |pass| total += pass.ns;
    try std.testing.expectEqual(@as(u64, 10 * (gpu_timings.max_passes + 5)), total);
    try std.testing.expectEqualStrings("other", frame.passes[gpu_timings.max_passes - 1].name.slice());
}

test "the mean is over every frame, the best is the cheapest one" {
    var timings = Timings{};
    timings.note(&frameOf(4_000_000, 1_000_000, 6_000_000));
    timings.note(&frameOf(2_000_000, 1_000_000, 4_000_000));
    var only_main = Frame{};
    only_main.add(.of("main"), 3_000_000, 500);
    only_main.span_ns = 3_000_000;
    timings.note(&only_main);

    const shadow = &timings.slice()[0];
    const main = &timings.slice()[1];
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), timings.meanMs(main).?, 1e-9);
    try std.testing.expectEqual(@as(?u64, 2_000_000), main.bestNs());
    // Two frames of three had a shadow: it cost two thirds of a millisecond each.
    try std.testing.expectApproxEqAbs(@as(f64, 2.0 / 3.0), timings.meanMs(shadow).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), timings.bestMs().?, 1e-9);
    // And now that it has stopped running, it costs nothing.
    try std.testing.expectEqual(@as(f64, 0), shadow.recent_ns);
    try std.testing.expectEqual(@as(u32, 0), shadow.count);
}

test "a frame the GPU gave no time for is in no mean and is not the best" {
    var timings = Timings{};
    timings.note(&frameOf(4_000_000, 1_000_000, 6_000_000));
    var lost = Frame{};
    lost.add(.of("point_shadow"), 500_000, 0);
    lost.add(.of("main"), null, 1000);
    lost.add(.of("point_shadow"), null, 0);
    timings.note(&lost);

    const shadow = &timings.slice()[0];
    const main = &timings.slice()[1];
    try std.testing.expectEqual(@as(?u64, 4_000_000), main.bestNs());
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), timings.meanMs(main).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), main.recentMs().?, 1e-9);
    // Half its passes' time is not its time.
    try std.testing.expectEqual(@as(?u64, 1_000_000), shadow.bestNs());
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), timings.meanMs(shadow).?, 1e-9);
    // Nor is the span of a frame whose last pass has no end.
    try std.testing.expectApproxEqAbs(@as(f64, 6.0), timings.frameMs().?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 6.0), timings.bestMs().?, 1e-9);
    // The passes and their pixels are counted all the same.
    try std.testing.expectEqual(@as(u64, 2), main.frames);
    try std.testing.expectEqual(@as(u64, 1000), main.fragments);
}

test "a pass the GPU never timed is not measured, rather than free" {
    var timings = Timings{};
    var lost = Frame{};
    lost.add(.of("main"), null, 1000);
    timings.note(&lost);
    const main = &timings.slice()[0];
    try std.testing.expectEqual(@as(?u64, null), main.bestNs());
    try std.testing.expectEqual(@as(?f64, null), timings.meanMs(main));
    try std.testing.expectEqual(@as(?f64, null), main.recentMs());
    try std.testing.expectEqual(@as(?f64, null), timings.frameMs());
    try std.testing.expectEqual(@as(?f64, null), timings.bestMs());
    // Another run that has the time gives it.
    var second = Timings{};
    second.note(&frameOf(3_000_000, 2_000_000, 5_500_000));
    timings.keepBest(&second);
    try std.testing.expectEqual(@as(?u64, 3_000_000), main.bestNs());
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), timings.meanMs(main).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 5.5), timings.frameMs().?, 1e-9);
}

test "a second run keeps the best of both" {
    var first = Timings{};
    first.note(&frameOf(4_000_000, 1_000_000, 6_000_000));
    var second = Timings{};
    second.note(&frameOf(3_000_000, 2_000_000, 5_500_000));
    second.note(&frameOf(3_000_000, 2_000_000, 5_500_000));
    first.keepBest(&second);
    try std.testing.expectApproxEqAbs(@as(f64, 5.5), first.frameMs().?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), first.meanMs(&first.slice()[0]).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), first.meanMs(&first.slice()[1]).?, 1e-9);
}
