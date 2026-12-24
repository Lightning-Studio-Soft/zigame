//! **Going back a few ticks** (docs/PHYSICS.md → "Going back a few ticks").
//!
//! The same story is told to two worlds. One only goes forward. The other is
//! told a wrong one first, for up to eight ticks, is put back to where the two
//! still agreed and hears the right one: a rollback match's every second. From
//! there on it has to step to the same floats as the first on every tick,
//! contacts and events too, in both engines, whatever the wrong story did to
//! it meanwhile: pushed, broke, made and destroyed things, gave a dead body's
//! id to a new one, turned a crate to stone, dropped a doll on the car.
const std = @import("std");
const builtin = @import("builtin");
const physics = @import("physics.zig");
const kit_mod = @import("kit.zig");
const ragdoll = @import("ragdoll.zig");
const layers = @import("layers.zig");
const height_map = @import("../terrain/height_map.zig");
const physics_world = @import("world.zig");
const reset_tests = @import("reset_tests.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const fixtures = @import("../assets/fixtures.zig");
const blocking_io = @import("../util/blocking_io.zig");
const state_block = @import("../util/state_block.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The farthest a match goes back.
const furthest = 8;
/// The entity the hills belong to: none of the world's.
const hills_entity: Entity = 60_000;
/// The browser's tests (`web-test`) have no folder to put a map and a model in:
/// there the floor is a slab, and what would be convex is a box.
const in_browser = builtin.os.tag == .wasi;

/// What a world is on one tick, to the last bit.
const Marks = struct {
    /// Every component of every entity.
    world: u64,
    /// The engine: every body, contact and joint, what its solver starts from
    /// included.
    engine: u64,
    /// This tick's contacts, begun and ended, in their order.
    events: u64,

    fn eql(self: Marks, other: Marks) bool {
        return self.world == other.world and self.engine == other.engine and self.events == other.events;
    }
};

/// Both ends of a rollback: a world and all that has to go back with it.
const Stage = struct {
    world: World,
    simulation: *PhysicsWorld,
    kit: kit_mod.Kit,
    registry: *const ComponentRegistry,
    field: ?*physics_world.HeightField = null,

    const Moment = struct {
        world: WorldSnapshot,
        physics: PhysicsWorld.Moment,
        kit: kit_mod.Kit.Moment,
    };

    fn init(self: *Stage, engine: physics.Engine, root: []const u8, registry: *const ComponentRegistry, goes_back: bool) !void {
        self.* = .{
            .world = World.init(allocator),
            .simulation = try PhysicsWorld.createWith(allocator, engine),
            .kit = kit_mod.Kit.init(allocator),
            .registry = registry,
        };
        self.simulation.configure(root, layers.Matrix.init());
        if (goes_back) {
            try self.simulation.startRewinding();
            try self.kit.ropes.standIn(self.simulation.memory().?);
        }
        _ = try reset_tests.buildScene(&self.world);
        if (in_browser) try self.laySlab();
        try self.furnish(engine);
        if (engine == .three_d) {
            var map = try hills();
            defer map.deinit();
            self.field = try self.simulation.buildHeightField(&map, height_map.Scale.of(20, 2), .{ 1, 1, 1 });
        }
    }

    /// A 3D world that goes back, with a slab in it and nothing else, a few
    /// steps old.
    fn initHeap(self: *Stage, registry: *const ComponentRegistry) !void {
        self.* = .{
            .world = World.init(allocator),
            .simulation = try PhysicsWorld.createWith(allocator, .three_d),
            .kit = kit_mod.Kit.init(allocator),
            .registry = registry,
        };
        errdefer self.deinit();
        try self.simulation.startRewinding();
        try self.kit.ropes.standIn(self.simulation.memory().?);
        try self.laySlab();
        for (0..3) |_| try self.step();
    }

    fn deinit(self: *Stage) void {
        self.kit.deinit();
        self.world.deinit();
        if (self.field) |field| field.destroy();
        self.simulation.destroy();
    }

    /// Where the map would be, its middle farther down than a story reaches.
    fn laySlab(self: *Stage) !void {
        const slab = try self.world.createNamedEntity("Slab");
        try self.world.setComponent(slab, Transform, .{ .position = math.vec3(0, -30, 0) });
        try self.world.setComponent(slab, components.RigidBody, .{ .motion = .static });
        try self.world.setComponent(slab, components.Collider, .{ .shape = .box, .size = math.vec3(30, 30, 30) });
    }

    /// A rope with a crate on it, and in 3D a doll that keeps its balance: its
    /// limbs lie beside each other, so squeezed flat it only flies apart.
    fn furnish(self: *Stage, engine: physics.Engine) !void {
        const world = &self.world;
        const load = try world.createNamedEntity("Load");
        try world.setComponent(load, Transform, .{ .position = math.vec3(-24, 3, 0) });
        try world.setComponent(load, components.RigidBody, .{ .mass = 4 });
        try world.setComponent(load, components.Collider, .{ .shape = .box, .size = math.vec3(0.3, 0.3, 0.3) });
        const crane = try world.createNamedEntity("Crane");
        try world.setComponent(crane, Transform, .{ .position = math.vec3(-24, 6, 0) });
        try world.setComponent(crane, components.Rope, .{ .target = load, .length = 2.6, .segments = 5 });
        if (engine == .two_d) return;
        const doll = try ragdoll.spawnHumanoid(world, .{ .name = "Doll", .at = math.vec3(3, 0.05, 0) });
        try world.setComponent(doll.root, components.ActiveRagdoll, .{});
    }

    fn step(self: *Stage) !void {
        self.kit.beforeStep(self.simulation, &self.world, physics.fixed_dt);
        self.simulation.sync(&self.world);
        self.simulation.step(physics.fixed_dt);
        self.simulation.writeBack(&self.world);
        try self.kit.tick(self.simulation, &self.world, physics.fixed_dt);
    }

    fn save(self: *Stage) !Moment {
        var world = try WorldSnapshot.capture(allocator, &self.world);
        errdefer world.deinit(allocator);
        return .{ .world = world, .physics = try self.simulation.save(&self.world), .kit = self.kit.save() };
    }

    fn goBack(self: *Stage, moment: *const Moment) !void {
        try moment.world.restore(&self.world);
        self.kit.goBack(moment.kit, self.simulation.goBack(&moment.physics, &self.world));
    }

    fn forget(self: *Stage, moment: *Moment) void {
        moment.world.deinit(allocator);
        self.simulation.forget(moment.physics);
    }

    fn marks(self: *Stage) !Marks {
        const state = try self.simulation.saveState(allocator);
        defer allocator.free(state);
        var events = std.hash.Wyhash.init(1);
        for (self.simulation.events()) |event| {
            const point: [4]f32 = event.point;
            const normal: [4]f32 = event.normal;
            events.update(std.mem.asBytes(&event.a));
            events.update(std.mem.asBytes(&event.b));
            events.update(std.mem.asBytes(&event.impulse));
            events.update(std.mem.sliceAsBytes(point[0..3]));
            events.update(std.mem.sliceAsBytes(normal[0..3]));
            events.update(&.{ @intFromBool(event.began), @intFromBool(event.is_trigger) });
        }
        return .{
            .world = digest.worldDigest(&self.world, self.registry),
            .engine = std.hash.Wyhash.hash(0, state) ^ deepHash(self.simulation),
            .events = events.final(),
        };
    }
};

/// Box2D's own hash of everything its next step reads.
fn deepHash(simulation: *PhysicsWorld) u64 {
    return switch (simulation.backend) {
        .two_d => |flat| flat.stateHash(),
        .three_d => 0,
    };
}

fn hills() !height_map.HeightMap {
    const side = 33;
    const samples = try allocator.alloc(u16, side * side);
    for (samples, 0..) |*sample, index| {
        const along: f32 = @floatFromInt(index % side);
        const across: f32 = @floatFromInt(index / side);
        sample.* = @trunc((0.5 + 0.2 * @sin(along * 0.7) + 0.2 * @sin(across * 0.45)) * 65535);
    }
    return height_map.HeightMap.init(allocator, side, samples);
}

/// Two triangles, a ramp.
const ramp_positions = [4][3]f32{ .{ -3, 0, -3 }, .{ 3, 1, -3 }, .{ 3, 1, 3 }, .{ -3, 0, 3 } };
const ramp_indices = [6]u32{ 0, 2, 1, 0, 3, 2 };

/// **One tick of a story**: what happens to the world before it steps. The
/// same tick of the same story in the same world is the same, and what a
/// story picks it picks from the world itself, so a world that was put back
/// wrongly is told something else and shows it.
fn tell(stage: *Stage, tick: usize, story: u64) !void {
    var generator = std.Random.DefaultPrng.init(story ^ (@as(u64, tick) *% 0x9e37_79b9_7f4a_7c15));
    const random = generator.random();
    const world = &stage.world;
    const simulation = stage.simulation;
    for (0..random.uintLessThan(usize, 4)) |_| {
        const bodies = world.entitiesWith(components.RigidBody);
        const chosen = bodies[random.uintLessThan(usize, bodies.len)];
        // Not what hangs on the rope or flew off: a rope whose load's number
        // now means a thing a hundred metres away only spins till the numbers
        // run out.
        if (!isNear(world, chosen, math.vec3_zero, 14)) continue;
        const sway = math.vec3(random.float(f32) * 6 - 3, random.float(f32) * 5, random.float(f32) * 6 - 3);
        switch (random.uintLessThan(u8, 24)) {
            0, 1 => _ = simulation.applyImpulse(chosen, sway * math.splat(4)),
            2 => _ = simulation.applyAngularImpulse(chosen, sway),
            3 => _ = simulation.setVelocity(chosen, sway),
            4, 5, 6 => try drop(world, random),
            7 => world.destroyEntity(chosen),
            // A dead body's id lives again as something else, elsewhere.
            8 => {
                world.destroyEntity(chosen);
                try drop(world, random);
            },
            9 => if (world.getComponentMut(chosen, components.Collider)) |collider| {
                collider.size = math.vec3(0.2 + random.float(f32) * 0.4, 0.3, 0.3);
                collider.radius = 0.2 + random.float(f32) * 0.3;
            },
            10 => if (world.getComponentMut(chosen, components.RigidBody)) |body| {
                body.motion = random.enumValue(components.MotionType);
            },
            11 => world.removeComponent(chosen, components.Joint),
            12 => {
                const other = bodies[random.uintLessThan(usize, bodies.len)];
                if (other == chosen or !isNear(world, other, world.getComponent(chosen, Transform).?.position, 3)) continue;
                try world.setComponent(chosen, components.Joint, .{ .kind = .distance, .target = other, .max_distance = 3 });
            },
            13 => _ = simulation.teleport(chosen, math.vec3(random.float(f32) * 12 - 6, 5, 0), null),
            14 => simulation.setGravity(math.vec3(0, -6 - random.float(f32) * 6, 0)),
            15, 16, 17 => {
                const walkers = world.entitiesWith(components.CharacterBody);
                if (walkers.len == 0) continue;
                const walker = walkers[random.uintLessThan(usize, walkers.len)];
                _ = simulation.move(walker, math.vec3(sway[0], 0, 0));
                if (random.boolean()) _ = simulation.jump(walker, 5);
            },
            18 => {
                const walker = try world.createNamedEntity("Visitor");
                try world.setComponent(walker, Transform, .{ .position = math.vec3(random.float(f32) * 10 - 5, 3, 0) });
                try world.setComponent(walker, components.CharacterBody, .{ .radius = 0.3 + random.float(f32) * 0.2 });
            },
            19 => for (world.entitiesWith(components.Vehicle)) |car| {
                const wheel = world.getComponentMut(car, components.Vehicle).?;
                wheel.throttle = random.float(f32) * 2 - 1;
                wheel.steering = random.float(f32) * 2 - 1;
                wheel.enabled = random.uintLessThan(u8, 5) != 0;
            },
            20 => for (world.entitiesWith(components.Rope)) |crane| {
                const rope = world.getComponentMut(crane, components.Rope).?;
                rope.length = 1.5 + random.float(f32) * 2;
                if (random.uintLessThan(u8, 4) == 0) rope.segments = random.intRangeAtMost(u8, 3, 7);
            },
            21 => for (world.entitiesWith(components.ActiveRagdoll)) |doll| {
                world.getComponentMut(doll, components.ActiveRagdoll).?.limp = random.boolean();
            },
            22 => if (stage.field) |field| {
                const key = random.uintLessThan(u64, 3);
                if (random.boolean()) {
                    try simulation.setStaticMesh(key, 50_000, &ramp_positions, &ramp_indices, .{ @floatFromInt(key * 5), -0.2, 4 }, .{ 0, 0, 0, 1 });
                } else simulation.removeStaticMesh(key);
                if (random.boolean()) {
                    try simulation.setHeightField(hills_entity, field, .{ 0, -1.4, random.float(f32) }, .{ 0, 0, 0, 1 });
                } else simulation.removeHeightField(hills_entity);
            },
            else => if (world.getComponentMut(chosen, components.Buoyancy)) |pool| {
                pool.buoyancy = random.float(f32) * 2;
            } else if (random.boolean()) {
                world.removeComponent(chosen, components.RigidBody);
            } else world.removeComponent(chosen, components.Collider),
        }
    }
}

fn isNear(world: *const World, entity: Entity, place: math.Vec, reach: f32) bool {
    const transform = world.getComponent(entity, Transform) orelse return false;
    return math.length3(transform.position - place)[0] < reach;
}

/// Something new, falling onto the pile.
fn drop(world: *World, random: std.Random) !void {
    if (world.entitiesWith(components.RigidBody).len > 90) return;
    const thing = try world.createNamedEntity("Thing");
    try world.setComponent(thing, Transform, .{ .position = math.vec3(random.float(f32) * 6 - 3, 2 + random.float(f32) * 3, random.float(f32) - 0.5) });
    try world.setComponent(thing, components.RigidBody, .{ .mass = 0.5 + random.float(f32) * 3, .is_trigger = random.uintLessThan(u8, 8) == 0, .restitution = random.float(f32) * 0.6 });
    var collider = components.Collider{ .size = math.vec3(0.25, 0.2, 0.3), .radius = 0.25, .height = 0.9 };
    collider.shape = switch (random.uintLessThan(u8, 7)) {
        0, 1 => .box,
        2, 3 => .sphere,
        4 => .capsule,
        else => if (in_browser) .box else .convex,
    };
    if (collider.shape == .convex) {
        const path = "assets/cube.glb";
        @memcpy(collider.mesh[0..path.len], path);
        collider.mesh_len = path.len;
    }
    try world.setComponent(thing, components.Collider, collider);
}

/// A project folder with a level's map and a model to collide with.
fn openProject() !reset_tests.LevelProject {
    var project = try reset_tests.LevelProject.init();
    errdefer project.deinit();
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try project.tmp.dir.writeFile(blocking_io.io(), .{ .sub_path = "assets/cube.glb", .data = cube });
    return project;
}

test "a world that guessed wrong and went back steps to the same floats as one that never did, in both engines" {
    const ticks = 480;
    const stories = 3;
    var project: reset_tests.LevelProject = undefined;
    if (!in_browser) project = try openProject();
    defer if (!in_browser) project.deinit();
    const root = if (in_browser) "" else project.root;
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    for ([_]physics.Engine{ .two_d, .three_d }) |engine| {
        for (0..stories) |number| {
            const truth = 0x7000 + number;
            var told: [ticks]Marks = undefined;
            {
                // Jolt saves of a wheel in the air what it never set, and a browser's
                // heap hands out used memory. A block's is blank, so there this world
                // stands in one as well.
                var stage: Stage = undefined;
                try stage.init(engine, root, &registry, in_browser);
                defer stage.deinit();
                for (&told, 0..) |*marks, tick| {
                    try tell(&stage, tick, truth);
                    try stage.step();
                    marks.* = try stage.marks();
                }
                try expectEqual(in_browser, stage.simulation.canGoBack());
            }

            var stage: Stage = undefined;
            try stage.init(engine, root, &registry, true);
            defer stage.deinit();
            var generator = std.Random.DefaultPrng.init(number);
            const random = generator.random();
            var went_back: usize = 0;
            var again: usize = 0;
            var tick: usize = 0;
            while (tick < ticks) {
                // Guess for a few ticks: right for a while, then wrong.
                const ahead = @min(random.uintAtMost(usize, furthest), ticks - tick);
                const right = random.uintAtMost(usize, ahead);
                var saves: [furthest]Stage.Moment = undefined;
                for (0..ahead) |step| {
                    saves[step] = try stage.save();
                    const guess = if (step < right) truth else truth ^ 0xbad ^ (random.int(u64) << 16);
                    try tell(&stage, tick + step, guess);
                    try stage.step();
                    if (step < right) try expectSame(told[tick + step], try stage.marks(), engine, tick + step, "guessed right");
                }
                if (right < ahead) {
                    try stage.goBack(&saves[right]);
                    went_back += 1;
                    again += ahead - right;
                }
                for (saves[0..ahead]) |*save| stage.forget(save);
                tick += right;
                for (right..ahead) |_| {
                    try tell(&stage, tick, truth);
                    try stage.step();
                    try expectSame(told[tick], try stage.marks(), engine, tick, "went back");
                    tick += 1;
                }
            }
            try expect(went_back > 40 and again > 150);
            try expect(!stage.simulation.outgrown());
        }
    }
}

test "a character made or destroyed on ticks that are taken back leaves nothing behind" {
    // Jolt has one default material that every character counts itself on, and
    // it stands outside the memory that goes back: a character that came back
    // was counted off it and never on again, until it was freed under the rest.
    var world = World.init(allocator);
    defer world.deinit();
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    try simulation.startRewinding();
    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(0, 5, 0) });
    try world.setComponent(walker, components.CharacterBody, .{});
    try stepAlone(simulation, &world);
    var whole = try WorldSnapshot.capture(allocator, &world);
    defer whole.deinit(allocator);
    const moment = try simulation.save(&world);
    defer simulation.forget(moment);
    for (0..8) |_| {
        world.destroyEntity(walker);
        const visitor = try world.createNamedEntity("Visitor");
        try world.setComponent(visitor, components.CharacterBody, .{});
        world.destroyEntity(try world.createNamedEntity("Nobody"));
        try stepAlone(simulation, &world);
        world.destroyEntity(visitor);
        try stepAlone(simulation, &world);
        try expectEqual(@as(usize, 0), simulation.characterCount());
        try whole.restore(&world);
        try expect(simulation.goBack(&moment, &world));
        try expectEqual(@as(usize, 1), simulation.characterCount());
    }
    const height = world.getComponent(walker, Transform).?.position[1];
    try stepAlone(simulation, &world);
    try expect(world.getComponent(walker, Transform).?.position[1] < height);
}

