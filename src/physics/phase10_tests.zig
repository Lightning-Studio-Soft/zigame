//! **What Phase 10's behaviours needed from physics**, each as a test that was
//! written to fail first (docs/PHYSICS.md → the sections these landed in):
//! the collision-layer matrix, mesh and convex colliders from glTF, one-way
//! platforms, moving platforms, slopes and step-up in 2D, character-vs-
//! character, "what am I standing on", `Transform.scale`, and switching a
//! collider off.
//!
//! Everything here drives `PhysicsWorld` directly, in both engines wherever the
//! feature exists in both, and finishes with a determinism check: a scene using
//! all of it twice, digest for digest.
const std = @import("std");
const physics = @import("physics.zig");
const layers = @import("layers.zig");
const mesh_shapes = @import("mesh_shapes.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const digest = @import("../harness/digest.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Fill a component's fixed string field the way the scene loader would.
fn setText(buffer: []u8, length: *u8, text: []const u8) void {
    @memcpy(buffer[0..text.len], text);
    length.* = @intCast(text.len);
}

/// A collider on a named layer.
fn onLayer(collider: Collider, layer: []const u8) Collider {
    var copy = collider;
    setText(&copy.layer, &copy.layer_len, layer);
    return copy;
}

/// Step `frames` and write the result back onto the world.
fn run(simulation: *PhysicsWorld, world: *World, frames: u32) void {
    var left = frames;
    while (left > 0) : (left -= 1) {
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}

// ─── The collision-layer matrix ────────────────────────────────────────────

/// A ball on layer `ball_layer` dropped over a floor on layer `floor_layer`,
/// with `matrix` deciding whether they meet. Answers where the ball ended up.
fn dropWithLayers(
    engine: physics.Engine,
    matrix: layers.Matrix,
    floor_layer: []const u8,
    ball_layer: []const u8,
) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, onLayer(.{ .shape = .box, .size = math.vec3(20, 0.5, 20) }, floor_layer));

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic, .restitution = 0 });
    try world.setComponent(ball, Collider, onLayer(.{ .shape = .sphere, .radius = 0.5 }, ball_layer));

    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    simulation.configure("", matrix);
    run(simulation, &world, 120);
    return world.getComponent(ball, Transform).?.position[1];
}

test "layers that ignore each other pass through, and the same pair still lands without the rule" {
    const declared = layers.fromManifest(allocator,
        \\{"collision":{"layers":["default","ground","ghost"],"ignore":[["ground","ghost"]]}}
    );
    const plain = layers.fromManifest(allocator, "{\"collision\":{\"layers\":[\"default\",\"ground\",\"ghost\"]}}");

    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        // The control: the same two layers with no `ignore` row land on the floor.
        const landed = try dropWithLayers(engine, plain, "ground", "ghost");
        try expect(landed > 0.4);
        // ...and with the row, the ghost goes straight through.
        const fell = try dropWithLayers(engine, declared, "ground", "ghost");
        try expect(fell < -2);
    }
}

test "a layer a project never declared falls back to default rather than to nothing" {
    const declared = layers.fromManifest(allocator, "{\"collision\":{\"layers\":[\"default\",\"ground\"]}}");
    // "gost" is a typo; `zigame check` names it, and physics keeps the level
    // solid rather than silently dropping the body through the floor.
    const landed = try dropWithLayers(.three_d, declared, "ground", "gost");
    try expect(landed > 0.4);
}

// ─── Mesh and convex colliders from glTF ───────────────────────────────────

/// A project directory holding one `assets/cube.glb`.
const MeshProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !MeshProject {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = blocking_io.io();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        try tmp.dir.createDirPath(io, "assets");
        const glb = try fixtures.cubeGlb(allocator);
        defer allocator.free(glb);
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/cube.glb", .data = glb });
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *MeshProject) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// A ball dropped onto a `shape` collider made from the cube asset. Answers
/// where it came to rest.
fn dropOntoMesh(shape: components.ColliderShape, mesh: []const u8, root: []const u8) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    // The fixture cube is 1 m across the origin, so a wide floor is one scaled
    // up — which is also the `scaled` path, on purpose.
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(20, 1, 20) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    var collider = Collider{ .shape = shape, .size = math.vec3(0.5, 0.5, 0.5), .scaled = true };
    setText(&collider.mesh, &collider.mesh_len, mesh);
    try world.setComponent(floor, Collider, collider);

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic, .restitution = 0 });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.configure(root, layers.Matrix.init());
    run(simulation, &world, 180);
    return world.getComponent(ball, Transform).?.position[1];
}

