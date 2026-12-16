//! **Image-based lighting, built on the CPU** — the split-sum model (Karis,
//! *Real Shading in Unreal Engine 4*, 2013) that makes a metal crate reflect
//! the sky instead of reading flat grey (docs/RENDERING.md → "Environment").
//!
//! Three things come out of one sky:
//!
//! - **The prefiltered specular panorama** (`Maps.levels`): an equirectangular
//!   mip chain where level `i` is the sky convolved with a GGX lobe of
//!   roughness `i / (level_count - 1)`. Level 0 is the sky itself (a mirror);
//!   the last is a soft blur. The shader samples it along the reflection
//!   vector at `lod = roughness × (level_count - 1)`.
//! - **The diffuse irradiance** (`Maps.sh`): nine spherical-harmonic
//!   coefficients (Ramamoorthi & Hanrahan 2001), already convolved with the
//!   clamped cosine and divided by π, so `evalSh(sh, n)` is the radiance a
//!   white Lambertian surface facing `n` reflects.
//! - **The BRDF lookup table** (`brdfLut`): the second half of the split sum,
//!   a scale and a bias on F0 per (N·V, roughness). It does not depend on the
//!   sky at all, so a renderer computes it once.
//!
//! **Cost, and why it is cheap enough to be CPU work.** A colour or gradient
//! sky is the same in every compass direction, so every row of every level is
//! one value repeated: the builder convolves ONE texel per row (`zonal`) — a
//! few hundred importance-sampled directions in all. An HDRI is convolved in
//! full with filtered importance sampling (each sample reads a pre-blurred
//! source mip whose texel matches the sample's solid angle, so 64 samples
//! give a smooth result). The renderer caches the result by the sky's
//! description and rebuilds only when that changes; the measured numbers are
//! in docs/RENDERING.md.
//!
//! Pure Zig, no GPU: `zig build test` covers every number here.
const std = @import("std");
const sky = @import("sky.zig");

pub const Vec3 = sky.Vec3;

/// Levels in the prefiltered chain: roughness 0, 0.2, 0.4, 0.6, 0.8, 1.
pub const level_count: usize = 6;
/// Width of level 0 (the sky as a mirror sees it); each level halves it.
pub const default_base_width: u32 = 256;

/// One level of a panorama chain: `width × height` RGB, rows top to bottom.
pub const Level = struct {
    width: u32,
    height: u32,
    rgb: []f32,

    fn panorama(self: *const Level) sky.Panorama {
        return .{ .width = self.width, .height = self.height, .rgb = self.rgb };
    }
};

/// What the lighting is built from.
pub const Source = union(enum) {
    /// A colour or gradient sky: the same in every compass direction.
    gradient: sky.Gradient,
    /// A decoded HDRI, in panorama space (the yaw is applied at lookup).
    panorama: *const sky.Panorama,
};

pub const Options = struct {
    /// Width of level 0; the height is half of it.
    base_width: u32 = default_base_width,
    /// Importance samples per texel for an HDRI.
    samples: u32 = 64,
    /// Importance samples per texel for a zonal (colour/gradient) sky — cheap,
    /// because one texel stands for a whole row.
    zonal_samples: u32 = 256,
};

/// The two sky-dependent halves of the split sum. Free with `deinit`.
pub const Maps = struct {
    levels: [level_count]Level,
    /// Irradiance ÷ π as nine RGB coefficients (`evalSh`).
    sh: [9]Vec3,

    pub fn deinit(self: *Maps, allocator: std.mem.Allocator) void {
        for (&self.levels) |*level| allocator.free(level.rgb);
        self.* = undefined;
    }
};

