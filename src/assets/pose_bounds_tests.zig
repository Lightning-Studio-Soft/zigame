//! The box of a skinned mesh holds every pose (docs/RENDERING.md → "Unseen
//! characters"): random skeletons with random clips, sampled at any time,
//! blended, one on top of another, joints turned by hand; and the puppet, whose
//! box is no larger than it has to be.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("gltf.zig");
const pose_bounds = @import("pose_bounds.zig");
const skeletons = @import("skeleton_fixture.zig");
const layers = @import("../animation/layers.zig");
const root_motion = @import("../animation/root_motion.zig");
const puppet = @import("../animation/puppet_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn holdEveryPose(seed: u64, kind: skeletons.Kind) !void {
    var prng = std.Random.DefaultPrng.init(seed);

    for (0..60) |round| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var maker = skeletons.Maker{ .random = prng.random(), .arena = arena.allocator(), .kind = kind };
        var model = try maker.model(&arena);
        try pose_bounds.attach(allocator, &model);
        const primitive = &model.primitives[0];
        const known = primitive.pose_bounds orelse return error.NoBox;
        for (0..40) |_| {
            var plan = layers.Plan{ .base = maker.recipe(&model, maker.random.uintLessThan(u8, 3) == 0) };
            var doing = pose_bounds.PoseBounds.Doing{ .by_hand = maker.random.boolean() };
            const on_top = maker.random.uintLessThan(usize, 4);
            const playing = try arena.allocator().alloc(layers.Playing, on_top);
            for (playing) |*layer| {
                layer.* = .{ .recipe = maker.recipe(&model, false), .weight = maker.between(0, 1), .additive = maker.random.uintLessThan(u32, 2) };
                if (maker.random.boolean()) layer.reference = @intCast(maker.random.uintLessThan(usize, model.animations.len));
                if (layer.additive != 0) for (layer.recipe.slice()) |one| doing.andAdded(layer.weight * one.weight);
            }
            plan.layers = playing;
            var pose = try layers.evaluate(arena.allocator(), &model, &plan);
            // Any joint, or only those the clips move about anyway.
            const turned = doing.by_hand or maker.random.boolean();
            if (turned) for (pose.rotations, 0..) |*rotation, node| {
                if (maker.random.boolean() and (doing.by_hand or known.isFree(@intCast(node)))) rotation.* = maker.turn();
            };
            var weights: [2]f32 = @splat(0);
            if (maker.random.boolean()) for (&weights) |*weight| {
                weight.* = maker.between(-0.4, 1.2);
                doing.morphs += @abs(weight.*);
            };
            // What grows by a clip on top of a clip nobody vouches for.
            const box = known.boxOf(doing) orelse {
                try expect(kind.grows and doing.added > 0);
                continue;
            };
            const past = try skeletons.outside(arena.allocator(), &model, primitive, &pose, &weights, box);
            if (past <= 0) continue;
            std.debug.print("\n[pose bounds] seed {x}, round {d}: a vertex {d:.4} outside ({any})\n", .{ seed, round, past, doing });
            return error.OutsideItsBox;
        }
    }
}

test "pose bounds: whatever a random skeleton's clips do with it, alone, blended and on top of each other, it stays inside" {
    try holdEveryPose(0x90e5, .{});
    try holdEveryPose(0x577, .{ .still = true });
}

test "pose bounds: so it does with curves between the keys" {
    try holdEveryPose(0xc0b1c, .{ .curves = true });
}

test "pose bounds: and with bones that grow, each along its own axis" {
    try holdEveryPose(0x9205, .{ .grows = true, .curves = true });
    try holdEveryPose(0x0eef, .{ .grows = true, .uneven = true });
}

test "pose bounds: and with clips that move what its own file gives as a matrix" {
    try holdEveryPose(0xb0220, .{ .borrows = true });
    try holdEveryPose(0x70a4, .{ .borrows = true, .grows = true, .still = true });
}

