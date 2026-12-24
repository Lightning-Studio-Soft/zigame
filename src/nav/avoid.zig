//! Walking among others without bumping into them: the velocity nearest to the
//! wanted one that keeps clear of everybody for a while ahead
//! (docs/NAVIGATION.md → "Stepping round each other").
//!
//! The method is optimal reciprocal collision avoidance (van den Berg, Guy,
//! Lin, Manocha: "Reciprocal n-body collision avoidance", 2011). Seen from one
//! walker, every other forbids a cone of velocities: those that meet it within
//! `horizon` seconds. The smallest push out of the cone is shared between the
//! two, which leaves each a half plane of velocities to stay in; the answer is
//! the point of all half planes nearest to what the walker wanted. When there
//! is no such point, in a crush, it is the one that breaks them least.
//!
//! Everything is on the ground, seen from above: x and z.
const std = @import("std");

pub const Pair = @Vector(2, f32);

/// Neighbours one walker looks at, the nearest first.
pub const max_neighbours = 10;
/// Half planes one walker can have: its neighbours', and the walls beside it.
pub const max_planes = max_neighbours + 6;

/// The velocities on one side of a line: those with `dot(v - point, normal) >= 0`.
pub const Plane = struct {
    point: Pair,
    /// Of length one, into the side allowed.
    normal: Pair,

    /// How far a velocity is on the wrong side, in metres a second; 0 or less is allowed.
    fn breach(self: *const Plane, velocity: Pair) f32 {
        return -dot(velocity - self.point, self.normal);
    }
};

pub fn dot(left: Pair, right: Pair) f32 {
    return left[0] * right[0] + left[1] * right[1];
}

pub fn lengthOf(pair: Pair) f32 {
    return @sqrt(dot(pair, pair));
}

/// The pair turned a quarter to the left (x to the right, z up).
fn leftOf(pair: Pair) Pair {
    return .{ -pair[1], pair[0] };
}

fn times(pair: Pair, factor: f32) Pair {
    return pair * @as(Pair, @splat(factor));
}

/// The pair, no longer than `most`.
pub fn capped(pair: Pair, most: f32) Pair {
    const length = lengthOf(pair);
    return if (length > most and length > 0) times(pair, most / length) else pair;
}

/// A walker's part in keeping clear of another. What the two take together is
/// the whole push when they would meet, and the whole room when they would not.
pub const Share = struct {
    /// The part of the push apart it takes on itself.
    push: f32,
    /// The part of the room between them it may use.
    room: f32,

    /// Two alike.
    pub const even: Share = .{ .push = 0.5, .room = 0.5 };
    /// Beside someone who does not give way, and does not count on it either.
    pub const all: Share = .{ .push = 1, .room = 1 };
    /// Beside someone who does all of it.
    pub const none: Share = .{ .push = 0, .room = 1 };

    /// For one who gives way by `push`: 0 has the right of way, 1 gives it.
    pub fn yielding(push: f32) Share {
        return .{ .push = push, .room = 1 - push };
    }
};

/// What one walker leaves another: the velocities that keep them apart.
///
/// `gap` runs from the walker to the other, `meeting` is its velocity less the
/// other's, `room` both radii together. `tick` is the length of a tick, in
/// which two that overlap come apart.
pub fn planeFor(gap: Pair, own: Pair, meeting: Pair, room: f32, horizon: f32, tick: f32, share: Share) Plane {
    const distance_squared = dot(gap, gap);
    const overlap = distance_squared < room * room;
    const time = if (overlap) tick else horizon;
    // The velocities that meet within `time` are a disc round `gap / time`,
    // and everything behind it as seen from standing still.
    const centre = times(gap, 1 / time);
    const radius = room / time;
    const from_centre = meeting - centre;
    const away = lengthOf(from_centre);
    var normal: Pair = undefined;
    var push: f32 = undefined;
    if (overlap or dot(from_centre, gap) < -room * away) {
        // Nearest is the front of the disc.
        normal = if (away > 1e-6) times(from_centre, 1 / away) else opposite(gap, distance_squared);
        push = radius - away;
    } else {
        // Nearest is one of the cone's two sides: the one on the side it passes.
        const distance = @sqrt(distance_squared);
        const ahead = times(gap, 1 / distance);
        const sine = room / distance;
        const cosine = @sqrt(@max(0, 1 - sine * sine));
        const left = dot(meeting, leftOf(ahead)) >= 0;
        const outward: Pair = if (left) leftOf(ahead) else times(leftOf(ahead), -1);
        normal = times(outward, cosine) - times(ahead, sine);
        push = -dot(meeting, normal);
    }
    return .{ .point = own + times(normal, push * (if (push > 0) share.push else share.room)), .normal = normal };
}

