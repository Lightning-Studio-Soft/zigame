//! What a toon surface keeps of a light behind its own shadow, with bounced light and without (docs/RENDERING.md → "Toon shading").
const std = @import("std");
const support = @import("trace_test_support.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const Transform = @import("../math/transform.zig").Transform;
const Live = @import("light_follow_tests.zig").Live;
const shelf = @import("light_shelf_tests.zig");
const headless = @import("headless.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const width = 192;
const height = 128;

/// A house with a large window that sees the sky and not the sun, which comes from the other side. A plain ball and a toon one of the same
/// colour stand in it, and two more in its shadow.
const House = struct {
    live: *Live,

    const Pair = struct { plain: [3]f32, toon: [3]f32, seen_from: [3]f32 };
    const indoors: Pair = .{ .plain = .{ -0.5, 0.35, -0.4 }, .toon = .{ 0.5, 0.35, -0.4 }, .seen_from = .{ 0, 1.3, 1.6 } };
    const shaded: Pair = .{ .plain = .{ -0.5, 0.35, -3.9 }, .toon = .{ 0.5, 0.35, -3.9 }, .seen_from = .{ 0, 1.3, -5.9 } };
    const colour = [3]f32{ 0.8, 0.35, 0.3 };
    const sunlight = [3]f32{ 3, 2.76, 2.34 };

    fn init(environment: components.Environment) !House {
        const live = try Live.init();
        errdefer live.deinit();
        const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -30, -0.3, -30 }, .{ 30, 0, 30 }, .{ .base_color = .{ 0.45, 0.43, 0.38, 1 }, .roughness = 0.95 });
        for ([_][2][3]f32{
            .{ .{ -2.2, 0, -2.7 }, .{ -2, 2.6, 2.7 } },  .{ .{ 2, 0, -2.7 }, .{ 2.2, 2.6, 2.7 } },
            .{ .{ -2, 0, 2.5 }, .{ 2, 2.6, 2.7 } },      .{ .{ -2.2, 2.6, -2.7 }, .{ 2.2, 2.8, 2.7 } },
            .{ .{ -2, 0, -2.7 }, .{ 2, 0.8, -2.5 } },    .{ .{ -2, 2.2, -2.7 }, .{ 2, 2.6, -2.5 } },
            .{ .{ -2, 0.8, -2.7 }, .{ -1, 2.2, -2.5 } }, .{ .{ 1, 0.8, -2.7 }, .{ 2, 2.2, -2.5 } },
        }) |box| _ = try live.build(box[0], box[1], plaster);
        for ([_]Pair{ indoors, shaded }) |pair| for ([_][3]f32{ pair.plain, pair.toon }, 0..) |place, number| {
            _ = try live.stand("sphere", Transform.ident.withScale(0.7).translate(math.vec3(place[0], place[1], place[2])), .{
                .base_color = colour ++ .{1},
                .roughness = 0.9,
                .model = if (number == 0) .pbr else .toon,
            });
        };
        try shine(live, environment);
        return .{ .live = live };
    }

    /// The sun and the sky.
    fn shine(live: *Live, environment: components.Environment) !void {
        const sun = try live.world.createEntity();
        try live.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-40)));
        try live.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, sunlight[1] / sunlight[0], sunlight[2] / sunlight[0], 1 }, .intensity = sunlight[0], .shadow_distance = 40 });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, environment);
    }

    fn day(quality: components.EnvironmentBouncedLight) components.Environment {
        return .{
            .sky = .gradient,
            .zenith_color = .{ 0.14, 0.21, 0.425, 1 },
            .horizon_color = .{ 0.375, 0.425, 0.5, 1 },
            .ground_color = .{ 0.11, 0.105, 0.09, 1 },
            .bounced_light = quality,
        };
    }

    fn look(self: House, pair: Pair) void {
        self.live.from = .lookingAt(math.vec3(pair.seen_from[0], pair.seen_from[1], pair.seen_from[2]), math.vec3(0, 0.35, pair.plain[2]));
        self.live.from.fov_y = math.toRadians(40);
    }

    /// Where a place lies in the picture: how many pixels from the left and from the top.
    fn seenAt(self: House, place: [3]f32) [2]f32 {
        const camera = self.live.from;
        const at = zm.mul(math.vec4(place[0], place[1], place[2], 1), zm.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / height)));
        return .{ (at[0] / at[3] * 0.5 + 0.5) * width, (0.5 - at[1] / at[3] * 0.5) * height };
    }

    /// The colour of a ball `up` its middle, on the side that is seen.
    fn colourOf(self: House, ball: [3]f32, up: f32, picture: []const u8) [3]f64 {
        const at = self.seenAt(.{ ball[0], ball[1] + up, ball[2] });
        const left: usize = @intFromFloat(at[0] - 3);
        const top: usize = @intFromFloat(at[1] - 3);
        var sum: [3]f64 = @splat(0);
        for (top..top + 7) |row| for (left..left + 7) |column| for (&sum, picture[(row * width + column) * 4 ..][0..3]) |*lane, value| {
            lane.* += @as(f64, @floatFromInt(value)) / 49;
        };
        return sum;
    }

    fn lightOf(self: House, ball: [3]f32, up: f32, picture: []const u8) f64 {
        const lanes = self.colourOf(ball, up, picture);
        return (lanes[0] + lanes[1] + lanes[2]) / 3;
    }

    /// The same of one pixel: close beside something else.
    fn pixelOf(self: House, place: [3]f32, picture: []const u8) f64 {
        const at = self.seenAt(place);
        const pixel = picture[(@as(usize, @intFromFloat(at[1])) * width + @as(usize, @intFromFloat(at[0]))) * 4 ..][0..3];
        return (@as(f64, @floatFromInt(pixel[0])) + @as(f64, @floatFromInt(pixel[1])) + @as(f64, @floatFromInt(pixel[2]))) / 3;
    }
};

test "light_toon: indoors a toon ball is about as dark as a plain one, and in the shadow of a house it stays toon" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        const house: House = try .init(House.day(quality));
        const live = house.live;
        defer live.deinit();
        house.look(House.indoors);
        try live.frames(300);
        const inside = try live.shown();
        defer allocator.free(inside);
        // Without the mend it kept half of the sun's light in here as well: 109 beside a plain one at 15.
        const plain, const toon = .{ house.lightOf(House.indoors.plain, 0, inside), house.lightOf(House.indoors.toon, 0, inside) };
        house.look(House.shaded);
        try live.frames(200);
        const outside = try live.shown();
        defer allocator.free(outside);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-{t}", .{quality}), width, height, &.{ inside, outside });

        // In a shadow outdoors that is what makes it toon: lighter than what is lit by the sky alone, and one tone from top to bottom.
        const sky, const tone = .{ house.lightOf(House.shaded.plain, 0, outside), house.lightOf(House.shaded.toon, 0, outside) };
        const upper, const lower = .{ house.lightOf(House.shaded.toon, 0.15, outside), house.lightOf(House.shaded.toon, -0.15, outside) };
        const said = "toon, {t}: indoors {d:.0}, a plain one {d:.0}; in the shadow {d:.0}, a plain one {d:.0}, its upper half {d:.0} and its lower {d:.0}\n";
        lab.say(said, .{ quality, toon, plain, tone, sky, upper, lower });
        if (@abs(toon - plain) < 12 and tone > sky + 15 and @abs(upper - lower) < 20) continue;
        std.debug.print(said, .{ quality, toon, plain, tone, sky, upper, lower });
        good = false;
    }
    try testing.expect(good);
}

