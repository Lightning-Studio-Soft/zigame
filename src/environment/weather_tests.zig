//! The weather's rules: a change is a straight way from where the weather is, a
//! scene begins with its own, the ground remembers, one seed is one weather, and
//! what a save holds is enough to go on from the middle of a change.
const std = @import("std");
const weather_rules = @import("weather.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const digest = @import("../harness/digest.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const Weather = components.Weather;
const Kind = components.weather_mod.Kind;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const step: f32 = 1.0 / 60.0;

const Place = struct {
    world: World,
    registry: ComponentRegistry,

    fn init(described: Weather) !Place {
        var registry = ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();
        const entity = try world.createNamedEntity("Weather");
        try world.setComponent(entity, Weather, described);
        return .{ .world = world, .registry = registry };
    }

    fn deinit(self: *Place) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn weather(self: *Place) *Weather {
        return self.world.getComponentMut(components.weather_mod.owner(&self.world).?, Weather).?;
    }

    fn seconds(self: *Place, count: usize) void {
        for (0..count * 60) |_| weather_rules.tick(&self.world, step);
    }

    fn now(self: *const Place) weather_rules.Now {
        return weather_rules.now(&self.world).?;
    }

    fn state(self: *const Place) u64 {
        return digest.worldDigest(&self.world, &self.registry);
    }
};

test "a scene without weather has none, and the lowest entity's counts" {
    var place = try Place.init(.{ .kind = .fog });
    defer place.deinit();
    const second = try place.world.createNamedEntity("Another");
    try place.world.setComponent(second, Weather, .{ .kind = .storm });
    try expectEqual(@as(usize, 2), components.weather_mod.count(&place.world));
    try expectEqual(@as(f32, 0), place.now().lightning);
    try expect(place.now().fog > 0);

    var empty = World.init(allocator);
    defer empty.deinit();
    weather_rules.tick(&empty, step);
    try expect(weather_rules.now(&empty) == null);
    try expect(weather_rules.windOf(&empty) == null);
}

test "a scene begins with its weather, drawn before it is played as it is after" {
    var place = try Place.init(.{ .kind = .rain });
    defer place.deinit();
    const drawn = place.now();
    try expect(drawn.cover == 1 and drawn.rain > 0.5 and drawn.wetness == 1);
    try expect(!place.weather().begun);
    weather_rules.tick(&place.world, step);
    try expectEqual(drawn, place.now());
    try expectEqual(@as(f32, 1), place.weather().change);
}

test "a change is a straight line of blend_seconds, and arrives exactly" {
    var place = try Place.init(.{ .blend_seconds = 4 });
    defer place.deinit();
    place.seconds(1);
    try expectEqual(@as(f32, 0), place.now().cover);
    place.weather().kind = .rain;
    place.seconds(1);
    try expectApprox(@as(f32, 0.25), place.weather().change, 1e-3);
    try expectApprox(@as(f32, 0.25), place.now().cover, 1e-3);
    place.seconds(2);
    try expectApprox(@as(f32, 0.75), place.now().cover, 1e-3);
    try expectApprox(@as(f32, 0.525), place.now().rain, 1e-3);
    place.seconds(2);
    var there = try Place.init(.{ .kind = .rain });
    defer there.deinit();
    try expectEqual(@as(f32, 1), place.weather().change);
    try expectEqual(there.now().cover, place.now().cover);
    try expectEqual(there.now().rain, place.now().rain);
    try expectEqual(there.now().wind, place.now().wind);

    // Zero seconds is at once.
    place.weather().blend_seconds = 0;
    place.weather().kind = .clear;
    weather_rules.tick(&place.world, step);
    try expectEqual(@as(f32, 0), place.now().rain);
}

test "a change in the middle of another, a strength and a wind go on from where the weather is" {
    var place = try Place.init(.{ .blend_seconds = 5 });
    defer place.deinit();
    place.seconds(1);
    const Told = struct { u32, Kind, f32, f32 };
    const told = [_]Told{ .{ 60, .storm, 1, 0 }, .{ 200, .snow, 1, 0 }, .{ 330, .sandstorm, 1, 0 }, .{ 900, .sandstorm, 0.3, 0 }, .{ 1400, .sandstorm, 0.3, 30 } };
    var before = place.now();
    for (0..2000) |tick| {
        for (told) |one| if (tick == one[0]) {
            const weather = place.weather();
            weather.kind = one[1];
            weather.intensity = one[2];
            weather.wind = one[3];
        };
        weather_rules.tick(&place.world, step);
        const after = place.now();
        // No faster than the longest way there is, in five seconds.
        const most = 1.01 / 300.0;
        errdefer std.debug.print("tick {d}: {any}\n    then {any}\n", .{ tick, before, after });
        for ([_][2]f32{ .{ before.cover, after.cover }, .{ before.heap, after.heap }, .{ before.dark, after.dark }, .{ before.rain, after.rain }, .{ before.snow, after.snow }, .{ before.sand, after.sand }, .{ before.lightning, after.lightning } }) |pair| {
            try expect(@abs(pair[1] - pair[0]) <= most);
        }
        try expect(@abs(after.wind[0] - before.wind[0]) <= most * 30);
        before = after;
    }
    try expectEqual(@as(f32, 1), place.weather().change);
    try expectEqual([2]f32{ 30, 0 }, before.wind);
    try expectApprox(@as(f32, 0.3), before.sand, 1e-6);
}

test "rain soaks the ground in under a minute, and it dries slower than it got wet" {
    var place = try Place.init(.{ .blend_seconds = 0 });
    defer place.deinit();
    place.seconds(1);
    place.weather().kind = .storm;
    place.seconds(30);
    const half = place.now().wetness;
    try expect(half > 0.5 and half < 1);
    place.seconds(30);
    try expectEqual(@as(f32, 1), place.now().wetness);
    place.weather().kind = .clear;
    place.seconds(60);
    try expect(place.now().wetness > 0.6);
    place.seconds(240);
    try expectEqual(@as(f32, 0), place.now().wetness);

    // A drizzle leaves it damp, never soaked.
    place.weather().kind = .rain;
    place.weather().intensity = 0.3;
    place.seconds(600);
    try expect(place.now().wetness > 0.1 and place.now().wetness < 0.5);
}

test "snow lies, melts into wet ground where it is mild, and stays where it is cold" {
    for ([_]components.weather_mod.Climate{ .mild, .cold }) |climate| {
        var place = try Place.init(.{ .blend_seconds = 0, .climate = climate });
        defer place.deinit();
        place.seconds(1);
        place.weather().kind = .snow;
        place.seconds(300);
        const deep = place.now().snow_depth;
        try expect(deep > weather_rules.covering_snow);
        place.weather().kind = .clear;
        place.seconds(120);
        if (climate == .cold) {
            try expectEqual(deep, place.now().snow_depth);
            try expectEqual(@as(f32, 0), place.now().wetness);
        } else {
            try expect(place.now().snow_depth < deep and place.now().snow_depth > 0);
            try expect(place.now().wetness > 0.5);
        }
    }
}

test "one seed is one weather for ten minutes of changes, and another seed is another" {
    var first = try Place.init(.{ .changes_minutes = 0.5, .seed = 11, .blend_seconds = 8 });
    defer first.deinit();
    var second = try Place.init(.{ .changes_minutes = 0.5, .seed = 11, .blend_seconds = 8 });
    defer second.deinit();
    var other = try Place.init(.{ .changes_minutes = 0.5, .seed = 12, .blend_seconds = 8 });
    defer other.deinit();
    var kinds: std.EnumSet(Kind) = .empty;
    var apart = false;
    for (0..600) |_| {
        const was = first.weather().kind;
        first.seconds(1);
        second.seconds(1);
        other.seconds(1);
        const is = first.weather().kind;
        if (was != is) {
            errdefer std.debug.print("{t} came after {t}\n", .{ is, was });
            try expect(std.mem.indexOfScalar(Kind, weather_rules.followers(.mild, was), is) != null);
        }
        kinds.insert(is);
        if (is != other.weather().kind) apart = true;
        try expectEqual(first.state(), second.state());
    }
    try expect(first.weather().turn >= 13 and first.weather().turn <= 40);
    try expect(kinds.count() >= 3);
    try expect(apart);
}

test "every number the weather goes on from is in what two machines compare" {
    var place = try Place.init(.{ .kind = .storm });
    defer place.deinit();
    place.seconds(5);
    const weather = place.weather();
    const kept = weather.*;
    const same = place.state();
    inline for (.{ "change", "wetness", "snow_depth", "now_sky", "now_fall", "now_wind", "age", "turn", "until_change" }) |name| {
        errdefer std.debug.print("{s} is another, and nobody hears of it\n", .{name});
        const number = &@field(weather, name);
        switch (@TypeOf(number.*)) {
            f32 => number.* += 0.25,
            u32 => number.* += 1,
            else => |Lanes| number.* += @as(Lanes, @splat(0.25)),
        }
        try expect(place.state() != same);
        weather.* = kept;
        try expectEqual(same, place.state());
    }
}

test "told to change, it stays with that for a while before it changes by itself" {
    var place = try Place.init(.{ .changes_minutes = 1, .blend_seconds = 0 });
    defer place.deinit();
    weather_rules.tick(&place.world, step);
    place.weather().until_change = 0.5;
    place.weather().kind = .storm;
    place.seconds(29);
    try expectEqual(Kind.storm, place.weather().kind);
    try expectEqual(@as(u32, 0), place.weather().turn);
}

test "saved in the middle of a change and loaded, it goes on where it was" {
    var played = try Place.init(.{ .kind = .cloudy, .changes_minutes = 0.4, .seed = 5, .blend_seconds = 12, .wind = 7 });
    defer played.deinit();
    played.seconds(3);
    played.weather().kind = .snow;
    played.seconds(5);
    const middle = played.weather().change;
    try expect(middle > 0.3 and middle < 0.6);
    const file = try serialization.worldToJson(allocator, &played.world, &played.registry);
    defer allocator.free(file);

    var loaded = try Place.init(.{});
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, &loaded.world, &loaded.registry, file);
    try expectEqual(played.now(), loaded.now());
    for (0..180) |_| {
        played.seconds(1);
        loaded.seconds(1);
        try expectEqual(played.now(), loaded.now());
        try expectEqual(played.state(), loaded.state());
    }
    try expect(played.weather().turn > 2);
}

