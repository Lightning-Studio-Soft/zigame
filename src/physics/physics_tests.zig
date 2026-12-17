//! Physics tests. These drive `PhysicsWorld` directly; the
//! end-to-end "play the sandbox and watch it bounce" tests live in
//! `src/ops/ops_tests.zig`, where a whole Session exists.
const std = @import("std");
const physics = @import("physics.zig");
const jolt_world = @import("jolt_world.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const allocator = std.testing.allocator;

test "project physics settings apply saved gravity to both simulation backends" {
    for ([_][]const u8{ "3d", "2d" }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
        const json = try std.fmt.allocPrint(allocator, "{{\"physics\":\"{s}\",\"gravity\":[0,-3,0]}}", .{mode});
        defer allocator.free(json);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = json });
        const simulation = try PhysicsWorld.createForProject(allocator, root_buffer[0..root_len]);
        defer simulation.destroy();
        var world = World.init(allocator);
        defer world.deinit();
        const ball = try world.createNamedEntity("Ball");
        try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 10, 0) });
        try world.setComponent(ball, RigidBody, .{ .linear_damping = 0 });
        try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });
        simulation.sync(&world);
        for (0..60) |_| simulation.step(physics.fixed_dt);
        try std.testing.expectApproxEqAbs(@as(f32, -3), simulation.getVelocity(ball).?[1], 0.01);
    }
}

/// A ground plane at y = 0 plus a dynamic sphere dropped from `height`.
fn bounceScene(world: *World, height: f32, restitution: f32) !struct { ground: u32, ball: u32 } {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static, .restitution = restitution });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, height, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic, .restitution = restitution });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });
    return .{ .ground = ground, .ball = ball };
}

test "a sphere falls, bounces and comes to rest on the ground" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 5.0, 0.5);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 2), simulation.bodyCount());

    var bounces: u32 = 0;
    var descending = false;
    var lowest: f32 = 1000;
    // 3 s at the fixed step, the same shape as the spike that ruled D12.
    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        const velocity = simulation.getVelocity(scene.ball).?;
        if (velocity[1] < -0.5) descending = true;
        if (descending and velocity[1] > 0.5) {
            bounces += 1;
            descending = false;
        }
        const y = world.getComponent(scene.ball, Transform).?.position[1];
        lowest = @min(lowest, y);
    }

    try std.testing.expect(bounces >= 1);
    // Resting on the ground means the centre sits exactly one radius up.
    const resting = world.getComponent(scene.ball, Transform).?.position[1];
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), resting, 1e-3);
    // It never sank through the floor.
    try std.testing.expect(lowest > 0.4);
}

test "a collision event names both entities when the ball lands" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 1.0, 0.2);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);

    var began_pair = false;
    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        for (simulation.events()) |event| {
            if (!event.began) continue;
            const pair = (event.a == scene.ball and event.b == scene.ground) or
                (event.a == scene.ground and event.b == scene.ball);
            if (!pair) continue;
            began_pair = true;
            // The contact is on the ground, pointing up out of it.
            try std.testing.expectApproxEqAbs(@as(f32, 0), event.point[1], 0.1);
            try std.testing.expect(@abs(event.normal[1]) > 0.9);
        }
        if (began_pair) break;
    }
    try std.testing.expect(began_pair);
}

test "restitution changed between syncs takes effect" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 2.0, 0.0);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);

    // A dead ball: no bounce at all.
    var frame: u32 = 0;
    var dead_peak: f32 = 0;
    var landed = false;
    while (frame < 120) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        const y = world.getComponent(scene.ball, Transform).?.position[1];
        if (y < 0.55) landed = true;
        if (landed) dead_peak = @max(dead_peak, y);
    }
    try std.testing.expect(dead_peak < 0.7);

    // Now make both surfaces bouncy and drop it again: same scene, same code
    // path, only the component changed.
    world.getComponentMut(scene.ball, RigidBody).?.restitution = 0.9;
    world.getComponentMut(scene.ground, RigidBody).?.restitution = 0.9;
    world.getComponentMut(scene.ball, Transform).?.position = math.vec3(0, 2, 0);
    simulation.sync(&world);
    // The body keeps its position across a retune, so put it back explicitly.
    _ = simulation.setVelocity(scene.ball, math.vec3_zero);

    // Rebuilding is the only way to move a dynamic body from the ECS, so change
    // the shape signature to force it, then restore the shape.
    world.getComponentMut(scene.ball, Collider).?.radius = 0.5001;
    simulation.sync(&world);

    frame = 0;
    var live_peak: f32 = 0;
    landed = false;
    while (frame < 180) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        const y = world.getComponent(scene.ball, Transform).?.position[1];
        if (y < 0.55) landed = true;
        if (landed) live_peak = @max(live_peak, y);
    }
    try std.testing.expect(live_peak > dead_peak + 0.2);
}