test "going back to another world's moment leaves an empty one, and a moment outlives its world" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const ball = try world.createNamedEntity("Ball");
        try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 5, 0) });
        try world.setComponent(ball, components.RigidBody, .{});
        try world.setComponent(ball, components.Collider, .{ .shape = .sphere });
        const first = try PhysicsWorld.createWith(allocator, engine);
        try first.startRewinding();
        try stepAlone(first, &world);
        first.setGravity(math.vec3(0, -3, 0));
        const moment = try first.save(&world);
        try expect(moment.bytes() > 0);
        first.destroy();

        const second = try PhysicsWorld.createWith(allocator, engine);
        defer second.destroy();
        // One that only goes forward frees it too.
        const none = try PhysicsWorld.createWith(allocator, engine);
        defer none.destroy();
        none.forget(moment: {
            const other = try PhysicsWorld.createWith(allocator, engine);
            defer other.destroy();
            try other.startRewinding();
            try stepAlone(other, &world);
            break :moment try other.save(&world);
        });
        try second.startRewinding();
        try stepAlone(second, &world);
        try expectEqual(@as(usize, 1), second.bodyCount());
        try expect(!second.goBack(&moment, &world));
        try expectEqual(@as(usize, 0), second.bodyCount());
        try expectEqual(@as(f32, -3), second.getGravity()[1]);
        try stepAlone(second, &world);
        try expectEqual(@as(usize, 1), second.bodyCount());
        second.forget(moment);
    }
}

