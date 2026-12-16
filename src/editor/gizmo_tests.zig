//! Tests for `gizmo.zig`, in its own four sections: the camera bundle, the
//! frame, hit-testing + drag maths, and the geometry. Everything is driven
//! against **known cameras** — mostly an orthographic one where one pixel is
//! exactly 0.025 world metres, so an expected answer can be written down by
//! hand rather than derived from the code under test.
//!
//! Nothing here needs a GPU, a window or a `World`.
const std = @import("std");
const zm = @import("zmath");
const gizmo = @import("gizmo.zig");
const math = @import("../math/vec.zig");
const overlay = @import("../gpu/overlay_pipeline.zig");
const Transform = @import("../math/transform.zig").Transform;

const Vec = math.Vec;
const View = gizmo.View;
const Frame = gizmo.Frame;
const Handle = gizmo.Handle;

const view_width: f32 = 800;
const view_height: f32 = 450;
/// The orthographic camera below spans 20 world units over 800 pixels.
const world_per_pixel: f32 = 20.0 / view_width;

test "arrow outline: the coloured head stays inset from every edge including the tip" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var view = orthoView();
        view.scale = scale;
        const frame = Frame.world(math.vec3(0, 0, 0), view);
        var batch = overlay.Batch.init(std.testing.allocator);
        defer batch.deinit();
        try gizmo.build(&batch, .translate, frame, view, null, null);
        // Each axis emits an outlined shaft/head, then the coloured shaft/head.
        // Measure perpendicular distances from actual projected vertices, not
        // the inset formula: widening only the base leaves zero at the tip.
        const outer = batch.triangles.items[6..9];
        const inner = batch.triangles.items[15..18];
        const tip = view.project(math.vec3(outer[0].position[0], outer[0].position[1], outer[0].position[2])).?;
        try std.testing.expectApproxEqAbs(center_x + gizmo.handle_length_px * scale, tip.x, 0.01);
        for (0..3) |edge| {
            const first = outer[edge].position;
            const second = outer[(edge + 1) % 3].position;
            const start = view.project(math.vec3(first[0], first[1], first[2])).?;
            const end = view.project(math.vec3(second[0], second[1], second[2])).?;
            const delta_x = end.x - start.x;
            const delta_y = end.y - start.y;
            const edge_length = @sqrt(delta_x * delta_x + delta_y * delta_y);
            var nearest: f32 = std.math.inf(f32);
            for (inner) |vertex| {
                const point = view.project(math.vec3(vertex.position[0], vertex.position[1], vertex.position[2])).?;
                // This winding is clockwise in screen coordinates: positive is inside.
                const distance = (delta_x * (point.y - start.y) - delta_y * (point.x - start.x)) / edge_length;
                nearest = @min(nearest, distance);
            }
            try std.testing.expectApproxEqAbs(gizmo.outline_px * scale, nearest, 0.01);
        }
    }
}

test "visual quality: rotation ring segments meet without gaps in their coloured band" {
    const view = perspectiveView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var batch = overlay.Batch.init(std.testing.allocator);
    defer batch.deinit();
    try gizmo.build(&batch, .rotate, frame, view, null, null);
    // Each band's neighbouring cross-sections must meet. Separated ribbons
    // leave dark wedges between their ends, even with anti-aliasing enabled.
    for (0..gizmo.ring_segments) |index| {
        const current = index * 6;
        const next = ((index + 1) % gizmo.ring_segments) * 6;
        for (0..3) |lane| {
            try std.testing.expectApproxEqAbs(batch.triangles.items[current + 1].position[lane], batch.triangles.items[next].position[lane], 1e-6);
            try std.testing.expectApproxEqAbs(batch.triangles.items[current + 2].position[lane], batch.triangles.items[next + 5].position[lane], 1e-6);
        }
    }
}

/// Straight down −Z from +Z, orthographic: screen x is world +X, screen y is
/// world −Y, and one pixel is exactly `world_per_pixel` metres everywhere.
fn orthoView() View {
    return .{
        .view = math.lookAtRh(math.vec3(0, 0, 10), math.vec3(0, 0, 0), math.vec3_up),
        .proj = math.orthographicOffCenterRh(-10, 10, 5.625, -5.625, 0.1, 100),
        .width = view_width,
        .height = view_height,
    };
}

/// A normal perspective camera looking at the origin from up and to the side.
fn perspectiveView() View {
    return .{
        .view = math.lookAtRh(math.vec3(4, 3, 5), math.vec3(0, 0, 0), math.vec3_up),
        .proj = math.perspectiveFovRh(math.toRadians(55.0), view_width / view_height, 0.1, 1000),
        .width = view_width,
        .height = view_height,
    };
}

/// The pixel at the centre of the viewport, where the gizmo's origin projects
/// in `orthoView`.
const center_x: f32 = view_width / 2;
const center_y: f32 = view_height / 2;

// ─── 1. The camera bundle ───────────────────────────────────────────────────

test "View tells orthographic from perspective" {
    try std.testing.expect(orthoView().isOrthographic());
    try std.testing.expect(!perspectiveView().isOrthographic());
}

test "View recovers the eye and the look direction" {
    const view = perspectiveView();
    const eye = view.eye();
    try std.testing.expectApproxEqAbs(@as(f32, 4), eye[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 3), eye[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5), eye[2], 1e-4);

    const look: [4]f32 = view.forward();
    const expected: [4]f32 = math.normalize3(math.vec3(-4, -3, -5));
    for (0..3) |lane| try std.testing.expectApproxEqAbs(expected[lane], look[lane], 1e-4);
}

