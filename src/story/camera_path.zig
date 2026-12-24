//! **A line through points for a camera to travel** (docs/STORY.md →
//! "Cameras"): smooth through every point, at an even pace whatever the
//! distances between them, so the ease on the travel is the only thing that
//! speeds it up or slows it down.
//!
//! The line is the centripetal cubic through the points: it never loops or
//! overshoots between two that are close together, which the everyday one does.
const std = @import("std");
const math = @import("../math/vec.zig");

const Vec = math.Vec;

/// Most points one line goes through.
pub const max_points: usize = 64;
/// Straight pieces each stretch between two points is measured in.
const pieces: usize = 24;

pub const Spot = struct {
    position: Vec,
    /// Which way the line goes there, one metre long; nothing for a single point.
    direction: Vec,
};

/// The place `progress` (0 to 1) of the way along the line through `points`.
/// Points past `max_points` are left out; the reader refuses them.
pub fn at(points: []const [3]f32, progress: f32) Spot {
    const used = points[0..@min(points.len, max_points)];
    if (used.len == 0) return .{ .position = math.vec3_zero, .direction = math.vec3_zero };
    if (used.len == 1) return .{ .position = point(used, 0), .direction = math.vec3_zero };
    const stretches = used.len - 1;
    var lengths: [max_points]f32 = undefined;
    var total: f32 = 0;
    for (0..stretches) |index| {
        lengths[index] = lengthOf(curveOf(used, index));
        total += lengths[index];
    }
    var left = std.math.clamp(progress, 0, 1) * total;
    var index: usize = 0;
    while (index + 1 < stretches and left > lengths[index]) : (index += 1) left -= lengths[index];
    const curve = curveOf(used, index);
    const along = placeAt(curve, left);
    const slope = curve.slope(along);
    const pace = math.length3(slope)[0];
    return .{
        .position = curve.position(along),
        .direction = if (pace > 1e-6) slope / math.splat3(pace) else math.vec3_zero,
    };
}

/// How long the whole line is, metres.
pub fn length(points: []const [3]f32) f32 {
    const used = points[0..@min(points.len, max_points)];
    var total: f32 = 0;
    if (used.len < 2) return 0;
    for (0..used.len - 1) |index| total += lengthOf(curveOf(used, index));
    return total;
}

fn point(points: []const [3]f32, index: usize) Vec {
    return math.vec3(points[index][0], points[index][1], points[index][2]);
}

/// One stretch: its ends and how the line leaves and arrives.
const Curve = struct {
    start: Vec,
    end: Vec,
    leave: Vec,
    arrive: Vec,

    fn position(self: Curve, along: f32) Vec {
        const square = along * along;
        const cube = square * along;
        return self.start * math.splat3(2 * cube - 3 * square + 1) +
            self.leave * math.splat3(cube - 2 * square + along) +
            self.end * math.splat3(3 * square - 2 * cube) +
            self.arrive * math.splat3(cube - square);
    }

    fn slope(self: Curve, along: f32) Vec {
        const square = along * along;
        return self.start * math.splat3(6 * square - 6 * along) +
            self.leave * math.splat3(3 * square - 4 * along + 1) +
            self.end * math.splat3(6 * along - 6 * square) +
            self.arrive * math.splat3(3 * square - 2 * along);
    }
};

/// The stretch from point `index` to the next one.
fn curveOf(points: []const [3]f32, index: usize) Curve {
    const start = point(points, index);
    const end = point(points, index + 1);
    // Past the ends the line goes on the way it came.
    const before = if (index > 0) point(points, index - 1) else start + (start - end);
    const after = if (index + 2 < points.len) point(points, index + 2) else end + (end - start);
    const first = knot(before, start);
    const middle = knot(start, end);
    const last = knot(end, after);
    const leave = (start - before) / math.splat3(first) - (end - before) / math.splat3(first + middle) + (end - start) / math.splat3(middle);
    const arrive = (end - start) / math.splat3(middle) - (after - start) / math.splat3(middle + last) + (after - end) / math.splat3(last);
    return .{ .start = start, .end = end, .leave = leave * math.splat3(middle), .arrive = arrive * math.splat3(middle) };
}

/// The square root of the distance: what makes the line centripetal. Two
/// points in one place count as a hair apart, so nothing divides by zero.
fn knot(from: Vec, to: Vec) f32 {
    return @max(@sqrt(math.length3(to - from)[0]), 1e-3);
}

fn lengthOf(curve: Curve) f32 {
    var total: f32 = 0;
    var before = curve.start;
    for (1..pieces + 1) |piece| {
        const now = curve.position(@as(f32, @floatFromInt(piece)) / pieces);
        total += math.length3(now - before)[0];
        before = now;
    }
    return total;
}

/// Where on the stretch (0 to 1) `metres` of it have gone by.
fn placeAt(curve: Curve, metres: f32) f32 {
    var left = metres;
    var before = curve.start;
    for (1..pieces + 1) |piece| {
        const now = curve.position(@as(f32, @floatFromInt(piece)) / pieces);
        const step = math.length3(now - before)[0];
        if (left <= step or piece == pieces) {
            const part = if (step > 1e-9) std.math.clamp(left / step, 0, 1) else 1;
            return (@as(f32, @floatFromInt(piece - 1)) + part) / pieces;
        }
        left -= step;
        before = now;
    }
    return 1;
}

test {
    _ = @import("camera_path_tests.zig");
}
