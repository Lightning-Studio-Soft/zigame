//! **The weather where something else moves or stands before it**, in pixels on
//! the headless renderer (docs/RENDERING.md → "Clouds", "Rain, snow and sand",
//! "Wet and snowed-on ground"): the floating origin comes after a camera that
//! has gone far, a sky turns from rain to snow, a camera steps over a border of
//! the map from above, a roof with an ink line comes and goes, and what falls is
//! seen through glass, over a lake and with a picture smoothed over time.
const std = @import("std");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const weather_rules = @import("../environment/weather.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const ShownShapes = @import("../animation/shown_shapes.zig").ShownShapes;
const Cloths = @import("../cloth/cloth.zig").Cloths;
const rendering_settings = @import("../project/rendering_settings.zig");
const WeatherQuality = rendering_settings.WeatherQuality;
const stage_fixture = @import("sky_stage_fixture.zig");
const Stage = stage_fixture.Stage;
const lookingFrom = stage_fixture.lookingFrom;
const brightness = stage_fixture.brightness;
const apart = stage_fixture.apart;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Weather = components.Weather;

/// The same grey sky whatever falls from it, and nothing lies yet.
fn falling(rain: f32, snow: f32) Weather {
    return .{
        .kind = .rain,
        .begun = true,
        .heading = .rain,
        .change = 1,
        .now_sky = .{ 1, 0.3, 0.6, 0 },
        .now_fall = .{ rain, snow, 0, 0 },
        .now_wind = .{ 4, 0, 0, 0 },
    };
}

/// A weather that is over, and what it left: how wet, and metres of snow.
fn left(wetness: f32, snow: f32) Weather {
    return .{ .kind = .clear, .begun = true, .heading = .clear, .change = 1, .wetness = wetness, .snow_depth = snow };
}

/// A noon whose sun has no shadow map: only the weather asks what is over a place.
fn outdoors() !Stage {
    return outdoorsUnder(stage_fixture.noon);
}

fn outdoorsUnder(sky: components.Environment) !Stage {
    var stage = try Stage.init(sky);
    errdefer stage.deinit();
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.cast_shadows = false;
    stage.time = 3;
    return stage;
}

fn set(stage: *Stage, there: Weather) !void {
    try stage.world.setComponent(stage.sky, Weather, there);
}

fn pictureIn(stage: *Stage, there: Weather) ![]u8 {
    try set(stage, there);
    return stage.picture();
}

/// The engine's own move of the origin, two cells along X, and the camera with it.
fn moveOrigin(stage: *Stage) !void {
    floating_origin.applyShift(&stage.world, .{ 2, 0, 0 }, 512);
    try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{ .origin_x = 2, .shifts = 1 });
    stage.view.pos -= math.vec3(1024, 0, 0);
}

test "weather corners: the clouds stand where they stood when the floating origin moves" {
    for ([_]struct { []const u8, components.Clouds }{
        .{ "heaps", .{ .wind = .{ 0, 0, 0, 0 }, .high_clouds = 0 } },
        .{ "high and thin", .{ .wind = .{ 0, 0, 0, 0 }, .coverage = 0, .high_clouds = 1 } },
    }) |sky| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.cloud(sky[1]);
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{});
        stage.view = lookingFrom(.{ 1031, 30, 0 }, .{ 1031, 280, -1000 });
        const a_step_away = try stage.picture();
        defer allocator.free(a_step_away);
        stage.view = lookingFrom(.{ 1030, 30, 0 }, .{ 1030, 280, -1000 });
        const before = try stage.picture();
        defer allocator.free(before);
        try moveOrigin(&stage);
        const after = try stage.picture();
        defer allocator.free(after);
        const step = apart(before, a_step_away);
        const jump = apart(before, after);
        errdefer std.debug.print("[corners] origin, clouds, {s}: a step of a metre changes {d:.3}, the origin {d:.3}\n", .{ sky[0], step, jump });
        try expect(!(jump > 0.5));
    }
}

test "weather corners: the clouds drift on where the wind's way starts over" {
    var stage = try outdoors();
    defer stage.deinit();
    // Six metres a second are 32,768 metres after 5461.33 seconds.
    try stage.cloud(.{ .wind = .{ 6, 0, 0, 0 }, .high_clouds = 0.6 });
    var pixels: [3][]u8 = undefined;
    for (&pixels, [_]f32{ 5461.1, 5461.2, 5461.4 }) |*one, time| {
        stage.time = time;
        one.* = try stage.picture();
    }
    defer for (pixels) |one| allocator.free(one);
    const before = apart(pixels[0], pixels[1]);
    const over = apart(pixels[1], pixels[2]);
    errdefer std.debug.print("[corners] wind, clouds: 0.6 metres of drift change {d:.3}, the 1.2 with the start in them {d:.3}\n", .{ before, over });
    try expect(over < 2 * before + 0.5);
}

