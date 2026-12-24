//! Regression tests for Stream 1 physics upgrades across both 3D (Jolt) and 2D (Box2D):
//! - Rope max_segments (32) OOB fix
//! - Filtered spatial queries (`raycastFiltered`, `raycastAll`, `sphereCast`, `overlapSphere`, `overlapBox`)
//! - Dynamics (`applyForce`, `applyTorque`, `applyAngularImpulse`, `setAngularVelocity`, `teleport`, `shiftBody` on characters)
//! - Mid-play `RigidBody.mass` retuning and `RigidBody.ccd` anti-tunnelling
//! - 2D/3D `CharacterBody` ceiling, trigger-skip, one-way platform pass-through, dynamic crate pushing, and `wallInfo`
//! - 2D joint in-place motor retuning (no rest-pose reset)
//! - `CollisionEvent.is_trigger` and `Grab` skipping triggers
//! - `PlayerController` custom gravity and first-person child camera pitch
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const physics = @import("physics.zig");
const ropes = @import("ropes.zig");
const layers = @import("layers.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const PhysicsWorld = physics.PhysicsWorld;
const Engine = physics.Engine;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const Joint = components.Joint;

const engines = [_]Engine{ .three_d, .two_d };

test "rope with max_segments (32) builds and winches without panicking" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const hook = try world.createNamedEntity("Hook");
    try world.setComponent(hook, Transform, .{ .position = math.vec3(0, 10, 0) });
    try world.setComponent(hook, components.Rope, .{
        .segments = ropes.max_segments,
        .length = 6.0,
        .enabled = true,
    });

    var state = ropes.State.init(std.testing.allocator);
    defer state.deinit();

    ropes.beforeSync(&state, &world, physics.fixed_dt);
    const rope = world.getComponent(hook, components.Rope).?;
    try expect(rope.built);
    try expectEqual(@as(u8, ropes.max_segments), rope.segment_count);
}

test "a query for walls sees only what no force moves, and a door the game moves is one" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const simulation = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();
        const things = [_]struct { []const u8, ?components.MotionType }{ .{ "Crate", .dynamic }, .{ "Guard", null }, .{ "Door", .kinematic }, .{ "Wall", .static } };
        var made: [things.len]u32 = undefined;
        for (things, &made, 1..) |thing, *entity, place| {
            entity.* = try world.createNamedEntity(thing[0]);
            try world.setComponent(entity.*, Transform, .{ .position = math.vec3(@floatFromInt(place * 3), 0, 0) });
            if (thing[1]) |motion| {
                try world.setComponent(entity.*, RigidBody, .{ .motion = motion, .gravity_scale = 0 });
                try world.setComponent(entity.*, Collider, .{ .size = math.vec3(0.5, 1, 1) });
            } else try world.setComponent(entity.*, CharacterBody, .{});
        }
        simulation.sync(&world);

        const start = math.vec3(0, 0, 0);
        const along = math.vec3(1, 0, 0);
        try expectEqual(made[0], simulation.raycastFiltered(start, along, 20, .{}).?.entity);
        try expectEqual(made[2], simulation.raycastFiltered(start, along, 20, .{ .walls_only = true }).?.entity);
        try expectEqual(made[3], simulation.raycastFiltered(start, along, 20, .{ .walls_only = true, .ignore = &.{made[2]} }).?.entity);
        try expectEqual(made[2], simulation.sphereCast(start, 0.2, along, 20, .{ .walls_only = true }).?.entity);
        var found: [8]u32 = undefined;
        try expectEqual(@as(usize, 2), simulation.overlapBox(math.vec3(8, 0, 0), math.vec3(8, 2, 2), math.qidentity, .{ .walls_only = true }, &found));
        try std.testing.expectEqualSlices(u32, made[2..], found[0..2]);
    }
}

