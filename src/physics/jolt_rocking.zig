//! **Pushes on a character that stands** (docs/PHYSICS.md → "A push that
//! doesn't knock it over"): the simulation takes each at the start of its next
//! step. What lately pushed it adds up; at `Ragdoll.knock_down` it falls with
//! every push it took, below that each rocks the limb it hit
//! (`ragdoll_rocking.zig`), and what is left of the swing goes back to the
//! animation after every step as a `BodyPose`.
//!
//! It is told in the component how many pushes there were, which part the
//! last one hit and how hard: a machine that only watches rocks it the same.
const std = @import("std");
const math = @import("../math/vec.zig");
const steady = @import("../math/steady.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const gltf = @import("../assets/gltf.zig");
const library_mod = @import("../animation/library.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const mirrored = @import("../animation/mirrored.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_plan = @import("body_plan.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_standing = @import("jolt_standing.zig");
const jolt_world = @import("jolt_world.zig");
const rocking = @import("ragdoll_rocking.zig");

const World = world_mod.World;
const Vec = math.Vec;
const Frame = body_plan.Frame;
const Place = body_plan.Place;
const JoltWorld = jolt_world.JoltWorld;
const Library = library_mod.Library;
const Ragdoll = components.Ragdoll;
const Record = jolt_skeletons.Record;
const max_parts = body_plan.max_parts;

/// How long what pushed it is remembered, seconds: to a third in this time.
const shove_time: f32 = 0.5;

/// Whether what lately pushed `record` knocks it over: more than its own
/// strength can take, for one that stands by it. Nothing does whom a film has.
pub fn knocks(self: *const JoltWorld, record: *const Record, ragdoll: *const Ragdoll) bool {
    if (ragdoll.heldAs() != .free) return false;
    if (jolt_standing.fallsNow(self, record)) |falls| return falls;
    return ragdoll.knock_down > 0 and math.length3(record.shove)[0] >= ragdoll.knock_down;
}

/// Take the pushes `record` was given since the last step, and one that
/// another machine tells of.
pub fn takePushes(self: *JoltWorld, world: *World, library: *Library, record: *Record, ragdoll: *Ragdoll) void {
    const told = ragdoll.pushes != record.heard;
    if (record.push_count == 0 and !told) return;
    if (record.push_count > 0 and knocks(self, record, ragdoll)) {
        // In the next step, when the animation has said how fast it moves.
        ragdoll.fall();
        return;
    }
    defer {
        record.push_count = 0;
        record.heard = ragdoll.pushes;
    }
    // One that gets up is held by how it lay.
    if (record.mode == .rising) return;
    const pose = jolt_skeletons.posedNow(library, world, record) orelse return;
    const frame = Frame.of(world_matrices.worldOf(world, record.entity));
    var places: [max_parts]Place = @splat(.{});
    for (0..record.entry.plan.count) |index| places[index] = frame.place(pose[index]);

    if (record.push_count == 0) {
        rockBy(self, library, record, ragdoll, &places, .{ .part = ragdoll.pushed_part, .impulse = body_plan.held(ragdoll.push) }, frame);
        return;
    }
    for (record.pushes[0..record.push_count]) |push| {
        rockBy(self, library, record, ragdoll, &places, push, frame);
        ragdoll.pushes +%= 1;
        ragdoll.pushed_part = push.part;
        ragdoll.push = push.impulse;
    }
}

fn rockBy(self: *JoltWorld, library: *Library, record: *Record, ragdoll: *const Ragdoll, places: []const Place, push: jolt_skeletons.Push, frame: Frame) void {
    const plan = &record.entry.plan;
    if (push.part >= plan.count) return;
    // What hangs there is pushed itself, and what is too much for it goes on
    // into the part it hangs from.
    const met = if (record.free.isSet(push.part)) jolt_skeletons.applyPush(self, record, push, frame) orelse return else push;
    if (!(ragdoll.rock > 0)) return;
    const stance = rocking.Stance{ .plan = plan, .places = places[0..plan.count], .scale = record.scale, .heavier = record.heavier };
    rocking.push(library.frameAllocator(), &record.rock, stance, .{
        .part = met.part,
        .impulse = met.impulse * math.splat3(ragdoll.rock),
        .point = jolt_skeletons.pushedAt(record, met.part, places[met.part], met, frame),
        .swings = record.entry.swings[met.part].differenceWith(record.free),
    }, ragdoll.recover) catch {};
}

/// After a step of `dt`, what pushed it is a little longer ago.
pub fn forget(record: *Record, dt: f32) void {
    if (!(math.length3(record.shove)[0] > 0)) return;
    record.shove *= math.splat3(steady.fading(dt / shove_time));
    if (math.length3(record.shove)[0] < 0.01) record.shove = math.vec3_zero;
}

/// After a step of `dt`, the swing goes on, and to the animation in `out`.
/// True while it does.
pub fn afterStep(self: *JoltWorld, world: *World, record: *Record, dt: f32, out: *body_pose.BodyPose) bool {
    const ragdoll = world.getComponent(record.entity, Ragdoll) orelse return false;
    if (!rocking.advance(&record.rock, ragdoll.recover, dt)) return false;
    const library = self.skeletons.library orelse return false;
    const loaded = library.get(body_sample.meshOf(world, record.entity) orelse return false) orelse return false;
    const under = body_sample.placesOf(library.frameAllocator(), world, record.entity, loaded, record.entry, .underneath) orelse return false;
    lay(record, &loaded.model, &under, out);
    return true;
}

/// Lay the swing over the clips, `under` being where they have the parts.
fn lay(record: *const Record, model: *const gltf.Model, under: []const Place, out: *body_pose.BodyPose) void {
    const plan = &record.entry.plan;
    const turned = rocking.within(&record.rock, plan, under);
    out.rocked = 1;
    for (plan.list(), 0..) |*part, index| {
        const above = record.entry.rest[model.nodes[part.bone].parent orelse continue];
        // From the frame of the part above to the bone's own parent, which
        // goes with that part.
        const rock = math.rotate(limb_ik.conjugate(limb_ik.rotationOf(above)), turned[index]);
        out.rocks[index] = lanes(if (mirrored.isMirror(above)) mirrored.turnedOver(rock) else rock);
    }
}

fn lanes(value: Vec) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

test {
    _ = @import("jolt_rocking_tests.zig");
}
