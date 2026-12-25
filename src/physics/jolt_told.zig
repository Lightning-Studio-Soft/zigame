//! **A character another machine moves** (docs/NETWORKING.md → "Characters
//! that fall"): on a client the host says who falls, where the pelvis goes and
//! how the joints that carry the body bend (the state of its `Ragdoll`, marked
//! `Led`), and this machine fills in the rest.
//!
//! **Falling.** The pelvis and the joints it is told of are bodies that go
//! where they are told. What hangs from them falls by itself, on the same
//! joints and onto the same ground. At rest the host tells of every joint, so
//! in the end it lies here as it lies there.
//!
//! **It never jumps.** Where it is drawn when it is first told of is not quite
//! where it is told to be: the clips of two machines are some milliseconds
//! apart, and a player's own character is ahead of what the host knew. That
//! much is added to what is told, and fades.
//!
//! **Getting up** is the same clip over the pose it is seen lying in, by the
//! host's clock: one that is behind it goes up to twice as fast.
//!
//! Nothing is decided here: no push made on this machine moves it, and no
//! field of it is written but by the end of the rise.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const library_mod = @import("../animation/library.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_plan = @import("body_plan.zig");
const getting_up = @import("getting_up.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_world = @import("jolt_world.zig");
const rocking = @import("ragdoll_rocking.zig");

const World = world_mod.World;
const Vec = math.Vec;
const Quat = math.Quat;
const Frame = body_plan.Frame;
const Place = body_plan.Place;
const PartSet = body_plan.PartSet;
const JoltWorld = jolt_world.JoltWorld;
const Library = library_mod.Library;
const Led = components.ragdoll_mod.Led;
const Ragdoll = components.Ragdoll;
const Record = jolt_skeletons.Record;
const max_parts = body_plan.max_parts;
const step_seconds = jolt_skeletons.step_seconds;

/// Seconds what it was drawn off takes to fade: another's character, a
/// player's own, which was further off, and when it is told of more joints.
const fades: f32 = 0.3;
const own_fades: f32 = 0.5;
const joins: f32 = 0.4;
/// And after some words of the host were lost.
const catches_up: f32 = 0.2;
/// The host is through with the rise: what is left of it here is over in this
/// many seconds.
const last_bit: f32 = 0.25;
/// How many times as fast as the host's a rise goes to come up with it.
const hurries: f32 = 2;
/// Nothing is thrown so fast, m/s: a word that says so moves the body, and nothing in
/// it is pulled along.
const fastest: f32 = 100;
/// Metres it is brought over a while to where it is told to be: from farther off
/// it is there at once, as all a client draws (`Options.correction_jump`): one put
/// elsewhere and told to fall in the same tick falls there.
const farthest: f32 = 3;
/// Steps with no word of a fall that goes on, after which this machine lets it
/// all fall by itself.
const patience: u8 = 4;

/// What is kept of one that is told what to do.
pub const Told = struct {
    /// The parts that go where they are told.
    known: PartSet = .empty,
    /// From the origin of the part above to each part's own, as that is turned.
    reach: [max_parts]Vec = @splat(math.vec3_zero),
    /// What is added to what is told: to the pelvis in the world, to every
    /// known joint as it bends.
    off: Vec = math.vec3_zero,
    turned: [max_parts]Quat = @splat(math.qidentity),
    /// Seconds since that was set, and until nothing is left of it.
    since: f32 = 0,
    takes: f32 = 0,
    /// `Ragdoll.time` as it was last told, and the steps since that was new.
    time: f32 = 0,
    quiet: u8 = 0,
    /// Where the pelvis was last told to be, and how fast it went there, m/s.
    at: Vec = math.vec3_zero,
    goes: Vec = math.vec3_zero,
    /// On its way up: how far its carrier took it along before it was told so.
    went: Vec = math.vec3_zero,
    /// `Ragdoll.puts` as it was last told.
    puts: u8 = 0,
    /// How far into the rise what is shown is, seconds, and how much of the way
    /// from the pose it lay in to the clip's is behind it, 0 to 1.
    clock: f32 = 0,
    into: f32 = 0,
    /// How many times as fast as the host's it goes at most.
    pace: f32 = hurries,
    /// It has no bodies to fall with: said once.
    refused: bool = false,

    fn left(self: *const Told) f32 {
        return if (self.takes > 0) 1 - getting_up.smooth(self.since / self.takes) else 0;
    }
};

/// From this step on another machine says what `record` does (`told`), or none
/// does any more. What it is doing goes on from where it is.
pub fn changeHands(self: *JoltWorld, world: *const World, record: *Record, ragdoll: *Ragdoll, told: bool) void {
    const held = record.told;
    record.told = .{ .at = body_plan.held(ragdoll.position), .puts = ragdoll.puts };
    switch (record.mode) {
        .limp => if (told) keepReach(record, &record.places) else {
            // What went where it was told falls with the rest.
            const bodies = self.system.getBodyInterfaceMut();
            var parts = held.known.iterator(.{});
            while (parts.next()) |index| bodies.setMotionType(record.parts[index].id, .dynamic, .activate);
            record.free = record.entry.plan.every();
            // It may never have fallen by itself here, which asks how it stands.
            jolt_skeletons.takeCarrier(self, world, record);
        },
        .rising => if (told) startClock(record, ragdoll.time) else if (ragdoll.state != .limp) {
            // On from what is shown, which the last word may be behind, or
            // ahead of: there it stood already.
            ragdoll.state = .getting_up;
            ragdoll.time = held.clock;
            if (held.into > 0) record.blend = held.clock / held.into;
        },
        .animated, .loose, .standing => {},
    }
}

/// At the start of a step: it does what its component says. The clips have one
/// that comes out of it `animated`.
pub fn prepare(self: *JoltWorld, world: *World, library: *Library, record: *Record, ragdoll: *Ragdoll, led: *const Led) void {
    switch (ragdoll.state) {
        // Told to fall in this very tick, it is nowhere yet.
        .limp => if (record.mode == .limp) {
            hear(self, record, ragdoll);
        } else if (ragdoll.time > 0) fall(self, world, library, record, ragdoll, led),
        // Told to get up in this very tick, it lies there yet, and may have no
        // room to.
        .getting_up => if (record.mode == .rising) {
            followRise(self, world, record, ragdoll);
        } else {
            if (ragdoll.time > 0) rise(self, world, library, record, ragdoll, led) else if (record.mode == .limp) hear(self, record, ragdoll);
        },
        .animated => switch (record.mode) {
            .limp => jolt_skeletons.letGo(self, world, record, ragdoll),
            // Its way up may be a longer one here.
            .rising => record.told.pace = @max(record.told.pace, (record.clip_seconds - record.told.clock) / last_bit),
            else => {},
        },
    }
}

/// Give it its bodies where it is drawn, going as it went.
fn fall(self: *JoltWorld, world: *World, library: *Library, record: *Record, ragdoll: *const Ragdoll, led: *const Led) void {
    const told = &record.told;
    if (told.refused) return;
    // It lay there before this machine heard of it.
    const found = led.isFirst() and ragdoll.time > 0;
    // The host moves what carries a body under it from the first step of its
    // fall: it falls from where it was drawn before that. A player's own is
    // where this machine has moved it.
    const moved = !found and !(led.ahead > 0);
    const frame = if (moved) record.frame else Frame.of(world_matrices.worldOf(world, record.entity));
    var now: [max_parts]Place = @splat(.{});
    var before: ?[max_parts]Place = null;
    jolt_skeletons.look(world, library, record, ragdoll, frame);
    if (found) {
        const pose = jolt_skeletons.posedNow(library, world, record) orelse return;
        now = jolt_skeletons.fromFields(record, ragdoll, frame, &pose);
    } else if (!jolt_skeletons.lastDrawn(world, library, record, frame, if (moved) record.last_frame else record.frame, &now, &before)) return;
    world.removeComponent(record.entity, body_sample.BodyStart);

    told.* = .{ .known = knownOf(record, ragdoll), .time = ragdoll.time, .at = body_plan.held(ragdoll.position), .puts = ragdoll.puts };
    if (before) |*earlier| told.goes = (now[0].at - earlier[0].at) / math.splat3(step_seconds);
    keepReach(record, &now);
    // What hung loose falls with the rest, from where it hung.
    jolt_skeletons.dropBodies(self, record);
    record.loose = .{};
    record.standing = .{};
    const free = record.entry.plan.every().differenceWith(told.known);
    jolt_skeletons.makeBodies(self, record, ragdoll, &now, if (before) |*earlier| earlier else null, free, .fallen) catch |err| {
        jolt_skeletons.dropBodies(self, record);
        jolt_skeletons.sayNoBodies(self, record, "it can't be shown falling", err);
        told.refused = true;
        return;
    };
    record.places = now;
    jolt_skeletons.layDown(world, record);
    if (!found) join(self, record, ragdoll, if (led.ahead > 0) own_fades else fades);
    aim(record, ragdoll);
    // Legs nobody tells it of fold here as they folded there.
    if (before != null) jolt_skeletons.giveWay(self, record, &now);
}

/// Keep how far each joint is from the one above it, as `places` has them.
fn keepReach(record: *Record, places: *const [max_parts]Place) void {
    for (record.entry.plan.list(), 0..) |*part, index| {
        if (part.above == body_plan.no_part) continue;
        const above = &places[part.above];
        record.told.reach[index] = math.rotate(limb_ik.conjugate(above.turn), places[index].at - above.at);
    }
}

/// **Put elsewhere there, it is elsewhere here at once** (docs/NETWORKING.md), as it
/// lies and as fast as it went: what this machine makes of it by itself comes along.
/// The host counts it (`Ragdoll.puts`): one that a rocket hits is as fast, and flies.
/// `goes` is the way it goes in this step besides.
fn isPut(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll, goes: Vec) bool {
    const told = &record.told;
    const at = body_plan.held(ragdoll.position);
    const way = at - told.at;
    const passed = std.math.clamp(ragdoll.time - told.time, step_seconds, 1);
    const is_put = ragdoll.puts != told.puts or !(math.length3(way)[0] < fastest * passed);
    if (is_put) jolt_skeletons.shiftParts(self, record, way - goes);
    told.at = at;
    told.puts = ragdoll.puts;
    return is_put;
}

/// Put elsewhere on its way up, it goes on there: what carries it is there first, or
/// it is told so. One that came late stands far from where it lies until it is told
/// where it stands, and that carries nothing.
fn followRise(self: *JoltWorld, world: *const World, record: *Record, ragdoll: *const Ragdoll) void {
    const told = &record.told;
    const at = jolt_skeletons.carrierAt(world, record);
    const jump = at - record.written;
    const lay = record.places[0].at;
    const leaves = math.length3(at - lay)[0] > math.length3(record.written - lay)[0];
    if (leaves and math.length3(jump)[0] > jolt_skeletons.put_distance) {
        jolt_skeletons.shiftParts(self, record, jump);
        told.went += jump;
    }
    if (isPut(self, record, ragdoll, told.went)) told.went = math.vec3_zero;
}

/// `passed` is the seconds since it was last told of.
fn follow(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll, passed: f32) void {
    const told = &record.told;
    const was = told.at;
    if (isPut(self, record, ragdoll, told.goes * math.splat3(if (passed > 0) step_seconds else 0))) return;
    if (passed > step_seconds * 0.5) told.goes = (told.at - was) / math.splat3(@min(passed, 1));
}

/// Hear where it goes in this step, and of which joints.
fn hear(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll) void {
    const told = &record.told;
    const passed = ragdoll.time - told.time;
    follow(self, record, ragdoll, passed);
    told.time = ragdoll.time;
    told.quiet = if (passed == 0 and !ragdoll.settled) told.quiet +| 1 else 0;
    const known: PartSet = if (told.quiet < patience) knownOf(record, ragdoll) else .empty;
    if (known.mask != told.known.mask) {
        const bodies = self.system.getBodyInterfaceMut();
        for (record.parts[0..record.count], 0..) |part, index| {
            const knows = known.isSet(index);
            if (knows == told.known.isSet(index)) continue;
            bodies.setMotionType(part.id, if (knows) .kinematic else .dynamic, .activate);
            record.free.setValue(index, !knows);
        }
        const heard = told.known.mask != 0;
        told.known = known;
        // Heard of again, it is taken back from where it fell by itself.
        join(self, record, ragdoll, if (heard) joins else own_fades);
    } else if (passed < 0 or passed > 2.5 * step_seconds) join(self, record, ragdoll, catches_up);
    aim(record, ragdoll);
}

/// The parts it is told of: the pelvis, and every joint whose part above is
/// one of them.
fn knownOf(record: *const Record, ragdoll: *const Ragdoll) PartSet {
    const plan = &record.entry.plan;
    var named: PartSet = .empty;
    for (ragdoll.list()) |joint| {
        if (joint.part < plan.count) named.set(joint.part);
    }
    var out: PartSet = .empty;
    out.set(0);
    for (plan.list(), 0..) |*part, index| {
        if (part.above != body_plan.no_part and named.isSet(index) and out.isSet(part.above)) out.set(index);
    }
    return out;
}

/// How each known joint is told to bend: the part's turn from the one above.
fn bendsOf(record: *const Record, ragdoll: *const Ragdoll) [max_parts]Quat {
    var out: [max_parts]Quat = @splat(math.qidentity);
    for (ragdoll.list()) |joint| {
        if (joint.part < record.entry.plan.count) out[joint.part] = jolt_skeletons.turnFrom(joint.turn);
    }
    out[0] = jolt_skeletons.turnFrom(ragdoll.rotation);
    return out;
}

/// Have what it is told begin where the body goes by itself in this step.
fn join(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll, takes: f32) void {
    const told = &record.told;
    const bends = bendsOf(record, ragdoll);
    var goes: [max_parts]Place = @splat(.{});
    for (record.entry.plan.list(), 0..) |*part, index| {
        goes[index] = coasting(record, index);
        if (!told.known.isSet(index)) continue;
        const bent = if (index == 0) goes[0].turn else math.qmul(goes[index].turn, limb_ik.conjugate(goes[part.above].turn));
        told.turned[index] = math.qmul(limb_ik.conjugate(bends[index]), bent);
    }
    told.off = goes[0].at - body_plan.held(ragdoll.position);
    if (math.length3(told.off)[0] > farthest) {
        jolt_skeletons.shiftParts(self, record, -told.off);
        told.off = math.vec3_zero;
    }
    told.since = 0;
    told.takes = takes;
}

/// Where part `index` is a step from now if nothing stops it.
fn coasting(record: *const Record, index: usize) Place {
    const place = record.places[index];
    const body = record.parts[index].body;
    const spin = jolt_skeletons.vecOf(body.getAngularVelocity());
    const middle = place.point(record.entry.plan.parts[index].middle * math.splat3(record.scale));
    const speed = jolt_skeletons.vecOf(body.getLinearVelocity()) + math.cross3(spin, place.at - middle);
    return .{
        .at = place.at + speed * math.splat3(step_seconds),
        .turn = math.qmul(place.turn, rocking.turnOf(spin * math.splat3(step_seconds))),
    };
}

/// Where the known parts are by the end of this step.
fn aim(record: *Record, ragdoll: *const Ragdoll) void {
    const told = &record.told;
    told.since += step_seconds;
    const left = told.left();
    const bends = bendsOf(record, ragdoll);
    for (record.entry.plan.list(), 0..) |*part, index| {
        if (!told.known.isSet(index)) continue;
        const bend = if (left > 0) math.qmul(bends[index], limb_ik.slerpShort(math.qidentity, told.turned[index], left)) else bends[index];
        record.places[index] = if (index == 0) .{
            .at = body_plan.held(ragdoll.position) + told.off * math.splat3(left),
            .turn = bend,
        } else .{
            .at = record.places[part.above].at + math.rotate(record.places[part.above].turn, told.reach[index]),
            .turn = zm.normalize4(math.qmul(bend, record.places[part.above].turn)),
        };
    }
}

/// After a step of `dt`: what is told and what fell make the pose.
pub fn afterStep(self: *JoltWorld, world: *World, record: *Record, dt: f32) void {
    _ = self;
    if (record.began) record.began = false else world.removeComponent(record.entity, body_pose.Began);
    jolt_skeletons.readPlaces(record);
    jolt_skeletons.measureStillness(record, dt);
    jolt_skeletons.letJointsIn(record, dt);
    jolt_skeletons.comeApart(record);
    world.setComponent(record.entity, body_pose.BodyPose, jolt_skeletons.poseOf(record, world_matrices.worldOf(world, record.entity))) catch {};
}

/// It gets up, from the pose it is seen lying in.
fn rise(self: *JoltWorld, world: *World, library: *Library, record: *Record, ragdoll: *const Ragdoll, led: *const Led) void {
    const loaded = library.get(body_sample.meshOf(world, record.entity) orelse return) orelse return;
    var begun: f32 = 0;
    if (record.mode == .limp) {
        follow(self, record, ragdoll, 0);
        jolt_skeletons.readPlaces(record);
        jolt_skeletons.dropBodies(self, record);
    } else {
        // Seen for the first time when it is already on its way.
        if (ragdoll.joint_count == 0) return;
        const pose = jolt_skeletons.posedNow(library, world, record) orelse return;
        jolt_skeletons.dropBodies(self, record);
        record.loose = .{};
        record.standing = .{};
        record.places = jolt_skeletons.fromFields(record, ragdoll, Frame.of(world_matrices.worldOf(world, record.entity)), &pose);
        record.told.at = body_plan.held(ragdoll.position);
        record.told.puts = ragdoll.puts;
        begun = ragdoll.time + led.ahead;
    }
    const clip = getting_up.clipFor(ragdoll, &loaded.model, record.entry, ragdoll.side, jolt_skeletons.turnFrom(ragdoll.rotation));
    jolt_skeletons.beginRise(world, library, record, loaded, clip);
    startClock(record, begun);
}

/// It is `clock` seconds into its rise.
fn startClock(record: *Record, clock: f32) void {
    const blend = @min(record.blend, record.clip_seconds);
    record.told.clock = clock;
    record.told.into = if (blend > 0) @min(clock / blend, 1) else 1;
    record.told.pace = hurries;
}

/// How far the rise is at the end of a step of `dt`: as far as the host's, which
/// it comes up with at twice the pace. With no word it goes on by itself.
pub fn clockAfter(world: *const World, record: *Record, ragdoll: *const Ragdoll, dt: f32) f32 {
    const told = &record.told;
    const ahead = if (world.getComponent(record.entity, Led)) |led| led.ahead else 0;
    const goal = if (ragdoll.state == .getting_up) ragdoll.time + ahead else record.clip_seconds;
    const goes = std.math.clamp(goal - told.clock, dt, told.pace * dt);
    told.clock += goes;
    // At this pace the clip is over in so many seconds: evenly, whatever is
    // left of the way takes that long, or as long as it does on the host.
    const left = @max(record.clip_seconds - told.clock, 0) * dt / goes;
    const blend = @max(@min(record.blend, record.clip_seconds), 1e-3);
    told.into = @min(told.into + dt * @max(1 / blend, (1 - told.into) / @max(left, dt)), 1);
    return told.clock;
}

test {
    _ = @import("jolt_told_tests.zig");
}
