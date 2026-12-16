//! `Vehicle` tests (docs/PHYSICS.md → "Vehicles"): a car on flat ground,
//! answered in where it is, how fast it goes and which way it turned after N
//! fixed steps.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const Vehicle = components.Vehicle;
const allocator = std.testing.allocator;

fn run(simulation: *PhysicsWorld, world: *World, frames: usize) void {
    for (0..frames) |_| {
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}

fn position(world: *World, entity: u32) math.Vec {
    return world.getComponent(entity, Transform).?.position;
}

fn car(world: *World) !*Vehicle {
    return world.getComponentMut(1, Vehicle).?;
}

/// Flat ground, then a 1200 kg car at the origin with its chassis 1 m up.
/// The car is entity 1 (the ground is 0). `with_vehicle` false is the
/// control: the same box with no wheels.
fn scene(world: *World, with_vehicle: bool) !u32 {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static, .friction = 1 });
    try world.setComponent(ground, Collider, .{ .shape = .plane });
    const chassis = try world.createNamedEntity("Car");
    try world.setComponent(chassis, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(chassis, RigidBody, .{ .mass = 1200, .linear_damping = 0, .angular_damping = 0 });
    try world.setComponent(chassis, Collider, .{ .shape = .box, .size = math.vec3(0.9, 0.3, 2.0) });
    if (with_vehicle) try world.setComponent(chassis, Vehicle, .{});
    return chassis;
}

test "a car settles on its four wheels, level and still" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, true);
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 120);
    const here = position(&world, chassis);
    const parked = (try car(&world)).*;
    try std.testing.expectEqual(@as(u32, 4), parked.wheels_down);
    // Held up by the suspension, not lying on the ground (the box alone
    // rests at 0.3, its half-height).
    try std.testing.expect(here[1] > 0.55);
    try std.testing.expect(here[1] < 1.0);
    try std.testing.expect(@abs(here[0]) < 0.01);
    try std.testing.expect(@abs(here[2]) < 0.05);
    try std.testing.expect(@abs(parked.speed) < 0.05);
}

test "without a Vehicle the same chassis lies on the ground and throttle means nothing (the control)" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, false);
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 180);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), position(&world, chassis)[1], 0.01);
    try std.testing.expect(@abs(position(&world, chassis)[2]) < 0.01);
}

test "throttle drives the car forward, along -Z, and the gearbox goes up" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, true);
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 60);
    (try car(&world)).throttle = 1;
    run(simulation, &world, 240);
    const here = position(&world, chassis);
    const driving = (try car(&world)).*;
    try std.testing.expect(here[2] < -10);
    try std.testing.expect(@abs(here[0]) < 0.5);
    try std.testing.expect(driving.speed > 5);
    try std.testing.expect(driving.gear >= 1);
    try std.testing.expect(driving.rpm > 1000);
}

test "steering right turns the car towards +X" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, true);
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 60);
    (try car(&world)).throttle = 1;
    (try car(&world)).steering = 1;
    run(simulation, &world, 180);
    try std.testing.expect(position(&world, chassis)[0] > 1.5);
    // It turned (yawed) right: its forward, -Z turned by its rotation, has +X in it.
    const rotation = world.getComponent(chassis, Transform).?.rotation;
    const heading_x = -2 * (rotation[0] * rotation[2] + rotation[3] * rotation[1]);
    try std.testing.expect(heading_x > 0.3);
}

test "the brake stops a moving car" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try scene(&world, true);
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 60);
    (try car(&world)).throttle = 1;
    run(simulation, &world, 120);
    const moving = (try car(&world)).speed;
    (try car(&world)).throttle = 0;
    (try car(&world)).brake = 1;
    run(simulation, &world, 180);
    try std.testing.expect(moving > 3);
    try std.testing.expect(@abs((try car(&world)).speed) < 0.2);
}

