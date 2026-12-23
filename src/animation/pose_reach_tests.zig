//! The box a mesh is given for its pose holds the pose the renderer makes
//! (`motion.evaluateSkinLayered`), whatever is asked of it (docs/RENDERING.md →
//! "Unseen characters"): random skeletons under layers, reaching limbs, a head
//! that looks, planted feet and morph targets; and what each of those adds.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_bounds = @import("../assets/pose_bounds.zig");
const skeletons = @import("../assets/skeleton_fixture.zig");
const Box = @import("../assets/tilemap_chunks.zig").Box;
const foot_ik = @import("foot_ik.zig");
const layers = @import("layers.zig");
const limb_ik = @import("limb_ik.zig");
const morph = @import("morph.zig");
const motion = @import("motion.zig");
const pose_reach = @import("pose_reach.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What a tick may have left beside a character: a body moved, limbs that reach
/// with a hand turned flat and fingers closed, a head that looks.
fn solveFor(maker: *skeletons.Maker, model: *const gltf.Model) limb_ik.Solve {
    const random = maker.random;
    const nodes: u32 = @intCast(model.nodes.len);
    var solve = limb_ik.Solve{};
    if (random.boolean()) {
        solve.body = random.uintLessThan(u32, nodes);
        solve.offset = limb_ik.lanesOf(maker.place(0.5));
    }
    solve.count = random.uintLessThan(u32, 3);
    for (solve.limbs[0..solve.count]) |*limb| {
        limb.* = .{
            .end = random.uintLessThan(u32, nodes),
            .bends = 1 + random.uintLessThan(u32, 4),
            .goal = limb_ik.lanesOf(maker.place(3)),
            .normal = if (random.boolean()) limb_ik.lanesOf(limb_ik.normalized(maker.place(1))) else @splat(0),
            .pole = if (random.boolean()) limb_ik.lanesOf(maker.place(1)) else @splat(0),
            .weight = maker.between(0.2, 1),
            .bend = maker.between(0.2, 3),
        };
        if (random.boolean()) {
            limb.fingers[0] = random.uintLessThan(u32, nodes);
            limb.curls[0] = maker.between(-2, 2);
        }
    }
    if (random.boolean()) {
        solve.look.count = 1 + random.uintLessThan(u32, 2);
        for (solve.look.bones[0..solve.look.count], solve.look.limits[0..solve.look.count]) |*bone, *limit| {
            bone.* = random.uintLessThan(u32, nodes);
            limit.* = maker.between(0.2, 3);
        }
        solve.look.target = limb_ik.lanesOf(maker.place(5));
        solve.look.weight = maker.between(0.2, 1);
    }
    return solve;
}

/// A leg somewhere in the skeleton, and where its foot is to be; null in one with
/// no three joints in a row.
fn footFor(maker: *skeletons.Maker, model: *const gltf.Model) ?foot_ik.Targets {
    var chain: [limb_ik.max_bends + 1]u32 = undefined;
    const leg = limb_ik.chainOf(model, maker.random.uintLessThan(u32, @intCast(model.nodes.len)), 2, &chain) orelse return null;
    var out = foot_ik.Targets{ .weight = maker.between(0.2, 1) };
    out.active[0] = true;
    out.chains[0] = .{ .hip = leg[0], .knee = leg[1], .foot = leg[2] };
    out.positions[0] = maker.place(2);
    return out;
}

fn holdEveryPose(seed: u64, kind: skeletons.Kind) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    for (0..60) |round| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const memory = arena.allocator();
        var maker = skeletons.Maker{ .random = prng.random(), .arena = memory, .kind = kind };
        var model = try maker.model(&arena);
        try pose_bounds.attach(allocator, &model);
        const primitive = &model.primitives[0];
        try expect(primitive.pose_bounds != null);
        for (0..40) |_| {
            const random = maker.random;
            var plan = layers.Plan{ .base = maker.recipe(&model, random.uintLessThan(u8, 3) == 0) };
            const playing = try memory.alloc(layers.Playing, random.uintLessThan(usize, 3));
            for (playing) |*layer| {
                layer.* = .{ .recipe = maker.recipe(&model, false), .weight = maker.between(0, 1), .additive = random.uintLessThan(u32, 2) };
                if (random.boolean()) layer.reference = @intCast(random.uintLessThan(usize, model.animations.len));
            }
            plan.layers = playing;
            const solve = solveFor(&maker, &model);
            if (random.boolean()) plan.limbs = &solve;
            const feet = if (random.uintLessThan(u8, 3) == 0) footFor(&maker, &model) else null;
            const ik: ?*const foot_ik.Targets = if (feet) |*known| known else null;
            var weights = morph.none;
            if (random.boolean()) for (weights[0..2]) |*weight| {
                weight.* = maker.between(-0.4, 1.2);
            };
            const box = pose_reach.boxOf(&model, primitive, null, &plan, ik, weights) orelse {
                // A clip that grows what is under another, or a body moved in a
                // skeleton that is longer one way than another.
                try expect(kind.grows);
                continue;
            };
            const joints = try motion.evaluateSkinLayered(memory, &model, &plan, &model.skins[0], ik);
            const past = skeletons.outsideOf(primitive, joints, &weights, box);
            if (past <= 0) continue;
            std.debug.print("\n[pose reach] seed {x}, round {d}: a vertex {d:.4} outside, {d} layers, limbs {}, feet {}\n", .{ seed, round, past, playing.len, plan.limbs != null, feet != null });
            return error.OutsideItsBox;
        }
    }
}