test "a raycast finds the ground below and reports its normal" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 5.0, 0.5);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    simulation.step(physics.fixed_dt);

    const hit = simulation.raycast(math.vec3(0, 3, 0), math.vec3(0, -1, 0), 10).?;
    try std.testing.expectEqual(scene.ground, hit.entity);
    try std.testing.expectApproxEqAbs(@as(f32, 0), hit.point[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1), hit.normal[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 3), hit.distance, 1e-3);

    // Upward from the same point finds the ball, which is still up at ~5 m.
    const above = simulation.raycast(math.vec3(0, 3, 0), math.vec3(0, 1, 0), 10).?;
    try std.testing.expectEqual(scene.ball, above.entity);

    // Nothing within reach, a zero-length direction and a zero distance are all
    // answers, not crashes.
    try std.testing.expect(simulation.raycast(math.vec3(50, 3, 50), math.vec3(0, 1, 0), 10) == null);
    try std.testing.expect(simulation.raycast(math.vec3(0, 3, 0), math.vec3_zero, 10) == null);
    try std.testing.expect(simulation.raycast(math.vec3(0, 3, 0), math.vec3(0, -1, 0), 0) == null);
}

test "impulses and velocity reach dynamic bodies only" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 1.0, 0.0);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);

    try std.testing.expect(simulation.setVelocity(scene.ball, math.vec3(3, 0, 0)));
    try std.testing.expectApproxEqAbs(@as(f32, 3), simulation.getVelocity(scene.ball).?[0], 1e-4);

    // 1 kg, so a 2 N·s impulse adds 2 m/s.
    try std.testing.expect(simulation.applyImpulse(scene.ball, math.vec3(2, 0, 0)));
    try std.testing.expectApproxEqAbs(@as(f32, 5), simulation.getVelocity(scene.ball).?[0], 1e-3);

    // A static body has none of this.
    try std.testing.expect(!simulation.setVelocity(scene.ground, math.vec3(1, 0, 0)));
    try std.testing.expect(!simulation.applyImpulse(scene.ground, math.vec3(1, 0, 0)));
    try std.testing.expect(simulation.getVelocity(scene.ground) == null);
}

test "sync adds, rebuilds and removes bodies as components change" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 3.0, 0.3);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 2), simulation.bodyCount());

    // A Collider without a RigidBody is scenery the simulation ignores.
    const decoration = try world.createNamedEntity("Decoration");
    try world.setComponent(decoration, Transform, .{});
    try world.setComponent(decoration, Collider, .{});
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 2), simulation.bodyCount());

    // Adding the RigidBody brings it in.
    try world.setComponent(decoration, RigidBody, .{ .motion = .static });
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 3), simulation.bodyCount());
    try std.testing.expect(simulation.hasBody(decoration));

    // Removing the Collider takes it back out.
    world.removeComponent(decoration, Collider);
    simulation.sync(&world);
    try std.testing.expect(!simulation.hasBody(decoration));

    // Destroying the entity removes its body too.
    world.destroyEntity(scene.ball);
    simulation.sync(&world);
    try std.testing.expect(!simulation.hasBody(scene.ball));
    try std.testing.expectEqual(@as(usize, 1), simulation.bodyCount());

    // And reset clears everything, leaving the world rebuildable.
    simulation.reset();
    try std.testing.expectEqual(@as(usize, 0), simulation.bodyCount());
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 1), simulation.bodyCount());
}

test "a reborn id, destroyed and handed out again between two syncs, gets a body of its own, at rest where it is put" {
    for ([_]bool{ false, true }) |two_d| {
        var world = World.init(allocator);
        defer world.deinit();
        const rock = try world.createNamedEntity("Rock");
        try world.setComponent(rock, Transform, .{ .position = math.vec3(0, 5, 0) });
        try world.setComponent(rock, RigidBody, .{});
        try world.setComponent(rock, Collider, .{ .shape = .sphere, .radius = 0.5 });

        const simulation = try PhysicsWorld.createWith(allocator, if (two_d) .two_d else .three_d);
        defer simulation.destroy();
        simulation.sync(&world);
        // Half a second of falling.
        stepFor(simulation, &world, 30);
        try std.testing.expect(simulation.getVelocity(rock).?[1] < -3);

        // In one frame the rock goes and a crate of the same shape takes its id.
        world.destroyEntity(rock);
        const crate = try world.createNamedEntity("Crate");
        try std.testing.expectEqual(rock, crate);
        try world.setComponent(crate, Transform, .{ .position = math.vec3(4, 9, 0) });
        try world.setComponent(crate, RigidBody, .{});
        try world.setComponent(crate, Collider, .{ .shape = .sphere, .radius = 0.5 });
        simulation.sync(&world);
        try std.testing.expectApproxEqAbs(@as(f32, 0), simulation.getVelocity(crate).?[1], 1e-6);
        stepFor(simulation, &world, 1);
        const position = world.getComponent(crate, Transform).?.position;
        try std.testing.expectApproxEqAbs(@as(f32, 4), position[0], 1e-3);
        try std.testing.expect(position[1] > 8.9);
    }
}

