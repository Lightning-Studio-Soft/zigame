//! **The clouds, drawn** (docs/RENDERING.md → "Clouds"), measured in pixels on
//! the headless renderer: a scene without any pays and changes nothing, one
//! picture is what a window comes to rest at, a camera on its way sees what a
//! picture taken there shows, a tower keeps its edge, the ground is dark where
//! the numbers say a cloud is, and no view of what a picture costs shows one.
//!
//! Three skies for a person to judge (noon, a storm, dusk) are written when a
//! folder `try-out` stands in the working directory, or into the one
//! `ZIGAME_TRY_OUT` names.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const refused_stills = @import("refused_stills.zig");
const passes = @import("passes.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const sky_clouds = @import("../environment/clouds.zig");
const cloud_cover = @import("../environment/cloud_cover.zig");
const views = @import("../debug_draw/views.zig");
const png = @import("../image/png.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const stage_fixture = @import("sky_stage_fixture.zig");
const Stage = stage_fixture.Stage;
const width = stage_fixture.width;
const height = stage_fixture.height;
const noon = stage_fixture.noon;
const lookingFrom = stage_fixture.lookingFrom;
const mean = stage_fixture.mean;
const brightness = stage_fixture.brightness;
const apart = stage_fixture.apart;
const keep = stage_fixture.keep;
const Clouds = components.Clouds;
const Environment = components.Environment;

/// Clouds that stand still.
const calm = Clouds{ .wind = .{ 0, 0, 0, 0 } };

test "clouds: a scene with none, with clouds of nothing or under a picture of a sky is drawn as before and holds nothing" {
    for ([_]Environment{ noon, .{ .sky = .hdri } }) |described| {
        var stage = try Stage.init(described);
        defer stage.deinit();
        try stage.land();
        const before = try stage.picture();
        defer allocator.free(before);
        try stage.cloud(if (described.sky == .hdri) calm else .{ .coverage = 0, .high_clouds = 0 });
        const after = try stage.picture();
        defer allocator.free(after);
        try reference_picture.expectExact(stage.device.repeats, before, after);
        try expect(stage.renderer.clouds == null);
        try expect(stage.renderer.pipeline.over_sky == null and stage.renderer.pipeline.before_main == null);
    }
}

test "clouds: they are gone from the frame, the passes and the card when the scene loses them" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    const clock = try passes.PassTimers.init(allocator, stage.device.device, stage.device.queue);
    defer if (clock) |timers| timers.deinit();
    const before = try stage.picture();
    defer allocator.free(before);
    for ([_]bool{ true, false }) |some| {
        if (some) try stage.cloud(calm) else stage.world.removeComponent(stage.sky, Clouds);
        if (clock) |timers| timers.beginFrame();
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        if (clock) |timers| {
            timers.endFrame();
            timers.finish();
            if (timers.latest()) |timed| {
                var walked = false;
                for (timed.slice()) |*pass| {
                    if (std.mem.startsWith(u8, pass.name.slice(), "cloud_")) walked = true;
                }
                try std.testing.expectEqual(some, walked);
            }
        }
        try std.testing.expectEqual(some, stage.renderer.clouds.?.clouds.holdsMemory());
        if (some) try reference_picture.expectNotSame(before, pixels) else try reference_picture.expectExact(stage.device.repeats, before, pixels);
    }
}

test "clouds: one picture is what a window settles at, and a still window rests" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    try stage.land();
    try stage.cloud(calm);
    const once = try stage.picture();
    defer allocator.free(once);
    for (0..9) |_| try stage.frame();
    const settled = try stage.shown();
    defer allocator.free(settled);
    try reference_picture.expectExact(stage.device.repeats, once, settled);
    const clouds = &stage.renderer.clouds.?.clouds;
    // The first frame of the window and the picture had no frame before them.
    try std.testing.expectEqual(@as(u32, 2), clouds.fresh);
    try std.testing.expectEqual(@as(u32, 8), clouds.kept);
    // A clock that runs back shows another moment: nothing is kept then.
    stage.time = 0;
    try stage.frame();
    try std.testing.expectEqual(@as(u32, 3), clouds.fresh);
}