/// Build the prefiltered chain and the irradiance for `source`.
pub fn build(allocator: std.mem.Allocator, source: Source, options: Options) error{OutOfMemory}!Maps {
    const base_width = @max(options.base_width, 8);
    const base_height = base_width / 2;
    const zonal = source == .gradient;

    var maps: Maps = .{ .levels = undefined, .sh = undefined };
    var built: usize = 0;
    errdefer for (maps.levels[0..built]) |level| allocator.free(level.rgb);

    // Level 0: the sky itself at the base size.
    maps.levels[0] = try radianceLevel(allocator, source, base_width, base_height);
    built = 1;

    // The source mip chain every importance sample reads from.
    var source_chain = try MipChain.init(allocator, &maps.levels[0]);
    defer source_chain.deinit(allocator);

    const texel_solid_angle = 4.0 * std.math.pi / @as(f32, @floatFromInt(base_width * base_height));
    const samples = if (zonal) options.zonal_samples else options.samples;
    const plan = try allocator.alloc(Sample, @max(samples, 1));
    defer allocator.free(plan);

    for (1..level_count) |level_index| {
        const width = @max(base_width >> @intCast(level_index), 1);
        const height = @max(base_height >> @intCast(level_index), 1);
        const rgb = try allocator.alloc(f32, @as(usize, width) * height * 3);
        maps.levels[level_index] = .{ .width = width, .height = height, .rgb = rgb };
        built = level_index + 1;

        const roughness = @as(f32, @floatFromInt(level_index)) / @as(f32, @floatFromInt(level_count - 1));
        const used = planSamples(plan, roughness, texel_solid_angle);
        for (0..height) |row| {
            const v = (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(height));
            if (zonal) {
                const value = convolve(&source_chain, sky.directionOfUv(0.5, v), plan[0..used]);
                for (0..width) |column| @memcpy(rgb[(row * width + column) * 3 ..][0..3], &value);
                continue;
            }
            for (0..width) |column| {
                const u = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(width));
                const value = convolve(&source_chain, sky.directionOfUv(u, v), plan[0..used]);
                @memcpy(rgb[(row * width + column) * 3 ..][0..3], &value);
            }
        }
    }

    maps.sh = projectSh(&maps.levels[0]);
    return maps;
}

// ─── Spherical harmonics ────────────────────────────────────────────────────

/// The nine real SH basis functions at unit direction `n` (x, y, z world axes,
/// no swizzle — `shaders/environment.wgsl`'s `sh_irradiance` uses the same).
pub fn shBasis(n: Vec3) [9]f32 {
    const x = n[0];
    const y = n[1];
    const z = n[2];
    return .{
        0.282095,
        0.488603 * y,
        0.488603 * z,
        0.488603 * x,
        1.092548 * x * y,
        1.092548 * y * z,
        0.315392 * (3.0 * z * z - 1.0),
        1.092548 * x * z,
        0.546274 * (x * x - y * y),
    };
}

/// Irradiance ÷ π over the sphere of `level`, as nine coefficients with the
/// clamped-cosine convolution folded in (band weights π, 2π/3, π/4, each ÷ π).
pub fn projectSh(level: *const Level) [9]Vec3 {
    var sums: [9][3]f64 = @splat(.{ 0, 0, 0 });
    const width_f: f64 = @floatFromInt(level.width);
    const height_f: f64 = @floatFromInt(level.height);
    for (0..level.height) |row| {
        const v = (@as(f64, @floatFromInt(row)) + 0.5) / height_f;
        const theta = v * std.math.pi;
        // The solid angle of one texel in this row.
        const solid_angle = (2.0 * std.math.pi / width_f) * (std.math.pi / height_f) * @sin(theta);
        for (0..level.width) |column| {
            const u = (@as(f64, @floatFromInt(column)) + 0.5) / width_f;
            const direction = sky.directionOfUv(@floatCast(u), @floatCast(v));
            const basis = shBasis(direction);
            const index = (row * level.width + column) * 3;
            for (0..9) |term| {
                const weight = @as(f64, basis[term]) * solid_angle;
                for (0..3) |channel| sums[term][channel] += @as(f64, level.rgb[index + channel]) * weight;
            }
        }
    }
    const band = [9]f64{ 1.0, 2.0 / 3.0, 2.0 / 3.0, 2.0 / 3.0, 0.25, 0.25, 0.25, 0.25, 0.25 };
    var out: [9]Vec3 = undefined;
    for (0..9) |term| {
        for (0..3) |channel| out[term][channel] = @floatCast(sums[term][channel] * band[term]);
    }
    return out;
}

/// The radiance a white Lambertian surface facing `n` reflects (irradiance ÷
/// π), from `projectSh`'s coefficients. Never negative.
pub fn evalSh(sh: *const [9]Vec3, n: Vec3) Vec3 {
    const basis = shBasis(n);
    var out: Vec3 = .{ 0, 0, 0 };
    for (0..9) |term| {
        for (0..3) |channel| out[channel] += sh[term][channel] * basis[term];
    }
    for (&out) |*channel| channel.* = @max(channel.*, 0);
    return out;
}

