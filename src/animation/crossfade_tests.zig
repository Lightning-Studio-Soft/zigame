//! Cross-fades (docs/RENDERING.md → "Animation" → "Cross-fades"): changing
//! `Animator.clip` while playing with `fade > 0` keeps the old clip running
//! and blends it out over `fade` seconds — measured on the walker's joints.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const system = @import("system.zig");
const motion = @import("motion.zig");

const World = world_mod.World;
const testing = std.testing;

fn walkerEntity(world: *World, clip: []const u8, fade: f32) !world_mod.Entity {
    const entity = try world.createEntity();
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var state = components.Animator{ .fade = fade };
    state.setClip(clip);
    try world.setComponent(entity, components.Animator, state);
    return entity;
}

fn stateOf(world: *World, entity: world_mod.Entity) *components.Animator {
    return world.getComponentMut(entity, components.Animator).?;
}

test "changing the clip while playing starts a fade from the old clip at its own time" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Idle", 0.5);
    system.tick(&world, 0.2);
    try testing.expectEqualStrings("", stateOf(&world, entity).getFromClip());

    // A script switches to Walk from the start.
    stateOf(&world, entity).setClip("Walk");
    stateOf(&world, entity).time = 0;
    system.tick(&world, 0.1);
    const state = stateOf(&world, entity);
    try testing.expectEqualStrings("Idle", state.getFromClip());
    // The old clip kept its own time (0.2) and ran on with the new one.
    try testing.expectApproxEqAbs(@as(f32, 0.3), state.from_time, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.1), state.time, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), state.fadeWeight(), 1e-6);

    // Past `fade` seconds the old clip is gone.
    system.tick(&world, 0.45);
    try testing.expectEqualStrings("", stateOf(&world, entity).getFromClip());
    try testing.expectEqual(@as(f32, 1), stateOf(&world, entity).fadeWeight());
}

test "fade = 0 cuts: a clip change starts no fade" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Idle", 0);
    system.tick(&world, 0.2);
    stateOf(&world, entity).setClip("Walk");
    system.tick(&world, 0.1);
    try testing.expectEqualStrings("", stateOf(&world, entity).getFromClip());
}

fn walkerModel() !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(testing.allocator);
    defer testing.allocator.free(bytes);
    return gltf.parse(testing.allocator, bytes, null, null);
}

test "halfway through an Idle→Walk fade the joints sit halfway between the two clips" {
    const allocator = testing.allocator;
    var model = try walkerModel();
    defer model.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try walkerEntity(&world, "Idle", 0.5);
    system.tick(&world, 0.01);
    stateOf(&world, entity).setClip("Walk");
    stateOf(&world, entity).time = 0;
    system.tick(&world, 0.25);

    const recipe = motion.recipeFor(&model, stateOf(&world, entity), null).?;
    try testing.expectEqual(@as(u32, 2), recipe.count);
    try testing.expectApproxEqAbs(@as(f32, 0.5), recipe.layers[0].weight, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), recipe.layers[1].weight, 1e-6);

    var pose = try motion.evaluatePose(allocator, &model, &recipe);
    defer pose.deinit(allocator);
    // Walk at 0.25 s has the hips at z 0.5 and the leg at 22.5°; Idle has
    // both at rest. Half of each:
    try testing.expectApproxEqAbs(@as(f32, 0.25), pose.translations[0][2], 1e-5);
    const leg: [4]f32 = pose.rotations[1];
    const half_angle = std.math.degreesToRadians(@as(f32, 11.25)) / 2;
    try testing.expectApproxEqAbs(@sin(half_angle), leg[0], 1e-5);
    try testing.expectApproxEqAbs(@cos(half_angle), leg[3], 1e-5);

    // …and once the fade is over the recipe is the new clip alone.
    system.tick(&world, 0.3);
    const after = motion.recipeFor(&model, stateOf(&world, entity), null).?;
    try testing.expectEqual(@as(u32, 1), after.count);
    try testing.expectEqual(@as(u32, 1), after.layers[0].clip); // Walk
}

test "a fade from a clip the file does not have is just the new clip" {
    var model = try walkerModel();
    defer model.deinit();
    var state = components.Animator{ .fade = 1, .time = 0.5 };
    state.setClip("Walk");
    @memcpy(state.from_clip[0..4], "Nope");
    state.from_clip_len = 4;
    state.fade_elapsed = 0.5;
    const recipe = motion.recipeFor(&model, &state, null).?;
    // Only the target is a layer: the missing clip contributes nothing, so
    // the pose is Walk's (no half-pose toward a clip that is not there).
    try testing.expectEqual(@as(u32, 1), recipe.count);
    try testing.expectEqual(@as(f32, 1), recipe.layers[0].weight);
}