test "clouds: a window on its way, among them too, shows what a picture taken there shows" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    try stage.cloud(calm);
    for ([_]struct { [3]f32, [3]f32, f32 }{
        // Turning under them, and rising through them at 180 metres a second.
        .{ .{ 0, 30, 0 }, .{ 0, 0, 0 }, 0.03 },
        .{ .{ 0, 1100, 0 }, .{ 0, 1.4, -2.7 }, 0 },
    }) |way| {
        for (0..24) |index| {
            const along: f32 = @floatFromInt(index);
            const turn = way[2] * along;
            const eye = [3]f32{ way[0][0] + way[1][0] * along, way[0][1] + way[1][1] * along, way[0][2] + way[1][2] * along };
            stage.view = lookingFrom(eye, .{ eye[0] + 1000 * @sin(turn), eye[1] + 200, eye[2] - 1000 * @cos(turn) });
            try stage.frame();
        }
        const window = try stage.shown();
        defer allocator.free(window);
        stage.time -= 1.0 / 60.0;
        const there = try stage.picture();
        defer allocator.free(there);
        const step = apart(window, there);
        errdefer std.debug.print("the window is {d:.2} from the picture\n", .{step});
        try expect(step < 2.5);
    }
    try expect(stage.renderer.clouds.?.clouds.kept > 40);
}

test "clouds: a tower before them keeps its edge, and what stands behind them is behind them" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    stage.view = lookingFrom(.{ 0, 2, 0 }, .{ 0, 60, -100 });
    // One near and one far over the layer, black: left and right.
    try stage.block(.{ -60, 50, -100 }, .{ 60, 200, 1 }, "#000000");
    try stage.block(.{ 6000, 6000, -10_000 }, .{ 6000, 8000, 10 }, "#000000");
    const open = try stage.picture();
    defer allocator.free(open);
    var closed = calm;
    closed.coverage = 1;
    closed.bottom = 600;
    closed.top = 1600;
    try stage.cloud(closed);
    const under = try stage.picture();
    defer allocator.free(under);
    const near = .{ brightness(open, 20, 40, 10, 10), brightness(under, 20, 40, 10, 10) };
    const far = .{ brightness(open, 135, 40, 10, 10), brightness(under, 135, 40, 10, 10) };
    errdefer std.debug.print("near {d:.1} then {d:.1}, far {d:.1} then {d:.1}\n", .{ near[0], near[1], far[0], far[1] });
    try expect(near[0] < 50 and near[1] < 50);
    try expect(far[0] < 80 and far[1] > far[0] + 40);
    // The row across the tower's side goes from it to the cloud in two pixels.
    const beside = brightness(under, 70, 45, 10, 1);
    try expect(beside > near[1] + 40);
    var steps: u32 = 0;
    for (0..width / 2) |x| {
        const share = (brightness(under, @intCast(x), 45, 1, 1) - near[1]) / (beside - near[1]);
        if (share > 0.2 and share < 0.6) steps += 1;
    }
    try expect(steps <= 2);
}

test "clouds: the ground is dark where the numbers put a cloud before the sun, and nowhere with no shadow" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    try stage.land();
    stage.view = lookingFrom(.{ 0, 1100, 1 }, .{ 0, 0, -300 });
    stage.view.fov_y = math.toRadians(100);
    try stage.cloud(calm);
    const shaded = try stage.picture();
    defer allocator.free(shaded);
    var bare = calm;
    bare.shadow = 0;
    try stage.cloud(bare);
    const even = try stage.picture();
    defer allocator.free(even);

    try stage.cloud(calm);
    const look = cloud_cover.lookup(&sky_clouds.of(&stage.world, 0).?, .{});
    const camera = stage.view.camera();
    const back = zm.inverse(camera.viewProjection(@as(f32, width) / @as(f32, height)));
    var lit = [2]f64{ 0, 0 };
    var counted = [2]f64{ 0, 0 };
    var row: u32 = 20;
    while (row < height) : (row += 3) for (0..width / 3) |third| {
        const column: u32 = @intCast(third * 3);
        const point = onLand(back, column, row) orelse continue;
        const light = cloud_cover.shade(&look, point, .{ 0, 1, 0 });
        const side: usize = if (light > 0.98) 0 else if (light < 0.2) 1 else continue;
        const bright = brightness(even, column, row, 1, 1);
        // The shade alone: the same pixel without it is the measure.
        lit[side] += brightness(shaded, column, row, 1, 1) / @max(bright, 1);
        counted[side] += 1;
    };
    errdefer std.debug.print("open {d:.2} of {d} places, under a cloud {d:.2} of {d}\n", .{ lit[0] / counted[0], counted[0], lit[1] / counted[1], counted[1] });
    try expect(counted[0] > 30 and counted[1] > 30);
    try expect(lit[0] / counted[0] > 0.93);
    try expect(lit[1] / counted[1] < 0.75);
}