test "throttle back from a standstill reverses; at speed it brakes first" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, true);
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 60);
    (try car(&world)).throttle = 1;
    run(simulation, &world, 120);
    const forward_speed = (try car(&world)).speed;
    // Asked to go back at speed: it slows (the brake) before it reverses.
    (try car(&world)).throttle = -1;
    run(simulation, &world, 30);
    const braking = (try car(&world)).speed;
    try std.testing.expect(braking < forward_speed);
    try std.testing.expect(braking > -0.5);
    run(simulation, &world, 300);
    try std.testing.expect((try car(&world)).speed < -1);
    try std.testing.expect((try car(&world)).gear < 0);
    _ = chassis;
}

test "a wheel entity is placed where its wheel is, every step" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try scene(&world, true);
    const wheel = try world.createNamedEntity("FrontLeft");
    try world.setComponent(wheel, Transform, .{});
    (try car(&world)).wheel_front_left = wheel;
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 120);
    const at = position(&world, wheel);
    // Front-left of a car facing -Z: left is -X, front is -Z.
    try std.testing.expectApproxEqAbs(@as(f32, -0.9), at[0], 0.02);
    try std.testing.expectApproxEqAbs(@as(f32, -1.3), at[2], 0.05);
    // Standing on the ground: its centre one radius up.
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), at[1], 0.05);
}

test "the same drive steps to the same floats twice (determinism)" {
    var results: [2][3]f32 = undefined;
    for (&results) |*result| {
        var world = World.init(allocator);
        defer world.deinit();
        const chassis = try scene(&world, true);
        const simulation = try PhysicsWorld.create(allocator);
        defer simulation.destroy();
        run(simulation, &world, 30);
        (try car(&world)).throttle = 0.8;
        (try car(&world)).steering = -0.4;
        run(simulation, &world, 240);
        const here = position(&world, chassis);
        result.* = .{ here[0], here[1], here[2] };
    }
    try std.testing.expectEqual(results[0], results[1]);
}

// ─── 2D: the side view of the same car ─────────────────────────────────────

test "in 2D the car stands on its two wheels and drives towards +X" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, true);
    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    run(simulation, &world, 120);
    const parked = (try car(&world)).*;
    try std.testing.expectEqual(@as(u32, 2), parked.wheels_down);
    try std.testing.expect(position(&world, chassis)[1] > 0.55);
    try std.testing.expect(@abs(position(&world, chassis)[0]) < 0.05);

    (try car(&world)).throttle = 1;
    run(simulation, &world, 240);
    try std.testing.expect(position(&world, chassis)[0] > 10);
    try std.testing.expect((try car(&world)).speed > 5);

    (try car(&world)).throttle = 0;
    (try car(&world)).brake = 1;
    run(simulation, &world, 240);
    try std.testing.expect(@abs((try car(&world)).speed) < 0.2);
}

test "in 2D, without the Vehicle the chassis lies on the ground (the control)" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, false);
    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    run(simulation, &world, 180);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), position(&world, chassis)[1], 0.02);
}

test "in 2D throttle back reverses towards -X, and a wheel entity follows its wheel" {
    var world = World.init(allocator);
    defer world.deinit();
    const chassis = try scene(&world, true);
    const wheel = try world.createNamedEntity("Rear");
    try world.setComponent(wheel, Transform, .{});
    (try car(&world)).wheel_rear_left = wheel;
    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    run(simulation, &world, 90);
    // The rear wheel of a car facing +X is behind it, at x = -rear_axle.
    try std.testing.expectApproxEqAbs(@as(f32, -1.3), position(&world, wheel)[0], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), position(&world, wheel)[1], 0.05);
    (try car(&world)).throttle = -1;
    run(simulation, &world, 180);
    try std.testing.expect(position(&world, chassis)[0] < -3);
    try std.testing.expect((try car(&world)).gear < 0);
}

test "in 2D the same drive steps to the same floats twice (determinism)" {
    var results: [2][3]f32 = undefined;
    for (&results) |*result| {
        var world = World.init(allocator);
        defer world.deinit();
        const chassis = try scene(&world, true);
        const simulation = try PhysicsWorld.createWith(allocator, .two_d);
        defer simulation.destroy();
        run(simulation, &world, 30);
        (try car(&world)).throttle = 0.7;
        run(simulation, &world, 200);
        const here = position(&world, chassis);
        result.* = .{ here[0], here[1], here[2] };
    }
    try std.testing.expectEqual(results[0], results[1]);
}