fn opposite(gap: Pair, distance_squared: f32) Pair {
    // Two in one place: any direction will do, as long as they take different ones.
    if (!(distance_squared > 1e-12)) return .{ 1, 0 };
    return times(gap, -1 / @sqrt(distance_squared));
}

/// The velocity to walk at: the nearest to `wish` that is no faster than `most`
/// and in every plane. The first `walls` planes are never broken; of the others,
/// when all can't be kept, the one broken most is broken least.
pub fn choose(planes: []const Plane, walls: usize, wish: Pair, most: f32) Pair {
    var velocity = capped(wish, most);
    const failed = nearest(planes, wish, most, &velocity) orelse return velocity;
    const least = yield(planes, walls, failed, velocity, most);
    var worst: f32 = 0;
    for (planes[@min(walls, planes.len)..]) |*plane| worst = @max(worst, plane.breach(least));
    if (worst == 0) return least;
    // Many velocities can be as good as that one, and it is the farthest off
    // of them. So let every plane go by the same bit, and look again for the
    // nearest to the wish.
    var eased: [max_planes]Plane = undefined;
    @memcpy(eased[0..planes.len], planes);
    for (eased[@min(walls, planes.len)..planes.len]) |*plane| plane.point -= times(plane.normal, worst + 1e-3);
    velocity = capped(wish, most);
    return if (nearest(eased[0..planes.len], wish, most, &velocity) == null) velocity else least;
}

/// Bring `velocity` to the one nearest to the wish that is in every plane.
/// Answers the plane that leaves none, or null.
fn nearest(planes: []const Plane, wish: Pair, most: f32, velocity: *Pair) ?usize {
    for (planes, 0..) |*plane, index| {
        if (plane.breach(velocity.*) <= 0) continue;
        velocity.* = onPlane(planes[0..index], plane, .{ .nearest = wish }, most) orelse return index;
    }
    return null;
}

const Aim = union(enum) {
    /// As near to this velocity as can be.
    nearest: Pair,
    /// As far along this direction as can be.
    along: Pair,
};

/// The best velocity on the edge of `plane` that is in all of `others` and no
/// faster than `most`, or null when there is none.
fn onPlane(others: []const Plane, plane: *const Plane, aim: Aim, most: f32) ?Pair {
    const direction = leftOf(plane.normal);
    // The part of the line inside the circle of speeds.
    const across = dot(plane.point, plane.normal);
    const inside = most * most - across * across;
    if (inside < 0) return null;
    const middle = dot(plane.point, direction);
    const half = @sqrt(inside);
    var low = -middle - half;
    var high = -middle + half;
    for (others) |*other| {
        const slope = dot(direction, other.normal);
        const offset = dot(other.point - plane.point, other.normal);
        if (@abs(slope) < 1e-6) {
            if (offset > 0) return null;
            continue;
        }
        const crossing = offset / slope;
        if (slope > 0) low = @max(low, crossing) else high = @min(high, crossing);
        if (low > high) return null;
    }
    const at = switch (aim) {
        .nearest => |wish| @min(@max(dot(wish - plane.point, direction), low), high),
        .along => |way| if (dot(way, direction) > 0) high else low,
    };
    return plane.point + times(direction, at);
}

