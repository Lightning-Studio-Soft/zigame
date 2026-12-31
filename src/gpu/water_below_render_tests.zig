//! **Past the surface of water one sees into, on a real device** (docs/RENDERING.md
//! → "Under water"): the ground it wets is darker, and a camera in it sees through
//! water whether the surface is in the picture or not, as far down as it reaches.
//! Two places are kept as pictures where a folder `try-out` is there for them.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const fixture = @import("water_look_fixture.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");
const headless = @import("headless.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;
const width = fixture.width;
const height = fixture.height;

const still = components.Water{ .size = .{ 200, 200, 0, 0 }, .resolution = 8, .wave_height = 0, .color = .{ 0.01, 0.14, 0.2, 1 }, .clarity = 5, .foam = 0, .chop = 0, .caustics = 0, .wetness = 0 };

/// How much light a colour of the screen is.
fn light(color: [3]f64) f64 {
    return 0.2126 * std.math.pow(f64, color[0] / 255, 2.2) + 0.7152 * std.math.pow(f64, color[1] / 255, 2.2) + 0.0722 * std.math.pow(f64, color[2] / 255, 2.2);
}

fn luma(pixels: []const u8, x: usize, y: usize) f64 {
    return lumaOf(pixels, width, x, y);
}

/// Of a picture `wide` pixels across.
fn lumaOf(pixels: []const u8, wide: usize, x: usize, y: usize) f64 {
    const pixel = pixels[(y * wide + x) * 4 ..][0..3];
    return 0.299 * @as(f64, @floatFromInt(pixel[0])) + 0.587 * @as(f64, @floatFromInt(pixel[1])) + 0.114 * @as(f64, @floatFromInt(pixel[2]));
}

/// What a pixel has that the mean of the four around it has not: .{ on the whole, at most }.
fn dots(pixels: []const u8) [2]f64 {
    var sum: f64 = 0;
    var most: f64 = 0;
    for (20..height - 20) |y| for (20..width - 20) |x| {
        const off = @abs(luma(pixels, x, y) - 0.25 * (luma(pixels, x - 1, y) + luma(pixels, x + 1, y) + luma(pixels, x, y - 1) + luma(pixels, x, y + 1)));
        sum += off;
        most = @max(most, off);
    };
    return .{ sum / @as(f64, @floatFromInt((width - 40) * (height - 40))), most };
}

/// Large enough for bands to be some pixels wide.
const large = [2]u32{ 640, 360 };

/// By how much `one` is brighter than `other` in the block of four times four pixels at `(x, y)`, both `large`.
fn brighter(one: []const u8, other: []const u8, x: usize, y: usize) f64 {
    var sum: f64 = 0;
    for (0..4) |down| for (0..4) |along| {
        const at = ((y * 4 + down) * large[0] + x * 4 + along) * 4;
        for ([_]f64{ 0.299, 0.587, 0.114 }, 0..) |counts, lane| sum += counts * (@as(f64, @floatFromInt(one[at + lane])) - @as(f64, @floatFromInt(other[at + lane])));
    };
    return sum / 16;
}

/// How much of what `one` is brighter than `other` is so only for some pixels' breadth: bands that the one has.
/// A fine grain is nothing of it, nor an edge that both have, nor what changes gently over the whole picture.
fn bands(one: []const u8, other: []const u8) f64 {
    const wide = large[0] / 4;
    const tall = large[1] / 4;
    var sum: f64 = 0;
    for (2..tall - 2) |y| for (2..wide - 2) |x| {
        const around = brighter(one, other, x - 2, y) + brighter(one, other, x + 2, y) + brighter(one, other, x, y - 2) + brighter(one, other, x, y + 2);
        sum += @abs(brighter(one, other, x, y) - 0.25 * around);
    };
    return sum / ((wide - 4) * (tall - 4));
}

/// Planks over deep, clear water, whose shade one sees from in it.
fn planks(stage: *stage_fixture.Stage) !void {
    try stage.thing("cube", .{ 0, -8.5, 0 }, .{ 120, 1, 120 }, fixture.rock);
    var x: f32 = -6;
    while (x < 7) : (x += 3) try stage.thing("cube", .{ x, 1, -6 }, .{ 1.2, 0.12, 24 }, fixture.wood);
}

fn bluer(color: [3]f64) f64 {
    return color[2] - color[0];
}

test "water, below: what is far off under water has its colour, and what is near its own" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -8.5, 0 }, .{ 200, 1, 200 }, fixture.rock);
    try stage.thing("cube", .{ -1.4, -2, -3 }, .{ 2, 3, 0.4 }, fixture.chalk);
    try stage.thing("cube", .{ 9, -2, -20 }, .{ 14, 12, 0.4 }, fixture.chalk);
    _ = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, -2, 0 }, .{ 0, -2, -3 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    const near = stage_fixture.mean(pixels, width, width / 2 - 34, height / 2 - 5, 16, 10);
    const far = stage_fixture.mean(pixels, width, width / 2 + 25, height / 2 - 5, 16, 10);
    errdefer std.debug.print("\n[below] near {any}, far {any}\n", .{ near, far });
    if (support.printMode()) std.debug.print("\n[below] near {any}, far {any}\n", .{ near, far });
    // Both are white in the dry. The far one is darker, and has less red left for its blue.
    try std.testing.expect(near[1] > far[1] + 15);
    try std.testing.expect(near[0] * far[2] > 1.3 * far[0] * near[2]);
    try std.testing.expect(bluer(far) > 30);
}

