//! **The same floats on every platform** (docs/PHYSICS.md → "Determinism"):
//! a scene of the Phase 17 systems — a pendulum, a limited hinge, a float in a
//! pool, a car on the throttle — is stepped 240 times in each engine and every
//! body's final position and rotation is hashed bit for bit. The hash is PINNED:
//! this same test runs natively (`zig build test`) and as wasm32 under Node
//! (`zig build web-test`, `build.zig` → `web_jolt_test_filters`), so a native
//! build and the browser build that disagree by one bit fail here.
//!
//! A Jolt or Box2D bump, or any change to these systems' arithmetic, moves the
//! numbers on every platform at once: re-pin from the native run's message
//! (the test prints the hash it got) and check the web run agrees.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;

/// What 240 steps of the scene hash to, per engine.
const pinned_three_d: u64 = 0xe6953ecdb87bcd6c;
const pinned_two_d: u64 = 0x41fa82d72912f9bd;

/// The same for the second scene: the vehicle layouts and a crouch.
const pinned_layouts_three_d: u64 = 0x545097d58f8d55df;
const pinned_layouts_two_d: u64 = 0xb1a5a76bbd81e832;

fn sceneHash(engine: physics.Engine) !u64 {
    var world = World.init(allocator);
    defer world.deinit();
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, components.RigidBody, .{ .motion = .static, .friction = 1 });
    try world.setComponent(ground, components.Collider, .{ .shape = .plane });

    const bob = try world.createNamedEntity("Bob");
    try world.setComponent(bob, Transform, .{ .position = math.vec3(-6, 5, 0) });
    try world.setComponent(bob, components.RigidBody, .{});
    try world.setComponent(bob, components.Collider, .{ .shape = .sphere, .radius = 0.25 });
    try world.setComponent(bob, components.Joint, .{ .kind = .point, .anchor = math.vec3(-1.5, 0, 0) });

    const bar = try world.createNamedEntity("Bar");
    try world.setComponent(bar, Transform, .{ .position = math.vec3(-2, 5, 0) });
    try world.setComponent(bar, components.RigidBody, .{});
    try world.setComponent(bar, components.Collider, .{ .shape = .box, .size = math.vec3(1, 0.1, 0.1) });
    try world.setComponent(bar, components.Joint, .{ .kind = .hinge, .anchor = math.vec3(-1, 0, 0), .axis = math.vec3(0, 0, 1), .limited = true, .limit_min = -40, .limit_max = 10 });

    const pool = try world.createNamedEntity("Pool");
    try world.setComponent(pool, Transform, .{ .position = math.vec3(6, 1, 0) });
    try world.setComponent(pool, components.Buoyancy, .{ .size = math.vec3(3, 1, 3), .buoyancy = 1.8, .flow = math.vec3(0.3, 0, 0) });
    const float = try world.createNamedEntity("Float");
    try world.setComponent(float, Transform, .{ .position = math.vec3(5, 4, 0) });
    try world.setComponent(float, components.RigidBody, .{ .mass = 2 });
    try world.setComponent(float, components.Collider, .{ .shape = .box, .size = math.vec3(0.4, 0.3, 0.4) });

    const car = try world.createNamedEntity("Car");
    try world.setComponent(car, Transform, .{ .position = math.vec3(0, 1, 6) });
    try world.setComponent(car, components.RigidBody, .{ .mass = 1200 });
    try world.setComponent(car, components.Collider, .{ .shape = .box, .size = math.vec3(0.9, 0.3, 2.0) });
    try world.setComponent(car, components.Vehicle, .{ .throttle = 0.8, .steering = 0.3 });

    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    for (0..240) |_| {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    return hashOf(&world, &.{ bob, bar, float, car });
}

/// Every position and rotation, bit for bit.
fn hashOf(world: *World, entities: []const u32) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (entities) |entity| {
        const transform = world.getComponent(entity, Transform).?;
        const position: [4]f32 = transform.position;
        const rotation: [4]f32 = transform.rotation;
        for (position[0..3]) |lane| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(lane))));
        for (rotation) |lane| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(lane))));
    }
    return hasher.final();
}