test "gravity_scale zero makes a body hover" {
    var world = World.init(allocator);
    defer world.deinit();

    const floater = try world.createNamedEntity("Floater");
    try world.setComponent(floater, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setComponent(floater, RigidBody, .{ .gravity_scale = 0 });
    try world.setComponent(floater, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);

    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    try std.testing.expectApproxEqAbs(
        @as(f32, 4),
        world.getComponent(floater, Transform).?.position[1],
        1e-3,
    );
}

test "a kinematic body follows its Transform instead of gravity" {
    var world = World.init(allocator);
    defer world.deinit();

    const platform = try world.createNamedEntity("Platform");
    try world.setComponent(platform, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(platform, RigidBody, .{ .motion = .kinematic });
    try world.setComponent(platform, Collider, .{ .size = math.vec3(2, 0.1, 2) });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    simulation.step(physics.fixed_dt);
    simulation.writeBack(&world);
    // Write-back skips it, so the Transform is exactly where it was put.
    try std.testing.expectApproxEqAbs(
        @as(f32, 1),
        world.getComponent(platform, Transform).?.position[1],
        1e-6,
    );

    // Moving the Transform moves the body.
    world.getComponentMut(platform, Transform).?.position = math.vec3(5, 2, 0);
    simulation.sync(&world);
    const hit = simulation.raycast(math.vec3(5, 4, 0), math.vec3(0, -1, 0), 10);
    try std.testing.expect(hit != null);
    try std.testing.expectEqual(platform, hit.?.entity);
}

test "a trigger reports contacts without pushing anything" {
    var world = World.init(allocator);
    defer world.deinit();

    // A sensor volume the ball falls straight through.
    const zone = try world.createNamedEntity("Zone");
    try world.setComponent(zone, Transform, .{ .position = math.vec3(0, 2, 0) });
    try world.setComponent(zone, RigidBody, .{ .motion = .static, .is_trigger = true });
    try world.setComponent(zone, Collider, .{ .size = math.vec3(2, 0.5, 2) });

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 5, 0) });
    try world.setComponent(ball, RigidBody, .{});
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);

    var entered = false;
    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        for (simulation.events()) |event| {
            if (event.began and (event.a == zone or event.b == zone)) entered = true;
        }
    }
    try std.testing.expect(entered);
    // It kept falling: a trigger never stops anything.
    try std.testing.expect(world.getComponent(ball, Transform).?.position[1] < 0);
}

test "the collider offset moves the shape, not the entity" {
    var world = World.init(allocator);
    defer world.deinit();

    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    // The sphere's shape sits 2 m below the entity origin, so the entity comes
    // to rest 2 m above the resting height of the shape.
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 6, 0) });
    try world.setComponent(ball, RigidBody, .{ .restitution = 0, .lock_rotation = true });
    try world.setComponent(ball, Collider, .{
        .shape = .sphere,
        .radius = 0.5,
        .offset = math.vec3(0, -2, 0),
    });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);

    var frame: u32 = 0;
    while (frame < 240) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    try std.testing.expectApproxEqAbs(
        @as(f32, 2.5),
        world.getComponent(ball, Transform).?.position[1],
        1e-2,
    );
}

test "two physics worlds can exist one after another" {
    // The Jolt globals are reference counted; a leak or a double-free here would
    // take down the next test that touches physics.
    var index: u32 = 0;
    while (index < 3) : (index += 1) {
        const simulation = try PhysicsWorld.create(allocator);
        simulation.destroy();
    }
    const first = try PhysicsWorld.create(allocator);
    defer first.destroy();
    const second = try PhysicsWorld.create(allocator);
    defer second.destroy();
    try std.testing.expectEqual(@as(usize, 0), first.bodyCount());
    try std.testing.expectEqual(@as(usize, 0), second.bodyCount());
}

