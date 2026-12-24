//! `scene/smooth_motion.zig`: the blend, the teleport rule, the per-step
//! record and its snaps, and the two doors that draw through it (the matrix
//! pass and the camera's stateless one).
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const hierarchy = @import("hierarchy.zig");
const world_matrices = @import("world_matrices.zig");
const smooth_motion = @import("smooth_motion.zig");
const body_pose = @import("../animation/body_pose.zig");
const Transform = @import("../math/transform.zig").Transform;

const BodyPose = body_pose.BodyPose;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Pose = smooth_motion.Pose;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

fn pose(x: f32, y: f32, z: f32) Pose {
    return .{ .position = .{ x, y, z }, .alive = 1 };
}

fn at(x: f32, y: f32, z: f32) Transform {
    return .{ .position = math.vec3(x, y, z) };
}

fn spawn(world: *World, transform: Transform, parent: ?Entity) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    if (parent) |live| try world.setParent(entity, live);
    return entity;
}

fn place(world: *World, entity: Entity, transform: Transform) void {
    world.getComponentMut(entity, Transform).?.* = transform;
}

/// The x the frame draws `entity` at, through the pass the renderer uses.
fn drawnX(pass: *world_matrices.WorldMatrices, world: *const World, presentation: ?smooth_motion.Presentation, entity: Entity) !f32 {
    _ = try pass.updateWith(world, presentation);
    return pass.positionOf(entity)[0];
}

// ─── The maths ──────────────────────────────────────────────────────────────

test "the blend lerps position and scale and is the end points at 0 and 1" {
    var before = pose(0, 0, 0);
    var after = pose(2, 4, -6);
    before.scale = .{ 1, 1, 1 };
    after.scale = .{ 3, 1, 1 };
    const half = smooth_motion.blend(before, after, 0.5);
    try std.testing.expectEqual([3]f32{ 1, 2, -3 }, half.position);
    try std.testing.expectEqual([3]f32{ 2, 1, 1 }, half.scale);
    try expect(smooth_motion.samePose(smooth_motion.blend(before, after, 0), before));
    try expect(smooth_motion.samePose(smooth_motion.blend(before, after, 1), after));
    // Outside [0, 1] is clamped: a frame never draws past the last step.
    try expect(smooth_motion.samePose(smooth_motion.blend(before, after, 1.7), after));
    try expect(smooth_motion.samePose(smooth_motion.blend(before, after, -0.3), before));
}

test "the blend turns on the shorter arc and stays a unit quaternion" {
    const quarter = math.quatFromAxisAngle(math.vec3_up, std.math.pi / 2.0);
    const before = pose(0, 0, 0);
    var after = pose(0, 0, 0);
    after.rotation = .{ quarter[0], quarter[1], quarter[2], quarter[3] };
    const half = smooth_motion.blend(before, after, 0.5);
    // Runtime `@Vector` indexing needs a `[N]T` copy on this master.
    const eighth: [4]f32 = math.quatFromAxisAngle(math.vec3_up, std.math.pi / 4.0);
    for (0..4) |lane| try expectApprox(eighth[lane], half.rotation[lane], 1e-5);

    // The same end rotation written as -q: the blend must not swing the long
    // way round (a 270° turn in one frame).
    after.rotation = .{ -quarter[0], -quarter[1], -quarter[2], -quarter[3] };
    const flipped = smooth_motion.blend(before, after, 0.5);
    var dot: f32 = 0;
    var length: f32 = 0;
    for (0..4) |lane| {
        dot += flipped.rotation[lane] * eighth[lane];
        length += flipped.rotation[lane] * flipped.rotation[lane];
    }
    try expectApprox(@as(f32, 1), @abs(dot), 1e-5);
    try expectApprox(@as(f32, 1), length, 1e-5);
}

