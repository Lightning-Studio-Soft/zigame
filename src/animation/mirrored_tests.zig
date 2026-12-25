//! Bones that a file mirrors: whatever turns bones does to them what it does to
//! the same bones unmirrored.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const climb = @import("climb_fixture.zig");
const figures = @import("figure_fixture.zig");
const fixture = @import("mirrored_fixture.zig");
const foot_ik = @import("foot_ik.zig");
const limb_ik = @import("limb_ik.zig");
const look_at = @import("look_at.zig");
const rest_frame = @import("rest_frame.zig");
const retarget = @import("retarget.zig");
const Pose = @import("pose.zig").Pose;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The climber, and its twin whose bones from `top` down are mirrored.
const Twins = struct {
    plain: gltf.Model,
    mirrored: gltf.Model,
    top: u32,
    way: [3]f32,

    fn init(top: []const u8, way: [3]f32) !Twins {
        var plain = try climb.climberModel(allocator);
        errdefer plain.deinit();
        var mirrored = try climb.climberModel(allocator);
        errdefer mirrored.deinit();
        const node = limb_ik.nodeNamed(&mirrored, top).?;
        try fixture.mirrorFrom(&mirrored, node, way);
        return .{ .plain = plain, .mirrored = mirrored, .top = node, .way = way };
    }

    fn deinit(self: *Twins) void {
        self.plain.deinit();
        self.mirrored.deinit();
    }

    /// How far apart they are after `act` on a moment of the first clip of each.
    fn after(self: *const Twins, act: *const fn (model: *const gltf.Model, pose: *Pose) anyerror!void) !f32 {
        var worlds: [2][]math.Mat = undefined;
        for ([_]*const gltf.Model{ &self.plain, &self.mirrored }, &worlds, 0..) |model, *world, done| {
            errdefer for (worlds[0..done]) |made| allocator.free(made);
            var pose = try Pose.initRest(allocator, model);
            defer pose.deinit(allocator);
            if (model.animations.len > 0) pose.sample(&model.animations[0], 0.4);
            try act(model, &pose);
            world.* = try limb_ik.worldOf(allocator, model, &pose);
        }
        defer for (worlds) |world| allocator.free(world);
        return fixture.apart(&self.plain, worlds[0], worlds[1], self.top, self.way);
    }
};

const tops = [_][]const u8{ "Hips", "Chest", "LeftUpperArm", "LeftForearm", "RightThigh", "Head" };

fn nothing(_: *const gltf.Model, _: *Pose) !void {}

fn holdsOn(model: *const gltf.Model, pose: *Pose) !void {
    var solve = limb_ik.Solve{ .count = 2, .body = climb.node("Hips"), .offset = .{ 0.05, -0.12, 0.08, 0 } };
    solve.limbs[0] = .{ .end = climb.node("LeftHand"), .goal = .{ 0.45, 1.7, 0.35, 0 }, .normal = .{ 0, 0, -1, 0 }, .sole = .{ 0, -1, 0, 0 }, .pad = .{ climb.left_palm[0], climb.left_palm[1], climb.left_palm[2], 0 }, .pole = .{ 0.4, -1, 0.1, 0 }, .weight = 1 };
    solve.limbs[0].fingers[0] = climb.node("LeftIndex1");
    solve.limbs[0].fingers[1] = climb.node("LeftThumb1");
    solve.limbs[0].curls[0] = 0.6;
    solve.limbs[0].curls[1] = 0.4;
    solve.limbs[1] = .{ .end = climb.node("RightFoot"), .goal = .{ -0.25, 0.35, 0.3, 0 }, .normal = .{ 0, 0.8, -0.6, 0 }, .pad = .{ climb.sole[0], climb.sole[1], climb.sole[2], 0 }, .weight = 0.8 };
    solve.look = .{ .count = 2, .target = .{ 1.5, 1.2, 1, 0 }, .weight = 1 };
    solve.look.bones[0..2].* = .{ climb.node("Neck"), climb.node("Head") };
    solve.look.limits[0..2].* = .{ 0.5, 0.9 };
    try limb_ik.apply(allocator, model, pose, &solve);
}

fn stretches(model: *const gltf.Model, pose: *Pose) !void {
    var solve = limb_ik.Solve{ .count = 1 };
    solve.limbs[0] = .{ .end = climb.node("LeftHand"), .bends = 5, .goal = .{ 0.7, 1.75, 0.3, 0 }, .normal = .{ -1, 0, 0, 0 }, .weight = 1 };
    try limb_ik.apply(allocator, model, pose, &solve);
}

fn bendsLong(model: *const gltf.Model, pose: *Pose) !void {
    var solve = limb_ik.Solve{ .count = 1 };
    solve.limbs[0] = .{ .end = climb.node("LeftHand"), .bends = 5, .goal = .{ 0.7, 1.75, 0.3, 0 }, .normal = .{ -1, 0, 0, 0 }, .weight = 0.9, .limits = 1 };
    try limb_ik.apply(allocator, model, pose, &solve);
}

fn turnedByHand(model: *const gltf.Model, pose: *Pose) !void {
    for ([_][]const u8{ "Chest", "LeftForearm", "RightShin", "Head" }, 0..) |name, index| {
        const node = limb_ik.nodeNamed(model, name).?;
        const turn = math.quatFromNormAxisAngle(limb_ik.normalized(math.vec3(1, 0.4 * @as(f32, @floatFromInt(index)), -0.3)), 0.5);
        pose.rotations[node] = math.qmul(pose.rotations[node], rest_frame.turnIn(model, node, turn));
    }
}

