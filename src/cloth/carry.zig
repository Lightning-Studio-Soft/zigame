//! **What of a fast turn a cloth does not feel** (docs/CLOTH.md → "What makes it settle"). In a turn
//! once around in a quarter of a second a small step takes the waist of a skirt most of a mesh edge
//! further, and nothing hands that on to the hem in time: edges are drawn out to three times their
//! length, and folds go through each other and stay there. So a cloth feels a turn of its pins
//! only up to `most_felt`, and is carried along with the rest of it as a whole. It flies out
//! as in the fastest turn that it feels.
const std = @import("std");
const math = @import("../math/vec.zig");
const math3 = @import("math3.zig");
const Vec3 = math3.Vec3;

/// The fastest turn a cloth feels, in radians a second: one and a half times around. A figure that
/// turns once around in a second, speeding up and slowing down, just gets there. Skirts of 250 to
/// 1,500 points stay on through any turn with it, and with twice as much some tear.
pub const most_felt: f32 = 1.5 * std.math.tau;

/// One frame of such a turn; none where `carried` is 0.
pub const Carry = struct {
    axis: Vec3 = math3.zero,
    /// How far the pins turn in the frame, in radians, and how much of it the cloth is carried.
    whole: f32 = 0,
    carried: f32 = 0,
    /// The middle of the pins as the frame begins, and as it ends.
    from: Vec3 = math3.zero,
    to: Vec3 = math3.zero,
    /// The way the cloth goes as a whole as the frame begins, in m/s, and how far that turns in the frame.
    going: Vec3 = math3.zero,
    bent: f32 = 0,
    /// Seconds in the frame.
    frame_dt: f32 = 1,

    /// For pins, the points of no `inv_masses`, that go from `before` to `after`. A waist that bends
    /// as it turns counts as the stiff one that fits it best.
    pub fn of(inv_masses: []const f32, before: []const Vec3, after: []const Vec3, velocities: []const Vec3, frame_dt: f32) Carry {
        var from = math3.zero;
        var to = math3.zero;
        var pins: f32 = 0;
        for (inv_masses, before, after) |inv_mass, first, last| {
            if (inv_mass != 0) continue;
            from = math3.add(from, first);
            to = math3.add(to, last);
            pins += 1;
        }
        if (pins < 2) return .{};
        from = math3.scale(from, 1 / pins);
        to = math3.scale(to, 1 / pins);
        var shared: [3]Vec3 = @splat(math3.zero);
        for (inv_masses, before, after) |inv_mass, first, last| {
            if (inv_mass != 0) continue;
            const arm = math3.sub(last, to);
            for (&shared, math3.sub(first, from)) |*row, share| row.* = math3.addScaled(row.*, arm, share);
        }
        const turn = bestTurn(shared) orelse return .{};
        const imaginary: Vec3 = .{ turn[1], turn[2], turn[3] };
        const length = math3.len(imaginary);
        const whole = 2 * std.math.atan2(length, @abs(turn[0]));
        const carried = whole - most_felt * frame_dt;
        if (!(carried > 0) or !(length > 1e-6)) return .{};
        const axis = math3.scale(imaginary, (if (turn[0] < 0) @as(f32, -1) else 1) / length);
        const going = goingOf(inv_masses, velocities);
        return .{
            .axis = axis,
            .whole = whole,
            .carried = carried,
            .going = going,
            .bent = bentOf(axis, carried, math3.scale(going, frame_dt), math3.sub(to, from)),
            .from = from,
            .to = to,
            .frame_dt = frame_dt,
        };
    }

    /// Carry the free points through the small step that ends at `alpha` of the frame. The way they go turns
    /// with them, but the way of the whole cloth only as far as the pins go round too (`bentOf`): a cape behind a
    /// figure that spins goes in a circle, and a skirt on one that turns while it runs goes straight on.
    pub fn move(self: Carry, inv_masses: []const f32, positions: []Vec3, velocities: []Vec3, substep_dt: f32, alpha: f32) void {
        if (self.carried == 0) return;
        const turn = self.by(self.carried * substep_dt / self.frame_dt);
        const begun = @max(0, alpha - substep_dt / self.frame_dt);
        const middle = math3.lerp(self.from, self.to, begun);
        const went = turned(self.by(self.bent * begun), self.going);
        const goes = turned(self.by(self.bent * alpha), self.going);
        for (inv_masses, positions, velocities) |inv_mass, *position, *velocity| {
            if (inv_mass == 0) continue;
            position.* = math3.add(middle, turned(turn, math3.sub(position.*, middle)));
            velocity.* = math3.add(goes, turned(turn, math3.sub(velocity.*, went)));
        }
    }

    /// The pins at `alpha` of the frame.
    pub fn pose(self: Carry, alpha: f32) Pose {
        if (self.carried == 0) return .{ .alpha = alpha };
        return .{ .alpha = alpha, .arc = .{
            .first = self.by(self.whole * alpha),
            .last = self.by(self.whole * (alpha - 1)),
            .carry = self,
        } };
    }

    /// The farthest that a point is carried in the frame.
    pub fn reach(self: Carry, point: Vec3) f32 {
        return if (self.carried == 0) 0 else self.carried * math3.dist(point, self.from);
    }

    fn by(self: Carry, angle: f32) math.Quat {
        return math.quatFromAxisAngle(math.vec3(self.axis[0], self.axis[1], self.axis[2]), angle);
    }
};

