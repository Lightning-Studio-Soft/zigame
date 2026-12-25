//! What the figures built in code are (`figure_fixture.zig`): the tests that
//! stand on them count on these limbs, on feet that stand still, and on nothing
//! under the ground.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const figures = @import("figure_fixture.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");
const rig_mod = @import("rig.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Makes = *const fn (std.mem.Allocator) anyerror![]u8;

fn modelOf(makes: Makes) !gltf.Model {
    const bytes = try makes(allocator);
    defer allocator.free(bytes);
    return gltf.parse(allocator, bytes, null, null);
}

fn expectRig(makes: Makes, legs: usize, arms: usize, tails: usize) !void {
    var model = try modelOf(makes);
    defer model.deinit();
    var rig = try rig_mod.of(allocator, &model, math.identity());
    defer rig.deinit();
    try expectEqual(legs, rig.count(.leg));
    try expectEqual(arms, rig.count(.arm));
    try expectEqual(tails, rig.count(.tail));
    try expect(rig.head() != null);
    try expect(rig.front[2] > 0.99 and rig.left[0] > 0.99);
    for (rig.limbs) |*limb| if (limb.kind == .tail) try expectEqual(@as(usize, figures.tail_bones), limb.bones.len);
}

test "figures: each has the limbs it was built with" {
    try expectRig(figures.heroGlb, 2, 2, 0);
    try expectRig(figures.stockyGlb, 2, 2, 0);
    try expectRig(figures.striderGlb, 2, 2, 1);
}

fn clipNamed(model: *const gltf.Model, name: []const u8) !*const gltf.Animation {
    for (model.animations) |*clip| if (std.mem.eql(u8, clip.name, name)) return clip;
    return error.NoSuchClip;
}

/// Where the joints of `model` are at `time` of `clip`.
fn placesAt(scratch: std.mem.Allocator, model: *const gltf.Model, clip: *const gltf.Animation, time: f32) ![]math.Vec {
    var pose = try pose_mod.Pose.initRest(scratch, model);
    pose.sample(clip, time);
    const matrices = try limb_ik.worldOf(scratch, model, &pose);
    const places = try scratch.alloc(math.Vec, matrices.len);
    for (matrices, places) |matrix, *place| place.* = limb_ik.positionOf(matrix);
    return places;
}

test "figures: a walking foot stands still on ground that goes by, and no clip goes under it" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var model = try modelOf(figures.heroGlb);
    defer model.deinit();
    const build = &figures.hero_build;
    const leg = build.thigh + build.shin;
    const pace = figures.walk_stride * leg * 2 / figures.walk_seconds;
    const foot = limb_ik.nodeNamed(&model, "LeftFoot").?;
    const walk = try clipNamed(&model, "Walk");
    var slid: f32 = 0;
    const first = (try placesAt(scratch, &model, walk, 0))[foot];
    for (1..15) |picture| {
        const time = @as(f32, @floatFromInt(picture)) / figures.rate;
        const at = (try placesAt(scratch, &model, walk, time))[foot];
        slid = @max(slid, math.length3(at + math.vec3(0, 0, pace * time) - first)[0]);
    }
    var lowest: f32 = 1;
    for (model.animations) |*clip| {
        var time: f32 = 0;
        while (time <= clip.duration) : (time += 1.0 / 60.0) {
            for (try placesAt(scratch, &model, clip, time), model.nodes) |place, *node| {
                if (std.mem.eql(u8, node.name, "Skin")) continue;
                if (place[1] < lowest) lowest = place[1];
                if (place[1] < 0.015) std.debug.print("\n{s} {d:.2}: {s} at {d:.3}", .{ clip.name, time, node.name, place[1] });
            }
        }
    }
    std.debug.print("\n[figures] a standing foot slides {d:.4} m, the lowest joint is at {d:.3}\n", .{ slid, lowest });
    try expect(slid < 0.002);
    try expect(lowest > 0.015);
}
