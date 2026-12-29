//! `Buoyancy` tests (docs/PHYSICS.md → "Buoyancy"), against both engines:
//! where a body comes to rest, how far the current carries it, and that a body
//! outside the pool never feels it.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const surface = @import("../water/surface.zig");

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const Buoyancy = components.Buoyancy;
const allocator = std.testing.allocator;
const engines = [_]physics.Engine{ .three_d, .two_d };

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

/// A 20 × 4 × 20 m pool centred on the origin: surface at y = 2, bottom at -2.
fn pool(world: *World, buoyancy: f32, flow: math.Vec) !u32 {
    const water = try world.createNamedEntity("Water");
    try world.setComponent(water, Transform, .{});
    try world.setComponent(water, Buoyancy, .{ .size = math.vec3(10, 2, 10), .buoyancy = buoyancy, .flow = flow });
    return water;
}

fn ball(world: *World, at: math.Vec) !u32 {
    const entity = try world.createNamedEntity("Ball");
    try world.setComponent(entity, Transform, .{ .position = at });
    try world.setComponent(entity, RigidBody, .{ .mass = 4 });
    try world.setComponent(entity, Collider, .{ .shape = .sphere, .radius = 0.5 });
    return entity;
}

test "a ball with buoyancy 2 floats half out of the water, in both engines" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try pool(&world, 2, math.vec3_zero);
        const float = try ball(&world, math.vec3(0, 4, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        var deepest: f32 = 4;
        var early: f32 = 0;
        var late: f32 = 0;
        for (0..600) |frame| {
            run(simulation, &world, 1);
            const y = position(&world, float)[1];
            deepest = @min(deepest, y);
            if (frame >= 60 and frame < 120) early = @max(early, @abs(y - 2));
            if (frame >= 540) late = @max(late, @abs(y - 2));
        }
        // It plunged in and came back up…
        try std.testing.expect(deepest < 1.9);
        // …and bobs about its centre on the surface — half the ball under
        // water at twice its density — ever less: the quadratic drag Jolt
        // uses fades as the bobbing does, so it settles slowly, not at once.
        try std.testing.expect(late < 0.08);
        try std.testing.expect(late < early / 5);
    }
}

test "without the pool the same ball falls straight through (the control)" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const sinker = try ball(&world, math.vec3(0, 4, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 120);
        try std.testing.expect(position(&world, sinker)[1] < -10);
    }
}

test "buoyancy 0.5 sinks to the bottom, slower than it would fall" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try pool(&world, 0.5, math.vec3_zero);
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -2, 0) });
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .plane });
        const stone = try ball(&world, math.vec3(0, 1.5, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        // Free fall covers the 3 m to the floor in about 0.78 s (47 frames);
        // at half its weight and against the drag it has not arrived by then.
        run(simulation, &world, 47);
        try std.testing.expect(position(&world, stone)[1] > -1.2);
        run(simulation, &world, 600);
        try std.testing.expectApproxEqAbs(@as(f32, -1.5), position(&world, stone)[1], 0.02);
    }
}

test "a floating ball drifts with the flow" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try pool(&world, 2, math.vec3(1, 0, 0));
        const float = try ball(&world, math.vec3(-5, 2, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 300);
        // Five seconds in a 1 m/s current, starting at rest: carried more than
        // 2 m (Jolt's own clamp would have left it where it was).
        const moved = position(&world, float)[0] + 5;
        try std.testing.expect(moved > 2);
        try std.testing.expect(moved < 5.5);
    }
}

test "a body outside the pool's footprint is not buoyed" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try pool(&world, 2, math.vec3_zero);
        const outside = try ball(&world, math.vec3(20, 1, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 120);
        try std.testing.expect(position(&world, outside)[1] < -10);
    }
}

test "a tipped plank rights itself: the water pushes at the centre of the part under it" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try pool(&world, 2, math.vec3_zero);
        const plank = try world.createNamedEntity("Plank");
        const tilt: f32 = std.math.degreesToRadians(30);
        try world.setComponent(plank, Transform, .{
            .position = math.vec3(0, 2, 0),
            .rotation = .{ 0, 0, @sin(tilt * 0.5), @cos(tilt * 0.5) },
        });
        try world.setComponent(plank, RigidBody, .{ .mass = 4 });
        try world.setComponent(plank, Collider, .{ .shape = .box, .size = math.vec3(1, 0.1, 0.5) });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 600);
        const rotation = world.getComponent(plank, Transform).?.rotation;
        // From 30 degrees back to nearly level: |angle| = 2 asin |xyz|.
        const sine = @sqrt(rotation[0] * rotation[0] + rotation[1] * rotation[1] + rotation[2] * rotation[2]);
        try std.testing.expect(2 * std.math.radiansToDegrees(std.math.asin(@min(sine, 1))) < 8);
        try std.testing.expectApproxEqAbs(@as(f32, 2), position(&world, plank)[1], 0.05);
    }
}

test "the same pool floats a ball to the same floats twice (determinism)" {
    for (engines) |engine| {
        var results: [2][3]f32 = undefined;
        for (&results) |*result| {
            var world = World.init(allocator);
            defer world.deinit();
            _ = try pool(&world, 1.7, math.vec3(0.5, 0, 0.25));
            const float = try ball(&world, math.vec3(1, 5, 0));
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            run(simulation, &world, 400);
            const here = position(&world, float);
            result.* = .{ here[0], here[1], here[2] };
        }
        try std.testing.expectEqual(results[0], results[1]);
    }
}

test "a scene without a Buoyancy has no water to apply" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try ball(&world, math.vec3(0, 4, 0));
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 2);
    try std.testing.expectEqual(@as(usize, 0), simulation.backend.three_d.water.items.len);
}

