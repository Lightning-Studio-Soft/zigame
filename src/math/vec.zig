/// Math types backed by zmath SIMD.
/// Re-exports zmath primitives with ergonomic constructors.
///
/// zmath stores matrices row-major and transforms row vectors (`p * M`, translation in
/// row 3). That memory layout is exactly what WGSL reads as a column-major `mat4x4`
/// used as `M * p`, so matrices upload as they are — see `matToColMajor`.
const std = @import("std");
const zm = @import("zmath");

// ============================================================================
// Core types from zmath
// ============================================================================

/// 4-component SIMD vector. Used for Vec2, Vec3, Vec4 — always 4 lanes.
pub const Vec = zm.Vec;

/// 4x4 row-major matrix (4 row vectors).
pub const Mat = zm.Mat;

/// Quaternion (same layout as Vec).
pub const Quat = zm.Quat;

// ============================================================================
// Constructors
// ============================================================================

/// Create a 2D vector (z=0, w=0).
pub inline fn vec2(vx: f32, vy: f32) Vec {
    return zm.f32x4(vx, vy, 0, 0);
}

/// Create a 3D vector (w=0).
pub inline fn vec3(vx: f32, vy: f32, vz: f32) Vec {
    return zm.f32x4(vx, vy, vz, 0);
}

/// Create a 4D vector.
pub inline fn vec4(vx: f32, vy: f32, vz: f32, vw: f32) Vec {
    return zm.f32x4(vx, vy, vz, vw);
}

// ============================================================================
// Constants
// ============================================================================

pub const vec3_zero = zm.f32x4(0, 0, 0, 0);
pub const vec3_one = zm.f32x4(1, 1, 1, 0);
pub const vec3_up = zm.f32x4(0, 1, 0, 0);
pub const vec3_down = zm.f32x4(0, -1, 0, 0);
pub const vec3_forward = zm.f32x4(0, 0, -1, 0);
pub const vec3_back = zm.f32x4(0, 0, 1, 0);
pub const vec3_right = zm.f32x4(1, 0, 0, 0);
pub const vec3_left = zm.f32x4(-1, 0, 0, 0);

pub const vec2_zero = zm.f32x4(0, 0, 0, 0);
pub const vec2_one = zm.f32x4(1, 1, 0, 0);

// ============================================================================
// Accessors (index into SIMD lane)
// ============================================================================

pub inline fn x(v: Vec) f32 {
    return v[0];
}
pub inline fn y(v: Vec) f32 {
    return v[1];
}
pub inline fn z(v: Vec) f32 {
    return v[2];
}
pub inline fn w(v: Vec) f32 {
    return v[3];
}

// ============================================================================
// Operations (thin wrappers for readability)
// ============================================================================

pub const normalize3 = zm.normalize3;
pub const cross3 = zm.cross3;
pub const dot3 = zm.dot3;
pub const length3 = zm.length3;
pub const lerp = zm.lerp;

/// Scalar splat into all 4 lanes.
pub const splat = zm.f32x4s;

/// Broadcast a scalar for vec3 arithmetic (all four lanes, so `w` stays finite).
pub inline fn splat3(value: f32) Vec {
    return zm.f32x4s(value);
}

// ============================================================================
// Matrix operations
// ============================================================================

pub const identity = zm.identity;
pub const mul = zm.mul;
pub const transpose = zm.transpose;
/// Where the eye of the camera at `place` is, and 1. Without perspective it sees every point from a
/// place of its own: then the way to it, which is the same everywhere, and 0. So
/// `normalize(eye.xyz - point * eye.w)` in a shader is the way from `point` to the eye.
pub fn eyeOf(view_proj: Mat, place: Vec) [4]f32 {
    if (view_proj[0][3] != 0 or view_proj[1][3] != 0 or view_proj[2][3] != 0) return .{ place[0], place[1], place[2], 1 };
    const back = normalize3(vec3(-view_proj[0][2], -view_proj[1][2], -view_proj[2][2]));
    return .{ back[0], back[1], back[2], 0 };
}

pub const lookAtRh = zm.lookAtRh;
/// A view matrix from a DIRECTION rather than from a target point.
///
/// ⚠ Prefer this over `lookAtRh(pos, pos + direction, up)` whenever the
/// direction is computed: `pos + direction` rounds in f32, and the `eye -
/// focus` subtraction inside `lookAtRh` then gives back a DIFFERENT vector
/// than the one that went in. At `pos = (4.2, 3.0, 5.2)` and a straight-down
/// `direction = (3.8e-15, -1, -4.4e-8)` the round trip yields exactly
/// `(0, 1, 0)`, which is parallel to the up vector — `cross3` of the two is
/// zero, `normalize3` of that is NaN, and the whole matrix is NaN with nothing
/// on screen to say so (the editor's 2D preview, 2026-09-06;
/// `editor/preview_2d_tests.zig`).
pub const lookToRh = zm.lookToRh;
pub const perspectiveFovRh = zm.perspectiveFovRh;
pub const orthographicOffCenterRh = zm.orthographicOffCenterRh;
pub const rotationX = zm.rotationX;
pub const rotationY = zm.rotationY;
pub const rotationZ = zm.rotationZ;
pub const translation = zm.translation;
pub const translationV = zm.translationV;
pub const scaling = zm.scaling;
pub const scalingV = zm.scalingV;

// ============================================================================
// Quaternion operations
// ============================================================================

pub const qidentity = zm.f32x4(0, 0, 0, 1);
pub const quatFromAxisAngle = zm.quatFromAxisAngle;
pub const quatFromNormAxisAngle = zm.quatFromNormAxisAngle;
pub const quatToMat = zm.quatToMat;
pub const qmul = zm.qmul;
pub const slerp = zm.slerp;
pub const rotate = zm.rotate;

// ============================================================================
// Scalar utilities
// ============================================================================

pub fn toRadians(degrees: f32) f32 {
    return degrees * (@as(f32, std.math.pi) / 180.0);
}

pub fn toDegrees(radians: f32) f32 {
    return radians * (180.0 / @as(f32, std.math.pi));
}

pub fn lerpf(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

pub fn clampf(val: f32, min_val: f32, max_val: f32) f32 {
    return @max(min_val, @min(max_val, val));
}

pub fn smoothstep(edge0: f32, edge1: f32, val: f32) f32 {
    const t = clampf((val - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// ============================================================================
// GPU upload helpers
// ============================================================================

/// Flatten a Mat for GPU upload as the column-major `mat4x4<f32>` WGSL multiplies
/// with `M * p`.
///
/// zmath's row-vector convention (`p * M`) means row `i` of `m` is column `i` of the
/// equivalent column-vector matrix, so the rows go out in order, untransposed.
/// (Transposing here would only be right for shaders written as `p * M`.)
pub fn matToColMajor(m: Mat) [16]f32 {
    var result: [16]f32 = undefined;
    inline for (0..4) |i| {
        result[i * 4 + 0] = m[i][0];
        result[i * 4 + 1] = m[i][1];
        result[i * 4 + 2] = m[i][2];
        result[i * 4 + 3] = m[i][3];
    }
    return result;
}

/// Get raw bytes of a Mat for GPU upload (see `matToColMajor`).
pub fn matToBytes(m: Mat) [64]u8 {
    const floats = matToColMajor(m);
    return @bitCast(floats);
}

test {
    _ = @import("vec_tests.zig");
}
