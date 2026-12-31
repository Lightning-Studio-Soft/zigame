//! **Ground materials on a real device** (docs/RENDERING.md → "Ground
//! materials"): a height map with a low flat, a 45-degree slope and a high
//! plateau, seen from above, wears grass on the flat, rock on the slope, snow
//! on the plateau and a masked material over one quarter, each where its row
//! says; a `TerrainMaterials` with no rows draws byte for byte as no component,
//! and the ground is still one draw a tile. A picture repeated every 4 m over
//! the whole map repeats along the ground when drawn plainly and does not when
//! it is a ground material.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const pipeline_share = @import("pipeline_share.zig");
const reference_picture = @import("reference_picture.zig");
const refused_stills = @import("refused_stills.zig");
const small_copies = @import("small_copies_render_tests.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const HeightMap = height_map.HeightMap;
const Vec = math.Vec;

const width: u32 = 480;
const height: u32 = 480;

// ─── The slope, the flat and the plateau ────────────────────────────────────

const side: u32 = 257;
const size: f32 = 256;
const tall: f32 = 60;

/// Metres over black at `x`: 4 m below -48, 48 m above -4, 45 degrees between.
fn groundAt(x: f32) f32 {
    return std.math.clamp(4 + (x + 48), 4, 48);
}

fn stepSamples() ![]u16 {
    const out = try allocator.alloc(u16, side * side);
    for (0..side) |row| for (0..side) |column| {
        const x = @as(f32, @floatFromInt(column)) - size / 2;
        out[row * side + column] = @intFromFloat(@round(groundAt(x) / tall * 65535));
    };
    return out;
}

/// The mask's quarter: the map's -X, -Z corner.
const quarter = [_]u8{
    255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
    255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
    0,   0, 0, 255, 0,   0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
    0,   0, 0, 255, 0,   0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
};

fn rowsOf() components.TerrainMaterials {
    var set = components.TerrainMaterials{};
    var grass = components.GroundMaterial{ .slope_max = 25, .height_max = 30, .height_blend = 4 };
    grass.setMaterial("#2f8f2f");
    _ = set.add(grass);
    var rock = components.GroundMaterial{ .slope_min = 35, .slope_blend = 6 };
    rock.setMaterial("#8a8a8a");
    _ = set.add(rock);
    var snow = components.GroundMaterial{ .slope_max = 30, .height_min = 40, .height_blend = 4 };
    snow.setMaterial("#f4f4f4");
    _ = set.add(snow);
    var marked = components.GroundMaterial{};
    marked.setMaterial("#2040d0");
    marked.setMask("assets/quarter.png");
    _ = set.add(marked);
    return set;
}

const Dressing = enum { none, empty, rows };

fn stepWorld(world: *World, map: *const HeightMap, mask: *const ground_rules.Mask, dressing: Dressing) !void {
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = size, .height = tall };
    terrain.setHeightmap("step.r16");
    terrain.setMaterial("#7a5a3a");
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = map, .id = 1 });
    switch (dressing) {
        .none => {},
        .empty => try world.setComponent(land, components.TerrainMaterials, .{}),
        .rows => {
            try world.setComponent(land, components.TerrainMaterials, rowsOf());
            var masks = ground_rules.Masks{ .id = 1 };
            masks.materials[3] = mask;
            try world.setComponent(land, ground_rules.Masks, masks);
        },
    }
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -1, 0.2))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 1.2, .cast_shadows = false });
}

/// A camera at `eye` looking at `target`, seeing kilometres.
fn cameraAt(eye: [3]f32, target: [3]f32) world_renderer.EntityCamera {
    const forward = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    const across = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0.001)));
    return .{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = forward, .up = math.cross3(across, forward), .fov_y = 1.05, .near = 0.1, .far = 4000 };
}

fn stepCamera() world_renderer.EntityCamera {
    return cameraAt(.{ 0, 250, 30 }, .{ 0, 20, 0 });
}

fn render(device: *headless.HeadlessDevice, world: *World, camera: world_renderer.EntityCamera, root: ?[]const u8, stats: ?*world_renderer.FrameStats, name: []const u8) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    if (root) |folder| renderer.setAssetRoot(folder);
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
    errdefer allocator.free(pixels);
    if (stats) |out| out.* = renderer.frameStats();
    if (std.c.getenv("ZIGAME_TERRAIN_PNG_DIR")) |folder| {
        const bytes = try png.encodeRgba(allocator, width, height, pixels);
        defer allocator.free(bytes);
        const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
    }
    return pixels;
}

