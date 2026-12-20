//! Morph targets as numbers (docs/RENDERING.md → "Animation" → "Morph
//! targets"): the fixture parses to its targets, the clip's weights sample,
//! the component adds or replaces, and the vertices move.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const components = @import("../components/mod.zig");
const mesh = @import("../scene/mesh/mesh.zig");
const morph = @import("morph.zig");
const motion = @import("motion.zig");
const animator = @import("animator.zig");

const testing = std.testing;

fn morphModel() !gltf.Model {
    const bytes = try anim_fixtures.morphGlb(testing.allocator);
    defer testing.allocator.free(bytes);
    var diag = gltf.Diag{};
    return gltf.parse(testing.allocator, bytes, null, &diag) catch |err| {
        std.debug.print("morph.glb: {s}\n", .{diag.message()});
        return err;
    };
}

test "morph.glb parses: two targets on the quad's primitive, its default weights, and a weights clip" {
    var model = try morphModel();
    defer model.deinit();
    try testing.expectEqual(@as(usize, 1), model.primitives.len);
    const targets = model.primitives[0].morph.?.targets;
    try testing.expectEqual(@as(usize, 2), targets.len);
    try testing.expectEqual(@as(usize, 4), targets[0].positions.len);
    // Grow lifts the top vertices (2 and 3) by 0.5; Lean pushes them 0.3 along X.
    try testing.expectEqual(@as(f32, 0.5), targets[0].positions[2][1]);
    try testing.expectEqual(@as(f32, 0), targets[0].positions[0][1]);
    try testing.expectEqual(@as(f32, 0.3), targets[1].positions[3][0]);
    try testing.expect(targets[0].normals == null);
    try testing.expectEqual(@as(f32, 0), model.primitives[0].morph.?.default_weights[0]);
    // The clip's sampler: SCALAR, four floats for two keys — two weights a key.
    const grow = model.findAnimation("Grow").?;
    try testing.expectEqual(gltf.Path.weights, grow.channels[0].path);
    try testing.expectEqual(@as(usize, 2), grow.samplers[0].components);
}

test "a face with more than eight blend shapes keeps every one: twelve targets parse, the twelfth moves the top edge, and the cap is 64" {
    // the plan, "more morph targets than 8": an anime face needs
    // 30-50. The loader used to keep the first eight and warn.
    const bytes = try anim_fixtures.manyMorphGlb(testing.allocator, 12);
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    const primitive = &model.primitives[0];
    const targets = primitive.morph.?.targets;
    try testing.expectEqual(@as(usize, 12), targets.len);
    try testing.expectEqual(@as(usize, 64), gltf.max_morph_targets);
    try testing.expectEqual(@as(usize, 64), morph.max_targets);
    // Weight the twelfth alone: the top edge lifts 1.2 m.
    var weights: morph.Weights = @splat(0);
    weights[11] = 1;
    var out: [4]mesh.Vertex = undefined;
    morph.apply(primitive.mesh.vertices, primitive.morph.?, weights, &out);
    try testing.expectApproxEqAbs(@as(f32, 1 + 1.2), out[2].py, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), out[0].py, 1e-5);
    // Past the cap the loader still keeps the first 64 and says so.
    const many = try anim_fixtures.manyMorphGlb(testing.allocator, 70);
    defer testing.allocator.free(many);
    var capped = try gltf.parse(testing.allocator, many, null, null);
    defer capped.deinit();
    try testing.expectEqual(@as(usize, 64), capped.primitives[0].morph.?.targets.len);
}

test "sampleWeights: halfway through Grow the weights are (0.5, 0)" {
    var model = try morphModel();
    defer model.deinit();
    const sampler = model.findAnimation("Grow").?.samplers[0];
    var out: [2]f32 = .{ 9, 9 };
    animator.sampleWeights(sampler, 0.5, &out);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), out[1], 1e-6);
    animator.sampleWeights(sampler, 7, &out);
    try testing.expectApproxEqAbs(@as(f32, 1), out[0], 1e-6);
}

test "weightsFor: the file's defaults, the clip's channel, then the Morph component on top or instead" {
    var model = try morphModel();
    defer model.deinit();
    const primitive = &model.primitives[0];

    const rest = morph.weightsFor(&model, null, primitive, null);
    try testing.expect(!morph.anyWeight(rest));

    var state = components.Animator{ .time = 0.25 };
    state.setClip("Grow");
    const recipe = motion.recipeFor(&model, &state, null).?;
    const animated = morph.weightsFor(&model, &recipe, primitive, null);
    try testing.expectApproxEqAbs(@as(f32, 0.25), animated[0], 1e-6);

    const lean = components.Morph{ .weights = .{ 0, 1, 0, 0 } };
    const added = morph.weightsFor(&model, &recipe, primitive, &lean);
    try testing.expectApproxEqAbs(@as(f32, 0.25), added[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), added[1], 1e-6);

    const only = components.Morph{ .weights = .{ 0, 1, 0, 0 }, .replace = true };
    const replaced = morph.weightsFor(&model, &recipe, primitive, &only);
    try testing.expectEqual(@as(f32, 0), replaced[0]);
    try testing.expectEqual(@as(f32, 1), replaced[1]);
    // Past the mesh's two targets nothing is kept.
    const many = components.Morph{ .weights = .{ 1, 1, 1, 1 }, .replace = true };
    try testing.expectEqual(@as(f32, 0), morph.weightsFor(&model, null, primitive, &many)[2]);
}

