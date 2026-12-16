//! `PhysicsWorld.shiftBody` in both engines: a dynamic body moved by a delta
//! keeps its velocity and rotation, the next step carries on from the new
//! place, and a static body is refused — the correction a state-sync client
//! pays its prediction error in (docs/NETWORKING.md -> "State sync").
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;

test "shiftBody moves a dynamic body by the delta and keeps its velocity, in both engines" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        var world = World.init(allocator);
        defer world.deinit();
        const block = try world.createNamedEntity("Block");
        try world.setComponent(block, Transform, .{ .position = math.vec3(0, 5, 0) });
        try world.setComponent(block, components.RigidBody, .{ .gravity_scale = 0, .linear_damping = 0 });
        try world.setComponent(block, components.Collider, .{ .shape = .box });
        const wall = try world.createNamedEntity("Wall");
        try world.setComponent(wall, Transform, .{ .position = math.vec3(10, 0, 0) });
        try world.setComponent(wall, components.RigidBody, .{ .motion = .static });
        try world.setComponent(wall, components.Collider, .{ .shape = .box });
        simulation.sync(&world);
        try expect(simulation.setVelocity(block, math.vec3(2, 0, 0)));
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        const before = world.getComponent(block, Transform).?.position;

        try expect(simulation.shiftBody(block, math.vec3(0.5, -0.25, 0)));
        // The velocity is untouched: a correction, not a push.
        try expectApprox(@as(f32, 2), simulation.getVelocity(block).?[0], 1e-4);
        try expectApprox(@as(f32, 0), simulation.getVelocity(block).?[1], 1e-4);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        const after = world.getComponent(block, Transform).?.position;
        // Moved by the delta plus one step at 2 m/s.
        try expectApprox(before[0] + 0.5 + 2 * physics.fixed_dt, after[0], 1e-3);
        try expectApprox(before[1] - 0.25, after[1], 1e-3);
        try expect(!simulation.shiftBody(wall, math.vec3(1, 0, 0)));
    }
}
