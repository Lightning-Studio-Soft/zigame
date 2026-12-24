//! Bones that a file gives as one matrix each, as glTF allows and some tools
//! write every node: while nothing touches them they are the file's, bit for
//! bit, and what turns a bone does to them what it does to the same bone given
//! as a move, a turn and a size.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const bones = @import("bones_fixture.zig");
const bone_turns = @import("bone_turns.zig");
const climb = @import("climb_fixture.zig");
const clip_file = @import("clip_file.zig");
const figures = @import("figure_fixture.zig");
const limb_ik = @import("limb_ik.zig");
const mirrored = @import("mirrored_fixture.zig");
const pose_file = @import("pose_file.zig");
const rest_frame = @import("rest_frame.zig");
const Pose = @import("pose.zig").Pose;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The climber without its clips, and the same with every node a matrix; with
/// `way`, the bones from the hips down are mirrored in both.
const Twins = struct {
    plain: gltf.Model,
    given: gltf.Model,

    fn init(way: ?[3]f32) !Twins {
        var plain = try climb.climberModel(allocator);
        errdefer plain.deinit();
        var given = try climb.climberModel(allocator);
        errdefer given.deinit();
        for ([_]*gltf.Model{ &plain, &given }) |model| {
            if (way) |across| try mirrored.mirrorFrom(model, limb_ik.nodeNamed(model, "Hips").?, across);
            model.animations = &.{};
        }
        bones.asMatrices(&given);
        return .{ .plain = plain, .given = given };
    }

    fn deinit(self: *Twins) void {
        self.plain.deinit();
        self.given.deinit();
    }

    const After = struct { apart: f32, moved: f32 };

    /// How far apart their bones are after `act` on the rest pose of each, in
    /// place and in how they are turned, and how far it moved one at most.
    fn after(self: *const Twins, act: *const fn (model: *const gltf.Model, pose: *Pose) anyerror!void) !After {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const memory = arena.allocator();
        var worlds: [2][]math.Mat = undefined;
        for ([_]*const gltf.Model{ &self.plain, &self.given }, &worlds) |model, *world| {
            var pose = try Pose.initRest(memory, model);
            try act(model, &pose);
            world.* = try limb_ik.worldOf(memory, model, &pose);
        }
        const rest = try Pose.initRest(memory, &self.plain);
        return .{ .apart = apartOf(worlds[0], worlds[1]), .moved = apartOf(worlds[0], try limb_ik.worldOf(memory, &self.plain, &rest)) };
    }
};

fn apartOf(one: []const math.Mat, other: []const math.Mat) f32 {
    var most: f32 = 0;
    for (one, other) |mine, theirs| {
        for (mine, theirs) |here, there| most = @max(most, math.length3(here - there)[0]);
    }
    return most;
}

fn turnedByHand(model: *const gltf.Model, pose: *Pose) !void {
    var turns: [4]bone_turns.Turned = undefined;
    for ([_][]const u8{ "Chest", "LeftForearm", "RightShin", "Head" }, &turns, 0..) |name, *turned, index| {
        const node = limb_ik.nodeNamed(model, name).?;
        const axis = limb_ik.normalized(math.vec3(1, 0.4 * @as(f32, @floatFromInt(index)), -0.3));
        turned.* = .{
            .node = node,
            .adds = @intCast(index % 2),
            .weight = if (index == 2) 0.6 else 1,
            .turn = rest_frame.turnIn(model, node, math.quatFromNormAxisAngle(axis, 0.7)),
            .move = rest_frame.moveIn(model, node, math.vec3(0, 0.02, 0.05)),
        };
    }
    bone_turns.apply(model, pose, &turns);
}

