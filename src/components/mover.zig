//! **Mover** — the one component that makes a thing move without a script.
//!
//! Four modes, one component, because "the platform goes up and down", "the
//! guard walks between these points", "the coin spins" and "the turret watches
//! you" are the same idea with different numbers:
//!
//! | mode | what it does | the fields it reads |
//! | --- | --- | --- |
//! | `waypoints` | walks the `points` table at `speed`, waiting `wait` at each | `speed`, `wait`, `loop`, `points` |
//! | `oscillate` | slides back and forth along `axis` | `axis`, `amplitude`, `period` |
//! | `rotate` | turns about `axis` (this is what `Spinner` was) | `axis`, `degrees_per_second` |
//! | `look_at` | turns to face `target` at `turn_speed` | `target`, `turn_speed` |
//!
//! It emits two events: `arrived` when it reaches a waypoint (`number` is which
//! one) and `loop` when a path starts over, turns round or finishes — so a
//! reaction row can open a door at the top of a lift with no Lua at all.
//!
//! **`Spinner` folds in here.** A `Mover` in `rotate` mode is exactly a
//! `Spinner`, and an entity that carries both runs only the `Mover` (the
//! `Spinner` is skipped, not doubled). `Spinner` still loads so a scene written
//! before this release keeps working, `zigame check` names each one and asks for
//! the swap, and the templates already use `Mover`.
//!
//! Positions are **world-space metres in the entity's own local `Transform`**,
//! the same numbers the gizmo shows; the runtime state (which waypoint, how far
//! through the wait, the oscillator's origin) is never serialised, so a mover
//! starts its path from the top when the scene loads.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");
const nav_agent = @import("nav_agent.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// How many points one path may have. Past this it is a spline, not a table.
pub const max_points: usize = 8;

/// What the mover does.
pub const Mode = enum(u8) {
    /// Walk the `points` table.
    waypoints = 0,
    /// Slide back and forth along `axis`.
    oscillate = 1,
    /// Turn about `axis` (the old `Spinner`).
    rotate = 2,
    /// Turn to face `target`.
    look_at = 3,
};

/// What happens at the end of a path.
pub const Loop = enum(u8) {
    /// Jump back to the first point and go again.
    loop = 0,
    /// Turn round and walk it backwards.
    ping_pong = 1,
    /// Stop at the last point.
    once = 2,
};

/// One point of a path, in world metres.
pub const Point = struct {
    position: math.Vec = .{ 0, 0, 0, 0 },
};

const point_fields = [_]FieldDescriptor{
    .{ .name = "position", .display_name = "Position", .field_type = .vec3, .speed = 0.05, .tooltip = "Where this point of the path is, in world metres." },
};

pub const Mover = struct {
    /// Which of the four behaviours this is.
    mode: Mode = .waypoints,
    /// Off leaves the entity exactly where it is.
    enabled: bool = true,
    /// `waypoints`: metres per second along the path.
    speed: f32 = 2,
    /// `waypoints`: seconds to stand still at each point before moving on.
    wait: f32 = 0,
    /// `waypoints`: what happens at the end of the path.
    loop: Loop = .loop,
    /// `oscillate` and `rotate`: the direction to slide along, or the axis to
    /// turn about. Need not be normalised.
    axis: math.Vec = math.vec3_up,
    /// `oscillate`: how far from the starting point it goes, in metres.
    amplitude: f32 = 1,
    /// `oscillate`: seconds for one full there-and-back.
    period: f32 = 2,
    /// `rotate`: degrees per second (negative turns the other way).
    degrees_per_second: f32 = 90,
    /// `look_at`: the entity to face.
    target: Entity = sparse_set.null_entity,
    /// `look_at`: degrees per second it may turn; 0 snaps instantly.
    turn_speed: f32 = 180,
    /// `waypoints`: the path.
    points: [max_points]Point = @splat(.{}),
    point_count: u8 = 0,
    /// What happens on `arrived` and `loop`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): which point it is walking towards.
    index: u8 = 0,
    /// Runtime only: walking the path backwards (`ping_pong`).
    reverse: bool = false,
    /// Runtime only: seconds left of the wait at the current point.
    waiting: f32 = 0,
    /// Runtime only: seconds into the oscillation.
    phase: f32 = 0,
    /// Runtime only: where the oscillator started.
    origin: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `origin` has been captured yet.
    origin_set: bool = false,
    /// Runtime only: a `once` path that has finished.
    finished: bool = false,

    /// The path's points, as authored.
    pub fn path(self: *const Mover) []const Point {
        return self.points[0..@min(self.point_count, max_points)];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "waypoints walks a path, oscillate slides back and forth, rotate turns, look_at faces a target." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off leaves the entity exactly where it is." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.1, .tooltip = "Waypoints: metres per second along the path." },
    .{ .name = "wait", .display_name = "Wait", .field_type = .float, .min = 0.0, .max = 600.0, .speed = 0.1, .tooltip = "Waypoints: seconds to stand still at each point." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .enum_field, .tooltip = "At the end of the path: loop back to the start, ping_pong back along it, or stop (once)." },
    .{ .name = "axis", .display_name = "Axis", .field_type = .vec3, .speed = 0.05, .tooltip = "Oscillate: the direction to slide along. Rotate: the axis to turn about." },
    .{ .name = "amplitude", .display_name = "Amplitude", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .tooltip = "Oscillate: how far from the starting point it goes, in metres." },
    .{ .name = "period", .display_name = "Period", .field_type = .float, .min = 0.01, .max = 3600.0, .speed = 0.1, .tooltip = "Oscillate: seconds for one full there-and-back." },
    .{ .name = "degrees_per_second", .display_name = "Turn Speed", .field_type = .float, .min = -3600.0, .max = 3600.0, .speed = 1.0, .tooltip = "Rotate: degrees per second (negative turns the other way)." },
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "Look at: the entity to face." },
    .{ .name = "turn_speed", .display_name = "Face Speed", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 1.0, .tooltip = "Look at: degrees per second it may turn; 0 snaps instantly." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "points",
        .display_name = "Points",
        .row_name = "Point",
        .count_field = "point_count",
        .fields = &point_fields,
        .tooltip = "The path, in order: up to 8 points in world metres.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(Mover, .{
    .name = "Mover",
    .category = "Behaviour",
    .description = "Moves the entity with no script: along waypoints, back and forth, turning, or facing a target. With a kinematic RigidBody and a Collider it is a moving platform a CharacterBody rides.",
    .also = "platform elevator patrol path",
}, &fields, &rows);

/// Axes shorter than this have no direction and are ignored.
const min_axis_length: f32 = 1e-6;
/// Closer than this to a waypoint counts as arrived (a millimetre).
const arrive_epsilon: f32 = 1e-3;

/// One frame of every enabled `Mover`.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    tickModes(ctx, dt, .all);
}

