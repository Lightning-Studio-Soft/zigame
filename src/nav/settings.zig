//! What a navigation mesh is built for: the size of one agent, and the voxels
//! that fit it (docs/NAVIGATION.md → "Sizes").
//!
//! Every number on the way to a mesh is made of `+ - * /` and the square root,
//! which IEEE 754 rounds the same way on every machine: no `sin`, `cos` or
//! `tan` from a maths library, so two peers build the same bytes.
const std = @import("std");

/// Cells along one side of a tile.
pub const tile_cells: u32 = 64;
/// The most cells an agent's radius may cover: a bigger agent gets bigger cells.
pub const max_reach: u32 = 12;
/// The farthest a coordinate may be, in metres. Anything past it, infinite or
/// NaN is not ground: a stranger's scene picks these numbers.
pub const max_coordinate: f32 = 1e7;
/// The farthest tile there is: `max_coordinate` in tiles of the smallest cells.
pub const max_tile: u32 = @intFromFloat(max_coordinate / (min_cell * @as(f32, tile_cells)) + 1);
/// The smallest side of a cell, in metres.
const min_cell: f32 = 0.02;

/// Where the plane of a side view lies on the mesh, along z: inside a tile for
/// every body whose radius is a round number.
pub const side_z: f32 = 4;
/// Cells on either side of that plane that are ground: enough to stand on, and
/// so few that every way along them is straight.
const side_cells = 3;

/// The body the ground is measured for: a capsule standing on its feet.
pub const AgentSize = struct {
    radius: f32 = 0.4,
    height: f32 = 1.8,
    /// The highest ledge walked up without a jump.
    step: f32 = 0.3,
    /// The steepest ground walked on, in degrees.
    max_slope_deg: f32 = 45,

    /// The same size with every field inside what the build can hold.
    pub fn clean(self: AgentSize) AgentSize {
        const radius = within(self.radius, 0.05, 10, 0.4);
        const height = within(self.height, 0.1, 60, 1.8);
        return .{
            .radius = radius,
            .height = height,
            .step = within(self.step, 0, height * 0.75, 0.3),
            .max_slope_deg = within(self.max_slope_deg, 0, 85, 45),
        };
    }

    /// The same size in steps of 1 cm and 1 degree, so that two bodies a
    /// rounding error apart share one mesh. Radius, height and the slope round
    /// to the nearest; a body never fits less than it did by more than 5 mm.
    pub fn rounded(self: AgentSize) AgentSize {
        const cleaned = self.clean();
        return .{
            .radius = @round(cleaned.radius * 100) / 100,
            .height = @round(cleaned.height * 100) / 100,
            .step = @round(cleaned.step * 100) / 100,
            .max_slope_deg = @round(cleaned.max_slope_deg),
        };
    }

    pub fn eql(self: AgentSize, other: AgentSize) bool {
        return self.radius == other.radius and self.height == other.height and
            self.step == other.step and self.max_slope_deg == other.max_slope_deg;
    }
};

/// What some body on a mesh can do beside walking: how far and how deep ways
/// off the edges of the ground are looked for.
pub const Leaps = struct {
    /// The widest gap, the highest ledge and the deepest drop, in metres.
    far: f32 = 0,
    up: f32 = 0,
    drop: f32 = 0,

    pub fn any(self: *const Leaps) bool {
        return self.far > 0 or self.up > 0 or self.drop > 0;
    }

    /// Enough for this and for `other`, in steps of half a metre: a level's
    /// ground is not built again for every body that jumps a little farther.
    pub fn with(self: *const Leaps, other: *const Leaps) Leaps {
        return .{
            .far = @max(self.far, coarse(other.far, 10)),
            .up = @max(self.up, coarse(other.up, 100)),
            .drop = @max(self.drop, coarse(other.drop, 100)),
        };
    }

    fn coarse(value: f32, most: f32) f32 {
        if (!(value > 0)) return 0;
        return @ceil(@min(value, most) * 2) * 0.5;
    }

    pub fn eql(self: *const Leaps, other: *const Leaps) bool {
        return self.far == other.far and self.up == other.up and self.drop == other.drop;
    }
};

/// `value` in `lo..hi`, `fallback` for NaN.
fn within(value: f32, lo: f32, hi: f32, fallback: f32) f32 {
    if (std.math.isNan(value)) return fallback;
    return @min(@max(value, lo), hi);
}

/// The most pieces one tile is made of: one for every body in every cell of it,
/// so a tower of a hundred and fifty floors is. No more memory goes into a
/// tile, whatever a stranger's scene piles up: such a tile takes half a
/// gigabyte, and all that are built at one time take two of those
/// (`Grounds.buildAll`).
pub const most_pieces: u32 = 1 << 20;

/// Cells past its own that a tile knows as well as its own: whatever takes
/// ground away there stands no farther out than the border it is built with.
pub const known_border = 3;

