//! Under a table the lamp over it doesn't shine, and beside it it does. The probes stand farther apart than a table is wide: one in its
//! shade counts for places in plain sight of the lamp as well (docs/RENDERING.md → "What a surface asks").
const std = @import("std");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Live = @import("light_follow_tests.zig").Live;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const width = 480;
const height = 270;

const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
const glows: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.9, 0.75, 1 }, .emissive_strength = 12 };

/// A table of 1.4 by 0.8 metres on the floor. One of its legs stands where a column of probes does.
fn table(live: *Live) !void {
    _ = try live.build(.{ 0.2, 0.72, -1.3 }, .{ 1.6, 0.76, -0.5 }, wood);
    for ([_]f32{ 0.28, 1.52 }) |x| for ([_]f32{ -1.22, -0.58 }) |z| {
        _ = try live.build(.{ x - 0.03, 0, z - 0.03 }, .{ x + 0.03, 0.72, z + 0.03 }, wood);
    };
}

/// Somebody who looks there, at night, with as much light from the probes as that quality has.
fn look(live: *Live, quality: components.EnvironmentBouncedLight) !void {
    const eye = try live.world.createEntity();
    try live.world.setComponent(eye, Transform, Transform.ident);
    try live.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try live.world.setComponent(eye, components.PostProcess, .{ .exposure = 1.1, .fxaa = true });
    const sky = try live.world.createEntity();
    try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0, 0, 0, 1 }, .horizon_color = .{ 0, 0, 0, 1 }, .ground_color = .{ 0, 0, 0, 1 }, .bounced_light = quality });
    const device = try headless.sharedDevice();
    live.target.deinit();
    live.target = try .create(device.device, width, height);
}

/// A room of 4.8 by 8 metres in the evening with a table beside its right wall, and a lamp that glows, its lower side at such a height over
/// the table's far left corner. Its light falls past that side, and the table's shade ends a hand's breadth before the wall.
fn room(lamp_at: f32) !struct { *Live, Entity } {
    return roomWith(lamp_at, .table);
}

/// Or with a chest instead that has a probe beside its corner, and the lamp lower and farther aside: its light falls past the other side.
fn roomWith(lamp_at: f32, what: enum { table, chest }) !struct { *Live, Entity } {
    const live = try Live.init();
    errdefer live.deinit();
    _ = try live.build(.{ -2.6, -0.3, -4.7 }, .{ 2.6, 0, 3.7 }, .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 });
    for ([_][2][3]f32{
        .{ .{ -2.6, 2.6, -4.7 }, .{ 2.6, 2.9, 3.7 } }, .{ .{ -2.6, 0, -4.7 }, .{ -2.4, 2.6, 3.7 } }, .{ .{ 2.4, 0, -4.7 }, .{ 2.6, 2.6, 3.7 } },
        .{ .{ -2.4, 0, -4.7 }, .{ 2.4, 2.6, -4.5 } },  .{ .{ -2.4, 0, 3.5 }, .{ 2.4, 2.6, 3.7 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    const aside: [2]f32 = if (what == .chest) .{ 0.3, 0.65 } else .{ 0, 0 };
    const lamp = try live.build(.{ aside[0] - 0.1, lamp_at, aside[1] - 1.7 }, .{ aside[0] + 0.5, lamp_at + 0.02, aside[1] - 1.1 }, glows);
    switch (what) {
        .table => try table(live),
        .chest => _ = try live.build(.{ -1.05, 0, -1.75 }, .{ -0.15, 0.6, -1.15 }, wood),
    }
    try look(live, .medium);
    return .{ live, lamp };
}

/// What somebody sees who stands at `from`, once the light has come to rest.
fn seenFrom(live: *Live, from: [3]f32, at: [3]f32) ![]u8 {
    live.from = .lookingAt(math.vec3(from[0], from[1], from[2]), math.vec3(at[0], at[1], at[2]));
    live.from.fov_y = math.toRadians(60);
    try live.frames(400);
    return live.shown();
}

/// How light a place of the room is in that picture: the mean of three by three pixels.
fn lightAt(live: *const Live, picture: []const u8, place: [3]f32) f64 {
    const seen = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / height));
    const at = zm.mul(math.vec4(place[0], place[1], place[2], 1), seen);
    const left: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width - 1);
    const top: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height - 1);
    var sum: f64 = 0;
    for (top..top + 3) |row| for (left..left + 3) |column| for (picture[(row * width + column) * 4 ..][0..3]) |lane| {
        sum += @floatFromInt(lane);
    };
    return sum / (3 * 3 * 3);
}

