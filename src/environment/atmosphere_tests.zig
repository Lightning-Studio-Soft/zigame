//! The atmosphere sky on the CPU (docs/RENDERING.md → "Atmosphere"): blue
//! overhead at noon, red toward a setting sun, dark at night, black past the
//! top of the air from orbit with a lit limb; the sun's path through a day;
//! the day passing in the tick; the light a camera gets through the air.
const std = @import("std");
const atmosphere = @import("atmosphere.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");

const Environment = components.Environment;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn environmentAt(hours: f32) Environment {
    return .{ .sky = .atmosphere, .time_of_day = hours, .sun_tilt = 0 };
}

/// A camera 2 m above a 240 m planet's north pole.
fn onTheGround(hours: f32) atmosphere.Frame {
    const environment = environmentAt(hours);
    return atmosphere.Frame.of(&environment, .{ 0, 242, 0 }, .{ .center = .{ 0, 0, 0 }, .radius = 240 });
}

test "the sun rises in +X at six, stands overhead at noon, sets in -X at eighteen and is under the world at midnight" {
    const tolerance = 1e-5;
    const sunrise = atmosphere.sunDirection(6, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 1), sunrise[0], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, 0), sunrise[1], tolerance);
    const noon = atmosphere.sunDirection(12, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 1), noon[1], tolerance);
    const sunset = atmosphere.sunDirection(18, 0);
    try std.testing.expectApproxEqAbs(@as(f32, -1), sunset[0], tolerance);
    const midnight = atmosphere.sunDirection(0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, -1), midnight[1], tolerance);
    // A tilted path leans the noon sun toward +Z.
    const leaning = atmosphere.sunDirection(12, 30);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8660254), leaning[1], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), leaning[2], tolerance);
    // The clock wraps and a NaN is noon.
    try std.testing.expectApproxEqAbs(noon[1], atmosphere.sunDirection(36, 0)[1], tolerance);
    try std.testing.expectApproxEqAbs(noon[1], atmosphere.sunDirection(std.math.nan(f32), 0)[1], tolerance);
}

test "at noon the sky overhead is blue and brighter than at night; the horizon is paler than the zenith" {
    const noon = onTheGround(12);
    const zenith = noon.radiance(.{ 0, 1, 0 });
    try expect(zenith[2] > zenith[1] and zenith[1] > zenith[0]);
    try expect(zenith[2] > 0.05);
    const horizon = noon.radiance(.{ 1, 0.03, 0 });
    // Paler: the horizon's red share is larger than the zenith's.
    try expect(horizon[0] / horizon[2] > zenith[0] / zenith[2]);
    const night = onTheGround(0).radiance(.{ 0, 1, 0 });
    try expect(night[2] < zenith[2] * 0.05);
    // Never below the night floor.
    for (0..3) |channel| try expect(night[channel] >= atmosphere.night_floor[channel]);
}

test "a setting sun warms the horizon under it: its red share grows several times over noon's" {
    const evening = onTheGround(17.9);
    const toward = evening.radiance(.{ -1, 0.04, 0 });
    const noon = onTheGround(12).radiance(.{ -1, 0.04, 0 });
    // On a small world a low sun crosses a few thicknesses of air, not
    // earth's forty: warmer, not crimson (docs/RENDERING.md → "Atmosphere").
    try expect(toward[0] / toward[2] > 1.5 * (noon[0] / noon[2]));
    // Thicker air reddens it further.
    var thick = environmentAt(17.9);
    thick.atmosphere_density = 3;
    const thick_frame = atmosphere.Frame.of(&thick, .{ 0, 242, 0 }, .{ .center = .{ 0, 0, 0 }, .radius = 240 });
    const thick_toward = thick_frame.radiance(.{ -1, 0.04, 0 });
    try expect(thick_toward[0] / thick_toward[2] > toward[0] / toward[2]);
}

test "from orbit, space is black and the limb of the air is lit" {
    const environment = environmentAt(12);
    // 1,160 m above a 240 m planet: outside its 24 m of air, looking past it.
    const orbit = atmosphere.Frame.of(&environment, .{ 0, 1400, 0 }, .{ .center = .{ 0, 0, 0 }, .radius = 240 });
    const space = orbit.radiance(.{ 0, 1, 0 });
    for (0..3) |channel| try expectEqual(atmosphere.night_floor[channel], space[channel]);
    // A ray that grazes the air just above the ground beside the planet: the limb.
    const limb_direction = [3]f32{ 245, -1400, 0 };
    const limb = orbit.radiance(limb_direction);
    try expect(limb[2] > space[2] * 10);
}

test "the sun's light through the air: its own colour at noon, redder low, nothing once the planet hides it" {
    const noon = onTheGround(12).sunlight();
    for (0..3) |channel| try std.testing.expectApproxEqAbs(@as(f32, 1), noon[channel], 0.02);
    const low = onTheGround(17.7).sunlight();
    try expect(low[0] > low[2] * 1.5);
    const night = onTheGround(0).sunlight();
    for (night) |channel| try expectEqual(@as(f32, 0), channel);
}

test "a scene with no planet stands on an earth whose ground is y = 0, and the sky is blue at noon" {
    const environment = environmentAt(12);
    const frame = atmosphere.Frame.of(&environment, .{ 0, 2, 0 }, null);
    try std.testing.expectApproxEqAbs(atmosphere.earth_ground_radius + 2, frame.camera[1], 1);
    const zenith = frame.radiance(.{ 0, 1, 0 });
    try expect(zenith[2] > zenith[0]);
}

test "the day passes in the tick: 24 hours every day_length seconds, and 0 holds the clock" {
    var world = world_mod.World.init(std.testing.allocator);
    defer world.deinit();
    const sky = try world.createEntity();
    try world.setComponent(sky, Environment, .{ .sky = .atmosphere, .time_of_day = 23, .day_length = 240 });
    // Ten seconds of a four-minute day is an hour.
    for (0..600) |_| atmosphere.advanceDay(&world, 1.0 / 60.0);
    const after = world.getComponent(sky, Environment).?.time_of_day;
    try std.testing.expectApproxEqAbs(@as(f32, 0), after, 0.01);
    world.getComponentMut(sky, Environment).?.day_length = 0;
    atmosphere.advanceDay(&world, 5);
    try expectEqual(after, world.getComponent(sky, Environment).?.time_of_day);
}

test "the gradient the lighting is built from follows the sky: bright blue by day, dark by night" {
    const day = onTheGround(12).gradientAt();
    const night = onTheGround(0).gradientAt();
    try expect(day.zenith[2] > night.zenith[2] * 10);
    try expect(day.horizon[2] > 0);
    try expect(day.ground[2] < day.horizon[2]);
}