// ─── CharacterBody (docs/PHYSICS.md → "CharacterBody") ──────────────────────

/// A flat world with a character standing on it. The capsule is centred on the
/// entity, so a default 1.8 m character rests with its origin at 0.9.
fn characterScene(world: *World, body: CharacterBody) !struct { ground: u32, hero: u32 } {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Transform, .{ .position = math.vec3(0, resting_height, 0) });
    try world.setComponent(hero, CharacterBody, body);
    return .{ .ground = ground, .hero = hero };
}

/// Half of the default `CharacterBody.height`.
const resting_height: f32 = 0.9;

fn stepFor(simulation: *PhysicsWorld, world: *World, frames: u32) void {
    var frame: u32 = 0;
    while (frame < frames) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}

test "a character falls to the ground and rests at half its height" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{});
    // Start it in the air, so resting is something the solver found, not the
    // position it was given.
    world.getComponentMut(scene.hero, Transform).?.position = math.vec3(0, 3, 0);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 1), simulation.characterCount());
    try std.testing.expectEqual(@as(usize, 1), simulation.bodyCount());
    try std.testing.expect(simulation.hasCharacter(scene.hero));
    try std.testing.expectEqual(false, simulation.isGrounded(scene.hero).?);

    stepFor(simulation, &world, 180);
    try std.testing.expectApproxEqAbs(
        resting_height,
        world.getComponent(scene.hero, Transform).?.position[1],
        1e-3,
    );
    try std.testing.expectEqual(true, simulation.isGrounded(scene.hero).?);
    // At rest it stays at rest: no sinking, no jitter.
    stepFor(simulation, &world, 60);
    try std.testing.expectApproxEqAbs(
        resting_height,
        world.getComponent(scene.hero, Transform).?.position[1],
        1e-3,
    );
    // Nothing else answers to the character calls.
    try std.testing.expect(simulation.isGrounded(scene.ground) == null);
    try std.testing.expect(!simulation.move(scene.ground, math.vec3(1, 0, 0)));
    try std.testing.expect(!simulation.jump(scene.ground, 5));
}

test "move walks a character at the speed it was given" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    stepFor(simulation, &world, 30);

    try std.testing.expect(simulation.move(scene.hero, math.vec3(6, 0, 0)));
    stepFor(simulation, &world, 60);
    // One second at 6 m/s, on flat ground, is six metres.
    const walked = world.getComponent(scene.hero, Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 6), walked[0], 0.05);
    try std.testing.expectApproxEqAbs(resting_height, walked[1], 1e-3);
    // `move` is sticky, and asking for zero stops.
    try std.testing.expect(simulation.move(scene.hero, math.vec3_zero));
    stepFor(simulation, &world, 60);
    try std.testing.expectApproxEqAbs(
        walked[0],
        world.getComponent(scene.hero, Transform).?.position[0],
        0.05,
    );
    // `velocity` reads the character, not a body: it has none.
    try std.testing.expect(simulation.getVelocity(scene.hero) != null);
}

test "jump leaves the ground and grounded flips false then true again" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    stepFor(simulation, &world, 30);
    try std.testing.expectEqual(true, simulation.isGrounded(scene.hero).?);

    try std.testing.expect(simulation.jump(scene.hero, 7));
    var airborne = false;
    var landed = false;
    var apex: f32 = -1000;
    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        apex = @max(apex, world.getComponent(scene.hero, Transform).?.position[1]);
        const grounded = simulation.isGrounded(scene.hero).?;
        if (!grounded) airborne = true;
        if (airborne and grounded) {
            landed = true;
            break;
        }
    }
    try std.testing.expect(airborne);
    try std.testing.expect(landed);
    // 7 m/s up under 9.81 m/s² is about 2.5 m of height.
    try std.testing.expect(apex > resting_height + 2.0);
    try std.testing.expectApproxEqAbs(
        resting_height,
        world.getComponent(scene.hero, Transform).?.position[1],
        1e-3,
    );
}

test "a character walks up a step but not a wall" {
    // The same scene twice: the only difference is how tall the block is, and
    // `step_height` is 0.3.
    const heights = [_]f32{ 0.2, 1.0 };
    var reached: [2]f32 = undefined;
    for (heights, 0..) |ledge, index| {
        var world = World.init(allocator);
        defer world.deinit();
        const scene = try characterScene(&world, .{});

        const block = try world.createNamedEntity("Block");
        try world.setComponent(block, Transform, .{ .position = math.vec3(3, ledge * 0.5, 0) });
        try world.setComponent(block, RigidBody, .{ .motion = .static });
        try world.setComponent(block, Collider, .{ .size = math.vec3(1.5, ledge * 0.5, 2) });

        const simulation = try PhysicsWorld.create(allocator);
        defer simulation.destroy();
        simulation.sync(&world);
        _ = simulation.move(scene.hero, math.vec3(3, 0, 0));
        stepFor(simulation, &world, 180);
        reached[index] = world.getComponent(scene.hero, Transform).?.position[0];
    }
    // The 0.2 m step is climbed and walked over; the block's far edge is at 4.5.
    try std.testing.expect(reached[0] > 4.5);
    // The 1 m wall stops it at the near face (1.5) plus its own radius.
    try std.testing.expect(reached[1] < 2.0);
}

