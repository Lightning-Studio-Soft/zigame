//! **Water one sees into, on a real device** (docs/RENDERING.md → "Water one
//! sees into"): its colour grows with its depth, foam lies where it is shallow,
//! it bends what stands in it, mirrors the land, carries the sun's light to its
//! floor, and a `Water` without `clarity` is the picture it always was. Two
//! places are kept as pictures where a folder `try-out` is there for them.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixture = @import("water_look_fixture.zig");
const headless = @import("headless.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const water_pipeline = @import("water_pipeline.zig");

const allocator = std.testing.allocator;
const width = fixture.width;
const height = fixture.height;

/// Glassy and at rest: what is seen is the depth's doing.
const still = components.Water{ .size = .{ 60, 60, 0, 0 }, .resolution = 8, .wave_height = 0, .clarity = 3, .foam = 0, .chop = 0, .caustics = 0 };

/// A floor with a pool in it, 6 by 4 metres and 1.6 deep.
fn basin(stage: *fixture.Stage) !void {
    for ([_][4]f32{ .{ -8, 0, 10, 24 }, .{ 8, 0, 10, 24 }, .{ 0, -7, 6, 10 }, .{ 0, 7, 6, 10 } }) |rim| try stage.thing("cube", .{ rim[0], -0.5, rim[1] }, .{ rim[2], 1, rim[3] }, fixture.chalk);
    try stage.thing("cube", .{ 0, -2.1, 0 }, .{ 6, 1, 4 }, fixture.chalk);
}

test "water look: without clarity a Water is the picture it was, whatever its new numbers say, and makes nothing" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.2, fixture.sand);
    var plain = still;
    plain.clarity = 0;
    const lake = try fixture.water(&stage, 0, plain);
    stage.view = fixture.lookingFrom(.{ 0, 5, 8 }, .{ 0, 0, 0 });
    const before = try stage.picture();
    defer allocator.free(before);
    const there = stage.world.getComponentMut(lake, components.Water).?;
    there.foam = 1;
    there.chop = 1;
    there.caustics = 1;
    there.foam_width = 3;
    const after = try stage.picture();
    defer allocator.free(after);
    try reference_picture.expectSame(before, after);
    try std.testing.expect(stage.renderer.pipeline.water.made == null);
    // And with it, it is another.
    there.clarity = 3;
    const deep = try stage.picture();
    defer allocator.free(deep);
    try std.testing.expect(stage.renderer.pipeline.water.made != null);
    try reference_picture.expectNotSame(before, deep);
}

test "water look: the floor is clear where it is shallow and gone where it is deep, and the water's own colour comes instead" {
    var stage = try fixture.day();
    defer stage.deinit();
    // White: 20 cm down on the left, six metres down on the right.
    try stage.thing("cube", .{ -10, -0.7, 0 }, .{ 20, 1, 40 }, fixture.chalk);
    try stage.thing("cube", .{ 10, -6.5, 0 }, .{ 20, 1, 40 }, fixture.chalk);
    _ = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, 9, 3 }, .{ 0, 0, -0.5 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    const shallow = stage_fixture.mean(pixels, width, 20, 35, 30, 20);
    const deep = stage_fixture.mean(pixels, width, 110, 35, 30, 20);
    errdefer std.debug.print("\n[water] shallow {any} deep {any}\n", .{ shallow, deep });
    if (support.printMode()) std.debug.print("\n[water] shallow {any} deep {any}\n", .{ shallow, deep });
    try std.testing.expect(shallow[0] > deep[0] + 60);
    // Red goes first: what is left of a white floor is not red.
    try std.testing.expect(deep[2] > deep[0] + 20);
    try std.testing.expect(shallow[2] - shallow[0] < deep[2] - deep[0]);
}

