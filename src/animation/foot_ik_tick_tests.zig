//! Foot IK in the tick (docs/RENDERING.md → "Animation" → "Foot IK"): the
//! rays it casts and the targets it keeps beside the entity.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const system = @import("system.zig");
const foot_ik = @import("foot_ik.zig");
const library_mod = @import("library.zig");
const WalkerProject = @import("test_project.zig").WalkerProject;

const World = world_mod.World;
const testing = std.testing;

/// A stand-in for the physics world: ground at `height` wherever x is in
/// `[min_x, max_x]`, nothing elsewhere. Remembers the last ray.
const FakeGround = struct {
    height: f32,
    min_x: f32 = -100,
    max_x: f32 = 100,
    last_origin: math.Vec = math.vec3_zero,
    last_reach: f32 = 0,
    casts: u32 = 0,

    fn cast(ctx: *anyopaque, origin: math.Vec, direction: math.Vec, max_distance: f32) ?system.RayHit {
        const self: *FakeGround = @ptrCast(@alignCast(ctx));
        self.casts += 1;
        self.last_origin = origin;
        self.last_reach = max_distance;
        if (origin[0] < self.min_x or origin[0] > self.max_x) return null;
        if (direction[1] >= 0 or origin[1] < self.height) return null;
        const distance = origin[1] - self.height;
        if (distance > max_distance) return null;
        return .{ .point = math.vec3(origin[0], self.height, origin[2]), .normal = math.vec3(0, 1, 0) };
    }
};

fn walker(world: *World, position: math.Vec) !world_mod.Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{ .position = position });
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var state = components.Animator{};
    state.setClip("Idle");
    try world.setComponent(entity, components.Animator, state);
    var ik = components.FootIk{};
    ik.setLeftFoot("LeftFoot");
    try world.setComponent(entity, components.FootIk, ik);
    return entity;
}

test "a step under the left foot: the ray finds it and the foot's target is on it" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walker(&world, math.vec3(5, 0, 0));
    var ground = FakeGround{ .height = 0.3 };
    system.tickWith(&world, .{ .library = &library, .raycast = .{ .ctx = &ground, .cast = FakeGround.cast } }, 1.0 / 60.0);

    // Cast from half a metre above the foot (at x 5.1, on the floor), a metre long.
    try testing.expectApproxEqAbs(@as(f32, 5.1), ground.last_origin[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), ground.last_origin[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), ground.last_reach, 1e-5);
    const targets = world.getComponent(entity, foot_ik.Targets).?;
    try testing.expect(targets.active[0]);
    try testing.expect(!targets.active[1]); // no right foot named
    // In the model's space: the foot at rest height 0 above the step at 0.3.
    try testing.expectApproxEqAbs(@as(f32, 0.1), targets.positions[0][0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.3), targets.positions[0][1], 1e-5);
    try testing.expectEqual(@as(u32, 3), targets.chains[0].foot);
    try testing.expectEqual(@as(f32, 1), targets.weight);
}

test "no ground under the foot, a disabled FootIk, or no raycast hook: the foot is left to the clip" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walker(&world, math.vec3(0, 0, 0));
    var ground = FakeGround{ .height = 0.3, .min_x = 1, .max_x = 2 };
    const hooks = system.Hooks{ .library = &library, .raycast = .{ .ctx = &ground, .cast = FakeGround.cast } };
    system.tickWith(&world, hooks, 1.0 / 60.0);
    try testing.expect(!world.getComponent(entity, foot_ik.Targets).?.any());

    ground.min_x = -100;
    world.getComponentMut(entity, components.FootIk).?.enabled = false;
    system.tickWith(&world, hooks, 1.0 / 60.0);
    try testing.expect(!world.getComponent(entity, foot_ik.Targets).?.any());

    world.getComponentMut(entity, components.FootIk).?.enabled = true;
    system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    try testing.expect(!world.getComponent(entity, foot_ik.Targets).?.any());
}