test "light_toon: a toon ball on sunlit ground has no dark foot" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Three balls close together, twelve metres away. What lies ten centimetres before the lowest part of one is in the ground, and no probe
    // surely sees that: when those that don't had no say at all, that part was 30 of 255 darker than the middle.
    const live = try Live.init();
    defer live.deinit();
    _ = try live.build(.{ -30, -0.3, -30 }, .{ 30, 0, 30 }, .{ .base_color = .{ 0.45, 0.43, 0.38, 1 }, .roughness = 0.95 });
    for ([_]f32{ 7, 8.2, 9.4 }, 0..) |across, number| {
        _ = try live.stand("sphere", Transform.ident.translate(math.vec3(across, 0.5, -2.2)), .{
            .base_color = House.colour ++ .{1},
            .roughness = 0.9,
            .model = if (number == 0) .pbr else .toon,
        });
    }
    try House.shine(live, House.day(.high));
    live.from = .lookingAt(math.vec3(-3.2, 1.6, -7.4), math.vec3(8.2, 0.4, -2.2));
    live.from.fov_y = math.toRadians(8);
    try live.frames(200);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures("toon-foot", width, height, &.{picture});
    const house: House = .{ .live = live };
    for ([_]f32{ 8.2, 9.4 }) |across| {
        const middle, const foot = .{ house.lightOf(.{ across, 0.5, -2.2 }, 0, picture), house.lightOf(.{ across, 0.5, -2.2 }, -0.4, picture) };
        const said = "toon foot: {d:.1}, its middle {d:.1}\n";
        lab.say(said, .{ foot, middle });
        errdefer std.debug.print(said, .{ foot, middle });
        try testing.expect(foot > middle - 25);
    }
}

test "light_toon: a toon wall in a dark room has no bright specks where it meets the ceiling" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The sun comes in by the door, two walls are toon. Probes outside see past their edges, and lit the corners. This is the far one, seen
    // through the door: so far from the eye the probes stand farther apart, at `low` two metres. It was at 140 of 255 where the wall is at 35.
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .high }) |quality| {
        const live = try Live.init();
        defer live.deinit();
        const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
        var toon = plaster;
        toon.model = .toon;
        _ = try live.build(.{ -30, -0.3, -30 }, .{ 30, 0, 30 }, .{ .base_color = .{ 0.45, 0.43, 0.38, 1 }, .roughness = 0.95, .model = .toon });
        for ([_][2][3]f32{
            .{ .{ -2.2, 0, -6.2 }, .{ -2, 2.8, 0.2 } }, .{ .{ -2, 0, -6.2 }, .{ 2, 2.8, -6 } },     .{ .{ -2.2, 2.8, -6.2 }, .{ 2.2, 3, 0.2 } },
            .{ .{ -2, 0, 0 }, .{ -0.8, 2.8, 0.2 } },    .{ .{ -0.8, 2.2, 0 }, .{ 0.8, 2.8, 0.2 } },
        }) |box| _ = try live.build(box[0], box[1], plaster);
        _ = try live.build(.{ 2, 0, -6.2 }, .{ 2.2, 2.8, 0.2 }, toon);
        _ = try live.build(.{ 0.8, 0, 0 }, .{ 2, 2.8, 0.2 }, toon);
        try House.shine(live, House.day(quality));
        live.from = .lookingAt(math.vec3(-1.6, 1.6, 4.5), math.vec3(2, 2.6, -6));
        live.from.fov_y = math.toRadians(3);
        try live.frames(300);
        const picture = try live.shown();
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-corner-{t}", .{quality}), width, height, &.{picture});
        var lights: [width * height]u8 = undefined;
        for (&lights, 0..) |*light, pixel| light.* = picture[pixel * 4 + 1];
        std.mem.sort(u8, &lights, {}, std.sort.asc(u8));
        const usual, const brightest = .{ lights[lights.len / 2], lights[lights.len - 20] };
        const said = "toon corner, {t}: half of it under {d}, the brightest at {d}\n";
        lab.say(said, .{ quality, usual, brightest });
        if (brightest < @as(u16, usual) + 40) continue;
        std.debug.print(said, .{ quality, usual, brightest });
        good = false;
    }
    try testing.expect(good);
}

test "light_toon: under a lamp at night a toon ball's shadow side stays one light tone, on dark ground as well" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Asphalt throws a twentieth of the lamp's light back, so by the bounced light alone the ball's shadow side went dark; and on lighter
    // ground it went over from light to dark along a plane of the probes: a ring.
    var good = true;
    for ([_]f32{ 0.08, 0.45 }) |ground| {
        const live = try Live.init();
        defer live.deinit();
        const house: House = .{ .live = live };
        const ball = [3]f32{ 0.6, 0.5, 0 };
        _ = try live.build(.{ -18, -0.3, -18 }, .{ 18, 0, 18 }, .{ .base_color = .{ ground, ground, ground, 1 }, .roughness = 0.95 });
        _ = try live.stand("sphere", Transform.ident.translate(math.vec3(ball[0], ball[1], ball[2])), .{ .base_color = .{ 0.8, 0.45, 0.4, 1 }, .roughness = 0.9, .model = .toon });
        try lampAt(live, .{ 0, 3.2, -2.2 }, 30);
        try night(live, .{ 0.002, 0.002, 0.004, 1 });
        live.from = .lookingAt(math.vec3(0, 0.9, 3.2), math.vec3(ball[0], ball[1], ball[2]));
        live.from.fov_y = math.toRadians(20);
        try live.frames(300);
        const picture = try live.shown();
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-lamp-{d}", .{ground}), width, height, &.{picture});
        // Across its shadow side: how dark it gets, and the sharpest bend, over six pixels.
        var row: [81]f64 = undefined;
        for (&row, 0..) |*light, step| {
            const lanes = house.colourOf(.{ ball[0] + (@as(f32, @floatFromInt(step)) - 40) * 0.011, ball[1], ball[2] }, -0.1, picture);
            light.* = (lanes[0] + lanes[1] + lanes[2]) / 3;
        }
        var darkest: f64 = 255;
        var bend: f64 = 0;
        for (row) |light| darkest = @min(darkest, light);
        for (10..row.len - 10) |step| bend = @max(bend, @abs(row[step + 10] - 2 * row[step] + row[step - 10]));
        const said = "toon under a lamp, ground {d}: its shadow side {d:.0} at the darkest, {d:.0} in the middle, its sharpest bend {d:.1}\n";
        lab.say(said, .{ ground, darkest, row[40], bend });
        if (darkest > 60 and bend < 5) continue;
        std.debug.print(said, .{ ground, darkest, row[40], bend });
        good = false;
    }
    try testing.expect(good);
}

