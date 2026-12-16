//! **Lag compensation** (docs/NETWORKING.md → "Lag compensation"): "did this
//! hit, as the attacker saw it?"
//!
//! A state-sync client draws the other players in the past — its render
//! clock runs `interpolation_ms` behind the newest snapshot, which is itself
//! a trip old, while its own player is predicted ahead by the other trip. So
//! when its person fires at a moving player, the host — running that frame a
//! trip later — has the target somewhere else. The host therefore keeps a
//! short **history of every player collider's pose**, one entry a tick, and a
//! query asked **as seen by** a slot tests the other players where that
//! slot's person saw them: the host's tick minus the **view lag** the client
//! sent with that very frame (`state_sync.InputMessage`: how far behind its
//! own tick it drew the others, in quarter ticks), held to the host's
//! `rewind_max_ms`.
//!
//! **Nothing moves.** The rewind is not done to the physics world: the
//! recorded poses are tested by plain geometry (a ray or a sphere against a
//! box, a sphere or a capsule), and what is not a player is asked of the
//! physics world in the present. There is nothing to restore, so a query
//! changes nothing in the step — and the answer is a function of the world's
//! past states and the frame's view lags, both recorded: the host's replay
//! (`sim_harness`) re-runs the same frames with the same lags and gets the
//! same hits.
//!
//! **The client never decides a hit.** A client's history is `view_only`: a
//! query as seen by anyone answers nothing there — the hit is the host's, and
//! what it does (a `Health`, a variable) arrives in the snapshots. Offline,
//! or with no lag, the query tests the players where they are now.
//!
//! A player collider is a `Collider` (box, sphere, capsule) or a
//! `CharacterBody` capsule on an entity in a `PlayerSlot`'s tree; a mesh,
//! convex or plane collider is not tested as a player.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = sparse_set.Entity;

/// Ticks of poses kept.
pub const ring_len: usize = 72;
/// The furthest a rewind can go back, ticks: a view lag is one byte of
/// quarter ticks (63.75 ticks, about a second), all of it inside the ring.
pub const max_rewind_ticks: f64 = 255.0 / lag_steps_per_tick;
comptime {
    std.debug.assert(max_rewind_ticks + 2 < @as(f64, @floatFromInt(ring_len)));
}
/// Slots a view lag is kept for.
pub const max_slots: usize = 32;
/// The view lag's unit: quarter ticks.
pub const lag_steps_per_tick: f64 = 4;

/// A player collider's shape, in its own frame.
pub const Shape = union(enum) {
    /// Half-extents.
    box: [3]f32,
    sphere: f32,
    /// Along its local Y: the radius and half the straight part's length.
    capsule: struct { radius: f32, half: f32 },
};

/// One player collider at one tick, in world space.
pub const Pose = struct {
    entity: Entity,
    slot: u8,
    /// The shape's centre (the entity's position plus the collider's offset).
    centre: [3]f32,
    /// x, y, z, w.
    rotation: [4]f32,
    shape: Shape,
    trigger: bool,
    /// A `CharacterBody` capsule (a query with `include_characters = false`
    /// passes through it).
    character: bool = false,
};

/// What a query against the players found.
pub const Hit = struct {
    entity: Entity,
    distance: f32,
    point: [3]f32,
    normal: [3]f32,
};

const Tick = struct {
    tick: u64 = 0,
    set: bool = false,
    poses: std.ArrayList(Pose) = .empty,
};

