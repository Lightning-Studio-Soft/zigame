//! ZPLC v1. A sparse grid of local transforms shared by drawing and collision.
//! Cells are contiguous in x, then z, with file order as a stable tie-break.
const std = @import("std");
const span = @import("../util/span.zig");
const Transform = @import("../math/transform.zig").Transform;
const scatter = @import("../terrain/scatter.zig");
const Allocator = std.mem.Allocator;

const header = 12;
const stride = 40;
const most = 1 << 20;
pub const max_bytes = header + most * stride;
pub const side = 64;

pub const Cell = struct {
    x: i32,
    z: i32,
    first: u32,
    count: u32,
    low: f32,
    high: f32,
    scale: f32,
};

pub const Grid = struct {
    /// Set by AssetCache on install, including a background replacement.
    version: u64 = 0,
    cells: []Cell,
    places: []scatter.Placed,
    max_scale: f32,

    pub fn deinit(self: *Grid, allocator: Allocator) void {
        allocator.free(self.places);
        allocator.free(self.cells);
        self.* = undefined;
    }

    fn lower(self: *const Grid, x: f32) usize {
        var start: usize = 0;
        var end = self.cells.len;
        while (start < end) {
            const mid = start + (end - start) / 2;
            if (@as(f32, @floatFromInt(self.cells[mid].x)) < x) start = mid + 1 else end = mid;
        }
        return start;
    }

    /// Columns touching the closed interval [low, high], in local metres.
    pub fn columns(self: *const Grid, low: f32, high: f32) []const Cell {
        const first = self.lower(@floor(low / side));
        return self.cells[first..@max(first, self.lower(@floor(high / side) + 1))];
    }

    pub fn inCell(self: *const Grid, cell: Cell) []const scatter.Placed {
        return self.places[cell.first..][0..cell.count];
    }
};

const Key = struct {
    x: i32,
    z: i32,
    index: u32,

    fn less(_: void, left: Key, right: Key) bool {
        if (left.x != right.x) return left.x < right.x;
        if (left.z != right.z) return left.z < right.z;
        return left.index < right.index;
    }
};

fn number(bytes: []const u8) f32 {
    return @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
}

fn records(bytes: []const u8) !usize {
    if (!span.fits(usize, 0, header, bytes.len)) return error.ShortHeader;
    if (!std.mem.eql(u8, bytes[0..4], "ZPLC")) return error.BadMagic;
    if (std.mem.readInt(u32, bytes[4..8], .little) != 1) return error.BadVersion;
    const count = std.mem.readInt(u32, bytes[8..12], .little);
    if (count > most) return error.TooManyPlaces;
    if (!span.fits(usize, header, count * stride, bytes.len) or bytes.len - header != count * stride) return error.BadLength;
    return count;
}

fn read(bytes: []const u8) !Transform {
    var values: [10]f32 = undefined;
    for (&values, 0..) |*value, index| {
        value.* = number(bytes[index * 4 ..]);
        if (!std.math.isFinite(value.*) or @abs(value.*) > 1.0e8) return error.BadTransform;
    }
    var transform = Transform{
        .position = .{ values[0], values[1], values[2], 0 },
        .rotation = values[3..7].*,
        .scale = .{ values[7], values[8], values[9], 0 },
    };
    const length = @sqrt(@reduce(.Add, transform.rotation * transform.rotation));
    if (!(length > 1e-6)) return error.BadRotation;
    transform.rotation /= @splat(length);
    return transform;
}

/// Check all fields without allocating the grid.
pub fn validate(bytes: []const u8) !void {
    const count = try records(bytes);
    for (0..count) |index| _ = try read(bytes[header + index * stride ..]);
}

/// Parse a bounded file on the loading thread. The caller owns both slices.
pub fn parse(allocator: Allocator, bytes: []const u8) !Grid {
    const count = try records(bytes);
    const keys = try allocator.alloc(Key, count);
    defer allocator.free(keys);
    for (keys, 0..) |*key, index| {
        const transform = try read(bytes[header + index * stride ..]);
        key.* = .{
            .x = @intFromFloat(@floor(transform.position[0] / side)),
            .z = @intFromFloat(@floor(transform.position[2] / side)),
            .index = @intCast(index),
        };
    }
    std.mem.sortUnstable(Key, keys, {}, Key.less);
    const places = try allocator.alloc(scatter.Placed, count);
    errdefer allocator.free(places);
    var cells: std.ArrayList(Cell) = .empty;
    errdefer cells.deinit(allocator);
    var largest: f32 = 0;
    for (keys, places, 0..) |key, *place, index| {
        const offset = header + key.index * stride;
        const transform = try read(bytes[offset..]);
        const matrix = transform.toMat4();
        const hash = std.hash.Wyhash.hash(key.index, bytes[offset..][0..stride]);
        place.* = .{
            .axis_x = .{ matrix[0][0], matrix[0][1], matrix[0][2] },
            .axis_y = .{ matrix[1][0], matrix[1][1], matrix[1][2] },
            .axis_z = .{ matrix[2][0], matrix[2][1], matrix[2][2] },
            .position = .{ matrix[3][0], matrix[3][1], matrix[3][2] },
            .rank = @as(f32, @floatFromInt(hash >> 40)) / 16777216.0,
        };
        const height = place.position[1];
        const scale = @reduce(.Max, @abs(transform.scale));
        largest = @max(largest, scale);
        if (index == 0 or key.x != keys[index - 1].x or key.z != keys[index - 1].z) {
            try cells.append(allocator, .{ .x = key.x, .z = key.z, .first = @intCast(index), .count = 0, .low = height, .high = height, .scale = scale });
        }
        const cell = &cells.items[cells.items.len - 1];
        cell.count += 1;
        cell.low = @min(cell.low, height);
        cell.high = @max(cell.high, height);
        cell.scale = @max(cell.scale, scale);
    }
    return .{ .places = places, .cells = try cells.toOwnedSlice(allocator), .max_scale = largest };
}

test {
    _ = @import("places_tests.zig");
}
