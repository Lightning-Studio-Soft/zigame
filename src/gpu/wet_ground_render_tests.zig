//! **Wet and snowed-on ground, drawn** (docs/RENDERING.md → "Wet and
//! snowed-on ground"), in pixels on the headless renderer: a scene without a
//! `Weather` is drawn by the pipelines it had, wet ground is darker and snow
//! whitens what faces up, neither under a roof, both long after the last drop;
//! every kind of surface takes it, a body only gets wet, and a material says how
//! much it takes.
//!
//! Three streets, and a yard after rain, are written for a person where
//! `sky_stage_fixture.keep` finds a folder for them.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const height_map = @import("../terrain/height_map.zig");
const crowd = @import("../crowd/crowd.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const weather_rules = @import("../environment/weather.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const Stage = stage_fixture.Stage;
const lookingFrom = stage_fixture.lookingFrom;
const brightness = stage_fixture.brightness;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Weather = components.Weather;

/// A weather that is over, and what it left: how wet, and metres of snow.
fn after(wetness: f32, snow: f32) Weather {
    return .{ .kind = .clear, .begun = true, .heading = .clear, .change = 1, .wetness = wetness, .snow_depth = snow };
}

const covering = weather_rules.covering_snow;

fn picture(stage: *Stage, wetness: f32, snow: f32) ![]u8 {
    try stage.world.setComponent(stage.sky, Weather, after(wetness, snow));
    return stage.picture();
}

/// A stage with a sun that has no shadow map, looking down at the ground eight
/// metres off from beside a roof of ten metres, the roof on its left.
fn beside(roofed: bool) !Stage {
    var stage = try Stage.init(stage_fixture.noon);
    errdefer stage.deinit();
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.cast_shadows = false;
    try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#7a5a40");
    if (roofed) try stage.block(.{ -7, 5, -9 }, .{ 10, 0.2, 10 }, "#808080");
    stage.view = lookingFrom(.{ 0, 2.5, 2 }, .{ 0, 0, -8 });
    stage.time = 3;
    return stage;
}

/// The ground under the roof, and the ground out in the open.
const under = [4]u32{ 36, 42, 12, 6 };
const open = [4]u32{ 110, 42, 12, 6 };

fn shade(pixels: []const u8, at: [4]u32) f64 {
    return brightness(pixels, at[0], at[1], at[2], at[3]);
}

test "wet ground: a scene with no weather keeps its pipelines and binds no map" {
    var stage = try beside(true);
    defer stage.deinit();
    const before = try stage.picture();
    defer allocator.free(before);
    const pipeline = &stage.renderer.pipeline;
    try expect(pipeline.weathered == .none and !pipeline.wet and pipeline.rain_map == null);
    const built = pipeline.lit.built;
    // One that leaves nothing asks the shader that knows of it, for the same picture.
    const dry = try picture(&stage, 0, 0);
    defer allocator.free(dry);
    try reference_picture.expectSame(before, dry);
    try expect(pipeline.weathered == .full and !pipeline.wet and pipeline.rain_map == null);
    try expect(stage.renderer.downfall == null and pipeline.lit.built > built);
    stage.world.removeComponent(stage.sky, Weather);
    const gone = try stage.picture();
    defer allocator.free(gone);
    try expect(pipeline.weathered == .none);
    try reference_picture.expectExact(stage.device.repeats, before, gone);
}

test "wet ground: rain darkens it and snow whitens it, in the open and not under a roof, after both are over" {
    var stage = try beside(true);
    defer stage.deinit();
    const bare = try picture(&stage, 0, 0);
    defer allocator.free(bare);
    const wet = try picture(&stage, 0.35, 0);
    defer allocator.free(wet);
    try expect(stage.renderer.pipeline.rain_map != null);
    // Nothing falls: a map, and not one drop.
    try expect(stage.renderer.downfall.?.downfall.pipelines.?.drops == null);
    const white = try picture(&stage, 0, covering);
    defer allocator.free(white);
    std.debug.print("ground in the open: bare {d:.1}, wet {d:.1}, under snow {d:.1}; under the roof {d:.1}, {d:.1}, {d:.1}\n", .{ shade(bare, open), shade(wet, open), shade(white, open), shade(bare, under), shade(wet, under), shade(white, under) });
    try expect(shade(wet, open) < shade(bare, open) - 2);
    try expect(shade(white, open) > shade(bare, open) + 20);
    for ([_][]const u8{ wet, white }) |shown| try expect(@abs(shade(shown, under) - shade(bare, under)) < 0.5);
    // Dry again: everything is given back.
    const dried = try picture(&stage, 0, 0);
    defer allocator.free(dried);
    try reference_picture.expectExact(stage.device.repeats, bare, dried);
    try expect(stage.renderer.pipeline.rain_map == null and !stage.renderer.downfall.?.downfall.holdsMemory());
}

test "wet ground: the plain form is darker and white, dry under the roof, and has no water standing" {
    var stage = try beside(true);
    defer stage.deinit();
    stage.settings = .{ .weather_quality = .medium };
    const bare = try picture(&stage, 0, 0);
    defer allocator.free(bare);
    const wet = try picture(&stage, 1, 0);
    defer allocator.free(wet);
    try expect(stage.renderer.pipeline.weathered == .plain and !stage.renderer.pipeline.wet);
    const white = try picture(&stage, 0, covering);
    defer allocator.free(white);
    errdefer std.debug.print("plain, in the open: bare {d:.1}, wet {d:.1}, under snow {d:.1}; under the roof {d:.1}, {d:.1}, {d:.1}\n", .{ shade(bare, open), shade(wet, open), shade(white, open), shade(bare, under), shade(wet, under), shade(white, under) });
    try expect(shade(wet, open) < shade(bare, open) - 2);
    try expect(shade(white, open) > shade(bare, open) + 20);
    for ([_][]const u8{ wet, white }) |shown| try expect(@abs(shade(shown, under) - shade(bare, under)) < 0.5);
    // Right ahead it is as even as dry ground.
    stage.view = lookingFrom(.{ 0, 1.6, 2 }, .{ 0, 0, -1 });
    const even = try picture(&stage, 1, 0);
    defer allocator.free(even);
    stage.settings = .{ .weather_quality = .high };
    const patchy = try picture(&stage, 1, 0);
    defer allocator.free(patchy);
    try expect(stage.renderer.pipeline.weathered == .full);
    errdefer std.debug.print("patches of water: plain {d:.2}, full {d:.2}\n", .{ patchiness(even), patchiness(patchy) });
    try expect(patchiness(patchy) > patchiness(even) + 2);
}

test "wet ground: soaked flat ground has water standing on it, damp ground has none" {
    var stage = try beside(false);
    defer stage.deinit();
    stage.view = lookingFrom(.{ 0, 1.6, 2 }, .{ 0, 0, -1 });
    const damp = try picture(&stage, 0.35, 0);
    defer allocator.free(damp);
    const soaked = try picture(&stage, 1, 0);
    defer allocator.free(soaked);
    try expect(stage.renderer.pipeline.wet);
    std.debug.print("patches of water: damp {d:.2}, soaked {d:.2}\n", .{ patchiness(damp), patchiness(soaked) });
    try expect(patchiness(soaked) > patchiness(damp) + 2);
}

/// The ground at the world's middle, four metres of it, before a camera without perspective `off` metres away.
fn fromAfar(off: f32) world_renderer.EntityCamera {
    var view = lookingFrom(.{ 0, off * 0.6, off * 0.8 }, .{ 0, 0, 0 });
    view.mode = .orthographic;
    view.ortho_size = 2;
    return view;
}

test "wet ground: without perspective the water stands on it as before, however far off the camera is" {
    var stage = try beside(false);
    defer stage.deinit();
    stage.settings = .{ .weather_quality = .high };
    var shown: [2][]u8 = undefined;
    for (&shown, [_]f32{ 10, 60 }) |*pixels, off| {
        stage.view = fromAfar(off);
        pixels.* = try picture(&stage, 1, 0);
    }
    defer for (shown) |pixels| allocator.free(pixels);
    const patches = [_]f64{ patchiness(shown[0]), patchiness(shown[1]) };
    const between = stage_fixture.apart(shown[0], shown[1]);
    if (support.printMode()) std.debug.print("\npatches without perspective: {d:.2} from 10 metres, {d:.2} from 60, the pictures {d:.2} apart\n", .{ patches[0], patches[1], between });
    try expect(patches[0] > 2);
    try expect(between < 0.1);
}

test "wet ground: without perspective the rain draws its rings on it, however far off the camera is" {
    var stage = try beside(false);
    defer stage.deinit();
    stage.settings = .{ .weather_quality = .high };
    stage.view = fromAfar(60);
    // Over the camera and not over the ground, so that no drop falls past the lens.
    try stage.block(.{ 0, 50, 60 }, .{ 200, 0.2, 80 }, "#808080");
    var rain = after(1, 0);
    rain.now_fall = .{ 1, 0, 0, 0 };
    try stage.world.setComponent(stage.sky, Weather, rain);
    var shown: [2][]u8 = undefined;
    for (&shown, [_]f32{ 3, 3.3 }) |*pixels, time| {
        stage.time = time;
        pixels.* = try stage.picture();
    }
    defer for (shown) |pixels| allocator.free(pixels);
    var turned: usize = 0;
    for (shown[0], shown[1]) |one, other| turned += @intFromBool(@max(one, other) - @min(one, other) > 1);
    if (support.printMode()) std.debug.print("\nrings without perspective: {d} bytes turned in a third of a second\n", .{turned});
    try expect(turned > 100);
}

/// A roof ten metres deep whose front edge is over the world's middle, before a camera without perspective.
fn roofFrom(stage: *Stage, down: f32, off: f32, aside: f32) void {
    stage.view = lookingFrom(.{ aside, off * down, off * @sqrt(1 - down * down) }, .{ aside, 0, 0 });
    stage.view.mode = .orthographic;
    stage.view.ortho_size = 4;
}

/// The ground `z` metres before the roof's front edge, under it where that is less than 0, in the picture's middle.
fn beforeRoof(down: f32, z: f32) [4]u32 {
    const row: u32 = @intFromFloat(@as(f32, stage_fixture.height) / 2 * (1 + z * down / 4));
    return .{ stage_fixture.width / 2 - 8, row - 2, 16, 4 };
}

test "wet ground: without perspective it stays dry and bare under a roof, however far off the camera is" {
    for ([_]f32{ 0.35, 0.6 }) |down| for ([_]f32{ 10, 20, 40, 60, 200 }) |off| {
        var stage = try beside(false);
        defer stage.deinit();
        try stage.block(.{ 0, 3, -5 }, .{ 24, 0.2, 10 }, "#808080");
        stage.settings = .{ .weather_quality = .high };
        roofFrom(&stage, down, off, 0);
        const dry = try picture(&stage, 0, 0);
        defer allocator.free(dry);
        const wet = try picture(&stage, 1, 0);
        defer allocator.free(wet);
        const white = try picture(&stage, 0, covering);
        defer allocator.free(white);
        const places = [_][4]u32{ beforeRoof(down, -2.5), beforeRoof(down, 1.5) };
        const said = [_]f64{ shade(dry, places[0]), shade(wet, places[0]), shade(white, places[0]), shade(dry, places[1]), shade(white, places[1]) };
        errdefer std.debug.print("{d} steep, {d} metres off: under the roof dry {d:.0}, wet {d:.0}, snow {d:.0}; in the open {d:.0}, snow {d:.0}\n", .{ down, off, said[0], said[1], said[2], said[3], said[4] });
        try expect(@abs(said[1] - said[0]) < 1 and @abs(said[2] - said[0]) < 1);
        try expect(said[4] > said[3] + 15);
    };
}

/// The most a place of the ground changes from one picture to the next, before a camera that glides `step` pixels to the right.
fn changed(before: []const u8, now: []const u8, step: usize) u8 {
    var most: u8 = 0;
    for (0..stage_fixture.height) |y| for (0..stage_fixture.width - step) |x| for (0..3) |lane| {
        const one = before[(y * stage_fixture.width + x + step) * 4 + lane];
        const two = now[(y * stage_fixture.width + x) * 4 + lane];
        most = @max(most, @max(one, two) - @min(one, two));
    };
    return most;
}

test "wet ground: the dry edge under a roof stands still while a camera without perspective glides along it" {
    var stage = try beside(false);
    defer stage.deinit();
    // Its two ends come by, and the map from above is laid anew every twelve metres.
    try stage.block(.{ 0, 3, -5 }, .{ 24, 0.2, 10 }, "#808080");
    stage.settings = .{ .weather_quality = .high };
    // Forty-five pixels are four metres.
    const step = stage_fixture.height / 2;
    var before: ?[]u8 = null;
    defer if (before) |pixels| allocator.free(pixels);
    var most: u8 = 0;
    var bare: f64 = 0;
    for (0..13) |index| {
        roofFrom(&stage, 0.35, 60, @as(f32, @floatFromInt(index)) * 4 - 24);
        const now = try picture(&stage, 0, covering);
        // Right before it there is an edge: bare ground beside snow.
        if (index == 6) bare = shade(now, beforeRoof(0.35, 1.5)) - shade(now, beforeRoof(0.35, -2.5));
        if (before) |last| {
            defer allocator.free(last);
            most = @max(most, changed(last, now, step));
        }
        before = now;
    }
    if (support.printMode()) std.debug.print("\nunder a roof that glides by: the most a place changes is {d} of 255, snow is {d:.0} brighter than the ground under it\n", .{ most, bare });
    try expect(bare > 15);
    try expect(most < 8);
}

test "wet ground: a thing of another height that comes into the picture moves no dry edge" {
    var stage = try beside(false);
    defer stage.deinit();
    stage.settings = .{ .weather_quality = .high };
    // A long roof at the far end of a picture 24 metres high, where the map from above ends; as many low things as high ones.
    try stage.block(.{ -150, 3, -33 }, .{ 500, 0.2, 9 }, "#808080");
    const size = [3]f32{ 0.4, 0.4, 0.4 };
    try stage.block(.{ -2, 0, 4 }, size, "#404040");
    for ([_]f32{ 2, 4, 22.3 }) |x| try stage.block(.{ x, 3, 4 }, size, "#404040");
    var pictures: [3][]u8 = undefined;
    // Two metres a step. With the second the last of the high ones is in the picture.
    const step = 2 * stage_fixture.height / 24;
    for (&pictures, 0..) |*pixels, index| {
        roofFrom(&stage, 0.35, 60, (@as(f32, @floatFromInt(index)) - 1) * @as(f32, step) * 24 / stage_fixture.height);
        stage.view.ortho_size = 12;
        pixels.* = try picture(&stage, 0, covering);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    const said = [_]u8{ changed(pictures[0], pictures[1], step), changed(pictures[1], pictures[2], step) };
    if (support.printMode()) std.debug.print("\nthe dry edge far off: {d} of 255 while nothing comes in, {d} while something does\n", .{ said[0], said[1] });
    try expect(said[0] < 8 and said[1] < 8);
}

test "wet ground: damp ground shines more than dry ground, in the full form and the plain one" {
    var stage = try Stage.init(stage_fixture.noon);
    defer stage.deinit();
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.cast_shadows = false;
    // Black, seen from above with the sun right overhead: all it shows is what
    // it gives back of the sun, and nothing gets darker with water in it.
    try stage.thing("cube", .{ 0, -0.5, 0 }, .{ 400, 1, 400 }, .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 0.6 });
    stage.view = lookingFrom(.{ 0, 6, 0.5 }, .{ 0, 0, 0 });
    for ([_]bool{ true, false }) |full| {
        stage.settings = .{ .weather_quality = if (full) .high else .medium };
        const dry = try picture(&stage, 0, 0);
        defer allocator.free(dry);
        const damp = try picture(&stage, 0.34, 0);
        defer allocator.free(damp);
        // Not yet as wet as water stands on it.
        try expect(!stage.renderer.pipeline.wet);
        const shine = [_]f64{ shade(dry, .{ 70, 40, 20, 10 }), shade(damp, .{ 70, 40, 20, 10 }) };
        errdefer std.debug.print("the full form {}: dry {d:.1}, damp {d:.1}\n", .{ full, shine[0], shine[1] });
        try expect(shine[1] > shine[0] + 10);
    }
}

/// How unevenly the ground right ahead is lit: the mean step from its mean.
fn patchiness(pixels: []const u8) f64 {
    const middle = brightness(pixels, 10, 40, 140, 45);
    var sum: f64 = 0;
    for (40..85) |y| for (10..150) |x| {
        const at = (y * stage_fixture.width + x) * 4;
        const here = (@as(f64, @floatFromInt(pixels[at])) + @as(f64, @floatFromInt(pixels[at + 1])) + @as(f64, @floatFromInt(pixels[at + 2]))) / 3;
        sum += @abs(here - middle);
    };
    return sum / (45 * 140);
}

test "wet ground: every kind of surface gets wet, and snow lies on all that do not move by themselves" {
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(std.testing.io, "assets");
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/lit.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color * (direct_light(in) + ambient_light(in)), in.alpha); }\n" });
    const body = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(body);
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/body.glb", .data = body });
    // Hollows two texels wide, two apart.
    var texels: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |index| texels[index * 4 ..][0..4].* = if (index % 4 < 2) @splat(255) else .{ 0, 0, 0, 255 };
    const heights = try png.encodeRgba(allocator, 16, 16, &texels);
    defer allocator.free(heights);
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/heights.png", .data = heights });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try files.dir.realPath(std.testing.io, &root);

    const samples = try allocator.alloc(u16, 33 * 33);
    @memset(samples, 30000);
    var map = try height_map.HeightMap.init(allocator, 33, samples);
    defer map.deinit();

    var wrong: u32 = 0;
    const Kind = enum { plain, toon, layered, deep, worn, painted, custom, landscape, body, crowd, turned_away };
    for (std.enums.values(Kind)) |kind| {
        var stage = try Stage.init(stage_fixture.noon);
        defer stage.deinit();
        stage.renderer.setAssetRoot(root[0..root_len]);
        stage.view = lookingFrom(.{ 0, 3, 4 }, .{ 0, 0.5, 0 });
        var crowds = crowd.Crowds.init(allocator, std.testing.io);
        defer crowds.deinit();
        switch (kind) {
            .plain, .toon, .layered, .deep, .worn, .painted, .custom, .turned_away => {
                try stage.block(.{ 0, 0, 0 }, .{ 12, 1, 8 }, "#7a5a40");
                var material = components.MaterialComponent{ .roughness = 0.95 };
                switch (kind) {
                    .toon => material.model = .toon,
                    .layered => material.clearcoat = 0.2,
                    // Without the highlight's share it is brighter than the others.
                    .custom => {
                        material.setShader("assets/lit.wgsl");
                        material.base_color = .{ 0.25, 0.25, 0.25, 1 };
                    },
                    .turned_away => material.weather = 0,
                    .deep => {
                        material.depth = 0.1;
                        material.mapping = .world;
                        material.setHeightTexture("assets/heights.png");
                    },
                    .worn => try stage.world.setComponent(stage.world.entitiesWith(components.MeshRenderer)[0], components.SurfaceWear, .{ .dirt = 0.3 }),
                    // Over all of the top, in the ground's own color.
                    .painted => {
                        const mark = try stage.world.createNamedEntity("Mark");
                        try stage.world.setComponent(mark, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
                        try stage.world.setComponent(mark, components.Decal, .{ .size = math.vec3(12, 1, 8), .lit = true });
                        try stage.world.setComponent(mark, components.MaterialComponent, .{ .base_color = .{ 0.19, 0.1, 0.05, 1 }, .roughness = 0.95 });
                    },
                    else => {},
                }
                try stage.world.setComponent(stage.world.entitiesWith(components.MeshRenderer)[0], components.MaterialComponent, material);
            },
            .landscape => {
                const land = try stage.world.createNamedEntity("Land");
                try stage.world.setComponent(land, Transform, Transform.ident.translate(math.vec3(0, -9, 0)));
                var terrain = components.Terrain{ .size = 256, .height = 20 };
                terrain.setHeightmap("flat.r16");
                terrain.setMaterial("#7a5a40");
                try stage.world.setComponent(land, components.Terrain, terrain);
                try stage.world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
                var rows = components.TerrainMaterials{};
                var ground = components.GroundMaterial{};
                ground.setMaterial("#7a5a40");
                _ = rows.add(ground);
                try stage.world.setComponent(land, components.TerrainMaterials, rows);
            },
            .body => {
                const person = try stage.world.createNamedEntity("Body");
                var mesh = components.MeshRenderer{};
                mesh.setMesh("assets/body.glb");
                try stage.world.setComponent(person, Transform, .ident);
                try stage.world.setComponent(person, components.MeshRenderer, mesh);
                // One that never moves is a statue, and snow lies on it.
                var animator = components.Animator{ .playing = false, .time = 0.5 };
                animator.setClip("Wave");
                try stage.world.setComponent(person, components.Animator, animator);
            },
            .crowd => {
                const swarm = try stage.world.createNamedEntity("Swarm");
                try stage.world.setComponent(swarm, Transform, .ident);
                var units = components.Crowd{ .capacity = 64, .spawn_at_start = 64, .spawn_radius = 3, .region_size = 64, .radius = 0.4, .unit_height = 1 };
                const material = "#7a5a40";
                @memcpy(units.material[0..material.len], material);
                units.material_len = material.len;
                try stage.world.setComponent(swarm, components.Crowd, units);
                try crowds.sync(&stage.world);
            },
        }
        const bare = try picture(&stage, 0, 0);
        defer allocator.free(bare);
        const wet = try picture(&stage, 1, 0);
        defer allocator.free(wet);
        const white = try picture(&stage, 0, covering);
        defer allocator.free(white);
        const middle = [4]u32{ 60, 40, 40, 20 };
        std.debug.print("{s}: bare {d:.1}, wet {d:.1} ({d:.2} apart), under snow {d:.1} ({d:.2} apart)\n", .{ @tagName(kind), shade(bare, middle), shade(wet, middle), stage_fixture.apart(bare, wet), shade(white, middle), stage_fixture.apart(bare, white) });
        const gets_wet = kind != .turned_away;
        const gathers = switch (kind) {
            .body, .crowd, .turned_away => false,
            else => true,
        };
        if ((stage_fixture.apart(bare, wet) > 0.05) != gets_wet) wrong += 1;
        // The ground beside it gets wet as well.
        if (kind == .painted and shade(wet, middle) > shade(bare, middle) - 2) wrong += 1;
        if ((shade(white, middle) > shade(bare, middle) + 15) != gathers) wrong += 1;
        // None at all: on a body as small as this one, snow is a hundredth of a step.
        if (!gathers and stage_fixture.apart(bare, white) > 0) wrong += 1;
    }
    try expectEqual(@as(u32, 0), wrong);
}

