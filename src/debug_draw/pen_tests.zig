//! The camera a debug stroke is built for and the strokes themselves
//! (`pen.zig`), with no device: every claim is about vertices.
const std = @import("std");
const math = @import("../math/vec.zig");
const pen_mod = @import("pen.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");

const View = pen_mod.View;
const Pen = pen_mod.Pen;
const Batch = overlay_batch.Batch;
const allocator = std.testing.allocator;

/// Looking down -Z from z = 10 at a 400 x 300 target.
fn frontView() View {
    const view = math.lookToRh(math.vec3(0, 0, 10), math.vec3(0, 0, -1), math.vec3(0, 1, 0));
    const proj = math.perspectiveFovRh(math.toRadians(60), 400.0 / 300.0, 0.1, 100);
    return View.init(view, proj, 400, 300);
}

fn orthoView() View {
    const view = math.lookToRh(math.vec3(0, 0, 10), math.vec3(0, 0, -1), math.vec3(0, 1, 0));
    const proj = math.orthographicOffCenterRh(-5 * 400.0 / 300.0, 5 * 400.0 / 300.0, 5, -5, 0.1, 100);
    return View.init(view, proj, 400, 300);
}

test "the view recovers the eye, the look direction and the projection kind" {
    const view = frontView();
    try std.testing.expectApproxEqAbs(@as(f32, 10), view.eye[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1), view.forward[2], 1e-4);
    try std.testing.expect(!view.orthographic);
    try std.testing.expect(orthoView().orthographic);
}

test "a pixel spans more metres further away, and the same everywhere in orthographic" {
    const view = frontView();
    const near = view.metresPerPixel(math.vec3(0, 0, 5));
    const far = view.metresPerPixel(math.vec3(0, 0, 0));
    // Depth 5 against depth 10.
    try std.testing.expectApproxEqAbs(far, 2 * near, 1e-5);
    // …and the number is what a pixel really is: 1 px sideways at the origin
    // projects one pixel over.
    const here = view.project(math.vec3(0, 0, 0)).?;
    const over = view.project(math.vec3(far, 0, 0)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), over[0] - here[0], 1e-3);

    const flat = orthoView();
    try std.testing.expectApproxEqAbs(flat.metresPerPixel(math.vec3(0, 0, 5)), flat.metresPerPixel(math.vec3(3, 1, -20)), 1e-7);
    // 10 m of view over 300 px.
    try std.testing.expectApproxEqAbs(@as(f32, 10.0 / 300.0), flat.metresPerPixel(math.vec3(0, 0, 0)), 1e-6);
}

test "the pull moves a point nearer without moving it on screen" {
    for ([_]View{ frontView(), orthoView() }) |view| {
        const point = math.vec3(1.3, -0.7, -2);
        const pulled = view.pull(point);
        const before = view.project(point).?;
        const after = view.project(pulled).?;
        try std.testing.expectApproxEqAbs(before[0], after[0], 1e-3);
        try std.testing.expectApproxEqAbs(before[1], after[1], 1e-3);
        // Nearer the camera along the look direction.
        try std.testing.expect(math.dot3(pulled - view.eye, view.forward)[0] < math.dot3(point - view.eye, view.forward)[0]);
    }
}

test "a one-pixel stroke is a hairline and a wider one is a ribbon that many pixels wide" {
    var batch = Batch.init(allocator);
    defer batch.deinit();
    var pen = Pen.init(&batch, frontView());
    try pen.line(math.vec3(-1, 0, 0), math.vec3(1, 0, 0), .{ 1, 0, 0, 1 }, .solid);
    try std.testing.expectEqual(@as(usize, 2), batch.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), batch.triangles.items.len);

    batch.reset();
    const wide = frontView().withStroke(3);
    pen = Pen.init(&batch, wide);
    try pen.line(math.vec3(-1, 0, 0), math.vec3(1, 0, 0), .{ 1, 0, 0, 1 }, .solid);
    try std.testing.expectEqual(@as(usize, 0), batch.lines.items.len);
    try std.testing.expectEqual(@as(usize, 6), batch.triangles.items.len);
    // Its thickness on screen is the three pixels asked for.
    var top: f32 = std.math.inf(f32);
    var bottom: f32 = -std.math.inf(f32);
    for (batch.triangles.items) |vertex| {
        const at = wide.project(math.vec3(vertex.position[0], vertex.position[1], vertex.position[2])).?;
        top = @min(top, at[1]);
        bottom = @max(bottom, at[1]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 3), bottom - top, 0.05);
}