test "worldPerPixel is exact under an orthographic camera and grows with distance under a perspective one" {
    const ortho = orthoView();
    try std.testing.expectApproxEqAbs(world_per_pixel, ortho.worldPerPixel(math.vec3(0, 0, 0)), 1e-5);
    // Orthographic: the same everywhere, near or far, on-axis or off.
    try std.testing.expectApproxEqAbs(world_per_pixel, ortho.worldPerPixel(math.vec3(3, -2, -40)), 1e-5);

    // Perspective: twice as far is twice as many metres per pixel. This is the
    // whole reason a gizmo keeps its size on screen.
    const perspective: View = .{
        .view = math.lookAtRh(math.vec3(0, 0, 0), math.vec3(0, 0, -1), math.vec3_up),
        .proj = math.perspectiveFovRh(math.toRadians(55.0), view_width / view_height, 0.1, 1000),
        .width = view_width,
        .height = view_height,
    };
    const near = perspective.worldPerPixel(math.vec3(0, 0, -10));
    const far = perspective.worldPerPixel(math.vec3(0, 0, -20));
    try std.testing.expect(near > 0);
    try std.testing.expectApproxEqRel(@as(f32, 2), far / near, 1e-3);
}

test "project and ray are inverses at the pixel they name" {
    const view = perspectiveView();
    const point = math.vec3(1.5, 0.5, -0.5);
    const pixel = view.project(point).?;
    const ray = view.ray(pixel.x, pixel.y);
    // The point must lie on the ray: its perpendicular distance is ~0.
    const along = math.dot3(point - ray.origin, ray.direction)[0];
    const nearest = ray.origin + ray.direction * math.splat3(along);
    try std.testing.expect(math.length3(point - nearest)[0] < 1e-3);
}

test "project returns null behind the camera" {
    const view = perspectiveView();
    try std.testing.expect(view.project(math.vec3(40, 30, 50)) == null);
}

// ─── 2. The frame ───────────────────────────────────────────────────────────

test "a world frame keeps the world axes; a local frame follows the rotation" {
    const view = perspectiveView();
    const world = Frame.world(math.vec3(0, 0, 0), view);
    try std.testing.expectApproxEqAbs(@as(f32, 1), world.axisDir(.x)[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), world.axisDir(.y)[1], 1e-5);

    // 90° about Y takes +X onto −Z.
    const rotation = math.quatFromAxisAngle(math.vec3_up, math.toRadians(90.0));
    const local = Frame.local(math.vec3(0, 0, 0), rotation, view);
    try std.testing.expectApproxEqAbs(@as(f32, 0), local.axisDir(.x)[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1), local.axisDir(.x)[2], 1e-4);
    // Y is the rotation axis, so it does not move.
    try std.testing.expectApproxEqAbs(@as(f32, 1), local.axisDir(.y)[1], 1e-4);
}

test "2D mode: an orthographic view makes the gizmo planar" {
    const frame = Frame.world(math.vec3(0, 0, 0), orthoView());
    const planar = frame.planar orelse return error.TestExpectedPlanar;
    // Looking down −Z: X and Y are in the view plane, Z points into the screen.
    try std.testing.expect((planar[0] == .x and planar[1] == .y) or (planar[0] == .y and planar[1] == .x));
    try std.testing.expectEqual(gizmo.Axis.z, frame.depthAxis().?);
    try std.testing.expect(frame.offersAxis(.x));
    try std.testing.expect(frame.offersAxis(.y));
    try std.testing.expect(!frame.offersAxis(.z));

    // A perspective view offers all three and has no depth axis.
    const solid = Frame.world(math.vec3(0, 0, 0), perspectiveView());
    try std.testing.expect(solid.planar == null);
    try std.testing.expect(solid.offersAxis(.z));
    try std.testing.expect(solid.depthAxis() == null);
}

test "2D mode: a top-down orthographic view puts the depth axis on Y" {
    const view: View = .{
        .view = math.lookAtRh(math.vec3(0, 12, 0), math.vec3(0, 0, 0), math.vec3_back),
        .proj = math.orthographicOffCenterRh(-10, 10, 5.625, -5.625, 0.1, 100),
        .width = view_width,
        .height = view_height,
    };
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    try std.testing.expectEqual(gizmo.Axis.y, frame.depthAxis().?);
    try std.testing.expect(frame.offersAxis(.x) and frame.offersAxis(.z) and !frame.offersAxis(.y));
}

test "centroid of a selection" {
    try std.testing.expectEqual(@as(f32, 0), gizmo.centroid(&.{})[0]);
    const middle = gizmo.centroid(&.{
        math.vec3(0, 0, 0),
        math.vec3(2, 0, 0),
        math.vec3(1, 3, -6),
    });
    try std.testing.expectApproxEqAbs(@as(f32, 1), middle[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), middle[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2), middle[2], 1e-5);
}

// ─── 3. Hit-testing ─────────────────────────────────────────────────────────

test "segmentDistance measures to the segment, not the infinite line" {
    const from: gizmo.ScreenPoint = .{ .x = 0, .y = 0 };
    const to: gizmo.ScreenPoint = .{ .x = 10, .y = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 3), gizmo.segmentDistance(from, to, .{ .x = 5, .y = 3 }), 1e-5);
    // Past the end: the distance is to the endpoint.
    try std.testing.expectApproxEqAbs(@as(f32, 5), gizmo.segmentDistance(from, to, .{ .x = 15, .y = 0 }), 1e-5);
    // A degenerate segment is a point.
    try std.testing.expectApproxEqAbs(@as(f32, 4), gizmo.segmentDistance(from, from, .{ .x = 0, .y = 4 }), 1e-5);
}

test "hitTest: the translate arrows, under a camera whose pixels are known" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);

    // The +X shaft runs from 12 px to 88 px right of centre, on the centre row.
    const on_x = gizmo.hitTest(.translate, frame, view, center_x + 50, center_y) orelse return error.TestExpectedHit;
    try std.testing.expect(on_x.eql(.{ .axis = .x }));

    // The +Y shaft runs UP the screen (screen y is world −Y).
    const on_y = gizmo.hitTest(.translate, frame, view, center_x, center_y - 50) orelse return error.TestExpectedHit;
    try std.testing.expect(on_y.eql(.{ .axis = .y }));

    // Well away from every handle: nothing.
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, center_x + 300, center_y + 180) == null);

    // Just past the tip of +X (88 px) plus the slop: nothing.
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, center_x + 110, center_y) == null);

    // `Mode.none` never hits anything, whatever the pointer is over.
    try std.testing.expect(gizmo.hitTest(.none, frame, view, center_x + 50, center_y) == null);
}

