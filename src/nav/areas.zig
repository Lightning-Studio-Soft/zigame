//! Kinds of ground: what a `NavArea` calls it and what a metre of it costs
//! (docs/NAVIGATION.md → "Areas").
//!
//! A polygon holds a number; this table says what the number means. Two areas
//! of one name and another price are two numbers, so both keep their own.
const std = @import("std");
const search = @import("search.zig");
const nav_agent = @import("../components/nav_agent.zig");
const nav_area = @import("../components/nav_area.zig");

pub const max_areas = search.max_areas;
/// Ground nobody walks on.
pub const closed: u8 = 0;
/// Ground no area says anything about.
pub const plain: u8 = 1;

const max_name = nav_area.max_name_len;

pub const Areas = struct {
    entries: [max_areas]Entry = @splat(.{}),
    /// Entries in use, `closed` and `plain` among them.
    count: u8 = 2,
    /// How many things in the level are of each kind. The number of a kind that
    /// nothing is of any more can be given again: a price that changes again and
    /// again leaves many behind.
    users: [max_areas]u32 = @splat(0),
    /// Goes up whenever a number stands for something else.
    revision: u32 = 0,

    pub const Entry = struct {
        name: [max_name]u8 = @splat(0),
        name_len: u8 = 0,
        cost: f32 = 1,

        pub fn getName(self: *const Entry) []const u8 {
            return self.name[0..self.name_len];
        }
    };

    /// The number of a kind of ground, given one the first time it is seen. When
    /// all are given out the last one stands for the rest.
    pub fn of(self: *Areas, name: []const u8, cost: f32) u8 {
        if (self.known(name, cost)) |number| return number;
        const number = if (self.count < max_areas) self.count else self.unused() orelse return max_areas - 1;
        self.count = @max(self.count, number + 1);
        self.revision += 1;
        const short = name[0..@min(name.len, max_name)];
        const entry = &self.entries[number];
        entry.* = .{ .name_len = @intCast(short.len), .cost = priceOf(cost) };
        @memcpy(entry.name[0..short.len], short);
        return number;
    }

    /// The number of a kind that has one.
    fn known(self: *const Areas, name: []const u8, cost: f32) ?u8 {
        const price = priceOf(cost);
        for (self.entries[2..self.count], 2..) |*entry, number| {
            if (entry.cost == price and std.mem.eql(u8, entry.getName(), name[0..@min(name.len, max_name)])) return @intCast(number);
        }
        return null;
    }

    fn unused(self: *const Areas) ?u8 {
        for (self.users[2..], 2..) |users, number| if (users == 0) return @intCast(number);
        return null;
    }

    /// One thing more is of a kind.
    pub fn hold(self: *Areas, number: u8) void {
        if (number > plain) self.users[number] += 1;
    }

    /// One thing less is.
    pub fn release(self: *Areas, number: u8) void {
        if (number > plain) self.users[number] -= 1;
    }

    fn priceOf(cost: f32) f32 {
        return if (cost > 0 and std.math.isFinite(cost)) cost else 1;
    }

    /// What the number is called: "" for plain ground.
    pub fn nameOf(self: *const Areas, number: u8) []const u8 {
        return if (number < self.count) self.entries[number].getName() else "";
    }

    /// What each kind costs somebody whose own prices are `costs` (`mud=5, water=0`).
    pub fn prices(self: *const Areas, costs: []const u8) [max_areas]f32 {
        var result: [max_areas]f32 = @splat(1);
        for (self.entries[0..self.count], result[0..self.count]) |*entry, *price| price.* = entry.cost;
        var own = nav_agent.Costs.of(costs);
        while (own.next()) |cost| {
            for (self.entries[2..self.count], result[2..self.count]) |*entry, *price| {
                if (std.mem.eql(u8, entry.getName(), cost.kind)) price.* = cost.price;
            }
        }
        return result;
    }
};

const testing = std.testing;

test "navmesh areas: an agent's own price goes before the area's, for every area of that name" {
    var areas: Areas = .{};
    const mud = areas.of("mud", 4);
    const deep_mud = areas.of("mud", 9);
    const road = areas.of("road", 0.5);
    try testing.expectEqual(mud, areas.of("mud", 4));
    try testing.expect(mud != deep_mud and road != mud and mud > plain);
    const usual = areas.prices("");
    try testing.expectEqual(@as(f32, 4), usual[mud]);
    try testing.expectEqual(@as(f32, 9), usual[deep_mud]);
    try testing.expectEqual(@as(f32, 0.5), usual[road]);
    const pig = areas.prices("mud=0.2, road=0");
    try testing.expectEqual(@as(f32, 0.2), pig[mud]);
    try testing.expectEqual(@as(f32, 0.2), pig[deep_mud]);
    try testing.expectEqual(@as(f32, 0), pig[road]);
    try testing.expectEqual(@as(f32, 1), pig[plain]);
}

test "navmesh areas: more kinds than there are numbers share the last one" {
    var areas: Areas = .{};
    var name: [8]u8 = undefined;
    for (0..200) |number| {
        const word = try std.fmt.bufPrint(&name, "k{d}", .{number});
        const given = areas.of(word, 2);
        try testing.expect(given >= 2 and given < max_areas);
        areas.hold(given);
    }
    try testing.expectEqual(@as(u8, max_areas), areas.count);
    try testing.expectEqual(max_areas - 1, areas.of("new", 5));
    // One that is no more makes room for one, and one that comes back is itself.
    const back = areas.of("k20", 2);
    areas.release(back);
    try testing.expectEqual(back, areas.of("k20", 2));
    areas.hold(back);
    areas.release(9);
    try testing.expectEqual(9, areas.of("new", 5));
    areas.hold(9);
    try testing.expectEqualStrings("new", areas.nameOf(9));
    try testing.expectEqual(max_areas - 1, areas.of("newer", 5));
}