test "a body's box is round its shape as it stands, in both engines, and what is no solid body has none" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const simulation = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();
        // Two metres by half a metre, from its place on; a quarter turn round z
        // stands it up.
        const plank = try world.createNamedEntity("Plank");
        const half = std.math.sqrt1_2;
        try world.setComponent(plank, Transform, .{ .position = math.vec3(3, 5, 1), .rotation = .{ 0, 0, half, half } });
        try world.setComponent(plank, RigidBody, .{ .motion = .static });
        try world.setComponent(plank, Collider, .{ .size = math.vec3(1, 0.25, 0.5), .offset = math.vec3(1, 0, 0) });
        const zone = try world.createNamedEntity("Zone");
        try world.setComponent(zone, Transform, .{ .position = math.vec3(9, 0, 0) });
        try world.setComponent(zone, RigidBody, .{ .motion = .static, .is_trigger = true });
        try world.setComponent(zone, Collider, .{});
        const guard = try world.createNamedEntity("Guard");
        try world.setComponent(guard, Transform, .{ .position = math.vec3(-9, 0, 0) });
        try world.setComponent(guard, CharacterBody, .{});
        simulation.sync(&world);

        const box = simulation.bodyBox(plank).?;
        // The flat engine's bodies have no depth.
        const deep: f32 = if (engine == .three_d) 0.5 else 0;
        for (box.min, [3]f32{ 2.75, 5, 1 - deep }) |found, wanted| try expectApprox(wanted, found, 0.06);
        for (box.max, [3]f32{ 3.25, 7, 1 + deep }) |found, wanted| try expectApprox(wanted, found, 0.06);
        for ([_]u32{ zone, guard, try world.createEntity() }) |other| try expect(simulation.bodyBox(other) == null);
    }
}