// What Jolt allocates in a call goes to the world that was named last: one door
// that names none puts a shape in the memory of another world, which takes it
// back with its own ticks.
test "every call into an engine says first whose memory it is for" {
    // `save` alone, which has just said it.
    try expectEqual(1, std.mem.count(u8, @embedFile("world.zig"), "switch (self.backend)"));
}

test "a world made beside one that goes back keeps its own memory" {
    var heights: [2]f32 = undefined;
    for (&heights, 0..) |*height, round| {
        var first = World.init(allocator);
        defer first.deinit();
        var second = World.init(allocator);
        defer second.deinit();
        for ([_]*World{ &first, &second }) |world| {
            const ball = try world.createNamedEntity("Ball");
            try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 50, 0) });
            try world.setComponent(ball, components.RigidBody, .{});
            try world.setComponent(ball, components.Collider, .{ .shape = .sphere });
        }
        const back: ?*PhysicsWorld = if (round == 1) try PhysicsWorld.createWith(allocator, .three_d) else null;
        var moment: ?PhysicsWorld.Moment = null;
        if (back) |simulation| {
            try simulation.startRewinding();
            try stepAlone(simulation, &first);
            moment = try simulation.save(&first);
        }
        const beside = try PhysicsWorld.createWith(allocator, .three_d);
        defer beside.destroy();
        for (0..30) |_| {
            if (back) |simulation| try stepAlone(simulation, &first);
            try stepAlone(beside, &second);
        }
        if (back) |simulation| {
            try expect(simulation.goBack(&moment.?, &first));
            simulation.forget(moment.?);
            try stepAlone(beside, &second);
            simulation.destroy();
        } else try stepAlone(beside, &second);
        for (0..30) |_| try stepAlone(beside, &second);
        height.* = second.getComponent(second.entitiesWith(components.RigidBody)[0], Transform).?.position[1];
    }
    try expectEqual(heights[0], heights[1]);
    try expect(heights[0] < 50);
}