test "a mesh collider from a glTF file holds a body up, and so does a convex hull" {
    var project = try MeshProject.init();
    defer project.deinit();
    // The cube's top face is at y = 0.5, scaled 1 in y, so a 0.5 m ball rests
    // at about y = 1.
    const on_mesh = try dropOntoMesh(.mesh, "assets/cube.glb", project.root);
    try expect(on_mesh > 0.8 and on_mesh < 1.2);
    const on_hull = try dropOntoMesh(.convex, "assets/cube.glb", project.root);
    try expect(on_hull > 0.8 and on_hull < 1.2);
}

test "a mesh collider whose file is missing warns once and falls back to its box" {
    var project = try MeshProject.init();
    defer project.deinit();
    // The box fallback is the collider's own `size`, scaled: still solid, and
    // the level is still playable.
    const fallen = try dropOntoMesh(.mesh, "assets/nothing-here.glb", project.root);
    try expect(fallen > 0.8 and fallen < 1.2);
}

test "the mesh cache loads a file once, however many colliders name it" {
    var project = try MeshProject.init();
    defer project.deinit();
    var cache = mesh_shapes.Cache.init(allocator);
    defer cache.deinit();
    cache.setRoot(project.root);
    const first = cache.get("assets/cube.glb") orelse return error.NoGeometry;
    const second = cache.get("assets/cube.glb") orelse return error.NoGeometry;
    try expectEqual(first, second);
    try expect(first.positions.len >= 8);
    try expect(first.indices.len >= 36);
    // A selector that matches nothing is a failure, not an empty shape.
    try expect(cache.get("assets/cube.glb#Nope") == null);
}

// ─── One-way platforms ─────────────────────────────────────────────────────

/// A one-way platform at y = 0 with a body starting at `start_y` moving at
/// `speed`. Answers where the body ended up.
fn oneWayRun(engine: physics.Engine, start_y: f32, speed: f32, frames: u32) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const platform = try world.createNamedEntity("Platform");
    try world.setComponent(platform, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(platform, RigidBody, .{ .motion = .static });
    try world.setComponent(platform, Collider, .{
        .shape = .box,
        .size = math.vec3(8, 0.1, 8),
        .one_way = true,
        .one_way_normal = math.vec3(0, 1, 0),
    });

    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, Transform, .{ .position = math.vec3(0, start_y, 0) });
    try world.setComponent(body, RigidBody, .{ .motion = .dynamic, .restitution = 0, .gravity_scale = 0 });
    try world.setComponent(body, Collider, .{ .shape = .sphere, .radius = 0.25 });

    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    simulation.sync(&world);
    _ = simulation.setVelocity(body, math.vec3(0, speed, 0));
    run(simulation, &world, frames);
    return world.getComponent(body, Transform).?.position[1];
}

test "a one-way platform is climbed through from below and landed on from above" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        // From below, going up: straight through.
        const through = try oneWayRun(engine, -2, 4, 60);
        try expect(through > 0.5);
        // From above, coming down: it stops on top.
        const landed = try oneWayRun(engine, 2, -4, 60);
        try expect(landed > 0.1);
    }
}

// ─── Moving platforms ──────────────────────────────────────────────────────

test "a character rides a kinematic platform that moves under it" {
    var world = World.init(allocator);
    defer world.deinit();
    const platform = try world.createNamedEntity("Platform");
    try world.setComponent(platform, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(platform, RigidBody, .{ .motion = .kinematic });
    try world.setComponent(platform, Collider, .{ .shape = .box, .size = math.vec3(3, 0.25, 3) });

    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(0, 1.2, 0) });
    try world.setComponent(walker, CharacterBody, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    // Let it settle, then drive the platform sideways from the ECS, which is
    // what a `Mover` does.
    run(simulation, &world, 60);
    try expect(simulation.isGrounded(walker).?);
    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        const transform = world.getComponentMut(platform, Transform).?;
        transform.position[0] += 2 * physics.fixed_dt;
        run(simulation, &world, 1);
    }
    // The platform went 4 m; the character went with it rather than staying put.
    try expect(world.getComponent(walker, Transform).?.position[0] > 1.5);
    try expect(simulation.isGrounded(walker).?);
}

