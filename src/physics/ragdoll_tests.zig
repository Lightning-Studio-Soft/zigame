//! Ragdoll tests (docs/PHYSICS.md → "Ragdolls"): the humanoid built from
//! primitive bodies falls, crumples, comes to rest in one piece with every
//! elbow and knee inside its limits, and does the same thing twice — in both
//! engines.
const std = @import("std");
const physics = @import("physics.zig");
const ragdoll = @import("ragdoll.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;
const engines = [_]physics.Engine{ .three_d, .two_d };

fn run(simulation: *PhysicsWorld, world: *World, frames: usize) void {
    for (0..frames) |_| {
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}

fn floor(world: *World) !void {
    const ground = try world.createNamedEntity("Floor");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, components.RigidBody, .{ .motion = .static, .friction = 0.8 });
    try world.setComponent(ground, components.Collider, .{ .shape = .plane });
}

fn rotate(rotation: math.Quat, offset: math.Vec) math.Vec {
    const qx = rotation[0];
    const qy = rotation[1];
    const qz = rotation[2];
    const qw = rotation[3];
    const tx = 2 * (qy * offset[2] - qz * offset[1]);
    const ty = 2 * (qz * offset[0] - qx * offset[2]);
    const tz = 2 * (qx * offset[1] - qy * offset[0]);
    return math.vec3(
        offset[0] + qw * tx + (qy * tz - qz * ty),
        offset[1] + qw * ty + (qz * tx - qx * tz),
        offset[2] + qw * tz + (qx * ty - qy * tx),
    );
}

fn conjugate(rotation: math.Quat) math.Quat {
    return .{ -rotation[0], -rotation[1], -rotation[2], rotation[3] };
}

/// For every jointed part: the joint's point in the PARENT part's own space,
/// taken at rest — the point the joint must keep the two parts meeting at.
fn restPoints(world: *World, doll: ragdoll.Humanoid) [ragdoll.part_count]math.Vec {
    var points: [ragdoll.part_count]math.Vec = @splat(math.vec3_zero);
    for (doll.parts, 0..) |part, index| {
        const joint = world.getComponent(part, components.Joint) orelse continue;
        const own = world_matrices.transformOf(world, part);
        const target = world_matrices.transformOf(world, joint.target);
        const here = own.position + rotate(own.rotation, joint.anchor);
        points[index] = rotate(conjugate(target.rotation), here - target.position);
    }
    return points;
}

/// The widest gap, in metres, between where a joint sits on a part and where
/// its point on the parent has been carried: 0 while every joint holds.
fn widestGap(world: *World, doll: ragdoll.Humanoid, rest: [ragdoll.part_count]math.Vec) f32 {
    var widest: f32 = 0;
    for (doll.parts, 0..) |part, index| {
        const joint = world.getComponent(part, components.Joint) orelse continue;
        const own = world_matrices.transformOf(world, part);
        const target = world_matrices.transformOf(world, joint.target);
        const here = own.position + rotate(own.rotation, joint.anchor);
        const there = target.position + rotate(target.rotation, rest[index]);
        const delta = here - there;
        widest = @max(widest, @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]));
    }
    return widest;
}

test "the humanoid is eleven bodies and ten joints, standing on its feet" {
    var world = World.init(allocator);
    defer world.deinit();
    const doll = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(0, 0, 0) });
    try std.testing.expectEqual(@as(usize, 11), doll.parts.len);
    var joints: usize = 0;
    var mass: f32 = 0;
    for (doll.parts) |part| {
        try std.testing.expectEqual(doll.root, world.getParent(part).?);
        mass += world.getComponent(part, components.RigidBody).?.mass;
        if (world.getComponent(part, components.Joint) != null) joints += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), joints);
    try std.testing.expectApproxEqAbs(@as(f32, 70), mass, 0.01);
    // The head tops out at the height asked for, and a taller one scales.
    const head = world_matrices.transformOf(&world, doll.parts[2]).position;
    try std.testing.expectApproxEqAbs(@as(f32, 1.67), head[1], 1e-4);
    const tall = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(3, 0, 0), .height = 2.16 });
    try std.testing.expectApproxEqAbs(@as(f32, 1.67 * 1.2), world_matrices.transformOf(&world, tall.parts[2]).position[1], 1e-3);
}

test "a dropped ragdoll crumples to the floor and rests in one piece, in both engines" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        try floor(&world);
        const doll = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(0, 0.5, 0) });
        // A nudge, so it falls over rather than landing balanced on its feet.
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        const rest = restPoints(&world, doll);
        run(simulation, &world, 1);
        _ = simulation.applyImpulse(doll.parts[1], math.vec3(12, 0, -6));
        var worst: f32 = 0;
        for (0..480) |_| {
            run(simulation, &world, 1);
            worst = @max(worst, widestGap(&world, doll, rest));
        }
        // It fell over: the head is down near the floor, not 1.67 m up.
        const head = world_matrices.transformOf(&world, doll.parts[2]).position;
        try std.testing.expect(head[1] < 0.6);
        // Nothing went through the floor.
        for (doll.parts) |part| try std.testing.expect(world_matrices.transformOf(&world, part).position[1] > 0);
        // Every joint held all the way down: no limb came apart by more than
        // a few centimetres (the solver's slack while it was hitting the floor).
        try std.testing.expect(worst < 0.06);
        try std.testing.expect(widestGap(&world, doll, rest) < 0.02);
        // And it is at rest.
        for (doll.parts) |part| {
            if (simulation.getVelocity(part)) |velocity| {
                try std.testing.expect(@abs(velocity[0]) + @abs(velocity[1]) + @abs(velocity[2]) < 0.2);
            }
        }
    }
}

