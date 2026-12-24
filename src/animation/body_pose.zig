//! **The pose a physics body gives a character** (docs/PHYSICS.md → "A
//! character that falls"): the last thing laid over what its clips, layers and
//! limbs made, so everything that asks for its pose (the renderer, a sword in
//! its hand, its cloth, the next fall) sees the body lying where it lies.
//!
//! The simulation leaves a `BodyPose` beside the entity each tick, the way
//! limb IK leaves its `Solve`: never saved, gone with Stop. It holds the turn
//! of each part's bone and where the pelvis is, in the model's own space, and
//! how much of each shows. Only turns are taken: every bone keeps its length,
//! whatever the solver did with a joint. A get-up clip plays UNDER it, on the
//! ragdoll's own clock, so the `Animator` and its states are never touched.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const gltf = @import("../assets/gltf.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const body_plan = @import("../physics/body_plan.zig");
const pose_mod = @import("pose.zig");
const limb_ik = @import("limb_ik.zig");
const mirrored = @import("mirrored.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Pose = pose_mod.Pose;
const Quat = math.Quat;
const Vec = math.Vec;

/// Most parts one body has (`components.Ragdoll`).
pub const max_parts = 32;
/// `BodyPose.clip` when none plays under it.
pub const no_clip: u32 = std.math.maxInt(u32);
/// A pelvis that went farther than this in one step, metres, was put there:
/// that was no movement, and it has no speed.
pub const teleport_distance: f32 = 1;

/// What the body is doing with the character.
pub const Hold = enum(u32) {
    none,
    /// It has it: the clips hold still until it lets go.
    limp,
    /// It gets up: the clips play on underneath, and move nothing.
    rising,
};

/// What the simulation makes of one character's pose this tick. Plain bytes
/// with no padding, so two alike compare equal.
pub const BodyPose = extern struct {
    count: u32 = 0,
    hold: Hold = .none,
    /// Whether any of `rocks` turns anything.
    rocked: u32 = 0,
    /// The model's import settings: from the file's space to the entity's.
    root: [4][4]f32 = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } },
    /// How much of the pelvis's place shows, 0 to 1.
    placed: f32 = 0,
    /// The pelvis's bone, in the file's space.
    pelvis: [3]f32 = .{ 0, 0, 0 },
    /// The clip that gets it up (`model.animations`), where it is, how much of
    /// it shows on the parts' bones and how much on every other bone.
    clip: u32 = no_clip,
    clip_time: f32 = 0,
    clip_share: f32 = 0,
    clip_rest: f32 = 0,
    /// Each part's bone, the pelvis first and every part after the one above
    /// it, how much of its turn shows, and the turn in the file's space.
    bones: [max_parts]u32 = @splat(0),
    shares: [max_parts]f32 = @splat(0),
    turns: [max_parts][4]f32 = @splat(.{ 0, 0, 0, 1 }),
    /// How far a push has each part's bone turned from where the clip has it
    /// (`physics/ragdoll_rocking.zig`): an axis times an angle, in the frame
    /// of the node above it. Laid over the clips before `turns` are.
    rocks: [max_parts][3]f32 = @splat(.{ 0, 0, 0 }),

    /// Whether it changes the pose at all.
    pub fn any(self: *const BodyPose) bool {
        if (self.placed > 0 or self.rocked != 0 or self.clipShows()) return true;
        for (self.shares[0..@min(self.count, max_parts)]) |share| {
            if (share > 0) return true;
        }
        return false;
    }

    pub fn clipShows(self: *const BodyPose) bool {
        return self.clip != no_clip and (self.clip_share > 0 or self.clip_rest > 0);
    }

    pub fn eql(self: *const BodyPose, other: *const BodyPose) bool {
        return std.mem.eql(u8, std.mem.asBytes(self), std.mem.asBytes(other));
    }

    /// The same body in the world, for an entity that is drawn at `to` and
    /// stood at `from` when this was made (its world matrices): what keeps a
    /// body lying where it lies while its entity is moved under it.
    pub fn carried(self: *const BodyPose, from: math.Mat, to: math.Mat) BodyPose {
        var out = self.*;
        const root: math.Mat = .{ self.root[0], self.root[1], self.root[2], self.root[3] };
        const there = math.mul(root, to);
        const here = math.mul(root, from);
        const moved = zm.mul(zm.mul(math.vec4(self.pelvis[0], self.pelvis[1], self.pelvis[2], 1), here), zm.inverse(there));
        out.pelvis = .{ moved[0], moved[1], moved[2] };
        const turn = zm.qmul(limb_ik.rotationOf(here), limb_ik.conjugate(limb_ik.rotationOf(there)));
        for (out.turns[0..@min(self.count, max_parts)]) |*own| own.* = zm.normalize4(zm.qmul(own.*, turn));
        return out;
    }

    /// The same bones, all of them where the clips have them: what one that
    /// starts to move them came from.
    pub fn atEase(self: *const BodyPose) BodyPose {
        var out = self.*;
        out.placed = 0;
        out.clip_share = 0;
        out.clip_rest = 0;
        out.shares = @splat(0);
        out.rocks = @splat(.{ 0, 0, 0 });
        return out;
    }

    /// Something short to tell two poses apart by; equal ones are equal.
    pub fn digest(self: *const BodyPose) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(self));
    }

    /// The pose `share` of the way from this one to `next`: what is drawn
    /// between two steps. One that starts or ends is `next` at once.
    pub fn toward(self: *const BodyPose, next: *const BodyPose, share: f32) BodyPose {
        if (self.count != next.count or !std.mem.eql(u32, self.bones[0..], next.bones[0..])) return next.*;
        var out = next.*;
        out.placed = std.math.lerp(self.placed, next.placed, share);
        if (self.placed > 0 and next.placed > 0) {
            for (&out.pelvis, self.pelvis, next.pelvis) |*lane, from, to| lane.* = std.math.lerp(from, to, share);
        }
        if (self.clip == next.clip) {
            // A clip that started over is not played backwards.
            if (next.clip_time >= self.clip_time) out.clip_time = std.math.lerp(self.clip_time, next.clip_time, share);
            out.clip_share = std.math.lerp(self.clip_share, next.clip_share, share);
            out.clip_rest = std.math.lerp(self.clip_rest, next.clip_rest, share);
        }
        out.rocked = self.rocked | next.rocked;
        for (0..@min(self.count, max_parts)) |part| {
            for (&out.rocks[part], self.rocks[part], next.rocks[part]) |*lane, from, to| lane.* = std.math.lerp(from, to, share);
            out.shares[part] = std.math.lerp(self.shares[part], next.shares[part], share);
            if (self.shares[part] > 0 and next.shares[part] > 0) {
                out.turns[part] = limb_ik.slerpShort(self.turns[part], next.turns[part], share);
            } else if (self.shares[part] > 0) out.turns[part] = self.turns[part];
        }
        return out;
    }
};