test "once the match is over nothing more is kept for a body that might come back, and the next reset gives the memory back" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var worlds: [2]World = undefined;
        for (&worlds) |*world| world.* = World.init(allocator);
        defer for (&worlds) |*world| world.deinit();
        var simulations: [2]*PhysicsWorld = undefined;
        for (&simulations) |*simulation| simulation.* = try PhysicsWorld.createWith(allocator, engine);
        defer for (simulations) |simulation| simulation.destroy();
        // Two matches in the one, none in the other.
        const matched = simulations[0];
        for (0..2) |_| {
            var balls: [2]Entity = undefined;
            try matched.startRewinding();
            try expect(matched.canGoBack());
            for (&worlds, simulations, &balls) |*world, simulation, *ball| {
                ball.* = try world.createNamedEntity("Ball");
                try world.setComponent(ball.*, Transform, .{ .position = math.vec3(0, 50, 0) });
                try world.setComponent(ball.*, components.RigidBody, .{});
                try world.setComponent(ball.*, components.Collider, .{ .shape = .sphere });
                simulation.setGravity(math.vec3(0, -3, 0));
                for (0..10) |_| try stepAlone(simulation, world);
            }
            matched.forget(try matched.save(&worlds[0]));
            matched.stopRewinding();
            try expect(!matched.canGoBack());
            // It falls on as it fell.
            for (&worlds, simulations) |*world, simulation| for (0..10) |_| try stepAlone(simulation, world);
            const heights = [2]f32{ worlds[0].getComponent(balls[0], Transform).?.position[1], worlds[1].getComponent(balls[1], Transform).?.position[1] };
            try expectEqual(heights[1], heights[0]);
            try expect(heights[0] < 50);
            if (engine == .three_d) {
                // Ground that is dug anew again and again.
                const kept = matched.rewind.?.hold.shapes.count();
                for (0..20) |_| try matched.setStaticMesh(1, hills_entity, &.{ .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 } }, &.{ 0, 1, 2 }, .{ 0, -9, 0 }, .{ 0, 0, 0, 1 });
                try expectEqual(@as(usize, 1), matched.staticMeshCount());
                try expectEqual(kept, matched.rewind.?.hold.shapes.count());
            }
            for (&worlds, simulations, balls) |*world, simulation, ball| {
                world.destroyEntity(ball);
                simulation.reset();
            }
            try expectEqual(@as(u64, 0), matched.rewindBytes());
            try expectEqual(@as(f32, -3), matched.getGravity()[1]);
        }
        // A match in which nothing stood is over at once.
        try matched.startRewinding();
        matched.stopRewinding();
        try expectEqual(@as(u64, 0), matched.rewindBytes());
    }
}