test "water look: foam lies along the shore and round what stands in the water, and none where it is deep" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.2, fixture.rock);
    try stage.thing("cylinder", .{ 4, 0, 0 }, .{ 0.6, 4, 0.6 }, fixture.rock);
    var foaming = still;
    foaming.wave_height = 0.06;
    foaming.foam = 1;
    foaming.foam_width = 0.3;
    const lake = try fixture.water(&stage, 0, foaming);
    stage.view = fixture.lookingFrom(.{ 3, 7, 5 }, .{ 3, 0, 0 });
    const with = try stage.picture();
    defer allocator.free(with);
    stage.world.getComponentMut(lake, components.Water).?.foam = 0;
    const without = try stage.picture();
    defer allocator.free(without);
    // How much brighter each column of the middle rows became: the shore is at
    // x = 0, the post at 4, and past 5.5 it is more than a metre deep.
    var shore: f64 = 0;
    var open: f64 = 0;
    const rows = [2]u32{ height / 2 - 12, 24 };
    for (0..width / 8) |step| {
        const x: u32 = @intCast(step * 8);
        const more = stage_fixture.brightness(with, x, rows[0], 8, rows[1]) - stage_fixture.brightness(without, x, rows[0], 8, rows[1]);
        if (support.printMode()) std.debug.print("[water] foam at column {d}: {d:.1}\n", .{ x, more });
        if (x < width / 2) shore = @max(shore, more);
        if (x >= width - 24) open = @max(open, @abs(more));
    }
    errdefer std.debug.print("\n[water] foam: shore {d:.1}, open water {d:.1}\n", .{ shore, open });
    try std.testing.expect(shore > 25);
    try std.testing.expect(open < 1);
}

test "water look: still water has no foam, along a wall or anywhere, and has it with the waves" {
    var stage = try fixture.day();
    defer stage.deinit();
    try basin(&stage);
    stage.view = fixture.lookingFrom(.{ 2.2, 1.3, 1.8 }, .{ -1.5, -0.12, -1.4 });
    for ([_]struct { waves: f32, foams: bool }{ .{ .waves = 0, .foams = false }, .{ .waves = 0.02, .foams = false }, .{ .waves = 0.06, .foams = true } }) |case| {
        var calm = still;
        calm.size = .{ 6, 4, 0, 0 };
        calm.wave_height = case.waves;
        const pool = try fixture.water(&stage, -0.12, calm);
        const without = try stage.picture();
        defer allocator.free(without);
        stage.world.getComponentMut(pool, components.Water).?.foam = 0.6;
        const with = try stage.picture();
        defer allocator.free(with);
        const more = stage_fixture.apart(with, without);
        errdefer std.debug.print("\n[water] waves of {d} m: {d:.3} of 255 more with foam\n", .{ case.waves, more });
        try std.testing.expect(if (case.foams) more > 0.05 else more == 0);
        stage.world.destroyEntity(pool);
    }
}

