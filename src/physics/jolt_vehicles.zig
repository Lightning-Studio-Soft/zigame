//! **Vehicles in 3D** — `Vehicle` components as Jolt `VehicleConstraint`s
//! (docs/PHYSICS.md → "Vehicles"), through zigame's C glue (`jolt_glue.zig`):
//! a `WheeledVehicleController` for a car, a `MotorcycleController` (the same
//! plus a spring that holds its lean) and a `TrackedVehicleController`. Where
//! the wheels are is `Vehicle.plan`'s answer.
//!
//! The same lifecycle as a joint: built on the `sync` after the chassis body
//! exists, rebuilt when the wheel layout or the engine changes or the body is
//! rebuilt, dropped (before the body) when either goes. The driver's four
//! numbers are handed over on every `sync`, with one rule of the road Jolt's
//! own sample keeps: asked to go the other way while still rolling, the car
//! BRAKES until it has stopped, then accepts the new direction — so a held
//! "back" key is a brake at speed and reverse at a standstill.
const std = @import("std");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const glue = @import("jolt_glue.zig");
const jolt_world = @import("jolt_world.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const Vehicle = components.Vehicle;
const vehicle_mod = components.vehicle_mod;
const Collider = components.Collider;
const JoltWorld = jolt_world.JoltWorld;
const log = @import("../util/log.zig").scoped(.physics);

/// Everything the constraint is built from; a change rebuilds it.
pub const Signature = struct {
    desc: glue.VehicleDesc,
    body: u32,
    object_layer: u16,
};

/// One live vehicle.
pub const Record = struct {
    /// The glue's `ZgVehicle`: the constraint and its body.
    handle: *anyopaque,
    signature: Signature,
    /// The direction the driver last committed to (+1 forward, −1 back, 0
    /// not yet), for the brake-before-reversing rule.
    committed: f32 = 0,
    seen: bool = false,
};

/// Forward speed below which the car counts as stopped (m/s): the moment a
/// held opposite direction stops braking and starts driving.
const stopped_speed: f32 = 0.1;

/// Below this forward speed a tracked vehicle with no throttle turns on the
/// spot instead of slowing one track (m/s), as in Jolt's own sample.
const pivot_speed: f32 = 1;
/// How fast it turns on the spot at full steering, rad/s: the tracks would
/// take it round several times a second if the engine were let.
const pivot_rate: f32 = 1;
/// How much slower the inner track turns at full steering.
const inner_track_slowdown: f32 = 0.4;

/// Bring the vehicles in line with the components and hand each its driver's
/// input. Runs at the end of `JoltWorld.sync`, after the joints.
pub fn sync(owner: *JoltWorld, world: *World) void {
    var records = owner.vehicles.valueIterator();
    while (records.next()) |record| record.seen = false;

    for (world.entitiesWith(Vehicle)) |entity| {
        const car = (world.getComponent(entity, Vehicle) orelse continue).*;
        if (!car.enabled) continue;
        const body = owner.bodies.getPtr(entity) orelse continue;
        if (body.motion != .dynamic) {
            if (!owner.warned_static_vehicle) {
                owner.warned_static_vehicle = true;
                log.warn("entity {d}: a Vehicle needs a dynamic RigidBody (docs/PHYSICS.md -> \"Vehicles\")", .{entity});
            }
            continue;
        }
        const plan = car.plan();
        if (plan.rows_ignored and !owner.warned_vehicle_wheels) {
            owner.warned_vehicle_wheels = true;
            log.warn("entity {d}: a Vehicle's wheels need two rows or more, and one on each side when it is tracked; using the layout's own (docs/PHYSICS.md -> \"Vehicles\")", .{entity});
        }
        const offset = if (world.getComponent(entity, Collider)) |collider| collider.offset else math.vec3_zero;
        const signature = Signature{ .desc = describe(car, &plan, offset), .body = @backingInt(body.id), .object_layer = body.signature.object_layer };
        const record: *Record = if (owner.vehicles.getPtr(entity)) |existing| blk: {
            if (std.meta.eql(existing.signature, signature)) break :blk existing;
            drop(owner, entity);
            break :blk create(owner, entity, body.body, signature) orelse continue;
        } else create(owner, entity, body.body, signature) orelse continue;
        record.seen = true;
        if (car.layout == .tracked) driveTracks(owner, record, car, body.body) else drive(owner, record, car, body.body);
    }

    var stale: std.ArrayList(Entity) = .empty;
    defer stale.deinit(owner.allocator);
    var entries = owner.vehicles.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.seen) continue;
        stale.append(owner.allocator, entry.key_ptr.*) catch continue;
    }
    for (stale.items) |entity| drop(owner, entity);
}