/// Where `point` lands in the picture.
fn pixelOf(camera: world_renderer.EntityCamera, point: Vec) [2]f32 {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    return .{
        (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)),
        (1 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height)),
    };
}

/// The mean colour of the 7 x 7 pixels around where the ground at `x`, `z` lands.
fn colorAt(pixels: []const u8, x: f32, z: f32) [3]f64 {
    const at = pixelOf(stepCamera(), math.vec3(x, groundAt(x), z));
    const column: u32 = @intFromFloat(std.math.clamp(at[0], 4, @as(f32, @floatFromInt(width - 5))));
    const row: u32 = @intFromFloat(std.math.clamp(at[1], 4, @as(f32, @floatFromInt(height - 5))));
    return support.meanColor(pixels, width, column - 3, column + 4, row - 3, row + 4);
}

fn greyish(color: [3]f64) bool {
    return @abs(color[0] - color[1]) < 14 and @abs(color[1] - color[2]) < 14;
}

test "height_ground: grass on the flat, rock on the slope, snow on the plateau and a masked quarter, one draw a tile, and no rows draws as no component" {
    const device = try headless.sharedDevice();
    var map = try HeightMap.init(allocator, side, try stepSamples());
    defer map.deinit();
    const mask = ground_rules.Mask{ .width = 4, .height = 4, .rgba = &quarter };

    var bare_world = World.init(allocator);
    defer bare_world.deinit();
    try stepWorld(&bare_world, &map, &mask, .none);
    var bare_stats: world_renderer.FrameStats = .{};
    const bare = try render(device, &bare_world, stepCamera(), null, &bare_stats, "ground-bare.png");
    defer allocator.free(bare);

    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    try stepWorld(&empty_world, &map, &mask, .empty);
    const empty = try render(device, &empty_world, stepCamera(), null, null, "ground-empty.png");
    defer allocator.free(empty);
    try reference_picture.expectExact(device.repeats, bare, empty);

    var dressed_world = World.init(allocator);
    defer dressed_world.deinit();
    try stepWorld(&dressed_world, &map, &mask, .rows);
    var dressed_stats: world_renderer.FrameStats = .{};
    const dressed = try render(device, &dressed_world, stepCamera(), null, &dressed_stats, "ground-dressed.png");
    defer allocator.free(dressed);
    try std.testing.expectEqual(bare_stats.draw_calls, dressed_stats.draw_calls);

    const grass = colorAt(dressed, -90, 60);
    const marked = colorAt(dressed, -90, -60);
    const rock = colorAt(dressed, -26, 60);
    const snow = colorAt(dressed, 60, 60);
    const snow_unmarked = colorAt(dressed, 60, -60);
    const own = colorAt(bare, -90, 60);
    if (support.printMode()) std.debug.print("\n[ground] grass {any} marked {any} rock {any} snow {any} snow, not marked {any}; without {any}; draws {d} and {d}\n", .{ grass, marked, rock, snow, snow_unmarked, own, bare_stats.draw_calls, dressed_stats.draw_calls });
    // The terrain's own brown, everywhere, without the rows.
    try expect(own[0] > own[2] * 1.15);
    try expect(grass[1] > grass[0] * 1.2 and grass[1] > grass[2] * 1.2);
    try expect(marked[2] > marked[0] * 1.25 and marked[2] > marked[1] * 1.1);
    try expect(greyish(rock) and greyish(snow) and greyish(snow_unmarked));
    try expect(snow[1] > rock[1] + 15);
    try expect(@abs(snow[1] - snow_unmarked[1]) < 12);
}