test "spatial queries filter triggers, layers, ignores, and characters in both engines" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();

        const simulation = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();

        const matrix = layers.fromManifest(std.testing.allocator, "{\"collision\":{\"layers\":[\"enemy\",\"prop\"]}}");
        const enemy_layer = matrix.indexOf("enemy").?;
        const prop_layer = matrix.indexOf("prop").?;
        simulation.configure("", matrix);

        // Trigger volume at x = 2, solid enemy box at x = 5, solid prop box at x = 8.
        const trigger = try world.createNamedEntity("Trigger");
        try world.setComponent(trigger, Transform, .{ .position = math.vec3(2, 0, 0) });
        try world.setComponent(trigger, RigidBody, .{ .motion = .static, .is_trigger = true });
        try world.setComponent(trigger, Collider, .{ .shape = .box, .size = math.vec3(0.5, 1, 1) });

        const enemy = try world.createNamedEntity("Enemy");
        try world.setComponent(enemy, Transform, .{ .position = math.vec3(5, 0, 0) });
        try world.setComponent(enemy, RigidBody, .{ .motion = .static });
        var enemy_col = Collider{ .shape = .box, .size = math.vec3(0.5, 1, 1) };
        @memcpy(enemy_col.layer[0.."enemy".len], "enemy");
        enemy_col.layer_len = "enemy".len;
        try world.setComponent(enemy, Collider, enemy_col);

        const prop = try world.createNamedEntity("Prop");
        try world.setComponent(prop, Transform, .{ .position = math.vec3(8, 0, 0) });
        try world.setComponent(prop, RigidBody, .{ .motion = .static });
        var prop_col = Collider{ .shape = .box, .size = math.vec3(0.5, 1, 1) };
        @memcpy(prop_col.layer[0.."prop".len], "prop");
        prop_col.layer_len = "prop".len;
        try world.setComponent(prop, Collider, prop_col);

        simulation.sync(&world);

        // Default raycast skips the trigger and hits the enemy at x = 5.
        const default_hit = simulation.raycast(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 20) orelse return error.TestUnexpectedResult;
        try expectEqual(enemy, default_hit.entity);

        // With include_triggers = true, hits the trigger first.
        const trigger_hit = simulation.raycastFiltered(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 20, .{
            .include_triggers = true,
        }) orelse return error.TestUnexpectedResult;
        try expectEqual(trigger, trigger_hit.entity);

        // Filtering by prop layer skips enemy and hits prop.
        const prop_mask: u32 = @as(u32, 1) << @intCast(prop_layer);
        const prop_hit = simulation.raycastFiltered(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 20, .{
            .layer_mask = prop_mask,
        }) orelse return error.TestUnexpectedResult;
        try expectEqual(prop, prop_hit.entity);

        // Ignoring enemy hits prop.
        const ignore_hit = simulation.raycastFiltered(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 20, .{
            .ignore = &.{enemy},
        }) orelse return error.TestUnexpectedResult;
        try expectEqual(prop, ignore_hit.entity);

        // raycastAll collects both enemy and prop in ascending distance order.
        var all_hits: [8]physics.RaycastHit = undefined;
        const all_count = simulation.raycastAll(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 20, .{}, &all_hits);
        try expectEqual(@as(usize, 2), all_count);
        try expectEqual(enemy, all_hits[0].entity);
        try expectEqual(prop, all_hits[1].entity);
        try expect(all_hits[0].distance < all_hits[1].distance);

        // sphereCast offset above Y = 1.25 misses a zero-width ray, but a radius-0.5 sphere catches enemy.
        try expect(simulation.raycast(math.vec3(0, 1.3, 0), math.vec3(1, 0, 0), 20) == null);
        const sweep_hit = simulation.sphereCast(math.vec3(0, 1.3, 0), 0.5, math.vec3(1, 0, 0), 20, .{}) orelse return error.TestUnexpectedResult;
        try expectEqual(enemy, sweep_hit.entity);

        // overlapSphere around enemy finds enemy (and skips trigger unless asked).
        var found: [8]u32 = undefined;
        const sphere_count = simulation.overlapSphere(math.vec3(3.5, 0, 0), 2.5, .{}, &found);
        try expectEqual(@as(usize, 1), sphere_count);
        try expectEqual(enemy, found[0]);

        const sphere_with_triggers = simulation.overlapSphere(math.vec3(3.5, 0, 0), 2.5, .{ .include_triggers = true }, &found);
        try expectEqual(@as(usize, 2), sphere_with_triggers);

        // overlapBox over enemy & prop with enemy layer mask finds only enemy.
        const enemy_mask: u32 = @as(u32, 1) << @intCast(enemy_layer);
        const box_count = simulation.overlapBox(math.vec3(6.5, 0, 0), math.vec3(3.0, 2.0, 2.0), math.qidentity, .{
            .layer_mask = enemy_mask,
        }, &found);
        try expectEqual(@as(usize, 1), box_count);
        try expectEqual(enemy, found[0]);
    }
}

