//! **The hillside, walked, climbed and dug** (docs/PROCGEN.md → "A volume set into a
//! height map"): from the grass into the cave, through the dark and out of its other
//! mouth, with the ground under one's feet on every tick; up the rock face beside
//! it; and down through its floor where somebody dug.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const hillside = @import("hillside_fixture.zig");
const rock_face = @import("climb_voxel_fixture.zig");
const procgen_ops = @import("procgen_ops.zig");
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const Scene = hillside.Scene;

/// Where a ray from `from`, `along` metres up or down, meets something that isn't a
/// character or `but`.
fn meets(scene: *Scene, from: [3]f32, along: f32, but: []const api.Entity) ?f32 {
    const hit = scene.session.physics.?.raycastFiltered(math.vec3(from[0], from[1], from[2]), math.vec3(0, std.math.sign(along), 0), @abs(along), .{ .include_characters = false, .ignore = but }) orelse return null;
    return hit.point[1];
}

/// What a script is told the ground's height is at a place.
fn told(scene: *Scene, x: f32, z: f32) !f32 {
    var source: [96]u8 = undefined;
    var result = try scene.session.ops().runLua(allocator, .{ .source = try std.fmt.bufPrint(&source, "return zigame.terrain.height({d}, {d})", .{ x, z }) });
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.err);
    return std.fmt.parseFloat(f32, result.value_json);
}

/// What a walk was like.
const Walk = struct {
    ticks: u32 = 0,
    /// Ticks with no ground under the walker, and with a roof over it.
    in_the_air: u32 = 0,
    under_a_roof: u32 = 0,
    /// The most its feet were over or under the ground a ray finds, and the most
    /// they rose or fell in a tick.
    off_the_ground: f32 = 0,
    stride: f32 = 0,

    fn look(self: *Walk, scene: *Scene, before: [3]f32) !void {
        const here = scene.at(scene.walker);
        self.ticks += 1;
        const floor = meets(scene, here, -3, &.{}) orelse return error.NothingUnderfoot;
        if (!(scene.session.physics.?.isGrounded(scene.walker) orelse return error.NoWalker)) self.in_the_air += 1;
        self.off_the_ground = @max(self.off_the_ground, @abs(here[1] - hillside.walker_middle - floor));
        self.stride = @max(self.stride, @abs(here[1] - before[1]));
        if (meets(scene, here, 80, &.{}) != null) self.under_a_roof += 1;
    }

    fn print(self: *const Walk, scene: *Scene) void {
        std.debug.print("\n[hillside] {d} ticks, {d} in the air, {d} under a roof, feet at most {d:.3} m off the ground, {d:.3} m up or down in a tick; at {any}, {d:.2} along\n", .{ self.ticks, self.in_the_air, self.under_a_roof, self.off_the_ground, self.stride, scene.at(scene.walker), scene.along });
    }
};

test "hillside: walked in from the grass, through the dark and out of the other mouth" {
    var scene = try Scene.init(allocator, .{ .detail = 5, .lod_distance = 1 });
    defer scene.deinit();
    try scene.session.ops().setPlayState(.playing);
    try scene.session.ops().step(20);
    var walk = Walk{};
    defer walk.print(&scene);
    var going = true;
    var next: f32 = 1;
    while (going and walk.ticks < 3600) {
        const before = scene.at(scene.walker);
        going = try scene.step(5);
        try walk.look(&scene, before);
        if (scene.along < next) continue;
        next += 1;
        // What a script is told: the ground one stands on where the sky is over it,
        // and the hill's own where it isn't.
        const here = scene.at(scene.walker);
        const height = try told(&scene, here[0], here[2]);
        errdefer std.debug.print("at {any} a script was told {d}\n", .{ here, height });
        const roofed = meets(&scene, here, 80, &.{}) != null;
        try expectApproxEqAbs(if (roofed) meets(&scene, .{ here[0], 90, here[2] }, -120, &.{}).? else here[1] - hillside.walker_middle, height, 0.12);
    }
    try expect(!going);
    const end = hillside.way[hillside.way.len - 1].at;
    const here = scene.at(scene.walker);
    try expect(@abs(here[0] - end[0]) < 0.5 and @abs(here[2] - end[2]) < 0.5);
    // A hop of a centimetre over a crest, at a run.
    try expect(walk.in_the_air < 5);
    try expect(walk.under_a_roof * 2 > walk.ticks);
    try expect(walk.off_the_ground < 0.06);
    try expect(walk.stride < 0.06);
}

