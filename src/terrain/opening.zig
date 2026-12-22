//! **A square of a height map that is not the map's ground** (docs/PROCGEN.md →
//! "A volume set into a height map"): something else stands in its place, so the
//! map is neither drawn nor solid there.
//!
//! **Its corners are where every level has an edge.** The drawn ground's quads
//! double in width from one level to the next (`height_tiles.zig`), and a hole
//! can only be made of whole ones. So an opening begins and ends on multiples of
//! `alignment` samples: up to the level whose quads are that wide its outline is
//! the same line on the map, also while a tile slides from one level to the
//! next. Past it the quads that lie whole in the opening are left out, and that
//! is hundreds of metres off.
const std = @import("std");

/// Samples between the places an opening may begin and end at, at the least.
/// Wide ones have wider steps (`Opening.over`).
pub const alignment: u32 = 16;
/// Most such steps along a side.
const most_parts: u32 = 32;
/// Most openings in one map.
pub const most_openings: usize = 64;
/// How far under the other each of the two grounds goes on past the line they
/// meet at, in samples' steps: so neither has an edge there, for an eye to look
/// past or for a body to catch on.
pub const overlap_depth: f32 = 0.02;

pub const Opening = struct {
    /// Its first sample: the column from -X, the row from -Z.
    column: u32,
    row: u32,
    /// Quads along a side.
    quads: u32,

    /// The smallest square of whole steps around a box on a map `map_quads`
    /// quads a side: the box's middle and its size along X and Z, in samples
    /// from the map's -X -Z corner. It stays on the map. Null when the middle is
    /// off it, or the map is smaller than one step.
    pub fn over(map_quads: u32, middle: [2]f32, size: [2]f32) ?Opening {
        const last: f32 = @floatFromInt(map_quads);
        for (middle, size) |at, wide| {
            // The negations refuse what is not a number.
            if (!(at >= 0 and at <= last) or !(wide >= 0)) return null;
        }
        var part = alignment;
        while (part <= map_quads) : (part *= 2) {
            const most: f32 = @floatFromInt(map_quads / part);
            const unit: f32 = @floatFromInt(part);
            // Numbers are often round ones, and a box on the steps stays on them
            // whatever rounding does to it.
            const slack = 0.02 / unit;
            var low: [2]f32 = undefined;
            var high: [2]f32 = undefined;
            for (middle, size, &low, &high) |at, wide, *from, *to| {
                from.* = std.math.clamp(@floor((at - wide * 0.5) / unit + slack), 0, most - 1);
                to.* = std.math.clamp(@ceil((at + wide * 0.5) / unit - slack), from.* + 1, most);
            }
            const parts = @max(high[0] - low[0], high[1] - low[1]);
            if (parts > most_parts) continue;
            // The shorter side grows both ways, as far as the map goes.
            for (middle, &low, high) |at, *from, to| {
                const centred = std.math.clamp(@round(at / unit - parts * 0.5 - slack), to - parts, from.*);
                from.* = std.math.clamp(centred, 0, most - parts);
            }
            return .{
                .column = @as(u32, @intFromFloat(low[0])) * part,
                .row = @as(u32, @intFromFloat(low[1])) * part,
                .quads = @as(u32, @intFromFloat(parts)) * part,
            };
        }
        return null;
    }

    /// Whether the quad at (`column`, `row`) of `level`'s own is left out: it and
    /// the one it slides into, at the next level, lie whole in the opening.
    pub fn takesQuad(self: Opening, level: u32, column: u32, row: u32) bool {
        const wide = @as(u32, 2) << @intCast(level);
        const from_column = column / 2 * wide;
        const from_row = row / 2 * wide;
        return from_column >= self.column and from_column + wide <= self.column + self.quads and
            from_row >= self.row and from_row + wide <= self.row + self.quads;
    }

    /// Whether the sample at (`column`, `row`) is inside and not on its edge: no
    /// triangle of the map with such a corner is ground.
    pub fn holdsSample(self: Opening, column: u32, row: u32) bool {
        return column > self.column and column < self.column + self.quads and row > self.row and row < self.row + self.quads;
    }

    /// Whether the two share more than an edge.
    pub fn overlaps(self: Opening, other: Opening) bool {
        return self.column < other.column + other.quads and other.column < self.column + self.quads and
            self.row < other.row + other.quads and other.row < self.row + self.quads;
    }

    /// Whether any of the square of samples from (`column`, `row`), `quads` wide,
    /// is in it.
    pub fn meets(self: Opening, column: u32, row: u32, quads: u32) bool {
        return self.overlaps(.{ .column = column, .row = row, .quads = quads });
    }
};

/// A number for a list of them: the same list, the same number.
pub fn digestOf(openings: []const Opening) u64 {
    if (openings.len == 0) return 0;
    var hasher: std.hash.Wyhash = .init(0x09E2_1261);
    for (openings) |opening| hasher.update(std.mem.asBytes(&[3]u32{ opening.column, opening.row, opening.quads }));
    return hasher.final() | 1;
}

test {
    _ = @import("opening_tests.zig");
}
