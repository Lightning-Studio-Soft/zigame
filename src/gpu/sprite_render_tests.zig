//! What the sprite/tilemap pass actually puts on screen, measured on a real
//! device (docs/RENDERING.md → "Sprites and tilemaps"): a plain-colour sprite
//! covers the frame it should, `flip_x` mirrors the sampled texture, `frame`
//! picks the right cell of a sheet, a tilemap draws the checker its file
//! describes, and `layer` decides which of two overlapping sprites wins.
//! Same "project a world point through the renderer's own view-projection"
//! approach as `material_render_tests.zig`, so the probes survive a camera
//! tweak instead of guessing a pixel.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");

const Vec = math.Vec;
const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 128;

/// A temp "project" with an `assets/` folder, mirroring `assets/cache_tests.zig`'s
/// `AssetDir` (not reused directly: that one is private to its file).
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn write(self: *AssetDir, sub_path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

/// `width x height`, the left half `left` (RGBA8) and the right half `right`.
/// Used both as a plain texture (flip test) and as a 2×1 sheet (frame test).
fn twoToneHorizontalPng(alloc: std.mem.Allocator, w: u32, h: u32, left: [4]u8, right: [4]u8) ![]u8 {
    const pixels = try alloc.alloc(u8, @as(usize, w) * h * 4);
    defer alloc.free(pixels);
    for (0..h) |row| {
        for (0..w) |col| {
            const color = if (col < w / 2) left else right;
            @memcpy(pixels[(row * w + col) * 4 ..][0..4], &color);
        }
    }
    return png.encodeRgba(alloc, w, h, pixels);
}

/// A camera looking straight down -Z, centred on `at`, showing a
/// `2*ortho_half x 2*ortho_half` square (aspect 1:1, `width == height`).
fn orthoCamera(at: Vec, ortho_half: f32) world_renderer.EntityCamera {
    return .{
        .pos = math.vec3(at[0], at[1], at[2] + 5),
        .forward = math.vec3(0, 0, -1),
        .up = math.vec3_up,
        .fov_y = 0,
        .near = 0.1,
        .far = 100,
        .mode = .orthographic,
        .ortho_size = ortho_half,
    };
}

/// Where `point` lands in the readback image (rows top to bottom) — the same
/// construction `material_render_tests.zig`'s `pixelOf` uses.
fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec) struct { x: usize, y: usize } {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    const px = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    const py = (1.0 - (ndc_y * 0.5 + 0.5)) * @as(f32, @floatFromInt(height));
    return .{
        .x = @intFromFloat(std.math.clamp(px, 1.0, @as(f32, @floatFromInt(width - 2)))),
        .y = @intFromFloat(std.math.clamp(py, 1.0, @as(f32, @floatFromInt(height - 2)))),
    };
}

/// Mean RGB (0..255) of the 3×3 patch centred on `point`.
fn rgbAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) [3]f32 {
    const center = pixelOf(camera, point);
    var total = [3]f32{ 0, 0, 0 };
    var samples: f32 = 0;
    var row = center.y - 1;
    while (row <= center.y + 1) : (row += 1) {
        var column = center.x - 1;
        while (column <= center.x + 1) : (column += 1) {
            const index = (row * width + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
            samples += 1;
        }
    }
    for (&total) |*channel| channel.* /= samples;
    return total;
}

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

fn renderWorld(device: *headless.HeadlessDevice, root: []const u8, world: *const World, camera: world_renderer.EntityCamera) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

fn isRed(rgb: [3]f32) bool {
    return rgb[0] > 150 and rgb[1] < 80 and rgb[2] < 80;
}

test "a red sprite at the origin fills the ortho view within 5%" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Quad");
    try world.setComponent(entity, Transform, Transform.ident);
    try world.setComponent(entity, components.Sprite, .{ .size = math.vec2(2, 2), .color = math.vec4(1, 0, 0, 1) });

    const camera = orthoCamera(math.vec3_zero, 1.0);
    const pixels = try renderWorld(device, "", &world, camera);
    defer allocator.free(pixels);

    var red_count: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (isRed(.{ @floatFromInt(pixels[index]), @floatFromInt(pixels[index + 1]), @floatFromInt(pixels[index + 2]) })) red_count += 1;
    }
    const total: f32 = @floatFromInt(width * height);
    const coverage = @as(f32, @floatFromInt(red_count)) / total;
    try std.testing.expect(coverage > 0.95);
}

