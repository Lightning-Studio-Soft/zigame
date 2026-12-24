//! **A trial** (docs/PHYSICS.md → "A trial"; `jolt_trial.zig`,
//! `box2d_trial.zig`): what a chunk of the agent's Lua broke or dug is whole
//! again when the chunk fails, joints, wheels and speeds with it, and the
//! bodies made afterwards have the ids they would have had. When it ends well,
//! what broke is gone for good. A twin that never had the chunk runs beside
//! each of them.
const std = @import("std");
const physics = @import("physics.zig");
const destruction = @import("destruction.zig");
const layers = @import("layers.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const fixtures = @import("../assets/fixtures.zig");
const blocking_io = @import("../util/blocking_io.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const engines = [_]physics.Engine{ .three_d, .two_d };

/// How many pieces everything here breaks into.
const piece_count = 6;

/// A project folder with one box cut into pieces.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(blocking_io.io(), "assets");
        const box = try fixtures.fracturedBoxGlb(allocator, .{ 0.5, 0.5, 0.5 }, piece_count, 7);
        defer allocator.free(box);
        try tmp.dir.writeFile(blocking_io.io(), .{ .sub_path = "assets/box.glb", .data = box });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{ .tmp = tmp, .root = try allocator.dupe(u8, buffer[0..length]) };
    }

    fn deinit(self: *Project) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// A floor; a vase with a lid on it and a bob that swings from its side; a car
/// under way; a ball in the air. The vase and the car can break.
const Rig = struct {
    world: World,
    registry: ComponentRegistry,
    simulation: *PhysicsWorld,
    state: destruction.State,
    root: []const u8,
    vase: Entity,
    lid: Entity,
    bob: Entity,
    car: Entity,
    ball: Entity,

    fn init(self: *Rig, engine: physics.Engine, project: *const Project) !void {
        self.registry = ComponentRegistry.init(allocator);
        errdefer self.registry.deinit();
        try components.registerBuiltins(&self.registry);
        self.simulation = try PhysicsWorld.createWith(allocator, engine);
        errdefer self.simulation.destroy();
        self.simulation.configure(project.root, layers.Matrix.init());
        self.root = project.root;
        self.state = destruction.State.init(allocator);
        errdefer self.state.deinit();
        self.world = World.init(allocator);
        errdefer self.world.deinit();

        const floor = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(floor, Transform, .{});
        try self.world.setComponent(floor, components.RigidBody, .{ .motion = .static, .friction = 0.8 });
        try self.world.setComponent(floor, components.Collider, .{ .shape = .plane });
        self.vase = try self.box("Vase", math.vec3(0, 0.5, 0), math.vec3(0.5, 0.5, 0.5), 5);
        try self.breakable(self.vase);
        self.lid = try self.box("Lid", math.vec3(0.05, 1.12, 0), math.vec3(0.3, 0.1, 0.3), 1);
        self.bob = try self.box("Bob", math.vec3(1.5, 0.9, 0), math.vec3(0.15, 0.15, 0.15), 0.5);
        try self.world.setComponent(self.bob, components.Joint, .{ .kind = .point, .target = self.vase, .anchor = math.vec3(-1, 0, 0) });
        self.car = try self.box("Car", math.vec3(30, 1, 0), math.vec3(0.9, 0.3, 2), 1200);
        try self.world.setComponent(self.car, components.Vehicle, .{ .throttle = 0.6, .wheel_height = -0.05 });
        try self.breakable(self.car);
        self.ball = try self.world.createNamedEntity("Ball");
        try self.world.setComponent(self.ball, Transform, .{ .position = math.vec3(-4, 3, 0) });
        try self.world.setComponent(self.ball, components.RigidBody, .{ .restitution = 0.8 });
        try self.world.setComponent(self.ball, components.Collider, .{ .shape = .sphere, .radius = 0.4 });
    }

    fn deinit(self: *Rig) void {
        self.world.deinit();
        self.state.deinit();
        self.simulation.destroy();
        self.registry.deinit();
    }

    fn box(self: *Rig, name: []const u8, at: math.Vec, half: math.Vec, mass: f32) !Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = at });
        try self.world.setComponent(entity, components.RigidBody, .{ .mass = mass });
        try self.world.setComponent(entity, components.Collider, .{ .shape = .box, .size = half });
        return entity;
    }

    fn breakable(self: *Rig, entity: Entity) !void {
        var settings = components.Breakable{ .despawn_after = 0 };
        settings.setPieces("assets/box.glb");
        try self.world.setComponent(entity, components.Breakable, settings);
    }

    fn frames(self: *Rig, count: usize) void {
        for (0..count) |_| {
            self.simulation.sync(&self.world);
            self.simulation.step(physics.fixed_dt);
            self.simulation.writeBack(&self.world);
        }
    }

    fn breakNow(self: *Rig, entity: Entity) !void {
        const made = try destruction.shatter(&self.state, self.simulation, &self.world, self.root, entity, 40, math.vec3(-1, 0, 0));
        try expectEqual(@as(u32, piece_count), made);
    }

    /// A chunk that fails, the way `ops/lua_take_back.zig` has it.
    fn failed(self: *Rig, chunk: *const fn (*Rig) anyerror!void) !void {
        var before = try WorldSnapshot.capture(allocator, &self.world);
        defer before.deinit(allocator);
        const births = try self.world.entity_table.aliveBirths(allocator);
        defer allocator.free(births);
        const bodies = try self.simulation.saveState(allocator);
        defer allocator.free(bodies);
        self.simulation.beginTrial();
        try chunk(self);
        try expect(self.simulation.undoTrial());
        try before.restore(&self.world);
        self.world.entity_table.putBirthsBack(births);
        try self.simulation.restoreState(bodies);
    }

    fn digestNow(self: *Rig) u64 {
        return digest.worldDigest(&self.world, &self.registry);
    }

    fn positionOf(self: *Rig, entity: Entity) math.Vec {
        return self.world.getComponent(entity, Transform).?.position;
    }

    /// As its twin is: in 3D to the bit, in 2D within a millimetre
    /// (docs/PHYSICS.md → "A trial").
    fn expectLike(self: *Rig, twin: *Rig) !void {
        if (self.simulation.engine() == .three_d) return expectEqual(twin.digestNow(), self.digestNow());
        try self.expectNear(twin, 0.001);
    }

    /// Everything within `reach` metres of where its twin has it.
    fn expectNear(self: *Rig, twin: *Rig, reach: f32) !void {
        try expectEqual(twin.world.entityCount(), self.world.entityCount());
        for (twin.world.entitiesWith(components.RigidBody)) |entity| {
            const gap = self.positionOf(entity) - twin.positionOf(entity);
            const distance = @sqrt(gap[0] * gap[0] + gap[1] * gap[1] + gap[2] * gap[2]);
            if (distance < reach) continue;
            std.debug.print("{s} is {d:.4} m from where it would have been\n", .{ self.world.getName(entity) orelse "?", distance });
            return error.TestUnexpectedResult;
        }
    }
};

