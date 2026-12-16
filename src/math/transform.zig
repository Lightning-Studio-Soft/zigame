/// Transform: position + rotation + scale → model matrix.
const std = @import("std");
const math = @import("vec.zig");
const zm = @import("zmath");
const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;

pub const Transform = struct {
    position: Vec = math.vec3_zero,
    rotation: Quat = math.qidentity,
    scale: Vec = math.vec3_one,

    pub const ident = Transform{};

    /// Compose TRS into a model matrix: T * R * S.
    pub fn toMat4(self: Transform) Mat {
        const s = math.scalingV(self.scale);
        const r = math.quatToMat(self.rotation);
        const t = math.translationV(self.position);
        return zm.mul(s, zm.mul(r, t));
    }

    /// Translate by offset.
    pub fn translate(self: Transform, offset: Vec) Transform {
        return .{
            .position = self.position + offset,
            .rotation = self.rotation,
            .scale = self.scale,
        };
    }

    /// Set uniform scale.
    pub fn withScale(self: Transform, s: f32) Transform {
        return .{
            .position = self.position,
            .rotation = self.rotation,
            .scale = math.vec3(s, s, s),
        };
    }

    /// Set non-uniform scale.
    pub fn withScaleVec(self: Transform, s: Vec) Transform {
        return .{
            .position = self.position,
            .rotation = self.rotation,
            .scale = s,
        };
    }

    /// Set rotation from axis-angle.
    pub fn withRotation(self: Transform, axis: Vec, angle: f32) Transform {
        return .{
            .position = self.position,
            .rotation = math.quatFromAxisAngle(axis, angle),
            .scale = self.scale,
        };
    }

    /// Get the forward direction (-Z in local space, rotated).
    pub fn forward(self: Transform) Vec {
        return math.rotate(self.rotation, math.vec3_forward);
    }

    /// Get the right direction (+X in local space, rotated).
    pub fn right(self: Transform) Vec {
        return math.rotate(self.rotation, math.vec3_right);
    }

    /// Get the up direction (+Y in local space, rotated).
    pub fn up(self: Transform) Vec {
        return math.rotate(self.rotation, math.vec3_up);
    }
};

test {
    _ = @import("transform_tests.zig");
}