test "lock_2d keeps a character on its plane" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{ .lock_2d = true });
    world.getComponentMut(scene.hero, Transform).?.position = math.vec3(0, resting_height, 2);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    // Ask for depth as well as sideways motion; only sideways happens.
    _ = simulation.move(scene.hero, math.vec3(2, 0, 5));
    stepFor(simulation, &world, 60);

    const position = world.getComponent(scene.hero, Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 2), position[0], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 2), position[2], 1e-4);
}

test "a trigger reports a character entering once and leaving once" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{});

    const coin = try world.createNamedEntity("Coin");
    try world.setComponent(coin, Transform, .{ .position = math.vec3(3, 1, 0) });
    try world.setComponent(coin, RigidBody, .{ .motion = .static, .is_trigger = true });
    try world.setComponent(coin, Collider, .{ .shape = .sphere, .radius = 0.4 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    _ = simulation.move(scene.hero, math.vec3(3, 0, 0));

    var began: u32 = 0;
    var ended: u32 = 0;
    var overlapped_inside = false;
    var frame: u32 = 0;
    while (frame < 240) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        for (simulation.events()) |event| {
            const pair = (event.a == coin and event.b == scene.hero) or
                (event.a == scene.hero and event.b == coin);
            if (!pair) continue;
            if (event.began) began += 1 else ended += 1;
        }
        if (began == 1 and ended == 0 and simulation.overlaps(scene.hero, coin)) overlapped_inside = true;
    }
    // One entry, one exit — never once per frame in between.
    try std.testing.expectEqual(@as(u32, 1), began);
    try std.testing.expectEqual(@as(u32, 1), ended);
    // `overlaps` answered yes while inside and no once past it, in either order.
    try std.testing.expect(overlapped_inside);
    try std.testing.expect(!simulation.overlaps(coin, scene.hero));
    // The trigger never stopped the walk.
    try std.testing.expect(world.getComponent(scene.hero, Transform).?.position[0] > 4);
}

test "overlaps follows the contact events and forgets a destroyed body" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try bounceScene(&world, 1.0, 0.0);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expect(!simulation.overlaps(scene.ball, scene.ground));

    // Step until the ball is told to have landed. Not a fixed number of frames:
    // a dynamic body that has come to rest falls asleep after about a second and
    // Jolt reports its contacts as ended when it does (docs/PHYSICS.md).
    var frame: u32 = 0;
    var landed = false;
    while (frame < 120 and !landed) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        for (simulation.events()) |event| {
            if (event.began) landed = true;
        }
    }
    try std.testing.expect(landed);
    try std.testing.expect(simulation.overlaps(scene.ball, scene.ground));
    // The question is symmetric.
    try std.testing.expect(simulation.overlaps(scene.ground, scene.ball));
    // And it is about these two, not about touching anything.
    try std.testing.expect(!simulation.overlaps(scene.ball, scene.ball));

    world.destroyEntity(scene.ball);
    simulation.sync(&world);
    try std.testing.expect(!simulation.overlaps(scene.ball, scene.ground));
}

test "a character is created, teleported and removed from its component" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    stepFor(simulation, &world, 30);

    // A position the game writes is a teleport and wins over the solver.
    world.getComponentMut(scene.hero, Transform).?.position = math.vec3(20, 5, 0);
    simulation.sync(&world);
    stepFor(simulation, &world, 120);
    const landed = world.getComponent(scene.hero, Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 20), landed[0], 0.05);
    try std.testing.expectApproxEqAbs(resting_height, landed[1], 1e-3);

    // A taller capsule rebuilds the character in place.
    world.getComponentMut(scene.hero, CharacterBody).?.height = 2.4;
    simulation.sync(&world);
    stepFor(simulation, &world, 120);
    try std.testing.expectApproxEqAbs(
        @as(f32, 1.2),
        world.getComponent(scene.hero, Transform).?.position[1],
        1e-3,
    );

    // Removing the component removes the character and its probe.
    world.removeComponent(scene.hero, CharacterBody);
    simulation.sync(&world);
    try std.testing.expect(!simulation.hasCharacter(scene.hero));
    try std.testing.expectEqual(@as(usize, 0), simulation.characterCount());
}

