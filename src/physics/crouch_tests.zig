//! Crouching (docs/PHYSICS.md → "Crouching"): the capsule's top comes down with
//! the feet planted, standing up waits for what is overhead, and nothing else
//! about walking changes — the same scenes in Jolt and in Box2D.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const allocator = std.testing.allocator;
const engines = [_]physics.Engine{ .three_d, .two_d };

/// A world with flat ground at y = 0 and the default 1.8 m character standing
/// on it at the origin.
const Stage = struct {
    world: World,
    simulation: *PhysicsWorld,
    player: u32,

    fn init(self: *Stage, engine: physics.Engine, start: CharacterBody) !void {
        self.world = World.init(allocator);
        const ground = try self.world.createNamedEntity("Ground");
        try self.world.setComponent(ground, Transform, .{});
        try self.world.setComponent(ground, RigidBody, .{ .motion = .static });
        try self.world.setComponent(ground, Collider, .{ .shape = .plane });
        self.player = try self.world.createNamedEntity("Player");
        try self.world.setComponent(self.player, Transform, .{ .position = math.vec3(0, start.height * 0.5, 0) });
        try self.world.setComponent(self.player, CharacterBody, start);
        self.simulation = try PhysicsWorld.createWith(allocator, engine);
    }

    fn deinit(self: *Stage) void {
        self.simulation.destroy();
        self.world.deinit();
    }

    fn box(self: *Stage, name: []const u8, centre: math.Vec, half: math.Vec) !u32 {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = centre });
        try self.world.setComponent(entity, RigidBody, .{ .motion = .static });
        try self.world.setComponent(entity, Collider, .{ .shape = .box, .size = half });
        return entity;
    }

    fn run(self: *Stage, frames: usize) void {
        for (0..frames) |_| {
            self.simulation.sync(&self.world);
            self.simulation.step(physics.fixed_dt);
            self.simulation.writeBack(&self.world);
        }
    }

    fn walk(self: *Stage, speed: f32, frames: usize) void {
        _ = self.simulation.move(self.player, math.vec3(speed, 0, 0));
        self.run(frames);
        _ = self.simulation.move(self.player, math.vec3_zero);
    }

    fn body(self: *Stage) *CharacterBody {
        return self.world.getComponentMut(self.player, CharacterBody).?;
    }

    fn at(self: *Stage) math.Vec {
        return self.world.getComponent(self.player, Transform).?.position;
    }

    /// Whether a level ray at `height` finds the player: what the rest of the
    /// world sees of it.
    fn seenAt(self: *Stage, height: f32) bool {
        const hit = self.simulation.raycast(math.vec3(self.at()[0] - 2, height, 0), math.vec3(1, 0, 0), 4) orelse return false;
        return hit.entity == self.player;
    }
};

test "crouching brings the top down to crouch_height and leaves the feet planted" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine, .{});
        defer stage.deinit();
        stage.run(30);
        const standing = stage.at();
        try std.testing.expect(stage.body().grounded);
        try std.testing.expect(stage.seenAt(1.6));
        stage.body().crouch = true;
        stage.run(1);
        // One step later it is down: the world sees nothing above 1.0 m, and
        // the position (so the feet, height / 2 below it) has not moved.
        try std.testing.expect(stage.body().isCrouched());
        try std.testing.expectApproxEqAbs(@as(f32, 0.8), stage.body().crouch_drop, 1e-5);
        try std.testing.expect(!stage.seenAt(1.6));
        try std.testing.expect(!stage.seenAt(1.1));
        try std.testing.expect(stage.seenAt(0.8));
        try std.testing.expect(stage.seenAt(0.3));
        for (0..60) |_| {
            stage.run(1);
            try std.testing.expect(stage.body().grounded);
            try std.testing.expectApproxEqAbs(standing[1], stage.at()[1], 0.01);
        }
        // And up again, from the same feet.
        stage.body().crouch = false;
        stage.run(1);
        try std.testing.expect(!stage.body().isCrouched());
        try std.testing.expect(stage.seenAt(1.6));
        stage.run(30);
        try std.testing.expectApproxEqAbs(standing[1], stage.at()[1], 0.01);
        try std.testing.expect(stage.body().grounded);
    }
}

/// A 4 m tunnel along x from x = 1, its ceiling `clear` above the ground.
fn tunnel(stage: *Stage, clear: f32) !u32 {
    return stage.box("Tunnel", math.vec3(3, clear + 1, 0), math.vec3(2, 1, 2));
}