test "the teleport rule is relative to the entity's own speed, with a floor" {
    // A fox at rest that reappears 3 m away: a teleport.
    try expect(smooth_motion.isTeleport(3, 0));
    // A fox walking 0.1 m a step: still walking.
    try expect(!smooth_motion.isTeleport(0.1, 0.1));
    // A bullet at 100 m/s, 1.67 m every step: smooth, step after step…
    try expect(!smooth_motion.isTeleport(1.67, 1.67));
    // …even though its first step (from a standing start) is a snap.
    try expect(smooth_motion.isTeleport(1.67, 0));
    // A falling fox (0.33 m a step) respawned 10 m up: a teleport.
    try expect(smooth_motion.isTeleport(10, 0.33));
    // Under the floor is never a teleport, however sudden.
    try expect(!smooth_motion.isTeleport(0.45, 0));
    // NaN snaps: draw the truth.
    try expect(smooth_motion.isTeleport(std.math.nan(f32), 0));
}

// ─── The record ─────────────────────────────────────────────────────────────

test "an entity that moved in the step is drawn between the step's start and end" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const mover = try spawn(&world, at(0, 0, 0), null);
    const still = try spawn(&world, at(5, 0, 0), null);

    // Nothing recorded yet: nothing to interpolate.
    try expect(motion.presentation(0.5) == null);
    motion.beginStep(&world);
    place(&world, mover, at(0.2, 0, 0));
    motion.endStep(&world);

    const view = motion.presentation(0.25).?;
    try std.testing.expectEqual(@as(usize, 1), motion.moving.items.len);
    const drawn = view.pose(mover, smooth_motion.currentPose(&world, mover));
    try expectApprox(@as(f32, 0.05), drawn.position[0], 1e-6);
    // The still one is drawn as it is (and costs nothing: it is not listed).
    try expect(smooth_motion.samePose(view.pose(still, smooth_motion.currentPose(&world, still)), smooth_motion.currentPose(&world, still)));
}

test "what appeared, changed parent or was written outside the step snaps" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const anchor = try spawn(&world, at(10, 0, 0), null);
    const walker = try spawn(&world, at(0, 0, 0), null);
    const carried = try spawn(&world, at(0, 1, 0), null);
    const dragged = try spawn(&world, at(0, 2, 0), null);

    motion.beginStep(&world);
    place(&world, walker, at(0.1, 0, 0));
    place(&world, carried, at(0.1, 1, 0));
    try world.setParent(carried, anchor);
    place(&world, dragged, at(0.1, 2, 0));
    const born = try spawn(&world, at(0.3, 0, 0), null);
    motion.endStep(&world);

    // Between two frames, the gizmo drags one (an op, the editor, a net
    // correction: a write that is not the step's).
    place(&world, dragged, at(4, 2, 0));

    const view = motion.presentation(0.5).?;
    const shown = struct {
        fn x(presentation: smooth_motion.Presentation, from: *const World, entity: Entity) f32 {
            return presentation.pose(entity, smooth_motion.currentPose(from, entity)).position[0];
        }
    };
    try expectApprox(@as(f32, 0.05), shown.x(view, &world, walker), 1e-6);
    try std.testing.expectEqual(@as(f32, 0.1), shown.x(view, &world, carried));
    try std.testing.expectEqual(@as(f32, 4), shown.x(view, &world, dragged));
    try std.testing.expectEqual(@as(f32, 0.3), shown.x(view, &world, born));
}

test "a respawn snaps, and the next step's walk is smooth again" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fox = try spawn(&world, at(0, 0, 0), null);
    var x: f32 = 0;
    for (0..10) |_| {
        motion.beginStep(&world);
        x += 0.1;
        place(&world, fox, at(x, 0, 0));
        motion.endStep(&world);
    }
    // Back to the checkpoint, 12 m away, in one step.
    motion.beginStep(&world);
    place(&world, fox, at(-11, 0, 0));
    motion.endStep(&world);
    const view = motion.presentation(0.5).?;
    try std.testing.expectEqual(@as(f32, -11), view.pose(fox, smooth_motion.currentPose(&world, fox)).position[0]);
    // Walking on from there is drawn between steps again.
    motion.beginStep(&world);
    place(&world, fox, at(-10.9, 0, 0));
    motion.endStep(&world);
    try expectApprox(@as(f32, -10.95), motion.presentation(0.5).?.pose(fox, smooth_motion.currentPose(&world, fox)).position[0], 1e-5);
}

