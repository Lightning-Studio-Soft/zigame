//! An offset turned by a body's rotation, for the joints and the vehicles.
//! Not zmath's `rotate`: a recorded match depends on these very roundings.
const math = @import("../math/vec.zig");

/// Rotate `offset` by the quaternion `rotation` (x, y, z, w).
pub fn rotate(rotation: math.Quat, offset: math.Vec) math.Vec {
    const qx = rotation[0];
    const qy = rotation[1];
    const qz = rotation[2];
    const qw = rotation[3];
    const tx = 2 * (qy * offset[2] - qz * offset[1]);
    const ty = 2 * (qz * offset[0] - qx * offset[2]);
    const tz = 2 * (qx * offset[1] - qy * offset[0]);
    return math.vec3(
        offset[0] + qw * tx + (qy * tz - qz * ty),
        offset[1] + qw * ty + (qz * tx - qx * tz),
        offset[2] + qw * tz + (qx * ty - qy * tx),
    );
}