test "a CharacterBody wins over a RigidBody on the same entity" {
    var world = World.init(allocator);
    defer world.deinit();
    const scene = try characterScene(&world, .{});
    // Nonsense authoring: both components. The character drives, the body is
    // ignored, and nothing is built twice.
    try world.setComponent(scene.hero, RigidBody, .{});
    try world.setComponent(scene.hero, Collider, .{ .shape = .sphere, .radius = 2 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 1), simulation.characterCount());
    // Only the ground has a rigid body.
    try std.testing.expectEqual(@as(usize, 1), simulation.bodyCount());
    try std.testing.expect(!simulation.hasBody(scene.hero));
}

// ─── The 2D engine (docs/PHYSICS.md → "The 2D switch") ──────────────────────

test "the manifest picks the engine and an unknown name falls back to 3D" {
    const world_mod = @import("world.zig");
    try std.testing.expectEqual(
        physics.Engine.three_d,
        world_mod.engineFromManifest(allocator, "{\"name\":\"Game\"}"),
    );
    try std.testing.expectEqual(
        physics.Engine.two_d,
        world_mod.engineFromManifest(allocator, "{\"name\":\"Game\",\"physics\":\"2d\"}"),
    );
    try std.testing.expectEqual(
        physics.Engine.three_d,
        world_mod.engineFromManifest(allocator, "{\"name\":\"Game\",\"physics\":\"3d\"}"),
    );
    // A typo is a warning and 3D, never a failure to open.
    try std.testing.expectEqual(
        physics.Engine.three_d,
        world_mod.engineFromManifest(allocator, "{\"name\":\"Game\",\"physics\":\"physx\"}"),
    );
    // So is a manifest that is not even JSON.
    try std.testing.expectEqual(
        physics.Engine.three_d,
        world_mod.engineFromManifest(allocator, "not json"),
    );

    const two_d = try PhysicsWorld.createWith(allocator, .two_d);
    defer two_d.destroy();
    try std.testing.expectEqual(physics.Engine.two_d, two_d.engine());
    const three_d = try PhysicsWorld.create(allocator);
    defer three_d.destroy();
    try std.testing.expectEqual(physics.Engine.three_d, three_d.engine());
}

test "2D: a circle drops onto a ground box and rests at its radius" {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .size = math.vec3(20, 0.5, 1) });

    const ball = try world.createNamedEntity("Ball");
    // A depth of 3: the 2D world carries z untouched, it does not flatten it.
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 5, 3) });
    try world.setComponent(ball, RigidBody, .{ .restitution = 0 });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 2), simulation.bodyCount());

    var contacted = false;
    var frame: u32 = 0;
    while (frame < 240) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        for (simulation.events()) |event| {
            if (event.began) contacted = true;
        }
    }
    const resting = world.getComponent(ball, Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), resting[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 3), resting[2], 1e-6);
    try std.testing.expect(contacted);
    try std.testing.expect(simulation.overlaps(ball, floor));

    // The same ray API, in the plane.
    const hit = simulation.raycast(math.vec3(0, 5, 0), math.vec3(0, -1, 0), 10).?;
    try std.testing.expectEqual(ball, hit.entity);
    try std.testing.expect(simulation.raycast(math.vec3(0, 5, 0), math.vec3_zero, 10) == null);
}

test "2D: a character rests, walks, jumps and picks up a coin" {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .size = math.vec3(50, 0.5, 1) });

    const coin = try world.createNamedEntity("Coin");
    try world.setComponent(coin, Transform, .{ .position = math.vec3(3, resting_height, 0) });
    try world.setComponent(coin, RigidBody, .{ .motion = .static, .is_trigger = true });
    try world.setComponent(coin, Collider, .{ .shape = .sphere, .radius = 0.4 });

    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Transform, .{ .position = math.vec3(0, 3, 0) });
    try world.setComponent(hero, CharacterBody, .{});

    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    simulation.sync(&world);
    try std.testing.expectEqual(@as(usize, 1), simulation.characterCount());

    stepFor(simulation, &world, 120);
    try std.testing.expectApproxEqAbs(
        resting_height,
        world.getComponent(hero, Transform).?.position[1],
        1e-3,
    );
    try std.testing.expectEqual(true, simulation.isGrounded(hero).?);

    _ = simulation.move(hero, math.vec3(3, 0, 0));
    var collected = false;
    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        for (simulation.events()) |event| {
            const pair = (event.a == coin and event.b == hero) or (event.a == hero and event.b == coin);
            if (pair and event.began) collected = true;
        }
    }
    try std.testing.expect(collected);
    try std.testing.expectApproxEqAbs(
        @as(f32, 6),
        world.getComponent(hero, Transform).?.position[0],
        0.05,
    );

    _ = simulation.move(hero, math.vec3_zero);
    _ = simulation.jump(hero, 7);
    var apex: f32 = -1000;
    var airborne = false;
    var landed = false;
    frame = 0;
    while (frame < 180) : (frame += 1) {
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
        apex = @max(apex, world.getComponent(hero, Transform).?.position[1]);
        const grounded = simulation.isGrounded(hero).?;
        if (!grounded) airborne = true;
        if (airborne and grounded) {
            landed = true;
            break;
        }
    }
    try std.testing.expect(airborne);
    try std.testing.expect(landed);
    try std.testing.expect(apex > resting_height + 2.0);
}

