//! **One limb by IK and by hand** (docs/RENDERING.md → "Bones turned by hand" →
//! "From IK to FK and back"): an arm that reaches (`LimbIk`) becomes an arm
//! whose bones are turned (`PosedBones`), and the other way, on the spot. What
//! is drawn next is what was drawn last, so neither change is seen; from there
//! the bones are turned, or the hand is led, from where they are.
//!
//! **Back to IK** the rows stay for the `ease`, and `follow` says each tick how
//! far they are on their way to how the limb has the bones over the clips. An
//! arm and a leg go there by the elbow's (knee's) swing about the line from the
//! shoulder to the hand, each bone's turn along itself, and the hand's own
//! turn, each a little less every step: with those the hand stays where it is
//! all the way. A longer chain is mixed bone by bone and its end brought back.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const bone_turns = @import("bone_turns.zig");
const library_mod = @import("library.zig");
const layers_mod = @import("layers.zig");
const limb_chain = @import("limb_chain.zig");
const limb_ik = @import("limb_ik.zig");
const limb_ik_tick = @import("limb_ik_tick.zig");
const rest_frame = @import("rest_frame.zig");
const Pose = @import("pose.zig").Pose;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const Quat = math.Quat;
const LimbIk = components.LimbIk;
const Limb = components.LimbIkLimb;
const PosedBones = components.PosedBones;
const PosedBone = components.PosedBone;

/// Which way the limb goes on.
pub const To = enum {
    /// Its bones turned by hand (forward kinematics).
    fk,
    /// Its end held where it is (inverse kinematics).
    ik,
};

/// Why it could not be done.
pub const Error = error{
    /// The entity has no `LimbIk`, or no such limb.
    NoLimb,
    /// The model lacks the limb's bones.
    NoBone,
    /// The `LimbIk`, or the `PosedBones` it has, is switched off.
    SwitchedOff,
    OutOfMemory,
} || components.posed_bones_mod.SetError;

/// Limb `index` of `entity` goes on `to` one of the two, from how it is drawn,
/// in `ease` seconds (null: the limb's own `fade`). To FK the bones are taken
/// over at once, and only its fingers take that time, to open to the clips. To
/// IK the end stays where it is, and the bones above it take that time to how
/// the limb has them.
pub fn match(scratch: Allocator, world: *World, entity: Entity, entry: *const library_mod.Entry, index: usize, to: To, ease: ?f32) Error!void {
    const ik = world.getComponent(entity, LimbIk) orelse return error.NoLimb;
    if (index >= ik.list().len) return error.NoLimb;
    if (!ik.enabled) return error.SwitchedOff;
    if (world.getComponent(entity, PosedBones)) |there| if (!there.enabled) return error.SwitchedOff;
    const model = &entry.model;
    const limb = &ik.limbs[index];
    const end = limb_ik.nodeNamed(model, limb.getBone()) orelse return error.NoBone;
    var buffer: [limb_ik.max_bends + 1]u32 = undefined;
    const joints = limb_ik.chainOf(model, end, limb.bends, &buffer) orelse return error.NoBone;
    for (joints) |joint| if (model.nodes[joint].name.len == 0) return error.NoBone;

    // As it is drawn: the clips, the bones turned by hand and the limbs.
    var plan = layers_mod.clipPlanOf(scratch, world, entity, model) orelse layers_mod.Plan{ .base = .{} };
    plan.limbs = layers_mod.limbsOf(world, entity);
    plan.ranges = layers_mod.rangesOf(world, entity, plan.limbs);
    const drawn = layers_mod.evaluate(scratch, model, &plan) catch return error.OutOfMemory;
    const seconds = ease orelse @max(limb.fade, 0);
    switch (to) {
        .fk => try toBones(world, entity, model, joints, &drawn, index, seconds),
        .ik => try toLimb(scratch, world, entity, entry, joints, &drawn, index, seconds),
    }
}

/// The chain's bones turned by hand as `drawn` has them.
fn toBones(world: *World, entity: Entity, model: *const gltf.Model, joints: []const u32, drawn: *const Pose, index: usize, seconds: f32) Error!void {
    var posed = if (world.getComponent(entity, PosedBones)) |there| there.* else PosedBones{};
    for (joints) |joint| try hold(&posed, model, drawn, joint);
    if (world.getComponent(entity, limb_ik.Solve)) |solve| {
        const was = &solve.limbs[index];
        for (was.fingers, was.curls) |finger, curl| {
            if (finger != limb_ik.no_node and curl > 0) openFinger(&posed, model, drawn, finger, seconds);
        }
    }
    world.setComponent(entity, PosedBones, posed) catch return error.OutOfMemory;
    const limb = &world.getComponentMut(entity, LimbIk).?.limbs[index];
    limb.release();
    limb.shown = 0;
    if (world.getComponentMut(entity, limb_ik.Solve)) |solve| solve.limbs[index].weight = 0;
}

