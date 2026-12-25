//! The box a mesh is given for its pose holds the pose the renderer makes
//! (`motion.evaluateSkinLayered`), whatever is asked of it (docs/RENDERING.md →
//! "Unseen characters"): random skeletons under layers, bones turned and moved
//! by hand, reaching limbs, a head that looks, planted feet, morph targets and a
//! body that rocks them, has them or gets up; and what each of those adds.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_bounds = @import("../assets/pose_bounds.zig");
const skeletons = @import("../assets/skeleton_fixture.zig");
const Box = @import("../assets/tilemap_chunks.zig").Box;
const body_pose = @import("body_pose.zig");
const bone_turns = @import("bone_turns.zig");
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

/// Rows of `PosedBones`: bones turned, and some of them moved.
fn bonesFor(maker: *skeletons.Maker, model: *const gltf.Model, out: []bone_turns.Turned) []const bone_turns.Turned {
    for (out) |*turned| {
        turned.* = .{
            .node = maker.random.uintLessThan(u32, @intCast(model.nodes.len)),
            .adds = maker.random.uintLessThan(u32, 2),
            .weight = maker.between(0.1, 1),
            .turn = maker.turn(),
            .move = if (maker.random.boolean()) limb_ik.lanesOf(maker.place(0.4)) else @splat(0),
        };
    }
    return out;
}

/// What a body may make of it: some of its bones rocked or turned, the pelvis
/// somewhere else, by a little of the way or all of it, over a clip that gets
/// it up.
fn bodyFor(maker: *skeletons.Maker, model: *const gltf.Model) body_pose.BodyPose {
    const random = maker.random;
    var body = body_pose.BodyPose{ .rocked = random.uintLessThan(u32, 2) };
    // Every part after the one above it.
    for (0..model.nodes.len) |node| {
        if (random.uintLessThan(u8, 3) == 0) continue;
        const part = body.count;
        body.bones[part] = @intCast(node);
        body.count += 1;
        body.shares[part] = if (random.uintLessThan(u8, 3) == 0) 0 else maker.between(0.1, 1);
        body.turns[part] = maker.turn();
        const rock = maker.place(1.5);
        if (body.rocked != 0) body.rocks[part] = .{ rock[0], rock[1], rock[2] };
    }
    if (random.boolean()) {
        const pelvis = maker.place(6);
        body.pelvis = .{ pelvis[0], pelvis[1], pelvis[2] };
        body.placed = if (random.boolean()) 1 else maker.between(0.1, 1);
        body.hold = .limp;
    }
    if (random.boolean()) {
        body.clip = random.uintLessThan(u32, @intCast(model.animations.len));
        body.clip_time = maker.between(0, 1.2);
        body.clip_share = maker.between(0, 1);
        body.clip_rest = maker.between(0, 1);
        body.hold = .rising;
    }
    return body;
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
            var turned: [2]bone_turns.Turned = undefined;
            plan.bones = bonesFor(&maker, &model, turned[0..random.uintLessThan(usize, 3)]);
            const body = bodyFor(&maker, &model);
            if (random.uintLessThan(u8, 3) == 0) plan.body = &body;
            const feet = if (random.uintLessThan(u8, 3) == 0) footFor(&maker, &model) else null;
            const ik: ?*const foot_ik.Targets = if (feet) |*known| known else null;
            var weights = morph.none;
            if (random.boolean()) for (weights[0..2]) |*weight| {
                weight.* = maker.between(-0.4, 1.2);
            };
            const box = pose_reach.boxOf(&model, primitive, null, &plan, ik, weights) orelse {
                // A clip that grows what is under another, or a body moved in a
                // skeleton that is longer one way than another; or feet planted
                // under one that lies, whose pelvis may hang from the leg.
                try expect(kind.grows or (plan.body != null and body.placed > 0 and feet != null));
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
    try holdEveryPose(0xb0de, .{ .borrows = true, .still = true });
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
    // A bone turned by hand, one that the clip leaves still or one it turns.
    var row = [_]bone_turns.Turned{.{ .node = 1, .adds = 1, .weight = 0.5, .turn = math.qidentity, .move = @splat(0) }};
    try expectEqual(known.by_hand.box, Look.at(&model, .{ .base = clip, .bones = &row }, null, morph.none).?);
    row[0].node = 3;
    try expectEqual(known.by_clips.box, Look.at(&model, .{ .base = clip, .bones = &row }, null, morph.none).?);
    // And moved: half of five metres.
    row[0].move = .{ 3, 0, 4, 0 };
    try expectEqual(pose_bounds.grown(known.by_clips.box, 2.5).?, Look.at(&model, .{ .base = clip, .bones = &row }, null, morph.none).?);
    // A push rocks the parts of a body, whether or not a clip turns them.
    var body = body_pose.BodyPose{ .count = 1, .rocked = 1 };
    body.bones[0] = 3;
    try expectEqual(known.by_clips.box, Look.at(&model, .{ .base = clip, .body = &body }, null, morph.none).?);
    body.bones[0] = 1;
    try expectEqual(known.by_hand.box, Look.at(&model, .{ .base = clip, .body = &body }, null, morph.none).?);
    // It lies ten metres off: from where it stood to there, and no further.
    body = .{ .count = 1, .placed = 1, .pelvis = .{ 10, 0, 0 } };
    const lies = Look.at(&model, .{ .base = clip, .body = &body }, null, morph.none).?;
    const stood = known.by_hand.box;
    try expectEqual(stood.min, lies.min);
    try expectEqual([3]f32{ 10 + (stood.max[0] - stood.min[0]) * 0.5, stood.max[1], stood.max[2] }, lies.max);
    body.pelvis[1] = std.math.nan(f32);
    try expectEqual(null, Look.at(&model, .{ .base = clip, .body = &body }, null, morph.none));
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
