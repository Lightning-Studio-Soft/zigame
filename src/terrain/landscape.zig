//! **A landscape of our own**, written from numbers: ridged mountains, rolling
//! ground, a flat valley floor and a cliff. What the tests, the pictures and
//! the measurements of large terrains stand on, at any size up to the largest;
//! nothing of it is downloaded and nothing large is kept in the repository.
const std = @import("std");
const noise = @import("../procgen/noise.zig");

pub const Options = struct {
    seed: i32 = 7,
    /// The largest features across the whole map.
    features: f32 = 6,
    octaves: u32 = 9,
};

/// Fill rows `first..last` of a `side` x `side` map. Every sample depends only
/// on where it is, so threads can share the rows out.
pub fn fillRows(out: []u16, side: u32, first: usize, last: usize, options: Options) void {
    const scale = options.features / @as(f32, @floatFromInt(side - 1));
    for (first..last) |row| for (0..side) |column| {
        const x = @as(f32, @floatFromInt(column)) * scale;
        const z = @as(f32, @floatFromInt(row)) * scale;
        out[row * side + column] = sampleAt(x, z, options);
    };
}

fn sampleAt(x: f32, z: f32, options: Options) u16 {
    const rolling = noise.fbm2d(options.seed, x, z, options.octaves, 2.0, 0.5);
    // A crest some samples wide: one a single sample wide stands in teeth.
    const fold = noise.fbm2d(options.seed +% 101, x * 0.7, z * 0.7, options.octaves, 2.0, 0.5);
    const ridge = 1 - (@sqrt(fold * fold + 0.0016) - 0.04) * 2;
    const mountains = std.math.clamp(noise.fbm2d(options.seed +% 13, x * 0.35, z * 0.35, 3, 2.0, 0.5) * 1.8 + 0.35, 0, 1);
    var height = 0.22 + rolling * 0.10 + mountains * ridge * ridge * 0.6;
    // A cliff: the ground past a wandering line stands a step higher.
    const line = noise.fbm2d(options.seed +% 57, x * 0.5, z * 0.5, 4, 2.0, 0.5);
    const up = std.math.clamp((line - 0.12) / 0.02, 0, 1);
    height += 0.06 * up * up * (3 - 2 * up);
    return @round(std.math.clamp(height, 0, 1) * 65535);
}

/// A `side` x `side` map. Caller owns the samples.
pub fn samples(allocator: std.mem.Allocator, side: u32, options: Options) error{OutOfMemory}![]u16 {
    const out = try allocator.alloc(u16, @as(usize, side) * side);
    fillRows(out, side, 0, side, options);
    return out;
}