test "pose bounds: each thing a clip can do, where nothing else leaves room for it" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const one = [_]f32{ 0, 1 };
    const Case = struct {
        name: []const u8,
        over: usize = 0,
        nodes: []const gltf.Node,
        channels: []const gltf.Channel,
        samplers: []const gltf.Sampler,
        time: f32,
        travels: bool = false,
        borrowed: bool = false,
        morph: f32 = 0,
        /// How far the box may be from what is in it.
        room: f32,
    };
    const eighth = math.quatFromAxisAngle(math.vec3(1, 0, 0), std.math.pi / 4.0);
    const quarter: [4]f32 = math.quatFromAxisAngle(math.vec3(1, 0, 0), std.math.pi / 2.0);
    const down = 1.5 * @sqrt(2.0);
    for ([_]Case{
        // Two metres out between two keys that are the same.
        .{
            .name = "a curve between its keys",
            .nodes = &.{.{}},
            .channels = &.{.{ .node = 0, .path = .translation, .sampler = 0 }},
            .samplers = &.{.{ .times = &one, .values = &.{ 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, -8, 0, 0, 0, 0, 0, 0, 0 }, .components = 3, .interpolation = .cubicspline }},
            .time = 0.5,
            .room = 0.45,
        },
        .{
            .name = "a turn too small to count, at the end of an arm",
            .nodes = &.{ .{}, .{ .translation = math.vec3(1, 0, 0) } },
            .channels = &.{.{ .node = 0, .path = .rotation, .sampler = 0 }},
            .samplers = &.{.{ .times = &one, .values = &.{ 0, 0, 1.9e-4, 1, 0, 0, 1.9e-4, 1 }, .components = 4, .interpolation = .linear }},
            .time = 0.5,
            .room = 0.02,
        },
        // The parent turned an eighth at rest and as much more by the clip; the
        // root down its own height at the start, and as far up later.
        .{
            .name = "the height of one time and the place of another",
            .over = 1,
            .nodes = &.{ .{ .rotation = eighth }, .{} },
            .channels = &.{ .{ .node = 0, .path = .rotation, .sampler = 0 }, .{ .node = 1, .path = .translation, .sampler = 1 } },
            .samplers = &.{
                .{ .times = &one, .values = &(quarter ++ quarter), .components = 4, .interpolation = .linear },
                .{ .times = &one, .values = &.{ 0, down, down, 0, down, -down }, .components = 3, .interpolation = .linear },
            },
            .time = 1,
            .travels = true,
            // The two stand square to each other: less than their sum.
            .room = 2,
        },
        .{
            .name = "a morph on a bone a clip makes three times as large",
            .nodes = &.{.{}},
            .channels = &.{.{ .node = 0, .path = .scale, .sampler = 0 }},
            .samplers = &.{.{ .times = &one, .values = &.{ 1, 1, 1, 3, 3, 3 }, .components = 3, .interpolation = .linear }},
            .time = 1,
            .morph = 0.5,
            .room = 0.1,
        },
        .{
            .name = "a borrowed clip that lifts a bone its own file gives as a matrix",
            .nodes = &.{.{ .has_matrix = true }},
            .channels = &.{.{ .node = 0, .path = .translation, .sampler = 0 }},
            .samplers = &.{.{ .times = &one, .values = &.{ 0, 0, 0, 0, 3, 0 }, .components = 3, .interpolation = .linear }},
            .time = 1,
            .borrowed = true,
            .room = 0.1,
        },
    }) |case| {
        const nodes = try memory.dupe(gltf.Node, case.nodes);
        var model = try skeletons.rowOf(&arena, case.over, nodes, case.channels, try memory.dupe(gltf.Sampler, case.samplers));
        if (case.borrowed) model.animations[0].source = .borrowed;
        try pose_bounds.attach(allocator, &model);
        const primitive = &model.primitives[0];
        var plan = layers.Plan{ .base = .{} };
        plan.base.add(.{ .clip = 0, .time = case.time, .weight = 1 });
        if (case.travels) plan.base.root = root_motion.rootJoint(&model).?;
        const pose = try layers.evaluate(memory, &model, &plan);
        const past = try skeletons.outside(memory, &model, primitive, &pose, &.{case.morph}, primitive.pose_bounds.?.boxOf(.{ .morphs = case.morph }).?);
        errdefer std.debug.print("\n[pose bounds] {s}: {d:.4} outside\n", .{ case.name, past });
        try expect(past <= 0);
        try expect(past > -case.room);
    }
}

