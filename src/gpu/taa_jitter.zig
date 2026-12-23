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

/// Where frame `age` of one unbroken view puts its samples, when they fall in
/// `turn` places, in whole fours, before they start again (`temporal_upscaler.zig`).
/// Frame 0 leaves them in the middle of their pixels: a picture alone is not
/// moved. The places are Halton's, in the order of `shuffled`.
pub fn turned(age: u32, turn: u32) [2]f32 {
    if (age == 0) return .{ 0, 0 };
    const frame = age - 1;
    const index = shuffled(frame % @max(turn, 1), frame / 4) + 1;
    return .{ halton(index, 2) - 0.5, halton(index, 3) - 0.5 };
}

/// Which place comes at `index` of a turn: every four in a row are Halton's own four,
/// which lie well apart, but which of them comes first is luck, and `four`, how many
/// fours went by before, makes it another on every turn. In Halton's order a place is
/// a fixed step from the one before. Where the ground moves by just that step a frame,
/// all samples fall on the same spots of it, and a thin line between them was not seen
/// for dozens of frames. In any order that comes back, some stripes as fine as the pixels
/// never swing the way `unrest_of` in `temporal.wgsl` knows them by. `taa_jitter_tests.zig`
/// tries every speed and every place.
fn shuffled(index: u32, four: u32) u32 {
    var luck = (four +% 309) *% 0x9E3779B9;
    luck ^= luck >> 15;
    luck *%= 0x85EBCA6B;
    luck ^= luck >> 13;
    var places = [4]u32{ 0, 1, 2, 3 };
    for ([_]u32{ 3, 2, 1 }) |last| {
        std.mem.swap(u32, &places[last], &places[luck % (last + 1)]);
        luck /= last + 1;
    }
    return index / 4 * 4 + places[index % 4];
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
    /// The screen's shape. A picture drawn at another size is rounded to whole
    /// pixels (docs/RENDERING.md → "Render scale"), and its own shape would
    /// be a little off the screen's.
    aspect: f32,

    pub fn camera(self: *const JitteredCamera) Camera {
        return Camera.init(self, &vtable);
    }

    pub fn viewMatrix(self: *const JitteredCamera) Mat {
        return self.base.vtable.viewMatrix(self.base.ptr);
    }

    pub fn projectionMatrix(self: *const JitteredCamera, aspect: f32) Mat {
        _ = aspect;
        return jitterProjection(self.base.vtable.projectionMatrix(self.base.ptr, self.aspect), self.pixels, self.width, self.height);
    }

    pub fn position(self: *const JitteredCamera) Vec {
        return self.base.vtable.position(self.base.ptr);
    }

    const vtable = Camera.vtableFor(JitteredCamera);
};

test {
    _ = @import("taa_jitter_tests.zig");
}
