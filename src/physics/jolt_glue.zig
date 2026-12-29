//! **zigame's C glue over Jolt** — joints, vehicles and buoyancy
//! (`vendor/zphysics/libs/JoltC/JoltPhysicsC_Zigame.cpp`, `vendor/zphysics/
//! PORTING.md` → "zigame's C glue").
//!
//! The vendored JoltC wrapper exposes one constraint (fixed), no vehicle and no
//! buoyancy, although Jolt 5.3.1 — compiled into the same `joltc` library — has
//! all three. The glue is a flat C surface declared here by hand, the way
//! `jolt_world.zig` already declares `JPC_CharacterVirtualSettings_Create`: no
//! translate-c anywhere near it.
//!
//! **The layout rule.** Every struct crossing this boundary is a run of `f32` and
//! `u32` with no `alignas` and nothing pointer-sized, so the Zig `extern struct`
//! below and the C struct agree by construction — and `assertLayout` still asks
//! the C compiler for its sizes at world creation, so a field added on one side
//! only refuses to start instead of corrupting a step.
const std = @import("std");
const zphy = @import("zphysics");
const growth = @import("growth.zig");
const types = @import("types.zig");
const log = @import("../util/log.zig").scoped(.physics);

/// One joint in WORLD space (`JPC_ZG_JointDesc`).
pub const JointDesc = extern struct {
    /// 0 fixed, 1 point, 2 hinge, 3 slider, 4 distance, 5 cone.
    kind: u32 = 0,
    /// 1: `limit_min`/`limit_max` apply.
    limited: u32 = 0,
    /// 0 off, 1 velocity, 2 position.
    motor: u32 = 0,
    /// Solver velocity and position iterations for this constraint; 0 is the
    /// system's default. A rope's links ask for more (docs/PHYSICS.md →
    /// "Ropes and cables").
    velocity_steps: u32 = 0,
    position_steps: u32 = 0,
    /// World space, on body 1 (the target): a distance joint's far end.
    point1: [4]f32 = .{ 0, 0, 0, 0 },
    /// World space, on body 2 (the entity): the anchor.
    point2: [4]f32 = .{ 0, 0, 0, 0 },
    axis: [4]f32 = .{ 0, 1, 0, 0 },
    normal: [4]f32 = .{ 1, 0, 0, 0 },
    limit_min: f32 = 0,
    limit_max: f32 = 0,
    cone_angle: f32 = 0,
    spring_frequency: f32 = 0,
    spring_damping: f32 = 0,
    motor_target: f32 = 0,
    motor_max_force: f32 = 0,
    friction: f32 = 0,
};

/// One joint of a body made from a skeleton, in WORLD space
/// (`JPC_ZG_LimbDesc`): body 1's frame stands in the middle of what the joint
/// allows, body 2's as it lies now.
pub const LimbDesc = extern struct {
    /// Where the two parts are held together.
    point: [4]f32 = .{ 0, 0, 0, 0 },
    along1: [4]f32 = .{ 0, 1, 0, 0 },
    across1: [4]f32 = .{ 1, 0, 0, 0 },
    along2: [4]f32 = .{ 0, 1, 0, 0 },
    across2: [4]f32 = .{ 1, 0, 0, 0 },
    /// Half the range about `across`, and half the one toward it, radians.
    bend: f32 = 0,
    side: f32 = 0,
    twist_min: f32 = 0,
    twist_max: f32 = 0,
    /// Newton-metres its own stiffness holds back.
    friction: f32 = 0,
    velocity_steps: u32 = 0,
    position_steps: u32 = 0,
    reserved: u32 = 0,
};

/// One wheel in the body's LOCAL space (`JPC_ZG_WheelDesc`).
pub const WheelDesc = extern struct {
    position: [4]f32 = .{ 0, 0, 0, 0 },
    radius: f32 = 0.3,
    width: f32 = 0.1,
    suspension_min: f32 = 0.3,
    suspension_max: f32 = 0.5,
    spring_frequency: f32 = 1.5,
    spring_damping: f32 = 0.5,
    max_steer: f32 = 0,
    max_brake_torque: f32 = 1500,
    max_handbrake_torque: f32 = 0,
    /// Tracked: 0 the left track, 1 the right.
    track: u32 = 0,
    reserved: [2]u32 = .{ 0, 0 },
};