test "weather corners: the clouds around a planet stay over its land when the floating origin moves" {
    for ([_]struct { []const u8, bool, bool }{
        .{ "flat land, their own wind", false, false },
        .{ "a planet, their own wind", true, false },
        .{ "a planet, the weather's wind", true, true },
    }) |sort| {
        var stage = try outdoors();
        defer stage.deinit();
        // They have come 12,000 metres: nothing starts over here.
        stage.time = 2000;
        try stage.cloud(.{ .wind = .{ 6, 0, 0, 0 } });
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{});
        if (sort[1]) {
            const ball = try stage.world.createNamedEntity("Planet");
            try stage.world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(1030, -100_000, 0)));
            try stage.world.setComponent(ball, components.Planet, .{ .radius = 100_000 });
        }
        if (sort[2]) try set(&stage, .{ .kind = .clear, .begun = true, .heading = .clear, .change = 1, .now_wind = .{ 6, 0, 12_000, 0 } });
        stage.view = lookingFrom(.{ 1030, 30, 0 }, .{ 1030, 280, -1000 });
        const before = try stage.picture();
        defer allocator.free(before);
        try moveOrigin(&stage);
        weather_rules.shiftOrigin(&stage.world, -1024, 0);
        const after = try stage.picture();
        defer allocator.free(after);
        const jump = apart(before, after);
        errdefer std.debug.print("[corners] origin, clouds over {s}: it changes {d:.3}\n", .{ sort[0], jump });
        try expect(!(jump > 0.5));
    }
}

test "weather corners: a camera is as high over the land, and under the clouds, when the floating origin goes up with it" {
    for ([_]struct { []const u8, i32, [3]f32, [3]f32, Weather }{
        .{ "heaps from below", 2, .{ 0, 1030, 0 }, .{ 0, 1280, -1000 }, left(0, 0) },
        .{ "rain from over the clouds", 10, .{ 0, 5000, 0 }, .{ 0, 4700, -1000 }, falling(1, 0) },
        .{ "fog from a hill", 1, .{ 0, 300, 0 }, .{ 0, 200, -1000 }, .{ .kind = .fog, .begun = true, .heading = .fog, .change = 1, .now_sky = .{ 0, 0, 0, 0.004 } } },
    }) |sort| {
        // A sky whose colours know no height: only the weather asks for it.
        var stage = try outdoorsUnder(.{ .sky = .gradient });
        defer stage.deinit();
        try stage.land();
        try stage.cloud(.{ .wind = .{ 0, 0, 0, 0 }, .high_clouds = 0 });
        try set(&stage, sort[4]);
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{});
        stage.view = lookingFrom(sort[2], sort[3]);
        const before = try stage.picture();
        defer allocator.free(before);
        floating_origin.applyShift(&stage.world, .{ 0, sort[1], 0 }, 512);
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{ .origin_y = sort[1], .shifts = 1 });
        stage.view.pos -= math.vec3(0, @as(f32, @floatFromInt(sort[1])) * 512, 0);
        const after = try stage.picture();
        defer allocator.free(after);
        const jump = apart(before, after);
        errdefer std.debug.print("[corners] origin goes up, {s}: it changes {d:.3}\n", .{ sort[0], jump });
        // Five kilometres from the scene's zero a camera's own direction is rounded: a few
        // rays far away see another cloud then, which is 1.2.
        try expect(!(jump > 2));
    }
}

test "weather corners: puddles and patches of snow lie where they lay when the floating origin moves" {
    for ([_]struct { []const u8, Weather }{ .{ "puddles", left(1, 0) }, .{ "patches of snow", left(0, 0.05) } }) |what| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.block(.{ 1030, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{});
        stage.view = lookingFrom(.{ 1030, 1.6, 2 }, .{ 1030, 0, -1 });
        const bare = try pictureIn(&stage, left(0, 0));
        defer allocator.free(bare);
        const before = try pictureIn(&stage, what[1]);
        defer allocator.free(before);
        try moveOrigin(&stage);
        const after = try pictureIn(&stage, what[1]);
        defer allocator.free(after);
        const all = apart(bare, before);
        const jump = apart(before, after);
        errdefer std.debug.print("[corners] origin, {s}: they change the picture by {d:.3}, the origin moves them by {d:.3}\n", .{ what[0], all, jump });
        try expect(!(jump > 0.05 * all));
    }
}

test "weather corners: a flake falls on where it is when rain joins the snow" {
    var stage = try outdoors();
    defer stage.deinit();
    try stage.land();
    stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
    const dry = try pictureIn(&stage, falling(0, 0));
    defer allocator.free(dry);
    const snow = try pictureIn(&stage, falling(0, 1));
    defer allocator.free(snow);
    const joined = try pictureIn(&stage, falling(0.002, 1));
    defer allocator.free(joined);
    const all = apart(dry, snow);
    const jump = apart(snow, joined);
    errdefer std.debug.print("[corners] snow changes the picture by {d:.3}, a first drop of rain in it by {d:.3}\n", .{ all, jump });
    try expect(all > 0.1 and jump < 0.5 * all);
}

