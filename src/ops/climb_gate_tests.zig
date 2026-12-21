//! **The limb IK gate, through a Session**: the climber climbs the cliff by
//! `animation/climb_route.zig`'s route, as a game plays it — the scene's
//! cliff a static Jolt mesh collider of its own `.glb`, every ray limb IK
//! casts Jolt's (`PhysicsWorld.raycastWorld`), every tick `Session.tick`.
//! Every planted contact within a centimetre of its surface, every tick;
//! drift and palm angle held; no arm or leg bone in the rock, and the mantle
//! over the ledge's lip (`route.Clearance`); the same bytes twice (docs/RENDERING.md →
//! "Limb IK"). The core run of the same route is
//! `animation/climb_tests.zig`.
const std = @import("std");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");
const route = @import("../animation/climb_route.zig");
const limb_ik = @import("../animation/limb_ik.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const dt: f32 = 1.0 / 60.0;

const Run = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    climber: api.Entity,
    driver: route.Driver = .{},
    tally: route.Tally = .{},
    clearance: route.Clearance = .{},
    frames: u32 = 0,

    fn init() !Run {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "climb" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "Climb", .{ .git = false });
            defer project.deinit();
            const climber_glb = try climb.climberGlb(allocator);
            defer allocator.free(climber_glb);
            try project.writeFile("assets/climber.glb", climber_glb);
            const cliff_glb = try climb.cliffGlb(allocator);
            defer allocator.free(cliff_glb);
            try project.writeFile("assets/cliff.glb", cliff_glb);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        _ = try session.ops().spawn(.{
            .name = "Cliff",
            .components_json =
            \\{"Transform":{},"MeshRenderer":{"mesh":"assets/cliff.glb"},"RigidBody":{"motion":"static"},"Collider":{"shape":"mesh"}}
            ,
        });
        const climber = try session.ops().spawn(.{
            .name = "Climber",
            .components_json =
            \\{"Transform":{"position":[0,0,0.12]},"MeshRenderer":{"mesh":"assets/climber.glb"},"Animator":{"clip":"Hang","fade":0.4}}
            ,
        });
        try session.world.setComponent(climber, components.LimbIk, route.limbIk());
        return .{ .tmp = tmp, .root = root, .session = session, .climber = climber };
    }

    fn deinit(self: *Run) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn play(self: *Run) !void {
        try self.session.ops().setPlayState(.playing);
        while (!self.driver.done() and self.frames < 60 * 60) try self.step();
        for (0..60) |_| try self.step();
    }

    fn step(self: *Run) !void {
        self.driver.drive(&self.session.world, self.climber, dt);
        self.session.tick(dt);
        self.tally.add(&self.session.world, self.climber, self.driver.move);
        const entry = self.session.animation_library.get("assets/climber.glb") orelse return error.NoClimber;
        try self.clearance.add(allocator, &self.session.world, self.climber, entry, self.driver.move);
        self.frames += 1;
    }

    fn ik(self: *Run) *const components.LimbIk {
        return self.session.world.getComponent(self.climber, components.LimbIk).?;
    }
};

test "limb IK gate, through Jolt: the climber climbs the mesh collider's holds and over the ledge, every contact on its surface, the same bytes twice" {
    var first = try Run.init();
    defer first.deinit();
    try first.play();

    var line: [4000]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try first.tally.print(&writer);
    try writer.writeAll("\n");
    try first.tally.printWorst(&writer);
    try first.clearance.print(&writer);
    try first.clearance.mantle.print(&writer);
    std.debug.print("climb (Session, Jolt, {d} frames, {d} late): {s}\n", .{ first.frames, first.driver.late, writer.buffered() });

    try expect(first.driver.done());
    try expectEqual(@as(u32, 0), first.driver.late);
    try expectEqual(@as(usize, 0), first.session.script_errors.items.len);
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
    for (first.ik().list()[2..4]) |*foot| {
        try expect(foot.planted);
        try std.testing.expectApproxEqAbs(climb.height, foot.goal[1], 0.01);
    }

    // Same input, same bytes: the limbs' state, the solve and the digest.
    var second = try Run.init();
    defer second.deinit();
    try second.play();
    try expectEqual(first.frames, second.frames);
    const first_solve = first.session.world.getComponent(first.climber, limb_ik.Solve).?;
    const second_solve = second.session.world.getComponent(second.climber, limb_ik.Solve).?;
    try expect(first_solve.eql(second_solve));
    try expectEqual(first.session.stateDigest(), second.session.stateDigest());
}
