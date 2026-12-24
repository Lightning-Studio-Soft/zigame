//! **Active ragdolls and grabbing in 3D** (docs/PHYSICS.md → "Active
//! ragdolls", "Grabbing"): the `ActiveRagdoll` and `Grab` components driven
//! through Jolt, on the joints `jolt_joints.zig` built.
//!
//! An active ragdoll is a record per root: which children are its parts,
//! which is the pelvis (the one part with no joint), which two are the feet
//! (the lowest leaves when it was built) and how high the pelvis stood above
//! them. Every step before the solver runs, each part's joint is driven to
//! its pose target with a torque-limited position motor
//! (`JPC_ZG_Joint_DriveToPose`) and the pelvis and chest get the balance
//! controller's force and torque (`active_ragdoll.zig`). Limp releases the
//! motors and applies nothing.
//!
//! A grab is a fixed constraint between a hand's body and what it touches,
//! built through the same glue a `Joint` uses (kind 0), watched for its
//! holding force and torn loose past `break_force`. While the hand reaches
//! for a named target, the two-bone IK writes the shoulder's and elbow's pose
//! targets into the record's copy of the pose (never the component's, so a
//! script's own pose survives).
const std = @import("std");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const types = @import("types.zig");
const glue = @import("jolt_glue.zig");
const jolt_world = @import("jolt_world.zig");
const active = @import("active_ragdoll.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const ActiveRagdoll = components.ActiveRagdoll;
const Grab = components.Grab;
const Joint = components.Joint;
const JoltWorld = jolt_world.JoltWorld;
const log = @import("../util/log.zig").scoped(.physics);

/// Most jointed parts one active ragdoll drives.
pub const max_parts = components.active_ragdoll_mod.max_parts;

/// One active ragdoll.
pub const Record = struct {
    /// The root's children with bodies, by child index (`null_entity` for a
    /// child with none), so a pose target's index is the child's.
    parts: [max_parts]Entity = @splat(null_entity),
    count: u8 = 0,
    /// The part with no joint: what the balance controller holds.
    pelvis: Entity = null_entity,
    /// The part jointed to the pelvis that stood highest: kept upright too.
    chest: Entity = null_entity,
    /// The two lowest leaves when the record was built: the feet.
    support: [2]Entity = .{ null_entity, null_entity },
    /// How high the pelvis stood above the feet at build.
    standing: f32 = 0,
    total_mass: f32 = 0,
    /// The motors are on.
    driving: bool = false,
    /// The component as last read, with the reach's pose written over it.
    tuning: ActiveRagdoll = .{},
    /// Where the controller last pulled the pelvis to.
    target: math.Vec = math.vec3_zero,
    seen: bool = false,
};

/// One hand's grip.
pub const GrabRecord = struct {
    /// Null once torn loose or let go.
    constraint: ?*anyopaque = null,
    holding: Entity = null_entity,
    /// Newtons that tear it (0: never), re-read on every `sync`.
    break_force: f32 = 0,
    /// The `jointed` key the grip holds a count on (0: none).
    pair: u64 = 0,
    /// Torn loose: stays open until `grab` goes off and on again.
    torn: bool = false,
    seen: bool = false,
};

// ─── Active ragdolls ────────────────────────────────────────────────────────

/// Bring the records in line with the `ActiveRagdoll` components. Runs at
/// the end of `JoltWorld.sync`, after the joints exist.
pub fn sync(owner: *JoltWorld, world: *World) void {
    var records = owner.ragdolls.valueIterator();
    while (records.next()) |record| record.seen = false;

    for (world.entitiesWith(ActiveRagdoll)) |root| {
        // The strength of a skinned character is `jolt_standing.zig`'s.
        if (components.ragdoll_mod.below(world, root) != null) continue;
        const settings = (world.getComponent(root, ActiveRagdoll) orelse continue).*;
        const children = world.getChildren(root) orelse continue;
        var record = owner.ragdolls.getPtr(root);
        if (record != null and !sameParts(record.?, children)) {
            release(owner, record.?);
            _ = owner.ragdolls.remove(root);
            record = null;
        }
        if (record == null) {
            const built = build(owner, world, children) orelse continue;
            owner.ragdolls.put(owner.allocator, root, built) catch continue;
            record = owner.ragdolls.getPtr(root);
        }
        const live = record.?;
        live.tuning = settings;
        live.seen = true;
        reachWithHands(world, live);
    }

    var stale: std.ArrayList(Entity) = .empty;
    defer stale.deinit(owner.allocator);
    var entries = owner.ragdolls.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.seen) continue;
        stale.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (stale.items) |root| {
        if (owner.ragdolls.getPtr(root)) |record| release(owner, record);
        _ = owner.ragdolls.remove(root);
    }
}