// ─── GGX importance sampling ────────────────────────────────────────────────

/// One precomputed sample of a GGX lobe around +Z (N = V = R): the light
/// direction in that tangent frame, its cosine weight and the source mip it
/// reads.
const Sample = struct {
    direction: Vec3,
    weight: f32,
    lod: f32,
};

/// The `index`-th of `count` points of the Hammersley set.
pub fn hammersley(index: u32, count: u32) [2]f32 {
    const reversed = @bitReverse(index);
    return .{
        @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count)),
        @as(f32, @floatFromInt(reversed)) * (1.0 / 4294967296.0),
    };
}

/// A half-vector drawn from the GGX distribution of `roughness` (perceptual:
/// alpha = roughness²), in the tangent frame where the normal is +Z.
pub fn importanceSampleGgx(point: [2]f32, roughness: f32) Vec3 {
    const alpha = roughness * roughness;
    const phi = 2.0 * std.math.pi * point[0];
    const cos_theta = @sqrt((1.0 - point[1]) / (1.0 + (alpha * alpha - 1.0) * point[1]));
    const sin_theta = @sqrt(@max(0.0, 1.0 - cos_theta * cos_theta));
    return .{ sin_theta * @cos(phi), sin_theta * @sin(phi), cos_theta };
}

/// The GGX normal distribution at `n_dot_h` for perceptual `roughness`.
pub fn distributionGgx(n_dot_h: f32, roughness: f32) f32 {
    const alpha = roughness * roughness;
    const alpha2 = alpha * alpha;
    const denom = n_dot_h * n_dot_h * (alpha2 - 1.0) + 1.0;
    return alpha2 / (std.math.pi * denom * denom);
}

/// Fill `plan` with the lobe's samples; returns how many face the surface.
fn planSamples(plan: []Sample, roughness: f32, texel_solid_angle: f32) usize {
    var used: usize = 0;
    const count: u32 = @intCast(plan.len);
    for (0..plan.len) |index| {
        const half = importanceSampleGgx(hammersley(@intCast(index), count), roughness);
        const n_dot_h = half[2];
        // L = reflect(-V, H) with V = N = +Z.
        const light: Vec3 = .{ 2 * n_dot_h * half[0], 2 * n_dot_h * half[1], 2 * n_dot_h * half[2] - 1 };
        const n_dot_l = light[2];
        if (n_dot_l <= 0) continue;
        // pdf of L = D · N·H / (4 · V·H), and N·H = V·H here, so D / 4.
        const pdf = @max(distributionGgx(n_dot_h, roughness) / 4.0, 1e-6);
        const sample_solid_angle = 1.0 / (@as(f32, @floatFromInt(count)) * pdf);
        // Karis's filtered importance sampling: read the mip whose texels
        // are as big as this sample's share of the sphere (plus one level).
        const lod = if (roughness <= 0) 0 else @max(0.0, 0.5 * std.math.log2(sample_solid_angle / texel_solid_angle) + 1.0);
        plan[used] = .{ .direction = light, .weight = n_dot_l, .lod = lod };
        used += 1;
    }
    return used;
}

/// The lobe of `samples` around `normal`, read from `chain`.
fn convolve(chain: *const MipChain, normal: Vec3, samples: []const Sample) Vec3 {
    const up: Vec3 = if (@abs(normal[2]) < 0.999) .{ 0, 0, 1 } else .{ 1, 0, 0 };
    const tangent = normalize(cross(up, normal));
    const bitangent = cross(normal, tangent);
    var total: Vec3 = .{ 0, 0, 0 };
    var weight: f32 = 0;
    for (samples) |sample| {
        const direction: Vec3 = .{
            tangent[0] * sample.direction[0] + bitangent[0] * sample.direction[1] + normal[0] * sample.direction[2],
            tangent[1] * sample.direction[0] + bitangent[1] * sample.direction[1] + normal[1] * sample.direction[2],
            tangent[2] * sample.direction[0] + bitangent[2] * sample.direction[1] + normal[2] * sample.direction[2],
        };
        const value = chain.sample(direction, sample.lod);
        for (0..3) |channel| total[channel] += value[channel] * sample.weight;
        weight += sample.weight;
    }
    if (weight <= 0) return chain.sample(normal, 0);
    return .{ total[0] / weight, total[1] / weight, total[2] / weight };
}