/// The wheels that share an axle (`JPC_ZG_AxleDesc`); -1 is no wheel there.
pub const AxleDesc = extern struct {
    left: i32 = -1,
    right: i32 = -1,
    driven: u32 = 0,
    reserved: u32 = 0,
};

pub const max_wheels = 8;

/// A vehicle (`JPC_ZG_VehicleDesc`).
pub const VehicleDesc = extern struct {
    up: [4]f32 = .{ 0, 1, 0, 0 },
    forward: [4]f32 = .{ 0, 0, -1, 0 },
    max_engine_torque: f32 = 500,
    max_rpm: f32 = 6000,
    max_pitch_roll: f32 = std.math.pi,
    anti_roll: f32 = 1000,
    /// 0 car, 1 motorcycle, 2 tracked (`components.vehicle.Layout`).
    layout: u32 = 0,
    wheel_count: u32 = 0,
    axle_count: u32 = 0,
    /// The most a motorcycle leans, radians.
    max_lean: f32 = 0,
    wheels: [max_wheels]WheelDesc = @splat(.{}),
    axles: [max_wheels]AxleDesc = @splat(.{}),
};

/// What pulls one body to a place and a turn in the world, by springs with an
/// end to their strength (`JPC_ZG_PullDesc`).
pub const PullDesc = extern struct {
    /// Where its centre of mass is wanted, and its rotation (x, y, z, w).
    at: [4]f32 = .{ 0, 0, 0, 0 },
    turn: [4]f32 = .{ 0, 0, 0, 1 },
    /// N for each metre it is off and N s for each metre a second; 0 lets go.
    stiffness: f32 = 0,
    damping: f32 = 0,
    /// The most force along the ground and up or down, N.
    most_side: f32 = 0,
    most_up: f32 = 0,
    /// N m for each radian, N m s for each radian a second, the most N m.
    turn_stiffness: f32 = 0,
    turn_damping: f32 = 0,
    most_turn: f32 = 0,
    reserved: u32 = 0,
};

/// One hit returned by a multi-hit raycast or shape cast (`JPC_ZG_QueryHit`).
pub const QueryHit = extern struct {
    body_id: u32 = 0,
    point: [3]f32 = .{ 0, 0, 0 },
    normal: [3]f32 = .{ 0, 1, 0 },
    distance: f32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(JointDesc) == 116);
    std.debug.assert(@sizeOf(LimbDesc) == 112);
    std.debug.assert(@sizeOf(PullDesc) == 64);
    std.debug.assert(@sizeOf(WheelDesc) == 64);
    std.debug.assert(@sizeOf(AxleDesc) == 16);
    std.debug.assert(@sizeOf(VehicleDesc) == 704);
    std.debug.assert(@sizeOf(QueryHit) == 32);
}

pub extern fn JPC_ZG_LayoutSizes(out_joint: *u32, out_wheel: *u32, out_vehicle: *u32) void;
pub extern fn JPC_ZG_QueryHitSize() u32;
pub extern fn JPC_ZG_LimbDescSize() u32;
pub extern fn JPC_ZG_PullDescSize() u32;

/// `body1` is the joint's target (null: the world), `body2` the entity carrying
/// it — so a hinge's angle and a slider's position are the entity's motion.
pub extern fn JPC_ZG_Joint_Create(system: *anyopaque, body1: ?*anyopaque, body2: *anyopaque, desc: *const JointDesc) ?*anyopaque;
pub extern fn JPC_ZG_Joint_Destroy(system: *anyopaque, constraint: *anyopaque) void;
pub extern fn JPC_ZG_Joint_SetMotor(system: *anyopaque, constraint: *anyopaque, motor: u32, target: f32) void;
pub extern fn JPC_ZG_Joint_SetEnabled(system: *anyopaque, constraint: *anyopaque, enabled: bool) void;
/// A distance joint's length range, changed in place (a winch).
pub extern fn JPC_ZG_Joint_SetDistance(system: *anyopaque, constraint: *anyopaque, min: f32, max: f32) void;
pub extern fn JPC_ZG_Joint_GetValue(constraint: *const anyopaque) f32;
pub extern fn JPC_ZG_Joint_GetPositionImpulse(constraint: *const anyopaque) f32;