test "flip_x mirrors a two-colour sheet" {
    const device = try gpuOrSkip();
    var project = try AssetDir.init();
    defer project.deinit();

    const red = [4]u8{ 220, 20, 20, 255 };
    const blue = [4]u8{ 20, 20, 220, 255 };
    const image = try twoToneHorizontalPng(allocator, 64, 32, red, blue);
    defer allocator.free(image);
    try project.write("assets/lr.png", image);

    const camera = orthoCamera(math.vec3_zero, 1.0);
    const left_probe = math.vec3(-0.5, 0, 0);

    var normal = World.init(allocator);
    defer normal.deinit();
    {
        const entity = try normal.createNamedEntity("Quad");
        try normal.setComponent(entity, Transform, Transform.ident);
        var sprite = components.Sprite{ .size = math.vec2(2, 2) };
        sprite.setTexture("assets/lr.png");
        try normal.setComponent(entity, components.Sprite, sprite);
    }
    const normal_pixels = try renderWorld(device, project.root(), &normal, camera);
    defer allocator.free(normal_pixels);
    // No flip: screen-left shows the texture's own left half (red).
    try std.testing.expect(isRed(rgbAt(normal_pixels, &camera, left_probe)));

    var flipped = World.init(allocator);
    defer flipped.deinit();
    {
        const entity = try flipped.createNamedEntity("Quad");
        try flipped.setComponent(entity, Transform, Transform.ident);
        var sprite = components.Sprite{ .size = math.vec2(2, 2), .flip_x = true };
        sprite.setTexture("assets/lr.png");
        try flipped.setComponent(entity, components.Sprite, sprite);
    }
    const flipped_pixels = try renderWorld(device, project.root(), &flipped, camera);
    defer allocator.free(flipped_pixels);
    // Flipped: screen-left now shows the texture's right half (blue).
    const left_rgb = rgbAt(flipped_pixels, &camera, left_probe);
    try std.testing.expect(left_rgb[2] > 150 and left_rgb[0] < 80);
}

test "frame = 1 on a 2x1 sheet shows the second half" {
    const device = try gpuOrSkip();
    var project = try AssetDir.init();
    defer project.deinit();

    const green = [4]u8{ 20, 220, 20, 255 };
    const magenta = [4]u8{ 220, 20, 220, 255 };
    const image = try twoToneHorizontalPng(allocator, 64, 32, green, magenta);
    defer allocator.free(image);
    try project.write("assets/sheet.png", image);

    const camera = orthoCamera(math.vec3_zero, 1.0);
    const center_probe = math.vec3_zero;

    var first = World.init(allocator);
    defer first.deinit();
    {
        const entity = try first.createNamedEntity("Quad");
        try first.setComponent(entity, Transform, Transform.ident);
        var sprite = components.Sprite{ .size = math.vec2(2, 2), .frames = math.vec2(2, 1), .frame = 0 };
        sprite.setTexture("assets/sheet.png");
        try first.setComponent(entity, components.Sprite, sprite);
    }
    const first_pixels = try renderWorld(device, project.root(), &first, camera);
    defer allocator.free(first_pixels);
    const first_rgb = rgbAt(first_pixels, &camera, center_probe);
    try std.testing.expect(first_rgb[1] > 150 and first_rgb[0] < 80 and first_rgb[2] < 80); // green

    var second = World.init(allocator);
    defer second.deinit();
    {
        const entity = try second.createNamedEntity("Quad");
        try second.setComponent(entity, Transform, Transform.ident);
        var sprite = components.Sprite{ .size = math.vec2(2, 2), .frames = math.vec2(2, 1), .frame = 1 };
        sprite.setTexture("assets/sheet.png");
        try second.setComponent(entity, components.Sprite, sprite);
    }
    const second_pixels = try renderWorld(device, project.root(), &second, camera);
    defer allocator.free(second_pixels);
    const second_rgb = rgbAt(second_pixels, &camera, center_probe);
    try std.testing.expect(second_rgb[0] > 150 and second_rgb[2] > 150 and second_rgb[1] < 80); // magenta
}