test "a world too large for the memory it goes back in says so, and steps on all the same" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var needed: usize = 0;
        var heights: [2]f32 = undefined;
        for (&heights, 0..) |*height, round| {
            var world = World.init(allocator);
            defer world.deinit();
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            if (round == 0) try simulation.startRewinding() else try simulation.startRewindingIn(needed + 4096);
            try stepAlone(simulation, &world);
            if (round == 0) needed = simulation.rewind.?.block.used();
            try expect(!simulation.outgrown());
            for (0..400) |index| {
                const thing = try world.createNamedEntity("Thing");
                const across: f32 = @floatFromInt(index % 20);
                const up: f32 = @floatFromInt(index / 20);
                try world.setComponent(thing, Transform, .{ .position = math.vec3(across * 0.9, up * 1.1, 0) });
                try world.setComponent(thing, components.RigidBody, .{});
                try world.setComponent(thing, components.Collider, .{ .shape = if (index % 3 == 0) .sphere else .box });
            }
            for (0..20) |_| try stepAlone(simulation, &world);
            try expectEqual(round == 1, simulation.outgrown());
            const things = world.entitiesWith(components.RigidBody);
            try expectEqual(@as(usize, 400), simulation.bodyCount());
            height.* = world.getComponent(things[things.len - 1], Transform).?.position[1];
            // The next match starts in a memory that has room again.
            while (world.entitiesWith(components.RigidBody).len > 0) world.destroyEntity(world.entitiesWith(components.RigidBody)[0]);
            simulation.reset();
            try stepAlone(simulation, &world);
            try expect(!simulation.outgrown());
        }
        try expectEqual(heights[0], heights[1]);
    }
}