/// Drive a hinge to `angle` (rad) or a cone to the body-space `orientation`
/// (x, y, z, w; the identity is the rest pose) with a position motor limited
/// to `max_torque` N m (docs/PHYSICS.md -> "Active ragdolls").
pub extern fn JPC_ZG_Joint_DriveToPose(system: *anyopaque, constraint: *anyopaque, angle: f32, orientation: *const [4]f32, max_torque: f32, frequency: f32, damping: f32) void;
/// The pose motor off again: the joint is free.
pub extern fn JPC_ZG_Joint_ReleasePose(system: *anyopaque, constraint: *anyopaque) void;

/// A joint of a body made from a skeleton; the calls above that take a joint
/// work on it as on a cone.
pub extern fn JPC_ZG_Limb_Create(system: *anyopaque, body1: *anyopaque, body2: *anyopaque, desc: *const LimbDesc) ?*anyopaque;
pub extern fn JPC_ZG_Limb_SetFriction(constraint: *anyopaque, torque: f32) void;
/// Pull it toward the body-space `orientation` with `stiffness` N m a radian
/// and `damping` N m s a radian, up to `max_torque` N m (0: any), its goal put
/// `ahead` by a turn in the space of the part above; a stiffness of 0 lets go.
pub extern fn JPC_ZG_Limb_Drive(constraint: *anyopaque, orientation: *const [4]f32, ahead: *const [4]f32, stiffness: f32, damping: f32, max_torque: f32) void;
/// A pull on `body`, which does nothing before `JPC_ZG_Pull_Drive`;
/// `JPC_ZG_Joint_Destroy` takes it out.
pub extern fn JPC_ZG_Pull_Create(system: *anyopaque, body: *anyopaque) ?*anyopaque;
pub extern fn JPC_ZG_Pull_Drive(constraint: *anyopaque, desc: *const PullDesc) void;
/// How far it may bend from now on: half ranges and the twist, radians.
pub extern fn JPC_ZG_Limb_SetRange(constraint: *anyopaque, bend: f32, side: f32, twist_min: f32, twist_max: f32) void;
/// Where a sphere of `radius` (0: a ray) moving along `direction` first meets
/// one shape standing at a place, with no body of it in the world.
pub extern fn JPC_ZG_Shape_Cast(
    shape: *const anyopaque,
    position: *const [3]f32,
    rotation: *const [4]f32,
    origin: *const [3]f32,
    direction: *const [3]f32,
    radius: f32,
    out_fraction: *f32,
    out_point: *[3]f32,
    out_normal: *[3]f32,
) bool;
/// Room for the pairs of parts of two different bodies that one step looks at:
/// how many it still takes, and how many it passed over since there was none left.
pub const Crowd = extern struct { left: u32 = 0, passed_over: u32 = 0 };
/// Which parts of one body pass through each other: every pair collides until
/// told otherwise. The caller holds one reference and releases it. `crowd`
/// counts what is let through between two such bodies, and outlives them all.
pub extern fn JPC_ZG_PartGroup_Create(parts: u32, crowd: *Crowd) *zphy.GroupFilter;
pub extern fn JPC_ZG_PartGroup_SetCollide(group: *zphy.GroupFilter, first: u32, second: u32, collide: bool) void;
pub extern fn JPC_ZG_PartGroup_Release(group: *zphy.GroupFilter) void;

/// The simulation's whole state as bytes (Jolt's `SaveState`, everything):
/// answers the size, and copies only when `capacity` holds it all.
pub extern fn JPC_ZG_System_SaveState(system: *const anyopaque, out_data: ?[*]u8, capacity: u32) u32;
/// Back to a saved state; false when the body set is not the one saved.
pub extern fn JPC_ZG_System_RestoreState(system: *anyopaque, data: [*]const u8, size: u32) bool;
/// How many contacts the step that runs has taken in so far: for the listener.
pub extern fn JPC_ZG_System_ContactCount(system: *const anyopaque) u32;
/// What nothing stands in of the two tables Jolt keeps its contacts in, one of
/// this step and one of the last. Of each: the rest of its entries, which are
/// written before they are read, and the ends of its two lists of buckets, where
/// every byte is 0xff (`idleIsBuckets`). Between two steps.
pub extern fn JPC_ZG_System_IdleRoom(system: *const anyopaque, out_starts: *[idle_stretches][*]const u8, out_lens: *[idle_stretches]u32) void;
pub const idle_stretches = 6;
pub fn idleIsBuckets(index: usize) bool {
    return index % 3 != 0;
}
/// A `CharacterVirtual`'s own state, which the system's does not include.
pub extern fn JPC_ZG_Character_SaveState(character: *const anyopaque, out_data: ?[*]u8, capacity: u32) u32;
pub extern fn JPC_ZG_Character_RestoreState(character: *anyopaque, data: [*]const u8, size: u32) bool;
/// One body's own state: its place, speeds and forces, and how long it has lain
/// still, but not whether it sleeps. It is put back where it has not moved since.
pub extern fn JPC_ZG_Body_SaveState(body: *const zphy.Body, out_data: ?[*]u8, capacity: u32) u32;
pub extern fn JPC_ZG_Body_RestoreState(body: *zphy.Body, data: [*]const u8, size: u32) bool;
/// Destroy a body and have its slot forget it, so the next body made gets the
/// ID it would have got without this one. The last body made goes first.
pub extern fn JPC_ZG_Body_Unmake(system: *anyopaque, body_id: u32) void;

