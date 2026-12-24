//! **One chunk of voxel ground, solid** (docs/PHYSICS.md → "Streamed terrain
//! chunks"): a chunk's triangles as a Jolt mesh shape, apart from the body that
//! stands on it, so it can be made on any thread while the simulation is
//! elsewhere and kept when a moved origin or a Stop makes the bodies again.
const std = @import("std");
const zphy = @import("zphysics");
const jolt_glue = @import("jolt_glue.zig");
const ground_border = @import("ground_border.zig");
const question = @import("ground_question.zig");

const MeshHit = question.MeshHit;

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
        // Whatever world is at work on this thread, the shape is the caller's.
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        const shape = jolt_glue.JPC_ZG_GroundMesh_Create(vertices.ptr, @intCast(vertices.len), @sizeOf(Vertex), indices.ptr, @intCast(indices.len), if (marks) |said| @ptrCast(said.ptr) else null);
        return .{ .shape = @ptrCast(shape orelse return error.GroundMeshFailed), .smooth = marks != null };
    }

    /// Give the reference back. A body made from it keeps its own.
    pub fn release(self: GroundMesh) void {
        self.shape.release();
    }

    // ─── Asked as the body it would be (`ground_question.zig`) ──────────
    // Of a body `rotation` turns about `position`; from the thread that steps.

    /// What the line from `from`, `along` long, meets first, nearer than `share` of the
    /// way: from either side, and of what grows only what is `min_width` across.
    pub fn castRay(self: GroundMesh, position: [3]f32, rotation: [4]f32, from: [3]f32, along: [3]f32, min_width: f32, share: f32) ?MeshHit {
        var hit = MeshHit{ .share = share, .left = share, .point = undefined, .normal = undefined };
        if (!jolt_glue.JPC_ZG_Shape_CastRay(self.shape, &position, &rotation, &from, &along, min_width, &hit.share, &hit.normal)) return null;
        hit.left = hit.share;
        for (&hit.point, from, along) |*out, start, way| out.* = start + way * hit.share;
        return hit;
    }

    /// Everything that line meets from the front, nearest first: how much of it is in
    /// `out`.
    pub fn castRayAll(self: GroundMesh, position: [3]f32, rotation: [4]f32, from: [3]f32, along: [3]f32, out: []MeshHit) usize {
        var hits: [question.Question.Hits.most]jolt_glue.QueryHit = undefined;
        const count = @min(jolt_glue.JPC_ZG_Shape_CastRayAll(self.shape, &position, &rotation, &from, &along, &hits, hits.len), hits.len, out.len);
        for (hits[0..count], out[0..count]) |hit, *kept| kept.* = .{ .share = hit.distance, .left = hit.distance, .point = hit.point, .normal = hit.normal };
        return count;
    }

    /// What a ball of `radius` meets first, carried along that line, nearer than `left`
    /// (`Question.left`).
    pub fn castBall(self: GroundMesh, position: [3]f32, rotation: [4]f32, from: [3]f32, radius: f32, along: [3]f32, left: f32) ?MeshHit {
        var near = left;
        var hit = jolt_glue.QueryHit{};
        if (!jolt_glue.JPC_ZG_Shape_CastSphere(self.shape, &position, &rotation, &from, radius, &along, &near, &hit)) return null;
        return .{ .share = hit.distance, .left = near, .point = hit.point, .normal = hit.normal };
    }

    /// Whether any of it is in `box` about `center`, or in the ball of `radius` there.
    pub fn touches(self: GroundMesh, position: [3]f32, rotation: [4]f32, center: [3]f32, radius: f32, box: ?question.TurnedBox) bool {
        return jolt_glue.JPC_ZG_Shape_Touches(self.shape, &position, &rotation, &center, radius, if (box) |*turned| &turned.half else null, if (box) |*turned| &turned.turn else null);
    }
};
