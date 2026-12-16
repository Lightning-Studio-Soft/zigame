//! Recipes: what one `Animator` asks for, and a one-layer recipe evaluating
//! to exactly the joint matrices of before (docs/RENDERING.md → "Animation").
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const animator = @import("animator.zig");
const motion = @import("motion.zig");

const testing = std.testing;
const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

test "clipTime wraps a looping clip and clamps a one-shot" {
    const clip = gltf.Animation{ .name = "x", .channels = &.{}, .samplers = &.{}, .duration = 2 };
    try testing.expectApproxEqAbs(@as(f32, 0.5), motion.clipTime(&clip, 2.5, true), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.5), motion.clipTime(&clip, -0.5, true), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2), motion.clipTime(&clip, 2.5, false), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), motion.clipTime(&clip, -1, false), 1e-6);
}

test "an Animator naming a clip is a one-layer recipe; naming none is null" {
    var model = try gltf.parse(testing.allocator, fox_bytes, null, null);
    defer model.deinit();
    var state = components.Animator{ .time = 5.25 };
    state.setClip("Walk");
    const recipe = motion.recipeFor(&model, &state, null).?;
    try testing.expectEqual(@as(u32, 1), recipe.count);
    const walk = model.findAnimation("Walk").?;
    try testing.expectApproxEqAbs(@mod(@as(f32, 5.25), walk.duration), recipe.layers[0].time, 1e-6);
    try testing.expectEqual(@as(f32, 1), recipe.layers[0].weight);

    state.setClip("Moonwalk");
    try testing.expect(motion.recipeFor(&model, &state, null) == null);
}

test "a one-layer recipe evaluates to the same joint matrices as evaluateSkin, byte for byte" {
    const allocator = testing.allocator;
    var model = try gltf.parse(allocator, fox_bytes, null, null);
    defer model.deinit();
    var state = components.Animator{};
    state.setClip("Run");
    const run = model.findAnimation("Run").?;
    for ([_]f32{ 0, 0.1, 0.37, 0.5 }) |time| {
        state.time = time;
        const recipe = motion.recipeFor(&model, &state, null).?;
        const expected = try animator.evaluateSkin(allocator, &model, run, &model.skins[0], motion.clipTime(run, time, true));
        defer allocator.free(expected);
        const actual = try motion.evaluateSkin(allocator, &model, &recipe, &model.skins[0]);
        defer allocator.free(actual);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(actual));
    }
}

test "two Animators in the same state make byte-equal recipes" {
    var model = try gltf.parse(testing.allocator, fox_bytes, null, null);
    defer model.deinit();
    var one = components.Animator{ .time = 0.3 };
    one.setClip("Walk");
    var two = components.Animator{ .time = 0.3, .speed = 2 };
    two.setClip("Walk");
    const first = motion.recipeFor(&model, &one, null).?;
    const second = motion.recipeFor(&model, &two, null).?;
    try testing.expect(first.eql(&second));
    two.time = 0.31;
    try testing.expect(!first.eql(&motion.recipeFor(&model, &two, null).?));
}
