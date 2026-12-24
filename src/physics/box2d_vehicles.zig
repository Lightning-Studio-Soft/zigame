//! **Vehicles in 2D** — the side view of the same `Vehicle` (docs/PHYSICS.md
//! → "Vehicles" → "In 2D"): a wheel body per axle on a Box2D wheel joint under
//! the chassis, the car facing **+X**.
//!
//! A `Vehicle`'s axles are along Z (the car faces −Z in 3D), so the side view
//! puts the front wheel at x = −`front_axle` and the rear one at
//! x = −`rear_axle`, and a wheel of the rows at x = −its z; `half_track` and
//! `steering` have nothing to do in a plane.
//! Each wheel joint slides along the chassis's up axis between `suspension_min`
//! and `suspension_max` below the wheel's attachment (`wheel_height`), sprung
//! at `suspension_frequency` towards the middle of that travel.
//!
//! There is no gearbox: the driven wheels' motor has the torque of Jolt's first
//! gear (`engine_torque` × 2.66 × 3.42, the ratios Jolt's default transmission
//! and differential use) up to the wheel speed of its top gear
//! (`max_rpm` ÷ 3.42). `brake` and `handbrake` hold the wheels with their
//! torques; with neither and no throttle a wheel rolls free. Asked to reverse
//! while rolling forward it brakes first, as in 3D. The wheel bodies are this
//! file's, not entities: they carry the car's entity in their user data, so a
//! contact or a ray that finds a wheel names the car.
const std = @import("std");
const box2d = @import("box2d");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const box2d_world = @import("box2d_world.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const Vehicle = components.Vehicle;
const max_wheels = components.vehicle_mod.max_wheels;
const Plan = components.vehicle_mod.Plan;
const Box2dWorld = box2d_world.Box2dWorld;
const log = @import("../util/log.zig").scoped(.physics);

/// Jolt's default first-gear and differential ratios, so the 2D car pulls
/// away like the 3D one.
const first_gear_ratio: f32 = 2.66;
const differential_ratio: f32 = 3.42;
/// A wheel's share of the chassis mass.
const wheel_mass_ratio: f32 = 0.03;
/// Forward speed below which the car counts as stopped (m/s).
const stopped_speed: f32 = 0.1;

/// What forces the wheels to be rebuilt: the layout, the springs and the body.
pub const Signature = struct {
    /// One wheel an axle: how far along, how high, the radius.
    wheels: [max_wheels][3]f32 = @splat(.{ 0, 0, 0 }),
    wheel_count: u8,
    suspension_min: f32,
    suspension_max: f32,
    suspension_frequency: f32,
    suspension_damping: f32,
    body: u64,

    fn of(car: Vehicle, plan: *const Plan, body: u64) Signature {
        var out = Signature{
            .wheel_count = plan.axle_total,
            .suspension_min = car.suspension_min,
            .suspension_max = car.suspension_max,
            .suspension_frequency = car.suspension_frequency,
            .suspension_damping = car.suspension_damping,
            .body = body,
        };
        for (plan.axles(), out.wheels[0..plan.axle_total]) |axle, *wheel| {
            const seen = plan.sideView(axle);
            wheel.* = .{ -seen.position[2], seen.position[1], @max(seen.radius, 0.01) };
        }
        return out;
    }
};

/// One 2D vehicle: a wheel for each of its axles (front to rear) and their
/// joints.
pub const Record = struct {
    wheel_bodies: [max_wheels]box2d.b2BodyId = undefined,
    wheel_joints: [max_wheels]box2d.b2JointId = undefined,
    wheel_count: u8 = 0,
    signature: Signature,
    /// The direction the driver last committed to, as in 3D.
    committed: f32 = 0,
    seen: bool = false,

    pub fn wheels(self: *const Record) []const box2d.b2BodyId {
        return self.wheel_bodies[0..self.wheel_count];
    }

    fn joints(self: *const Record) []const box2d.b2JointId {
        return self.wheel_joints[0..self.wheel_count];
    }
};

/// Write the chassis's entity on every wheel's body again (`putImage`).
pub fn nameWheels(owner: *Box2dWorld) void {
    var cars = owner.vehicles.iterator();
    while (cars.next()) |car| {
        const chassis = owner.bodies.getPtr(car.key_ptr.*) orelse continue;
        for (car.value_ptr.wheels()) |wheel| box2d.b2Body_SetUserData(wheel, box2d.b2Body_GetUserData(chassis.id));
    }
}

fn bodyKey(id: box2d.b2BodyId) u64 {
    return (@as(u64, @intCast(id.index1)) << 32) | (@as(u64, id.world0) << 16) | @as(u64, id.generation);
}

/// Bring the cars in line with the components and hand each its driver.
pub fn sync(owner: *Box2dWorld, world: *World) void {
    var records = owner.vehicles.valueIterator();
    while (records.next()) |record| record.seen = false;
    for (world.entitiesWith(Vehicle)) |entity| {
        const car = (world.getComponent(entity, Vehicle) orelse continue).*;
        if (!car.enabled) continue;
        const chassis = owner.bodies.getPtr(entity) orelse continue;
        if (chassis.motion != .dynamic) {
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
        const signature = Signature.of(car, &plan, bodyKey(chassis.id));
        const record: *Record = if (owner.vehicles.getPtr(entity)) |existing| blk: {
            if (std.meta.eql(existing.signature, signature)) break :blk existing;
            drop(owner, entity);
            break :blk create(owner, entity, car, chassis.id, chassis.shape, signature) orelse continue;
        } else create(owner, entity, car, chassis.id, chassis.shape, signature) orelse continue;
        record.seen = true;
        drive(record, car, &plan, chassis.id);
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

fn create(owner: *Box2dWorld, entity: Entity, car: Vehicle, chassis: box2d.b2BodyId, chassis_shape: box2d.b2ShapeId, signature: Signature) ?*Record {
    owner.vehicles.ensureUnusedCapacity(owner.allocator, 1) catch return null;
    const shortest = @max(car.suspension_min, 0);
    const longest = @max(car.suspension_max, shortest + 0.01);
    const middle = (shortest + longest) * 0.5;
    const travel = (longest - shortest) * 0.5;
    const chassis_mass = box2d.b2Body_GetMass(chassis);
    const filter = box2d.b2Shape_GetFilter(chassis_shape);
    const up = box2d.b2MakeRot(std.math.pi * 0.5);

    var record = Record{ .signature = signature, .wheel_count = signature.wheel_count };
    for (signature.wheels[0..signature.wheel_count], 0..) |placed, index| {
        const along, const height, const radius = placed;
        // The wheel starts hanging at full droop below its attachment.
        const hang = box2d.b2Vec2{ .x = along, .y = height - longest };
        const at = box2d.b2Body_GetWorldPoint(chassis, hang);
        var body_def = box2d.b2DefaultBodyDef();
        body_def.type = box2d.b2_dynamicBody;
        body_def.position = at;
        body_def.rotation = box2d.b2Body_GetRotation(chassis);
        body_def.userData = box2d.b2Body_GetUserData(chassis);
        const wheel = box2d.b2CreateBody(owner.world_id, &body_def);
        var shape_def = box2d.b2DefaultShapeDef();
        shape_def.density = chassis_mass * wheel_mass_ratio / (std.math.pi * radius * radius);
        shape_def.material.friction = 0.9;
        shape_def.filter = filter;
        shape_def.enableContactEvents = true;
        shape_def.enableSensorEvents = true;
        const circle = box2d.b2Circle{ .center = .{ .x = 0, .y = 0 }, .radius = radius };
        _ = box2d.b2CreateCircleShape(wheel, &shape_def, &circle);

        var def = box2d.b2DefaultWheelJointDef();
        def.base.bodyIdA = chassis;
        def.base.bodyIdB = wheel;
        // Frame A's x axis is the suspension: the chassis's own up. Its origin
        // is the middle of the travel, where the spring rests.
        def.base.localFrameA = .{ .p = .{ .x = along, .y = height - middle }, .q = up };
        def.base.localFrameB = .{ .p = .{ .x = 0, .y = 0 }, .q = up };
        def.base.collideConnected = false;
        def.enableSpring = true;
        def.hertz = @max(car.suspension_frequency, 0.1);
        def.dampingRatio = car.suspension_damping;
        def.enableLimit = true;
        def.lowerTranslation = -travel;
        def.upperTranslation = travel;
        def.enableMotor = false;
        record.wheel_bodies[index] = wheel;
        record.wheel_joints[index] = box2d.b2CreateWheelJoint(owner.world_id, &def);
    }
    owner.vehicles.putAssumeCapacity(entity, record);
    return owner.vehicles.getPtr(entity);
}

/// Throttle, brake and handbrake onto the wheel motors. There is no steering
/// in the side view, so a motorcycle is two wheels that tip over only end over
/// end, and a tracked vehicle drives straight.
fn drive(record: *Record, car: Vehicle, plan: *const Plan, chassis: box2d.b2BodyId) void {
    var forward = std.math.clamp(car.throttle, -1, 1);
    var brake = std.math.clamp(car.brake, 0, 1);
    const speed = forwardSpeed(chassis);
    if (forward != 0) {
        if (record.committed * forward < 0) {
            const still_rolling = (forward > 0 and speed < -stopped_speed) or (forward < 0 and speed > stopped_speed);
            if (still_rolling) {
                forward = 0;
                brake = 1;
            } else record.committed = std.math.sign(forward);
        } else record.committed = std.math.sign(forward);
    }
    const handbrake = std.math.clamp(car.handbrake, 0, 1);
    const top_speed = car.max_rpm / 60.0 * 2.0 * std.math.pi / differential_ratio;
    const pull = car.engine_torque * first_gear_ratio * differential_ratio;
    const driven_axles: f32 = @floatFromInt(@max(plan.drivenAxles(), 1));
    for (record.joints(), plan.axles()) |joint, axle| {
        const driven = plan.drives(axle);
        const hold = brake * car.brake_torque + (if (plan.holds(axle)) handbrake * car.handbrake_torque else 0);
        if (hold > 0) {
            box2d.b2WheelJoint_EnableMotor(joint, true);
            box2d.b2WheelJoint_SetMotorSpeed(joint, 0);
            box2d.b2WheelJoint_SetMaxMotorTorque(joint, hold);
        } else if (driven and forward != 0) {
            box2d.b2WheelJoint_EnableMotor(joint, true);
            // Rolling towards +X is turning clockwise: a negative speed.
            box2d.b2WheelJoint_SetMotorSpeed(joint, -forward * top_speed);
            box2d.b2WheelJoint_SetMaxMotorTorque(joint, pull * @abs(forward) / driven_axles);
        } else {
            box2d.b2WheelJoint_EnableMotor(joint, false);
        }
        box2d.b2Joint_WakeBodies(joint);
    }
}

/// The chassis's speed along its own +X (the 2D car's forward).
fn forwardSpeed(chassis: box2d.b2BodyId) f32 {
    const velocity = box2d.b2Body_GetLinearVelocity(chassis);
    const rotation = box2d.b2Body_GetRotation(chassis);
    return velocity.x * rotation.c + velocity.y * rotation.s;
}

/// Wheels onto the entities that draw them (both of an axle's entities follow
/// its one wheel) and the gauges onto the component.
pub fn writeBack(owner: *const Box2dWorld, world: *World) void {
    var entries = owner.vehicles.iterator();
    while (entries.next()) |entry| {
        const entity = entry.key_ptr.*;
        const record = entry.value_ptr;
        const car = world.getComponentMut(entity, Vehicle) orelse continue;
        const chassis = owner.bodies.getPtr(entity) orelse continue;
        car.speed = forwardSpeed(chassis.id);
        const spin = @abs(box2d.b2Body_GetAngularVelocity(record.wheels()[record.wheel_count - 1]));
        car.rpm = spin * differential_ratio * 60.0 / (2.0 * std.math.pi);
        car.gear = if (record.committed > 0) 1 else if (record.committed < 0) -1 else 0;
        var down: u32 = 0;
        for (record.wheels()) |wheel| {
            var contacts: [4]box2d.b2ContactData = undefined;
            if (box2d.b2Body_GetContactData(wheel, &contacts, contacts.len) > 0) down += 1;
        }
        car.wheels_down = down;
        const plan = car.plan();
        // Rows edited since the last step are built at the next.
        if (plan.axle_total != record.wheel_count) continue;
        for (plan.axles(), record.wheels()) |axle, wheel| {
            for ([_]?u8{ axle.left, axle.right }) |side| {
                const drawn = plan.wheel_list[side orelse continue].entity;
                if (drawn == null_entity or drawn == entity) continue;
                if (world.getComponent(drawn, Transform) == null) continue;
                const at = box2d.b2Body_GetPosition(wheel);
                const angle = box2d.b2Rot_GetAngle(box2d.b2Body_GetRotation(wheel));
                const local = world_matrices.localOf(world, drawn, .{
                    .position = math.vec3(@floatCast(at.x), @floatCast(at.y), chassis.depth),
                    .rotation = axleAlongZ(angle),
                });
                const transform = world.getComponentMut(drawn, Transform) orelse continue;
                transform.position = local.position;
                transform.rotation = local.rotation;
            }
        }
    }
}

/// A wheel model's +Y axle laid along Z (a quarter turn about X), then turned
/// by `angle` about Z: q_z(angle) * q_x(90°).
fn axleAlongZ(angle: f32) math.Quat {
    const half = std.math.sqrt1_2;
    const sine = @sin(angle * 0.5);
    const cosine = @cos(angle * 0.5);
    return .{ cosine * half, sine * half, sine * half, cosine * half };
}

/// Drop the car on `entity`: its wheel bodies go (their joints with them),
/// before the chassis does.
pub fn drop(owner: *Box2dWorld, entity: Entity) void {
    const removed = owner.vehicles.fetchRemove(entity) orelse return;
    for (removed.value.wheels()) |wheel| {
        if (box2d.b2Body_IsValid(wheel)) box2d.b2DestroyBody(wheel);
    }
}
