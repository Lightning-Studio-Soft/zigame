//! **A character that stands by its own strength** (docs/PHYSICS.md → "Standing
//! by its own strength"): an `ActiveRagdoll` beside its `Ragdoll`. Every part
//! of it is a body then. Its joints are motors that follow what its clips do,
//! as hard as `strength`; its pelvis is pulled to where the clips have it, as
//! hard as `balance`. So a shove moves it, a crate it walks into gives way or
//! doesn't, a weak one sags, and what comes of all that is what is drawn.
//!
//! **Its capsule still says where it is.** The body goes with it in the same
//! step, whatever that does (a dash, a stair, a jump): what moves the capsule
//! are the character's own legs, and nobody is thrown by those. Only what
//! touches the body itself, or pushes it, moves it from there.
//!
//! **It falls** when it can't be held up any more: when the point it would come
//! to a stop over (where its mass is, and as far again as it goes with the
//! speed it has: the extrapolated centre of mass of the literature on balance)
//! is too far from its feet, when its pelvis has sunk, when it has tipped over,
//! or when it is too weak for its own weight. With `balance` at 1 that is a push
//! of about 2 m/s for its whole weight, on a person: what `Ragdoll.knock_down`
//! is on one without bodies.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const library_mod = @import("../animation/library.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const active_ragdoll = @import("active_ragdoll.zig");
const body_plan = @import("body_plan.zig");
const glue = @import("jolt_glue.zig");
const jolt_loose = @import("jolt_loose.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_world = @import("jolt_world.zig");

const rocking = @import("ragdoll_rocking.zig");

const World = world_mod.World;
const Vec = math.Vec;
const Quat = math.Quat;
const Frame = body_plan.Frame;
const Place = body_plan.Place;
const JoltWorld = jolt_world.JoltWorld;
const Library = library_mod.Library;
const ActiveRagdoll = components.ActiveRagdoll;
const Ragdoll = components.Ragdoll;
const Record = jolt_skeletons.Record;
const max_parts = body_plan.max_parts;

const standard_gravity: f32 = 9.81;

/// How it is pulled to its place, for each kilogram: the box doll's own.
const gains = active_ragdoll.default_gains;
/// The most a joint pulls at `strength` 1, in what it takes to hold up all that
/// hangs from it; `ActiveRagdoll.max_torque` where that is more.
const holds: f32 = 4;
/// A joint a clip turns faster than this, radians a second, was cut to another
/// pose: its motor takes it there at its own pace. A pelvis that goes faster
/// than this, in its own heights a second, was put somewhere else (a walk that
/// snaps back as it loops): the body goes along.
const cut_speed: f32 = 32;
const snap_speed: f32 = 20;
/// No joint is softer than what lets its limb hang this far down from level,
/// radians.
const gives: f32 = 0.08;
/// The farthest a goal is put ahead of a limb that swings, radians. One so fast
/// that it would be farther is held stiffer.
const most_ahead: f32 = 1.2;
/// Up and down, the pull on the pelvis has this many times the body's weight in
/// it at `strength` 1.
const carries: f32 = 1.5;
/// The turn of the pelvis is pulled no harder than at this much, radians, off.
const most_tilt_pull: f32 = 0.7;
/// Legs weaker than this don't hold it up, not even straight ones, which would
/// stand on their bones: it goes down.
const knees_hold: f32 = 0.25;
/// It falls when the point it comes to a stop over is this far from where the
/// clips have it, in heights of its pelvis…
const leans_over: f32 = 0.6;
/// …or when its pelvis is this much of its height too low, or tipped by this,
/// radians, for so long, seconds.
const sinks_by: f32 = 0.4;
const tips_by: f32 = 1.05;
const gone_after: f32 = 0.1;

/// How one character stands by its strength.
pub const Standing = struct {
    /// What pulls its pelvis to the clips.
    pull: ?*anyopaque = null,
    /// Where the clips had the parts, in the world, at the last step.
    clips: [max_parts]Place = @splat(.{}),
    /// How fast they went there, and what the parts have of that so far.
    went: Speeds = .{},
    /// The pull of this step, but for how the capsule goes in it, and how fast
    /// what is pulled to goes.
    wanted: glue.PullDesc = .{},
    wanted_speed: Vec = math.vec3_zero,
    /// Where its carrier was after the last step, and how fast it went.
    stood: Vec = math.vec3_zero,
    going: Vec = math.vec3_zero,
    /// Where the middle of its mass is to be by the end of this step, and how
    /// fast it goes there.
    middle: Vec = math.vec3_zero,
    middle_speed: Vec = math.vec3_zero,
    /// From there to the point it would come to a stop over.
    leans: Vec = math.vec3_zero,
    /// Seconds it has been too low, tipped over or too weak.
    gone: f32 = 0,
};

/// The strength `record` stands by, on it or on what carries it.
pub fn strengthOf(world: *const World, record: *const Record) ?*const ActiveRagdoll {
    return world.getComponent(record.entity, ActiveRagdoll) orelse world.getComponent(record.carrier, ActiveRagdoll);
}

/// `ActiveRagdoll.limp` lays it down, and gets it up when it is off again.
pub fn mindLimp(world: *const World, record: *Record, ragdoll: *Ragdoll) void {
    // After the film.
    if (ragdoll.heldAs() != .free) return;
    const active = strengthOf(world, record);
    if (active != null and active.?.limp) {
        if (ragdoll.state != .limp) ragdoll.fall();
        record.held_down = true;
    } else if (record.held_down) {
        record.held_down = false;
        if (ragdoll.state == .limp) ragdoll.rise();
    }
}

/// At the start of a step: it has its bodies, and each knows where the clips
/// want it. False for one that doesn't stand by its strength.
pub fn prepare(self: *JoltWorld, world: *World, library: *Library, record: *Record, ragdoll: *const Ragdoll) bool {
    const active = strengthOf(world, record) orelse {
        if (record.mode == .standing) letGo(self, world, record);
        return false;
    };
    const loaded = library.get(body_sample.meshOf(world, record.entity) orelse return false) orelse return false;
    const plan = &record.entry.plan;
    const standing = &record.standing;
    // What its clips move passes through itself, as it does in the clips. Only
    // what hangs loose meets the rest of it.
    if (jolt_loose.readNames(record, ragdoll, &loaded.model) and record.mode == .standing) {
        jolt_skeletons.keepApart(record, &record.places, record.loose.wanted);
        const bodies = self.system.getBodyInterfaceMut();
        for (record.parts[0..record.count], 0..) |part, index| {
            bodies.setObjectLayer(part.id, jolt_world.ObjectLayer.pack(jolt_skeletons.standingLayer(record, index), record.layer));
        }
    }
    const frame = Frame.of(world_matrices.worldOf(world, record.entity));
    const leapt = jolt_skeletons.leapt(record);
    const starts = record.mode != .standing;
    if (starts) {
        // One pose has no speed: it begins in the next step.
        if (record.looks < 2) return true;
        jolt_skeletons.dropBodies(self, record);
        record.mode = .animated;
        makeBodies(self, record, ragdoll, if (leapt) null else &record.earlier) catch |err| {
            jolt_skeletons.dropBodies(self, record);
            record.standing = .{};
            record.crowded = jolt_skeletons.crowded_steps;
            jolt_skeletons.sayNoBodies(self, record, "it doesn't stand by its strength", err);
            return false;
        };
        record.mode = .standing;
        record.rock = .{};
        record.places = record.drawn;
        standing.* = .{
            .pull = standing.pull,
            .stood = jolt_skeletons.carrierAt(world, record),
            .going = if (leapt) math.vec3_zero else (frame.at - record.frame.at) / math.splat3(jolt_skeletons.step_seconds),
        };
    } else if (leapt) {
        jolt_loose.carry(self, record);
        standing.stood = jolt_skeletons.carrierAt(world, record);
        standing.going = math.vec3_zero;
    }

    const under = body_sample.placesOf(library.frameAllocator(), world, record.entity, loaded, record.entry, .underneath) orelse return true;
    var clips: [max_parts]Place = @splat(.{});
    for (0..plan.count) |index| clips[index] = frame.place(under[index]);
    // What it does so far: as made, what its clips did; put somewhere else,
    // nothing.
    if (starts or leapt) {
        standing.clips = if (leapt) clips else record.earlier;
        standing.went = speedsBetween(plan, record.scale, &standing.clips, &clips);
    }
    drive(self, record, active, &clips);
    standing.clips = clips;
    return true;
}

fn makeBodies(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll, before: ?*const [max_parts]Place) !void {
    try jolt_skeletons.makeBodies(self, record, ragdoll, &record.drawn, before, record.entry.plan.every(), .standing);
    record.standing.pull = glue.JPC_ZG_Pull_Create(@ptrCast(self.system), @ptrCast(record.parts[0].body)) orelse return error.OutOfMemory;
    for (record.joints[0..record.count]) |joint| if (joint) |limb| glue.JPC_ZG_Limb_SetFriction(limb, 0);
    for (record.parts[0..record.count]) |part| {
        const motion = part.body.getMotionPropertiesMut();
        motion.setLinearDamping(0);
        motion.setAngularDamping(0);
    }
}

/// How each part moves: its middle's speed and its spin, in the world.
pub const Speeds = struct {
    middle: [max_parts]Vec = @splat(math.vec3_zero),
    spin: [max_parts]Vec = @splat(math.vec3_zero),
};

/// How the parts moved from `before` to `now`, one step.
fn speedsBetween(plan: *const body_plan.Plan, scale: f32, before: []const Place, now: []const Place) Speeds {
    var out: Speeds = .{};
    const over = math.splat3(1 / jolt_skeletons.step_seconds);
    for (plan.list(), 0..) |*part, index| {
        const middle = part.middle * math.splat3(scale);
        out.middle[index] = (now[index].point(middle) - before[index].point(middle)) * over;
        out.spin[index] = rocking.turnBetween(before[index].turn, now[index].turn) * over;
    }
    return out;
}

/// Have every part go by the end of the step to where the clips have it now.
/// They move on after it: the body is a sixtieth of a second behind them, and
/// where the capsule is.
///
/// **What its clips do takes no catching up with.** A motor pulls only once a
/// limb is behind, and a fox's hind foot was 20 cm late in a walk. So each part
/// gains the speed its clip gains, as far as the character is strong; a motor
/// brings back what something else moved. It slows a limb as if its goal stood
/// still, so its goal is put ahead by what that takes.
///
/// It doesn't guess where the clips go next: at each corner of a clip the guess
/// is wrong, and a small creature's legs, which turn one six times a second,
/// were never back from the last one before the next.
fn drive(self: *JoltWorld, record: *Record, active: *const ActiveRagdoll, clips: *const [max_parts]Place) void {
    const plan = &record.entry.plan;
    const standing = &record.standing;
    const step = jolt_skeletons.step_seconds;
    const strength = @max(active.strength, 0);
    const balance = @max(active.balance, 0);
    const omega = std.math.tau * std.math.clamp(active.frequency, 0.1, 30);
    var goes = speedsBetween(plan, record.scale, &standing.clips, clips);
    if (math.length3(goes.middle[0] - standing.going)[0] > snap_speed * record.entry.height * record.scale) {
        const leaps = goes.middle[0] - standing.went.middle[0];
        shift(self, record, leaps * math.splat3(step));
        for (goes.middle[0..plan.count]) |*each| each.* -= leaps;
    }
    if (isCut(plan, &goes)) goes = standing.went;
    // What it carries of its own weight is not left to its joints to hold.
    const lift = @min(strength, 1) * @min(balance, 1);

    var mass: f32 = 0;
    var middle = math.vec3_zero;
    var speed = math.vec3_zero;
    for (plan.list(), 0..) |*part, index| {
        const weight = part.mass * record.heavier;
        mass += weight;
        middle += clips[index].point(part.middle * math.splat3(record.scale)) * math.splat3(weight);
        speed += goes.middle[index] * math.splat3(weight);

        const loose = record.loose.wanted.isSet(index);
        const body = record.parts[index].body;
        body.getMotionPropertiesMut().setGravityFactor(if (loose) 1 else 1 - lift);
        if (!loose) {
            const share = math.splat3(@min(strength, 1));
            const linear = jolt_skeletons.vecOf(body.getLinearVelocity()) + (goes.middle[index] - standing.went.middle[index]) * share;
            const angular = jolt_skeletons.vecOf(body.getAngularVelocity()) + (goes.spin[index] - standing.went.spin[index]) * share;
            jolt_skeletons.giveSpeeds(body, linear, angular);
        }
        const joint = record.joints[index] orelse continue;
        const now = relative(clips, plan, index);
        if (loose) {
            jolt_loose.holdJoint(record, index, now);
            continue;
        }
        const bulk = record.inertias[index];
        const spin = goes.spin[index] - goes.spin[part.above];
        const fast = math.length3(spin)[0];
        const quick = 2 * fast / most_ahead;
        const stiffness = @max(@max(bulk * omega * omega, standard_gravity * record.levers[index] / gives) * strength, bulk * quick * quick);
        const damping = 2 * @sqrt(stiffness * bulk);
        const most = strength * @max(active.max_torque, holds * record.weights[index]);
        const lead = spin * math.splat3(damping / @max(stiffness, 1e-6));
        const lanes: [4]f32 = now;
        const goal: [4]f32 = ahead(math.rotate(limb_ik.conjugate(clips[part.above].turn), lead));
        glue.JPC_ZG_Limb_Drive(joint, &lanes, &goal, stiffness, damping, most);
    }
    const share = math.splat3(1 / @max(mass, 1e-3));
    standing.middle_speed = speed * share;
    standing.middle = middle * share;

    const own = plan.parts[0].middle * math.splat3(record.scale);
    const bulk = record.inertias[0];
    const turn = goes.spin[0] * math.splat3(gains.upright_kd / gains.upright_kp);
    // The legs under it carry what its joints feel of its weight.
    const gravity = math.length3(self.gravity)[0];
    const carried = self.gravity * math.splat3(-(1 - lift) / (gains.hover_kp * @max(balance, 1e-3)));
    standing.wanted_speed = goes.middle[0];
    standing.went = goes;
    standing.wanted = .{
        .at = limb_ik.lanesOf(clips[0].point(own) + carried),
        .turn = math.qmul(clips[0].turn, ahead(turn)),
        .stiffness = mass * gains.hover_kp * balance,
        .damping = mass * gains.hover_kd * balance,
        .most_side = mass * gains.max_accel * balance,
        .most_up = mass * gravity * (carries * lift + 1 - lift),
        .turn_stiffness = bulk * gains.upright_kp * balance,
        .turn_damping = bulk * gains.upright_kd * balance,
        .most_turn = bulk * gains.upright_kp * most_tilt_pull * balance,
    };
}

/// Put all of it `by` farther, as fast as it goes.
fn shift(self: *JoltWorld, record: *Record, by: Vec) void {
    const bodies = self.system.getBodyInterfaceMut();
    for (record.parts[0..record.count], record.places[0..record.count]) |part, *place| {
        place.at += by;
        bodies.setPosition(part.id, laneless(place.at), .activate);
    }
    self.broad_phase_ready = false;
}

fn laneless(value: Vec) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

/// The turn a motor takes for `lead`: it goes by twice the sine of half of it.
fn ahead(lead: Vec) Quat {
    const length = math.length3(lead)[0];
    if (!(length > 1e-6)) return math.qidentity;
    return rocking.turnOf(lead * math.splat3(2 * std.math.asin(@min(length, most_ahead) / 2) / length));
}

/// Whether the clips went to another pose in this step instead of moving there.
fn isCut(plan: *const body_plan.Plan, goes: *const Speeds) bool {
    for (plan.list()[1..], 1..) |*part, index| {
        if (math.length3(goes.spin[index] - goes.spin[part.above])[0] > cut_speed) return true;
    }
    return false;
}

/// How part `index` is turned beside the one above it.
fn relative(places: *const [max_parts]Place, plan: *const body_plan.Plan, index: usize) Quat {
    return math.qmul(places[index].turn, limb_ik.conjugate(places[plan.parts[index].above].turn));
}

/// Before the solver, when its capsule has gone where it goes in this step: the
/// body goes along.
pub fn beforeStep(self: *JoltWorld, record: *Record, dt: f32) void {
    const world = self.skeletons.world orelse return;
    const active = strengthOf(world, record) orelse return;
    const standing = &record.standing;
    var at = jolt_skeletons.carrierAt(world, record);
    if (self.characters.getPtr(record.carrier)) |capsule| {
        const position = capsule.character.getPosition();
        at = math.vec3(@floatCast(position[0]), @floatCast(position[1]), @floatCast(position[2]));
    }
    const going = (at - standing.stood) / math.splat3(dt);
    const gained = going - standing.going;
    standing.stood = at;
    standing.going = going;
    standing.middle_speed += gained;
    standing.middle += going * math.splat3(dt);
    standing.wanted_speed += gained;
    if (standing.pull) |pull| {
        var wanted = standing.wanted;
        const lead = going * math.splat3(dt) + standing.wanted_speed * math.splat3(gains.hover_kd / gains.hover_kp);
        inline for (0..3) |axis| wanted.at[axis] += lead[axis];
        glue.JPC_ZG_Pull_Drive(pull, &wanted);
    }
    const bodies = self.system.getBodyInterfaceMut();
    const share = math.splat3(std.math.clamp(active.balance, 0, 1));
    for (record.parts[0..record.count], 0..) |part, index| {
        bodies.activate(part.id);
        // A loose limb is swung by what it hangs from.
        if (record.loose.wanted.isSet(index)) continue;
        jolt_skeletons.giveSpeeds(part.body, jolt_skeletons.vecOf(part.body.getLinearVelocity()) + gained * share, jolt_skeletons.vecOf(part.body.getAngularVelocity()));
        // What the clips do will hold it in the next step: that much it has.
        standing.went.middle[index] += gained * share;
    }
}

/// After a step of `dt`: how it stands is how it is drawn, and whether it still
/// does.
pub fn afterStep(self: *JoltWorld, world: *World, record: *Record, ragdoll: *Ragdoll, dt: f32) void {
    record.posed = null;
    jolt_skeletons.readPlaces(record);
    jolt_skeletons.letJointsIn(record, dt);
    jolt_skeletons.comeApart(record);
    var pose = body_pose.BodyPose{ .placed = 1 };
    jolt_skeletons.fillPose(record, world_matrices.worldOf(world, record.entity), &record.places, 1, &pose);
    world.setComponent(record.entity, body_pose.BodyPose, pose) catch {};

    const standing = &record.standing;
    const active = strengthOf(world, record) orelse return;
    standing.leans = leaning(self, record);
    const height = record.entry.height * record.scale;
    const wanted = standing.clips[0].at + standing.going * math.splat3(dt);
    const sunk = wanted[1] - record.places[0].at[1];
    const up = math.vec3(0, 1, 0);
    // Which way was up for the pelvis when it stood at rest, now and as the
    // clips have it.
    const tipped = limb_ik.angleBetween(math.rotate(record.places[0].turn, up), math.rotate(standing.clips[0].turn, up));
    const holds_up = active.strength >= knees_hold and sunk < sinks_by * height and tipped < tips_by;
    standing.gone = if (holds_up) 0 else standing.gone + dt;
    tell(world, record, wanted, height);
    if (!record.led and ragdoll.heldAs() == .free and (fallsAt(record, active, standing.leans) or standing.gone >= gone_after)) ragdoll.fall();
}

/// From where the clips have the middle of its mass to the point it would come
/// to a stop over, along the ground.
fn leaning(self: *const JoltWorld, record: *const Record) Vec {
    var mass: f32 = 0;
    var middle = math.vec3_zero;
    var speed = math.vec3_zero;
    for (record.entry.plan.list(), 0..) |*part, index| {
        const weight = math.splat3(part.mass * record.heavier);
        mass += part.mass * record.heavier;
        middle += record.places[index].point(part.middle * math.splat3(record.scale)) * weight;
        speed += jolt_skeletons.vecOf(record.parts[index].body.getLinearVelocity()) * weight;
    }
    const share = math.splat3(1 / @max(mass, 1e-3));
    const off = middle * share - record.standing.middle + (speed * share - record.standing.middle_speed) * math.splat3(stopsIn(self, record));
    return math.vec3(off[0], 0, off[2]);
}

/// How far it goes for each metre a second before it comes to a stop over its
/// feet, seconds: a body that stands is a pendulum on its head.
fn stopsIn(self: *const JoltWorld, record: *const Record) f32 {
    return @sqrt(@max(record.entry.height * record.scale, 0.01) / @max(math.length3(self.gravity)[0], 0.1));
}

fn fallsAt(record: *const Record, active: *const ActiveRagdoll, leans: Vec) bool {
    return math.length3(leans)[0] > leans_over * record.entry.height * record.scale * active.balance;
}

/// Whether the pushes that wait for the next step are more than a character
/// that stands by its strength can take. Null for one that doesn't.
pub fn fallsNow(self: *const JoltWorld, record: *const Record) ?bool {
    if (record.mode != .standing) return null;
    const active = strengthOf(self.skeletons.world orelse return null, record) orelse return null;
    var pushed = math.vec3_zero;
    for (record.pushes[0..record.push_count]) |push| pushed += push.impulse;
    const gained = pushed * math.splat3(stopsIn(self, record) / @max(record.entry.mass * record.heavier, 1e-3));
    return fallsAt(record, active, record.standing.leans + math.vec3(gained[0], 0, gained[2]));
}

/// What a script and the inspector read of it.
fn tell(world: *World, record: *const Record, wanted: Vec, height: f32) void {
    const entity = if (world.getComponent(record.entity, ActiveRagdoll) != null) record.entity else record.carrier;
    const active = world.getComponentMut(entity, ActiveRagdoll) orelse return;
    active.pelvis_height = height - (wanted[1] - record.places[0].at[1]);
    active.target = wanted;
    active.standing = math.length3(record.places[0].at - wanted)[0] < 0.15 * @max(height, 0.1);
}

/// It stands by its clips again.
fn letGo(self: *JoltWorld, world: *World, record: *Record) void {
    jolt_skeletons.dropBodies(self, record);
    record.mode = .animated;
    record.loose = .{};
    record.standing = .{};
    world.removeComponent(record.entity, body_pose.BodyPose);
}

test {
    _ = @import("jolt_standing_tests.zig");
}