comptime {
    std.debug.assert(@sizeOf(BodyPose) == 4 * 27 + max_parts * (4 + 4 + 16 + 12));
}

/// A body's pose, and the world matrix of the entity it is told from.
pub const Laid = struct {
    body: BodyPose,
    matrix: math.Mat,

    /// Where the pelvis is in the world.
    pub fn pelvisAt(self: *const Laid) Vec {
        const root: math.Mat = .{ self.body.root[0], self.body.root[1], self.body.root[2], self.body.root[3] };
        const at = zm.mul(math.vec4(self.body.pelvis[0], self.body.pelvis[1], self.body.pelvis[2], 1), math.mul(root, self.matrix));
        return math.vec3(at[0], at[1], at[2]);
    }
};

/// How a body lay as the step that took a character began: the clips' own pose,
/// written as a body's. Left beside it for that one step, for what is drawn
/// between two (`scene/smooth_motion.zig`).
pub const Began = struct { laid: Laid };

/// What the last tick left beside `entity`, or null when it changes nothing.
pub fn of(world: *const World, entity: Entity) ?*const BodyPose {
    const body = world.getComponent(entity, BodyPose) orelse return null;
    return if (body.any()) body else null;
}

/// What `entity`'s body does with it now.
pub fn holdOf(world: *const World, entity: Entity) Hold {
    const body = world.getComponent(entity, BodyPose) orelse return .none;
    return body.hold;
}

/// How much of `entity`'s pose is its own and not its body's, 0 to 1: what is
/// left for its feet to be planted with. A push that only rocks it leaves them.
pub fn freedom(world: *const World, entity: Entity) f32 {
    const body = world.getComponent(entity, BodyPose) orelse return 1;
    if (body.hold == .limp) return 0;
    return 1 - std.math.clamp(@max(body.placed, body.clip_share), 0, 1);
}

/// The store of every `BodyPose`, or null while no entity ever had one, so a
/// loop over many asks once.
pub fn storeOf(world: *const World) ?*@import("../ecs/erased_store.zig").ErasedStore {
    const store = world.getStore(component_meta.typeId(BodyPose)) orelse return null;
    return if (store.entities().len > 0) store else null;
}

