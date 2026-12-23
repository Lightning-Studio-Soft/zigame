const std = @import("std");
const taa_jitter = @import("taa_jitter.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");

test "the Halton sequence gives its known first terms" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), taa_jitter.halton(1, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), taa_jitter.halton(2, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), taa_jitter.halton(3, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), taa_jitter.halton(1, 3), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), taa_jitter.halton(2, 3), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 9.0), taa_jitter.halton(3, 3), 1e-6);
}

test "the jitter cycles through eight offsets inside half a pixel that average near zero" {
    var sum = [2]f32{ 0, 0 };
    for (0..taa_jitter.sequence_length) |frame| {
        const offset = taa_jitter.offset(frame);
        for (0..2) |axis| {
            try std.testing.expect(offset[axis] >= -0.5 and offset[axis] < 0.5);
            sum[axis] += offset[axis];
        }
    }
    try std.testing.expect(@abs(sum[0]) < 0.5 and @abs(sum[1]) < 0.5);
    try std.testing.expectEqual(taa_jitter.offset(3), taa_jitter.offset(3 + taa_jitter.sequence_length));
}

/// How many frames a picture is followed for here: six turns of the longest.
const followed = 6 * 76;

/// Where the samples fall that have `places` to go to, measured across lines that go
/// along the rows, along the columns and along both diagonals.
fn sidesOf(places: u32) [4][followed]f32 {
    var sides: [4][followed]f32 = undefined;
    for (0..followed) |frame| {
        const at = taa_jitter.turned(@intCast(frame + 1), places);
        for (&sides, [4]f32{ at[1], at[0], at[0] + at[1], at[0] - at[1] }) |*side, place| side[frame] = place;
    }
    return sides;
}

test "no speed on the screen keeps a thin line from the samples" {
    // A line half a shown pixel thick, at the scales 1, 0.67, 0.5 and 0.33.
    const cases = [_]struct { places: u32, thick: f32 }{ .{ .places = 8, .thick = 0.5 }, .{ .places = 20, .thick = 0.33 }, .{ .places = 32, .thick = 0.25 }, .{ .places = 76, .thick = 0.17 } };
    for (cases) |case| {
        const sides = sidesOf(case.places);
        // Samples thrown at random see it every `1 / thick` frames.
        const at_random = 1 / case.thick - 1;
        for (&sides) |*side| for (0..80) |step| {
            const speed = @as(f32, @floatFromInt(step)) / 80;
            const age = unseen(side, case.places, speed, case.thick);
            errdefer std.debug.print("\n[jitter] {d} places: a line that moves by {d:.2} pixels a frame was last seen {d:.1} frames ago on the mean, {d:.1} with samples at random\n", .{ case.places, speed, age, at_random });
            try std.testing.expect(age < 2 * at_random);
        };
    }
}

/// How many frames ago a line was last seen, on the mean over the places it can start
/// from and the frames after the first turn, when it moves by `speed` pixels a frame.
fn unseen(samples: []const f32, turn: usize, speed: f32, thick: f32) f32 {
    const starts = 24;
    var sum: u32 = 0;
    for (0..starts) |start| {
        const line = (@as(f32, @floatFromInt(start)) + 0.5) / starts;
        var age: u32 = 0;
        for (samples, 0..) |sample, frame| {
            const from = line - speed * @as(f32, @floatFromInt(frame)) - sample;
            age = if (from - @floor(from) < thick) 0 else age + 1;
            if (frame >= turn) sum += age;
        }
    }
    return @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(starts * (samples.len - turn)));
}

test "stripes as fine as the pixels go dark, light, dark and light on four frames in a row before long, wherever they lie" {
    for ([_]u32{ 8, 12, 20, 24, 32, 76 }) |places| for (sidesOf(places), 0..) |side, way| for (0..32) |step| {
        // How light they are where a frame's samples fall, on this frame and the three before.
        var light: [4]f32 = @splat(0);
        var quiet: u32 = 0;
        for (side, 0..) |sample, frame| {
            const place = @as(f32, @floatFromInt(step)) / 32 + sample;
            const before = light;
            light = .{ std.math.clamp(0.5 + 1.5 * @cos(std.math.tau * place), 0, 1), before[0], before[1], before[2] };
            const swings = [3]f32{ light[0] - light[1], light[1] - light[2], light[2] - light[3] };
            const least = @min(@abs(swings[0]), @abs(swings[1]), @abs(swings[2]));
            const in_turns = swings[0] * swings[1] < 0 and swings[1] * swings[2] < 0;
            quiet = if (frame >= 3 and in_turns and least > 0.33) 0 else quiet + 1;
            errdefer std.debug.print("\n[jitter] {d} places: stripes {d} thirty-seconds along, the way {d}, did not swing for {d} frames\n", .{ places, step, way, quiet });
            try std.testing.expect(quiet < 120);
        }
    };
}

test "a jittered projection moves every point by exactly the pixels asked, perspective or orthographic" {
    const width: f32 = 200;
    const height: f32 = 100;
    const projections = [_]math.Mat{
        math.perspectiveFovRh(math.toRadians(60), width / height, 0.1, 100),
        math.orthographicOffCenterRh(-4, 4, 2, -2, 0.1, 100),
    };
    for (projections) |projection| {
        const moved = taa_jitter.jitterProjection(projection, .{ 0.25, -0.4 }, width, height);
        for ([_]math.Vec{ math.vec4(1, 0.5, -3, 1), math.vec4(-2, -1, -40, 1) }) |point| {
            const before = zm.mul(point, projection);
            const after = zm.mul(point, moved);
            const shift_x = (after[0] / after[3] - before[0] / before[3]) * 0.5 * width;
            const shift_y = -(after[1] / after[3] - before[1] / before[3]) * 0.5 * height;
            try std.testing.expectApproxEqAbs(@as(f32, 0.25), shift_x, 1e-3);
            try std.testing.expectApproxEqAbs(@as(f32, -0.4), shift_y, 1e-3);
            // Depth is untouched.
            try std.testing.expectApproxEqAbs(before[2] / before[3], after[2] / after[3], 1e-6);
        }
    }
}
