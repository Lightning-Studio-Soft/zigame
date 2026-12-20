//! Animation layers over a pose (docs/RENDERING.md → "Animation" → "Layers"):
//! which bones a layer moves, override and additive, weights, two trees at
//! once. The rig and its clips, with every number used here, are
//! `puppet_fixture.zig`.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const motion = @import("motion.zig");
const layers = @import("layers.zig");
const Pose = @import("pose.zig").Pose;
const puppet = @import("puppet_fixture.zig");

const testing = std.testing;
const at = puppet.at;
const Layer = components.AnimationLayer;

/// A world with one puppet in it, and the model it draws.
const Stage = struct {
    model: gltf.Model,
    world: World,
    entity: Entity,

    fn init(clip: []const u8, time: f32) !Stage {
        var model = try puppet.puppetModel(testing.allocator);
        errdefer model.deinit();
        var world = World.init(testing.allocator);
        errdefer world.deinit();
        const entity = try world.createEntity();
        var animator = components.Animator{ .time = time };
        animator.setClip(clip);
        try world.setComponent(entity, components.Animator, animator);
        return .{ .model = model, .world = world, .entity = entity };
    }

    fn deinit(self: *Stage) void {
        self.world.deinit();
        self.model.deinit();
    }

    fn wear(self: *Stage, rows: []const Layer) !void {
        var stack = components.AnimationLayers{};
        for (rows, 0..) |written, index| stack.layers[index] = written;
        stack.layer_count = @intCast(rows.len);
        try self.world.setComponent(self.entity, components.AnimationLayers, stack);
    }

    /// The pose as everything that reads one sees it. Caller `deinit`s.
    fn pose(self: *const Stage) !Pose {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const plan = layers.planOf(arena.allocator(), &self.world, self.entity, &self.model) orelse
            return Pose.initRest(testing.allocator, &self.model);
        return layers.evaluate(testing.allocator, &self.model, &plan);
    }
};

fn row(clip: []const u8, time: f32, bones: []const u8) Layer {
    var layer = Layer{ .time = time };
    layer.setClip(clip);
    layer.setBones(bones);
    return layer;
}

fn additive(clip: []const u8, time: f32) Layer {
    var layer = row(clip, time, "");
    layer.mode = .additive;
    return layer;
}

/// One clip alone, as it was before layers. Caller `deinit`s.
fn alone(model: *const gltf.Model, clip: []const u8, time: f32) !Pose {
    var animator = components.Animator{ .time = time };
    animator.setClip(clip);
    const recipe = motion.recipeFor(model, &animator, null).?;
    return motion.evaluatePose(testing.allocator, model, &recipe);
}

fn turn(axis: enum { x, y, z }, degrees: f32) math.Quat {
    const half = std.math.degreesToRadians(degrees) * 0.5;
    var out = [4]f32{ 0, 0, 0, @cos(half) };
    out[@backingInt(axis)] = @sin(half);
    return out;
}

/// The same turn, whichever of the two signs spells it.
fn expectTurn(expected: math.Quat, actual: math.Quat) !void {
    const same = @abs(zm.dot4(expected, actual)[0]);
    if (same > 1 - 1e-6) return;
    std.debug.print("expected the turn {any}, found {any}\n", .{ expected, actual });
    return error.TestExpectedEqual;
}