test "water look: a box behind the rim of a pool is in one piece" {
    var stage = try fixture.day();
    defer stage.deinit();
    try basin(&stage);
    try stage.thing("cube", .{ 0, -1.2, 1.3 }, .{ 0.6, 0.8, 0.6 }, .{ .base_color = .{ 0.05, 0.05, 0.05, 1 }, .roughness = 0.9 });
    var clear = still;
    clear.size = .{ 6, 4, 0, 0 };
    clear.color = .{ 0.02, 0.2, 0.28, 1 };
    clear.clarity = 6;
    _ = try fixture.water(&stage, -0.12, clear);
    stage.view = fixture.lookingFrom(.{ 0.5, 1.2, 2.9 }, .{ 0, -0.9, 1.1 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    // Where the box begins in each row, as far down as there is water beside it.
    var last: ?u32 = null;
    var rows: u32 = 0;
    var furthest: u32 = 0;
    for (0..height) |row| {
        const y: u32 = @intCast(row);
        const begins = for (width / 4..width * 3 / 4) |x| {
            if (stage_fixture.brightness(pixels, @intCast(x), y, 2, 1) < 120) break @as(u32, @intCast(x));
        } else continue;
        if (stage_fixture.brightness(pixels, begins - 4, y, 1, 1) > 195) break;
        if (last) |before| furthest = @max(furthest, @max(before, begins) - @min(before, begins));
        last = begins;
        rows += 1;
    }
    errdefer std.debug.print("\n[water] the box is {d} rows high, and its side goes {d} pixels aside from one to the next\n", .{ rows, furthest });
    if (support.printMode()) std.debug.print("\n[water] the box is {d} rows high, and its side goes {d} pixels aside from one to the next\n", .{ rows, furthest });
    // The small shader, which Windows' software driver is given, bends nothing: less of the box shows over the rim.
    const least: u32 = if (stage.renderer.pipeline.misreads_rays) 6 else 10;
    try std.testing.expect(rows > least and furthest <= 2);
}

test "water look: the shadow beside a rock touches it, with nothing bitten out" {
    var stage = try fixture.Stage.init(.{ .sky = .atmosphere, .time_of_day = 9, .sun_tilt = 25 });
    defer stage.deinit();
    // Its foot in the floor and its top out of the water, the sun low from the side.
    try stage.thing("cube", .{ 0, -1.8, 0 }, .{ 60, 1, 60 }, fixture.chalk);
    try stage.thing("sphere", .{ 0, -0.55, 0 }, .{ 1.5, 1.5, 1.5 }, fixture.rock);
    var clear = still;
    clear.clarity = 20;
    _ = try fixture.water(&stage, 0, clear);
    stage.view = fixture.lookingFrom(.{ 2.36, 1.1, -0.42 }, .{ 0, -0.35, 0 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    // In each row, how much is as light as the floor between the first and the last that is
    // not: right behind the rock's edge the picture without water has no shadow to show. From
    // the rock's middle on, to where the shadow lies: its other side is lit as brightly.
    var rows: u32 = 0;
    var bitten: u32 = 0;
    for (height / 5..height * 4 / 5) |row| {
        const y: u32 = @intCast(row);
        const floor = stage_fixture.brightness(pixels, width * 7 / 8, y, 4, 1);
        var first: ?u32 = null;
        var last: u32 = 0;
        var dark: u32 = 0;
        for (width / 2..width * 7 / 8) |column| {
            const x: u32 = @intCast(column);
            if (stage_fixture.brightness(pixels, x, y, 1, 1) >= 0.94 * floor) continue;
            first = first orelse x;
            last = x;
            dark += 1;
        }
        if (dark < 4) continue;
        rows += 1;
        bitten += last - first.? + 1 - dark;
    }
    errdefer std.debug.print("\n[water] the shadow beside the rock is {d} rows high, {d} pixels bitten out\n", .{ rows, bitten });
    if (support.printMode()) std.debug.print("\n[water] the shadow beside the rock is {d} rows high, {d} pixels bitten out\n", .{ rows, bitten });
    try std.testing.expect(rows > 25 and bitten <= 8);
}

/// Two rocks on a shore that falls away from the eye, one behind the other: a picture `times` as
/// wide and as high as `tall` rows, that sees as much more. `near` is what the first is made of.
fn twoRocks(near: ?components.MaterialComponent, eye: [3]f32, at: [3]f32, tall: u32, times: u32) ![]u8 {
    var stage = try fixture.Stage.init(.{ .sky = .atmosphere, .time_of_day = 10.5, .sun_tilt = 25 });
    defer stage.deinit();
    try fixture.slope(&stage, 0.11, fixture.sand);
    if (near) |made_of| try stage.thing("sphere", .{ 5.6, -0.6, 2.2 }, .{ 1.9, 1.5, 1.6 }, made_of);
    try stage.thing("sphere", .{ 9.5, -1, -1.5 }, .{ 2.6, 2.4, 2.2 }, fixture.rock);
    var clear = still;
    clear.size = .{ 400, 400, 0, 0 };
    clear.clarity = 5;
    _ = try fixture.water(&stage, -0.05, clear);
    stage.view = fixture.lookingFrom(eye, at);
    stage.view.fov_y = 2 * std.math.atan(@as(f32, @floatFromInt(times)) * @tan(std.math.degreesToRadians(30.0)));
    return headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), tall * times * 16 / 9, tall * times, stage.time, null, stage.settings);
}

test "water look: the foot of a rock in the last rows of the picture is not drawn out over all below it" {
    // Bent light comes from below the picture's edge there, and the picture has only its last
    // rows for that. One twice as high has what lies there: its middle is how it should look.
    const tall = 180;
    const wide = tall * 16 / 9;
    for ([_][2][3]f32{ .{ .{ 3.9, 0.7, 3.4 }, .{ 5.6, 0.1, 2.2 } }, .{ .{ 3.9, 0.4, 3.4 }, .{ 5.6, 0.1, 2.2 } } }) |view| {
        const pixels = try twoRocks(fixture.rock, view[0], view[1], tall, 1);
        defer allocator.free(pixels);
        const whole = try twoRocks(fixture.rock, view[0], view[1], tall, 2);
        defer allocator.free(whole);
        var wrong: u32 = 0;
        var most: f64 = 0;
        for (tall * 47 / 50..tall) |row| for (wide / 4..wide * 3 / 4) |column| {
            const x: u32 = @intCast(column);
            const y: u32 = @intCast(row);
            const here = stage_fixture.mean(pixels, wide, x, y, 1, 1);
            const there = stage_fixture.mean(whole, wide * 2, x + wide / 2, y + tall / 2, 1, 1);
            const off = @max(@abs(here[0] - there[0]), @max(@abs(here[1] - there[1]), @abs(here[2] - there[2])));
            most = @max(most, off);
            if (off > 12) wrong += 1;
        };
        errdefer std.debug.print("\n[water] from {d} m, {d} pixels of the last rows are wrong, by {d:.0} of 255 at most\n", .{ view[0][1], wrong, most });
        if (support.printMode()) std.debug.print("\n[water] from {d} m, {d} pixels of the last rows are wrong, by {d:.0} of 255 at most\n", .{ view[0][1], wrong, most });
        try std.testing.expect(wrong <= 8);
    }
}

test "water look: right behind a rock the water has the colour of its floor, and not of a rock farther on" {
    const tall = 180;
    const wide = tall * 16 / 9;
    const eye = [3]f32{ 3.9, 0.7, 3.4 };
    const at = [3]f32{ 5.6, 0.1, 2.2 };
    const grey = try twoRocks(fixture.rock, eye, at, tall, 1);
    defer allocator.free(grey);
    const pale = try twoRocks(fixture.chalk, eye, at, tall, 1);
    defer allocator.free(pale);
    const alone = try twoRocks(null, eye, at, tall, 1);
    defer allocator.free(alone);
    // The rock is what changes with its own colour. The rows above it are the water behind it,
    // and look as they do without it.
    var columns: u32 = 0;
    var wrong: u32 = 0;
    var most: f64 = 0;
    for (wide * 2 / 5..wide * 3 / 5) |column| {
        const x: u32 = @intCast(column);
        const top: u32 = for (tall / 3..tall) |row| {
            const y: u32 = @intCast(row);
            const one = stage_fixture.mean(grey, wide, x, y, 1, 1);
            const other = stage_fixture.mean(pale, wide, x, y, 1, 1);
            if (@abs(one[1] - other[1]) > 8) break y;
        } else continue;
        columns += 1;
        const behind = stage_fixture.mean(grey, wide, x, top - 6, 1, 4);
        const without = stage_fixture.mean(alone, wide, x, top - 6, 1, 4);
        const off = @max(@abs(behind[0] - without[0]), @max(@abs(behind[1] - without[1]), @abs(behind[2] - without[2])));
        most = @max(most, off);
        if (off > 5) wrong += 1;
    }
    errdefer std.debug.print("\n[water] of {d} columns behind the rock {d} are wrong, by {d:.0} of 255 at most\n", .{ columns, wrong, most });
    if (support.printMode()) std.debug.print("\n[water] of {d} columns behind the rock {d} are wrong, by {d:.0} of 255 at most\n", .{ columns, wrong, most });
    try std.testing.expect(columns > 50 and wrong <= 4);
}

test "water look: behind a box no lid of a sunken one beside it floats in the water" {
    // The same water with a sunken box to the left, to the right and with none: what lies right
    // behind the dry one is floor.
    const tall = 270;
    const wide = tall * 16 / 9;
    var pictures: [3][]u8 = undefined;
    for (&pictures, [_]?f32{ null, -1.2, 3.2 }) |*pixels, beside| {
        var stage = try fixture.day();
        defer stage.deinit();
        try stage.thing("cube", .{ 0, -2.1, 0 }, .{ 60, 1, 60 }, fixture.sand);
        try stage.thing("cube", .{ 1, -0.75, -2.2 }, .{ 1.7, 1.615, 1.7 }, fixture.chalk);
        if (beside) |x| try stage.thing("cube", .{ x, -1, -2 }, .{ 1.7, 1.615, 1.7 }, fixture.chalk);
        var clear = still;
        clear.clarity = 6;
        _ = try fixture.water(&stage, 0, clear);
        stage.view = fixture.lookingFrom(.{ 0, 1.7, 4.2 }, .{ 0, -0.5, -2 });
        pixels.* = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, stage.settings);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    for (pictures[1..], [_][]const u8{ "left", "right" }) |with, side| {
        var wrong: u32 = 0;
        var most: f64 = 0;
        for (tall / 3..tall * 2 / 5) |row| for (wide / 2..wide * 2 / 3) |column| {
            const here = stage_fixture.mean(with, wide, @intCast(column), @intCast(row), 1, 1);
            const there = stage_fixture.mean(pictures[0], wide, @intCast(column), @intCast(row), 1, 1);
            const off = @max(@abs(here[0] - there[0]), @max(@abs(here[1] - there[1]), @abs(here[2] - there[2])));
            most = @max(most, off);
            if (off > 4) wrong += 1;
        };
        errdefer std.debug.print("\n[water] {d} pixels behind the box show the sunken one to the {s}, by {d:.0} of 255 at most\n", .{ wrong, side, most });
        if (support.printMode()) std.debug.print("\n[water] {d} pixels behind the box show the sunken one to the {s}, by {d:.0} of 255 at most\n", .{ wrong, side, most });
        try std.testing.expect(wrong <= 2);
    }
}

test "water look: with an orthographic camera it looks as through a very long lens" {
    // Two rocks and a box in clear water from above at a slant. From so far off a long lens sees
    // them as an orthographic one does, whose picture says nothing of how far off a thing is. That
    // one stands as far off: how a surface shines is worked out from one point there too.
    const tall = 270;
    const wide = tall * 16 / 9;
    const at = [3]f32{ 0, -0.5, 0 };
    const off: f32 = 300;
    const half: f32 = 4;
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]components.ProjectionMode{ .orthographic, .perspective }) |*pixels, mode| {
        var stage = try fixture.day();
        defer stage.deinit();
        // They stand too far away for a shadow.
        var things = stage.world.entityIterator();
        while (things.next()) |entity| if (stage.world.getComponentMut(entity, components.LightComponent)) |light| {
            light.cast_shadows = false;
        };
        try stage.thing("cube", .{ 0, -2.1, 0 }, .{ 60, 1, 60 }, fixture.sand);
        try stage.thing("sphere", .{ -2.2, -0.9, 0.6 }, .{ 1.9, 1.5, 1.6 }, fixture.rock);
        try stage.thing("sphere", .{ 1.4, -1, -1.6 }, .{ 2.6, 2.4, 2.2 }, fixture.rock);
        try stage.thing("cube", .{ 2.6, -1.1, 1.2 }, .{ 1.2, 1.2, 1.2 }, fixture.wood);
        var clear = still;
        clear.clarity = 5;
        _ = try fixture.water(&stage, 0, clear);
        // 35 degrees down.
        stage.view = fixture.lookingFrom(.{ at[0], at[1] + off * 0.5736, at[2] + off * 0.8192 }, at);
        stage.view.mode = mode;
        stage.view.near = 100;
        stage.view.ortho_size = half;
        stage.view.fov_y = 2 * std.math.atan(half / off);
        pixels.* = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, stage.settings);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    var wrong: u32 = 0;
    var most: f64 = 0;
    for (0..tall) |row| for (0..wide) |column| {
        const here = stage_fixture.mean(pictures[0], wide, @intCast(column), @intCast(row), 1, 1);
        const there = stage_fixture.mean(pictures[1], wide, @intCast(column), @intCast(row), 1, 1);
        const apart = @max(@abs(here[0] - there[0]), @max(@abs(here[1] - there[1]), @abs(here[2] - there[2])));
        most = @max(most, apart);
        if (apart > 12) wrong += 1;
    };
    errdefer std.debug.print("\n[water] {d} of {d} pixels of an orthographic picture are wrong, by {d:.0} of 255 at most\n", .{ wrong, wide * tall, most });
    if (support.printMode()) std.debug.print("\n[water] {d} of {d} pixels of an orthographic picture are wrong, by {d:.0} of 255 at most\n", .{ wrong, wide * tall, most });
    try std.testing.expect(wrong <= wide * tall / 200);
}

