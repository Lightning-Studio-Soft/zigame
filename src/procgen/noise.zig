/// Noise functions — Perlin gradient noise with seed-based prime hashing.
///
/// Based on FastNoise2 approach:
/// - Prime-number based hashing (no permutation table lookup — cache friendly)
/// - Seed parameter for variation
/// - Quintic interpolation (6t^5 - 15t^4 + 10t^3) for C2 continuity
/// - Batch-friendly scalar API (no global state)
///
/// All functions are deterministic, thread-safe, and SIMD-friendly.
const std = @import("std");
const math = @import("../math/vec.zig");

// --- Prime constants for hashing (FastNoise2 style) ---

const PRIME_X: i32 = 501125321;
const PRIME_Y: i32 = 1136930381;
const PRIME_Z: i32 = 1720413743;

// --- Interpolation ---

/// Quintic fade: 6t^5 - 15t^4 + 10t^3 (C2 continuous).
fn fade(t: f32) f32 {
    return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}

/// Linear interpolation.
fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + t * (b - a);
}

// --- Hashing ---

/// Hash function using prime multiplication (FastNoise2 style).
/// Produces well-distributed 32-bit hash from seed and prime-scaled coordinates.
fn hashPrimes2(seed: i32, a: i32, b: i32) i32 {
    var hash = seed;
    hash ^= (a ^ b);
    hash *%= @as(i32, 0x27d4eb2d);
    return (hash >> 15) ^ hash;
}

/// Hash function for 3D (seed + 3 prime-scaled coords).
fn hashPrimes3(seed: i32, a: i32, b: i32, c: i32) i32 {
    var hash = seed;
    hash ^= (a ^ b ^ c);
    hash *%= @as(i32, 0x27d4eb2d);
    return (hash >> 15) ^ hash;
}

// --- Gradient functions ---

/// 2D gradient dot product from hash.
/// Uses 8 gradient directions for good distribution.
fn gradDot2d(hash: i32, x: f32, y: f32) f32 {
    const h: u3 = @truncate(@as(u32, @bitCast(hash)));
    // 8 gradient directions matching FastNoise2
    const SQRT2: f32 = 1.4142135623730950488;
    const grad_x = [8]f32{ 1.0 + SQRT2, -(1.0 + SQRT2), 1.0 + SQRT2, -(1.0 + SQRT2), 1.0, -1.0, 1.0, -1.0 };
    const grad_y = [8]f32{ 1.0, 1.0, -1.0, -1.0, 1.0 + SQRT2, 1.0 + SQRT2, -(1.0 + SQRT2), -(1.0 + SQRT2) };
    return grad_x[h] * x + grad_y[h] * y;
}

/// 3D gradient dot product from hash.
fn gradDot3d(hash: i32, x: f32, y: f32, z: f32) f32 {
    const h_and_13: u32 = @as(u32, @bitCast(hash)) & 13;
    // If h < 8 then x, else y
    const u = if (h_and_13 < 8) x else y;
    // If h < 4 then y else if h is 12 then x else z
    const v = if (h_and_13 < 2) y else if (h_and_13 == 12) x else z;
    // Sign from hash bits
    const h_u32: u32 = @bitCast(hash);
    const sign_u: f32 = if (h_u32 & 1 == 0) @as(f32, 1.0) else @as(f32, -1.0);
    const sign_v: f32 = if (h_u32 & 2 == 0) @as(f32, 1.0) else @as(f32, -1.0);
    return u * sign_u + v * sign_v;
}

/// The integer cell of a floored coordinate. A coordinate past `i32` (a
/// `.gen.json` with `frequency: 10000` and eight octaves of lacunarity 4
/// reached 8e9 on a 200 m planet) or not a number is cell 0, never a panic: a
/// cloned project's graph crashed the editor at open (2026-11-18). Every coordinate inside the range is what it always was, so no
/// pinned digest moves.
fn cellOf(floored: f32) i32 {
    if (!(floored >= -2147483520.0 and floored <= 2147483520.0)) return 0;
    return @intFromFloat(floored);
}

// --- Public API ---