fn expectSameBits(expected: anytype, actual: @TypeOf(expected)) !void {
    try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

test "a layer's bones take everything under each name, less what a dash leaves out" {
    var model = try puppet.puppetModel(testing.allocator);
    defer model.deinit();
    const Case = struct { bones: []const u8, moved: []const puppet.Node };
    const cases = [_]Case{
        .{ .bones = "Spine", .moved = &.{ .spine, .head, .arm, .hand } },
        .{ .bones = "Spine, -Head", .moved = &.{ .spine, .arm, .hand } },
        .{ .bones = "-Head, Spine", .moved = &.{ .spine, .arm, .hand } },
        // Left out, with one of its own children taken back in.
        .{ .bones = "Spine,-Arm,Hand", .moved = &.{ .spine, .head, .hand } },
        .{ .bones = "Arm, Leg", .moved = &.{ .arm, .hand, .leg, .foot } },
        // Only what to leave out: all the rest.
        .{ .bones = "-Spine", .moved = &.{ .hips, .leg, .foot, .body } },
        .{ .bones = "", .moved = &.{ .hips, .spine, .head, .arm, .hand, .leg, .foot, .body } },
        // Names the model has not: nothing, never everything.
        .{ .bones = "Tail", .moved = &.{} },
    };
    for (cases) |case| {
        var moves: [8]bool = undefined;
        const any = try layers.bonesOf(testing.allocator, &model, case.bones, &moves);
        try testing.expectEqual(case.moved.len > 0, any);
        for (moves, 0..) |moved, index| {
            const wanted = std.mem.indexOfScalar(puppet.Node, case.moved, @fromBackingInt(@intCast(index))) != null;
            if (wanted != moved) std.debug.print("\"{s}\": node {d} moved: {}\n", .{ case.bones, index, moved });
            try testing.expectEqual(wanted, moved);
            try testing.expectEqual(wanted, layers.movesNode(&model, case.bones, @intCast(index)));
        }
    }
}

test "an override layer plays its clip on its bones and the walk keeps the rest, to the bit" {
    var stage = try Stage.init("Walk", 0.5);
    defer stage.deinit();
    try stage.wear(&.{row("Slash", 0.25, "Spine")});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    var walk = try alone(&stage.model, "Walk", 0.5);
    defer walk.deinit(testing.allocator);
    var slash = try alone(&stage.model, "Slash", 0.25);
    defer slash.deinit(testing.allocator);

    for ([_]puppet.Node{ .hips, .leg, .foot }) |node| {
        try expectSameBits(walk.rotations[at(node)], pose.rotations[at(node)]);
        try expectSameBits(walk.translations[at(node)], pose.translations[at(node)]);
    }
    for ([_]puppet.Node{ .spine, .arm, .hand }) |node| try expectSameBits(slash.rotations[at(node)], pose.rotations[at(node)]);
    // Half way through each: the leg 45° into its step, the arm 45° into its swing.
    try expectTurn(turn(.x, 45), pose.rotations[at(.leg)]);
    try expectTurn(turn(.z, 45), pose.rotations[at(.arm)]);
}

test "half the weight is half way there" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    var half = row("Slash", 0.5, "Arm");
    half.weight = 0.5;
    half.loop = false;
    try stage.wear(&.{half});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.z, 45), pose.rotations[at(.arm)]);
}

test "a layer of no weight is no layer: the same plan and the same pose, byte for byte" {
    var stage = try Stage.init("Walk", 0.3);
    defer stage.deinit();
    var plain = try stage.pose();
    defer plain.deinit(testing.allocator);
    var silent = row("Slash", 0.25, "");
    silent.weight = 0;
    var silent_addition = additive("Recoil", 0.3);
    silent_addition.weight = 0;
    // Nothing to play, and a clip the model has not, are no layers either.
    try stage.wear(&.{ silent, silent_addition, row("", 0, ""), row("Swim", 0, "") });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plan = layers.planOf(arena.allocator(), &stage.world, stage.entity, &stage.model).?;
    try testing.expectEqual(@as(usize, 0), plan.layers.len);
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(plain.rotations), std.mem.sliceAsBytes(pose.rotations));
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(plain.translations), std.mem.sliceAsBytes(pose.translations));
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(plain.scales), std.mem.sliceAsBytes(pose.scales));
}

test "a bone the layer's clip does not drive keeps what is under the layer, with no bone list at all" {
    var stage = try Stage.init("Walk", 0.5);
    defer stage.deinit();
    // Point keys the arm alone.
    try stage.wear(&.{row("Point", 0, "")});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.y, 90), pose.rotations[at(.arm)]);
    try expectTurn(turn(.x, 45), pose.rotations[at(.leg)]);
    try testing.expectApproxEqAbs(@as(f32, 1), pose.translations[at(.hips)][2], 1e-6);
}