test "wet ground: what grows by rule keeps the rain off, also where it grew after the map was drawn" {
    const samples = try allocator.alloc(u16, 33 * 33);
    @memset(samples, 0);
    var map = try height_map.HeightMap.init(allocator, 33, samples);
    defer map.deinit();
    var stage = try Stage.init(stage_fixture.noon);
    defer stage.deinit();
    for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.cast_shadows = false;
    const land = try stage.world.createNamedEntity("Land");
    try stage.world.setComponent(land, Transform, .ident);
    var terrain = components.Terrain{ .size = 512, .height = 20 };
    terrain.setHeightmap("flat.r16");
    try stage.world.setComponent(land, components.Terrain, terrain);
    try stage.world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
    // Crowns five metres up, each wider than the way to the next.
    var crowns = components.ScatterRule{ .density = 0.06, .spacing = 1, .slope_max = 90, .draw_distance = 160, .scale = .{ 16, 0.2, 16, 0 }, .scale_jitter = 0, .sink = -5, .seed = 3 };
    crowns.setMesh("cube");
    crowns.setMaterial("#208030");
    var growth = components.TerrainScatter{};
    _ = growth.add(crowns);
    try stage.world.setComponent(land, components.TerrainScatter, growth);
    stage.view = lookingFrom(.{ 0, 1.8, 0 }, .{ 0, 0, -4 });

    var raining = after(0, 0);
    raining.now_fall = .{ 1, 0, 0, 0 };
    var seen: [2][]u8 = undefined;
    for (&seen, [_]Weather{ after(0, 0), raining }, 0..) |*pixels, weather, turn| {
        // Grown a few cells a frame, all of it anew for the rain.
        if (turn == 1) stage.world.getComponentMut(land, components.TerrainScatter).?.rules[0].seed = 4;
        try stage.world.setComponent(stage.sky, Weather, weather);
        for (0..12) |_| try stage.frame();
        pixels.* = try stage.shown();
    }
    defer for (seen) |pixels| allocator.free(pixels);
    try expect(stage.renderer.height_scatter.grown_near > 0);
    const drawn = stage.renderer.downfall.?.downfall.maps_drawn;
    // The first has only what stood by then, and that is all there is before this camera.
    try expect(drawn > 1);
    for (0..4) |_| try stage.frame();
    try expectEqual(drawn, stage.renderer.downfall.?.downfall.maps_drawn);
    // Under the crowns the ground is as it was; the crowns themselves are others.
    try expect(@abs(brightness(seen[0], 40, 60, 80, 25) - brightness(seen[1], 40, 60, 80, 25)) < 0.1);
    // A rule that casts no shadow keeps nothing off, as it keeps no light off.
    stage.world.getComponentMut(land, components.TerrainScatter).?.rules[0].cast_shadows = false;
    const through = try stage.picture();
    defer allocator.free(through);
    try stage.world.setComponent(stage.sky, Weather, after(0, 0));
    const without = try stage.picture();
    defer allocator.free(without);
    try expect(stage_fixture.apart(through, without) > 0.02);
}

