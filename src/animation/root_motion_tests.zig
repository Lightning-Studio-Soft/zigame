//! Root motion (docs/RENDERING.md → "Animation" → "Root motion"): the
//! walker's own travel moves its entity, the pose keeps the mesh on it —
//! measured as positions.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const math = @import("../math/vec.zig");
const system = @import("system.zig");
const motion = @import("motion.zig");
const root_motion = @import("root_motion.zig");
const library_mod = @import("library.zig");
const WalkerProject = @import("test_project.zig").WalkerProject;
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Transform = @import("../math/transform.zig").Transform;
const testing = std.testing;

fn walkerModel() !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(testing.allocator);
    defer testing.allocator.free(bytes);
    return gltf.parse(testing.allocator, bytes, null, null);
}

test "the walker's root joint is its hips" {
    var model = try walkerModel();
    defer model.deinit();
    try testing.expectEqual(@as(?u32, 0), root_motion.rootJoint(&model));
}

test "clipTravel counts every wrap of a looping clip and clamps a one-shot" {
    var model = try walkerModel();
    defer model.deinit();
    const walk = model.findAnimation("Walk").?; // 2 m per 1 s cycle along +Z
    const half = root_motion.clipTravel(&model, walk, 0, 0, 0.5, true);
    try testing.expectApproxEqAbs(@as(f32, 1), half[2], 1e-5);
    const across = root_motion.clipTravel(&model, walk, 0, 0.75, 1.25, true);
    try testing.expectApproxEqAbs(@as(f32, 1), across[2], 1e-5);
    const two_cycles = root_motion.clipTravel(&model, walk, 0, 0, 2.5, true);
    try testing.expectApproxEqAbs(@as(f32, 5), two_cycles[2], 1e-4);
    const once = root_motion.clipTravel(&model, walk, 0, 0.5, 3, false);
    try testing.expectApproxEqAbs(@as(f32, 1), once[2], 1e-5);
    // Idle's hips never leave (0, 1, 0).
    const idle = root_motion.clipTravel(&model, model.findAnimation("Idle").?, 0, 0, 3, true);
    try testing.expectApproxEqAbs(@as(f32, 0), idle[2], 1e-6);
}

test "with root motion the pose keeps the hips over the entity; the leg still swings" {
    const allocator = testing.allocator;
    var model = try walkerModel();
    defer model.deinit();
    var state = components.Animator{ .time = 0.5, .root_motion = true };
    state.setClip("Walk");
    const recipe = motion.recipeFor(&model, &state, null).?;
    try testing.expectEqual(@as(u32, 0), recipe.root);
    var pose = try motion.evaluatePose(allocator, &model, &recipe);
    defer pose.deinit(allocator);
    const hips: [4]f32 = pose.translations[0];
    try testing.expectApproxEqAbs(@as(f32, 0), hips[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), hips[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), hips[2], 1e-6);
    const leg: [4]f32 = pose.rotations[1];
    try testing.expect(leg[0] > 0.3); // 45° about X at mid-Walk

    // Off: the hips walk with the clip, as the file plays.
    state.root_motion = false;
    const plain = motion.recipeFor(&model, &state, null).?;
    var walking = try motion.evaluatePose(allocator, &model, &plain);
    defer walking.deinit(allocator);
    try testing.expectApproxEqAbs(@as(f32, 1), walking.translations[0][2], 1e-6);
}

fn walkerEntity(world: *World, clip: []const u8, transform: Transform) !world_mod.Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var state = components.Animator{ .root_motion = true };
    state.setClip(clip);
    try world.setComponent(entity, components.Animator, state);
    return entity;
}

fn positionOf(world: *World, entity: world_mod.Entity) [4]f32 {
    return world.getComponent(entity, components.Transform).?.position;
}