fn holdsOn(model: *const gltf.Model, pose: *Pose) !void {
    var solve = limb_ik.Solve{ .count = 2, .body = climb.node("Hips"), .offset = .{ 0.05, -0.12, 0.08, 0 } };
    solve.limbs[0] = .{ .end = climb.node("LeftHand"), .goal = .{ 0.45, 1.7, 0.35, 0 }, .normal = .{ 0, 0, -1, 0 }, .sole = .{ 0, -1, 0, 0 }, .weight = 1 };
    solve.limbs[0].fingers[0] = climb.node("LeftIndex1");
    solve.limbs[0].fingers[1] = climb.node("LeftThumb1");
    solve.limbs[0].curls[0] = 0.6;
    solve.limbs[0].curls[1] = 0.4;
    solve.limbs[1] = .{ .end = climb.node("RightFoot"), .goal = .{ -0.25, 0.35, 0.3, 0 }, .normal = .{ 0, 0.8, -0.6, 0 }, .weight = 0.8 };
    solve.look = .{ .count = 2, .target = .{ 1.5, 1.2, 1, 0 }, .weight = 1 };
    solve.look.bones[0..2].* = .{ climb.node("Neck"), climb.node("Head") };
    solve.look.limits[0..2].* = .{ 0.5, 0.9 };
    try limb_ik.apply(allocator, model, pose, &solve);
}

fn stretches(model: *const gltf.Model, pose: *Pose) !void {
    var solve = limb_ik.Solve{ .count = 1 };
    solve.limbs[0] = .{ .end = climb.node("LeftHand"), .bends = 5, .goal = .{ 0.7, 1.75, 0.3, 0 }, .normal = .{ -1, 0, 0, 0 }, .weight = 1, .limits = 1 };
    try limb_ik.apply(allocator, model, pose, &solve);
}

test "bones given as matrices are turned by hand and by limbs as the same bones given in parts" {
    const acts = [_]struct { []const u8, *const fn (model: *const gltf.Model, pose: *Pose) anyerror!void }{
        .{ "turned by hand", turnedByHand },
        .{ "a hand and a foot that hold on, a look", holdsOn },
        .{ "a long chain that stretches", stretches },
    };
    for ([_]?[3]f32{ null, mirrored.ways[0], mirrored.ways[2], mirrored.ways[3] }) |way| {
        var twins = try Twins.init(way);
        defer twins.deinit();
        for (acts) |act| {
            const after = try twins.after(act[1]);
            errdefer std.debug.print("\n{s}, mirrored {any}: {d:.5} apart, moved {d:.3}\n", .{ act[0], way, after.apart, after.moved });
            try expect(after.moved > 0.2);
            try expect(after.apart < 1e-4);
        }
    }
}

test "a pose nothing has touched is the file's matrices, bit for bit, however often it is copied and blended" {
    var twins = try Twins.init(mirrored.ways[0]);
    defer twins.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var pose = try Pose.initRest(memory, &twins.given);
    const other = try pose.clone(memory);
    pose.blendToward(&other, 0.3);
    const all = try memory.alloc(bool, twins.given.nodes.len);
    @memset(all, true);
    pose.blendOn(&other, 0.7, all);
    pose.addMovement(&other, &other, 0.5, all);
    var third = try Pose.initRest(memory, &twins.given);
    third.copyFrom(&pose);
    for (try third.locals(memory, &twins.given), twins.given.nodes) |local, *node| try std.testing.expectEqual(node.matrix, local);

    // One that was touched, and starts anew.
    try turnedByHand(&twins.given, &third);
    const chest = limb_ik.nodeNamed(&twins.given, "Chest").?;
    try expect(!std.meta.eql((try third.locals(memory, &twins.given))[chest], twins.given.nodes[chest].matrix));
    third.reset(&twins.given);
    for (try third.locals(memory, &twins.given), twins.given.nodes) |local, *node| try std.testing.expectEqual(node.matrix, local);
}

test "a pose with a bone that was turned blends into one where it is as the file has it" {
    var twins = try Twins.init(null);
    defer twins.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    for ([_]bool{ false, true }) |turned_first| {
        var worlds: [2][]math.Mat = undefined;
        for ([_]*const gltf.Model{ &twins.plain, &twins.given }, &worlds) |model, *world| {
            var one = try Pose.initRest(memory, model);
            var other = try Pose.initRest(memory, model);
            try turnedByHand(model, if (turned_first) &one else &other);
            one.blendToward(&other, 0.4);
            world.* = try limb_ik.worldOf(memory, model, &one);
        }
        try expect(apartOf(worlds[0], worlds[1]) < 1e-4);
    }
}

