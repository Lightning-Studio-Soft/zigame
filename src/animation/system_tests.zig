//! Tests for `animation/system.zig`'s `tick`.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const system = @import("system.zig");

const World = world_mod.World;

test "tick advances time for a playing Animator next to an asset MeshRenderer" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const fox = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/fox.glb");
    try world.setComponent(fox, components.MeshRenderer, renderer);
    try world.setComponent(fox, components.Animator, .{ .speed = 2.0 });

    system.tick(&world, 0.5);

    try std.testing.expectApproxEqAbs(@as(f32, 1.0), world.getComponent(fox, components.Animator).?.time, 1e-6);
}

test "tick does nothing while playing is false" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const fox = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/fox.glb");
    try world.setComponent(fox, components.MeshRenderer, renderer);
    try world.setComponent(fox, components.Animator, .{ .playing = false });

    system.tick(&world, 1.0);

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), world.getComponent(fox, components.Animator).?.time, 1e-6);
}

test "tick skips a primitive mesh (never skinned)" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const cube = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    try world.setComponent(cube, components.MeshRenderer, renderer);
    try world.setComponent(cube, components.Animator, .{});

    system.tick(&world, 1.0);

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), world.getComponent(cube, components.Animator).?.time, 1e-6);
}

test "tick skips an entity with no MeshRenderer at all" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Animator, .{});

    system.tick(&world, 1.0);

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), world.getComponent(entity, components.Animator).?.time, 1e-6);
}

test "negative speed runs time backwards" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const fox = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/fox.glb");
    try world.setComponent(fox, components.MeshRenderer, renderer);
    try world.setComponent(fox, components.Animator, .{ .speed = -1.0, .time = 5.0 });

    system.tick(&world, 1.0);

    try std.testing.expectApproxEqAbs(@as(f32, 4.0), world.getComponent(fox, components.Animator).?.time, 1e-6);
}

test "dt of zero is a no-op" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const fox = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/fox.glb");
    try world.setComponent(fox, components.MeshRenderer, renderer);
    try world.setComponent(fox, components.Animator, .{ .time = 2.0 });

    system.tick(&world, 0.0);

    try std.testing.expectApproxEqAbs(@as(f32, 2.0), world.getComponent(fox, components.Animator).?.time, 1e-6);
}