/// Whatever a chunk can do to the set of bodies, and pushes beside it.
fn breakThings(rig: *Rig) !void {
    // The body of a thing that went stays until the next sync: the first piece
    // of the vase gets the ball's id while the ball still has a body.
    rig.world.destroyEntity(rig.ball);
    try expect(rig.simulation.setVelocity(rig.bob, math.vec3(9, 9, 0)));
    try rig.breakNow(rig.vase);
    try expect(rig.world.isAlive(rig.ball));
    try rig.breakNow(rig.car);
    try expect(rig.simulation.applyImpulse(rig.lid, math.vec3(4, 20, 0)));
    // And the vase itself goes, its id to a thing the chunk makes.
    rig.world.destroyEntity(rig.vase);
    _ = try rig.box("Late", math.vec3(0, 6, 0), math.vec3(0.2, 0.2, 0.2), 1);
}

test "what a failed chunk broke is whole again, its joint and its wheels with it, and the run goes on as if nothing had broken" {
    var project = try Project.init();
    defer project.deinit();
    for (engines) |engine| {
        var one: Rig = undefined;
        try one.init(engine, &project);
        defer one.deinit();
        var twin: Rig = undefined;
        try twin.init(engine, &project);
        defer twin.deinit();
        one.frames(40);
        twin.frames(40);
        const bodies = one.simulation.bodyCount();

        try one.failed(breakThings);
        try expectEqual(twin.digestNow(), one.digestNow());
        try expectEqual(bodies, one.simulation.bodyCount());
        for (0..90) |_| {
            one.frames(1);
            twin.frames(1);
            try one.expectLike(&twin);
        }
        if (engine == .two_d) continue;

        // The solver goes by the bodies' ids: a box made now has to get the
        // one it would have had, and so do the pieces when the vase breaks.
        for ([_]*Rig{ &one, &twin }) |rig| {
            _ = try rig.box("Later", math.vec3(0.1, 2.2, 0), math.vec3(0.25, 0.25, 0.25), 1);
            rig.frames(30);
            try rig.breakNow(rig.vase);
        }
        for (0..60) |_| {
            one.frames(1);
            twin.frames(1);
            try one.expectLike(&twin);
        }
    }
}