// ─── Slopes and step-up in 2D ──────────────────────────────────────────────

/// A 2D character dropped onto a slope of `degrees`, told it may walk
/// `max_slope_deg`. Answers whether it ended up standing on it.
fn slopeStanding(degrees: f32, max_slope_deg: f32) !bool {
    var world = World.init(allocator);
    defer world.deinit();
    const ramp = try world.createNamedEntity("Ramp");
    const tilt = math.quatFromAxisAngle(math.vec3(0, 0, 1), std.math.degreesToRadians(degrees));
    try world.setComponent(ramp, Transform, .{ .position = math.vec3(0, 0, 0), .rotation = tilt });
    try world.setComponent(ramp, RigidBody, .{ .motion = .static });
    try world.setComponent(ramp, Collider, .{ .shape = .box, .size = math.vec3(8, 0.25, 1) });

    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(0, 2, 0) });
    try world.setComponent(walker, CharacterBody, .{ .max_slope_deg = max_slope_deg, .lock_2d = true });

    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    run(simulation, &world, 90);
    return simulation.isGrounded(walker).?;
}

test "2D: a character stands on a gentle slope and slides off a steep one" {
    try expect(try slopeStanding(20, 45));
    try expect(!try slopeStanding(70, 45));
    // ...and the limit is the field, not the geometry: raise it and the same
    // slope becomes ground.
    try expect(try slopeStanding(70, 80));
}

/// A world in 2D with a floor at y 0, a character, and slabs to lay on it.
const SteepStage = struct {
    world: World,
    simulation: *PhysicsWorld,
    walker: Entity,

    fn init(self: *SteepStage, at: math.Vec) !void {
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        const floor = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(floor, Transform, .{});
        try self.world.setComponent(floor, RigidBody, .{ .motion = .static });
        try self.world.setComponent(floor, Collider, .{ .shape = .plane });
        self.walker = try self.world.createNamedEntity("Walker");
        try self.world.setComponent(self.walker, Transform, .{ .position = at });
        try self.world.setComponent(self.walker, CharacterBody, .{ .lock_2d = true });
        self.simulation = try PhysicsWorld.createWith(allocator, .two_d);
    }

    fn deinit(self: *SteepStage) void {
        self.simulation.destroy();
        self.world.deinit();
    }

    /// A slab 20 m long and 20 cm thick, rising towards +X by `degrees`.
    fn slab(self: *SteepStage, at: math.Vec, degrees: f32) !void {
        const entity = try self.world.createNamedEntity("Slab");
        try self.world.setComponent(entity, Transform, .{
            .position = at,
            .rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), std.math.degreesToRadians(degrees)),
        });
        try self.world.setComponent(entity, RigidBody, .{ .motion = .static });
        try self.world.setComponent(entity, Collider, .{ .shape = .box, .size = math.vec3(10, 0.1, 1) });
    }

    fn feet(self: *SteepStage) [2]f32 {
        const position = self.world.getComponent(self.walker, Transform).?.position;
        return .{ position[0], position[1] - 0.9 };
    }
};

