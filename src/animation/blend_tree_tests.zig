//! Blend trees end to end in the core tier (docs/RENDERING.md → "Animation"
//! → "Blend trees"): the recipe an `Animator` naming a tree builds, the pose
//! it evaluates to, and the shared cycle the tick advances through the
//! simulation's model library.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const system = @import("system.zig");
const motion = @import("motion.zig");
const library_mod = @import("library.zig");
const WalkerProject = @import("test_project.zig").WalkerProject;

const World = world_mod.World;
const testing = std.testing;

fn walkerModel() !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(testing.allocator);
    defer testing.allocator.free(bytes);
    return gltf.parse(testing.allocator, bytes, null, null);
}

fn gaitTree(x: f32, phase: f32) components.BlendTree {
    var tree = components.BlendTree{ .x = x, .phase = phase };
    tree.addMotion("Idle", 0, 0);
    tree.addMotion("Walk", 1, 0);
    tree.addMotion("Run", 2, 0);
    return tree;
}

fn playing(clip: []const u8) components.Animator {
    var state = components.Animator{};
    state.setClip(clip);
    return state;
}

fn degreesAboutX(rotation: [4]f32) f32 {
    return std.math.radiansToDegrees(2 * std.math.atan2(rotation[0], rotation[3]));
}

test "an Animator naming the tree plays its weighted motions on the shared cycle" {
    const allocator = testing.allocator;
    var model = try walkerModel();
    defer model.deinit();
    const tree = gaitTree(1.25, 0.25); // Walk 0.75, Run 0.25
    const state = playing("Blend");
    const recipe = motion.recipeFor(&model, &state, &tree).?;
    try testing.expectEqual(@as(u32, 2), recipe.count);
    try testing.expectEqual(@as(u32, 1), recipe.layers[0].clip); // Walk
    try testing.expectApproxEqAbs(@as(f32, 0.25), recipe.layers[0].time, 1e-6); // 0.25 of 1 s
    try testing.expectApproxEqAbs(@as(f32, 0.75), recipe.layers[0].weight, 1e-6);
    try testing.expectEqual(@as(u32, 2), recipe.layers[1].clip); // Run
    try testing.expectApproxEqAbs(@as(f32, 0.125), recipe.layers[1].time, 1e-6); // 0.25 of 0.5 s
    try testing.expectApproxEqAbs(@as(f32, 0.25), recipe.layers[1].weight, 1e-6);

    var pose = try motion.evaluatePose(allocator, &model, &recipe);
    defer pose.deinit(allocator);
    // Both gaits have the hips at z 0.5 a quarter of the way through; the leg
    // is 22.5° in Walk and 45° in Run, so a quarter of the way to Run: 28.125°.
    try testing.expectApproxEqAbs(@as(f32, 0.5), pose.translations[0][2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 28.125), degreesAboutX(pose.rotations[1]), 1e-3);
}

test "between Idle and Walk the hips travel half as far" {
    const allocator = testing.allocator;
    var model = try walkerModel();
    defer model.deinit();
    const tree = gaitTree(0.5, 0.25);
    const recipe = motion.recipeFor(&model, &playing("Blend"), &tree).?;
    var pose = try motion.evaluatePose(allocator, &model, &recipe);
    defer pose.deinit(allocator);
    try testing.expectApproxEqAbs(@as(f32, 0.25), pose.translations[0][2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 11.25), degreesAboutX(pose.rotations[1]), 1e-3);
}

test "sync off: each motion plays on its own time" {
    var model = try walkerModel();
    defer model.deinit();
    var tree = gaitTree(1.5, 0.9);
    tree.sync = false;
    var state = playing("Blend");
    state.time = 0.75;
    const recipe = motion.recipeFor(&model, &state, &tree).?;
    try testing.expectApproxEqAbs(@as(f32, 0.75), recipe.layers[0].time, 1e-6); // Walk
    try testing.expectApproxEqAbs(@as(f32, 0.25), recipe.layers[1].time, 1e-6); // Run wraps at 0.5
}

test "a clip name that is not the tree's plays the clip; the tree is ignored" {
    var model = try walkerModel();
    defer model.deinit();
    const tree = gaitTree(1.5, 0.5);
    const recipe = motion.recipeFor(&model, &playing("Idle"), &tree).?;
    try testing.expectEqual(@as(u32, 1), recipe.count);
    try testing.expectEqual(@as(u32, 0), recipe.layers[0].clip);
}

test "a tree whose clips are not in the file plays nothing (rest pose)" {
    var model = try walkerModel();
    defer model.deinit();
    var tree = components.BlendTree{};
    tree.addMotion("Swim", 0, 0);
    try testing.expect(motion.recipeFor(&model, &playing("Blend"), &tree) == null);
}

fn treeEntity(world: *World, x: f32) !world_mod.Entity {
    const entity = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.Animator, playing("Blend"));
    try world.setComponent(entity, components.BlendTree, gaitTree(x, 0));
    return entity;
}

test "the tick advances a synced tree's phase by the blend of its motions' lengths" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try treeEntity(&world, 1.5); // Walk 1 s and Run 0.5 s, half each: 0.75 s

    system.tickWith(&world, .{ .library = &library }, 0.375);
    try testing.expectApproxEqAbs(@as(f32, 0.5), world.getComponent(entity, components.BlendTree).?.phase, 1e-5);
    system.tickWith(&world, .{ .library = &library }, 0.5);
    // 0.5 + 0.5 / 0.75 = 1.1666… → wraps to 0.1666…
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 6.0), world.getComponent(entity, components.BlendTree).?.phase, 1e-5);
}

test "without the model library the phase stays put (nothing to measure a cycle by)" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try treeEntity(&world, 1.5);
    system.tick(&world, 0.375);
    try testing.expectEqual(@as(f32, 0), world.getComponent(entity, components.BlendTree).?.phase);
}
