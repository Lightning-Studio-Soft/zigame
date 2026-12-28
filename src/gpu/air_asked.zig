//! **Which tiles of the sun's blocks the fog of a view can ask** (`air_block_turns.zig`): those under the part of the
//! view that each of the sun's maps serves. A map holds much more, all that may throw a shadow into it and what the
//! camera sees when it turns, and in a hall three tiles of four are asked by no cell.
//!
//! What is left out is remembered (`Layer.blank`) and made in the frame in which the view first reaches it.
const std = @import("std");
const math = @import("../math/vec.zig");
const numbers = @import("../environment/air.zig");
const turns = @import("air_block_turns.zig");

/// A view as its fog's cells lie in it, and where the sun's maps meet along it.
pub const View = struct {
    rays: numbers.Rays,
    /// How far the cells reach, metres of view depth.
    reach: f32,
    /// The view depth at which each map ends.
    splits: [turns.most_layers]f32 = @splat(std.math.inf(f32)),

    /// The place at `x` and `y` of the picture (-1 to 1), `depth` ahead.
    pub fn point(self: *const View, x: f32, y: f32, depth: f32) math.Vec {
        const parallel = self.rays.eye[3] > 0.5;
        var out: [3]f32 = undefined;
        for (&out, 0..) |*part, axis| {
            const ray = self.rays.middle[axis] + self.rays.across[axis] * x + self.rays.up[axis] * y;
            part.* = self.rays.eye[axis] + if (parallel) ray + self.rays.forward[axis] * depth else ray * depth;
        }
        return math.vec3(out[0], out[1], out[2]);
    }

    /// The tiles of `layer`, which the sheet has as `laid`, a map of `side` texels cut into `along` tiles.
    pub fn tilesOf(self: *const View, layer: usize, laid: *const turns.Laid, side: u32, along: u32) turns.Tiles {
        var out = turns.Tiles.none;
        const from = if (layer == 0) 0 else self.splits[layer - 1];
        const to = @min(self.splits[layer], self.reach);
        if (!(from < to)) return out;
        const wide: f32 = @floatFromInt(side / along);
        const tiles: i32 = @intCast(along);
        const window = laid.window();
        // Four blocks around a place, of the widest size one a tile, and a quarter that waits is asked a little aside.
        const rim = wide + laid.map.mostOff() + 1;
        var corners: [8][2]f32 = undefined;
        for (&corners, 0..) |*corner, index| {
            const place = laid.map.placeOf(self.point(if (index & 1 == 0) -1 else 1, if (index & 2 == 0) -1 else 1, if (index & 4 == 0) from else to), @floatFromInt(side));
            for (corner, place[0..2], laid.shift) |*at, texels, shift| at.* = texels + @as(f32, @floatFromInt(shift));
            // A view that shows nothing, or one with no end: all of it.
            if (!(@abs(corner[0]) < 1e7) or !(@abs(corner[1]) < 1e7)) {
                out.add(.square(along), tiles);
                return out;
            }
        }
        const first = @divFloor(window.y0, @as(i32, @intCast(side / along)));
        const last = @divFloor(window.y1 - 1, @as(i32, @intCast(side / along)));
        var row = first;
        while (row <= last) : (row += 1) {
            const top = @as(f32, @floatFromInt(row)) * wide - rim;
            const bottom = top + wide + 2 * rim;
            // The corners span the view's part in the map, and so its widest place in this row lies on a line between two.
            var low = std.math.inf(f32);
            var high = -std.math.inf(f32);
            for (&corners, 0..) |one, index| for (corners[index..]) |other| {
                const upper, const lower = if (one[1] <= other[1]) .{ one, other } else .{ other, one };
                if (upper[1] > bottom or lower[1] < top) continue;
                for ([_]f32{ @max(upper[1], top), @min(lower[1], bottom) }) |y| {
                    const part = if (lower[1] > upper[1]) (y - upper[1]) / (lower[1] - upper[1]) else 0;
                    for ([_]f32{ upper[0] + (lower[0] - upper[0]) * part, if (lower[1] > upper[1]) upper[0] + (lower[0] - upper[0]) * part else lower[0] }) |x| {
                        low = @min(low, x);
                        high = @max(high, x);
                    }
                }
            };
            if (low > high) continue;
            const x0 = @max(low - rim, @as(f32, @floatFromInt(window.x0)));
            const x1 = @min(high + rim, @as(f32, @floatFromInt(window.x1 - 1)));
            if (x0 > x1) continue;
            out.add(.{ .x0 = @intFromFloat(@floor(x0 / wide)), .y0 = row, .x1 = @as(i32, @intFromFloat(@floor(x1 / wide))) + 1, .y1 = row + 1 }, tiles);
        }
        return out;
    }
};