// ─── The BRDF lookup table ──────────────────────────────────────────────────

/// The split sum's second half: for every (N·V, roughness) texel, the scale
/// and bias applied to F0 (`F0 × A + B`). `size × size` pairs, row = roughness
/// (0 at the top row's centre... 1), column = N·V, texel centres at
/// `(i + 0.5) / size`. Caller frees.
pub fn brdfLut(allocator: std.mem.Allocator, size: u32, samples: u32) error{OutOfMemory}![]f32 {
    const out = try allocator.alloc(f32, @as(usize, size) * size * 2);
    for (0..size) |row| {
        const roughness = (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(size));
        for (0..size) |column| {
            const n_dot_v = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(size));
            const pair = integrateBrdf(n_dot_v, roughness, samples);
            out[(row * size + column) * 2] = pair[0];
            out[(row * size + column) * 2 + 1] = pair[1];
        }
    }
    return out;
}

/// `F0 × A + B` for one (N·V, roughness), Monte-Carlo integrated.
pub fn integrateBrdf(n_dot_v_in: f32, roughness: f32, samples: u32) [2]f32 {
    const n_dot_v = @max(n_dot_v_in, 1e-4);
    const view: Vec3 = .{ @sqrt(1.0 - n_dot_v * n_dot_v), 0, n_dot_v };
    var scale: f32 = 0;
    var bias: f32 = 0;
    const count = @max(samples, 1);
    for (0..count) |index| {
        const half = importanceSampleGgx(hammersley(@intCast(index), count), roughness);
        const v_dot_h = dot(view, half);
        const light: Vec3 = .{
            2 * v_dot_h * half[0] - view[0],
            2 * v_dot_h * half[1] - view[1],
            2 * v_dot_h * half[2] - view[2],
        };
        const n_dot_l = @max(light[2], 0);
        const n_dot_h = @max(half[2], 0);
        if (n_dot_l <= 0) continue;
        const geometry = geometrySmithIbl(n_dot_v, n_dot_l, roughness);
        const visibility = geometry * @max(v_dot_h, 0) / @max(n_dot_h * n_dot_v, 1e-6);
        const fresnel = std.math.pow(f32, 1.0 - @max(v_dot_h, 0), 5.0);
        scale += (1.0 - fresnel) * visibility;
        bias += fresnel * visibility;
    }
    const inverse = 1.0 / @as(f32, @floatFromInt(count));
    return .{ scale * inverse, bias * inverse };
}

/// Smith-Schlick with the IBL remapping `k = alpha / 2`.
fn geometrySmithIbl(n_dot_v: f32, n_dot_l: f32, roughness: f32) f32 {
    const k = roughness * roughness / 2.0;
    const view = n_dot_v / (n_dot_v * (1.0 - k) + k);
    const light = n_dot_l / (n_dot_l * (1.0 - k) + k);
    return view * light;
}

// ─── Level 0 and the source chain ───────────────────────────────────────────

/// The sky itself at `width × height`.
fn radianceLevel(allocator: std.mem.Allocator, source: Source, width: u32, height: u32) error{OutOfMemory}!Level {
    const rgb = try allocator.alloc(f32, @as(usize, width) * height * 3);
    for (0..height) |row| {
        const v = (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(height));
        switch (source) {
            .gradient => |gradient| {
                const value = gradient.at(@cos(v * std.math.pi));
                for (0..width) |column| @memcpy(rgb[(row * width + column) * 3 ..][0..3], &value);
            },
            .panorama => |panorama| {
                for (0..width) |column| {
                    const value = resample(panorama, width, height, column, row);
                    @memcpy(rgb[(row * width + column) * 3 ..][0..3], &value);
                }
            },
        }
    }
    return .{ .width = width, .height = height, .rgb = rgb };
}