test "light_toon: indoors a toon wall doesn't glow beside an open door, by day and with a lamp outside" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Seen from within, once with all of the room toon and once plain. Much lit ground is seen through the door from there, so a share of what lies
    // around is lit, but hardly any light comes. With that share alone to go by the wall glowed.
    // A lamp split into two and into four gives the same light. When each of them asked for itself, all of them together glowed.
    var good = true;
    var walls: [2][5]f64 = undefined;
    for ([_][]const u8{ "day", "lamp", "two-lamps", "four-lamps" }, [_]u32{ 0, 1, 2, 4 }) |light, lamps| {
        for (&walls, [_]components.MaterialModel{ .pbr, .toon }) |*lights, model| {
            // The plain wall is as it was with the one.
            if (lamps > 1 and model == .pbr) continue;
            const live = try Live.init();
            defer live.deinit();
            try doorRoom(live, 0.5, model);
            if (lamps == 0) try House.shine(live, House.day(.medium)) else {
                try lampsAt(live, .{ 0.6, 2.4, 2.5 }, 25, lamps);
                try night(live, .{ 0.006, 0.006, 0.014, 1 });
            }
            live.from = .lookingAt(math.vec3(0.4, 1.6, -5.4), math.vec3(0, 1.2, 0));
            live.from.fov_y = math.toRadians(45);
            try live.frames(300);
            const picture = try live.shown();
            defer allocator.free(picture);
            var name: [32]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "toon-door-{s}-{t}", .{ light, model }), width, height, &.{picture});
            const house: House = .{ .live = live };
            for (lights, [_][3]f32{ .{ -0.85, 1.2, 0 }, .{ 0.85, 1.2, 0 }, .{ -1.2, 1.2, 0 }, .{ 1.2, 1.2, 0 }, .{ 1.2, 2, 0 } }) |*value, place| value.* = house.lightOf(place, 0, picture);
        }
        for (walls[0], walls[1]) |plain, toon| {
            const said = "beside the door, {s}: a toon wall is at {d:.0}, a plain one at {d:.0}\n";
            lab.say(said, .{ light, toon, plain });
            if (toon < plain + 25) continue;
            std.debug.print(said, .{ light, toon, plain });
            good = false;
        }
    }
    try testing.expect(good);
}

test "light_toon: in a room with a weak lamp of its own a strong one outside tints nothing, and a figure keeps its tone" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Drawn twice, with the lamp in the room alone and with the one outside the open door as well. The walls beside the door are thirty times as
    // bright in that one's light, and when only the share of all lamps told they had pale stains. The ball stands where none of it comes to
    // straight through the door.
    const ball = [3]f32{ -2.2, 0.5, -1.6 };
    var walls: [2][5]f64 = undefined;
    var dark_sides: [2]f64 = undefined;
    for (&walls, &dark_sides, [_]bool{ false, true }) |*lights, *dark_side, outside| {
        const live = try Live.init();
        defer live.deinit();
        try doorRoom(live, 0.5, .toon);
        _ = try live.stand("sphere", Transform.ident.translate(math.vec3(ball[0], ball[1], ball[2])), .{ .base_color = House.colour ++ .{1}, .roughness = 0.9, .model = .toon });
        try lampAt(live, .{ -0.5, 2.4, -3.5 }, 2);
        if (outside) try lampAt(live, .{ 0.6, 2.4, 2.5 }, 25);
        try night(live, .{ 0.006, 0.006, 0.014, 1 });
        const house: House = .{ .live = live };
        live.from = .lookingAt(math.vec3(0.4, 1.6, -5.4), math.vec3(0, 1.2, 0));
        live.from.fov_y = math.toRadians(45);
        try live.frames(300);
        const picture = try live.shown();
        defer allocator.free(picture);
        for (lights, [_][3]f32{ .{ -0.85, 1.2, 0 }, .{ 0.85, 1.2, 0 }, .{ -1.2, 1.2, 0 }, .{ 1.2, 1.2, 0 }, .{ 1.2, 2, 0 } }) |*value, place| value.* = house.lightOf(place, 0, picture);
        // The side of the ball that neither lamp lights.
        live.from = .lookingAt(math.vec3(-2.7, 0.5, -0.25), math.vec3(ball[0], ball[1], ball[2]));
        try live.frames(100);
        const behind = try live.shown();
        defer allocator.free(behind);
        dark_side.* = house.lightOf(ball, 0, behind);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-two-rooms-{}", .{outside}), width, height, &.{ picture, behind });
    }
    var good = true;
    for (walls[0], walls[1]) |alone, both| {
        const said = "a wall in a room with a lamp of its own is at {d:.0}, and with a strong one outside at {d:.0}\n";
        lab.say(said, .{ alone, both });
        // What comes in by the door makes 11 of it.
        if (@abs(both - alone) < 25) continue;
        std.debug.print(said, .{ alone, both });
        good = false;
    }
    const said = "the dark side of a toon ball in there is at {d:.0}, and with the one outside at {d:.0}\n";
    lab.say(said, .{ dark_sides[0], dark_sides[1] });
    errdefer std.debug.print(said, .{ dark_sides[0], dark_sides[1] });
    try testing.expect(good and @abs(dark_sides[1] - dark_sides[0]) < 15 and dark_sides[0] > 30);
}

test "light_toon: lamps at several places outside an open door bring no stains onto a toon wall" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The whole wall with the door in it, seen from within, toon and plain. The one lamp's light comes to where the other one's doesn't, and the
    // wall is as bright as its own lamp is close behind it. Where the way the light comes from counted for too much there were pale stains around
    // the door with two lamps beside it, and with eight around the room where all of them together had more than what gets in.
    // The probes in the doorway see a good part of those eight, and close around the door the wall had a soft pale edge by it. With a weak lamp in
    // the room and three outside there was a pale cloud above the door: the one far to the left passed for the one in the room.
    var good = true;
    for ([_][]const u8{ "beside", "around", "in front of" }) |lamps| {
        var walls: [2][9 * 19]f64 = undefined;
        var edges: [2][34]f64 = undefined;
        for (&walls, &edges, [_]components.MaterialModel{ .pbr, .toon }) |*lights, *edge, model| {
            const live = try Live.init();
            defer live.deinit();
            try doorRoom(live, 0.5, model);
            const own = std.mem.eql(u8, lamps, "in front of");
            if (own) {
                try lampAt(live, .{ 1.5, 2.4, -4.5 }, 3);
                for ([_][2]f32{ .{ 4.24, 1.24 }, .{ 0, 3 }, .{ -4.24, 1.24 } }) |place| try lampAt(live, .{ place[0], 2.4, place[1] }, 12);
            } else if (std.mem.eql(u8, lamps, "around")) try lampsAround(live) else for ([_]f32{ -1.3, 1.3 }) |across| try lampAt(live, .{ across, 2.2, 1.2 }, 12.5);
            try nightWith(live, .{ 0.006, 0.006, 0.014, 1 }, if (own) .high else .medium);
            live.from = .lookingAt(math.vec3(0.4, 1.6, -5.4), math.vec3(0, 1.2, 0));
            live.from.fov_y = math.toRadians(45);
            try live.frames(300);
            const picture = try live.shown();
            defer allocator.free(picture);
            var name: [32]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "toon-door-{s}-{t}", .{ lamps, model }), width, height, &.{picture});
            const house: House = .{ .live = live };
            for (lights, 0..) |*value, number| value.* = house.lightOf(.{ @as(f32, @floatFromInt(number % 19)) * 0.3 - 2.7, @as(f32, @floatFromInt(number / 19)) * 0.3 + 0.2, 0 }, 0, picture);
            // Seven centimetres above the door and to both sides of it, ten apart.
            for (edge, 0..) |*value, number| {
                const along = @as(f32, @floatFromInt(if (number < 10) number else (number - 10) % 12)) * 0.1;
                const place: [3]f32 = if (number < 10) .{ along - 0.45, 2.17, 0 } else .{ if (number < 22) -0.57 else 0.57, 1 + along, 0 };
                value.* = house.pixelOf(place, picture);
            }
        }
        var furthest: f64 = 0;
        var where: usize = 0;
        for (walls[0], walls[1], 0..) |plain, toon, number| {
            // The door itself.
            if (number / 19 < 7 and number % 19 > 6 and number % 19 < 12) continue;
            if (toon - plain < furthest) continue;
            furthest = toon - plain;
            where = number;
        }
        var beside_door: f64 = 0;
        for (edges[0], edges[1]) |plain, toon| beside_door = @max(beside_door, toon - plain);
        const said = "lamps {s} a room with an open door: a toon wall is up to {d:.0} brighter than a plain one, in row {d} at {d}, and right around the door {d:.0}\n";
        lab.say(said, .{ lamps, furthest, where / 19, where % 19, beside_door });
        if (furthest < 20 and beside_door < 12) continue;
        std.debug.print(said, .{ lamps, furthest, where / 19, where % 19, beside_door });
        good = false;
    }
    try testing.expect(good);
}