test "one that is put somewhere, however near, is drawn there at once, and moves evenly from then on" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const camera = try spawn(&world, at(0, 0, 0), null);
    const walker = try spawn(&world, at(0, 1, 0), null);
    motion.beginStep(&world);
    place(&world, camera, at(0.2, 0, 0));
    place(&world, walker, at(0.2, 1, 0));
    motion.forget(camera);
    motion.endStep(&world);
    const view = motion.presentation(0.5).?;
    try std.testing.expectEqual(@as(f32, 0.2), view.pose(camera, smooth_motion.currentPose(&world, camera)).position[0]);
    try expectApprox(@as(f32, 0.1), view.pose(walker, smooth_motion.currentPose(&world, walker)).position[0], 1e-6);
    // Outside a step there is nothing to forget, nor of an entity made in it.
    motion.forget(camera);
    motion.beginStep(&world);
    motion.forget(std.math.maxInt(Entity));
    place(&world, camera, at(0.4, 0, 0));
    motion.endStep(&world);
    try expectApprox(@as(f32, 0.3), motion.presentation(0.5).?.pose(camera, smooth_motion.currentPose(&world, camera)).position[0], 1e-6);
}

test "a reset — a scene load, Stop, Play — draws the world as it is, even in the middle of a step" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const mover = try spawn(&world, at(0, 0, 0), null);
    motion.beginStep(&world);
    place(&world, mover, at(0.2, 0, 0));
    motion.endStep(&world);
    try expect(motion.presentation(0.5) != null);
    motion.reset();
    try expect(motion.presentation(0.5) == null);

    // A load inside the step (`loadRequestedScene` runs at the end of the
    // tick): the step's end is not recorded over the new world.
    motion.beginStep(&world);
    place(&world, mover, at(0.4, 0, 0));
    motion.reset();
    motion.endStep(&world);
    try expect(motion.presentation(0.5) == null);
}

test "a different world (a restored snapshot) is never drawn from the old one's rows" {
    var first = World.init(allocator);
    defer first.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const mover = try spawn(&first, at(0, 0, 0), null);
    motion.beginStep(&first);
    place(&first, mover, at(0.1, 0, 0));
    var second = World.init(allocator);
    defer second.deinit();
    _ = try spawn(&second, at(0.3, 0, 0), null);
    motion.endStep(&second);
    try expect(motion.presentation(0.5) == null);
}

// ─── The doors ──────────────────────────────────────────────────────────────

test "the matrix pass draws the presentation, and without one the last step exactly" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    const parent = try spawn(&world, at(0, 0, 0), null);
    const child = try spawn(&world, at(0, 1, 0), parent);

    // The parent walks 0.4 m in the step (under the teleport floor).
    motion.beginStep(&world);
    place(&world, parent, at(0.4, 0, 0));
    motion.endStep(&world);

    try expectApprox(@as(f32, 0.1), try drawnX(&pass, &world, motion.presentation(0.25), child), 1e-6);
    const recomputes = pass.recomputes;
    // The same frame asked twice recomputes nothing…
    try expectApprox(@as(f32, 0.1), try drawnX(&pass, &world, motion.presentation(0.25), child), 1e-6);
    try std.testing.expectEqual(recomputes, pass.recomputes);
    // …a later moment of the same step does…
    try expectApprox(@as(f32, 0.3), try drawnX(&pass, &world, motion.presentation(0.75), child), 1e-6);
    // …and a screenshot (no presentation) is the last step, bit for bit.
    try std.testing.expectEqual(@as(f32, 0.4), try drawnX(&pass, &world, null, child));
}

test "the camera's door composes the same presented chain as the pass" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    const player = try spawn(&world, at(0, 0, 0), null);
    // A camera parented to the player that also swings round it.
    const camera = try spawn(&world, at(0, 2, 5), player);

    motion.beginStep(&world);
    place(&world, player, at(0.4, 0, -0.2));
    var swung = at(0.3, 2, 5);
    swung.rotation = math.quatFromAxisAngle(math.vec3_up, 0.3);
    place(&world, camera, swung);
    motion.endStep(&world);

    for ([_]f32{ 0, 0.3, 0.6, 0.99 }) |alpha| {
        const view = motion.presentation(alpha).?;
        _ = try pass.updateWith(&world, view);
        const by_pass = pass.worldOf(camera);
        const by_door = smooth_motion.worldOf(&world, view, camera);
        for (0..4) |row| {
            const want: [4]f32 = by_pass[row];
            const got: [4]f32 = by_door[row];
            for (0..4) |column| try expectApprox(want[column], got[column], 1e-5);
        }
    }
    // With no presentation it is the hierarchy's own answer.
    const plain: [4]f32 = smooth_motion.transformOf(&world, null, camera).position;
    const truth: [4]f32 = hierarchy.worldTransform(&world, camera).position;
    for (0..3) |axis| try expectApprox(truth[axis], plain[axis], 1e-6);
}