test "light_table: at the foot of a table's leg no fan of light lies on the floor, and under the table it is dark" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One of the probes stands right in the leg and is moved out of it to the side under the table. It made the floor around as dark as it is
    // under there, down to 80 of 255, and only behind the leg, where it doesn't see the floor, that had its own light: a fan of 138.
    const live, _ = try room(2.58);
    defer live.deinit();
    const picture = try seenFrom(live, .{ 0.2, 1.65, -2.9 }, .{ 0.28, 0.1, -1.22 });
    defer allocator.free(picture);
    var around: [9]f64 = undefined;
    for (&around, 0..) |*light, number| {
        const turned = math.toRadians(@as(f32, @floatFromInt(number)) * 15 - 60);
        light.* = lightAt(live, picture, .{ 0.28 + 0.4 * @sin(turned), 0, -1.22 - 0.4 * @cos(turned) });
    }
    const under = lightAt(live, picture, .{ 0.9, 0, -0.9 });
    lab.say("a table's leg: around its foot {any}, under the table {d:.1}\n", .{ around, under });
    errdefer std.debug.print("around the foot of a table's leg the floor has {any} of 255, and under the table {d:.1}\n", .{ around, under });
    const least = std.mem.min(f64, &around);
    try testing.expect(least > 90);
    try testing.expect(std.mem.max(f64, &around) - least <= 30);
    try testing.expect(under <= 0.5 * least);
}

test "light_table: the wall behind a table has no dark spot where the lamp shines on it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The two probes before that wall stand in the table's shade, and the wall doesn't: low down it had 70 of 255 instead of 113.
    const live, _ = try room(2.58);
    defer live.deinit();
    const picture = try seenFrom(live, .{ 0.6, 1.65, -3.2 }, .{ 2.1, 0.35, -1 });
    defer allocator.free(picture);
    var up: [6]f64 = undefined;
    for (&up, 0..) |*light, number| light.* = lightAt(live, picture, .{ 2.4, 0.15 + 0.15 * @as(f32, @floatFromInt(number)), -0.9 });
    lab.say("the wall behind a table, from 15 to 90 centimetres up: {any}\n", .{up});
    errdefer std.debug.print("from 15 to 90 centimetres up the wall behind a table has {any} of 255\n", .{up});
    try testing.expect(std.mem.min(f64, &up) >= 0.7 * std.mem.max(f64, &up));
}

test "light_table: beside a chest its shade lies on the floor" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What stands before the probe beside a chest is its side. Taken for a table's top, which ends there, it kept no light away: the floor in
    // its shade had 121 of 255 instead of 102.
    const live, _ = try roomWith(2.2, .chest);
    defer live.deinit();
    const picture = try seenFrom(live, .{ -1.8, 1.65, 0.6 }, .{ -1.3, 0.2, -1.2 });
    defer allocator.free(picture);
    const shade = lightAt(live, picture, .{ -1.3, 0, -1.2 });
    const open = lightAt(live, picture, .{ -1.8, 0, -0.9 });
    lab.say("beside a chest the floor has {d:.1}, and in the open {d:.1}\n", .{ shade, open });
    errdefer std.debug.print("in the shade of a chest the floor has {d:.1} of 255, and in the open {d:.1}\n", .{ shade, open });
    try testing.expect(open > 90);
    try testing.expect(shade <= 0.92 * open);
}

