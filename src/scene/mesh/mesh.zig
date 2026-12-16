/// Mesh interface and Vertex type — core data types for geometry.
///
/// `Mesh` is a simple data struct (vertices + indices). Mesh generators are
/// standalone functions that produce `Mesh` instances. Users can create custom
/// generators or build meshes manually.
const std = @import("std");
const math = @import("../../math/vec.zig");

const Vec = math.Vec;

/// Per-vertex data: position + normal + UV. Matches GPU vertex layout (32 bytes).
pub const Vertex = extern struct {
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    u: f32,
    v: f32,

    pub fn new(pos: Vec, normal: Vec, uv: Vec) Vertex {
        return .{
            .px = pos[0],
            .py = pos[1],
            .pz = pos[2],
            .nx = normal[0],
            .ny = normal[1],
            .nz = normal[2],
            .u = uv[0],
            .v = uv[1],
        };
    }
};

/// CPU-side mesh data: vertices and indices owned by an allocator.
pub const Mesh = struct {
    vertices: []const Vertex,
    indices: []const u32,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Mesh) void {
        self.allocator.free(self.vertices);
        self.allocator.free(self.indices);
    }

    /// Vertex count.
    pub fn vertexCount(self: *const Mesh) usize {
        return self.vertices.len;
    }

    /// Index count.
    pub fn indexCount(self: *const Mesh) usize {
        return self.indices.len;
    }

    /// Triangle count (indices / 3).
    pub fn triangleCount(self: *const Mesh) usize {
        return self.indices.len / 3;
    }
};

/// -- The winding contract ---------------------------------------------------
///
/// **Every generator in this folder emits triangles wound counter-clockwise as
/// seen from OUTSIDE the surface.** `gpu/forward_pipeline.zig` builds every
/// solid pipeline with `frontFace = CCW` and `cullMode = Back`, so a triangle
/// wound the other way has its front face culled and the camera sees the
/// INSIDE of the far side of the object instead. That failure does not look
/// like a broken mesh -- the silhouette is right, the shadow is right, the
/// picking is right. It looks like a flat, ambient-only disc with no specular
/// highlight, and it only becomes obvious where the object meets a plane (a
/// ring, with the ground visible through the middle). docs/RENDERING.md ->
/// "The winding contract".
///
/// `windingCensus` is that sentence as a number, and
/// `scene/mesh/mesh_winding_tests.zig` runs it over every generator.
pub const Winding = struct {
    /// Triangles in the mesh (`indices.len / 3`).
    triangles: usize = 0,
    /// Triangles with no area, which have no winding to speak of: a UV
    /// sphere's pole fans collapse to a line, and that is correct geometry.
    degenerate: usize = 0,
    /// Triangles whose geometric normal points AGAINST the vertex normals --
    /// the defect. Must be zero for every generator here.
    inward: usize = 0,
    /// Indices past the end of the vertex array. Must be zero; counted rather
    /// than trapped so a census of a damaged mesh still answers.
    out_of_range: usize = 0,

    /// Triangles that pass: they have area and face the way their normals do.
    pub fn outward(self: Winding) usize {
        return self.triangles - self.degenerate - self.inward - self.out_of_range;
    }
};

/// Below this the cross product counts as no area at all. Compared against the
/// LENGTH of the cross product (twice the triangle's area) in the mesh's own
/// units, so a pole fan whose two corners coincide exactly reads 0.
pub const degenerate_cross: f64 = 1e-9;

/// Count `mesh`'s triangles by winding: how many face outward, how many face
/// inward, how many have no area. The test is the sign of
/// `dot(cross(b - a, c - a), na + nb + nc)` -- the geometric normal against the
/// authored ones -- which needs no knowledge of the shape and works on any mesh
/// whose vertex normals point out of the surface.
///
/// Done in f64: the pole triangles of a fine UV sphere have an area a few ulps
/// wide in f32, and the question being asked is a SIGN.
pub fn windingCensus(mesh: *const Mesh) Winding {
    var census: Winding = .{ .triangles = mesh.indices.len / 3 };
    var corner: usize = 0;
    while (corner + 2 < mesh.indices.len) : (corner += 3) {
        const first = mesh.indices[corner + 0];
        const second = mesh.indices[corner + 1];
        const third = mesh.indices[corner + 2];
        if (first >= mesh.vertices.len or second >= mesh.vertices.len or third >= mesh.vertices.len) {
            census.out_of_range += 1;
            continue;
        }
        const a = mesh.vertices[first];
        const b = mesh.vertices[second];
        const c = mesh.vertices[third];

        const edge_ab = [3]f64{
            @as(f64, b.px) - @as(f64, a.px),
            @as(f64, b.py) - @as(f64, a.py),
            @as(f64, b.pz) - @as(f64, a.pz),
        };
        const edge_ac = [3]f64{
            @as(f64, c.px) - @as(f64, a.px),
            @as(f64, c.py) - @as(f64, a.py),
            @as(f64, c.pz) - @as(f64, a.pz),
        };
        const cross = [3]f64{
            edge_ab[1] * edge_ac[2] - edge_ab[2] * edge_ac[1],
            edge_ab[2] * edge_ac[0] - edge_ab[0] * edge_ac[2],
            edge_ab[0] * edge_ac[1] - edge_ab[1] * edge_ac[0],
        };
        const area = @sqrt(cross[0] * cross[0] + cross[1] * cross[1] + cross[2] * cross[2]);
        if (area <= degenerate_cross) {
            census.degenerate += 1;
            continue;
        }

        // The three vertex normals summed: one corner of a smooth-shaded mesh
        // can lean far from the face it sits on, all three together cannot.
        const normals = [3]f64{
            @as(f64, a.nx) + @as(f64, b.nx) + @as(f64, c.nx),
            @as(f64, a.ny) + @as(f64, b.ny) + @as(f64, c.ny),
            @as(f64, a.nz) + @as(f64, b.nz) + @as(f64, c.nz),
        };
        const facing = cross[0] * normals[0] + cross[1] * normals[1] + cross[2] * normals[2];
        if (facing <= 0) census.inward += 1;
    }
    return census;
}

test {
    _ = @import("mesh_winding_tests.zig");
}