/// Not all planes can be kept: find the velocity whose worst breach is least,
/// walls aside, from the plane that failed on.
fn yield(planes: []const Plane, walls: usize, failed: usize, begun: Pair, most: f32) Pair {
    var velocity = begun;
    var worst: f32 = 0;
    for (planes[failed..], failed..) |*plane, index| {
        if (plane.breach(velocity) <= worst) continue;
        // Where another plane is broken no more than this one is a half plane too.
        var bounds: [max_planes]Plane = undefined;
        const kept = @min(walls, index);
        @memcpy(bounds[0..kept], planes[0..kept]);
        var count = kept;
        for (planes[kept..index]) |*other| {
            const between = other.normal - plane.normal;
            const length = lengthOf(between);
            // The same way round: whichever lies farther in holds for both.
            if (length < 1e-6) continue;
            const normal = times(between, 1 / length);
            const offset = (dot(other.point, other.normal) - dot(plane.point, plane.normal)) / length;
            bounds[count] = .{ .point = times(normal, offset), .normal = normal };
            count += 1;
        }
        velocity = farthest(bounds[0..count], plane.normal, most) orelse velocity;
        worst = @max(plane.breach(velocity), 0);
    }
    return velocity;
}

/// The velocity farthest along `way` that is in all planes and no faster than `most`.
fn farthest(planes: []const Plane, way: Pair, most: f32) ?Pair {
    var velocity = times(way, most);
    for (planes, 0..) |*plane, index| {
        if (plane.breach(velocity) <= 0) continue;
        velocity = onPlane(planes[0..index], plane, .{ .along = way }, most) orelse return null;
    }
    return velocity;
}

const testing = std.testing;

/// The least distance two walkers come to when they keep their velocities for `seconds`.
fn closest(gap: Pair, meeting: Pair, seconds: f32) f32 {
    const speed = dot(meeting, meeting);
    const time = if (speed > 0) @min(@max(dot(gap, meeting) / speed, 0), seconds) else 0;
    return lengthOf(gap - times(meeting, time));
}

test "navmesh avoid: two that share the push stay clear of each other for the whole horizon" {
    var random = std.Random.DefaultPrng.init(11);
    const horizon = 1.5;
    var pushed: usize = 0;
    for (0..4000) |_| {
        const rand = random.random();
        const gap: Pair = .{ rand.float(f32) * 6 - 3, rand.float(f32) * 6 - 3 };
        const room = 0.4 + rand.float(f32);
        if (lengthOf(gap) < room) continue;
        const mine: Pair = .{ rand.float(f32) * 6 - 3, rand.float(f32) * 6 - 3 };
        const theirs: Pair = .{ rand.float(f32) * 6 - 3, rand.float(f32) * 6 - 3 };
        const for_me = planeFor(gap, mine, mine - theirs, room, horizon, 1.0 / 60.0, .even);
        const for_them = planeFor(-gap, theirs, theirs - mine, room, horizon, 1.0 / 60.0, .even);
        const my_choice = choose(&.{for_me}, 0, mine, 100);
        const their_choice = choose(&.{for_them}, 0, theirs, 100);
        try testing.expect(closest(gap, my_choice - their_choice, horizon) >= room - 2e-3);
        // Who was clear already walks on.
        if (closest(gap, mine - theirs, horizon) > room + 1e-3) {
            try testing.expect(lengthOf(my_choice - mine) < 1e-3);
        } else pushed += 1;
    }
    try testing.expect(pushed > 300);
}