/// **The host's pose history** and this step's view lags. The host attaches
/// it to the script runtime only around its own step
/// (`ScriptRuntime.lag_comp`), so the pointer never outlives the step.
pub const History = struct {
    allocator: Allocator,
    ticks: [ring_len]Tick = @splat(.{}),
    /// The tick the world is at now: the newest recorded.
    newest: ?u64 = null,
    /// This step's view lag of each slot (index slot − 1), quarter ticks,
    /// already held to the cap.
    lags: [max_slots]u8 = @splat(0),
    /// A client's: every query as seen by a slot answers nothing.
    view_only: bool = false,
    /// Queries that looked into the past.
    rewinds: u64 = 0,

    pub fn init(allocator: Allocator) History {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *History) void {
        for (&self.ticks) |*tick| tick.poses.deinit(self.allocator);
    }

    /// Write down every player collider's pose as the world is now, as tick
    /// `tick` (the host: the state its snapshots call `tick`).
    pub fn record(self: *History, world: *const World, tick: u64) error{OutOfMemory}!void {
        const slot = &self.ticks[@intCast(tick % ring_len)];
        slot.set = false;
        slot.poses.clearRetainingCapacity();
        try collect(self.allocator, world, &slot.poses);
        slot.tick = tick;
        slot.set = true;
        self.newest = tick;
    }

    /// This step's view lags, one a slot from 1 (quarter ticks).
    pub fn setLags(self: *History, lags: []const u8) void {
        self.lags = @splat(0);
        const count = @min(lags.len, max_slots);
        @memcpy(self.lags[0..count], lags[0..count]);
    }

    fn lagOf(self: *const History, slot: u8) u8 {
        if (slot == 0 or slot > max_slots) return 0;
        return self.lags[slot - 1];
    }

    fn at(self: *const History, tick: u64) ?*const Tick {
        const slot = &self.ticks[@intCast(tick % ring_len)];
        if (!slot.set or slot.tick != tick) return null;
        return slot;
    }

    /// The tick (fractional) `slot`'s person saw the others at, or null for
    /// the present.
    pub fn viewTick(self: *const History, slot: u8) ?f64 {
        const lag = self.lagOf(slot);
        const newest = self.newest orelse return null;
        if (lag == 0) return null;
        const back = @as(f64, @floatFromInt(lag)) / lag_steps_per_tick;
        return @max(@as(f64, @floatFromInt(newest)) - back, 0);
    }
};

/// The slot `entity` plays in: its own `PlayerSlot`'s or its nearest
/// ancestor's, 0 for none (`state_sync.ownerSlot`).
pub fn slotOf(world: *const World, entity: Entity) u8 {
    var current: ?Entity = entity;
    var depth: usize = 0;
    while (current) |here| : (depth += 1) {
        if (depth > 64) return 0;
        if (world.getComponent(here, components.PlayerSlot)) |slot| return slot.slot;
        current = world.getParent(here);
    }
    return 0;
}

/// Every player collider's pose as the world is now, in entity order.
pub fn collect(allocator: Allocator, world: *const World, out: *std.ArrayList(Pose)) error{OutOfMemory}!void {
    for (world.entitiesWith(components.Collider)) |entity| {
        const collider = world.getComponent(entity, components.Collider).?;
        if (!collider.enabled) continue;
        const slot = slotOf(world, entity);
        if (slot == 0) continue;
        const transform = world_matrices.transformOf(world, entity);
        const scale: [3]f32 = if (collider.scaled) .{ @abs(transform.scale[0]), @abs(transform.scale[1]), @abs(transform.scale[2]) } else .{ 1, 1, 1 };
        const shape: Shape = switch (collider.shape) {
            .box => .{ .box = .{ collider.size[0] * scale[0], collider.size[1] * scale[1], collider.size[2] * scale[2] } },
            .sphere => .{ .sphere = collider.radius * @max(scale[0], @max(scale[1], scale[2])) },
            .capsule => .{ .capsule = .{ .radius = collider.radius * @max(scale[0], scale[2]), .half = @max(collider.height * scale[1] / 2 - collider.radius * @max(scale[0], scale[2]), 0) } },
            else => continue,
        };
        const rotation: [4]f32 = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] };
        const offset = rotate(rotation, .{ collider.offset[0] * scale[0], collider.offset[1] * scale[1], collider.offset[2] * scale[2] });
        const trigger = if (world.getComponent(entity, components.RigidBody)) |body| body.is_trigger else false;
        try out.append(allocator, .{
            .entity = entity,
            .slot = slot,
            .centre = .{ transform.position[0] + offset[0], transform.position[1] + offset[1], transform.position[2] + offset[2] },
            .rotation = rotation,
            .shape = shape,
            .trigger = trigger,
        });
    }
    for (world.entitiesWith(components.CharacterBody)) |entity| {
        if (world.getComponent(entity, components.Collider) != null) continue;
        const slot = slotOf(world, entity);
        if (slot == 0) continue;
        const character = world.getComponent(entity, components.CharacterBody).?;
        const position = world_matrices.positionOf(world, entity);
        try out.append(allocator, .{
            .entity = entity,
            .slot = slot,
            // Crouched, the capsule is shorter and lower on the same feet.
            .centre = .{ position[0], position[1] + character.capsuleOffset(), position[2] },
            // A character never tips: its capsule stands on world Y.
            .rotation = .{ 0, 0, 0, 1 },
            .shape = .{ .capsule = .{ .radius = character.radius, .half = @max(character.capsuleHeight() / 2 - character.radius, 0) } },
            .trigger = false,
            .character = true,
        });
    }
    std.mem.sort(Pose, out.items, {}, struct {
        fn before(_: void, a: Pose, b: Pose) bool {
            return a.entity < b.entity;
        }
    }.before);
}

