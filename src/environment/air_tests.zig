//! The air's numbers (docs/RENDERING.md → "Air that light shines through"):
//! the slices, the height fog's closed form against adding it up, what a
//! volume packs to, and that no number from a file gets through unclean.
const std = @import("std");
const air = @import("air.zig");
const uniforms = @import("uniforms.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

test "a slice's depth and a depth's slice are each other's inverse, thin ones first" {
    for (0..65) |index| {
        const at = @as(f32, @floatFromInt(index)) / 64;
        try std.testing.expectApproxEqAbs(at, air.sliceAt(air.depthAt(at, 120), 120), 1e-4);
    }
    try std.testing.expectEqual(@as(f32, 0), air.depthAt(0, 120));
    try std.testing.expectApproxEqRel(@as(f32, 120), air.depthAt(1, 120), 1e-5);
    try std.testing.expect(air.depthAt(1.0 / 64.0, 120) < 0.3);
}

test "the height fog's closed form is what adding it up along the ray gives" {
    const medium = air.Medium.of(&.{ .air = true, .air_density = 0.05, .air_height = 3, .air_height_falloff = 0.2 });
    const rays = [_][3]f32{ .{ 0, 40, 80 }, .{ 40, 0, 80 }, .{ -10, 2, 30 }, .{ 5, 5, 50 }, .{ 10, 10.005, 50 }, .{ 2.9, 3.2, 10 } };
    for (rays) |ray| {
        var sum: f64 = 0;
        const steps = 20_000;
        for (0..steps) |index| {
            const share = (@as(f32, @floatFromInt(index)) + 0.5) / steps;
            sum += medium.densityAt(std.math.lerp(ray[0], ray[1], share)) * ray[2] / steps;
        }
        try std.testing.expectApproxEqRel(@as(f32, @floatCast(sum)), medium.opticalDepth(ray[0], ray[1], ray[2]), 2e-3);
    }
}

test "the phase adds up to one over the sphere, ahead and behind alike" {
    for ([_]f32{ -0.5, 0, 0.6, 0.85 }) |anisotropy| {
        var sum: f64 = 0;
        const steps = 20_000;
        for (0..steps) |index| {
            const cosine = (@as(f32, @floatFromInt(index)) + 0.5) / steps * 2 - 1;
            sum += air.phase(cosine, anisotropy) * 2 * std.math.pi * 2.0 / steps;
        }
        try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 5e-3);
    }
}

test "a volume packs the way from the world into its own frame" {
    var placed = Transform{};
    placed.position = math.vec3(10, 2, -5);
    placed.scale = math.vec3(2, 1, 1);
    const volume = air.packVolume(&.{ .size = math.vec3(4, 2, 6), .density = 0.3 }, placed.toMat4()).?;
    // Its right side, 4 m from the middle: 1 along its own x.
    const side = [4]f32{ 14, 2, -5, 1 };
    var local: [3]f32 = undefined;
    for (0..3) |axis| {
        local[axis] = 0;
        for (0..4) |lane| local[axis] += volume.rows[axis][lane] * side[lane];
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1), local[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), local[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), local[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, @sqrt(16.0 + 1 + 9)), volume.bounds[3], 1e-4);
}

test "no number a file or a script can hold reaches the shaders unclean" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const vectors = [_]math.Vec{ @splat(nan), @splat(inf), @splat(-inf), @splat(3e38) };
    for ([_]f32{ nan, inf, -inf, 3e38, -3e38 }, 0..) |bad, index| {
        const vector = vectors[index % vectors.len];
        const medium = air.Medium.of(&.{
            .air = true,
            .air_density = bad,
            .air_color = vector,
            .air_height = bad,
            .air_height_falloff = bad,
            .air_anisotropy = bad,
            .air_distance = bad,
            .air_ambient = bad,
            .air_light = bad,
            .air_noise = bad,
            .air_noise_size = bad,
            .air_wind = vector,
        });
        const packed_air = air.lookup(&medium, air.Quality.high.grid(false), .{ 0, 0, 1 }, .{ .light = .{ bad, bad, bad } }, .{ bad, bad, bad });
        for (std.mem.bytesAsSlice(f32, std.mem.asBytes(&packed_air))) |value| try std.testing.expect(std.math.isFinite(value));
        for (air.windOffset(&medium, bad)) |value| try std.testing.expect(std.math.isFinite(value));
        if (air.packVolume(&.{ .size = vector, .density = bad, .softness = bad, .color = vector }, math.identity())) |volume| {
            for (std.mem.bytesAsSlice(f32, std.mem.asBytes(&volume))) |value| try std.testing.expect(std.math.isFinite(value));
        }
        var placed = math.identity();
        placed[3] = vector;
        if (air.packVolume(&.{}, placed)) |volume| {
            for (std.mem.bytesAsSlice(f32, std.mem.asBytes(&volume))) |value| try std.testing.expect(std.math.isFinite(value));
        }
    }
    try std.testing.expect(air.packVolume(&.{ .size = math.vec3(0, 1, 1) }, math.identity()) == null);
    try std.testing.expect(air.packVolume(&.{ .density = 0 }, math.identity()) == null);
}

test "a scene with no air packs the bytes it always did, and none for the air" {
    const sh: [9][3]f32 = @splat(.{ 0.5, 0.5, 0.5 });
    const block = uniforms.pack(&.{}, &sh, 5, false);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&block.air), 0));
    try std.testing.expectEqual(@as(usize, 400), @offsetOf(uniforms.EnvUniforms, "air"));
}

test "auto takes the small grid on a slow card and the fine one on a fast" {
    try std.testing.expectEqual(air.Quality.low.grid(false), air.Quality.auto.grid(true));
    try std.testing.expectEqual(air.Quality.high.grid(true), air.Quality.auto.grid(false));
    // WebGPU's smallest promise for a 2D texture's side is 8192.
    for ([_]air.Quality{ .low, .medium, .high }) |quality| {
        const atlas = quality.grid(false).atlas();
        try std.testing.expect(atlas[0] <= 8192 and atlas[1] <= 8192);
    }
}
