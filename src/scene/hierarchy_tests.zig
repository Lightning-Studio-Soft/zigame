//! Tests for `hierarchy.zig`, in its own three sections: world ⇄ local
//! transform composition, the reparent plan (does the object stay put?), and
//! the duplicate plan (order, parenting, names, multi-root dedupe). Nothing
//! here touches ops, a Session or dvui — the module is pure by construction.
const std = @import("std");
const hierarchy = @import("hierarchy.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;

/// Position + rotation agree to `tolerance`; scale too. One helper so every
/// "it did not move" assertion reads the same.
fn expectTransformNear(expected: Transform, actual: Transform, tolerance: f32) !void {
    inline for (0..3) |lane| {
        try std.testing.expectApproxEqAbs(expected.position[lane], actual.position[lane], tolerance);
        try std.testing.expectApproxEqAbs(expected.scale[lane], actual.scale[lane], tolerance);
    }
    // q and -q are the same rotation, so compare against the closer sign.
    var dot: f32 = 0;
    inline for (0..4) |lane| dot += expected.rotation[lane] * actual.rotation[lane];
    const sign: f32 = if (dot < 0) -1 else 1;
    inline for (0..4) |lane| {
        try std.testing.expectApproxEqAbs(expected.rotation[lane], sign * actual.rotation[lane], tolerance);
    }
}

fn spawn(world: *World, name: []const u8, transform: Transform) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, transform);
    return entity;
}

// ─── World ⇄ local ──────────────────────────────────────────────────────────

test "decompose is the inverse of Transform.toMat4" {
    const source = Transform{
        .position = math.vec3(3, -4, 12),
        .rotation = math.quatFromAxisAngle(math.normalize3(math.vec3(1, 2, -0.5)), 0.7),
        .scale = math.vec3(2, 2, 2),
    };
    try expectTransformNear(source, hierarchy.decompose(source.toMat4()), 1e-5);
}

test "decompose keeps a non-uniform scale on its own axes" {
    const source = Transform{
        .position = math.vec3(1, 2, 3),
        .rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), 0.4),
        .scale = math.vec3(3, 1, 0.5),
    };
    try expectTransformNear(source, hierarchy.decompose(source.toMat4()), 1e-5);
}

test "decompose reports a mirrored basis as a negative X scale" {
    const source = Transform{ .scale = math.vec3(-1, 1, 1) };
    const back = hierarchy.decompose(source.toMat4());
    try std.testing.expectApproxEqAbs(@as(f32, -1), back.scale[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), back.scale[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), back.scale[2], 1e-5);
}

test "worldMatrix composes a child through its parent chain" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const root = try spawn(&world, "Root", .{ .position = math.vec3(10, 0, 0) });
    const middle = try spawn(&world, "Middle", .{ .position = math.vec3(0, 5, 0) });
    const leaf = try spawn(&world, "Leaf", .{ .position = math.vec3(0, 0, 2) });
    try world.setParent(middle, root);
    try world.setParent(leaf, middle);

    const at = hierarchy.worldTransform(&world, leaf);
    try std.testing.expectApproxEqAbs(@as(f32, 10), at.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 5), at.position[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), at.position[2], 1e-5);
}

test "worldMatrix applies the parent's rotation and scale to the child's offset" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    // Parent turned a quarter turn about +Y and scaled ×2: a child one metre
    // along +X lands two metres along -Z.
    const parent = try spawn(&world, "Parent", .{
        .rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0),
        .scale = math.vec3(2, 2, 2),
    });
    const child = try spawn(&world, "Child", .{ .position = math.vec3(1, 0, 0) });
    try world.setParent(child, parent);

    const at = hierarchy.worldTransform(&world, child);
    try std.testing.expectApproxEqAbs(@as(f32, 0), at.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), at.position[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2), at.position[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), at.scale[0], 1e-5);
}

test "an entity with no Transform is the identity and does not move its children" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const bare = try world.createNamedEntity("Bare");
    const child = try spawn(&world, "Child", .{ .position = math.vec3(4, 0, 0) });
    try world.setParent(child, bare);

    const at = hierarchy.worldTransform(&world, child);
    try std.testing.expectApproxEqAbs(@as(f32, 4), at.position[0], 1e-5);
}

// ─── Reparent ───────────────────────────────────────────────────────────────

test "reparentPlan with keep_world leaves the world transform untouched" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try spawn(&world, "Pile", .{
        .position = math.vec3(-3, 1, 7),
        .rotation = math.quatFromAxisAngle(math.normalize3(math.vec3(0.3, 1, 0.2)), 1.1),
        .scale = math.vec3(2, 2, 2),
    });
    const crate = try spawn(&world, "Crate", .{
        .position = math.vec3(5, 0.5, -2),
        .rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), 0.8),
        .scale = math.vec3(1.5, 1.5, 1.5),
    });

    const before = hierarchy.worldTransform(&world, crate);
    const local = try hierarchy.reparentPlan(&world, crate, pile, true);
    try world.setParent(crate, pile);
    try world.setComponent(crate, Transform, local);

    try expectTransformNear(before, hierarchy.worldTransform(&world, crate), 1e-5);
}

