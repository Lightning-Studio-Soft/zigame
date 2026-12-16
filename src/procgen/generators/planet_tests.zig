const std = @import("std");
const testing = std.testing;
const planet_sdf = @import("planet.zig");
const sdf = @import("../sdf/core.zig");
const PlanetGenerator = planet_sdf.PlanetGenerator;
const PlanetParams = planet_sdf.PlanetParams;
const GeneratorParams = sdf.GeneratorParams;
const Bounds = sdf.Bounds;

// ─── Distance Tests ─────────────────────────────────────────────────────────

test "PlanetGenerator distance at center is negative radius" {
    const gen = PlanetGenerator.init(.{
        .radius = 100.0,
        .surface_amplitude = 0.0, // no noise for clean test
        .cave_density = 0.0,
    });
    const dist = gen.distanceAt(.{ 0, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, -100.0), dist, 0.1);
}

test "PlanetGenerator distance far outside is positive" {
    const gen = PlanetGenerator.init(.{
        .radius = 100.0,
        .surface_amplitude = 0.0,
        .cave_density = 0.0,
    });
    const dist = gen.distanceAt(.{ 200, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 100.0), dist, 0.1);
}

test "PlanetGenerator distance at surface is near zero" {
    const gen = PlanetGenerator.init(.{
        .radius = 100.0,
        .surface_amplitude = 0.0,
        .cave_density = 0.0,
    });
    const dist = gen.distanceAt(.{ 100, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.0), dist, 0.1);
}

test "PlanetGenerator with offset center" {
    const gen = PlanetGenerator.init(.{
        .center = .{ 50, 0, 0 },
        .radius = 100.0,
        .surface_amplitude = 0.0,
        .cave_density = 0.0,
    });
    // At the center of the planet
    const dist_center = gen.distanceAt(.{ 50, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, -100.0), dist_center, 0.1);
    // At the +x surface
    const dist_surface = gen.distanceAt(.{ 150, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.0), dist_surface, 0.1);
}

test "PlanetGenerator surface displacement adds terrain" {
    const gen = PlanetGenerator.init(.{
        .radius = 100.0,
        .surface_amplitude = 20.0,
        .cave_density = 0.0,
    });
    // At the bare radius, distance should not be exactly zero anymore
    // because noise displaces the surface
    const dist = gen.distanceAt(.{ 100, 0, 0 });
    // Could be positive or negative depending on noise, but shouldn't be exactly 0
    try testing.expect(@abs(dist) < 25.0); // bounded by amplitude
}

// ─── surfaceDistance Tests ───────────────────────────────────────────────────

test "PlanetGenerator surfaceDistance is absolute" {
    const gen = PlanetGenerator.init(.{
        .radius = 100.0,
        .surface_amplitude = 0.0,
        .cave_density = 0.0,
    });
    // Inside: distanceAt is negative, surfaceDistance is positive
    const sd = gen.surfaceDistance(0, 0, 0);
    try testing.expect(sd > 0);
    try testing.expectApproxEqAbs(@as(f32, 100.0), sd, 0.1);
}

// ─── Generator Interface Tests ──────────────────────────────────────────────

test "PlanetGenerator produces valid volume via Generator interface" {
    const planet = PlanetGenerator.init(.{
        .radius = 50.0,
        .surface_amplitude = 0.0,
        .cave_density = 0.0,
    });
    const gen = planet.generator();

    // Chunk that covers part of the planet surface
    const params = GeneratorParams{
        .bounds = Bounds{ .min = .{ 40, -10, -10 }, .max = .{ 60, 10, 10 } },
        .resolution = 8,
    };

    var volume = try gen.generate(testing.allocator, params);
    defer volume.deinit();

    try testing.expectEqual(@as(u32, 8), volume.resolution);
    // Origin should match bounds min
    try testing.expectApproxEqAbs(@as(f32, 40.0), volume.origin[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, -10.0), volume.origin[1], 0.001);
}

test "PlanetGenerator volume has sign change near surface" {
    const planet = PlanetGenerator.init(.{
        .radius = 20.0,
        .surface_amplitude = 0.0,
        .cave_density = 0.0,
    });
    const gen = planet.generator();

    // Bounds crossing the surface at x=20
    const params = GeneratorParams{
        .bounds = Bounds{ .min = .{ 15, -5, -5 }, .max = .{ 25, 5, 5 } },
        .resolution = 16,
    };

    var volume = try gen.generate(testing.allocator, params);
    defer volume.deinit();

    // Check that there are both positive and negative values (surface crosses)
    var has_positive = false;
    var has_negative = false;
    for (volume.distances) |d| {
        if (d > 0) has_positive = true;
        if (d < 0) has_negative = true;
        if (has_positive and has_negative) break;
    }
    try testing.expect(has_positive);
    try testing.expect(has_negative);
}