/// **The players as `slot`'s person saw them**: every player collider's pose
/// at its view tick (blended between the two recorded ticks around it), or
/// as they are now when there is no history, no lag, or nothing recorded that
/// far back. Answers whether it looked into the past.
pub fn viewOf(allocator: Allocator, history: ?*History, world: *const World, slot: u8, out: *std.ArrayList(Pose)) error{OutOfMemory}!bool {
    const found = history orelse {
        try collect(allocator, world, out);
        return false;
    };
    const view = found.viewTick(slot) orelse {
        try collect(allocator, world, out);
        return false;
    };
    const floor_tick: u64 = @intFromFloat(@floor(view));
    const older = found.at(floor_tick) orelse {
        try collect(allocator, world, out);
        return false;
    };
    const newer = found.at(floor_tick + 1);
    const blend: f32 = @floatCast(view - @floor(view));
    for (older.poses.items) |pose| {
        var blended = pose;
        if (newer) |next| {
            if (findPose(next.poses.items, pose.entity)) |later| {
                for (&blended.centre, pose.centre, later.centre) |*lane, a, b| lane.* = a + (b - a) * blend;
                blended.rotation = nlerp(pose.rotation, later.rotation, blend);
            }
        }
        try out.append(allocator, blended);
    }
    found.rewinds += 1;
    return true;
}

fn findPose(poses: []const Pose, entity: Entity) ?Pose {
    var low: usize = 0;
    var high: usize = poses.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (poses[middle].entity == entity) return poses[middle];
        if (poses[middle].entity < entity) low = middle + 1 else high = middle;
    }
    return null;
}

/// The nearest of `poses` a ray from `origin` along `direction` (any length)
/// meets within `max_distance`, among those `accept` takes.
pub fn raycast(poses: []const Pose, origin: [3]f32, direction: [3]f32, max_distance: f32, accept: anytype) ?Hit {
    const length = @sqrt(dot(direction, direction));
    if (!(length > 0)) return null;
    const unit = scaled(direction, 1 / length);
    var best: ?Hit = null;
    for (poses) |pose| {
        if (!accept.take(pose)) continue;
        const hit = rayPose(pose, origin, unit) orelse continue;
        if (hit.distance > max_distance) continue;
        if (best == null or hit.distance < best.?.distance) best = hit;
    }
    return best;
}

/// Whether a sphere at `centre` of `radius` touches `pose`'s shape.
pub fn sphereOverlaps(pose: Pose, centre: [3]f32, radius: f32) bool {
    const local = rotateInverse(pose.rotation, sub(centre, pose.centre));
    switch (pose.shape) {
        .sphere => |own| return dot(local, local) <= (own + radius) * (own + radius),
        .box => |half| {
            var closest: [3]f32 = undefined;
            for (&closest, local, half) |*lane, value, extent| lane.* = std.math.clamp(value, -extent, extent);
            const gap = sub(local, closest);
            return dot(gap, gap) <= radius * radius;
        },
        .capsule => |capsule| {
            const on_axis: [3]f32 = .{ 0, std.math.clamp(local[1], -capsule.half, capsule.half), 0 };
            const gap = sub(local, on_axis);
            const reach = capsule.radius + radius;
            return dot(gap, gap) <= reach * reach;
        },
    }
}

fn rayPose(pose: Pose, origin: [3]f32, unit: [3]f32) ?Hit {
    const local_origin = rotateInverse(pose.rotation, sub(origin, pose.centre));
    const local_direction = rotateInverse(pose.rotation, unit);
    const found = switch (pose.shape) {
        .sphere => |radius| raySphere(local_origin, local_direction, .{ 0, 0, 0 }, radius),
        .box => |half| rayBox(local_origin, local_direction, half),
        .capsule => |capsule| rayCapsule(local_origin, local_direction, capsule.radius, capsule.half),
    } orelse return null;
    const point = add(origin, scaled(unit, found.distance));
    return .{ .entity = pose.entity, .distance = found.distance, .point = point, .normal = rotate(pose.rotation, found.normal) };
}

const Local = struct { distance: f32, normal: [3]f32 };