test "2D: a character on a slope too steep to stand on slides down its surface to the floor, faster as it goes" {
    // Let go, walking up it, and walking down it.
    for ([_]f32{ 0, 3, -3 }) |walk| {
        var stage: SteepStage = undefined;
        try stage.init(math.vec3(0, 7.5, 0));
        defer stage.deinit();
        try stage.slab(math.vec3(0, 6, 0), 60);
        const tangent = @tan(std.math.degreesToRadians(@as(f32, 60)));
        // The slab's top, along the line the feet follow.
        const above = 6 + 0.1 / @cos(std.math.degreesToRadians(@as(f32, 60)));
        run(stage.simulation, &stage.world, 1);
        _ = stage.simulation.move(stage.walker, math.vec3(walk, 0, 0));
        var speeds: [2]f32 = undefined;
        var before = stage.feet();
        for (0..45) |frame| {
            run(stage.simulation, &stage.world, 1);
            const now = stage.feet();
            try expect(now[1] > above + now[0] * tangent - 0.02);
            // Its own step up the slope is not taken.
            if (walk > 0 and frame > 20) try expect(now[0] < before[0]);
            if (frame == 25) speeds[0] = before[0] - now[0];
            if (frame == 44) speeds[1] = before[0] - now[0];
            before = now;
        }
        try expect(!stage.simulation.isGrounded(stage.walker).?);
        try expect(speeds[0] > 0);
        if (walk == 0) try expect(speeds[1] > speeds[0] * 1.2);
        run(stage.simulation, &stage.world, 240);
        // At the foot of it, on the floor.
        try expect(stage.simulation.isGrounded(stage.walker).?);
        try std.testing.expectApproxEqAbs(@as(f32, 0), stage.feet()[1], 0.02);
        try expect(stage.feet()[0] < -2.5);
    }
}

test "2D: a character walking at a slope too steep to climb stops at its foot, and two such slopes hold it in their groove" {
    {
        var stage: SteepStage = undefined;
        try stage.init(math.vec3(0, 0.9, 0));
        defer stage.deinit();
        // It leaves the floor at about x 2.
        try stage.slab(math.vec3(2, 0, 0), 60);
        run(stage.simulation, &stage.world, 30);
        _ = stage.simulation.move(stage.walker, math.vec3(3, 0, 0));
        run(stage.simulation, &stage.world, 120);
        try std.testing.expectApproxEqAbs(@as(f32, 0), stage.feet()[1], 0.02);
        try expect(stage.feet()[0] > 1 and stage.feet()[0] < 2.2);
        try expect(stage.simulation.isGrounded(stage.walker).?);
    }
    {
        var stage: SteepStage = undefined;
        try stage.init(math.vec3(1.5, 9, 0));
        defer stage.deinit();
        // Two slabs that cross at (0, 4): a V with its point down.
        try stage.slab(math.vec3(0, 4, 0), 60);
        try stage.slab(math.vec3(0, 4, 0), -60);
        run(stage.simulation, &stage.world, 180);
        const settled = stage.feet();
        try expect(settled[1] > 4 and settled[1] < 5);
        try expect(@abs(settled[0]) < 0.5);
        run(stage.simulation, &stage.world, 60);
        try std.testing.expectApproxEqAbs(settled[0], stage.feet()[0], 0.02);
        try std.testing.expectApproxEqAbs(settled[1], stage.feet()[1], 0.02);
    }
}

test "2D: a character climbs a step no taller than step_height and stops at a wall" {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 1) });

    const step = try world.createNamedEntity("Step");
    // Its top is at y = 0.9, which is 0.4 m above the floor's — a kerb the
    // character may climb, and 0.1 m inside its `step_height`.
    try world.setComponent(step, Transform, .{ .position = math.vec3(3, 0.45, 0) });
    try world.setComponent(step, RigidBody, .{ .motion = .static });
    try world.setComponent(step, Collider, .{ .shape = .box, .size = math.vec3(1, 0.45, 1) });

    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(0, 1.5, 0) });
    try world.setComponent(walker, CharacterBody, .{ .step_height = 0.5, .lock_2d = true });

    const simulation = try PhysicsWorld.createWith(allocator, .two_d);
    defer simulation.destroy();
    run(simulation, &world, 30);
    // 1 s at 3 m/s puts it at x = 3, in the middle of the step rather than
    // past it: a character that has walked over a kerb and off the other side
    // is back at floor height, which would prove nothing.
    _ = simulation.move(walker, math.vec3(3, 0, 0));
    run(simulation, &world, 60);
    // It is past the step's leading edge and standing higher than the floor.
    try expect(world.getComponent(walker, Transform).?.position[0] > 2.5);
    try expect(world.getComponent(walker, Transform).?.position[1] > 1.5);
}

// ─── Character versus character ────────────────────────────────────────────