fn sameParts(record: *const Record, children: []const Entity) bool {
    const count: usize = @min(children.len, max_parts);
    if (count != record.count) return false;
    for (children[0..count], record.parts[0..count]) |child, part| {
        if (part != null_entity and part != child) return false;
    }
    return true;
}

/// The record for a root whose children are `children`, or null when there
/// is no pelvis (no child with a body and no joint) to hold.
fn build(owner: *JoltWorld, world: *const World, children: []const Entity) ?Record {
    var record = Record{};
    const count: usize = @min(children.len, max_parts);
    record.count = @intCast(count);
    for (children[0..count], 0..) |child, index| {
        if (!owner.bodies.contains(child)) continue;
        record.parts[index] = child;
        if (world.getComponent(child, components.RigidBody)) |body| record.total_mass += body.mass;
        if (record.pelvis == null_entity and world.getComponent(child, Joint) == null) record.pelvis = child;
    }
    if (record.pelvis == null_entity) return null;

    const pelvis_y = world_matrices.transformOf(world, record.pelvis).position[1];
    var lowest = [2]f32{ std.math.inf(f32), std.math.inf(f32) };
    var chest_y: f32 = -std.math.inf(f32);
    for (record.parts[0..count]) |part| {
        if (part == null_entity or part == record.pelvis) continue;
        const joint = world.getComponent(part, Joint) orelse continue;
        const y = world_matrices.transformOf(world, part).position[1];
        if (joint.target == record.pelvis and y > chest_y) {
            chest_y = y;
            record.chest = part;
        }
        // A leaf: no other part hangs from it.
        var targeted = false;
        for (record.parts[0..count]) |other| {
            if (other == null_entity) continue;
            const other_joint = world.getComponent(other, Joint) orelse continue;
            if (other_joint.target == part) targeted = true;
        }
        if (targeted) continue;
        if (y < lowest[0]) {
            lowest[1] = lowest[0];
            record.support[1] = record.support[0];
            lowest[0] = y;
            record.support[0] = part;
        } else if (y < lowest[1]) {
            lowest[1] = y;
            record.support[1] = part;
        }
    }
    if (record.support[0] == null_entity) return null;
    if (record.support[1] == null_entity) record.support[1] = record.support[0];
    record.standing = pelvis_y - (lowest[0] + @min(lowest[1], lowest[0] + 1)) * 0.5;
    if (record.support[1] == record.support[0]) record.standing = pelvis_y - lowest[0];
    return record;
}

/// Every step before the solver: the pose motors and the balance controller.
pub fn beforeStep(owner: *JoltWorld, dt: f32) void {
    var entries = owner.ragdolls.valueIterator();
    while (entries.next()) |record| {
        const tuning = record.tuning;
        const awake = !tuning.limp and (tuning.strength > 0 or tuning.balance > 0);
        if (!awake) {
            if (record.driving) release(owner, record);
            continue;
        }
        record.driving = true;
        if (tuning.strength > 0) drivePose(owner, record) else releaseMotors(owner, record);
        if (tuning.balance > 0) balance(owner, record, dt);
    }
}

fn drivePose(owner: *JoltWorld, record: *Record) void {
    const tuning = record.tuning;
    for (record.parts[0..record.count], 0..) |part, index| {
        if (part == null_entity) continue;
        const joint = owner.joints.getPtr(part) orelse continue;
        const constraint = joint.constraint orelse continue;
        const target = tuning.pose[index];
        const torque = tuning.max_torque * tuning.strength * (if (target.set) target.strength else 1);
        glue.JPC_ZG_Joint_DriveToPose(
            @ptrCast(owner.system),
            constraint,
            math.toRadians(target.angle),
            &target.orientation,
            torque,
            tuning.frequency,
            1.0,
        );
    }
}