test "weather corners: a step of the camera changes nothing under a far roof" {
    for ([_]struct { []const u8, WeatherQuality, Weather }{
        .{ "snow", .high, left(0, weather_rules.covering_snow) },
        .{ "wet", .high, left(1, 0) },
        .{ "snow, plain", .medium, left(0, weather_rules.covering_snow) },
    }) |what| {
        var stage = try outdoors();
        defer stage.deinit();
        stage.settings = .{ .weather_quality = what[1] };
        try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
        try stage.block(.{ 0, 5, -40 }, .{ 20, 0.2, 14 }, "#808080");
        var shade: [2]f64 = undefined;
        for (&shade, [_]f32{ 5.9, 6.1 }) |*one, z| {
            stage.view = lookingFrom(.{ 0, 12, z }, .{ 0, 0, -41 });
            stage.view.fov_y = math.toRadians(20);
            const pixels = try pictureIn(&stage, what[2]);
            defer allocator.free(pixels);
            one.* = brightness(pixels, 60, 40, 40, 14);
        }
        errdefer std.debug.print("[corners] far roof, {s}: the ground under it is {d:.1}, and {d:.1} after a step of 20 cm\n", .{ what[0], shade[0], shade[1] });
        try expect(!(@abs(shade[0] - shade[1]) > 4));
    }
}

test "weather corners: a camera that sways has the map from above drawn once" {
    var stage = try outdoors();
    defer stage.deinit();
    try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
    try set(&stage, left(1, 0));
    for (0..12) |index| {
        const z: f32 = if (index % 2 == 0) 5.95 else 6.05;
        stage.view = lookingFrom(.{ 0, 1.8, z }, .{ 0, 0, z - 4 });
        try stage.frame();
    }
    const drawn = stage.renderer.downfall.?.downfall.maps_drawn;
    errdefer std.debug.print("[corners] a camera that sways by ten centimetres: {d} maps in twelve frames\n", .{drawn});
    try expect(drawn <= 2);
}

/// The ground under the roof of the next test, as `beside` in
/// `wet_ground_render_tests.zig` has it.
const under = [4]u32{ 36, 42, 12, 6 };

test "weather corners: an ink line keeps no roof from the rain's knowledge as it comes, moves and goes" {
    for ([_]bool{ false, true }) |inked| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
        stage.view = lookingFrom(.{ 0, 2.5, 2 }, .{ 0, 0, -8 });
        try set(&stage, left(0, weather_rules.covering_snow));
        for (0..3) |_| try stage.frame();
        try stage.block(.{ -7, 5, -9 }, .{ 10, 0.2, 10 }, "#808080");
        const roof = stage.world.entitiesWith(components.MeshRenderer)[1];
        if (inked) try stage.world.setComponent(roof, components.Outline, .{ .width = 2 });
        for ([_][]const u8{ "comes", "moves away", "comes back", "is gone" }, 0..) |what, step| {
            switch (step) {
                1 => stage.world.getComponentMut(roof, Transform).?.position[0] = -40,
                2 => stage.world.getComponentMut(roof, Transform).?.position[0] = -7,
                3 => stage.world.destroyEntity(roof),
                else => {},
            }
            for (0..3) |_| try stage.frame();
            const window = try stage.shown();
            defer allocator.free(window);
            const alone = try stage.picture();
            defer allocator.free(alone);
            const seen = brightness(window, under[0], under[1], under[2], under[3]);
            const right = brightness(alone, under[0], under[1], under[2], under[3]);
            errdefer std.debug.print("[corners] a roof {s} that {s}: the ground is {d:.1} in the window, {d:.1} in a picture\n", .{ if (inked) "with an ink line" else "without one", what, seen, right });
            try expect(!(@abs(seen - right) > 4));
        }
    }
}

test "weather corners: the underside of a roof stays dry however thin it is" {
    for ([_]WeatherQuality{ .high, .medium }) |quality| {
        for ([_]f32{ 0, 0.05, 0.15, 0.3 }) |thick| {
            var stage = try outdoors();
            defer stage.deinit();
            stage.settings = .{ .weather_quality = quality };
            try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
            const boards = components.MaterialComponent{ .base_color = .{ 0.5, 0.4, 0.3, 1 }, .roughness = 0.9, .double_sided = true };
            if (thick == 0) {
                try stage.thing("plane", .{ 0, 3, -2 }, .{ 6, 1, 6 }, boards);
            } else {
                try stage.thing("cube", .{ 0, 3 + thick / 2, -2 }, .{ 6, thick, 6 }, boards);
            }
            stage.view = lookingFrom(.{ 0, 1.7, 0 }, .{ 0, 3.2, -2.2 });
            const dry = try pictureIn(&stage, left(0, 0));
            defer allocator.free(dry);
            const wet = try pictureIn(&stage, left(1, 0));
            defer allocator.free(wet);
            const before = brightness(dry, 60, 30, 40, 30);
            const after = brightness(wet, 60, 30, 40, 30);
            errdefer std.debug.print("[corners] underside, {s}, {d:.2} m thick: {d:.1} dry, {d:.1} after rain\n", .{ @tagName(quality), thick, before, after });
            try expect(!(@abs(before - after) > 0.03 * before));
        }
    }
}

