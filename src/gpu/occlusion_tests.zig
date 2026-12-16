//! The occlusion buffer without a device (`gpu/occlusion.zig`): what a wall
//! hides, what it does not, and every case it must leave visible.
const std = @import("std");
const occlusion = @import("occlusion.zig");
const culling = @import("culling.zig");
const math = @import("../math/vec.zig");

const Box = culling.Box;
const unit = Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };

/// A camera at the origin looking down -Z, 60-degree lens, 16:9.
fn viewProj() math.Mat {
    const eye = math.vec3(0, 0, 0);
    const view = math.lookAtRh(eye, eye + math.vec3(0, 0, -1), math.vec3_up);
    const projection = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    return math.mul(view, projection);
}

/// A 20 x 10 m wall, 0.5 m thick, 10 m in front of the camera.
fn wallBuffer() occlusion.Buffer {
    var buffer = occlusion.Buffer{};
    buffer.clear(viewProj());
    buffer.addBox(unit, math.mul(math.scaling(20, 10, 0.5), math.translation(0, 0, -10)), .solid);
    return buffer;
}

fn boxAt(x: f32, y: f32, z: f32, size: f32) Box {
    return culling.transformBox(unit, math.mul(math.scaling(size, size, size), math.translation(x, y, z)));
}

test "with no occluder nothing is occluded" {
    var buffer = occlusion.Buffer{};
    buffer.clear(viewProj());
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, -20, 1)));
    try std.testing.expectEqual(@as(u32, 0), buffer.faces);
}

test "a wall hides a crate behind it and not one in front of it" {
    const buffer = wallBuffer();
    // Only the faces turned to the camera are drawn: the front and none of
    // the sides (the wall is straight ahead and wider than its depth).
    try std.testing.expectEqual(@as(u32, 1), buffer.faces);
    try std.testing.expect(buffer.occluded(boxAt(0, 0, -20, 1)));
    try std.testing.expect(buffer.occluded(boxAt(-3, 2, -30, 2)));
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, -5, 1)));
}

test "a crate that pokes past the wall's edge, or straddles its plane, stays visible" {
    const buffer = wallBuffer();
    // At 20 m the wall's silhouette spans x -20..20: a crate at x = 21 is past it.
    try std.testing.expect(!buffer.occluded(boxAt(21, 0, -20, 2)));
    // Half through the wall: its near half is in front of it.
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, -10, 2)));
    // Past the top edge.
    try std.testing.expect(!buffer.occluded(boxAt(0, 12, -20, 2)));
}

test "a box with a corner behind the camera is always visible, and a NaN box too" {
    const buffer = wallBuffer();
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, 0, 3)));
    const nan = std.math.nan(f32);
    try std.testing.expect(!buffer.occluded(.{ .min = .{ nan, 0, -20 }, .max = .{ 1, 1, -19 } }));
}

test "a camera inside a box sees none of its faces (all back faces), so it hides nothing" {
    var buffer = occlusion.Buffer{};
    buffer.clear(viewProj());
    // The camera stands inside this wall: from inside, every face is turned away.
    buffer.addBox(unit, math.mul(math.scaling(4, 4, 0.5), math.translation(0, 0, -0.2)), .solid);
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, -20, 1)));
    try std.testing.expectEqual(@as(u32, 0), buffer.faces);
}

test "an occluder crossing the near plane marks nothing in front of it" {
    var buffer = occlusion.Buffer{};
    buffer.clear(viewProj());
    // A wall whose front face is 0.05 m away, inside the 0.1 m near plane: the
    // GPU clips that face, so it may mark nothing.
    buffer.addBox(unit, math.mul(math.scaling(4, 4, 0.1), math.translation(0, 0, -0.1)), .solid);
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, -20, 1)));
}

test "a plane hides what is below it seen from above, and nothing seen from below" {
    // The camera 5 m above a 10 m floor, looking straight down.
    const eye = math.vec3(0, 5, 0);
    const view = math.lookAtRh(eye, eye + math.vec3(0, -1, 0), math.vec3(0, 0, -1));
    const projection = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    var buffer = occlusion.Buffer{};
    buffer.clear(math.mul(view, projection));
    const floor = Box{ .min = .{ -5, 0, -5 }, .max = .{ 5, 0, 5 } };
    buffer.addBox(floor, math.identity(), .plane);
    try std.testing.expect(buffer.occluded(boxAt(0, -3, 0, 1)));
    try std.testing.expect(!buffer.occluded(boxAt(0, 2, 0, 1)));

    // From below, the plane is back-face culled: the box above shows through.
    const under = math.vec3(0, -5, 0);
    const up_view = math.lookAtRh(under, under + math.vec3(0, 1, 0), math.vec3(0, 0, -1));
    buffer.clear(math.mul(up_view, projection));
    buffer.addBox(floor, math.identity(), .plane);
    try std.testing.expect(!buffer.occluded(boxAt(0, 3, 0, 1)));
}

test "a mirrored box still hides what is behind it (its far faces are the ones drawn)" {
    var buffer = occlusion.Buffer{};
    buffer.clear(viewProj());
    buffer.addBox(unit, math.mul(math.scaling(-20, 10, 0.5), math.translation(0, 0, -10)), .solid);
    try std.testing.expect(buffer.occluded(boxAt(0, 0, -20, 1)));
    try std.testing.expect(!buffer.occluded(boxAt(0, 0, -5, 1)));
}