/// Its right foot goes somewhere its leg reaches.
fn footTargets(model: *const gltf.Model) foot_ik.Targets {
    var targets = foot_ik.Targets{ .weight = 1 };
    targets.active[0] = true;
    targets.positions[0] = math.vec3(-0.1, 0.3, 0.15);
    targets.chains[0] = foot_ik.chainFor(model, "RightFoot").?;
    return targets;
}

fn plantsAFoot(model: *const gltf.Model, pose: *Pose) !void {
    const targets = footTargets(model);
    try foot_ik.apply(allocator, model, pose, &targets, math.vec3(0, 0, 1));
}

test "a mirrored bone is turned as the same bone unmirrored" {
    const acts = [_]struct { []const u8, *const fn (model: *const gltf.Model, pose: *Pose) anyerror!void }{
        .{ "plays its clip", nothing },
        .{ "holds on, steps and looks", holdsOn },
        .{ "stretches with its trunk", stretches },
        .{ "bends a long chain", bendsLong },
        .{ "is turned by hand", turnedByHand },
        .{ "plants a foot", plantsAFoot },
    };
    var worst: f32 = 0;
    for (acts) |act| {
        var most: f32 = 0;
        var which: []const u8 = "";
        var across: [3]f32 = .{ 1, 1, 1 };
        for (tops) |top| for (fixture.ways) |way| {
            var twins = try Twins.init(top, way);
            defer twins.deinit();
            const off = try twins.after(act[1]);
            if (off > most) {
                most = off;
                which = top;
                across = way;
            }
        };
        std.debug.print("[mirrored bones] {s}: {d:.5} apart at most ({s}, {any})\n", .{ act[0], most, which, across });
        worst = @max(worst, most);
    }
    try expect(worst < 2e-3);
}

test "a game of 1.0.0 goes on planting a mirrored leg as it did, and any other leg is planted alike both ways" {
    var astray: f32 = 0;
    for (tops) |top| for (fixture.ways) |way| {
        var twins = try Twins.init(top, way);
        defer twins.deinit();
        var foot: [2]math.Vec = undefined;
        for ([_]*const gltf.Model{ &twins.plain, &twins.mirrored }, &foot) |model, *at| {
            var poses: [2]Pose = undefined;
            for (&poses, [_]bool{ true, false }) |*pose, every| {
                pose.* = try Pose.initRest(allocator, model);
                errdefer pose.deinit(allocator);
                var targets = footTargets(model);
                targets.every_leg = every;
                try foot_ik.apply(allocator, model, pose, &targets, math.vec3(0, 0, 1));
            }
            defer for (&poses) |*pose| pose.deinit(allocator);
            if (model == &twins.plain) for (poses[0].rotations, poses[1].rotations) |new, old| {
                try std.testing.expectEqual(@as([4]f32, new), @as([4]f32, old));
            };
            const world = try limb_ik.worldOf(allocator, model, &poses[1]);
            defer allocator.free(world);
            at.* = world[footTargets(model).chains[0].foot][3];
        }
        astray = @max(astray, math.length3(foot[0] - foot[1])[0]);
    };
    // What 1.0.0 made of a mirrored one: the foot is somewhere else.
    try expect(astray > 0.05);
}

test "a pose of a clip is said in the same words for a mirrored bone" {
    var turned: f32 = 0;
    for (tops) |top| for (fixture.ways) |way| {
        var twins = try Twins.init(top, way);
        defer twins.deinit();
        var said: [2]rest_frame.Standing = undefined;
        for ([_]*const gltf.Model{ &twins.plain, &twins.mirrored }, &said) |model, *standing| {
            var pose = try Pose.initRest(allocator, model);
            defer pose.deinit(allocator);
            for (model.animations) |*clip| pose.sample(clip, 0.4);
            standing.* = rest_frame.standing(model, &pose, limb_ik.nodeNamed(model, "LeftForearm").?);
        }
        for (said[0].turn, said[1].turn) |one, other| {
            turned = @max(turned, @abs(one));
            try std.testing.expectApproxEqAbs(one, other, 0.05);
        }
        for (said[0].move, said[1].move) |one, other| try std.testing.expectApproxEqAbs(one, other, 1e-4);
    };
    try expect(turned > 5);
}

test "a clip borrowed for mirrored bones moves them as it moves the same bones unmirrored" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    var theirs = try gltf.parse(allocator, hero, null, null);
    defer theirs.deinit();
    var most: f32 = 0;
    for (tops) |top| for (fixture.ways) |way| {
        var twins = try Twins.init(top, way);
        defer twins.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const memory = arena.allocator();
        var worlds: [2][]math.Mat = undefined;
        for ([_]*const gltf.Model{ &twins.plain, &twins.mirrored }, &worlds) |model, *world| {
            const loan = try retarget.Retarget.init(memory, model, &theirs, .{});
            const lent = try loan.clip(memory, memory, &theirs.animations[theirs.animations.len - 1], "Lent", null);
            var pose = try Pose.initRest(memory, model);
            pose.sample(&lent, lent.duration * 0.4);
            world.* = try limb_ik.worldOf(memory, model, &pose);
        }
        most = @max(most, fixture.apart(&twins.plain, worlds[0], worlds[1], twins.top, way));
    };
    std.debug.print("[mirrored bones] a borrowed clip: {d:.5} apart at most\n", .{most});
    try expect(most < 2e-3);
}