test "a scene file has what the artist set, and nothing of the moment before it is played" {
    var place = try Place.init(.{ .kind = .storm });
    defer place.deinit();
    const file = try serialization.worldToJson(allocator, &place.world, &place.registry);
    defer allocator.free(file);
    for ([_][]const u8{ "\"kind\"", "\"storm\"", "\"blend_seconds\"" }) |word| try expect(std.mem.indexOf(u8, file, word) != null);
    for ([_][]const u8{ "\"now_sky\"", "\"wetness\"", "\"begun\"", "\"age\"", "\"heading\"" }) |word| try expect(std.mem.indexOf(u8, file, word) == null);
}

test "the floating origin moves the world and leaves the gusts where they are over the land" {
    var place = try Place.init(.{ .kind = .storm });
    defer place.deinit();
    place.seconds(5);
    const before = weather_rules.windOf(&place.world).?;
    weather_rules.shiftOrigin(&place.world, -2048, 1024);
    const after = weather_rules.windOf(&place.world).?;
    var windy = false;
    for ([_][3]f32{ .{ 10, 0, 20 }, .{ 2050, 3, -1000 }, .{ 2100.5, 0, 40.25 } }) |spot| {
        const was = before.at(spot);
        const is = after.at(.{ spot[0] - 2048, spot[1], spot[2] + 1024 });
        for (was, is) |one, other| try expectApprox(one, other, 0.05);
        if (@abs(was[0] - after.at(spot)[0]) > 0.05) windy = true;
    }
    try expect(windy);
}