test "wet ground: a host that warms up compiles nothing on the first wet frame, nor when it rains again" {
    var stage = try beside(true);
    defer stage.deinit();
    var raining = after(1, 0);
    raining.now_fall = .{ 1, 0, 0, 0 };
    try stage.world.setComponent(stage.sky, Weather, raining);
    // With all of them made at the start, whatever card this is.
    stage.renderer.pipeline.sparing = false;
    stage.renderer.warmUpFor(&stage.world, stage.settings);
    const lit = &stage.renderer.pipeline.lit;
    const built = lit.built;
    const downfall = &stage.renderer.downfall.?.downfall;
    const place = downfall.compiled.?.place;
    // Compiled, and not a byte held for drops.
    try expect(!downfall.holdsMemory() and downfall.compiled.?.show[0][0] != null and downfall.compiled.?.show[0][1] != null);
    for ([_]Weather{ raining, after(0, 0), raining }) |now| {
        try stage.world.setComponent(stage.sky, Weather, now);
        try stage.frame();
        try expectEqual(built, lit.built);
        try expect(downfall.compiled.?.place == place);
        try expectEqual(now.wetness > 0, downfall.holdsMemory());
    }
    // Instead of the solid ones without a weather, not besides them: all that
    // is more are the few every renderer begins with.
    var plain = world_renderer.WorldRenderer.init(allocator, stage.device.device, stage.device.queue);
    defer plain.deinit();
    plain.pipeline.sparing = false;
    plain.warmUp();
    try expect(built <= plain.pipeline.lit.built + 4);

    // A scene that gets its weather later has them all in that frame.
    try plain.renderWithSettings(&stage.world, stage.view.camera(), &stage.target, stage.time, stage.settings);
    const later = plain.pipeline.lit.built;
    try expect(later > built and plain.downfall.?.downfall.compiled.?.show[0][1] != null);
    plain.warmUp();
    try expectEqual(later, plain.pipeline.lit.built);
    // And without one the drops' own are given back.
    stage.world.removeComponent(stage.sky, Weather);
    try plain.renderWithSettings(&stage.world, stage.view.camera(), &stage.target, stage.time, stage.settings);
    try expect(plain.downfall.?.downfall.compiled == null and !plain.downfall.?.downfall.holdsMemory());
}