test "pose bounds: a joint the clips leave still is not free, nor is what it hangs from" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const one = [_]f32{ 0, 1 };
    var nodes = [_]gltf.Node{ .{}, .{ .translation = math.vec3(1, 0, 0) }, .{ .translation = math.vec3(1, 0, 0) }, .{ .translation = math.vec3(1, 0, 0) } };
    var samplers = [_]gltf.Sampler{.{ .times = &one, .values = &.{ 0, 0, 0, 1, 0, 1, 0, 0 }, .components = 4, .interpolation = .linear }};
    var model = try skeletons.rowOf(&arena, 0, &nodes, &.{.{ .node = 2, .path = .rotation, .sampler = 0 }}, &samplers);
    try pose_bounds.attach(allocator, &model);
    const known = model.primitives[0].pose_bounds.?;
    for ([_]bool{ false, false, true, true }, 0..) |free, node| try expectEqual(free, known.isFree(@intCast(node)));
    // Turned by hand, the first swings the other three about.
    try expect(known.by_clips.box.min[0] > -0.1);
    try expect(known.by_hand.box.min[0] < -2.9);
}

test "pose bounds: the puppet's box is where the puppet is, an arm's length around it" {
    var model = try puppet.puppetModel(allocator);
    defer model.deinit();
    try pose_bounds.attach(allocator, &model);
    // The one on the hand: hips at a metre, its clips carry them four ahead.
    const known = model.primitives[1].pose_bounds.?;
    const box = known.by_clips.box;
    try std.testing.expectApproxEqAbs(-1, box.min[0], 0.2);
    try std.testing.expectApproxEqAbs(1, box.max[0], 0.2);
    try std.testing.expectApproxEqAbs(0, box.min[1], 0.2);
    try std.testing.expectApproxEqAbs(2, box.max[1], 0.2);
    try std.testing.expectApproxEqAbs(-1, box.min[2], 0.2);
    try std.testing.expectApproxEqAbs(5, box.max[2], 0.2);
    try expect(known.even);
    // The clips move the hips, so everything below may turn by hand in there.
    for (model.skins[0].joints) |joint| try expect(known.isFree(joint));
    try expect(!known.isFree(@intCast(model.nodes.len)));
    // A clip on top may carry the hips four metres more.
    try std.testing.expectApproxEqAbs(4.1, known.by_clips.added.?, 0.2);
    // A reach that carries the hips half a metre is that much more, any way.
    const reaching = known.boxOf(.{ .by_hand = true, .moved = 0.5 }).?;
    for (reaching.min, known.by_hand.box.min) |low, as_they_are| try std.testing.expectApproxEqAbs(as_they_are - 0.5, low, 1e-4);
    // What is no number is anywhere.
    try expectEqual(null, known.boxOf(.{ .moved = std.math.nan(f32) }));
    try expectEqual(null, known.boxOf(.{ .added = std.math.inf(f32) }));
}

test "pose bounds: a file nobody can vouch for has no box" {
    const Spoil = enum { weight, joint, key, turn, vertex, parent, nothing };
    for (std.enums.values(Spoil)) |spoil| {
        var model = try puppet.puppetModel(allocator);
        defer model.deinit();
        const primitive = &model.primitives[1];
        const follows = @constCast(primitive.skin_vertices.?);
        const vertices = @constCast(primitive.mesh.vertices);
        const sampler = &model.animations[1].samplers[0];
        switch (spoil) {
            .weight => follows[0].weights[0] = 0.5,
            .joint => follows[0].joints[0] = 900,
            .key => @constCast(sampler.values)[1] = std.math.nan(f32),
            .turn => for (@constCast(sampler.values)) |*value| {
                value.* *= 3;
            },
            .vertex => vertices[2].py = std.math.inf(f32),
            .parent => model.nodes[0].parent = 4,
            .nothing => {},
        }
        try pose_bounds.attach(allocator, &model);
        try expectEqual(spoil == .nothing, model.primitives[1].pose_bounds != null);
    }
}