fn create(owner: *JoltWorld, entity: Entity, body: *zphy.Body, signature: Signature) ?*Record {
    owner.vehicles.ensureUnusedCapacity(owner.allocator, 1) catch return null;
    const handle = glue.JPC_ZG_Vehicle_Create(@ptrCast(owner.system), @ptrCast(body), &signature.desc, signature.object_layer) orelse {
        log.warn("entity {d}: the Vehicle could not be built", .{entity});
        return null;
    };
    owner.vehicles.putAssumeCapacity(entity, .{ .handle = handle, .signature = signature });
    return owner.vehicles.getPtr(entity);
}

/// The wheel layout, the engine and the limits, in the body's own space (the
/// body sits at the collider's centre, so its offset comes off every wheel).
pub fn describe(car: Vehicle, plan: *const vehicle_mod.Plan, collider_offset: math.Vec) glue.VehicleDesc {
    var desc = glue.VehicleDesc{
        .max_engine_torque = car.engine_torque,
        .max_rpm = car.max_rpm,
        .max_pitch_roll = std.math.degreesToRadians(std.math.clamp(car.max_tilt_deg, 1, 180)),
        .anti_roll = car.anti_roll,
        .layout = @backingInt(car.layout),
        .wheel_count = plan.wheel_total,
        .axle_count = plan.axle_total,
        .max_lean = std.math.degreesToRadians(std.math.clamp(car.max_lean_deg, 0, 80)),
    };
    const shortest = @max(car.suspension_min, 0);
    for (plan.wheels(), desc.wheels[0..plan.wheel_total]) |source, *wheel| {
        wheel.* = .{
            .position = .{
                source.position[0] - collider_offset[0],
                source.position[1] - collider_offset[1],
                source.position[2] - collider_offset[2],
                0,
            },
            .radius = @max(source.radius, 0.01),
            .width = @max(car.wheel_width, 0.01),
            .suspension_min = shortest,
            .suspension_max = @max(car.suspension_max, shortest + 0.01),
            .spring_frequency = @max(car.suspension_frequency, 0.1),
            .spring_damping = car.suspension_damping,
            .max_steer = std.math.degreesToRadians(car.max_steer_deg) * source.steer,
            .max_brake_torque = car.brake_torque,
            .max_handbrake_torque = if (source.handbrake) car.handbrake_torque else 0,
            .track = if (source.position[0] < 0) 0 else 1,
        };
    }
    for (plan.axles(), desc.axles[0..plan.axle_total]) |source, *axle| {
        axle.* = .{
            .left = if (source.left) |index| index else -1,
            .right = if (source.right) |index| index else -1,
            .driven = @intFromBool(plan.drives(source)),
        };
    }
    return desc;
}

/// How far from the middle of the chassis one of its wheels may feel for the ground,
/// metres.
pub fn reachOf(desc: *const glue.VehicleDesc) f32 {
    var most: f32 = 0;
    for (desc.wheels[0..@min(desc.wheel_count, desc.wheels.len)]) |*wheel| {
        const at = wheel.position;
        most = @max(most, @sqrt(at[0] * at[0] + at[1] * at[1] + at[2] * at[2]) + wheel.suspension_max + wheel.radius);
    }
    return most;
}

/// Hand the driver's numbers over, braking first when asked to reverse while
/// still rolling the other way.
fn drive(owner: *JoltWorld, record: *Record, car: Vehicle, body: *zphy.Body) void {
    const pedals = pedalsOf(record, car, forwardSpeed(body));
    glue.JPC_ZG_Vehicle_SetInput(@ptrCast(owner.system), record.handle, pedals.forward, std.math.clamp(car.steering, -1, 1), pedals.brake, std.math.clamp(car.handbrake, 0, 1));
}

const Pedals = struct { forward: f32, brake: f32 };

fn pedalsOf(record: *Record, car: Vehicle, speed: f32) Pedals {
    var forward = std.math.clamp(car.throttle, -1, 1);
    var brake = std.math.clamp(car.brake, 0, 1);
    if (forward != 0) {
        if (record.committed * forward < 0) {
            const still_rolling = (forward > 0 and speed < -stopped_speed) or (forward < 0 and speed > stopped_speed);
            if (still_rolling) {
                forward = 0;
                brake = 1;
            } else record.committed = std.math.sign(forward);
        } else record.committed = std.math.sign(forward);
    }
    return .{ .forward = forward, .brake = brake };
}