test "dynamics forces, torques, angular velocity, teleport, mass retune and CCD work in both engines" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();

        const simulation = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();

        // Gravity get/set roundtrip.
        simulation.setGravity(math.vec3(0, -15, 0));
        try expectApprox(@as(f32, -15), simulation.getGravity()[1], 1e-4);
        simulation.setGravity(math.vec3(0, 0, 0));

        const body = try world.createNamedEntity("Crate");
        try world.setComponent(body, Transform, .{ .position = math.vec3(0, 0, 0) });
        try world.setComponent(body, RigidBody, .{ .motion = .dynamic, .mass = 2.0, .linear_damping = 0, .angular_damping = 0 });
        try world.setComponent(body, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });

        simulation.sync(&world);

        // applyForce & applyTorque move and spin the body.
        try expect(simulation.applyForce(body, math.vec3(20, 0, 0)));
        try expect(simulation.applyTorque(body, math.vec3(0, 0, 5)));
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        try expect(simulation.getVelocity(body).?[0] > 0.1);
        try expect(simulation.getAngularVelocity(body).?[2] > 0.01);

        // setAngularVelocity + getAngularVelocity.
        try expect(simulation.setAngularVelocity(body, math.vec3(0, 0, 3.0)));
        try expectApprox(@as(f32, 3.0), simulation.getAngularVelocity(body).?[2], 0.05);

        // teleport immediately moves a dynamic body even though sync ignores Transform edits on dynamics.
        try expect(simulation.teleport(body, math.vec3(12, 4, 0), null));
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        const pos = world.getComponent(body, Transform).?.position;
        try expect(pos[0] > 11.5);
        try expectApprox(@as(f32, 4.0), pos[1], 0.2);

        // Mid-play mass retune: increase mass 10x, then same impulse causes ~10x smaller delta-v.
        try expect(simulation.setVelocity(body, math.vec3_zero));
        world.getComponentMut(body, RigidBody).?.mass = 20.0;
        simulation.sync(&world);
        try expect(simulation.applyImpulse(body, math.vec3(20, 0, 0)));
        const heavy_vx = simulation.getVelocity(body).?[0];
        try expectApprox(@as(f32, 1.0), heavy_vx, 0.15);

        // CCD: a fast bullet (180 m/s = 3 m/step) with ccd=true does NOT tunnel through a 0.12 m thin wall.
        const wall = try world.createNamedEntity("ThinWall");
        try world.setComponent(wall, Transform, .{ .position = math.vec3(50, 0, 0) });
        try world.setComponent(wall, RigidBody, .{ .motion = .static });
        try world.setComponent(wall, Collider, .{ .shape = .box, .size = math.vec3(0.06, 5, 5) });

        const bullet = try world.createNamedEntity("Bullet");
        try world.setComponent(bullet, Transform, .{ .position = math.vec3(48, 0, 0) });
        try world.setComponent(bullet, RigidBody, .{ .motion = .dynamic, .mass = 0.1, .ccd = true, .restitution = 0.1 });
        try world.setComponent(bullet, Collider, .{ .shape = .sphere, .radius = 0.1 });

        simulation.sync(&world);
        try expect(simulation.setVelocity(bullet, math.vec3(180, 0, 0)));
        for (0..10) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
        }
        try expect(world.getComponent(bullet, Transform).?.position[0] < 50.1);
    }
}