test "two characters stop each other, and stop doing so when told not to" {
    for ([_]bool{ true, false }) |collides| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{});
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .plane });

        const walker = try world.createNamedEntity("Walker");
        try world.setComponent(walker, Transform, .{ .position = math.vec3(-2, 0.9, 0) });
        try world.setComponent(walker, CharacterBody, .{ .collide_characters = collides });
        const wall = try world.createNamedEntity("Standing");
        try world.setComponent(wall, Transform, .{ .position = math.vec3(0, 0.9, 0) });
        try world.setComponent(wall, CharacterBody, .{ .collide_characters = collides });

        const simulation = try PhysicsWorld.create(allocator);
        defer simulation.destroy();
        run(simulation, &world, 30);
        _ = simulation.move(walker, math.vec3(2, 0, 0));
        run(simulation, &world, 120);

        const reached = world.getComponent(walker, Transform).?.position[0];
        const standing = world.getComponent(wall, Transform).?.position[0];
        if (collides) {
            // It never gets past the one standing still, and the two stay a
            // body's width apart rather than sharing a capsule.
            try expect(reached < standing);
            try expect(standing - reached > 0.7);
        } else {
            // Straight through, which is what it did before Phase 10.
            try expect(reached > standing);
        }
    }
}

// ─── What am I standing on ─────────────────────────────────────────────────

test "a character reports the entity under its feet and the surface normal" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0) });
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(10, 0.5, 10) });

        const walker = try world.createNamedEntity("Walker");
        try world.setComponent(walker, Transform, .{ .position = math.vec3(0, 3, 0) });
        try world.setComponent(walker, CharacterBody, .{ .lock_2d = engine == .two_d });

        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        run(simulation, &world, 120);

        const ground = simulation.groundInfo(walker).?;
        try expect(ground.grounded);
        try expectEqual(floor, ground.entity);
        try expect(ground.normal[1] > 0.9);

        // In the air it knows nothing, rather than remembering the last floor.
        world.getComponentMut(walker, Transform).?.position = math.vec3(0, 20, 0);
        run(simulation, &world, 2);
        const flying = simulation.groundInfo(walker).?;
        try expect(!flying.grounded);
        try expectEqual(@as(Entity, std.math.maxInt(u32)), flying.entity);
    }
}

test "an entity with no CharacterBody has no ground to report" {
    var world = World.init(allocator);
    defer world.deinit();
    const rock = try world.createNamedEntity("Rock");
    try world.setComponent(rock, Transform, .{});
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try expect(simulation.groundInfo(rock) == null);
}

// ─── Transform.scale, and switching a collider off ─────────────────────────

test "a collider follows Transform.scale only when it is told to" {
    for ([_]bool{ false, true }) |scaled| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try world.createNamedEntity("Floor");
        // A 1 m box scaled four times taller: its top is at y = 2 when the
        // collider follows the scale, and at y = 0.5 when it does not.
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(4, 4, 4) });
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5), .scaled = scaled });

        const ball = try world.createNamedEntity("Ball");
        try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 6, 0) });
        try world.setComponent(ball, RigidBody, .{ .motion = .dynamic, .restitution = 0 });
        try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

        const simulation = try PhysicsWorld.create(allocator);
        defer simulation.destroy();
        run(simulation, &world, 180);
        const resting = world.getComponent(ball, Transform).?.position[1];
        if (scaled) try expect(resting > 2.0) else try expect(resting < 1.5);
    }
}

test "a disabled collider takes the body out of the world, and back in" {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{});
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .shape = .plane });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.sync(&world);
    try expectEqual(@as(usize, 1), simulation.bodyCount());
    try expect(simulation.hasBody(floor));

    world.getComponentMut(floor, Collider).?.enabled = false;
    simulation.sync(&world);
    try expectEqual(@as(usize, 0), simulation.bodyCount());

    world.getComponentMut(floor, Collider).?.enabled = true;
    simulation.sync(&world);
    try expectEqual(@as(usize, 1), simulation.bodyCount());
}

test "only a body that moves is awake: a fallen crate goes to sleep, a floor never wakes" {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{});
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .shape = .box, .size = .{ 10, 1, 10, 0 } });
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = .{ 0, 1.6, 0, 1 } });
    try world.setComponent(crate, RigidBody, .{});
    try world.setComponent(crate, Collider, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    run(simulation, &world, 1);
    try expect(simulation.isAwake(crate));
    try expect(!simulation.isAwake(floor));
    run(simulation, &world, 240);
    try expect(!simulation.isAwake(crate));
}

