//! **Limbs that hang loose while the clips play** (docs/PHYSICS.md → "A limb
//! that hangs loose"): a broken arm, a tail, a chain. `Ragdoll.loose` names
//! the bones, and each hangs from the character with everything below it, on
//! the joints its body file gives them. The rest of the character is there
//! too, moved by its clips: the arm hangs from the chest and brushes the hip.
//!
//! A bone with a number is part loose: its joints hold up that much less of
//! what hangs from them, so at 0.5 a tail comes to rest half way between where
//! the clip holds it and straight down, and lags behind a quick turn.
//!
//! What hangs meets the world, never its own capsule or another's, and tells
//! no script what it brushes. A query meets the pose the character is drawn
//! in, so these bodies are met by none. A character with nothing loose has
//! none of them.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const gltf = @import("../assets/gltf.zig");
const library_mod = @import("../animation/library.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("body_plan.zig");
const getting_up = @import("getting_up.zig");
const glue = @import("jolt_glue.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_world = @import("jolt_world.zig");

const World = world_mod.World;
const Place = body_plan.Place;
const PartSet = body_plan.PartSet;
const JoltWorld = jolt_world.JoltWorld;
const Library = library_mod.Library;
const Ragdoll = components.Ragdoll;
const Record = jolt_skeletons.Record;
const max_parts = body_plan.max_parts;

/// How a limb that is held in part comes to rest: at 1 with no swing past it.
const damping: f32 = 0.5;

/// What hangs loose of one character.
pub const Loose = struct {
    /// The parts `Ragdoll.loose` names, and how loose each is, 0 to 1.
    wanted: PartSet = .empty,
    share: [max_parts]f32 = @splat(0),
    /// The parts it no longer names, on their way back to the clips.
    fading: PartSet = .empty,
    /// Seconds since what is loose changed.
    since: f32 = 0,
    /// Which names were read, and whether the bodies are of those.
    named: u64 = 0,
    made: bool = false,

    pub fn any(self: *const Loose) bool {
        return self.wanted.mask | self.fading.mask != 0;
    }

    /// Every part the simulation moves.
    pub fn moving(self: *const Loose) PartSet {
        return self.wanted.unionWith(self.fading);
    }
};

/// At the start of a step, for a character whose clips play: what hangs has
/// its bodies, what it hangs from goes where the clips have it.
pub fn prepare(self: *JoltWorld, world: *World, library: *Library, record: *Record, ragdoll: *const Ragdoll) void {
    const loose = &record.loose;
    if (ragdoll.getLoose().len == 0 and !loose.any()) return;
    const mesh = body_sample.meshOf(world, record.entity) orelse return;
    const loaded = library.get(mesh) orelse return;
    const plan = &record.entry.plan;
    const before = loose.moving();
    if (readNames(record, ragdoll, &loaded.model)) {
        loose.fading = before.differenceWith(loose.wanted);
        loose.since = 0;
        loose.made = false;
    }
    const named = loose.named;
    if (!loose.any()) {
        letGo(self, record);
        loose.named = named;
        return;
    }

    const now = &record.drawn;
    const leapt = jolt_skeletons.leapt(record);
    if (!loose.made) {
        // One pose has no speed: it begins in the next step.
        if (record.looks < 2) return;
        jolt_skeletons.dropBodies(self, record);
        record.mode = .animated;
        jolt_skeletons.makeBodies(self, record, ragdoll, now, if (leapt) null else &record.earlier, loose.moving(), .live) catch |err| {
            jolt_skeletons.dropBodies(self, record);
            world.removeComponent(record.entity, body_pose.BodyPose);
            jolt_skeletons.sayNoBodies(self, record, "nothing of it hangs loose", err);
            loose.* = .{};
            record.crowded = jolt_skeletons.crowded_steps;
            return;
        };
        record.mode = .loose;
        record.crowded = 0;
        record.places = now.*;
        loose.made = true;
    } else {
        if (leapt) carry(self, record);
        for (0..plan.count) |index| {
            if (!record.free.isSet(index)) record.places[index] = now[index];
        }
    }
    hold(library, world, loaded, record);
}

/// Read the names again if they are others. True when they are.
pub fn readNames(record: *Record, ragdoll: *const Ragdoll, model: *const gltf.Model) bool {
    const loose = &record.loose;
    const plan = &record.entry.plan;
    const text = ragdoll.getLoose();
    const named = if (text.len == 0) 0 else std.hash.Wyhash.hash(1, text);
    if (named == loose.named) return false;
    loose.named = named;
    loose.wanted = .empty;
    loose.share = @splat(0);
    var names = components.ragdoll_mod.LooseNames.init(text);
    while (names.next()) |name| {
        const top = record.entry.looseNamed(model, name) orelse continue;
        for (1..plan.count) |index| {
            if (!plan.isUnder(index, top.part)) continue;
            loose.wanted.setValue(index, top.share > 0);
            loose.share[index] = top.share;
        }
    }
    return true;
}

/// The character was put somewhere else: its bodies go where it is drawn now,
/// what hangs from it as it hung, with no speed.
pub fn carry(self: *JoltWorld, record: *Record) void {
    const bodies = self.system.getBodyInterfaceMut();
    for (record.parts[0..record.count], record.drawn[0..record.count]) |part, place| {
        bodies.setPositionRotationAndVelocity(part.id, .{ place.at[0], place.at[1], place.at[2] }, place.turn, .{ 0, 0, 0 }, .{ 0, 0, 0 });
    }
    record.places = record.drawn;
    self.broad_phase_ready = false;
}

/// What is part loose is held as far as the rest of it: at `s` its joints pull
/// it back with `(1 - s) / s` of what hangs from them for each radian. What is
/// no longer named hangs on as it did while the clips take it over.
fn hold(library: *Library, world: *const World, loaded: *const library_mod.Entry, record: *const Record) void {
    const plan = &record.entry.plan;
    var clips: ?[max_parts]Place = null;
    for (plan.list(), 0..) |*part, index| {
        if (record.loose.share[index] >= 1 or !record.loose.wanted.isSet(index)) continue;
        if (clips == null) clips = body_sample.placesOf(library.frameAllocator(), world, record.entity, loaded, record.entry, .underneath) orelse return;
        holdJoint(record, index, math.qmul(clips.?[index].turn, limb_ik.conjugate(clips.?[part.above].turn)));
    }
}

/// Hold one loose joint, which its clips have turned by `turn`.
pub fn holdJoint(record: *const Record, index: usize, turn: math.Quat) void {
    const joint = record.joints[index] orelse return;
    const share = record.loose.share[index];
    const stiffness = record.weights[index] * (1 - share) / @max(share, 0.01);
    const lanes: [4]f32 = turn;
    glue.JPC_ZG_Limb_Drive(joint, &lanes, &.{ 0, 0, 0, 1 }, stiffness, 2 * damping * @sqrt(stiffness * record.inertias[index]), 0);
}

/// Before the solver: what the clips move goes where they have it by the end
/// of the step.
pub fn beforeStep(self: *JoltWorld, record: *Record, dt: f32) void {
    const bodies = self.system.getBodyInterfaceMut();
    for (record.parts[0..record.count], record.places[0..record.count], 0..) |part, *place, index| {
        if (record.free.isSet(index)) continue;
        // One that stands still lets what hangs from it sleep.
        const from = part.body.getPosition();
        const turned: math.Vec = part.body.getRotation();
        const stays = math.length3(place.at - math.vec3(@floatCast(from[0]), @floatCast(from[1]), @floatCast(from[2])))[0] < 1e-5 and
            @abs(@reduce(.Add, place.turn * turned)) > 1 - 1e-7;
        if (stays and !part.body.isActive()) continue;
        bodies.activate(part.id);
        part.body.moveKinematic(.{ place.at[0], place.at[1], place.at[2] }, place.turn, dt);
    }
}

/// After a step of `dt`: what hangs goes to the animation, in `out`. True while
/// any of it does.
pub fn afterStep(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll, dt: f32, out: *body_pose.BodyPose) bool {
    const loose = &record.loose;
    if (record.mode != .loose) return false;
    jolt_skeletons.readPlaces(record);
    jolt_skeletons.letJointsIn(record, dt);
    jolt_skeletons.comeApart(record);
    loose.since += dt;
    const left = if (ragdoll.blend > 0) 1 - getting_up.smooth(loose.since / ragdoll.blend) else 0;
    // The parts stand as the clips had them when the step began, and so the
    // character's own frame is the one of then.
    jolt_skeletons.fillTurns(record, record.frame.turn, &record.places, out);
    var parts = record.free.iterator(.{});
    while (parts.next()) |index| out.shares[index] = if (loose.wanted.isSet(index)) 1 else left;
    if (loose.fading.mask != 0 and !(left > 0)) {
        loose.fading = .empty;
        // With others still loose, the ones that are back are held again.
        const named = loose.named;
        if (loose.any()) loose.made = false else letGo(self, record);
        loose.named = named;
    }
    return loose.any();
}

/// Nothing hangs from it any more, until its names are read again.
fn letGo(self: *JoltWorld, record: *Record) void {
    record.loose = .{};
    if (record.mode != .loose) return;
    jolt_skeletons.dropBodies(self, record);
    record.mode = .animated;
}

test {
    _ = @import("jolt_loose_tests.zig");
}
