//! A pose: every node's translation, rotation and scale, before any of it is
//! composed into a matrix (docs/RENDERING.md → "Animation" → "Blending").
//!
//! One clip sampled into a pose and composed (`locals`) is exactly what
//! `animator.evaluateLocals` returns — the same numbers through the same
//! operations, so a single clip renders bit for bit as it did before poses
//! existed. Two or more are blended here, in TRS, where blending means
//! something: translations and scales interpolate, rotations slerp along the
//! short arc. Blending matrices instead would shear and shrink every joint
//! caught between two rotations.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const sampling = @import("animator.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;

/// How a node is drawn that a file may give as one matrix
/// (`gltf.Node.has_matrix`).
const Given = enum(u8) {
    /// By the pose's numbers: the file gives it as a move, a turn and a size.
    parts,
    /// By the file's matrix, to the bit: nothing has turned it.
    matrix,
    /// By the pose's numbers, which were those of its matrix: something turned
    /// it.
    apart,
    /// By the file's matrix, whatever turns it: no such numbers make it.
    sheared,
};

pub const Pose = struct {
    translations: []Vec,
    rotations: []Quat,
    scales: []Vec,
    /// One a node, on a model with nodes its file gives as matrices; empty on
    /// any other.
    given: []Given = &.{},

    /// The model's rest pose (each node's own TRS from the file). Caller
    /// `deinit`s with the same allocator.
    pub fn initRest(allocator: Allocator, model: *const gltf.Model) !Pose {
        const count = model.nodes.len;
        const translations = try allocator.alloc(Vec, count);
        errdefer allocator.free(translations);
        const rotations = try allocator.alloc(Quat, count);
        errdefer allocator.free(rotations);
        const scales = try allocator.alloc(Vec, count);
        errdefer allocator.free(scales);
        const given: []Given = for (model.nodes) |*node| {
            if (node.has_matrix) break try allocator.alloc(Given, count);
        } else &.{};
        var pose = Pose{ .translations = translations, .rotations = rotations, .scales = scales, .given = given };
        pose.reset(model);
        return pose;
    }

    pub fn deinit(self: *Pose, allocator: Allocator) void {
        allocator.free(self.translations);
        allocator.free(self.rotations);
        allocator.free(self.scales);
        allocator.free(self.given);
        self.* = undefined;
    }

    /// A copy. Caller `deinit`s with the same allocator.
    pub fn clone(self: *const Pose, allocator: Allocator) !Pose {
        const translations = try allocator.dupe(Vec, self.translations);
        errdefer allocator.free(translations);
        const rotations = try allocator.dupe(Quat, self.rotations);
        errdefer allocator.free(rotations);
        const scales = try allocator.dupe(Vec, self.scales);
        errdefer allocator.free(scales);
        return .{ .translations = translations, .rotations = rotations, .scales = scales, .given = try allocator.dupe(Given, self.given) };
    }

    /// Take every node from `other`, a pose of the same model.
    pub fn copyFrom(self: *Pose, other: *const Pose) void {
        @memcpy(self.translations, other.translations);
        @memcpy(self.rotations, other.rotations);
        @memcpy(self.scales, other.scales);
        @memcpy(self.given, other.given);
    }

    /// Back to the model's rest pose, without allocating.
    pub fn reset(self: *Pose, model: *const gltf.Model) void {
        for (model.nodes, 0..) |*node, index| {
            const rest = node.rest();
            self.translations[index] = rest.move;
            self.rotations[index] = rest.turn;
            self.scales[index] = rest.size;
        }
        if (self.given.len == 0) return;
        for (model.nodes, self.given) |*node, *given| {
            given.* = if (!node.has_matrix) .parts else if (node.isSheared()) .sheared else .matrix;
        }
    }

    /// `node` is drawn by this pose's numbers from here on, and no more by the
    /// matrix its file may give it: whoever changes one asks for it. A bone
    /// whose matrix shears stays as it is.
    pub fn takeApart(self: *Pose, node: usize) void {
        if (self.given.len > 0 and self.given[node] == .matrix) self.given[node] = .apart;
    }

    /// The same where `other` has it so, which this pose takes something of.
    pub fn takeApartAs(self: *Pose, other: *const Pose, node: usize) void {
        if (other.given.len > 0 and other.given[node] == .apart) self.takeApart(node);
    }

    /// Whether `node` is drawn by the matrix its file gives it.
    pub fn isGiven(self: *const Pose, node: usize) bool {
        return self.given.len > 0 and (self.given[node] == .matrix or self.given[node] == .sheared);
    }

    /// Whether `clip` may move `node`. The file's own clips move none that it
    /// gives as a matrix (glTF forbids it); a kept pose and a borrowed clip do.
    pub fn follows(self: *const Pose, clip: *const gltf.Animation, node: usize) bool {
        return self.given.len == 0 or clip.source != .model or self.given[node] == .parts;
    }

    /// Overwrite the components `clip`'s channels drive with their value at
    /// `time` (keyframe sampling clamps to the first and last key; wrapping
    /// a looping clip is the caller's). A channel for translation only leaves
    /// rotation and scale where they were — glTF does not require all three.
    pub fn sample(self: *Pose, clip: *const gltf.Animation, time: f32) void {
        self.sampleChannels(clip, time, null);
    }

    /// `sample` for the nodes `moves` is true of; the rest stay as they are.
    pub fn sampleOn(self: *Pose, clip: *const gltf.Animation, time: f32, moves: []const bool) void {
        self.sampleChannels(clip, time, moves);
    }

    inline fn sampleChannels(self: *Pose, clip: *const gltf.Animation, time: f32, moves: ?[]const bool) void {
        const count = self.translations.len;
        for (clip.channels) |channel| {
            // `gltf.zig` rejects an out-of-range channel target at parse time;
            // this only covers a clip built by hand (the animator's tests).
            if (channel.node >= count) continue;
            if (moves) |mask| if (!mask[channel.node]) continue;
            if (!self.follows(clip, channel.node)) continue;
            self.takeApart(channel.node);
            const sampler = clip.samplers[channel.sampler];
            switch (channel.path) {
                .translation => self.translations[channel.node] = sampling.sampleVec3(sampler, time),
                .rotation => self.rotations[channel.node] = sampling.sampleQuat(sampler, time),
                .scale => self.scales[channel.node] = sampling.sampleVec3(sampler, time),
                // Morph-target weights are not a node transform.
                .weights => {},
            }
        }
    }

    /// Move this pose `weight` of the way toward `other` (0 leaves it, 1
    /// copies `other` exactly — no `a + (b - a) * 1` rounding): translations
    /// and scales lerp, rotations slerp along the shorter arc.
    pub fn blendToward(self: *Pose, other: *const Pose, weight: f32) void {
        if (!(weight > 0)) return;
        if (weight >= 1) return self.copyFrom(other);
        for (0..self.given.len) |node| self.takeApartAs(other, node);
        for (self.translations, other.translations) |*mine, theirs| mine.* = math.lerp(mine.*, theirs, weight);
        for (self.scales, other.scales) |*mine, theirs| mine.* = math.lerp(mine.*, theirs, weight);
        for (self.rotations, other.rotations) |*mine, theirs| mine.* = zm.slerp(mine.*, theirs, weight);
    }

    /// `blendToward` for the nodes `moves` is true of; the rest keep every bit.
    pub fn blendOn(self: *Pose, other: *const Pose, weight: f32, moves: []const bool) void {
        if (!(weight > 0)) return;
        for (moves, 0..) |on, index| {
            if (!on) continue;
            if (weight >= 1) {
                self.translations[index] = other.translations[index];
                self.rotations[index] = other.rotations[index];
                self.scales[index] = other.scales[index];
                if (self.given.len > 0) self.given[index] = other.given[index];
                continue;
            }
            self.takeApartAs(other, index);
            self.translations[index] = math.lerp(self.translations[index], other.translations[index], weight);
            self.scales[index] = math.lerp(self.scales[index], other.scales[index], weight);
            self.rotations[index] = zm.slerp(self.rotations[index], other.rotations[index], weight);
        }
    }

    /// Add `weight` of how the nodes `moves` is true of got from `still` to
    /// `moved`: what they travelled, how they turned and how they grew.
    ///
    /// The turn is taken in the bone's own space and goes under the turn it
    /// has here (`zm.qmul(a, b)` is "a, then b"): a chest turned left that
    /// recoils leans back along the way it faces, not the way the clip faced.
    pub fn addMovement(self: *Pose, still: *const Pose, moved: *const Pose, weight: f32, moves: []const bool) void {
        for (moves, 0..) |on, index| {
            if (!on) continue;
            self.takeApartAs(still, index);
            self.takeApartAs(moved, index);
            self.translations[index] += (moved.translations[index] - still.translations[index]) * math.splat(weight);
            self.scales[index] *= math.lerp(math.splat(1), ratio(moved.scales[index], still.scales[index]), weight);
            const before = still.rotations[index];
            // Not turned at all: the rotation under it, to the bit.
            if (@reduce(.And, moved.rotations[index] == before)) continue;
            const turn = zm.qmul(moved.rotations[index], Quat{ -before[0], -before[1], -before[2], before[3] });
            const part = if (weight >= 1) turn else zm.slerp(math.qidentity, turn, weight);
            self.rotations[index] = zm.normalize4(zm.qmul(part, self.rotations[index]));
        }
    }

    /// One local matrix per node, composed exactly as
    /// `animator.evaluateLocals` composes them (scale, then rotation, then
    /// translation; a node with a baked `matrix` keeps the file's matrix until
    /// something turns it, `takeApart`).
    pub fn locals(self: *const Pose, allocator: Allocator, model: *const gltf.Model) ![]Mat {
        const result = try allocator.alloc(Mat, model.nodes.len);
        for (model.nodes, 0..) |*node, index| {
            result[index] = if (self.isGiven(index))
                node.matrix
            else
                math.mul(math.scalingV(self.scales[index]), math.mul(math.quatToMat(self.rotations[index]), math.translationV(self.translations[index])));
        }
        return result;
    }
};

/// `to / from` a lane at a time; a lane with no size to grow from is 1.
fn ratio(to: Vec, from: Vec) Vec {
    const one: Vec = @splat(1);
    const tiny: Vec = @splat(1e-9);
    const grows = @abs(from) > tiny;
    return @select(f32, grows, to / @select(f32, grows, from, one), one);
}

test {
    _ = @import("pose_tests.zig");
    _ = @import("matrix_bones_tests.zig");
}
