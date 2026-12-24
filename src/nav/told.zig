//! **What an agent has told, for a saved game** (docs/NAVIGATION.md → "Agents"):
//! that it arrived, that it is stuck, and how far it is with its patrol. Its way
//! is looked for anew after a load, but a reward for arriving is not paid again,
//! nor does the film begin again that its arriving started.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const walker_mod = @import("walker.zig");
const search = @import("search.zig");
const Errand = @import("errand.zig").Errand;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Walker = walker_mod.Walker;

/// More than any level is wide, in metres, and than anybody waits, in seconds.
const most: f32 = 1e6;

pub const Told = struct {
    entity: Entity,
    /// It said that it arrived where it is sent, and how far from there that was.
    arrived: bool = false,
    away: f32 = 0,
    stuck: bool = false,
    /// Seconds left to stand at the point of its patrol it came to.
    waiting: f32 = 0,
    /// A patrol to and fro is on its way back.
    reverse: bool = false,
    /// A patrol that is walked once is over.
    finished: bool = false,
    /// Of one the save itself does not hold.
    stood: ?Stood = null,

    /// Null for one that has told nothing a new one would not find out by itself.
    pub fn of(walker: *const Walker) ?Told {
        const trip = &walker.trip;
        if (!walker.told_arrived and !walker.told_stuck and !(trip.waiting > 0) and !trip.stop.reverse and !trip.stop.finished) return null;
        return .{
            .entity = walker.entity,
            .arrived = walker.told_arrived,
            .away = walker.arrived_away,
            .stuck = walker.told_stuck,
            .waiting = @max(trip.waiting, 0),
            .reverse = trip.stop.reverse,
            .finished = trip.stop.finished,
        };
    }

    /// One read from a file, whose numbers may be anything.
    pub fn read(entity: Entity, row: *const std.json.ObjectMap) Told {
        return .{
            .entity = entity,
            .arrived = isSet(row, "arrived"),
            .away = @max(number(row.get("away")), 0),
            .stuck = isSet(row, "stuck"),
            .waiting = @max(number(row.get("waiting")), 0),
            .reverse = isSet(row, "reverse"),
            .finished = isSet(row, "finished"),
            .stood = if (row.getPtr("stood")) |stood| switch (stood.*) {
                .object => |*own| .read(own),
                else => null,
            } else null,
        };
    }

    /// `stood` only for whom it is about.
    pub fn jsonStringify(self: *const Told, writer: anytype) !void {
        try writer.beginObject();
        inline for (@typeInfo(Told).@"struct".field_names) |name| {
            const value = @field(self, name);
            if (@typeInfo(@TypeOf(value)) != .optional or value != null) {
                try writer.objectField(name);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }

    fn isSet(row: *const std.json.ObjectMap, key: []const u8) bool {
        return switch (row.get(key) orelse return false) {
            .bool => |value| value,
            else => false,
        };
    }
};

/// Where an agent stood, and what for. One that a save does not hold stays where it is
/// in the game, or begins where the scene has it, whatever was saved: what it had told
/// then it has told only if it is still there for the same.
pub const Stood = struct {
    place: [3]f32,
    goal: [3]f32,
    /// Which point of its patrol the goal is; null for whom it follows.
    point: ?u8 = 0,

    /// Metres it may be off: no farther than it may be pushed and not arrive again.
    const near: f32 = 1;
    /// The same for a point, which nobody pushes.
    const same: f32 = 0.1;

    /// Null for one that stands nowhere or is sent nowhere.
    pub fn of(world: *const World, entity: Entity) ?Stood {
        const agent = world.getComponent(entity, components.NavAgent) orelse return null;
        const place = placeOf(world, entity) orelse return null;
        const errand: Errand = .of(world, entity, agent);
        if (errand.follows) |target| return .{ .place = place, .goal = placeOf(world, target) orelse return null, .point = null };
        if (errand.points.len == 0) return null;
        const point = if (agent.next_point < errand.points.len) agent.next_point else 0;
        const goal = errand.points[point].position;
        return .{ .place = place, .goal = .{ goal[0], goal[1], goal[2] }, .point = point };
    }

    pub fn isStill(self: *const Stood, now: *const Stood) bool {
        if (self.point != now.point) return false;
        const off = search.distance(self.goal, now.goal);
        return search.distance(self.place, now.place) < near and off < if (now.point == null) near else same;
    }

    fn placeOf(world: *const World, entity: Entity) ?[3]f32 {
        if (!world.hasComponent(entity, components.Transform)) return null;
        const position = hierarchy.worldTransform(world, entity).position;
        const place: [3]f32 = .{ position[0], position[1], position[2] };
        for (place) |lane| if (!(@abs(lane) < most)) return null;
        return place;
    }

    fn read(row: *const std.json.ObjectMap) Stood {
        const point: ?u8 = switch (row.get("point") orelse .null) {
            .integer => |whole| std.math.cast(u8, whole),
            else => null,
        };
        return .{ .place = readPlace(row, "place"), .goal = readPlace(row, "goal"), .point = point };
    }

    fn readPlace(row: *const std.json.ObjectMap, key: []const u8) [3]f32 {
        var place: [3]f32 = @splat(0);
        switch (row.get(key) orelse .null) {
            .array => |lanes| for (place[0..@min(lanes.items.len, 3)], 0..) |*lane, index| {
                lane.* = number(lanes.items[index]);
            },
            else => {},
        }
        return place;
    }
};

fn number(written: ?std.json.Value) f32 {
    const value: f64 = switch (written orelse return 0) {
        .integer => |whole| @floatFromInt(whole),
        .float => |own| own,
        else => return 0,
    };
    return if (value == value) @floatCast(std.math.clamp(value, -most, most)) else 0;
}

const testing = std.testing;

test "navmesh told: a file can say anything, and what is no use is nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = [_][]const u8{
        "{\"arrived\":true,\"away\":0.25,\"stuck\":false,\"waiting\":2,\"reverse\":true,\"finished\":false}",
        "{\"arrived\":1,\"away\":-3,\"stuck\":\"yes\",\"waiting\":1e300,\"reverse\":null,\"stood\":[1,2]}",
        "{}",
        "{\"stood\":{\"place\":[1,-2.5,3,4],\"goal\":[-1e300,\"x\"],\"point\":2}}",
        "{\"stood\":{\"point\":-1}}",
    };
    const wanted = [_]Told{
        .{ .entity = 3, .arrived = true, .away = 0.25, .waiting = 2, .reverse = true },
        .{ .entity = 3, .waiting = most },
        .{ .entity = 3 },
        .{ .entity = 3, .stood = .{ .place = .{ 1, -2.5, 3 }, .goal = .{ -most, 0, 0 }, .point = 2 } },
        .{ .entity = 3, .stood = .{ .place = @splat(0), .goal = @splat(0), .point = null } },
    };
    for (rows, wanted) |text, told| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
        try testing.expectEqual(told, Told.read(3, &value.object));
        // What is written is read as the same.
        const again = try std.json.Stringify.valueAlloc(arena.allocator(), told, .{});
        try testing.expectEqual(told.stood != null, std.mem.indexOf(u8, again, "stood") != null);
        const back = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), again, .{});
        try testing.expectEqual(told, Told.read(3, &back.object));
    }
    // One who walks and has told nothing needs no words in a save.
    var walker: Walker = .{ .entity = 3, .state = .walking };
    try testing.expectEqual(null, Told.of(&walker));
    walker.told_stuck = true;
    try testing.expectEqual(Told{ .entity = 3, .stuck = true }, Told.of(&walker).?);
}