test "weather corners: rain and snow are seen through a window pane" {
    for ([_]struct { []const u8, Weather }{ .{ "rain", falling(1, 0) }, .{ "snow", falling(0, 1) } }) |what| {
        var seen: [2]f64 = undefined;
        for (&seen, [_]bool{ false, true }) |*one, glazed| {
            // In a room that is open to one side, or closed there by a pane.
            var stage = try outdoors();
            defer stage.deinit();
            try stage.land();
            try stage.block(.{ 0, 4, 2.2 }, .{ 12, 0.2, 7 }, "#808080");
            if (glazed) try stage.thing("cube", .{ 0, 2, -1.2 }, .{ 8, 4, 0.02 }, .{ .base_color = .{ 1, 1, 1, 1 }, .roughness = 0, .transmission = 1 });
            stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 1, -4 });
            const dry = try pictureIn(&stage, falling(0, 0));
            defer allocator.free(dry);
            const wet = try pictureIn(&stage, what[1]);
            defer allocator.free(wet);
            one.* = apart(dry, wet);
        }
        errdefer std.debug.print("[corners] {s} changes the picture by {d:.3} through an open side, by {d:.3} through a pane\n", .{ what[0], seen[0], seen[1] });
        try expect(!(seen[1] < 0.4 * seen[0]));
    }
}

test "weather corners: a roof of glass keeps the rain out as a roof of boards does" {
    // It throws no shadow (`DrawCommand.lets_light`), and is in the map that stops the rain all the same.
    const Roof = enum { none, boards, glass };
    var seen: [3]f64 = undefined;
    for (&seen, std.enums.values(Roof)) |*one, roof| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.land();
        if (roof != .none) try stage.thing("cube", .{ 0, 3, 0 }, .{ 12, 0.2, 12 }, .{ .base_color = .{ 1, 1, 1, 1 }, .transmission = if (roof == .glass) 1 else 0 });
        // From under it onto the ground.
        stage.view = lookingFrom(.{ 0, 2.5, 0 }, .{ 0, 0, -0.5 });
        const dry = try pictureIn(&stage, falling(0, 0));
        defer allocator.free(dry);
        const wet = try pictureIn(&stage, falling(1, 0));
        defer allocator.free(wet);
        one.* = apart(dry, wet);
    }
    errdefer std.debug.print("[corners] rain changes the ground by {d:.3} under the sky, {d:.3} under boards, {d:.3} under glass\n", .{ seen[0], seen[1], seen[2] });
    try expect(seen[0] > 5 * seen[1]);
    try expect(seen[2] <= 1.5 * seen[1] + 0.01);
}

test "weather corners: what falls is seen with a picture smoothed over time" {
    for ([_]struct { []const u8, Weather }{ .{ "rain", falling(1, 0) }, .{ "snow", falling(0, 1) } }) |what| {
        var seen: [2]f64 = undefined;
        for (&seen, [_]bool{ false, true }) |*one, smooth| {
            var stage = try outdoors();
            defer stage.deinit();
            try stage.land();
            stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
            stage.settings.post_process = .{ .taa = smooth };
            try set(&stage, falling(0, 0));
            for (0..16) |_| try stage.frame();
            const dry = try stage.shown();
            defer allocator.free(dry);
            try set(&stage, what[1]);
            for (0..16) |_| try stage.frame();
            const wet = try stage.shown();
            defer allocator.free(wet);
            one.* = strongest(dry, wet);
        }
        // Not the mean of the picture: what a flake has lost is still in it, as its trail.
        errdefer std.debug.print("[corners] {s} stands out by {d:.1} where it is clearest, with taa by {d:.1}\n", .{ what[0], seen[0], seen[1] });
        try expect(!(seen[1] < 0.6 * seen[0]));
    }
}

/// What `there` changes of a window that has shown its sixteenth frame with `settings`.
fn changedBy(there: Weather, settings: rendering_settings.Settings) !struct { mean: f64, strongest: f64 } {
    var seen: [2][]u8 = undefined;
    var made: usize = 0;
    defer for (seen[0..made]) |pixels| allocator.free(pixels);
    // Two windows at the same moments, so that only what falls is another.
    for ([_]Weather{ falling(0, 0), there }) |now| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.land();
        stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
        stage.settings = settings;
        stage.settings.weather_quality = .high;
        try set(&stage, now);
        for (0..16) |_| try stage.frame();
        seen[made] = try stage.shown();
        made += 1;
    }
    return .{ .mean = apart(seen[0], seen[1]), .strongest = strongest(seen[0], seen[1]) };
}