test "water, below: the same water is as bright from right under its surface as from right over it" {
    var stage = try fixture.day();
    defer stage.deinit();
    // Sand three and a half metres down, and next to it nothing but water.
    try stage.thing("cube", .{ -50, -4, 0 }, .{ 100, 1, 200 }, fixture.sand);
    try stage.thing("cube", .{ 50, -60, 0 }, .{ 100, 1, 200 }, fixture.sand);
    var lake = still;
    lake.color = .{ 0.02, 0.2, 0.28, 1 };
    lake.chop = 0.35;
    lake.caustics = 0.6;
    _ = try fixture.water(&stage, 0, lake);
    // At several places: in a shaft of the sun and between two.
    for ([_][2]f32{ .{ -3, 0 }, .{ -11.6, -3.6 }, .{ -20.2, 1.8 }, .{ 3, 0 }, .{ 11.6, -3.6 }, .{ 20.2, 1.8 } }) |place| {
        const x, const z = place;
        // From ten centimetres over it, and then from ever deeper.
        var seen: [4]f64 = undefined;
        for (&seen, [_]f32{ 0.1, -0.1, -0.6, -2 }) |*bright, y| {
            stage.view = fixture.lookingFrom(.{ x, y, z }, .{ x, y - 3, z - 0.8 });
            const pixels = try stage.picture();
            defer allocator.free(pixels);
            bright.* = light(stage_fixture.mean(pixels, width, width / 2 - 30, height / 2 - 20, 60, 40));
        }
        errdefer std.debug.print("\n[below] at {d}, {d}: {any}\n", .{ x, z, seen });
        if (support.printMode()) std.debug.print("\n[below] at {d}, {d}: {any}\n", .{ x, z, seen });
        try std.testing.expect(seen[1] > 0.8 * seen[0] and seen[1] < 1.25 * seen[0]);
        // A little darker with every metre, and no dusk in the sun.
        try std.testing.expect(seen[2] > 0.7 * seen[1] and seen[3] > 0.45 * seen[1]);
    }
}

test "water, below: a calm blue has no pattern of dots in it" {
    var stage = try fixture.day();
    defer stage.deinit();
    var sea = still;
    sea.color = .{ 0.02, 0.2, 0.28, 1 };
    sea.chop = 0.35;
    _ = try fixture.water(&stage, 0, sea);
    for ([_][3]f32{ .{ 0, -2, -10 }, .{ 6, -4, -8 }, .{ 4, -1, 9 } }, 0..) |at, index| {
        stage.view = fixture.lookingFrom(.{ 0, -1.5, 0 }, at);
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        const mean, const most = dots(pixels);
        errdefer std.debug.print("\n[below] view {d}: a pixel is {d:.2} of 255 beside those around it, {d:.1} at most\n", .{ index, mean, most });
        if (support.printMode()) std.debug.print("\n[below] view {d}: a pixel is {d:.2} of 255 beside those around it, {d:.1} at most\n", .{ index, mean, most });
        try std.testing.expect(mean < 0.8 and most < 5);
    }
}

