//! The pacing line (`pacing.zig`): interval percentiles, the steps a frame
//! ran, how evenly the shown time advances, and the worst frame's parts.
const std = @import("std");
const pacing = @import("pacing.zig");

const Part = enum { tick, render, present };
const Record = pacing.Pacing(Part);

test "percentiles are nearest-rank, read to the middle of a 0.05 ms bin, and the worst is exact" {
    var record = Record{};
    try std.testing.expectEqual(@as(u64, 0), record.intervals.percentile(50));
    for (0..100) |index| record.note(.{ .interval_ns = (index + 1) * 1_000_000 });
    const summary = record.summary();
    try std.testing.expectEqual(@as(u32, 100), summary.frames);
    try std.testing.expectEqual(@as(u64, 50_500_000), summary.mean_ns);
    try std.testing.expectEqual(@as(u64, 50_025_000), summary.p50_ns);
    try std.testing.expectEqual(@as(u64, 95_025_000), summary.p95_ns);
    try std.testing.expectEqual(@as(u64, 99_025_000), summary.p99_ns);
    try std.testing.expectEqual(@as(u64, 100_000_000), summary.max_ns);
    try std.testing.expectEqual(@as(u64, 1_025_000), record.intervals.percentile(1));
}

test "a frame past the histogram's last bin still counts, and a percentile never reads past the worst" {
    var record = Record{};
    for (0..98) |_| record.note(.{ .interval_ns = 16_666_667 });
    record.note(.{ .interval_ns = 250_000_000 });
    record.note(.{ .interval_ns = 120_000_000 });
    const summary = record.summary();
    try std.testing.expectEqual(@as(u32, 100), summary.frames);
    try std.testing.expectEqual(@as(u64, 16_675_000), summary.p50_ns);
    try std.testing.expectEqual(@as(u64, 16_675_000), summary.p95_ns);
    // The 99th and 100th frames sit in the overflow bin: its middle is
    // 99.975 ms, below both, and the worst is the exact 250 ms.
    try std.testing.expectEqual(@as(u64, 99_975_000), summary.p99_ns);
    try std.testing.expectEqual(@as(u64, 250_000_000), summary.max_ns);
    try std.testing.expectEqual(@as(u64, 250_000_000), summary.worst_ns);

    var tiny = Record{};
    tiny.note(.{ .interval_ns = 10_000 });
    // The bin's middle (25 µs) would read past the only frame (10 µs).
    try std.testing.expectEqual(@as(u64, 10_000), tiny.summary().p50_ns);
}

test "the steps a frame ran fall into 0, 1, 2 and 3-or-more" {
    var record = Record{};
    for ([_]u32{ 0, 1, 1, 2, 3, 7 }) |steps| record.note(.{ .interval_ns = 16_666_667, .steps = steps });
    try std.testing.expectEqual([4]u32{ 1, 2, 1, 2 }, record.summary().steps);
}

/// A host's frame loop in miniature: `Session.advance`'s accumulator over the
/// given real intervals, noting what each frame would SHOW — the last step's
/// end without interpolation, a point between the last two steps with it.
fn drive(record: *Record, intervals_ns: []const u64, interpolated: bool, start_owed: f64) void {
    var owed: f64 = start_owed;
    var stepped: u64 = 0;
    for (intervals_ns) |interval| {
        owed += @as(f64, @floatFromInt(interval)) / @as(f64, @floatFromInt(pacing.step_ns));
        var steps: u32 = 0;
        while (owed >= 1.0 - 1e-6) : (owed -= 1.0) steps += 1;
        if (owed < 0) owed = 0;
        stepped += steps;
        // Before the first step there is no step to show, and nothing to
        // interpolate between: the frame draws the scene as Play found it.
        if (stepped == 0) {
            record.note(.{ .interval_ns = interval, .steps = steps });
            continue;
        }
        const shown_steps: f64 = if (interpolated)
            @as(f64, @floatFromInt(stepped)) - 1.0 + owed
        else
            @floatFromInt(stepped);
        const shown: u64 = @intFromFloat(@max(shown_steps, 0) * @as(f64, @floatFromInt(pacing.step_ns)));
        record.note(.{ .interval_ns = interval, .steps = steps, .shown_ns = shown });
    }
}

/// Real frame intervals around a display period, with the timer's jitter: a
/// frame read a little early is paid back by the next (vsync keeps the
/// average), which is what a measured 60 Hz loop looks like.
fn jittered(buffer: []u64, period_ns: u64, jitter_ns: u64, seed: u64) void {
    var random = std.Random.DefaultPrng.init(seed);
    var carry: i64 = 0;
    for (buffer) |*interval| {
        const offset: i64 = random.random().intRangeAtMost(i64, -@as(i64, @intCast(jitter_ns)), @as(i64, @intCast(jitter_ns)));
        const value: i64 = @as(i64, @intCast(period_ns)) + offset - carry;
        carry = offset;
        interval.* = @intCast(value);
    }
}