test "height_ground: a sun that gets its size in the middle of a scene leaves the ground its materials" {
    const device = try headless.sharedDevice();
    var map = try HeightMap.init(allocator, side, try stepSamples());
    defer map.deinit();
    const mask = ground_rules.Mask{ .width = 4, .height = 4, .rgba = &quarter };
    var world = World.init(allocator);
    defer world.deinit();
    try stepWorld(&world, &map, &mask, .rows);
    const light = for (world.entitiesWith(components.LightComponent)) |entity| {
        break world.getComponentMut(entity, components.LightComponent).?;
    } else unreachable;
    light.cast_shadows = true;

    // A person watches it: no frame waits for a pipeline.
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.assets.loading = .background;
    var target: world_renderer.ColorTarget = try .create(device.device, width, height);
    defer target.deinit();
    for (0..3) |_| try renderer.renderWithSettings(&world, stepCamera().camera(), &target, 0, .{});
    try expect(renderer.pipeline.watched and renderer.pipeline.ground.built > 0);

    light.shadow_softness = 4;
    const asked = pipeline_share.asked;
    try renderer.renderWithSettings(&world, stepCamera().camera(), &target, 0, .{});
    try std.testing.expectEqual(asked, pipeline_share.asked);
    if (renderer.pipeline.sparing) {
        // The one for a hard sun stood in, whose edges are hard, until its own is made behind the frames.
        renderer.pipeline.builder.catchUp();
        try renderer.renderWithSettings(&world, stepCamera().camera(), &target, 0, .{});
    }
    const goes_on = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(goes_on);
    const own = try render(device, &world, stepCamera(), null, null, "ground-soft-sun.png");
    defer allocator.free(own);
    try reference_picture.expectExact(device.repeats, own, goes_on);
}

// ─── A picture repeated every 4 m ───────────────────────────────────────────

const flat_side: u32 = 129;
const flat_size: f32 = 512;
const tile: f32 = 4;

/// A picture of soft blotches, the same every run, that repeats as plainly as a
/// picture can.
fn blotchesPng() ![]u8 {
    const picture_side = 64;
    var random = std.Random.DefaultPrng.init(0xB107);
    var coarse: [8 * 8]f32 = undefined;
    for (&coarse) |*value| value.* = random.random().float(f32);
    var rgba: [picture_side * picture_side * 4]u8 = undefined;
    for (0..picture_side) |row| for (0..picture_side) |column| {
        // Bilinear between the coarse knots, wrapping, so the picture tiles.
        const u = @as(f32, @floatFromInt(column)) / 8;
        const v = @as(f32, @floatFromInt(row)) / 8;
        const x0: usize = @intFromFloat(@floor(u));
        const y0: usize = @intFromFloat(@floor(v));
        const fx = u - @floor(u);
        const fy = v - @floor(v);
        const top = coarse[y0 % 8 * 8 + x0 % 8] * (1 - fx) + coarse[y0 % 8 * 8 + (x0 + 1) % 8] * fx;
        const bottom = coarse[(y0 + 1) % 8 * 8 + x0 % 8] * (1 - fx) + coarse[(y0 + 1) % 8 * 8 + (x0 + 1) % 8] * fx;
        const value: u8 = @intFromFloat(40 + 200 * (top * (1 - fy) + bottom * fy));
        const index = (row * picture_side + column) * 4;
        rgba[index..][0..4].* = .{ value, value, value, 255 };
    };
    return png.encodeRgba(allocator, picture_side, picture_side, &rgba);
}

fn flatCamera() world_renderer.EntityCamera {
    return cameraAt(.{ 0, 160, 0.5 }, .{ 0, 0, 0 });
}

fn flatWorld(world: *World, map: *const HeightMap, as_ground: bool) !void {
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = flat_size, .height = 10 };
    terrain.setHeightmap("flat.r16");
    if (as_ground) {
        terrain.setMaterial("#ffffff");
        var set = components.TerrainMaterials{};
        var blotches = components.GroundMaterial{ .tile = tile };
        blotches.setMaterial("assets/blotches.png");
        _ = set.add(blotches);
        try world.setComponent(land, components.TerrainMaterials, set);
    } else {
        terrain.setMaterial("assets/blotches.png");
        try world.setComponent(land, components.MaterialComponent, .{ .uv_scale = .{ flat_size / tile, flat_size / tile, 0, 0 } });
    }
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = map, .id = 2 });
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.vec3(0, -1, 0)) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
}

fn luma(pixels: []const u8, column: f32, row: u32) f32 {
    // Between two pixels of the row, by the fraction.
    const left: u32 = @intFromFloat(@floor(column));
    const share = column - @floor(column);
    const a = support.pixelAt(pixels, width, left, row);
    const b = support.pixelAt(pixels, width, left + 1, row);
    const la = 0.299 * @as(f32, @floatFromInt(a[0])) + 0.587 * @as(f32, @floatFromInt(a[1])) + 0.114 * @as(f32, @floatFromInt(a[2]));
    const lb = 0.299 * @as(f32, @floatFromInt(b[0])) + 0.587 * @as(f32, @floatFromInt(b[1])) + 0.114 * @as(f32, @floatFromInt(b[2]));
    return la + (lb - la) * share;
}