test "weather corners: what falls is as much in a picture drawn smaller or larger than it is shown" {
    for ([_]struct { []const u8, Weather }{ .{ "rain", falling(1, 0) }, .{ "snow", falling(0, 1) } }) |what| {
        const full = try changedBy(what[1], .{});
        try expect(full.mean > 0.02);
        for ([_]struct { []const u8, rendering_settings.Settings }{
            .{ "half the size, temporal", .{ .resolution = .{ .scale = 0.5, .upscaler = .temporal } } },
            .{ "half the size, spatial", .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } } },
            .{ "half the size, temporal, with light kept", .{ .resolution = .{ .scale = 0.5, .upscaler = .temporal }, .post_process = .{ .bloom = 0.3 } } },
            .{ "half as large again", .{ .resolution = .{ .scale = 1.5, .upscaler = .spatial } } },
            .{ "twice the size", .{ .resolution = .{ .scale = 2, .upscaler = .temporal } } },
            .{ "twice the size, with light kept", .{ .resolution = .{ .scale = 2, .upscaler = .spatial }, .post_process = .{ .bloom = 0.3 } } },
        }) |way| {
            const against = if (way[1].post_process == null) full else try changedBy(what[1], .{ .post_process = way[1].post_process });
            const sized = try changedBy(what[1], way[1]);
            errdefer std.debug.print("[corners] {s} at {s}: it changes {d:.3} where a full picture has {d:.3}, and stands out by {d:.1} where that has {d:.1}\n", .{ what[0], way[0], sized.mean, against.mean, sized.strongest, against.strongest });
            try expect(sized.mean > 0.7 * against.mean and sized.mean < 1.4 * against.mean);
            try expect(sized.strongest > 0.7 * against.strongest);
        }
    }
}

test "weather corners: a surface with layers compiles once for each weather there is, and what it has for another is given back when the table fills" {
    var stage = try outdoors();
    defer stage.deinit();
    try stage.land();
    try stage.thing("cube", .{ 0, 1, -4 }, .{ 2, 2, 2 }, .{ .base_color = .{ 0.5, 0.1, 0.1, 1 }, .clearcoat = 1 });
    stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 1, -4 });
    const layered = &stage.renderer.pipeline.layered;
    try stage.frame();
    const without = layered.built;
    try expect(without > 0);
    // A picture of a dry thing between two frames of the window has the window
    // compile nothing again, however often there is one.
    var every: u32 = 0;
    for (0..3) |round| {
        try frameInEach(&stage);
        if (round == 0) every = layered.built;
        errdefer std.debug.print("[corners] {d} pipelines for layers in round {d}, {d} without a weather\n", .{ layered.built, round, without });
        try expect(layered.built > without and layered.built == every);
    }
    // With no room for them, those of another weather go at each change.
    layered.roomy = 0;
    for (0..2) |_| {
        try frameInEach(&stage);
        errdefer std.debug.print("[corners] {d} pipelines for layers, {d} without a weather\n", .{ layered.built, without });
        try expect(layered.built > 0 and layered.built <= without);
    }
}

/// A frame under a weather, one under a plainer one, and one without.
fn frameInEach(stage: *Stage) !void {
    const layered = &stage.renderer.pipeline.layered;
    for ([_]?WeatherQuality{ .high, .medium, null }) |quality| {
        if (quality) |chosen| {
            stage.settings.weather_quality = chosen;
            try set(stage, left(1, 0));
        } else stage.world.removeComponent(stage.sky, Weather);
        const before = layered.built;
        try stage.frame();
        // A thing drawn with none of its own is drawn without its layers.
        try expect(before > 0 and layered.built > 0);
    }
}

test "weather corners: what grows beside a probe that is taken every frame leans from where it was a frame ago" {
    for ([_]bool{ false, true }) |mirrored| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.land();
        stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
        try set(&stage, falling(1, 0));
        if (mirrored) {
            const probe = try stage.world.createNamedEntity("Mirror");
            try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 2, -4)));
            try stage.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 20, 20, 20, 0 }, .resolution = 16, .realtime = true });
        }
        for (0..3) |_| {
            weather_rules.tick(&stage.world, 1.0 / 60.0);
            try stage.frame();
        }
        // The wind now, and as the window's own frame before had it: what the
        // motion vectors of plants are made of.
        const now, const last = stage.renderer.height_scatter.air;
        errdefer std.debug.print("[corners] with a probe: {}, the wind has come {any} and had come {any}\n", .{ mirrored, now.flow, last.flow });
        try expect(last.blows != 0);
        try expect(now.round != last.round and now.flow[2] != last.flow[2]);
    }
}

