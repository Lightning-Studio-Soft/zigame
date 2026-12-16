//! Blend-tree weights and cycles (docs/RENDERING.md → "Animation" → "Blend
//! trees"), as numbers.
const std = @import("std");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const blend = @import("blend.zig");

const testing = std.testing;
const BlendTree = components.BlendTree;
const max_motions = components.blend_tree_mod.max_motions;

fn gaits() BlendTree {
    var tree = BlendTree{};
    tree.addMotion("Idle", 0, 0);
    tree.addMotion("Walk", 2, 0);
    tree.addMotion("Run", 5, 0);
    return tree;
}

fn weightsAt(tree: *BlendTree, x: f32, y: f32) [max_motions]f32 {
    tree.x = x;
    tree.y = y;
    var out: [max_motions]f32 = undefined;
    blend.weights(tree, &out);
    return out;
}

test "one_d: the two motions either side of x share it by distance; past the ends one has it all" {
    var tree = gaits();
    const between = weightsAt(&tree, 3.5, 0);
    try testing.expectApproxEqAbs(@as(f32, 0), between[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), between[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), between[2], 1e-6);
    const quarter = weightsAt(&tree, 0.5, 0);
    try testing.expectApproxEqAbs(@as(f32, 0.75), quarter[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), quarter[1], 1e-6);
    const below = weightsAt(&tree, -3, 0);
    try testing.expectEqual(@as(f32, 1), below[0]);
    const above = weightsAt(&tree, 9, 0);
    try testing.expectEqual(@as(f32, 1), above[2]);
    const on_walk = weightsAt(&tree, 2, 0);
    try testing.expectApproxEqAbs(@as(f32, 1), on_walk[1], 1e-6);
}

test "one_d: motions listed out of order blend by position, not by row" {
    var tree = BlendTree{};
    tree.addMotion("Run", 5, 0);
    tree.addMotion("Idle", 0, 0);
    tree.addMotion("Walk", 2, 0);
    const out = weightsAt(&tree, 1, 0);
    try testing.expectApproxEqAbs(@as(f32, 0), out[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[2], 1e-6);
}

test "two_d: one-hot on a motion's own point, a quarter each at the centre of a square" {
    var tree = BlendTree{ .mode = .two_d };
    tree.addMotion("Left", -1, 0);
    tree.addMotion("Right", 1, 0);
    tree.addMotion("Back", 0, -1);
    tree.addMotion("Forward", 0, 1);
    const on_forward = weightsAt(&tree, 0, 1);
    try testing.expectApproxEqAbs(@as(f32, 1), on_forward[3], 1e-6);
    for (on_forward[0..3]) |weight| try testing.expectApproxEqAbs(@as(f32, 0), weight, 1e-6);

    var square = BlendTree{ .mode = .two_d };
    square.addMotion("A", -1, -1);
    square.addMotion("B", 1, -1);
    square.addMotion("C", -1, 1);
    square.addMotion("D", 1, 1);
    const centre = weightsAt(&square, 0, 0);
    for (centre[0..4]) |weight| try testing.expectApproxEqAbs(@as(f32, 0.25), weight, 1e-6);
    // Weights always sum to one.
    const off = weightsAt(&square, 0.3, -0.6);
    var total: f32 = 0;
    for (off[0..4]) |weight| total += weight;
    try testing.expectApproxEqAbs(@as(f32, 1), total, 1e-5);
}

test "no motions: all zeros; one motion: all of it" {
    var empty = BlendTree{};
    const none = weightsAt(&empty, 1, 1);
    for (none) |weight| try testing.expectEqual(@as(f32, 0), weight);
    var single = BlendTree{};
    single.addMotion("Idle", 3, 0);
    const one = weightsAt(&single, -10, 0);
    try testing.expectEqual(@as(f32, 1), one[0]);
}

test "cycleSeconds blends the motions' lengths; advancePhase wraps" {
    const bytes = try anim_fixtures.walkerGlb(testing.allocator);
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    var tree = BlendTree{};
    tree.addMotion("Walk", 1, 0); // 1 s
    tree.addMotion("Run", 2, 0); // 0.5 s
    const half = weightsAt(&tree, 1.5, 0);
    try testing.expectApproxEqAbs(@as(f32, 0.75), blend.cycleSeconds(&model, &tree, &half), 1e-6);
    tree.motions[1].speed = 0.5; // Run at half speed lasts 1 s
    try testing.expectApproxEqAbs(@as(f32, 1), blend.cycleSeconds(&model, &tree, &half), 1e-6);

    try testing.expectApproxEqAbs(@as(f32, 0.5), blend.advancePhase(0, 0.375, 1, 0.75), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), blend.advancePhase(0.75, 0.5, 1, 1), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.3), blend.advancePhase(0.3, 1, 1, 0), 1e-6);
}