test "root motion walks the entity 2 m per Walk cycle, across the loop" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Walk", .{});

    for (0..30) |_| system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 1), positionOf(&world, entity)[2], 1e-3);
    for (0..45) |_| system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    // 1.25 s: past the end of the first cycle, no snap back.
    try testing.expectApproxEqAbs(@as(f32, 2.5), positionOf(&world, entity)[2], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), positionOf(&world, entity)[1], 1e-6);
}

test "root motion turns and scales with the entity" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    // Turned 90° about +Y, twice the size: +Z in the file is +X in the world,
    // and every metre of the clip is two.
    const turned = Transform{
        .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0),
        .scale = math.vec3(2, 2, 2),
    };
    const entity = try walkerEntity(&world, "Walk", turned);
    for (0..30) |_| system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    const position = positionOf(&world, entity);
    try testing.expectApproxEqAbs(@as(f32, 2), position[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), position[2], 1e-3);
}

test "a parented walker travels along its own world facing, written back in its parent's frame" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const quarter = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0);
    const carrier = try world.createEntity();
    try world.setComponent(carrier, components.Transform, .{ .position = math.vec3(5, 0, 0), .rotation = quarter });
    // The walker turned another quarter on its carrier: half a turn in the
    // world, so the file's +Z is the world's -Z.
    const entity = try walkerEntity(&world, "Walk", .{ .rotation = quarter });
    try world.setParent(entity, carrier);
    const start = world_matrices.positionOf(&world, entity);
    for (0..30) |_| system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    const end = world_matrices.positionOf(&world, entity);
    try testing.expectApproxEqAbs(@as(f32, 0), end[0] - start[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1), end[2] - start[2], 1e-3);
}

test "a synced tree's travel is its motions' travel by weight" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Blend", .{});
    var tree = components.BlendTree{ .x = 1.5 };
    tree.addMotion("Idle", 0, 0);
    tree.addMotion("Walk", 1, 0);
    tree.addMotion("Run", 2, 0);
    try world.setComponent(entity, components.BlendTree, tree);
    // Walk and Run half each: both carry the hips 2 m per cycle of their own,
    // and the shared 0.75 s cycle carries them 2 m too. Half a cycle: 1 m.
    for (0..45) |_| system.tickWith(&world, .{ .library = &library }, 1.0 / 120.0);
    try testing.expectApproxEqAbs(@as(f32, 1), positionOf(&world, entity)[2], 1e-3);
}

test "without root motion the entity stays put however far the clip walks" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Walk", .{});
    world.getComponentMut(entity, components.Animator).?.root_motion = false;
    for (0..60) |_| system.tickWith(&world, .{ .library = &library }, 1.0 / 60.0);
    try testing.expectEqual(@as(f32, 0), positionOf(&world, entity)[2]);
}

/// A stand-in character controller: records the velocity it was asked for.
const FakeCharacter = struct {
    asked: [4]f32 = .{ 0, 0, 0, 0 },
    calls: u32 = 0,

    fn move(ctx: *anyopaque, entity: world_mod.Entity, velocity: [4]f32) bool {
        _ = entity;
        const self: *FakeCharacter = @ptrCast(@alignCast(ctx));
        self.asked = velocity;
        self.calls += 1;
        return true;
    }
};

test "an entity with a CharacterBody is walked through the controller, not teleported" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Walk", .{});
    try world.setComponent(entity, components.CharacterBody, .{});
    var character = FakeCharacter{};
    const hooks = system.Hooks{ .library = &library, .move_character = .{ .ctx = &character, .move = FakeCharacter.move } };
    system.tickWith(&world, hooks, 1.0 / 60.0);
    // Walk's 2 m/s along +Z, asked of the controller; the Transform is the
    // controller's to move.
    try testing.expectEqual(@as(u32, 1), character.calls);
    try testing.expectApproxEqAbs(@as(f32, 2), character.asked[2], 1e-3);
    try testing.expectEqual(@as(f32, 0), positionOf(&world, entity)[2]);
}
