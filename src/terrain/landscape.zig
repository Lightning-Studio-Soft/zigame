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
    /// At most this many; fewer on a map too coarse for them (`octavesFor`).
    octaves: u32 = 9,
};

/// Fill rows `first..last` of a `side` x `side` map. Every sample depends only
/// on where it is, so threads can share the rows out.
pub fn fillRows(out: []u16, side: u32, first: usize, last: usize, options: Options) void {
    const scale = options.features / @as(f32, @floatFromInt(side - 1));
    var kept = options;
    kept.octaves = octavesFor(side, options);
    for (first..last) |row| for (0..side) |column| {
        const x = @as(f32, @floatFromInt(column)) * scale;
        const z = @as(f32, @floatFromInt(row)) * scale;
        out[row * side + column] = sampleAt(x, z, scale, kept);
    };
}

/// The octaves a `side` x `side` map is given: as many as asked, while the
/// finest is still four samples or more from crest to crest. A finer one is
/// noise from one sample to the next, which the samples cannot hold: it comes
/// out as speckle, and it doubles the zig-zag of every edge between a lit face
/// and a shaded one (`gpu/height_cliff_tests.zig`).
pub fn octavesFor(side: u32, options: Options) u32 {
    const samples_per_feature = @as(f32, @floatFromInt(side - 1)) / options.features;
    var octaves: u32 = 1;
    while (octaves < options.octaves and samples_per_feature / std.math.pow(f32, 2, @floatFromInt(octaves)) >= 4) octaves += 1;
    return octaves;
}

fn sampleAt(x: f32, z: f32, per_sample: f32, options: Options) u16 {
    const rolling = noise.fbm2d(options.seed, x, z, options.octaves, 2.0, 0.5);
    // A crest some samples wide: one a single sample wide stands in teeth.
    const fold = noise.fbm2d(options.seed +% 101, x * 0.7, z * 0.7, options.octaves, 2.0, 0.5);
    const ridge = 1 - (@sqrt(fold * fold + 0.0016) - 0.04) * 2;
    const mountains = std.math.clamp(noise.fbm2d(options.seed +% 13, x * 0.35, z * 0.35, 3, 2.0, 0.5) * 1.8 + 0.35, 0, 1);
    var height = 0.22 + rolling * 0.10 + mountains * ridge * ridge * 0.6;
    height += 0.06 * cliffAt(x, z, per_sample, options);
    return @round(std.math.clamp(height, 0, 1) * 65535);
}

/// The cliff's foot to its top in samples, wherever it is crossed. On the
/// largest map's 54 m cliff the ground then turns at most about 30 degrees
/// from one sample to the next. A narrower one turns from flat to steep
/// within one sample at its foot and at its crest; the line where the sun
/// leaves its wall falls inside those quads, which draw it as a sawtooth one
/// quad tall (`landscape_tests.zig`).
pub const cliff_samples: f32 = 32;

/// The least the cliff's line is taken to rise a unit of the noise's space:
/// where it barely tops its level, its own slope is near 0 and the distance
/// to it would leap from one side to the other; there the cliff is wider.
const least_steep: f32 = 0.5;

/// A cliff: the ground past a wandering line stands a step higher. 0 below
/// it, 1 on top, smoothly between over `cliff_samples` wherever it is
/// crossed, at a point of the noise's own space with `per_sample` of it
/// between two samples.
fn cliffAt(x: f32, z: f32, per_sample: f32, options: Options) f32 {
    const line = cliffLine(x, z, options);
    // The line's slope across the cliff's whole width, so the distance it
    // gives grows evenly from the foot to the top.
    const reach = per_sample * cliff_samples / 2;
    const along_x = (cliffLine(x + reach, z, options) - cliffLine(x - reach, z, options)) / (2 * reach);
    const along_z = (cliffLine(x, z + reach, options) - cliffLine(x, z - reach, options)) / (2 * reach);
    const steep = @max(@sqrt(along_x * along_x + along_z * along_z), least_steep);
    // Samples past the line, along the way it rises fastest.
    const past = (line - 0.13) / steep / per_sample;
    const up = std.math.clamp(past / cliff_samples + 0.5, 0, 1);
    return up * up * up * (up * (up * 6 - 15) + 10);
}

fn cliffLine(x: f32, z: f32, options: Options) f32 {
    return noise.fbm2d(options.seed +% 57, x * 0.5, z * 0.5, 4, 2.0, 0.5);
}

/// How far up the cliff a place on a `side` x `side` map is, 0 to 1, at a
/// column and row that may fall between samples: what a test measures the
/// cliff's width in samples by.
pub fn cliffRise(side: u32, column: f32, row: f32, options: Options) f32 {
    const scale = options.features / @as(f32, @floatFromInt(side - 1));
    return cliffAt(column * scale, row * scale, scale, options);
}

/// A `side` x `side` map. Caller owns the samples.
pub fn samples(allocator: std.mem.Allocator, side: u32, options: Options) error{OutOfMemory}![]u16 {
    const out = try allocator.alloc(u16, @as(usize, side) * side);
    fillRows(out, side, 0, side, options);
    return out;
}

test {
    _ = @import("landscape_tests.zig");
}