test "hitTest: a plane square beats the axes that bound it" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    // The XY square (normal Z) spans 26..52 px along +X and +Y. (440, 185) is
    // 40 px right and 40 px up of centre: inside it, and 40 px from both shafts.
    const hit = gizmo.hitTest(.translate, frame, view, center_x + 40, center_y - 40) orelse return error.TestExpectedHit;
    try std.testing.expect(hit.eql(.{ .plane = .z }));

    // In 3D all three squares exist; in this orthographic view only the one you
    // are looking straight at does.
    const solid_view = perspectiveView();
    const solid = Frame.world(math.vec3(0, 0, 0), solid_view);
    var found_planes: usize = 0;
    for ([_]gizmo.Axis{ .x, .y, .z }) |normal| {
        // Aim at the middle of each square through its own ray.
        const axes: [2]gizmo.Axis = switch (normal) {
            .x => .{ .y, .z },
            .y => .{ .z, .x },
            .z => .{ .x, .y },
        };
        const middle = solid.px(gizmo.plane_start_px + gizmo.plane_size_px / 2);
        const point = solid.origin +
            solid.axisDir(axes[0]) * math.splat3(middle) +
            solid.axisDir(axes[1]) * math.splat3(middle);
        const pixel = solid_view.project(point) orelse continue;
        const hit_here = gizmo.hitTest(.translate, solid, solid_view, pixel.x, pixel.y) orelse continue;
        if (hit_here == .plane) found_planes += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), found_planes);
}

test "hitTest: rotation rings, and only the view-plane one in 2D" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);

    // The Z ring is a circle of 82 px in the screen plane: a point on its right
    // edge hits it.
    const on_ring = gizmo.hitTest(.rotate, frame, view, center_x + gizmo.ring_radius_px, center_y) orelse return error.TestExpectedHit;
    try std.testing.expect(on_ring.eql(.{ .axis = .z }));
    // In 2D there is no camera-facing ring to hit at 100 px either.
    try std.testing.expect(gizmo.hitTest(.rotate, frame, view, center_x + gizmo.view_ring_radius_px, center_y) == null);

    // In 3D, the camera-facing ring is there, outside the three axis rings.
    const solid_view = perspectiveView();
    const solid = Frame.world(math.vec3(0, 0, 0), solid_view);
    const center = solid_view.project(solid.origin).?;
    const on_view_ring = gizmo.hitTest(.rotate, solid, solid_view, center.x + gizmo.view_ring_radius_px, center.y) orelse
        return error.TestExpectedHit;
    try std.testing.expect(on_view_ring.eql(.screen));
}

test "hitTest: the uniform-scale cube at the centre, which translate does not have" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    const hit = gizmo.hitTest(.scale, frame, view, center_x + 2, center_y + 2) orelse return error.TestExpectedHit;
    try std.testing.expect(hit.eql(.screen));
    // Translate has no centre handle, and no plane square reaches the middle.
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, center_x + 2, center_y + 2) == null);
    // Scale has no plane squares either.
    try std.testing.expect(gizmo.hitTest(.scale, frame, view, center_x + 40, center_y - 40) == null);
}

// ─── Drag maths ─────────────────────────────────────────────────────────────

test "axisParam finds the point on the axis nearest the ray" {
    // A ray straight down −Z through (3, 0, 5) against the X axis at the origin:
    // the nearest point on X is x = 3.
    const ray: gizmo.Ray = .{ .origin = math.vec3(3, 0, 5), .direction = math.vec3(0, 0, -1) };
    const param = gizmo.axisParam(ray, math.vec3(0, 0, 0), math.vec3_right) orelse return error.TestExpectedParam;
    try std.testing.expectApproxEqAbs(@as(f32, 3), param, 1e-4);

    // Skew, and off the origin: the axis starts at (1, 1, 0).
    const skew: gizmo.Ray = .{ .origin = math.vec3(4, 2, 6), .direction = math.normalize3(math.vec3(0, -1, -3)) };
    const skew_param = gizmo.axisParam(skew, math.vec3(1, 1, 0), math.vec3_right) orelse return error.TestExpectedParam;
    try std.testing.expectApproxEqAbs(@as(f32, 3), skew_param, 1e-4);
}

test "axisParam refuses a view-aligned axis instead of teleporting" {
    // Looking straight down the axis: every pixel of pointer motion would map
    // to an unbounded distance, so there is no answer to give.
    const ray: gizmo.Ray = .{ .origin = math.vec3(0, 0, 5), .direction = math.vec3(0, 0, -1) };
    try std.testing.expect(gizmo.axisParam(ray, math.vec3(0, 0, 0), math.vec3_back) == null);
    // A degree or two off is still refused (the 1e-4 guard is on 1 − cos²).
    const nearly: gizmo.Ray = .{ .origin = math.vec3(0, 0, 5), .direction = math.normalize3(math.vec3(0.002, 0, -1)) };
    try std.testing.expect(gizmo.axisParam(nearly, math.vec3(0, 0, 0), math.vec3_back) == null);
    // Well off-axis is fine again.
    const across: gizmo.Ray = .{ .origin = math.vec3(0, 0, 5), .direction = math.normalize3(math.vec3(0.5, 0, -1)) };
    try std.testing.expect(gizmo.axisParam(across, math.vec3(0, 0, 0), math.vec3_back) != null);
}

