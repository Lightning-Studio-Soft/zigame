//! `Joint` tests (docs/PHYSICS.md → "Joints"), against both engines through
//! `PhysicsWorld`: every answer is a position, an angle or a length after N
//! fixed steps, and each has a control that shows the joint is what did it.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const Joint = components.Joint;
const allocator = std.testing.allocator;
const engines = [_]physics.Engine{ .three_d, .two_d };

fn position(world: *World, entity: u32) math.Vec {
    return world.getComponent(entity, Transform).?.position;
}

fn distance(a: math.Vec, b: math.Vec) f32 {
    const delta = a - b;
    return @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]);
}

fn run(simulation: *PhysicsWorld, world: *World, frames: usize) void {
    for (0..frames) |_| {
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}

/// A dynamic ball of radius 0.25 at `at`.
fn ball(world: *World, at: math.Vec) !u32 {
    const entity = try world.createNamedEntity("Ball");
    try world.setComponent(entity, Transform, .{ .position = at });
    try world.setComponent(entity, RigidBody, .{ .linear_damping = 0, .angular_damping = 0 });
    try world.setComponent(entity, Collider, .{ .shape = .sphere, .radius = 0.25 });
    return entity;
}

test "a ball on a point joint swings as a pendulum and keeps its length, in both engines" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        // Two metres right of the pivot, level with it: it swings down.
        const bob = try ball(&world, math.vec3(2, 5, 0));
        try world.setComponent(bob, Joint, .{ .kind = .point, .anchor = math.vec3(-2, 0, 0) });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();

        const pivot = math.vec3(0, 5, 0);
        var lowest: f32 = 5;
        var worst: f32 = 0;
        for (0..120) |_| {
            run(simulation, &world, 1);
            const here = position(&world, bob);
            lowest = @min(lowest, here[1]);
            worst = @max(worst, @abs(distance(here, pivot) - 2));
        }
        // It swung through the bottom of the arc…
        try std.testing.expect(lowest < 3.1);
        // …on a rope that never stretched.
        try std.testing.expect(worst < 0.02);
    }
}

test "without the joint the same ball just falls (the control)" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const bob = try ball(&world, math.vec3(2, 5, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 120);
        try std.testing.expect(position(&world, bob)[1] < -10);
    }
}

/// A 2 m bar lying along +X from a hinge at (0, 5, 0), turning about Z.
fn hingedBar(world: *World, limited: bool) !u32 {
    const bar = try world.createNamedEntity("Bar");
    try world.setComponent(bar, Transform, .{ .position = math.vec3(1, 5, 0) });
    try world.setComponent(bar, RigidBody, .{ .angular_damping = 0, .linear_damping = 0 });
    try world.setComponent(bar, Collider, .{ .shape = .box, .size = math.vec3(1, 0.1, 0.1) });
    try world.setComponent(bar, Joint, .{
        .kind = .hinge,
        .anchor = math.vec3(-1, 0, 0),
        .axis = math.vec3(0, 0, 1),
        .limited = limited,
        .limit_min = -30,
        .limit_max = 30,
    });
    return bar;
}

test "a hinge limit stops a falling bar at its angle, in both engines" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const free = try hingedBar(&world, false);
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        var lowest_free: f32 = 0;
        for (0..90) |_| {
            run(simulation, &world, 1);
            lowest_free = @min(lowest_free, world.getComponent(free, Joint).?.value);
        }
        // Free, it swings well past the limit (towards -90 degrees)…
        try std.testing.expect(lowest_free < -60);

        var limited_world = World.init(allocator);
        defer limited_world.deinit();
        const held = try hingedBar(&limited_world, true);
        const limited_simulation = try PhysicsWorld.createWith(allocator, engine);
        defer limited_simulation.destroy();
        var lowest_held: f32 = 0;
        for (0..90) |_| {
            run(limited_simulation, &limited_world, 1);
            lowest_held = @min(lowest_held, limited_world.getComponent(held, Joint).?.value);
        }
        // …and limited it comes to rest at -30.
        try std.testing.expect(lowest_held > -32);
        try std.testing.expectApproxEqAbs(@as(f32, -30), limited_world.getComponent(held, Joint).?.value, 1.5);
        // The pivot end stayed where it was.
        const bar_position = position(&limited_world, held);
        const angle = std.math.degreesToRadians(limited_world.getComponent(held, Joint).?.value);
        try std.testing.expectApproxEqAbs(@as(f32, @cos(angle)), bar_position[0], 0.02);
        try std.testing.expectApproxEqAbs(@as(f32, 5 + @sin(angle)), bar_position[1], 0.02);
    }
}