// ─── Parented bodies (docs/PHYSICS.md → "Parented bodies") ──────────────────

test "a static body under a parent collides where it is drawn" {
    var world = World.init(allocator);
    defer world.deinit();

    // The ground is not at the origin: it is a child of a rig that has been
    // moved up 3 m. Read as a local transform it would sit at y = 0 and the
    // ball would fall straight past it.
    const rig = try world.createNamedEntity("Rig");
    try world.setComponent(rig, Transform, .{ .position = math.vec3(0, 3, 0) });
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setParent(ground, rig);
    try world.setComponent(ground, RigidBody, .{ .motion = .static });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 8, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    // It rests one radius above the LIFTED ground, not above the origin.
    try std.testing.expectApproxEqAbs(
        @as(f32, 3.5),
        world.getComponent(ball, Transform).?.position[1],
        1e-2,
    );
}

test "a kinematic body is driven by its parent" {
    var world = World.init(allocator);
    defer world.deinit();

    const platform_rig = try world.createNamedEntity("Rig");
    try world.setComponent(platform_rig, Transform, .{});
    const platform = try world.createNamedEntity("Platform");
    try world.setComponent(platform, Transform, .{});
    try world.setParent(platform, platform_rig);
    try world.setComponent(platform, RigidBody, .{ .motion = .kinematic });
    try world.setComponent(platform, Collider, .{ .shape = .box, .size = math.vec3(4, 0.5, 4) });

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 3, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    const resting = world.getComponent(ball, Transform).?.position[1];

    // Raise the RIG (the platform's own local transform never changes) and the
    // ball has to ride up with it. Gradually, at ~0.7 m/s: a kinematic body
    // *moves* onto its Transform when the step is small enough to be motion
    // (Phase 10's moving platforms), and jumping the rig 2 m in one frame is a
    // teleport that would put the platform on the far side of the ball.
    frame = 0;
    while (frame < 180) : (frame += 1) {
        const lift = 2.0 * @as(f32, @floatFromInt(@min(frame, 120))) / 120.0;
        world.getComponentMut(platform_rig, Transform).?.position = math.vec3(0, lift, 0);
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    // Within a bounce of 2 m up: the platform now carries a velocity rather
    // than being teleported, so a ball with restitution rides it a little
    // loosely instead of being shoved by penetration recovery.
    try std.testing.expectApproxEqAbs(
        resting + 2.0,
        world.getComponent(ball, Transform).?.position[1],
        1.5e-1,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 0),
        world.getComponent(platform, Transform).?.position[1],
        1e-6,
    );
}

test "a dynamic body under a still parent writes back a LOCAL transform" {
    var world = World.init(allocator);
    defer world.deinit();

    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    // The crate hangs off a container 10 m along X. Its LOCAL transform is what
    // the scene file keeps; its WORLD position is what physics owns.
    const container = try world.createNamedEntity("Container");
    try world.setComponent(container, Transform, .{ .position = math.vec3(10, 0, 0) });
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(0, 5, 0) });
    try world.setParent(crate, container);
    try world.setComponent(crate, RigidBody, .{ .motion = .dynamic });
    try world.setComponent(crate, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    var frame: u32 = 0;
    while (frame < 240) : (frame += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }

    const local = world.getComponent(crate, Transform).?.*;
    // The local X stays ~0: the write-back re-based the solver's world x = 10
    // under the container instead of stamping 10 into the local.
    try std.testing.expectApproxEqAbs(@as(f32, 0), local.position[0], 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), local.position[1], 1e-2);
    // And composing it back gives the world position it actually rests at.
    const composed = world_matrices.positionOf(&world, crate);
    try std.testing.expectApproxEqAbs(@as(f32, 10), composed[0], 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), composed[1], 1e-2);
}