/// The maps drawn from above by a frame, and by the three after it.
fn mapsDrawn(stage: *Stage) !u32 {
    const drawn = &stage.renderer.downfall.?.downfall.maps_drawn;
    const before = drawn.*;
    for (0..4) |_| try stage.frame();
    return drawn.* - before;
}

test "weather corners: the map from above is drawn again for a moved terrain volume, a changing shape and a falling cloth, once each" {
    var stage = try outdoors();
    defer stage.deinit();
    try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    const model = try anim_fixtures.morphGlb(allocator);
    defer allocator.free(model);
    try folder.dir.createDirPath(std.testing.io, "assets");
    try folder.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shape.glb", .data = model });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    stage.renderer.setAssetRoot(root[0..try folder.dir.realPath(std.testing.io, &root)]);
    try stage.thing("assets/shape.glb", .{ 2, 1, -4 }, .{ 1, 1, 1 }, .{});
    const body = stage.world.entitiesWith(components.MeshRenderer)[1];
    try stage.world.setComponent(body, components.Morph, .{ .weights = .{ 0.5, 0, 0, 0 } });
    const ground = try stage.world.createNamedEntity("Ground");
    try stage.world.setComponent(ground, Transform, Transform.ident.translate(math.vec3(0, -40, 0)));
    try stage.world.setComponent(ground, components.TerrainVolume, .{});
    const flag = try stage.world.createNamedEntity("Flag");
    try stage.world.setComponent(flag, Transform, Transform.ident.translate(math.vec3(-2, 4, -4)));
    try stage.world.setComponent(flag, components.Cloth, .{ .cols = 8, .rows = 8 });
    var cloths: Cloths = .init(allocator, std.testing.io);
    defer cloths.deinit();
    // Hanging still.
    try cloths.tick(&stage.world, null, 1.0 / 60.0);
    stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
    try set(&stage, left(1, 0));
    for (0..4) |_| try stage.frame();
    try expectEqual(@as(u32, 0), try mapsDrawn(&stage));

    // A flag whose middle waves over the border of two steps: one map, when it has
    // gone well past it, and not one each time it is across.
    const bounds = &cloths.instanceOf(flag).?.sim.bounds;
    const hung = bounds.*;
    const middle = (hung.min[0] + hung.max[0]) * 0.5;
    const border = @round(middle * 0.5) * 2 + 1;
    const maps = &stage.renderer.downfall.?.downfall.maps_drawn;
    for ([_]f32{ 0.4, -0.4, 0.4, -0.4, 0.6, -0.4, 0.4 }, [_]u32{ 0, 0, 0, 0, 1, 0, 0 }) |past, again| {
        const before = maps.*;
        bounds.min[0] = hung.min[0] + border + past - middle;
        bounds.max[0] = hung.max[0] + border + past - middle;
        try stage.frame();
        errdefer std.debug.print("[corners] a flag {d:.1} m past the border: {d} maps drawn, {d} expected\n", .{ past, maps.* - before, again });
        try expectEqual(again, maps.* - before);
    }
    bounds.* = hung;
    _ = try mapsDrawn(&stage);

    for ([_][]const u8{ "the volume moves", "the volume casts nothing", "the volume goes", "the shape changes a little", "the shape changes", "the body moves", "the body goes", "the cloth is carried off", "the cloth goes" }, 0..) |what, step| {
        const again: u32 = if (step == 3) 0 else 1;
        switch (step) {
            0 => stage.world.getComponentMut(ground, Transform).?.position[0] = 5,
            1 => stage.world.getComponentMut(ground, components.TerrainVolume).?.cast_shadows = false,
            2 => stage.world.destroyEntity(ground),
            3 => stage.world.getComponentMut(body, components.Morph).?.weights[0] = 0.51,
            4 => stage.world.getComponentMut(body, components.Morph).?.weights[0] = 1,
            5 => stage.world.getComponentMut(body, Transform).?.position[0] = 4,
            6 => stage.world.destroyEntity(body),
            7 => stage.world.getComponentMut(flag, Transform).?.position[0] = -6,
            else => stage.world.destroyEntity(flag),
        }
        const drawn = try mapsDrawn(&stage);
        errdefer std.debug.print("[corners] {s}: {d} maps drawn, {d} expected\n", .{ what, drawn, again });
        try expectEqual(again, drawn);
    }
}