/// How alike the middle of the picture is to itself `shift` pixels along: 1
/// the same, 0 unrelated.
fn likeness(pixels: []const u8, shift: f32) f32 {
    const first: u32 = width / 4;
    const last: u32 = width * 3 / 4;
    var sum_a: f64 = 0;
    var sum_b: f64 = 0;
    var count: f64 = 0;
    for (height / 4..height * 3 / 4) |row| for (first..last) |column| {
        sum_a += luma(pixels, @floatFromInt(column), @intCast(row));
        sum_b += luma(pixels, @as(f32, @floatFromInt(column)) + shift, @intCast(row));
        count += 1;
    };
    const mean_a = sum_a / count;
    const mean_b = sum_b / count;
    var together: f64 = 0;
    var spread_a: f64 = 0;
    var spread_b: f64 = 0;
    for (height / 4..height * 3 / 4) |row| for (first..last) |column| {
        const a = luma(pixels, @floatFromInt(column), @intCast(row)) - mean_a;
        const b = luma(pixels, @as(f32, @floatFromInt(column)) + shift, @intCast(row)) - mean_b;
        together += a * b;
        spread_a += a * a;
        spread_b += b * b;
    };
    return @floatCast(together / @sqrt(spread_a * spread_b));
}

test "height_ground: a picture repeated every 4 m repeats on the ground drawn plainly and does not as a ground material" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const picture = try blotchesPng();
    defer allocator.free(picture);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/blotches.png", .data = picture });

    const flat = try allocator.alloc(u16, flat_side * flat_side);
    @memset(flat, 0);
    var map = try HeightMap.init(allocator, flat_side, flat);
    defer map.deinit();

    var plain_world = World.init(allocator);
    defer plain_world.deinit();
    try flatWorld(&plain_world, &map, false);
    const plain = try render(device, &plain_world, flatCamera(), root, null, "ground-repeat-plain.png");
    defer allocator.free(plain);

    var ground_world = World.init(allocator);
    defer ground_world.deinit();
    try flatWorld(&ground_world, &map, true);
    const ground = try render(device, &ground_world, flatCamera(), root, null, "ground-repeat-varied.png");
    defer allocator.free(ground);

    // One repeat of the picture, in pixels, where the camera looks.
    const period = @abs(pixelOf(flatCamera(), math.vec3(tile, 0, 0))[0] - pixelOf(flatCamera(), math.vec3(0, 0, 0))[0]);
    var plain_like: f32 = 0;
    var ground_like: f32 = 0;
    for (1..4) |repeats| {
        const shift = period * @as(f32, @floatFromInt(repeats));
        plain_like += likeness(plain, shift) / 3;
        ground_like += likeness(ground, shift) / 3;
    }
    if (support.printMode()) std.debug.print("\n[ground] one repeat {d:.1} px; alike one to three repeats along: plain {d:.2}, as a ground material {d:.2}\n", .{ period, plain_like, ground_like });
    try expect(period > 6);
    try expect(plain_like > 0.7);
    try expect(ground_like < 0.35);
}

test "height_ground: a still has the ground's pictures, whichever piece of its work is refused" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const picture = try blotchesPng();
    defer allocator.free(picture);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/blotches.png", .data = picture });
    const flat = try allocator.alloc(u16, flat_side * flat_side);
    @memset(flat, 0);
    var map = try HeightMap.init(allocator, flat_side, flat);
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try flatWorld(&world, &map, true);
    const stills: refused_stills.Scene = .{ .device = device, .world = &world, .camera = flatCamera(), .root = root };
    try stills.expectWhole();
}

// ─── A picture's bumps ──────────────────────────────────────────────────────

