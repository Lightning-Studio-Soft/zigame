//! **Where a ground is, and the world seen from it**: what solid voxel ground
//! (`voxel_ground_ops.zig`) and what grows on a terrain (`solid_growth_ops.zig`) need
//! to look things up in their own space, where their pieces lie in rows.
const std = @import("std");
const zm = @import("zmath");
const physics = @import("../physics/physics.zig");

/// An entity's place, at scale 1.
pub const Place = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },

    /// A point of its own space in the world.
    pub fn toWorld(self: Place, point: [3]f32) [3]f32 {
        const turned = zm.rotate(self.rotation, zm.f32x4(point[0], point[1], point[2], 0));
        return .{ self.position[0] + turned[0], self.position[1] + turned[1], self.position[2] + turned[2] };
    }

    /// The box of the world about one of its own space, `margin` metres bigger every way.
    pub fn boxToWorld(self: Place, min: [3]f32, max: [3]f32, margin: f32) physics.Box {
        var middle: [3]f32 = undefined;
        var half: [3]f32 = undefined;
        for (&middle, &half, min, max) |*at, *across, low, high| {
            at.* = low + (high - low) * 0.5;
            across.* = (high - low) * 0.5 + margin;
        }
        const at = self.toWorld(middle);
        const turned = halfOf(self.rotation, half);
        return .{
            .min = .{ at[0] - turned[0], at[1] - turned[1], at[2] - turned[2] },
            .max = .{ at[0] + turned[0], at[1] + turned[1], at[2] + turned[2] },
        };
    }

    /// A question about the world in its own space.
    pub fn swathOf(self: Place, query: physics.Sweep) Swath {
        const back = zm.conjugate(self.rotation);
        const from = zm.rotate(back, zm.f32x4(query.from[0] - self.position[0], query.from[1] - self.position[1], query.from[2] - self.position[2], 0));
        const along = zm.rotate(back, zm.f32x4(query.along[0], query.along[1], query.along[2], 0));
        return .{
            .line = .{ .from = .{ from[0], from[1], from[2] }, .along = .{ along[0], along[1], along[2] } },
            .half = @splat(query.grow),
        };
    }

    /// The region of `question` in its own space: the box about it.
    pub fn swathIn(self: Place, question: *const physics.Question) Swath {
        var swath = self.swathOf(.{ .from = question.sweep.from, .grow = question.sweep.grow });
        const box = question.turnedBox() orelse return swath;
        const back = zm.conjugate(self.rotation);
        const turn: [4]f32 = box.turn;
        const long = @sqrt(turn[0] * turn[0] + turn[1] * turn[1] + turn[2] * turn[2] + turn[3] * turn[3]);
        var across = zm.f32x4s(0);
        for (box.half, 0..) |half, axis| {
            // As the engine has it, a side is a little more than nothing.
            var corner = [4]f32{ 0, 0, 0, 0 };
            corner[axis] = half + 0.002;
            var side: zm.Vec = corner;
            if (long > 1e-3) side = zm.rotate(@as(zm.Quat, turn) / zm.f32x4s(long), side);
            across += @abs(zm.rotate(back, side));
        }
        swath.half = .{ across[0], across[1], across[2] };
        return swath;
    }

    /// A box of the world, `margin` metres bigger every way, in its own space.
    pub fn swathAbout(self: Place, box: physics.Box, margin: f32) Swath {
        var middle: [3]f32 = undefined;
        var half: [3]f32 = undefined;
        for (&middle, &half, box.min, box.max) |*at, *across, low, high| {
            at.* = low + (high - low) * 0.5;
            across.* = (high - low) * 0.5 + margin;
        }
        var swath = self.swathOf(.{ .from = middle });
        swath.half = halfOf(zm.conjugate(self.rotation), half);
        return swath;
    }
};

/// Half of what a box takes up once it is turned.
fn halfOf(turn: [4]f32, half: [3]f32) [3]f32 {
    const across = @abs(zm.rotate(turn, zm.f32x4(half[0], 0, 0, 0))) + @abs(zm.rotate(turn, zm.f32x4(0, half[1], 0, 0))) + @abs(zm.rotate(turn, zm.f32x4(0, 0, half[2], 0)));
    return .{ across[0], across[1], across[2] };
}

/// Where something may be, in a ground's own space: a box about every point of a line.
pub const Swath = struct {
    line: physics.Sweep,
    half: [3]f32,

    pub fn isFinite(self: Swath) bool {
        for (self.line.from, self.line.along, self.half) |from, along, half| {
            if (!std.math.isFinite(from) or !std.math.isFinite(along) or !std.math.isFinite(half)) return false;
        }
        return true;
    }

    /// Whether any of it is in the box from `min` to `max`.
    pub fn meets(self: Swath, min: [3]f32, max: [3]f32) bool {
        return self.enters(min, max) != null;
    }

    /// The share of the line at which it comes to that box, 0 when it starts there; null
    /// when it never does.
    pub fn enters(self: Swath, min: [3]f32, max: [3]f32) ?f32 {
        var low = min;
        var high = max;
        for (&low, &high, self.half) |*from, *to, aside| {
            from.* -= aside;
            to.* += aside;
        }
        return self.line.enters(low, high);
    }
};