test "weather corners: the map from above follows a body that wears shapes, of the game or for the picture alone" {
    inline for (.{ components.BlendShapes, ShownShapes }) |Worn| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
        var folder = std.testing.tmpDir(.{});
        defer folder.cleanup();
        const model = try anim_fixtures.morphGlb(allocator);
        defer allocator.free(model);
        try folder.dir.createDirPath(std.testing.io, "assets");
        try folder.dir.writeFile(std.testing.io, .{ .sub_path = "assets/shape.glb", .data = model });
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        stage.renderer.setAssetRoot(root[0..try folder.dir.realPath(std.testing.io, &root)]);
        try stage.thing("assets/shape.glb", .{ 2, 1, -4 }, .{ 1, 1, 1 }, .{});
        const body = stage.world.entitiesWith(components.MeshRenderer)[1];
        try stage.world.setComponent(body, Worn, .{});
        const Of = struct {
            fn shapes(of: *Stage, entity: @TypeOf(body)) *components.BlendShapes {
                const there = of.world.getComponentMut(entity, Worn).?;
                return if (Worn == ShownShapes) &there.worn else there;
            }
        };
        try Of.shapes(&stage, body).set("Grow", 0.5);
        stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
        try set(&stage, left(1, 0));
        for (0..4) |_| try stage.frame();
        try expectEqual(@as(u32, 0), try mapsDrawn(&stage));
        for ([_][]const u8{ "a shape changes a little", "a shape changes", "another comes", "they are all it wears", "the body moves", "the body goes" }, 0..) |what, step| {
            switch (step) {
                0 => try Of.shapes(&stage, body).set("Grow", 0.51),
                1 => try Of.shapes(&stage, body).set("Grow", 1),
                2 => try Of.shapes(&stage, body).set("Lean", 1),
                3 => Of.shapes(&stage, body).replace = true,
                4 => stage.world.getComponentMut(body, Transform).?.position[0] = 4,
                else => stage.world.destroyEntity(body),
            }
            const drawn = try mapsDrawn(&stage);
            errdefer std.debug.print("[corners] {s}, {s}: {d} maps drawn\n", .{ @typeName(Worn), what, drawn });
            try expectEqual(@as(u32, @intFromBool(step > 0)), drawn);
        }
    }
}

/// The largest difference of the pixel at `at` between two pictures.
fn gap(one: []const u8, other: []const u8, at: usize) u8 {
    var most: u8 = 0;
    for (one[at..][0..3], other[at..][0..3]) |here, there| most = @max(most, if (here > there) here - there else there - here);
    return most;
}

/// How far apart the sixty pixels are that differ most.
fn strongest(one: []const u8, other: []const u8) f64 {
    var found: [256]u32 = @splat(0);
    var at: usize = 0;
    while (at < one.len) : (at += 4) found[gap(one, other, at)] += 1;
    var missing: u32 = 60;
    var sum: usize = 0;
    var value: usize = 255;
    while (value > 0 and missing > 0) : (value -= 1) {
        const taken = @min(found[value], missing);
        sum += taken * value;
        missing -= taken;
    }
    return @as(f64, @floatFromInt(sum)) / 60;
}

/// The share of the picture's pixels that are another in `other`.
fn touched(one: []const u8, other: []const u8) f64 {
    var count: usize = 0;
    var at: usize = 0;
    while (at < one.len) : (at += 4) {
        if (gap(one, other, at) > 3) count += 1;
    }
    return @as(f64, @floatFromInt(count * 4)) / @as(f64, @floatFromInt(one.len));
}

test "weather corners: what falls on a lake ends at its water" {
    // A floor, a lake that is one flat colour, and one that is seen into.
    var shares: [3]f64 = undefined;
    var beds: [3]f64 = undefined;
    for (&shares, &beds, [_]bool{ false, true, true }, [_]f32{ 0, 0, 40 }) |*share, *bed, lake, clarity| {
        var stage = try outdoors();
        defer stage.deinit();
        // A floor, or water over a bed eight metres down.
        try stage.block(.{ 0, if (lake) -8.5 else -0.5, 0 }, .{ 400, 1, 400 }, "#30404a");
        if (lake) {
            const water = try stage.world.createNamedEntity("Lake");
            try stage.world.setComponent(water, Transform, .ident);
            try stage.world.setComponent(water, components.Water, .{ .size = .{ 60, 60, 0, 0 }, .resolution = 16, .wave_height = 0, .clarity = clarity, .chop = 0, .foam = 0, .caustics = 0 });
        }
        stage.view = lookingFrom(.{ 0, 0.8, 0 }, .{ 0, 0, -0.5 });
        const dry = try pictureIn(&stage, falling(0, 0));
        defer allocator.free(dry);
        const snow = try pictureIn(&stage, falling(0, 1));
        defer allocator.free(snow);
        share.* = touched(dry, snow);
        // What lies: on the floor, and on the bed under the water.
        const bare = try pictureIn(&stage, left(0, 0));
        defer allocator.free(bare);
        const white = try pictureIn(&stage, left(0, weather_rules.covering_snow));
        defer allocator.free(white);
        bed.* = brightness(white, 40, 20, 80, 50) - brightness(bare, 40, 20, 80, 50);
    }
    errdefer std.debug.print("[corners] flakes are in {d:.3} of the picture over a floor, in {d:.3} over a lake as high and in {d:.3} over a clear one; snow that lies whitens the floor by {d:.1}, the lakes by {d:.1} and {d:.1}\n", .{ shares[0], shares[1], shares[2], beds[0], beds[1], beds[2] });
    for (shares[1..], beds[1..]) |share, bed| {
        try expect(share < 1.6 * shares[0] + 0.01);
        try expect(@abs(bed) < 3);
    }
}