/// Dig a ball out of the cave's volume.
fn dig(scene: *Scene, at: [3]f32, radius: f32) !u32 {
    return (try procgen_ops.edit(scene.session, .{ .entity = scene.cave, .op = .dig, .center = at, .radius = radius })).chunks;
}

test "hillside: what is dug in the passage, at its mouth and in the grass before it is a pit to fall into" {
    var scene = try Scene.init(allocator, .{ .detail = 5 });
    defer scene.deinit();
    const session = scene.session;
    // In the hall, where the way leaves it, on the line where the hill's own ground
    // ends at the mouth, and on the grass.
    const places = [_][3]f32{ .{ -8, -1, 30 }, .{ -1.5, -0.4, 40 }, .{ -16, 0, 1.2 }, .{ -16.6, 0, -8 } };
    var balls: [places.len]api.Entity = undefined;
    for (places, &balls) |place, *ball| {
        var text: [200]u8 = undefined;
        ball.* = try session.ops().spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text,
            \\{{"Transform":{{"position":[{d},{d},{d}]}},"RigidBody":{{}},"Collider":{{"shape":"sphere","radius":0.3}}}}
        , .{ place[0], place[1] + 0.6, place[2] }) });
    }
    try session.ops().setPlayState(.playing);
    try session.ops().step(180);
    for (places, balls, 0..) |place, ball, index| {
        errdefer std.debug.print("ball {d}\n", .{index});
        const before = scene.at(ball);
        try expect(@abs(before[1] - place[1] - 0.3) < 0.35);
        try expect(try dig(&scene, .{ before[0], before[1] - 0.6, before[2] }, 2.2) > 0);
        try session.ops().step(90);
        const after = scene.at(ball);
        errdefer std.debug.print("before {any}, after {any}, under it {any}\n", .{ before, after, meets(&scene, after, -9, &.{ball}) });
        try expect(before[1] - after[1] > 1.5);
        const floor = meets(&scene, after, -3, &.{ball}) orelse return error.TestUnexpectedResult;
        // It lies in a bowl.
        try expectApproxEqAbs(floor, after[1] - 0.3, 0.12);
        // The walker's way of asking: the same ground.
        if (index != 1 and index != 0) try expectApproxEqAbs(floor, try told(&scene, after[0], after[2]), 0.12);
    }
}

fn writeHillside(to: std.mem.Allocator, project: *const ops_mod.Project) anyerror!void {
    return hillside.write(to, project, .{});
}

fn spawnHillside(to: std.mem.Allocator, session: *ops_mod.Session) anyerror!api.Entity {
    _ = try hillside.spawnLand(to, session, .{});
    return hillside.spawnCave(to, session, .{});
}

/// Hanging from the rock, the ground left behind: the ledge is climbed in
/// `climb_voxel_gate_tests.zig`, on the same rock.
const up_the_face = 15;

test "hillside: the rock face beside the mouth is climbed" {
    var run: rock_face.Run = undefined;
    try run.initAt(allocator, .{ .write = writeHillside, .spawn = spawnHillside, .at = hillside.cave_at });
    defer run.deinit();
    run.measured = false;
    try run.playTo(up_the_face);
    var line: [4000]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try run.tally.print(&writer);
    std.debug.print("[hillside] climb ({d} frames, {d} late, its ground changed {d} times): {s}\n", .{ run.frames, run.driver.late, run.changes, writer.buffered() });
    try expectEqual(@as(usize, up_the_face), run.driver.move);
    try expect(run.changes > 50);
    try expectEqual(@as(u32, 0), run.driver.late);
    try expectEqual(@as(u32, 0), run.tally.no_surface);
    try expect(run.tally.surface_max < 0.01);
    try expect(run.tally.drift_max < 0.001);
    try expect(run.tally.hand_palm_max < 5);
    try expect(run.tally.foot_sole_max < 5);
}
