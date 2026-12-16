//! **Occlusion culling** (docs/RENDERING.md → "Occlusion culling"): what a
//! wall hides is taken out of the draw lists, not only out of the picture.
//!
//! A small CPU depth buffer (`width` x `height` texels over the whole view)
//! is filled every frame with the solid boxes of the entities marked
//! `Occluder` — a `cube` or `plane` primitive, whose box IS its mesh — and
//! every draw's world box is tested against it before it reaches a GPU
//! buffer. **Conservative, so it is exact**, like the frustum test:
//!
//! - an occluder marks a texel only when the texel lies WHOLLY inside one
//!   of its projected faces (inner coverage — a face, not a triangle, or the
//!   texels along each face's diagonal would never be marked), at the
//!   FARTHEST depth the face's plane reaches over that texel (a plane's
//!   depth is extreme at the texel's corners);
//! - a box is occluded only when every texel its screen rectangle touches
//!   holds a depth nearer than the box's nearest corner (view depth is
//!   linear in the world, so a box's nearest point is a corner), by a margin;
//! - a face with a corner behind the camera or in front of the near plane
//!   marks nothing, and a box with a corner behind the camera is visible:
//!   no clipping, no guessing.
//!
//! So a draw is dropped only where the opaque depth test would have hidden
//! every one of its pixels anyway, and a frame with occlusion culling is
//! pixel-equal to the same frame without it (`occlusion_render_tests.zig`).
//! Core tier: arithmetic over the frame's own view-projection, no GPU.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const culling = @import("culling.zig");

const Mat = math.Mat;
const Box = culling.Box;

/// Texels across the occlusion buffer (it spans the whole view).
pub const width: u32 = 128;
/// Texels down the occlusion buffer.
pub const height: u32 = 72;
/// How much nearer (in NDC depth) an occluder must be than a box's nearest
/// corner for the box to count as hidden: past the rounding a GPU and this
/// arithmetic may disagree by.
pub const depth_margin: f32 = 1e-5;
/// Clip-space `w` below which a point counts as behind the camera.
const min_w: f32 = 1e-5;

/// A point on screen: texel coordinates (x right, y down) and NDC depth.
const ScreenPoint = struct { x: f32, y: f32, z: f32 };