/// A `columns x 1` tileset, `cell_px` pixels square each, alternating `first`
/// and `second`.
fn tilesetPng(alloc: std.mem.Allocator, columns: u32, cell_px: u32, first: [4]u8, second: [4]u8) ![]u8 {
    const w = columns * cell_px;
    const h = cell_px;
    const pixels = try alloc.alloc(u8, @as(usize, w) * h * 4);
    defer alloc.free(pixels);
    for (0..h) |row| {
        for (0..w) |col| {
            const tile = col / cell_px;
            const color = if (tile % 2 == 0) first else second;
            @memcpy(pixels[(row * w + col) * 4 ..][0..4], &color);
        }
    }
    return png.encodeRgba(alloc, w, h, pixels);
}

test "a 4x4 tilemap of two tile kinds renders the checker" {
    const device = try gpuOrSkip();
    var project = try AssetDir.init();
    defer project.deinit();

    const green = [4]u8{ 20, 220, 20, 255 };
    const magenta = [4]u8{ 220, 20, 220, 255 };
    const tileset = try tilesetPng(allocator, 2, 8, green, magenta);
    defer allocator.free(tileset);
    try project.write("assets/tiles.png", tileset);
    try project.write("assets/level.tiles.txt", "0,1,0,1\n1,0,1,0\n0,1,0,1\n1,0,1,0\n");

    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Level");
    try world.setComponent(entity, Transform, Transform.ident);
    var tile_map = components.Tilemap{ .tile_size = math.vec2(8, 8), .columns = 2, .cell_size = math.vec2(1, 1), .width = 4, .height = 4 };
    tile_map.setTileset("assets/tiles.png");
    tile_map.setMap("assets/level.tiles.txt");
    try world.setComponent(entity, components.Tilemap, tile_map);

    // The 4x4 grid spans local (0,0)..(4,4); centre the ortho view on it.
    const camera = orthoCamera(math.vec3(2, 2, 0), 2.0);
    const pixels = try renderWorld(device, project.root(), &world, camera);
    defer allocator.free(pixels);

    // Row 0 of the file is the map's TOP row (docs/PROJECT_FORMAT.md → "Assets").
    // (col 0, row 0) = tile 0 = green; (col 1, row 0) = tile 1 = magenta.
    const top_left = rgbAt(pixels, &camera, math.vec3(0.5, 3.5, 0));
    const top_second = rgbAt(pixels, &camera, math.vec3(1.5, 3.5, 0));
    try std.testing.expect(top_left[1] > 150 and top_left[0] < 80);
    try std.testing.expect(top_second[0] > 150 and top_second[2] > 150 and top_second[1] < 80);

    // Row 1 ("1,0,1,0"): the same column now shows the other tile.
    const row1_left = rgbAt(pixels, &camera, math.vec3(0.5, 2.5, 0));
    try std.testing.expect(row1_left[0] > 150 and row1_left[2] > 150 and row1_left[1] < 80);
}