/// The place of the ground a pixel shows.
fn onLand(back: math.Mat, column: u32, row: u32) ?[3]f32 {
    const x = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, width) * 2 - 1;
    const y = 1 - (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, height) * 2;
    const near = zm.mul(math.vec4(x, y, 0, 1), back);
    const far = zm.mul(math.vec4(x, y, 0.999, 1), back);
    const from = near / @as(math.Vec, @splat(near[3]));
    const to = far / @as(math.Vec, @splat(far[3]));
    if (!(to[1] < from[1])) return null;
    const share = from[1] / (from[1] - to[1]);
    return .{ from[0] + (to[0] - from[0]) * share, 0, from[2] + (to[2] - from[2]) * share };
}

test "clouds: a closed sky takes the sun out of the air, and lights the land grey" {
    var described = noon;
    described.air = true;
    described.air_density = 0.004;
    var stage = try Stage.init(described);
    defer stage.deinit();
    try stage.land();
    stage.view = lookingFrom(.{ 0, 30, 0 }, .{ 0, 20, -100 });
    const open = try stage.picture();
    defer allocator.free(open);
    var closed = calm;
    closed.coverage = 1;
    try stage.cloud(closed);
    const under = try stage.picture();
    defer allocator.free(under);
    // The land and the air before it, at the bottom of the picture.
    const before = brightness(open, 20, 60, 120, 25);
    const after = brightness(under, 20, 60, 120, 25);
    errdefer std.debug.print("{d:.1} under the open sky, {d:.1} under the closed one\n", .{ before, after });
    try expect(after < before * 0.8 and after > 8);
}

/// The light a shown value stands for: `aces_filmic` and the gamma after it,
/// the other way round.
fn lightOf(value: f64) f64 {
    const y = std.math.pow(f64, value / 255, 2.2);
    const a = 2.51 - 2.43 * y;
    const b = 0.03 - 0.59 * y;
    return (-b + @sqrt(b * b + 4 * a * 0.14 * y)) / (2 * a);
}

