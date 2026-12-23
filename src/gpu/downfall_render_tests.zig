//! **Rain, snow and sand, drawn** (docs/RENDERING.md → "Rain, snow and sand"),
//! in pixels on the headless renderer: dry weather pays and changes nothing, a
//! roof the camera does not see keeps its place dry, the map that knows it is
//! drawn only when something is another, a lamp lights what falls by it, and
//! no view of what a picture costs shows a drop.
//!
//! Three streets and a yard by day and by night are written for a person where
//! `sky_stage_fixture.keep` finds a folder for them.
const std = @import("std");
const headless = @import("headless.zig");
const passes = @import("passes.zig");
const reference_picture = @import("reference_picture.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const views = @import("../debug_draw/views.zig");
const png = @import("../image/png.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;
const stage_fixture = @import("sky_stage_fixture.zig");
const Stage = stage_fixture.Stage;
const width = stage_fixture.width;
const height = stage_fixture.height;
const lookingFrom = stage_fixture.lookingFrom;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Weather = components.Weather;

/// The same grey sky whatever falls from it: rain, snow, sand.
fn weather(fall: [3]f32) Weather {
    return .{
        .kind = .rain,
        .begun = true,
        .heading = .rain,
        .change = 1,
        .now_sky = .{ 1, 0.3, 0.6, 0 },
        .now_fall = .{ fall[0], fall[1], fall[2], 0 },
        .now_wind = .{ 4, 0, 0, 0 },
    };
}

fn rainy(stage: *Stage, fall: [3]f32) !void {
    try stage.world.setComponent(stage.sky, Weather, weather(fall));
}

/// A stage that looks down at the land from under two metres, whose sun has no
/// shadow map: only the rain can ask for what is over it.
fn yard() !Stage {
    var stage = try Stage.init(stage_fixture.noon);
    errdefer stage.deinit();
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.cast_shadows = false;
    try stage.land();
    stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
    stage.time = 3;
    return stage;
}

/// How much of the picture is another than without what falls.
fn fallen(stage: *Stage, fall: [3]f32) !f64 {
    try rainy(stage, .{ 0, 0, 0 });
    const dry = try stage.picture();
    defer allocator.free(dry);
    try rainy(stage, fall);
    const wet = try stage.picture();
    defer allocator.free(wet);
    return stage_fixture.apart(dry, wet);
}

test "downfall: no weather, and one in which nothing falls, is drawn as before and holds nothing" {
    var stage = try yard();
    defer stage.deinit();
    const before = try stage.picture();
    defer allocator.free(before);
    try stage.world.setComponent(stage.sky, Weather, .{ .kind = .clear });
    const after = try stage.picture();
    defer allocator.free(after);
    // By the pipelines that know of a weather: the same numbers, another program.
    try reference_picture.expectSame(before, after);
    try expect(stage.renderer.downfall == null and stage.renderer.pipeline.last_before_main == null);
}

test "downfall: rain, snow and sand each show, and are gone from the passes and the card when they end" {
    var stage = try yard();
    defer stage.deinit();
    const clock = try passes.PassTimers.init(allocator, stage.device.device, stage.device.queue);
    defer if (clock) |timers| timers.deinit();
    try rainy(&stage, .{ 0, 0, 0 });
    const dry = try stage.picture();
    defer allocator.free(dry);
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0.4, 0.4, 0 }, .{ 0, 0, 0 } }) |fall| {
        const some = fall[0] + fall[1] + fall[2] > 0;
        try rainy(&stage, fall);
        if (clock) |timers| timers.beginFrame();
        const pixels = try stage.picture();
        defer allocator.free(pixels);
        if (clock) |timers| {
            timers.endFrame();
            timers.finish();
            if (timers.latest()) |timed| {
                var seen: u32 = 0;
                for (timed.slice()) |*pass| {
                    if (std.mem.startsWith(u8, pass.name.slice(), "rain")) seen += 1;
                }
                // The map, the drops and the draw.
                try expectEqual(@as(u32, if (some) 3 else 0), seen);
            }
        }
        errdefer std.debug.print("with {any}\n", .{fall});
        try expectEqual(some, stage.renderer.downfall.?.downfall.holdsMemory());
        if (some) try reference_picture.expectNotSame(dry, pixels) else try reference_picture.expectExact(stage.device.repeats, dry, pixels);
    }
}