// ─── Skinned animation ──────────────────────────────────────────────────────

const Animator = @import("../components/animator.zig").Animator;

fn animated(world: *World, clip: []const u8) !Entity {
    const entity = try spawn(world, at(0, 0, 0), null);
    var animator = Animator{};
    animator.setClip(clip);
    try world.setComponent(entity, Animator, animator);
    return entity;
}

fn clockStep(world: *World, motion: *smooth_motion.Motion, entity: Entity, seconds: f32) void {
    motion.beginStep(world);
    world.getComponentMut(entity, Animator).?.time += seconds;
    motion.endStep(world);
}

test "an animator's pose is sampled between the step's two clocks, whatever speed a script sets" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fox = try animated(&world, "Run");
    clockStep(&world, &motion, fox, 1.0 / 60.0);
    const live = world.getComponent(fox, Animator).?;
    const shown = motion.presentation(0.25).?.animator(fox, live).?;
    try expectApprox(@as(f32, 0.25 / 60.0), shown.time, 1e-7);
    try std.testing.expectEqualStrings("Run", shown.getClip());

    // The fox's script speeds the cycle up with the runner every step: the
    // same motion, still drawn between.
    motion.beginStep(&world);
    const running = world.getComponentMut(fox, Animator).?;
    running.speed = 1.6;
    running.time += 1.6 / 60.0;
    motion.endStep(&world);
    try expect(motion.presentation(0.5).?.animator(fox, world.getComponent(fox, Animator).?) != null);
}

test "a new clip, a restart, or a clock written since the step is sampled as it is" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fox = try animated(&world, "Run");
    world.getComponentMut(fox, Animator).?.time = 3;

    // Another clip in the step.
    motion.beginStep(&world);
    const changed = world.getComponentMut(fox, Animator).?;
    changed.setClip("Jump");
    changed.time = 0;
    motion.endStep(&world);
    try expect(motion.presentation(0.5).?.animator(fox, world.getComponent(fox, Animator).?) == null);

    // The same clip restarted from 3 s to 0: never swept backwards.
    clockStep(&world, &motion, fox, 1.0 / 60.0);
    world.getComponentMut(fox, Animator).?.time = 3;
    motion.beginStep(&world);
    world.getComponentMut(fox, Animator).?.time = 0;
    motion.endStep(&world);
    try expect(motion.presentation(0.5).?.animator(fox, world.getComponent(fox, Animator).?) == null);

    // A clock set between frames (the inspector, an op): the write shows.
    clockStep(&world, &motion, fox, 1.0 / 60.0);
    world.getComponentMut(fox, Animator).?.time = 9;
    try expect(motion.presentation(0.5).?.animator(fox, world.getComponent(fox, Animator).?) == null);

    // An animator added after the step has no record of it.
    const late = try animated(&world, "Idle");
    try expect(motion.presentation(0.5).?.animator(late, world.getComponent(late, Animator).?) == null);
}

// ─── Animation layers ───────────────────────────────────────────────────────

const AnimationLayers = @import("../components/animation_layers.zig").AnimationLayers;

