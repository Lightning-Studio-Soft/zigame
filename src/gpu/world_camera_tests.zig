//! Tests for the view a frame is drawn from (`gpu/world_camera.zig`): what
//! the person who looks has asked of a camera's shake.
const std = @import("std");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const fight_camera = @import("../fighting/camera.zig");
const world_camera = @import("world_camera.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

test "a camera shakes the picture as much as the person who looks wants" {
    var world = World.init(allocator);
    defer world.deinit();
    const camera = try world.createEntity();
    try world.setComponent(camera, Transform, .{ .position = .{ 1, 2, 3, 1 } });
    var shaking: components.CameraComponent = .{};
    shaking.triggerShake(0.4, 1);
    shaking.tickShake(0.05);
    try world.setComponent(camera, components.CameraComponent, shaking);
    const offset = shaking.shakeOffset();
    try expect(@abs(offset[0]) > 0.05);

    const whole = world_camera.gameCamera(&world);
    try expectEqual(@as(f32, 1 + offset[0]), whole.pos[0]);
    world.viewer.shake = 0.5;
    const half = world_camera.gameCamera(&world);
    try expectApproxEqAbs(1 + offset[0] / 2, half.pos[0], 1e-6);
    try expectApproxEqAbs(2 + offset[1] / 2, half.pos[1], 1e-6);
    world.viewer.shake = 0;
    const still = world_camera.gameCamera(&world);
    try expectEqual(@as(f32, 1), still.pos[0]);
    try expectEqual(@as(f32, 2), still.pos[1]);
    // The game's own camera is as it was.
    try expectEqual(@as(f32, 0.4), world.getComponent(camera, components.CameraComponent).?.shake_intensity);
}

test "a hit in a fight shakes the picture as much as the person who looks wants" {
    var world = World.init(allocator);
    defer world.deinit();
    var fighters: [2]Entity = undefined;
    for (&fighters, [2]f32{ -0.6, 0.6 }) |*entity, across| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Transform, .{ .position = .{ across, 0, 0, 1 } });
        try world.setComponent(entity.*, components.Fighter, .{});
    }
    const stage = try world.createEntity();
    try world.setComponent(stage, Transform, .{});
    try world.setComponent(stage, components.FightStage, .{ .fighter_a = fighters[0], .fighter_b = fighters[1] });
    const camera = try world.createEntity();
    try world.setComponent(camera, Transform, .{});
    try world.setComponent(camera, components.CameraComponent, .{});
    try world.setComponent(camera, components.FightCamera, .{ .stage = stage, .shake = 0.02 });
    fight_camera.tick(&world, 1.0 / 60.0);
    const before = world_camera.gameCamera(&world);
    // The hit: twelve frames of hit-stop.
    world.getComponentMut(stage, components.FightStage).?.shake = 12;
    fight_camera.tick(&world, 1.0 / 60.0);
    const hit = world.getComponent(camera, Transform).?.*;
    const whole = world_camera.gameCamera(&world);
    try expectEqual(hit.position[0], whole.pos[0]);
    try expect(@abs(whole.pos[0] - before.pos[0]) > 0.1);

    world.viewer.shake = 0;
    const still = world_camera.gameCamera(&world);
    inline for (0..3) |axis| {
        try expectApproxEqAbs(before.pos[axis], still.pos[axis], 1e-6);
        try expectApproxEqAbs(before.forward[axis], still.forward[axis], 1e-6);
    }
    world.viewer.shake = 0.25;
    const quarter = world_camera.gameCamera(&world);
    try expectApproxEqAbs(before.pos[0] + (whole.pos[0] - before.pos[0]) / 4, quarter.pos[0], 1e-5);
    // What the replay and the other machine have is the shaken one.
    try expectEqual(hit.position[0], world.getComponent(camera, Transform).?.position[0]);
}