test "water, below: what stands over it throws a shadow through it without a pattern of dots" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -8.5, 0 }, .{ 120, 1, 120 }, fixture.rock);
    var x: f32 = -6;
    while (x < 7) : (x += 3) try stage.thing("cube", .{ x, 1, -6 }, .{ 1.2, 0.12, 24 }, fixture.wood);
    var sea = still;
    sea.color = .{ 0.02, 0.2, 0.28, 1 };
    sea.chop = 0.35;
    _ = try fixture.water(&stage, 0, sea);
    stage.view = fixture.lookingFrom(.{ 0, -1.5, 3 }, .{ 1, -2, -6 });
    // Nor a line at the height of the eye, where the fewer steps of a lower quality are further apart.
    for ([_]rendering_settings.Resolution.Quality{ .standard, .balanced, .low }) |quality| {
        stage.settings.resolution = .{ .quality = quality };
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        const found = dots(pixels);
        errdefer std.debug.print("\n[below] in the shade, {t}: a pixel is {d:.2} of 255 beside those around it, {d:.1} at most\n", .{ quality, found[0], found[1] });
        if (support.printMode()) std.debug.print("\n[below] in the shade, {t}: a pixel is {d:.2} of 255 beside those around it, {d:.1} at most\n", .{ quality, found[0], found[1] });
        try std.testing.expect(found[0] < 0.6 and found[1] < 6);
    }
}

test "water, below: at a lower quality the shade of a pier lies in clear water without bands" {
    var stage = try fixture.day();
    defer stage.deinit();
    try planks(&stage);
    var sea = still;
    sea.color = .{ 0.02, 0.2, 0.28, 1 };
    // Windows' software driver draws the least at every quality: there this compares the same with itself.
    const water = try fixture.water(&stage, 0, sea);
    for ([_][2][3]f32{ .{ .{ 8, -2, 0 }, .{ 0, -2, -6 } }, .{ .{ 0.7, -1, 5 }, .{ 0, -5, -4 } } }, [_]f32{ 8, 30 }) |view, clarity| {
        stage.world.getComponentMut(water, components.Water).?.clarity = clarity;
        stage.view = fixture.lookingFrom(view[0], view[1]);
        var pictures: [3][]u8 = undefined;
        var drawn: usize = 0;
        defer for (pictures[0..drawn]) |pixels| allocator.free(pixels);
        for (&pictures, [_]rendering_settings.Resolution.Quality{ .standard, .balanced, .low }) |*pixels, quality| {
            stage.settings.resolution = .{ .quality = quality };
            pixels.* = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), large[0], large[1], stage.time, null, stage.settings);
            drawn += 1;
        }
        const balanced = bands(pictures[1], pictures[0]);
        const low = bands(pictures[2], pictures[0]);
        errdefer std.debug.print("\n[below] clear for {d} m, bands of {d:.2} of 255 at balanced and {d:.2} at low\n", .{ clarity, balanced, low });
        if (support.printMode()) std.debug.print("\n[below] clear for {d} m, bands of {d:.2} of 255 at balanced and {d:.2} at low\n", .{ clarity, balanced, low });
        try std.testing.expect(balanced < 0.35 and low < 0.35);
    }
}

test "water, below: a shadow on the surface has an edge without teeth, seen from below" {
    var stage = try fixture.day();
    defer stage.deinit();
    try planks(&stage);
    var sea = still;
    sea.color = .{ 0.02, 0.2, 0.28, 1 };
    sea.clarity = 30;
    _ = try fixture.water(&stage, 0, sea);
    // As wide as a player's: a narrower view has a finer map of the sun, and hides what this is about.
    const wide = 1280;
    const tall = 720;
    stage.view = fixture.lookingFrom(.{ 8, -2, 0 }, .{ 0, -2, -6 });
    const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, stage.settings);
    defer allocator.free(pixels);
    // The shadow of the plank nearest to the eye, whose edge falls from the left to the right here.
    const from = [2]usize{ 790, 20 };
    const size = [2]usize{ 140, 100 };
    const Seen = struct {
        fn at(all: []const u8, x: usize, y: usize) f64 {
            return lumaOf(all, wide, from[0] + x, from[1] + y);
        }
    };
    var darkest: f64 = 255;
    var brightest: f64 = 0;
    for (0..size[1]) |y| for (0..size[0]) |x| {
        darkest = @min(darkest, Seen.at(pixels, x, y));
        brightest = @max(brightest, Seen.at(pixels, x, y));
    };
    const half = 0.5 * (darkest + brightest);
    // In which row the shadow ends, column by column.
    var rows: [size[0]]f64 = undefined;
    for (&rows, 0..) |*row, x| {
        var y: usize = 1;
        while (y < size[1] - 1 and Seen.at(pixels, x, y) < half) y += 1;
        const before = Seen.at(pixels, x, y - 1);
        row.* = @as(f64, @floatFromInt(y)) - 1 + (half - before) / @max(Seen.at(pixels, x, y) - before, 1e-3);
    }
    var most: f64 = 0;
    for (rows[0 .. rows.len - 1], rows[1..]) |here, next| most = @max(most, @abs(next - here));
    errdefer std.debug.print("\n[below] a shadow {d:.0} darker from row {d:.0} to {d:.0} goes {d:.2} rows at most from one column to the next\n", .{ brightest - darkest, rows[0], rows[rows.len - 1], most });
    if (support.printMode()) std.debug.print("\n[below] a shadow {d:.0} darker from row {d:.0} to {d:.0} goes {d:.2} rows at most from one column to the next\n", .{ brightest - darkest, rows[0], rows[rows.len - 1], most });
    try std.testing.expect(brightest - darkest > 20 and rows[0] > 5 and rows[0] + 30 < rows[rows.len - 1] and rows[rows.len - 1] < size[1] - 5);
    try std.testing.expect(most < 1.25);
}