test "what a chunk broke that ended well is gone, and its pieces fly as they do in a game" {
    var project = try Project.init();
    defer project.deinit();
    for (engines) |engine| {
        var one: Rig = undefined;
        try one.init(engine, &project);
        defer one.deinit();
        var twin: Rig = undefined;
        try twin.init(engine, &project);
        defer twin.deinit();
        one.frames(20);
        twin.frames(20);

        one.simulation.beginTrial();
        try one.breakNow(one.vase);
        // Out of every query at once, the wheels of a car too.
        const beside = one.simulation.raycast(math.vec3(-3, 0.4, 0), math.vec3(1, 0, 0), 6) orelse return error.TestUnexpectedResult;
        try expect(beside.entity != one.vase);
        try one.breakNow(one.car);
        const car_at = one.positionOf(one.car);
        if (one.simulation.raycast(math.vec3(car_at[0] - 6, 0.2, car_at[2]), math.vec3(1, 0, 0), 12)) |hit| try expect(hit.entity != one.car);
        one.simulation.keepTrial();
        try twin.breakNow(twin.vase);
        try twin.breakNow(twin.car);
        try expectEqual(twin.simulation.bodyCount(), one.simulation.bodyCount());

        // A piece was born since the last sync, like an entity on an id that
        // was destroyed: its body is its own all the same, and keeps its speed.
        one.simulation.sync(&one.world);
        twin.simulation.sync(&twin.world);
        var moving: usize = 0;
        for (one.world.entitiesWith(components.Collider)) |entity| {
            const speed: [4]f32 = one.simulation.getVelocity(entity) orelse continue;
            const expected: [4]f32 = twin.simulation.getVelocity(entity) orelse return error.TestUnexpectedResult;
            try expectEqual(expected, speed);
            if (@abs(speed[0]) > 1) moving += 1;
        }
        try expect(moving >= piece_count);
        // Near, not to the bit: a trial lets the vase go last, so its pieces
        // have other ids than those of a game, and the solver goes by them. In
        // 2D the pieces are boxes that overlap, and it says which goes where.
        if (engine == .three_d) for (0..20) |_| {
            one.frames(1);
            twin.frames(1);
            try one.expectNear(&twin, 0.1);
        };
    }
}

/// Whether each query finds the ball, or something solid, where the ball is.
fn findsBall(rig: *Rig, at: math.Vec) ![6]bool {
    const from = at - math.vec3(1.5, 0, 0);
    const to = at + math.vec3(1.5, 0, 0);
    var hits: [4]physics.RaycastHit = undefined;
    var near: [4]Entity = undefined;
    const simulation = rig.simulation;
    return .{
        simulation.raycast(from, math.vec3(1, 0, 0), 3) != null,
        simulation.raycastAll(from, math.vec3(1, 0, 0), 3, .{}, &hits) != 0,
        simulation.sphereCast(from, 0.1, math.vec3(1, 0, 0), 3, .{}) != null,
        simulation.overlapSphere(at, 0.2, .{}, &near) != 0,
        simulation.overlapBox(at, math.vec3(0.2, 0.2, 0.2), math.qidentity, .{}, &near) != 0,
        simulation.lineBlocked(from, to, rig.vase, rig.vase),
    };
}

test "no query finds a body that is set aside, and each finds it again when the chunk has failed" {
    var project = try Project.init();
    defer project.deinit();
    for (engines) |engine| {
        var rig: Rig = undefined;
        try rig.init(engine, &project);
        defer rig.deinit();
        rig.frames(5);
        const at = rig.positionOf(rig.ball);
        try expectEqual(@as([6]bool, @splat(true)), try findsBall(&rig, at));
        const Chunk = struct {
            var there: [6]bool = undefined;
            fn run(self: *Rig) !void {
                const place = self.positionOf(self.ball);
                self.world.destroyEntity(self.ball);
                // The first piece gets the ball's id, and the ball's body goes.
                try self.breakNow(self.vase);
                there = try findsBall(self, place);
            }
        };
        try rig.failed(Chunk.run);
        try expectEqual(@as([6]bool, @splat(false)), Chunk.there);
        try expectEqual(@as([6]bool, @splat(true)), try findsBall(&rig, at));
    }
}