/// One row for `joint`, which has it stand as `drawn` does, in place of those
/// it had. Where they had moved the bone, it stays.
fn hold(posed: *PosedBones, model: *const gltf.Model, drawn: *const Pose, joint: u32) components.posed_bones_mod.SetError!void {
    const bone = model.nodes[joint].name;
    var move = math.vec3_zero;
    for (posed.list()) |*row| {
        if (std.mem.eql(u8, row.getBone(), bone)) move += row.moveNow() * math.splat3(row.weightNow());
    }
    posed.drop(bone);
    try posed.set(bone, .{ .turn = rest_frame.standing(model, drawn, joint).turn, .move = .{ move[0], move[1], move[2] } }, 0);
}

/// The finger from `first` goes from how `drawn` has it to the clips, or to
/// how it is turned by hand. When there is no room for its rows it is there at
/// once.
fn openFinger(posed: *PosedBones, model: *const gltf.Model, drawn: *const Pose, first: u32, seconds: f32) void {
    var buffer: [limb_ik.max_finger_joints]u32 = undefined;
    for (limb_ik.fingerJoints(model, first, &buffer)) |joint| {
        const bone = model.nodes[joint].name;
        if (bone.len == 0) continue;
        const by_hand: ?PosedBone = if (posed.find(bone)) |row| row.* else null;
        hold(posed, model, drawn, joint) catch return;
        if (by_hand) |row| {
            posed.set(bone, .{ .mode = row.mode, .turn = .{ row.turn[0], row.turn[1], row.turn[2] }, .move = .{ row.move[0], row.move[1], row.move[2] }, .weight = row.weight }, seconds) catch return;
        } else _ = posed.release(bone, seconds);
    }
}

/// `point`, where the end of `limb` touches now, brought in to where it can
/// still be held once that end is turned as `clips` have it: a hand straight up
/// that comes to hang down again needs its wrist two palms higher, and what an
/// arm can't reach the whole body would go after.
fn withinReach(clips: []const math.Mat, rest: []const math.Mat, limb: *limb_ik.Limb, joints: []const u32, offset: Vec, point: Vec) Vec {
    // The end of a long chain goes with the chain.
    if (limb.isLong()) return point;
    limb.goal = limb_ik.lanesOf(point);
    limb.normal = .{ 0, 0, 0, 0 };
    var length: f32 = 0;
    for (joints[1..], joints[0 .. joints.len - 1]) |joint, above| length += math.length3(limb_ik.positionOf(clips[joint]) - limb_ik.positionOf(clips[above]))[0];
    const way = limb_ik.endTarget(clips, rest, limb).origin - (limb_ik.positionOf(clips[joints[0]]) + offset);
    const distance = math.length3(way)[0];
    // Short of straight, where the elbow would lose its side.
    const most = length * 0.985;
    if (!(distance > most)) return point;
    return point - way * math.splat3((distance - most) / distance);
}

/// How the character stands without what turns the bones `joints` by hand, and
/// without its limbs.
fn withoutRows(scratch: Allocator, world: *const World, entity: Entity, model: *const gltf.Model, joints: []const u32) error{OutOfMemory}![]math.Mat {
    var plan = layers_mod.clipPlanOf(scratch, world, entity, model) orelse layers_mod.Plan{ .base = .{} };
    const stay = try scratch.alloc(bone_turns.Turned, plan.bones.len);
    var count: usize = 0;
    for (plan.bones) |turned| if (std.mem.indexOfScalar(u32, joints, turned.node) == null) {
        stay[count] = turned;
        count += 1;
    };
    plan.bones = stay[0..count];
    const pose = layers_mod.evaluate(scratch, model, &plan) catch return error.OutOfMemory;
    return limb_ik.worldOf(scratch, model, &pose) catch error.OutOfMemory;
}

