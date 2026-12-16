//! The limits docs/PHYSICS.md → "What is left" states, measured: a line there
//! is either one of these or a thing that does not exist. One of these failing
//! means a limit has gone; take its line out with it.
const std = @import("std");
const physics = @import("physics.zig");
const ropes = @import("ropes.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const allocator = std.testing.allocator;
const engines = [_]physics.Engine{ .three_d, .two_d };

const Stage = struct {
    world: World,
    simulation: *physics.PhysicsWorld,

    fn init(self: *Stage, engine: physics.Engine) !void {
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        self.simulation = try physics.PhysicsWorld.createWith(allocator, engine);
    }

    fn deinit(self: *Stage) void {
        self.simulation.destroy();
        self.world.deinit();
    }

    fn body(self: *Stage, position: math.Vec, rigid: components.RigidBody, collider: components.Collider) !Entity {
        const entity = try self.world.createNamedEntity("Body");
        try self.world.setComponent(entity, Transform, .{ .position = position });
        try self.world.setComponent(entity, components.RigidBody, rigid);
        try self.world.setComponent(entity, components.Collider, collider);
        return entity;
    }

    fn floor(self: *Stage) !void {
        _ = try self.body(math.vec3_zero, .{ .motion = .static }, .{ .shape = .plane });
    }

    fn person(self: *Stage, position: math.Vec) !Entity {
        const entity = try self.world.createNamedEntity("Person");
        try self.world.setComponent(entity, Transform, .{ .position = position });
        try self.world.setComponent(entity, components.CharacterBody, .{});
        return entity;
    }

    fn run(self: *Stage, frames: usize) void {
        for (0..frames) |_| {
            self.simulation.sync(&self.world);
            self.simulation.step(physics.fixed_dt);
            self.simulation.writeBack(&self.world);
        }
    }

    fn at(self: *Stage, entity: Entity) math.Vec {
        return self.world.getComponent(entity, Transform).?.position;
    }
};

test "limit: a character is not ground to another: it slips off in 3D, and sinks into it in 2D" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine);
        defer stage.deinit();
        try stage.floor();
        _ = try stage.person(math.vec3(0, 0.9, 0));
        const over = try stage.person(math.vec3(0, 2.75, 0));
        stage.run(180);
        // One standing on the other's head would be at 2.7. In 2D, square on
        // top, the two are pushed apart up and down, and gravity wins.
        if (engine == .three_d) try std.testing.expectApproxEqAbs(@as(f32, 0.9), stage.at(over)[1], 0.05) else {
            try expect(!stage.world.getComponent(over, components.CharacterBody).?.grounded);
            try expect(stage.at(over)[1] < 2);
        }
    }
}

test "limit: two characters do not push against each other through a crate" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine);
        defer stage.deinit();
        try stage.floor();
        const left = try stage.person(math.vec3(-1.5, 0.9, 0));
        const right = try stage.person(math.vec3(1.5, 0.9, 0));
        const crate = try stage.body(math.vec3(0, 0.5, 0), .{ .mass = 20 }, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
        stage.run(30);
        _ = stage.simulation.move(left, math.vec3(2, 0, 0));
        stage.run(120);
        const shoved = stage.at(crate)[0];
        // Standing still, the other gives way in 3D and is a wall in 2D.
        if (engine == .three_d) try expect(stage.at(right)[0] > 2.3) else try std.testing.expectApproxEqAbs(@as(f32, 1.5), stage.at(right)[0], 0.05);
        _ = stage.simulation.move(right, math.vec3(-2, 0, 0));
        stage.run(120);
        // Pushing back just as hard, it does not move the crate back.
        try expect(stage.at(crate)[0] > shoved - 0.05);
    }
}

test "limit: set_velocity does not drive a kinematic body, and a CharacterBody does not float" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine);
        defer stage.deinit();
        const platform = try stage.body(math.vec3_zero, .{ .motion = .kinematic }, .{});
        const pool = try stage.world.createNamedEntity("Pool");
        try stage.world.setComponent(pool, Transform, .{ .position = math.vec3(10, 0, 0) });
        try stage.world.setComponent(pool, components.Buoyancy, .{ .size = math.vec3(4, 4, 4) });
        const swimmer = try stage.person(math.vec3(10, 2, 0));
        stage.run(2);
        try expect(!stage.simulation.setVelocity(platform, math.vec3(1, 0, 0)));
        stage.run(120);
        try std.testing.expectApproxEqAbs(@as(f32, 0), stage.at(platform)[0], 1.0e-4);
        // Straight through the pool and out of the bottom of it.
        try expect(stage.at(swimmer)[1] < -4);
    }
}

test "limit: a character standing still on a slope creeps down it in 3D, and stays put in 2D" {
    for (engines) |engine| {
        for ([_]f32{ 10, 30 }, [_]f32{ 0.028, 0.071 }) |degrees, creep| {
            var stage: Stage = undefined;
            try stage.init(engine);
            defer stage.deinit();
            const slope = try stage.body(math.vec3_zero, .{ .motion = .static }, .{ .shape = .box, .size = math.vec3(20, 0.5, 5) });
            stage.world.getComponentMut(slope, Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), std.math.degreesToRadians(degrees));
            const person = try stage.person(math.vec3(0, 1.8, 0));
            stage.run(60);
            const from = stage.at(person)[0];
            stage.run(60);
            try expect(stage.world.getComponent(person, components.CharacterBody).?.grounded);
            const expected = if (engine == .three_d) creep else 0;
            try std.testing.expectApproxEqAbs(expected, from - stage.at(person)[0], 0.005);
        }
    }
}

test "a rope holds its crate in 2D as it does in 3D" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine);
        defer stage.deinit();
        const crate = try stage.body(math.vec3(0, 6, 0), .{ .mass = 10 }, .{});
        const hook = try stage.world.createNamedEntity("Hook");
        try stage.world.setComponent(hook, Transform, .{ .position = math.vec3(0, 10, 0) });
        try stage.world.setComponent(hook, components.Rope, .{ .target = crate, .length = 4, .target_anchor = math.vec3_zero });
        var state = ropes.State.init(allocator);
        defer state.deinit();
        for (0..300) |_| {
            ropes.beforeSync(&state, &stage.world, physics.fixed_dt);
            stage.run(1);
        }
        try std.testing.expectApproxEqAbs(@as(f32, 6), stage.at(crate)[1], 0.12);
    }
}