fn balance(owner: *JoltWorld, record: *Record, dt: f32) void {
    const tuning = record.tuning;
    if (!owner.bodies.contains(record.pelvis)) return;
    // Over the feet, `standing` metres up.
    var feet = math.vec3_zero;
    var feet_count: f32 = 0;
    for (record.support) |foot| {
        const foot_record = owner.bodies.getPtr(foot) orelse continue;
        const at = foot_record.body.getPosition();
        feet += math.vec3(@floatCast(at[0]), @floatCast(at[1]), @floatCast(at[2]));
        feet_count += 1;
    }
    if (feet_count == 0) return;
    feet = feet * math.splat(1 / feet_count);
    const target = math.vec3(feet[0], feet[1] + record.standing, feet[2]);
    record.target = target;

    // A pelvis made static or kinematic hangs where it is and takes no push;
    // the chest over it is held up all the same.
    if (owner.dynamicRecord(record.pelvis)) |pelvis| {
        const at = pelvis.body.getPosition();
        const position = math.vec3(@floatCast(at[0]), @floatCast(at[1]), @floatCast(at[2]));
        const velocity_raw = pelvis.body.getLinearVelocity();
        const velocity = math.vec3(velocity_raw[0], velocity_raw[1], velocity_raw[2]);
        const gravity = @sqrt(owner.gravity[0] * owner.gravity[0] + owner.gravity[1] * owner.gravity[1] + owner.gravity[2] * owner.gravity[2]);
        const force = active.hoverForce(record.total_mass, position, velocity, target, gravity, tuning.balance, active.default_gains);
        owner.system.getBodyInterfaceMut().activate(pelvis.id);
        pelvis.body.addForce(.{ force[0], force[1], force[2] });
        uprightOne(owner, pelvis, tuning.balance, dt);
    }
    if (owner.dynamicRecord(record.chest)) |chest| uprightOne(owner, chest, tuning.balance, dt);
}

fn uprightOne(owner: *JoltWorld, record: *jolt_world.BodyRecord, balance_gain: f32, dt: f32) void {
    const rotation = record.body.getRotation();
    const spin = record.body.getAngularVelocity();
    // The body's least moment of inertia: its largest inverse.
    const inverse = record.body.getMotionProperties().getInverseInertiaDiagonal();
    const most_inverse = @max(inverse[0], @max(inverse[1], inverse[2]));
    const least_inertia = if (most_inverse > 0) 1 / most_inverse else 0;
    const torque = active.uprightTorque(
        @max(record.tuning.mass, 0.001),
        .{ rotation[0], rotation[1], rotation[2], rotation[3] },
        math.vec3(spin[0], spin[1], spin[2]),
        balance_gain,
        active.dampingLimit(least_inertia, dt),
        active.default_gains,
    );
    owner.system.getBodyInterfaceMut().activate(record.id);
    record.body.addTorque(.{ torque[0], torque[1], torque[2] });
}

fn releaseMotors(owner: *JoltWorld, record: *Record) void {
    for (record.parts[0..record.count]) |part| {
        if (part == null_entity) continue;
        const joint = owner.joints.getPtr(part) orelse continue;
        const constraint = joint.constraint orelse continue;
        glue.JPC_ZG_Joint_ReleasePose(@ptrCast(owner.system), constraint);
    }
}

fn release(owner: *JoltWorld, record: *Record) void {
    releaseMotors(owner, record);
    record.driving = false;
    buckle(owner, record);
}

/// How fast a doll that goes limp is tipped the way it faces, m/s at the
/// chest: enough to fold a straight-legged doll, too little to throw it.
const buckle_speed: f32 = 0.15;

/// **Going limp folds the doll.** A doll the controller held still and
/// perfectly upright is a balanced stack: with its motors off it stays
/// standing on its locked knees (a still one did, once the controller
/// stopped shaking it — the Phase 26 live check's fix), so the moment it goes
/// limp the chest is tipped forward, the way the doll faces.
fn buckle(owner: *JoltWorld, record: *Record) void {
    const chest = owner.dynamicRecord(record.chest) orelse owner.dynamicRecord(record.pelvis) orelse return;
    const turn = chest.body.getRotation();
    const facing = math.rotate(.{ turn[0], turn[1], turn[2], turn[3] }, math.vec3(0, 0, -1));
    const flat = @sqrt(facing[0] * facing[0] + facing[2] * facing[2]);
    if (!(flat > 1.0e-3)) return;
    const push = buckle_speed * record.total_mass / flat;
    owner.system.getBodyInterfaceMut().activate(chest.id);
    chest.body.addImpulse(.{ facing[0] * push, 0, facing[2] * push });
}