test "characters honor ceilings, skip triggers, pass up through one-way platforms, report walls, and shiftBody works" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();

        const simulation = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();

        // Floor at y = 0 (top at 0.5).
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0) });
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 5) });

        // Invisible trigger hovering right above the floor at y = 1.2 (must NOT act as solid wall/floor!).
        const trigger = try world.createNamedEntity("TriggerZone");
        try world.setComponent(trigger, Transform, .{ .position = math.vec3(1.5, 1.2, 0) });
        try world.setComponent(trigger, RigidBody, .{ .motion = .static, .is_trigger = true });
        try world.setComponent(trigger, Collider, .{ .shape = .box, .size = math.vec3(0.5, 1.0, 2.0) });

        // Solid ceiling at y = 4.5 (bottom at 4.0) at x = 0.
        const ceiling = try world.createNamedEntity("Ceiling");
        try world.setComponent(ceiling, Transform, .{ .position = math.vec3(0, 4.5, 0) });
        try world.setComponent(ceiling, RigidBody, .{ .motion = .static });
        try world.setComponent(ceiling, Collider, .{ .shape = .box, .size = math.vec3(2, 0.5, 2) });

        // Solid wall at x = -2.5 (right face at -2.0).
        const wall = try world.createNamedEntity("Wall");
        try world.setComponent(wall, Transform, .{ .position = math.vec3(-2.5, 2, 0) });
        try world.setComponent(wall, RigidBody, .{ .motion = .static });
        try world.setComponent(wall, Collider, .{ .shape = .box, .size = math.vec3(0.5, 3, 2) });

        // One-way platform at x = 6, y = 2.0 (top at 2.1).
        const platform = try world.createNamedEntity("OneWay");
        try world.setComponent(platform, Transform, .{ .position = math.vec3(6, 2.0, 0) });
        try world.setComponent(platform, RigidBody, .{ .motion = .static });
        try world.setComponent(platform, Collider, .{
            .shape = .box,
            .size = math.vec3(2, 0.1, 2),
            .one_way = true,
            .one_way_normal = math.vec3(0, 1, 0),
        });

        const hero = try world.createNamedEntity("Hero");
        try world.setComponent(hero, Transform, .{ .position = math.vec3(0, 1.5, 0) });
        try world.setComponent(hero, CharacterBody, .{ .radius = 0.4, .height = 1.8 });

        simulation.sync(&world);
        for (0..20) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
        }
        try expect(simulation.isGrounded(hero).?);

        // 1. Ceiling stops upward jump (hero capsule half_height = 0.9, ceiling bottom = 4.0 -> center <= 3.15).
        try expect(simulation.jump(hero, 15.0));
        var max_y: f32 = 0;
        for (0..30) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
            max_y = @max(max_y, world.getComponent(hero, Transform).?.position[1]);
        }
        try expect(max_y < 3.3);

        // 2. Walk left into the wall and verify wallInfo reports it.
        try expect(simulation.move(hero, math.vec3(-6, 0, 0)));
        var saw_wall = false;
        for (0..45) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
            if (simulation.wallInfo(hero)) |info| {
                if (info.touching and info.entity == wall and info.normal[0] > 0.5) saw_wall = true;
            }
        }
        try expect(saw_wall);

        // 3. Walk right straight through the trigger volume without stopping.
        try expect(simulation.move(hero, math.vec3(6, 0, 0)));
        var saw_trigger_event = false;
        for (0..60) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
            for (simulation.events()) |event| {
                if (event.is_trigger and (event.a == trigger or event.b == trigger)) saw_trigger_event = true;
            }
        }
        try expect(world.getComponent(hero, Transform).?.position[0] > 2.5);
        try expect(saw_trigger_event);

        // 4. shiftBody moves CharacterBody directly (used by state_sync reconciliation).
        const before_shift = world.getComponent(hero, Transform).?.position[0];
        try expect(simulation.shiftBody(hero, math.vec3(0.5, 0, 0)));
        simulation.writeBack(&world);
        try expectApprox(before_shift + 0.5, world.getComponent(hero, Transform).?.position[0], 0.05);

        // 5. Teleport beneath one-way platform at x = 6, jump up through it, and land on top!
        try expect(simulation.move(hero, math.vec3_zero));
        try expect(simulation.teleport(hero, math.vec3(6, 1.45, 0), null));
        world.getComponentMut(hero, Transform).?.position = math.vec3(6, 1.45, 0);
        simulation.sync(&world);
        for (0..10) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
        }
        try expect(simulation.jump(hero, 7.0));
        for (0..100) |_| {
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&world);
        }
        const landed_y = world.getComponent(hero, Transform).?.position[1];
        // Platform top is y = 2.1, character half_height = 0.9 -> landed center ~ 3.0!
        try expect(landed_y > 2.7);
        try expect(simulation.isGrounded(hero).?);
        try expectEqual(platform, simulation.groundInfo(hero).?.entity);
    }
}

test "what is added to a character's velocity leaves the move and the jump the game asked for, and a falling one falls faster, in both engines" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const simulation = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -0.5, 0) });
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 5) });
        const hero = try world.createNamedEntity("Hero");
        try world.setComponent(hero, Transform, .{ .position = math.vec3(0, 0.95, 0) });
        try world.setComponent(hero, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
        simulation.sync(&world);
        for (0..20) |_| simulation.step(physics.fixed_dt);

        try expect(simulation.move(hero, math.vec3(3, 0, 0)));
        try expect(simulation.jump(hero, 5));
        try expect(simulation.addVelocity(hero, math.vec3(0.01, 0.01, 0)));
        simulation.step(physics.fixed_dt);
        const jumping = simulation.getVelocity(hero).?;
        try expectApprox(3.01, jumping[0], 0.001);
        try expectApprox(5.01, jumping[1], 0.2);

        try expect(simulation.addVelocity(hero, math.vec3(0, -2, 0)));
        simulation.step(physics.fixed_dt);
        try expectApprox(jumping[1] - 2, simulation.getVelocity(hero).?[1], 0.2);
        try expect(!simulation.addVelocity(floor, math.vec3(1, 0, 0)));
    }
}

