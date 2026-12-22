//! **The climb on voxel rock** (docs/RENDERING.md → "Limb IK"): the route of the
//! limb IK gate on a `TerrainVolume` of 6.6 cm cells (`climb_voxel_fixture.zig`),
//! uneven all over, while a camera swings around the climber and the levels of
//! the rock change with it. The same limits as on the mesh: every planted contact
//! within a centimetre of the ground that is solid, every tick; drift and the
//! angle of palms and soles held; no arm or leg in the rock; over the ledge's lip
//! and up to stand on it; the same bytes twice.
const std = @import("std");
const climb = @import("../animation/climb_fixture.zig");
const route = @import("../animation/climb_route.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const fixture = @import("climb_voxel_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "climb_voxel: the climber climbs voxel rock and over its ledge, every contact on the ground that is solid, the same bytes twice" {
    var first: fixture.Run = undefined;
    try first.init(allocator);
    defer first.deinit();
    try first.play();

    var line: [4000]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try first.tally.print(&writer);
    try writer.writeAll("\n");
    try first.tally.printWorst(&writer);
    try first.clearance.print(&writer);
    try first.clearance.mantle.print(&writer);
    std.debug.print("climb (voxel rock, {d} frames, {d} late, its ground changed {d} times): {s}\n", .{ first.frames, first.driver.late, first.changes, writer.buffered() });

    try expect(first.driver.done());
    try expectEqual(@as(u32, 0), first.driver.late);
    try expectEqual(@as(usize, 0), first.session.script_errors.items.len);
    // The rock did change around it.
    try expect(first.changes > 20);
    try expect(first.tally.samples > 2 * first.frames);
    try expectEqual(@as(u32, 0), first.tally.no_surface);
    try expect(first.tally.surface_max < 0.01);
    try expect(first.tally.drift_max < 0.001);
    try expect(first.tally.hand_palm_max < 5);
    try expect(first.tally.foot_sole_max < 5);
    try expect(first.tally.fingers_touching_max >= 3);
    try expect(first.clearance.worst() < route.Clearance.limit);
    try expect(first.clearance.mantle.below > 0);
    try expect(first.clearance.mantle.below_most < route.Mantle.lip_reach);
    try expect(first.clearance.mantle.onto > 0);
    // It stands on the ledge, on ground that is nowhere level.
    for (first.ik().list()[2..4]) |*foot| {
        try expect(foot.planted);
        try std.testing.expectApproxEqAbs(climb.height, foot.goal[1], 0.04);
        try expect(foot.goal[2] > fixture.lipZ(foot.goal[0]).?);
    }

    // Same input, same bytes: the limbs' state, the solve and the digest.
    var second: fixture.Run = undefined;
    try second.init(allocator);
    defer second.deinit();
    second.measured = false;
    try second.play();
    try expectEqual(first.frames, second.frames);
    const first_solve = first.session.world.getComponent(first.climber, limb_ik.Solve).?;
    const second_solve = second.session.world.getComponent(second.climber, limb_ik.Solve).?;
    try expect(first_solve.eql(second_solve));
    try expectEqual(first.session.stateDigest(), second.session.stateDigest());
}