test "a tileset wider than a texture may be draws its own tiles: they are counted in the picture's pixels" {
    // 2048 tiles of 8 pixels are 16384, twice what a texture holds: the GPU
    // refused it, and the frame came out white.
    const device = try gpuOrSkip();
    var project = try AssetDir.init();
    defer project.deinit();
    const green = [4]u8{ 20, 220, 20, 255 };
    const magenta = [4]u8{ 220, 20, 220, 255 };
    const tileset = try tilesetPng(allocator, 2048, 8, green, magenta);
    defer allocator.free(tileset);
    try project.write("assets/wide.png", tileset);
    // Tiles of the second half too, which a sheet counted in halved pixels has not.
    try project.write("assets/level.tiles.txt", "0,1\n2046,2047\n");

    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Level");
    try world.setComponent(entity, Transform, Transform.ident);
    var tile_map = components.Tilemap{ .tile_size = math.vec2(8, 8), .columns = 2048, .cell_size = math.vec2(1, 1), .width = 2, .height = 2, .filter = .nearest };
    tile_map.setTileset("assets/wide.png");
    tile_map.setMap("assets/level.tiles.txt");
    try world.setComponent(entity, components.Tilemap, tile_map);
    const camera = orthoCamera(math.vec3(1, 1, 0), 1.0);
    const pixels = try renderWorld(device, project.root(), &world, camera);
    defer allocator.free(pixels);
    for ([_]f32{ 0.5, 1.5 }) |y| {
        const even = rgbAt(pixels, &camera, math.vec3(0.5, y, 0));
        const odd = rgbAt(pixels, &camera, math.vec3(1.5, y, 0));
        try std.testing.expect(even[1] > 150 and even[0] < 80);
        try std.testing.expect(odd[0] > 150 and odd[2] > 150 and odd[1] < 80);
    }
}

test "layer ordering: the higher layer wins on overlap regardless of creation order" {
    const device = try gpuOrSkip();

    const camera = orthoCamera(math.vec3_zero, 1.0);
    const center_probe = math.vec3_zero;

    // Blue (layer 1) created FIRST, red (layer 0) created second — if the
    // pass sorted by creation order instead of `layer`, red (drawn last)
    // would win; it must not.
    var world = World.init(allocator);
    defer world.deinit();
    {
        const entity = try world.createNamedEntity("Blue");
        try world.setComponent(entity, Transform, Transform.ident);
        try world.setComponent(entity, components.Sprite, .{ .size = math.vec2(2, 2), .color = math.vec4(0, 0, 1, 1), .layer = 1 });
    }
    {
        const entity = try world.createNamedEntity("Red");
        try world.setComponent(entity, Transform, Transform.ident);
        try world.setComponent(entity, components.Sprite, .{ .size = math.vec2(2, 2), .color = math.vec4(1, 0, 0, 1), .layer = 0 });
    }
    const pixels = try renderWorld(device, "", &world, camera);
    defer allocator.free(pixels);
    const rgb = rgbAt(pixels, &camera, center_probe);
    try std.testing.expect(rgb[2] > 150 and rgb[0] < 80); // blue on top
}

