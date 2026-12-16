//! The split-sum builder, measured: a uniform sky stays uniform at every
//! roughness, a rough level is a blur of a sharp one, the irradiance of a
//! half-lit sphere is what the integral says, and the BRDF table lands on the
//! known end points (docs/RENDERING.md → "Environment").
const std = @import("std");
const ibl = @import("ibl.zig");
const sky = @import("sky.zig");

const allocator = std.testing.allocator;

fn texelOf(level: *const ibl.Level, column: usize, row: usize) sky.Vec3 {
    const index = (row * level.width + column) * 3;
    return .{ level.rgb[index], level.rgb[index + 1], level.rgb[index + 2] };
}

test "a uniform sky is the same colour at every roughness, and so is its irradiance" {
    var maps = try ibl.build(allocator, .{ .gradient = sky.Gradient.uniform(.{ 0.2, 0.4, 0.8 }) }, .{ .base_width = 32 });
    defer maps.deinit(allocator);
    for (&maps.levels) |*level| {
        for (0..level.height) |row| {
            for (0..level.width) |column| {
                const value = texelOf(level, column, row);
                try std.testing.expectApproxEqAbs(@as(f32, 0.2), value[0], 1e-4);
                try std.testing.expectApproxEqAbs(@as(f32, 0.8), value[2], 1e-4);
            }
        }
    }
    // A white Lambertian surface under a uniform sky of radiance L reflects
    // L, whichever way it faces.
    for ([_]sky.Vec3{ .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, -1 } }) |normal| {
        const irradiance = ibl.evalSh(&maps.sh, normal);
        try std.testing.expectApproxEqRel(@as(f32, 0.2), irradiance[0], 0.01);
        try std.testing.expectApproxEqRel(@as(f32, 0.8), irradiance[2], 0.01);
    }
}

test "the chain halves per level and ends at roughness 1" {
    var maps = try ibl.build(allocator, .{ .gradient = sky.Gradient.uniform(.{ 1, 1, 1 }) }, .{ .base_width = 64 });
    defer maps.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 64), maps.levels[0].width);
    try std.testing.expectEqual(@as(u32, 32), maps.levels[0].height);
    try std.testing.expectEqual(@as(u32, 2), maps.levels[ibl.level_count - 1].width);
    try std.testing.expectEqual(@as(u32, 1), maps.levels[ibl.level_count - 1].height);
}

test "roughness blurs the reflection: the sky's contrast shrinks level by level" {
    // A bright sky over a black ground: a mirror (level 0) sees full contrast
    // between straight up and straight down, a rough surface far less.
    const gradient = sky.Gradient{ .zenith = .{ 1, 1, 1 }, .horizon = .{ 1, 1, 1 }, .ground = .{ 0, 0, 0 } };
    var maps = try ibl.build(allocator, .{ .gradient = gradient }, .{ .base_width = 64 });
    defer maps.deinit(allocator);
    var previous: f32 = std.math.inf(f32);
    for (&maps.levels) |*level| {
        const top = texelOf(level, 0, 0)[0];
        const bottom = texelOf(level, 0, level.height - 1)[0];
        const contrast = top - bottom;
        try std.testing.expect(contrast < previous + 1e-4);
        previous = contrast;
    }
    // Sharp at the mirror, soft at roughness 1.
    try std.testing.expect(texelOf(&maps.levels[0], 0, 0)[0] - texelOf(&maps.levels[0], 0, maps.levels[0].height - 1)[0] > 0.9);
    try std.testing.expect(previous < 0.6);
    // Every value is a blend of 0 and 1, never outside it.
    for (&maps.levels) |*level| for (level.rgb) |value| try std.testing.expect(value >= -1e-5 and value <= 1 + 1e-5);
}

test "the irradiance of a sky lit above and dark below is the cosine integral" {
    // L = 1 above the horizon, 1 - sqrt(-y) below. Facing up: E/pi = 1.
    // Facing down: E/pi = 2 * integral_0^1 (1 - sqrt t) t dt = 0.2.
    const gradient = sky.Gradient{ .zenith = .{ 1, 1, 1 }, .horizon = .{ 1, 1, 1 }, .ground = .{ 0, 0, 0 } };
    var maps = try ibl.build(allocator, .{ .gradient = gradient }, .{ .base_width = 128 });
    defer maps.deinit(allocator);
    // Nine coefficients only approximate the step at the horizon: a few %.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ibl.evalSh(&maps.sh, .{ 0, 1, 0 })[0], 0.08);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), ibl.evalSh(&maps.sh, .{ 0, -1, 0 })[0], 0.08);
    // Sideways sits in between, and the sky has no preferred compass point.
    const east = ibl.evalSh(&maps.sh, .{ 1, 0, 0 })[0];
    const north = ibl.evalSh(&maps.sh, .{ 0, 0, -1 })[0];
    try std.testing.expect(east > 0.3 and east < 0.9);
    try std.testing.expectApproxEqAbs(east, north, 1e-3);
}