test "a kept pose and a borrowed clip play on bones given as matrices" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    var theirs = try gltf.parse(allocator, hero, null, null);
    defer theirs.deinit();
    const wave = [_]pose_file.Bone{
        .{ .name = "LeftUpperArm", .turn = .{ 0, 20, 70 } },
        .{ .name = "Chest", .turn = .{ 15, 0, 0 }, .move = .{ 0, 0.05, 0.1 } },
    };
    for ([_]?[3]f32{ null, mirrored.ways[1] }) |way| {
        var twins = try Twins.init(way);
        defer twins.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const memory = arena.allocator();
        const file = pose_file.File{ .arena = arena, .poses = &.{.{ .name = "Wave", .bones = &wave }} };
        for ([_]*gltf.Model{ &twins.plain, &twins.given }) |model| {
            try pose_file.addTo(model, &file);
            try clip_file.borrow(allocator, model, &theirs, &.{ .file = "assets/hero.glb" }, null);
        }
        try expect(twins.plain.animations.len > 2);
        try std.testing.expectEqual(twins.plain.animations.len, twins.given.animations.len);
        for (twins.plain.animations, twins.given.animations) |*plain_clip, *given_clip| {
            errdefer std.debug.print("\n{s}, mirrored {any}\n", .{ plain_clip.name, way });
            var worlds: [2][]math.Mat = undefined;
            for ([_]*const gltf.Model{ &twins.plain, &twins.given }, [_]*const gltf.Animation{ plain_clip, given_clip }, &worlds) |model, clip, *world| {
                var pose = try Pose.initRest(memory, model);
                pose.sample(clip, clip.duration * 0.4);
                world.* = try limb_ik.worldOf(memory, model, &pose);
            }
            const rest = try Pose.initRest(memory, &twins.plain);
            try expect(apartOf(worlds[0], try limb_ik.worldOf(memory, &twins.plain, &rest)) > 0.05);
            try expect(apartOf(worlds[0], worlds[1]) < 1e-4);
        }
    }
}

test "a pose of bones given as matrices is said in the same words" {
    var twins = try Twins.init(mirrored.ways[0]);
    defer twins.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var said: [2][]const pose_file.Bone = undefined;
    for ([_]*const gltf.Model{ &twins.plain, &twins.given }, &said) |model, *list| {
        var pose = try Pose.initRest(memory, model);
        try std.testing.expectEqual(@as(usize, 0), (try pose_file.bonesOf(memory, model, &pose)).len);
        try turnedByHand(model, &pose);
        list.* = try pose_file.bonesOf(memory, model, &pose);
    }
    try std.testing.expectEqual(@as(usize, 4), said[0].len);
    try std.testing.expectEqual(said[0].len, said[1].len);
    for (said[0], said[1]) |one, other| {
        try std.testing.expectEqualStrings(one.name, other.name);
        for (one.turn.?, other.turn.?) |mine, theirs| try std.testing.expectApproxEqAbs(mine, theirs, 0.02);
        for (one.move.?, other.move.?) |mine, theirs| try std.testing.expectApproxEqAbs(mine, theirs, 1e-4);
    }
}

test "a bone whose matrix shears stays as its file has it" {
    var twins = try Twins.init(null);
    defer twins.deinit();
    const chest = limb_ik.nodeNamed(&twins.given, "Chest").?;
    twins.given.nodes[chest].matrix[1] += twins.given.nodes[chest].matrix[0] * math.splat3(0.3);
    const wave = [_]pose_file.Bone{ .{ .name = "Chest", .turn = .{ 15, 0, 0 } }, .{ .name = "Head", .turn = .{ 0, 40, 0 } } };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    try pose_file.addTo(&twins.given, &.{ .arena = arena, .poses = &.{.{ .name = "Turned", .bones = &wave }} });
    var pose = try Pose.initRest(memory, &twins.given);
    try turnedByHand(&twins.given, &pose);
    pose.sample(&twins.given.animations[0], 0);
    const locals = try pose.locals(memory, &twins.given);
    try std.testing.expectEqual(twins.given.nodes[chest].matrix, locals[chest]);
    const head = limb_ik.nodeNamed(&twins.given, "Head").?;
    try expect(!std.meta.eql(twins.given.nodes[head].matrix, locals[head]));
}