test "wet ground: a yard after rain, by day and by night" {
    for ([_][]const u8{ "yard-wet-day.png", "yard-wet-night.png" }, [_]f32{ 14, 0 }) |name, hour| {
        var there = after(1, 0);
        there.now_sky = .{ 0.4, 0.3, 0.6, 0.002 };
        try stage_fixture.yard(name, hour, there);
    }
}

test "wet ground: a street after rain at night, soaked by day, and under snow" {
    const wide = 320;
    const tall = 180;
    for ([_]struct { name: []const u8, hour: f32, wetness: f32, snow: f32, rain: f32 }{
        .{ .name = "wet-night.png", .hour = 0, .wetness = 1, .snow = 0, .rain = 0 },
        .{ .name = "wet-day.png", .hour = 11, .wetness = 1, .snow = 0, .rain = 0.4 },
        .{ .name = "wet-snow.png", .hour = 11, .wetness = 0, .snow = 0.08, .rain = 0 },
    }) |street| {
        var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = street.hour });
        defer stage.deinit();
        try stage.block(.{ 0, -0.5, 0 }, .{ 400, 1, 400 }, "#56524e");
        try stage.block(.{ -9, 3.5, -10 }, .{ 6, 7, 30 }, "#8a5a4a");
        try stage.block(.{ 9, 3.5, -10 }, .{ 6, 7, 30 }, "#8d877a");
        try stage.block(.{ 0, 4.6, -14 }, .{ 12.5, 0.3, 8 }, "#5f5648");
        try stage.block(.{ -3.2, 0.5, -4 }, .{ 1.6, 1, 1.6 }, "#a03020");
        if (street.hour == 0) {
            for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.intensity = 0;
            for ([_][3]f32{ .{ -5, 5, -4 }, .{ 4, 4, -14 }, .{ 5, 5, -22 } }) |at| {
                const lamp = try stage.world.createNamedEntity("Lamp");
                try stage.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])));
                try stage.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.72, 0.4, 1 }, .intensity = 60, .range = 22 });
            }
        }
        var there = after(street.wetness, street.snow);
        there.now_fall = .{ street.rain, 0, 0, 0 };
        there.now_sky = .{ if (street.hour == 0) 0 else 1, 0.3, 0.6, 0.004 };
        try stage.world.setComponent(stage.sky, Weather, there);
        stage.view = lookingFrom(.{ 0, 1.7, 3 }, .{ 0, 1, -10 });
        stage.time = 3;
        const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, .{ .weather_quality = .high });
        defer allocator.free(pixels);
        try stage_fixture.keep(street.name, wide, tall, pixels);
        try expect(stage.renderer.pipeline.rain_map != null);
    }
}