/// **The movers that MOVE things** — `waypoints`, `oscillate`, `rotate` — for
/// one frame. The host runs these before physics (`behaviours.beforePhysics`):
/// a lift's Transform and its body are then the same frame's, so what stands
/// on it is drawn standing on it rather than a step behind (docs/PHYSICS.md ->
/// "Moving platforms").
pub fn tickMotion(ctx: *reactions.Context, dt: f32) void {
    tickModes(ctx, dt, .motion);
}

/// **The movers that FACE things** (`look_at`) for one frame. They stay in
/// the behaviour phase, after physics, so a turret faces where its target is
/// this frame, not where it was.
pub fn tickFacing(ctx: *reactions.Context, dt: f32) void {
    tickModes(ctx, dt, .facing);
}

const Which = enum { all, motion, facing };

fn tickModes(ctx: *reactions.Context, dt: f32, which: Which) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Mover)) |entity| {
        const mover = ctx.world.getComponentMut(entity, Mover) orelse continue;
        if (!mover.enabled) continue;
        // Another machine says where it is.
        if (ctx.showsOnly(entity, "Transform")) continue;
        const facing = mover.mode == .look_at;
        switch (which) {
            .all => {},
            .motion => if (facing) continue,
            .facing => if (!facing) continue,
        }
        // Copy the settings, then write through a fresh pointer: emitting is
        // allocation-free but the transform lookup below borrows the world too.
        switch (mover.mode) {
            // An agent walks the points itself, round what is in the way.
            .waypoints => if (!nav_agent.isWalking(ctx.world, entity)) tickWaypoints(ctx, entity, dt),
            .oscillate => tickOscillate(ctx, entity, dt),
            .rotate => tickRotate(ctx, entity, dt),
            .look_at => tickLookAt(ctx, entity, dt),
        }
    }
}