test "a layer's clock is drawn between the step's two ends, row by row, and a new clip as it is" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fox = try animated(&world, "Run");
    try world.setComponent(fox, AnimationLayers, .{});
    {
        const stack = world.getComponentMut(fox, AnimationLayers).?;
        _ = stack.add("Arms", "Slash").?;
        _ = stack.add("Head", "Nod").?;
    }
    motion.beginStep(&world);
    {
        const stack = world.getComponentMut(fox, AnimationLayers).?;
        stack.layers[0].time += 1.0 / 60.0;
        // The head changed clip in the step: nothing to draw between.
        stack.layers[1].setClip("Shake");
        stack.layers[1].time = 0.01;
    }
    motion.endStep(&world);
    var shown: AnimationLayers = undefined;
    const live = world.getComponent(fox, AnimationLayers).?;
    try expect(motion.presentation(0.25).?.layers(fox, live, &shown));
    try expectApprox(@as(f32, 0.25 / 60.0), shown.layers[0].time, 1e-7);
    try expectApprox(@as(f32, 0.01), shown.layers[1].time, 0);
    try std.testing.expectEqualStrings("Slash", shown.layers[0].getClip());

    // A clock written since the step shows as written.
    world.getComponentMut(fox, AnimationLayers).?.layers[0].time = 9;
    try expect(!motion.presentation(0.5).?.layers(fox, world.getComponent(fox, AnimationLayers).?, &shown));

    // A character with no layers has nothing to sample.
    const plain = try animated(&world, "Run");
    try expect(!motion.presentation(0.5).?.layers(plain, &.{}, &shown));
}

// ─── A body the physics lays (animation/body_pose.zig) ──────────────────────

fn lying(pelvis: [3]f32, turn: math.Quat) BodyPose {
    var body = BodyPose{ .count = 1, .hold = .limp, .placed = 1, .pelvis = pelvis };
    body.shares[0] = 1;
    body.turns[0] = turn;
    return body;
}

/// Where the frame draws the pelvis, for an entity drawn as it stands.
fn pelvisDrawn(motion: *const smooth_motion.Motion, world: *const World, entity: Entity, alpha: f32) ![3]f32 {
    const live = world.getComponent(entity, BodyPose) orelse return error.TestUnexpectedResult;
    const matrix = hierarchy.worldMatrix(world, entity);
    var shown = live.*;
    _ = motion.presentation(alpha).?.body(entity, live, matrix, &shown);
    const laid = body_pose.Laid{ .body = shown, .matrix = matrix };
    const found = laid.pelvisAt();
    return .{ found[0], found[1], found[2] };
}

test "a body is drawn between the step's two poses where they were in the world, though its entity jumped" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fallen = try spawn(&world, at(0, 0, 0), null);
    try world.setComponent(fallen, BodyPose, lying(.{ 0, 1, 0 }, math.qidentity));
    motion.beginStep(&world);
    // It gets up two metres on: the entity goes there at once, the body stays.
    place(&world, fallen, at(2, 0, 0));
    try world.setComponent(fallen, BodyPose, lying(.{ -2, 0.8, 0.1 }, math.qidentity));
    motion.endStep(&world);
    const quarter = try pelvisDrawn(&motion, &world, fallen, 0.25);
    try expectApprox(@as(f32, 0), quarter[0], 1e-5);
    try expectApprox(@as(f32, 0.95), quarter[1], 1e-5);
    try expectApprox(@as(f32, 0.025), quarter[2], 1e-5);

    // Written since the step: drawn as written.
    try world.setComponent(fallen, BodyPose, lying(.{ 5, 5, 5 }, math.qidentity));
    var shown: BodyPose = undefined;
    const live = world.getComponent(fallen, BodyPose).?;
    try expect(!motion.presentation(0.5).?.body(fallen, live, hierarchy.worldMatrix(&world, fallen), &shown));
}

test "the step in which a character falls begins in the pose its clips had" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fallen = try spawn(&world, at(3, 0, 0), null);
    motion.beginStep(&world);
    try world.setComponent(fallen, body_pose.Began, .{ .laid = .{ .body = lying(.{ 0, 1, 0 }, math.qidentity), .matrix = hierarchy.worldMatrix(&world, fallen) } });
    try world.setComponent(fallen, BodyPose, lying(.{ 0, 0.9, 0 }, math.qidentity));
    motion.endStep(&world);
    const half = try pelvisDrawn(&motion, &world, fallen, 0.5);
    try expectApprox(@as(f32, 3), half[0], 1e-5);
    try expectApprox(@as(f32, 0.95), half[1], 1e-5);
}