test "pose reach: whatever is asked of a random skeleton, it is where its box says" {
    try holdEveryPose(0x4eac, .{});
    // Where the clips leave most joints still, what turns one by hand counts.
    try holdEveryPose(0x5711, .{ .still = true });
    try holdEveryPose(0xc0b1c, .{ .curves = true, .still = true });
}

test "pose reach: so it is with bones that grow" {
    try holdEveryPose(0x9205, .{ .grows = true });
    try holdEveryPose(0x0eef, .{ .grows = true, .uneven = true, .still = true });
}

test "pose reach: what each thing done to a pose adds to its box" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const one = [_]f32{ 0, 1 };
    // Four joints a metre apart; the clip turns the third, and carries it.
    var nodes = [_]gltf.Node{ .{}, .{ .translation = math.vec3(1, 0, 0) }, .{ .translation = math.vec3(1, 0, 0) }, .{ .translation = math.vec3(1, 0, 0) } };
    var samplers = [_]gltf.Sampler{
        .{ .times = &one, .values = &.{ 0, 0, 0, 1, 0, 1, 0, 0 }, .components = 4, .interpolation = .linear },
        .{ .times = &one, .values = &.{ 1, 0, 0, 1, 1, 0 }, .components = 3, .interpolation = .linear },
    };
    var model = try skeletons.rowOf(&arena, 0, &nodes, &.{ .{ .node = 2, .path = .rotation, .sampler = 0 }, .{ .node = 2, .path = .translation, .sampler = 1 } }, &samplers);
    try pose_bounds.attach(allocator, &model);
    const primitive = &model.primitives[0];
    const known = primitive.pose_bounds.?;
    const rest = Box{ .min = @splat(-1), .max = @splat(1) };
    var clip = motion.Recipe{};
    clip.add(.{ .clip = 0, .time = 0.5, .weight = 1 });
    const plain = layers.Plan{ .base = clip };
    const Look = struct {
        fn at(kept: *const gltf.Model, plan: layers.Plan, ik: ?*const foot_ik.Targets, weights: morph.Weights) ?Box {
            return pose_reach.boxOf(kept, &kept.primitives[0], .{ .min = @splat(-1), .max = @splat(1) }, &plan, ik, weights);
        }
    };
    // Drawn in no pose it is where its file has it.
    try expectEqual(rest, pose_reach.boxOf(&model, primitive, rest, null, null, morph.none).?);
    try expectEqual(known.by_clips.box, Look.at(&model, plain, null, morph.none).?);
    // Half the clip once more on top: half as far again as it carries.
    const on_top = [_]layers.Playing{.{ .recipe = clip, .weight = 0.5, .additive = 1 }};
    try expectEqual(pose_bounds.grown(known.by_clips.box, 0.5 * known.by_clips.added.?).?, Look.at(&model, .{ .base = clip, .layers = &on_top }, null, morph.none).?);
    // Over it, not on top of it: no further than the clips.
    const over = [_]layers.Playing{.{ .recipe = clip, .weight = 0.5, .additive = 0 }};
    try expectEqual(known.by_clips.box, Look.at(&model, .{ .base = clip, .layers = &over }, null, morph.none).?);
    // The body a metre to one side and two up.
    const moved = limb_ik.Solve{ .body = 0, .offset = .{ 1, 2, 2, 0 } };
    try expectEqual(pose_bounds.grown(known.by_clips.box, 3).?, Look.at(&model, .{ .base = clip, .limbs = &moved }, null, morph.none).?);
    // What turns a joint the clip leaves still may swing all that hangs from it.
    var planted = foot_ik.Targets{ .weight = 1 };
    planted.active[1] = true;
    planted.chains[1] = .{ .hip = 1, .knee = 2, .foot = 3 };
    try expectEqual(known.by_hand.box, Look.at(&model, plain, &planted, morph.none).?);
    planted.chains[1] = .{ .hip = 2, .knee = 2, .foot = 3 };
    try expectEqual(known.by_clips.box, Look.at(&model, plain, &planted, morph.none).?);
    var reaching = limb_ik.Solve{ .count = 1 };
    reaching.limbs[0] = .{ .end = 3, .bends = 2, .weight = 1 };
    try expectEqual(known.by_hand.box, Look.at(&model, .{ .base = clip, .limbs = &reaching }, null, morph.none).?);
    reaching.limbs[0].bends = 1;
    try expectEqual(known.by_clips.box, Look.at(&model, .{ .base = clip, .limbs = &reaching }, null, morph.none).?);
    reaching.limbs[0].fingers[2] = 0;
    try expectEqual(known.by_hand.box, Look.at(&model, .{ .base = clip, .limbs = &reaching }, null, morph.none).?);
    var looking = limb_ik.Solve{};
    looking.look = .{ .count = 1, .weight = 1 };
    looking.look.bones[0] = 1;
    try expectEqual(known.by_hand.box, Look.at(&model, .{ .base = clip, .limbs = &looking }, null, morph.none).?);
    looking.look.bones[0] = 3;
    try expectEqual(known.by_clips.box, Look.at(&model, .{ .base = clip, .limbs = &looking }, null, morph.none).?);
    // Its one morph target moves a vertex a metre.
    var worn = morph.none;
    worn[0] = -0.5;
    try expect(Look.at(&model, plain, null, worn).?.max[1] >= known.by_clips.box.max[1] + 0.5);
    try expect(pose_reach.boxOf(&model, primitive, rest, null, null, worn).?.max[1] >= 1.5);
    // Without its bounds it may be anywhere, in a pose; at rest it is known.
    @constCast(primitive).pose_bounds = null;
    try expectEqual(null, Look.at(&model, plain, null, morph.none));
    try expectEqual(rest, pose_reach.boxOf(&model, primitive, rest, null, null, morph.none).?);
}