/// How light the lightest square of a dark room under a lit one is, of 255, in two views: with a table in it, and `thick` metres of floor between the two. `boards`: three
/// boards hang close under its ceiling as well, with 5, 12 and 19 centimetres of air over them and 30 to the wall, and a tall bookcase stands there.
fn darkRoom(quality: components.EnvironmentBouncedLight, thick: f32, boards: bool) ![2]f64 {
    const live = try Live.init();
    defer live.deinit();
    for ([_][2][3]f32{
        .{ .{ -3.2, -0.2, -3.2 }, .{ 3.2, 0, 3.2 } }, .{ .{ -3.2, 2.5, -3.2 }, .{ 3.2, 2.5 + thick, 3.2 } }, .{ .{ -3.2, 5.1, -3.2 }, .{ 3.2, 5.3, 3.2 } },
        .{ .{ -3.2, 0, -3.2 }, .{ -3, 5.1, 3.2 } },   .{ .{ 3, 0, -3.2 }, .{ 3.2, 5.1, 3.2 } },              .{ .{ -3, 0, -3.2 }, .{ 3, 5.1, -3 } },
        .{ .{ -3, 0, 3 }, .{ 3, 5.1, 3.2 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    _ = try live.build(.{ -0.1, 5, -1 }, .{ 0.5, 5.02, -0.4 }, glows);
    if (boards) for ([_][2][3]f32{
        .{ .{ -2.9, 2.42, -2.7 }, .{ -1.9, 2.45, -2.1 } }, .{ .{ -1.6, 2.35, -2.7 }, .{ -0.6, 2.38, -2.1 } },
        .{ .{ -0.3, 2.28, -2.7 }, .{ 0.7, 2.31, -2.1 } },  .{ .{ 1.1, 0, -2.7 }, .{ 2.1, 2.4, -2.35 } },
    }) |box| {
        _ = try live.build(box[0], box[1], wood);
    };
    try table(live);
    try look(live, quality);
    var lightest: [2]f64 = undefined;
    for ([_][2][3]f32{ .{ .{ -2.6, 1.65, 2.6 }, .{ 0.8, 0.6, -1.4 } }, .{ .{ 0, 0.5, 2.6 }, .{ 0, 2.4, -1.5 } } }, &lightest) |view, *most| {
        const picture = try seenFrom(live, view[0], view[1]);
        defer allocator.free(picture);
        most.* = std.mem.max(f64, &squaresOf(picture));
        lab.say("a dark room under a lit one, {t}, {d} cm between, boards {}: {d:.2} in the lightest square\n", .{ quality, thick * 100, boards, most.* });
    }
    return lightest;
}

test "light_table: a dark room under a lit one stays dark, with a table in it and without a gap in the floor between" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The probe a step above one of the lower room's stands in the upper one. What light a table keeps from a probe knows that one, and what
    // a floor keeps from it as well: up to 50 of 255 came through.
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| for ([_]f32{ 0.02, 0.1 }) |thick| {
        const lightest = try darkRoom(quality, thick, false);
        errdefer std.debug.print("{t}: the dark room under a lit one has {d:.2} and {d:.2} of 255 in its lightest squares, with {d} cm between the two\n", .{ quality, lightest[0], lightest[1], thick * 100 });
        for (lightest) |most| try testing.expect(most < 3);
    };
}

test "light_table: dark_boards: under a lit room it stays dark by a board close under the ceiling and by a tall bookcase" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Off the wall they leave a gap there as a desk does under a window. With a rule for that one that took them for the same the wall behind them
    // had up to 194 of 255 at `high`, whatever was between the two rooms.
    for ([_]struct { quality: components.EnvironmentBouncedLight, thick: f32, limit: f64 }{
        // To probes a metre apart a floor of 2 centimetres isn't tight: right by a board the wall has up to 12, with that rule and without.
        .{ .quality = .low, .thick = 0.02, .limit = 15 },
        .{ .quality = .low, .thick = 0.1, .limit = 3 },
        .{ .quality = .medium, .thick = 0.02, .limit = 3 },
        .{ .quality = .medium, .thick = 0.1, .limit = 3 },
        // Beside the lowest board there is a faint spot of 4, with that rule and without, and as light through a floor of 10 centimetres.
        .{ .quality = .high, .thick = 0.02, .limit = 5 },
        .{ .quality = .high, .thick = 0.1, .limit = 5 },
    }) |case| {
        const lightest = try darkRoom(case.quality, case.thick, true);
        errdefer std.debug.print("{t}: beside the boards the dark room has {d:.2} and {d:.2} of 255 in its lightest squares, with {d} cm of floor\n", .{ case.quality, lightest[0], lightest[1], case.thick * 100 });
        for (lightest) |most| try testing.expect(most < case.limit);
    }
}

/// What somebody sees of a panel that hangs 10 centimetres under the ceiling of a dark room, 30 off two of its walls, with the room above it lit and 2 centimetres of floor
/// between the two. `own`: how strong a lamp of its own the room has. `lit`: whether the upper one is.
fn hungPanel(own: f32, lit: bool) ![]u8 {
    const live = try Live.init();
    defer live.deinit();
    for ([_][2][3]f32{
        .{ .{ -2.7, -0.2, -2.7 }, .{ 2.7, 0, 2.7 } },  .{ .{ -2.7, 2.4, -2.7 }, .{ 2.7, 2.42, 2.7 } }, .{ .{ -2.7, 4.92, -2.7 }, .{ 2.7, 5.12, 2.7 } },
        .{ .{ -2.7, 0, -2.7 }, .{ -2.5, 4.92, 2.7 } }, .{ .{ 2.5, 0, -2.7 }, .{ 2.7, 4.92, 2.7 } },    .{ .{ -2.5, 0, -2.7 }, .{ 2.5, 4.92, -2.5 } },
        .{ .{ -2.5, 0, 2.5 }, .{ 2.5, 4.92, 2.7 } },   .{ .{ -2.2, 2.27, 0.4 }, .{ -0.4, 2.3, 2.2 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    for ([_]f32{ -1.65, 1.15 }) |x| for ([_]f32{ -1.65, 1.15 }) |z| {
        _ = try live.build(.{ x, 4.82, z }, .{ x + 0.5, 4.84, z + 0.5 }, if (lit) glows else plaster);
    };
    var weak = glows;
    weak.emissive_strength = own;
    if (own > 0) _ = try live.build(.{ 0.05, 2.09, 0.35 }, .{ 0.55, 2.11, 0.85 }, weak);
    try look(live, .high);
    live.from = .lookingAt(math.vec3(1.6, 1, -0.8), math.vec3(-1.8, 2.2, 1.8));
    live.from.fov_y = math.toRadians(75);
    try live.frames(400);
    return live.shown();
}

test "light_table: dark_panel: a panel close under the ceiling of a dark or dim room has no light of the room above" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Between the panel and the thin ceiling the probe under it seems to see the wall as it does over a desk at a window, and the one above stands in the lit room. Its lamp
    // lit the wall there: a speck in the dark room, and with a weak lamp in that a whole patch of 99 in these squares. On some graphics cards 3.7 come through 2 centimetres
    // of floor, with that rule and without.
    for ([_]f32{ 0, 4 }) |own| {
        const with = try hungPanel(own, true);
        defer allocator.free(with);
        const without = try hungPanel(own, false);
        defer allocator.free(without);
        var most: f64 = 0;
        for (squaresOf(with), squaresOf(without)) |more, less| most = @max(most, more - less);
        lab.say("a panel under the ceiling, a lamp of {d} in the room: the lit room above adds {d:.2} at most\n", .{ own, most });
        errdefer std.debug.print("a panel under the ceiling of a room with a lamp of {d}: the lit room above adds {d:.2} of 255 in a square of 8 pixels\n", .{ own, most });
        try testing.expect(most < 5);
    }
}

test "light_table: while the lamp over a table swings nothing beside it jumps" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Where the lamp is the probes find out anew every few pictures, and the table's shade follows. Found by the four texels of what a probe
    // knows around it alone, its place jumped where the next four begin, and a part of the shade with it, by 34 of 255 from one picture to
    // the next. And when a leg of the table counted as the side of a box, the light went out while the lamp hung on one side, by 14 at once.
    const live, const lamp = try room(2.44);
    defer live.deinit();
    allocator.free(try seenFrom(live, .{ 1.4, 1.65, -2.9 }, .{ 0.9, 0.1, -1 }));
    var before: [2][squares]f64 = undefined;
    var most: f64 = 0;
    for (0..60 + 132) |picture| {
        // Over and back in 2.2 seconds, a metre under where it hangs.
        const aside = 0.35 * @sin(std.math.tau * @as(f32, @floatFromInt(picture)) / 132);
        live.world.getComponentMut(lamp, Transform).?.position = math.vec3(0.2 + aside, 3.45 - @sqrt(1 - aside * aside), -1.4);
        try live.frames(1);
        const shown = try live.shown();
        defer allocator.free(shown);
        const now = squaresOf(shown);
        // Light that comes evenly has as much more in this picture as it had in the last.
        if (picture >= 60) for (now, before[0], before[1]) |third, second, first| {
            most = @max(most, @abs(third - 2 * second + first));
        };
        before = .{ now, before[0] };
    }
    lab.say("a table under a swinging lamp: the light jumps by {d:.2} at most\n", .{most});
    errdefer std.debug.print("a table under a swinging lamp: the light jumps by {d:.2} of 255 in a square of 8 pixels\n", .{most});
    try testing.expect(most < 8);
}

const side = 8;
const squares = (width / side) * (height / side);

/// How light a picture is in squares of eight pixels.
fn squaresOf(picture: []const u8) [squares]f64 {
    var light: [squares]f64 = @splat(0);
    for (0..height / side * side) |row| for (0..width) |column| {
        for (picture[(row * width + column) * 4 ..][0..3]) |lane| light[row / side * (width / side) + column / side] += @as(f64, @floatFromInt(lane)) / (3 * side * side);
    };
    return light;
}