/// The mean velocity of the points that are free.
fn goingOf(inv_masses: []const f32, velocities: []const Vec3) Vec3 {
    var sum = math3.zero;
    var free: f32 = 0;
    for (inv_masses, velocities) |inv_mass, velocity| {
        if (inv_mass == 0) continue;
        sum = math3.add(sum, velocity);
        free += 1;
    }
    return math3.scale(sum, 1 / @max(free, 1));
}

/// How far the way of a whole cloth turns in a frame in which it is `carried` about `axis`, would go `cloth_way`
/// and the middle of its pins goes `pins_way`. A skirt's pins stand around the axis, so their middle goes where the
/// figure does: round with it, or straight on under it. A cape's are behind it and swing round it, faster in a turn
/// on the heel than the figure runs, and which way that is says nothing: from twice as fast as the cloth goes, the
/// figure counts as one that runs where it faces, and its cape as one that comes along.
fn bentOf(axis: Vec3, carried: f32, cloth_way: Vec3, pins_way: Vec3) f32 {
    // On a circle the straight way from its beginning to its end lies halfway between the two.
    const seen = std.math.clamp(2 * angleAbout(axis, cloth_way, pins_way), 0, carried);
    const faster = math3.len(across(axis, pins_way)) / @max(math3.len(across(axis, cloth_way)), 1e-6);
    return seen + (carried - seen) * std.math.clamp(faster - 1, 0, 1);
}

/// What of `vec` goes across `axis`.
fn across(axis: Vec3, vec: Vec3) Vec3 {
    return math3.addScaled(vec, axis, -math3.dot(vec, axis));
}

/// How far `first` has to turn about `axis` to go the way of `last`, seen along it, in radians.
fn angleAbout(axis: Vec3, first: Vec3, last: Vec3) f32 {
    const from = across(axis, first);
    const to = across(axis, last);
    return std.math.atan2(math3.dot(axis, math3.cross(from, to)), math3.dot(from, to));
}

/// Where the points of a garment's pose are within a frame: on the arc of the turn. On the straight way a
/// waist that turns half around would shrink to a dot.
pub const Pose = struct {
    alpha: f32,
    arc: ?struct { first: math.Quat, last: math.Quat, carry: Carry } = null,

    pub fn at(self: Pose, before: Vec3, after: Vec3) Vec3 {
        const arc = self.arc orelse return math3.lerp(before, after, self.alpha);
        const first = turned(arc.first, math3.sub(before, arc.carry.from));
        const last = turned(arc.last, math3.sub(after, arc.carry.to));
        return math3.add(math3.lerp(arc.carry.from, arc.carry.to, self.alpha), math3.lerp(first, last, self.alpha));
    }
};

/// The turn, real part first, that takes arms the nearest to other arms, where `shared` is the sum of
/// their products: the longest axis of Horn's matrix ("Closed-form solution of absolute orientation
/// using unit quaternions", 1987). Null for arms of no length.
fn bestTurn(shared: [3]Vec3) ?[4]f32 {
    const trace = shared[0][0] + shared[1][1] + shared[2][2];
    const skew = [3]f32{ shared[1][2] - shared[2][1], shared[2][0] - shared[0][2], shared[0][1] - shared[1][0] };
    var matrix: [4][4]f32 = undefined;
    matrix[0][0] = trace;
    for (0..3) |row| {
        matrix[0][row + 1] = skew[row];
        matrix[row + 1][0] = skew[row];
        for (0..3) |column| matrix[row + 1][column + 1] = shared[row][column] + shared[column][row] - (if (row == column) trace else 0);
    }
    // Made positive, and squared until the longest axis is all that is left of it.
    var size: f32 = 0;
    for (matrix) |row| for (row) |value| {
        size = @max(size, @abs(value));
    };
    if (!(size > 1e-12) or !std.math.isFinite(size)) return null;
    for (0..4) |axis| matrix[axis][axis] += 4 * size;
    for (0..squarings) |_| matrix = squared(matrix);
    // From no turn at all, so pins in a line turn about it by nothing. Half a turn lies square to that, and
    // a line fits one about every axis across it: the upright one, as a figure turns, else any.
    const start = [4]f32{ 1, 1e-6, 1e-3, 1e-6 };
    var turn: [4]f32 = undefined;
    var length_sq: f32 = 0;
    for (&turn, matrix) |*value, row| {
        value.* = row[0] * start[0] + row[1] * start[1] + row[2] * start[2] + row[3] * start[3];
        length_sq += value.* * value.*;
    }
    if (!(length_sq > 0)) return null;
    for (&turn) |*value| value.* /= @sqrt(length_sq);
    return turn;
}

const squarings = 8;

fn squared(matrix: [4][4]f32) [4][4]f32 {
    var out: [4][4]f32 = undefined;
    var size: f32 = 0;
    for (&out, matrix) |*row, left| for (row, 0..) |*value, column| {
        value.* = left[0] * matrix[0][column] + left[1] * matrix[1][column] + left[2] * matrix[2][column] + left[3] * matrix[3][column];
        size = @max(size, @abs(value.*));
    };
    for (&out) |*row| for (row) |*value| {
        value.* /= size;
    };
    return out;
}

/// `vec` turned by the unit quaternion `turn`.
fn turned(turn: math.Quat, vec: Vec3) Vec3 {
    const imaginary: Vec3 = .{ turn[0], turn[1], turn[2] };
    const side = math3.scale(math3.cross(imaginary, vec), 2);
    return math3.add(math3.addScaled(vec, side, turn[3]), math3.cross(imaginary, side));
}
