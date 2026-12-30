//! **How a debug-draw shape becomes overlay vertices**:
//! the camera it is drawn for (`View`) and the strokes it is
//! drawn with (`Pen`) — a line, a dashed line, a circle, a box, a cross.
//!
//! Three things make a debug line read as a debug line rather than as
//! geometry, and all three are decided here:
//!
//! 1. **Pulled towards the camera.** A collider usually sits exactly on the
//!    surface of the mesh it belongs to, and the overlay's depth test would
//!    then flicker between its visible and its faded pass pixel by pixel. Every
//!    point is moved a fraction of its distance along the ray to the eye — which
//!    changes its depth and not where it lands on screen — so a collider flush
//!    with its crate reads solid, and one sunk into the floor still fades
//!    where the floor hides it (`View.pull`).
//! 2. **A stroke is a width in PIXELS.** One physical pixel draws a hairline
//!    (`LineList`); more draws a camera-facing ribbon whose two ends are each
//!    as wide as that many pixels at their own depth, so a floor edge running
//!    into the distance keeps one weight all along it. The editor passes its
//!    display scale, so a stroke is the same weight at 175 % as at 100 %.
//! 3. **A budget.** A pen stops adding vertices past `max_vertices` and says
//!    so (`Pen.truncated`), so a 200 000-triangle mesh collider cannot turn
//!    one frame into a gigabyte.
const std = @import("std");
const math = @import("../math/vec.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;
const Batch = overlay_batch.Batch;

/// A display-referred RGBA colour (the overlay pass converts nothing).
pub const Color = [4]f32;

/// **The camera a frame of debug geometry is built for**: where it is, which
/// way it looks, and how many metres one pixel spans at a given depth.
pub const View = struct {
    view_proj: Mat,
    eye: Vec,
    forward: Vec,
    orthographic: bool,
    /// `|proj[1][1]|`: `1 / tan(fov_y / 2)` for a perspective camera,
    /// `1 / ortho_size` for an orthographic one.
    focal: f32,
    /// The target's size in physical pixels.
    width: f32,
    height: f32,
    /// A stroke's width in physical pixels. 1 (or less) draws hairlines.
    stroke_px: f32 = 1,

    /// From the view and projection matrices the renderer draws with, and the
    /// target's size in physical pixels.
    pub fn init(view: Mat, proj: Mat, width: f32, height: f32) View {
        const inverse = zm.inverse(view);
        return .{
            .view_proj = math.mul(view, proj),
            .eye = math.vec3(inverse[3][0], inverse[3][1], inverse[3][2]),
            // A right-handed view's third basis row points BACK along the look
            // direction (the gizmo's `View.forward` says the same).
            .forward = math.normalize3(math.vec3(-inverse[2][0], -inverse[2][1], -inverse[2][2])),
            .orthographic = @abs(proj[3][3] - 1.0) < 1e-5,
            .focal = @abs(proj[1][1]),
            .width = width,
            .height = height,
        };
    }

    /// The same camera with strokes `pixels` wide.
    pub fn withStroke(self: View, pixels: f32) View {
        var copy = self;
        copy.stroke_px = if (std.math.isFinite(pixels) and pixels > 0) pixels else 1;
        return copy;
    }

    /// Metres one pixel spans at `point`'s depth — what makes a cross, a
    /// dash and a ribbon the same size on screen near and far.
    pub fn metresPerPixel(self: View, point: Vec) f32 {
        if (self.height <= 0 or self.focal <= 0) return 0;
        if (self.orthographic) return 2.0 / (self.focal * self.height);
        const depth = @max(math.dot3(point - self.eye, self.forward)[0], min_depth);
        return 2.0 * depth / (self.focal * self.height);
    }

    /// The unit direction from `point` towards the camera.
    pub fn towardEye(self: View, point: Vec) Vec {
        if (self.orthographic) return -self.forward;
        const back = self.eye - point;
        if (math.length3(back)[0] < 1e-6) return -self.forward;
        return math.normalize3(back);
    }

    /// `point` moved along its own ray towards the camera: same pixel, a
    /// little nearer. See the file header, point 1.
    pub fn pull(self: View, point: Vec) Vec {
        if (self.orthographic) return point - self.forward * math.splat3(ortho_pull);
        return point + (self.eye - point) * math.splat3(perspective_pull);
    }

    /// Where `point` lands on the target, in physical pixels from the top-left,
    /// or null behind the camera. What the tests measure a line against.
    pub fn project(self: View, point: Vec) ?[2]f32 {
        const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), self.view_proj);
        if (clip[3] <= 1e-6) return null;
        return .{
            (clip[0] / clip[3] * 0.5 + 0.5) * self.width,
            (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * self.height,
        };
    }
};