test "clouds: under a closed sky snow is as bright as the sky, and a mirror shows the clouds that are there" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    var closed = calm;
    closed.coverage = 1;
    try stage.cloud(closed);
    try stage.world.setComponent(stage.sky, components.Weather, .{ .kind = .clear, .begun = true, .heading = .clear, .change = 1, .snow_depth = 0.3 });
    try stage.thing("cube", .{ 0, -0.5, 0 }, .{ 60, 1, 60 }, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 0.9 });
    stage.view = lookingFrom(.{ 0, 5, 0 }, .{ 0.01, 1000, 0 });
    const overhead = try stage.picture();
    defer allocator.free(overhead);
    stage.view = lookingFrom(.{ 0, 5, 0 }, .{ 0.01, 0, 0 });
    const snow = try stage.picture();
    defer allocator.free(snow);
    const sky_light = lightOf(brightness(overhead, 40, 20, 80, 50));
    const snow_light = lightOf(brightness(snow, 40, 20, 80, 50));
    std.debug.print("under a closed sky: overhead {d:.3}, snow {d:.3} ({d:.2} of it)\n", .{ sky_light, snow_light, snow_light / sky_light });
    // Snow gives back nine tenths of what comes, and a closed sky is darker
    // toward the horizon: seven tenths of the light overhead is the least.
    try expect(snow_light >= 0.7 * sky_light and snow_light < 1.3 * sky_light);

    // A polished floor, looked at from 20 degrees over the horizon, against
    // the sky as high as that.
    stage.world.removeComponent(stage.sky, components.Weather);
    try stage.thing("cube", .{ 0, 0.5, 0 }, .{ 60, 1, 60 }, .{ .metallic = 1, .roughness = 0.03 });
    stage.view = lookingFrom(.{ 0, 3, 0 }, .{ 0, 3 - 3.64, -10 });
    const mirror = try stage.picture();
    defer allocator.free(mirror);
    stage.view = lookingFrom(.{ 0, 3, 0 }, .{ 0, 3 + 3.64, -10 });
    const above = try stage.picture();
    defer allocator.free(above);
    const seen = mean(above, width, 60, 40, 40, 10);
    const mirrored = mean(mirror, width, 60, 40, 40, 10);
    std.debug.print("the sky {d:.0} {d:.0} {d:.0}, mirrored {d:.0} {d:.0} {d:.0}\n", .{ seen[0], seen[1], seen[2], mirrored[0], mirrored[1], mirrored[2] });
    for (seen, mirrored) |straight, back| {
        const share = lightOf(back) / lightOf(straight);
        // The mirror has the mean of such a layer at that height, which is
        // within a twentieth of the drawn one's all around. One place of it is
        // four fifths of the mean to half as bright again, and this looks at one.
        try expect(share > 0.65 and share < 1.3);
    }
}

/// The storm of `clouds-storm.png`: nearly closed, high towers, a sun over it.
const storm = Clouds{ .coverage = 0.95, .kind = 0.85, .bottom = 700, .top = 5200, .density = 2.4, .high_clouds = 0, .wind = .{ 0, 0, 0, 0 } };

/// That storm as a card of its own draws it, 320 by 180, the land from row 152
/// on. Caller frees.
fn stormy() ![]u8 {
    var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = 13 });
    defer stage.deinit();
    try stage.land();
    try stage.cloud(storm);
    stage.view = lookingFrom(.{ 0, 30, 0 }, .{ 0, 380, -1000 });
    return headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), 320, 180, 0, null, .{ .cloud_quality = .high });
}

test "clouds: far away under a closed layer no speck is brighter than what is beside it" {
    const pixels = try stormy();
    defer allocator.free(pixels);
    var worst: f64 = 0;
    for (110..151) |y| for (4..316) |x| {
        var row: [9]f64 = undefined;
        for (&row, x - 4..) |*bright, at| {
            const color = mean(pixels, 320, @intCast(at), @intCast(y), 1, 1);
            bright.* = (color[0] + color[1] + color[2]) / 3;
        }
        const here = row[4];
        std.mem.sort(f64, &row, {}, std.sort.asc(f64));
        worst = @max(worst, here - row[4]);
    };
    errdefer std.debug.print("a pixel is {d:.1} over its row's middle\n", .{worst});
    try expect(worst < 12);
}

test "clouds: a closed layer goes on to the land, and no bright ring is left under it" {
    const pixels = try stormy();
    defer allocator.free(pixels);
    const deck = mean(pixels, 320, 0, 95, 320, 10);
    var brightest: f64 = 0;
    for (130..151) |y| brightest = @max(brightest, mean(pixels, 320, 0, @intCast(y), 320, 1)[1]);
    errdefer std.debug.print("a row of {d:.0} under a layer of {d:.0}\n", .{ brightest, deck[1] });
    try expect(brightest < deck[1] * 1.35);
}

