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

/// The weights a part wears, in memory of its own; empty when nothing it wears moves it.
const Weights = struct {
    arena: std.heap.ArenaAllocator,
    all: []const f32,

    fn of(model: *const gltf.Model, recipe: ?*const motion.Recipe, layers: []const @import("layers.zig").Playing, primitive: *const gltf.Primitive, worn: morph.Worn) !Weights {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const all = try morph.weightsUnder(arena.allocator(), model, recipe, layers, primitive, worn);
        return .{ .arena = arena, .all = all };
    }

    fn deinit(self: *Weights) void {
        self.arena.deinit();
    }
};

/// What a part wears by its clips, its file and a `Morph`.
fn wornWith(model: *const gltf.Model, recipe: ?*const motion.Recipe, primitive: *const gltf.Primitive, extra: ?*const components.Morph) !Weights {
    return .of(model, recipe, &.{}, primitive, .{ .morph = extra });
}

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
    try testing.expectEqual(@as(f32, 0), model.primitives[0].morph.?.defaultWeight(0));
    // The clip's sampler: SCALAR, four floats for two keys — two weights a key.
    const grow = model.findAnimation("Grow").?;
    try testing.expectEqual(gltf.Path.weights, grow.channels[0].path);
    try testing.expectEqual(@as(usize, 2), grow.samplers[0].components);
}

test "a face keeps every shape its file has: of 12, of 65, of 130 and of 200 the last one moves the top edge" {
    // The loader used to keep the first 64 and warn.
    for ([_]usize{ 12, 65, 130, 200 }) |count| {
        errdefer std.debug.print("\n[morph] {d} shapes\n", .{count});
        const bytes = try anim_fixtures.manyMorphGlb(testing.allocator, count);
        defer testing.allocator.free(bytes);
        var model = try gltf.parse(testing.allocator, bytes, null, null);
        defer model.deinit();
        const primitive = &model.primitives[0];
        try testing.expectEqual(count, primitive.morph.?.targets.len);
        // Weight the last alone: the top edge lifts by a tenth of its number.
        const weights = try testing.allocator.alloc(f32, count);
        defer testing.allocator.free(weights);
        @memset(weights, 0);
        weights[count - 1] = 1;
        var out: [4]mesh.Vertex = undefined;
        morph.apply(primitive.mesh.vertices, &primitive.morph.?, weights, &out);
        try testing.expectApproxEqAbs(1 + 0.1 * @as(f32, @floatFromInt(count)), out[2].py, 1e-4);
        try testing.expectApproxEqAbs(@as(f32, 0), out[0].py, 1e-5);
    }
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

    var rest = try wornWith(&model, null, primitive, null);
    defer rest.deinit();
    try testing.expectEqual(@as(usize, 0), rest.all.len);

    var state = components.Animator{ .time = 0.25 };
    state.setClip("Grow");
    const recipe = motion.recipeFor(&model, &state, null).?;
    var animated = try wornWith(&model, &recipe, primitive, null);
    defer animated.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.25), animated.all[0], 1e-6);

    const lean = components.Morph{ .weights = .{ 0, 1, 0, 0 } };
    var added = try wornWith(&model, &recipe, primitive, &lean);
    defer added.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.25), added.all[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), added.all[1], 1e-6);

    const only = components.Morph{ .weights = .{ 0, 1, 0, 0 }, .replace = true };
    var replaced = try wornWith(&model, &recipe, primitive, &only);
    defer replaced.deinit();
    try testing.expectEqual(@as(f32, 0), replaced.all[0]);
    try testing.expectEqual(@as(f32, 1), replaced.all[1]);
    // There is one for each of the mesh's two targets, and none past them.
    const many = components.Morph{ .weights = .{ 1, 1, 1, 1 }, .replace = true };
    var both = try wornWith(&model, null, primitive, &many);
    defer both.deinit();
    try testing.expectEqualSlices(f32, &.{ 1, 1 }, both.all);
}

test "a cross-fade blends morph weights like it blends joints" {
    var model = try morphModel();
    defer model.deinit();
    var recipe = motion.Recipe{};
    // Grow at its end (weights 1, 0) and Grow at its start (0, 0), half each.
    recipe.add(.{ .clip = 0, .time = 1, .weight = 0.5 });
    recipe.add(.{ .clip = 0, .time = 0, .weight = 0.5 });
    var weights = try wornWith(&model, &recipe, &model.primitives[0], null);
    defer weights.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.5), weights.all[0], 1e-6);
}

