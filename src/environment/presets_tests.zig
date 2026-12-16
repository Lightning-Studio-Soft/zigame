//! Sun presets as plain values: where each one puts the sun, what it writes
//! into the scene and — just as much — what it leaves alone.
const std = @import("std");
const presets = @import("presets.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const allocator = std.testing.allocator;

fn expectDirection(expected: math.Vec, actual: math.Vec) !void {
    for (0..3) |lane| {
        const wanted: [4]f32 = expected;
        const got: [4]f32 = actual;
        try std.testing.expectApproxEqAbs(wanted[lane], got[lane], 1e-4);
    }
}

test "the sun direction: straight down at 90 degrees, along +Z from a sun ahead, +X from one on the left" {
    try expectDirection(math.vec3(0, -1, 0), presets.sunDirection(90, 0));
    try expectDirection(math.vec3(0, 0, 1), presets.sunDirection(0, 0));
    try expectDirection(math.vec3(1, 0, 0), presets.sunDirection(0, 90));
    // Every preset's sun is above the horizon, so its light goes down.
    for (presets.names) |name| {
        const chosen = presets.values(presets.Preset.fromName(name).?);
        try std.testing.expect(presets.sunDirection(chosen.sun_elevation, chosen.sun_azimuth)[1] < 0);
    }
    try std.testing.expect(presets.Preset.fromName("dawn") == null);
}

test "rotationToward turns -Z onto the direction, including straight back" {
    const directions = [_]math.Vec{
        math.vec3(0, -1, 0),
        math.vec3(0, 0, -1),
        math.vec3(0, 0, 1),
        math.normalize3(math.vec3(0.3, -0.8, 0.5)),
        presets.sunDirection(8, 50),
    };
    for (directions) |direction| {
        const rotation = presets.rotationToward(direction);
        try expectDirection(direction, math.rotate(rotation, math.vec3_forward));
    }
}

test "presets differ where it matters: sunset is low and warm, night is dim and blue" {
    const noon = presets.values(.noon);
    const sunset = presets.values(.sunset);
    const night = presets.values(.night);
    try std.testing.expect(sunset.sun_elevation < 15 and noon.sun_elevation > 45);
    try std.testing.expect(sunset.sun_color[0] > sunset.sun_color[2] * 2);
    try std.testing.expect(sunset.horizon[0] > sunset.horizon[2] * 2);
    try std.testing.expect(night.sun_intensity < noon.sun_intensity / 4);
    try std.testing.expect(night.sun_color[2] > night.sun_color[0]);
    try std.testing.expect(night.zenith[2] < 0.05);
}

test "apply on an empty scene makes the Environment and the Sun and writes the preset" {
    var world = World.init(allocator);
    defer world.deinit();
    const applied = try presets.apply(&world, .sunset);
    try std.testing.expect(applied.created_environment and applied.created_sun);
    try std.testing.expectEqualStrings("Environment", world.getName(applied.environment).?);
    try std.testing.expectEqualStrings("Sun", world.getName(applied.sun).?);

    const chosen = presets.values(.sunset);
    const environment = world.getComponent(applied.environment, components.Environment).?;
    try std.testing.expectEqual(components.EnvironmentSky.gradient, environment.sky);
    try std.testing.expectEqual(chosen.horizon, environment.horizon_color);
    try std.testing.expectEqual(chosen.fog_color, environment.fog_color);
    const light = world.getComponent(applied.sun, components.LightComponent).?;
    try std.testing.expectEqual(components.LightKind.directional, light.kind);
    try std.testing.expectEqual(chosen.sun_intensity, light.intensity);
    const transform = world.getComponent(applied.sun, Transform).?;
    try expectDirection(presets.sunDirection(chosen.sun_elevation, chosen.sun_azimuth), transform.forward());
}

test "apply keeps the person's choices: fog mode, distances, shadow quality, HDRI path, the sun's position and shadow switch" {
    var world = World.init(allocator);
    defer world.deinit();
    const holder = try world.createNamedEntity("Sky");
    var mine = components.Environment{ .sky = .hdri, .fog = .linear, .fog_start = 3, .fog_end = 9, .shadow_quality = .low };
    mine.setHdri("assets/skies/dusk.hdr");
    try world.setComponent(holder, components.Environment, mine);
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point });
    const moon = try world.createNamedEntity("Moon");
    try world.setComponent(moon, Transform, Transform.ident.translate(math.vec3(4, 20, -3)));
    try world.setComponent(moon, components.LightComponent, .{ .kind = .directional, .cast_shadows = false });

    const applied = try presets.apply(&world, .night);
    try std.testing.expect(!applied.created_environment and !applied.created_sun);
    try std.testing.expectEqual(holder, applied.environment);
    // The first DIRECTIONAL light, not the first light.
    try std.testing.expectEqual(moon, applied.sun);

    const environment = world.getComponent(holder, components.Environment).?;
    try std.testing.expectEqual(components.EnvironmentSky.gradient, environment.sky);
    try std.testing.expectEqual(components.EnvironmentFog.linear, environment.fog);
    try std.testing.expectEqual(@as(f32, 3), environment.fog_start);
    try std.testing.expectEqual(@as(f32, 9), environment.fog_end);
    try std.testing.expectEqual(components.EnvironmentShadowQuality.low, environment.shadow_quality);
    try std.testing.expectEqualStrings("assets/skies/dusk.hdr", environment.getHdri());
    const light = world.getComponent(moon, components.LightComponent).?;
    try std.testing.expect(!light.cast_shadows);
    const position: [4]f32 = world.getComponent(moon, Transform).?.position;
    try std.testing.expectEqual([4]f32{ 4, 20, -3, 0 }, position);
    // The point lamp is untouched.
    try std.testing.expectEqual(@as(f32, 1), world.getComponent(lamp, components.LightComponent).?.intensity);
}

test "a sun parented to a turned rig still shines where the preset says" {
    var world = World.init(allocator);
    defer world.deinit();
    const rig = try world.createNamedEntity("Rig");
    try world.setComponent(rig, Transform, Transform.ident.withRotation(math.vec3_up, math.toRadians(70)));
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident);
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional });
    try world.setParent(sun, rig);

    _ = try presets.apply(&world, .noon);
    const chosen = presets.values(.noon);
    const shines = world_matrices.transformOf(&world, sun).forward();
    try expectDirection(presets.sunDirection(chosen.sun_elevation, chosen.sun_azimuth), shines);
}

test "Environment{} is the noon sky, so adding the component and picking noon agree" {
    const defaults = components.Environment{};
    const noon = presets.values(.noon);
    try std.testing.expectEqual(noon.zenith, defaults.zenith_color);
    try std.testing.expectEqual(noon.horizon, defaults.horizon_color);
    try std.testing.expectEqual(noon.ground, defaults.ground_color);
    try std.testing.expectEqual(noon.fog_color, defaults.fog_color);
}

test "a preset's rotation never writes -0 into a scene file" {
    for (presets.names) |name| {
        const chosen = presets.values(presets.Preset.fromName(name).?);
        const lanes: [4]f32 = presets.rotationToward(presets.sunDirection(chosen.sun_elevation, chosen.sun_azimuth));
        for (lanes) |lane| try std.testing.expect(!(lane == 0 and std.math.signbit(lane)));
    }
}