test "a body put elsewhere is drawn there at once" {
    var world = World.init(allocator);
    defer world.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    const fallen = try spawn(&world, at(600, 0, 0), null);
    try world.setComponent(fallen, BodyPose, lying(.{ 0, 0.2, 0 }, math.qidentity));
    motion.beginStep(&world);
    // The floating origin moved the whole world.
    place(&world, fallen, at(600 - 512, 0, 0));
    try world.setComponent(fallen, BodyPose, lying(.{ 0, 0.19, 0 }, math.qidentity));
    motion.endStep(&world);
    try std.testing.expectEqual([3]f32{ 600 - 512, 0.19, 0 }, try pelvisDrawn(&motion, &world, fallen, 0.25));
}

test "through a long random run, a step's record is what comparing the whole world would decide" {
    const id_count = 700;
    var world = World.init(allocator);
    defer world.deinit();
    var prng = std.Random.DefaultPrng.init(0x5107);
    const random = prng.random();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    // The rule applied to every entity from two whole snapshots.
    var before: [id_count]Pose = @splat(.{});
    var after: [id_count]Pose = @splat(.{});
    var distance: [id_count]f32 = @splat(0);
    for (0..200) |round| {
        // Written between two steps (the gizmo, an op): no step of its own.
        for (0..random.uintLessThan(usize, 4)) |_| try scramble(&world, random, id_count);
        world_matrices.snapshotRows(&world, &before);
        motion.beginStep(&world);
        for (0..random.uintLessThan(usize, 40)) |_| try scramble(&world, random, id_count);
        // Whoever holds the whole store may have written any of it.
        if (round % 50 == 49) _ = try world.ensureStore(component_meta.typeId(Transform), @sizeOf(Transform), @alignOf(Transform));
        if (round == 120) world.clear();
        world_matrices.snapshotRows(&world, &after);
        motion.endStep(&world);
        var smooth: std.ArrayList(Entity) = .empty;
        defer smooth.deinit(allocator);
        for (0..id_count) |index| {
            var moved: f32 = 0;
            const alive = before[index].alive != 0 and after[index].alive != 0;
            if (alive and before[index].parent == after[index].parent and !smooth_motion.samePose(before[index], after[index])) {
                var sum: f32 = 0;
                for (before[index].position, after[index].position) |from, to| sum += (to - from) * (to - from);
                moved = @sqrt(sum);
                if (smooth_motion.isTeleport(moved, distance[index])) moved = 0 else try smooth.append(allocator, @intCast(index));
            }
            distance[index] = moved;
        }
        errdefer std.debug.print("round {d}\n", .{round});
        try std.testing.expectEqualSlices(Entity, smooth.items, motion.moving.items);
        const view = motion.presentation(0.3).?;
        for (0..id_count) |index| {
            const entity: Entity = @intCast(index);
            const current = smooth_motion.currentPose(&world, entity);
            try expect(smooth_motion.samePose(current, after[index]));
            const slides = std.mem.indexOfScalar(Entity, smooth.items, entity) != null;
            const wanted = if (slides) smooth_motion.blend(before[index], after[index], 0.3) else current;
            try expect(smooth_motion.samePose(wanted, view.pose(entity, current)));
        }
    }
}

/// One random edit of a world of ids below `id_count`.
fn scramble(world: *World, random: std.Random, id_count: u32) !void {
    const entity = random.uintLessThan(u32, id_count);
    if (!world.isAlive(entity)) {
        try world.createEntityWithId(entity);
        if (random.boolean()) try world.setComponent(entity, Transform, .{ .position = math.vec3(random.float(f32), 0, 0) });
        return;
    }
    switch (random.uintLessThan(u32, 10)) {
        0 => world.destroyEntity(entity),
        1 => try world.setComponent(entity, Transform, .{ .position = math.vec3(random.float(f32) * 30, 0, 0) }),
        2 => world.removeComponent(entity, Transform),
        3 => world.setParent(entity, random.uintLessThan(u32, id_count)) catch |err| switch (err) {
            error.EntityNotAlive, error.HierarchyCycle, error.TooManyChildren => {},
            else => return err,
        },
        4 => world.clearParent(entity),
        else => if (world.getComponentMut(entity, Transform)) |local| {
            local.position += math.vec3(0.1, 0.02, 0);
        },
    }
}