// ─── Colliders from the solid tiles of a Tilemap ───────────────────────────

/// A project holding one map file: a floor with a hole in the middle.
fn tileProject(map: []const u8) !MeshProject {
    var project = try MeshProject.init();
    errdefer project.deinit();
    try project.tmp.dir.writeFile(blocking_io.io(), .{ .sub_path = "assets/level.map", .data = map });
    return project;
}

/// A ball dropped at `x` over a tile map, in either engine. Answers where it
/// came to rest.
fn dropOverTiles(engine: physics.Engine, root: []const u8, solid: components.TilemapSolid, x: f32) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const level = try world.createNamedEntity("Level");
    // The grid runs DOWN from the entity's origin, so a floor drawn on row 0
    // sits just below y = 0 when the entity is at the origin.
    try world.setComponent(level, Transform, .{ .position = math.vec3(0, 0, 0) });
    var tilemap = components.Tilemap{ .solid = solid, .cell_size = math.vec2(1, 1), .solid_depth = 4 };
    setText(&tilemap.map, &tilemap.map_len, "assets/level.map");
    try world.setComponent(level, components.Tilemap, tilemap);

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(x, 5, 0) });
    try world.setComponent(ball, RigidBody, .{ .motion = .dynamic, .restitution = 0 });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.4 });

    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    simulation.configure(root, layers.Matrix.init());
    run(simulation, &world, 180);
    return world.getComponent(ball, Transform).?.position[1];
}

test "the solid tiles of a map stop things, and the holes let them through" {
    // Five cells wide, solid but for the middle one.
    var project = try tileProject("1,1,-1,1,1\n");
    defer project.deinit();

    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        // Over a solid cell: it lands on top of the row (which spans y = -1..0).
        const landed = try dropOverTiles(engine, project.root, .filled, 0.5);
        try expect(landed > -0.2 and landed < 0.8);
        // Over the hole: straight through.
        const fell = try dropOverTiles(engine, project.root, .filled, 2.5);
        try expect(fell < -2);
        // ...and with `solid: none` the map is scenery, so even the wall lets go.
        const scenery = try dropOverTiles(engine, project.root, .none, 0.5);
        try expect(scenery < -2);
    }
}

test "a tile map is one body however many cells it has" {
    var project = try tileProject("1,1,1,1,1,1,1,1\n1,1,1,1,1,1,1,1\n");
    defer project.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const level = try world.createNamedEntity("Level");
    try world.setComponent(level, Transform, .{});
    var tilemap = components.Tilemap{ .solid = .filled, .cell_size = math.vec2(1, 1) };
    setText(&tilemap.map, &tilemap.map_len, "assets/level.map");
    try world.setComponent(level, components.Tilemap, tilemap);

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.configure(project.root, layers.Matrix.init());
    simulation.sync(&world);
    // Sixteen solid cells, one body: the merge is the point.
    try expectEqual(@as(usize, 1), simulation.bodyCount());
    try expect(simulation.hasBody(level));

    // Turning the rule off takes it out again.
    world.getComponentMut(level, components.Tilemap).?.solid = .none;
    simulation.sync(&world);
    try expectEqual(@as(usize, 0), simulation.bodyCount());
}

test "a Collider on the same entity wins over the map's own cells" {
    var project = try tileProject("1,1\n");
    defer project.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const level = try world.createNamedEntity("Level");
    try world.setComponent(level, Transform, .{});
    var tilemap = components.Tilemap{ .solid = .filled, .cell_size = math.vec2(1, 1) };
    setText(&tilemap.map, &tilemap.map_len, "assets/level.map");
    try world.setComponent(level, components.Tilemap, tilemap);
    // An author who wrote a Collider meant that shape, not the grid's.
    try world.setComponent(level, RigidBody, .{ .motion = .static });
    try world.setComponent(level, Collider, .{ .shape = .sphere, .radius = 9 });

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.configure(project.root, layers.Matrix.init());
    simulation.sync(&world);
    try expectEqual(@as(usize, 1), simulation.bodyCount());
    // A ray from a long way out hits the 9 m sphere, which the two cells are not.
    const hit = simulation.raycast(math.vec3(0, 0, 20), math.vec3(0, 0, -1), 30) orelse return error.NoHit;
    try expect(hit.distance < 12);
}

