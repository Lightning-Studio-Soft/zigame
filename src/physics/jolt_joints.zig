//! **Joints in 3D** — `Joint` components as Jolt constraints (docs/PHYSICS.md →
//! "Joints"), through zigame's C glue (`jolt_glue.zig`).
//!
//! The ECS is the truth, as for bodies: `sync` builds a constraint for every
//! entity whose `Joint` names bodies that exist, rebuilds one whose shape-like
//! fields changed or whose bodies were rebuilt, retunes the motor and the
//! enabled switch in place, and drops the rest. A joint's world anchor and axes
//! are computed from the two entities' world transforms at the moment it is
//! built, which — because bodies and joints are both built on the first `sync`
//! after Play — is the scene as it was saved.
//!
//! ⚠ **A constraint must go before either of its bodies.** Jolt keeps raw body
//! pointers in it, so every path that destroys a body (`JoltWorld.removeEntity`,
//! `reset`) drops the joints touching that entity first — `dropTouching` and
//! `dropAll` below.
//!
//! `collide_connected = false` (the default) is enforced in the contact
//! validation callback against `JoltWorld.jointed`, a count per entity pair,
//! because a Jolt constraint does not stop its two bodies colliding by itself.
const std = @import("std");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const types = @import("types.zig");
const glue = @import("jolt_glue.zig");
const jolt_world = @import("jolt_world.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");
const joint_mod = @import("../components/joint.zig");
const ropes = @import("ropes.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const Joint = components.Joint;
const JoltWorld = jolt_world.JoltWorld;
const log = @import("../util/log.zig").scoped(.physics);

/// Body id standing for "the world" in a signature.
const world_body: u32 = std.math.maxInt(u32);

/// What forces a joint to be rebuilt rather than retuned: everything that goes
/// into Jolt's constraint settings, and which two bodies it holds.
pub const Signature = struct {
    kind: components.JointKind,
    target: Entity,
    anchor: [3]f32,
    axis: [3]f32,
    target_anchor: [3]f32,
    limited: bool,
    limit_min: f32,
    limit_max: f32,
    cone_angle: f32,
    min_distance: f32,
    max_distance: f32,
    spring_frequency: f32,
    spring_damping: f32,
    motor_max_force: f32,
    friction: f32,
    collide_connected: bool,
    body_a: u32,
    body_b: u32,

    fn of(joint: Joint, body_a: u32, body_b: u32) Signature {
        // A distance joint's range changes in place (`retune`): a winch
        // paying rope in every frame must not rebuild the constraint and
        // lose its warm start.
        const range_rebuilds = joint.kind != .distance;
        return .{
            .kind = joint.kind,
            .target = joint.target,
            .anchor = lanes3(joint.anchor),
            .axis = lanes3(joint.axis),
            .target_anchor = lanes3(joint.target_anchor),
            .limited = joint.limited,
            .limit_min = joint.limit_min,
            .limit_max = joint.limit_max,
            .cone_angle = joint.cone_angle,
            .min_distance = if (range_rebuilds) joint.min_distance else 0,
            .max_distance = if (range_rebuilds) joint.max_distance else 0,
            .spring_frequency = joint.spring_frequency,
            .spring_damping = joint.spring_damping,
            .motor_max_force = joint.motor_max_force,
            .friction = joint.friction,
            .collide_connected = joint.collide_connected,
            .body_a = body_a,
            .body_b = body_b,
        };
    }
};

/// One live (or snapped) constraint.
pub const Record = struct {
    /// Null once the joint has snapped: the record stays, so a broken joint is
    /// not rebuilt on the next `sync`; Stop (which resets the world) is what
    /// mends it.
    constraint: ?*anyopaque,
    signature: Signature,
    /// The motor as last pushed into Jolt.
    motor: components.JointMotor,
    motor_target: f32,
    enabled: bool,
    /// A distance joint's range as last pushed into Jolt.
    min_distance: f32 = 0,
    max_distance: f32 = 0,
    /// Newtons that snap it (0: never), re-read on every `sync`.
    break_force: f32 = 0,
    /// The `jointed` key this joint holds a count on (0: none — it collides
    /// with its target, or its target is the world).
    pair: u64 = 0,
    broken: bool = false,
    /// A hinge's angle (degrees), a slider's position or a distance joint's
    /// length (metres) after the last step.
    value: f32 = 0,
    seen: bool = false,
};

/// Bring the constraints in line with the `Joint` components. Runs at the END
/// of `JoltWorld.sync`, once every body exists.
pub fn sync(owner: *JoltWorld, world: *World) void {
    var records = owner.joints.valueIterator();
    while (records.next()) |record| record.seen = false;

    for (world.entitiesWith(Joint)) |entity| {
        const joint = (world.getComponent(entity, Joint) orelse continue).*;
        syncOne(owner, world, entity, joint);
    }

    var stale: std.ArrayList(Entity) = .empty;
    defer stale.deinit(owner.allocator);
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.seen) continue;
        stale.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (stale.items) |entity| drop(owner, entity);
}