/// Texel (`column`, `row`) of a `width × height` resampling of `panorama`: the
/// average over the source texels it covers when shrinking, a bilinear read
/// when growing.
fn resample(panorama: *const sky.Panorama, width: u32, height: u32, column: usize, row: usize) Vec3 {
    const scale_x = @as(f32, @floatFromInt(panorama.width)) / @as(f32, @floatFromInt(width));
    const scale_y = @as(f32, @floatFromInt(panorama.height)) / @as(f32, @floatFromInt(height));
    if (scale_x <= 1 or scale_y <= 1) {
        const u = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(width));
        const v = (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(height));
        return panorama.sample(u, v);
    }
    const x0: usize = @intFromFloat(@floor(@as(f32, @floatFromInt(column)) * scale_x));
    const x1: usize = @min(panorama.width, @max(x0 + 1, @as(usize, @intFromFloat(@floor(@as(f32, @floatFromInt(column + 1)) * scale_x)))));
    const y0: usize = @intFromFloat(@floor(@as(f32, @floatFromInt(row)) * scale_y));
    const y1: usize = @min(panorama.height, @max(y0 + 1, @as(usize, @intFromFloat(@floor(@as(f32, @floatFromInt(row + 1)) * scale_y)))));
    var total: Vec3 = .{ 0, 0, 0 };
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const index = (y * panorama.width + x) * 3;
            for (0..3) |channel| total[channel] += panorama.rgb[index + channel];
        }
    }
    const count: f32 = @floatFromInt((x1 - x0) * (y1 - y0));
    return .{ total[0] / count, total[1] / count, total[2] / count };
}

/// Level 0 and its 2×2 box-filtered halvings down to one texel wide.
const MipChain = struct {
    levels: [max_levels]Level,
    count: usize,

    const max_levels = 16;

    fn init(allocator: std.mem.Allocator, base: *const Level) error{OutOfMemory}!MipChain {
        var chain: MipChain = .{ .levels = undefined, .count = 1 };
        // Level 0 is borrowed; the rest are owned.
        chain.levels[0] = base.*;
        errdefer chain.deinit(allocator);
        while (chain.count < max_levels) {
            const previous = &chain.levels[chain.count - 1];
            if (previous.width <= 1) break;
            const width = @max(previous.width / 2, 1);
            const height = @max(previous.height / 2, 1);
            const rgb = try allocator.alloc(f32, @as(usize, width) * height * 3);
            for (0..height) |row| {
                for (0..width) |column| {
                    var total: Vec3 = .{ 0, 0, 0 };
                    var taken: f32 = 0;
                    for (0..2) |dy| {
                        const source_row = @min(row * 2 + dy, previous.height - 1);
                        for (0..2) |dx| {
                            const source_column = @min(column * 2 + dx, previous.width - 1);
                            const index = (source_row * previous.width + source_column) * 3;
                            for (0..3) |channel| total[channel] += previous.rgb[index + channel];
                            taken += 1;
                        }
                    }
                    const index = (row * width + column) * 3;
                    for (0..3) |channel| rgb[index + channel] = total[channel] / taken;
                }
            }
            chain.levels[chain.count] = .{ .width = width, .height = height, .rgb = rgb };
            chain.count += 1;
        }
        return chain;
    }

    fn deinit(self: *MipChain, allocator: std.mem.Allocator) void {
        for (self.levels[1..self.count]) |level| allocator.free(level.rgb);
        self.count = 1;
    }

    /// Trilinear: bilinear in the two levels around `lod`, blended.
    fn sample(self: *const MipChain, direction: Vec3, lod: f32) Vec3 {
        const uv = sky.equirectUv(direction);
        const top: f32 = @floatFromInt(self.count - 1);
        const clamped = std.math.clamp(lod, 0.0, top);
        const lower: usize = @intFromFloat(@floor(clamped));
        const upper = @min(lower + 1, self.count - 1);
        const blend = clamped - @floor(clamped);
        const a = self.levels[lower].panorama().sample(uv[0], uv[1]);
        if (upper == lower or blend <= 0) return a;
        const b = self.levels[upper].panorama().sample(uv[0], uv[1]);
        return .{
            a[0] + (b[0] - a[0]) * blend,
            a[1] + (b[1] - a[1]) * blend,
            a[2] + (b[2] - a[2]) * blend,
        };
    }
};

fn dot(left: Vec3, right: Vec3) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn cross(left: Vec3, right: Vec3) Vec3 {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

fn normalize(value: Vec3) Vec3 {
    const length = @sqrt(dot(value, value));
    if (!(length > 0)) return .{ 0, 1, 0 };
    return .{ value[0] / length, value[1] / length, value[2] / length };
}

test {
    _ = @import("ibl_tests.zig");
}
