//! **The limb IK gate, core**: the climber of `climb_fixture.zig` climbs the
//! mesh cliff by `climb_route.zig`'s route, against a raycaster over the
//! cliff's own triangles, up its uneven holds, over the ledge and onto its
//! top. Every tick, every planted contact is within a centimetre of its
//! surface; its drift and its palm's angle are measured and held. The same
//! route through a Session and Jolt's mesh collider is
//! `ops/climb_gate_tests.zig`; drawn, `gpu/climb_render_tests.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const climb = @import("climb_fixture.zig");
const route = @import("climb_route.zig");

const testing = std.testing;

test "limb IK gate: the climber climbs the mesh cliff's uneven holds, gets over the ledge and stands on top, every contact on its surface" {
    var run: route.Climb = undefined;
    try run.init(testing.allocator);
    defer run.deinit();
    run.play();

    var line: [1600]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try run.tally.print(&writer);
    try writer.writeAll("\n");
    try run.tally.printWorst(&writer);
    std.debug.print("climb (core, {d} frames, {d} late): {s}\n", .{ run.frames, run.driver.late, writer.buffered() });

    try testing.expect(run.driver.done());
    try testing.expectEqual(@as(u32, 0), run.driver.late);
    // Four limbs, most of the climb planted.
    try testing.expect(run.tally.samples > 2 * run.frames);
    try testing.expectEqual(@as(u32, 0), run.tally.no_surface);
    // Every planted contact within a centimetre of its surface, every tick.
    try testing.expect(run.tally.surface_max < 0.01);
    // Planted means held: under a millimetre a frame.
    try testing.expect(run.tally.drift_max < 0.001);
    // Palms and soles flat to holds of every tilt (up to 30°).
    try testing.expect(run.tally.hand_palm_max < 5);
    try testing.expect(run.tally.foot_sole_max < 5);
    // Fingers closed on what they held.
    try testing.expect(run.tally.fingers_touching_max >= 3);
    // On top: both feet planted on the ledge, the body where the route left it.
    const ik = run.ik();
    for (ik.list()[2..4]) |*foot| {
        try testing.expect(foot.planted);
        try testing.expectApproxEqAbs(climb.height, foot.goal[1], 0.01);
        try testing.expect(foot.goal[2] > 0.6);
    }
    for (ik.list()[0..2]) |*hand| try testing.expect(!hand.planted and hand.mode == .free);
    const at = run.world.getComponent(run.climber, components.Transform).?.position;
    try testing.expectApproxEqAbs(climb.height, at[1], 1e-4);
}
