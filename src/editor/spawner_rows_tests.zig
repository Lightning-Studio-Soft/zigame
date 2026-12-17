//! A Spawner in the editor: one tree row stands for all its copies ("Balls
//! ×500"), the copies get no rows, and a click on a copy in the preview, or on
//! a copy it shows before Play, selects the spawner (docs/EDITOR.md →
//! "Spawners"). Bare `World`s, no dvui.
const std = @import("std");
const math = @import("../math/vec.zig");
const scene_tree = @import("scene_tree.zig");
const drawer_picking = @import("drawer_picking.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Spawner = components.Spawner;
const SpawnCopy = components.spawner_mod.SpawnCopy;
const alloc = std.testing.allocator;

fn ball(world: *World, name: []const u8, position: math.Vec) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{ .position = position });
    var renderer = components.MeshRenderer{};
    renderer.setMesh("sphere");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

fn spawnerOf(world: *World, template: Entity, burst: u32) !Entity {
    const entity = try world.createNamedEntity("Balls");
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, Spawner, .{ .prefab = template, .burst = burst });
    return entity;
}

fn rowOf(tree: *const scene_tree.SceneTree, entity: Entity) ?scene_tree.Row {
    for (tree.rowSlice()) |row| {
        if (row.entity == entity) return row;
    }
    return null;
}

test "a spawner is one tree row for its burst while stopped and for its live copies while it plays, and its copies have none" {
    var world = World.init(alloc);
    defer world.deinit();
    var tree: scene_tree.SceneTree = .{};
    defer tree.deinit(alloc);
    const template = try ball(&world, "Ball", math.vec3(0, -40, 0));
    const spawner = try spawnerOf(&world, template, 500);

    try tree.build(alloc, &world, &components.builtin_metas, "");
    try std.testing.expectEqual(@as(usize, 2), tree.rowSlice().len);
    try std.testing.expectEqual(@as(u32, 500), rowOf(&tree, spawner).?.copies);
    try std.testing.expectEqual(@as(u32, 0), rowOf(&tree, template).?.copies);

    // Playing: three copies made so far, none with a row of its own.
    world.getComponentMut(spawner, Spawner).?.started = true;
    var made: [3]Entity = undefined;
    for (&made, 0..) |*copy, index| {
        copy.* = try ball(&world, "Ball", math.vec3(@floatFromInt(index), 0, 0));
        try world.setComponent(copy.*, SpawnCopy, .{ .spawner = spawner, .index = @intCast(index) });
    }
    try tree.build(alloc, &world, &components.builtin_metas, "");
    try std.testing.expectEqual(@as(usize, 2), tree.rowSlice().len);
    try std.testing.expectEqual(@as(u32, 3), rowOf(&tree, spawner).?.copies);
    for (made) |copy| try std.testing.expect(rowOf(&tree, copy) == null);

    // A filter that names the copies' name still lists only the template.
    try tree.build(alloc, &world, &components.builtin_metas, "Ball");
    for (made) |copy| try std.testing.expect(rowOf(&tree, copy) == null);
}

test "a click on a spawner's copy, or on a copy it shows before Play, selects the spawner" {
    var world = World.init(alloc);
    defer world.deinit();
    // The template sits far below, out of the ray's way.
    const template = try ball(&world, "Ball", math.vec3(0, -40, 0));
    const spawner = try spawnerOf(&world, template, 1);
    const toward_origin = drawer_picking.Ray{ .origin = math.vec3(0, 0, 5), .direction = math.vec3(0, 0, -1) };

    // Stopped: the one copy is drawn at the spawner, where Play puts it.
    try std.testing.expectEqual(spawner, drawer_picking.pick(&world, toward_origin).?);

    // Playing: the copy is a real entity, and still picks its spawner.
    world.getComponentMut(spawner, Spawner).?.started = true;
    const copy = try ball(&world, "Ball", math.vec3(0, 0, -3));
    try world.setComponent(copy, SpawnCopy, .{ .spawner = spawner });
    try std.testing.expectEqual(spawner, drawer_picking.pick(&world, toward_origin).?);

    // An ordinary entity nearer than any copy is picked as itself.
    const near = try ball(&world, "Near", math.vec3(0, 0, 2));
    try std.testing.expectEqual(near, drawer_picking.pick(&world, toward_origin).?);
}
