//! Tests for who a time line's names mean, and how tall they are
//! (`timeline_cast.zig`).
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const cast_mod = @import("timeline_cast.zig");
const Shelf = @import("timeline_plan_tests.zig").Shelf;
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

test "a name is somebody it brought, then its own tree's, then the lowest id in the scene" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("t", "{ \"length\": 1, \"clips\": [ { \"at\": 0, \"entity\": \"Door\", \"clip\": \"Open\" }, { \"at\": 0, \"entity\": \"Ghost\", \"clip\": \"Fly\" } ] }");
    const plan = try shelf.plan("t");
    defer plan.deinit();
    var world = World.init(testing.allocator);
    defer world.deinit();
    const far = try world.createNamedEntity("Door");
    const house = try world.createNamedEntity("House");
    const film = try world.createNamedEntity("Film");
    const near = try world.createNamedEntity("Door");
    try world.setParent(film, house);
    try world.setParent(near, house);
    var cast: cast_mod.Cast = .{};
    defer cast.deinit(testing.allocator);

    try cast.gather(testing.allocator, &world, film, &plan.names);
    try testing.expectEqual(near, cast.find("Door").?);
    try testing.expectEqual(null, cast.find("Ghost"));
    try testing.expectEqual(null, cast.find("House"));

    const brought = try world.createNamedEntity("Door");
    try world.setComponent(brought, cast_mod.Belongs, .{ .owner = film, .row = 0 });
    try cast.gather(testing.allocator, &world, film, &plan.names);
    try testing.expectEqual(brought, cast.find("Door").?);

    // Another time line, on its own: the first in the scene.
    const other = try world.createNamedEntity("Other");
    try cast.gather(testing.allocator, &world, other, &plan.names);
    try testing.expectEqual(far, cast.find("Door").?);
}

test "a character is as tall as its capsule, a group as tall as what is in it, a marker is a point" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const guard = try world.createEntity();
    try world.setComponent(guard, Transform, .{ .position = math.vec3(1, 0.9, 0) });
    try world.setComponent(guard, components.CharacterBody, .{});
    const body = cast_mod.bodyOf(&world, guard, null);
    try testing.expect(body.character);
    try testing.expectApproxEqAbs(@as(f32, 0), body.feet, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.8), body.height, 1e-5);

    const tower = try world.createEntity();
    try world.setComponent(tower, Transform, .{ .position = math.vec3(0, 1, 0) });
    for ([_]f32{ 0, 2 }) |height| {
        const block = try world.createEntity();
        var cube: components.MeshRenderer = .{};
        cube.setMesh("cube");
        try world.setComponent(block, Transform, .{ .position = math.vec3(0, height, 0) });
        try world.setComponent(block, components.MeshRenderer, cube);
        try world.setParent(block, tower);
    }
    const built = cast_mod.bodyOf(&world, tower, null);
    try testing.expect(!built.character);
    try testing.expectApproxEqAbs(@as(f32, 0.5), built.feet, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 3), built.height, 1e-5);

    const marker = try world.createEntity();
    try world.setComponent(marker, Transform, .{ .position = math.vec3(0, 7, 0) });
    const point = cast_mod.bodyOf(&world, marker, null);
    try testing.expectEqual(@as(f32, 0), point.height);
    try testing.expectEqual(@as(f32, 7), point.feet);
}

test "a model faces +Z of its file, turned or not under what moves it, and a thing of cubes as the model that takes its place; who is turned to where they go faces -Z" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const half_turn = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi);
    var person: components.MeshRenderer = .{};
    person.setMesh("assets/guard.glb");

    // The model is what the scene names.
    const guard = try world.createEntity();
    try world.setComponent(guard, Transform, .{});
    try world.setComponent(guard, components.MeshRenderer, person);
    try world.setComponent(guard, components.Animator, .{});
    try testing.expectApproxEqAbs(@as(f32, 1), cast_mod.bodyOf(&world, guard, null).front.?[2], 1e-6);

    // It walks, which goes to -Z, and its model is turned round under it.
    const hero = try world.createEntity();
    try world.setComponent(hero, Transform, .{});
    try world.setComponent(hero, components.CharacterBody, .{});
    try testing.expectEqual(null, cast_mod.bodyOf(&world, hero, null).front);
    const looks = try world.createEntity();
    try world.setComponent(looks, Transform, .{ .rotation = half_turn });
    try world.setComponent(looks, components.MeshRenderer, person);
    try world.setComponent(looks, components.Animator, .{});
    try world.setParent(looks, hero);
    try testing.expectApproxEqAbs(@as(f32, -1), cast_mod.bodyOf(&world, hero, null).front.?[2], 1e-6);

    const crate = try world.createEntity();
    var cube: components.MeshRenderer = .{};
    cube.setMesh("cube");
    try world.setComponent(crate, Transform, .{ .rotation = half_turn });
    try world.setComponent(crate, components.MeshRenderer, cube);
    try testing.expectApproxEqAbs(@as(f32, -1), cast_mod.bodyOf(&world, crate, null).front.?[2], 1e-6);
    // Two in one: the second is turned, and the whole is as it stands.
    const gate = try world.createEntity();
    try world.setComponent(gate, Transform, .{});
    for ([_]Transform{ .{ .rotation = half_turn }, .{} }) |stands| {
        const part = try world.createEntity();
        try world.setComponent(part, Transform, stands);
        try world.setComponent(part, components.MeshRenderer, person);
        try world.setParent(part, gate);
    }
    try testing.expectApproxEqAbs(@as(f32, 1), cast_mod.bodyOf(&world, gate, null).front.?[2], 1e-6);
    // A car of cubes drives to -Z, a turret of cubes turns its -Z to what it watches.
    try world.setComponent(crate, components.Vehicle, .{});
    try testing.expectEqual(null, cast_mod.bodyOf(&world, crate, null).front);
    const turret = try world.createEntity();
    try world.setComponent(turret, Transform, .{});
    try world.setComponent(turret, components.MeshRenderer, cube);
    try world.setComponent(turret, components.Mover, .{ .mode = .look_at });
    try testing.expectEqual(null, cast_mod.bodyOf(&world, turret, null).front);
    // One of cubes that finds its own way walks to -Z, unless it is not turned at all.
    const sentry = try world.createEntity();
    try world.setComponent(sentry, Transform, .{});
    try world.setComponent(sentry, components.MeshRenderer, cube);
    try world.setComponent(sentry, components.NavAgent, .{ .facing = .none });
    try testing.expectApproxEqAbs(@as(f32, 1), cast_mod.bodyOf(&world, sentry, null).front.?[2], 1e-6);
    try world.setComponent(sentry, components.NavAgent, .{});
    try testing.expectEqual(null, cast_mod.bodyOf(&world, sentry, null).front);
    // Nobody sees a mark.
    const mark = try world.createEntity();
    try world.setComponent(mark, Transform, .{});
    try testing.expectEqual(null, cast_mod.bodyOf(&world, mark, null).front);
}
