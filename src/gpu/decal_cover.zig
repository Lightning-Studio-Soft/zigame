//! **Where in the picture something may be**, roughly: 64 by 64 cells, each
//! covered or not. A box goes in as the rectangle its corners make on the
//! screen, so a cell may be covered where nothing is, and never the other way
//! round. What the decals ask before a mesh under them is drawn a second time
//! (`gpu/world_decals.zig`).
const std = @import("std");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");

/// Cells each way.
pub const side = 64;

/// Boxes asked about at once (`Cover.meetsEach`).
pub const lane_count = 8;
const Lanes = @Vector(lane_count, f32);
/// How much further than it is a box is taken there, of the picture's half: an
/// eighth of a cell, and far more than two ways to work it out can differ by.
const slack = 1.0 / 256.0;

/// A rectangle of cells, both ends in it.
pub const Cells = struct {
    left: u6,
    right: u6,
    low: u6,
    high: u6,

    pub const everywhere = Cells{ .left = 0, .right = side - 1, .low = 0, .high = side - 1 };

    /// The cells `box` may show in, `to_clip` taking its own frame to clip space
    /// (row vectors). Null when it is off the picture; everywhere when a part of
    /// it is beside or behind the eye, where its corners say nothing.
    pub fn of(box: culling.Box, to_clip: math.Mat) ?Cells {
        // Corner by corner and not all eight in one vector: of eight lanes the
        // compiler's own backend takes a wrong least in a Debug build.
        var left = std.math.floatMax(f32);
        var low = left;
        var right = -left;
        var high = -left;
        for (0..8) |corner| {
            var clip = to_clip[3];
            for (0..3) |axis| {
                const at = if (corner >> @intCast(axis) & 1 == 1) box.max[axis] else box.min[axis];
                clip += to_clip[axis] * @as(math.Vec, @splat(at));
            }
            // Not "at most 0": a number that is none is no answer either.
            if (!(clip[3] > 1e-4)) return everywhere;
            const across = clip[0] / clip[3];
            const up = clip[1] / clip[3];
            left = @min(left, across);
            right = @max(right, across);
            low = @min(low, up);
            high = @max(high, up);
        }
        if (left > 1 or right < -1 or low > 1 or high < -1) return null;
        return .{ .left = cellOf(left), .right = cellOf(right), .low = cellOf(low), .high = cellOf(high) };
    }

    fn cellOf(at: f32) u6 {
        return clamped((at + 1) * (side / 2));
    }

    fn row(self: Cells) u64 {
        const wide: u6 = self.right - self.left;
        return (@as(u64, std.math.maxInt(u64)) >> (side - 1 - wide)) << self.left;
    }
};

pub const Cover = struct {
    rows: [side]u64 = @splat(0),
    empty: bool = true,
    /// Holds every covered cell.
    within: Cells = .{ .left = side - 1, .right = 0, .low = side - 1, .high = 0 },

    pub fn add(self: *Cover, cells: Cells) void {
        const row = cells.row();
        for (self.rows[cells.low .. @as(usize, cells.high) + 1]) |*there| there.* |= row;
        self.empty = false;
        self.within = .{
            .left = @min(self.within.left, cells.left),
            .right = @max(self.within.right, cells.right),
            .low = @min(self.within.low, cells.low),
            .high = @max(self.within.high, cells.high),
        };
    }

    /// Which of eight boxes in the world may show in a covered cell, `to_clip`
    /// taking the world to clip space (row vectors). Whatever a box holds that
    /// `meets` says so of is among them, however it is turned in there.
    pub fn meetsEach(self: *const Cover, min: *const [3][lane_count]f32, max: *const [3][lane_count]f32, to_clip: *const math.Mat) @Vector(lane_count, bool) {
        if (self.empty) return @splat(false);
        // The least and the most each clip coordinate is anywhere in a box.
        const rows = [4][4]f32{ to_clip[0], to_clip[1], to_clip[2], to_clip[3] };
        var least: [3]Lanes = undefined;
        var most: [3]Lanes = undefined;
        for ([_]usize{ 0, 1, 3 }, &least, &most) |column, *low, *high| {
            low.* = @splat(rows[3][column]);
            high.* = low.*;
            for (0..3) |axis| {
                const factor = rows[axis][column];
                const one: Lanes = if (factor >= 0) min[axis] else max[axis];
                const other: Lanes = if (factor >= 0) max[axis] else min[axis];
                low.* += @as(Lanes, @splat(factor)) * one;
                high.* += @as(Lanes, @splat(factor)) * other;
            }
        }
        // So far from the left of the picture and from its foot, in cells.
        const zero: Lanes = @splat(0);
        const half: Lanes = @splat(side / 2);
        const before: Lanes = @splat(1 - slack);
        const after: Lanes = @splat(1 + slack);
        const left = (least[0] / @select(f32, least[0] >= zero, most[2], least[2]) + before) * half;
        const right = (most[0] / @select(f32, most[0] >= zero, least[2], most[2]) + after) * half;
        const low = (least[1] / @select(f32, least[1] >= zero, most[2], least[2]) + before) * half;
        const high = (most[1] / @select(f32, most[1] >= zero, least[2], most[2]) + after) * half;
        // Of one that is partly beside or behind the eye, they say nothing.
        const ahead = least[2] > @as(Lanes, @splat(1e-4));
        const clear = ahead & ((right < asLanes(self.within.left)) | (left >= asLanes(@as(f32, self.within.right) + 1)) |
            (high < asLanes(self.within.low)) | (low >= asLanes(@as(f32, self.within.high) + 1)));
        var out: [lane_count]bool = ~clear;
        const surely: [lane_count]bool = clear | ~ahead;
        if (@reduce(.And, @as(@Vector(lane_count, bool), surely))) return out;
        const lefts: [lane_count]f32 = left;
        const rights: [lane_count]f32 = right;
        const lows: [lane_count]f32 = low;
        const highs: [lane_count]f32 = high;
        for (&out, surely, 0..) |*answer, known, lane| {
            if (known) continue;
            answer.* = self.meets(.{ .left = clamped(lefts[lane]), .right = clamped(rights[lane]), .low = clamped(lows[lane]), .high = clamped(highs[lane]) });
        }
        return out;
    }

    /// Whether any of `cells` is covered.
    pub fn meets(self: *const Cover, cells: Cells) bool {
        if (self.empty) return false;
        const row = cells.row();
        for (self.rows[cells.low .. @as(usize, cells.high) + 1]) |there| if (there & row != 0) return true;
        return false;
    }
};

fn asLanes(value: f32) Lanes {
    return @splat(value);
}

fn clamped(cell: f32) u6 {
    return @intFromFloat(@min(@max(cell, 0), side - 1));
}

test {
    _ = @import("decal_cover_tests.zig");
}
