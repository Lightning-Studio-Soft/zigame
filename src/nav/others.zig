//! Everybody a walker may bump into, by where they stand: the other agents, and
//! the bodies nobody steers, such as the player's.
const std = @import("std");
const avoid = @import("avoid.zig");
const settings_mod = @import("settings.zig");

const Allocator = std.mem.Allocator;
const Pair = avoid.Pair;

/// "Not a walker": a body that gives way to nobody.
pub const no_walker: u32 = std.math.maxInt(u32);

pub const Mark = struct {
    place: [3]f32,
    velocity: Pair,
    radius: f32,
    height: f32,
    /// Its place among the walkers, or `no_walker`.
    walker: u32,
    entity: u32,
};

pub const Near = struct { mark: *const Mark, distance: f32 };

pub const Others = struct {
    /// In the order of the cells they stand in, rows along x.
    marks: std.ArrayList(Mark) = .empty,
    /// Side of a cell in metres.
    cell: f32 = 4,

    pub fn deinit(self: *Others, allocator: Allocator) void {
        self.marks.deinit(allocator);
        self.* = undefined;
    }

    fn keyOf(self: *const Others, place: [3]f32) [2]i32 {
        return .{ settings_mod.floorCell(place[2], self.cell), settings_mod.floorCell(place[0], self.cell) };
    }

    fn before(self: *const Others, left: Mark, right: Mark) bool {
        const one = self.keyOf(left.place);
        const other = self.keyOf(right.place);
        if (one[0] != other[0]) return one[0] < other[0];
        if (one[1] != other[1]) return one[1] < other[1];
        return left.entity < right.entity;
    }

    /// Call once all of this tick's marks are in.
    pub fn sort(self: *Others) void {
        std.sort.pdq(Mark, self.marks.items, @as(*const Others, self), before);
    }

    /// The first mark at or after a cell.
    fn firstAt(self: *const Others, key: [2]i32) usize {
        var low: usize = 0;
        var high = self.marks.items.len;
        while (low < high) {
            const between = (low + high) / 2;
            const own = self.keyOf(self.marks.items[between].place);
            if (own[0] < key[0] or (own[0] == key[0] and own[1] < key[1])) low = between + 1 else high = between;
        }
        return low;
    }

    /// The nearest others within `range` metres on the same floor, nearest
    /// first, as many as `out` holds. The order is the same on every machine.
    pub fn near(self: *const Others, place: [3]f32, height: f32, range: f32, me: u32, out: []Near) []Near {
        var count: usize = 0;
        const low = self.keyOf(.{ place[0] - range, place[1], place[2] - range });
        const high = self.keyOf(.{ place[0] + range, place[1], place[2] + range });
        var row = low[0];
        while (row <= high[0]) : (row += 1) {
            for (self.marks.items[self.firstAt(.{ row, low[1] })..]) |*mark| {
                const key = self.keyOf(mark.place);
                if (key[0] != row or key[1] > high[1]) break;
                if (mark.entity == me) continue;
                const x = mark.place[0] - place[0];
                const z = mark.place[2] - place[2];
                const distance = x * x + z * z;
                if (distance > range * range) continue;
                // Someone a floor up or down is not in the way.
                const rise = mark.place[1] - place[1];
                if (rise > height or -rise > mark.height) continue;
                var at = count;
                if (count == out.len) {
                    if (!closer(distance, mark, &out[count - 1])) continue;
                    at = count - 1;
                } else count += 1;
                while (at > 0 and closer(distance, mark, &out[at - 1])) : (at -= 1) out[at] = out[at - 1];
                out[at] = .{ .mark = mark, .distance = distance };
            }
        }
        return out[0..count];
    }

    fn closer(distance: f32, mark: *const Mark, than: *const Near) bool {
        if (distance != than.distance) return distance < than.distance;
        return mark.entity < than.mark.entity;
    }
};

const testing = std.testing;

test "navmesh others: the nearest are found whatever cell they stand in, and nobody a floor up" {
    var random = std.Random.DefaultPrng.init(5);
    const rand = random.random();
    var others: Others = .{ .cell = 3 };
    defer others.deinit(testing.allocator);
    for (0..300) |number| try others.marks.append(testing.allocator, .{
        .place = .{ rand.float(f32) * 40 - 20, if (number % 3 == 0) 3 else 0, rand.float(f32) * 40 - 20 },
        .velocity = .{ 0, 0 },
        .radius = 0.4,
        .height = 1.8,
        .walker = @intCast(number),
        .entity = @intCast(number),
    });
    others.sort();
    for (0..50) |_| {
        const place = [3]f32{ rand.float(f32) * 40 - 20, 0, rand.float(f32) * 40 - 20 };
        const range = 1 + rand.float(f32) * 8;
        var buffer: [6]Near = undefined;
        const found = others.near(place, 1.8, range, no_walker, &buffer);
        // The same by looking at everybody.
        var within: usize = 0;
        var closer_than_last: usize = 0;
        for (others.marks.items) |*mark| {
            const x = mark.place[0] - place[0];
            const z = mark.place[2] - place[2];
            if (mark.place[1] > 1 or x * x + z * z > range * range) continue;
            within += 1;
            if (found.len > 0 and x * x + z * z < found[found.len - 1].distance) closer_than_last += 1;
        }
        try testing.expectEqual(@min(within, buffer.len), found.len);
        if (found.len > 0) try testing.expectEqual(found.len - 1, closer_than_last);
        for (found[0..found.len -| 1], 1..) |*one, next| try testing.expect(one.distance <= found[next].distance);
    }
}
