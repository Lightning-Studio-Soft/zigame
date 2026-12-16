//! **A collider's footprint on the ground** (docs/SCALE.md → "Flow fields",
//! "Attacks"): the shape a static `Collider` covers on the crowd's ground
//! plane, rotated and scaled the way the physics backends read it. One
//! definition serves three readers:
//!
//! - an **obstacle** blocks every cell whose centre is inside it, when it
//!   stands in the band a unit walks in (`system.layCollider`);
//! - a **target** is every cell inside it — a base is an area the swarm
//!   arrives at from every side, not the one cell its origin is in;
//! - an **attackable** is hurt by every unit within reach of its edge
//!   (`distanceTo`), which is what "units attack what they reach" measures.
//!
//! A box is its rectangle under the collider's rotation (a box tilted off the
//! vertical is read as its rectangle in the rotated frame, as before); a sphere
//! and a capsule are discs of their radius. Every operation is an IEEE basic
//! one, so a footprint is the same on every machine.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Vec = math.Vec;

pub const Footprint = struct {
    centre_x: f32,
    centre_y: f32,
    centre_z: f32,
    /// A box's half extents along its own X and Z; a disc's radius in `half_x`.
    half_x: f32,
    half_y: f32,
    half_z: f32,
    round: bool,
    /// The collider's rotation inverted: world offsets into the box's frame.
    inverse: math.Quat,
    /// The farthest the shape reaches from its centre on the ground plane.
    reach: f32,

    /// The footprint of `collider` on an entity at `position` / `rotation` /
    /// `scale`, or null for a shape with no footprint (a plane is the floor,
    /// a mesh or a convex hull is not read).
    pub fn of(collider: *const components.Collider, position: Vec, rotation: math.Quat, scale: Vec) ?Footprint {
        const factor: [3]f32 = if (collider.scaled) .{ @max(@abs(scale[0]), 0.001), @max(@abs(scale[1]), 0.001), @max(@abs(scale[2]), 0.001) } else .{ 1, 1, 1 };
        const centre = position + math.rotate(rotation, math.vec3(collider.offset[0] * factor[0], collider.offset[1] * factor[1], collider.offset[2] * factor[2]));
        var half: [3]f32 = undefined;
        var round = false;
        switch (collider.shape) {
            .box => half = .{ @max(collider.size[0], 0.001) * factor[0], @max(collider.size[1], 0.001) * factor[1], @max(collider.size[2], 0.001) * factor[2] },
            .sphere => {
                const radius = @max(collider.radius, 0.001) * @max(factor[0], @max(factor[1], factor[2]));
                half = .{ radius, radius, radius };
                round = true;
            },
            .capsule => {
                const radius = @max(collider.radius, 0.001) * @max(factor[0], factor[2]);
                half = .{ radius, @max(collider.height, 0.001) * factor[1] / 2, radius };
                round = true;
            },
            .plane, .mesh, .convex => return null,
        }
        return .{
            .centre_x = centre[0],
            .centre_y = centre[1],
            .centre_z = centre[2],
            .half_x = half[0],
            .half_y = half[1],
            .half_z = half[2],
            .round = round,
            .inverse = math.vec4(-rotation[0], -rotation[1], -rotation[2], rotation[3]),
            // The box's longest diagonal: a bound whatever the rotation.
            .reach = @sqrt(half[0] * half[0] + half[2] * half[2] + half[1] * half[1]),
        };
    }

    /// A disc of `radius` metres round `position`, one metre tall: the
    /// footprint of something with no collider.
    pub fn disc(position: Vec, radius: f32) Footprint {
        return .{
            .centre_x = position[0],
            .centre_y = position[1],
            .centre_z = position[2],
            .half_x = radius,
            .half_y = 0.5,
            .half_z = radius,
            .round = true,
            .inverse = math.vec4(0, 0, 0, 1),
            .reach = radius,
        };
    }

    /// The shape's bottom and top heights.
    pub fn bottom(self: *const Footprint) f32 {
        return self.centre_y - self.half_y;
    }

    pub fn top(self: *const Footprint) f32 {
        return self.centre_y + self.half_y;
    }

    /// The square on the ground the shape cannot leave: `min_x, min_z, max_x, max_z`.
    pub fn bounds(self: *const Footprint) [4]f32 {
        return .{ self.centre_x - self.reach, self.centre_z - self.reach, self.centre_x + self.reach, self.centre_z + self.reach };
    }

    /// Whether the ground point `(x, z)` is inside the shape (its edge included).
    pub fn contains(self: *const Footprint, x: f32, z: f32) bool {
        const dx = x - self.centre_x;
        const dz = z - self.centre_z;
        if (self.round) return dx * dx + dz * dz <= self.half_x * self.half_x;
        const local = math.rotate(self.inverse, math.vec3(dx, 0, dz));
        return @abs(local[0]) <= self.half_x and @abs(local[2]) <= self.half_z;
    }

    /// Metres from the ground point `(x, z)` to the shape's edge; 0 inside.
    pub fn distanceTo(self: *const Footprint, x: f32, z: f32) f32 {
        const dx = x - self.centre_x;
        const dz = z - self.centre_z;
        if (self.round) {
            const dist = @sqrt(dx * dx + dz * dz);
            return @max(dist - self.half_x, 0);
        }
        const local = math.rotate(self.inverse, math.vec3(dx, 0, dz));
        const out_x = @max(@abs(local[0]) - self.half_x, 0);
        const out_z = @max(@abs(local[2]) - self.half_z, 0);
        if (out_x == 0) return out_z;
        if (out_z == 0) return out_x;
        return @sqrt(out_x * out_x + out_z * out_z);
    }
};

test {
    _ = @import("footprint_tests.zig");
}