test "reparentPlan back to the scene root also keeps the world transform" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try spawn(&world, "Pile", .{
        .position = math.vec3(2, 3, 4),
        .rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), -0.6),
        .scale = math.vec3(0.5, 0.5, 0.5),
    });
    const crate = try spawn(&world, "Crate", .{ .position = math.vec3(1, 0, 0) });
    try world.setParent(crate, pile);

    const before = hierarchy.worldTransform(&world, crate);
    const local = try hierarchy.reparentPlan(&world, crate, null, true);
    world.clearParent(crate);
    try world.setComponent(crate, Transform, local);

    try expectTransformNear(before, hierarchy.worldTransform(&world, crate), 1e-5);
}

test "reparentPlan without keep_world returns the local transform unchanged" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try spawn(&world, "Pile", .{ .position = math.vec3(9, 9, 9) });
    const crate = try spawn(&world, "Crate", .{ .position = math.vec3(1, 2, 3) });

    const local = try hierarchy.reparentPlan(&world, crate, pile, false);
    try std.testing.expectApproxEqAbs(@as(f32, 1), local.position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), local.position[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3), local.position[2], 1e-6);
}

test "reparentPlan refuses a cycle and a dead entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent = try spawn(&world, "Parent", .{});
    const child = try spawn(&world, "Child", .{});
    const grandchild = try spawn(&world, "Grandchild", .{});
    try world.setParent(child, parent);
    try world.setParent(grandchild, child);

    try std.testing.expectError(error.HierarchyCycle, hierarchy.reparentPlan(&world, parent, parent, true));
    try std.testing.expectError(error.HierarchyCycle, hierarchy.reparentPlan(&world, parent, grandchild, true));
    // The other direction is legal: a grandchild may become a child of the root.
    _ = try hierarchy.reparentPlan(&world, grandchild, parent, true);

    world.destroyEntity(grandchild);
    try std.testing.expectError(error.NotAlive, hierarchy.reparentPlan(&world, grandchild, parent, true));
    try std.testing.expectError(error.NotAlive, hierarchy.reparentPlan(&world, parent, grandchild, true));
}

test "isDescendant sees itself, its children and nothing sideways" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent = try spawn(&world, "Parent", .{});
    const child = try spawn(&world, "Child", .{});
    const sibling = try spawn(&world, "Sibling", .{});
    try world.setParent(child, parent);

    try std.testing.expect(hierarchy.isDescendant(&world, parent, parent));
    try std.testing.expect(hierarchy.isDescendant(&world, parent, child));
    try std.testing.expect(!hierarchy.isDescendant(&world, parent, sibling));
    try std.testing.expect(!hierarchy.isDescendant(&world, child, parent));
}

// ─── Duplicate ──────────────────────────────────────────────────────────────

test "rootsOnly drops a child whose parent is also selected, and repeats" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent = try spawn(&world, "Parent", .{});
    const child = try spawn(&world, "Child", .{});
    const other = try spawn(&world, "Other", .{});
    try world.setParent(child, parent);

    var out: [4]Entity = undefined;
    const count = hierarchy.rootsOnly(&world, &.{ child, parent, other, parent }, &out);
    try std.testing.expectEqualSlices(Entity, &.{ parent, other }, out[0..count]);
}

test "duplicatePlan is parent-first and rewires children onto the new copies" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const yard = try spawn(&world, "Yard", .{});
    const car = try spawn(&world, "Car", .{});
    const front = try spawn(&world, "Wheel", .{});
    const back = try spawn(&world, "Wheel", .{});
    try world.setParent(car, yard);
    try world.setParent(front, car);
    try world.setParent(back, car);

    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{car});
    defer plan.deinit();

    try std.testing.expectEqual(@as(usize, 3), plan.steps.len);
    // The root comes first, keeps the source's own parent, and is the only one
    // flagged `is_root`.
    try std.testing.expectEqual(car, plan.steps[0].source);
    try std.testing.expect(plan.steps[0].is_root);
    try std.testing.expectEqual(@as(?Entity, yard), plan.steps[0].parent);
    try std.testing.expectEqual(@as(?usize, null), plan.steps[0].parent_step);
    // Both children point back at step 0, which by then has a real entity id.
    for (plan.steps[1..]) |step| {
        try std.testing.expectEqual(@as(?usize, 0), step.parent_step);
        try std.testing.expectEqual(@as(?Entity, null), step.parent);
        try std.testing.expect(!step.is_root);
        try std.testing.expect(step.parent_step.? < 1);
    }
    try std.testing.expectEqualStrings("Car_2", plan.name(0));
    // Descendants keep their names: a Wheel inside Car_2 is still a Wheel.
    try std.testing.expectEqualStrings("Wheel", plan.name(1));
    try std.testing.expectEqualStrings("Wheel", plan.name(2));
}

test "duplicatePlan picks the first free suffix and never repeats one" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const crate = try spawn(&world, "Crate", .{});
    _ = try spawn(&world, "Crate_2", .{});
    _ = try spawn(&world, "Crate_3", .{});

    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{crate});
    defer plan.deinit();
    try std.testing.expectEqualStrings("Crate_4", plan.name(0));
}

