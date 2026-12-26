//! The meshes the engine builds without a file, by the names `MeshRenderer.mesh` has for
//! them. No GPU: the renderer draws them, and `zigame check` measures them.
const std = @import("std");
const mesh_mod = @import("mesh.zig");
const cube_mesh = @import("cube.zig");
const sphere_mesh = @import("sphere.zig");
const plane_mesh = @import("plane.zig");
const cylinder_mesh = @import("cylinder.zig");
const cone_mesh = @import("cone.zig");
const torus_mesh = @import("torus.zig");

/// Side of the `plane` primitive in metres (a ground at scale 1, like Unity's);
/// the other primitives are unit-sized (cube 1 m, sphere radius 0.5).
pub const plane_size: f32 = 10.0;

/// The primitive meshes a `MeshRenderer.mesh` name can select.
pub const Primitive = enum {
    cube,
    sphere,
    plane,
    cylinder,
    cone,
    torus,

    pub fn fromName(name: []const u8) ?Primitive {
        return std.meta.stringToEnum(Primitive, name);
    }

    /// Its triangles, owned by the caller.
    pub fn build(self: Primitive, allocator: std.mem.Allocator) !mesh_mod.Mesh {
        return switch (self) {
            .cube => cube_mesh.cube(allocator),
            .sphere => sphere_mesh.sphere(allocator, 0.5, 32, 20),
            .plane => plane_mesh.plane(allocator, plane_size),
            .cylinder => cylinder_mesh.cylinder(allocator, 0.5, 1.0, 32),
            .cone => cone_mesh.cone(allocator, 0.5, 1.0, 32),
            .torus => torus_mesh.torus(allocator, 0.5, 0.15, 32, 16),
        };
    }
};