/// `count` crates in one place, each of which touches every other, over a slab.
fn addHeap(world: *World, count: usize) !void {
    for (0..count) |index| {
        const crate = try world.createNamedEntity("Crate");
        try world.setComponent(crate, Transform, .{ .position = math.vec3(@as(f32, @floatFromInt(index)) * 0.001, 3, 0) });
        try world.setComponent(crate, components.RigidBody, .{ .mass = 10 });
        try world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.splat3(0.5) });
    }
}

test "a world that goes back has room for as many contacts as any, and a save pays for the ones there are" {
    if (comptime !physics_world.has_jolt) return error.SkipZigTest;
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    try simulation.startRewinding();
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 50, 0) });
    try world.setComponent(ball, components.RigidBody, .{});
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere });
    var sizes: [3]usize = undefined;
    for (&sizes, 0..) |*size, round| {
        // 9,730 contacts for a step, and then nobody is there any more.
        if (round == 1) try addHeap(&world, 140);
        if (round == 2) while (world.entitiesWith(components.RigidBody).len > 1) world.destroyEntity(world.entitiesWith(components.RigidBody)[1]);
        for (0..if (round == 1) @as(usize, 1) else 3) |_| try stepAlone(simulation, &world);
        try expectEqual(@as(u32, 0), simulation.backend.three_d.left_out);
        const moment = try simulation.save(&world);
        size.* = moment.bytes();
        simulation.forget(moment);
    }
    std.debug.print("\n[a save] {d} KB, with 9,730 contacts {d} KB, without them again {d} KB\n", .{ sizes[0] / 1024, sizes[1] / 1024, sizes[2] / 1024 });
    try expect(sizes[0] < 700 * 1024);
    try expect(sizes[1] > sizes[0] + 9_730 * 200);
    // The lists of who touches whom keep the room they grew to.
    try expect(sizes[2] < sizes[1] / 3);
}

