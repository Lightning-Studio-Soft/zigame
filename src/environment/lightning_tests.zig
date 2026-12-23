//! Lightning in numbers: the same strikes for the same seed, tick and land,
//! about as many as a storm has, never more flashes in a second than eyes can
//! take, none of them fast for a player who asked for that, and a thunder that
//! needs its time.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const lightning = @import("lightning.zig");
const weather_rules = @import("weather.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;
const flat = lightning.Land{};

test "one seed has its strikes, another has others, and a sky without a storm has none" {
    var count: usize = 0;
    var other: usize = 0;
    for (0..240) |turn| {
        const one = lightning.inTurn(4, 1, @intCast(turn), .{ 10, 2, -40 }, flat);
        try std.testing.expectEqualDeep(one.slice(), lightning.inTurn(4, 1, @intCast(turn), .{ 90, 70, -5 }, flat).slice());
        for (one.slice()) |strike| {
            try expectEqual(@as(u32, @intCast(turn)), strike.began / lightning.turn_ticks);
            try expect(@abs(strike.place[0]) <= 6000 and strike.place[1] == 0 and @abs(strike.place[2]) <= 6000);
            count += 1;
        }
        const second = lightning.inTurn(5, 1, @intCast(turn), .{ 10, 2, -40 }, flat);
        if (second.len > 0 and one.len > 0 and std.meta.eql(second.items[0].place, one.items[0].place)) other += 1;
        try expectEqual(@as(usize, 0), lightning.inTurn(4, 0, @intCast(turn), .{ 10, 2, -40 }, flat).len);
        // A weaker storm has some of the same.
        try expect(lightning.inTurn(4, 0.3, @intCast(turn), .{ 10, 2, -40 }, flat).len <= one.len);
    }
    // Ten minutes of the worst storm.
    try expect(count > 70 and count < 180);
    try expectEqual(@as(usize, 0), other);
}

test "a strike stays where it is on the land when the scene moves over it" {
    const moved = lightning.Land{ .origin = .{ 4096, -8192 } };
    var seen: usize = 0;
    for (0..60) |turn| {
        const here = lightning.inTurn(9, 1, @intCast(turn), .{ 4100, 0, -8190 }, flat);
        const there = lightning.inTurn(9, 1, @intCast(turn), .{ 4, 0, 2 }, moved);
        try expectEqual(here.len, there.len);
        for (here.slice(), there.slice()) |one, two| {
            try expectEqual(one.number, two.number);
            try expectApprox(one.place[0] - 4096, two.place[0], 0.01);
            try expectApprox(one.place[2] + 8192, two.place[2], 0.01);
            seen += 1;
        }
    }
    try expect(seen > 5);
}

test "around a planet it comes down on the ground beneath the viewer" {
    const land = lightning.Land{ .ground = .{ .centre = .{ 0, -20_000, 0 }, .radius = 20_000 } };
    var count: usize = 0;
    for (0..240) |turn| for (lightning.inTurn(4, 1, @intCast(turn), .{ 5, 3, 0 }, land).slice()) |strike| {
        const from = [3]f32{ strike.place[0], strike.place[1] + 20_000, strike.place[2] };
        try expectApprox(20_000, @sqrt(from[0] * from[0] + from[1] * from[1] + from[2] * from[2]), 0.1);
        try expect(strike.up[1] > 0.85);
        count += 1;
    };
    try expect(count > 50 and count < 220);
}

/// The brightest the sky around a viewer is at each tick of ten minutes.
fn lightOf(flash: f32, out: *[36_000]f32) void {
    @memset(out, 0);
    for (0..out.len / lightning.turn_ticks) |turn| {
        for (lightning.inTurn(4, 1, @intCast(turn), .{ 0, 0, 0 }, flat).slice()) |strike| {
            for (0..300) |since| {
                const at = strike.began + since;
                if (at < out.len) out[at] = @max(out[at], strike.light(@floatFromInt(since), flash));
            }
        }
    }
}

test "no second has more than three flashes, and a player who takes none sees it grow and go slowly" {
    var light: [36_000]f32 = undefined;
    lightOf(1, &light);
    var rises: [36_000]bool = @splat(false);
    var brightest: f32 = 0;
    for (light[1..], light[0 .. light.len - 1], rises[1..]) |now, before, *rise| {
        rise.* = now > before + 0.05;
        brightest = @max(brightest, now);
    }
    try expect(brightest > 0.8);
    for (0..rises.len - 60) |first| {
        var flashes: usize = 0;
        for (rises[first..][0..60]) |rise| flashes += @intFromBool(rise);
        try expect(flashes <= lightning.most_strokes);
    }
    lightOf(0, &light);
    brightest = 0;
    for (light[1..], light[0 .. light.len - 1]) |now, before| {
        try expect(@abs(now - before) < 0.012);
        brightest = @max(brightest, now);
    }
    try expect(brightest > 0.1 and brightest < 0.25);
}

test "what is shown follows the weather's own ticks, and only a storm that plays shows any" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Weather");
    try world.setComponent(entity, components.Weather, .{ .kind = .storm, .seed = 4 });
    try expectEqual(null, lightning.shown(&world, .{ 0, 0, 0 }, flat));
    var lit: usize = 0;
    for (0..60 * 60) |_| {
        weather_rules.tick(&world, 1.0 / 60.0);
        const shown = lightning.shown(&world, .{ 0, 0, 0 }, flat) orelse continue;
        try std.testing.expectEqualDeep(shown, lightning.shown(&world, .{ 0, 0, 0 }, flat).?);
        try expect(shown.strike.began <= world.getComponent(entity, components.Weather).?.age);
        lit += 1;
    }
    try expect(lit > 60 and lit < 1800);
    world.getComponentMut(entity, components.Weather).?.now_fall = .{ 1, 0, 0, 0 };
    try expectEqual(null, lightning.shown(&world, .{ 0, 0, 0 }, flat));
}

test "thunder is as late as sound is slow" {
    try expectApprox(10, lightning.thunderAfter(.{ 0, 0, 0 }, .{ 3430, 0, 0 }), 1e-3);
    try expectEqual(@as(f32, 0), lightning.thunderAfter(.{ 1, 2, 3 }, .{ 1, 2, 3 }));
}