test "downfall: it is dry under a roof the camera does not see, for as long as the roof is there" {
    var stage = try yard();
    defer stage.deinit();
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |fall| try expect(try fallen(&stage, fall) > 0.02);
    try stage.block(.{ 0, 5, 0 }, .{ 90, 0.2, 90 }, "#808080");
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |fall| {
        errdefer std.debug.print("under a roof with {any}\n", .{fall});
        try expectEqual(@as(f64, 0), try fallen(&stage, fall));
    }
    // One that throws no shadow lets the rain through, as it does the light.
    const roof = stage.world.entitiesWith(components.MeshRenderer)[1];
    stage.world.getComponentMut(roof, components.MeshRenderer).?.cast_shadows = false;
    try expect(try fallen(&stage, .{ 1, 0, 0 }) > 0.02);
}

test "downfall: a roof whose draws are kept keeps its place dry, where no light casts, and when it has just been moved" {
    var stage = try yard();
    defer stage.deinit();
    // Ordinary things, a hundred of them, and none in the camera's view: their
    // kept rows are all there is of them in the frame.
    for (0..100) |index| {
        const across: f32 = @floatFromInt(index % 10);
        const along: f32 = @floatFromInt(index / 10);
        try stage.block(.{ across * 9 - 40.5, 5, along * 9 - 40.5 }, .{ 9, 0.2, 9 }, "#808080");
    }
    const falls = [_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    for ([_][]const u8{ "still", "moved" }) |what| {
        for (falls) |fall| {
            errdefer std.debug.print("a {s} roof with {any}\n", .{ what, fall });
            try expectEqual(@as(f64, 0), try fallen(&stage, fall));
            const downfall = &stage.renderer.downfall.?.downfall;
            try expect(stage.renderer.shadow_maps.choosing and downfall.planned);
        }
        // The window's own map as well, frame after frame.
        try rainy(&stage, falls[0]);
        for (0..10) |_| try stage.frame();
        const window = try stage.shown();
        defer allocator.free(window);
        stage.time -= 1.0 / 60.0;
        const once = try stage.picture();
        defer allocator.free(once);
        try reference_picture.expectExact(stage.device.repeats, once, window);
        for (stage.world.entitiesWith(components.MeshRenderer)[1..]) |entity| stage.world.getComponentMut(entity, Transform).?.position[1] += 1;
        try stage.frame();
    }
    for (stage.world.entitiesWith(components.MeshRenderer)[1..]) |entity| stage.world.getComponentMut(entity, Transform).?.position[0] += 500;
    try expect(try fallen(&stage, falls[0]) > 0.02);
}

test "downfall: it is dry under a roof where no shadow map is kept" {
    var stage = try yard();
    defer stage.deinit();
    stage.renderer.keep_shadow_maps = false;
    try expect(try fallen(&stage, .{ 1, 0, 0 }) > 0.02);
    // Out of the camera's view: in the frame's draws for the map alone.
    try stage.block(.{ 0, 5, 0 }, .{ 90, 0.2, 90 }, "#808080");
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |fall| {
        errdefer std.debug.print("under a roof with {any}\n", .{fall});
        try expectEqual(@as(f64, 0), try fallen(&stage, fall));
        try expect(!stage.renderer.shadow_maps.choosing and !stage.renderer.downfall.?.downfall.planned);
    }
}

test "downfall: a picture from elsewhere leaves the window's map from above as it was" {
    var stage = try yard();
    defer stage.deinit();
    try stage.block(.{ 3, 1, -6 }, .{ 1, 2, 1 }, "#808080");
    try rainy(&stage, .{ 1, 0, 0 });
    for (0..3) |_| try stage.frame();
    const downfall = &stage.renderer.downfall.?.downfall;
    try expectEqual(@as(u32, 1), downfall.maps_drawn);
    const window = stage.view;
    stage.view = lookingFrom(.{ 60, 1.8, 0 }, .{ 60, 0, -4 });
    const elsewhere = try stage.picture();
    defer allocator.free(elsewhere);
    // The picture drew one of its own.
    try expectEqual(@as(u32, 2), downfall.maps_drawn);
    stage.view = window;
    for (0..3) |_| try stage.frame();
    try expectEqual(@as(u32, 2), downfall.maps_drawn);
}

test "downfall: drops leave no trail in a picture that is rebuilt over time" {
    var stage = try yard();
    defer stage.deinit();
    try rainy(&stage, .{ 1, 0, 0 });
    stage.settings.resolution = .{ .scale = 0.5 };
    for (0..4) |_| try stage.frame();
    // They lie over the whole picture, so its history has none to doubt.
    try expect(stage.renderer.layer_change == null);
    const wide = try stage.shown();
    defer allocator.free(wide);
    try rainy(&stage, .{ 0, 0, 0 });
    for (0..3) |_| try stage.frame();
    const after = try stage.shown();
    defer allocator.free(after);
    // Dry from the first, at the same moment.
    var other = try yard();
    defer other.deinit();
    try rainy(&other, .{ 0, 0, 0 });
    other.settings.resolution = .{ .scale = 0.5 };
    for (0..7) |_| try other.frame();
    const dry = try other.shown();
    defer allocator.free(dry);
    const fell = stage_fixture.apart(wide, dry);
    const left = stage_fixture.apart(after, dry);
    errdefer std.debug.print("drops change {d:.3}, and leave {d:.3}\n", .{ fell, left });
    try expect(fell > 0.02);
    try expect(left < fell * 0.2);
}

test "downfall: the map from above is drawn once while nothing moves, and again for a caster or a camera that goes away" {
    var stage = try yard();
    defer stage.deinit();
    try stage.block(.{ 3, 1, -6 }, .{ 1, 2, 1 }, "#808080");
    const box = stage.world.entitiesWith(components.MeshRenderer)[1];
    try rainy(&stage, .{ 1, 0, 0 });
    for (0..4) |_| try stage.frame();
    const downfall = &stage.renderer.downfall.?.downfall;
    try expectEqual(@as(u32, 1), downfall.maps_drawn);
    stage.world.getComponentMut(box, Transform).?.position[0] += 1;
    for (0..3) |_| try stage.frame();
    try expectEqual(@as(u32, 2), downfall.maps_drawn);
    // Far outside of it another may move as it likes.
    try stage.block(.{ 300, 1, -6 }, .{ 1, 2, 1 }, "#808080");
    for (0..3) |_| try stage.frame();
    try expectEqual(@as(u32, 2), downfall.maps_drawn);
    // Four metres on is still its middle, twenty are not.
    stage.view = lookingFrom(.{ 4, 1.8, 0 }, .{ 4, 0, -4 });
    try stage.frame();
    try expectEqual(@as(u32, 2), downfall.maps_drawn);
    stage.view = lookingFrom(.{ 20, 1.8, 0 }, .{ 20, 0, -4 });
    for (0..3) |_| try stage.frame();
    try expectEqual(@as(u32, 3), downfall.maps_drawn);
}

test "downfall: one picture is what a window that stands still shows" {
    var stage = try yard();
    defer stage.deinit();
    try stage.block(.{ -2, 3, -5 }, .{ 3, 0.2, 3 }, "#808080");
    try rainy(&stage, .{ 0.6, 0.6, 0 });
    // The clouds' own history has settled by then (`clouds_render_tests.zig`).
    for (0..10) |_| try stage.frame();
    const window = try stage.shown();
    defer allocator.free(window);
    stage.time -= 1.0 / 60.0;
    const once = try stage.picture();
    defer allocator.free(once);
    try reference_picture.expectExact(stage.device.repeats, once, window);
}

test "downfall: at night rain is seen by a lamp" {
    var stage = try yard();
    defer stage.deinit();
    stage.world.getComponentMut(stage.sky, components.Environment).?.time_of_day = 0;
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.intensity = 0;
    const dark = try fallen(&stage, .{ 1, 0, 0 });
    const lamp = try stage.world.createNamedEntity("Lamp");
    try stage.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 3, -4)));
    try stage.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 40, .range = 15 });
    const lit = try fallen(&stage, .{ 1, 0, 0 });
    errdefer std.debug.print("{d:.4} in the dark, {d:.4} by a lamp\n", .{ dark, lit });
    try expect(lit > 0.02 and lit > dark * 2);
}

