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
        return @intFromFloat(@min(@max((at + 1) * (side / 2), 0), side - 1));
    }

    fn row(self: Cells) u64 {
        const wide: u6 = self.right - self.left;
        return (@as(u64, std.math.maxInt(u64)) >> (side - 1 - wide)) << self.left;
    }
};

pub const Cover = struct {
    rows: [side]u64 = @splat(0),
    empty: bool = true,

    pub fn add(self: *Cover, cells: Cells) void {
        const row = cells.row();
        for (self.rows[cells.low .. @as(usize, cells.high) + 1]) |*there| there.* |= row;
        self.empty = false;
    }

    /// Whether any of `cells` is covered.
    pub fn meets(self: *const Cover, cells: Cells) bool {
        if (self.empty) return false;
        const row = cells.row();
        for (self.rows[cells.low .. @as(usize, cells.high) + 1]) |there| if (there & row != 0) return true;
        return false;
    }
};

test {
    _ = @import("decal_cover_tests.zig");
}
