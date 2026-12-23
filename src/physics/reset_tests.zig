//! **A reset world replays like a fresh one** (docs/PHYSICS.md → "Determinism").
//!
//! Stop and every scene load call `PhysicsWorld.reset`, and the next Play
//! rebuilds every body from the restored scene. That Play has to be the SAME
//! run the first Play was, bit for bit: an editor recording is made after a
//! Stop-then-Play (docs/TESTING.md → "Frame numbering"), and the `replay` op
//! reproduces it in a second Session whose physics world is fresh — so a reset
//! world that steps to different floats than a fresh one is a recording that
//! fails at the first frame physics touches.
//!
//! One scene with everything the engine simulates — a tile map floor, a pile
//! of bodies, a character pushing a crate, two joints, a car and a pool — is
//! stepped in (a) a fresh world and (b) a world that already ran it (and lost
//! a body along the way), was reset and runs it again. Every frame's world
//! digest must agree, in both engines. A second test runs a bigger scene
//! before the reset and makes the measured run remove several bodies in one
//! frame and spawn new ones, which is where what the world's own bookkeeping
//! kept (not only the engine's) would show.
const std = @import("std");
const physics = @import("physics.zig");
const layers = @import("layers.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const allocator = std.testing.allocator;

/// Frames of the run that is compared.
const measured_frames = 240;
/// Frames the world runs before it is reset.
const warmup_frames = 150;
/// The warm-up frame on which one box of the pile is destroyed, so the world
/// that is reset has also removed a body mid-run (a coin collected, an enemy
/// killed) and not only built them.
const removal_frame = 60;

/// Sixty cells of floor, one row: the top of row 0 is the entity's y.
const level_map = "1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1," ++
    "1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1\n";

/// The entities a run drives or removes.
pub const Actors = struct {
    /// Three characters and the way each walks: two from the left and one
    /// from the right, all into the same crate.
    walkers: [3]Entity,
    /// The pile's boxes, column by column from the bottom.
    pile: [6]Entity,
};

/// Where each walker starts along x, and how fast it walks.
const walker_starts = [3]f32{ -9, -10.5, -3 };
const walker_speeds = [3]f32{ 1.5, 1.5, -1.5 };

/// What happens to the scene during a run, besides stepping.
const Script = struct {
    /// Destroyed together on `remove_at` (their bodies go in one `sync`).
    remove: []const Entity = &.{},
    remove_at: ?usize = null,
    /// Balls dropped over the pile on `spawn_at`.
    spawn: usize = 0,
    spawn_at: ?usize = null,
};

fn setText(buffer: []u8, length: *u8, text: []const u8) void {
    @memcpy(buffer[0..text.len], text);
    length.* = @intCast(text.len);
}

/// The scene, built the same way into any empty world, so two worlds built by
/// it hold the same ids.
pub fn buildScene(world: *World) !Actors {
    // The floor: a tile map, one compound body in 3D, one body of merged runs
    // in 2D. Sixty metres wide, sixty deep (the car drives along -Z in 3D).
    const level = try world.createNamedEntity("Level");
    try world.setComponent(level, Transform, .{ .position = math.vec3(-30, 0, 0) });
    var tilemap = components.Tilemap{ .solid = .filled, .cell_size = math.vec2(1, 1), .solid_depth = 60 };
    setText(&tilemap.map, &tilemap.map_len, "assets/level.map");
    try world.setComponent(level, components.Tilemap, tilemap);

    // A pile: two columns of three boxes and a ball dropped on top, so the
    // solver has many contacts to order.
    var pile: [6]Entity = undefined;
    for (0..2) |column| {
        for (0..3) |row| {
            var name_buffer: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "Box{d}{d}", .{ column, row });
            const box = try world.createNamedEntity(name);
            const x: f32 = @as(f32, @floatFromInt(column)) * 0.7;
            const y: f32 = 0.35 + @as(f32, @floatFromInt(row)) * 0.65;
            try world.setComponent(box, Transform, .{ .position = math.vec3(x, y, 0) });
            try world.setComponent(box, components.RigidBody, .{ .mass = 2, .restitution = 0.1 });
            try world.setComponent(box, components.Collider, .{ .shape = .box, .size = math.vec3(0.3, 0.3, 0.3) });
            pile[column * 3 + row] = box;
        }
    }
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0.35, 4, 0) });
    try world.setComponent(ball, components.RigidBody, .{ .mass = 3 });
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.3 });

    // Characters walking into a crate they push from both sides.
    var walkers: [3]Entity = undefined;
    for (&walkers, walker_starts) |*walker, start| {
        walker.* = try world.createNamedEntity("Walker");
        try world.setComponent(walker.*, Transform, .{ .position = math.vec3(start, 1.0, 0) });
        try world.setComponent(walker.*, components.CharacterBody, .{});
    }
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(-6, 0.5, 0) });
    try world.setComponent(crate, components.RigidBody, .{ .mass = 5 });
    try world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });

    // Joints: a pendulum on a ball joint and a limited hinge, both to the world.
    const bob = try world.createNamedEntity("Bob");
    try world.setComponent(bob, Transform, .{ .position = math.vec3(-14, 5, 0) });
    try world.setComponent(bob, components.RigidBody, .{});
    try world.setComponent(bob, components.Collider, .{ .shape = .sphere, .radius = 0.25 });
    try world.setComponent(bob, components.Joint, .{ .kind = .point, .anchor = math.vec3(-1.5, 0, 0) });
    const bar = try world.createNamedEntity("Bar");
    try world.setComponent(bar, Transform, .{ .position = math.vec3(-19, 5, 0) });
    try world.setComponent(bar, components.RigidBody, .{});
    try world.setComponent(bar, components.Collider, .{ .shape = .box, .size = math.vec3(1, 0.1, 0.1) });
    try world.setComponent(bar, components.Joint, .{ .kind = .hinge, .anchor = math.vec3(-1, 0, 0), .axis = math.vec3(0, 0, 1), .limited = true, .limit_min = -40, .limit_max = 10 });

    // A car on the throttle, steering a little. (Nothing here runs the
    // behaviour phase that would write the driver's numbers from actions.)
    const car = try world.createNamedEntity("Car");
    try world.setComponent(car, Transform, .{ .position = math.vec3(8, 1, 0) });
    try world.setComponent(car, components.RigidBody, .{ .mass = 1200 });
    try world.setComponent(car, components.Collider, .{ .shape = .box, .size = math.vec3(0.9, 0.3, 2.0) });
    try world.setComponent(car, components.Vehicle, .{ .throttle = 0.8, .steering = 0.2 });

    // A pool with a float drifting in its current.
    const pool = try world.createNamedEntity("Pool");
    try world.setComponent(pool, Transform, .{ .position = math.vec3(24, 1, 0) });
    try world.setComponent(pool, components.Buoyancy, .{ .size = math.vec3(3, 1, 3), .buoyancy = 1.8, .flow = math.vec3(0.3, 0, 0) });
    const float = try world.createNamedEntity("Float");
    try world.setComponent(float, Transform, .{ .position = math.vec3(23, 4, 0) });
    try world.setComponent(float, components.RigidBody, .{ .mass = 2 });
    try world.setComponent(float, components.Collider, .{ .shape = .box, .size = math.vec3(0.4, 0.3, 0.4) });

    return .{ .walkers = walkers, .pile = pile };
}