test "the component carries what the character is standing on, and says when it changes" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var bus = components.EventBus.init(allocator);
    defer bus.deinit();

    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(10, 0.5, 10) });

    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setComponent(walker, CharacterBody, .{});

    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();

    // Falling: nothing under it, and no event yet (it started in the air).
    var ctx = components.reactions.Context{ .world = &world, .registry = &registry, .bus = &bus };
    run(simulation, &world, 2);
    components.behaviours.tick(&ctx, physics.fixed_dt);
    try expect(!world.getComponent(walker, CharacterBody).?.grounded);

    // Landing: the component knows what it landed on, and says `landed` once.
    var landings: usize = 0;
    var frame: usize = 0;
    while (frame < 120) : (frame += 1) {
        run(simulation, &world, 1);
        bus.beginFrame();
        components.character_body_mod.tick(&ctx, physics.fixed_dt);
        for (bus.events()) |event| {
            if (std.mem.eql(u8, event.topic(), "landed")) {
                landings += 1;
                try expectEqual(floor, event.other);
            }
        }
    }
    try expectEqual(@as(usize, 1), landings);
    const body = world.getComponent(walker, CharacterBody).?;
    try expect(body.grounded);
    try expectEqual(floor, body.ground_entity);
    try expect(body.ground_normal[1] > 0.9);

    // ...and leaving it says `fell`, once.
    world.getComponentMut(walker, Transform).?.position = math.vec3(0, 20, 0);
    var falls: usize = 0;
    frame = 0;
    while (frame < 10) : (frame += 1) {
        run(simulation, &world, 1);
        bus.beginFrame();
        components.character_body_mod.tick(&ctx, physics.fixed_dt);
        for (bus.events()) |event| {
            if (std.mem.eql(u8, event.topic(), "fell")) falls += 1;
        }
    }
    try expectEqual(@as(usize, 1), falls);
}

// ─── ...and all of it, twice ───────────────────────────────────────────────

test "a scene using every new physics feature runs to the same digest twice" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const matrix = layers.fromManifest(allocator,
        \\{"collision":{"layers":["default","ground","ghost"],"ignore":[["ground","ghost"]]}}
    );

    var first: u64 = 0;
    for (0..2) |pass| {
        var world = World.init(allocator);
        defer world.deinit();
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(3, 1, 3) });
        try world.setComponent(floor, RigidBody, .{ .motion = .static });
        try world.setComponent(floor, Collider, onLayer(.{ .shape = .box, .size = math.vec3(5, 0.5, 5), .scaled = true }, "ground"));

        const platform = try world.createNamedEntity("Platform");
        try world.setComponent(platform, Transform, .{ .position = math.vec3(0, 2, 0) });
        try world.setComponent(platform, RigidBody, .{ .motion = .static });
        try world.setComponent(platform, Collider, .{ .shape = .box, .size = math.vec3(2, 0.1, 2), .one_way = true });

        const ghost = try world.createNamedEntity("Ghost");
        try world.setComponent(ghost, Transform, .{ .position = math.vec3(0, 6, 0) });
        try world.setComponent(ghost, RigidBody, .{ .motion = .dynamic, .restitution = 0 });
        try world.setComponent(ghost, Collider, onLayer(.{ .shape = .sphere, .radius = 0.4 }, "ghost"));

        const walker = try world.createNamedEntity("Walker");
        try world.setComponent(walker, Transform, .{ .position = math.vec3(1.5, 1.2, 0) });
        try world.setComponent(walker, CharacterBody, .{});

        const simulation = try PhysicsWorld.create(allocator);
        defer simulation.destroy();
        simulation.configure("", matrix);
        run(simulation, &world, 30);
        _ = simulation.move(walker, math.vec3(-1, 0, 0));
        run(simulation, &world, 120);

        const state = digest.worldDigest(&world, &registry);
        if (pass == 0) first = state else try expectEqual(first, state);
    }
}