/// Thin toon things in a wide door at night, the lamp outside and a weak one inside: a blind whose slats go from the light into the dark, twenty-three
/// centimetres apart, where no probe surely sees what is between two of them, and bars that are a pixel or two wide.
const Blind = struct {
    house: House,

    const first = -1.3;
    const apart = 0.23;

    fn init(quality: components.EnvironmentBouncedLight) !Blind {
        const live = try Live.init();
        errdefer live.deinit();
        try doorRoom(live, 1.5, .pbr);
        const red: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.45, 0.4, 1 }, .roughness = 0.95, .model = .toon };
        for (0..12) |number| {
            const across = first + apart * @as(f32, @floatFromInt(number));
            _ = try live.build(.{ across - 0.0025, 1.45, -1.2 }, .{ across + 0.0025, 2.35, 0.3 }, red);
            for ([_]f32{ 0.9, -1.2 }) |deep| _ = try live.build(.{ across - 0.006, 0, deep - 0.006 }, .{ across + 0.006, 1.1, deep + 0.006 }, red);
        }
        try lampAt(live, .{ -3.5, 3, 5 }, 40);
        try lampAt(live, .{ 2, 2.4, -5 }, 0.6);
        try nightWith(live, .{ 0.006, 0.006, 0.014, 1 }, quality);
        return .{ .house = .{ .live = live } };
    }

    /// Two places in it, as large as they are in a picture 1080 pixels high; and slats seen nearly from the side while the camera moves on: four
    /// pixels are half a metre of one there, and those at its far edge have to be of that edge.
    const looks = [_]Look{ .{ .at = .{ -0.4, 1.77, -0.25 }, .frames = 200 }, .{ .at = .{ 0.1, 0.75, -0.2 }, .frames = 30 }, aside(0), aside(1), aside(2), aside(3), aside(4), aside(5) };
    const Look = struct { at: [3]f32, eye: f32 = 0.6, frames: usize };

    fn aside(step: f32) Look {
        return .{ .at = .{ 0.42 - 0.015 * step, 1.9, -0.5 }, .eye = 0.6 - 0.015 * step, .frames = if (step == 0) 30 else 1 };
    }

    fn drawn(self: Blind, look: Look) ![]u8 {
        const live = self.house.live;
        live.from = .lookingAt(math.vec3(look.eye, 1.7, 4), math.vec3(look.at[0], look.at[1], look.at[2]));
        live.from.fov_y = math.toRadians(9);
        try live.frames(look.frames);
        return live.shown();
    }

    /// The largest change of the tone within two centimetres on the slats, up and down and away from the eye, beside their edges and what is before them.
    fn largestStep(self: Blind, picture: []const u8) f64 {
        var largest: f64 = 0;
        for (3..6) |number| {
            const across = first + apart * @as(f32, @floatFromInt(number)) + 0.0025;
            for (0..24) |row| for (0..12) |column| {
                const up = 1.55 + 0.02 * @as(f32, @floatFromInt(row));
                const deep = -0.05 - 0.03 * @as(f32, @floatFromInt(column));
                const here = self.house.pixelOf(.{ across, up, deep }, picture);
                largest = @max(largest, @abs(here - self.house.pixelOf(.{ across, up + 0.02, deep }, picture)));
                largest = @max(largest, @abs(here - self.house.pixelOf(.{ across, up, deep - 0.03 }, picture)));
            };
        }
        return largest;
    }
};

test "light_toon: toon slats and bars have from the picture before the scene what each of their pixels finds alone, and no tone breaks off between two slats" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var pictures: [2][Blind.looks.len][]u8 = undefined;
    var drawn: usize = 0;
    defer for (0..drawn) |number| allocator.free(pictures[number / Blind.looks.len][number % Blind.looks.len]);
    for (&pictures, [_]bool{ false, true }) |*of, before| {
        const blind = try Blind.init(.medium);
        defer blind.house.live.deinit();
        if (!before) blind.house.live.renderer.bounced.toon_texel = 1;
        var step: f64 = 0;
        for (of, Blind.looks, 0..) |*picture, look, number| {
            picture.* = try blind.drawn(look);
            drawn += 1;
            if (number == 0) step = blind.largestStep(picture.*);
        }
        const said = "a toon blind in a door, {s}: the tone changes by {d:.0} within two centimetres\n";
        const how = if (before) "a texel for so many pixels" else "a texel for each pixel";
        lab.say(said, .{ how, step });
        errdefer std.debug.print(said, .{ how, step });
        try testing.expect(step < 25);
        const held = &blind.house.live.renderer.light_picture.?.held[0];
        try testing.expect(held.toon != null and (held.room.?.toon == 1) == !before);
        try lab.showPictures(if (before) "toon-blind-before" else "toon-blind-alone", width, height, of);
    }

    var good = true;
    for (pictures[0], pictures[1], Blind.looks, 0..) |alone, before, look, number| {
        // On an Apple M5 a player sees at the first place what they see on a Radeon, but what each pixel finds alone has the edge of a dark patch a
        // few pixels higher: 160 of them are 13 to 18 off there.
        const far: f64 = if (number == 0) 16 else 12;
        var single: f64 = 0;
        var off: usize = 0;
        var far_off: usize = 0;
        for (0..width * height) |pixel| {
            var most: f64 = 0;
            for (0..3) |lane| most = @max(most, @abs(@as(f64, @floatFromInt(before[pixel * 4 + lane])) - @as(f64, @floatFromInt(alone[pixel * 4 + lane]))));
            single = @max(single, most);
            off += @intFromBool(most > 4);
            far_off += @intFromBool(most > far);
        }
        const said = "the toon blind around {any}: worked out before the scene {d:.0} away from what each pixel finds alone at most, {d} pixels by more than 4 and {d} by more than {d:.0}\n";
        lab.say(said, .{ look.at, single, off, far_off, far });
        // A texel is of 4 x 4 pixels, so a tone that goes from light to dark within a few more is a little softer. But a slat whose far edge has the
        // tone from farther up along it shows a whole column that is off, and the next picture none.
        const fits = off < width * height / 30 and far_off < width * height / 256;
        if (!fits) std.debug.print(said, .{ look.at, single, off, far_off, far });
        good = good and fits;
    }
    try testing.expect(good);
}

test "light_toon: with texels of twelve pixels, as a very large picture has them, toon slats have nearly what each of their pixels finds alone" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const sides = [2]u32{ 1280, 800 };
    const device = try headless.sharedDevice();
    const blind = try Blind.init(.high);
    const live = blind.house.live;
    defer live.deinit();
    const look = Blind.looks[0];
    live.from = .lookingAt(math.vec3(look.eye, 1.7, 4), math.vec3(look.at[0], look.at[1], look.at[2]));
    live.from.fov_y = math.toRadians(20);
    var pictures: [2][]u8 = undefined;
    var drawn: usize = 0;
    defer for (pictures[0..drawn]) |picture| allocator.free(picture);
    for (&pictures, [_]u32{ 1, 12 }) |*picture, wide| {
        live.renderer.bounced.toon_texel = wide;
        picture.* = try headless.renderToPixels(allocator, &live.renderer, device.instance, &live.world, live.from.camera(), sides[0], sides[1], 0, null);
        drawn += 1;
        // The first picture of all has them already: it knows what is in the scene.
        const held = &live.renderer.light_picture.?.held[0];
        try testing.expect(held.toon != null and held.room.?.toon == wide);
    }
    try lab.showPictures("toon-blind-large", sides[0], sides[1], &pictures);
    var off: usize = 0;
    for (0..sides[0] * sides[1]) |pixel| {
        for (pictures[0][pixel * 4 ..][0..3], pictures[1][pixel * 4 ..][0..3]) |alone, large| if (@max(alone, large) - @min(alone, large) > 4) {
            off += 1;
            break;
        };
    }
    const said = "a toon blind with texels of twelve pixels: {d} pixels by more than 4 away from what each finds alone\n";
    lab.say(said, .{off});
    errdefer std.debug.print(said, .{off});
    try testing.expect(off > 0 and off < sides[0] * sides[1] / 30);
}