pub extern fn JPC_ZG_Body_ApplyBuoyancy(
    system: *anyopaque,
    body_id: u32,
    surface: *const [3]f32,
    normal: *const [3]f32,
    buoyancy: f32,
    linear_drag: f32,
    angular_drag: f32,
    flow: *const [3]f32,
    gravity: *const [3]f32,
    delta_time: f32,
) bool;

pub extern fn JPC_ZG_Vehicle_Create(system: *anyopaque, body: *anyopaque, desc: *const VehicleDesc, object_layer: u16) ?*anyopaque;
pub extern fn JPC_ZG_Vehicle_Destroy(system: *anyopaque, vehicle: *anyopaque) void;
pub extern fn JPC_ZG_Vehicle_SetInput(system: *anyopaque, vehicle: *anyopaque, forward: f32, right: f32, brake: f32, handbrake: f32) void;
/// The same for a tracked vehicle: how fast each track turns for `forward`,
/// never 0.
pub extern fn JPC_ZG_Vehicle_SetTrackInput(system: *anyopaque, vehicle: *anyopaque, forward: f32, left_ratio: f32, right_ratio: f32, brake: f32) void;
pub extern fn JPC_ZG_Vehicle_GetWheel(vehicle: *const anyopaque, index: u32, out_position: *[3]f32, out_rotation: *[4]f32) void;
pub extern fn JPC_ZG_Vehicle_WheelsInContact(vehicle: *const anyopaque) u32;
pub extern fn JPC_ZG_Vehicle_GetEngineRPM(vehicle: *const anyopaque) f32;
pub extern fn JPC_ZG_Vehicle_GetGear(vehicle: *const anyopaque) i32;

/// Recompute mass + inertia for a dynamic body after `RigidBody.mass` changes.
pub extern fn JPC_ZG_Body_SetMass(system: *anyopaque, body_id: u32, mass: f32) void;
/// Toggle continuous collision detection (`linear_cast` vs `discrete`) on a dynamic body.
pub extern fn JPC_ZG_Body_SetMotionQuality(system: *anyopaque, body_id: u32, linear_cast: bool) void;