/// 2D Perlin noise with seed. Returns value in approximately [-1, 1].
///
/// Uses prime-number hashing (no permutation table) for better cache performance
/// and seed support. Based on FastNoise2.
pub fn perlin2d(seed: i32, x: f32, y: f32) f32 {
    // Small offset to avoid integer coordinate artifacts
    const px = x + 0.04902460144;
    const py = y + 0.02112610644;

    const floor_x = @floor(px);
    const floor_y = @floor(py);

    const xi: i32 = cellOf(floor_x);
    const yi: i32 = cellOf(floor_y);

    // Prime-scaled positions
    const pos_ax = xi *% PRIME_X;
    const pos_ay = yi *% PRIME_Y;
    const pos_bx = pos_ax +% PRIME_X;
    const pos_by = pos_ay +% PRIME_Y;

    // Local fractional coordinates
    const alpha_ax = px - floor_x;
    const alpha_ay = py - floor_y;
    const alpha_bx = alpha_ax - 1.0;
    const alpha_by = alpha_ay - 1.0;

    // Quintic interpolation weights
    const fade_x = fade(alpha_ax);
    const fade_y = fade(alpha_ay);

    // Bilinear interpolation of gradient dots
    const n00 = gradDot2d(hashPrimes2(seed, pos_ax, pos_ay), alpha_ax, alpha_ay);
    const n10 = gradDot2d(hashPrimes2(seed, pos_bx, pos_ay), alpha_bx, alpha_ay);
    const n01 = gradDot2d(hashPrimes2(seed, pos_ax, pos_by), alpha_ax, alpha_by);
    const n11 = gradDot2d(hashPrimes2(seed, pos_bx, pos_by), alpha_bx, alpha_by);

    const ix0 = lerp(n00, n10, fade_x);
    const ix1 = lerp(n01, n11, fade_x);

    // Normalization factor to bring output into [-1, 1] range
    return lerp(ix0, ix1, fade_y) * 0.579106986522674560546875;
}

/// 3D Perlin noise with seed. Returns value in approximately [-1, 1].
pub fn perlin3d(seed: i32, x: f32, y: f32, z: f32) f32 {
    // Small offsets to avoid integer coordinate artifacts
    const px = x + 0.04902460144;
    const py = y + 0.02112610644;
    const pz = z + 0.06403176963;

    const floor_x = @floor(px);
    const floor_y = @floor(py);
    const floor_z = @floor(pz);

    const xi: i32 = cellOf(floor_x);
    const yi: i32 = cellOf(floor_y);
    const zi: i32 = cellOf(floor_z);

    // Prime-scaled positions
    const pos_ax = xi *% PRIME_X;
    const pos_ay = yi *% PRIME_Y;
    const pos_az = zi *% PRIME_Z;
    const pos_bx = pos_ax +% PRIME_X;
    const pos_by = pos_ay +% PRIME_Y;
    const pos_bz = pos_az +% PRIME_Z;

    // Local fractional coordinates
    const alpha_ax = px - floor_x;
    const alpha_ay = py - floor_y;
    const alpha_az = pz - floor_z;
    const alpha_bx = alpha_ax - 1.0;
    const alpha_by = alpha_ay - 1.0;
    const alpha_bz = alpha_az - 1.0;

    // Quintic interpolation weights
    const fade_x = fade(alpha_ax);
    const fade_y = fade(alpha_ay);
    const fade_z = fade(alpha_az);

    // Trilinear interpolation of gradient dots
    const n000 = gradDot3d(hashPrimes3(seed, pos_ax, pos_ay, pos_az), alpha_ax, alpha_ay, alpha_az);
    const n100 = gradDot3d(hashPrimes3(seed, pos_bx, pos_ay, pos_az), alpha_bx, alpha_ay, alpha_az);
    const n010 = gradDot3d(hashPrimes3(seed, pos_ax, pos_by, pos_az), alpha_ax, alpha_by, alpha_az);
    const n110 = gradDot3d(hashPrimes3(seed, pos_bx, pos_by, pos_az), alpha_bx, alpha_by, alpha_az);
    const n001 = gradDot3d(hashPrimes3(seed, pos_ax, pos_ay, pos_bz), alpha_ax, alpha_ay, alpha_bz);
    const n101 = gradDot3d(hashPrimes3(seed, pos_bx, pos_ay, pos_bz), alpha_bx, alpha_ay, alpha_bz);
    const n011 = gradDot3d(hashPrimes3(seed, pos_ax, pos_by, pos_bz), alpha_ax, alpha_by, alpha_bz);
    const n111 = gradDot3d(hashPrimes3(seed, pos_bx, pos_by, pos_bz), alpha_bx, alpha_by, alpha_bz);

    const ix00 = lerp(n000, n100, fade_x);
    const ix10 = lerp(n010, n110, fade_x);
    const ix01 = lerp(n001, n101, fade_x);
    const ix11 = lerp(n011, n111, fade_x);

    const iy0 = lerp(ix00, ix10, fade_y);
    const iy1 = lerp(ix01, ix11, fade_y);

    return lerp(iy0, iy1, fade_z) * 0.964921414852142333984375;
}