test "light_toon: only a picture with something toon in it has a pass and room for what such surfaces ask" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    const plain: components.MaterialComponent = .{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 0.95 };
    _ = try live.build(.{ -4, -0.2, -4 }, .{ 4, 0, 4 }, plain);
    try lampAt(live, .{ 0, 2, 1 }, 6);
    try night(live, .{ 0.002, 0.002, 0.004, 1 });
    live.from = .lookingAt(math.vec3(0, 1, -4), math.vec3(0, 0.4, 0));
    try live.frames(4);
    const picture = &live.renderer.light_picture.?;
    const without = live.renderer.bounced.live.?.probes.byteCount();
    try testing.expect(picture.held[0].toon == null and !live.renderer.bounced.toon);
    _ = try live.stand("sphere", Transform.ident.withScale(0.6).translate(math.vec3(0, 0.4, 0)), .{ .base_color = .{ 0.8, 0.4, 0.3, 1 }, .roughness = 0.95, .model = .toon });
    // The first picture with it finds that out.
    try live.frames(2);
    try testing.expect(picture.held[0].toon != null and live.renderer.bounced.toon);
    try testing.expect(live.renderer.bounced.live.?.probes.byteCount() > without);
}

test "light_toon: past_a_door: over a door with a lamp outside no toon wall gets lighter or darker at a stroke for who walks through the room" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What a toon wall asks the probes ends where the finest of them end, and those move on with who walks. Before those ends came in bit by bit
    // the whole wall over the door had another tone within one picture, by 4 of 255.
    const live = try Live.init();
    defer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95, .model = .toon };
    _ = try live.build(.{ -80, -0.3, -80 }, .{ 80, 0, 80 }, .{ .base_color = .{ 0.3, 0.29, 0.26, 1 }, .roughness = 0.95, .model = .toon });
    for ([_][2][3]f32{
        .{ .{ -3.2, 0, -6.2 }, .{ -3, 2.8, 0.2 } }, .{ .{ 3, 0, -6.2 }, .{ 3.2, 2.8, 0.2 } },
        .{ .{ -3, 0, -6.2 }, .{ 3, 2.8, -6 } },     .{ .{ -3.2, 2.8, -6.2 }, .{ 3.2, 3, 0.2 } },
        .{ .{ -3, 0, 0 }, .{ -1.5, 2.8, 0.2 } },    .{ .{ 1.5, 0, 0 }, .{ 3, 2.8, 0.2 } },
        .{ .{ -1.5, 2.1, 0 }, .{ 1.5, 2.8, 0.2 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    for ([_]struct { [3]f32, f32, f32 }{ .{ .{ -3.5, 3, 5 }, 40, 25 }, .{ .{ 2, 2.4, -5 }, 0.6, 6 } }) |lamp| {
        const at, const intensity, const range = lamp;
        const entity = try live.lampAt(at, .{ 1, 0.85, 0.65 }, intensity);
        try live.world.setComponent(entity, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.85, 0.65, 1 }, .intensity = intensity, .range = range });
    }
    try shelf.nightIn(live, .high);
    var over_door: [6][3]f32 = undefined;
    for (&over_door, 0..) |*place, index| place.* = .{ -1.4 + 0.16 * @as(f32, @floatFromInt(index)), 2.3, 0 };
    const has = try shelf.walks(live, .{ 1.9, 1.5, -5.3 }, .{ -1.1, 1.5, -5.3 }, 0, over_door, .{ 1, 0, 0 });
    const said = "a toon wall over a door changes by {d:.1} of 255 at most in a picture and {d:.1} within a tenth of a second, {d:.2} m on the way; {d:.0} to {d:.0}\n";
    const told = .{ has.picture, has.tenth, has.where, has.darkest, has.lightest };
    lab.say(said, told);
    errdefer std.debug.print(said, told);
    try testing.expect(has.picture < 1.5 and has.darkest > 30);
}

test "light_toon: a toon ball that comes back into view has no picture with its tone everywhere" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const house: House = try .init(House.day(.medium));
    const live = house.live;
    defer live.deinit();
    house.look(House.indoors);
    try live.frames(200);
    // A film cuts to a wall with nothing toon before it, and back.
    const wall = House.indoors.seen_from;
    live.from = .lookingAt(math.vec3(wall[0], wall[1], wall[2]), math.vec3(wall[0], wall[1], wall[2] + 1));
    try live.frames(5);
    try testing.expect(!live.renderer.pipeline.drew_toon and live.renderer.bounced.toon);
    house.look(House.indoors);
    var tones: [2]f64 = undefined;
    for (&tones, [_]usize{ 1, 9 }) |*tone, more| {
        try live.frames(more);
        const picture = try live.shown();
        defer allocator.free(picture);
        tone.* = house.lightOf(House.indoors.toon, 0, picture);
    }
    errdefer std.debug.print("a toon ball in a closed room is at {d:.0} in the first picture after a cut back to it, and at {d:.0} in the tenth\n", .{ tones[0], tones[1] });
    // With its tone everywhere it is at 109.
    try testing.expect(@abs(tones[0] - tones[1]) < 4 and tones[1] < 40);
}