/// Nearer than this is treated as this near when sizing a stroke, so a point
/// on (or behind) the eye never gets a zero or negative width.
const min_depth: f32 = 0.05;
/// A perspective point moves this fraction of its distance towards the eye:
/// 2 cm at 10 m, far above a 32-bit depth buffer's step there and far below
/// anything a person could see.
pub const perspective_pull: f32 = 0.002;
/// An orthographic point moves this many metres towards the camera.
pub const ortho_pull: f32 = 0.02;

/// Most vertices one frame of debug draw may add (8 MB of overlay vertices).
pub const max_vertices: usize = 262_144;

/// Solid or dashed. Dashes are `dash_on_px` long with `dash_off_px` gaps,
/// measured on screen at the middle of the segment.
pub const Style = enum { solid, dashed };
pub const dash_on_px: f32 = 7;
pub const dash_off_px: f32 = 5;
/// Most dashes one segment is cut into; a longer one is drawn solid past it.
const max_dashes: usize = 96;
/// Segments in a full circle: round at any size a collider is looked at, and
/// a third cheaper than 48 (a sphere is four circles).
pub const circle_segments: usize = 32;

/// **Draws strokes into a batch** for one `View`, within a vertex budget.
pub const Pen = struct {
    batch: *Batch,
    view: View,
    /// Vertices this pen may still add.
    budget: usize = max_vertices,
    /// A stroke was dropped because the budget ran out.
    truncated: bool = false,

    pub fn init(batch: *Batch, view: View) Pen {
        return .{ .batch = batch, .view = view };
    }

    fn spend(self: *Pen, vertices: usize) bool {
        if (vertices > self.budget) {
            self.truncated = true;
            return false;
        }
        self.budget -= vertices;
        return true;
    }

    /// One stroke from `from` to `to`.
    pub fn line(self: *Pen, from: Vec, to: Vec, color: Color, style: Style) !void {
        switch (style) {
            .solid => try self.solid(from, to, color),
            .dashed => try self.dashed(from, to, color),
        }
    }

    /// A one-pixel line whatever the stroke width — a mesh collider's
    /// wireframe, where ribbons would cost three times the vertices.
    pub fn hairline(self: *Pen, from: Vec, to: Vec, color: Color) !void {
        if (!self.spend(2)) return;
        try self.batch.addLine(self.view.pull(from), self.view.pull(to), color);
    }

    /// The most vertices a solid line takes.
    pub fn lineVertices(self: *const Pen) usize {
        return if (self.view.stroke_px <= 1.01) 2 else 6;
    }

    fn solid(self: *Pen, from: Vec, to: Vec, color: Color) !void {
        const a = self.view.pull(from);
        const b = self.view.pull(to);
        if (self.view.stroke_px <= 1.01) {
            if (!self.spend(2)) return;
            return self.batch.addLine(a, b, color);
        }
        const along = b - a;
        if (math.length3(along)[0] < 1e-7) return;
        const middle = (a + b) * math.splat3(0.5);
        const side_raw = math.cross3(along, self.view.towardEye(middle));
        if (math.length3(side_raw)[0] < 1e-9) {
            // Pointing straight at the camera: a dot on screen, as a hairline.
            if (!self.spend(2)) return;
            return self.batch.addLine(a, b, color);
        }
        const side = math.normalize3(side_raw);
        const half_a = self.view.metresPerPixel(a) * self.view.stroke_px * 0.5;
        const half_b = self.view.metresPerPixel(b) * self.view.stroke_px * 0.5;
        if (!self.spend(6)) return;
        try self.batch.addQuad(
            a - side * math.splat3(half_a),
            a + side * math.splat3(half_a),
            b + side * math.splat3(half_b),
            b - side * math.splat3(half_b),
            color,
        );
    }

    fn dashed(self: *Pen, from: Vec, to: Vec, color: Color) !void {
        const along = to - from;
        const length = math.length3(along)[0];
        if (length < 1e-7) return;
        const middle = (from + to) * math.splat3(0.5);
        const per_pixel = self.view.metresPerPixel(middle);
        const period = (dash_on_px + dash_off_px) * per_pixel;
        if (!(period > 0) or length / period > @as(f32, @floatFromInt(max_dashes))) {
            return self.solid(from, to, color);
        }
        const dashes: usize = @max(1, @as(usize, @intFromFloat(@floor(length / period))));
        // Spread the dashes evenly so both ends are drawn (a corner of a
        // dashed box is always there).
        const step = length / @as(f32, @floatFromInt(dashes));
        const on = step * dash_on_px / (dash_on_px + dash_off_px);
        const unit = along / math.splat3(length);
        var index: usize = 0;
        while (index < dashes) : (index += 1) {
            const start = @as(f32, @floatFromInt(index)) * step;
            try self.solid(from + unit * math.splat3(start), from + unit * math.splat3(start + on), color);
        }
    }

    /// A filled triangle. Give it an alpha: what is under it should show.
    pub fn fill(self: *Pen, one: Vec, two: Vec, three: Vec, color: Color) !void {
        if (!self.spend(3)) return;
        try self.batch.addTriangle(self.view.pull(one), self.view.pull(two), self.view.pull(three), color);
    }

    /// A circle of `radius` around `centre` in the plane spanned by the unit
    /// vectors `u` and `v`. Dashed draws every other segment.
    pub fn circle(self: *Pen, centre: Vec, u: Vec, v: Vec, radius: f32, color: Color, style: Style) !void {
        try self.arc(centre, u, v, radius, 0, std.math.tau, circle_segments, color, style);
    }

    /// Part of a circle, from angle `start` to `end` radians (measured from
    /// `u` towards `v`), in `segments` pieces.
    pub fn arc(self: *Pen, centre: Vec, u: Vec, v: Vec, radius: f32, start: f32, end: f32, segments: usize, color: Color, style: Style) !void {
        if (!(radius > 0) or segments == 0) return;
        var previous = centre + (u * math.splat3(@cos(start)) + v * math.splat3(@sin(start))) * math.splat3(radius);
        var index: usize = 1;
        while (index <= segments) : (index += 1) {
            const angle = start + (end - start) * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(segments));
            const next = centre + (u * math.splat3(@cos(angle)) + v * math.splat3(@sin(angle))) * math.splat3(radius);
            if (style == .solid or index % 2 == 1) try self.solid(previous, next, color);
            previous = next;
        }
    }

    /// The twelve edges of a box of half-extents `half` around `centre`,
    /// turned by `rotation`.
    pub fn box(self: *Pen, centre: Vec, rotation: Quat, half: Vec, color: Color, style: Style) !void {
        var corners: [8]Vec = undefined;
        for (&corners, 0..) |*corner, index| {
            const sx: f32 = if (index & 1 != 0) 1 else -1;
            const sy: f32 = if (index & 2 != 0) 1 else -1;
            const sz: f32 = if (index & 4 != 0) 1 else -1;
            corner.* = centre + math.rotate(rotation, math.vec3(sx * half[0], sy * half[1], sz * half[2]));
        }
        // Each edge joins two corners whose indices differ in one bit.
        for (0..8) |first| {
            inline for (.{ 1, 2, 4 }) |bit| {
                if (first & bit == 0) try self.line(corners[first], corners[first | bit], color, style);
            }
        }
    }

    /// A ball: a circle in each plane, and the outline it shows the camera.
    pub fn sphere(self: *Pen, centre: Vec, radius: f32, color: Color, style: Style) !void {
        try self.circle(centre, math.vec3(1, 0, 0), math.vec3(0, 1, 0), radius, color, style);
        try self.circle(centre, math.vec3(0, 1, 0), math.vec3(0, 0, 1), radius, color, style);
        try self.circle(centre, math.vec3(1, 0, 0), math.vec3(0, 0, 1), radius, color, style);
        try self.silhouette(centre, radius, color, style);
    }

    /// The outline a sphere shows the camera, so a ball reads as a ball from
    /// any angle and not as three ellipses.
    pub fn silhouette(self: *Pen, centre: Vec, radius: f32, color: Color, style: Style) !void {
        const toward = self.view.towardEye(centre);
        const axes = perpendiculars(toward);
        if (self.view.orthographic) return self.circle(centre, axes[0], axes[1], radius, color, style);
        const distance = math.length3(self.view.eye - centre)[0];
        if (distance <= radius * 1.001) return;
        // The tangent circle: nearer the eye than the centre, a little smaller.
        const shift = radius * radius / distance;
        const outline = radius * @sqrt(@max(0, 1 - (radius / distance) * (radius / distance)));
        try self.circle(centre + toward * math.splat3(shift), axes[0], axes[1], outline, color, style);
    }

    /// A capsule standing on its own Y, turned by `rotation`: `half` is from its
    /// middle to the middle of each round end.
    pub fn capsule(self: *Pen, centre: Vec, rotation: Quat, radius: f32, half: f32, color: Color, style: Style) !void {
        const axis = math.rotate(rotation, math.vec3(0, 1, 0));
        const across = math.rotate(rotation, math.vec3(1, 0, 0));
        const depth = math.rotate(rotation, math.vec3(0, 0, 1));
        const top = centre + axis * math.splat3(half);
        const bottom = centre - axis * math.splat3(half);
        try self.circle(top, across, depth, radius, color, style);
        try self.circle(bottom, across, depth, radius, color, style);
        inline for (.{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |sides| {
            const offset = across * math.splat3(radius * sides[0]) + depth * math.splat3(radius * sides[1]);
            try self.line(bottom + offset, top + offset, color, style);
        }
        // The two caps, as half circles in both planes through the axis.
        const segments = circle_segments / 2;
        try self.arc(top, across, axis, radius, 0, std.math.pi, segments, color, style);
        try self.arc(top, depth, axis, radius, 0, std.math.pi, segments, color, style);
        try self.arc(bottom, across, axis, radius, std.math.pi, std.math.tau, segments, color, style);
        try self.arc(bottom, depth, axis, radius, std.math.pi, std.math.tau, segments, color, style);
    }

    /// A rectangle of half-extents `half_x` × `half_y` in the plane spanned by
    /// the unit vectors `u` and `v` — a 2D box.
    pub fn rectangle(self: *Pen, centre: Vec, u: Vec, v: Vec, half_x: f32, half_y: f32, color: Color, style: Style) !void {
        const across = u * math.splat3(half_x);
        const up = v * math.splat3(half_y);
        const corners = [4]Vec{ centre - across - up, centre + across - up, centre + across + up, centre - across + up };
        for (0..4) |index| try self.line(corners[index], corners[(index + 1) % 4], color, style);
    }

    /// A three-axis cross `size_px` pixels across at `point` — a contact, a
    /// waypoint, the foot of a probe.
    pub fn cross(self: *Pen, point: Vec, size_px: f32, color: Color) !void {
        const half = self.view.metresPerPixel(point) * size_px * 0.5;
        inline for (.{ math.vec3(1, 0, 0), math.vec3(0, 1, 0), math.vec3(0, 0, 1) }) |axis| {
            try self.solid(point - axis * math.splat3(half), point + axis * math.splat3(half), color);
        }
    }

    /// A line from `from` along `direction` (unit) that is `length_px`
    /// pixels long on screen at `from` — a normal, a sun's direction.
    pub fn ray(self: *Pen, from: Vec, direction: Vec, length_px: f32, color: Color) !void {
        const length = self.view.metresPerPixel(from) * length_px;
        try self.solid(from, from + direction * math.splat3(length), color);
    }
};

/// Two unit vectors perpendicular to `axis` (unit) and to each other, for a
/// circle around it.
pub fn perpendiculars(axis: Vec) [2]Vec {
    const helper = if (@abs(axis[1]) < 0.9) math.vec3(0, 1, 0) else math.vec3(1, 0, 0);
    const u = math.normalize3(math.cross3(helper, axis));
    const v = math.cross3(axis, u);
    return .{ u, v };
}

test {
    _ = @import("pen_tests.zig");
}