test "water look: under a roof the rain draws no rings on it" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -2.5, 0 }, .{ 60, 1, 60 }, fixture.chalk);
    try stage.world.setComponent(stage.sky, components.Weather, .{ .kind = .rain, .begun = true, .heading = .rain, .change = 1, .now_sky = .{ 1, 0.3, 0.6, 0 }, .now_fall = .{ 1, 0, 0, 0 }, .wetness = 0.7 });
    _ = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, 1.2, 0 }, .{ 0, 0, -1 });
    for ([_]bool{ false, true }) |roofed| {
        if (roofed) try stage.thing("cube", .{ 0, 3, 0 }, .{ 14, 0.2, 14 }, fixture.wood);
        for (0..4) |_| try stage.frame();
        const one = try stage.picture();
        defer allocator.free(one);
        stage.time += 0.35;
        const later = try stage.picture();
        defer allocator.free(later);
        const moved = stage_fixture.apart(one, later);
        errdefer std.debug.print("\n[water] roofed {}: {d:.3} of 255 from one moment to another\n", .{ roofed, moved });
        if (support.printMode()) std.debug.print("\n[water] roofed {}: {d:.3} of 255 from one moment to another\n", .{ roofed, moved });
        // In the open the drops themselves move too.
        try std.testing.expect(if (roofed) moved < 0.001 else moved > 0.01);
    }
}

