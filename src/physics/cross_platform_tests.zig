//! **The same floats on every platform** (docs/PHYSICS.md → "Determinism"):
//! a scene of the Phase 17 systems — a pendulum, a limited hinge, a float in a
//! pool, a car on the throttle — is stepped 240 times in each engine and every
//! body's final position and rotation is hashed bit for bit, and so is every
//! step of a raft and a ball on waves and a tide, and of three characters that
//! fall, lie and get up. The hash is PINNED:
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
const water_surface = @import("../water/surface.zig");

const animation_system = @import("../animation/system.zig");
const library_mod = @import("../animation/library.zig");
const ragdoll_control = @import("ragdoll_control.zig");
const Who = @import("ragdoll_fixture.zig").Who;

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;

/// What 240 steps of the scene hash to, per engine.
const pinned_three_d: u64 = 0xe6953ecdb87bcd6c;
const pinned_two_d: u64 = 0x41fa82d72912f9bd;

/// The same for the second scene: the vehicle layouts and a crouch.
const pinned_layouts_three_d: u64 = 0x545097d58f8d55df;
const pinned_layouts_two_d: u64 = 0xb1a5a76bbd81e832;

/// For what floats on waves and a tide.
const pinned_sea_three_d: u64 = 0x608c007a5b4981f8;
const pinned_sea_two_d: u64 = 0xd6000e63ff3419ee;

/// And for characters that fall and get up.
const pinned_falls: u64 = 0x9c9e510a5d5f2c54;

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

/// A raft and a ball on a sea with waves, a tide and a current, an hour into a game,
/// and what a script is told of the water beside them. Every step is in it: two sines
/// that differ in their last bit may well end on the same place.
fn seaHash(engine: physics.Engine) !u64 {
    var world = World.init(allocator);
    defer world.deinit();
    const sea = try world.createNamedEntity("Sea");
    try world.setComponent(sea, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(sea, components.Water, .{ .size = .{ 200, 200, 0, 0 }, .wave_height = 1.3, .wave_length = 11, .wave_speed = 4, .direction = 25, .depth = 20, .tide = 3, .tide_time = 30, .current = .{ 0.7, -0.2, 0, 0 } });
    try world.setComponent(sea, components.Buoyancy, .{ .follow_water = true, .buoyancy = 1.8 });
    const raft = try world.createNamedEntity("Raft");
    try world.setComponent(raft, Transform, .{ .position = math.vec3(-4, 2, 1) });
    try world.setComponent(raft, components.RigidBody, .{ .mass = 80 });
    try world.setComponent(raft, components.Collider, .{ .shape = .box, .size = math.vec3(1.5, 0.2, 1) });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(5, 3, -2) });
    try world.setComponent(ball, components.RigidBody, .{});
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.4 });

    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    var hasher = std.hash.Wyhash.init(0);
    for (0..240) |step| {
        simulation.scene_time = 3600 + @as(f32, @floatFromInt(step)) * physics.fixed_dt;
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        hasher.update(std.mem.asBytes(&hashOf(&world, &.{ raft, ball })));
        const here = water_surface.highest(&world, 3, -7, sea, simulation.scene_time).?;
        for ([_]f32{ here.height, here.normal[0], here.normal[1], here.normal[2] }) |lane| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(lane))));
    }
    // They float, and did not only fall.
    try std.testing.expect(world.getComponent(ball, Transform).?.position[1] > -3);
    return hasher.final();
}