test "a slider holds a box up against gravity and lets it move only along its axis" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const box = try world.createNamedEntity("Box");
        try world.setComponent(box, Transform, .{ .position = math.vec3(0, 5, 0) });
        try world.setComponent(box, RigidBody, .{ .linear_damping = 0 });
        try world.setComponent(box, Collider, .{ .shape = .box, .size = math.vec3(0.25, 0.25, 0.25) });
        try world.setComponent(box, Joint, .{ .kind = .slider, .axis = math.vec3(1, 0, 0), .limited = true, .limit_min = -1, .limit_max = 1 });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 1);
        try std.testing.expect(simulation.applyImpulse(box, math.vec3(6, 0, 0)));
        var farthest: f32 = 0;
        for (0..120) |_| {
            run(simulation, &world, 1);
            farthest = @max(farthest, position(&world, box)[0]);
        }
        // Gravity could not pull it off the axis…
        try std.testing.expectApproxEqAbs(@as(f32, 5), position(&world, box)[1], 0.02);
        // …the push moved it along the axis, and the limit caught it at 1 m.
        try std.testing.expect(farthest > 0.9);
        try std.testing.expect(farthest < 1.05);
        try std.testing.expectApproxEqAbs(position(&world, box)[0], world.getComponent(box, Joint).?.value, 0.02);
    }
}

test "a distance joint with a maximum is a rope: the ball falls until it is taut" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        // Hung from the world point (0, 10, 0), starting 1 m below it on a 3 m rope.
        const bob = try ball(&world, math.vec3(0, 9, 0));
        try world.setComponent(bob, Joint, .{ .kind = .distance, .target_anchor = math.vec3(0, 10, 0), .max_distance = 3 });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 30);
        // Slack: after half a second of free fall (1.2 m) it has not reached the end.
        try std.testing.expect(position(&world, bob)[1] > 7.5);
        run(simulation, &world, 240);
        try std.testing.expectApproxEqAbs(@as(f32, 7), position(&world, bob)[1], 0.05);
        try std.testing.expectApproxEqAbs(@as(f32, 3), world.getComponent(bob, Joint).?.value, 0.05);
    }
}

test "a fixed joint welds two boxes: their offset survives a fall onto the floor" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{});
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .plane });
        const left = try world.createNamedEntity("Left");
        try world.setComponent(left, Transform, .{ .position = math.vec3(0, 3, 0) });
        try world.setComponent(left, RigidBody, .{});
        try world.setComponent(left, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
        const right = try world.createNamedEntity("Right");
        try world.setComponent(right, Transform, .{ .position = math.vec3(1.5, 4, 0) });
        try world.setComponent(right, RigidBody, .{});
        try world.setComponent(right, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
        try world.setComponent(right, Joint, .{ .kind = .fixed, .target = left });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 240);
        const gap = distance(position(&world, left), position(&world, right));
        try std.testing.expectApproxEqAbs(@sqrt(@as(f32, 1.5 * 1.5 + 1)), gap, 0.03);
        // It landed (the pair is on the floor, tilted onto the lower box's side).
        try std.testing.expect(position(&world, left)[1] < 1.5);
    }
}

test "a velocity motor turns a hinge at its target speed" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const wheel = try world.createNamedEntity("Wheel");
        try world.setComponent(wheel, Transform, .{ .position = math.vec3(0, 2, 0) });
        try world.setComponent(wheel, RigidBody, .{ .gravity_scale = 0, .angular_damping = 0 });
        try world.setComponent(wheel, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.1, 0.1) });
        try world.setComponent(wheel, Joint, .{ .kind = .hinge, .axis = math.vec3(0, 0, 1), .motor = .velocity, .motor_target = 90 });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 60);
        // A quarter turn in one second, give or take the spin-up.
        try std.testing.expectApproxEqAbs(@as(f32, 90), world.getComponent(wheel, Joint).?.value, 4);
    }
}

test "a motor retuned mid-play turns the other way without rebuilding the joint" {
    var world = World.init(allocator);
    defer world.deinit();
    const wheel = try world.createNamedEntity("Wheel");
    try world.setComponent(wheel, Transform, .{ .position = math.vec3(0, 2, 0) });
    try world.setComponent(wheel, RigidBody, .{ .gravity_scale = 0, .angular_damping = 0 });
    try world.setComponent(wheel, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.1, 0.1) });
    try world.setComponent(wheel, Joint, .{ .kind = .hinge, .axis = math.vec3(0, 0, 1), .motor = .velocity, .motor_target = 90 });
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 30);
    const halfway = world.getComponent(wheel, Joint).?.value;
    world.getComponentMut(wheel, Joint).?.motor_target = -90;
    run(simulation, &world, 30);
    // Back to where it started (a rebuilt joint would count from 45 as zero).
    try std.testing.expect(halfway > 35);
    try std.testing.expectApproxEqAbs(@as(f32, 0), world.getComponent(wheel, Joint).?.value, 6);
}