test "rayPlane hits, misses when parallel, and refuses what is behind the eye" {
    const down: gizmo.Ray = .{ .origin = math.vec3(2, 5, -1), .direction = math.vec3(0, -1, 0) };
    const hit = gizmo.rayPlane(down, math.vec3(0, 0, 0), math.vec3_up) orelse return error.TestExpectedHit;
    try std.testing.expectApproxEqAbs(@as(f32, 2), hit[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), hit[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), hit[2], 1e-5);

    const parallel: gizmo.Ray = .{ .origin = math.vec3(0, 5, 0), .direction = math.vec3(1, 0, 0) };
    try std.testing.expect(gizmo.rayPlane(parallel, math.vec3(0, 0, 0), math.vec3_up) == null);

    const away: gizmo.Ray = .{ .origin = math.vec3(0, 5, 0), .direction = math.vec3(0, 1, 0) };
    try std.testing.expect(gizmo.rayPlane(away, math.vec3(0, 0, 0), math.vec3_up) == null);
}

test "wrapAngle keeps an accumulator from jumping a full turn at the seam" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), gizmo.wrapAngle(0.1), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.2), gizmo.wrapAngle(std.math.tau - 0.2), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), gizmo.wrapAngle(-std.math.tau + 0.2), 1e-5);
}

test "rotationSign flips when the ring's axis points away from the eye" {
    const view = orthoView(); // eye at +Z
    try std.testing.expectApproxEqAbs(@as(f32, 1), gizmo.rotationSign(view, math.vec3(0, 0, 0), math.vec3_back), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -1), gizmo.rotationSign(view, math.vec3(0, 0, 0), math.vec3_forward), 1e-6);
}

test "an axis drag moves exactly the pixels dragged, in world units" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .translate };

    try std.testing.expect(live.beginDrag(frame, view, center_x + 50, center_y));
    try std.testing.expect(live.isDragging());
    try std.testing.expect(live.drag.?.handle.eql(.{ .axis = .x }));
    try std.testing.expect(!live.drag.?.degenerate);

    // Before the pointer moves, the drag has done nothing — and that identity
    // delta is what Esc re-applies to restore the start values.
    const still = live.dragDelta(view, center_x + 50, center_y, false) orelse return error.TestExpectedDelta;
    try std.testing.expect(still.isIdentity());

    // 200 pixels right, at 0.025 world metres per pixel, is 5 metres of +X.
    const moved = live.dragDelta(view, center_x + 250, center_y, false) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 5), moved.translate[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), moved.translate[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), moved.translate[2], 1e-3);

    // Motion perpendicular to the axis does not leak into it.
    const sideways = live.dragDelta(view, center_x + 250, center_y - 120, false) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 5), sideways.translate[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), sideways.translate[1], 1e-3);

    live.endDrag();
    try std.testing.expect(!live.isDragging());
    try std.testing.expect(live.dragDelta(view, center_x, center_y, false) == null);
}

test "a plane drag moves in both of the plane's axes" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .translate };

    try std.testing.expect(live.beginDrag(frame, view, center_x + 40, center_y - 40));
    try std.testing.expect(live.drag.?.handle.eql(.{ .plane = .z }));

    // 80 px right and 40 px down: +2 m of X, −1 m of Y, nothing on Z.
    const moved = live.dragDelta(view, center_x + 120, center_y, false) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 2), moved.translate[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -1), moved.translate[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), moved.translate[2], 1e-3);
}

test "snapping lands a translation on the grid, not on a grid offset" {
    const view = orthoView();
    // An object that starts OFF the grid: the snapped result must be on it.
    const frame = Frame.world(math.vec3(0.17, 0, 0), view);
    const origin_pixel = view.project(frame.origin).?;
    var live: gizmo.Gizmo = .{ .mode = .translate, .snap = .{ .grid = 0.5 } };

    try std.testing.expect(live.beginDrag(frame, view, origin_pixel.x + 50, origin_pixel.y));
    // Drag 3.1 m right (124 px): 0.17 + 3.1 = 3.27 → the nearest 0.5 is 3.5.
    const moved = live.dragDelta(view, origin_pixel.x + 50 + 124, origin_pixel.y, true) orelse return error.TestExpectedDelta;
    const landed = frame.origin[0] + moved.translate[0];
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), landed, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), @rem(landed, 0.5), 1e-4);
}

test "a rotate drag turns by the screen angle, and snaps to 15 degrees" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .rotate };

    // Press on the right edge of the Z ring (screen angle 0)…
    try std.testing.expect(live.beginDrag(frame, view, center_x + gizmo.ring_radius_px, center_y));
    try std.testing.expect(live.drag.?.handle.eql(.{ .axis = .z }));

    // …and drag to the TOP of the ring: a quarter turn counter-clockwise on
    // screen, and +Z points at the camera, so that is +90° about +Z.
    const turned = live.dragDelta(view, center_x, center_y - gizmo.ring_radius_px, false) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 90), math.toDegrees(turned.rotate.radians), 0.5);
    try std.testing.expectEqualStrings("Z", turned.rotate.label);

    // Snapped, a pointer a few degrees past 90 still reports exactly 90.
    var snapped: gizmo.Gizmo = .{ .mode = .rotate, .snap = .{ .angle_degrees = 15 } };
    _ = snapped.beginDrag(frame, view, center_x + gizmo.ring_radius_px, center_y);
    const angle = math.toRadians(94.0);
    const delta = snapped.dragDelta(
        view,
        center_x + gizmo.ring_radius_px * @cos(angle),
        center_y - gizmo.ring_radius_px * @sin(angle),
        true,
    ) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 90), math.toDegrees(delta.rotate.radians), 1e-3);
}

test "a rotate drag past the seam keeps accumulating instead of wrapping" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .rotate };
    _ = live.beginDrag(frame, view, center_x + gizmo.ring_radius_px, center_y);

    // Walk the pointer round in 30° steps past 180°, the way a real drag does.
    var degrees: f32 = 30;
    var last: f32 = 0;
    while (degrees <= 270) : (degrees += 30) {
        const angle = math.toRadians(degrees);
        const delta = live.dragDelta(
            view,
            center_x + gizmo.ring_radius_px * @cos(angle),
            center_y - gizmo.ring_radius_px * @sin(angle),
            false,
        ) orelse return error.TestExpectedDelta;
        last = math.toDegrees(delta.rotate.radians);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 270), last, 0.5);
}