/// The limb's end held where `drawn` has it, and the bones of its chain that
/// were turned by hand on their way to the limb.
fn toLimb(scratch: Allocator, world: *World, entity: Entity, entry: *const library_mod.Entry, joints: []const u32, drawn: *const Pose, index: usize, seconds: f32) Error!void {
    const model = &entry.model;
    var turned: usize = 0;
    if (world.getComponent(entity, PosedBones)) |posed| {
        for (posed.list()) |*row| turned += @intFromBool(isOf(model, joints, row));
        if (turned > 0 and posed.list().len - turned + joints.len > components.posed_bones_mod.max_bones) return error.TooManyBones;
    }
    const matrices = limb_ik.worldOf(scratch, model, drawn) catch return error.OutOfMemory;
    const rest = limb_ik.restWorld(scratch, model) catch return error.OutOfMemory;
    const clips = try withoutRows(scratch, world, entity, model, joints);
    const ik = world.getComponentMut(entity, LimbIk).?;
    const limb = &ik.limbs[index];
    var solved = limb_ik_tick.solverLimb(limb, joints[joints.len - 1], false);
    const touches = limb_ik.contactOf(model, matrices, rest, &solved) orelse return error.NoBone;
    const held = if (turned > 0) withinReach(clips, rest, &solved, joints, math.vec3(ik.offset[0], ik.offset[1], ik.offset[2]), touches.point) else touches.point;
    const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, entity));
    const there = math.mul(math.vec4(held[0], held[1], held[2], 1), to_world);
    limb.release();
    limb.reachFor(math.vec3(there[0], there[1], there[2]), math.vec3_zero);
    limb.goal = limb.target;
    limb.goal_normal = math.vec3_zero;
    limb.owed = if (seconds > 0) through(touches.point - held, to_world) else math.vec3_zero;
    limb.shown = std.math.clamp(limb.weight, 0, 1);
    if (turned == 0) return;
    const posed = world.getComponentMut(entity, PosedBones).?;
    for (joints) |joint| {
        try hold(posed, model, drawn, joint);
        _ = posed.handOver(model.nodes[joint].name, seconds);
    }
}

/// The way `direction` through `matrix`, as long as it makes it.
fn through(direction: Vec, matrix: math.Mat) Vec {
    const moved = math.mul(math.vec4(direction[0], direction[1], direction[2], 0), matrix);
    return math.vec3(moved[0], moved[1], moved[2]);
}

/// Whether `row` turns one of `joints`.
fn isOf(model: *const gltf.Model, joints: []const u32, row: *const PosedBone) bool {
    for (joints) |joint| if (std.mem.eql(u8, model.nodes[joint].name, row.getBone())) return true;
    return false;
}

/// One tick, `dt` seconds, of the bones of `entity` that go back to a limb
/// (`PosedBones.handOver`): how far they are on their way to how `solve` has
/// them now. `solve` is left as it is drawn meanwhile: the rows have the whole
/// of such a limb's pose, its fingers aside. Those of a limb that holds nothing
/// any more go to the clips instead.
pub fn follow(scratch: Allocator, world: *World, entity: Entity, model: *const gltf.Model, solve: *limb_ik.Solve, ranges: ?*const limb_chain.Ranges, dt: f32) void {
    const seen = world.getComponent(entity, PosedBones) orelse return;
    if (!anyLed(seen)) return;
    const posed = world.getComponentMut(entity, PosedBones).?;
    if (world.getComponentMut(entity, LimbIk)) |ik| {
        if (ik.enabled) lead(scratch, world, entity, model, posed, ik.listMut(), solve, ranges, dt) catch return;
    }
    // No limb took these a step on.
    for (posed.listMut()) |*row| if (row.isLed() and !isLedBy(model, solve, row)) row.loseLead();
}

fn anyLed(posed: *const PosedBones) bool {
    for (posed.list()) |*row| if (row.isLed()) return true;
    return false;
}

/// Whether `row` turns a bone of a limb of `solve` that shows.
fn isLedBy(model: *const gltf.Model, solve: *const limb_ik.Solve, row: *const PosedBone) bool {
    for (solve.list()) |*bent| {
        if (!(bent.weight > 0)) continue;
        var buffer: [limb_ik.max_bends + 1]u32 = undefined;
        if (isOf(model, limb_ik.chainOf(model, bent.end, bent.bends, &buffer) orelse continue, row)) return true;
    }
    return false;
}