/// How far a square of 16 by 16 pixels is from the same one in the other picture, where that is most.
fn worstSquare(one: []const u8, other: []const u8) f64 {
    var most: f64 = 0;
    var y: u32 = 0;
    while (y + 16 <= height) : (y += 8) {
        var x: u32 = 0;
        while (x + 16 <= width) : (x += 8) {
            most = @max(most, @abs(stage_fixture.brightness(one, x, y, 16, 16) - stage_fixture.brightness(other, x, y, 16, 16)));
        }
    }
    return most;
}

/// Planks for 150 m over deep, clear water, and others across them: one who looks along them has shade and light on all of the way.
fn longPlanks(stage: *stage_fixture.Stage) !void {
    try stage.thing("cube", .{ 0, -8.5, 0 }, .{ 400, 1, 400 }, fixture.rock);
    var x: f32 = -21;
    while (x < 22) : (x += 6) try stage.thing("cube", .{ x, 1, -72 }, .{ 2.4, 0.12, 156 }, fixture.wood);
    var z: f32 = 0;
    while (z > -150) : (z -= 12) try stage.thing("cube", .{ -9, 1, z }, .{ 30, 0.12, 2 }, fixture.wood);
}

test "water, below: walking and turning, the shade lies where it is, whichever of the sun's kept maps it is asked for in" {
    for ([_]rendering_settings.Resolution.Quality{ .standard, .low }) |quality| {
        // Three maps that are kept and go round, one behind the other along the way, and a single one that is drawn anew. They end 5, 12
        // and 30 m ahead: this water shows next to nothing of what a map farther off holds.
        var pictures: [2][3][]u8 = undefined;
        var drawn: usize = 0;
        defer for (0..drawn) |index| allocator.free(pictures[index / 3][index % 3]);
        for (0..2) |which| {
            var stage = try fixture.day();
            defer stage.deinit();
            try longPlanks(&stage);
            for (stage.world.entitiesWith(components.LightComponent)) |entity| {
                const sun = stage.world.getComponentMut(entity, components.LightComponent).?;
                sun.shadow_cascades = if (which == 0) 3 else 1;
                sun.shadow_distance = 30;
                sun.cascade_blend = 0;
            }
            var sea = still;
            sea.size = .{ 400, 400, 0, 0 };
            sea.color = .{ 0.02, 0.2, 0.28, 1 };
            sea.clarity = 30;
            _ = try fixture.water(&stage, 0, sea);
            stage.renderer.keep_shadow_maps = which == 0;
            stage.settings.resolution = .{ .quality = quality };
            for (0..24) |step| {
                const along: f32 = @floatFromInt(step);
                stage.view = fixture.lookingFrom(.{ 4, -2, 6 - 0.25 * along }, .{ -14 + 1.5 * along, -4, -54 });
                try stage.frame();
                if (step % 8 != 7) continue;
                pictures[which][step / 8] = try stage.shown();
                drawn += 1;
            }
            // The maps have moved on: what the eye began with is no longer in their first corner.
            if (which == 0) for (stage.renderer.shadow_maps.windows[0..3]) |window| try std.testing.expect(window.x0 != 0 or window.y0 != 0);
        }
        for (pictures[0], pictures[1], 1..) |three, one, place| {
            const apart = [2]f64{ stage_fixture.apart(three, one), worstSquare(three, one) };
            errdefer std.debug.print("\n[below] at {t}, place {d}: three kept maps {d:.2} of 255 from a single one, a square by {d:.2}\n", .{ quality, place, apart[0], apart[1] });
            if (support.printMode()) std.debug.print("\n[below] at {t}, place {d}: three kept maps {d:.2} of 255 from a single one, a square by {d:.2}\n", .{ quality, place, apart[0], apart[1] });
            // A place looked up in the wrong map moves all of it by 0.65, or one square by 3.8 and more.
            try std.testing.expect(apart[0] < 0.5 and apart[1] < 3.2);
        }
    }
}