test "an HDRI keeps its bright spot where it is and spreads it with roughness" {
    // A black 64x32 panorama with a bright patch around +X (u = 0.75).
    const width = 64;
    const height = 32;
    const rgb = try allocator.alloc(f32, width * height * 3);
    defer allocator.free(rgb);
    @memset(rgb, 0);
    for (14..18) |row| {
        for (46..50) |column| {
            @memcpy(rgb[(row * width + column) * 3 ..][0..3], &[3]f32{ 50, 40, 30 });
        }
    }
    const panorama = sky.Panorama{ .width = width, .height = height, .rgb = rgb };
    var maps = try ibl.build(allocator, .{ .panorama = &panorama }, .{ .base_width = 64, .samples = 64 });
    defer maps.deinit(allocator);

    // The mirror level holds the patch where it was.
    try std.testing.expect(texelOf(&maps.levels[0], 48, 16)[0] > 40);
    try std.testing.expect(texelOf(&maps.levels[0], 16, 16)[0] == 0);
    // A rough level is dimmer at the peak and brighter beside it, still
    // centred on +X and dark on the opposite side.
    const rough = &maps.levels[3];
    const peak = texelOf(rough, rough.width * 3 / 4, rough.height / 2)[0];
    const opposite = texelOf(rough, rough.width / 4, rough.height / 2)[0];
    try std.testing.expect(peak < 40);
    try std.testing.expect(peak > opposite * 4);
    // The diffuse light comes from +X.
    try std.testing.expect(ibl.evalSh(&maps.sh, .{ 1, 0, 0 })[0] > ibl.evalSh(&maps.sh, .{ -1, 0, 0 })[0] * 3);
}

test "building is deterministic byte for byte" {
    const gradient = sky.Gradient{ .zenith = .{ 0.1, 0.25, 0.6 }, .horizon = .{ 0.55, 0.65, 0.8 }, .ground = .{ 0.18, 0.16, 0.14 } };
    var first = try ibl.build(allocator, .{ .gradient = gradient }, .{ .base_width = 32 });
    defer first.deinit(allocator);
    var second = try ibl.build(allocator, .{ .gradient = gradient }, .{ .base_width = 32 });
    defer second.deinit(allocator);
    for (first.levels, second.levels) |left, right| try std.testing.expectEqualSlices(f32, left.rgb, right.rgb);
    try std.testing.expectEqual(first.sh, second.sh);
}

test "the BRDF table: a smooth surface seen head-on reflects all of F0, a rough one less" {
    const lut = try ibl.brdfLut(allocator, 16, 256);
    defer allocator.free(lut);
    for (0..lut.len / 2) |index| {
        const scale = lut[index * 2];
        const bias = lut[index * 2 + 1];
        try std.testing.expect(scale >= 0 and bias >= 0);
        try std.testing.expect(scale + bias <= 1.02);
    }
    // Head-on and nearly smooth: F0 * A + B with A ~ 1 and B ~ 0.
    const smooth = ibl.integrateBrdf(1.0, 0.02, 512);
    try std.testing.expect(smooth[0] > 0.95);
    try std.testing.expect(smooth[1] < 0.02);
    // Grazing, smooth: the Fresnel bias grows.
    const grazing = ibl.integrateBrdf(0.1, 0.02, 512);
    try std.testing.expect(grazing[1] > smooth[1] + 0.1);
    // Rough loses energy to masking.
    const rough = ibl.integrateBrdf(0.5, 1.0, 512);
    try std.testing.expect(rough[0] + rough[1] < smooth[0] + smooth[1] - 0.2);
}

test "Hammersley starts at the origin and fills the square" {
    try std.testing.expectEqual([2]f32{ 0, 0 }, ibl.hammersley(0, 4));
    try std.testing.expectEqual([2]f32{ 0.25, 0.5 }, ibl.hammersley(1, 4));
    try std.testing.expectEqual([2]f32{ 0.5, 0.25 }, ibl.hammersley(2, 4));
    // A GGX half-vector is a unit vector on the upper hemisphere.
    const half = ibl.importanceSampleGgx(.{ 0.3, 0.7 }, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), @sqrt(half[0] * half[0] + half[1] * half[1] + half[2] * half[2]), 1e-5);
    try std.testing.expect(half[2] > 0);
}

test "measured: what a gradient sky and a 512-wide HDRI cost to build" {
    // Printed, never asserted (a shared machine's clock is not a budget).
    const io = @import("../util/blocking_io.zig").io();
    const gradient = sky.Gradient{ .zenith = .{ 0.1, 0.25, 0.6 }, .horizon = .{ 0.55, 0.65, 0.8 }, .ground = .{ 0.18, 0.16, 0.14 } };
    const started: std.Io.Timestamp = .now(io, .awake);
    var zonal = try ibl.build(allocator, .{ .gradient = gradient }, .{});
    const zonal_ns = started.durationTo(.now(io, .awake)).toNanoseconds();
    zonal.deinit(allocator);

    const width = 512;
    const height = 256;
    const rgb = try allocator.alloc(f32, width * height * 3);
    defer allocator.free(rgb);
    for (rgb, 0..) |*value, index| value.* = @as(f32, @floatFromInt(index % 97)) / 97.0;
    const panorama = sky.Panorama{ .width = width, .height = height, .rgb = rgb };
    const hdri_started: std.Io.Timestamp = .now(io, .awake);
    var full = try ibl.build(allocator, .{ .panorama = &panorama }, .{});
    const hdri_ns = hdri_started.durationTo(.now(io, .awake)).toNanoseconds();
    full.deinit(allocator);

    const lut_started: std.Io.Timestamp = .now(io, .awake);
    const lut = try ibl.brdfLut(allocator, 32, 128);
    const lut_ns = lut_started.durationTo(.now(io, .awake)).toNanoseconds();
    allocator.free(lut);
    std.debug.print("\n[ibl] build: gradient {d:.2} ms, 512x256 HDRI {d:.2} ms, BRDF LUT 32x32 {d:.2} ms\n", .{
        @as(f64, @floatFromInt(zonal_ns)) / 1e6,
        @as(f64, @floatFromInt(hdri_ns)) / 1e6,
        @as(f64, @floatFromInt(lut_ns)) / 1e6,
    });
}