test "a sync or a reset ends a trial, and what it changed stands" {
    var project = try Project.init();
    defer project.deinit();
    for (engines) |engine| for ([_]bool{ true, false }) |by_sync| {
        var rig: Rig = undefined;
        try rig.init(engine, &project);
        defer rig.deinit();
        rig.frames(10);
        const bodies = rig.simulation.bodyCount();
        rig.simulation.beginTrial();
        try rig.breakNow(rig.vase);
        if (by_sync) rig.simulation.sync(&rig.world) else rig.simulation.reset();
        const left = rig.simulation.bodyCount();
        try expectEqual(if (by_sync) bodies - 1 + piece_count else 0, left);
        try expect(!rig.simulation.undoTrial());
        try expectEqual(left, rig.simulation.bodyCount());
        rig.frames(5);
        try expectEqual(bodies - 1 + piece_count, rig.simulation.bodyCount());
    };
}

/// A 10 x 10 m square of ground at height `y`, two triangles.
fn square(y: f32) struct { positions: [4][3]f32, indices: [6]u32 } {
    return .{
        .positions = .{ .{ -5, y, -5 }, .{ 5, y, -5 }, .{ 5, y, 5 }, .{ -5, y, 5 } },
        .indices = .{ 0, 2, 1, 0, 3, 2 },
    };
}

/// Put a square of the ground at height `y`, ten metres apart by `key`.
fn lay(simulation: *PhysicsWorld, key: u64, y: f32) !void {
    const ground = square(y);
    try simulation.setStaticMesh(key, 900, &ground.positions, &ground.indices, .{ @as(f32, @floatFromInt(key)) * 10, 0, 0 }, .{ 0, 0, 0, 1 });
}

/// Digs one square twice, takes one away and lays a new one.
fn dig(rig: *Rig) !void {
    try lay(rig.simulation, 1, -0.5);
    rig.simulation.removeStaticMesh(2);
    try lay(rig.simulation, 3, 1);
    try lay(rig.simulation, 1, -1);
}

/// Digs three squares three hundred times over, and now and then takes one of
/// them away for a while. However often, each takes one place more: what was
/// there before the chunk is set aside, what the chunk made is there once.
fn digOverAndOver(rig: *Rig) !void {
    const system = rig.simulation.backend.three_d.system;
    const bodies = system.getNumBodies();
    for (0..300) |round| {
        const y = -0.5 - 0.01 * @as(f32, @floatFromInt(round));
        try lay(rig.simulation, 1, y);
        try lay(rig.simulation, 2, y);
        if (round % 7 == 0) rig.simulation.removeStaticMesh(2);
        try lay(rig.simulation, 3, y);
    }
    try expectEqual(bodies + 3, system.getNumBodies());
}

test "ground that a failed chunk dug is the ground it was, and what stands on it does not feel it" {
    var project = try Project.init();
    defer project.deinit();
    for ([_]*const fn (*Rig) anyerror!void{ dig, digOverAndOver }) |chunk| {
        var one: Rig = undefined;
        try one.init(.three_d, &project);
        defer one.deinit();
        var twin: Rig = undefined;
        try twin.init(.three_d, &project);
        defer twin.deinit();
        for ([_]*Rig{ &one, &twin }) |rig| {
            try lay(rig.simulation, 1, 0.5);
            try lay(rig.simulation, 2, 0.5);
            for (0..3) |row| _ = try rig.box("Crate", math.vec3(10, 0.9 + 0.7 * @as(f32, @floatFromInt(row)), 0), math.vec3(0.3, 0.3, 0.3), 2);
            rig.frames(50);
        }
        try expectEqual(twin.digestNow(), one.digestNow());

        try one.failed(chunk);
        try expectEqual(@as(usize, 2), one.simulation.staticMeshCount());
        for (0..60) |_| {
            one.frames(1);
            twin.frames(1);
            try one.expectLike(&twin);
        }
        // Dug for good, the ground gets the bodies it would have got.
        for ([_]*Rig{ &one, &twin }) |rig| {
            try dig(rig);
            _ = try rig.box("Later", math.vec3(10, 3.5, 0), math.vec3(0.25, 0.25, 0.25), 1);
        }
        for (0..60) |_| {
            one.frames(1);
            twin.frames(1);
            try one.expectLike(&twin);
        }
    }
}