/// Bumps that repeat every `tile` metres, as a picture of how high they are and
/// one of which way they lean, both of the same lumps.
fn writeBumps(folder: std.Io.Dir) !void {
    const picture_side = 128;
    var heights: [picture_side * picture_side * 4]u8 = undefined;
    var leans: [picture_side * picture_side * 4]u8 = undefined;
    for (0..picture_side) |row| for (0..picture_side) |column| {
        const u = (@as(f32, @floatFromInt(column)) + 0.5) / picture_side * std.math.tau;
        const v = (@as(f32, @floatFromInt(row)) + 0.5) / picture_side * std.math.tau;
        const high = (@sin(u + 0.4) * @cos(v) + @sin(2 * v + u + 1.1) + @cos(2 * u - v)) / 3;
        const along_u = (@cos(u + 0.4) * @cos(v) + @cos(2 * v + u + 1.1) - 2 * @sin(2 * u - v)) / 3;
        const along_v = (-@sin(u + 0.4) * @sin(v) + 2 * @cos(2 * v + u + 1.1) + @sin(2 * u - v)) / 3;
        // Red leans the way u grows, green up the picture: to where it falls.
        const lean = math.normalize3(math.vec3(-along_u * 0.5, along_v * 0.5, 1));
        const index = (row * picture_side + column) * 4;
        const grey: u8 = @intFromFloat(@round(128 + 90 * high));
        heights[index..][0..4].* = .{ grey, grey, grey, 255 };
        for (0..3) |lane| leans[index + lane] = @intFromFloat(@round((@as([4]f32, lean)[lane] * 0.5 + 0.5) * 255));
        leans[index + 3] = 255;
    };
    for ([_][]const u8{ "assets/bumps.png", "assets/bumps_normal.png" }, [_][]const u8{ &heights, &leans }) |name, rgba| {
        const bytes = try png.encodeRgba(allocator, picture_side, picture_side, rgba);
        defer allocator.free(bytes);
        try folder.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    }
    try folder.createDirPath(std.testing.io, "assets/materials");
    try folder.writeFile(std.testing.io, .{ .sub_path = "assets/materials/bumps.json", .data = "{\"roughness\":1,\"normal_texture\":\"assets/bumps_normal.png\"}" });
}

/// How much of what `lit` has over `dark` goes with the ground falling along the
/// picture's columns or rows, as `heights` shows it: 1 all of it, -1 the other way
/// round.
fn fallsTowards(heights: []const u8, lit: []const u8, dark: []const u8, rows: bool) f32 {
    var together: f64 = 0;
    var spread_a: f64 = 0;
    var spread_b: f64 = 0;
    for (height / 8..height * 7 / 8) |row| for (width / 8..width * 7 / 8) |column| {
        const x: f32 = @floatFromInt(column);
        const y: u32 = @intCast(row);
        const falls = if (rows) luma(heights, x, y - 1) - luma(heights, x, y + 1) else luma(heights, x - 1, y) - luma(heights, x + 1, y);
        const brighter = luma(lit, x, y) - luma(dark, x, y);
        together += falls * brighter;
        spread_a += falls * falls;
        spread_b += brighter * brighter;
    };
    return @floatCast(together / @sqrt(spread_a * spread_b));
}

test "height_ground: a picture's bumps lean the way they lie, however the picture is turned" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try writeBumps(tmp.dir);
    const flat = try allocator.alloc(u16, flat_side * flat_side);
    @memset(flat, 0);
    var map = try HeightMap.init(allocator, flat_side, flat);
    defer map.deinit();
    // Near enough for a bump to be tens of pixels, over several turns of the picture.
    const camera = cameraAt(.{ 0, 60, 0.2 }, .{ 0, 0, 0 });
    // The anisotropic filter of a software GPU goes by the pixels beside it, not by
    // the gradients it is given, and blurs single pixels where one turn of the
    // picture hands over to the next. Without anisotropy it reads what a card does.
    const enough: f32 = if (device.software) 0.7 else 0.9;

    // Worn plainly, repeated as it is, and as a ground material, turned here and there.
    for ([_]bool{ false, true }) |as_ground| {
        var pictures: [5][]u8 = undefined;
        var drawn: usize = 0;
        defer for (pictures[0..drawn]) |pixels| allocator.free(pixels);
        // How high it is, and the sun low from +x, -x, +z and -z.
        for ([_][3]f32{ .{ 0, -1, 0 }, .{ -1, -0.6, 0 }, .{ 1, -0.6, 0 }, .{ 0, -0.6, -1 }, .{ 0, -0.6, 1 } }, 0..) |rays, index| {
            var world = World.init(allocator);
            defer world.deinit();
            try flatWorld(&world, &map, as_ground);
            const land = world.entitiesWith(components.Terrain)[0];
            const worn = if (index == 0) "assets/bumps.png" else "assets/materials/bumps.json";
            if (as_ground) world.getComponentMut(land, components.TerrainMaterials).?.materials[0].setMaterial(worn) else {
                world.getComponentMut(land, components.Terrain).?.setMaterial(if (index == 0) worn else "#ffffff");
                if (index > 0) world.getComponentMut(land, components.MaterialComponent).?.setNormalTexture("assets/bumps_normal.png");
            }
            const sun = world.entitiesWith(components.LightComponent)[0];
            world.getComponentMut(sun, Transform).?.rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(rays[0], rays[1], rays[2])));
            var name: [48]u8 = undefined;
            pictures[index] = try render(device, &world, camera, root, null, try std.fmt.bufPrint(&name, "ground-bumps-{s}-{d}.png", .{ if (as_ground) "varied" else "plain", index }));
            drawn += 1;
        }
        // Across the picture is x, and down it is z, one way or the other.
        const middle = pixelOf(camera, math.vec3(0, 0, 0));
        const right: f32 = if (pixelOf(camera, math.vec3(1, 0, 0))[0] > middle[0]) 1 else -1;
        const below: f32 = if (pixelOf(camera, math.vec3(0, 0, 1))[1] > middle[1]) 1 else -1;
        const across = right * fallsTowards(pictures[0], pictures[1], pictures[2], false);
        const down = below * fallsTowards(pictures[0], pictures[3], pictures[4], true);
        errdefer std.debug.print("as a ground material {}: lit where it falls towards the sun by {d:.3} across and {d:.3} down\n", .{ as_ground, across, down });
        if (support.printMode()) std.debug.print("\n[ground] as a ground material {}: lit where it falls towards the sun by {d:.3} across and {d:.3} down\n", .{ as_ground, across, down });
        try expect(across > enough and down > enough);
    }
}