test "water, below: a camera that looks straight down is under water too, and one under its floor is not" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -6.5, 0 }, .{ 200, 1, 200 }, fixture.chalk);
    const lake = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, -1.5, 0 }, .{ 0.01, -6, -0.6 });
    const under = try stage.picture();
    defer allocator.free(under);
    const there = stage.world.getComponentMut(lake, components.Water).?;
    there.depth = 1;
    const dry = try stage.picture();
    defer allocator.free(dry);
    // Flat water is a lid that keeps the sun out, so it is held against no water.
    stage.world.removeComponent(lake, components.Water);
    const flat = try stage.picture();
    defer allocator.free(flat);
    const seen = stage_fixture.mean(under, width, width / 2 - 10, height / 2 - 10, 20, 20);
    const plain = stage_fixture.mean(dry, width, width / 2 - 10, height / 2 - 10, 20, 20);
    errdefer std.debug.print("\n[below] under {any}, dry {any}\n", .{ seen, plain });
    if (support.printMode()) std.debug.print("\n[below] under {any}, dry {any}\n", .{ seen, plain });
    try std.testing.expect(bluer(seen) > bluer(plain) + 40);
    // Not one byte of it is left in the cellar under the lake.
    try reference_picture.expectSame(flat, dry);
}

test "water, below: the ground is wet up to a little over the edge, and no farther" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.2, fixture.sand);
    var lapping = still;
    lapping.wave_height = 0.1;
    const lake = try fixture.water(&stage, 0, lapping);
    // Straight down on the edge: a metre of the picture is about 13 pixels.
    stage.view = fixture.lookingFrom(.{ 0, 8, 0.01 }, .{ 0, 0, 0 });
    const dry = try stage.picture();
    defer allocator.free(dry);
    stage.world.getComponentMut(lake, components.Water).?.wetness = 1;
    const wet = try stage.picture();
    defer allocator.free(wet);
    // The land rises towards -X: just over the edge, and half a metre over it.
    var darker: [2]f64 = undefined;
    for (&darker, [2]u32{ width / 2 - 3, width / 2 - 45 }) |*less, x| less.* = stage_fixture.brightness(dry, x, height / 2 - 8, 3, 16) - stage_fixture.brightness(wet, x, height / 2 - 8, 3, 16);
    errdefer std.debug.print("\n[below] wet by {any}\n", .{darker});
    if (support.printMode()) std.debug.print("\n[below] wet by {any}\n", .{darker});
    try std.testing.expect(darker[0] > 15);
    try std.testing.expect(@abs(darker[1]) < 0.5);
}

test "water, below: the floor of a pool is wet, and the room under it is dry" {
    var stage = try fixture.day();
    defer stage.deinit();
    // A pool a metre deep on a slab as thick as a hand is long, over a room.
    try stage.thing("cube", .{ 0, -1.1, 0 }, .{ 20, 0.2, 20 }, fixture.chalk);
    try stage.thing("cube", .{ 0, -4.5, 0 }, .{ 20, 1, 20 }, fixture.chalk);
    const lamp = try stage.world.createNamedEntity("Lamp");
    try stage.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, -2, 0)));
    try stage.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 20, .range = 12 });
    var shallow = still;
    shallow.size = .{ 18, 18, 0, 0 };
    shallow.depth = 1;
    const pool = try fixture.water(&stage, 0, shallow);
    // The pool's floor from over it, the room's from in it, and the slab from below.
    const views = [_]struct { from: [3]f32, to: [3]f32, wet: bool }{
        .{ .from = .{ 0, 5, 0.01 }, .to = .{ 0, 0, 0 }, .wet = true },
        .{ .from = .{ 0, -2.6, 3 }, .to = .{ 0, -4, 0 }, .wet = false },
        .{ .from = .{ 0, -3, 3 }, .to = .{ 0, -1.2, 0 }, .wet = false },
    };
    for (views, 0..) |view, index| {
        stage.view = fixture.lookingFrom(view.from, view.to);
        stage.world.getComponentMut(pool, components.Water).?.wetness = 0;
        const dry = try stage.picture();
        defer allocator.free(dry);
        stage.world.getComponentMut(pool, components.Water).?.wetness = 1;
        const wet = try stage.picture();
        defer allocator.free(wet);
        const darker = stage_fixture.brightness(dry, width / 2 - 8, height / 2 - 8, 16, 16) - stage_fixture.brightness(wet, width / 2 - 8, height / 2 - 8, 16, 16);
        errdefer std.debug.print("\n[below] view {d}: darker by {d:.1}\n", .{ index, darker });
        if (support.printMode()) std.debug.print("\n[below] view {d}: darker by {d:.1}\n", .{ index, darker });
        if (view.wet) try std.testing.expect(darker > 15) else try reference_picture.expectSame(dry, wet);
    }
}