test "water look: the sun's light gathers on the floor, and not in a shadow or without the small waves" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -1.7, 0 }, .{ 60, 1, 60 }, fixture.chalk);
    var rippled = still;
    rippled.clarity = 20;
    rippled.chop = 0.5;
    const lake = try fixture.water(&stage, 0, rippled);
    stage.view = fixture.lookingFrom(.{ 0, 5, 1.5 }, .{ 0, -1, -0.3 });
    const dull = try stage.picture();
    defer allocator.free(dull);
    const there = stage.world.getComponentMut(lake, components.Water).?;
    there.caustics = 1;
    const playing = try stage.picture();
    defer allocator.free(playing);
    const flat = fixture.spread(dull, width, 40, 25, 80, 40);
    const lit = fixture.spread(playing, width, 40, 25, 80, 40);
    errdefer std.debug.print("\n[water] floor without {any}, with {any}\n", .{ flat, lit });
    if (support.printMode()) std.debug.print("\n[water] floor without {any}, with {any}\n", .{ flat, lit });
    try std.testing.expect(lit[1] > flat[1] * 1.5 + 2);
    // It moves light about, it makes none.
    try std.testing.expect(@abs(lit[0] - flat[0]) < 25);
    // Under a roof that keeps the sun out: the floor is what it is without.
    try stage.thing("cube", .{ 0, 12, 0 }, .{ 80, 0.5, 80 }, fixture.rock);
    const shaded = try stage.picture();
    defer allocator.free(shaded);
    there.caustics = 0;
    const shaded_dull = try stage.picture();
    defer allocator.free(shaded_dull);
    const kept = stage_fixture.apart(shaded, shaded_dull);
    errdefer std.debug.print("\n[water] in the shade: {d:.3} apart\n", .{kept});
    try std.testing.expect(kept < 0.5);
}