/// The room of a Jolt world's contact tables, for a test to write over.
const Tables = struct {
    whole: [state_block.max_idle]state_block.Idle = undefined,
    count: usize = 0,

    /// Of a world in which nothing has touched for a few steps: all but the
    /// buckets it always uses.
    fn of(simulation: *PhysicsWorld) Tables {
        var self: Tables = .{};
        self.count = simulation.backend.three_d.idleRoom(&self.whole).len;
        return self;
    }

    /// How much of the entries of one step is in use.
    fn fill(self: *const Tables, simulation: *PhysicsWorld) f32 {
        var now: [state_block.max_idle]state_block.Idle = undefined;
        var most: f32 = 0;
        for (simulation.backend.three_d.idleRoom(&now), self.whole[0..self.count]) |idle, whole| {
            if (whole.blank != null) continue;
            most = @max(most, 1 - @as(f32, @floatFromInt(idle.bytes.len)) / @as(f32, @floatFromInt(whole.bytes.len)));
        }
        return most;
    }

    fn scribble(stretches: []const state_block.Idle, random: std.Random, entries_only: bool) void {
        for (stretches) |stretch| {
            if (entries_only and stretch.blank != null) continue;
            random.bytes(@constCast(stretch.bytes));
        }
    }
};

fn passOver(_: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: u32) callconv(.c) bool {
    return false;
}