test "navmesh avoid: two that overlap come apart in a tick" {
    const tick = 1.0 / 60.0;
    const gap: Pair = .{ 0.5, 0.1 };
    const mine = choose(&.{planeFor(gap, .{ 0, 0 }, .{ 0, 0 }, 0.8, 1, tick, .even)}, 0, .{ 0, 0 }, 100);
    const theirs = choose(&.{planeFor(-gap, .{ 0, 0 }, .{ 0, 0 }, 0.8, 1, tick, .even)}, 0, .{ 0, 0 }, 100);
    try testing.expectApproxEqAbs(@as(f32, 0.8), lengthOf(gap + times(theirs - mine, tick)), 1e-3);
    // Two in one very place too, and not both the same way.
    const one = planeFor(.{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 }, 0.8, 1, tick, .even);
    try testing.expect(std.math.isFinite(one.point[0]) and lengthOf(one.point) > 1);
}

test "navmesh avoid: the choice is the nearest velocity every plane allows" {
    var random = std.Random.DefaultPrng.init(3);
    var solved: usize = 0;
    for (0..600) |_| {
        const rand = random.random();
        var planes: [6]Plane = undefined;
        for (&planes) |*plane| {
            const angle = rand.float(f32) * std.math.tau;
            const normal: Pair = .{ @cos(angle), @sin(angle) };
            plane.* = .{ .normal = normal, .point = times(normal, rand.float(f32) * 1.5 - 1) };
        }
        const wish: Pair = .{ rand.float(f32) * 6 - 3, rand.float(f32) * 6 - 3 };
        const choice = choose(&planes, 0, wish, 2);
        try testing.expect(lengthOf(choice) <= 2 + 1e-3);
        // Look for a better one on a grid.
        var best: ?f32 = null;
        var least_breach = std.math.inf(f32);
        for (0..81) |row| for (0..81) |column| {
            const velocity: Pair = .{ @as(f32, @floatFromInt(column)) * 0.05 - 2, @as(f32, @floatFromInt(row)) * 0.05 - 2 };
            if (lengthOf(velocity) > 2) continue;
            var breach: f32 = 0;
            for (&planes) |*plane| breach = @max(breach, plane.breach(velocity));
            least_breach = @min(least_breach, breach);
            if (breach > 0) continue;
            const away = lengthOf(velocity - wish);
            if (best == null or away < best.?) best = away;
        };
        var breach: f32 = 0;
        for (&planes) |*plane| breach = @max(breach, plane.breach(choice));
        if (best) |away| {
            solved += 1;
            try testing.expect(breach < 2e-3);
            try testing.expect(lengthOf(choice - wish) <= away + 1e-3);
        } else {
            // In a crush the worst breach is as small as it can be.
            try testing.expect(breach <= least_breach + 1e-3);
        }
    }
    try testing.expect(solved > 100 and solved < 550);
}

test "navmesh avoid: a wall is kept whatever the others want" {
    // A wall on the right, three walkers pushing from the left.
    const wall: Plane = .{ .point = .{ 0.1, 0 }, .normal = .{ -1, 0 } };
    var planes: [4]Plane = .{ wall, undefined, undefined, undefined };
    for (planes[1..], 0..) |*plane, index| {
        const side = @as(f32, @floatFromInt(index)) * 0.4 - 0.4;
        plane.* = planeFor(.{ -0.6, side }, .{ 0, 0 }, .{ 0, 0 }, 0.8, 1, 1.0 / 60.0, .all);
    }
    const choice = choose(&planes, 1, .{ 1, 0 }, 3);
    try testing.expect(choice[0] <= 0.1 + 1e-4);
}

test "navmesh avoid: squeezed from two sides it keeps to what it wants instead of shooting off between them" {
    const squeezed = [_]Plane{
        .{ .point = .{ 0.2, 0 }, .normal = .{ 1, 0 } },
        .{ .point = .{ -0.2, 0 }, .normal = .{ -1, 0 } },
    };
    const still = choose(&squeezed, 0, .{ 0, 0 }, 3.5);
    try testing.expect(lengthOf(still) < 0.01);
    const slowly = choose(&squeezed, 0, .{ 1, 0.4 }, 3.5);
    try testing.expectApproxEqAbs(@as(f32, 0), slowly[0], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.4), slowly[1], 0.01);
}