test "with no place left for a body a trial ends: the pieces and the ground have theirs, and there is nothing to take back" {
    var project = try Project.init();
    defer project.deinit();
    var rig: Rig = undefined;
    try rig.init(.three_d, &project);
    defer rig.deinit();
    rig.frames(5);
    // Ground far from the rest takes every place but ten.
    const system = rig.simulation.backend.three_d.system;
    var filled: u64 = 100;
    while (system.getNumBodies() + 10 < system.getMaxBodies()) : (filled += 1) try lay(rig.simulation, filled, -3);
    const bodies = rig.simulation.bodyCount();

    // Five of them go to what five digs set aside: the vase has six pieces.
    rig.simulation.beginTrial();
    for (100..105) |key| try lay(rig.simulation, key, -1);
    try rig.breakNow(rig.vase);
    try expect(!rig.simulation.undoTrial());
    try expectEqual(bodies - 1 + piece_count, rig.simulation.bodyCount());

    // Five are left, and the sixth dig finds none.
    rig.simulation.beginTrial();
    for (105..113) |key| try lay(rig.simulation, key, -1);
    try expect(!rig.simulation.undoTrial());
    for (100..115) |key| {
        const from = math.vec3(@as(f32, @floatFromInt(key)) * 10 + 1, 5, 1);
        const hit = rig.simulation.raycast(from, math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(@as(f32, if (key < 113) -1 else -3), hit.point[1], 0.01);
    }
    rig.frames(5);
    try expectEqual(bodies - 1 + piece_count, rig.simulation.bodyCount());
    try expectEqual(filled - 100, rig.simulation.staticMeshCount());

    // Without a trial too: a crate and a figure wait until there is a place.
    while (system.getNumBodies() < system.getMaxBodies()) : (filled += 1) try lay(rig.simulation, filled, -3);
    const crate = try rig.box("Crate", math.vec3(0, 30, 0), math.vec3(0.3, 0.3, 0.3), 1);
    const figure = try rig.world.createNamedEntity("Figure");
    try rig.world.setComponent(figure, Transform, .{ .position = math.vec3(4, 30, 0) });
    try rig.world.setComponent(figure, components.CharacterBody, .{});
    rig.frames(1);
    try expect(!rig.simulation.hasBody(crate));
    try expectEqual(system.getMaxBodies(), system.getNumBodies());
    for (100..102) |key| rig.simulation.removeStaticMesh(key);
    rig.frames(1);
    try expect(rig.simulation.hasBody(crate));
    try expectEqual(system.getMaxBodies(), system.getNumBodies());
}

test "a state saved over other ground is refused, and nothing has moved" {
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    try lay(simulation, 1, 0);
    const saved = try simulation.saveState(allocator);
    defer allocator.free(saved);
    try simulation.restoreState(saved);
    try lay(simulation, 1, -1);
    try std.testing.expectError(error.StateMismatch, simulation.restoreState(saved));
    try lay(simulation, 2, 0);
    try std.testing.expectError(error.StateMismatch, simulation.restoreState(saved));
    const hit = simulation.raycast(math.vec3(11, 5, 1), math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, -1), hit.point[1], 0.01);
}

test "in 2D a restore puts back the force that waited for the next step, and leaves alone what has not changed" {
    var project = try Project.init();
    defer project.deinit();
    var one: Rig = undefined;
    try one.init(.two_d, &project);
    defer one.deinit();
    var twin: Rig = undefined;
    try twin.init(.two_d, &project);
    defer twin.deinit();
    for ([_]*Rig{ &one, &twin }) |rig| {
        // Off its middle, turning: a body whose centre is worked out from its
        // place, rounding included.
        const club = try rig.world.createNamedEntity("Club");
        try rig.world.setComponent(club, Transform, .{ .position = math.vec3(-9, 4, 0) });
        try rig.world.setComponent(club, components.RigidBody, .{ .mass = 2, .restitution = 0.5 });
        try rig.world.setComponent(club, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.1, 0.1), .offset = math.vec3(0.37, 0.11, 0) });
        rig.frames(12);
        // Pushed before the save: this one waits, whatever comes after it.
        try expect(rig.simulation.applyForce(rig.ball, math.vec3(20, 90, 0)));
        try expect(rig.simulation.applyForceAtPoint(club, math.vec3(3, 60, 0), rig.positionOf(club) + math.vec3(0.7, 0, 0)));
        try expect(rig.simulation.applyTorque(club, math.vec3(0, 0, 4)));
    }
    const saved = try one.simulation.saveState(allocator);
    defer allocator.free(saved);
    try expect(one.simulation.applyForce(one.ball, math.vec3(-4000, 0, 0)));
    try expect(one.simulation.applyForceAtPoint(one.bob, math.vec3(0, 500, 0), one.positionOf(one.bob)));
    try expect(one.simulation.applyTorque(one.car, math.vec3(0, 0, 9000)));
    try one.simulation.restoreState(saved);
    for (0..90) |_| {
        one.frames(1);
        twin.frames(1);
        try expectEqual(twin.digestNow(), one.digestNow());
        // Saved and put back between two steps, for nothing.
        const again = try one.simulation.saveState(allocator);
        defer allocator.free(again);
        try one.simulation.restoreState(again);
    }
}