test "height_ground: near by, no pixel of the ground is read from a far too small copy" {
    const device = try headless.sharedDevice();
    // A software GPU's anisotropic filter blurs single pixels where one turn of a
    // picture hands over to the next (the test above): those would be counted.
    if (device.software) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try writeBumps(tmp.dir);
    const picture = try blotchesPng();
    defer allocator.free(picture);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/blotches.png", .data = picture });
    const flat = try allocator.alloc(u16, flat_side * flat_side);
    @memset(flat, 0);
    var map = try HeightMap.init(allocator, flat_side, flat);
    defer map.deinit();
    const mask = ground_rules.Mask{ .width = 4, .height = 4, .rgba = &quarter };

    // Its own picture and a row's, turned here and there, a row's bumps, and the
    // mask, which ends in the middle of the picture.
    var world = World.init(allocator);
    defer world.deinit();
    try flatWorld(&world, &map, true);
    const land = world.entitiesWith(components.Terrain)[0];
    world.getComponentMut(land, components.Terrain).?.setMaterial("assets/blotches.png");
    try world.setComponent(land, components.MaterialComponent, .{ .uv_scale = .{ flat_size / tile, flat_size / tile, 0, 0 } });
    var set = components.TerrainMaterials{};
    var bumps = components.GroundMaterial{ .tile = tile };
    bumps.setMaterial("assets/materials/bumps.json");
    bumps.setMask("assets/quarter.png");
    _ = set.add(bumps);
    var turned = components.GroundMaterial{ .tile = tile };
    turned.setMaterial("assets/blotches.png");
    turned.setMask("assets/quarter.png");
    _ = set.add(turned);
    try world.setComponent(land, components.TerrainMaterials, set);
    var masks = ground_rules.Masks{ .id = 1 };
    masks.materials[0] = &mask;
    masks.materials[1] = &mask;
    try world.setComponent(land, ground_rules.Masks, masks);
    const sun = world.entitiesWith(components.LightComponent)[0];
    world.getComponentMut(sun, Transform).?.rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(-0.8, -0.8, -0.4)));

    var wrong: usize = 0;
    // In the masked quarter, where it fades out, and past it; a texel is 4 pixels.
    for ([_][2]f32{ .{ -160, -160 }, .{ -32, -160 }, .{ 40, 40 } }, 0..) |at, index| {
        var name: [40]u8 = undefined;
        const pixels = try render(device, &world, cameraAt(.{ at[0] + 1, 6, at[1] + 2 }, .{ at[0], 0, at[1] }), root, null, try std.fmt.bufPrint(&name, "ground-near-{d}.png", .{index}));
        defer allocator.free(pixels);
        const count = small_copies.standOut(pixels, width, 24);
        std.debug.print("height_ground: near by at {d:.0}, {d:.0}: {d} pixels stand out\n", .{ at[0], at[1], count });
        wrong += count;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}