/// Fractional Brownian Motion — layered noise for natural-looking terrain.
/// - `seed`: base seed for noise generation
/// - `octaves`: number of noise layers (typically 4-8)
/// - `lacunarity`: frequency multiplier per octave (typically 2.0)
/// - `persistence`: amplitude decay per octave (typically 0.5)
pub fn fbm2d(seed: i32, x: f32, y: f32, octaves: u32, lacunarity: f32, persistence: f32) f32 {
    var value: f32 = 0.0;
    var amplitude: f32 = 1.0;
    var frequency: f32 = 1.0;
    var max_value: f32 = 0.0;
    var oct_seed = seed;

    for (0..octaves) |_| {
        value += perlin2d(oct_seed, x * frequency, y * frequency) * amplitude;
        max_value += amplitude;
        amplitude *= persistence;
        frequency *= lacunarity;
        oct_seed +%= 1;
    }

    return value / max_value;
}

/// 3D FBM with seed.
pub fn fbm3d(seed: i32, x: f32, y: f32, z: f32, octaves: u32, lacunarity: f32, persistence: f32) f32 {
    var value: f32 = 0.0;
    var amplitude: f32 = 1.0;
    var frequency: f32 = 1.0;
    var max_value: f32 = 0.0;
    var oct_seed = seed;

    for (0..octaves) |_| {
        value += perlin3d(oct_seed, x * frequency, y * frequency, z * frequency) * amplitude;
        max_value += amplitude;
        amplitude *= persistence;
        frequency *= lacunarity;
        oct_seed +%= 1;
    }

    return value / max_value;
}

/// Ridge noise — inverted absolute value for mountain ridges.
pub fn ridge2d(seed: i32, x: f32, y: f32, octaves: u32, lacunarity: f32, persistence: f32) f32 {
    var value: f32 = 0.0;
    var amplitude: f32 = 1.0;
    var frequency: f32 = 1.0;
    var max_value: f32 = 0.0;
    var oct_seed = seed;

    for (0..octaves) |_| {
        var n = perlin2d(oct_seed, x * frequency, y * frequency);
        n = 1.0 - @abs(n);
        n = n * n; // Sharpen ridges
        value += n * amplitude;
        max_value += amplitude;
        amplitude *= persistence;
        frequency *= lacunarity;
        oct_seed +%= 1;
    }

    return value / max_value;
}

/// 3D Ridge noise for volumetric caves/overhangs.
pub fn ridge3d(seed: i32, x: f32, y: f32, z: f32, octaves: u32, lacunarity: f32, persistence: f32) f32 {
    var value: f32 = 0.0;
    var amplitude: f32 = 1.0;
    var frequency: f32 = 1.0;
    var max_value: f32 = 0.0;
    var oct_seed = seed;

    for (0..octaves) |_| {
        var n = perlin3d(oct_seed, x * frequency, y * frequency, z * frequency);
        n = 1.0 - @abs(n);
        n = n * n;
        value += n * amplitude;
        max_value += amplitude;
        amplitude *= persistence;
        frequency *= lacunarity;
        oct_seed +%= 1;
    }

    return value / max_value;
}

/// Billow noise — the absolute value of Perlin, folded so ridges become
/// rounded hills, remapped to about [-1, 1]. The cloud-like, puffy cousin of
/// `ridge3d` (docs/PROCGEN.md).
pub fn billow3d(seed: i32, x: f32, y: f32, z: f32, octaves: u32, lacunarity: f32, persistence: f32) f32 {
    var value: f32 = 0.0;
    var amplitude: f32 = 1.0;
    var frequency: f32 = 1.0;
    var max_value: f32 = 0.0;
    var oct_seed = seed;

    for (0..octaves) |_| {
        const layer = @abs(perlin3d(oct_seed, x * frequency, y * frequency, z * frequency)) * 2.0 - 1.0;
        value += layer * amplitude;
        max_value += amplitude;
        amplitude *= persistence;
        frequency *= lacunarity;
        oct_seed +%= 1;
    }

    return value / max_value;
}

