//! Tests for `system.zig`: who stirs which water, by what, and that none of it is
//! the world's.
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const fixture = @import("../physics/ragdoll_fixture.zig");
const system = @import("system.zig");

const expect = std.testing.expect;
const step: f32 = 1.0 / 60.0;

const still = components.Water{ .size = .{ 60, 60, 0, 0 }, .wave_height = 0, .clarity = 4 };

fn lake(world: *World, high: f32, water: components.Water) !Entity {
    const entity = try world.createNamedEntity("Lake");
    try world.setComponent(entity, Transform, .{ .position = math.vec3(0, high, 0) });
    try world.setComponent(entity, components.Water, water);
    return entity;
}

/// A camera at `at` that looks along -Z, a little down.
fn camera(world: *World, at: math.Vec) !Entity {
    const entity = try world.createNamedEntity("Camera");
    try world.setComponent(entity, Transform, .{ .position = at, .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.3) });
    try world.setComponent(entity, components.CameraComponent, .{});
    return entity;
}

fn stirred(waters: *const system.Waters, entity: Entity) f32 {
    const instance = waters.instances.get(entity) orelse return -1;
    var most: f32 = 0;
    for (instance.field.height) |height| most = @max(most, @abs(height));
    return most;
}

test "ripples: a character stirs the water with its legs as its clips swing them, and drips when it is out" {
    const stage = try fixture.Stage.init(.fox);
    defer stage.deinit();
    const water = try lake(&stage.world, 0.25, still);
    _ = try camera(&stage.world, math.vec3(0, 1.5, 4));
    var waters = system.Waters.init(std.testing.allocator);
    defer waters.deinit();
    stage.clips().setClip("Run");
    for (0..40) |_| {
        stage.tick();
        try waters.tick(&stage.world, &stage.library, 0, step);
    }
    // It runs on the spot: its capsule stands still, only the legs move.
    const instance = waters.instances.get(water).?;
    const ran = stirred(&waters, water);
    errdefer std.debug.print("\n[ripples] a fox on the spot: {d:.4} m, {d} figures\n", .{ ran, instance.figures.count() });
    try expect(ran > 0.01);
    try std.testing.expectEqual(@as(usize, 1), instance.figures.count());
    try std.testing.expectEqual(stage.model, instance.figures.keys()[0]);
    try expect(instance.figures.values()[0].count > 6);
    // The renderer finds it on the entity.
    try std.testing.expectEqual(instance, stage.world.getComponent(water, system.Handle).?.instance);

    // Out of the water, and it drips; the water's surface is far below.
    stage.world.getComponentMut(water, Transform).?.position[1] = -0.35;
    var dripped: usize = 0;
    for (0..30) |_| {
        try waters.tick(&stage.world, &stage.library, 0, step);
        dripped = @max(dripped, instance.drops.count);
    }
    try expect(dripped > 2);
}

test "ripples: one with only a capsule wades by that, a crate that falls in splashes, a wall does nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const water = try lake(&world, 0, still);
    _ = try camera(&world, math.vec3(0, 1.5, 6));
    var waters = system.Waters.init(std.testing.allocator);
    defer waters.deinit();
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, .{ .position = math.vec3(2, 0, 0) });
    try world.setComponent(wall, components.RigidBody, .{ .motion = .static });
    try world.setComponent(wall, components.Collider, .{});
    for (0..5) |_| try waters.tick(&world, null, 0, step);
    try std.testing.expectEqual(@as(f32, 0), stirred(&waters, water));
    try std.testing.expectEqual(@as(usize, 0), waters.instances.get(water).?.figures.count());

    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(-2, 0.4, 0) });
    try world.setComponent(walker, components.CharacterBody, .{});
    for (0..20) |_| {
        world.getComponentMut(walker, Transform).?.position[0] += 1.5 * step;
        try waters.tick(&world, null, 0, step);
    }
    try expect(stirred(&waters, water) > 0.01);

    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(0, 1, 2) });
    try world.setComponent(crate, components.RigidBody, .{});
    try world.setComponent(crate, components.Collider, .{ .size = .{ 0.3, 0.3, 0.3, 0 } });
    var most: usize = 0;
    var splashed: usize = 0;
    for (0..25) |_| {
        world.getComponentMut(crate, Transform).?.position[1] -= 4 * step;
        try waters.tick(&world, null, 0, step);
        most = @max(most, waters.instances.get(water).?.drops.count);
        for (waters.sounds()) |*heard| splashed += @intFromBool(heard.kind == .splash and @abs(heard.at[2] - 2) < 0.5);
    }
    errdefer std.debug.print("\n[ripples] a crate threw {d} drops and was heard {d} times\n", .{ most, splashed });
    try expect(most > 20);
    try expect(splashed == 1);
}

test "ripples: a water has them only when it is seen into, wants them and is near" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const near = try lake(&world, 0, still);
    var flat = still;
    flat.clarity = 0;
    const old = try lake(&world, 0, flat);
    var quiet = still;
    quiet.ripples = 0;
    const left_alone = try lake(&world, 0, quiet);
    const eye = try camera(&world, math.vec3(0, 1.5, 0));
    var waters = system.Waters.init(std.testing.allocator);
    defer waters.deinit();
    try waters.tick(&world, null, 0, step);
    try expect(waters.instances.contains(near) and !waters.instances.contains(old) and !waters.instances.contains(left_alone));
    // The camera goes far away: its memory and its handle go too.
    world.getComponentMut(eye, Transform).?.position[0] = 500;
    try waters.tick(&world, null, 0, step);
    try std.testing.expectEqual(@as(usize, 0), waters.instances.count());
    try expect(world.getComponent(near, system.Handle) == null);
    // Back, then the water itself is gone.
    world.getComponentMut(eye, Transform).?.position[0] = 0;
    try waters.tick(&world, null, 0, step);
    try expect(waters.instances.contains(near));
    world.destroyEntity(near);
    try waters.tick(&world, null, 0, step);
    try std.testing.expectEqual(@as(usize, 0), waters.instances.count());
}

test "ripples: a world put back to a moment before finds the ripples its water has now" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const water = try lake(&world, 0, still);
    const other = try lake(&world, 5, still);
    var waters = system.Waters.init(std.testing.allocator);
    defer waters.deinit();
    try waters.tick(&world, null, 0, step);
    const real = waters.instances.get(water).?;
    var elsewhere: system.Instance = undefined;
    world.getComponentMut(water, system.Handle).?.instance = &elsewhere;
    world.removeComponent(other, components.Water);
    try waters.sync(&world, null, 0);
    try world.setComponent(other, system.Handle, .{ .instance = &elsewhere });
    waters.rebind(&world);
    try std.testing.expectEqual(real, world.getComponent(water, system.Handle).?.instance);
    try expect(world.getComponent(other, system.Handle) == null);
}
