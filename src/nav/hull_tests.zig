//! A hull holds every point, is closed and bulges nowhere inwards, whatever it
//! is made from.
const std = @import("std");
const hull_mod = @import("hull.zig");

const testing = std.testing;
const allocator = std.testing.allocator;
const Hull = hull_mod.Hull;

fn dot(left: [3]f64, right: [3]f64) f64 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// How far the farthest of `points` sticks out of a hull, in metres, and its
/// volume. A face without a surface has no side to be on.
fn measure(hull: *const Hull, points: []const [3]f32) struct { out: f64, volume: f64 } {
    var out: f64 = -std.math.inf(f64);
    var volume: f64 = 0;
    var number: usize = 0;
    while (number < hull.indices.len) : (number += 3) {
        var corners: [3][3]f64 = undefined;
        for (&corners, hull.indices[number..][0..3]) |*corner, index| {
            for (corner, hull.positions[index]) |*lane, own| lane.* = own;
        }
        var sides: [2][3]f64 = undefined;
        for (&sides, corners[1..]) |*side, corner| for (side, corner, corners[0]) |*lane, there, here| {
            lane.* = there - here;
        };
        const flat: [3]f64 = .{
            sides[0][1] * sides[1][2] - sides[0][2] * sides[1][1],
            sides[0][2] * sides[1][0] - sides[0][0] * sides[1][2],
            sides[0][0] * sides[1][1] - sides[0][1] * sides[1][0],
        };
        volume += dot(flat, corners[0]) / 6;
        const twice = @sqrt(dot(flat, flat));
        // Slivers between points on one line.
        if (twice < 1e-4) continue;
        for (points) |point| {
            var above: f64 = 0;
            for (point, corners[0], flat) |own, corner, lane| above += (@as(f64, own) - corner) * lane / twice;
            out = @max(out, above);
        }
    }
    return .{ .out = out, .volume = volume };
}

/// Each edge has the face on its other side, and there are as many corners,
/// edges and faces as a ball has.
fn expectClosed(hull: *const Hull) !void {
    var edges: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
    defer edges.deinit(allocator);
    var number: usize = 0;
    while (number < hull.indices.len) : (number += 3) {
        const face = hull.indices[number..][0..3];
        for (0..3) |corner| {
            const entry = try edges.getOrPut(allocator, .{ face[corner], face[(corner + 1) % 3] });
            try testing.expect(!entry.found_existing);
        }
    }
    var each = edges.keyIterator();
    while (each.next()) |edge| try testing.expect(edges.contains(.{ edge[1], edge[0] }));
    try testing.expectEqual(2 + edges.count() / 2, hull.positions.len + hull.indices.len / 3);
}

test "navmesh hull: a box of many points is its corners and hardly more" {
    var points: std.ArrayList([3]f32) = .empty;
    defer points.deinit(allocator);
    for (0..6) |x| for (0..6) |y| for (0..6) |z| for (0..2) |_| {
        try points.append(allocator, .{ @as(f32, @floatFromInt(x)) * 0.4 + 3, @as(f32, @floatFromInt(y)) * 0.2, @as(f32, @floatFromInt(z)) * 0.6 - 1 });
    };
    var hull = (try hull_mod.wrap(allocator, points.items)).?;
    defer hull.deinit(allocator);
    try expectClosed(&hull);
    // The four it starts from may lie in the middle of a side.
    try testing.expect(hull.positions.len >= 8 and hull.positions.len <= 12);
    const size = measure(&hull, points.items);
    try testing.expectApproxEqAbs(@as(f64, 2 * 1 * 3), size.volume, 1e-5);
    try testing.expect(size.out < 1e-5);
}