test "a crouched character walks through a tunnel a standing one does not fit" {
    for (engines) |engine| {
        for ([_]bool{ false, true }) |crouched| {
            var stage: Stage = undefined;
            try stage.init(engine, .{ .crouch = crouched });
            defer stage.deinit();
            _ = try tunnel(&stage, 1.2);
            stage.run(10);
            stage.walk(3, 150);
            if (crouched) {
                try std.testing.expect(stage.at()[0] > 6);
                try std.testing.expectApproxEqAbs(@as(f32, 0.9), stage.at()[1], 0.05);
            } else try std.testing.expect(stage.at()[0] < 1);
        }
    }
}

test "standing up is refused under a ceiling, and happens by itself when it clears" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine, .{ .crouch = true });
        defer stage.deinit();
        const ceiling = try tunnel(&stage, 1.2);
        stage.run(10);
        stage.walk(3, 60);
        try std.testing.expect(stage.at()[0] > 2 and stage.at()[0] < 4);
        stage.body().crouch = false;
        for (0..60) |_| {
            stage.run(1);
            try std.testing.expect(stage.body().isCrouched());
            try std.testing.expectApproxEqAbs(@as(f32, 0.9), stage.at()[1], 0.05);
            try std.testing.expect(stage.body().grounded);
        }
        // The ceiling lifts away: nobody asks again, and it stands.
        stage.world.getComponentMut(ceiling, Transform).?.position[1] += 3;
        stage.run(2);
        try std.testing.expect(!stage.body().isCrouched());
        try std.testing.expect(stage.seenAt(1.6));

        // Asked to crouch again meanwhile, a clear ceiling changes nothing.
        stage.world.getComponentMut(ceiling, Transform).?.position[1] -= 3;
        stage.body().crouch = true;
        stage.run(30);
        stage.world.getComponentMut(ceiling, Transform).?.position[1] += 3;
        stage.run(30);
        try std.testing.expect(stage.body().isCrouched());
    }
}

test "it also stands up on walking out from under the ceiling" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine, .{ .crouch = true });
        defer stage.deinit();
        _ = try tunnel(&stage, 1.2);
        stage.run(10);
        stage.walk(3, 60);
        stage.body().crouch = false;
        var left_at: ?f32 = null;
        _ = stage.simulation.move(stage.player, math.vec3(3, 0, 0));
        for (0..120) |_| {
            stage.run(1);
            if (!stage.body().isCrouched() and left_at == null) left_at = stage.at()[0];
        }
        // The tunnel ends at x = 5 and the capsule is 0.4 m wide either side.
        try std.testing.expect(left_at.? > 5.2 and left_at.? < 5.8);
        try std.testing.expect(stage.at()[0] > 7);
    }
}

test "a trigger, another character and a one-way platform overhead do not hold it down" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine, .{ .crouch = true });
        defer stage.deinit();
        const sensor = try stage.box("Trigger", math.vec3(0, 1.5, 0), math.vec3(1, 0.2, 1));
        stage.world.getComponentMut(sensor, RigidBody).?.is_trigger = true;
        const shelf = try stage.box("Shelf", math.vec3(0, 1.4, 0), math.vec3(1, 0.05, 1));
        stage.world.getComponentMut(shelf, Collider).?.one_way = true;
        const ghost = try stage.world.createNamedEntity("Ghost");
        try stage.world.setComponent(ghost, Transform, .{ .position = math.vec3(0, 2.4, 0) });
        try stage.world.setComponent(ghost, CharacterBody, .{ .gravity_scale = 0, .collide_characters = false });
        stage.run(10);
        try std.testing.expect(stage.body().isCrouched());
        stage.body().crouch = false;
        stage.run(2);
        try std.testing.expect(!stage.body().isCrouched());
    }
}

test "a step it climbs standing it climbs crouched, and one too tall still stops it" {
    for (engines) |engine| {
        for ([_]f32{ 0.25, 0.6 }) |step| {
            var ends: [2]math.Vec = undefined;
            for (&ends, [_]bool{ false, true }) |*end, crouched| {
                var stage: Stage = undefined;
                try stage.init(engine, .{ .crouch = crouched });
                defer stage.deinit();
                _ = try stage.box("Step", math.vec3(3, step * 0.5, 0), math.vec3(2, step * 0.5, 2));
                stage.run(10);
                stage.walk(2, 75);
                end.* = stage.at();
            }
            for (ends) |end| {
                if (step < 0.3) {
                    try std.testing.expect(end[0] > 2);
                    try std.testing.expectApproxEqAbs(0.9 + step, end[1], 0.05);
                } else try std.testing.expect(end[0] < 1);
            }
        }
    }
}