test "2D character pushes a dynamic crate horizontally" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const simulation = try PhysicsWorld.createWith(std.testing.allocator, .two_d);
    defer simulation.destroy();

    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 1) });

    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(1.5, 0.5, 0) });
    try world.setComponent(crate, RigidBody, .{ .motion = .dynamic, .mass = 2.0, .friction = 0.2 });
    try world.setComponent(crate, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });

    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Transform, .{ .position = math.vec3(0, 0.95, 0) });
    try world.setComponent(hero, CharacterBody, .{ .radius = 0.4, .height = 1.8 });

    simulation.sync(&world);
    try expect(simulation.move(hero, math.vec3(5, 0, 0)));
    for (0..45) |_| {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    try expect(world.getComponent(crate, Transform).?.position[0] > 2.0);
}

test "2D hinge motor retunes in place without resetting its rest pose" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const simulation = try PhysicsWorld.createWith(std.testing.allocator, .two_d);
    defer simulation.destroy();
    simulation.setGravity(math.vec3_zero);

    const door = try world.createNamedEntity("Door");
    try world.setComponent(door, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(door, RigidBody, .{ .motion = .dynamic, .mass = 1.0 });
    try world.setComponent(door, Collider, .{ .shape = .box, .size = math.vec3(1.0, 0.2, 0.2) });
    try world.setComponent(door, Joint, .{
        .kind = .hinge,
        .anchor = math.vec3(-1.0, 0, 0),
        .motor = .velocity,
        .motor_target = 180,
        .motor_max_force = 200,
    });

    simulation.sync(&world);
    for (0..20) |_| {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    const angle_before = world.getComponent(door, Joint).?.value;
    try expect(@abs(angle_before) > 15.0);

    // Change motor target mid-play: if the joint were destroyed & rebuilt, its
    // reported angle would snap back to 0!
    world.getComponentMut(door, Joint).?.motor_target = 90;
    simulation.sync(&world);
    simulation.step(physics.fixed_dt);
    simulation.writeBack(&world);
    const angle_after = world.getComponent(door, Joint).?.value;
    try expect(@abs(angle_after) > 15.0);
}

test "PlayerController honors custom gravity and pitches a first-person child camera" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var bus = components.EventBus.init(std.testing.allocator);
    defer bus.deinit();

    const player = try world.createNamedEntity("Player");
    try world.setComponent(player, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(player, CharacterBody, .{ .grounded = true });
    try world.setComponent(player, components.PlayerController, .{
        .preset = .first_person,
        .jump_height = 2.0,
        .look_sensitivity = 90.0,
    });

    const eye = try world.createNamedEntity("EyeCamera");
    try world.setComponent(eye, Transform, .{ .position = math.vec3(0, 0.7, 0) });
    const CameraComponent = @import("../components/camera.zig").CameraComponent;
    try world.setComponent(eye, CameraComponent, .{});
    try world.setParent(eye, player);

    const State = struct {
        last_jump: f32 = 0,
        fn move(_: *anyopaque, _: u32, _: [4]f32) bool {
            return true;
        }
        fn jump(raw: *anyopaque, _: u32, speed: f32) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.last_jump = speed;
            return true;
        }
        fn down(_: *anyopaque, action: []const u8) bool {
            return std.mem.eql(u8, action, "jump");
        }
        fn value(_: *anyopaque, action: []const u8) f32 {
            if (std.mem.eql(u8, action, "LookY")) return 1.0;
            return 0;
        }
    };
    var state = State{};
    var ctx = components.reactions.Context{
        .world = &world,
        .registry = &registry,
        .bus = &bus,
        .input = .{ .ctx = &state, .down = State.down, .value = State.value },
        .physics = .{ .ctx = &state, .move = State.move, .jump = State.jump, .gravity = 25.0 },
    };

    @import("../components/player_controller.zig").tick(&ctx, 0.1);
    // sqrt(2 * 25 * 2) = 10.0 m/s (with hardcoded 9.81 it would have been 6.26 m/s!).
    try expectApprox(@as(f32, 10.0), state.last_jump, 0.01);
    // Child camera rotation should now have non-zero X pitch component.
    const cam_rot = world.getComponent(eye, Transform).?.rotation;
    try expect(@abs(cam_rot[0]) > 0.05);
}

