//! **Joints in 2D** — `Joint` components as Box2D joints in the XY plane
//! (docs/PHYSICS.md → "Joints" → "In 2D").
//!
//! The same component, the same lifecycle as `jolt_joints.zig`: built on the
//! first `sync` from the two entities' world transforms (so the rest pose is the
//! saved scene), rebuilt when a shape-like field or a body changes, dropped
//! before either body is destroyed. The mapping:
//!
//! | kind | Box2D joint |
//! | --- | --- |
//! | `fixed` | weld (rigid) |
//! | `point` | revolute, no limits |
//! | `hinge` | revolute about z (the `axis` field has nothing to choose in a plane) |
//! | `slider` | prismatic along `axis` projected onto XY |
//! | `distance` | distance (a rod, a rope with limits, a spring) |
//! | `cone` | revolute limited to ±`cone_angle` |
//!
//! Box2D's limits are rigid: `spring_frequency` softens a distance joint only.
//! A free hinge's `friction` is Box2D's own trick — a motor held at zero speed
//! with that much torque. The world end of a joint is one static, shapeless
//! body per world at the origin (`Box2dWorld.ground`).
const std = @import("std");
const box2d = @import("box2d");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const box2d_world = @import("box2d_world.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const joint_mod = @import("../components/joint.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const Joint = components.Joint;
const Box2dWorld = box2d_world.Box2dWorld;
const log = @import("../util/log.zig").scoped(.physics);

/// Everything a 2D joint is built from; a change rebuilds it (Box2D has no
/// switch, so `enabled` and the motor are part of it too).
pub const Signature = struct {
    joint: Described,
    body_a: u64,
    body_b: u64,
};

/// The serialised fields of a `Joint`, without its runtime state (`value`,
/// `broken`), which changes every step and must not rebuild anything.
const Described = struct {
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
    collide_connected: bool,
    enabled: bool,

    fn of(joint: Joint) Described {
        // A distance joint's range changes in place (a winch), never by a
        // rebuild — the same rule as in 3D. Motor mode/target/force/friction
        // also retune in place so the joint's rest pose is preserved.
        const range_rebuilds = joint.kind != .distance;
        return .{
            .kind = joint.kind,
            .target = joint.target,
            .anchor = .{ joint.anchor[0], joint.anchor[1], joint.anchor[2] },
            .axis = .{ joint.axis[0], joint.axis[1], joint.axis[2] },
            .target_anchor = .{ joint.target_anchor[0], joint.target_anchor[1], joint.target_anchor[2] },
            .limited = joint.limited,
            .limit_min = joint.limit_min,
            .limit_max = joint.limit_max,
            .cone_angle = joint.cone_angle,
            .min_distance = if (range_rebuilds) joint.min_distance else 0,
            .max_distance = if (range_rebuilds) joint.max_distance else 0,
            .spring_frequency = joint.spring_frequency,
            .spring_damping = joint.spring_damping,
            .collide_connected = joint.collide_connected,
            .enabled = joint.enabled,
        };
    }
};

/// One live (or snapped, or switched off) joint.
pub const Record = struct {
    /// Null when snapped or switched off.
    id: ?box2d.b2JointId,
    signature: Signature,
    break_force: f32 = 0,
    /// A distance joint's range as last pushed into Box2D.
    min_distance: f32 = 0,
    max_distance: f32 = 0,
    /// Motor tuning last pushed into Box2D (retuned in place without rebuilding).
    motor: components.JointMotor = .off,
    motor_target: f32 = 0,
    motor_max_force: f32 = 0,
    friction: f32 = 0,
    broken: bool = false,
    value: f32 = 0,
    seen: bool = false,
};

/// A body id as one number, for the signature.
fn bodyKey(id: box2d.b2BodyId) u64 {
    return (@as(u64, @intCast(id.index1)) << 32) | (@as(u64, id.world0) << 16) | @as(u64, id.generation);
}

/// Bring the joints in line with the components, at the end of `sync`.
pub fn sync(owner: *Box2dWorld, world: *World) void {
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

fn syncOne(owner: *Box2dWorld, world: *World, entity: Entity, joint: Joint) void {
    const own = owner.bodies.getPtr(entity) orelse return;
    var other_id: box2d.b2BodyId = undefined;
    var other_moves = false;
    if (joint.target != null_entity) {
        if (joint.target == entity) return;
        const other = owner.bodies.getPtr(joint.target) orelse return;
        other_id = other.id;
        other_moves = other.motion == .dynamic;
    } else {
        other_id = owner.groundBody();
    }
    const signature = Signature{ .joint = Described.of(joint), .body_a = bodyKey(own.id), .body_b = bodyKey(other_id) };
    if (owner.joints.getPtr(entity)) |record| {
        if (std.meta.eql(record.signature, signature)) {
            record.seen = true;
            record.break_force = joint.break_force;
            retuneRange(record, joint);
            retuneMotor(record, joint);
            return;
        }
        drop(owner, entity);
    }
    if (own.motion != .dynamic and !other_moves) {
        if (!owner.warned_static_joint) {
            owner.warned_static_joint = true;
            log.warn("entity {d}: a Joint between two bodies that never move does nothing (docs/PHYSICS.md -> \"Joints\")", .{entity});
        }
        return;
    }
    owner.joints.ensureUnusedCapacity(owner.allocator, 1) catch return;
    // Body A is the target (or the ground) and body B this entity, so the
    // angle and the translation Box2D reports are THIS entity's motion.
    const id: ?box2d.b2JointId = if (joint.enabled) create(owner, world, entity, joint, other_id, own.id) else null;
    owner.joints.putAssumeCapacity(entity, .{
        .id = id,
        .signature = signature,
        .break_force = joint.break_force,
        .min_distance = joint.min_distance,
        .max_distance = joint.max_distance,
        .motor = joint.motor,
        .motor_target = joint.motor_target,
        .motor_max_force = joint.motor_max_force,
        .friction = joint.friction,
        .seen = true,
    });
}

/// Update hinge or slider motor/friction in place without destroying the joint
/// (which would reset its rest pose to its current angle/translation).
fn retuneMotor(record: *Record, joint: Joint) void {
    if (record.motor == joint.motor and
        record.motor_target == joint.motor_target and
        record.motor_max_force == joint.motor_max_force and
        record.friction == joint.friction) return;
    record.motor = joint.motor;
    record.motor_target = joint.motor_target;
    record.motor_max_force = joint.motor_max_force;
    record.friction = joint.friction;
    const id = record.id orelse return;
    const strong = if (joint.motor_max_force > 0) joint.motor_max_force else 1.0e9;
    switch (joint.kind) {
        .hinge => {
            switch (joint.motor) {
                .velocity => {
                    box2d.b2RevoluteJoint_EnableSpring(id, false);
                    box2d.b2RevoluteJoint_EnableMotor(id, true);
                    box2d.b2RevoluteJoint_SetMotorSpeed(id, std.math.degreesToRadians(joint.motor_target));
                    box2d.b2RevoluteJoint_SetMaxMotorTorque(id, strong);
                },
                .position => {
                    box2d.b2RevoluteJoint_EnableMotor(id, false);
                    box2d.b2RevoluteJoint_EnableSpring(id, true);
                    box2d.b2RevoluteJoint_SetSpringHertz(id, if (joint.spring_frequency > 0) joint.spring_frequency else 5);
                    box2d.b2RevoluteJoint_SetSpringDampingRatio(id, 1);
                    box2d.b2RevoluteJoint_SetTargetAngle(id, std.math.degreesToRadians(joint.motor_target));
                },
                .off => {
                    box2d.b2RevoluteJoint_EnableSpring(id, false);
                    if (joint.friction > 0) {
                        box2d.b2RevoluteJoint_EnableMotor(id, true);
                        box2d.b2RevoluteJoint_SetMotorSpeed(id, 0);
                        box2d.b2RevoluteJoint_SetMaxMotorTorque(id, joint.friction);
                    } else {
                        box2d.b2RevoluteJoint_EnableMotor(id, false);
                    }
                },
            }
            box2d.b2Joint_WakeBodies(id);
        },
        .slider => {
            switch (joint.motor) {
                .velocity => {
                    box2d.b2PrismaticJoint_EnableSpring(id, false);
                    box2d.b2PrismaticJoint_EnableMotor(id, true);
                    box2d.b2PrismaticJoint_SetMotorSpeed(id, joint.motor_target);
                    box2d.b2PrismaticJoint_SetMaxMotorForce(id, strong);
                },
                .position => {
                    box2d.b2PrismaticJoint_EnableMotor(id, false);
                    box2d.b2PrismaticJoint_EnableSpring(id, true);
                    box2d.b2PrismaticJoint_SetSpringHertz(id, if (joint.spring_frequency > 0) joint.spring_frequency else 5);
                    box2d.b2PrismaticJoint_SetSpringDampingRatio(id, 1);
                    box2d.b2PrismaticJoint_SetTargetTranslation(id, joint.motor_target);
                },
                .off => {
                    box2d.b2PrismaticJoint_EnableSpring(id, false);
                    if (joint.friction > 0) {
                        box2d.b2PrismaticJoint_EnableMotor(id, true);
                        box2d.b2PrismaticJoint_SetMotorSpeed(id, 0);
                        box2d.b2PrismaticJoint_SetMaxMotorForce(id, joint.friction);
                    } else {
                        box2d.b2PrismaticJoint_EnableMotor(id, false);
                    }
                },
            }
            box2d.b2Joint_WakeBodies(id);
        },
        else => {},
    }
}

/// A distance joint's range, changed in place (a winch paying rope in
/// every frame): both zero is a rod as long as the ends are apart now, as
/// at creation; otherwise the limits, with the rest length kept inside them.
fn retuneRange(record: *Record, joint: Joint) void {
    if (joint.kind != .distance) return;
    if (record.min_distance == joint.min_distance and record.max_distance == joint.max_distance) return;
    record.min_distance = joint.min_distance;
    record.max_distance = joint.max_distance;
    const id = record.id orelse return;
    if (joint.min_distance == 0 and joint.max_distance == 0) {
        box2d.b2DistanceJoint_EnableLimit(id, false);
        box2d.b2DistanceJoint_SetLength(id, box2d.b2DistanceJoint_GetCurrentLength(id));
        return;
    }
    const low = joint.min_distance;
    const high = @max(joint.max_distance, low);
    box2d.b2DistanceJoint_EnableLimit(id, true);
    box2d.b2DistanceJoint_SetLengthRange(id, low, high);
    box2d.b2DistanceJoint_SetLength(id, std.math.clamp(box2d.b2DistanceJoint_GetCurrentLength(id), low, high));
    box2d.b2Joint_WakeBodies(id);
}

/// `body_a` is the target (or the ground), `body_b` the entity carrying the joint.
fn create(owner: *Box2dWorld, world: *const World, entity: Entity, joint: Joint, body_a: box2d.b2BodyId, body_b: box2d.b2BodyId) box2d.b2JointId {
    const own = world_matrices.transformOf(world, entity);
    const anchor = own.position + rotate(own.rotation, joint.anchor);
    const anchor_2d = box2d.b2Vec2{ .x = anchor[0], .y = anchor[1] };
    const rotation_a = box2d.b2Body_GetRotation(body_a);
    const rotation_b = box2d.b2Body_GetRotation(body_b);

    var base = box2d.b2JointDef{
        .userData = null,
        .bodyIdA = body_a,
        .bodyIdB = body_b,
        .localFrameA = .{ .p = box2d.b2Body_GetLocalPoint(body_a, anchor_2d), .q = box2d.b2Rot_identity },
        .localFrameB = .{ .p = box2d.b2Body_GetLocalPoint(body_b, anchor_2d), .q = box2d.b2InvMulRot(rotation_b, rotation_a) },
        .forceThreshold = std.math.floatMax(f32),
        .torqueThreshold = std.math.floatMax(f32),
        .constraintHertz = 60,
        .constraintDampingRatio = 2,
        .drawScale = 1,
        .collideConnected = joint.collide_connected,
    };
    const strong = if (joint.motor_max_force > 0) joint.motor_max_force else 1.0e9;

    switch (joint.kind) {
        .fixed => {
            var def = box2d.b2DefaultWeldJointDef();
            def.base = mergeBase(def.base, base);
            return box2d.b2CreateWeldJoint(owner.world_id, &def);
        },
        .point, .hinge, .cone => {
            var def = box2d.b2DefaultRevoluteJointDef();
            def.base = mergeBase(def.base, base);
            if (joint.kind == .cone) {
                const cone = std.math.degreesToRadians(@min(joint.cone_angle, 178));
                def.enableLimit = true;
                def.lowerAngle = -cone;
                def.upperAngle = cone;
            } else if (joint.kind == .hinge and joint.limited) {
                def.enableLimit = true;
                def.lowerAngle = clampAngle(std.math.degreesToRadians(joint.limit_min));
                def.upperAngle = clampAngle(std.math.degreesToRadians(joint.limit_max));
            }
            switch (joint.motor) {
                .velocity => if (joint.kind == .hinge) {
                    def.enableMotor = true;
                    def.motorSpeed = std.math.degreesToRadians(joint.motor_target);
                    def.maxMotorTorque = strong;
                },
                .position => if (joint.kind == .hinge) {
                    def.enableSpring = true;
                    def.hertz = if (joint.spring_frequency > 0) joint.spring_frequency else 5;
                    def.dampingRatio = 1;
                    def.targetAngle = std.math.degreesToRadians(joint.motor_target);
                },
                .off => if (joint.friction > 0) {
                    // Box2D's friction: a motor held at zero speed.
                    def.enableMotor = true;
                    def.motorSpeed = 0;
                    def.maxMotorTorque = joint.friction;
                },
            }
            return box2d.b2CreateRevoluteJoint(owner.world_id, &def);
        },
        .slider => {
            var def = box2d.b2DefaultPrismaticJointDef();
            // The slide axis is frame A's x axis, in body A's own space.
            const world_axis = rotate(own.rotation, joint_mod.unitAxis(joint));
            var flat = box2d.b2Vec2{ .x = world_axis[0], .y = world_axis[1] };
            const length = @sqrt(flat.x * flat.x + flat.y * flat.y);
            flat = if (length > 1.0e-4) .{ .x = flat.x / length, .y = flat.y / length } else .{ .x = 1, .y = 0 };
            const local = box2d.b2InvRotateVector(rotation_a, flat);
            const frame_rotation = box2d.b2MakeRot(std.math.atan2(local.y, local.x));
            base.localFrameA.q = frame_rotation;
            base.localFrameB.q = box2d.b2InvMulRot(rotation_b, box2d.b2MulRot(rotation_a, frame_rotation));
            def.base = mergeBase(def.base, base);
            if (joint.limited) {
                def.enableLimit = true;
                def.lowerTranslation = joint.limit_min;
                def.upperTranslation = joint.limit_max;
            }
            switch (joint.motor) {
                .velocity => {
                    def.enableMotor = true;
                    def.motorSpeed = joint.motor_target;
                    def.maxMotorForce = strong;
                },
                .position => {
                    def.enableSpring = true;
                    def.hertz = if (joint.spring_frequency > 0) joint.spring_frequency else 5;
                    def.dampingRatio = 1;
                    def.targetTranslation = joint.motor_target;
                },
                .off => if (joint.friction > 0) {
                    def.enableMotor = true;
                    def.motorSpeed = 0;
                    def.maxMotorForce = joint.friction;
                },
            }
            return box2d.b2CreatePrismaticJoint(owner.world_id, &def);
        },
        .distance => {
            var def = box2d.b2DefaultDistanceJointDef();
            const far = if (joint.target != null_entity) blk: {
                const other = world_matrices.transformOf(world, joint.target);
                break :blk other.position + rotate(other.rotation, joint.target_anchor);
            } else joint.target_anchor;
            const far_2d = box2d.b2Vec2{ .x = far[0], .y = far[1] };
            // The target's end is on body A, the anchor on body B.
            base.localFrameA.p = box2d.b2Body_GetLocalPoint(body_a, far_2d);
            def.base = mergeBase(def.base, base);
            const dx = far_2d.x - anchor_2d.x;
            const dy = far_2d.y - anchor_2d.y;
            const current = @sqrt(dx * dx + dy * dy);
            if (joint.min_distance == 0 and joint.max_distance == 0) {
                // A rod as long as the two ends are apart right now — or a
                // spring of that rest length.
                def.length = current;
                def.enableSpring = joint.spring_frequency > 0;
                def.hertz = joint.spring_frequency;
                def.dampingRatio = joint.spring_damping;
            } else {
                const low = joint.min_distance;
                const high = @max(joint.max_distance, low);
                def.length = std.math.clamp(current, low, high);
                def.enableLimit = true;
                def.minLength = low;
                def.maxLength = high;
                // A spring of zero stiffness is slack between the limits: a rope.
                def.enableSpring = true;
                def.hertz = joint.spring_frequency;
                def.dampingRatio = joint.spring_damping;
            }
            return box2d.b2CreateDistanceJoint(owner.world_id, &def);
        },
    }
}

/// The defaults a `b2Default*JointDef` put into its base, with the frames,
/// bodies and collision rule this joint needs.
fn mergeBase(defaults: box2d.b2JointDef, wanted: box2d.b2JointDef) box2d.b2JointDef {
    var base = defaults;
    base.bodyIdA = wanted.bodyIdA;
    base.bodyIdB = wanted.bodyIdB;
    base.localFrameA = wanted.localFrameA;
    base.localFrameB = wanted.localFrameB;
    base.collideConnected = wanted.collideConnected;
    return base;
}

/// Box2D's revolute limits stay within ±0.99π.
fn clampAngle(angle: f32) f32 {
    const limit: f32 = 0.99 * std.math.pi;
    return std.math.clamp(angle, -limit, limit);
}

/// After the step: values, and the joints that snapped.
pub fn afterStep(owner: *Box2dWorld) void {
    if (owner.joints.count() == 0) return;
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        const record = entry.value_ptr;
        const id = record.id orelse continue;
        record.value = switch (record.signature.joint.kind) {
            .point, .hinge, .cone => std.math.radiansToDegrees(box2d.b2RevoluteJoint_GetAngle(id)),
            .slider => box2d.b2PrismaticJoint_GetTranslation(id),
            .distance => box2d.b2DistanceJoint_GetCurrentLength(id),
            .fixed => 0,
        };
        if (record.break_force <= 0) continue;
        const force = box2d.b2Joint_GetConstraintForce(id);
        const magnitude = @sqrt(force.x * force.x + force.y * force.y);
        if (magnitude <= record.break_force) continue;
        log.info("entity {d}: the joint broke at {d:.1} N (break_force {d:.1})", .{ entry.key_ptr.*, magnitude, record.break_force });
        box2d.b2Joint_WakeBodies(id);
        box2d.b2DestroyJoint(id);
        record.id = null;
        record.broken = true;
    }
}

/// The joints' runtime numbers onto their components.
pub fn writeBack(owner: *const Box2dWorld, world: *World) void {
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        const joint = world.getComponentMut(entry.key_ptr.*, Joint) orelse continue;
        joint.value = entry.value_ptr.value;
        if (entry.value_ptr.broken) joint.broken = true;
    }
}

/// Drop every joint naming `entity`, before its body goes.
pub fn dropTouching(owner: *Box2dWorld, entity: Entity) void {
    if (owner.joints.count() == 0) return;
    var doomed: std.ArrayList(Entity) = .empty;
    defer doomed.deinit(owner.allocator);
    var entries = owner.joints.iterator();
    while (entries.next()) |entry| {
        if (entry.key_ptr.* == entity or entry.value_ptr.signature.joint.target == entity)
            doomed.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (doomed.items) |owner_entity| drop(owner, owner_entity);
}

fn drop(owner: *Box2dWorld, entity: Entity) void {
    const removed = owner.joints.fetchRemove(entity) orelse return;
    if (removed.value.id) |id| {
        if (box2d.b2Joint_IsValid(id)) {
            // Letting go of something that came to rest on its rope drops it.
            box2d.b2Joint_WakeBodies(id);
            box2d.b2DestroyJoint(id);
        }
    }
}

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