test "light_toon: without perspective a toon floor beside a dark house has its tone at the picture's edge as in its middle, and a film on it too" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What a toon surface asks is a step nearer to the eye. Without perspective that is back along the view and not towards the camera: from
    // straight above that would be a step aside, into the house that stands between the floor and the middle of the picture. A solid floor has
    // the answer from a picture of its own, and what blends asks for itself (`toon_see` in pbr.wgsl).
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    const apart = 4.5;
    var good = true;
    for ([_]bool{ false, true }) |blends| {
        const live = try Live.init();
        defer live.deinit();
        var floor: components.MaterialComponent = .{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 0.95 };
        if (!blends) floor.model = .toon;
        _ = try live.build(.{ -30, -0.3, -30 }, .{ 30, 0, 30 }, floor);
        if (blends) _ = try live.build(.{ -30, 0.01, -30 }, .{ 30, 0.02, 30 }, .{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 0.95, .model = .toon, .alpha = 0.95 });
        // Two houses with thin walls and no window, the same to the sun, which comes from the left: the floor to the right of each is in its shadow.
        for ([_]f32{ -apart, apart }) |x| {
            for ([_][2][3]f32{
                .{ .{ -1.2, 0, -1.5 }, .{ -1.14, 1.8, 1.5 } },  .{ .{ 1.14, 0, -1.5 }, .{ 1.2, 1.8, 1.5 } },
                .{ .{ -1.14, 0, -1.5 }, .{ 1.14, 1.8, -1.3 } }, .{ .{ -1.14, 0, 1.3 }, .{ 1.14, 1.8, 1.5 } },
                .{ .{ -1.2, 1.8, -1.5 }, .{ 1.2, 2, 1.5 } },
            }) |box| _ = try live.build(.{ box[0][0] + x, box[0][1], box[0][2] }, .{ box[1][0] + x, box[1][1], box[1][2] }, plaster);
        }
        const sun = try live.world.createEntity();
        try live.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3(-0.77, -0.64, 0), math.toRadians(90)));
        try live.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 3 });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, House.day(.medium));
        live.from = .lookingAt(math.vec3(0, 3, 0), math.vec3(0, 0, 0));
        live.from.up = math.vec3(0, 0, -1);
        live.from.mode = .orthographic;
        live.from.ortho_size = 5;
        try live.frames(200);
        const picture = try live.shown();
        defer allocator.free(picture);
        try lab.showPictures(if (blends) "toon film, without perspective" else "toon, without perspective", width, height, &.{picture});
        const metre = @as(f32, height) / 10;
        var tones: [2]f64 = @splat(0);
        for (&tones, [_]f32{ -apart, apart }) |*tone, x| {
            const left: usize = @intFromFloat(@as(f32, width) / 2 + (x + 1.2) * metre);
            for (height / 2 - 6..height / 2 + 6) |row| for (left + 1..left + 4) |column| for (picture[(row * width + column) * 4 ..][0..3]) |value| {
                tone.* += @as(f64, @floatFromInt(value)) / (12 * 3 * 3);
            };
        }
        const said = "a toon {s} beside a dark house, without perspective: {d:.1} at the left edge and {d:.1} at the right one\n";
        const told = .{ if (blends) "film" else "floor", tones[0], tones[1] };
        lab.say(said, told);
        // As light as its tone makes it: with none at all both sides would be the same as well.
        if (@abs(tones[0] - tones[1]) < 3 and tones[0] > 150) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_toon: a level can leave the tone where no light gets to as well, without a pass and room for what it would ask" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const house: House = try .init(House.day(.medium));
    const live = house.live;
    defer live.deinit();
    house.look(House.indoors);
    var tones: [2]f64 = undefined;
    for (&tones, [_]bool{ false, true }) |*tone, follows| {
        live.renderer.bounced.toon_follows = follows;
        try live.frames(200);
        const picture = try live.shown();
        defer allocator.free(picture);
        tone.* = house.lightOf(House.indoors.toon, 0, picture);
        try testing.expectEqual(follows, live.renderer.light_picture.?.held[0].toon != null);
    }
    errdefer std.debug.print("a toon ball in a closed room is at {d:.0} at a level that leaves the tone, and at {d:.0} at one that takes it away\n", .{ tones[0], tones[1] });
    // Half of the sun's light in the tint, over pi, as without bounced light.
    try testing.expect(tones[0] > 90 and tones[1] < 40);
}

test "light_toon: lamps all around a closed room tint nothing in it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The room has a weak lamp of its own, and none of the light of the eight around it gets in. From where the little comes that does get
    // round, some of them stand behind the room's own, and the figure glowed by those.
    const ball = [3]f32{ -0.8, 0.5, -2.6 };
    var dark_sides: [2]f64 = undefined;
    for (&dark_sides, [_]bool{ false, true }) |*dark_side, outside| {
        const live = try Live.init();
        defer live.deinit();
        try doorRoom(live, 0.5, .pbr);
        _ = try live.build(.{ -0.5, 0, 0 }, .{ 0.5, 2.1, 0.2 }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
        _ = try live.stand("sphere", Transform.ident.translate(math.vec3(ball[0], ball[1], ball[2])), .{ .base_color = House.colour ++ .{1}, .roughness = 0.9, .model = .toon });
        try lampAt(live, .{ 0.5, 2.4, -3.5 }, 3);
        if (outside) try lampsAround(live);
        try night(live, .{ 0.004, 0.004, 0.009, 1 });
        live.from = .lookingAt(math.vec3(-2.3, 0.7, -0.9), math.vec3(ball[0], ball[1], ball[2]));
        live.from.fov_y = math.toRadians(70);
        try live.frames(220);
        const picture = try live.shown();
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-lamps-around-{}", .{outside}), width, height, &.{picture});
        const house: House = .{ .live = live };
        dark_side.* = house.lightOf(ball, 0, picture);
    }
    const said = "the dark side of a toon ball in a closed room is at {d:.0}, and with eight lamps around the room at {d:.0}\n";
    lab.say(said, .{ dark_sides[0], dark_sides[1] });
    errdefer std.debug.print(said, .{ dark_sides[0], dark_sides[1] });
    try testing.expect(dark_sides[0] > 40 and @abs(dark_sides[1] - dark_sides[0]) < 15);
}

test "light_toon: beside a sunlit patch the tone of a toon floor comes back softly" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The sun comes in by the door, and close beside its patch a toon floor has its tone again. One probe there is far brighter than the next,
    // so that the whole change lay between two of them within a hand's breadth: a pale strip with an edge.
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        var floors: [2][2][13]f64 = undefined;
        for (&floors, [_]components.MaterialModel{ .pbr, .toon }) |*floor, model| {
            const live = try Live.init();
            defer live.deinit();
            try doorRoom(live, 0.8, model);
            try House.shine(live, House.day(quality));
            live.from = .lookingAt(math.vec3(0, 2.7, -1.2), math.vec3(0, 0, -1.21));
            live.from.fov_y = math.toRadians(40);
            try live.frames(300);
            const picture = try live.shown();
            defer allocator.free(picture);
            var name: [32]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "toon-edge-{t}-{t}", .{ quality, model }), width, height, &.{picture});
            const house: House = .{ .live = live };
            // To both sides, from 7 centimetres beside the patch on, every 4.
            for (floor, [_]f32{ 1, -1 }) |*side, way| for (side, 0..) |*value, step| {
                value.* = house.lightOf(.{ way * (0.87 + 0.04 * @as(f32, @floatFromInt(step))), 0, -0.9 }, 0, picture);
            };
        }
        var near: f64 = 0;
        var far: f64 = 0;
        var steepest: f64 = 0;
        for (floors[0], floors[1]) |plain, toon| {
            near = @max(near, toon[0] - plain[0]);
            far = @max(far, toon[12] - plain[12]);
            for (0..12) |step| steepest = @max(steepest, (toon[step] - plain[step]) - (toon[step + 1] - plain[step + 1]));
        }
        const said = "beside the patch, {t}: a toon floor is {d:.0} over a plain one at the edge, {d:.0} half a metre on, and loses {d:.1} at the most within 4\n";
        lab.say(said, .{ quality, near, far, steepest });
        if (near > 15 and far < 8 and steepest < 22) continue;
        std.debug.print(said, .{ quality, near, far, steepest });
        good = false;
    }
    try testing.expect(good);
}