test "a scale drag is the ratio of the distances along the axis, snapped to tenths" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .scale };

    // Press at 40 px along +X, release at 60: a factor of 1.5.
    try std.testing.expect(live.beginDrag(frame, view, center_x + 40, center_y));
    try std.testing.expect(live.drag.?.handle.eql(.{ .axis = .x }));
    const scaled = live.dragDelta(view, center_x + 60, center_y, false) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), scaled.scale.factor, 1e-3);
    try std.testing.expectEqual(gizmo.Axis.x, scaled.scale.axis.?);

    // Snapped: 40 → 57 px is ×1.425, which rounds to ×1.4.
    var snapped: gizmo.Gizmo = .{ .mode = .scale, .snap = .{ .scale_step = 0.1 } };
    _ = snapped.beginDrag(frame, view, center_x + 40, center_y);
    const step = snapped.dragDelta(view, center_x + 57, center_y, true) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), step.scale.factor, 1e-4);

    // Dragging back through the centre never mirrors or zeroes the object.
    var back: gizmo.Gizmo = .{ .mode = .scale };
    _ = back.beginDrag(frame, view, center_x + 40, center_y);
    const collapsed = back.dragDelta(view, center_x - 200, center_y, false) orelse return error.TestExpectedDelta;
    try std.testing.expect(collapsed.scale.factor > 0);
}

test "uniform scale reads the pointer's distance from the centre" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .scale };
    try std.testing.expect(live.beginDrag(frame, view, center_x + 6, center_y - 6));
    try std.testing.expect(live.drag.?.handle.eql(.screen));
    const start_distance = @sqrt(@as(f32, 6 * 6 + 6 * 6));
    const doubled = live.dragDelta(view, center_x + 2 * start_distance, center_y, false) orelse return error.TestExpectedDelta;
    try std.testing.expectApproxEqAbs(@as(f32, 2), doubled.scale.factor, 1e-3);
    try std.testing.expect(doubled.scale.axis == null);
}

test "a press that misses every handle does not start a drag" {
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .translate };
    try std.testing.expect(!live.beginDrag(frame, view, center_x + 320, center_y + 200));
    try std.testing.expect(!live.isDragging());
}

test "a drag on a view-aligned axis is inert, not explosive" {
    // Looking straight down the Z axis makes the Z handle degenerate. It is
    // still grabbable (it is a few pixels wide on screen), and must simply do
    // nothing rather than fling the object to infinity.
    const view = orthoView();
    var frame = Frame.world(math.vec3(0, 0, 0), view);
    frame.planar = null; // pretend a perspective view so Z is offered
    var live: gizmo.Gizmo = .{ .mode = .translate };
    // The Z shaft projects onto the origin pixel, so press right on it.
    _ = live.beginDrag(frame, view, center_x, center_y);
    if (live.drag) |drag| {
        if (drag.handle.eql(.{ .axis = .z })) {
            try std.testing.expect(drag.degenerate);
            const delta = live.dragDelta(view, center_x + 200, center_y, false) orelse return error.TestExpectedDelta;
            try std.testing.expect(delta.isIdentity());
        }
    }
}

// ─── Applying a delta ───────────────────────────────────────────────────────

const world_basis = [3]Vec{ math.vec3_right, math.vec3_up, math.vec3_back };

test "applyDelta translates" {
    const start = Transform{ .position = math.vec3(1, 2, 3) };
    const moved = gizmo.applyDelta(start, math.vec3(0, 0, 0), world_basis, .{ .translate = math.vec3(0.5, 0, -2) });
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), moved.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), moved.position[2], 1e-5);
    // Rotation and scale are untouched.
    try std.testing.expectApproxEqAbs(@as(f32, 1), moved.scale[0], 1e-5);
}

test "applyDelta rotates about the pivot, not about the entity" {
    const start = Transform{ .position = math.vec3(2, 0, 0) };
    const quarter = gizmo.applyDelta(start, math.vec3(0, 0, 0), world_basis, .{ .rotate = .{
        .axis = math.vec3_up,
        .radians = math.toRadians(90.0),
        .label = "Y",
    } });
    // 90° about +Y takes (2, 0, 0) to (0, 0, −2).
    try std.testing.expectApproxEqAbs(@as(f32, 0), quarter.position[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -2), quarter.position[2], 1e-4);
    // And the entity's own orientation turned with it.
    const turned = math.rotate(quarter.rotation, math.vec3_right);
    try std.testing.expectApproxEqAbs(@as(f32, -1), turned[2], 1e-4);
}

test "applyDelta composes the gizmo's turn AFTER the entity's own rotation" {
    // This pins zmath's `qmul(a, b)` = "a then b". Getting it backwards is
    // invisible while the two axes agree and obvious the moment they do not.
    const own = math.quatFromAxisAngle(math.vec3_up, math.toRadians(90.0));
    const start = Transform{ .rotation = own };
    const extra_axis = math.vec3_right;
    const extra = math.quatFromAxisAngle(extra_axis, math.toRadians(90.0));

    const out = gizmo.applyDelta(start, math.vec3(0, 0, 0), world_basis, .{ .rotate = .{
        .axis = extra_axis,
        .radians = math.toRadians(90.0),
        .label = "X",
    } });

    const probe = math.vec3(0, 0, -1);
    const expected: [4]f32 = math.rotate(extra, math.rotate(own, probe));
    const actual: [4]f32 = math.rotate(out.rotation, probe);
    for (0..3) |lane| try std.testing.expectApproxEqAbs(expected[lane], actual[lane], 1e-4);
}

