//! **The floating origin** (docs/PROCGEN.md → "The floating origin"): a big
//! world played near zero, where 32-bit floats are fine.
//!
//! One float step at 6,000 km is half a metre: a camera there jitters by that
//! much as it moves, and a walker cannot take a 1 cm step at all (6,000,000 +
//! 0.01 is 6,000,000 in `f32`). The `FloatingOrigin` component fixes it the way
//! every big-world engine does: while playing, once the focus (the component's
//! `focus` entity, or the active camera) is more than `threshold` metres from
//! zero on any axis, the ORIGIN moves by whole `cell`s to where the focus is,
//! and every root entity's `Transform` and every world-space particle moves
//! back by the same amount. Nothing moves relative to anything else; every
//! number the renderer, the physics and the scripts see stays small.
//!
//! **The origin is integers** — `origin_x/y/z` cells — so it is exact at any
//! distance, part of the state digest, and the same on every peer: the shift
//! is decided from the simulation's own entities at one fixed point of the
//! tick, so every machine re-centres on the same tick by the same cells.
//! A coordinate is re-expressed in `f64` and rounded once
//! (`shifted`), and a whole number of metres stays exact across a shift and
//! back when `cell` is a power of two.
//!
//! This file is the core half (ECS only, no physics, no GPU): the arithmetic,
//! `recentre` over a `World`, and `jitterProbe`, the measurement the gate holds
//! it to. The Session calls `recentre` from its tick and shifts the physics
//! bodies (`ops/procgen_ops.zig` → `recentreOrigin`).
const std = @import("std");
const zm = @import("zmath");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const camera_component = @import("../components/camera.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const particle_pool = @import("../particles/pool.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Transform = components.Transform;
const FloatingOrigin = components.FloatingOrigin;

/// Whole cells along each axis.
pub const Cells = [3]i32;

/// Where an origin is: whole cells of `cell` metres along each axis.
pub const Place = struct { cells: Cells = .{ 0, 0, 0 }, cell: f32 = 512 };

/// What `stateOf` answers: the scene's floating origin, read.
pub const State = struct {
    entity: Entity,
    enabled: bool,
    threshold: f32,
    cell: f32,
    origin: Cells,
    shifts: u32,
};

/// Where `world`'s numbers are counted from, or null when it has no floating origin.
pub fn placeOf(world: *const World) ?Place {
    const state = stateOf(world) orelse return null;
    return .{ .cells = state.origin, .cell = state.cell };
}

/// The entity carrying the scene's `FloatingOrigin` (the lowest id), or null.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(FloatingOrigin)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// The scene's floating origin, or null when it has none.
pub fn stateOf(world: *const World) ?State {
    const entity = owner(world) orelse return null;
    const component = world.getComponent(entity, FloatingOrigin) orelse return null;
    return .{
        .entity = entity,
        .enabled = component.enabled,
        .threshold = sanitisedThreshold(component.threshold),
        .cell = sanitisedCell(component.cell),
        .origin = .{ component.origin_x, component.origin_y, component.origin_z },
        .shifts = component.shifts,
    };
}

fn sanitisedThreshold(value: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, 16, 1_000_000) else 1024;
}

pub fn sanitisedCell(value: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, 1, 1_000_000) else 512;
}

/// The whole cells the origin moves by so `focus` is back near zero, or null
/// while it is within `threshold` of zero on every axis. Every axis snaps,
/// so the focus lands within half a cell of zero.
pub fn shiftFor(focus: [3]f32, cell: f32, threshold: f32) ?Cells {
    var outside = false;
    for (focus) |value| {
        if (!std.math.isFinite(value)) return null;
        if (@abs(value) > threshold) outside = true;
    }
    if (!outside) return null;
    var cells: Cells = undefined;
    for (focus, 0..) |value, axis| {
        const count = @round(@as(f64, value) / @as(f64, cell));
        cells[axis] = @intFromFloat(std.math.clamp(count, -1.0e9, 1.0e9));
    }
    if (cells[0] == 0 and cells[1] == 0 and cells[2] == 0) return null;
    return cells;
}

/// `value` re-expressed after the origin moved `cells` of `cell` metres
/// along its axis: computed in `f64`, rounded to `f32` once.
pub fn shifted(value: f32, cells: i32, cell: f32) f32 {
    const moved = @as(f64, value) - @as(f64, @floatFromInt(cells)) * @as(f64, cell);
    return @floatCast(moved);
}

/// A position relative to the origin as a world position, in `f64`.
pub fn worldOf(origin: Cells, cell: f32, relative: [3]f32) [3]f64 {
    var out: [3]f64 = undefined;
    for (0..3) |axis| out[axis] = @as(f64, @floatFromInt(origin[axis])) * @as(f64, cell) + @as(f64, relative[axis]);
    return out;
}

