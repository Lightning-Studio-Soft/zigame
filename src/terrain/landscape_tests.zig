//! Our own landscape at the size of the largest map, measured: how wide its
//! cliff is in samples and how sharply it turns from one sample to the next,
//! and that no octave of it is finer than four samples (docs/RENDERING.md →
//! "Height maps").
const std = @import("std");
const landscape = @import("landscape.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The largest map as the flight test makes it: 8193 samples a side, its
/// features as large as a 2049 map's.
const side: u32 = 8193;
const large = landscape.Options{ .features = 24, .octaves = 10 };

/// The cliff is 6 % of the map's height (`landscape.zig`): 54 m on the 900 m
/// map of the flight test, at a metre a sample.
const cliff_metres: f32 = 0.06 * 900;

/// Degrees the ground turns over one sample, at most, walking up the cliff
/// along its steepest way from `foot`.
fn sharpestTurn(foot: [2]f32, way: [2]f32) f32 {
    var sharpest: f32 = 0;
    var before: ?f32 = null;
    var step: f32 = -2;
    while (step < 400) : (step += 1) {
        const low = landscape.cliffRise(side, foot[0] + way[0] * step, foot[1] + way[1] * step, large);
        const high = landscape.cliffRise(side, foot[0] + way[0] * (step + 1), foot[1] + way[1] * (step + 1), large);
        const angle = std.math.atan((high - low) * cliff_metres) * (180.0 / std.math.pi);
        if (before) |last| sharpest = @max(sharpest, @abs(angle - last));
        before = angle;
        if (low > 0.999) break;
    }
    return sharpest;
}

test "landscape: the cliff of the largest map turns from flat to steep over several samples wherever it is crossed" {
    var crossed: u32 = 0;
    var thinnest: f32 = std.math.inf(f32);
    var sharpest: f32 = 0;
    // Every 128th row, a sample at a time: where the cliff is half way up,
    // walk across it along its steepest way until it is flat on both sides.
    var row: u32 = 0;
    while (row < side) : (row += 128) {
        var before = landscape.cliffRise(side, 0, @floatFromInt(row), large);
        for (1..side) |index| {
            const column: f32 = @floatFromInt(index);
            const here = landscape.cliffRise(side, column, @floatFromInt(row), large);
            defer before = here;
            if ((before < 0.5) == (here < 0.5)) continue;
            const at = [2]f32{ column - 1 + (0.5 - before) / (here - before), @floatFromInt(row) };
            const step: f32 = 0.05;
            const slope = [2]f32{
                landscape.cliffRise(side, at[0] + step, at[1], large) - landscape.cliffRise(side, at[0] - step, at[1], large),
                landscape.cliffRise(side, at[0], at[1] + step, large) - landscape.cliffRise(side, at[0], at[1] - step, large),
            };
            const length = @sqrt(slope[0] * slope[0] + slope[1] * slope[1]);
            if (length == 0) continue;
            const way = [2]f32{ slope[0] / length, slope[1] / length };
            var wide: f32 = 0;
            var down: f32 = 0;
            for ([_]f32{ -1, 1 }) |sign| {
                var gone: f32 = 0;
                while (gone < 200) : (gone += step) {
                    const rise = landscape.cliffRise(side, at[0] + sign * way[0] * gone, at[1] + sign * way[1] * gone, large);
                    if (rise < 0.01 or rise > 0.99) break;
                }
                wide += gone;
                if (sign < 0) down = gone;
            }
            crossed += 1;
            thinnest = @min(thinnest, wide);
            sharpest = @max(sharpest, sharpestTurn(.{ at[0] - way[0] * down, at[1] - way[1] * down }, way));
        }
    }
    try expect(crossed > 20);
    // Measured over 1031 crossings: 3.2 samples from 1 to 99 % at the
    // thinnest and a turn of 82.7 degrees in one sample when the cliff rose
    // with the noise's own slope; 20.1 and 29.6 as it is drawn now.
    try expect(thinnest >= landscape.cliff_samples / 2);
    // Where the ground turns from flat to steep within one sample, at its
    // foot and its crest, the line where the sun leaves the wall falls inside
    // that one quad, and the quads draw it as a sawtooth one quad tall.
    try expect(sharpest <= 35);
}

test "landscape: no octave is finer than four samples, so nothing on the map changes faster than its samples can draw" {
    try expectEqual(@as(u32, 7), landscape.octavesFor(side, large));
    try expectEqual(@as(u32, 5), landscape.octavesFor(1025, .{ .octaves = 5 }));
    try expectEqual(@as(u32, 6), landscape.octavesFor(1025, .{}));
    // Asking for more than that is the same map.
    var at_most: [3 * 1025]u16 = undefined;
    var more: [3 * 1025]u16 = undefined;
    landscape.fillRows(&at_most, 1025, 0, 3, .{ .octaves = 6 });
    landscape.fillRows(&more, 1025, 0, 3, .{ .octaves = 12 });
    try std.testing.expectEqualSlices(u16, &at_most, &more);
}