/// The same driver on two tracks. Steering while it moves slows the inner
/// track; steering with no throttle at a standstill turns the tracks against
/// each other, so it turns on the spot, as fast as the wheel is held over.
/// The handbrake is the brake: a track has one.
fn driveTracks(owner: *JoltWorld, record: *Record, car: Vehicle, body: *zphy.Body) void {
    const speed = forwardSpeed(body);
    const pedals = pedalsOf(record, car, speed);
    const brake = @max(pedals.brake, std.math.clamp(car.handbrake, 0, 1));
    const steering = std.math.clamp(car.steering, -1, 1);
    var forward = pedals.forward;
    var left: f32 = 1;
    var right: f32 = 1;
    if (steering != 0) {
        if (forward == 0 and brake == 0 and @abs(speed) < pivot_speed) {
            // Let off as it gets there, whichever way it is already turning.
            const velocity = body.getAngularVelocity();
            const rotation = body.getRotation();
            const up = math.rotate(.{ rotation[0], rotation[1], rotation[2], rotation[3] }, math.vec3(0, 1, 0));
            const rate = -(velocity[0] * up[0] + velocity[1] * up[1] + velocity[2] * up[2]) * std.math.sign(steering);
            const wanted = pivot_rate * @abs(steering);
            forward = std.math.clamp((wanted - rate) / (0.25 * pivot_rate), 0, 1);
            left = std.math.sign(steering);
            right = -left;
        } else {
            const inner = 1 - inner_track_slowdown * @abs(steering);
            if (steering > 0) right = inner else left = inner;
        }
    }
    glue.JPC_ZG_Vehicle_SetTrackInput(@ptrCast(owner.system), record.handle, forward, left, right, brake);
}

/// The body's speed along the car's own forward (−Z turned by its rotation).
fn forwardSpeed(body: *const zphy.Body) f32 {
    const velocity = body.getLinearVelocity();
    const rotation = body.getRotation();
    const heading = rotate(.{ rotation[0], rotation[1], rotation[2], rotation[3] }, math.vec3(0, 0, -1));
    return velocity[0] * heading[0] + velocity[1] * heading[1] + velocity[2] * heading[2];
}

/// Wheels onto the entities that draw them, and the car's gauges onto its
/// component.
pub fn writeBack(owner: *const JoltWorld, world: *World) void {
    var entries = owner.vehicles.iterator();
    while (entries.next()) |entry| {
        const entity = entry.key_ptr.*;
        const record = entry.value_ptr;
        const car = world.getComponentMut(entity, Vehicle) orelse continue;
        car.rpm = glue.JPC_ZG_Vehicle_GetEngineRPM(record.handle);
        car.gear = glue.JPC_ZG_Vehicle_GetGear(record.handle);
        car.wheels_down = glue.JPC_ZG_Vehicle_WheelsInContact(record.handle);
        if (owner.bodies.getPtr(entity)) |body| car.speed = forwardSpeed(body.body);
        const plan = car.plan();
        for (plan.wheels(), 0..) |source, index| {
            // An edit this step has not been built yet (a wheel more).
            if (index >= record.signature.desc.wheel_count) break;
            const wheel = source.entity;
            if (wheel == null_entity or wheel == entity) continue;
            if (world.getComponent(wheel, Transform) == null) continue;
            var position: [3]f32 = undefined;
            var rotation: [4]f32 = undefined;
            glue.JPC_ZG_Vehicle_GetWheel(record.handle, @intCast(index), &position, &rotation);
            const local = world_matrices.localOf(world, wheel, .{
                .position = math.vec3(position[0], position[1], position[2]),
                .rotation = .{ rotation[0], rotation[1], rotation[2], rotation[3] },
            });
            const transform = world.getComponentMut(wheel, Transform) orelse continue;
            transform.position = local.position;
            transform.rotation = local.rotation;
        }
    }
}

/// Drop the vehicle on `entity`, before its body goes.
pub fn drop(owner: *JoltWorld, entity: Entity) void {
    const removed = owner.vehicles.fetchRemove(entity) orelse return;
    glue.JPC_ZG_Vehicle_Destroy(@ptrCast(owner.system), removed.value.handle);
}

/// Every vehicle, before `reset` destroys the bodies.
pub fn dropAll(owner: *JoltWorld) void {
    var entries = owner.vehicles.valueIterator();
    while (entries.next()) |record| glue.JPC_ZG_Vehicle_Destroy(@ptrCast(owner.system), record.handle);
    owner.vehicles.clearRetainingCapacity();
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
