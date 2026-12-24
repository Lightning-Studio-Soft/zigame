//! **Where a character's face is while it plays** (docs/STORY.md → "Framing").
//! A camera that keeps somebody in the picture needs their eyes, and how tall a
//! model is does not say where those are: it sits, it crouches, its hair is up.
//! The bone its head turns on does.
//!
//! What is answered is not the head of this very step but the middle of where the
//! clip has it: a camera that went up and down with somebody's breath would have
//! the whole world breathe instead of them. A clip that goes round counts as a
//! whole, so the answer stands still. One that plays once (somebody sits down)
//! counts from a little before now to a little after, so the picture goes along.
//! It is a function of the clip and its time with nothing remembered: the same
//! moment is the same picture however a scene got there.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const gltf = @import("../assets/gltf.zig");
const sampling = @import("animator.zig");
const Animator = @import("../components/animator.zig").Animator;

const Vec = math.Vec;
const Mat = math.Mat;

/// A face, in the space of the entity its model is on.
pub const Face = struct {
    /// Between the eyes.
    eyes: Vec,
    /// How far the top of the head is above them.
    crown: f32,
};

/// How far up the eyes are, from the neck's joint (0) to the top of what is drawn
/// (1), hair and hat too. Rigs put the head's own joint anywhere from the base of
/// the skull to between the eyes, and the neck's in one place: a grown-up, a child
/// and a toy that is half head all come out within 3 % of their height.
const eyes_over_neck: f32 = 0.45;
/// The same from the head's joint, for a rig without a neck.
const eyes_over_head: f32 = 0.35;
/// The joint a head hangs on is its neck when it is no further below it than this
/// many times what is drawn over the head's.
const longest_neck: f32 = 1.2;
/// The smallest head there is, as a share of the model's height, for a model
/// that draws nothing over the joint.
const least_head: f32 = 0.06;
/// A head whose joint is lower than this share of the model's height is not
/// one: a part of the mesh that is only called so.
const least_height: f32 = 0.4;

/// Seconds of a clip that plays once that count on each side of now.
const beside: f32 = 0.75;
/// How many moments of a clip the middle is taken of.
const moments: usize = 12;
/// Deepest chain of bones from a head down to the root.
const max_chain: usize = 64;

/// The bone a head turns on: `Head`, or the first one with that word in its name
/// (`mixamorig:Head`, `Bip01 Head`, `J_Bip_C_Head`, `Head_M`). Null when the model
/// has none.
pub fn headOf(model: *const gltf.Model) ?u32 {
    var found: ?u32 = null;
    for (model.nodes, 0..) |node, index| {
        const joint: u32 = @intCast(index);
        if (!namesHead(node.name) or !isJoint(model, joint)) continue;
        if (std.ascii.eqlIgnoreCase(node.name, "head")) return joint;
        if (found == null) found = joint;
    }
    return found;
}

/// Words that make a bone something beside the head: its tip, or what steers it.
const no_head = [_][]const u8{ "top", "end", "tip", "nub", "ik", "ctrl", "control", "target", "aim", "look" };

/// Whether "head" is a word of its own in a name, as in `CharHead` and not in
/// `Forehead` or `headset`.
fn namesHead(name: []const u8) bool {
    var found = false;
    var start: usize = 0;
    while (start < name.len) {
        if (!std.ascii.isAlphabetic(name[start])) {
            start += 1;
            continue;
        }
        var end = start + 1;
        while (end < name.len and std.ascii.isAlphabetic(name[end])) : (end += 1) {
            if (std.ascii.isUpper(name[end]) and std.ascii.isLower(name[end - 1])) break;
        }
        const word = name[start..end];
        if (std.ascii.eqlIgnoreCase(word, "head")) found = true;
        for (no_head) |other| if (std.ascii.eqlIgnoreCase(word, other)) return false;
        start = end;
    }
    return found;
}

/// A skinned model turns its joints; one of parts turns any of them.
fn isJoint(model: *const gltf.Model, node: u32) bool {
    if (model.skins.len == 0) return true;
    for (model.skins) |skin| if (std.mem.findScalar(u32, skin.joints, node) != null) return true;
    return false;
}