/// Lay `body` over `pose`.
pub fn apply(allocator: Allocator, model: *const gltf.Model, pose: *Pose, body: *const BodyPose) error{OutOfMemory}!void {
    const count = @min(body.count, max_parts);
    if (body.clipShows() and body.clip < model.animations.len) {
        // What the clip leaves out rests, as when it plays by itself.
        var under = try Pose.initRest(allocator, model);
        defer under.deinit(allocator);
        under.sample(&model.animations[body.clip], body.clip_time);
        for (0..pose.rotations.len) |node| {
            const part = std.mem.indexOfScalar(u32, body.bones[0..count], @intCast(node)) != null;
            const share = if (part) body.clip_share else body.clip_rest;
            if (!(share > 0)) continue;
            pose.takeApartAs(&under, node);
            pose.translations[node] = math.lerp(pose.translations[node], under.translations[node], share);
            pose.rotations[node] = limb_ik.slerpByRest(model.nodes[node].rest().turn, pose.rotations[node], under.rotations[node], share);
            pose.scales[node] = math.lerp(pose.scales[node], under.scales[node], share);
        }
    }
    if (body.rocked != 0) for (0..count) |part| {
        const bone = body.bones[part];
        if (bone >= pose.rotations.len) continue;
        const rock = math.vec3(body.rocks[part][0], body.rocks[part][1], body.rocks[part][2]);
        const angle = math.length3(rock)[0];
        if (!(angle > 1e-6)) continue;
        pose.takeApart(bone);
        pose.rotations[bone] = zm.normalize4(zm.qmul(pose.rotations[bone], math.quatFromNormAxisAngle(rock / math.splat3(angle), angle)));
    };
    const over = anyMirrored(pose);
    for (0..count) |part| {
        const bone = body.bones[part];
        if (bone >= pose.rotations.len) continue;
        if (part == 0 and body.placed > 0) {
            const above = if (model.nodes[bone].parent) |parent| nodeMatrix(model, pose, parent) else math.identity();
            const inverse = zm.inverse(above);
            const wanted = zm.mul(math.vec4(body.pelvis[0], body.pelvis[1], body.pelvis[2], 1), inverse);
            const there = math.vec3(wanted[0], wanted[1], wanted[2]);
            const from = pose.translations[bone];
            // A clip's place that is no number, or past the end of the world,
            // has no part in it.
            const known = body_plan.Place{ .at = from };
            pose.takeApart(bone);
            pose.translations[bone] = if (known.isInWorld()) math.lerp(from, there, body.placed) else there;
        }
        const share = body.shares[part];
        if (!(share > 0)) continue;
        const rises = body.hold == .rising;
        const turn = zm.normalize4(zm.qmul(body.turns[part], limb_ik.conjugate(turnAbove(model, pose, if (rises) body else null, bone, over))));
        const own = if (over) sideOf(model, pose, bone).write(turn) else turn;
        pose.takeApart(bone);
        pose.rotations[bone] = if (share >= 1) own else if (rises) limb_ik.slerpByRest(model.nodes[bone].rest().turn, pose.rotations[bone], own, share) else limb_ik.slerpShort(pose.rotations[bone], own, share);
    }
}

/// How the node above `node` is turned in `pose`, in the file's space. `over`:
/// some bone is mirrored.
///
/// With `body`, as the body itself has it: from the part `node` hangs from on,
/// it is that part's own turn. So one that gets up goes to its clips by how its
/// joints bend (`limb_ik.slerpByRest`). By the way its parts point, an arm came
/// to be half a turn from where it was going while the trunk turned upright
/// under it, and went on around the other side.
fn turnAbove(model: *const gltf.Model, pose: *const Pose, body: ?*const BodyPose, node: u32, over: bool) Quat {
    var turn = math.qidentity;
    var walk = model.nodes[node].parent;
    var steps: u32 = 0;
    while (walk) |above| : (steps += 1) {
        if (steps > gltf.max_node_depth) break;
        if (body) |own| if (std.mem.indexOfScalar(u32, own.bones[0..@min(own.count, max_parts)], above)) |part| {
            if (own.shares[part] > 0) return zm.normalize4(zm.qmul(turn, own.turns[part]));
        };
        const own = pose.rotations[above];
        turn = zm.qmul(turn, if (over) sideOf(model, pose, above).read(own) else own);
        walk = model.nodes[above].parent;
    }
    return zm.normalize4(turn);
}

/// Whether any bone of `pose` has a negative scale.
fn anyMirrored(pose: *const Pose) bool {
    for (pose.scales) |scale| if (@reduce(.Or, scale < math.vec3_zero)) return true;
    return false;
}

/// How the own rotation of `node` reads in `pose`.
fn sideOf(model: *const gltf.Model, pose: *const Pose, node: u32) mirrored.Side {
    var over = false;
    var walk = model.nodes[node].parent;
    var steps: u32 = 0;
    while (walk) |above| : (steps += 1) {
        if (steps > gltf.max_node_depth) break;
        over = over != mirrored.mirrors(pose.scales[above]);
        walk = model.nodes[above].parent;
    }
    return .of(over, pose.scales[node]);
}

/// `node`'s own matrix in `pose` (`Pose.locals` for one).
fn localOf(model: *const gltf.Model, pose: *const Pose, node: u32) math.Mat {
    if (pose.isGiven(node)) return model.nodes[node].matrix;
    return limb_ik.localMatrix(pose.translations[node], pose.rotations[node], pose.scales[node]);
}

/// `node`'s matrix in `pose`, in the file's space.
pub fn nodeMatrix(model: *const gltf.Model, pose: *const Pose, node: u32) math.Mat {
    var matrix = localOf(model, pose, node);
    var walk = model.nodes[node].parent;
    var steps: u32 = 0;
    while (walk) |above| : (steps += 1) {
        if (steps > gltf.max_node_depth) break;
        matrix = math.mul(matrix, localOf(model, pose, above));
        walk = model.nodes[above].parent;
    }
    return matrix;
}

test {
    _ = @import("body_pose_tests.zig");
}