test "downfall: an orthographic camera sees rain by a lamp that is far before it" {
    var stage = try yard();
    defer stage.deinit();
    stage.world.getComponentMut(stage.sky, components.Environment).?.time_of_day = 0;
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.intensity = 0;
    stage.view = lookingFrom(.{ 0, 4, 0 }, .{ 0, 4, -10 });
    stage.view.mode = .orthographic;
    stage.view.ortho_size = 4;
    stage.view.far = 60;
    const dark = try fallen(&stage, .{ 1, 0, 0 });
    // Not among the lights of the space before the camera.
    const lamp = try stage.world.createNamedEntity("Lamp");
    try stage.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 4, -20)));
    try stage.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 60, .range = 6 });
    const lit = try fallen(&stage, .{ 1, 0, 0 });
    errdefer std.debug.print("orthographic: {d:.4} in the dark, {d:.4} by a lamp twenty metres off\n", .{ dark, lit });
    try expect(lit > 0.02 and lit > dark * 2);
}

test "downfall: the weather's haze fades the land and the sky alike, as fog or as the scene's air" {
    for ([_]bool{ false, true }) |air| {
        var stage = try yard();
        defer stage.deinit();
        stage.world.getComponentMut(stage.sky, components.Environment).?.air = air;
        stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 1.8, -100 });
        try rainy(&stage, .{ 0, 0, 0 });
        const clear = try stage.picture();
        defer allocator.free(clear);
        var thick = weather(.{ 0, 0, 0 });
        thick.now_sky[3] = 0.06;
        try stage.world.setComponent(stage.sky, Weather, thick);
        const foggy = try stage.picture();
        defer allocator.free(foggy);
        // The rows over and under the horizon.
        const edge = @abs(stage_fixture.brightness(foggy, 0, 38, width, 4) - stage_fixture.brightness(foggy, 0, 48, width, 4));
        const before = @abs(stage_fixture.brightness(clear, 0, 38, width, 4) - stage_fixture.brightness(clear, 0, 48, width, 4));
        errdefer std.debug.print("air {}: a step of {d:.1} at the horizon, {d:.1} in clear air\n", .{ air, edge, before });
        // The scene's air has softened the clear one already.
        try expect(before > 5 and edge < before / 3);
    }
    // Sand in it is yellow.
    var stage = try yard();
    defer stage.deinit();
    var storm = weather(.{ 0, 0, 1 });
    storm.now_sky[3] = 0.06;
    try stage.world.setComponent(stage.sky, Weather, storm);
    stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 1.8, -100 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    const middle = stage_fixture.mean(pixels, width, 0, 35, width, 20);
    errdefer std.debug.print("a sandstorm is {d:.0} {d:.0} {d:.0}\n", .{ middle[0], middle[1], middle[2] });
    try expect(middle[0] > middle[2] * 1.2);
}