test "a character's slope limit and mass, changed while it runs, hold from the next step" {
    // Standing on a 30 degree slope it may climb; then it may not, and slides.
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const slope = try world.createNamedEntity("Slope");
        try world.setComponent(slope, Transform, .{ .rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), std.math.degreesToRadians(30.0)) });
        try world.setComponent(slope, components.RigidBody, .{ .motion = .static });
        try world.setComponent(slope, components.Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 5) });
        const player = try world.createNamedEntity("Player");
        try world.setComponent(player, Transform, .{ .position = math.vec3(0, 1.8, 0) });
        try world.setComponent(player, components.CharacterBody, .{ .max_slope_deg = 45 });
        const simulation = try physics.PhysicsWorld.createWith(std.testing.allocator, engine);
        defer simulation.destroy();
        stepFrames(simulation, &world, 90);
        const stood = world.getComponent(player, Transform).?.position[0];
        stepFrames(simulation, &world, 30);
        const later = world.getComponent(player, Transform).?.position[0];
        // In 3D one standing still creeps down such a slope, 7 cm a second.
        try std.testing.expectApproxEqAbs(stood, later, 0.06);
        world.getComponentMut(player, components.CharacterBody).?.max_slope_deg = 15;
        stepFrames(simulation, &world, 30);
        try std.testing.expect(world.getComponent(player, Transform).?.position[0] < later - 0.2);
    }
    // On a weightless raft, the heavier it is the faster the raft goes down.
    var sank: [3]f32 = undefined;
    for ([_][2]f32{ .{ 70, 70 }, .{ 70, 700 }, .{ 700, 700 } }, &sank) |mass, *depth| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const raft = try world.createNamedEntity("Raft");
        try world.setComponent(raft, Transform, .{ .position = math.vec3(0, -0.5, 0) });
        try world.setComponent(raft, components.RigidBody, .{ .mass = 2000, .gravity_scale = 0, .lock_rotation = true });
        try world.setComponent(raft, components.Collider, .{ .shape = .box, .size = math.vec3(3, 0.5, 3) });
        const player = try world.createNamedEntity("Player");
        try world.setComponent(player, Transform, .{ .position = math.vec3(0, 0.9, 0) });
        try world.setComponent(player, components.CharacterBody, .{ .mass = mass[0] });
        const simulation = try physics.PhysicsWorld.createWith(std.testing.allocator, .three_d);
        defer simulation.destroy();
        stepFrames(simulation, &world, 1);
        world.getComponentMut(player, components.CharacterBody).?.mass = mass[1];
        stepFrames(simulation, &world, 60);
        depth.* = -0.5 - world.getComponent(raft, Transform).?.position[1];
    }
    try std.testing.expect(sank[2] > sank[0] * 3);
    try std.testing.expectApproxEqRel(sank[2], sank[1], 0.1);
}

fn stepFrames(simulation: *physics.PhysicsWorld, world: *World, frames: usize) void {
    for (0..frames) |_| {
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}
