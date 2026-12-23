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

test "how long the GPU worked is its passes' time, or the stretch they ran side by side in, and unknown when one has none" {
    var frame = frameOf(5_000_000, 2_000_000, 9_000_000);
    try std.testing.expectEqual(@as(?f32, 7), frame.workedMs());
    frame.add(.of("bloom"), 4_000_000, 0);
    try std.testing.expectEqual(@as(?f32, 9), frame.workedMs());
    frame.span_ns = null;
    try std.testing.expectEqual(@as(?f32, null), frame.workedMs());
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

test "the passes one entity is behind are added up under it, beside their names" {
    var frame = Frame{};
    // Two lamps, six pictures and one; the second one's time never came.
    for (0..6) |_| {
        frame.add(.of("point_shadow"), 100_000, 0);
        frame.addOwned(12, 100_000, 300);
    }
    frame.add(.of("spot_shadow"), null, 0);
    frame.addOwned(7, null, 50);
    try std.testing.expectEqual(@as(usize, 2), frame.owners().len);

    var timings = Timings{};
    timings.note(&frame);
    timings.note(&frame);
    const lamp = &timings.owners()[0];
    try std.testing.expectEqual(@as(u32, 12), lamp.owner);
    try std.testing.expectEqual(@as(u32, 6), lamp.count);
    try std.testing.expectEqual(@as(u64, 1800), lamp.vertices);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), Timings.ownerMs(lamp).?, 1e-9);
    try std.testing.expectEqual(@as(?f64, null), Timings.ownerMs(&timings.owners()[1]));
}

test "a lamp that went out costs nothing now, and a new one takes its row when all are taken" {
    var timings = Timings{};
    var frame = Frame{};
    for (0..gpu_timings.max_owners) |owner| frame.addOwned(@intCast(owner), 1_000_000, 3);
    frame.add(.of("point_shadow"), 1_000_000, 0);
    timings.note(&frame);
    // One more than a frame has room for is left out of it.
    frame.addOwned(99, 1_000_000, 3);
    try std.testing.expectEqual(@as(usize, gpu_timings.max_owners), frame.owners().len);

    var later = Frame{};
    later.add(.of("point_shadow"), 2_000_000, 0);
    later.addOwned(0, 2_000_000, 9);
    timings.note(&later);
    try std.testing.expectEqual(@as(f64, 0), timings.owners()[1].recent_ns);
    try std.testing.expectEqual(@as(u32, 0), timings.owners()[1].count);

    later.addOwned(99, 4_000_000, 9);
    timings.note(&later);
    const fresh = for (timings.owners()) |*row| {
        if (row.owner == 99) break row;
    } else return error.NoRoomForIt;
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), Timings.ownerMs(fresh).?, 1e-9);
}

test "a picture's time is what its passes cover: two at once count once, and what lies between two is not in it" {
    const covered = gpu_timings.covered;
    var apart = [_]gpu_timings.Stamps{ .{ .start = 900, .end = 1000 }, .{ .start = 100, .end = 150 } };
    try std.testing.expectEqual(@as(u64, 150), covered(&apart));
    var together = [_]gpu_timings.Stamps{ .{ .start = 100, .end = 200 }, .{ .start = 150, .end = 260 }, .{ .start = 160, .end = 170 } };
    try std.testing.expectEqual(@as(u64, 160), covered(&together));
    var touching = [_]gpu_timings.Stamps{ .{ .start = 100, .end = 200 }, .{ .start = 200, .end = 230 }, .{ .start = 230, .end = 230 } };
    try std.testing.expectEqual(@as(u64, 130), covered(&touching));
    try std.testing.expectEqual(@as(u64, 0), covered(&.{}));
}

test "a pass that ran beside an earlier one has the time it added, and all of them add up to what they cover" {
    const added = gpu_timings.added;
    var after = [_]gpu_timings.Stamps{ .{ .start = 100, .end = 200 }, .{ .start = 210, .end = 260 } };
    try std.testing.expectEqual(@as(u64, 50), added(&after));
    // The air's light, and the main pass whose pixels wait for it.
    var waits = [_]gpu_timings.Stamps{ .{ .start = 100, .end = 1000 }, .{ .start = 110, .end = 1070 } };
    try std.testing.expectEqual(@as(u64, 70), added(&waits));
    var within = [_]gpu_timings.Stamps{ .{ .start = 100, .end = 1000 }, .{ .start = 300, .end = 400 } };
    try std.testing.expectEqual(@as(u64, 0), added(&within));
    var alone = [_]gpu_timings.Stamps{.{ .start = 5, .end = 9 }};
    try std.testing.expectEqual(@as(u64, 4), added(&alone));

    var several = [_]gpu_timings.Stamps{
        .{ .start = 500, .end = 600 },
        .{ .start = 100, .end = 550 },
        .{ .start = 700, .end = 720 },
        .{ .start = 590, .end = 900 },
        .{ .start = 300, .end = 310 },
    };
    var sum: u64 = 0;
    for (1..several.len + 1) |count| sum += added(several[0..count]);
    try std.testing.expectEqual(@as(u64, 800), sum);
    try std.testing.expectEqual(gpu_timings.covered(&several), sum);
}