/// Cellular (Worley / Voronoi) noise — the distance to the nearest of one
/// jittered feature point per unit cell, remapped from [0, ~1.3] to about
/// [-1, 1] (0 at a feature point, rising towards the cell walls). One
/// `@sqrt` per candidate and integer hashing otherwise: nothing in it comes
/// from a platform's libm.
pub fn cellular3d(seed: i32, x: f32, y: f32, z: f32) f32 {
    const px = x + 0.04902460144;
    const py = y + 0.02112610644;
    const pz = z + 0.06403176963;
    const floor_x = @floor(px);
    const floor_y = @floor(py);
    const floor_z = @floor(pz);
    const xi: i32 = cellOf(floor_x);
    const yi: i32 = cellOf(floor_y);
    const zi: i32 = cellOf(floor_z);

    var nearest: f32 = 4.0;
    var dz: i32 = -1;
    while (dz <= 1) : (dz += 1) {
        var dy: i32 = -1;
        while (dy <= 1) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 1) : (dx += 1) {
                const cx = xi +% dx;
                const cy = yi +% dy;
                const cz = zi +% dz;
                const hash = hashPrimes3(seed, cx *% PRIME_X, cy *% PRIME_Y, cz *% PRIME_Z);
                // Three jitters in [0, 1) out of one hash: ten bits each.
                const bits: u32 = @bitCast(hash);
                const jx = @as(f32, @floatFromInt(bits & 1023)) * (1.0 / 1024.0);
                const jy = @as(f32, @floatFromInt((bits >> 10) & 1023)) * (1.0 / 1024.0);
                const jz = @as(f32, @floatFromInt((bits >> 20) & 1023)) * (1.0 / 1024.0);
                const fx = @as(f32, @floatFromInt(cx)) + jx - px;
                const fy = @as(f32, @floatFromInt(cy)) + jy - py;
                const fz = @as(f32, @floatFromInt(cz)) + jz - pz;
                const dist = @sqrt(fx * fx + fy * fy + fz * fz);
                nearest = @min(nearest, dist);
            }
        }
    }
    return @min(nearest, 1.3) * (2.0 / 1.3) - 1.0;
}

/// Batch evaluate 2D noise at multiple points (for chunk generation).
/// Fills `output` with noise values for a grid of points.
/// More cache-friendly than calling perlin2d in nested loops.
pub fn batchPerlin2d(
    seed: i32,
    output: []f32,
    start_x: f32,
    start_y: f32,
    size_x: u32,
    size_y: u32,
    step: f32,
) void {
    var idx: usize = 0;
    for (0..size_y) |yi| {
        const y = start_y + @as(f32, @floatFromInt(yi)) * step;
        for (0..size_x) |xi| {
            const x = start_x + @as(f32, @floatFromInt(xi)) * step;
            output[idx] = perlin2d(seed, x, y);
            idx += 1;
        }
    }
}

/// Batch evaluate 3D noise for a volume (SDF generation).
pub fn batchPerlin3d(
    seed: i32,
    output: []f32,
    start_x: f32,
    start_y: f32,
    start_z: f32,
    size_x: u32,
    size_y: u32,
    size_z: u32,
    step: f32,
) void {
    var idx: usize = 0;
    for (0..size_z) |zi| {
        const z = start_z + @as(f32, @floatFromInt(zi)) * step;
        for (0..size_y) |yi| {
            const y = start_y + @as(f32, @floatFromInt(yi)) * step;
            for (0..size_x) |xi| {
                const x = start_x + @as(f32, @floatFromInt(xi)) * step;
                output[idx] = perlin3d(seed, x, y, z);
                idx += 1;
            }
        }
    }
}

/// Batch FBM 2D — fills output buffer with FBM values for a grid.
pub fn batchFbm2d(
    seed: i32,
    output: []f32,
    start_x: f32,
    start_y: f32,
    size_x: u32,
    size_y: u32,
    step: f32,
    frequency: f32,
    octaves: u32,
    lacunarity: f32,
    persistence: f32,
) void {
    var idx: usize = 0;
    for (0..size_y) |yi| {
        const y = (start_y + @as(f32, @floatFromInt(yi)) * step) * frequency;
        for (0..size_x) |xi| {
            const x = (start_x + @as(f32, @floatFromInt(xi)) * step) * frequency;
            output[idx] = fbm2d(seed, x, y, octaves, lacunarity, persistence);
            idx += 1;
        }
    }
}

/// Batch FBM 3D — fills output buffer for a volume grid.
pub fn batchFbm3d(
    seed: i32,
    output: []f32,
    start_x: f32,
    start_y: f32,
    start_z: f32,
    size_x: u32,
    size_y: u32,
    size_z: u32,
    step: f32,
    frequency: f32,
    octaves: u32,
    lacunarity: f32,
    persistence: f32,
) void {
    var idx: usize = 0;
    for (0..size_z) |zi| {
        const z = (start_z + @as(f32, @floatFromInt(zi)) * step) * frequency;
        for (0..size_y) |yi| {
            const y = (start_y + @as(f32, @floatFromInt(yi)) * step) * frequency;
            for (0..size_x) |xi| {
                const x = (start_x + @as(f32, @floatFromInt(xi)) * step) * frequency;
                output[idx] = fbm3d(seed, x, y, z, octaves, lacunarity, persistence);
                idx += 1;
            }
        }
    }
}

test {
    _ = @import("noise_tests.zig");
}