/// `count` static boxes and `count / 4` characters far from everything: a
/// bigger scene than the measured one, so the world that is reset has held
/// more bodies and characters than it will again.
fn buildFiller(world: *World, count: usize) !void {
    for (0..count) |index| {
        const box = try world.createNamedEntity("Filler");
        try world.setComponent(box, Transform, .{ .position = math.vec3(200 + @as(f32, @floatFromInt(index)) * 2, 0, 0) });
        try world.setComponent(box, components.RigidBody, .{ .motion = .static });
        try world.setComponent(box, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
    }
    for (0..count / 4) |index| {
        const extra = try world.createNamedEntity("Extra");
        try world.setComponent(extra, Transform, .{ .position = math.vec3(200 + @as(f32, @floatFromInt(index)) * 2, 1.5, 0) });
        try world.setComponent(extra, components.CharacterBody, .{});
    }
}

/// A ball dropped over the pile (the `index`th of a spawn).
fn spawnBall(world: *World, index: usize) !void {
    const ball = try world.createNamedEntity("Dropped");
    const offset: f32 = @floatFromInt(index);
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0.1 + offset * 0.25, 3 + offset * 0.7, 0) });
    try world.setComponent(ball, components.RigidBody, .{ .mass = 1 });
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.2 });
}

/// Step `world` for `frames` frames on `simulation`, writing each frame's
/// digest into `out` when there is one. The walkers are told to walk on the
/// first frame (a character's `move` is sticky); `script` removes and spawns.
fn run(
    simulation: *PhysicsWorld,
    world: *World,
    registry: *const ComponentRegistry,
    actors: Actors,
    frames: usize,
    out: ?[]u64,
    script: Script,
) !void {
    for (0..frames) |frame| {
        if (script.remove_at == frame) {
            for (script.remove) |entity| world.destroyEntity(entity);
        }
        if (script.spawn_at == frame) {
            for (0..script.spawn) |index| try spawnBall(world, index);
        }
        simulation.sync(world);
        if (frame == 0) {
            for (actors.walkers, walker_speeds) |walker, speed| _ = simulation.move(walker, math.vec3(speed, 0, 0));
        }
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
        if (out) |digests| digests[frame] = digest.worldDigest(world, registry);
    }
}

