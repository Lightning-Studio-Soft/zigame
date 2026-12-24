//! The bodies characters fall with, by model (`body_cache.zig`): what is
//! worked out ahead of the simulation, the file beside a model, a file that
//! will not read, and what a changed file forgets.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const library_mod = @import("../animation/library.zig");
const body_cache = @import("body_cache.zig");
const body_plan = @import("body_plan.zig");
const fixture = @import("ragdoll_fixture.zig");
const skeleton_body = @import("skeleton_body.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Region = body_cache.Region;
const Stage = fixture.Stage;

fn partOf(stage: *Stage, entry: *const body_cache.Entry, bone: []const u8) !u8 {
    const model = &stage.library.get(meshOf(stage)).?.model;
    return entry.plan.partNamed(model, bone) orelse error.NoSuchPart;
}

fn meshOf(stage: *Stage) []const u8 {
    return @import("../animation/body_sample.zig").meshOf(&stage.world, stage.model).?;
}

test "a part is called what a script would call the place it hit" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const entry = stage.library.body(meshOf(stage), "").?;
    try expect(entry.fitted);
    const named = [_]struct { []const u8, Region }{
        .{ "Hips", .hips },            .{ "Chest", .chest },         .{ "Neck", .head },
        .{ "LeftForearm", .left_arm }, .{ "RightHand", .right_arm }, .{ "LeftShin", .left_leg },
        .{ "RightFoot", .right_leg },
    };
    for (named) |pair| try expectEqual(pair[1], entry.regions[try partOf(stage, entry, pair[0])]);
    try expectEqual(Region.head, entry.regions[entry.crown]);
    // A person's belly is its front.
    try expect(math.dot3(entry.belly, entry.front)[0] > 0.99);

    const fox = try Stage.init(.fox);
    defer fox.deinit();
    const animal = fox.library.body(meshOf(fox), "").?;
    try expect(animal.belly[1] < -0.99);
    var tails: usize = 0;
    for (animal.regions[0..animal.plan.count]) |region| tails += @intFromBool(region == .tail);
    try expect(tails >= 2);
}

test "a push on an arm swings that arm, one on the chest everything over the hips" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const entry = stage.library.body(meshOf(stage), "").?;
    const hand = try partOf(stage, entry, "LeftHand");
    const upper = try partOf(stage, entry, "LeftUpperArm");
    const chest = try partOf(stage, entry, "Chest");
    const head = try partOf(stage, entry, "Neck");
    const thigh = try partOf(stage, entry, "LeftThigh");
    try expect(entry.swings[hand].isSet(upper) and entry.swings[hand].isSet(hand));
    try expect(!entry.swings[hand].isSet(chest) and !entry.swings[hand].isSet(head));
    try expect(entry.swings[chest].isSet(head) and entry.swings[chest].isSet(hand) and !entry.swings[chest].isSet(0) and !entry.swings[chest].isSet(thigh));
    // On the hips themselves: the trunk above them.
    try expect(entry.swings[0].isSet(chest) and !entry.swings[0].isSet(thigh));
    // What carries the body: the trunk and the thighs, never a hand.
    const carrying = entry.carrying[0..entry.carrying_count];
    try expectEqual(@as(usize, body_cache.most_carrying), carrying.len);
    try expect(std.mem.indexOfScalar(u8, carrying, thigh) != null);
    try expect(std.mem.indexOfScalar(u8, carrying, hand) == null);
}

test "what reaches the ground is a person's legs and all four of an animal's, each whole" {
    for ([_]struct { who: fixture.Who, on: []const []const u8, off: []const []const u8 }{
        .{ .who = .climber, .on = &.{ "LeftThigh", "RightShin", "RightFoot" }, .off = &.{ "Hips", "Chest", "LeftUpperArm", "RightHand", "Neck" } },
        .{ .who = .fox, .on = &.{ "b_LeftLeg01_015", "b_RightFoot01_021", "b_RightUpperArm_06", "b_LeftHand_011" }, .off = &.{ "b_Hip_01", "b_Spine02_03", "b_Head_05" } },
        .{ .who = .swarmling, .on = &.{ "thigh1.L", "shin1.R", "shin2.L", "thigh3.R", "shin3.L" }, .off = &.{ "body", "head", "abdomen" } },
    }) |case| {
        const stage = try Stage.init(case.who);
        defer stage.deinit();
        const entry = stage.library.body(meshOf(stage), "").?;
        for (case.on) |name| {
            errdefer std.debug.print("\n[{s}]\n", .{name});
            try expect(entry.walks.isSet(try partOf(stage, entry, name)));
        }
        for (case.off) |name| {
            errdefer std.debug.print("\n[{s}]\n", .{name});
            try expect(!entry.walks.isSet(try partOf(stage, entry, name)));
        }
    }
}

test "the file beside the model is the body, a broken one is replaced by a fitted one, and a change is read again" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const mesh = meshOf(stage);
    try stage.write("assets/climber.glb.body.json",
        \\{ "parts": [
        \\  { "bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.3, "depth": 0.2, "mass": 40 },
        \\  { "bone": "Neck", "shape": "sphere", "from": [0, 1.65, 0], "to": [0, 1.65, 0], "radius": 0.12, "mass": 5 }
        \\] }
    );
    const written = stage.library.body(mesh, "").?;
    try expect(!written.fitted);
    try expectEqual(@as(u8, 2), written.plan.count);
    try expectEqual(@as(f32, 45), written.mass);

    const revision = stage.library.bodies_revision;
    try stage.write("assets/climber.glb.body.json", "{ \"parts\": \"none\" }");
    // Not told of the change: the one it has.
    try expectEqual(@as(u8, 2), stage.library.body(mesh, "").?.plan.count);
    stage.library.invalidate("assets/climber.glb.body.json");
    try expect(stage.library.bodies_revision != revision);
    const fitted = stage.library.body(mesh, "").?;
    try expect(fitted.fitted and fitted.plan.count > 10);

    // Out of the project, or not there: fitted, too.
    try expect(stage.library.body(mesh, "../elsewhere.body.json").?.fitted);
    try expect(stage.library.body(mesh, "assets/none.body.json").?.fitted);
}

test "a model with no skeleton has no body, and is asked once" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const cliff = try @import("../animation/climb_fixture.zig").cliffGlb(allocator);
    defer allocator.free(cliff);
    try stage.write("assets/cliff.glb", cliff);
    try expect(stage.library.body("assets/cliff.glb", "") == null);
    try expectEqual(@as(usize, 1), stage.library.bodies.failed.count());
    try expect(stage.library.body("assets/cliff.glb", "") == null);
    try expectEqual(@as(usize, 1), stage.library.bodies.failed.count());
}

test "how low a part reaches, standing and turned" {
    const part = body_plan.Placed{
        .row = 0,
        .bone = 0,
        .origin = math.vec3_zero,
        .shape = .capsule,
        .middle = math.vec3(0, -0.5, 0),
        .turn = math.qidentity,
        .half = .{ 0.1, 0.4, 0.1 },
        .radius = 0.1,
        .mass = 1,
    };
    try std.testing.expectApproxEqAbs(@as(f32, 1), body_cache.lowestOf(&part, .{ .at = math.vec3(0, 2, 0) }, 1), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), body_cache.lowestOf(&part, .{ .at = math.vec3(0, 2, 0) }, 2), 1e-6);
    const level = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), std.math.pi / 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.9), body_cache.lowestOf(&part, .{ .at = math.vec3(0, 2, 0), .turn = level }, 1), 1e-5);
}