/// Degrees an elbow or a knee is past its limits (0 inside them).
fn pastLimits(world: *World, doll: ragdoll.Humanoid) f32 {
    var worst: f32 = 0;
    for ([_]usize{ 5, 6, 9, 10 }) |index| {
        const joint = world.getComponent(doll.parts[index], components.Joint).?;
        worst = @max(worst, @max(joint.limit_min - joint.value, joint.value - joint.limit_max));
    }
    return worst;
}

test "elbows and knees stay inside their limits: a little past on impact, not at all at rest" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        try floor(&world);
        const doll = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(0, 1, 0) });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 1);
        _ = simulation.applyImpulse(doll.parts[1], math.vec3(-10, 5, 8));
        var worst: f32 = 0;
        for (0..480) |_| {
            run(simulation, &world, 1);
            worst = @max(worst, pastLimits(&world, doll));
        }
        // Hard limits bend under a hard landing (the solver's few iterations
        // per step) and spring back: never far, and not at all once it rests.
        try std.testing.expect(worst < 15);
        try std.testing.expect(pastLimits(&world, doll) < 2);
    }
}

test "the same fall lands the same way twice (determinism)" {
    for (engines) |engine| {
        var heads: [2][3]f32 = undefined;
        for (&heads) |*head| {
            var world = World.init(allocator);
            defer world.deinit();
            try floor(&world);
            const doll = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(0, 0.5, 0) });
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            run(simulation, &world, 1);
            _ = simulation.applyImpulse(doll.parts[1], math.vec3(12, 0, -6));
            run(simulation, &world, 300);
            const at = world_matrices.transformOf(&world, doll.parts[2]).position;
            head.* = .{ at[0], at[1], at[2] };
        }
        try std.testing.expectEqual(heads[0], heads[1]);
    }
}

test "an active ragdoll whose pelvis or chest is made static hangs there unpushed, and stands on its own again" {
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    try floor(&world);
    const doll = try ragdoll.spawnHumanoid(&world, .{ .name = "Doll", .at = math.vec3(0, 0.02, 0) });
    try world.setComponent(doll.root, components.ActiveRagdoll, .{});
    run(simulation, &world, 30);
    for (doll.parts[0..2]) |held| {
        for ([_]components.MotionType{ .static, .kinematic }) |motion| {
            world.getComponentMut(held, components.RigidBody).?.motion = motion;
            // Upright and limp: both push a part of the doll.
            for ([_]bool{ false, true }) |limp| {
                world.getComponentMut(doll.root, components.ActiveRagdoll).?.limp = limp;
                run(simulation, &world, 10);
            }
            world.getComponentMut(doll.root, components.ActiveRagdoll).?.limp = false;
        }
        const place = world_matrices.transformOf(&world, held).position;
        run(simulation, &world, 30);
        const later = world_matrices.transformOf(&world, held).position;
        for (0..3) |axis| {
            const before: [4]f32 = place;
            const after: [4]f32 = later;
            try std.testing.expectApproxEqAbs(before[axis], after[axis], 1e-4);
        }
        world.getComponentMut(held, components.RigidBody).?.motion = .dynamic;
        run(simulation, &world, 30);
    }
}

test "a doll carried by its pelvis holds its chest up: a push leans it and it stands again" {
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    try floor(&world);
    // A puppet: a metre up, hung from a pelvis the game moves.
    const doll = try ragdoll.spawnHumanoid(&world, .{ .name = "Doll", .at = math.vec3(0, 1, 0) });
    const chest = doll.parts[1];
    try world.setComponent(doll.root, components.ActiveRagdoll, .{ .strength = 0.2 });
    world.getComponentMut(doll.parts[0], components.RigidBody).?.motion = .kinematic;
    run(simulation, &world, 60);
    try std.testing.expect(lean(&world, chest) < 1);
    _ = simulation.applyImpulse(chest, math.vec3(0, 0, 60));
    var worst: f32 = 0;
    for (0..60) |_| {
        run(simulation, &world, 1);
        worst = @max(worst, lean(&world, chest));
    }
    // 1.0.0: 11.5 degrees at worst, 0.03 a second later. Held by the joints
    // alone it leans 26.7 and stays at 25.3.
    try std.testing.expect(worst > 5 and worst < 15);
    try std.testing.expect(lean(&world, chest) < 1);
}

/// How far a part leans from upright, in degrees.
fn lean(world: *World, part: @import("../ecs/sparse_set.zig").Entity) f32 {
    const up = math.rotate(world_matrices.transformOf(world, part).rotation, math.vec3(0, 1, 0));
    return std.math.radiansToDegrees(std.math.acos(std.math.clamp(up[1], -1, 1)));
}
