//! **Moving platforms, below the Session** (docs/PHYSICS.md -> "Moving
//! platforms"): what `ops/moving_platform_tests.zig` measures through a game's
//! frame, here against `PhysicsWorld` directly for the two things a Session
//! test cannot reach — a 2D platform that TILTS (a turntable has no meaning in
//! a plane, so 2D's rotation is a seesaw), and a ride saved mid-jump and
//! restored, which is what a rollback or a state-sync correction does to it.
//!
//! The platform's Transform is written before `sync`, as the Session's movers
//! are (`behaviours.beforePhysics`), so a Transform and its body are the same
//! frame's.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A world with a kinematic platform (half-height 0.25, top at y = 0.25 when it
/// is level at the origin) and the default 1.8 m character standing on it at
/// `rider_x`.
const Stage = struct {
    world: World,
    simulation: *PhysicsWorld,
    platform: Entity,
    rider: Entity,

    fn init(engine: physics.Engine, half_width: f32, rider_x: f32) !Stage {
        var world = World.init(allocator);
        errdefer world.deinit();
        const platform = try world.createNamedEntity("Platform");
        try world.setComponent(platform, Transform, .{});
        try world.setComponent(platform, components.RigidBody, .{ .motion = .kinematic });
        try world.setComponent(platform, components.Collider, .{ .shape = .box, .size = math.vec3(half_width, 0.25, 1.5) });
        const rider = try world.createNamedEntity("Rider");
        try world.setComponent(rider, Transform, .{ .position = math.vec3(rider_x, 1.16, 0) });
        try world.setComponent(rider, components.CharacterBody, .{});
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        return .{ .world = world, .simulation = simulation, .platform = platform, .rider = rider };
    }

    fn deinit(self: *Stage) void {
        self.simulation.destroy();
        self.world.deinit();
    }

    /// One frame with the platform put at `at`, turned by `rotation`.
    fn frame(self: *Stage, at: math.Vec, rotation: math.Quat) void {
        const transform = self.world.getComponentMut(self.platform, Transform).?;
        transform.position = at;
        transform.rotation = rotation;
        self.simulation.sync(&self.world);
        self.simulation.step(physics.fixed_dt);
        self.simulation.writeBack(&self.world);
    }

    fn riderAt(self: *Stage) math.Vec {
        return self.world.getComponent(self.rider, Transform).?.position;
    }

    fn grounded(self: *Stage) bool {
        return self.simulation.isGrounded(self.rider).?;
    }
};

/// Where on a platform tilted by `angle` about z the vertical line through the
/// rider's centre meets its top face, as a distance along that face from the
/// platform's middle: the rider's "spot" on it.
fn spotOnTilted(rider: math.Vec, centre: math.Vec, angle: f32) f32 {
    // The face is centre + R(angle) * (u, 0.25); solve its x for the rider's.
    return (rider[0] - centre[0] + 0.25 * @sin(angle)) / @cos(angle);
}

test "2D: a platform that tilts back and forth carries its rider round on the spot it stands on" {
    var stage = try Stage.init(.two_d, 2, 1.0);
    defer stage.deinit();
    for (0..30) |_| stage.frame(math.vec3_zero, math.qidentity);
    try expect(stage.grounded());
    const start = spotOnTilted(stage.riderAt(), math.vec3_zero, 0);
    var worst: f32 = 0;
    // Twelve degrees either way every three seconds: the rider's spot, a metre
    // out, rises and falls 0.4 m at up to 0.44 m/s.
    for (0..360) |index| {
        const time = @as(f32, @floatFromInt(index + 1)) * physics.fixed_dt;
        const angle = std.math.degreesToRadians(12) * @sin(std.math.tau * time / 3);
        stage.frame(math.vec3_zero, math.quatFromAxisAngle(math.vec3(0, 0, 1), angle));
        try expect(stage.grounded());
        worst = @max(worst, @abs(spotOnTilted(stage.riderAt(), math.vec3_zero, angle) - start));
    }
    if (worst >= 0.005) std.debug.print("2D tilting platform: the rider's spot moved {d:.4} m\n", .{worst});
    try expect(worst < 0.005);
}

/// The sliding platform of the save test: 2 m/s along x from frame 0, still
/// from frame 90 on — a function of the frame number, so a re-run can put it
/// back.
fn slideAt(frame_index: u32) math.Vec {
    return math.vec3(2 * @as(f32, @floatFromInt(@min(frame_index, 90))) * physics.fixed_dt, 0, 0);
}

test "a ride saved in mid-jump and restored re-simulates the same ride, the platform's speed kept in the air" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var stage = try Stage.init(engine, 3, 0);
        defer stage.deinit();
        var frame_index: u32 = 0;
        while (frame_index < 60) : (frame_index += 1) stage.frame(slideAt(frame_index), math.qidentity);
        _ = stage.simulation.jump(stage.rider, 5);
        while (frame_index < 70) : (frame_index += 1) stage.frame(slideAt(frame_index), math.qidentity);
        // In the air, 10 frames into a second-long jump: save.
        try expect(!stage.grounded());
        const saved = try stage.simulation.saveState(allocator);
        defer allocator.free(saved);
        const saved_at = frame_index;
        const lift_off = stage.riderAt();

        var first: [80]math.Vec = undefined;
        for (&first) |*position| {
            stage.frame(slideAt(frame_index), math.qidentity);
            frame_index += 1;
            position.* = stage.riderAt();
        }
        // 40 frames on it was still in the air, and had kept the platform's
        // 2 m/s across (1.33 m) although the platform stopped at frame 90...
        const carried = first[39][0] - lift_off[0];
        if (@abs(carried - 2 * 40 * physics.fixed_dt) >= 0.01) std.debug.print("{s}: carried {d:.4} m in the air\n", .{ @tagName(engine), carried });
        try expect(@abs(carried - 2 * 40 * physics.fixed_dt) < 0.01);
        // ...and by the end it has landed on the stopped platform: the motion
        // it is carried with now is none, so a restore that forgot the one it
        // jumped with would fly a different jump.
        try expect(stage.grounded());

        try stage.simulation.restoreState(saved);
        stage.simulation.writeBack(&stage.world);
        frame_index = saved_at;
        for (first) |expected| {
            stage.frame(slideAt(frame_index), math.qidentity);
            frame_index += 1;
            const again = stage.riderAt();
            // The same floats: nothing but the character and a kinematic
            // platform moves, so even Box2D's restore (which has no warm-start
            // cache) has nothing to drift.
            try std.testing.expectEqual(expected[0], again[0]);
            try std.testing.expectEqual(expected[1], again[1]);
        }
    }
}
