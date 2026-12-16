//! **2D lighting on a real device** (docs/RENDERING.md → "2D lighting"): a
//! `Light2D` lights sprites in a pool that fades to its radius, an ambient
//! one everywhere, a `SpriteLighting` normal map catches the light by its
//! relief and `lit = false` keeps a sprite out — each measured in pixels.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 64;

/// Orthographic, looking down -Z at the origin: 8 m across, 4 m tall.
const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 0, 5, 0 },
    .forward = .{ 0, 0, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 0,
    .near = 0.1,
    .far = 100,
    .mode = .orthographic,
    .ortho_size = 2,
};

/// A temp project with an `assets/` folder for the normal map.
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

/// A white 8 x 2 m sprite across the whole frame.
fn wideSprite(world: *World) !Entity {
    const entity = try world.createNamedEntity("Wall");
    try world.setComponent(entity, Transform, Transform.ident);
    try world.setComponent(entity, components.Sprite, .{ .size = .{ 8, 2, 0, 0 } });
    return entity;
}

fn addLight(world: *World, position: math.Vec, light: components.Light2D) !Entity {
    const entity = try world.createNamedEntity("Light");
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    try world.setComponent(entity, components.Light2D, light);
    return entity;
}

fn render(world: *const World, asset_root: ?[]const u8) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    if (asset_root) |path| renderer.setAssetRoot(path);
    var view = camera;
    return headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
}

/// Mean luma of an 8-pixel-wide column band centred at `x`, over the middle rows.
fn bandLuma(pixels: []const u8, x: u32) f64 {
    return support.meanLuma(pixels, width, x - 4, x + 4, height / 2 - 8, height / 2 + 8);
}

test "a point light lights the sprite near it and fades to nothing at its radius" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try wideSprite(&world);
    // At the left edge (x = -4 m), reaching 3 m: the right half of the frame is past it.
    _ = try addLight(&world, math.vec3(-4, 0, 0), .{ .radius = 3, .falloff = 1 });
    const pixels = try render(&world, null);
    defer allocator.free(pixels);
    const near = bandLuma(pixels, 8);
    const middle = bandLuma(pixels, 40);
    const far = bandLuma(pixels, 110);
    errdefer std.debug.print("\n[light2d] near {d:.1} middle {d:.1} far {d:.1}\n", .{ near, middle, far });
    if (support.printMode()) std.debug.print("\n[light2d] near {d:.1} middle {d:.1} far {d:.1}\n", .{ near, middle, far });
    try std.testing.expect(near > 200);
    try std.testing.expect(middle > 60 and middle < near - 40);
    // Past the radius, with no ambient light: black.
    try std.testing.expect(far < 2);
}

test "an ambient light lights every sprite by its colour" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try wideSprite(&world);
    _ = try addLight(&world, math.vec3(0, 0, 0), .{ .kind = .ambient, .intensity = 0.25 });
    const pixels = try render(&world, null);
    defer allocator.free(pixels);
    // 0.25 in linear light is 0.25^(1/2.2) = 0.533 of white once encoded.
    try std.testing.expectApproxEqAbs(@as(f64, 136), bandLuma(pixels, 64), 2.0);
}

test "a sprite whose SpriteLighting is not lit ignores the lights" {
    var world = World.init(allocator);
    defer world.deinit();
    const sprite = try wideSprite(&world);
    const unlit = try render(&world, null);
    defer allocator.free(unlit);
    _ = try addLight(&world, math.vec3(0, 0, 0), .{ .kind = .ambient, .intensity = 0.25 });
    try world.setComponent(sprite, components.SpriteLighting, .{ .lit = false });
    const opted_out = try render(&world, null);
    defer allocator.free(opted_out);
    try reference_picture.expectSame(unlit, opted_out);
}

test "a normal map catches a raking light on the side that faces it" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    // Left half faces left (-X), right half faces right (+X), both tipped
    // toward the viewer: r = 0.5 +- 0.35, b up.
    var texels: [8 * 2 * 4]u8 = undefined;
    for (0..2) |row| {
        for (0..8) |col| {
            const facing: [4]u8 = if (col < 4) .{ 38, 128, 218, 255 } else .{ 217, 128, 218, 255 };
            @memcpy(texels[(row * 8 + col) * 4 ..][0..4], &facing);
        }
    }
    const encoded = try png.encodeRgba(allocator, 8, 2, &texels);
    defer allocator.free(encoded);
    try assets.write("assets/relief_n.png", encoded);

    var world = World.init(allocator);
    defer world.deinit();
    const sprite = try wideSprite(&world);
    // Far to the right, low: rakes across from the right.
    _ = try addLight(&world, math.vec3(6, 0, 0), .{ .radius = 30, .falloff = 1, .height = 1, .intensity = 1.5 });
    const flat = try render(&world, assets.root());
    defer allocator.free(flat);
    var lighting = components.SpriteLighting{};
    lighting.setNormalMap("assets/relief_n.png");
    try world.setComponent(sprite, components.SpriteLighting, lighting);
    const relief = try render(&world, assets.root());
    defer allocator.free(relief);

    // Just either side of the middle, where a flat sprite is lit the same.
    const flat_left = bandLuma(flat, 56);
    const flat_right = bandLuma(flat, 72);
    const left = bandLuma(relief, 56);
    const right = bandLuma(relief, 72);
    errdefer std.debug.print("\n[light2d] flat {d:.1} / {d:.1}; relief {d:.1} / {d:.1}\n", .{ flat_left, flat_right, left, right });
    if (support.printMode()) std.debug.print("\n[light2d] flat {d:.1} / {d:.1}; relief {d:.1} / {d:.1}\n", .{ flat_left, flat_right, left, right });
    try std.testing.expect(@abs(flat_right - flat_left) < 12);
    // The half facing the light is the brighter one, by a lot.
    try std.testing.expect(right > left + 60);
}