/// `count` pictures alike, the main pass and the whole.
fn noteMany(timings: *Timings, count: usize, main_ns: u64, span_ns: u64) void {
    for (0..count) |_| timings.note(&frameOf(main_ns, 0, span_ns));
}

test "a live number is not the first pictures', which are drawn cold, nor one that stood out" {
    var timings = Timings{};
    noteMany(&timings, 1, 80_000_000, 88_000_000);
    noteMany(&timings, 1, 30_000_000, 31_000_000);
    noteMany(&timings, 4, 1_800_000, 2_000_000);
    const main = &timings.slice()[1];
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), timings.recentMs().?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.8), main.recentMs().?, 1e-9);
    // The means of a bench are of every picture, as they were.
    try std.testing.expectApproxEqAbs(@as(f64, (88.0 + 31.0 + 4 * 2.0) / 6.0), timings.frameMs().?, 1e-9);
    // One in the middle of a game that goes on.
    noteMany(&timings, 80, 1_800_000, 2_000_000);
    noteMany(&timings, 1, 50_000_000, 51_000_000);
    noteMany(&timings, 5, 1_800_000, 2_000_000);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), timings.recentMs().?, 1e-9);
    // A game that became slow is, after a few frames.
    noteMany(&timings, 30, 20_000_000, 21_000_000);
    try std.testing.expect(timings.recentMs().? > 10);
}

test "a pass that runs in every second picture adds half of what it takes" {
    var timings = Timings{};
    for (0..70) |index| {
        var frame = Frame{};
        frame.add(.of("main"), 2_000_000, 0);
        if (index % 2 == 1) frame.add(.of("probe"), 1_000_000, 0);
        if (index % 2 == 1) frame.addOwned(4, 1_000_000, 0);
        frame.span_ns = if (index % 2 == 1) 3_000_000 else 2_000_000;
        timings.note(&frame);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), timings.steadyMs(&timings.slice()[0]).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), timings.steadyMs(&timings.slice()[1]).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), timings.steadyOwnerMs(&timings.owners()[0]).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), timings.recentMs().?, 1e-9);
}

test "a picture that took long is held against what one with as much in it usually takes" {
    var timings = Timings{};
    var usual = Frame{};
    usual.add(.of("shadow"), 1_000_000, 0);
    usual.addVertices(.of("shadow"), 3000);
    usual.add(.of("main"), 4_000_000, 2_000_000);
    usual.span_ns = 5_000_000;
    for (0..60) |_| timings.note(&usual);
    try std.testing.expectApproxEqAbs(@as(f64, 5e6), timings.newest.expected_ns.?, 1);

    // The same picture again, and it took ten times as long.
    var slowed = usual;
    slowed.passes[1].ns = 49_000_000;
    slowed.span_ns = 50_000_000;
    timings.note(&slowed);
    try std.testing.expectEqual(@as(?u64, 50_000_000), timings.newest.ns);
    try std.testing.expectApproxEqAbs(@as(f64, 5e6), timings.newest.expected_ns.?, 1);
    try std.testing.expectEqualStrings("main", timings.newest.grew.slice());
    try std.testing.expectApproxEqAbs(@as(f64, 45e6), timings.newest.grew_ns, 1);

    // Ten times as much in it: that is what it takes.
    var fuller = usual;
    fuller.passes[1].ns = 39_000_000;
    fuller.passes[1].fragments *= 10;
    fuller.span_ns = 40_000_000;
    timings.note(&fuller);
    try std.testing.expect(timings.newest.expected_ns.? > 35e6);

    // A pass there was none of before.
    var more = usual;
    more.add(.of("bloom_down"), 30_000_000, 100);
    more.span_ns = 35_000_000;
    timings.note(&more);
    try std.testing.expectApproxEqAbs(@as(f64, 35e6), timings.newest.expected_ns.?, 1);
    try std.testing.expectEqualStrings("bloom_down", timings.newest.grew.slice());

    // A graphics card that counts nothing.
    var plain = Timings{};
    for (0..10) |_| plain.note(&frameOf(2_000_000, 1_000_000, 3_000_000));
    for (plain.rows[0..plain.len]) |*row| row.usual_work = 0;
    var uncounted = Frame{};
    uncounted.add(.of("main"), 60_000_000, 0);
    uncounted.span_ns = 60_000_000;
    plain.note(&uncounted);
    try std.testing.expectEqual(@as(?f64, null), plain.newest.expected_ns);
}
