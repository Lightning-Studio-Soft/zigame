//! ZPLC v1. A sparse grid of local transforms shared by drawing and collision.
//! Cells are contiguous in x, then z, with file order as a stable tie-break.
const std = @import("std");
const span = @import("../util/span.zig");
const Transform = @import("../math/transform.zig").Transform;
const scatter = @import("../terrain/scatter.zig");
const Allocator = std.mem.Allocator;

const header = 12;
const stride = 40;
/// Rows one file holds.
pub const most = 1 << 20;
pub const max_bytes = header + most * stride;
pub const side = 64;
/// Metres from the middle of the file, along any axis, to the last copy that can
/// be solid: a body farther off is no longer where it is drawn.
pub const furthest = 1_000_000.0;
pub const furthest_text = "1,000 km";

/// Whether a place is farther off than that.
pub fn isFar(position: [3]f32) bool {
    return @max(@abs(position[0]), @abs(position[1]), @abs(position[2])) > furthest;
}

pub const Cell = struct {
    x: i32,
    z: i32,
    first: u32,
    count: u32,
    low: f32,
    high: f32,
    scale: f32,
    /// How many of them are too far off to be solid.
    far: u32 = 0,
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

    /// The square whose numbers these are, or null where the file has nothing.
    pub fn at(self: *const Grid, x: i32, z: i32) ?Cell {
        const cells = self.cells[self.lower(@floatFromInt(x))..];
        const found = std.sort.binarySearch(Cell, cells, [2]i32{ x, z }, struct {
            fn order(wanted: [2]i32, cell: Cell) std.math.Order {
                return if (wanted[0] != cell.x) std.math.order(wanted[0], cell.x) else std.math.order(wanted[1], cell.z);
            }
        }.order) orelse return null;
        return cells[found];
    }

    /// From the lowest to the highest of a square's places that can be solid, or
    /// null where none can.
    pub fn heightsOf(self: *const Grid, cell: Cell) ?[2]f32 {
        if (cell.far == 0) return .{ cell.low, cell.high };
        if (cell.far == cell.count) return null;
        var heights = [2]f32{ std.math.inf(f32), -std.math.inf(f32) };
        for (self.inCell(cell)) |*place| {
            if (isFar(place.position)) continue;
            heights = .{ @min(heights[0], place.position[1]), @max(heights[1], place.position[1]) };
        }
        return heights;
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

/// The file of `transforms`, in their order; the caller's.
pub fn encode(allocator: Allocator, transforms: []const Transform) error{ OutOfMemory, TooManyPlaces }![]u8 {
    if (transforms.len > most) return error.TooManyPlaces;
    const bytes = try allocator.alloc(u8, header + transforms.len * stride);
    @memcpy(bytes[0..4], "ZPLC");
    std.mem.writeInt(u32, bytes[4..8], 1, .little);
    std.mem.writeInt(u32, bytes[8..12], @intCast(transforms.len), .little);
    for (transforms, 0..) |*transform, index| {
        const position: [4]f32 = transform.position;
        const scale: [4]f32 = transform.scale;
        const values = position[0..3].* ++ @as([4]f32, transform.rotation) ++ scale[0..3].*;
        for (values, 0..) |value, field| std.mem.writeInt(u32, bytes[header + index * stride + field * 4 ..][0..4], @bitCast(value), .little);
    }
    return bytes;
}

/// The rows of a file in its order, onto the end of `out`.
pub fn readAll(allocator: Allocator, bytes: []const u8, out: *std.ArrayList(Transform)) !void {
    const count = try records(bytes);
    try out.ensureUnusedCapacity(allocator, count);
    for (0..count) |index| out.appendAssumeCapacity(try read(bytes[header + index * stride ..]));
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
        cell.far += @intFromBool(isFar(place.position));
        cell.low = @min(cell.low, height);
        cell.high = @max(cell.high, height);
        cell.scale = @max(cell.scale, scale);
    }
    return .{ .places = places, .cells = try cells.toOwnedSlice(allocator), .max_scale = largest };
}

test {
    _ = @import("places_tests.zig");
}