test "a cross-fade blends morph weights like it blends joints" {
    var model = try morphModel();
    defer model.deinit();
    var recipe = motion.Recipe{};
    // Grow at its end (weights 1, 0) and Grow at its start (0, 0), half each.
    recipe.add(.{ .clip = 0, .time = 1, .weight = 0.5 });
    recipe.add(.{ .clip = 0, .time = 0, .weight = 0.5 });
    const weights = morph.weightsFor(&model, &recipe, &model.primitives[0], null);
    try testing.expectApproxEqAbs(@as(f32, 0.5), weights[0], 1e-6);
}

test "apply moves the quad's top edge by the weighted deltas and leaves the bottom" {
    var model = try morphModel();
    defer model.deinit();
    const primitive = &model.primitives[0];
    var weights: morph.Weights = @splat(0);
    weights[0] = 1;
    weights[1] = 0.5;
    var out: [4]mesh.Vertex = undefined;
    morph.apply(primitive.mesh.vertices, primitive.morph.?, weights, &out);
    try testing.expectApproxEqAbs(@as(f32, 0), out[0].py, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), out[0].px, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.5), out[2].py, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5 + 0.15), out[2].px, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5 + 0.15), out[3].px, 1e-6);
    // No normal deltas: the normals are the rest ones.
    try testing.expectEqual(@as(f32, 1), out[2].nz);
}

test "morph targets by name: the loader keeps extras.targetNames, one name per kept target" {
    var model = try morphModel();
    defer model.deinit();
    const names = model.primitives[0].morph.?.target_names;
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("Grow", names[0]);
    try testing.expectEqualStrings("Lean", names[1]);
    try testing.expectEqual(@as(?usize, 1), model.primitives[0].morph.?.indexOf("Lean"));
    try testing.expectEqual(@as(?usize, null), model.primitives[0].morph.?.indexOf("Shrink"));
    // Past the cap the names are cut with the targets.
    const many = try anim_fixtures.manyMorphGlb(testing.allocator, 70);
    defer testing.allocator.free(many);
    var capped = try gltf.parse(testing.allocator, many, null, null);
    defer capped.deinit();
    try testing.expectEqual(@as(usize, 64), capped.primitives[0].morph.?.target_names.len);
    try testing.expectEqualStrings("Lift64", capped.primitives[0].morph.?.target_names[63]);
}

test "morph targets by name: a Morph's named weights add to the clip's, or replace them" {
    var model = try morphModel();
    defer model.deinit();
    const primitive = &model.primitives[0];
    var state = components.Animator{ .time = 0.25 };
    state.setClip("Grow");
    const recipe = motion.recipeFor(&model, &state, null).?;

    var lean = components.Morph{};
    lean.setNamed("Lean=0.5 Grow=0.25 Shrink=1");
    const added = morph.weightsFor(&model, &recipe, primitive, &lean);
    try testing.expectApproxEqAbs(@as(f32, 0.5), added[0], 1e-6); // the clip's 0.25 + 0.25
    try testing.expectApproxEqAbs(@as(f32, 0.5), added[1], 1e-6);

    var only = components.Morph{ .replace = true, .weights = .{ 0.9, 0, 0, 0 } };
    only.setNamed("Lean");
    const replaced = morph.weightsFor(&model, &recipe, primitive, &only);
    try testing.expectApproxEqAbs(@as(f32, 0.9), replaced[0], 1e-6); // the lane, not the clip
    try testing.expectEqual(@as(f32, 1), replaced[1]);
}

test "morph targets by name reach past the eight lanes: Lift12 moves the twelfth target alone" {
    const bytes = try anim_fixtures.manyMorphGlb(testing.allocator, 12);
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    var twelfth = components.Morph{};
    twelfth.setNamed("Lift12=1");
    const weights = morph.weightsFor(&model, null, &model.primitives[0], &twelfth);
    try testing.expectEqual(@as(f32, 1), weights[11]);
    for (weights[0..11]) |weight| try testing.expectEqual(@as(f32, 0), weight);
}

test "morph targets by name: a file that names no targets ignores every name" {
    // A file without `extras.targetNames` loads with no names: the same
    // quad with its names cleared.
    var model = try morphModel();
    defer model.deinit();
    var unnamed = model.primitives[0];
    unnamed.morph.?.target_names = &.{};
    var grow = components.Morph{};
    grow.setNamed("Grow=1");
    try testing.expect(!morph.anyWeight(morph.weightsFor(&model, null, &unnamed, &grow)));
}

test "an animation layer takes a face's weights its way, or adds its movement, and leaves one its bones miss" {
    const layers = @import("layers.zig");
    var model = try morphModel();
    defer model.deinit();
    const primitive = &model.primitives[0];
    var base = motion.Recipe{};
    base.add(.{ .clip = 0, .time = 0.25, .weight = 1 });

    // Grow at 0.75 over Grow at 0.25, at half weight: between the two.
    var over = layers.Playing{ .weight = 0.5 };
    over.recipe.add(.{ .clip = 0, .time = 0.75, .weight = 1 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), morph.weightsUnder(&model, &base, &.{over}, primitive, null)[0], 1e-6);

    // Added: how far Grow has come since its first frame (0.75), by half.
    var added = over;
    added.additive = 1;
    try testing.expectApproxEqAbs(@as(f32, 0.625), morph.weightsUnder(&model, &base, &.{added}, primitive, null)[0], 1e-6);

    // Bones that do not take in the face: as if there were no layer.
    var elsewhere = over;
    const list = "Nowhere";
    @memcpy(elsewhere.bones[0..list.len], list);
    try testing.expectEqual(morph.weightsFor(&model, &base, primitive, null), morph.weightsUnder(&model, &base, &.{elsewhere}, primitive, null));
}