/// A picture large enough for the shape of what falls, less the same without.
fn onlyFalling(stage: *Stage, fall: [3]f32, wind: f32, wide: u32, tall: u32) ![]f32 {
    var there = weather(fall);
    there.now_wind = .{ wind, 0, 0, 0 };
    var seen: [2][]u8 = undefined;
    for (&seen, [_]f32{ 0, 1 }) |*pixels, share| {
        there.now_fall = .{ fall[0] * share, fall[1] * share, fall[2] * share, 0 };
        try stage.world.setComponent(stage.sky, Weather, there);
        pixels.* = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, .{ .weather_quality = .high });
    }
    defer for (seen) |pixels| allocator.free(pixels);
    const left = try allocator.alloc(f32, wide * tall);
    for (left, 0..) |*out, index| {
        out.* = 0;
        for (0..3) |channel| out.* += (@as(f32, @floatFromInt(seen[1][index * 4 + channel])) - @as(f32, @floatFromInt(seen[0][index * 4 + channel]))) / 3;
    }
    return left;
}

test "downfall: a snowflake stays round in a hard wind" {
    const wide = 640;
    const tall = 360;
    var stage = try yard();
    defer stage.deinit();
    const flakes = try onlyFalling(&stage, .{ 0, 1, 0 }, 12, wide, tall);
    defer allocator.free(flakes);
    // The steps up and down the picture over those along it: 1 for what is
    // round, more for what lies flat.
    var across: f64 = 0;
    var along: f64 = 0;
    for (0..tall - 1) |y| for (0..wide - 1) |x| {
        const here = flakes[y * wide + x];
        across += @abs(flakes[(y + 1) * wide + x] - here);
        along += @abs(flakes[y * wide + x + 1] - here);
    };
    errdefer std.debug.print("{d:.2} times as flat as round\n", .{across / along});
    try expect(along > 0 and across < along * 1.8);
}