test "weather corners: the map from above follows a tide, and not with every frame" {
    var stage = try outdoors();
    defer stage.deinit();
    try stage.block(.{ 0, -8.5, 0 }, .{ 400, 1, 400 }, "#30404a");
    const sea = try stage.world.createNamedEntity("Sea");
    try stage.world.setComponent(sea, Transform, .ident);
    try stage.world.setComponent(sea, components.Water, .{ .size = .{ 60, 60, 0, 0 }, .resolution = 4, .wave_height = 0, .clarity = 4, .tide = 4, .tide_time = 400 });
    stage.view = lookingFrom(.{ 0, 3, 0 }, .{ 0, 0, -4 });
    try set(&stage, falling(1, 0));
    // Highest at 100 seconds, where it hardly moves.
    stage.time = 100;
    for (0..4) |_| try stage.frame();
    try expectEqual(@as(u32, 0), try mapsDrawn(&stage));
    // Two metres lower.
    stage.time = 200;
    try expectEqual(@as(u32, 1), try mapsDrawn(&stage));
}

test "weather corners: whole snow lies on a decal too" {
    var shade: [2]f64 = undefined;
    for (&shade, [_]f32{ 0, weather_rules.covering_snow }) |*one, deep| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.land();
        const mark = try stage.world.createNamedEntity("Mark");
        try stage.world.setComponent(mark, Transform, Transform.ident.translate(math.vec3(0, 0.2, 0)));
        try stage.world.setComponent(mark, components.Decal, .{ .color = .{ 0.02, 0.02, 0.02, 1 }, .size = .{ 2, 1, 2, 0 } });
        stage.view = lookingFrom(.{ 0, 5, 0.1 }, .{ 0, 0, 0 });
        const pixels = try pictureIn(&stage, left(0, deep));
        defer allocator.free(pixels);
        one.* = brightness(pixels, 76, 41, 8, 8);
    }
    errdefer std.debug.print("[corners] a dark decal: {d:.1} on bare ground, {d:.1} under whole snow\n", .{ shade[0], shade[1] });
    try expect(shade[1] > 100);
}

test "weather corners: a face that talks in the rain has no map from above drawn, and a shape that a texel of it holds has" {
    const face_fixture = @import("../assets/face_fixture.zig");
    inline for (.{ components.Morph, components.BlendShapes, ShownShapes }) |Worn| for ([_]f32{ 0.25, 2 }) |size| {
        var stage = try outdoors();
        defer stage.deinit();
        try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
        var folder = std.testing.tmpDir(.{});
        defer folder.cleanup();
        // Its shapes stand out by a fifth of its size.
        const model = try face_fixture.glb(allocator, .{ .skinned = false, .shapes = 40 });
        defer allocator.free(model);
        try folder.dir.createDirPath(std.testing.io, "assets");
        try folder.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = model });
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        stage.renderer.setAssetRoot(root[0..try folder.dir.realPath(std.testing.io, &root)]);
        try stage.thing("assets/face.glb", .{ 0, 0.6, -4 }, @splat(size), .{});
        const body = stage.world.entitiesWith(components.MeshRenderer)[1];
        stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });
        try set(&stage, falling(1, 0));
        var before: u32 = 0;
        for (0..24) |moment| {
            if (moment == 8) before = stage.renderer.downfall.?.downfall.maps_drawn;
            var worn = components.BlendShapes{};
            var lanes: [40]f32 = undefined;
            for (&lanes, 0..) |*lane, shape| {
                lane.* = 0.5 + 0.5 * @sin(@as(f32, @floatFromInt(moment)) * 0.15 + @as(f32, @floatFromInt(shape)) * 0.7);
                var buffer: [16]u8 = undefined;
                try worn.set(face_fixture.nameOf(&buffer, shape), lane.*);
            }
            try stage.world.setComponent(body, Worn, switch (Worn) {
                components.Morph => .{ .weights = lanes[0..4].*, .more_weights = lanes[4..8].* },
                ShownShapes => .{ .worn = worn },
                else => worn,
            });
            try stage.frame();
        }
        const drawn = stage.renderer.downfall.?.downfall.maps_drawn - before;
        errdefer std.debug.print("[corners] {s}, a head of {d} m: {d} maps in 16 frames\n", .{ @typeName(Worn), size, drawn });
        if (size < 1) try expectEqual(@as(u32, 0), drawn) else try expect(drawn > 8);
    };
}