/// Where the face of `model` is as `playing` has it, or null for a model with no
/// head. `to_entity` is what its import settings put between the file and the
/// entity; `span` is how low and how high it is drawn there, at rest.
pub fn of(model: *const gltf.Model, to_entity: Mat, span: [2]f32, playing: ?*const Animator) ?Face {
    const head = headOf(model) orelse return null;
    const rest = math.mul(placeOf(model, head, null, 0), to_entity);
    const joint = rest[3];
    const tall = span[1] - span[0];
    if (!(tall > 0) or joint[1] - span[0] < least_height * tall) return null;
    const drawn = @max(span[1] - joint[1], least_head * tall);
    var up = eyes_over_head * drawn;
    if (model.nodes[head].parent) |below| {
        const neck = joint[1] - math.mul(placeOf(model, below, null, 0), to_entity)[3][1];
        if (neck > 0 and neck <= longest_neck * drawn) up = eyes_over_neck * (neck + drawn) - neck;
    }
    const still = math.vec3(joint[0], joint[1] + up, joint[2]);
    var face: Face = .{ .eyes = still, .crown = drawn - up };
    const animator = playing orelse return face;

    const held: Held = .{ .model = model, .head = head, .to_entity = to_entity, .in_head = math.mul(pointOf(still), zm.inverse(rest)) };
    face.eyes = held.middleOf(animator.getClip(), animator.time, animator.loop) orelse still;
    if (animator.from_clip_len > 0) {
        const before = held.middleOf(animator.getFromClip(), animator.from_time, animator.from_loop) orelse still;
        face.eyes = math.lerp(before, face.eyes, animator.fadeWeight());
    }
    // The travel of the clip moves the entity, and the model stays on it.
    if (animator.root_motion) face.eyes = math.vec3(still[0], face.eyes[1], still[2]);
    return if (@reduce(.And, face.eyes - face.eyes == math.splat(0))) face else null;
}

/// A point that is fixed to a head.
const Held = struct {
    model: *const gltf.Model,
    head: u32,
    to_entity: Mat,
    /// Where the point is, as the head's bone sees it.
    in_head: Vec,

    /// The middle of the places a clip has it at.
    fn middleOf(self: *const Held, name: []const u8, time: f32, loop: bool) ?Vec {
        const clip = self.model.findAnimation(name) orelse return null;
        var sum = math.splat(0);
        for (0..moments) |index| {
            const share = (@as(f32, @floatFromInt(index)) + 0.5) / @as(f32, moments);
            const moment = if (loop) share * clip.duration else std.math.clamp(time + (share * 2 - 1) * beside, 0, clip.duration);
            sum += math.mul(self.in_head, math.mul(placeOf(self.model, self.head, clip, moment), self.to_entity));
        }
        const middle = sum / math.splat(@as(f32, moments));
        return math.vec3(middle[0], middle[1], middle[2]);
    }
};

fn pointOf(place: Vec) Vec {
    return math.vec4(place[0], place[1], place[2], 1);
}

/// The matrix of one node in the file's own space, `clip` at `time` moving it and
/// everything it hangs on; at rest without one.
fn placeOf(model: *const gltf.Model, node: u32, clip: ?*const gltf.Animation, time: f32) Mat {
    var place = math.identity();
    var next: ?u32 = node;
    for (0..max_chain) |_| {
        const index = next orelse break;
        place = math.mul(place, localOf(model, index, clip, time));
        next = model.nodes[index].parent;
    }
    return place;
}

fn localOf(model: *const gltf.Model, index: u32, clip: ?*const gltf.Animation, time: f32) Mat {
    const node = &model.nodes[index];
    if (node.has_matrix) return node.matrix;
    var translation = node.translation;
    var rotation = node.rotation;
    var scale = node.scale;
    if (clip) |moves| for (moves.channels) |channel| {
        if (channel.node != index) continue;
        const sampler = moves.samplers[channel.sampler];
        switch (channel.path) {
            .translation => translation = sampling.sampleVec3(sampler, time),
            .rotation => rotation = sampling.sampleQuat(sampler, time),
            .scale => scale = sampling.sampleVec3(sampler, time),
            .weights => {},
        }
    };
    return math.mul(math.scalingV(scale), math.mul(math.quatToMat(rotation), math.translationV(translation)));
}

test {
    _ = @import("face_tests.zig");
}
