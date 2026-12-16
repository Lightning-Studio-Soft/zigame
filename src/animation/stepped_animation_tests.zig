//! Stepped animation as numbers (docs/RENDERING.md → "Presentation"): an
//! `Animator.step_fps` holds the sampled time at whole steps, two frames
//! inside one step build byte-equal recipes (one pose evaluation, not two),
//! and 0 leaves every recipe exactly as it was.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const motion = @import("motion.zig");

const testing = std.testing;
const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

test "steppedTime holds the time at whole steps and leaves it alone at 0" {
    // On twos at 24 fps: 12 steps a second, a twelfth of a second each.
    try testing.expectApproxEqAbs(@as(f32, 0.0), motion.steppedTime(0.05, 12), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 12.0), motion.steppedTime(0.1, 12), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 12.0), motion.steppedTime(0.16, 12), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 12.0), motion.steppedTime(0.1667, 12), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), motion.steppedTime(0.7, 0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), motion.steppedTime(0.7, -3), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), motion.steppedTime(0.7, std.math.nan(f32)), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), motion.steppedTime(0.7, std.math.inf(f32)), 1e-6);
}

test "two frames inside one step build byte-equal recipes; the next step moves" {
    var model = try gltf.parse(testing.allocator, fox_bytes, null, null);
    defer model.deinit();
    var first = components.Animator{ .time = 0.30, .step_fps = 12 };
    first.setClip("Walk");
    var second = first;
    second.time = 0.33;
    var third = first;
    third.time = 0.34;
    const recipe_first = motion.recipeFor(&model, &first, null).?;
    const recipe_second = motion.recipeFor(&model, &second, null).?;
    const recipe_third = motion.recipeFor(&model, &third, null).?;
    // 0.30 and 0.33 are both in step 3 (0.25..0.3333); 0.34 is step 4.
    try testing.expect(recipe_first.eql(&recipe_second));
    try testing.expect(!recipe_first.eql(&recipe_third));
    try testing.expectApproxEqAbs(@as(f32, 3.0 / 12.0), recipe_first.layers[0].time, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 4.0 / 12.0), recipe_third.layers[0].time, 1e-6);
}

test "with step_fps at 0 the recipe is what it always was" {
    var model = try gltf.parse(testing.allocator, fox_bytes, null, null);
    defer model.deinit();
    var state = components.Animator{ .time = 0.31 };
    state.setClip("Walk");
    const recipe = motion.recipeFor(&model, &state, null).?;
    try testing.expectApproxEqAbs(@as(f32, 0.31), recipe.layers[0].time, 1e-6);
}