/// **Reaching.** For every hand under the root that has a `Grab` with a live
/// target and `reach` on: aim its arm (the forearm's hinge and the upper
/// arm's cone) at the target's position through the two-bone IK.
fn reachWithHands(world: *const World, record: *Record) void {
    for (record.parts[0..record.count]) |hand| {
        if (hand == null_entity) continue;
        const grab = world.getComponent(hand, Grab) orelse continue;
        if (!grab.reach or !grab.grab or grab.target == null_entity or !world.isAlive(grab.target)) continue;
        if (world.getComponent(grab.target, components.Transform) == null) continue;
        const elbow_joint = world.getComponent(hand, Joint) orelse continue;
        const upper = elbow_joint.target;
        const shoulder_joint = world.getComponent(upper, Joint) orelse continue;
        const chest = shoulder_joint.target;
        if (chest == null_entity) continue;
        const upper_index = indexOf(record, upper) orelse continue;
        const hand_index = indexOf(record, hand) orelse continue;

        const upper_transform = world_matrices.transformOf(world, upper);
        const hand_transform = world_matrices.transformOf(world, hand);
        const chest_transform = world_matrices.transformOf(world, chest);
        const shoulder = upper_transform.position + math.rotate(upper_transform.rotation, shoulder_joint.anchor);
        const elbow = hand_transform.position + math.rotate(hand_transform.rotation, elbow_joint.anchor);
        // The hand's far end mirrors the elbow anchor through the forearm's centre.
        const palm = hand_transform.position - math.rotate(hand_transform.rotation, elbow_joint.anchor);
        const upper_length = active.length(elbow - shoulder);
        const fore_length = active.length(palm - elbow);
        if (upper_length < 0.01 or fore_length < 0.01) continue;
        const target = world_matrices.transformOf(world, grab.target).position;
        const answer = active.reach(shoulder, chest_transform.rotation, target, upper_length, fore_length);
        record.tuning.pose[upper_index] = .{ .orientation = answer.shoulder, .strength = 1, .set = true };
        record.tuning.pose[hand_index] = .{ .angle = answer.elbow, .strength = 1, .set = true };
    }
}

fn indexOf(record: *const Record, part: Entity) ?usize {
    for (record.parts[0..record.count], 0..) |candidate, index| {
        if (candidate == part) return index;
    }
    return null;
}

/// The runtime numbers onto the components.
pub fn writeBack(owner: *const JoltWorld, world: *World) void {
    var entries = owner.ragdolls.iterator();
    while (entries.next()) |entry| {
        const record = entry.value_ptr;
        const component = world.getComponentMut(entry.key_ptr.*, ActiveRagdoll) orelse continue;
        var feet: f32 = 0;
        var feet_count: f32 = 0;
        for (record.support) |foot| {
            const foot_record = owner.bodies.getPtr(foot) orelse continue;
            feet += @floatCast(foot_record.body.getPosition()[1]);
            feet_count += 1;
        }
        const pelvis = owner.bodies.getPtr(record.pelvis) orelse continue;
        const pelvis_y: f32 = @floatCast(pelvis.body.getPosition()[1]);
        component.pelvis_height = if (feet_count > 0) pelvis_y - feet / feet_count else 0;
        component.target = record.target;
        component.standing = @abs(component.pelvis_height - record.standing) < 0.15;
    }
    var grips = owner.grabs.iterator();
    while (grips.next()) |entry| {
        const component = world.getComponentMut(entry.key_ptr.*, Grab) orelse continue;
        component.held = entry.value_ptr.constraint != null;
        component.holding = if (component.held) entry.value_ptr.holding else null_entity;
    }
}

/// Every record, before `reset` destroys the bodies (the constraints go
/// with the joints; only the bookkeeping is dropped here).
pub fn dropAll(owner: *JoltWorld) void {
    owner.ragdolls.clearRetainingCapacity();
    var grips = owner.grabs.valueIterator();
    while (grips.next()) |record| {
        if (record.constraint) |constraint| glue.JPC_ZG_Joint_Destroy(@ptrCast(owner.system), constraint);
    }
    owner.grabs.clearRetainingCapacity();
}

// ─── Grabbing ───────────────────────────────────────────────────────────────