fn raySphere(origin: [3]f32, direction: [3]f32, centre: [3]f32, radius: f32) ?Local {
    const from = sub(origin, centre);
    const b = dot(from, direction);
    const c = dot(from, from) - radius * radius;
    if (c <= 0) return .{ .distance = 0, .normal = scaled(direction, -1) };
    if (b > 0) return null;
    const discriminant = b * b - c;
    if (discriminant < 0) return null;
    const t = -b - @sqrt(discriminant);
    const normal = sub(add(origin, scaled(direction, t)), centre);
    return .{ .distance = t, .normal = scaled(normal, 1 / radius) };
}

fn rayBox(origin: [3]f32, direction: [3]f32, half: [3]f32) ?Local {
    var enter: f32 = -std.math.inf(f32);
    var exit: f32 = std.math.inf(f32);
    var axis_in: usize = 0;
    var sign_in: f32 = -1;
    for (0..3) |axis| {
        if (@abs(direction[axis]) < 1e-9) {
            if (origin[axis] < -half[axis] or origin[axis] > half[axis]) return null;
            continue;
        }
        const inverse = 1 / direction[axis];
        var near = (-half[axis] - origin[axis]) * inverse;
        var far = (half[axis] - origin[axis]) * inverse;
        var sign: f32 = -1;
        if (near > far) {
            std.mem.swap(f32, &near, &far);
            sign = 1;
        }
        if (near > enter) {
            enter = near;
            axis_in = axis;
            sign_in = sign;
        }
        exit = @min(exit, far);
        if (enter > exit) return null;
    }
    if (exit < 0) return null;
    if (enter < 0) return .{ .distance = 0, .normal = scaled(direction, -1) };
    var normal: [3]f32 = .{ 0, 0, 0 };
    normal[axis_in] = sign_in;
    return .{ .distance = enter, .normal = normal };
}

fn rayCapsule(origin: [3]f32, direction: [3]f32, radius: f32, half: f32) ?Local {
    // Inside: the nearest point of the axis is within the radius.
    const axis_point: [3]f32 = .{ 0, std.math.clamp(origin[1], -half, half), 0 };
    const inside = sub(origin, axis_point);
    if (dot(inside, inside) <= radius * radius) return .{ .distance = 0, .normal = scaled(direction, -1) };
    var best: ?Local = null;
    // The straight part: x² + z² = r² with y within ±half.
    const a = direction[0] * direction[0] + direction[2] * direction[2];
    if (a > 1e-12) {
        const b = origin[0] * direction[0] + origin[2] * direction[2];
        const c = origin[0] * origin[0] + origin[2] * origin[2] - radius * radius;
        const discriminant = b * b - a * c;
        if (discriminant >= 0) {
            const t = (-b - @sqrt(discriminant)) / a;
            const y = origin[1] + direction[1] * t;
            if (t >= 0 and y >= -half and y <= half) {
                const point = add(origin, scaled(direction, t));
                best = .{ .distance = t, .normal = scaled(.{ point[0], 0, point[2] }, 1 / radius) };
            }
        }
    }
    // The two ends.
    for ([_]f32{ half, -half }) |y| {
        const end = raySphere(origin, direction, .{ 0, y, 0 }, radius) orelse continue;
        if (best == null or end.distance < best.?.distance) best = end;
    }
    return best;
}

// ─── Small vector helpers (x, y, z; quaternions x, y, z, w) ─────────────────

fn add(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn scaled(a: [3]f32, s: f32) [3]f32 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// `v` turned by the unit quaternion `q`.
pub fn rotate(q: [4]f32, v: [3]f32) [3]f32 {
    const axis: [3]f32 = .{ q[0], q[1], q[2] };
    const t = scaled(cross(axis, v), 2);
    return add(add(v, scaled(t, q[3])), cross(axis, t));
}

fn rotateInverse(q: [4]f32, v: [3]f32) [3]f32 {
    return rotate(.{ -q[0], -q[1], -q[2], q[3] }, v);
}

fn nlerp(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    const same_side = a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3] >= 0;
    var out: [4]f32 = undefined;
    for (&out, a, b) |*lane, from, to_raw| {
        const to = if (same_side) to_raw else -to_raw;
        lane.* = from + (to - from) * t;
    }
    const length = @sqrt(out[0] * out[0] + out[1] * out[1] + out[2] * out[2] + out[3] * out[3]);
    if (!(length > 0)) return a;
    for (&out) |*lane| lane.* /= length;
    return out;
}

test {
    _ = @import("lag_comp_tests.zig");
}
