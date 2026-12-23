//! What a box covers of the picture, and which meshes are drawn to hide what
//! is behind them (docs/RENDERING.md → "What hides what").
const std = @import("std");
const zm = @import("zmath");
const occluder_choice = @import("occluder_choice.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Box = occluder_choice.Box;
const Candidate = occluder_choice.Candidate;

fn viewFrom(eye: zm.Vec, at: zm.Vec) occluder_choice.View {
    const view_proj = zm.mul(zm.lookAtRh(eye, at, zm.f32x4(0, 1, 0, 0)), zm.perspectiveFovRh(1.0, 1.5, 0.1, 500));
    return .{ .view_proj = view_proj, .width = 300, .height = 200 };
}

/// The pixels a ray through whose middle hits `box`, one by one.
fn counted(view: *const occluder_choice.View, box: *const Box) f32 {
    const back = zm.inverse(view.view_proj);
    var count: f32 = 0;
    var row: f32 = 0.5;
    while (row < view.height) : (row += 1) {
        var column: f32 = 0.5;
        while (column < view.width) : (column += 1) {
            const x = column / view.width * 2 - 1;
            const y = 1 - row / view.height * 2;
            const near = divided(zm.mul(zm.f32x4(x, y, 0, 1), back));
            const far = divided(zm.mul(zm.f32x4(x, y, 1, 1), back));
            count += @floatFromInt(@intFromBool(hits(near, far - near, box)));
        }
    }
    return count;
}

fn divided(point: zm.Vec) zm.Vec {
    return point / zm.splat(zm.Vec, point[3]);
}

fn hits(from: zm.Vec, way: zm.Vec, box: *const Box) bool {
    var enters: f32 = 0;
    var leaves: f32 = 1;
    for (box.axes) |axis| {
        const half = zm.f32x4(axis[0], axis[1], axis[2], 0);
        const long = zm.dot3(half, half)[0];
        const middle = zm.f32x4(box.center[0], box.center[1], box.center[2], 0);
        const start = zm.dot3(from - middle, half)[0] / long;
        const along = zm.dot3(way, half)[0] / long;
        if (@abs(along) < 1e-9) {
            if (@abs(start) > 1) return false;
            continue;
        }
        const one = (-1 - start) / along;
        const other = (1 - start) / along;
        enters = @max(enters, @min(one, other));
        leaves = @min(leaves, @max(one, other));
    }
    return enters < leaves;
}

test "occluder choice: a box covers the pixels its outline does, turned, off the screen's edge and far away" {
    const view = viewFrom(zm.f32x4(0, 2, 10, 1), zm.f32x4(0, 1, 0, 1));
    const turned = zm.matToQuat(zm.mul(zm.rotationY(0.7), zm.rotationX(0.4)));
    const boxes = [_]Box{
        .{ .center = .{ 0, 1, 0 }, .axes = .{ .{ 2, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 0.2 } } },
        .{ .center = .{ 1, 1, -3 }, .axes = turnedAxes(turned, .{ 1.5, 0.5, 1 }) },
        .{ .center = .{ -40, 5, -90 }, .axes = turnedAxes(turned, .{ 6, 4, 6 }) },
        // Half of it is off the left edge.
        .{ .center = .{ -8.2, 1, 0 }, .axes = .{ .{ 2, 0, 0 }, .{ 0, 2, 0 }, .{ 0, 0, 0.1 } } },
    };
    for (boxes) |box| {
        const pixels = view.pixels(&box);
        const real = counted(&view, &box);
        try expect(real > 20);
        // The outline is exact, the share of it on the screen a rectangle's.
        try std.testing.expectApproxEqRel(real, pixels, 0.12);
    }
    // Wholly beside the picture.
    try expectEqual(0, view.pixels(&.{ .center = .{ -60, 1, 0 }, .axes = .{ .{ 2, 0, 0 }, .{ 0, 2, 0 }, .{ 0, 0, 1 } } }));
    // Around the camera: all of it.
    try expectEqual(view.area(), view.pixels(&.{ .center = .{ 0, 0, 0 }, .axes = .{ .{ 50, 0, 0 }, .{ 0, 5, 0 }, .{ 0, 0, 50 } } }));
}

fn turnedAxes(turn: zm.Quat, half: [3]f32) [3][3]f32 {
    var out: [3][3]f32 = undefined;
    for (&out, half, 0..) |*axis, size, index| {
        var unit: [4]f32 = @splat(0);
        unit[index] = size;
        const placed = zm.rotate(turn, unit);
        axis.* = .{ placed[0], placed[1], placed[2] };
    }
    return out;
}

test "occluder choice: the most pixels for each triangle first, as many as the budget draws" {
    const view = viewFrom(zm.f32x4(0, 0, 5, 1), zm.f32x4(0, 0, 0, 1));
    const wall = Candidate{ .pixels = 9000, .triangles = 12, .id = 0 };
    const tree = Candidate{ .pixels = 20000, .triangles = 5000, .id = 1 };
    const house = Candidate{ .pixels = 24000, .triangles = 600, .id = 2 };
    const gravel = Candidate{ .pixels = 900, .triangles = 4000, .id = 3 };
    var all = [_]Candidate{ gravel, tree, house, wall };
    try expectChosen(&.{ 0, 2, 1 }, occluder_choice.choose(&all, &view, .{ .least = 2 }));
    // The tree does not fit; what is lighter and worth less still does.
    const shed = Candidate{ .pixels = 300, .triangles = 100, .id = 4 };
    var more = [_]Candidate{ shed, tree, house, wall };
    try expectChosen(&.{ 0, 2, 4 }, occluder_choice.choose(&more, &view, .{ .least = 2, .triangles = 1000 }));
    // Drawn over often enough: no more.
    var many = [_]Candidate{ wall, house, tree };
    try expectChosen(&.{0}, occluder_choice.choose(&many, &view, .{ .least = 2, .pictures = 0.1 }));
    // The same worth: the first of them, whatever order they came in.
    const twin = Candidate{ .pixels = 9000, .triangles = 12, .id = 9 };
    var twins = [_]Candidate{ twin, wall };
    try expectChosen(&.{0}, occluder_choice.choose(&twins, &view, .{ .meshes = 1 }));
}

test "occluder choice: a hill far off is worth the thousands of triangles of its ground, a tree of as many is not" {
    // Two hundredths of a picture of 1080 lines, and a tree beside it.
    const view = occluder_choice.View{ .view_proj = zm.identity(), .width = 1920, .height = 1080 };
    const hill = Candidate{ .pixels = 0.02 * view.area(), .triangles = 8192, .id = 0 };
    const tree = Candidate{ .pixels = 3000, .triangles = 8192, .id = 1 };
    var both = [_]Candidate{ tree, hill };
    try expectChosen(&.{0}, occluder_choice.choose(&both, &view, .{}));
}

fn expectChosen(ids: []const u32, chosen: []const Candidate) !void {
    try expectEqual(ids.len, chosen.len);
    for (ids, chosen) |id, candidate| try expectEqual(id, candidate.id);
}