/// Bring the grips in line with the `Grab` components: close on what the
/// hand touches, let go when told. At the end of `JoltWorld.sync`.
pub fn syncGrabs(owner: *JoltWorld, world: *World) void {
    var records = owner.grabs.valueIterator();
    while (records.next()) |record| record.seen = false;

    for (world.entitiesWith(Grab)) |hand| {
        const grab = (world.getComponent(hand, Grab) orelse continue).*;
        if (!grab.grab) {
            dropGrab(owner, hand);
            continue;
        }
        if (owner.grabs.getPtr(hand)) |record| {
            record.seen = true;
            record.break_force = grab.break_force;
            if (record.torn) continue;
            // Still holding something that is still there.
            if (record.constraint != null and owner.bodies.contains(record.holding)) continue;
            if (record.constraint != null) {
                dropGrab(owner, hand);
            } else {
                _ = owner.grabs.remove(hand);
            }
        }
        const hand_body = owner.bodies.getPtr(hand) orelse continue;
        const thing = touchedThing(owner, world, hand, grab.target) orelse continue;
        const thing_body = owner.bodies.getPtr(thing) orelse continue;
        owner.grabs.ensureUnusedCapacity(owner.allocator, 1) catch continue;
        const desc = glue.JointDesc{ .kind = 0 };
        const constraint = glue.JPC_ZG_Joint_Create(@ptrCast(owner.system), @ptrCast(thing_body.body), @ptrCast(hand_body.body), &desc) orelse continue;
        var record = GrabRecord{ .constraint = constraint, .holding = thing, .break_force = grab.break_force, .seen = true };
        record.pair = types.OverlapSet.key(hand, thing);
        const count = owner.jointed.getOrPut(owner.allocator, record.pair) catch null;
        if (count) |slot| {
            slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
        } else record.pair = 0;
        owner.grabs.putAssumeCapacity(hand, record);
        log.info("entity {d}: grabbed {d}", .{ hand, thing });
    }

    var stale: std.ArrayList(Entity) = .empty;
    defer stale.deinit(owner.allocator);
    var entries = owner.grabs.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.seen) continue;
        stale.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (stale.items) |hand| dropGrab(owner, hand);
}

/// What the hand may close on: `wanted` when it is touching it, else the
/// first body it touches that is not part of the same ragdoll.
fn touchedThing(owner: *const JoltWorld, world: *const World, hand: Entity, wanted: Entity) ?Entity {
    if (wanted != null_entity) {
        return if (owner.touching.contains(hand, wanted)) wanted else null;
    }
    const root = world.getParent(hand);
    var best: ?Entity = null;
    var keys = owner.touching.pairs.keyIterator();
    while (keys.next()) |pair| {
        const low: Entity = @truncate(pair.* & 0xFFFF_FFFF);
        const high: Entity = @truncate(pair.* >> 32);
        const other = if (low == hand) high else if (high == hand) low else continue;
        const other_body = owner.bodies.getPtr(other) orelse continue;
        if (other_body.signature.is_trigger) continue;
        if (root != null and world.getParent(other) == root) continue;
        if (best == null or other < best.?) best = other;
    }
    return best;
}

/// After the solver: tear a grip whose holding force passed `break_force`.
pub fn afterStepGrabs(owner: *JoltWorld, dt: f32) void {
    if (owner.grabs.count() == 0 or dt <= 0) return;
    var entries = owner.grabs.iterator();
    while (entries.next()) |entry| {
        const record = entry.value_ptr;
        const constraint = record.constraint orelse continue;
        if (record.break_force <= 0) continue;
        const force = glue.JPC_ZG_Joint_GetPositionImpulse(constraint) / dt;
        if (force <= record.break_force) continue;
        log.info("entity {d}: the grip tore at {d:.1} N (break_force {d:.1})", .{ entry.key_ptr.*, force, record.break_force });
        glue.JPC_ZG_Joint_Destroy(@ptrCast(owner.system), constraint);
        record.constraint = null;
        record.torn = true;
        releasePair(owner, record);
    }
}

/// Drop every grip that names `entity` as the hand or the thing held: its
/// body is about to go.
pub fn dropTouching(owner: *JoltWorld, entity: Entity) void {
    if (owner.grabs.count() == 0) return;
    var doomed: std.ArrayList(Entity) = .empty;
    defer doomed.deinit(owner.allocator);
    var entries = owner.grabs.iterator();
    while (entries.next()) |entry| {
        if (entry.key_ptr.* == entity or entry.value_ptr.holding == entity)
            doomed.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (doomed.items) |hand| dropGrab(owner, hand);
}

fn dropGrab(owner: *JoltWorld, hand: Entity) void {
    const removed = owner.grabs.fetchRemove(hand) orelse return;
    var record = removed.value;
    if (record.constraint) |constraint| glue.JPC_ZG_Joint_Destroy(@ptrCast(owner.system), constraint);
    releasePair(owner, &record);
}

fn releasePair(owner: *JoltWorld, record: *GrabRecord) void {
    if (record.pair == 0) return;
    if (owner.jointed.getPtr(record.pair)) |count| {
        if (count.* <= 1) {
            _ = owner.jointed.remove(record.pair);
        } else count.* -= 1;
    }
    record.pair = 0;
}
