//! **Where a piece of water lies**: its middle, its ways along and up, and how
//! far it reaches, so the ripples, what wades in it and the picture of it all
//! mean the same place (docs/RENDERING.md → "Wading").
const std = @import("std");
const math = @import("../math/vec.zig");
const water_component = @import("../components/water.zig");

const Water = water_component.Water;

/// The rest surface of a water, in metres whatever its entity's scale.
pub const Plane = struct {
    middle: [3]f32,
    /// Of length one: its X, away from its floor, its Z.
    right: [3]f32,
    up: [3]f32,
    ahead: [3]f32,
    /// Half its width and half its length.
    half: [2]f32,
    /// Its entity's size, which its large waves are stretched by.
    scale: [3]f32,

    /// Of `water` on an entity with this world matrix, as high as its tide has it at
    /// `time`; null for one that is flat, or somewhere no number says.
    pub fn of(matrix: math.Mat, water: *const Water, time: f32) ?Plane {
        var out: Plane = undefined;
        inline for (.{ "right", "up", "ahead" }, 0..) |name, axis| {
            const long = @sqrt(matrix[axis][0] * matrix[axis][0] + matrix[axis][1] * matrix[axis][1] + matrix[axis][2] * matrix[axis][2]);
            if (!(long > 1e-6) or !std.math.isFinite(long)) return null;
            out.scale[axis] = long;
            @field(out, name) = .{ matrix[axis][0] / long, matrix[axis][1] / long, matrix[axis][2] / long };
        }
        const tide = water.tideAt(time);
        const place: [4]f32 = matrix[3];
        for (&out.middle, place[0..3], out.up) |*lane, at, up| lane.* = at + up * tide;
        out.half = .{ @abs(water.size[0]) * out.scale[0] * 0.5, @abs(water.size[1]) * out.scale[2] * 0.5 };
        if (!std.math.isFinite(out.middle[0] + out.middle[1] + out.middle[2] + out.half[0] + out.half[1])) return null;
        return out;
    }

    /// A place in the world, as metres along, over the rest surface, and across.
    pub fn within(self: *const Plane, place: [3]f32) [3]f32 {
        return self.turned(.{ place[0] - self.middle[0], place[1] - self.middle[1], place[2] - self.middle[2] });
    }

    /// A way in the world, in the water's own frame.
    pub fn turned(self: *const Plane, way: [3]f32) [3]f32 {
        return .{ dot(way, self.right), dot(way, self.up), dot(way, self.ahead) };
    }

    /// `within`, back.
    pub fn outside(self: *const Plane, place: [3]f32) [3]f32 {
        const way = self.turnedBack(place);
        return .{ self.middle[0] + way[0], self.middle[1] + way[1], self.middle[2] + way[2] };
    }

    /// `turned`, back.
    pub fn turnedBack(self: *const Plane, way: [3]f32) [3]f32 {
        var out: [3]f32 = undefined;
        for (&out, self.right, self.up, self.ahead) |*lane, right, up, ahead| lane.* = right * way[0] + up * way[1] + ahead * way[2];
        return out;
    }

    /// Whether `(x, z)` in its own frame lies on it, or within `margin` metres.
    pub fn holds(self: *const Plane, x: f32, z: f32, margin: f32) bool {
        return @abs(x) <= self.half[0] + margin and @abs(z) <= self.half[1] + margin;
    }

    /// How far its large waves lift it at `(x, z)` in its own frame, metres.
    pub fn lift(self: *const Plane, waves: *const [3]water_component.Wave, x: f32, z: f32, time: f32) f32 {
        return water_component.surfaceAt(.steady, waves, x / self.scale[0], z / self.scale[2], time).height * self.scale[1];
    }
};

fn dot(one: [3]f32, other: [3]f32) f32 {
    return one[0] * other[0] + one[1] * other[1] + one[2] * other[2];
}

test "ripples: a water's own frame is in metres, whatever its entity's turn and scale" {
    const water: Water = .{ .size = .{ 10, 4, 0, 0 } };
    // A quarter turn about Y, twice as wide, three times as high.
    const matrix = math.Mat{
        .{ 0, 0, -2, 0 },
        .{ 0, 3, 0, 0 },
        .{ 1, 0, 0, 0 },
        .{ 5, 1, 7, 1 },
    };
    const plane = Plane.of(matrix, &water, 0).?;
    try std.testing.expectEqual([2]f32{ 10, 2 }, plane.half);
    const place = plane.within(.{ 5, 1.5, 4 });
    try std.testing.expectApproxEqAbs(@as(f32, 3), place[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), place[1], 1e-5);
    const back = plane.outside(place);
    for (back, [3]f32{ 5, 1.5, 4 }) |lane, wanted| try std.testing.expectApproxEqAbs(wanted, lane, 1e-5);
    try std.testing.expect(plane.holds(9.9, 1.9, 0) and !plane.holds(10.1, 0, 0) and plane.holds(10.1, 0, 0.5));
    var flat = matrix;
    flat[1] = @splat(0);
    try std.testing.expect(Plane.of(flat, &water, 0) == null);
    // The tide is metres too, and not three times as high.
    const high = Plane.of(matrix, &.{ .size = water.size, .tide = 2, .tide_time = 40 }, 10).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2), high.middle[1], 1e-5);
}