test "water look: where the bent light comes from past the picture's edge there is no line across the water" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.35, fixture.chalk);
    var clear = still;
    clear.clarity = 2;
    clear.wetness = 0;
    _ = try fixture.water(&stage, 0, clear);
    // Down the slope, so that a floor from another place is another depth.
    stage.view = fixture.lookingFrom(.{ 0.5, 1.2, 0 }, .{ 3, -0.6, 0 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    var steepest: f64 = 0;
    var before = fixture.spread(pixels, width, width / 2 - 10, height / 2, 20, 1)[0];
    for (height / 2 + 1..height) |row| {
        const here = fixture.spread(pixels, width, width / 2 - 10, @intCast(row), 20, 1)[0];
        steepest = @max(steepest, @abs(here - before));
        before = here;
    }
    errdefer std.debug.print("\n[water] a step of {d:.1} from one row to the next\n", .{steepest});
    if (support.printMode()) std.debug.print("\n[water] a step of {d:.1} from one row to the next\n", .{steepest});
    try std.testing.expect(steepest < 4);
}

test "water look: what stands in it is bent at the surface, and what stands before it is not" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.needsAll(&stage.renderer.pipeline);
    try stage.thing("cube", .{ 0, -2.5, 0 }, .{ 60, 1, 60 }, fixture.chalk);
    // A plank that leans to the right as it goes down: under water it seems to
    // lean the less.
    try stage.thing("cube", .{ 0, -1, -2 }, .{ 0.5, 2, 0.5 }, fixture.wood);
    var clear = still;
    clear.clarity = 40;
    const lake = try fixture.water(&stage, 0, clear);
    stage.view = fixture.lookingFrom(.{ 0, 3, 5 }, .{ 0, -0.5, -1 });
    const bent = try stage.picture();
    defer allocator.free(bent);
    stage.world.getComponentMut(lake, components.Water).?.size = .{ 0.01, 0.01, 0, 0 };
    const dry = try stage.picture();
    defer allocator.free(dry);
    // The dark post's lowest row: a floor under water seems higher than it is.
    const shown = footOf(bent);
    const real = footOf(dry);
    errdefer std.debug.print("\n[water] the post ends at row {d}, dry at {d}\n", .{ shown, real });
    if (support.printMode()) std.debug.print("\n[water] the post ends at row {d}, dry at {d}\n", .{ shown, real });
    try std.testing.expect(shown > 20 and shown + 2 <= real);
}