fn syncOne(owner: *JoltWorld, world: *World, entity: Entity, joint: Joint) void {
    const own = owner.bodies.getPtr(entity) orelse return;
    var target_body: ?*zphy.Body = null;
    var body_b: u32 = world_body;
    if (joint.target != null_entity) {
        // A target with no body (no RigidBody yet, or switched off) is not an
        // error: the joint simply waits for one.
        const other = owner.bodies.getPtr(joint.target) orelse return;
        if (joint.target == entity) return;
        target_body = other.body;
        body_b = @backingInt(other.id);
    }
    const signature = Signature.of(joint, @backingInt(own.id), body_b);

    if (owner.joints.getPtr(entity)) |record| {
        if (std.meta.eql(record.signature, signature)) {
            record.seen = true;
            record.break_force = joint.break_force;
            if (record.constraint) |constraint| retune(owner, record, constraint, joint);
            return;
        }
        drop(owner, entity);
    }

    // Two bodies that cannot move have nothing for a joint to do, and Jolt
    // asserts on a constraint between them.
    const moves = own.motion == .dynamic or (if (joint.target != null_entity) owner.bodies.getPtr(joint.target).?.motion == .dynamic else false);
    if (!moves) {
        if (!owner.warned_static_joint) {
            owner.warned_static_joint = true;
            log.warn("entity {d}: a Joint between two bodies that never move does nothing (docs/PHYSICS.md -> \"Joints\")", .{entity});
        }
        return;
    }

    owner.joints.ensureUnusedCapacity(owner.allocator, 1) catch return;
    const desc = describe(world, entity, joint);
    // The target is body 1 and this entity body 2, so the hinge angle and the
    // slider position Jolt reports are THIS entity's motion.
    const constraint = glue.JPC_ZG_Joint_Create(@ptrCast(owner.system), if (target_body) |body| @ptrCast(body) else null, @ptrCast(own.body), &desc) orelse {
        log.warn("entity {d}: the Joint could not be built", .{entity});
        return;
    };
    if (!joint.enabled) glue.JPC_ZG_Joint_SetEnabled(@ptrCast(owner.system), constraint, false);
    var record = Record{
        .constraint = constraint,
        .signature = signature,
        .motor = joint.motor,
        .motor_target = joint.motor_target,
        .enabled = joint.enabled,
        .min_distance = joint.min_distance,
        .max_distance = joint.max_distance,
        .break_force = joint.break_force,
        .seen = true,
    };
    if (!joint.collide_connected and joint.target != null_entity) {
        record.pair = types.OverlapSet.key(entity, joint.target);
        const count = owner.jointed.getOrPut(owner.allocator, record.pair) catch null;
        if (count) |slot| {
            slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
        } else record.pair = 0;
    }
    owner.joints.putAssumeCapacity(entity, record);
}

/// The motor and the switch change in place: a script driving a door motor
/// every frame must not rebuild the door.
fn retune(owner: *JoltWorld, record: *Record, constraint: *anyopaque, joint: Joint) void {
    if (record.motor != joint.motor or record.motor_target != joint.motor_target) {
        record.motor = joint.motor;
        record.motor_target = joint.motor_target;
        glue.JPC_ZG_Joint_SetMotor(@ptrCast(owner.system), constraint, @backingInt(joint.motor), motorTarget(joint));
    }
    if (record.enabled != joint.enabled) {
        record.enabled = joint.enabled;
        glue.JPC_ZG_Joint_SetEnabled(@ptrCast(owner.system), constraint, joint.enabled);
    }
    if (joint.kind == .distance and (record.min_distance != joint.min_distance or record.max_distance != joint.max_distance)) {
        record.min_distance = joint.min_distance;
        record.max_distance = joint.max_distance;
        glue.JPC_ZG_Joint_SetDistance(@ptrCast(owner.system), constraint, joint.min_distance, @max(joint.max_distance, joint.min_distance));
    }
}