test "2D: a static body under a parent collides where it is drawn" {
    var world = World.init(allocator);
    defer world.deinit();

    const rig = try world.createNamedEntity("Rig");
    try world.setComponent(rig, Transform, .{ .position = math.vec3(0, 3, 0) });
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setParent(ground, rig);
    try world.setComponent(ground, RigidBody, .{ .motion = .static });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 8, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    var frame: u32 = 0;
    while (frame < 240) : (frame += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    try std.testing.expectApproxEqAbs(
        @as(f32, 3.5),
        world.getComponent(ball, Transform).?.position[1],
        5e-2,
    );
}

test "a dynamic body ignores a MOVING parent: the solver keeps its world position" {
    var world = World.init(allocator);
    defer world.deinit();

    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static });
    try world.setComponent(ground, Collider, .{ .shape = .plane });

    const rig = try world.createNamedEntity("Rig");
    try world.setComponent(rig, Transform, .{});
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setParent(crate, rig);
    try world.setComponent(crate, RigidBody, .{ .motion = .dynamic });
    try world.setComponent(crate, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    var frame: u32 = 0;
    while (frame < 240) : (frame += 1) {
        // The rig slides 20 m sideways while the crate falls. Documented as
        // undefined and warned about once (docs/PHYSICS.md → "Parented
        // bodies"); what actually happens is that the solver wins.
        world.getComponentMut(rig, Transform).?.position =
            math.vec3(20.0 * @as(f32, @floatFromInt(frame)) / 240.0, 0, 0);
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }

    // The crate landed on the ground under where it started, not 20 m away:
    // the parent dragged nothing.
    const composed = world_matrices.positionOf(&world, crate);
    try std.testing.expectApproxEqAbs(@as(f32, 0), composed[0], 0.2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), composed[1], 1e-2);
    // Its stored LOCAL has absorbed the rig's motion, which is the bookkeeping
    // that keeps the world position still.
    try std.testing.expectApproxEqAbs(
        @as(f32, -20),
        world.getComponent(crate, Transform).?.position[0],
        0.3,
    );
}

// ─── Jolt's process-global heap ─────────────────────────────────────────────

/// Stands in for `ops.Session.allocator`: a wrapper that lives *inside* the
/// thing that owns it, so closing that thing frees the wrapper too. Jolt's
/// allocation hook is process-global and read on every allocation, so a hook
/// pointing at one of these is a use-after-free the moment its owner closes
/// while another world is still simulating.
const SessionAllocator = struct {
    child: std.mem.Allocator,

    fn allocator(self: *SessionAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SessionAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SessionAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SessionAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SessionAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "Jolt's global heap hook is never the allocator that created the first world" {
    // Nothing else holds a world here, so this is the acquire that runs
    // `zphy.init` — the one whose allocator used to become the process-wide
    // hook for as long as any world lived.
    const owner = try allocator.create(SessionAllocator);
    defer allocator.destroy(owner);
    owner.* = .{ .child = allocator };
    const first = try PhysicsWorld.create(owner.allocator());
    defer first.destroy();

    try std.testing.expect(!jolt_world.globalHeapIs(owner.allocator()));
    try std.testing.expect(!jolt_world.globalHeapIs(allocator));
}

test "a world outlives the session whose allocator created the first one" {
    const owner = try allocator.create(SessionAllocator);
    owner.* = .{ .child = allocator };

    const first = try PhysicsWorld.create(owner.allocator());
    // A second world on a different allocator, created while the first is
    // still up, so the reference count never reaches zero between them.
    const second = try PhysicsWorld.create(allocator);
    defer second.destroy();

    // The "session" closes: its world, then the wrapper that lived inside it.
    first.destroy();
    allocator.destroy(owner);

    // Every line below allocates through the process-global hook — the two
    // shapes, the bodies, the broad phase, the contact list. With the hook
    // pointing at `owner` this reads and writes freed memory; the assertion is
    // that it simulates normally instead.
    var world = World.init(allocator);
    defer world.deinit();
    // Deliberately the scene the first test in this file drops, so the number
    // asserted below is one already known to be exact on a healthy world.
    const scene = try bounceScene(&world, 5.0, 0.5);
    second.sync(&world);
    try std.testing.expectEqual(@as(usize, 2), second.bodyCount());
    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        second.step(physics.fixed_dt);
        second.writeBack(&world);
    }
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.5),
        world.getComponent(scene.ball, Transform).?.position[1],
        1e-3,
    );
}