/// The lowest row in which the middle of the picture is darker than its side.
fn footOf(pixels: []const u8) u32 {
    var row: u32 = height - 1;
    while (row > 0) : (row -= 1) {
        const middle = stage_fixture.brightness(pixels, width / 2 - 1, row, 3, 1);
        const side = stage_fixture.brightness(pixels, 20, row, 10, 1);
        if (middle < side * 0.7) return row;
    }
    return 0;
}

test "water look: it mirrors the land across it without asking the camera for reflections" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.needsAll(&stage.renderer.pipeline);
    try stage.thing("cube", .{ 0, -4.5, 0 }, .{ 80, 1, 80 }, fixture.rock);
    // A wall that glows red, on the far shore.
    try stage.thing("cube", .{ 0, 2, -12 }, .{ 10, 4, 0.5 }, .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 1, 0.02, 0.02, 1 }, .emissive_strength = 2 });
    _ = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, 1.2, 6 }, .{ 0, 0.4, -6 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    // Below the wall's foot, and the same row far beside it.
    const under = stage_fixture.mean(pixels, width, width / 2 - 8, height * 6 / 10, 16, 5);
    const beside = stage_fixture.mean(pixels, width, 4, height * 6 / 10, 16, 5);
    errdefer std.debug.print("\n[water] under the wall {any}, beside {any}\n", .{ under, beside });
    if (support.printMode()) std.debug.print("\n[water] under the wall {any}, beside {any}\n", .{ under, beside });
    try std.testing.expect(under[0] - under[2] > beside[0] - beside[2] + 30);
}

