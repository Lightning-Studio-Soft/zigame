//! Look-at for the head and eyes (docs/RENDERING.md → "Animation" → "Limb
//! IK" → "Look-at"): a list of bones, each with the most it may turn, and a
//! point; each bone, from the top of the hierarchy down, turns its face toward
//! the point by its share of what is left, never past its limit.
//!
//! **Shares.** A bone's share is its limit over the sum of its own and the
//! largest chain of limits listed under it: `Neck 30, Head 50, LeftEye 25,
//! RightEye 25` turns the neck 30/105 of the way, the head 50/75 of what is
//! left and each eye all the rest, so a small glance is mostly eyes and a
//! large one mostly neck, and every bone stops at its limit.
//!
//! **Which way is the face.** The model's front at rest (+Z in glTF, `front`)
//! carried through each bone's turn since rest: no axis to name per bone.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_mod = @import("pose.zig");
const limb_ik = @import("limb_ik.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Pose = pose_mod.Pose;

/// Most bones one look turns.
pub const max_bones = 6;

/// What the head and eyes look at this frame. Plain bytes.
pub const Look = extern struct {
    /// The bones that turn, node indices, as listed.
    bones: [max_bones]u32 = @splat(limb_ik.no_node),
    /// The most each turns from the clip's, radians.
    limits: [max_bones]f32 = @splat(0),
    count: u32 = 0,
    /// The point looked at, model space.
    target: [4]f32 = .{ 0, 0, 0, 0 },
    /// 0 (the clip) to 1.
    weight: f32 = 0,
    /// The way the face looked at rest, model space.
    front: [4]f32 = .{ 0, 0, 1, 0 },

    /// The bones in use.
    pub fn list(self: *const Look) []const u32 {
        return self.bones[0..@min(self.count, max_bones)];
    }
};

comptime {
    std.debug.assert(@sizeOf(Look) == max_bones * 8 + 4 + 16 + 4 + 16);
}

/// How many of `ancestor`'s parents lead to `node` (null when it is not above it).
fn depthBelow(model: *const gltf.Model, ancestor: u32, node: u32) ?u32 {
    var steps: u32 = 0;
    var walk = model.nodes[node].parent;
    while (walk) |parent| : (walk = model.nodes[parent].parent) {
        steps += 1;
        if (parent == ancestor) return steps;
        if (steps > 512) return null;
    }
    return null;
}

/// How many ancestors `node` has.
fn depthOf(model: *const gltf.Model, node: u32) u32 {
    var steps: u32 = 0;
    var walk = model.nodes[node].parent;
    while (walk) |parent| : (walk = model.nodes[parent].parent) {
        steps += 1;
        if (steps > 512) break;
    }
    return steps;
}

/// The listed bone nearest above `index`'s bone, or null.
fn listedParent(model: *const gltf.Model, look: *const Look, index: usize) ?usize {
    const bones = look.list();
    var best: ?usize = null;
    var best_steps: u32 = std.math.maxInt(u32);
    for (bones, 0..) |bone, other| {
        if (other == index or bone >= model.nodes.len) continue;
        const steps = depthBelow(model, bone, bones[index]) orelse continue;
        if (steps < best_steps) {
            best_steps = steps;
            best = other;
        }
    }
    return best;
}

/// Each listed bone's share of the turn left when it is reached.
pub fn shares(model: *const gltf.Model, look: *const Look) [max_bones]f32 {
    const bones = look.list();
    var below: [max_bones]f32 = @splat(0);
    var out: [max_bones]f32 = @splat(0);
    var parents: [max_bones]?usize = @splat(null);
    var depths: [max_bones]u32 = @splat(0);
    for (bones, 0..) |bone, index| {
        if (bone >= model.nodes.len) continue;
        parents[index] = listedParent(model, look, index);
        depths[index] = depthOf(model, bone);
    }
    // Deepest first: each bone adds its own chain to its listed parent's.
    var order = sortedByDepth(look, &depths);
    std.mem.reverse(usize, order.slice());
    for (order.slice()) |index| {
        const chain = look.limits[index] + below[index];
        if (parents[index]) |parent| below[parent] = @max(below[parent], chain);
    }
    for (bones, 0..) |_, index| {
        const total = look.limits[index] + below[index];
        out[index] = if (total > 0) look.limits[index] / total else 0;
    }
    return out;
}

const Order = struct {
    items: [max_bones]usize = undefined,
    len: usize = 0,
    fn slice(self: *Order) []usize {
        return self.items[0..self.len];
    }
};

/// The listed bones, the top of the hierarchy first (ties in listed order).
fn sortedByDepth(look: *const Look, depths: *const [max_bones]u32) Order {
    var order = Order{};
    for (look.list(), 0..) |_, index| {
        order.items[order.len] = index;
        order.len += 1;
    }
    const Context = struct {
        depths: *const [max_bones]u32,
        fn lessThan(context: @This(), first: usize, second: usize) bool {
            if (context.depths[first] != context.depths[second]) return context.depths[first] < context.depths[second];
            return first < second;
        }
    };
    std.sort.insertion(usize, order.slice(), Context{ .depths = depths }, Context.lessThan);
    return order;
}

/// Turn the listed bones of `pose` toward the look's point (`rest` is the
/// model's world matrices at rest).
pub fn apply(allocator: Allocator, model: *const gltf.Model, pose: *Pose, rest: []const Mat, look: *const Look) !void {
    if (!(look.weight > 0) or look.count == 0) return;
    const weight = @min(look.weight, 1);
    const share = shares(model, look);
    var depths: [max_bones]u32 = @splat(0);
    for (look.list(), 0..) |bone, index| {
        if (bone < model.nodes.len) depths[index] = depthOf(model, bone);
    }
    var order = sortedByDepth(look, &depths);
    const target = limb_ik.vec(look.target);
    const front = limb_ik.vec(look.front);
    for (order.slice()) |index| {
        const bone = look.bones[index];
        if (bone >= model.nodes.len) continue;
        const world = try limb_ik.worldOf(allocator, model, pose);
        defer allocator.free(world);
        const now = limb_ik.rotationOf(world[bone]);
        const facing = math.rotate(zm.qmul(limb_ik.conjugate(limb_ik.rotationOf(rest[bone])), now), front);
        const wanted = target - limb_ik.positionOf(world[bone]);
        const amount = @min(limb_ik.angleBetween(facing, wanted) * share[index], look.limits[index]) * weight;
        const turn = limb_ik.arc(facing, wanted, amount);
        pose.rotations[bone] = limb_ik.applyWorldDelta(pose.rotations[bone], limb_ik.parentRotation(model, world, bone), turn);
    }
}

/// The way `bone` faces in a pose whose world matrices are `world` (model space).
pub fn facingOf(world: []const Mat, rest: []const Mat, bone: u32, front: Vec) Vec {
    const turn = zm.qmul(limb_ik.conjugate(limb_ik.rotationOf(rest[bone])), limb_ik.rotationOf(world[bone]));
    return limb_ik.normalized(math.rotate(turn, front));
}

test {
    _ = @import("look_at_tests.zig");
}