/// Everything Jolt needs, in world space.
fn describe(world: *const World, entity: Entity, joint: Joint) glue.JointDesc {
    const own = world_matrices.transformOf(world, entity);
    const anchor = own.position + rotate(own.rotation, joint.anchor);
    const axis = normalized(rotate(own.rotation, joint_mod.unitAxis(joint)));
    const normal = perpendicular(axis);
    // A rope's link (docs/PHYSICS.md → "Ropes and cables"): a chain of light
    // bodies under a heavy load converges only with more solver iterations
    // than the system's default, so each link's constraint asks for its own.
    const link = world.getComponent(entity, ropes.Link) != null;
    var desc = glue.JointDesc{
        .kind = @backingInt(joint.kind),
        .limited = @intFromBool(joint.limited),
        .motor = @backingInt(joint.motor),
        .velocity_steps = if (link) ropes.solver_velocity_steps else 0,
        .position_steps = if (link) ropes.solver_position_steps else 0,
        .point1 = .{ anchor[0], anchor[1], anchor[2], 0 },
        .point2 = .{ anchor[0], anchor[1], anchor[2], 0 },
        .axis = .{ axis[0], axis[1], axis[2], 0 },
        .normal = .{ normal[0], normal[1], normal[2], 0 },
        .cone_angle = std.math.degreesToRadians(joint.cone_angle),
        .spring_frequency = joint.spring_frequency,
        .spring_damping = joint.spring_damping,
        .motor_target = motorTarget(joint),
        .motor_max_force = joint.motor_max_force,
        .friction = joint.friction,
    };
    switch (joint.kind) {
        .hinge, .cone => {
            desc.limit_min = std.math.degreesToRadians(joint.limit_min);
            desc.limit_max = std.math.degreesToRadians(joint.limit_max);
        },
        .slider => {
            desc.limit_min = joint.limit_min;
            desc.limit_max = joint.limit_max;
        },
        .distance => {
            desc.limit_min = joint.min_distance;
            desc.limit_max = @max(joint.max_distance, joint.min_distance);
            const far = if (joint.target != null_entity) blk: {
                const other = world_matrices.transformOf(world, joint.target);
                break :blk other.position + rotate(other.rotation, joint.target_anchor);
            } else joint.target_anchor;
            desc.point1 = .{ far[0], far[1], far[2], 0 };
        },
        .fixed, .point => {},
    }
    return desc;
}

/// A motor target in Jolt's units: radians for a hinge, metres for a slider.
fn motorTarget(joint: Joint) f32 {
    return switch (joint.kind) {
        .hinge, .cone => std.math.degreesToRadians(joint.motor_target),
        else => joint.motor_target,
    };
}

/// After the solver: read every joint's value, and snap the ones whose
/// holding force passed `break_force` this step.
pub fn afterStep(owner: *JoltWorld, dt: f32) void {
    if (owner.joints.count() == 0 or dt <= 0) return;
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        const record = entry.value_ptr;
        const constraint = record.constraint orelse continue;
        const raw = glue.JPC_ZG_Joint_GetValue(constraint);
        record.value = switch (record.signature.kind) {
            .hinge => std.math.radiansToDegrees(raw),
            else => raw,
        };
        if (record.break_force <= 0) continue;
        const force = glue.JPC_ZG_Joint_GetPositionImpulse(constraint) / dt;
        if (force <= record.break_force) continue;
        log.info("entity {d}: the joint broke at {d:.1} N (break_force {d:.1})", .{ entry.key_ptr.*, force, record.break_force });
        glue.JPC_ZG_Joint_Destroy(@ptrCast(owner.system), constraint);
        record.constraint = null;
        record.broken = true;
        releasePair(owner, record);
    }
}

/// The joints' runtime numbers onto their components.
pub fn writeBack(owner: *const JoltWorld, world: *World) void {
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        const joint = world.getComponentMut(entry.key_ptr.*, Joint) orelse continue;
        joint.value = entry.value_ptr.value;
        if (entry.value_ptr.broken) joint.broken = true;
    }
}

/// Whether contacts between the two entities are to be ignored because a
/// joint holds them together (the contact validation callback).
pub fn holdsApart(owner: *const JoltWorld, first: Entity, second: Entity) bool {
    if (owner.jointed.count() == 0) return false;
    return owner.jointed.contains(types.OverlapSet.key(first, second));
}