test "a dashed line is shorter pieces of the same line, with both ends drawn" {
    var batch = Batch.init(allocator);
    defer batch.deinit();
    const view = frontView();
    var pen = Pen.init(&batch, view);
    const from = math.vec3(-2, 0, 0);
    const to = math.vec3(2, 0, 0);
    try pen.line(from, to, .{ 1, 1, 1, 1 }, .dashed);
    const segments = batch.lines.items.len / 2;
    try std.testing.expect(segments > 3);
    // The first dash starts at `from` (pulled), so a dashed box keeps its corners.
    const first = batch.lines.items[0].position;
    const pulled = view.pull(from);
    try std.testing.expectApproxEqAbs(pulled[0], first[0], 1e-4);
    // Every dash lies on the line and they cover well under its whole length.
    var covered: f32 = 0;
    var index: usize = 0;
    while (index < batch.lines.items.len) : (index += 2) {
        const a = batch.lines.items[index].position;
        const b = batch.lines.items[index + 1].position;
        try std.testing.expectApproxEqAbs(@as(f32, 0), a[1], 1e-4);
        covered += @abs(b[0] - a[0]);
    }
    try std.testing.expect(covered < 0.8 * 4.0);
    try std.testing.expect(covered > 0.4 * 4.0);
}

test "a box is its twelve edges between its eight corners" {
    var batch = Batch.init(allocator);
    defer batch.deinit();
    var pen = Pen.init(&batch, frontView());
    try pen.box(math.vec3(2, 0, 0), math.qidentity, math.vec3(0.5, 0.25, 1), .{ 1, 1, 1, 1 }, .solid);
    try std.testing.expectEqual(@as(usize, 24), batch.lines.items.len);
    // Every endpoint is a corner: |x - 2| = 0.5, |y| = 0.25, |z| = 1 (before
    // the pull, which is 0.2 % of the distance to the eye).
    for (batch.lines.items) |vertex| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), @abs(vertex.position[0] - 2), 0.03);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), @abs(vertex.position[1]), 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 1), @abs(vertex.position[2]), 0.03);
    }
}

test "a pen stops at its budget and says so" {
    var batch = Batch.init(allocator);
    defer batch.deinit();
    var pen = Pen.init(&batch, frontView());
    pen.budget = 6;
    try pen.line(math.vec3(0, 0, 0), math.vec3(1, 0, 0), .{ 1, 1, 1, 1 }, .solid);
    try pen.line(math.vec3(0, 0, 0), math.vec3(0, 1, 0), .{ 1, 1, 1, 1 }, .solid);
    try pen.line(math.vec3(0, 0, 0), math.vec3(0, 0, 1), .{ 1, 1, 1, 1 }, .solid);
    try std.testing.expect(!pen.truncated);
    try pen.line(math.vec3(1, 1, 1), math.vec3(2, 2, 2), .{ 1, 1, 1, 1 }, .solid);
    try std.testing.expect(pen.truncated);
    try std.testing.expectEqual(@as(usize, 6), batch.lines.items.len);
}

test "a circle of radius r stays r from its centre, in its own plane" {
    var batch = Batch.init(allocator);
    defer batch.deinit();
    const view = frontView();
    var pen = Pen.init(&batch, view);
    const axes = pen_mod.perpendiculars(math.vec3(0, 1, 0));
    try pen.circle(math.vec3(0, 1, 0), axes[0], axes[1], 2, .{ 1, 1, 1, 1 }, .solid);
    try std.testing.expectEqual(pen_mod.circle_segments * 2, batch.lines.items.len);
    for (batch.lines.items) |vertex| {
        const point = math.vec3(vertex.position[0], vertex.position[1], vertex.position[2]);
        // Undo the pull to measure the circle itself.
        const unpulled = (point - view.eye * math.splat3(pen_mod.perspective_pull)) / math.splat3(1 - pen_mod.perspective_pull);
        try std.testing.expectApproxEqAbs(@as(f32, 1), unpulled[1], 1e-3);
        const radius = @sqrt(unpulled[0] * unpulled[0] + unpulled[2] * unpulled[2]);
        try std.testing.expectApproxEqAbs(@as(f32, 2), radius, 1e-3);
    }
}
