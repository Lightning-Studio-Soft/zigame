//! Dawn and dusk are told once each, whoever moves the clock, and lamps follow
//! the sun: off by day, on by night, one after another between.
const std = @import("std");
const daylight = @import("daylight.zig");
const atmosphere = @import("atmosphere.zig");
const presets = @import("presets.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const Bus = @import("../components/event_bus.zig").Bus;

const Environment = components.Environment;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const step: f32 = 1.0 / 60.0;

const Place = struct {
    world: World,
    bus: Bus,
    sky: Entity,

    fn init(described: Environment) !Place {
        var world = World.init(allocator);
        errdefer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, Environment, described);
        return .{ .world = world, .bus = .init(allocator), .sky = sky };
    }

    fn deinit(self: *Place) void {
        self.bus.deinit();
        self.world.deinit();
    }

    fn environment(self: *Place) *Environment {
        return self.world.getComponentMut(self.sky, Environment).?;
    }

    /// A step as the game has it; how many `name`s arrived in it.
    fn hears(self: *Place, name: []const u8) usize {
        self.bus.beginFrame();
        var count: usize = 0;
        for (self.bus.events()) |*event| {
            if (event.kind == .custom and event.source == self.sky and std.mem.eql(u8, event.name(), name)) count += 1;
        }
        atmosphere.advanceDay(&self.world, step);
        daylight.tick(&self.world, &self.bus);
        return count;
    }
};

test "a day has one dawn and one dusk, at six and at eighteen" {
    // A day in ten seconds, from midnight, for two days.
    var place = try Place.init(.{ .sky = .atmosphere, .time_of_day = 0, .day_length = 10, .sun_tilt = 60 });
    defer place.deinit();
    var dawns: usize = 0;
    var dusks: usize = 0;
    for (0..1200) |_| {
        const hour = place.environment().time_of_day;
        const dawn = place.hears("dawn");
        dawns += dawn;
        if (dawn != 0) try expect(hour >= 6 and hour < 6.2);
    }
    try expectEqual(@as(usize, 2), dawns);
    for (0..600) |_| {
        const hour = place.environment().time_of_day;
        const dusk = place.hears("dusk");
        dusks += dusk;
        if (dusk != 0) try expect(hour >= 18 and hour < 18.2);
    }
    try expectEqual(@as(usize, 1), dusks);
}

test "a script that sets the clock is heard, a start is not, and a sky without a clock says nothing" {
    var place = try Place.init(.{ .sky = .atmosphere, .time_of_day = 22 });
    defer place.deinit();
    for (0..5) |_| try expectEqual(@as(usize, 0), place.hears("dusk"));
    place.environment().time_of_day = 9;
    try expectEqual(@as(usize, 0), place.hears("dawn"));
    try expectEqual(@as(usize, 1), place.hears("dawn"));
    try expectEqual(@as(usize, 0), place.hears("dawn"));
    place.environment().time_of_day = std.math.nan(f32);
    for (0..3) |_| try expectEqual(@as(usize, 0), place.hears("dusk"));

    // A project from before the events goes on without them.
    place.bus.tells_day = false;
    place.environment().time_of_day = 23;
    for (0..3) |_| try expectEqual(@as(usize, 0), place.hears("dusk"));

    var painted = try Place.init(.{ .sky = .gradient, .time_of_day = 5, .day_length = 10 });
    defer painted.deinit();
    for (0..600) |_| try expectEqual(@as(usize, 0), painted.hears("dawn") + painted.hears("dusk"));
}

fn levelAt(hour: f32, lamp: components.NightLight, entity: Entity) !f32 {
    var place = try Place.init(.{ .sky = .atmosphere, .time_of_day = hour, .sun_tilt = 0 });
    defer place.deinit();
    return daylight.Day.of(&place.world).levelOf(&lamp, entity, .{ 0, 0, 0 });
}

test "a lamp is off by day and on by night, and a street comes on lamp by lamp" {
    for ([_]f32{ 7, 9, 12, 17 }) |hour| try expectEqual(@as(f32, 0), try levelAt(hour, .{}, 5));
    for ([_]f32{ 0, 3, 5.9, 18.1, 21, 24 }) |hour| try expectEqual(@as(f32, 1), try levelAt(hour, .{}, 5));
    // The sun sinks 15 degrees an hour: at 17:52 it stands at two.
    var on: usize = 0;
    for (0..200) |entity| {
        const level = try levelAt(18.0 - 2.0 / 15.0, .{}, @intCast(entity));
        try expect(level >= 0 and level <= 1);
        if (level > 0.5) on += 1;
    }
    errdefer std.debug.print("{d} of 200 lamps on\n", .{on});
    try expect(on > 30 and on < 100);
    // Without a spread and a fade it is a switch.
    const switched = components.NightLight{ .spread = 0, .fade = 0, .sun_below = 0 };
    try expectEqual(@as(f32, 0), try levelAt(17.99, switched, 9));
    try expectEqual(@as(f32, 1), try levelAt(18.01, switched, 9));
    // And broken numbers are its defaults.
    const nan = std.math.nan(f32);
    try expectEqual(@as(f32, 1), try levelAt(0, .{ .sun_below = nan, .fade = nan, .spread = nan }, 9));
    try expectEqual(@as(f32, 0), try levelAt(12, .{ .sun_below = nan, .fade = nan, .spread = nan }, 9));
}

test "under another sky the scene's light is the sun: noon is off, the night preset's moon is no sun" {
    var world = World.init(allocator);
    defer world.deinit();
    try expect(daylight.Day.of(&world).levelOf(&.{}, 1, .{ 0, 0, 0 }) == 1);
    _ = try presets.apply(&world, .noon);
    try expect(daylight.Day.of(&world).levelOf(&.{}, 1, .{ 0, 0, 0 }) == 0);
    _ = try presets.apply(&world, .night);
    try expect(daylight.Day.of(&world).levelOf(&.{}, 1, .{ 0, 0, 0 }) == 1);
}

test "a storm lights the lamps at noon, rain does not, and one that must not stays off" {
    var place = try Place.init(.{ .sky = .atmosphere, .time_of_day = 12 });
    defer place.deinit();
    const front = try place.world.createNamedEntity("Weather");
    try place.world.setComponent(front, components.Weather, .{ .kind = .rain });
    try expectEqual(@as(f32, 0), daylight.Day.of(&place.world).levelOf(&.{}, 1, .{ 0, 0, 0 }));
    try place.world.setComponent(front, components.Weather, .{ .kind = .storm });
    try expectEqual(@as(f32, 1), daylight.Day.of(&place.world).levelOf(&.{}, 1, .{ 0, 0, 0 }));
    try expectEqual(@as(f32, 0), daylight.Day.of(&place.world).levelOf(&.{ .in_storms = false }, 1, .{ 0, 0, 0 }));
}

test "on a planet each lamp has the dusk of where it stands" {
    var place = try Place.init(.{ .sky = .atmosphere, .time_of_day = 12, .sun_tilt = 0 });
    defer place.deinit();
    const ball = try place.world.createNamedEntity("Earth");
    try place.world.setComponent(ball, Transform, Transform.ident.translate(.{ 0, -500, 0, 0 }));
    try place.world.setComponent(ball, components.Planet, .{});
    const day = daylight.Day.of(&place.world);
    try expectEqual(@as(f32, 0), day.levelOf(&.{}, 1, .{ 0, 0, 0 }));
    try expectEqual(@as(f32, 1), day.levelOf(&.{}, 1, .{ 0, -1000, 0 }));
}