/// How far the world has gone from the numbers its scene was written in.
pub const Drift = struct {
    cells: Cells = .{ 0, 0, 0 },
    cell: f32 = 1,

    /// Where a place somebody wrote down is now.
    pub fn now(self: Drift, written_down: [3]f32) [3]f32 {
        var place = written_down;
        for (&place, self.cells) |*value, cells| value.* = shifted(value.*, cells, self.cell);
        return place;
    }

    /// What somebody would write down for a place of the world as it is now.
    pub fn written(self: Drift, place: [3]f32) [3]f32 {
        var numbers = place;
        for (&numbers, self.cells) |*value, cells| value.* = shifted(value.*, -%cells, self.cell);
        return numbers;
    }
};

/// **What a place in a file is off by**: a film's camera, its keys and its actors
/// are written in the scene's own numbers, and the origin may have moved since the
/// scene was read. Nothing in a scene without a floating origin. A world that was
/// read back after it had moved (a snapshot's) does not say where it began: it is
/// taken for one that began at zero, as a scene does unless its author moved the
/// origin by hand.
pub fn driftOf(world: *const World) Drift {
    const entity = owner(world) orelse return .{};
    const component = world.getComponent(entity, FloatingOrigin) orelse return .{};
    const origin = originOf(component);
    const home = component.home orelse homeOf(component);
    return .{
        .cells = .{ origin[0] -% home[0], origin[1] -% home[1], origin[2] -% home[2] },
        .cell = sanitisedCell(component.cell),
    };
}

fn originOf(component: *const FloatingOrigin) Cells {
    return .{ component.origin_x, component.origin_y, component.origin_z };
}

/// Where the origin was before it ever moved, as far as the component tells.
fn homeOf(component: *const FloatingOrigin) Cells {
    return if (component.shifts == 0) originOf(component) else .{ 0, 0, 0 };
}

/// The world point the scene keeps centred on: the component's `focus`
/// entity, or the active camera; null when there is neither.
pub fn focusOf(world: *const World, component: *const FloatingOrigin) ?[3]f32 {
    const entity = if (component.focus != world_mod.null_entity and world.isAlive(component.focus))
        component.focus
    else
        camera_component.activeEntity(world) orelse return null;
    const matrix = hierarchy.worldMatrix(world, entity);
    return .{ matrix[3][0], matrix[3][1], matrix[3][2] };
}

/// **Re-centre `world` if its focus strayed past the threshold**: every root
/// entity's `Transform` and every world-space particle shift back by the
/// cells the origin moves, and the component counts the shift. Answers the
/// cells moved, or null when nothing moved (no component, disabled, no
/// focus, or within the threshold).
pub fn recentre(world: *World) ?Cells {
    const entity = owner(world) orelse return null;
    const component = world.getComponent(entity, FloatingOrigin) orelse return null;
    if (!component.enabled) return null;
    const cell = sanitisedCell(component.cell);
    const threshold = sanitisedThreshold(component.threshold);
    const focus = focusOf(world, component) orelse return null;
    const cells = shiftFor(focus, cell, threshold) orelse return null;
    applyShift(world, cells, cell);
    const live = world.getComponentMut(entity, FloatingOrigin) orelse return cells;
    if (live.home == null) live.home = homeOf(live);
    live.origin_x +%= cells[0];
    live.origin_y +%= cells[1];
    live.origin_z +%= cells[2];
    live.shifts +%= 1;
    return cells;
}

/// **Put the world's origin at `place`**, everything shifting with it as in `recentre`: what a save
/// counts its positions from. Answers the cells moved, or null when nothing moved: it is there
/// already, there is no component, or the origin has moved in cells of another size.
pub fn moveTo(world: *World, place: Place) ?Cells {
    const state = stateOf(world) orelse return null;
    const cells = between(.{ .cells = state.origin, .cell = state.cell }, place) orelse return null;
    if (std.mem.eql(i32, &cells, &.{ 0, 0, 0 })) return null;
    applyShift(world, cells, place.cell);
    const live = world.getComponentMut(state.entity, FloatingOrigin) orelse return cells;
    live.origin_x, live.origin_y, live.origin_z = place.cells;
    live.cell = place.cell;
    live.shifts +%= 1;
    return cells;
}