test "clouds: every view of what a picture costs is the same with them" {
    var scene = try Scene.init();
    defer scene.deinit();
    const sky = components.environment_mod.owner(&scene.session.world) orelse try scene.spawn("Sky", "{\"Environment\":{}}");
    scene.session.world.getComponentMut(sky, Environment).?.sky = .atmosphere;
    _ = try scene.spawn("Block", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    _ = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[9,1,9]},\"MeshRenderer\":{\"mesh\":\"plane\"}}");
    var before: [views.View.all.len][]u8 = undefined;
    for (views.View.all, &before) |view, *bytes| bytes.* = try shoot(&scene, view);
    defer for (before) |bytes| allocator.free(bytes);
    try scene.session.world.setComponent(sky, Clouds, calm);
    for (views.View.all, before) |view, bytes| {
        errdefer std.debug.print("the {s} view\n", .{@tagName(view)});
        const after = try shoot(&scene, view);
        defer allocator.free(after);
        try reference_picture.expectExact(scene.device.repeats, bytes, after);
    }
    try expect(scene.renderer.world.clouds != null);
}

fn shoot(scene: *Scene, view: views.View) ![]u8 {
    const path = ".zigame/screenshots/clouds.png";
    var seen: views.Seen = .{};
    try scene.session.ops().screenshot(.{ .path = path, .width = width, .height = height, .view = view, .seen = &seen });
    const bytes = try scene.session.project.readFile(allocator, path, 1 << 24);
    defer allocator.free(bytes);
    return (try png.decode(allocator, bytes)).rgba;
}

test "clouds: noon with a few, a storm and dusk from a hill each look like it" {
    const skies = [_]struct { name: []const u8, hour: f32, clouds: Clouds, eye: [3]f32, at: [3]f32 }{
        .{ .name = "clouds-noon.png", .hour = 11, .clouds = calm, .eye = .{ 0, 30, 0 }, .at = .{ 0, 280, -1000 } },
        .{ .name = "clouds-storm.png", .hour = 13, .clouds = storm, .eye = .{ 0, 30, 0 }, .at = .{ 0, 380, -1000 } },
        // The sun sets in −X.
        .{ .name = "clouds-dusk.png", .hour = 17.85, .clouds = calm, .eye = .{ 0, 300, 0 }, .at = .{ -1000, 420, 150 } },
    };
    const wide = 320;
    const tall = 180;
    const over_land = 100;
    var looks: [skies.len][3]f64 = undefined;
    for (skies, &looks) |sky, *look| {
        var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = sky.hour });
        defer stage.deinit();
        try stage.land();
        try stage.cloud(sky.clouds);
        stage.view = lookingFrom(sky.eye, sky.at);
        // As a card of its own draws them, whatever this one is.
        const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, 0, null, .{ .cloud_quality = .high });
        defer allocator.free(pixels);
        try keep(sky.name, wide, tall, pixels);
        look.* = mean(pixels, wide, 0, 0, wide, over_land);
        if (sky.hour != 11) continue;
        // Blue and white both: a few clouds, not a haze.
        var white: u32 = 0;
        var blue: u32 = 0;
        for (0..wide * over_land) |index| {
            const pixel = pixels[index * 4 ..][0..3];
            const over = @as(i32, pixel[2]) - pixel[0];
            if (over > 60) blue += 1;
            if (over < 25 and pixel[0] > 170) white += 1;
        }
        errdefer std.debug.print("{d} blue and {d} white of {d}\n", .{ blue, white, wide * over_land });
        try expect(blue > wide * over_land / 10 and white > wide * over_land / 10);
    }
    errdefer for (skies, looks) |sky, look| std.debug.print("{s}: {d:.0} {d:.0} {d:.0}\n", .{ sky.name, look[0], look[1], look[2] });
    // The storm is darker than noon and has no blue; dusk is red.
    try expect(looks[1][1] < looks[0][1] * 0.85);
    try expect(looks[1][2] - looks[1][0] < 20);
    try expect(looks[2][0] > looks[2][2] * 1.15);
}

test "clouds: a still has them, whichever piece of its work is refused" {
    var stage = try Stage.init(noon);
    defer stage.deinit();
    try stage.land();
    try stage.cloud(calm);
    const stills: refused_stills.Scene = .{ .device = stage.device, .world = &stage.world, .camera = stage.view, .width = width, .height = height };
    try stills.expectWhole();
}