/// Whether a joint has the body of `entity` turn or slide about a place that does not move:
/// it is tied to the world, or to a body that is not dynamic, whichever of the two the
/// `Joint` is on. A `distance` is as much as a rope, and what hangs on one goes where it likes.
pub fn holdsInPlace(owner: *const JoltWorld, entity: Entity) bool {
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        const record = entry.value_ptr;
        if (record.constraint == null or !record.enabled or record.signature.kind == .distance) continue;
        const target = record.signature.target;
        const other = if (entry.key_ptr.* == entity) target else if (target == entity) entry.key_ptr.* else continue;
        const body = owner.bodies.getPtr(other) orelse return true;
        if (body.motion != .dynamic) return true;
    }
    return false;
}

/// Drop every joint that names `entity`, on either end: its body is about to
/// be destroyed (or rebuilt), and the next `sync` builds them again.
pub fn dropTouching(owner: *JoltWorld, entity: Entity) void {
    if (owner.joints.count() == 0) return;
    var doomed: std.ArrayList(Entity) = .empty;
    defer doomed.deinit(owner.allocator);
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        if (entry.key_ptr.* == entity or entry.value_ptr.signature.target == entity)
            doomed.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (doomed.items) |owner_entity| drop(owner, owner_entity);
}

/// Every joint, before `reset` destroys the bodies.
pub fn dropAll(owner: *JoltWorld) void {
    var entries = owner.joints.valueIterator();
    while (entries.next()) |record| {
        if (record.constraint) |constraint| glue.JPC_ZG_Joint_Destroy(@ptrCast(owner.system), constraint);
    }
    owner.joints.clearRetainingCapacity();
    owner.jointed.clearRetainingCapacity();
}

fn drop(owner: *JoltWorld, entity: Entity) void {
    const removed = owner.joints.fetchRemove(entity) orelse return;
    var record = removed.value;
    if (record.constraint) |constraint| glue.JPC_ZG_Joint_Destroy(@ptrCast(owner.system), constraint);
    releasePair(owner, &record);
}

fn releasePair(owner: *JoltWorld, record: *Record) void {
    if (record.pair == 0) return;
    if (owner.jointed.getPtr(record.pair)) |count| {
        if (count.* <= 1) {
            _ = owner.jointed.remove(record.pair);
        } else count.* -= 1;
    }
    record.pair = 0;
}

fn lanes3(value: math.Vec) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

/// Rotate `offset` by the quaternion `rotation` (x, y, z, w).
fn rotate(rotation: math.Quat, offset: math.Vec) math.Vec {
    const qx = rotation[0];
    const qy = rotation[1];
    const qz = rotation[2];
    const qw = rotation[3];
    const tx = 2 * (qy * offset[2] - qz * offset[1]);
    const ty = 2 * (qz * offset[0] - qx * offset[2]);
    const tz = 2 * (qx * offset[1] - qy * offset[0]);
    return math.vec3(
        offset[0] + qw * tx + (qy * tz - qz * ty),
        offset[1] + qw * ty + (qz * tx - qx * tz),
        offset[2] + qw * tz + (qx * ty - qy * tx),
    );
}

fn normalized(value: math.Vec) math.Vec {
    const length = @sqrt(value[0] * value[0] + value[1] * value[1] + value[2] * value[2]);
    if (!(length > 1.0e-6)) return math.vec3(0, 1, 0);
    return math.vec3(value[0] / length, value[1] / length, value[2] / length);
}

/// A unit vector at right angles to `axis`: the cross product with whichever
/// world axis `axis` is least aligned with, so the answer never degenerates
/// and never depends on anything but `axis`.
pub fn perpendicular(axis: math.Vec) math.Vec {
    const ax = @abs(axis[0]);
    const ay = @abs(axis[1]);
    const az = @abs(axis[2]);
    const helper = if (ax <= ay and ax <= az) math.vec3(1, 0, 0) else if (ay <= az) math.vec3(0, 1, 0) else math.vec3(0, 0, 1);
    return normalized(math.vec3(
        axis[1] * helper[2] - axis[2] * helper[1],
        axis[2] * helper[0] - axis[0] * helper[2],
        axis[0] * helper[1] - axis[1] * helper[0],
    ));
}