test "light_toon: far away a toon ball in a doorway keeps one tone" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Fifteen metres from the eye the probes stand two metres apart at `low`: of the eight around the ball some are in the dark house, others in the
    // open shade before it, and hardly one surely sees it. It had dark and light bands with an edge.
    const live = try Live.init();
    defer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    _ = try live.build(.{ -40, -0.3, -40 }, .{ 40, 0, 40 }, .{ .base_color = .{ 0.45, 0.43, 0.38, 1 }, .roughness = 0.95 });
    for ([_][2][3]f32{
        .{ .{ -4, 0, 6 }, .{ 4, 3, 6.2 } },      .{ .{ -4, 0, 0 }, .{ -3.8, 3, 6 } },   .{ .{ 3.8, 0, 0 }, .{ 4, 3, 6 } },        .{ .{ -4, 3, 0 }, .{ 4, 3.2, 6.2 } },
        .{ .{ -3.8, 0, 0 }, .{ -0.5, 3, 0.2 } }, .{ .{ 1.4, 0, 0 }, .{ 3.8, 3, 0.2 } }, .{ .{ -0.5, 2.1, 0 }, .{ 1.4, 3, 0.2 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    const ball = [3]f32{ 0, 0.35, 0.1 };
    _ = try live.stand("sphere", Transform.ident.withScale(0.7).translate(math.vec3(ball[0], ball[1], ball[2])), .{ .base_color = .{ 0.8, 0.45, 0.4, 1 }, .roughness = 0.9, .model = .toon });
    try House.shine(live, House.day(.low));
    live.from = .lookingAt(math.vec3(0.45, 1.5, -14.9), math.vec3(ball[0], ball[1], ball[2]));
    live.from.fov_y = math.toRadians(5.7);
    try live.frames(300);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures("toon-far", width, height, &.{picture});
    const house: House = .{ .live = live };
    var darkest: f64 = 255;
    var brightest: f64 = 0;
    for ([_]f32{ -0.24, -0.16, -0.08, 0, 0.08, 0.16, 0.24 }) |up| {
        const light = house.lightOf(ball, up, picture);
        darkest = @min(darkest, light);
        brightest = @max(brightest, light);
    }
    const said = "toon in a doorway far away: {d:.0} at the darkest, {d:.0} at the brightest\n";
    lab.say(said, .{ darkest, brightest });
    errdefer std.debug.print(said, .{ darkest, brightest });
    try testing.expect(brightest > 100 and darkest > 0.85 * brightest);
}

test "light_toon: far away in a shut hall a toon wall stays dark" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Twenty metres from the eye only the third grid of probes knows the place. Who asks but the finest two finds nobody who can tell, and the wall
    // had its tone everywhere. Direct3D 12's FXC may lose the question that leads to the third one (`toon_ask`).
    const live = try Live.init();
    defer live.deinit();
    const toon: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95, .model = .toon };
    for ([_][2][3]f32{
        .{ .{ -40, -0.3, -40 }, .{ 40, 0, 40 } },   .{ .{ -7.5, 8, -30.5 }, .{ 7.5, 8.5, 10.5 } },
        .{ .{ -7.5, 0, -30 }, .{ -7, 8, 10 } },     .{ .{ 7, 0, -30 }, .{ 7.5, 8, 10 } },
        .{ .{ -7.5, 0, -30.5 }, .{ 7.5, 8, -30 } }, .{ .{ -7.5, 0, 10 }, .{ 7.5, 8, 10.5 } },
    }) |box| _ = try live.build(box[0], box[1], toon);
    try House.shine(live, House.day(.low));
    live.from = .lookingAt(math.vec3(0, 3, -8), math.vec3(0, 3, -30));
    live.from.fov_y = math.toRadians(12);
    try live.frames(200);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures("toon-far-dark", width, height, &.{picture});
    var tone: f64 = 0;
    for (0..width * height) |pixel| for (picture[pixel * 4 ..][0..3]) |value| {
        tone += @as(f64, @floatFromInt(value)) / (width * height * 3);
    };
    lab.say("the end wall of a shut hall, 22 m away: {d:.1}\n", .{tone});
    errdefer std.debug.print("the end wall of a shut hall, 22 m away, is at {d:.1} of 255\n", .{tone});
    try testing.expect(tone < 15);
}

test "light_toon: a toon ball in the light of a lamp keeps its tone up to a metre from the dark behind a wall, and loses it evenly closer by" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The shadow of the wall ends 0.9 metres to the side of it there. The probes close to that see less of the lamp, and the tone goes by how much. Where
    // it began too late, at a share of 42 hundredths, and was whole at 50, balls well in the light had a dark side with an edge: the light fell by 4.7 of 255
    // within a fifth of the radius, and by 2.5 it does now.
    const live = try Live.init();
    defer live.deinit();
    _ = try live.build(.{ -20, -0.3, -20 }, .{ 20, 0, 20 }, .{ .base_color = .{ 0.3, 0.29, 0.26, 1 }, .roughness = 0.95 });
    _ = try live.build(.{ -6, 0, -0.1 }, .{ 0, 2.8, 0.1 }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
    const places = [_]f32{ 1.2, 1.9, 2.5 };
    for (places) |across| {
        _ = try live.stand("sphere", Transform.ident.withScale(0.34).translate(math.vec3(across, 0.6, -1.5)), .{ .base_color = .{ 0.8, 0.45, 0.4, 1 }, .roughness = 0.95, .model = .toon });
    }
    try lampAt(live, .{ -1.5, 2.2, 2.5 }, 12);
    try night(live, .{ 0.006, 0.006, 0.014, 1 });
    var good = true;
    for (places, [_]f64{ 0.3, 1, 1.6 }, [_]usize{ 300, 60, 60 }) |across, beside, frames| {
        const ball = [3]f32{ across, 0.6, -1.5 };
        live.from = .lookingAt(math.vec3(ball[0], ball[1], -7), math.vec3(ball[0], ball[1], ball[2]));
        live.from.fov_y = math.toRadians(6);
        try live.frames(frames);
        const picture = try live.shown();
        defer allocator.free(picture);
        var name: [40]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-corner-of-wall-{d:.1}", .{across}), width, height, &.{picture});
        const house: House = .{ .live = live };
        // From its rim away from the wall to past its middle, a tenth of its radius at a time.
        var lights: [15]f64 = undefined;
        for (&lights, 0..) |*light, step| light.* = house.lightOf(.{ ball[0] + 0.17 * (0.9 - 0.1 * @as(f32, @floatFromInt(step))), ball[1], ball[2] }, 0, picture);
        var fall: f64 = 0;
        for (lights[0 .. lights.len - 2], lights[2..]) |light, farther| fall = @max(fall, @abs(light - farther));
        const darkest = std.mem.min(f64, &lights);
        const brightest = std.mem.max(f64, &lights);
        const said = "a toon ball in the light {d:.1} metres from the dark behind a wall is between {d:.0} and {d:.0} on its shadow side, and falls by {d:.1} within a fifth of its radius\n";
        lab.say(said, .{ beside, darkest, brightest, fall });
        const keeps = brightest > 25 and darkest > 0.7 * brightest;
        if ((beside < 1 or keeps) and fall < 3.5) continue;
        std.debug.print(said, .{ beside, darkest, brightest, fall });
        good = false;
    }
    try testing.expect(good);
}

/// A room six metres wide with an open door towards the sun, `half` a door's width to each side of the middle.
fn doorRoom(live: *Live, half: f32, model: components.MaterialModel) !void {
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95, .model = model };
    _ = try live.build(.{ -30, -0.3, -30 }, .{ 30, 0, 30 }, .{ .base_color = .{ 0.45, 0.43, 0.38, 1 }, .roughness = 0.95, .model = model });
    for ([_][2][3]f32{
        .{ .{ -3.2, 0, -6.2 }, .{ -3, 2.8, 0.2 } },   .{ .{ 3, 0, -6.2 }, .{ 3.2, 2.8, 0.2 } }, .{ .{ -3, 0, -6.2 }, .{ 3, 2.8, -6 } },
        .{ .{ -3.2, 2.8, -6.2 }, .{ 3.2, 3, 0.2 } },  .{ .{ -3, 0, 0 }, .{ -half, 2.8, 0.2 } }, .{ .{ half, 0, 0 }, .{ 3, 2.8, 0.2 } },
        .{ .{ -half, 2.1, 0 }, .{ half, 2.8, 0.2 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
}

fn lampAt(live: *Live, place: [3]f32, intensity: f32) !void {
    const lamp = try live.world.createEntity();
    try live.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(place[0], place[1], place[2])));
    try live.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.85, 0.65, 1 }, .intensity = intensity, .range = 14 });
}