test "an additive layer adds how far its clip has come from its first frame" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    // Recoil leans the spine from 20° to 50° and lifts the head by 0.1.
    var recoil = additive("Recoil", 0.5);
    recoil.loop = false;
    try stage.wear(&.{recoil});
    var whole = try stage.pose();
    defer whole.deinit(testing.allocator);
    try expectTurn(turn(.x, 30), whole.rotations[at(.spine)]);
    try testing.expectApproxEqAbs(@as(f32, 0.5), whole.translations[at(.head)][1], 1e-6);

    recoil.weight = 0.5;
    try stage.wear(&.{recoil});
    var half = try stage.pose();
    defer half.deinit(testing.allocator);
    try expectTurn(turn(.x, 15), half.rotations[at(.spine)]);
    try testing.expectApproxEqAbs(@as(f32, 0.45), half.translations[at(.head)][1], 1e-6);

    // On its first frame it adds nothing, to the bit.
    try stage.wear(&.{additive("Recoil", 0)});
    var first = try stage.pose();
    defer first.deinit(testing.allocator);
    var stand = try alone(&stage.model, "Stand", 0);
    defer stand.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(stand.rotations), std.mem.sliceAsBytes(first.rotations));
}

test "an additive layer leans a turned chest along the way the chest faces" {
    var stage = try Stage.init("Twist", 0);
    defer stage.deinit();
    var recoil = additive("Recoil", 0.5);
    recoil.loop = false;
    try stage.wear(&.{recoil});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    // "a, then b": 30° about the chest's own X, then the 90° it is turned by.
    try expectTurn(zm.qmul(turn(.x, 30), turn(.y, 90)), pose.rotations[at(.spine)]);
    // What was up in the chest now leans toward +X, the way it faces.
    const up = math.rotate(pose.rotations[at(.spine)], math.vec3(0, 1, 0));
    try testing.expectApproxEqAbs(@as(f32, 0.5), up[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), up[2], 1e-5);
}

test "a named reference clip is what the difference is taken from" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    var recoil = additive("Recoil", 0.5);
    recoil.loop = false;
    recoil.setReference("Zero"); // the spine at 10°
    try stage.wear(&.{recoil});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.x, 40), pose.rotations[at(.spine)]);
}

test "layers stack in order: an override hides the one under it, an addition is on top of both" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    var slash = row("Slash", 0.5, "Arm");
    slash.loop = false;
    var recoil = additive("Recoil", 0.5);
    recoil.loop = false;
    try stage.wear(&.{ slash, row("Point", 0, "Arm"), recoil });
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.y, 90), pose.rotations[at(.arm)]);
    try expectTurn(turn(.x, 30), pose.rotations[at(.spine)]);

    try stage.wear(&.{ row("Point", 0, "Arm"), slash });
    var other = try stage.pose();
    defer other.deinit(testing.allocator);
    try expectTurn(turn(.z, 90), other.rotations[at(.arm)]);
}

test "a layer with no Animator under it plays over the rest pose" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    stage.world.removeComponent(stage.entity, components.Animator);
    try stage.wear(&.{row("Point", 0, "")});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.y, 90), pose.rotations[at(.arm)]);
    try expectTurn(math.qidentity, pose.rotations[at(.leg)]);
}

fn tree(name: []const u8, low: []const u8, high: []const u8, x: f32) components.BlendTree {
    var out = components.BlendTree{ .x = x, .phase = 0.5, .name = @splat(0), .name_len = @intCast(name.len) };
    @memcpy(out.name[0..name.len], name);
    out.addMotion(low, 0, 0);
    out.addMotion(high, 1, 0);
    return out;
}

test "two trees at once: the entity's own under a layer that plays its child's" {
    var stage = try Stage.init("Legs", 0);
    defer stage.deinit();
    // Half of Walk at half its cycle: the leg at 22.5°, the arm at 10°.
    try stage.world.setComponent(stage.entity, components.BlendTree, tree("Legs", "Stand", "Walk", 0.5));
    const holder = try stage.world.createEntity();
    try stage.world.setParent(holder, stage.entity);
    // A quarter of Slash at half its cycle: the arm at 11.25° about Z.
    try stage.world.setComponent(holder, components.BlendTree, tree("Swing", "Stand", "Slash", 0.25));
    try stage.wear(&.{row("Swing", 0, "Spine")});

    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.x, 22.5), pose.rotations[at(.leg)]);
    try expectTurn(turn(.z, 11.25), pose.rotations[at(.arm)]);

    // Each has its own parameter and its own phase.
    stage.world.getComponentMut(holder, components.BlendTree).?.x = 1;
    stage.world.getComponentMut(holder, components.BlendTree).?.phase = 0.25;
    var later = try stage.pose();
    defer later.deinit(testing.allocator);
    try expectTurn(turn(.x, 22.5), later.rotations[at(.leg)]);
    try expectTurn(turn(.z, 22.5), later.rotations[at(.arm)]);
}