test "duplicating a set gives every copy its own name" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const first = try spawn(&world, "Crate", .{});
    const second = try spawn(&world, "Crate", .{});
    const third = try spawn(&world, "Crate", .{});

    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{ first, second, third });
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 3), plan.steps.len);
    try std.testing.expectEqualStrings("Crate_2", plan.name(0));
    try std.testing.expectEqualStrings("Crate_3", plan.name(1));
    try std.testing.expectEqualStrings("Crate_4", plan.name(2));
}

test "duplicating an already-suffixed name continues the run" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    _ = try spawn(&world, "Crate", .{});
    const copy = try spawn(&world, "Crate_2", .{});

    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{copy});
    defer plan.deinit();
    try std.testing.expectEqualStrings("Crate_3", plan.name(0));
}

test "duplicatePlan on a parent and its child copies the subtree once" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent = try spawn(&world, "Parent", .{});
    const child = try spawn(&world, "Child", .{});
    try world.setParent(child, parent);

    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{ parent, child });
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 2), plan.steps.len);
    try std.testing.expectEqual(parent, plan.steps[0].source);
    try std.testing.expectEqual(child, plan.steps[1].source);
}

test "duplicatePlan of an unnamed entity falls back to Entity_2" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const bare = try world.createEntity();
    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{bare});
    defer plan.deinit();
    try std.testing.expectEqualStrings("Entity_2", plan.name(0));
}

test "duplicatePlan of a dead entity plans nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const gone = try spawn(&world, "Gone", .{});
    world.destroyEntity(gone);
    var plan = try hierarchy.duplicatePlan(std.testing.allocator, &world, &.{gone});
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 0), plan.steps.len);
}

test "stripSuffix finds the base of a numbered name" {
    try std.testing.expectEqualStrings("Crate", hierarchy.stripSuffix("Crate_2"));
    try std.testing.expectEqualStrings("Crate", hierarchy.stripSuffix("Crate_1234"));
    try std.testing.expectEqualStrings("Crate", hierarchy.stripSuffix("Crate"));
    try std.testing.expectEqualStrings("Crate_a", hierarchy.stripSuffix("Crate_a"));
    try std.testing.expectEqualStrings("Crate_", hierarchy.stripSuffix("Crate_"));
    try std.testing.expectEqualStrings("_2", hierarchy.stripSuffix("_2"));
}

test "uniqueName gives the plain name first and then a suffix" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    var buffer: [world_mod.Name.max_len + 1]u8 = undefined;
    try std.testing.expectEqualStrings("Cube", hierarchy.uniqueName(&world, "Cube", &buffer));

    _ = try spawn(&world, "Cube", .{});
    try std.testing.expectEqualStrings("Cube_2", hierarchy.uniqueName(&world, "Cube", &buffer));

    _ = try spawn(&world, "Cube_2", .{});
    try std.testing.expectEqualStrings("Cube_3", hierarchy.uniqueName(&world, "Cube", &buffer));
}

test "a name at the length limit still gets a distinct suffix" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const long: [world_mod.Name.max_len]u8 = @splat('A');
    _ = try spawn(&world, &long, .{});
    var buffer: [world_mod.Name.max_len + 1]u8 = undefined;
    const unique = hierarchy.uniqueName(&world, &long, &buffer);
    try std.testing.expect(unique.len <= world_mod.Name.max_len);
    try std.testing.expect(std.mem.endsWith(u8, unique, "_2"));
}

// ─── Subtree (delete) ───────────────────────────────────────────────────────

test "subtree is parent-first over the deduped roots" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try spawn(&world, "Pile", .{});
    const crate = try spawn(&world, "Crate", .{});
    const sticker = try spawn(&world, "Sticker", .{});
    const loose = try spawn(&world, "Loose", .{});
    try world.setParent(crate, pile);
    try world.setParent(sticker, crate);

    // Pile and its own child selected together: the subtree appears once.
    const order = try hierarchy.subtree(std.testing.allocator, &world, &.{ crate, pile, loose });
    defer std.testing.allocator.free(order);
    try std.testing.expectEqualSlices(Entity, &.{ pile, crate, sticker, loose }, order);

    // Deleting back to front takes every child before its parent, which is what
    // stops `World.destroyEntity` orphaning a subtree into the scene root.
    var index = order.len;
    while (index > 0) {
        index -= 1;
        try std.testing.expect(world.isAlive(order[index]));
        world.destroyEntity(order[index]);
    }
    try std.testing.expectEqual(@as(usize, 0), world.entityCount());
}

test "subtree of nothing, and of a dead entity, is empty" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const gone = try spawn(&world, "Gone", .{});
    world.destroyEntity(gone);

    const none = try hierarchy.subtree(std.testing.allocator, &world, &.{});
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const dead = try hierarchy.subtree(std.testing.allocator, &world, &.{gone});
    defer std.testing.allocator.free(dead);
    try std.testing.expectEqual(@as(usize, 0), dead.len);
}