/// The frame's occlusion buffer.
pub const Buffer = struct {
    /// Per texel, the farthest depth of the nearest occluder face that
    /// covers it wholly; 1 (the far plane) where none does.
    depth: [width * height]f32 = @splat(1),
    view_proj: Mat = math.identity(),
    /// Occluder faces rasterised this frame; 0 means nothing can be
    /// occluded, and `occluded` answers false at once.
    faces: u32 = 0,

    /// Start a frame drawn with `view_proj`: no occluder yet.
    pub fn clear(self: *Buffer, view_proj: Mat) void {
        @memset(&self.depth, 1);
        self.view_proj = view_proj;
        self.faces = 0;
    }

    /// What an occluder's box stands for.
    pub const Shape = enum {
        /// A closed box (the `cube` primitive): six faces.
        solid,
        /// A flat quad facing +Y (the `plane` primitive): its top face only —
        /// seen from below it is back-face culled and hides nothing.
        plane,
    };

    /// Rasterise the box `local` placed by `model` as `shape`. Only the faces
    /// the GPU would draw count: those turned toward the camera (back faces
    /// are culled, so a camera inside a box sees none of it). A mirroring
    /// `model` turns every triangle inside out, and then the far faces are
    /// the ones drawn — still a closed silhouette, just farther.
    pub fn addBox(self: *Buffer, local: Box, model: Mat, shape: Shape) void {
        var corners: [8]?ScreenPoint = undefined;
        for (&corners, 0..) |*corner, index| {
            const point = [3]f32{
                if (index & 1 != 0) local.max[0] else local.min[0],
                if (index & 2 != 0) local.max[1] else local.min[1],
                if (index & 4 != 0) local.max[2] else local.min[2],
            };
            const world = math.mul(math.vec4(point[0], point[1], point[2], 1), model);
            corner.* = self.project(world);
        }
        const mirrored = zm.determinant(model)[0] < 0;
        // The six faces, each wound counter-clockwise seen from outside (the
        // winding contract every mesh keeps), corner index bits = x, y, z.
        const solid = [6][4]u3{ .{ 1, 3, 7, 5 }, .{ 0, 4, 6, 2 }, .{ 2, 6, 7, 3 }, .{ 0, 1, 5, 4 }, .{ 4, 5, 7, 6 }, .{ 0, 2, 3, 1 } };
        const top = [1][4]u3{.{ 2, 6, 7, 3 }};
        const faces: []const [4]u3 = switch (shape) {
            .solid => &solid,
            .plane => &top,
        };
        face_loop: for (faces) |face| {
            var points: [4]ScreenPoint = undefined;
            for (face, &points) |index, *point| {
                // A corner behind the camera: the face marks nothing.
                point.* = corners[index] orelse continue :face_loop;
            }
            // Counter-clockwise from outside is counter-clockwise in NDC (y
            // up) when the face is turned toward the camera — clockwise in
            // texel space (y down): a negative shoelace sum.
            const facing = shoelace(points) < 0;
            if (facing != mirrored) self.addFace(points);
        }
    }

    /// Whether every pixel `box` (world space) could cover is behind an
    /// occluder. False when anything is uncertain: no occluders, a corner
    /// behind the camera, a NaN, a box off the buffer.
    pub fn occluded(self: *const Buffer, box: Box) bool {
        if (self.faces == 0) return false;
        var min_x = std.math.inf(f32);
        var min_y = std.math.inf(f32);
        var max_x = -std.math.inf(f32);
        var max_y = -std.math.inf(f32);
        var nearest = std.math.inf(f32);
        for (0..8) |index| {
            const point = math.vec4(
                if (index & 1 != 0) box.max[0] else box.min[0],
                if (index & 2 != 0) box.max[1] else box.min[1],
                if (index & 4 != 0) box.max[2] else box.min[2],
                1,
            );
            const screen = self.project(point) orelse return false;
            min_x = @min(min_x, screen.x);
            min_y = @min(min_y, screen.y);
            max_x = @max(max_x, screen.x);
            max_y = @max(max_y, screen.y);
            nearest = @min(nearest, screen.z);
        }
        if (!(std.math.isFinite(min_x) and std.math.isFinite(max_x) and std.math.isFinite(min_y) and std.math.isFinite(max_y) and std.math.isFinite(nearest))) return false;
        const width_f: f32 = @floatFromInt(width);
        const height_f: f32 = @floatFromInt(height);
        if (max_x <= 0 or max_y <= 0 or min_x >= width_f or min_y >= height_f) return false;
        const x0: u32 = @intFromFloat(@max(0, @floor(min_x)));
        const y0: u32 = @intFromFloat(@max(0, @floor(min_y)));
        const x1: u32 = @intFromFloat(@min(width_f, @ceil(max_x)));
        const y1: u32 = @intFromFloat(@min(height_f, @ceil(max_y)));
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                if (!(self.depth[y * width + x] < nearest - depth_margin)) return false;
            }
        }
        return true;
    }

    /// Clip space → texel coordinates and NDC depth; null behind the camera.
    fn project(self: *const Buffer, point: math.Vec) ?ScreenPoint {
        const clip = math.mul(point, self.view_proj);
        const lanes: [4]f32 = clip;
        if (!(lanes[3] > min_w)) return null;
        const ndc_x = lanes[0] / lanes[3];
        const ndc_y = lanes[1] / lanes[3];
        return .{
            .x = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(width)),
            .y = (0.5 - ndc_y * 0.5) * @as(f32, @floatFromInt(height)),
            .z = lanes[2] / lanes[3],
        };
    }

    /// Mark every texel wholly inside the convex face `points` (four corners
    /// in order around it, in front of the camera) at the farthest depth its
    /// plane reaches over the texel. A planar face's projection is a convex
    /// quad and its NDC depth is affine across the screen, so both the
    /// inside test and the depth are exact at the texel's corners.
    fn addFace(self: *Buffer, face: [4]ScreenPoint) void {
        var points = face;
        // In front of the near plane the GPU clips the face away: it hides
        // nothing there, so it may mark nothing.
        for (points) |point| {
            if (!(point.z >= 0)) return;
        }
        // Orient counter-clockwise in texel space.
        const twice_area = shoelace(points);
        if (!(@abs(twice_area) > 1e-6)) return;
        if (twice_area < 0) std.mem.swap(ScreenPoint, &points[1], &points[3]);
        // The plane through three of the corners (the fourth lies on it);
        // pick the three that span the most area so the division is sound.
        const plane_area = edge(points[0], points[1], points[2].x, points[2].y);
        const other_area = edge(points[0], points[2], points[3].x, points[3].y);
        const plane = if (@abs(plane_area) >= @abs(other_area)) [3]ScreenPoint{ points[0], points[1], points[2] } else [3]ScreenPoint{ points[0], points[2], points[3] };
        const area = edge(plane[0], plane[1], plane[2].x, plane[2].y);
        if (!(@abs(area) > 1e-6)) return;

        const width_f: f32 = @floatFromInt(width);
        const height_f: f32 = @floatFromInt(height);
        var min_x: f32 = points[0].x;
        var min_y: f32 = points[0].y;
        var max_x: f32 = points[0].x;
        var max_y: f32 = points[0].y;
        for (points[1..]) |point| {
            min_x = @min(min_x, point.x);
            min_y = @min(min_y, point.y);
            max_x = @max(max_x, point.x);
            max_y = @max(max_y, point.y);
        }
        min_x = @max(0, @floor(min_x));
        min_y = @max(0, @floor(min_y));
        max_x = @min(width_f, @ceil(max_x));
        max_y = @min(height_f, @ceil(max_y));
        if (!(min_x < max_x and min_y < max_y)) return;
        self.faces +|= 1;
        const x0: u32 = @intFromFloat(min_x);
        const y0: u32 = @intFromFloat(min_y);
        const x1: u32 = @intFromFloat(max_x);
        const y1: u32 = @intFromFloat(max_y);
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            texel: while (x < x1) : (x += 1) {
                var farthest: f32 = -std.math.inf(f32);
                for ([4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |offset| {
                    const px = @as(f32, @floatFromInt(x)) + offset[0];
                    const py = @as(f32, @floatFromInt(y)) + offset[1];
                    for (points, 0..) |point, index| {
                        if (edge(point, points[(index + 1) % 4], px, py) < 0) continue :texel;
                    }
                    // The plane's depth at this corner (barycentric).
                    const w0 = edge(plane[1], plane[2], px, py);
                    const w1 = edge(plane[2], plane[0], px, py);
                    const w2 = edge(plane[0], plane[1], px, py);
                    farthest = @max(farthest, (w0 * plane[0].z + w1 * plane[1].z + w2 * plane[2].z) / area);
                }
                const slot = &self.depth[y * width + x];
                slot.* = @min(slot.*, farthest);
            }
        }
    }
};

/// Twice the signed area of a quad (the shoelace sum) in texel space.
fn shoelace(points: [4]ScreenPoint) f32 {
    var sum: f32 = 0;
    for (points, 0..) |point, index| {
        const next = points[(index + 1) % 4];
        sum += point.x * next.y - next.x * point.y;
    }
    return sum;
}

/// Twice the signed area of `(a, b, p)`: positive when `p` is to the left
/// of `a → b` in texel space.
fn edge(a: ScreenPoint, b: ScreenPoint, px: f32, py: f32) f32 {
    return (b.x - a.x) * (py - a.y) - (b.y - a.y) * (px - a.x);
}

test {
    _ = @import("occlusion_tests.zig");
}
