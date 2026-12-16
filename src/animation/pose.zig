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

pub const Pose = struct {
    translations: []Vec,
    rotations: []Quat,
    scales: []Vec,

    /// The model's rest pose (each node's own TRS from the file). Caller
    /// `deinit`s with the same allocator.
    pub fn initRest(allocator: Allocator, model: *const gltf.Model) !Pose {
        const count = model.nodes.len;
        const translations = try allocator.alloc(Vec, count);
        errdefer allocator.free(translations);
        const rotations = try allocator.alloc(Quat, count);
        errdefer allocator.free(rotations);
        const scales = try allocator.alloc(Vec, count);
        for (model.nodes, 0..) |node, index| {
            translations[index] = node.translation;
            rotations[index] = node.rotation;
            scales[index] = node.scale;
        }
        return .{ .translations = translations, .rotations = rotations, .scales = scales };
    }

    pub fn deinit(self: *Pose, allocator: Allocator) void {
        allocator.free(self.translations);
        allocator.free(self.rotations);
        allocator.free(self.scales);
        self.* = undefined;
    }

    /// Back to the model's rest pose, without allocating.
    pub fn reset(self: *Pose, model: *const gltf.Model) void {
        for (model.nodes, 0..) |node, index| {
            self.translations[index] = node.translation;
            self.rotations[index] = node.rotation;
            self.scales[index] = node.scale;
        }
    }

    /// Overwrite the components `clip`'s channels drive with their value at
    /// `time` (keyframe sampling clamps to the first and last key; wrapping
    /// a looping clip is the caller's). A channel for translation only leaves
    /// rotation and scale where they were — glTF does not require all three.
    pub fn sample(self: *Pose, clip: *const gltf.Animation, time: f32) void {
        const count = self.translations.len;
        for (clip.channels) |channel| {
            // `gltf.zig` rejects an out-of-range channel target at parse time;
            // this only covers a clip built by hand (the animator's tests).
            if (channel.node >= count) continue;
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
        if (weight >= 1) {
            @memcpy(self.translations, other.translations);
            @memcpy(self.rotations, other.rotations);
            @memcpy(self.scales, other.scales);
            return;
        }
        for (self.translations, other.translations) |*mine, theirs| mine.* = math.lerp(mine.*, theirs, weight);
        for (self.scales, other.scales) |*mine, theirs| mine.* = math.lerp(mine.*, theirs, weight);
        for (self.rotations, other.rotations) |*mine, theirs| mine.* = zm.slerp(mine.*, theirs, weight);
    }

    /// One local matrix per node, composed exactly as
    /// `animator.evaluateLocals` composes them (scale, then rotation, then
    /// translation; a node with a baked `matrix` keeps the file's matrix —
    /// glTF forbids animating it).
    pub fn locals(self: *const Pose, allocator: Allocator, model: *const gltf.Model) ![]Mat {
        const result = try allocator.alloc(Mat, model.nodes.len);
        for (model.nodes, 0..) |node, index| {
            result[index] = if (node.has_matrix)
                node.matrix
            else
                math.mul(math.scalingV(self.scales[index]), math.mul(math.quatToMat(self.rotations[index]), math.translationV(self.translations[index])));
        }
        return result;
    }
};

test {
    _ = @import("pose_tests.zig");
}