test "apply moves the quad's top edge by the weighted deltas and leaves the bottom" {
    var model = try morphModel();
    defer model.deinit();
    const primitive = &model.primitives[0];
    var out: [4]mesh.Vertex = undefined;
    morph.apply(primitive.mesh.vertices, &primitive.morph.?, &.{ 1, 0.5 }, &out);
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
    // However many there are.
    const many = try anim_fixtures.manyMorphGlb(testing.allocator, 170);
    defer testing.allocator.free(many);
    var crowded = try gltf.parse(testing.allocator, many, null, null);
    defer crowded.deinit();
    try testing.expectEqual(@as(usize, 170), crowded.primitives[0].morph.?.target_names.len);
    try testing.expectEqualStrings("Lift170", crowded.primitives[0].morph.?.target_names[169]);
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
    var added = try wornWith(&model, &recipe, primitive, &lean);
    defer added.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.5), added.all[0], 1e-6); // the clip's 0.25 + 0.25
    try testing.expectApproxEqAbs(@as(f32, 0.5), added.all[1], 1e-6);

    var only = components.Morph{ .replace = true, .weights = .{ 0.9, 0, 0, 0 } };
    only.setNamed("Lean");
    var replaced = try wornWith(&model, &recipe, primitive, &only);
    defer replaced.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.9), replaced.all[0], 1e-6); // the lane, not the clip
    try testing.expectEqual(@as(f32, 1), replaced.all[1]);
}

test "morph targets by name reach past the eight lanes: Lift12 moves the twelfth target alone" {
    const bytes = try anim_fixtures.manyMorphGlb(testing.allocator, 12);
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    var twelfth = components.Morph{};
    twelfth.setNamed("Lift12=1");
    var weights = try wornWith(&model, null, &model.primitives[0], &twelfth);
    defer weights.deinit();
    try testing.expectEqual(@as(f32, 1), weights.all[11]);
    for (weights.all[0..11]) |weight| try testing.expectEqual(@as(f32, 0), weight);
}

test "BlendShapes wear by name and by number, on top of what else is worn or instead of it, however many there are" {
    const bytes = try anim_fixtures.manyMorphGlb(testing.allocator, 200);
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    const primitive = &model.primitives[0];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lanes = components.Morph{ .weights = .{ 0.5, 0, 0, 0 } };
    lanes.setNamed("Lift131=0.25");
    var worn = components.BlendShapes{};
    // The last of 200 by its name, one by its number, one worn twice over, and one it has not.
    for ([_][]const u8{ "Lift200", "65", "Lift131", "Lift201" }, [_]f32{ 1, 0.5, 0.5, 1 }) |name, weight| try worn.set(name, weight);
    for ([_]bool{ false, true }) |replace| {
        const own = (try morph.Resolved.of(arena.allocator(), &model, worn.list(), replace)).?;
        var weights = try Weights.of(&model, null, &.{}, primitive, .{ .morph = &lanes, .shapes = &.{own} });
        defer weights.deinit();
        try testing.expectEqual(@as(usize, 200), weights.all.len);
        for (weights.all, 0..) |weight, index| {
            errdefer std.debug.print("\n[morph] shape {d}, replace {}\n", .{ index, replace });
            try testing.expectEqual(@as(f32, switch (index) {
                0 => if (replace) 0 else 0.5,
                65 => 0.5,
                130 => if (replace) 0.5 else 0.75,
                199 => 1,
                else => 0,
            }), weight);
        }
    }
    // Names of another model are nothing here, and nothing is what they cost.
    var strange = components.BlendShapes{};
    try strange.set("Smile", 1);
    try testing.expectEqual(@as(?morph.Resolved, null), try morph.Resolved.of(arena.allocator(), &model, strange.list(), false));
}