test "a 60 Hz display whose frames jitter around the step boundary judders without interpolation and not with it" {
    var intervals: [600]u64 = undefined;
    jittered(&intervals, pacing.step_ns, 700_000, 7);

    // The accumulator sitting right at a step boundary: every jitter decides
    // between 0 and 2 steps. The counter still reads 60 fps.
    var plain = Record{};
    drive(&plain, &intervals, false, 0.999);
    const before = plain.summary();
    try std.testing.expect(before.steps[0] > 50);
    try std.testing.expect(before.steps[2] > 50);
    try std.testing.expect(before.uneven_frames > 100);
    try std.testing.expect(before.shown_p5_ns < 1_000_000);
    try std.testing.expect(before.shown_p95_ns > 33_000_000);

    var smooth = Record{};
    drive(&smooth, &intervals, true, 0.999);
    const after = smooth.summary();
    // The same steps run (the simulation is untouched)…
    try std.testing.expectEqual(before.steps, after.steps);
    // …and the shown time follows the clock: no frame a quarter step off.
    try std.testing.expectEqual(@as(u32, 0), after.uneven_frames);
    try std.testing.expect(after.shown_p5_ns > 15_000_000 and after.shown_p95_ns < 18_500_000);
}

test "a 144 Hz display runs a step every 2.4 frames: uneven without interpolation, even with it" {
    var intervals: [720]u64 = @splat(6_944_444);
    var plain = Record{};
    drive(&plain, &intervals, false, 0);
    const before = plain.summary();
    try std.testing.expect(before.steps[0] > 300);
    try std.testing.expect(before.uneven_frames > 600);

    var smooth = Record{};
    drive(&smooth, &intervals, true, 0);
    const after = smooth.summary();
    try std.testing.expectEqual(@as(u32, 0), after.uneven_frames);
    try std.testing.expectEqual(@as(u64, 6_925_000), after.shown_p50_ns);
}

test "a frame that shows nothing playing is left out of the motion figures, and a new play starts over" {
    var record = Record{};
    record.note(.{ .interval_ns = 16_666_667, .steps = 1, .shown_ns = 16_666_667 });
    record.note(.{ .interval_ns = 16_666_667, .steps = 1, .shown_ns = 33_333_334 });
    // Paused: no figures, and the next playing frame has nothing to compare.
    record.note(.{ .interval_ns = 16_666_667, .steps = 0 });
    record.note(.{ .interval_ns = 16_666_667, .steps = 1, .shown_ns = 50_000_001 });
    // Stop and Play again: the shown time starts over from 0.
    record.note(.{ .interval_ns = 16_666_667, .steps = 1, .shown_ns = 0 });
    const summary = record.summary();
    try std.testing.expectEqual(@as(u32, 1), summary.motion_frames);
    try std.testing.expectEqual(@as(u32, 0), summary.uneven_frames);
}

test "slow motion is even when every frame shows its interval times the time scale" {
    var record = Record{};
    record.note(.{ .interval_ns = 16_000_000, .shown_ns = 0, .time_scale = 0.25 });
    record.note(.{ .interval_ns = 16_000_000, .shown_ns = 4_000_000, .time_scale = 0.25 });
    record.note(.{ .interval_ns = 16_000_000, .shown_ns = 8_000_000, .time_scale = 0.25 });
    const summary = record.summary();
    try std.testing.expectEqual(@as(u32, 2), summary.motion_frames);
    try std.testing.expectEqual(@as(u32, 0), summary.uneven_frames);
    try std.testing.expectEqual(@as(u64, 16_000_000), summary.shown_p50_ns);
}

test "the worst frame names its parts, and a reset keeps what the last frame showed" {
    var record = Record{};
    record.note(.{ .interval_ns = 16_000_000, .steps = 1, .shown_ns = 16_666_667, .parts_ns = .{ 1_000_000, 3_000_000, 12_000_000 } });
    record.note(.{ .interval_ns = 41_000_000, .steps = 2, .shown_ns = 50_000_001, .parts_ns = .{ 30_000_000, 3_000_000, 8_000_000 } });
    const summary = record.summary();
    try std.testing.expectEqual(@as(u64, 41_000_000), summary.worst_ns);
    try std.testing.expectEqual([3]u64{ 30_000_000, 3_000_000, 8_000_000 }, summary.worst_parts_ns);

    var line: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&line);
    try writer.print("{f}", .{summary});
    const text = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "pacing 2 frames: interval mean 28.50") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "steps 0×0 1×1 2×1 3+×0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "shown advance p5 33.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "worst 41.00 ms: tick 30.00 · render 3.00 · present 8.00") != null);

    record.reset();
    try std.testing.expectEqual(@as(u32, 0), record.summary().frames);
    record.note(.{ .interval_ns = 16_666_667, .steps = 1, .shown_ns = 66_666_668 });
    try std.testing.expectEqual(@as(u32, 1), record.summary().motion_frames);
}

test "a frame that dropped the steps it could not afford says so: the game runs slow" {
    var record = Record{};
    record.note(.{ .interval_ns = 30_000_000, .steps = 1, .dropped = 1 });
    record.note(.{ .interval_ns = 30_000_000, .steps = 1, .dropped = 0 });
    record.note(.{ .interval_ns = 45_000_000, .steps = 1, .dropped = 2 });
    const summary = record.summary();
    try std.testing.expectEqual(@as(u64, 3), summary.dropped);
    var line: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&line);
    try writer.print("{f}", .{summary});
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "steps 0×0 1×3 2×0 3+×0, 3 dropped (the steps cost more than the time they simulate: the game ran slow)") != null);
    // A run that kept up says nothing of it.
    var kept = Record{};
    kept.note(.{ .interval_ns = 16_666_667, .steps = 1 });
    writer = std.Io.Writer.fixed(&line);
    try writer.print("{f}", .{kept.summary()});
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "dropped") == null);
}
