//! Limb IK (docs/RENDERING.md → "Animation" → "Limb IK"): any chain of a
//! skinned character — an arm, a leg, a spine up to the head — bent so its
//! end reaches a point, the palm or sole turned to the surface there, the
//! fingers closed by the angles the tick found, and the body moved toward
//! what a limb cannot reach.
//!
//! **The split with the tick** (`limb_ik_tick.zig`), as foot IK's: the tick
//! decides where each limb goes (a script's point, a surface it found, a
//! planted point it holds, a step between two) and how far each finger
//! closes, keeps the state as fields of `LimbIk`, and leaves this frame's
//! goals in the model's space beside the entity (`Solve`, a hidden side
//! table). Every reader of the pose — the drawn skin, `BoneAttachment`,
//! `boneWorldTransform`, cloth — applies the same `Solve` after the layers
//! (`layers.evaluate`), so a sword in a hand on a hold is where the hand is.
//!
//! **A chain** is the end bone and the `bends` bones above it. Two bends (an
//! arm, a leg) are solved exactly (`foot_ik.solveTwoBone`: the law of
//! cosines, the clip's own bend plane, then a swivel toward `pole` when one is
//! given); any other count up to six by cyclic coordinate descent, a fixed
//! number of passes, each joint held within `bend` of the clip; a longer one,
//! and one with `limits`, in one curve (`limb_chain.zig`). A goal out of reach
//! leaves the chain straight toward it: no bone is ever stretched.
//!
//! **The end bone** turns, by at most `turn`, so the way its palm or sole faced
//! at rest (`sole`, model space) faces into the surface (`-normal`), and the
//! contact point (`pad`, from the end bone at rest) is what lands on the goal.
//!
//! Positions are in the model's space; turns are model-space deltas turned
//! into the pose's local rotations, `foot_ik.zig`'s conventions: row vectors,
//! `zm.qmul(a, b)` is "a, then b".
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_mod = @import("pose.zig");
const sampling = @import("animator.zig");
const foot_ik = @import("foot_ik.zig");
const look_at = @import("look_at.zig");
const limb_chain = @import("limb_chain.zig");
const mirrored = @import("mirrored.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;
const Pose = pose_mod.Pose;

/// Most limbs one character bends (two arms, two legs and room to spare).
pub const max_limbs = 8;
/// Most bones one chain bends above its end.
pub const max_bends = limb_chain.max_bends;
/// Up to here a chain without `limits` is solved by `descend`, as it always
/// was; past it, and with them, by `limb_chain.zig`.
const short_bends = 6;
/// Most fingers one hand closes.
pub const max_fingers = 5;
/// Most joints one finger has, its root first.
pub const max_finger_joints = 4;
/// No node.
pub const no_node: u32 = std.math.maxInt(u32);
/// Passes of a chain longer than two bones.
pub const ccd_passes = 8;

/// One limb's goal this frame. Plain bytes (part of the pose cache's key).
pub const Limb = extern struct {
    /// The end bone (a hand, a foot, the head), a node index.
    end: u32 = no_node,
    /// How many bones above it bend: 2 for an arm or a leg.
    bends: u32 = 2,
    /// Where the contact point goes, model space.
    goal: [4]f32 = .{ 0, 0, 0, 0 },
    /// The surface's normal there, model space and unit; zero leaves the end
    /// bone's turn to the clip.
    normal: [4]f32 = .{ 0, 0, 0, 0 },
    /// Which way the palm or sole faced at rest, model space.
    sole: [4]f32 = .{ 0, -1, 0, 0 },
    /// Where the contact point sat from the end bone at rest, model space.
    pad: [4]f32 = .{ 0, 0, 0, 0 },
    /// Which way the middle joint (elbow, knee) points, model space; zero
    /// keeps the clip's own bend (the model's front for a straight one).
    pole: [4]f32 = .{ 0, 0, 0, 0 },
    /// How much of all this applies, 0 (the clip) to 1.
    weight: f32 = 0,
    /// The most the end bone turns from the clip's, radians (π: always flat).
    turn: f32 = std.math.pi,
    /// The most each joint of a chain longer than two turns from the clip's,
    /// radians.
    bend: f32 = std.math.pi / 4.0,
    /// How far the end bone turns about the surface's normal once it faces
    /// the surface, radians (`awayTwist`): 0 keeps the clip's.
    twist: f32 = 0,
    /// How much of its turn to the surface the end bone takes, 0 to 1: 1 flat
    /// to it, less leaves it perched nearer the clip's turn (toes on a hold
    /// that slopes into the wall).
    flat: f32 = 1,
    /// The first joint of each finger, `no_node` when none.
    fingers: [max_fingers]u32 = @splat(no_node),
    /// How far each joint of each finger closes, radians.
    curls: [max_fingers]f32 = @splat(0),
    /// 1: a chain longer than two keeps each bone within its joint in the
    /// model's body (`limb_chain.Ranges`).
    limits: u32 = 0,

    /// The goal as a vector.
    pub fn goalOf(self: *const Limb) Vec {
        return vec(self.goal);
    }

    /// Whether the end bone turns to a surface.
    pub fn turnsToSurface(self: *const Limb) bool {
        return math.length3(vec(self.normal))[0] > 0.5;
    }

    /// Whether it bends as a long chain does (`limb_chain.zig`).
    pub fn isLong(self: *const Limb) bool {
        return self.bends > short_bends or (self.limits != 0 and self.bends > 2);
    }
};

/// Everything one character's IK does this frame: its limbs, the body's move
/// and the look. Plain bytes with no padding (the pose cache hashes them).
pub const Solve = extern struct {
    limbs: [max_limbs]Limb = @splat(.{}),
    count: u32 = 0,
    /// The bone the body moves by (the hips), `no_node` for none.
    body: u32 = no_node,
    /// How far it moves, model space.
    offset: [4]f32 = .{ 0, 0, 0, 0 },
    look: look_at.Look = .{},
    /// Which joints its limbs keep within (`limb_chain.Ranges.digest`), 0 for
    /// none: what tells two solves of two bodies apart.
    ranges: u32 = 0,

    /// The limbs in use.
    pub fn list(self: *const Solve) []const Limb {
        return self.limbs[0..@min(self.count, max_limbs)];
    }

    /// Whether it changes the pose at all.
    pub fn any(self: *const Solve) bool {
        for (self.list()) |*limb| {
            if (limb.weight > 0) return true;
        }
        if (self.body != no_node and math.length3(vec(self.offset))[0] > 0) return true;
        return self.look.weight > 0 and self.look.count > 0;
    }

    /// Byte equality.
    pub fn eql(self: *const Solve, other: *const Solve) bool {
        return std.mem.eql(u8, std.mem.asBytes(self), std.mem.asBytes(other));
    }

    /// A 64-bit digest of the bytes.
    pub fn digest(self: *const Solve) u64 {
        return std.hash.Wyhash.hash(0x11b1, std.mem.asBytes(self));
    }
};

comptime {
    std.debug.assert(@sizeOf(Limb) == 4 * 3 + 16 * 5 + 4 * 5 + 4 * max_fingers * 2);
    std.debug.assert(@sizeOf(Solve) == @sizeOf(Limb) * max_limbs + 12 + 16 + @sizeOf(look_at.Look));
}

// ─── Small vector and turn helpers (shared with `look_at.zig` and the tick) ──

/// Three lanes of `lanes` as a vector (the fourth 0).
pub fn vec(lanes: [4]f32) Vec {
    return math.vec3(lanes[0], lanes[1], lanes[2]);
}

/// A vector's three lanes as plain floats (the fourth 0).
pub fn lanesOf(value: Vec) [4]f32 {
    return .{ value[0], value[1], value[2], 0 };
}

/// `value` at unit length, or zero.
pub fn normalized(value: Vec) Vec {
    const length = math.length3(value)[0];
    if (!(length > 1e-9)) return math.vec3_zero;
    return value * math.splat3(1 / length);
}

/// The angle between two directions, radians.
pub fn angleBetween(first: Vec, second: Vec) f32 {
    const cosine = math.dot3(normalized(first), normalized(second))[0];
    return std.math.acos(std.math.clamp(cosine, -1, 1));
}

/// The shortest turn that takes `from`'s direction toward `to`'s, at most
/// `limit` radians of it.
pub fn arc(from: Vec, to: Vec, limit: f32) Quat {
    const start = normalized(from);
    const finish = normalized(to);
    if (math.length3(start)[0] < 0.5 or math.length3(finish)[0] < 0.5) return math.qidentity;
    const angle = angleBetween(start, finish);
    if (!(angle > 1e-6) or !(limit > 0)) return math.qidentity;
    var axis = math.cross3(start, finish);
    if (math.length3(axis)[0] < 1e-6) {
        // Opposite: any axis across `from` does.
        axis = math.cross3(start, math.vec3(1, 0, 0));
        if (math.length3(axis)[0] < 1e-3) axis = math.cross3(start, math.vec3(0, 1, 0));
    }
    return math.quatFromNormAxisAngle(normalized(axis), @min(angle, limit));
}

/// The inverse of a unit quaternion.
pub fn conjugate(quat: Quat) Quat {
    return .{ -quat[0], -quat[1], -quat[2], quat[3] };
}

/// The rotation part of a world matrix (rows normalised, so a scaled parent
/// does not skew it). One that mirrors turns as it says after a mirror across
/// its own x (`mirrored.zig`).
pub fn rotationOf(matrix: Mat) Quat {
    var rows = matrix;
    if (mirrored.isMirror(matrix)) rows[0] = -rows[0];
    for (0..3) |row| {
        const length = math.length3(rows[row])[0];
        if (length > 1e-9) rows[row] = rows[row] * math.splat3(1 / length);
    }
    rows[3] = math.vec4(0, 0, 0, 1);
    return zm.normalize4(zm.quatFromMat(rows));
}

/// A matrix's translation.
pub fn positionOf(matrix: Mat) Vec {
    return math.vec3(matrix[3][0], matrix[3][1], matrix[3][2]);
}

/// The world rotation of `node`'s parent, or none for a root.
pub fn parentRotation(model: *const gltf.Model, world: []const Mat, node: u32) Quat {
    const parent = model.nodes[node].parent orelse return math.qidentity;
    return rotationOf(world[parent]);
}

/// A model-space turn `delta` about a joint, into the joint's local rotation
/// (its parent's world rotation is `parent_rotation`, and mirrors nothing).
pub fn applyWorldDelta(local: Quat, parent_rotation: Quat, delta: Quat) Quat {
    return zm.normalize4(zm.qmul(zm.qmul(zm.qmul(local, parent_rotation), delta), conjugate(parent_rotation)));
}

/// How the own rotation of `node`, of this `scale`, reads in a pose whose world
/// matrices are `world`.
pub fn sideOf(model: *const gltf.Model, world: []const Mat, node: u32, scale: Vec) mirrored.Side {
    const parent = model.nodes[node].parent orelse return .of(false, scale);
    return .of(mirrored.isMirror(world[parent]), scale);
}

/// Turn `node` of `pose`, whose world matrices are `world`, by `delta` in the
/// model's space.
pub fn turnBy(model: *const gltf.Model, pose: *Pose, world: []const Mat, node: u32, delta: Quat) void {
    pose.takeApart(node);
    const side = sideOf(model, world, node, pose.scales[node]);
    pose.rotations[node] = side.write(applyWorldDelta(side.read(pose.rotations[node]), parentRotation(model, world, node), delta));
}

/// Turn it until it stands as `turn` in the model's space.
pub fn turnTo(model: *const gltf.Model, pose: *Pose, world: []const Mat, node: u32, turn: Quat) void {
    pose.takeApart(node);
    const side = sideOf(model, world, node, pose.scales[node]);
    pose.rotations[node] = side.write(zm.normalize4(zm.qmul(turn, conjugate(parentRotation(model, world, node)))));
}

/// `from` toward `to` by `weight`, along the short arc.
pub fn slerpShort(from: Quat, to: Quat, weight: f32) Quat {
    if (!(weight < 1)) return to;
    if (!(weight > 0)) return from;
    const near = if (zm.dot4(from, to)[0] < 0) -to else to;
    return zm.normalize4(zm.slerp(from, near, weight));
}

/// From one turn of a joint to another by the side it `rest`s on: no joint goes
/// half a turn from how it rests, so between two turns that are farther apart
/// than that it goes back the way it came. The way stays the same while either
/// end moves, where the shorter one would change sides.
pub fn slerpByRest(rest: Quat, from: Quat, to: Quat, weight: f32) Quat {
    const start = if (zm.dot4(rest, from)[0] < 0) -from else from;
    const end = if (zm.dot4(rest, to)[0] < 0) -to else to;
    if (!(weight < 1)) return end;
    if (!(weight > 0)) return start;
    // Two that are each half a turn off, on opposite sides: over the rest.
    if (zm.dot4(start, end)[0] < -0.999) {
        const between = if (weight < 0.5) zm.slerp(start, rest, weight * 2) else zm.slerp(rest, end, weight * 2 - 1);
        return zm.normalize4(between);
    }
    return zm.normalize4(zm.slerp(start, end, weight));
}

/// One local matrix: `T·R·S`, as `Pose.locals` composes it.
pub fn localMatrix(translation: Vec, rotation: Quat, scale: Vec) Mat {
    return math.mul(math.mul(zm.scalingV(scale), zm.matFromQuat(rotation)), zm.translationV(translation));
}

/// Every node's world matrix (model space) for `pose`. Caller frees.
pub fn worldOf(allocator: Allocator, model: *const gltf.Model, pose: *const Pose) ![]Mat {
    const locals = try pose.locals(allocator, model);
    defer allocator.free(locals);
    return sampling.worldMatrices(allocator, model, locals);
}

/// Every node's world matrix at rest. Caller frees.
pub fn restWorld(allocator: Allocator, model: *const gltf.Model) ![]Mat {
    var rest = try Pose.initRest(allocator, model);
    defer rest.deinit(allocator);
    return worldOf(allocator, model, &rest);
}

/// The end bone and the `bends` bones above it, root first, in `out`; null
/// when the end is no node or has too few ancestors.
pub fn chainOf(model: *const gltf.Model, end: u32, bends: u32, out: *[max_bends + 1]u32) ?[]const u32 {
    if (end >= model.nodes.len or bends == 0 or bends > max_bends) return null;
    out[bends] = end;
    var node = end;
    var index: usize = bends;
    while (index > 0) {
        index -= 1;
        node = model.nodes[node].parent orelse return null;
        out[index] = node;
    }
    return out[0 .. bends + 1];
}

/// Finger `root` and the first child of each joint below it, in `out`.
pub fn fingerJoints(model: *const gltf.Model, root: u32, out: *[max_finger_joints]u32) []const u32 {
    if (root >= model.nodes.len) return out[0..0];
    var count: usize = 0;
    var node = root;
    while (count < max_finger_joints) {
        out[count] = node;
        count += 1;
        const children = model.nodes[node].children;
        if (children.len == 0 or children[0] >= model.nodes.len) break;
        node = children[0];
    }
    return out[0..count];
}

/// The node called `name`, or null.
pub fn nodeNamed(model: *const gltf.Model, name: []const u8) ?u32 {
    if (name.len == 0) return null;
    for (model.nodes, 0..) |node, index| {
        if (std.mem.eql(u8, node.name, name)) return @intCast(index);
    }
    return null;
}

// ─── Applying a solve ───────────────────────────────────────────────────────

/// Bend `pose` (the clip's, with its layers) by `solve`: the body first, then
/// each limb in order, then the look. Scratch comes from `allocator`.
pub fn apply(allocator: Allocator, model: *const gltf.Model, pose: *Pose, solve: *const Solve) !void {
    return applyWithin(allocator, model, pose, solve, null);
}

/// The same, a limb with `limits` kept within `ranges`.
pub fn applyWithin(allocator: Allocator, model: *const gltf.Model, pose: *Pose, solve: *const Solve, ranges: ?*const limb_chain.Ranges) !void {
    if (!solve.any()) return;
    const rest = try restWorld(allocator, model);
    defer allocator.free(rest);
    try moveBody(allocator, model, pose, solve);
    for (solve.list()) |*limb| try reach(allocator, model, pose, rest, limb, ranges);
    try look_at.apply(allocator, model, pose, rest, &solve.look);
}

/// The body bone moved by the solve's offset, through its parent's frame.
fn moveBody(allocator: Allocator, model: *const gltf.Model, pose: *Pose, solve: *const Solve) !void {
    const body = solve.body;
    if (body >= model.nodes.len) return;
    const offset = vec(solve.offset);
    if (!(math.length3(offset)[0] > 0)) return;
    pose.takeApart(body);
    const parent = model.nodes[body].parent orelse {
        pose.translations[body] += offset;
        return;
    };
    const world = try worldOf(allocator, model, pose);
    defer allocator.free(world);
    const scale = math.length3(world[parent][0])[0];
    if (!(scale > 1e-9)) return;
    const along = math.rotate(conjugate(rotationOf(world[parent])), offset) * math.splat3(1 / scale);
    pose.translations[body] += if (mirrored.isMirror(world[parent])) along * math.vec3(-1, 1, 1) else along;
}

/// One limb toward its goal, by its weight.
fn reach(allocator: Allocator, model: *const gltf.Model, pose: *Pose, rest: []const Mat, limb: *const Limb, ranges: ?*const limb_chain.Ranges) !void {
    if (!(limb.weight > 0)) return;
    var buffer: [max_bends + 1]u32 = undefined;
    const joints = chainOf(model, limb.end, limb.bends, &buffer) orelse return;
    const weight = @min(limb.weight, 1);
    var before: [max_bends + 1]Quat = undefined;
    for (joints, 0..) |joint, index| before[index] = pose.rotations[joint];
    if (limb.isLong()) {
        try bendLong(allocator, model, pose, rest, limb, joints, before[0..joints.len], ranges);
        for (limb.fingers, limb.curls) |finger, curl| curlFinger(model, pose, rest, finger, vec(limb.sole), curl * weight);
        return;
    }

    const end = limb.end;
    const target = blk: {
        const world = try worldOf(allocator, model, pose);
        defer allocator.free(world);
        break :blk endTarget(world, rest, limb);
    };
    const end_final = target.turn;
    const goal = target.origin;

    if (joints.len == 3) {
        try twoBone(allocator, model, pose, joints, goal, vec(limb.pole));
    } else {
        try descend(allocator, model, pose, joints, goal, limb.bend, before[0..joints.len]);
    }

    // The end bone takes the turn chosen above, whatever the chain did.
    {
        const world = try worldOf(allocator, model, pose);
        defer allocator.free(world);
        turnTo(model, pose, world, end, end_final);
    }
    for (joints, 0..) |joint, index| pose.rotations[joint] = slerpShort(before[index], pose.rotations[joint], weight);
    for (limb.fingers, limb.curls) |finger, curl| curlFinger(model, pose, rest, finger, vec(limb.sole), curl * weight);
}

/// A long chain toward its goal, by its weight. Its end goes with the bone
/// above it (a tail's tip, a tentacle's), unless it turns to a surface.
fn bendLong(allocator: Allocator, model: *const gltf.Model, pose: *Pose, rest: []const Mat, limb: *const Limb, joints: []const u32, before: []const Quat, ranges: ?*const limb_chain.Ranges) !void {
    const world = try worldOf(allocator, model, pose);
    defer allocator.free(world);
    const target = endTarget(world, rest, limb);
    const turns = limb.turnsToSurface();
    const tip = if (turns) math.vec3_zero else vec(limb.goal) - target.origin;
    var sides: [max_bends + 1]mirrored.Side = undefined;
    var clips: [max_bends + 1]Quat = undefined;
    for (joints, before, sides[0..joints.len], clips[0..joints.len]) |joint, own, *side, *clip| {
        pose.takeApart(joint);
        side.* = sideOf(model, world, joint, pose.scales[joint]);
        clip.* = side.read(own);
    }
    var chain = limb_chain.Chain.init(world, rest, joints, clips[0..joints.len], .{ .now = parentRotation(model, world, joints[0]), .rest = parentRotation(model, rest, joints[0]) }, tip, limb.bend, if (limb.limits != 0) ranges else null);
    chain.reach(if (turns) target.origin else vec(limb.goal));
    const weight = @min(limb.weight, 1);
    for (joints[0..chain.count], 0..) |joint, index| pose.rotations[joint] = slerpShort(before[index], sides[index].write(chain.locals[index]), weight);
    if (!turns) return;
    const own = zm.normalize4(zm.qmul(target.turn, conjugate(chain.turns[chain.count - 1])));
    pose.rotations[limb.end] = slerpShort(before[chain.count], sides[chain.count].write(own), weight);
}

/// Where a limb's end bone goes: its world turn once solved (the clip's,
/// turned by at most `turn` so the palm faces into the surface), and where its
/// origin must be for the contact point to land on the goal. `world` is the
/// pose before the chain moves (only the end bone's turn is read from it).
pub const EndTarget = struct { turn: Quat, origin: Vec };

/// The `EndTarget` of `limb` from the pose `world` and the `rest` pose.
pub fn endTarget(world: []const Mat, rest: []const Mat, limb: *const Limb) EndTarget {
    const end_rest = rotationOf(rest[limb.end]);
    const end_now = rotationOf(world[limb.end]);
    var turn = end_now;
    if (limb.turnsToSurface()) {
        const sole_now = math.rotate(zm.qmul(conjugate(end_rest), end_now), vec(limb.sole));
        const most = if (limb.flat < 1) @min(limb.turn, angleBetween(sole_now, -vec(limb.normal)) * @max(limb.flat, 0)) else limb.turn;
        turn = zm.normalize4(zm.qmul(end_now, arc(sole_now, -vec(limb.normal), most)));
        if (limb.twist != 0) turn = zm.normalize4(zm.qmul(turn, math.quatFromNormAxisAngle(normalized(vec(limb.normal)), limb.twist)));
    }
    const pad = math.rotate(zm.qmul(conjugate(end_rest), turn), vec(limb.pad));
    return .{ .turn = turn, .origin = vec(limb.goal) - pad };
}

/// How far along the surface the goal must lie from the chain's first joint
/// for `awayTwist` to find a way, metres of the model.
pub const away_least: f32 = 0.05;

/// The `twist` that points `limb`'s end bone away from `root` (its chain's
/// first joint, model space) along the surface, its contact beyond its joint:
/// fingers over a ledge's lip from below it, toes onto a hold. 0 when the
/// surface has no such way (`root` about straight above or below the goal)
/// or the end bone turns to no surface. `world` is the clip's pose.
pub fn awayTwist(world: []const Mat, rest: []const Mat, limb: *const Limb, root: Vec) f32 {
    if (!limb.turnsToSurface()) return 0;
    var untwisted = limb.*;
    untwisted.twist = 0;
    const target = endTarget(world, rest, &untwisted);
    const normal = normalized(vec(limb.normal));
    const along = normalized(reject(vec(limb.goal) - target.origin, normal));
    const away = reject(vec(limb.goal) - root, normal);
    if (math.length3(along)[0] < 0.5 or !(math.length3(away)[0] > away_least)) return 0;
    const wanted = normalized(away);
    return std.math.atan2(math.dot3(math.cross3(along, wanted), normal)[0], math.dot3(along, wanted)[0]);
}

/// An arm or a leg: the analytic solve, then the swivel toward `pole`.
fn twoBone(allocator: Allocator, model: *const gltf.Model, pose: *Pose, joints: []const u32, goal: Vec, pole: Vec) !void {
    const has_pole = math.length3(pole)[0] > 1e-6;
    {
        const world = try worldOf(allocator, model, pose);
        defer allocator.free(world);
        const root = positionOf(world[joints[0]]);
        const middle = positionOf(world[joints[1]]);
        const tip = positionOf(world[joints[2]]);
        const solution = foot_ik.solveTwoBone(root, middle, tip, goal, if (has_pole) pole else math.vec3(0, 0, 1));
        // The middle joint's turn was measured before the root moves, so it
        // goes in first; the root's then carries it.
        turnBy(model, pose, world, joints[1], solution.knee);
        turnBy(model, pose, world, joints[0], solution.hip);
    }
    if (!has_pole) return;
    const world = try worldOf(allocator, model, pose);
    defer allocator.free(world);
    const root = positionOf(world[joints[0]]);
    const middle = positionOf(world[joints[1]]);
    const axis = normalized(positionOf(world[joints[2]]) - root);
    if (math.length3(axis)[0] < 0.5) return;
    const side = reject(middle - root, axis);
    const wanted = reject(pole, axis);
    if (math.length3(side)[0] < 1e-6 or math.length3(wanted)[0] < 1e-6) return;
    const angle = angleBetween(side, wanted);
    const sign: f32 = if (math.dot3(math.cross3(side, wanted), axis)[0] < 0) -1 else 1;
    const swivel = math.quatFromNormAxisAngle(axis * math.splat3(sign), angle);
    turnBy(model, pose, world, joints[0], swivel);
}

/// `value` without its part along the unit `axis`.
fn reject(value: Vec, axis: Vec) Vec {
    return value - axis * math.splat3(math.dot3(value, axis)[0]);
}

/// A chain of any other length: each joint, from the end's parent up, turns
/// the end toward the goal; a fixed number of passes; then each joint is held
/// within `bend` of where the clip had it.
fn descend(allocator: Allocator, model: *const gltf.Model, pose: *Pose, joints: []const u32, goal: Vec, bend: f32, before: []const Quat) !void {
    const end = joints[joints.len - 1];
    for (0..ccd_passes) |_| {
        var index = joints.len - 1;
        while (index > 0) {
            index -= 1;
            const joint = joints[index];
            const world = try worldOf(allocator, model, pose);
            defer allocator.free(world);
            const pivot = positionOf(world[joint]);
            const turn = arc(positionOf(world[end]) - pivot, goal - pivot, std.math.pi);
            turnBy(model, pose, world, joint, turn);
        }
    }
    for (joints[0 .. joints.len - 1], before[0 .. joints.len - 1]) |joint, clip| {
        const now = pose.rotations[joint];
        const angle = 2 * std.math.acos(std.math.clamp(@abs(zm.dot4(clip, now)[0]), 0, 1));
        if (angle > bend and angle > 1e-6) pose.rotations[joint] = slerpShort(clip, now, bend / angle);
    }
}

/// The axis finger joint `joint` closes about, in its own frame: across the
/// finger and the way the palm faces, so it closes toward the palm.
fn curlAxis(model: *const gltf.Model, rest: []const Mat, joints: []const u32, index: usize, sole: Vec) ?Vec {
    const joint = joints[index];
    const here = positionOf(rest[joint]);
    const along = if (index + 1 < joints.len)
        positionOf(rest[joints[index + 1]]) - here
    else if (model.nodes[joint].parent) |parent| here - positionOf(rest[parent]) else return null;
    const axis = normalized(math.cross3(along, sole));
    if (math.length3(axis)[0] < 0.5) return null;
    return normalized(math.rotate(conjugate(rotationOf(rest[joint])), axis));
}

/// Finger joint `joint`, of this `scale` and turned `own`, closed `angle`
/// radians more about `axis` of its frame.
fn closed(model: *const gltf.Model, rest: []const Mat, joint: u32, scale: Vec, own: Quat, axis: Vec, angle: f32) Quat {
    const side = sideOf(model, rest, joint, scale);
    return side.write(zm.normalize4(zm.qmul(math.quatFromNormAxisAngle(axis, angle), side.read(own))));
}

/// Every joint of finger `root` closed `angle` radians more toward the palm.
pub fn curlFinger(model: *const gltf.Model, pose: *Pose, rest: []const Mat, root: u32, sole: Vec, angle: f32) void {
    if (angle == 0 or root >= model.nodes.len) return;
    var buffer: [max_finger_joints]u32 = undefined;
    const joints = fingerJoints(model, root, &buffer);
    for (joints, 0..) |joint, index| {
        const axis = curlAxis(model, rest, joints, index, sole) orelse continue;
        pose.takeApart(joint);
        pose.rotations[joint] = closed(model, rest, joint, pose.scales[joint], pose.rotations[joint], axis, angle);
    }
}

/// Where finger `root`'s joints would be (model space, its tip last) with each
/// closed `angle` radians more than in `pose`, the hand where `world` has it.
/// A finger of fewer than `max_finger_joints` nodes whose last has no child
/// (no tip node) gets a tip four fifths as far again as the segment before it.
pub fn fingerPoints(model: *const gltf.Model, pose: *const Pose, world: []const Mat, rest: []const Mat, root: u32, sole: Vec, angle: f32, out: *[max_finger_joints + 1]Vec) []const Vec {
    if (root >= model.nodes.len) return out[0..0];
    var buffer: [max_finger_joints]u32 = undefined;
    const joints = fingerJoints(model, root, &buffer);
    var parent: Mat = if (model.nodes[root].parent) |hand| world[hand] else math.identity();
    for (joints, 0..) |joint, index| {
        var rotation = pose.rotations[joint];
        if (curlAxis(model, rest, joints, index, sole)) |axis| rotation = closed(model, rest, joint, pose.scales[joint], rotation, axis, angle);
        parent = math.mul(localMatrix(pose.translations[joint], rotation, pose.scales[joint]), parent);
        out[index] = positionOf(parent);
    }
    var count = joints.len;
    if (count >= 2 and count < max_finger_joints and model.nodes[joints[count - 1]].children.len == 0) {
        // No tip node: the last bone as long as four fifths of the one before,
        // along its own length axis (the way its parent reached it).
        const local = pose.translations[joints[count - 1]] * math.splat3(0.8);
        out[count] = positionOf(math.mul(zm.translationV(local), parent));
        count += 1;
    }
    return out[0..count];
}

/// What one limb touches with, in a solved pose.
pub const Contact = struct {
    /// The contact point (model space).
    point: Vec,
    /// The way the palm or sole faces (model space, unit).
    sole: Vec,
    /// The chain's first joint (model space).
    root: Vec,
    /// The chain's length, joint to joint (model space).
    length: f32,
};

/// `limb`'s contact in the pose whose world matrices are `world`; null when
/// its chain is not in the model.
pub fn contactOf(model: *const gltf.Model, world: []const Mat, rest: []const Mat, limb: *const Limb) ?Contact {
    var buffer: [max_bends + 1]u32 = undefined;
    const joints = chainOf(model, limb.end, limb.bends, &buffer) orelse return null;
    const to_now = zm.qmul(conjugate(rotationOf(rest[limb.end])), rotationOf(world[limb.end]));
    var length: f32 = 0;
    for (joints[1..], joints[0 .. joints.len - 1]) |joint, above| length += math.length3(positionOf(world[joint]) - positionOf(world[above]))[0];
    return .{
        .point = positionOf(world[limb.end]) + math.rotate(to_now, vec(limb.pad)),
        .sole = normalized(math.rotate(to_now, vec(limb.sole))),
        .root = positionOf(world[joints[0]]),
        .length = length,
    };
}

/// How many points `chainPoints` gives at most.
pub const chain_points = max_bends + 3;

/// Where `limb`'s chain would be with `pose` (the clip's, with its layers)
/// bent toward `limb` alone by `weight` (1: all the way), after the body bone `body` moved
/// by `offset`: its joints, root first, then its contact point, then the end
/// bone's top over its contact (the contact moved against the sole as far as
/// the pad lies below the end joint at rest: a foot's instep over its toes),
/// in the model's space, in `out`. Null when the chain is not in the model.
/// What `limb_ik_clear.zig` casts along.
pub fn chainPoints(allocator: Allocator, model: *const gltf.Model, pose: *const Pose, rest: []const Mat, body: u32, offset: Vec, limb: *const Limb, weight: f32, ranges: ?*const limb_chain.Ranges, out: *[chain_points]Vec) !?[]const Vec {
    var buffer: [max_bends + 1]u32 = undefined;
    const joints = chainOf(model, limb.end, limb.bends, &buffer) orelse return null;
    var bent = try pose.clone(allocator);
    defer bent.deinit(allocator);
    var solve = Solve{ .count = 1, .body = body, .offset = lanesOf(offset) };
    solve.limbs[0] = limb.*;
    solve.limbs[0].weight = weight;
    solve.limbs[0].fingers = @splat(no_node);
    try moveBody(allocator, model, &bent, &solve);
    try reach(allocator, model, &bent, rest, &solve.limbs[0], ranges);
    const world = try worldOf(allocator, model, &bent);
    defer allocator.free(world);
    for (joints, 0..) |joint, index| out[index] = positionOf(world[joint]);
    const contact = contactOf(model, world, rest, &solve.limbs[0]) orelse return null;
    out[joints.len] = contact.point;
    const below = @max(0, math.dot3(vec(limb.pad), normalized(vec(limb.sole)))[0]);
    out[joints.len + 1] = contact.point - contact.sole * math.splat3(below);
    return out[0 .. joints.len + 2];
}

test {
    _ = @import("limb_ik_tests.zig");
}