test "a name that is a number is a name where the model has it, and the number where it has not" {
    var model = try morphModel();
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var worn = components.BlendShapes{};
    try worn.set("1", 1);
    const by_number = (try morph.Resolved.of(arena.allocator(), &model, worn.list(), false)).?;
    var second = try Weights.of(&model, null, &.{}, &model.primitives[0], .{ .shapes = &.{by_number} });
    defer second.deinit();
    try testing.expectEqualSlices(f32, &.{ 0, 1 }, second.all);
    // The first shape is called "1" now.
    model.primitives[0].morph.?.target_names = &.{ "1", "Lean" };
    model.shapes = try @import("../assets/morph_targets.zig").Names.of(arena.allocator(), testing.allocator, &.{&model.primitives[0].morph.?});
    const by_name = (try morph.Resolved.of(arena.allocator(), &model, worn.list(), false)).?;
    var first = try Weights.of(&model, null, &.{}, &model.primitives[0], .{ .shapes = &.{by_name} });
    defer first.deinit();
    try testing.expectEqualSlices(f32, &.{ 1, 0 }, first.all);
}

test "a clip and a file reach every shape, and in a game made with 1.0 the first 64" {
    const face_fixture = @import("../assets/face_fixture.zig");
    for ([_]usize{ 63, 130, 199 }) |shape| for ([_]bool{ false, true }) |by_clip| {
        errdefer std.debug.print("\n[morph] shape {d}, by a clip {}\n", .{ shape, by_clip });
        const bytes = try face_fixture.glb(testing.allocator, .{ .worn = if (by_clip) null else shape, .speaks = if (by_clip) shape else null });
        defer testing.allocator.free(bytes);
        var model = try gltf.parse(testing.allocator, bytes, null, null);
        defer model.deinit();
        var state = components.Animator{ .time = 0.5 };
        state.setClip("Speak");
        const recipe = if (by_clip) motion.recipeFor(&model, &state, null) else null;
        const playing = if (recipe) |*plan| plan else null;
        for ([_]usize{ std.math.maxInt(usize), morph.first_shapes }) |reach| {
            var weights = try Weights.of(&model, playing, &.{}, &model.primitives[0], .{ .reach = reach });
            defer weights.deinit();
            if (shape >= reach) {
                try testing.expectEqual(@as(usize, 0), weights.all.len);
                continue;
            }
            for (weights.all, 0..) |weight, index| try testing.expectApproxEqAbs(@as(f32, if (index != shape) 0 else if (by_clip) 0.5 else 1), weight, 1e-6);
        }
    };
}

test "shapes that keep only the points they move give the vertices the whole ones give" {
    const face_fixture = @import("../assets/face_fixture.zig");
    const bytes = try face_fixture.glb(testing.allocator, .{ .shapes = 90, .skinned = false });
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const primitive = &model.primitives[0];
    const sparse = &primitive.morph.?;
    const count = primitive.mesh.vertices.len;
    const whole = try arena.alloc(gltf.MorphTarget, sparse.targets.len);
    const weights = try arena.alloc(f32, sparse.targets.len);
    for (whole, sparse.targets, weights, 0..) |*full, *target, *weight, index| {
        const positions = try arena.alloc([3]f32, count);
        const normals = try arena.alloc([3]f32, count);
        @memset(normals, @splat(0));
        for (positions, 0..) |*move, vertex| move.* = target.moveOf(@intCast(vertex));
        for (target.normals.?, 0..) |turn, entry| normals[target.vertexOf(entry)] = turn;
        full.* = .{ .positions = positions, .normals = normals };
        weight.* = 0.01 * @as(f32, @floatFromInt(index));
    }
    const expected = try arena.alloc(mesh.Vertex, count);
    const actual = try arena.alloc(mesh.Vertex, count);
    morph.apply(primitive.mesh.vertices, &.{ .targets = whole }, weights, expected);
    morph.apply(primitive.mesh.vertices, sparse, weights, actual);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(actual));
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
    var none = try wornWith(&model, null, &unnamed, &grow);
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.all.len);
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
    var between = try Weights.of(&model, &base, &.{over}, primitive, .{});
    defer between.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.5), between.all[0], 1e-6);

    // Added: how far Grow has come since its first frame (0.75), by half.
    var added = over;
    added.additive = 1;
    var further = try Weights.of(&model, &base, &.{added}, primitive, .{});
    defer further.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.625), further.all[0], 1e-6);

    // Bones that do not take in the face: as if there were no layer.
    var elsewhere = over;
    const list = "Nowhere";
    @memcpy(elsewhere.bones[0..list.len], list);
    var alone = try wornWith(&model, &base, primitive, null);
    defer alone.deinit();
    var missed = try Weights.of(&model, &base, &.{elsewhere}, primitive, .{});
    defer missed.deinit();
    try testing.expectEqualSlices(f32, alone.all, missed.all);
}