test "downfall: snow fills a street the wind blows across" {
    const wide = 320;
    const tall = 180;
    var stage = try yard();
    defer stage.deinit();
    try stage.block(.{ -9, 3.5, -10 }, .{ 6, 7, 30 }, "#403028");
    try stage.block(.{ 9, 3.5, -10 }, .{ 6, 7, 30 }, "#403028");
    stage.view = lookingFrom(.{ 0, 1.7, 3 }, .{ 0, 2, -10 });
    const flakes = try onlyFalling(&stage, .{ 0, 0.8, 0 }, 4, wide, tall);
    defer allocator.free(flakes);
    // The side behind the wall, and the side the wind blows at.
    var sides: [2]u32 = @splat(0);
    for (flakes, 0..) |step, index| {
        const x = index % wide;
        if (step <= 6) continue;
        if (x < 128) sides[0] += 1;
        if (x >= 192) sides[1] += 1;
    }
    errdefer std.debug.print("snow in {d} pixels behind the wall, in {d} before the other\n", .{ sides[0], sides[1] });
    try expect(sides[1] > 100 and sides[0] * 2 > sides[1]);
}

test "downfall: blown sand has grains lighter and darker than what is behind them" {
    const wide = 640;
    const tall = 360;
    var stage = try yard();
    defer stage.deinit();
    const grains = try onlyFalling(&stage, .{ 0, 0, 1 }, 4, wide, tall);
    defer allocator.free(grains);
    // A grain is thin: what is three rows over and under it is not of it.
    var lighter: f64 = 0;
    var darker: f64 = 0;
    for (3..tall - 3) |y| for (0..wide) |x| {
        const step = grains[y * wide + x] - (grains[(y - 3) * wide + x] + grains[(y + 3) * wide + x]) / 2;
        if (step > 15) lighter += 1;
        if (step < -15) darker += 1;
    };
    errdefer std.debug.print("{d} pixels lighter, {d} darker\n", .{ lighter, darker });
    const some = 0.0006 * wide * tall;
    try expect(lighter > some and darker > some);
}

test "downfall: a yard by day and by night in rain, snow and sand" {
    for ([_]struct { name: []const u8, haze: f32, fall: [3]f32, wind: f32, wetness: f32 = 0, snow: f32 = 0 }{
        .{ .name = "yard-rain", .haze = 0.006, .fall = .{ 0.8, 0, 0 }, .wind = 3, .wetness = 1 },
        .{ .name = "yard-snow", .haze = 0.008, .fall = .{ 0, 0.8, 0 }, .wind = 1.5, .snow = 0.12 },
        .{ .name = "yard-sand", .haze = 0.05, .fall = .{ 0, 0, 1 }, .wind = 14 },
    }) |kind| for ([_]f32{ 14, 0 }) |hour| {
        var there = weather(kind.fall);
        there.now_sky[3] = kind.haze;
        there.now_wind = .{ kind.wind, 0, 0, 0 };
        there.wetness = kind.wetness;
        there.snow_depth = kind.snow;
        var name: [64]u8 = undefined;
        try stage_fixture.yard(try std.fmt.bufPrint(&name, "{s}-{s}.png", .{ kind.name, if (hour == 0) "night" else "day" }), hour, there);
    };
}

