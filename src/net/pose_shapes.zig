//! **Plain geometry on a recorded pose** (`lag_comp.Pose`): how far a point is
//! from it, where a swept sphere meets it first, how near a line comes, whether
//! a box touches it. The physics world is never asked about the past, so what
//! it would answer is worked out here.
//!
//! Every shape is convex, so the distance to it along a straight line has one
//! lowest point: the searches below cannot miss it.
const std = @import("std");
const lag_comp = @import("lag_comp.zig");

const Pose = lag_comp.Pose;
const V3 = [3]f32;

/// Halvings of a search along a line: a thousand metres to a tenth of a
/// millimetre.
const search_rounds: usize = 48;
/// Closer than this is touching, metres.
const touch: f32 = 1e-4;

/// How far `point` is from the pose's surface, metres; negative inside.
pub fn distanceTo(pose: Pose, point: V3) f32 {
    const local = lag_comp.rotateInverse(pose.rotation, lag_comp.sub(point, pose.centre));
    switch (pose.shape) {
        .sphere => |radius| return length(local) - radius,
        .capsule => |capsule| {
            const along = std.math.clamp(local[1], -capsule.half, capsule.half);
            return length(.{ local[0], local[1] - along, local[2] }) - capsule.radius;
        },
        .box => |half| {
            var outside: V3 = undefined;
            var inside: f32 = -std.math.inf(f32);
            for (&outside, local, half) |*lane, value, extent| {
                const beyond = @abs(value) - extent;
                lane.* = @max(beyond, 0);
                inside = @max(inside, beyond);
            }
            return length(outside) + @min(inside, 0);
        },
        .none => return std.math.inf(f32),
    }
}

/// How near the line from `from` to `to` comes to the pose, metres, and where
/// along it (0 to 1).
pub const Nearest = struct { distance: f32, along: f32 };

pub fn nearest(pose: Pose, from: V3, to: V3) Nearest {
    var low: f32 = 0;
    var high: f32 = 1;
    for (0..search_rounds) |_| {
        const third = (high - low) / 3;
        const left = low + third;
        const right = high - third;
        if (distanceTo(pose, mix(from, to, left)) <= distanceTo(pose, mix(from, to, right))) high = right else low = left;
    }
    // An end of the line is a lowest point the thirds only come near to.
    var best = Nearest{ .distance = std.math.inf(f32), .along = 0 };
    for ([_]f32{ 0, (low + high) / 2, 1 }) |along| {
        const distance = distanceTo(pose, mix(from, to, along));
        if (distance < best.distance) best = .{ .distance = distance, .along = along };
    }
    return best;
}

/// Where a ray from `from` along `unit` first meets the pose, within
/// `max_distance`.
pub fn ray(pose: Pose, from: V3, unit: V3, max_distance: f32) ?lag_comp.Hit {
    const hit = lag_comp.rayPose(pose, from, unit) orelse return null;
    return if (hit.distance > max_distance) null else hit;
}

/// Where a sphere of `radius` moving from `from` along `unit` for
/// `max_distance` first touches the pose. A radius of 0 is a ray. One that
/// touches it from the start meets it there; in a world with depth only when it
/// goes further in, as each world's own engine answers.
pub fn sweep(pose: Pose, from: V3, unit: V3, max_distance: f32, radius: f32, flat: bool) ?lag_comp.Hit {
    const to = lag_comp.add(from, lag_comp.scaled(unit, max_distance));
    var travelled: f32 = 0;
    if (distanceTo(pose, from) > radius) {
        const lowest = nearest(pose, from, to);
        if (lowest.distance > radius) return null;
        // From out to in there is one crossing.
        var low: f32 = 0;
        var high: f32 = lowest.along;
        for (0..search_rounds) |_| {
            const middle = (low + high) / 2;
            if (distanceTo(pose, mix(from, to, middle)) > radius) low = middle else high = middle;
        }
        travelled = high * max_distance;
    } else if (!flat) {
        const out = normalAt(pose, from) orelse return null;
        if (lag_comp.dot(out, unit) >= 0) return null;
    }
    const centre = lag_comp.add(from, lag_comp.scaled(unit, travelled));
    const normal = normalAt(pose, centre) orelse lag_comp.scaled(unit, -1);
    return .{
        .entity = pose.entity,
        .distance = travelled,
        .point = lag_comp.sub(centre, lag_comp.scaled(normal, @min(@max(distanceTo(pose, centre), 0), radius + touch))),
        .normal = normal,
    };
}