test "a heap goes back to the same bits whatever stands in the room of its contacts, from full to empty and back" {
    if (comptime !physics_world.has_jolt) return error.SkipZigTest;
    const zphy = @import("zphysics");
    zphy.registerAssertFailed(&passOver);
    defer zphy.registerAssertFailed(null);
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    // Most of the room there is, and more than there is.
    for ([_]usize{ 149, 200 }) |count| {
        const last = 14;
        const further = 3;
        const kept = [_]usize{ 0, 1, 2, 5, 11 };
        var forward: Stage = undefined;
        try forward.initHeap(&registry);
        defer forward.deinit();
        var shaken: Stage = undefined;
        try shaken.initHeap(&registry);
        defer shaken.deinit();
        const tables = Tables.of(shaken.simulation);
        try addHeap(&forward.world, count);
        try addHeap(&shaken.world, count);
        var marks: [last + 1]Marks = undefined;
        var fills: [last + 1]f32 = undefined;
        var moments: [kept.len]Stage.Moment = undefined;
        var saved: usize = 0;
        defer for (moments[0..saved]) |*moment| shaken.forget(moment);
        for (&marks, &fills, 0..) |*mark, *fill, tick| {
            if (tick > 0) {
                try forward.step();
                try shaken.step();
            }
            fill.* = tables.fill(shaken.simulation);
            // A difference goes on: it is looked for where somebody goes on from.
            if (std.mem.indexOfScalar(usize, &kept, tick -| further) != null) mark.* = try forward.marks();
            if (std.mem.indexOfScalar(usize, &kept, tick) == null) continue;
            moments[saved] = try shaken.save();
            saved += 1;
        }
        const left_out = forward.simulation.backend.three_d.left_out;
        std.debug.print("\n[a heap] {d} crates: the room for contacts is {d:.3} full at most and {d:.3} on tick {d}, {d} steps with too many\n", .{ count, std.mem.max(f32, &fills), fills[last], last, left_out });
        try expectEqual(@as(f32, 0), fills[0]);
        try expect(std.mem.max(f32, &fills) > 0.5);
        try expectEqual(count == 149, left_out == 0);
        try expect(fills[last] < 0.5);
        var generator = std.Random.DefaultPrng.init(count);
        const random = generator.random();
        for (0..15) |round| {
            // To each of them, from the one before it, the one after it and itself.
            const index = ([_]usize{ 0, 1, 2, 3, 4, 4, 3, 2, 1, 0, 0, 2, 4, 1, 3 })[round];
            Tables.scribble(tables.whole[0..tables.count], random, false);
            try shaken.goBack(&moments[index]);
            var now: [state_block.max_idle]state_block.Idle = undefined;
            const idle = shaken.simulation.backend.three_d.idleRoom(&now);
            for (idle) |stretch| if (stretch.blank) |blank| try expect(std.mem.allEqual(u8, stretch.bytes, blank));
            Tables.scribble(idle, random, true);
            for (0..further) |_| try shaken.step();
            try expectSame(marks[kept[index] + further], try shaken.marks(), .three_d, kept[index] + further, "after going back");
        }
    }
}

fn stepAlone(simulation: *PhysicsWorld, world: *World) !void {
    simulation.sync(world);
    simulation.step(physics.fixed_dt);
    simulation.writeBack(world);
}

fn expectSame(expected: Marks, got: Marks, engine: physics.Engine, tick: usize, when: []const u8) !void {
    if (expected.eql(got)) return;
    std.debug.print("\n[rewind] {s}, tick {d}, {s}: world {s}, engine {s}, events {s}\n", .{
        @tagName(engine),                                           tick,                                                         when,
        if (expected.world == got.world) "the same" else "differs", if (expected.engine == got.engine) "the same" else "differs", if (expected.events == got.events) "the same" else "differs",
    });
    return error.TestExpectedEqual;
}