test "numbers a script broke do not reach the picture, and the weather mends itself" {
    const nan = std.math.nan(f32);
    const all: @Vector(4, f32) = @splat(nan);
    var place = try Place.init(.{ .kind = .storm, .blend_seconds = 1 });
    defer place.deinit();
    place.seconds(1);
    const good = place.now();
    const weather = place.weather();
    weather.now_sky = all;
    weather.now_fall = all;
    weather.now_wind = all;
    weather.wetness = nan;
    weather.snow_depth = std.math.inf(f32);
    weather.change = nan;
    weather.until_change = nan;
    weather.wind_direction = .{ 1, 0, 0, 0 };
    const broken = place.now();
    for ([_]f32{ broken.cover, broken.fog, broken.rain, broken.wind[0], broken.wetness, broken.snow_depth }) |value| try expect(std.math.isFinite(value));
    place.seconds(2);
    try expectEqual(good.cover, place.now().cover);
    try expectEqual(good.wind, place.now().wind);

    weather.wind_direction = all;
    weather.wind = nan;
    weather.intensity = nan;
    weather.blend_seconds = nan;
    weather.changes_minutes = nan;
    place.seconds(30);
    const after = place.now();
    for ([_]f32{ after.cover, after.rain, after.wind[0], after.wind[1] }) |value| try expect(std.math.isFinite(value));
    for (weather_rules.windOf(&place.world).?.at(.{ 3, 0, 4 })) |lane| try expect(std.math.isFinite(lane));
}

test "every kind is another weather, and something follows each in every climate" {
    var seen: [8]weather_rules.Now = undefined;
    for (std.enums.values(Kind), 0..) |kind, index| {
        seen[index] = weather_rules.nowOf(&.{ .kind = kind });
        for (seen[0..index]) |other| try expect(!std.meta.eql(other, seen[index]));
        // At no strength it is clear weather.
        try expectEqual(weather_rules.nowOf(&.{}), weather_rules.nowOf(&.{ .kind = kind, .intensity = 0 }));
        for (std.enums.values(components.weather_mod.Climate)) |climate| {
            const next = weather_rules.followers(climate, kind);
            try expect(next.len != 0);
            for (next) |after| {
                try expect(after != kind);
                if (climate == .cold) try expect(after != .rain and after != .storm);
                if (climate != .cold) try expect(after != .snow);
            }
        }
    }
}

test "the hardest wind comes to rest, whichever way it blows" {
    var place = try Place.init(.{});
    defer place.deinit();
    var restless: usize = 0;
    var last: f32 = 0;
    for (1..2000) |number| {
        const along = @as(f32, @floatFromInt(number)) / 2000;
        place.weather().* = .{ .wind = 100, .blend_seconds = 0.1, .wind_direction = .{ along, 0, 0, 0 } };
        for (0..12) |_| weather_rules.tick(&place.world, step);
        var moves = false;
        for (0..12) |_| {
            weather_rules.tick(&place.world, step);
            if (place.weather().change != 1) moves = true;
        }
        if (moves) {
            restless += 1;
            last = along;
        }
    }
    errdefer std.debug.print("a wind of 100 never comes to rest for {d} of 1999 directions, the last {d}\n", .{ restless, last });
    try expectEqual(@as(usize, 0), restless);
}
