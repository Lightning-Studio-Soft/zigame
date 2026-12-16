//! TAA's camera jitter (docs/RENDERING.md → "Screen-space effects" → "TAA"):
//! the sub-pixel offset of frame n, and a `Camera` that applies it to another
//! camera's projection. Pure maths over `scene/camera`, no GPU.
const std = @import("std");
const math = @import("../math/vec.zig");
const camera_mod = @import("../scene/camera/camera.zig");

const Mat = math.Mat;
const Vec = math.Vec;
const Camera = camera_mod.Camera;

/// How many distinct offsets the jitter cycles through.
pub const sequence_length: u32 = 8;

/// Element `index` of the Halton sequence in `base` (in [0, 1)).
pub fn halton(index: u32, base: u32) f32 {
    var fraction: f32 = 1;
    var result: f32 = 0;
    var remaining = index;
    while (remaining > 0) {
        fraction /= @floatFromInt(base);
        result += fraction * @as(f32, @floatFromInt(remaining % base));
        remaining /= base;
    }
    return result;
}

/// Frame `frame`'s offset in pixels, each axis in [-0.5, 0.5): Halton (2, 3)
/// from index 1, the usual TAA pattern — well spread after any few frames.
pub fn offset(frame: u64) [2]f32 {
    const index: u32 = @intCast(frame % sequence_length + 1);
    return .{ halton(index, 2) - 0.5, halton(index, 3) - 0.5 };
}

/// `projection` moved by `pixels` (x right, y down) on a `width` × `height`
/// image: every clip position shifts by that many pixels, whatever its w, so
/// it works for perspective and orthographic alike.
pub fn jitterProjection(projection: Mat, pixels: [2]f32, width: f32, height: f32) Mat {
    const ndc_x = 2.0 * pixels[0] / width;
    const ndc_y = -2.0 * pixels[1] / height;
    var moved = projection;
    // zmath is row-vector (`clip = p * M`): clip.x gains ndc_x * clip.w when
    // column 0 gains ndc_x times column 3.
    for (0..4) |row| {
        moved[row][0] += ndc_x * projection[row][3];
        moved[row][1] += ndc_y * projection[row][3];
    }
    return moved;
}

/// A camera that is `base` with its projection jittered (`jitterProjection`)
/// for an image of `width` × `height`.
pub const JitteredCamera = struct {
    base: Camera,
    pixels: [2]f32,
    width: f32,
    height: f32,

    pub fn camera(self: *const JitteredCamera) Camera {
        return Camera.init(self, &vtable);
    }

    pub fn viewMatrix(self: *const JitteredCamera) Mat {
        return self.base.vtable.viewMatrix(self.base.ptr);
    }

    pub fn projectionMatrix(self: *const JitteredCamera, aspect: f32) Mat {
        return jitterProjection(self.base.vtable.projectionMatrix(self.base.ptr, aspect), self.pixels, self.width, self.height);
    }

    pub fn position(self: *const JitteredCamera) Vec {
        return self.base.vtable.position(self.base.ptr);
    }

    const vtable = Camera.vtableFor(JitteredCamera);
};

test {
    _ = @import("taa_jitter_tests.zig");
}
