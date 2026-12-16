//! **What the editor overlay pass draws, without the GPU**:
//! world-space vertices with a per-vertex
//! colour, collected on the CPU every frame and handed to
//! `overlay_pipeline.OverlayPipeline`.
//!
//! It lives apart from the pipeline on purpose, and imports nothing but the
//! math: the gizmo (`editor/gizmo.zig`) and the debug draw
//! (`debug_draw/builder.zig`) both BUILD a batch, and the debug draw is core
//! tier — so its geometry is tested by the fast `zig build test` with no
//! device, and only the drawing needs `wgpu`. `overlay_pipeline.zig`
//! re-exports both types, so nothing that already draws one changed.
const std = @import("std");
const math = @import("../math/vec.zig");

const Vec = math.Vec;

/// One overlay vertex: a world-space position and a display-referred RGBA.
/// 32 bytes — 12 of position, 16 of colour, 4 of padding that keeps the stride
/// a multiple of 16 (nothing reads it).
pub const Vertex = extern struct {
    position: [3]f32,
    color: [4]f32,
    _pad: f32 = 0,

    /// From engine vectors, which is what the gizmo has.
    pub fn init(position: Vec, color: [4]f32) Vertex {
        return .{ .position = .{ position[0], position[1], position[2] }, .color = color };
    }
};

comptime {
    std.debug.assert(@sizeOf(Vertex) == 32);
    std.debug.assert(@offsetOf(Vertex, "color") == 12);
}

/// A frame's worth of overlay geometry, built on the CPU and thrown away.
/// Two lists because the two topologies are two pipelines: `lines` is drawn
/// `LineList` (one-pixel hairlines — the snap grid, a mesh collider's
/// wireframe), `triangles` `TriangleList` (everything with a thickness: a
/// gizmo shaft is a camera-facing ribbon, an arrow head a camera-facing
/// triangle, a debug-draw stroke at 175 % a two-pixel ribbon).
///
/// Owned by the caller (`editor/preview_pane.zig` keeps one and resets it every
/// frame), so the renderer allocates nothing per frame.
pub const Batch = struct {
    lines: std.ArrayList(Vertex) = .empty,
    triangles: std.ArrayList(Vertex) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Batch {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Batch) void {
        self.lines.deinit(self.allocator);
        self.triangles.deinit(self.allocator);
    }

    /// Drop this frame's geometry, keeping the capacity.
    pub fn reset(self: *Batch) void {
        self.lines.clearRetainingCapacity();
        self.triangles.clearRetainingCapacity();
    }

    /// True when there is nothing to draw (the renderer then skips the pass).
    pub fn isEmpty(self: *const Batch) bool {
        return self.lines.items.len == 0 and self.triangles.items.len == 0;
    }

    /// Vertices in both lists — what the renderer uploads.
    pub fn vertexCount(self: *const Batch) usize {
        return self.lines.items.len + self.triangles.items.len;
    }

    /// A one-pixel line from `from` to `to`.
    pub fn addLine(self: *Batch, from: Vec, to: Vec, color: [4]f32) !void {
        try self.lines.append(self.allocator, Vertex.init(from, color));
        try self.lines.append(self.allocator, Vertex.init(to, color));
    }

    /// One filled triangle, wound either way (the pipeline culls nothing).
    pub fn addTriangle(self: *Batch, a: Vec, b: Vec, c: Vec, color: [4]f32) !void {
        try self.triangles.append(self.allocator, Vertex.init(a, color));
        try self.triangles.append(self.allocator, Vertex.init(b, color));
        try self.triangles.append(self.allocator, Vertex.init(c, color));
    }

    /// One filled quad `a→b→c→d` as two triangles.
    pub fn addQuad(self: *Batch, a: Vec, b: Vec, c: Vec, d: Vec, color: [4]f32) !void {
        try self.addTriangle(a, b, c, color);
        try self.addTriangle(a, c, d, color);
    }

    /// A ribbon of constant world `width` from `from` to `to`, facing the
    /// camera: the ribbon's perpendicular is the segment crossed with the
    /// direction to the eye, so a gizmo shaft keeps its thickness from any
    /// angle. Degenerate (a segment pointing straight at the eye) is skipped
    /// rather than drawn as a sliver.
    pub fn addRibbon(self: *Batch, from: Vec, to: Vec, width: f32, eye: Vec, color: [4]f32) !void {
        const along = to - from;
        if (math.length3(along)[0] < 1e-6) return;
        const to_eye = eye - from;
        const side = math.cross3(along, to_eye);
        if (math.length3(side)[0] < 1e-9) return;
        const offset = math.normalize3(side) * math.splat3(width * 0.5);
        try self.addQuad(from - offset, from + offset, to + offset, to - offset, color);
    }
};

test "Batch collects lines and triangles separately and resets" {
    var batch = Batch.init(std.testing.allocator);
    defer batch.deinit();
    try std.testing.expect(batch.isEmpty());

    try batch.addLine(math.vec3(0, 0, 0), math.vec3(1, 0, 0), .{ 1, 0, 0, 1 });
    try batch.addQuad(
        math.vec3(0, 0, 0),
        math.vec3(1, 0, 0),
        math.vec3(1, 1, 0),
        math.vec3(0, 1, 0),
        .{ 0, 1, 0, 1 },
    );
    try std.testing.expectEqual(@as(usize, 2), batch.lines.items.len);
    try std.testing.expectEqual(@as(usize, 6), batch.triangles.items.len);
    try std.testing.expectEqual(@as(usize, 8), batch.vertexCount());
    try std.testing.expect(!batch.isEmpty());

    batch.reset();
    try std.testing.expect(batch.isEmpty());
}

test "addRibbon keeps its width perpendicular to the eye and skips degenerates" {
    var batch = Batch.init(std.testing.allocator);
    defer batch.deinit();

    // A segment along +X seen from +Z: the ribbon must spread along Y.
    try batch.addRibbon(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 0.2, math.vec3(0, 0, 5), .{ 1, 1, 1, 1 });
    try std.testing.expectEqual(@as(usize, 6), batch.triangles.items.len);
    var min_y: f32 = std.math.inf(f32);
    var max_y: f32 = -std.math.inf(f32);
    for (batch.triangles.items) |vertex| {
        min_y = @min(min_y, vertex.position[1]);
        max_y = @max(max_y, vertex.position[1]);
        try std.testing.expectApproxEqAbs(@as(f32, 0), vertex.position[2], 1e-6);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), max_y - min_y, 1e-5);

    // Pointing straight at the eye: no perpendicular exists, so nothing is drawn.
    batch.reset();
    try batch.addRibbon(math.vec3(0, 0, 0), math.vec3(0, 0, 1), 0.2, math.vec3(0, 0, 5), .{ 1, 1, 1, 1 });
    try std.testing.expect(batch.isEmpty());

    // Zero length: also nothing.
    try batch.addRibbon(math.vec3(2, 2, 2), math.vec3(2, 2, 2), 0.2, math.vec3(0, 0, 5), .{ 1, 1, 1, 1 });
    try std.testing.expect(batch.isEmpty());
}