/// **Count a scene that has just been read from `now`**, where the running world is by then,
/// and no longer from `start`, where the scene files are: it stands as if it had been there from
/// the start. A `FloatingOrigin` of its own says so too, for when the world's is gone. Nothing
/// when `start` is in cells of another size.
pub fn bringTo(scene: *World, start: Place, now: Place) void {
    const cells = between(start, now) orelse return;
    applyShift(scene, cells, now.cell);
    for (scene.entitiesWith(FloatingOrigin)) |entity| {
        const own = scene.getComponentMut(entity, FloatingOrigin) orelse continue;
        own.origin_x, own.origin_y, own.origin_z = now.cells;
        own.cell = now.cell;
    }
}

/// The cells from one place to another, or null when they are of two sizes (zero has any).
pub fn between(start: Place, end: Place) ?Cells {
    if (start.cell != end.cell and !std.mem.eql(i32, &start.cells, &.{ 0, 0, 0 })) return null;
    var cells: Cells = undefined;
    for (&cells, end.cells, start.cells) |*moved, to, from| moved.* = to -% from;
    return cells;
}

/// Move every root `Transform`, every place an agent was sent to, every
/// world-space particle and the pictures a conversation's camera glides on from
/// back by `cells`. Children follow their parents, so only roots move.
pub fn applyShift(world: *World, cells: Cells, cell: f32) void {
    for (world.entitiesWith(Transform)) |entity| {
        if (world.getParent(entity) != null) continue;
        const transform = world.getComponentMut(entity, Transform) orelse continue;
        var position: [4]f32 = transform.position;
        for (0..3) |axis| position[axis] = shifted(position[axis], cells[axis], cell);
        transform.position = position;
    }
    // Where an agent was sent is a place in the world too (docs/NAVIGATION.md).
    for (world.entitiesWith(components.NavAgent)) |entity| {
        const agent = world.getComponentMut(entity, components.NavAgent) orelse continue;
        for (agent.points[0..agent.path().len]) |*point| {
            for (0..3) |axis| {
                var position: [4]f32 = point.position;
                position[axis] = shifted(position[axis], cells[axis], cell);
                point.position = position;
            }
        }
    }
    // A character that lies says where in the world (docs/PHYSICS.md -> "A
    // character that falls").
    for (world.entitiesWith(components.Ragdoll)) |entity| {
        const ragdoll = world.getComponentMut(entity, components.Ragdoll) orelse continue;
        if (ragdoll.state == .animated) continue;
        var position: [4]f32 = ragdoll.position;
        for (0..3) |axis| position[axis] = shifted(position[axis], cells[axis], cell);
        ragdoll.position = position;
    }
    for (world.entitiesWith(components.ParticleEmitter)) |entity| {
        const emitter = world.getComponent(entity, components.ParticleEmitter) orelse continue;
        if (emitter.local_space) continue;
        const pool = world.getComponentMut(entity, particle_pool.Pool) orelse continue;
        for (&pool.slots) |*particle| {
            if (!particle.isAlive()) continue;
            var position: [4]f32 = particle.position;
            for (0..3) |axis| position[axis] = shifted(position[axis], cells[axis], cell);
            particle.position = position;
        }
    }
    for (world.entitiesWith(components.Talk)) |entity| {
        const spoken = world.getComponent(entity, components.Talk) orelse continue;
        if (spoken.filmed < 0) continue;
        const talk = world.getComponentMut(entity, components.Talk) orelse continue;
        for ([_]*[3]f32{ &talk.picture.position, &talk.own.position, &talk.from.position }) |place| {
            for (place, cells) |*value, count| value.* = shifted(value.*, count, cell);
        }
    }
}

// ─── The measurement ──────────────────────────────────────────────────────

pub const ProbeOptions = struct {
    /// How far from the origin the planet and the camera are, metres.
    distance: f64 = 6_000_000,
    /// Camera steps taken, each `step` metres along X.
    steps: u32 = 200,
    step: f64 = 0.001,
};

pub const ProbeResult = struct {
    /// The largest difference, metres, between where the renderer's `f32`
    /// arithmetic puts a planet vertex in view space and where it is.
    worst_error: f64,
    /// The same walk with no floating origin.
    worst_error_without: f64,
    /// A trip of three kilometres out and back: the origin returned to its
    /// cells, the planet's `Transform` bit for bit, the camera within 0.5 mm.
    round_trip_exact: bool,
};

/// **The gate's jitter measurement**: a planet `distance` metres from the
/// origin, a vertex on its surface, and the camera beside it walking
/// `steps` × `step` along X — each step one tick's `recentre` and one frame's
/// view-space vertex, computed with the renderer's own `f32` path (the
/// entity's world matrix, `lookAtRh`) and compared with the exact answer in
/// `f64`. Run once with a `FloatingOrigin` and once without.
pub fn jitterProbe(allocator: std.mem.Allocator, options: ProbeOptions) !ProbeResult {
    const with = try walk(allocator, options, true);
    const without = try walk(allocator, options, false);
    return .{ .worst_error = with.worst, .worst_error_without = without.worst, .round_trip_exact = with.round_trip };
}