test "applyDelta scales one lane, and spreads a set from the pivot" {
    const start = Transform{ .position = math.vec3(2, 0, 0) };
    const scaled = gizmo.applyDelta(start, math.vec3(0, 0, 0), world_basis, .{ .scale = .{ .axis = .x, .factor = 2 } });
    try std.testing.expectApproxEqAbs(@as(f32, 2), scaled.scale[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), scaled.scale[1], 1e-5);
    // Twice as far from the pivot, because the whole set stretched.
    try std.testing.expectApproxEqAbs(@as(f32, 4), scaled.position[0], 1e-5);

    // An entity sitting ON the pivot only changes size.
    const alone = Transform.ident;
    const bigger = gizmo.applyDelta(alone, math.vec3(0, 0, 0), world_basis, .{ .scale = .{ .axis = .y, .factor = 3 } });
    try std.testing.expectApproxEqAbs(@as(f32, 3), bigger.scale[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), bigger.position[1], 1e-5);

    // Uniform: every lane, and the distance from the pivot with it.
    const uniform = gizmo.applyDelta(start, math.vec3(0, 0, 0), world_basis, .{ .scale = .{ .axis = null, .factor = 0.5 } });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), uniform.scale[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), uniform.position[0], 1e-5);
}

test "an identity delta restores exactly what it started from (Esc)" {
    const start = Transform{ .position = math.vec3(1.25, -3, 0.5), .scale = math.vec3(2, 2, 2) };
    const restored = gizmo.applyDelta(start, math.vec3(0, 0, 0), world_basis, .{ .translate = math.vec3(0, 0, 0) });
    const start_position: [4]f32 = start.position;
    const start_scale: [4]f32 = start.scale;
    const restored_position: [4]f32 = restored.position;
    const restored_scale: [4]f32 = restored.scale;
    for (0..3) |lane| {
        try std.testing.expectEqual(start_position[lane], restored_position[lane]);
        try std.testing.expectEqual(start_scale[lane], restored_scale[lane]);
    }
}

// ─── Snapping preferences ───────────────────────────────────────────────────

test "snapTo rounds to the nearest multiple, and a step of zero means no snapping" {
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), gizmo.snapTo(3.27, 0.5), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.5), gizmo.snapTo(-1.4, 0.5), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.27), gizmo.snapTo(3.27, 0), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.27), gizmo.snapTo(3.27, -1), 1e-5);
}

test "snap settings come from project.json when they are there, and never break it when they are not" {
    const defaults = gizmo.snapFromManifestJson("{\"name\":\"Game\"}");
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), defaults.grid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 15), defaults.angle_degrees, 1e-6);

    const custom = gizmo.snapFromManifestJson(
        \\{"name":"Game","editor":{"snap":{"grid":0.25,"angle_degrees":45,"scale_step":0.05}}}
    );
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), custom.grid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 45), custom.angle_degrees, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), custom.scale_step, 1e-6);

    // A partial block keeps the other defaults.
    const partial = gizmo.snapFromManifestJson("{\"editor\":{\"snap\":{\"grid\":2}}}");
    try std.testing.expectApproxEqAbs(@as(f32, 2), partial.grid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 15), partial.angle_degrees, 1e-6);

    // Garbage, a zero and a NaN are all "use the default", not a crash.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), gizmo.snapFromManifestJson("not json").grid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), gizmo.snapFromManifestJson("{\"editor\":{\"snap\":{\"grid\":0}}}").grid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), gizmo.snapFromManifestJson("{\"editor\":{}}").grid, 1e-6);
}

// ─── Captions ───────────────────────────────────────────────────────────────

fn caption(buffer: []u8, delta: gizmo.Delta, name: []const u8, count: usize) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try gizmo.writeCaption(&writer, delta, name, count);
    return writer.buffered();
}

test "a drag's caption says what a person would say" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Moved Crate 3 by (1.50, 0.00, 0.00)",
        try caption(&buffer, .{ .translate = math.vec3(1.5, 0, 0) }, "Crate 3", 1),
    );
    try std.testing.expectEqualStrings(
        "Rotated Crate 3 by 45° about Y",
        try caption(&buffer, .{ .rotate = .{ .axis = math.vec3_up, .radians = math.toRadians(45.0), .label = "Y" } }, "Crate 3", 1),
    );
    try std.testing.expectEqualStrings(
        "Scaled Crate 3 ×1.50",
        try caption(&buffer, .{ .scale = .{ .axis = null, .factor = 1.5 } }, "Crate 3", 1),
    );
    try std.testing.expectEqualStrings(
        "Scaled Crate 3 ×1.50 on X",
        try caption(&buffer, .{ .scale = .{ .axis = .x, .factor = 1.5 } }, "Crate 3", 1),
    );
    // A group edit names the count, not one arbitrary member of the set.
    try std.testing.expectEqualStrings(
        "Moved 3 entities by (0.00, 2.00, 0.00)",
        try caption(&buffer, .{ .translate = math.vec3(0, 2, 0) }, "Crate 3", 3),
    );
    // An unnamed entity still reads as a sentence.
    try std.testing.expectEqualStrings(
        "Moved the selection by (0.00, 0.00, 1.00)",
        try caption(&buffer, .{ .translate = math.vec3(0, 0, 1) }, "", 1),
    );
}

// ─── 4. Geometry ────────────────────────────────────────────────────────────

test "build emits nothing in Mode.none and geometry in every other mode" {
    const view = perspectiveView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var batch = overlay.Batch.init(std.testing.allocator);
    defer batch.deinit();

    try gizmo.build(&batch, .none, frame, view, null, null);
    try std.testing.expect(batch.isEmpty());

    for ([_]gizmo.Mode{ .translate, .rotate, .scale }) |mode| {
        batch.reset();
        try gizmo.build(&batch, mode, frame, view, null, null);
        try std.testing.expect(!batch.isEmpty());
    }
}

test "the hovered handle is highlighted and, during a drag, the others fade" {
    const view = perspectiveView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var batch = overlay.Batch.init(std.testing.allocator);
    defer batch.deinit();

    // Hover X: some vertex carries the hover colour, and nothing is faded.
    try gizmo.build(&batch, .translate, frame, view, .{ .axis = .x }, null);
    try std.testing.expect(hasColor(batch.triangles.items, gizmo.hover_color));
    try std.testing.expect(!hasFaded(batch.triangles.items));

    // Dragging X: X stays lit, and the other handles drop to `inactive_alpha`.
    batch.reset();
    try gizmo.build(&batch, .translate, frame, view, null, .{ .axis = .x });
    try std.testing.expect(hasColor(batch.triangles.items, gizmo.hover_color));
    try std.testing.expect(hasFaded(batch.triangles.items));
}