/// One agent size with what the build works out from it.
pub const Settings = struct {
    size: AgentSize,
    /// Side of a cell, in metres.
    cell: f32,
    /// Cells the radius covers, rounded up.
    reach: u32,
    /// Cells built round a tile and thrown away: what can change a tile's own cells.
    pad: u32,
    slope_cos: f32,
    slope_tan: f32,
    /// How far links are looked for, and the same in cells; 0 looks for none.
    leaps: Leaps = .{},
    leap_cells: u32 = 0,
    most_pieces: u32 = most_pieces,
    /// The level is a side view: what is solid is as deep as it needs to be, and
    /// only the plane at `side_z` is walked on.
    flat: bool = false,

    /// The settings for `size`. `cell` is the wanted side of a cell in metres;
    /// 0 takes a third of the radius, which finds a doorway a quarter wider
    /// than the body whichever way it is turned.
    pub fn of(size: AgentSize, cell: f32) Settings {
        const body = size.clean();
        const wanted = if (cell > 0) cell else body.radius / 3.0;
        const smallest = @max(min_cell, body.radius / @as(f32, @floatFromInt(max_reach)));
        const side = within(wanted, smallest, @max(smallest, 1.0), smallest);
        const reach: u32 = @intFromFloat(@ceil(body.radius / side - 1e-4));
        const cosine = cosDegrees(body.max_slope_deg);
        return .{
            .size = body,
            .cell = side,
            .reach = reach,
            .pad = reach + known_border,
            .slope_cos = cosine,
            .slope_tan = @sqrt(@max(0, 1 - cosine * cosine)) / cosine,
        };
    }

    /// The same with links found by rule. A leap ends at most in the tile beside
    /// the one it begins in.
    pub fn withLeaps(self: Settings, leaps: Leaps) Settings {
        var more = self;
        more.leaps = leaps;
        more.leap_cells = 0;
        if (leaps.any()) {
            // From half a radius before one edge to a radius past the other.
            const far = @ceil((leaps.far + self.size.radius * 1.5) / self.cell) + 2;
            more.leap_cells = @intFromFloat(@min(far, tile_cells - 8));
        }
        more.pad = self.reach + known_border + more.leap_cells;
        return more;
    }

    /// Side of a tile in metres.
    pub fn tileSize(self: *const Settings) f32 {
        return self.cell * @as(f32, @floatFromInt(tile_cells));
    }

    /// The tile a coordinate falls in.
    pub fn tileOf(self: *const Settings, coordinate: f32) i32 {
        return floorCell(coordinate, self.tileSize());
    }

    /// The rows of cells of a side view that are ground, the first and the last,
    /// as every tile counts them.
    pub fn sideRows(self: *const Settings) [2]i32 {
        const middle = floorCell(side_z, self.cell);
        return .{ middle - side_cells, middle + side_cells };
    }

    /// How deep that band is, in metres.
    pub fn sideDepth(self: *const Settings) f32 {
        return (side_cells * 2 + 1) * self.cell;
    }

    /// False for a tile that is never built: past where a level may reach, or
    /// one of a side view that its plane is not in.
    pub fn hasTile(self: *const Settings, x: i32, z: i32) bool {
        return @abs(x) <= max_tile and @abs(z) <= max_tile and self.hasGround(z);
    }

    /// False for the tiles of a side view that its plane is not in.
    pub fn hasGround(self: *const Settings, tile_z: i32) bool {
        if (!self.flat) return true;
        const rows = self.sideRows();
        const cells: i32 = @intCast(tile_cells);
        return @divFloor(rows[0], cells) <= tile_z and tile_z <= @divFloor(rows[1], cells);
    }
};

/// `floor(value / side)` as an integer, held to what an `i32` can carry.
pub fn floorCell(value: f32, side: f32) i32 {
    const raw = @floor(value / side);
    if (std.math.isNan(raw)) return 0;
    if (raw <= -1e9) return -1_000_000_000;
    if (raw >= 1e9) return 1_000_000_000;
    return @intFromFloat(raw);
}

/// The cosine of `0..90` degrees from its series, so that every machine agrees
/// on the last bit (a maths library's `cos` differs between them).
pub fn cosDegrees(degrees: f32) f32 {
    const angle = @as(f64, degrees) * (3.14159265358979323846 / 180.0);
    const square = angle * angle;
    var term: f64 = 1;
    var sum: f64 = 1;
    var index: f64 = 1;
    while (index < 20) : (index += 2) {
        term = -term * square / (index * (index + 1));
        sum += term;
    }
    return @floatCast(sum);
}

/// The sine of `0..90` degrees, as `cosDegrees`.
pub fn sinDegrees(degrees: f32) f32 {
    return cosDegrees(90 - degrees);
}

const testing = std.testing;

test "navmesh settings: a third of the radius is the cell, and nonsense is held to what builds" {
    const plain = Settings.of(.{}, 0);
    try testing.expectApproxEqAbs(@as(f32, 0.4 / 3.0), plain.cell, 1e-6);
    try testing.expectEqual(@as(u32, 3), plain.reach);
    try testing.expectEqual(@as(u32, 6), plain.pad);
    try testing.expectApproxEqAbs(@as(f32, 1), plain.slope_tan, 1e-5);

    const nan = std.math.nan(f32);
    const odd = Settings.of(.{ .radius = nan, .height = -4, .step = std.math.inf(f32), .max_slope_deg = 400 }, nan);
    try testing.expect(odd.cell > 0 and odd.reach >= 1 and odd.reach <= max_reach);
    try testing.expect(odd.size.step <= odd.size.height);
    try testing.expect(std.math.isFinite(odd.slope_tan));

    const giant = Settings.of(.{ .radius = 6, .height = 20 }, 0.1);
    try testing.expect(giant.reach <= max_reach);
}

test "navmesh settings: the cosine series is the cosine" {
    var degrees: f32 = 0;
    while (degrees <= 90) : (degrees += 7.5) {
        try testing.expectApproxEqAbs(@cos(degrees * std.math.pi / 180.0), cosDegrees(degrees), 1e-6);
    }
}
