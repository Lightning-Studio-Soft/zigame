//! The ground of a height map, cut a tile at a time: a map of eight thousand
//! samples a side is never copied (docs/NAVIGATION.md → "What counts as
//! ground"). The two triangles of a quad are those physics and the renderer
//! stand on.
const std = @import("std");
const height_map_mod = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const growth_ground = @import("growth_ground.zig");
const shapes_mod = @import("shapes.zig");
const voxels = @import("voxels.zig");

const Allocator = std.mem.Allocator;
const HeightMap = height_map_mod.HeightMap;
const Shape = shapes_mod.Shape;
const Placement = shapes_mod.Placement;
const Bounds = shapes_mod.Bounds;
pub const Growth = growth_ground.Growth;
pub const Opening = opening_mod.Opening;
pub const most_openings = opening_mod.most_openings;

pub const HeightGround = struct {
    map: *const HeightMap,
    scale: height_map_mod.Scale,
    placement: Placement,
    bounds: Bounds,
    /// The squares of the map that a volume set into it is the ground of.
    openings: [most_openings]Opening = undefined,
    opening_count: usize = 0,
    /// What grows solid on it, and how far of that goes past the place it stands on.
    growth: ?Growth = null,
    overhang: f32 = 0,

    /// Have what grows on the map stand on it.
    pub fn grow(self: *HeightGround, grown: Growth) void {
        self.growth = grown;
        const over = grown.overhang(&self.placement);
        self.overhang = over.aside;
        for (&self.bounds.min, &self.bounds.max, [3]f32{ over.aside, over.up, over.aside }) |*low, *high, past| {
            low.* -= past;
            high.* += past;
        }
    }

    /// Leave those squares of the map open.
    pub fn open(self: *HeightGround, openings: []const Opening) void {
        self.opening_count = @min(openings.len, most_openings);
        @memcpy(self.openings[0..self.opening_count], openings[0..self.opening_count]);
    }

    fn isOpen(self: *const HeightGround, column: u32, row: u32) bool {
        for (self.openings[0..self.opening_count]) |opening| if (opening.meets(column, row, 1)) return true;
        return false;
    }

    pub fn init(map: *const HeightMap, scale: height_map_mod.Scale, placement: Placement) HeightGround {
        var range: height_map_mod.Range = .{};
        const top = map.levels - 1;
        const across = map.tilesAcross(top);
        for (0..across) |row| for (0..across) |column| {
            range = range.with(map.range(top, @intCast(column), @intCast(row)));
        };
        const half = scale.size * 0.5;
        const own: Bounds = .{
            .min = .{ -half, @as(f32, @floatFromInt(range.low)) * scale.unit(), -half },
            .max = .{ half, @as(f32, @floatFromInt(range.high)) * scale.unit(), half },
        };
        return .{ .map = map, .scale = scale, .placement = placement, .bounds = placement.boundsOf(&own) };
    }

    /// The shape that cuts this ground. It holds a pointer to `self`.
    pub fn shape(self: *const HeightGround) Shape {
        return .{ .bounds = self.bounds, .form = .{ .maker = .{ .context = self, .emit = emit } } };
    }

    fn emit(context: *const anyopaque, scratch: Allocator, rasterizer: *voxels.Rasterizer, area: u8) Allocator.Error!void {
        const self: *const HeightGround = @ptrCast(@alignCast(context));
        try self.emitLand(scratch, rasterizer, area);
        if (self.growth) |*grown| try grown.emit(scratch, rasterizer, &self.placement, &self.bounds, area);
    }

    fn emitLand(self: *const HeightGround, scratch: Allocator, rasterizer: *voxels.Rasterizer, area: u8) Allocator.Error!void {
        const limits = rasterizer.grid.bounds();
        const inside: Bounds = .{
            .min = .{ limits[0], self.bounds.min[1] - 1, limits[1] },
            .max = .{ limits[2], self.bounds.max[1] + 1, limits[3] },
        };
        const own = self.placement.ownBounds(&inside) orelse return;
        const step = self.scale.step(self.map);
        const half = self.scale.size * 0.5;
        const quads: f32 = @floatFromInt(self.map.quads());
        const first_column = rangeStart((own.min[0] + half) / step, quads) orelse return;
        const first_row = rangeStart((own.min[2] + half) / step, quads) orelse return;
        const last_column = rangeEnd((own.max[0] + half) / step, quads) orelse return;
        const last_row = rangeEnd((own.max[2] + half) / step, quads) orelse return;
        const mirrored = self.placement.mirrors();

        const wide = last_column - first_column + 1;
        var near_row = try scratch.alloc([3]f32, wide + 1);
        var far_row = try scratch.alloc([3]f32, wide + 1);
        defer scratch.free(near_row);
        defer scratch.free(far_row);
        self.line(near_row, first_column, first_row, step, half);
        var row = first_row;
        while (row <= last_row) : (row += 1) {
            self.line(far_row, first_column, row + 1, step, half);
            for (0..wide) |index| {
                if (self.opening_count > 0 and self.isOpen(first_column + @as(u32, @intCast(index)), row)) continue;
                // The diagonal runs from a quad's low corner to its high one.
                const low = near_row[index];
                const high = far_row[index + 1];
                const beside = near_row[index + 1];
                const beyond = far_row[index];
                if (mirrored) {
                    try rasterizer.triangle(.{ low, high, beyond }, area);
                    try rasterizer.triangle(.{ low, beside, high }, area);
                } else {
                    try rasterizer.triangle(.{ low, beyond, high }, area);
                    try rasterizer.triangle(.{ low, high, beside }, area);
                }
            }
            std.mem.swap([][3]f32, &near_row, &far_row);
        }
    }

    /// The points of one row of samples, set down in the level.
    fn line(self: *const HeightGround, out: [][3]f32, first_column: u32, row: u32, step: f32, half: f32) void {
        const unit = self.scale.unit();
        const z = @as(f32, @floatFromInt(row)) * step - half;
        for (out, 0..) |*point, index| {
            const column = first_column + @as(u32, @intCast(index));
            const x = @as(f32, @floatFromInt(column)) * step - half;
            point.* = self.placement.apply(.{ x, @as(f32, @floatFromInt(self.map.at(column, row))) * unit, z });
        }
    }
};

/// The first quad at or after a place counted in quads, or null when all lie before it.
fn rangeStart(at: f32, quads: f32) ?u32 {
    if (!(at < quads)) return null;
    return @intFromFloat(@max(0, @floor(at)));
}

fn rangeEnd(at: f32, quads: f32) ?u32 {
    if (!(at >= 0)) return null;
    return @intFromFloat(@min(quads - 1, @floor(at)));
}

test {
    _ = @import("height_ground_tests.zig");
}
