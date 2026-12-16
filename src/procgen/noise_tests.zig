const std = @import("std");
const expect = std.testing.expect;
const noise = @import("noise.zig");

const DEFAULT_SEED: i32 = 42;

test "perlin2d returns values in [-1, 1]" {
    var min: f32 = 1.0;
    var max: f32 = -1.0;
    var x: f32 = -10.0;
    while (x < 10.0) : (x += 0.37) {
        var y: f32 = -10.0;
        while (y < 10.0) : (y += 0.37) {
            const v = noise.perlin2d(DEFAULT_SEED, x, y);
            if (v < min) min = v;
            if (v > max) max = v;
        }
    }
    try expect(min >= -1.0);
    try expect(max <= 1.0);
}

test "perlin2d is deterministic" {
    const a = noise.perlin2d(DEFAULT_SEED, 1.5, 2.7);
    const b = noise.perlin2d(DEFAULT_SEED, 1.5, 2.7);
    try expect(a == b);
}

test "perlin2d different seeds produce different values" {
    const a = noise.perlin2d(1, 5.5, 3.7);
    const b = noise.perlin2d(2, 5.5, 3.7);
    try expect(a != b);
}

test "perlin3d returns values in [-1, 1]" {
    var min: f32 = 1.0;
    var max: f32 = -1.0;
    var x: f32 = -5.0;
    while (x < 5.0) : (x += 0.73) {
        var y: f32 = -5.0;
        while (y < 5.0) : (y += 0.73) {
            const v = noise.perlin3d(DEFAULT_SEED, x, y, 0.5);
            if (v < min) min = v;
            if (v > max) max = v;
        }
    }
    try expect(min >= -1.0);
    try expect(max <= 1.0);
}

test "fbm2d is normalized" {
    const v = noise.fbm2d(DEFAULT_SEED, 3.0, 7.0, 6, 2.0, 0.5);
    try expect(v >= -1.0);
    try expect(v <= 1.0);
}

test "fbm3d is normalized" {
    const v = noise.fbm3d(DEFAULT_SEED, 3.0, 7.0, 1.5, 6, 2.0, 0.5);
    try expect(v >= -1.0);
    try expect(v <= 1.0);
}

test "ridge2d produces positive values" {
    const v = noise.ridge2d(DEFAULT_SEED, 2.0, 4.0, 4, 2.0, 0.5);
    try expect(v >= 0.0);
    try expect(v <= 1.0);
}

test "ridge3d produces positive values" {
    const v = noise.ridge3d(DEFAULT_SEED, 2.0, 4.0, 1.0, 4, 2.0, 0.5);
    try expect(v >= 0.0);
    try expect(v <= 1.0);
}

test "batchPerlin2d fills output correctly" {
    var output: [16]f32 = undefined;
    noise.batchPerlin2d(DEFAULT_SEED, &output, 0.0, 0.0, 4, 4, 1.0);
    // All values should be in range
    for (output) |v| {
        try expect(v >= -1.0 and v <= 1.0);
    }
    // Should match individual calls
    const expected = noise.perlin2d(DEFAULT_SEED, 0.0, 0.0);
    try expect(output[0] == expected);
}

test "batchPerlin3d fills output correctly" {
    var output: [8]f32 = undefined;
    noise.batchPerlin3d(DEFAULT_SEED, &output, 0.0, 0.0, 0.0, 2, 2, 2, 1.0);
    for (output) |v| {
        try expect(v >= -1.0 and v <= 1.0);
    }
    const expected = noise.perlin3d(DEFAULT_SEED, 0.0, 0.0, 0.0);
    try expect(output[0] == expected);
}

test "batchFbm2d fills output correctly" {
    var output: [4]f32 = undefined;
    noise.batchFbm2d(DEFAULT_SEED, &output, 0.0, 0.0, 2, 2, 1.0, 0.05, 4, 2.0, 0.5);
    for (output) |v| {
        try expect(v >= -1.0 and v <= 1.0);
    }
}

test "a coordinate past i32, or not a number, is no panic: a cloned .gen.json with a huge frequency crashed the editor at open" {
    // Octave 6 of `frequency: 10000, lacunarity: 4` on a 200 m planet.
    const far: f32 = 8.19e9;
    _ = noise.perlin2d(DEFAULT_SEED, far, -far);
    _ = noise.perlin3d(DEFAULT_SEED, far, 1, -far);
    _ = noise.cellular3d(DEFAULT_SEED, -far, far, 2);
    const nan = std.math.nan(f32);
    _ = noise.perlin3d(DEFAULT_SEED, nan, 0, std.math.inf(f32));
    _ = noise.cellular3d(DEFAULT_SEED, nan, nan, nan);
    // Inside the range nothing moved (the golden digests pin the rest).
    try expect(noise.perlin2d(DEFAULT_SEED, 12.5, -3.25) == noise.perlin2d(DEFAULT_SEED, 12.5, -3.25));
}
