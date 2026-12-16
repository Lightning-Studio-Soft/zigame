//! Where a sprite's or a tile's quad sits in the world: its centre and its
//! half-width and half-height vectors. Pure maths, so `zig build test` holds
//! the two ways of getting it to one answer (`sprite_basis_tests.zig`).

const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Vec = math.Vec;
const Mat = math.Mat;

pub const Basis = struct { center: Vec, right: Vec, up: Vec };

/// The quad basis from a world `Transform`: `local_center`/`half_extent` are
/// the entity's own (unscaled) local units — `Sprite`'s pivot-adjusted centre
/// and half-`size`, or a tilemap cell's offset and half-`cell_size`.
/// `Transform.scale` is applied here, exactly like every other renderable
/// (`Transform.toMat4`), rather than being folded into the caller's local
/// units.
pub fn fromTransform(transform: *const Transform, local_center: [2]f32, half_extent: [2]f32) Basis {
    const right_dir = transform.right();
    const up_dir = transform.up();
    const scale_x = transform.scale[0];
    const scale_y = transform.scale[1];
    const center = transform.position +
        right_dir * math.splat3(scale_x * local_center[0]) +
        up_dir * math.splat3(scale_y * local_center[1]);
    return .{
        .center = center,
        .right = right_dir * math.splat3(scale_x * half_extent[0]),
        .up = up_dir * math.splat3(scale_y * half_extent[1]),
    };
}

/// The same basis read straight off a world matrix (row vectors: rows 0 and
/// 1 are the scaled X and Y axes, row 3 the position), with no
/// decomposition into a rotation and back. `fromTransform` of the matrix's
/// decomposition is this, to rounding: the scaled axis is the axis either
/// way, and a mirrored X folds its sign into the scale and back out. At
/// 100,000 sprites the decomposition was a quarter of the sprite pass
/// (2026-12-08).
pub fn fromMatrix(world: Mat, local_center: [2]f32, half_extent: [2]f32) Basis {
    const axis_x = math.vec3(world[0][0], world[0][1], world[0][2]);
    const axis_y = math.vec3(world[1][0], world[1][1], world[1][2]);
    const origin = math.vec3(world[3][0], world[3][1], world[3][2]);
    return .{
        .center = origin + axis_x * math.splat3(local_center[0]) + axis_y * math.splat3(local_center[1]),
        .right = axis_x * math.splat3(half_extent[0]),
        .up = axis_y * math.splat3(half_extent[1]),
    };
}

test {
    _ = @import("sprite_basis_tests.zig");
}