fn lead(scratch: Allocator, world: *World, entity: Entity, model: *const gltf.Model, posed: *PosedBones, limbs: []Limb, solve: *limb_ik.Solve, ranges: ?*const limb_chain.Ranges, dt: f32) !void {
    const stands = try posesOf(scratch, world, entity, model, posed, solve, ranges);
    const rest = try limb_ik.restWorld(scratch, model);
    const to_model = zm.inverse(math.mul(model.import_root, world_matrices.worldOf(world, entity)));
    for (limbs, solve.limbs[0..limbs.len]) |*limb, *bent| {
        var buffer: [limb_ik.max_bends + 1]u32 = undefined;
        const joints = limb_ik.chainOf(model, bent.end, bent.bends, &buffer) orelse continue;
        // The rows of one limb set out together.
        const way: Way = for (posed.list()) |*row| {
            if (row.isLed() and isOf(model, joints, row)) break .of(row, dt);
        } else continue;
        if (limb.mode == .free) {
            // Let go on the way: what the rows have is what is drawn, and it
            // fades from there.
            limb.shown = 0;
            bent.weight = 0;
            continue;
        }
        if (!(bent.weight > 0)) continue;
        const set_out = bent.goalOf() + through(limb.owed, to_model);
        if (!(way.to_go > 0)) limb.owed = math.vec3_zero;
        const mixed = try mix(scratch, model, joints, &stands.rows, &stands.limbs, rest, bent, ranges, way, set_out);
        for (posed.listMut()) |*row| {
            if (!row.isLed() or !isOf(model, joints, row)) continue;
            row.lead(rest_frame.standing(model, &mixed.pose, limb_ik.nodeNamed(model, row.getBone()).?).turn);
        }
        bent.goal = limb_ik.lanesOf(mixed.contact);
        bent.normal = .{ 0, 0, 0, 0 };
        bent.pole = .{ 0, 0, 0, 0 };
        for (&bent.curls) |*curl| curl.* *= 1 - way.to_go;
    }
}

/// How far a limb's rows still have to go: of the whole way, and of what was
/// left of it a step ago. Less and less each step, as `PosedBones` eases.
const Way = struct {
    to_go: f32,
    of_last: f32,

    fn of(row: *const PosedBone, dt: f32) Way {
        const now = @min(row.left / row.ease, 1);
        const last = @min((row.left + dt) / row.ease, 1);
        return .{ .to_go = now * now, .of_last = (now * now) / (last * last) };
    }
};

/// How the character stands by its rows, and by its limbs without the rows
/// that go back to one (the rest of both the same).
const Stands = struct { rows: Pose, limbs: Pose };

fn posesOf(scratch: Allocator, world: *const World, entity: Entity, model: *const gltf.Model, posed: *const PosedBones, solve: *const limb_ik.Solve, ranges: ?*const limb_chain.Ranges) !Stands {
    var plan = layers_mod.clipPlanOf(scratch, world, entity, model) orelse layers_mod.Plan{ .base = .{} };
    const rows = try layers_mod.evaluate(scratch, model, &plan);
    const stay = try scratch.alloc(bone_turns.Turned, plan.bones.len);
    var count: usize = 0;
    for (plan.bones) |turned| {
        const goes = for (posed.list()) |*row| {
            if (row.isLed() and std.mem.eql(u8, row.getBone(), model.nodes[turned.node].name)) break true;
        } else false;
        if (goes) continue;
        stay[count] = turned;
        count += 1;
    }
    plan.bones = stay[0..count];
    plan.limbs = solve;
    plan.ranges = ranges;
    return .{ .rows = rows, .limbs = try layers_mod.evaluate(scratch, model, &plan) };
}

const Mixed = struct { pose: Pose, contact: Vec };