const Walk = struct { worst: f64, round_trip: bool };

fn walk(allocator: std.mem.Allocator, options: ProbeOptions, floating: bool) !Walk {
    var world = World.init(allocator);
    defer world.deinit();
    const distance: f32 = @floatCast(options.distance);
    const planet_entity = try world.createEntity();
    try world.setComponent(planet_entity, Transform, .{ .position = math.vec3(distance, 0, 0) });
    const camera_entity = try world.createEntity();
    const camera_start = [3]f64{ options.distance, 250, 20 };
    try world.setComponent(camera_entity, Transform, .{ .position = math.vec3(@floatCast(camera_start[0]), @floatCast(camera_start[1]), @floatCast(camera_start[2])) });
    try world.setComponent(camera_entity, components.CameraComponent, .{});
    if (floating) {
        const holder = try world.createEntity();
        try world.setComponent(holder, FloatingOrigin, .{});
    }
    // A vertex a chunk of the planet's surface holds, in its local space.
    const vertex = [3]f32{ 3.25, 240.125, -1.5 };
    // The first tick re-centres onto the camera.
    _ = recentre(&world);

    var worst: f64 = 0;
    for (0..options.steps + 1) |index| {
        if (index > 0) {
            const transform = world.getComponentMut(camera_entity, Transform).?;
            transform.position[0] += @floatCast(options.step);
            _ = recentre(&world);
        }
        const camera_true = [3]f64{ camera_start[0] + @as(f64, @floatFromInt(index)) * options.step, camera_start[1], camera_start[2] };
        const computed = viewSpace(&world, planet_entity, camera_entity, vertex);
        const exact = [3]f64{
            options.distance + vertex[0] - camera_true[0],
            @as(f64, vertex[1]) - camera_true[1],
            @as(f64, vertex[2]) - camera_true[2],
        };
        for (0..3) |axis| worst = @max(worst, @abs(@as(f64, computed[axis]) - exact[axis]));
    }

    // Three kilometres out in 100 m strides, and back.
    const before_origin: Cells = if (stateOf(&world)) |state| state.origin else .{ 0, 0, 0 };
    const planet_before: [4]f32 = world.getComponent(planet_entity, Transform).?.position;
    const camera_before: [4]f32 = world.getComponent(camera_entity, Transform).?.position;
    for (0..60) |index| {
        const transform = world.getComponentMut(camera_entity, Transform).?;
        transform.position[0] += if (index < 30) 100 else -100;
        _ = recentre(&world);
    }
    const after_origin: Cells = if (stateOf(&world)) |state| state.origin else .{ 0, 0, 0 };
    const planet_after: [4]f32 = world.getComponent(planet_entity, Transform).?.position;
    const camera_after: [4]f32 = world.getComponent(camera_entity, Transform).?.position;
    var round_trip = std.mem.eql(i32, &before_origin, &after_origin);
    for (0..3) |axis| {
        if (@as(u32, @bitCast(planet_before[axis])) != @as(u32, @bitCast(planet_after[axis]))) round_trip = false;
        if (@abs(camera_before[axis] - camera_after[axis]) > 0.0005) round_trip = false;
    }
    if (floating) {
        const shifts = if (stateOf(&world)) |state| state.shifts else 0;
        // The trip must actually have crossed the threshold.
        if (shifts < 3) round_trip = false;
    }
    return .{ .worst = worst, .round_trip = round_trip };
}

/// Where the renderer puts `vertex` (the entity's local space) in the
/// camera's view space: world matrix, then `lookAtRh` — `f32` throughout.
fn viewSpace(world: *const World, entity: Entity, camera_entity: Entity, vertex: [3]f32) [3]f32 {
    const model = hierarchy.worldMatrix(world, entity);
    const placed = zm.mul(math.vec4(vertex[0], vertex[1], vertex[2], 1), model);
    const camera_matrix = hierarchy.worldMatrix(world, camera_entity);
    const eye = math.vec4(camera_matrix[3][0], camera_matrix[3][1], camera_matrix[3][2], 1);
    const view = math.lookAtRh(eye, eye + math.vec4(0, 0, -1, 0), math.vec4(0, 1, 0, 0));
    const seen = zm.mul(placed, view);
    // lookAtRh looking down -Z with +Y up: view X is world X, view Y is world
    // Y, view Z is world Z — the exact answer's axes.
    return .{ seen[0], seen[1], seen[2] };
}

test {
    _ = @import("floating_origin_tests.zig");
}