/// Validation callback invoked by Jolt's `CharacterVirtual` before colliding with a body.
pub const CharValidateFn = *const fn (ctx: ?*anyopaque, body_id: u32, char_pos: *const [3]f32, char_vel: *const [3]f32) callconv(.c) bool;
pub extern fn JPC_ZG_Character_SetValidateCallback(character: *anyopaque, cb: CharValidateFn, ctx: ?*anyopaque) ?*anyopaque;
pub extern fn JPC_ZG_Character_DestroyListener(character: ?*anyopaque, listener: ?*anyopaque) void;
/// Two triangle shapes that meet pass through each other (Jolt cannot test
/// them) instead of failing an assertion in a Debug build.
pub extern fn JPC_ZG_AllowMeshPairs() void;
/// A height field shape from 16-bit samples (`physics/jolt_height_field.zig`),
/// left open in squares of it (each a first column, a first row and the quads a
/// side), or null when Jolt refuses it; one reference, the caller's.
pub extern fn JPC_ZG_HeightField_Create(map: *const anyopaque, line: *const fn (map: *const anyopaque, row: u32, out: [*]f32) callconv(.c) void, side: u32, square: u32, block_size: u32, bits_per_sample: u32, offset: *const [3]f32, scale: *const [3]f32, openings: ?[*]const [3]u32, opening_count: u32, sunk: f32) ?*anyopaque;
/// A mesh of ground other meshes may go on from (`physics/jolt_ground_mesh.zig`):
/// `marks` has a byte a triangle (`physics/ground_border.zig`), or is null. Null
/// when Jolt refuses it; one reference, the caller's.
pub extern fn JPC_ZG_GroundMesh_Create(vertices: *const anyopaque, vertex_count: u32, vertex_size: u32, indices: [*]const u32, index_count: u32, marks: ?[*]const u8) ?*anyopaque;
/// Have the marks of such meshes read, once Jolt is up.
pub extern fn JPC_ZG_GroundMesh_Init() void;
/// The bytes a shape holds, by Jolt's own count.
pub extern fn JPC_ZG_Shape_SizeBytes(shape: ?*const anyopaque) u64;
/// Whether a body of `broad_phase_layer` touches the box from `min` to `max`,
/// grown by `margin`, within the next `dt` seconds at the speed it has.
pub extern fn JPC_ZG_System_MovingInBox(system: *const anyopaque, broad_phase_layer: u8, min: *const [3]f32, max: *const [3]f32, dt: f32, margin: f32) bool;
/// The box every dynamic body is in over the next `dt` seconds (low corner, high
/// corner): how many there are, `most` of them written.
pub extern fn JPC_ZG_System_MovingBoxes(system: *const anyopaque, dt: f32, out_boxes: [*][6]f32, most: u32) u32;
/// Wake what sleeps in a box.
pub extern fn JPC_ZG_System_WakeInBox(system: *anyopaque, broad_phase_layer: u8, min: *const [3]f32, max: *const [3]f32) void;
pub extern fn JPC_ZG_MoverSize() u32;
/// Every dynamic body that is awake and every driven one that is no sensor, by number, with
/// the box it is in over the next `dt` seconds: how many there are, `most` of them written.
pub extern fn JPC_ZG_System_Movers(system: *const anyopaque, dt: f32, out_movers: [*]types.Mover, most: u32) u32;
/// One dynamic body that wakes, as it was while it slept: where it is, with no box and no
/// speed. False when there is none of that number.
pub extern fn JPC_ZG_Body_Note(system: *const anyopaque, who: u32, out_mover: *types.Mover) bool;
/// Have a body stay where it is through the next step.
pub extern fn JPC_ZG_Body_Hold(system: *anyopaque, mover: *const types.Mover) void;
/// Have a body be again what `kept` says it was before the step.
pub extern fn JPC_ZG_Body_PutBack(system: *anyopaque, mover: *const types.Mover) void;

/// What a query asks of a shape where a body of it would be, standing or not
/// (`physics/ground_question.zig`). A share is of the way `along`.
pub extern fn JPC_ZG_Shape_CastRay(shape: *const anyopaque, position: *const [3]f32, rotation: *const [4]f32, from: *const [3]f32, along: *const [3]f32, min_width: f32, io_share: *f32, out_normal: *[3]f32) bool;
pub extern fn JPC_ZG_Shape_CastRayAll(shape: *const anyopaque, position: *const [3]f32, rotation: *const [4]f32, from: *const [3]f32, along: *const [3]f32, out_hits: [*]QueryHit, most: u32) u32;
pub extern fn JPC_ZG_Shape_CastSphere(shape: *const anyopaque, position: *const [3]f32, rotation: *const [4]f32, from: *const [3]f32, radius: f32, along: *const [3]f32, io_left: *f32, out_hit: *QueryHit) bool;
pub extern fn JPC_ZG_Shape_Touches(shape: *const anyopaque, position: *const [3]f32, rotation: *const [4]f32, center: *const [3]f32, radius: f32, half_extents: ?*const [3]f32, turn: ?*const [4]f32) bool;
pub extern fn JPC_ZG_GrownSize() u32;
/// Things that grow as one shape (`physics/jolt_growth.zig`), or null when Jolt
/// refuses one of them; one reference, the caller's.
pub extern fn JPC_ZG_Growth_Create(forms: *const anyopaque, form_count: u32, things: [*]const growth.Thing, count: u32) ?*anyopaque;
/// Tell a shape how many references it has (`jolt_hold.zig`).
pub extern fn JPC_ZG_Shape_SetRefCount(shape: *const anyopaque, count: u32) void;
/// The same for the one material every character has a reference to.
pub extern fn JPC_ZG_DefaultMaterial_SetRefCount(count: u32) void;
/// The slope limit (radians) and the mass of a character that already exists.
pub extern fn JPC_ZG_Character_SetTuning(character: *anyopaque, max_slope: f32, mass: f32) void;
/// Another capsule for a character where it stands; false (and nothing changed)
/// when it would be more than `max_penetration` metres inside something solid.
/// A negative `max_penetration` swaps without looking.
pub extern fn JPC_ZG_Character_SetShape(character: *anyopaque, shape: *const anyopaque, max_penetration: f32, object_layer_filter: ?*const anyopaque, body_filter: ?*const anyopaque) bool;
pub extern fn JPC_ZG_Character_GetGround(character: *const anyopaque, out_body_id: *u32, out_normal: *[3]f32) bool;
pub extern fn JPC_ZG_Character_GetWall(character: *const anyopaque, max_slope_cos: f32, out_body_id: *u32, out_normal: *[3]f32) bool;