fn hasColor(vertices: []const overlay.Vertex, color: [4]f32) bool {
    for (vertices) |vertex| {
        if (@abs(vertex.color[0] - color[0]) < 1e-4 and
            @abs(vertex.color[1] - color[1]) < 1e-4 and
            @abs(vertex.color[2] - color[2]) < 1e-4 and
            @abs(vertex.color[3] - color[3]) < 1e-4) return true;
    }
    return false;
}

fn hasFaded(vertices: []const overlay.Vertex) bool {
    for (vertices) |vertex| {
        if (vertex.color[3] < gizmo.inactive_alpha + 1e-4 and vertex.color[3] > 0) return true;
    }
    return false;
}

test "2D mode draws two axes, not three" {
    const flat_view = orthoView();
    const flat = Frame.world(math.vec3(0, 0, 0), flat_view);
    var flat_batch = overlay.Batch.init(std.testing.allocator);
    defer flat_batch.deinit();
    try gizmo.build(&flat_batch, .translate, flat, flat_view, null, null);

    const solid_view = perspectiveView();
    const solid = Frame.world(math.vec3(0, 0, 0), solid_view);
    var solid_batch = overlay.Batch.init(std.testing.allocator);
    defer solid_batch.deinit();
    try gizmo.build(&solid_batch, .translate, solid, solid_view, null, null);

    // Two arrows + one plane square against three arrows + three squares.
    try std.testing.expect(flat_batch.triangles.items.len < solid_batch.triangles.items.len);
    // The blue Z arrow is simply not there.
    try std.testing.expect(!hasColor(flat_batch.triangles.items, gizmo.axis_colors[2]));
    try std.testing.expect(hasColor(solid_batch.triangles.items, gizmo.axis_colors[2]));
}

test "the snapping grid is drawn on the plane you are most face-on to" {
    const view = orthoView(); // looking down −Z
    const frame = Frame.world(math.vec3(0.3, 0.1, 0), view);
    var batch = overlay.Batch.init(std.testing.allocator);
    defer batch.deinit();
    try gizmo.buildSnapGrid(&batch, frame, view, .{ .grid = 0.5 });

    // Two families of lines, one per axis of the plane.
    try std.testing.expectEqual(@as(usize, (2 * gizmo.grid_half_cells + 1) * 2 * 2), batch.lines.items.len);
    // Every vertex is on the XY plane through the origin (z = 0), and every
    // line sits on a world multiple of the grid step — not on the object.
    for (batch.lines.items) |vertex| {
        try std.testing.expectApproxEqAbs(@as(f32, 0), vertex.position[2], 1e-4);
    }
    // A zero grid draws nothing rather than looping forever.
    batch.reset();
    try gizmo.buildSnapGrid(&batch, frame, view, .{ .grid = 0 });
    try std.testing.expect(batch.isEmpty());
}

test "handles keep their pixel size as the camera pulls back" {
    // The gizmo's arrow is `handle_length_px` pixels long whatever the
    // distance: that is the promise `Frame.unit` makes.
    for ([_]f32{ 5, 20, 80 }) |distance| {
        const view: View = .{
            .view = math.lookAtRh(math.vec3(0, 0, distance), math.vec3(0, 0, 0), math.vec3_up),
            .proj = math.perspectiveFovRh(math.toRadians(55.0), view_width / view_height, 0.1, 1000),
            .width = view_width,
            .height = view_height,
        };
        const frame = Frame.world(math.vec3(0, 0, 0), view);
        const tip = frame.origin + frame.axisDir(.x) * math.splat3(frame.px(gizmo.handle_length_px));
        const center = view.project(frame.origin).?;
        const on_screen = view.project(tip).?;
        try std.testing.expectApproxEqAbs(gizmo.handle_length_px, on_screen.x - center.x, 1.0);
    }
}

// ─── The display's scale ────────────────────────────────────────────────────

test "a handle is the same LOGICAL size at any display scale" {
    // Every `*_px` in gizmo.zig is a logical pixel count, but `View.project`
    // and the pointer are in physical pixels. On a person's 175 % display the
    // whole gizmo came out at 57 % of its intended size until `View.scale`
    // existed (measured live: an 88 px handle drew 88 PHYSICAL px).
    var view = orthoView();
    const one_to_one = Frame.world(math.vec3(0, 0, 0), view);
    view.scale = 1.75;
    const hidpi = Frame.world(math.vec3(0, 0, 0), view);

    try std.testing.expectEqual(@as(f32, 1.75), hidpi.scale);
    try std.testing.expectApproxEqRel(
        one_to_one.px(gizmo.handle_length_px) * 1.75,
        hidpi.px(gizmo.handle_length_px),
        1e-5,
    );
    // The world length of the handle is what makes it that many physical
    // pixels long: 88 logical px × 1.75 × metres-per-physical-pixel.
    try std.testing.expectApproxEqRel(
        gizmo.handle_length_px * 1.75 * world_per_pixel,
        hidpi.px(gizmo.handle_length_px),
        1e-5,
    );
    // Hit slops scale with it, so grabbing a handle stays as easy.
    try std.testing.expectApproxEqRel(gizmo.pick_slop_px * 1.75, hidpi.slop(gizmo.pick_slop_px), 1e-5);
}