test "navmesh told: who stands where they stood, for the same goal, and who does not" {
    const then: Stood = .{ .place = .{ 1, 0, 0 }, .goal = .{ 2, 0, 0 }, .point = 1 };
    const Case = struct { now: Stood, still: bool };
    for ([_]Case{
        .{ .now = then, .still = true },
        .{ .now = .{ .place = .{ 1.8, 0, 0 }, .goal = .{ 2, 0, 0 }, .point = 1 }, .still = true },
        .{ .now = .{ .place = .{ 1, 3, 0 }, .goal = .{ 2, 0, 0 }, .point = 1 }, .still = false },
        .{ .now = .{ .place = .{ 1, 0, 0 }, .goal = .{ 2.5, 0, 0 }, .point = 1 }, .still = false },
        .{ .now = .{ .place = .{ 1, 0, 0 }, .goal = .{ 2, 0, 0 }, .point = 0 }, .still = false },
        .{ .now = .{ .place = .{ 1, 0, 0 }, .goal = .{ 2, 0, 0 }, .point = null }, .still = false },
    }) |case| try testing.expectEqual(case.still, then.isStill(&case.now));
    // Whom it follows may have stirred since.
    const follows: Stood = .{ .place = .{ 1, 0, 0 }, .goal = .{ 2, 0, 0 }, .point = null };
    try testing.expect(follows.isStill(&.{ .place = .{ 1, 0, 0 }, .goal = .{ 2.5, 0, 0 }, .point = null }));
    try testing.expect(!follows.isStill(&.{ .place = .{ 1, 0, 0 }, .goal = .{ 4, 0, 0 }, .point = null }));
}