test "a joint with a break force snaps under a load it cannot hold, and not under one it can" {
    for (engines) |engine| {
        for ([_]f32{ 50, 5000 }) |limit| {
            var world = World.init(allocator);
            defer world.deinit();
            // 10 kg hanging from the world: about 98 N on the joint.
            const weight = try world.createNamedEntity("Weight");
            try world.setComponent(weight, Transform, .{ .position = math.vec3(0, 5, 0) });
            try world.setComponent(weight, RigidBody, .{ .mass = 10 });
            try world.setComponent(weight, Collider, .{ .shape = .box, .size = math.vec3(0.25, 0.25, 0.25) });
            try world.setComponent(weight, Joint, .{ .kind = .point, .anchor = math.vec3(0, 1, 0), .break_force = limit });
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            run(simulation, &world, 60);
            const joint = world.getComponent(weight, Joint).?;
            if (limit < 98) {
                try std.testing.expect(joint.broken);
                try std.testing.expect(position(&world, weight)[1] < 4);
            } else {
                try std.testing.expect(!joint.broken);
                try std.testing.expectApproxEqAbs(@as(f32, 5), position(&world, weight)[1], 0.05);
            }
        }
    }
}

test "two jointed bodies that overlap do not collide unless collide_connected says so" {
    for (engines) |engine| {
        for ([_]bool{ false, true }) |collide| {
            var world = World.init(allocator);
            defer world.deinit();
            const first = try world.createNamedEntity("First");
            try world.setComponent(first, Transform, .{ .position = math.vec3(0, 5, 0) });
            try world.setComponent(first, RigidBody, .{ .gravity_scale = 0 });
            try world.setComponent(first, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
            const second = try world.createNamedEntity("Second");
            try world.setComponent(second, Transform, .{ .position = math.vec3(0.6, 5, 0) });
            try world.setComponent(second, RigidBody, .{ .gravity_scale = 0 });
            try world.setComponent(second, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
            try world.setComponent(second, Joint, .{ .kind = .point, .target = first, .anchor = math.vec3(-0.3, 0, 0), .collide_connected = collide });
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            var touched = false;
            for (0..10) |_| {
                run(simulation, &world, 1);
                for (simulation.events()) |event| {
                    if (event.began and ((event.a == first and event.b == second) or (event.a == second and event.b == first))) touched = true;
                }
            }
            try std.testing.expectEqual(collide, touched);
        }
    }
}

test "removing a Joint, or the body it names, lets go without a crash" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const anchor = try world.createNamedEntity("Anchor");
        try world.setComponent(anchor, Transform, .{ .position = math.vec3(0, 6, 0) });
        try world.setComponent(anchor, RigidBody, .{ .motion = .kinematic });
        try world.setComponent(anchor, Collider, .{ .shape = .box, .size = math.vec3(0.1, 0.1, 0.1) });
        const bob = try ball(&world, math.vec3(0, 5, 0));
        try world.setComponent(bob, Joint, .{ .kind = .point, .target = anchor, .anchor = math.vec3(0, 1, 0) });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 30);
        try std.testing.expectApproxEqAbs(@as(f32, 5), position(&world, bob)[1], 0.02);
        // The anchor's body goes (its RigidBody removed): the joint goes first.
        world.removeComponent(anchor, RigidBody);
        run(simulation, &world, 30);
        try std.testing.expect(position(&world, bob)[1] < 4.5);
        // And a joint whose owner loses its component is simply dropped.
        world.removeComponent(bob, Joint);
        run(simulation, &world, 5);
        simulation.reset();
    }
}

test "a pendulum steps to the same floats twice (determinism), in both engines" {
    for (engines) |engine| {
        var results: [2][3]f32 = undefined;
        for (&results) |*result| {
            var world = World.init(allocator);
            defer world.deinit();
            const bob = try ball(&world, math.vec3(2, 5, 0.5));
            try world.setComponent(bob, Joint, .{ .kind = .cone, .anchor = math.vec3(-2, 0, -0.5), .axis = math.vec3(1, 0, 0), .cone_angle = 60 });
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            run(simulation, &world, 300);
            const here = position(&world, bob);
            result.* = .{ here[0], here[1], here[2] };
        }
        try std.testing.expectEqual(results[0], results[1]);
    }
}

test "a scene without a Joint builds no constraint" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try ball(&world, math.vec3(0, 5, 0));
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 5);
    try std.testing.expectEqual(@as(usize, 0), simulation.backend.three_d.joints.count());
}