/// The chain `joints` a step further on its `way` from `rows` to `limbs`, its
/// end from where it `set_out`.
fn mix(scratch: Allocator, model: *const gltf.Model, joints: []const u32, rows: *const Pose, limbs: *const Pose, rest: []const math.Mat, bent: *const limb_ik.Limb, ranges: ?*const limb_chain.Ranges, way: Way, set_out: Vec) !Mixed {
    const end = joints[joints.len - 1];
    const share = way.of_last;
    var by_hand = try limbs.clone(scratch);
    for (joints) |joint| {
        by_hand.takeApart(joint);
        by_hand.rotations[joint] = rows.rotations[joint];
    }
    const from = try limb_ik.worldOf(scratch, model, &by_hand);
    const to = try limb_ik.worldOf(scratch, model, limbs);
    // Its end goes to where the limb gets it: nowhere, but for one that was
    // too far out to be held there, that shows only in part, or whose `bend`
    // ends short of its goal.
    const place = math.lerp(limb_ik.contactOf(model, to, rest, bent).?.point, set_out, way.to_go);
    var one = limb_ik.Solve{ .count = 1, .ranges = if (ranges) |known| known.digest else 0 };
    one.limbs[0] = bent.*;
    one.limbs[0].weight = 1;
    one.limbs[0].goal = limb_ik.lanesOf(place);
    one.limbs[0].normal = .{ 0, 0, 0, 0 };
    one.limbs[0].pole = .{ 0, 0, 0, 0 };
    one.limbs[0].curls = @splat(0);

    var pose = try limbs.clone(scratch);
    const end_turn = limb_ik.slerpShort(limb_ik.rotationOf(to[end]), limb_ik.rotationOf(from[end]), share);
    if (joints.len == 3) {
        limb_ik.turnTo(model, &pose, to, end, end_turn);
        try limb_ik.applyWithin(scratch, model, &pose, &one, ranges);
        try swing(scratch, model, &pose, joints, from, end_turn, share);
    } else {
        for (joints) |joint| {
            pose.takeApart(joint);
            pose.rotations[joint] = limb_ik.slerpShort(pose.rotations[joint], rows.rotations[joint], share);
        }
        try limb_ik.applyWithin(scratch, model, &pose, &one, ranges);
    }
    return .{ .contact = limb_ik.contactOf(model, try limb_ik.worldOf(scratch, model, &pose), rest, bent).?.point, .pose = pose };
}

/// An arm or a leg whose hand is where it stays: `share` of the elbow's swing
/// and of each bone's turn along itself that take it to `from`.
fn swing(scratch: Allocator, model: *const gltf.Model, pose: *Pose, joints: []const u32, from: []const math.Mat, end_turn: Quat, share: f32) !void {
    const to = try limb_ik.worldOf(scratch, model, pose);
    for (joints) |joint| pose.takeApart(joint);
    var places: [3]Vec = undefined;
    for (joints, &places) |joint, *place| place.* = limb_ik.positionOf(to[joint]);
    const line = limb_ik.normalized(places[2] - places[0]);
    const elbow = places[1] - places[0];
    const elbow_from = limb_ik.positionOf(from[joints[1]]) - limb_ik.positionOf(from[joints[0]]);
    const angle = angleAbout(line, elbow, elbow_from);
    const whole = math.quatFromNormAxisAngle(line, angle);
    const part = math.quatFromNormAxisAngle(line, angle * share);
    var above = limb_ik.parentRotation(model, to, joints[0]);
    for (joints[0..2], places[0..2], places[1..3]) |joint, start, stop| {
        const bone = limb_ik.normalized(stop - start);
        const turn = limb_ik.rotationOf(to[joint]);
        // What is left of its turn once the swing is taken out, along the bone.
        const rest = math.qmul(math.qmul(limb_ik.conjugate(turn), limb_ik.rotationOf(from[joint])), limb_ik.conjugate(whole));
        const along = wrapped(2 * std.math.atan2(math.dot3(rest, bone)[0], rest[3]));
        const now = math.qmul(turn, math.qmul(math.quatFromNormAxisAngle(bone, along * share), part));
        pose.rotations[joint] = ownTurn(model, pose, to, joint, now, above);
        above = now;
    }
    pose.rotations[joints[2]] = ownTurn(model, pose, to, joints[2], end_turn, above);
}

/// The rotation in `pose` of `joint` when it stands as `turn` and the bone above
/// it as `above`, in the model's space.
fn ownTurn(model: *const gltf.Model, pose: *const Pose, world: []const math.Mat, joint: u32, turn: Quat, above: Quat) Quat {
    return limb_ik.sideOf(model, world, joint, pose.scales[joint]).write(zm.normalize4(math.qmul(turn, limb_ik.conjugate(above))));
}

/// The turn about the unit `axis` that takes `start`'s side to `stop`'s,
/// radians; none when either lies along it.
fn angleAbout(axis: Vec, start: Vec, stop: Vec) f32 {
    const first = start - axis * math.dot3(start, axis);
    const second = stop - axis * math.dot3(stop, axis);
    if (!(math.length3(first)[0] > 1e-5) or !(math.length3(second)[0] > 1e-5)) return 0;
    return std.math.atan2(math.dot3(math.cross3(first, second), axis)[0], math.dot3(first, second)[0]);
}

fn wrapped(angle: f32) f32 {
    if (angle > std.math.pi) return angle - 2 * std.math.pi;
    return if (angle < -std.math.pi) angle + 2 * std.math.pi else angle;
}

test {
    _ = @import("limb_match_tests.zig");
}