/// Ten seconds of a sea with the clock running, `check` being asked every step of the
/// last five.
fn atSea(simulation: *PhysicsWorld, world: *World, context: anytype, comptime check: fn (@TypeOf(context), f32) anyerror!void) !void {
    for (0..600) |frame| {
        simulation.scene_time = @as(f32, @floatFromInt(frame)) * physics.fixed_dt;
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
        if (frame >= 300) try check(context, simulation.scene_time);
    }
}

const Riding = struct {
    world: *World,
    sea: u32,
    float: u32,
    lowest: f32 = std.math.inf(f32),
    highest: f32 = -std.math.inf(f32),
    /// Metres from the surface at most.
    off: f32 = 0,

    fn look(self: *Riding, time: f32) !void {
        const at = position(self.world, self.float);
        const here = surface.highest(self.world, at[0], at[2], self.sea, time) orelse return error.LeftTheSea;
        self.lowest = @min(self.lowest, at[1]);
        self.highest = @max(self.highest, at[1]);
        self.off = @max(self.off, @abs(at[1] - here.height));
    }
};

test "a ball in a pool that follows its Water goes up and down with the waves one sees, in both engines" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const sea = try world.createNamedEntity("Sea");
        try world.setComponent(sea, Transform, .{ .position = math.vec3(0, 3, 0) });
        try world.setComponent(sea, components.Water, .{ .size = .{ 200, 200, 0, 0 }, .wave_height = 1.6, .wave_length = 24, .wave_speed = 5, .depth = 20 });
        // Its own box is nowhere near: the water is the Water.
        try world.setComponent(sea, Buoyancy, .{ .size = math.vec3(1, 1, 1), .offset = math.vec3(0, 50, 0), .buoyancy = 2, .linear_drag = 2, .follow_water = true });
        const float = try ball(&world, math.vec3(4, 3, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        var riding: Riding = .{ .world = &world, .sea = sea, .float = float };
        try atSea(simulation, &world, &riding, Riding.look);
        errdefer std.debug.print("\n[at sea] {t}: from {d:.2} to {d:.2}, {d:.2} off the surface\n", .{ engine, riding.lowest, riding.highest, riding.off });
        try std.testing.expect(riding.highest - riding.lowest > 0.7);
        try std.testing.expect(riding.off < 0.35);
    }
}

test "a pool that follows its Water rises with the tide and carries with the current, and one beside no Water floats nothing" {
    for (engines) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const sea = try world.createNamedEntity("Sea");
        try world.setComponent(sea, Transform, .{});
        try world.setComponent(sea, components.Water, .{ .size = .{ 200, 200, 0, 0 }, .wave_height = 0, .tide = 4, .tide_time = 40, .current = .{ 1, 0, 0, 0 }, .depth = 20 });
        try world.setComponent(sea, Buoyancy, .{ .buoyancy = 2, .linear_drag = 2, .follow_water = true });
        const float = try ball(&world, math.vec3(0, 0, 0));
        const nothing = try world.createNamedEntity("Nothing");
        try world.setComponent(nothing, Transform, .{ .position = math.vec3(150, 0, 0) });
        try world.setComponent(nothing, Buoyancy, .{ .follow_water = true });
        const falls = try ball(&world, math.vec3(150, 0, 0));
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        var riding: Riding = .{ .world = &world, .sea = sea, .float = float };
        try atSea(simulation, &world, &riding, Riding.look);
        const end = position(&world, float);
        errdefer std.debug.print("\n[tide] {t}: at {any}, {d:.2} off the surface\n", .{ engine, end, riding.off });
        // High water, two metres up, after ten seconds.
        try std.testing.expectApproxEqAbs(@as(f32, 2), end[1], 0.15);
        try std.testing.expect(riding.off < 0.15);
        try std.testing.expect(end[0] > 5 and end[0] < 10.5);
        try std.testing.expect(position(&world, falls)[1] < -100);
    }
}

test "a raft leans with the wave it lies on" {
    var world = World.init(allocator);
    defer world.deinit();
    const sea = try world.createNamedEntity("Sea");
    try world.setComponent(sea, Transform, .{});
    // It stands still, and is steep where the raft is.
    try world.setComponent(sea, components.Water, .{ .size = .{ 200, 200, 0, 0 }, .wave_height = 3, .wave_length = 40, .wave_speed = 0, .depth = 20 });
    try world.setComponent(sea, Buoyancy, .{ .buoyancy = 2, .linear_drag = 4, .angular_drag = 1, .follow_water = true });
    const raft = try world.createNamedEntity("Raft");
    try world.setComponent(raft, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(raft, RigidBody, .{ .mass = 40 });
    try world.setComponent(raft, Collider, .{ .shape = .box, .size = math.vec3(1, 0.1, 1) });
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    run(simulation, &world, 90);
    const at = position(&world, raft);
    const here = surface.highest(&world, at[0], at[2], sea, 0).?;
    const turn = world.getComponent(raft, Transform).?.rotation;
    const up = [3]f32{ 2 * (turn[0] * turn[1] - turn[3] * turn[2]), 1 - 2 * (turn[0] * turn[0] + turn[2] * turn[2]), 2 * (turn[1] * turn[2] + turn[3] * turn[0]) };
    const leans = std.math.radiansToDegrees(std.math.acos(@min(here.normal[1], 1)));
    const off = std.math.radiansToDegrees(std.math.acos(std.math.clamp(up[0] * here.normal[0] + up[1] * here.normal[1] + up[2] * here.normal[2], -1, 1)));
    errdefer std.debug.print("\n[raft] the sea leans {d:.1} degrees there, the raft is {d:.1} off that\n", .{ leans, off });
    try std.testing.expect(leans > 8);
    try std.testing.expect(off < 0.5 * leans);
}