/// Body filter callback used by spatial queries (`raycastAll`, `sphereCast`, `overlapSphere`, `overlapBox`).
pub const BodyAcceptFn = *const fn (ctx: ?*anyopaque, body_id: u32, object_layer: u16, is_sensor: bool) callconv(.c) bool;
pub extern fn JPC_ZG_Query_RaycastAll(
    system: *const anyopaque,
    origin: *const [3]f32,
    direction: *const [3]f32,
    max_distance: f32,
    accept: ?BodyAcceptFn,
    ctx: ?*anyopaque,
    out_hits: [*]QueryHit,
    max_hits: u32,
) u32;
/// `out_left` is how near the hit is by Jolt's own order: its share of the way, or less
/// than nothing for a sphere that is in something from the start, the deeper the less.
pub extern fn JPC_ZG_Query_SphereCast(
    system: *const anyopaque,
    origin: *const [3]f32,
    radius: f32,
    direction: *const [3]f32,
    max_distance: f32,
    accept: ?BodyAcceptFn,
    ctx: ?*anyopaque,
    out_hit: *QueryHit,
    out_left: *f32,
) bool;
pub extern fn JPC_ZG_Query_OverlapSphere(
    system: *const anyopaque,
    center: *const [3]f32,
    radius: f32,
    accept: ?BodyAcceptFn,
    ctx: ?*anyopaque,
    out_body_ids: [*]u32,
    max_bodies: u32,
) u32;
pub extern fn JPC_ZG_Query_OverlapBox(
    system: *const anyopaque,
    center: *const [3]f32,
    half_extents: *const [3]f32,
    rotation: *const [4]f32,
    accept: ?BodyAcceptFn,
    ctx: ?*anyopaque,
    out_body_ids: [*]u32,
    max_bodies: u32,
) u32;

/// The glue's structs as the C compiler laid them out, against the Zig mirrors
/// above. Called from `JoltWorld.create`, next to the other two layout checks.
pub fn assertLayout() error{PhysicsInitFailed}!void {
    var joint: u32 = 0;
    var wheel: u32 = 0;
    var vehicle: u32 = 0;
    JPC_ZG_LayoutSizes(&joint, &wheel, &vehicle);
    const query_hit = JPC_ZG_QueryHitSize();
    const limb = JPC_ZG_LimbDescSize();
    const pull = JPC_ZG_PullDescSize();
    const grown = JPC_ZG_GrownSize();
    const mover = JPC_ZG_MoverSize();
    if (joint == @sizeOf(JointDesc) and wheel == @sizeOf(WheelDesc) and vehicle == @sizeOf(VehicleDesc) and query_hit == @sizeOf(QueryHit) and limb == @sizeOf(LimbDesc) and pull == @sizeOf(PullDesc) and grown == @sizeOf(growth.Thing) and mover == @sizeOf(types.Mover)) return;
    log.err(
        "zigame's Jolt glue: C lays out JointDesc/WheelDesc/VehicleDesc/QueryHit/LimbDesc/PullDesc/Grown/Mover as {d}/{d}/{d}/{d}/{d}/{d}/{d}/{d} bytes, Zig as {d}/{d}/{d}/{d}/{d}/{d}/{d}/{d} (vendor/zphysics/PORTING.md)",
        .{ joint, wheel, vehicle, query_hit, limb, pull, grown, mover, @sizeOf(JointDesc), @sizeOf(WheelDesc), @sizeOf(VehicleDesc), @sizeOf(QueryHit), @sizeOf(LimbDesc), @sizeOf(PullDesc), @sizeOf(growth.Thing), @sizeOf(types.Mover) },
    );
    return error.PhysicsInitFailed;
}

test "the glue's structs are laid out the same in C and in Zig" {
    try assertLayout();
}
