//! What of the ground hangs together (docs/NAVIGATION.md → "Seeing it"): the
//! pieces somebody can walk about on without a jump, a ladder or a door, and
//! where two of them come nearest to each other.
//!
//! A level that looks whole and is not is the usual reason why somebody does
//! not go where they are sent, and this says where it is broken.
const std = @import("std");
const mesh_mod = @import("mesh.zig");
const tile_mod = @import("tile.zig");
const search = @import("search.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;
const Ref = mesh_mod.Ref;

/// Ground that hangs together on foot.
pub const Island = struct {
    /// Its number, counted from the biggest.
    number: u32 = 0,
    square_metres: f32 = 0,
    polygons: u32 = 0,
    /// The middle of its biggest polygon.
    place: [3]f32 = .{ 0, 0, 0 },
    low: [3]f32 = @splat(std.math.inf(f32)),
    high: [3]f32 = @splat(-std.math.inf(f32)),
    /// Ways off it by a link: jumps, drops, ladders, doors.
    links: u32 = 0,
    biggest: f32 = 0,
    first: u32 = 0,

    fn before(_: void, left: Island, right: Island) bool {
        if (left.square_metres != right.square_metres) return left.square_metres > right.square_metres;
        return left.first < right.first;
    }
};

/// The islands of a part of a mesh, and which one each of its polygons is on.
pub const Islands = struct {
    /// The biggest first.
    list: []Island = &.{},
    /// One number for each polygon: its tile's first, and its own place in it.
    firsts: []u32 = &.{},
    /// By that number: the island's own number, or 0 outside the part.
    numbers: []u32 = &.{},

    pub fn deinit(self: *Islands, allocator: Allocator) void {
        allocator.free(self.list);
        allocator.free(self.firsts);
        allocator.free(self.numbers);
        self.* = undefined;
    }

    /// The number of the island a polygon is on, or 0.
    pub fn of(self: *const Islands, ref: Ref) u32 {
        if (ref.isNone() or ref.slot >= self.firsts.len) return 0;
        const number = self.firsts[ref.slot] + ref.item;
        return if (number < self.numbers.len) self.numbers[number] else 0;
    }
};

/// Tiles from the first to the last corner: x, z, x, z.
pub const Part = [4]i32;

/// The islands in a part of a mesh, or in all of it.
pub fn find(allocator: Allocator, mesh: *const Mesh, part: ?Part) Allocator.Error!Islands {
    var found: Islands = .{};
    errdefer found.deinit(allocator);
    found.firsts = try allocator.alloc(u32, mesh.slots.items.len);
    var count: u32 = 0;
    for (mesh.slots.items, found.firsts) |*slot, *first| {
        first.* = count;
        if (slot.used) count += @intCast(slot.tile.polygons.len);
    }
    const numbers = try allocator.alloc(u32, count);
    found.numbers = numbers;
    @memset(numbers, 0);
    var queue: std.ArrayList(Ref) = .empty;
    defer queue.deinit(allocator);
    var list: std.ArrayList(Island) = .empty;
    defer list.deinit(allocator);
    for (mesh.slots.items, 0..) |*slot, index| {
        if (!slot.used or !isIn(part, slot.tile.x, slot.tile.z)) continue;
        for (0..slot.tile.polygons.len) |item| {
            const first: u32 = found.firsts[index] + @as(u32, @intCast(item));
            if (numbers[first] != 0) continue;
            var island: Island = .{ .first = first, .number = @intCast(list.items.len + 1) };
            numbers[first] = island.number;
            queue.clearRetainingCapacity();
            try queue.append(allocator, .{ .item = @intCast(item), .slot = @intCast(index), .salt = slot.salt });
            while (queue.pop()) |ref| {
                take(mesh, &island, ref);
                var ways = mesh.ways(ref) orelse continue;
                while (ways.next()) |way| {
                    if (!way.link.isNone()) {
                        island.links += 1;
                        continue;
                    }
                    if (way.to.isNone()) continue;
                    const other = found.firsts[way.to.slot] + way.to.item;
                    const beside = &mesh.slots.items[way.to.slot].tile;
                    if (numbers[other] != 0 or !isIn(part, beside.x, beside.z)) continue;
                    numbers[other] = island.number;
                    try queue.append(allocator, way.to);
                }
            }
            try list.append(allocator, island);
        }
    }
    std.mem.sort(Island, list.items, {}, Island.before);
    // From the order they were met in to that of their size.
    const order = try allocator.alloc(u32, list.items.len + 1);
    defer allocator.free(order);
    order[0] = 0;
    for (list.items, 1..) |*island, number| {
        order[island.number] = @intCast(number);
        island.number = @intCast(number);
    }
    for (numbers) |*number| number.* = order[number.*];
    found.list = try list.toOwnedSlice(allocator);
    return found;
}

fn isIn(part: ?Part, x: i32, z: i32) bool {
    const range = part orelse return true;
    return x >= range[0] and z >= range[1] and x <= range[2] and z <= range[3];
}

fn take(mesh: *const Mesh, island: *Island, ref: Ref) void {
    var buffer: [tile_mod.max_corners][3]f32 = undefined;
    const corners = mesh.cornersOf(ref, &buffer);
    if (corners.len == 0) return;
    const area = mesh.squareMetresOf(ref);
    island.square_metres += area;
    island.polygons += 1;
    var middle: [3]f32 = .{ 0, 0, 0 };
    for (corners) |corner| for (&middle, &island.low, &island.high, corner) |*lane, *low, *high, value| {
        lane.* += value / @as(f32, @floatFromInt(corners.len));
        low.* = @min(low.*, value);
        high.* = @max(high.*, value);
    };
    if (area > island.biggest) {
        island.biggest = area;
        island.place = mesh.closestIn(ref, middle) orelse middle;
    }
}

/// Where two pieces of ground come nearest to each other.
pub const Gap = struct {
    from: [3]f32,
    to: [3]f32,

    /// Metres across, seen from above.
    pub fn across(self: *const Gap) f32 {
        return search.flatDistance(self.from, self.to);
    }

    /// Metres up from the first to the second; less than 0 is down.
    pub fn up(self: *const Gap) f32 {
        return self.to[1] - self.from[1];
    }

    /// How hard it is to get over: up is worse than across, and down is easier.
    fn size(self: *const Gap) f32 {
        const rise = self.up();
        return self.across() + if (rise > 0) rise * 1.5 else -rise * 0.75;
    }
};

/// The smallest gap between two lists of polygons, or null when one is empty.
/// Of two as small it is the one that comes first in `there`, and then in `here`.
pub fn gapBetween(allocator: Allocator, mesh: *const Mesh, here: []const search.Reached, there: []const search.Reached) Allocator.Error!?Gap {
    // One beside the other along x: only those about as far along can be near.
    const row = try allocator.alloc(Boxed, here.len);
    defer allocator.free(row);
    var count: usize = 0;
    var widest: f32 = 0;
    for (here, 0..) |*one, number| {
        var buffer: [tile_mod.max_corners][3]f32 = undefined;
        const corners = mesh.cornersOf(one.ref, &buffer);
        if (corners.len == 0) continue;
        row[count] = .{ .box = boxOf(corners), .number = @intCast(number) };
        widest = @max(widest, row[count].box[2] - row[count].box[0]);
        count += 1;
    }
    std.mem.sort(Boxed, row[0..count], {}, Boxed.before);

    var least: Least = .{};
    for (there, 0..) |*other, number| {
        var other_buffer: [tile_mod.max_corners][3]f32 = undefined;
        const other_corners = mesh.cornersOf(other.ref, &other_buffer);
        if (other_corners.len == 0) continue;
        const other_box = boxOf(other_corners);
        for (row[firstFrom(row[0..count], other_box[0] - least.size - widest)..count]) |*one| {
            if (one.box[0] > other_box[2] + least.size) break;
            // No corner of the two can be nearer than the boxes are.
            const apart = @max(other_box[0] - one.box[2], one.box[0] - other_box[2], other_box[1] - one.box[3], one.box[1] - other_box[3], 0);
            if (apart > least.size) continue;
            const ref = here[one.number].ref;
            var buffer: [tile_mod.max_corners][3]f32 = undefined;
            const of = [2]u32{ @intCast(number), one.number };
            for (mesh.cornersOf(ref, &buffer)) |corner| least.offer(mesh, of, other.ref, corner, false);
            for (other_corners) |corner| least.offer(mesh, of, ref, corner, true);
        }
    }
    return least.gap;
}

const Boxed = struct {
    box: [4]f32,
    /// Which of the list it is.
    number: u32,

    fn before(_: void, left: Boxed, right: Boxed) bool {
        return if (left.box[0] != right.box[0]) left.box[0] < right.box[0] else left.number < right.number;
    }
};

/// The first of a row whose box begins at `x` or farther along.
fn firstFrom(row: []const Boxed, x: f32) usize {
    var low: usize = 0;
    var high = row.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (row[middle].box[0] < x) low = middle + 1 else high = middle;
    }
    return low;
}

/// The smallest gap so far, and which two polygons it is between.
const Least = struct {
    gap: ?Gap = null,
    size: f32 = std.math.inf(f32),
    of: [2]u32 = .{ 0, 0 },

    fn offer(self: *Least, mesh: *const Mesh, of: [2]u32, ref: Ref, corner: [3]f32, backwards: bool) void {
        const near = mesh.closestIn(ref, corner) orelse return;
        const gap: Gap = if (backwards) .{ .from = near, .to = corner } else .{ .from = corner, .to = near };
        const size = gap.size();
        const is_first = size == self.size and of[0] == self.of[0] and of[1] < self.of[1];
        if (!(size < self.size) and !is_first) return;
        self.* = .{ .gap = gap, .size = size, .of = of };
    }
};

/// The corners of the box round some points: low x and z, high x and z.
fn boxOf(corners: []const [3]f32) [4]f32 {
    var box = [4]f32{ corners[0][0], corners[0][2], corners[0][0], corners[0][2] };
    for (corners[1..]) |corner| box = .{ @min(box[0], corner[0]), @min(box[1], corner[2]), @max(box[2], corner[0]), @max(box[3], corner[2]) };
    return box;
}

test {
    _ = @import("islands_tests.zig");
}