/// The first frame whose digests differ, or null when every frame agrees.
fn firstDifference(expected: []const u64, got: []const u64) ?usize {
    for (expected, got, 0..) |left, right, frame| {
        if (left != right) return frame;
    }
    return null;
}

/// A project directory holding the level's map.
pub const LevelProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn init() !LevelProject {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = blocking_io.io();
        try tmp.dir.createDirPath(io, "assets");
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/level.map", .data = level_map });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{ .tmp = tmp, .root = try allocator.dupe(u8, buffer[0..length]) };
    }

    pub fn deinit(self: *LevelProject) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// How one comparison is set up: what the world that is reset ran first, and
/// what happens during the measured run.
const Case = struct {
    /// Filler bodies in the warm-up scene (none: the same scene as measured).
    filler: usize = 0,
    /// Remove the pile's boxes at these indices together on `churn_at`, and
    /// drop `spawn` balls the frame after.
    churn: []const usize = &.{},
    churn_at: ?usize = null,
    spawn: usize = 0,
};

/// The measured run on `simulation`, from a freshly built scene.
fn measure(simulation: *PhysicsWorld, registry: *const ComponentRegistry, case: Case, out: []u64) !void {
    var world = World.init(allocator);
    defer world.deinit();
    const actors = try buildScene(&world);
    var doomed: [6]Entity = undefined;
    for (case.churn, 0..) |index, slot| doomed[slot] = actors.pile[index];
    try run(simulation, &world, registry, actors, measured_frames, out, .{
        .remove = doomed[0..case.churn.len],
        .remove_at = case.churn_at,
        .spawn = case.spawn,
        .spawn_at = if (case.churn_at) |at| at + 1 else null,
    });
}

/// Run `case` in a fresh world and in a reset one, per engine, and answer
/// whether any engine's runs parted (each one that did is printed).
fn resetParts(project: *const LevelProject, registry: *const ComponentRegistry, case: Case, label: []const u8) !bool {
    var parted = false;
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        // (a) A fresh world.
        var fresh: [measured_frames]u64 = undefined;
        {
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            simulation.configure(project.root, layers.Matrix.init());
            try measure(simulation, registry, case, &fresh);
        }

        // (b) A world that ran the scene — and lost a box on the way — then
        // was reset, as Stop resets it, and runs the scene again.
        var again: [measured_frames]u64 = undefined;
        {
            const simulation = try PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            simulation.configure(project.root, layers.Matrix.init());
            {
                var world = World.init(allocator);
                defer world.deinit();
                const actors = try buildScene(&world);
                try buildFiller(&world, case.filler);
                try run(simulation, &world, registry, actors, warmup_frames, null, .{
                    .remove = actors.pile[4..5],
                    .remove_at = removal_frame,
                });
            }
            simulation.reset();
            try measure(simulation, registry, case, &again);
        }

        if (firstDifference(&fresh, &again)) |frame| {
            std.debug.print(
                "\n[reset] {s}, {s}: the reset world parted from the fresh one at frame {d} of {d} (fresh 0x{x}, reset 0x{x})\n",
                .{ label, @tagName(engine), frame, measured_frames, fresh[frame], again[frame] },
            );
            parted = true;
        }
        // Something really moved: the run is not a still life that any world
        // would agree on.
        try std.testing.expect(fresh[0] != fresh[measured_frames - 1]);
    }
    return parted;
}

test "a reset world steps the same scene to the same digest on every frame as a fresh one, in both engines" {
    var project = try LevelProject.init();
    defer project.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    // Both engines run before the verdict, so a failure names each.
    if (try resetParts(&project, &registry, .{}, "the same scene")) return error.TestExpectedEqual;
}

test "after a bigger scene, a reset world still matches a fresh one when bodies go and come mid-run" {
    var project = try LevelProject.init();
    defer project.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    // A hundred bodies (and twenty-five characters) more before the reset than
    // after it; then three boxes of the pile vanish in one frame and three
    // balls drop in the next — removal order and the ids the new bodies get
    // are what is compared. These three boxes (entities 2, 5 and 6) iterate
    // in a different order in a map sized for the bigger scene than in a
    // fresh one; a triple that happens to iterate alike in both (1, 3, 6
    // does) would prove nothing about the maps.
    const case = Case{ .filler = 100, .churn = &.{ 1, 4, 5 }, .churn_at = 40, .spawn = 3 };
    if (try resetParts(&project, &registry, case, "bigger scene, churn")) return error.TestExpectedEqual;
}