test "a tilemap is built once and reused: a still frame rebuilds nothing" {
    const device = try gpuOrSkip();
    var project = try AssetDir.init();
    defer project.deinit();

    const green = [4]u8{ 20, 220, 20, 255 };
    const magenta = [4]u8{ 220, 20, 220, 255 };
    const tileset = try tilesetPng(allocator, 2, 8, green, magenta);
    defer allocator.free(tileset);
    try project.write("assets/tiles.png", tileset);
    try project.write("assets/level.tiles.txt", "0,1,0,1\n1,0,1,0\n0,1,0,1\n1,0,1,0\n");

    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Level");
    try world.setComponent(entity, Transform, Transform.ident);
    var tile_map = components.Tilemap{ .tile_size = math.vec2(8, 8), .columns = 2, .cell_size = math.vec2(1, 1), .width = 4, .height = 4 };
    tile_map.setTileset("assets/tiles.png");
    tile_map.setMap("assets/level.tiles.txt");
    try world.setComponent(entity, components.Tilemap, tile_map);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(project.root());
    var target = try world_renderer.ColorTarget.create(renderer.device, width, height);
    defer target.deinit();
    const camera = orthoCamera(math.vec3(2, 2, 0), 2.0);

    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 1), renderer.tilemap_builds_total);
    const instances_first = renderer.sprite_instances.items.len;
    try std.testing.expectEqual(@as(usize, 16), instances_first);

    // Two more frames of a still scene: the grid is walked zero more times,
    // and the drawn set is byte-for-byte the same (a cache that returned a
    // stale or empty list would show up here, not just in the counter).
    for (0..2) |_| {
        try renderer.render(&world, camera.camera(), &target, 0);
        try std.testing.expectEqual(@as(u32, 1), renderer.tilemap_builds_total);
        try std.testing.expectEqual(instances_first, renderer.sprite_instances.items.len);
    }

    // Moving the entity DOES rebuild: the cells' world positions changed.
    const moved = world.getComponentMut(entity, Transform).?;
    moved.position = math.vec3(1, 0, 0);
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 2), renderer.tilemap_builds_total);

    // So does a hot reload of the map file, even with identical dimensions.
    try project.write("assets/level.tiles.txt", "1,1,1,1\n1,1,1,1\n1,1,1,1\n1,1,1,1\n");
    renderer.invalidateAsset("assets/level.tiles.txt");
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(@as(u32, 3), renderer.tilemap_builds_total);

    // And removing the component drops the cached build instead of leaking it.
    try std.testing.expectEqual(@as(usize, 1), renderer.tilemap_builds.count());
    world.removeComponent(entity, components.Tilemap);
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expectEqual(@as(usize, 0), renderer.tilemap_builds.count());
    try std.testing.expectEqual(@as(usize, 0), renderer.sprite_instances.items.len);
}

test "a tile index outside the sheet draws nothing, it never wraps to another tile" {
    const device = try gpuOrSkip();
    var project = try AssetDir.init();
    defer project.deinit();

    // A 2x1 sheet: only tiles 0 and 1 exist. The map's second cell names 7,
    // which `assets/tilemap.zig` accepts (it is inside `max_tile_index`) but
    // no sheet cell answers to — the old code did `7 % 2 = 1`, i.e. silently
    // drew the magenta tile there.
    const green = [4]u8{ 20, 220, 20, 255 };
    const magenta = [4]u8{ 220, 20, 220, 255 };
    const tileset = try tilesetPng(allocator, 2, 8, green, magenta);
    defer allocator.free(tileset);
    try project.write("assets/tiles.png", tileset);
    try project.write("assets/holes.tiles.txt", "0,7\n");

    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Level");
    try world.setComponent(entity, Transform, Transform.ident);
    var tile_map = components.Tilemap{ .tile_size = math.vec2(8, 8), .columns = 2, .cell_size = math.vec2(1, 1), .width = 2, .height = 1 };
    tile_map.setTileset("assets/tiles.png");
    tile_map.setMap("assets/holes.tiles.txt");
    try world.setComponent(entity, components.Tilemap, tile_map);

    const camera = orthoCamera(math.vec3(1, 0.5, 0), 1.0);
    const pixels = try renderWorld(device, project.root(), &world, camera);
    defer allocator.free(pixels);

    // Cell 0 (tile 0) is green, as always.
    const first = rgbAt(pixels, &camera, math.vec3(0.5, 0.5, 0));
    try std.testing.expect(first[1] > 150 and first[0] < 80);
    // Cell 1 is empty: the clear colour, and specifically NOT magenta.
    const second = rgbAt(pixels, &camera, math.vec3(1.5, 0.5, 0));
    try std.testing.expect(!(second[0] > 150 and second[2] > 150));
    const clear_g: f32 = @round(@as(f32, @floatCast(world_renderer.clear_color[1])) * 255.0);
    try std.testing.expectApproxEqAbs(clear_g, second[1], 3.0);
}