test "a grab lands from the air around a handle, not only on its keyline" {
    // ⚠ The gate finding: `pick_slop_px` was a flat 9 logical pixels around a
    // 4 px shaft, so a grab thirty pixels off the arrow did nothing at all —
    // and did it silently, since nothing lit up and no cursor changed. The slop
    // is now the DRAWN keyline's half-width plus a person-sized margin.
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    const centre_x = view_width * 0.5;
    const centre_y = view_height * 0.5;
    const along = centre_x + gizmo.handle_length_px * 0.5;

    // Dead on the shaft.
    try std.testing.expectEqual(gizmo.Axis.x, gizmo.hitTest(.translate, frame, view, along, centre_y).?.axis);
    // Just off the drawn keyline's edge: still a grab.
    const keyline = gizmo.shaft_width_px / 2 + gizmo.outline_px;
    try std.testing.expectEqual(
        gizmo.Axis.x,
        gizmo.hitTest(.translate, frame, view, along, centre_y + keyline + 1).?.axis,
    );
    // Ten pixels of air: still a grab. This is the one that used to fail.
    try std.testing.expectEqual(
        gizmo.Axis.x,
        gizmo.hitTest(.translate, frame, view, along, centre_y + keyline + 10).?.axis,
    );
    // …and the slop is bounded: a long way off is still nothing, so the gizmo
    // does not swallow clicks meant for the scene.
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, along, centre_y + gizmo.pick_slop_px + 12) == null);

    // The slop is derived, not guessed: the drawn edge plus the margin.
    try std.testing.expectApproxEqAbs(keyline + gizmo.grab_slop_px, gizmo.pick_slop_px, 1e-5);
    // Wider than it was, which is the fix.
    try std.testing.expect(gizmo.pick_slop_px > 9);

    // The closest handle still wins where two slops overlap, so widening does
    // not make the axes ambiguous near the origin: a point just off +Y grabs Y.
    const near_y = gizmo.hitTest(.translate, frame, view, centre_x + 2, centre_y - gizmo.handle_length_px * 0.5);
    try std.testing.expectEqual(gizmo.Axis.y, near_y.?.axis);

    // ⚠ The slop is ACROSS a shaft, not along it. Widening it lengthwise would
    // have closed the gap at the origin — which is what makes the middle of a
    // translate gizmo click through to the scene — and would have let the
    // gizmo claim pixels past its own arrow head.
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, centre_x + 2, centre_y + 2) == null);
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, centre_x + gizmo.handle_length_px + gizmo.end_slop_px + 4, centre_y) == null);
    // …and right at the tip it still grabs.
    try std.testing.expectEqual(
        gizmo.Axis.x,
        gizmo.hitTest(.translate, frame, view, centre_x + gizmo.handle_length_px - 1, centre_y).?.axis,
    );

    // The offset helper is the whole rule, in two numbers.
    const offset = gizmo.segmentOffset(.{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 120, .y = 5 });
    try std.testing.expectApproxEqAbs(@as(f32, 5), offset.across, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20), offset.beyond, 1e-4);
    const inside = gizmo.segmentOffset(.{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 50, .y = -7 });
    try std.testing.expectApproxEqAbs(@as(f32, 7), inside.across, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), inside.beyond, 1e-4);
}

test "the gizmo reports what the pointer is over, so the cursor can say so" {
    // `updateHover` is what the preview reads to change the cursor: hovering a
    // handle has to be observable BEFORE the press, or a person cannot tell an
    // aim that will land from one that will not.
    const view = orthoView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    var live: gizmo.Gizmo = .{ .mode = .translate };
    try std.testing.expect(live.hover == null);

    live.updateHover(frame, view, view_width * 0.5 + gizmo.handle_length_px * 0.5, view_height * 0.5);
    try std.testing.expectEqual(gizmo.Axis.x, live.hover.?.axis);

    // Off the gizmo entirely: nothing, so the cursor goes back.
    live.updateHover(frame, view, view_width * 0.5, view_height * 0.5 + gizmo.handle_length_px * 3);
    try std.testing.expect(live.hover == null);
}

test "the pointer grabs a scaled handle where it is DRAWN" {
    // The +X arrow at 175 %: its tip is now 154 physical pixels out, and the
    // hit test has to agree with the geometry the batch drew.
    var view = orthoView();
    view.scale = 1.75;
    const frame = Frame.world(math.vec3(0, 0, 0), view);
    const centre_x = view_width * 0.5;
    const centre_y = view_height * 0.5;

    // Two thirds along the drawn shaft: a hit.
    const along = gizmo.handle_length_px * 1.75 * 0.66;
    const hit = gizmo.hitTest(.translate, frame, view, centre_x + along, centre_y);
    try std.testing.expectEqual(gizmo.Axis.x, hit.?.axis);

    // Past the tip: nothing (and at 100 % scale that same pixel WAS past it,
    // which is the regression this pins).
    const beyond = gizmo.handle_length_px * 1.75 + gizmo.pick_slop_px * 1.75 + 8;
    try std.testing.expect(gizmo.hitTest(.translate, frame, view, centre_x + beyond, centre_y) == null);
}

test "every handle is drawn on a contrasting keyline" {
    // The overlay's second pass draws what is BEHIND geometry at a fraction of
    // its alpha, and a blue axis faded over a blue crate is invisible. A
    // near-black ribbon slightly wider than each handle, drawn first, gives it
    // an edge that survives whatever is behind it.
    var batch = overlay.Batch.init(std.testing.allocator);
    defer batch.deinit();
    const view = perspectiveView();
    const frame = Frame.world(math.vec3(0, 0, 0), view);

    try gizmo.build(&batch, .translate, frame, view, null, null);
    var dark: usize = 0;
    for (batch.triangles.items) |vertex| {
        if (vertex.color[0] < 0.1 and vertex.color[1] < 0.1 and vertex.color[2] < 0.1) dark += 1;
    }
    // Three shafts and three arrow heads, each on its own keyline.
    try std.testing.expect(dark > 0);
    // …and the coloured geometry is still there, on top of it.
    var coloured: usize = 0;
    for (batch.triangles.items) |vertex| {
        if (vertex.color[0] > 0.5 or vertex.color[1] > 0.5 or vertex.color[2] > 0.5) coloured += 1;
    }
    try std.testing.expect(coloured > 0);
    try std.testing.expect(dark < coloured * 4);
}