/// The light of one lamp from `count` in the same place.
fn lampsAt(live: *Live, place: [3]f32, intensity: f32, count: u32) !void {
    for (0..count) |_| try lampAt(live, place, intensity / @as(f32, @floatFromInt(count)));
}

/// Eight strong lamps in a ring around `doorRoom`.
fn lampsAround(live: *Live) !void {
    for (0..8) |number| {
        const angle = @as(f32, @floatFromInt(number)) * std.math.pi / 4.0;
        try lampAt(live, .{ 6 * @cos(angle), 2.4, -3 + 6 * @sin(angle) }, 12);
    }
}

fn night(live: *Live, colour: [4]f32) !void {
    try nightWith(live, colour, .medium);
}

fn nightWith(live: *Live, colour: [4]f32, quality: @FieldType(components.Environment, "bounced_light")) !void {
    const sky = try live.world.createEntity();
    try live.world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = colour, .bounced_light = quality });
}

/// A lamp at night, a plain ball and a toon one, seen from the side the lamp doesn't light.
const Dark = struct {
    house: House,

    const plain = [3]f32{ -0.6, 0.5, 0 };
    const toon = [3]f32{ 0.6, 0.5, 0 };

    fn init(lamp: [3]f32, intensity: f32, lamps: u32, sky: [4]f32) !Dark {
        const live = try Live.init();
        errdefer live.deinit();
        _ = try live.build(.{ -18, -0.3, -18 }, .{ 18, 0, 18 }, .{ .base_color = .{ 0.08, 0.08, 0.08, 1 }, .roughness = 0.95 });
        for ([_][3]f32{ plain, toon }, [_]components.MaterialModel{ .pbr, .toon }) |place, model| {
            _ = try live.stand("sphere", Transform.ident.translate(math.vec3(place[0], place[1], place[2])), .{ .base_color = .{ 0.8, 0.45, 0.4, 1 }, .roughness = 0.9, .model = model });
        }
        try lampsAt(live, lamp, intensity, lamps);
        try night(live, sky);
        live.from = .lookingAt(math.vec3(0, 0.9, 3.2), math.vec3(0, 0.45, 0));
        live.from.fov_y = math.toRadians(40);
        return .{ .house = .{ .live = live } };
    }
};

test "light_toon: close to a lamp a toon ball has no dark spot where its own shadow lies" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The bright ground close under the lamp is in the ball's shadow there. When each place counted by its light, part of that side was dark.
    const dark: Dark = try .init(.{ 0, 1.2, -0.55 }, 2, 1, .{ 0.002, 0.002, 0.004, 1 });
    const live = dark.house.live;
    defer live.deinit();
    try live.frames(300);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures("toon-close", width, height, &.{picture});
    const middle = dark.house.lightOf(Dark.toon, 0, picture);
    var darkest: f64 = 255;
    for (0..9) |step| darkest = @min(darkest, dark.house.lightOf(.{ Dark.toon[0] + 0.05 * @as(f32, @floatFromInt(step)), 0.5, 0 }, -0.05, picture));
    const said = "toon close to a lamp: its middle {d:.0}, {d:.0} at the darkest\n";
    lab.say(said, .{ middle, darkest });
    errdefer std.debug.print(said, .{ middle, darkest });
    try testing.expect(middle > 30 and darkest > 0.8 * middle);
}

test "light_toon: a weak lamp on the other side makes no place of a toon ball darker" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Both lamps reach the ball. In its own shadow only the weak one's light is around, so the strong one seemed not to arrive there: a dark spot.
    // It shows most while the probes still learn, so this looks early.
    var balls: [2][7 * 7]f64 = undefined;
    for (&balls, [_]bool{ false, true }) |*lights, both| {
        const dark: Dark = try .init(.{ -0.6, 1.3, -1 }, 9, 1, .{ 0.002, 0.002, 0.004, 1 });
        const live = dark.house.live;
        defer live.deinit();
        if (both) try lampAt(live, .{ 2.4, 1.6, 0.8 }, 1.8);
        try live.frames(60);
        const picture = try live.shown();
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-second-lamp-{}", .{both}), width, height, &.{picture});
        for (lights, 0..) |*light, number| {
            const across = (@as(f32, @floatFromInt(number % 7)) - 3) * 0.1;
            light.* = dark.house.lightOf(.{ Dark.toon[0] + across, Dark.toon[1], Dark.toon[2] }, (@as(f32, @floatFromInt(number / 7)) - 3) * 0.1, picture);
        }
    }
    var most: f64 = 0;
    var where: usize = 0;
    for (balls[0], balls[1], 0..) |alone, both, number| if (alone - both > most) {
        most = alone - both;
        where = number;
    };
    const said = "with a weak lamp on the other side a toon ball is up to {d:.0} darker, there at {d:.0} and not {d:.0}\n";
    lab.say(said, .{ most, balls[1][where], balls[0][where] });
    errdefer std.debug.print(said, .{ most, balls[1][where], balls[0][where] });
    try testing.expect(most < 8);
}

test "light_toon: a lamp behind a house doesn't tint a toon ball on this side of it, under a clear night sky as well" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    // One lamp, and the same light from two and from four, as beside the door.
    for ([_]u32{ 1, 2, 4 }) |lamps| {
        const dark: Dark = try .init(.{ 0, 3.2, -4.5 }, 30, lamps, .{ 0.012, 0.012, 0.025, 1 });
        const live = dark.house.live;
        defer live.deinit();
        _ = try live.build(.{ -5, 0, -2.65 }, .{ 5, 4, -2.35 }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
        try live.frames(300);
        const picture = try live.shown();
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "toon-behind-{d}", .{lamps}), width, height, &.{picture});
        const plain, const toon = .{ dark.house.lightOf(Dark.plain, 0, picture), dark.house.lightOf(Dark.toon, 0, picture) };
        const said = "behind a house with {d} lamps a toon ball is at {d:.0}, a plain one at {d:.0}\n";
        lab.say(said, .{ lamps, toon, plain });
        if (@abs(toon - plain) < 12) continue;
        std.debug.print(said, .{ lamps, toon, plain });
        good = false;
    }
    try testing.expect(good);
}

test "light_toon: without bounced light a toon ball behind a wall shows the half of the sun's light it always kept" {
    const house: House = try .init(.{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .ambient_intensity = 0, .reflection_intensity = 0, .bounced_light = .off });
    const live = house.live;
    defer live.deinit();
    const eye = try live.world.createEntity();
    try live.world.setComponent(eye, Transform, Transform.ident);
    try live.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try live.world.setComponent(eye, components.PostProcess, .{ .tonemap = .none });
    const tint = (components.MaterialComponent{}).shadow_tint;
    for ([_]House.Pair{ House.indoors, House.shaded }) |pair| {
        house.look(pair);
        try live.frames(2);
        const picture = try live.shown();
        defer allocator.free(picture);
        // Not a value of a finished game's picture may change, so by hand: colour x tint x half of the light, over pi.
        for (house.colourOf(pair.toon, 0, picture), House.colour, House.sunlight, 0..) |shown, colour, light, lane| {
            const wanted = 255 * std.math.pow(f64, @as(f64, colour) * tint[lane] * 0.5 * light / std.math.pi, 1.0 / 2.2);
            lab.say("off: {d:.2} where {d:.2} is right\n", .{ shown, wanted });
            try testing.expectApproxEqAbs(wanted, shown, 1.01);
        }
        try testing.expect(house.lightOf(pair.plain, 0, picture) < 1);
    }
}