/// The way out of the pose at `point`, by how the distance grows around it.
fn normalAt(pose: Pose, point: V3) ?V3 {
    const step: f32 = 1e-3;
    var slope: V3 = undefined;
    for (&slope, 0..) |*lane, axis| {
        var beyond = point;
        var before = point;
        beyond[axis] += step;
        before[axis] -= step;
        lane.* = distanceTo(pose, beyond) - distanceTo(pose, before);
    }
    const size = length(slope);
    if (!(size > 1e-9)) return null;
    return lag_comp.scaled(slope, 1 / size);
}

/// Whether a turned box (half-extents `half` around `centre`) touches the pose.
pub fn boxTouches(pose: Pose, centre: V3, half: V3, rotation: [4]f32) bool {
    const box = Pose{ .entity = 0, .slot = 0, .centre = centre, .rotation = rotation, .shape = .{ .box = half }, .trigger = false };
    switch (pose.shape) {
        .sphere => |radius| return distanceTo(box, pose.centre) <= radius,
        .capsule => |capsule| {
            const up = lag_comp.rotate(pose.rotation, .{ 0, capsule.half, 0 });
            return nearest(box, lag_comp.sub(pose.centre, up), lag_comp.add(pose.centre, up)).distance <= capsule.radius;
        },
        .box => |own| return boxesTouch(pose.centre, own, pose.rotation, centre, half, rotation),
        .none => return false,
    }
}

/// Two turned boxes, by the fifteen directions one could part them along.
fn boxesTouch(first_at: V3, first_half: V3, first_turn: [4]f32, second_at: V3, second_half: V3, second_turn: [4]f32) bool {
    const between = lag_comp.sub(second_at, first_at);
    var first: [3]V3 = undefined;
    var second: [3]V3 = undefined;
    for (0..3) |axis| {
        var unit: V3 = .{ 0, 0, 0 };
        unit[axis] = 1;
        first[axis] = lag_comp.rotate(first_turn, unit);
        second[axis] = lag_comp.rotate(second_turn, unit);
    }
    for (0..15) |index| {
        const direction = if (index < 3) first[index] else if (index < 6) second[index - 3] else lag_comp.cross(first[(index - 6) / 3], second[(index - 6) % 3]);
        // Two edges side by side part nothing the faces do not.
        if (lag_comp.dot(direction, direction) < 1e-8) continue;
        var reach: f32 = 0;
        for (first, first_half, second, second_half) |own, own_half, other, other_half| {
            reach += @abs(lag_comp.dot(own, direction)) * own_half + @abs(lag_comp.dot(other, direction)) * other_half;
        }
        if (@abs(lag_comp.dot(between, direction)) > reach) return false;
    }
    return true;
}

/// Half the pose's height, and half its width across.
pub const Extent = struct { up: f32, across: f32 };

pub fn extentOf(pose: Pose) Extent {
    switch (pose.shape) {
        .sphere => |radius| return .{ .up = radius, .across = radius },
        .capsule => |capsule| return .{ .up = capsule.half + capsule.radius, .across = capsule.radius },
        .box => |half| {
            var extent: V3 = .{ 0, 0, 0 };
            for (0..3) |axis| {
                var side: V3 = .{ 0, 0, 0 };
                side[axis] = half[axis];
                for (&extent, lag_comp.rotate(pose.rotation, side)) |*lane, value| lane.* += @abs(value);
            }
            return .{ .up = extent[1], .across = @min(extent[0], extent[2]) };
        },
        .none => return .{ .up = 0, .across = 0 },
    }
}

fn length(vector: V3) f32 {
    return @sqrt(lag_comp.dot(vector, vector));
}

fn mix(from: V3, to: V3, along: f32) V3 {
    return .{ from[0] + (to[0] - from[0]) * along, from[1] + (to[1] - from[1]) * along, from[2] + (to[2] - from[2]) * along };
}

test {
    _ = @import("pose_shapes_tests.zig");
}