fn tickWaypoints(ctx: *reactions.Context, entity: Entity, dt: f32) void {
    const mover = ctx.world.getComponentMut(entity, Mover) orelse return;
    const points = mover.path();
    if (points.len == 0 or mover.finished or mover.speed <= 0) return;
    if (mover.waiting > 0) {
        mover.waiting = @max(0, mover.waiting - dt);
        return;
    }
    const index = @min(mover.index, points.len - 1);
    mover.index = @intCast(index);
    const goal = points[index].position;

    const transform = ctx.world.getComponentMut(entity, Transform) orelse return;
    const delta = goal - transform.position;
    const distance = math.length3(delta)[0];
    const budget = mover.speed * dt;
    if (distance > budget + arrive_epsilon) {
        transform.position += math.normalize3(delta) * math.splat(budget);
        return;
    }
    // Arrived: land exactly on the point so a path never drifts, then say so
    // and pick the next one.
    transform.position = .{ goal[0], goal[1], goal[2], transform.position[3] };
    const moved = ctx.world.getComponentMut(entity, Mover) orelse return;
    moved.waiting = moved.wait;
    ctx.bus.emitAbout(.arrived, entity, event_bus.null_entity, @floatFromInt(index));
    if (advance(moved, points.len)) ctx.bus.emitAbout(.loop, entity, event_bus.null_entity, 0);
}

/// Where on its path something is: the point it goes to, and which way along.
pub const Stop = struct {
    index: u8 = 0,
    reverse: bool = false,
    /// A `once` path that is over.
    finished: bool = false,
};

/// Go on from the point just reached. `turned` says the path turned round,
/// wrapped or finished — the `loop` event.
pub fn after(loop: Loop, count: usize, stop: Stop) struct { stop: Stop, turned: bool } {
    var next = stop;
    if (count <= 1) {
        next.finished = loop == .once;
        return .{ .stop = next, .turned = true };
    }
    const last = stop.index + 1 >= count;
    switch (loop) {
        .loop => next.index = if (last) 0 else stop.index + 1,
        .ping_pong => {
            if (stop.reverse) {
                next.reverse = stop.index != 0;
                next.index = if (stop.index == 0) 1 else stop.index - 1;
                return .{ .stop = next, .turned = stop.index == 0 };
            }
            next.reverse = last;
            next.index = if (last) @intCast(count - 2) else stop.index + 1;
        },
        .once => if (last) {
            next.finished = true;
        } else {
            next.index += 1;
        },
    }
    return .{ .stop = next, .turned = last };
}

fn advance(mover: *Mover, count: usize) bool {
    const next = after(mover.loop, count, .{ .index = mover.index, .reverse = mover.reverse, .finished = mover.finished });
    mover.index = next.stop.index;
    mover.reverse = next.stop.reverse;
    mover.finished = next.stop.finished;
    return next.turned;
}

