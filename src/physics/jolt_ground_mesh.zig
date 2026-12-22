//! **One chunk of voxel ground, solid** (docs/PHYSICS.md → "Streamed terrain
//! chunks"): a chunk's triangles as a Jolt mesh shape, apart from the body that
//! stands on it, so it can be made on any thread while the simulation is
//! elsewhere and kept when a moved origin or a Stop makes the bodies again.
const std = @import("std");
const zphy = @import("zphysics");
const jolt_glue = @import("jolt_glue.zig");
const ground_border = @import("ground_border.zig");

/// One chunk's shape, holding one reference to it. Immutable.
pub const GroundMesh = struct {
    shape: *zphy.Shape,
    /// It is not ground but what grows on it (`jolt_growth.zig`).
    grown: bool = false,
    /// It is part of one surface with others (`build`'s `marks`): Jolt's internal
    /// edge removal is on for its body, so what rolls or slides over it takes the
    /// slant of a triangle and not that of its edge.
    smooth: bool = false,

    /// Build the shape of the triangles `indices` over `vertices`, any struct
    /// whose first twelve bytes are x, y and z. On any thread; a physics world
    /// must exist, and outlive it.
    ///
    /// `marks`, one a triangle, for ground that goes on in other meshes: with them
    /// nothing feels the border (`ground_border.zig`).
    pub fn build(comptime Vertex: type, vertices: []const Vertex, indices: []const u32, marks: ?[]const ground_border.Mark) error{ EmptyMesh, GroundMeshFailed }!GroundMesh {
        comptime std.debug.assert(@sizeOf(Vertex) >= @sizeOf([3]f32) and @alignOf(Vertex) >= @alignOf(f32));
        if (vertices.len < 3 or indices.len < 3) return error.EmptyMesh;
        if (marks) |said| std.debug.assert(said.len == indices.len / 3);
        const shape = jolt_glue.JPC_ZG_GroundMesh_Create(vertices.ptr, @intCast(vertices.len), @sizeOf(Vertex), indices.ptr, @intCast(indices.len), if (marks) |said| @ptrCast(said.ptr) else null);
        return .{ .shape = @ptrCast(shape orelse return error.GroundMeshFailed), .smooth = marks != null };
    }

    /// Give the reference back. A body made from it keeps its own.
    pub fn release(self: GroundMesh) void {
        self.shape.release();
    }
};