test "a slope it stands on it stands on crouched, and one too steep it slides down either way" {
    for (engines) |engine| {
        for ([_]f32{ 30, 60 }) |degrees| {
            for ([_]bool{ false, true }) |crouched| {
                var stage: Stage = undefined;
                try stage.init(engine, .{ .crouch = crouched });
                defer stage.deinit();
                // A slab through the origin, rising towards +X.
                const radians = std.math.degreesToRadians(degrees);
                const slope = try stage.box("Slope", math.vec3(0, 0, 0), math.vec3(10, 0.1, 10));
                const transform = stage.world.getComponentMut(slope, Transform).?;
                transform.position = math.vec3(0, 10, 0);
                transform.rotation = .{ 0, 0, @sin(radians * 0.5), @cos(radians * 0.5) };
                stage.world.getComponentMut(stage.player, Transform).?.position = math.vec3(0, 11.5, 0);
                stage.run(40);
                const settled = stage.at();
                stage.run(15);
                const slid = settled[1] - stage.at()[1];
                if (degrees < 45) {
                    try std.testing.expect(stage.body().grounded);
                    try std.testing.expect(@abs(slid) < 0.02);
                } else {
                    try std.testing.expect(!stage.body().grounded);
                    try std.testing.expect(slid > 0.2);
                }
                try std.testing.expectEqual(crouched, stage.body().isCrouched());
                // Standing up on a slope is no different: nothing is overhead.
                if (degrees < 45) {
                    stage.body().crouch = false;
                    stage.run(2);
                    try std.testing.expect(!stage.body().isCrouched());
                }
            }
        }
    }
}

test "a saved simulation remembers who was down, and a restored one goes on the same" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine, .{ .crouch = true });
        defer stage.deinit();
        _ = try tunnel(&stage, 1.2);
        stage.run(10);
        stage.walk(3, 60);
        stage.body().crouch = false;
        stage.run(2);
        try std.testing.expect(stage.body().isCrouched());

        const saved_body = stage.body().*;
        const saved_transform = stage.world.getComponent(stage.player, Transform).?.*;
        const state = try stage.simulation.saveState(allocator);
        defer allocator.free(state);
        stage.walk(3, 90);
        // It walked out and stood up: the restore has to bring it down again.
        try std.testing.expect(!stage.body().isCrouched());
        const first: [4]f32 = stage.at();

        stage.body().* = saved_body;
        stage.world.getComponentMut(stage.player, Transform).?.* = saved_transform;
        try stage.simulation.restoreState(state);
        stage.run(1);
        try std.testing.expect(stage.body().isCrouched());
        try std.testing.expect(stage.body().grounded);
        stage.body().* = saved_body;
        stage.world.getComponentMut(stage.player, Transform).?.* = saved_transform;
        try stage.simulation.restoreState(state);
        stage.walk(3, 90);
        const second: [4]f32 = stage.at();
        try std.testing.expect(!stage.body().isCrouched());
        for (0..3) |axis| {
            if (engine == .three_d) {
                try std.testing.expectEqual(first[axis], second[axis]);
            } else try std.testing.expectApproxEqAbs(first[axis], second[axis], 1e-3);
        }
    }
}

test "editing the height while it is stuck under a ceiling keeps it down" {
    for (engines) |engine| {
        var stage: Stage = undefined;
        try stage.init(engine, .{ .crouch = true });
        defer stage.deinit();
        _ = try tunnel(&stage, 1.2);
        stage.run(10);
        stage.walk(3, 60);
        stage.body().crouch = false;
        stage.run(2);
        stage.body().height = 1.7;
        stage.run(30);
        try std.testing.expect(stage.body().isCrouched());
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), stage.body().capsuleHeight(), 1e-5);
        // A lower crouch is taken at once, a higher one when it fits.
        stage.body().crouch = true;
        stage.body().crouch_height = 0.9;
        stage.run(2);
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), stage.body().capsuleHeight(), 1e-5);
        stage.body().crouch_height = 1.6;
        stage.run(2);
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), stage.body().capsuleHeight(), 1e-5);
    }
}

test "a jump out of a crouch, and a crouch in the air, keep the feet's path" {
    for (engines) |engine| {
        var paths: [2][40]f32 = undefined;
        for (&paths, [_]bool{ false, true }) |*path, crouched| {
            var stage: Stage = undefined;
            try stage.init(engine, .{});
            defer stage.deinit();
            stage.run(30);
            _ = stage.simulation.jump(stage.player, 5);
            for (path, 0..) |*height, frame| {
                if (crouched and frame == 10) stage.body().crouch = true;
                if (crouched and frame == 25) stage.body().crouch = false;
                stage.run(1);
                height.* = stage.at()[1];
            }
        }
        for (paths[0], paths[1]) |plain, crouching| try std.testing.expectApproxEqAbs(plain, crouching, 1e-3);
    }
}