test "navmesh hull: every point of a cloud is in it" {
    var random: std.Random.DefaultPrng = .init(5);
    const draw = random.random();
    for (0..60) |round| {
        const points = try allocator.alloc([3]f32, 4 + draw.uintLessThan(usize, 400));
        defer allocator.free(points);
        // Clouds, sheets with a little to them, and points that lie on a grid.
        const size: [3]f32 = .{ 0.2 + 20 * draw.float(f32), 0.05 + 4 * draw.float(f32), 0.2 + 20 * draw.float(f32) };
        for (points) |*point| for (point, size) |*lane, side| {
            const share = draw.float(f32) - 0.5;
            lane.* = if (round % 3 == 0) @round(share * 6) / 6 * side else share * side;
        };
        var hull = try hull_mod.wrap(allocator, points) orelse continue;
        defer hull.deinit(allocator);
        try expectClosed(&hull);
        const seen = measure(&hull, points);
        errdefer std.debug.print("round {d}: {d} points, {d} corners, {d:.6} m out\n", .{ round, points.len, hull.positions.len, seen.out });
        try testing.expect(seen.out < 2 * hull_mod.tolerance);
        try testing.expect(seen.volume > 0);
    }
}

test "navmesh hull: a ball of many points has no more corners than physics gives it, and is round" {
    const points = try allocator.alloc([3]f32, 20000);
    defer allocator.free(points);
    var random: std.Random.DefaultPrng = .init(2);
    const draw = random.random();
    for (points) |*point| {
        var length: f32 = 0;
        while (!(length > 0.05 and length <= 1)) {
            for (point) |*lane| lane.* = draw.float(f32) * 2 - 1;
            length = @sqrt(point[0] * point[0] + point[1] * point[1] + point[2] * point[2]);
        }
        for (point) |*lane| lane.* *= 3 / length;
    }
    var hull = (try hull_mod.wrap(allocator, points)).?;
    defer hull.deinit(allocator);
    try expectClosed(&hull);
    const out = measure(&hull, points).out;
    errdefer std.debug.print("{d} corners, {d:.4} m out\n", .{ hull.positions.len, out });
    try testing.expect(hull.positions.len <= hull_mod.most_corners and hull.positions.len > 200);
    // A ball of 3 m, to 2 parts in a hundred.
    try testing.expect(out < 0.06);
}

test "navmesh hull: a sheet becomes a plate, and what has no surface nothing" {
    // An L cut from paper that lies askew.
    var sheet: [6][3]f32 = .{ .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 0, 3 }, .{ 0, 0, 3 } };
    for (&sheet) |*point| point[1] = point[0] * 0.5 + point[2] * 0.25;
    var hull = (try hull_mod.wrap(allocator, &sheet)).?;
    defer hull.deinit(allocator);
    try expectClosed(&hull);
    try testing.expect(measure(&hull, &sheet).out < 0.003);
    // The square of 12 less the corner that is cut off, 3 by 2 halved, and how askew it is.
    const surface = (12.0 - 3.0) * @sqrt(1.0 + 0.25 + 0.0625);
    try testing.expectApproxEqAbs(@as(f64, surface * 4 * hull_mod.tolerance), measure(&hull, &sheet).volume, 2e-3);

    const line = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 5, 5, 5 } };
    try testing.expect(try hull_mod.wrap(allocator, &line) == null);
    const dot_only: [9][3]f32 = @splat(.{ 1, 2, 3 });
    try testing.expect(try hull_mod.wrap(allocator, &dot_only) == null);
    try testing.expect(try hull_mod.wrap(allocator, &.{}) == null);
    const odd = [_][3]f32{ .{ std.math.nan(f32), 0, 0 }, .{ 0, std.math.inf(f32), 0 }, .{ 0, 0, 0 }, .{ 1, 0, 0 } };
    try testing.expect(try hull_mod.wrap(allocator, &odd) == null);
    // Numbers near the ends of what there is.
    const far = [_][3]f32{ .{ -1e30, 0, 0 }, .{ 1e30, 0, 0 }, .{ 0, 1e30, 0 }, .{ 0, 0, 1e30 }, .{ 1e-30, 1e-30, 1e-30 } };
    var huge = (try hull_mod.wrap(allocator, &far)).?;
    defer huge.deinit(allocator);
    try expectClosed(&huge);
}