test "water look: the same moment is the same picture, with post-processing and without, and nothing is drawn with it from a probe" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.15, fixture.sand);
    var lively = still;
    lively.foam = 0.8;
    lively.chop = 0.6;
    lively.caustics = 0.8;
    lively.wave_height = 0.1;
    lively.resolution = 65;
    _ = try fixture.water(&stage, 0, lively);
    stage.view = fixture.lookingFrom(.{ -2, 2, 6 }, .{ 2, 0, 0 });
    stage.time = 4;
    const once = try stage.picture();
    defer allocator.free(once);
    const again = try stage.picture();
    defer allocator.free(again);
    try reference_picture.expectSame(once, again);
    stage.settings.post_process = .{ .bloom = 0 };
    const graded = try stage.picture();
    defer allocator.free(graded);
    // The composite's own rounding and nothing else of a look.
    const off = stage_fixture.apart(once, graded);
    errdefer std.debug.print("\n[water] with post-processing {d:.2} apart\n", .{off});
    if (support.printMode()) std.debug.print("\n[water] with post-processing {d:.2} apart\n", .{off});
    try std.testing.expect(off < 4);
}

test "water look: the copies it is seen through are given back when nobody has looked at it for a while" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.2, fixture.sand);
    _ = try fixture.water(&stage, 0, still);
    // From its edge: towards it, and away over the land.
    const towards = fixture.lookingFrom(.{ 0, 5, 30 }, .{ 0, 0, 0 });
    stage.view = towards;
    try stage.frame();
    const water = &stage.renderer.pipeline.water;
    try std.testing.expect(water.made.?.light != null and water.made.?.depth != null);
    // The camera turns round: in a second it may be back.
    stage.view = fixture.lookingFrom(.{ 0, 5, 30 }, .{ 0, 8, 60 });
    for (0..3) |_| try stage.frame();
    try std.testing.expect(water.made.?.light != null and water.idle == 3);
    water.idle = water_pipeline.kept_pictures - 1;
    try stage.frame();
    try std.testing.expect(water.made.?.light == null and water.made.?.depth == null);
    stage.view = towards;
    const again = try stage.picture();
    defer allocator.free(again);
    try std.testing.expect(water.made.?.light != null and water.idle == 0);
}

test "water look: a beach, kept to be looked at" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.beach(&stage);
    _ = try fixture.water(&stage, 0, .{ .size = .{ 700, 700, 0, 0 }, .resolution = 250, .wave_height = 0.12, .wave_length = 7, .color = .{ 0.01, 0.16, 0.2, 1 }, .clarity = 4, .direction = 170 });
    stage.time = 6;
    try fixture.photograph(&stage, "water-beach.png", .{ -4.5, 1.8, 5.5 }, .{ 4, -0.4, -4 });
    try fixture.photograph(&stage, "water-shallows.png", .{ 0.6, 1.7, 3.6 }, .{ 2.6, -0.4, -0.6 });
    try fixture.photograph(&stage, "water-out-to-sea.png", .{ -3, 1.7, -1 }, .{ 30, -1, 6 });
}