test "a raft and a ball on waves and a tide land on the pinned floats (3D, and the same test in the browser)" {
    const got = try seaHash(.three_d);
    if (got != pinned_sea_three_d) std.debug.print("cross-platform sea, 3D: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_sea_three_d });
    try std.testing.expectEqual(pinned_sea_three_d, got);
}

test "a raft and a ball on waves and a tide land on the pinned floats (2D, and the same test in the browser)" {
    const got = try seaHash(.two_d);
    if (got != pinned_sea_two_d) std.debug.print("cross-platform sea, 2D: hash 0x{x} (pinned 0x{x})\n", .{ got, pinned_sea_two_d });
    try std.testing.expectEqual(pinned_sea_two_d, got);
}

/// A fighter whose arm is pushed and swings back into its clip, then is knocked
/// over a fox that falls beside it; both lie, get up by themselves and stand. A
/// second fighter is shoved and keeps its feet by its own strength. The bodies
/// are fitted to them, so what the fitting rounds is in it as well.
fn fallsHash(told: *[12]u64) !u64 {
    var world = World.init(allocator);
    defer world.deinit();
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, components.RigidBody, .{ .motion = .static });
    try world.setComponent(ground, components.Collider, .{ .shape = .plane });
    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    // The browser's run of this test has no files.
    for ([_]Who{ .fighter, .fox }) |who| try who.put(&library);
    var heroes: [3]u32 = undefined;
    var models: [3]u32 = undefined;
    for ([_]Who{ .fighter, .fox, .fighter }, [_]math.Vec{ math.vec3(0, 0, 0), math.vec3(0.4, 0, 1.4), math.vec3(3, 0, 0) }, &heroes, &models) |who, feet, *hero, *model| {
        hero.* = try world.createNamedEntity("Hero");
        model.* = try who.stand(&world, hero.*, feet);
        world.getComponentMut(model.*, components.Ragdoll).?.get_up_after = 0.5;
    }
    try world.setComponent(models[2], components.ActiveRagdoll, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    var hasher = std.hash.Wyhash.init(0);
    var fell: [3]bool = @splat(false);
    for (0..720) |step| {
        simulation.useModels(&library);
        simulation.sync(&world);
        const pushes = [_]struct { at: usize, who: usize, part: []const u8, impulse: math.Vec }{
            .{ .at = 10, .who = 0, .part = "left arm", .impulse = math.vec3(4, 1, 12) },
            .{ .at = 60, .who = 1, .part = "left leg", .impulse = math.vec3(210, 30, -110) },
            .{ .at = 64, .who = 0, .part = "chest", .impulse = math.vec3(60, 20, 380) },
            .{ .at = 90, .who = 2, .part = "chest", .impulse = math.vec3(-30, 0, 60) },
        };
        for (pushes) |push| {
            if (push.at != step) continue;
            const character = ragdoll_control.of(&world, &library, models[push.who]).?;
            _ = ragdoll_control.push(&world, simulation, &character, .{ .impulse = push.impulse, .part = character.partNamed(push.part).? });
        }
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        animation_system.tickWith(&world, .{ .library = &library }, physics.fixed_dt);

        for (models, heroes, 0..) |model, hero, index| {
            const ragdoll = world.getComponent(model, components.Ragdoll).?;
            if (ragdoll.state == .limp) fell[index] = true;
            hashLanes(&hasher, 3, world.getComponent(hero, Transform).?.position);
            hashLanes(&hasher, 3, ragdoll.position);
            hashLanes(&hasher, 4, ragdoll.rotation);
            for (ragdoll.joints[0..ragdoll.joint_count]) |joint| hashLanes(&hasher, 4, joint.turn);
            const record = simulation.backend.three_d.skeletons.find(model) orelse continue;
            for (record.places[0..record.entry.plan.count]) |place| {
                hashLanes(&hasher, 3, place.at);
                hashLanes(&hasher, 4, place.turn);
            }
        }
        if (step % 60 == 59) told[step / 60] = hasher.final();
    }
    try std.testing.expectEqual([3]bool{ true, true, false }, fell);
    for (models) |model| try std.testing.expectEqual(components.RagdollState.animated, world.getComponent(model, components.Ragdoll).?.state);
    return hasher.final();
}

/// The first `count` lanes, bit for bit: a position has three.
fn hashLanes(hasher: *std.hash.Wyhash, count: usize, lanes: [4]f32) void {
    for (lanes[0..count]) |lane| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(lane))));
}

test "characters that fall, lie and get up land on the pinned floats (and the same test in the browser)" {
    var told: [12]u64 = undefined;
    const got = try fallsHash(&told);
    if (got != pinned_falls) {
        std.debug.print("cross-platform falls: hash 0x{x} (pinned 0x{x}); after each second:", .{ got, pinned_falls });
        for (told) |so_far| std.debug.print(" {x}", .{so_far});
        std.debug.print("\n", .{});
    }
    try std.testing.expectEqual(pinned_falls, got);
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