test "joints, a pool and a car land on the pinned floats (3D, and the same test in the browser)" {
    const got = try sceneHash(.three_d);
    if (got != pinned_three_d) std.debug.print("cross-platform physics, 3D: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_three_d });
    try std.testing.expectEqual(pinned_three_d, got);
}

test "joints, a pool and a car land on the pinned floats (2D, and the same test in the browser)" {
    const got = try sceneHash(.two_d);
    if (got != pinned_two_d) std.debug.print("cross-platform physics, 2D: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_two_d });
    try std.testing.expectEqual(pinned_two_d, got);
}

/// A motorcycle leaning into a turn, a tracked vehicle turning on the spot, a
/// six-wheeled truck, and a character that crouches under a beam, is refused
/// the stand it asks for there, and walks out from under it.
fn layoutsHash(engine: physics.Engine) !u64 {
    var world = World.init(allocator);
    defer world.deinit();
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, components.RigidBody, .{ .motion = .static, .friction = 1 });
    try world.setComponent(ground, components.Collider, .{ .shape = .plane });

    const bike = try world.createNamedEntity("Bike");
    try world.setComponent(bike, Transform, .{ .position = math.vec3(200, 0.8, 0) });
    try world.setComponent(bike, components.RigidBody, .{ .mass = 240 });
    try world.setComponent(bike, components.Collider, .{ .shape = .box, .size = math.vec3(0.2, 0.3, 0.4), .offset = math.vec3(0, 0.1, 0) });
    try world.setComponent(bike, components.Vehicle, .{ .layout = .motorcycle, .wheel_radius = 0.31, .wheel_width = 0.05, .front_axle = -0.75, .rear_axle = 0.75, .wheel_height = -0.1, .engine_torque = 150, .max_rpm = 10000, .brake_torque = 300, .throttle = 0.6, .steering = 0.15 });

    const tank = try world.createNamedEntity("Tank");
    try world.setComponent(tank, Transform, .{ .position = math.vec3(60, 1, 0) });
    try world.setComponent(tank, components.RigidBody, .{ .mass = 4000 });
    try world.setComponent(tank, components.Collider, .{ .shape = .box, .size = math.vec3(0.9, 0.3, 2.0), .offset = math.vec3(0, 0.1, 0) });
    try world.setComponent(tank, components.Vehicle, .{ .layout = .tracked, .half_track = 1.1, .front_axle = -1.6, .rear_axle = 1.6, .wheel_height = -0.05, .max_rpm = 4000, .brake_torque = 3000, .steering = 1 });

    const truck = try world.createNamedEntity("Truck");
    try world.setComponent(truck, Transform, .{ .position = math.vec3(90, 1, 0) });
    try world.setComponent(truck, components.RigidBody, .{ .mass = 2500 });
    try world.setComponent(truck, components.Collider, .{ .shape = .box, .size = math.vec3(0.9, 0.3, 2.0), .offset = math.vec3(0, 0.1, 0) });
    var six = components.Vehicle{ .throttle = 0.7, .steering = -0.2, .wheel_count = 6 };
    for (six.wheels[0..6], 0..) |*wheel, index| {
        const along: f32 = @floatFromInt(index / 2);
        wheel.* = .{
            .position = math.vec3(if (index % 2 == 0) -0.8 else 0.8, -0.05, along * 1.6 - 1.6),
            .steer = if (index < 2) 1 else 0,
            .driven = index >= 2,
            .handbrake = index >= 4,
        };
    }
    try world.setComponent(truck, components.Vehicle, six);

    const beam = try world.createNamedEntity("Beam");
    try world.setComponent(beam, Transform, .{ .position = math.vec3(2, 1.7, 0) });
    try world.setComponent(beam, components.RigidBody, .{ .motion = .static });
    try world.setComponent(beam, components.Collider, .{ .shape = .box, .size = math.vec3(1, 0.5, 1) });
    const sneak = try world.createNamedEntity("Sneak");
    try world.setComponent(sneak, Transform, .{ .position = math.vec3(0, 0.9, 0) });
    try world.setComponent(sneak, components.CharacterBody, .{ .crouch = true });

    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    for (0..240) |frame| {
        // Asked to stand at 60, under the beam by then; out of it by the end.
        if (frame == 60) world.getComponentMut(sneak, components.CharacterBody).?.crouch = false;
        simulation.sync(&world);
        _ = simulation.move(sneak, math.vec3(2, 0, 0));
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        if (frame == 80) try std.testing.expect(world.getComponent(sneak, components.CharacterBody).?.isCrouched());
    }
    try std.testing.expect(!world.getComponent(sneak, components.CharacterBody).?.isCrouched());
    return hashOf(&world, &.{ bike, tank, truck, sneak });
}

test "every vehicle layout and a crouch land on the pinned floats (3D, and the same test in the browser)" {
    const got = try layoutsHash(.three_d);
    if (got != pinned_layouts_three_d) std.debug.print("cross-platform layouts, 3D: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_layouts_three_d });
    try std.testing.expectEqual(pinned_layouts_three_d, got);
}

test "every vehicle layout and a crouch land on the pinned floats (2D, and the same test in the browser)" {
    const got = try layoutsHash(.two_d);
    if (got != pinned_layouts_two_d) std.debug.print("cross-platform layouts, 2D: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_layouts_two_d });
    try std.testing.expectEqual(pinned_layouts_two_d, got);
}