test "a child with an Animator keeps its tree to itself" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    const rider = try stage.world.createEntity();
    try stage.world.setParent(rider, stage.entity);
    try stage.world.setComponent(rider, components.BlendTree, tree("Swing", "Stand", "Slash", 1));
    try testing.expectEqual(@as(?Entity, rider), layers.treeEntity(&stage.world, stage.entity, "Swing"));
    try stage.world.setComponent(rider, components.Animator, .{});
    try testing.expectEqual(@as(?Entity, null), layers.treeEntity(&stage.world, stage.entity, "Swing"));
}

test "a layer between two clips, from nothing and to nothing" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    var fading = row("Point", 0, "Arm");
    fading.fade = 0.4;
    fading.fade_left = 0.1; // three quarters of the way in
    try stage.wear(&.{fading});
    var arriving = try stage.pose();
    defer arriving.deinit(testing.allocator);
    try expectTurn(turn(.y, 67.5), arriving.rotations[at(.arm)]);

    fading.setClip("");
    @memcpy(fading.from_clip[0..5], "Point");
    fading.from_clip_len = 5;
    try stage.wear(&.{fading});
    var leaving = try stage.pose();
    defer leaving.deinit(testing.allocator);
    try expectTurn(turn(.y, 22.5), leaving.rotations[at(.arm)]);

    // From one clip to another the layer stays whole: between Point's 90° Y
    // and Stand's none, over a pose whose arm is at 20° X.
    stage.world.getComponentMut(stage.entity, components.Animator).?.setClip("Walk");
    stage.world.getComponentMut(stage.entity, components.Animator).?.time = 0.5;
    fading.setClip("Stand");
    fading.fade_left = 0.2;
    try stage.wear(&.{fading});
    var between = try stage.pose();
    defer between.deinit(testing.allocator);
    try expectTurn(turn(.y, 45), between.rotations[at(.arm)]);
}

test "a stepped character steps its layers too" {
    var stage = try Stage.init("Stand", 0);
    defer stage.deinit();
    stage.world.getComponentMut(stage.entity, components.Animator).?.step_fps = 4;
    try stage.wear(&.{row("Slash", 0.45, "Arm")}); // held at 0.25 s
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try expectTurn(turn(.z, 45), pose.rotations[at(.arm)]);
}

test "with root motion on, no layer puts its clip's travel back into the pose" {
    var stage = try Stage.init("Walk", 0.5);
    defer stage.deinit();
    stage.world.getComponentMut(stage.entity, components.Animator).?.root_motion = true;
    try stage.wear(&.{row("Lunge", 0.5, "")});
    var pose = try stage.pose();
    defer pose.deinit(testing.allocator);
    try testing.expectApproxEqAbs(@as(f32, 0), pose.translations[at(.hips)][2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), pose.translations[at(.hips)][1], 1e-6);
}

test "two characters in one state make equal plans, and another bone list a different one" {
    var stage = try Stage.init("Walk", 0.5);
    defer stage.deinit();
    const twin = try stage.world.createEntity();
    var animator = components.Animator{ .time = 0.5 };
    animator.setClip("Walk");
    try stage.world.setComponent(twin, components.Animator, animator);
    try stage.wear(&.{row("Slash", 0.25, "Spine")});
    var stack = stage.world.getComponent(stage.entity, components.AnimationLayers).?.*;
    stack.layers[0].setName("Another name"); // not part of what it plays
    try stage.world.setComponent(twin, components.AnimationLayers, stack);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const first = layers.planOf(arena.allocator(), &stage.world, stage.entity, &stage.model).?;
    const second = layers.planOf(arena.allocator(), &stage.world, twin, &stage.model).?;
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(first.layers), std.mem.sliceAsBytes(second.layers));
    stage.world.getComponentMut(twin, components.AnimationLayers).?.layers[0].setBones("Arm");
    const third = layers.planOf(arena.allocator(), &stage.world, twin, &stage.model).?;
    try testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(first.layers), std.mem.sliceAsBytes(third.layers)));
}