test "water, below: a wall right where the water ends is wet all over, and the ground beside it is dry" {
    var stage = try fixture.day();
    defer stage.deinit();
    // A pool as wide as its water, whose floor lies deeper than one sees here.
    for ([_]f32{ -4, 4 }) |x| try stage.thing("cube", .{ x, -0.75, 0 }, .{ 5, 1.5, 10 }, fixture.chalk);
    for ([_]f32{ -3, 3 }) |z| try stage.thing("cube", .{ 0, -0.75, z }, .{ 3, 1.5, 4 }, fixture.chalk);
    var narrow = still;
    narrow.size = .{ 3, 2, 0, 0 };
    const pool = try fixture.water(&stage, -0.12, narrow);
    const views = [_]struct { from: [3]f32, to: [3]f32, wet: bool }{
        .{ .from = .{ -0.8, 1.6, 0.1 }, .to = .{ 1.5, -0.45, 0.2 }, .wet = true },
        .{ .from = .{ 0.3, 1.6, -0.9 }, .to = .{ -0.2, -0.45, 1 }, .wet = true },
        .{ .from = .{ -14, 16, 2 }, .to = .{ 1.5, -0.4, 0 }, .wet = true },
        .{ .from = .{ 1.9, 1.2, 0.01 }, .to = .{ 1.9, 0, 0 }, .wet = false },
    };
    for (views, 0..) |view, index| {
        stage.view = fixture.lookingFrom(view.from, view.to);
        stage.world.getComponentMut(pool, components.Water).?.wetness = 0;
        const dry = try stage.picture();
        defer allocator.free(dry);
        stage.world.getComponentMut(pool, components.Water).?.wetness = 1;
        const wet = try stage.picture();
        defer allocator.free(wet);
        // Of the few pixels in the middle, which all show the same wall or ground.
        const half: u32 = if (index == 2) 1 else 6;
        var least: i32 = 255;
        var most: i32 = 0;
        for (height / 2 - half..height / 2 + half) |y| for (width / 2 - half..width / 2 + half) |x| {
            const green = (y * width + x) * 4 + 1;
            const darker = @as(i32, dry[green]) - wet[green];
            least = @min(least, darker);
            most = @max(most, darker);
        };
        errdefer std.debug.print("\n[below] the edge, view {d}: darker by {d} to {d}\n", .{ index, least, most });
        if (support.printMode()) std.debug.print("\n[below] the edge, view {d}: darker by {d} to {d}\n", .{ index, least, most });
        // The deeper the water before the wall, the less of that comes through; but where a
        // pixel of it was dry it was not darker at all.
        if (view.wet) try std.testing.expect(least > 20) else try std.testing.expectEqual(0, most);
    }
}

test "water, below: a bay from under water and half out of it, kept to be looked at" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.beach(&stage);
    const bay = components.Water{ .size = .{ 400, 400, 0, 0 }, .resolution = 250, .wave_height = 0.12, .wave_length = 7, .color = .{ 0.01, 0.16, 0.2, 1 }, .clarity = 7, .direction = 170 };
    _ = try fixture.water(&stage, 0, bay);
    stage.time = 6;
    try fixture.photograph(&stage, "water-below.png", .{ 13, -0.9, 1 }, .{ 7, -0.75, -4.5 });
    try fixture.photograph(&stage, "water-below-up.png", .{ 22, -1.9, 1 }, .{ 16, 0.4, 5 });
    // The lens right where the large waves are.
    const level = components.water_mod.surfaceAt(.steady, &components.water_mod.waves(.steady, &bay), 9, 3, stage.time).height;
    try fixture.photograph(&stage, "water-half.png", .{ 9, level, 3 }, .{ 4, level - 0.1, -4 });
}