test "downfall: every view of what a picture costs is the same with it" {
    var scene = try Scene.init();
    defer scene.deinit();
    const sky = components.environment_mod.owner(&scene.session.world) orelse try scene.spawn("Sky", "{\"Environment\":{}}");
    scene.session.world.getComponentMut(sky, components.Environment).?.sky = .atmosphere;
    _ = try scene.spawn("Block", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    _ = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[9,1,9]},\"MeshRenderer\":{\"mesh\":\"plane\"}}");
    try scene.session.world.setComponent(sky, Weather, weather(.{ 0, 0, 0 }));
    var before: [views.View.all.len][]u8 = undefined;
    for (views.View.all, &before) |view, *bytes| bytes.* = try shoot(&scene, view);
    defer for (before) |bytes| allocator.free(bytes);
    try scene.session.world.setComponent(sky, Weather, weather(.{ 1, 1, 1 }));
    for (views.View.all, before) |view, bytes| {
        errdefer std.debug.print("the {s} view\n", .{@tagName(view)});
        const after = try shoot(&scene, view);
        defer allocator.free(after);
        try reference_picture.expectExact(scene.device.repeats, bytes, after);
    }
    try expect(scene.renderer.world.downfall != null);
}

fn shoot(scene: *Scene, view: views.View) ![]u8 {
    const path = ".zigame/screenshots/downfall.png";
    var seen: views.Seen = .{};
    try scene.session.ops().screenshot(.{ .path = path, .width = width, .height = height, .view = view, .seen = &seen });
    const bytes = try scene.session.project.readFile(allocator, path, 1 << 24);
    defer allocator.free(bytes);
    return (try png.decode(allocator, bytes)).rgba;
}

test "downfall: a street with a covered passage in rain at night, in snow and in sand" {
    const wide = 320;
    const tall = 180;
    for ([_]struct { name: []const u8, hour: f32, haze: f32, fall: [3]f32 }{
        .{ .name = "downfall-rain.png", .hour = 0, .haze = 0.004, .fall = .{ 1, 0, 0 } },
        .{ .name = "downfall-snow.png", .hour = 11, .haze = 0.006, .fall = .{ 0, 0.8, 0 } },
        .{ .name = "downfall-sand.png", .hour = 11, .haze = 0.06, .fall = .{ 0, 0, 1 } },
    }) |street| {
        var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = street.hour });
        defer stage.deinit();
        try stage.land();
        try stage.block(.{ -9, 3.5, -10 }, .{ 6, 7, 30 }, "#8a5a4a");
        try stage.block(.{ 9, 3.5, -10 }, .{ 6, 7, 30 }, "#8d877a");
        try stage.block(.{ 0, 4.6, -14 }, .{ 12.5, 0.3, 8 }, "#5f5648");
        if (street.hour == 0) {
            for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.intensity = 0;
            for ([_][3]f32{ .{ -5, 5, -4 }, .{ 4, 4, -14 }, .{ 5, 5, -22 } }) |at| {
                const lamp = try stage.world.createNamedEntity("Lamp");
                try stage.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])));
                try stage.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.72, 0.4, 1 }, .intensity = 60, .range = 22 });
            }
        }
        var there = weather(street.fall);
        there.now_sky[3] = street.haze;
        try stage.world.setComponent(stage.sky, Weather, there);
        stage.view = lookingFrom(.{ 0, 1.7, 3 }, .{ 0, 2, -10 });
        stage.time = 3;
        const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, .{ .weather_quality = .high });
        defer allocator.free(pixels);
        try stage_fixture.keep(street.name, wide, tall, pixels);
        try expectEqual(@as(u32, 1), stage.renderer.downfall.?.downfall.maps_drawn);
    }
}