fn tickOscillate(ctx: *reactions.Context, entity: Entity, dt: f32) void {
    const mover = ctx.world.getComponentMut(entity, Mover) orelse return;
    if (mover.period <= 0 or math.length3(mover.axis)[0] < min_axis_length) return;
    const direction = math.normalize3(mover.axis);
    const amplitude = mover.amplitude;
    const period = mover.period;

    if (!mover.origin_set) {
        const start = ctx.world.getComponent(entity, Transform) orelse return;
        mover.origin = start.position;
        mover.origin_set = true;
    }
    const before = mover.phase;
    mover.phase += dt;
    const wrapped = mover.phase >= period;
    if (wrapped) mover.phase -= period * @floor(mover.phase / period);
    const origin = mover.origin;
    const offset = @sin(std.math.tau * mover.phase / period) * amplitude;

    const transform = ctx.world.getComponentMut(entity, Transform) orelse return;
    const moved = origin + direction * math.splat(offset);
    transform.position = .{ moved[0], moved[1], moved[2], transform.position[3] };
    if (wrapped and before > 0) ctx.bus.emitAbout(.loop, entity, event_bus.null_entity, 0);
}

fn tickRotate(ctx: *reactions.Context, entity: Entity, dt: f32) void {
    const mover = ctx.world.getComponent(entity, Mover) orelse return;
    if (mover.degrees_per_second == 0) return;
    if (math.length3(mover.axis)[0] < min_axis_length) return;
    const delta = math.quatFromAxisAngle(mover.axis, math.toRadians(mover.degrees_per_second * dt));
    const transform = ctx.world.getComponentMut(entity, Transform) orelse return;
    // zmath's qmul(a, b) applies `a` first: turn about the local axis, then by
    // the existing orientation. Renormalise so drift never accumulates.
    transform.rotation = normalizeQuat(math.qmul(delta, transform.rotation));
}

fn tickLookAt(ctx: *reactions.Context, entity: Entity, dt: f32) void {
    const mover = ctx.world.getComponent(entity, Mover) orelse return;
    const target = mover.target;
    const turn_speed = mover.turn_speed;
    if (target == sparse_set.null_entity or !ctx.world.isAlive(target)) return;
    const goal = (ctx.world.getComponent(target, Transform) orelse return).position;
    const transform = ctx.world.getComponentMut(entity, Transform) orelse return;
    const delta = goal - transform.position;
    // Flat: a sentry turns, it does not tip over.
    if (@abs(delta[0]) < arrive_epsilon and @abs(delta[2]) < arrive_epsilon) return;
    const wanted = yawTowards(delta[0], delta[2]);
    const current = yawOf(transform.*);
    var step = shortestAngle(wanted - current);
    if (turn_speed > 0) {
        const budget = math.toRadians(turn_speed * dt);
        step = std.math.clamp(step, -budget, budget);
    }
    transform.rotation = math.quatFromAxisAngle(math.vec3_up, current + step);
}

/// The yaw whose `Transform.forward()` (local −Z) points along `(dx, dz)`.
fn yawTowards(dx: f32, dz: f32) f32 {
    return std.math.atan2(-dx, -dz);
}

/// The yaw a transform is at now, read back from where it is facing.
fn yawOf(transform: Transform) f32 {
    const facing = transform.forward();
    return yawTowards(facing[0], facing[2]);
}

/// `angle` wrapped into −π … π, so a turn always takes the short way round.
fn shortestAngle(angle: f32) f32 {
    var wrapped = @mod(angle + std.math.pi, std.math.tau);
    if (wrapped < 0) wrapped += std.math.tau;
    return wrapped - std.math.pi;
}

fn normalizeQuat(quat: math.Quat) math.Quat {
    const length_sq = quat[0] * quat[0] + quat[1] * quat[1] + quat[2] * quat[2] + quat[3] * quat[3];
    if (length_sq <= 0) return math.qidentity;
    return quat / math.splat(@sqrt(length_sq));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("mover_tests.zig");
}
