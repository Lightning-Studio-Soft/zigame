//! The render scale on all that a surface, or a decal, has beyond the plain maps
//! (docs/RENDERING.md → "Render scale"): each picture is read at the mip level
//! the screen's pixels ask for, however large the scene is drawn. One that is
//! not is only soft, and nothing says so: here each is held against itself with
//! every pixel drawn. The pictures are noise, which varies half as much with
//! every level.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const surface_render = @import("surface_render_tests.zig");
const material_tests = @import("gltf_material_render_tests.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const EntityCamera = world_renderer.EntityCamera;
const Material = components.MaterialComponent;
const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const Texel = surface_render.Texel;
const size = surface_render.size;

/// The floor from right over it, `span` metres from edge to edge.
fn above(span: f32) EntityCamera {
    return .{ .pos = .{ 0, 400, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 0.55, .near = 100, .far = 500, .mode = .orthographic, .ortho_size = span / 2 };
}

/// Numbers of 0 to 1, no two beside each other alike.
fn scattered(u: f32, v: f32, seed: u32) f32 {
    const column: u32 = @intFromFloat(u * 256);
    const row: u32 = @intFromFloat(v * 256);
    var mixed = column *% 0x9e3779b1 +% row *% 0x85ebca77 +% seed *% 0xc2b2ae3d;
    mixed = (mixed ^ (mixed >> 15)) *% 0x2c1b3c6d;
    mixed = (mixed ^ (mixed >> 12)) *% 0x297a2d39;
    return @as(f32, @floatFromInt((mixed ^ (mixed >> 15)) >> 8)) / (1 << 24);
}

fn noise(u: f32, v: f32) Texel {
    return @splat(scattered(u, v, 1));
}

/// Noise as a normal map: it leans by half at the most.
fn grains(u: f32, v: f32) Texel {
    const lean = [2]f32{ scattered(u, v, 2) - 0.5, scattered(u, v, 3) - 0.5 };
    const long = @sqrt(lean[0] * lean[0] + lean[1] * lean[1] + 1);
    return .{ (lean[0] / long + 1) / 2, (lean[1] / long + 1) / 2, (1 / long + 1) / 2 };
}

fn white(_: f32, _: f32) Texel {
    return @splat(1);
}

/// How much the middle of a picture `side` pixels wide varies, as a standard
/// deviation.
fn varies(pixels: []const u8, side: usize) f32 {
    var sum: f64 = 0;
    var squares: f64 = 0;
    const first = side * 2 / 5;
    for (first..side - first) |y| for (first..side - first) |x| {
        const green: f64 = @floatFromInt(pixels[(y * side + x) * 4 + 1]);
        sum += green;
        squares += green * green;
    };
    const count: f64 = @floatFromInt((side - 2 * first) * (side - 2 * first));
    return @floatCast(@sqrt(@max(squares / count - (sum / count) * (sum / count), 0)));
}

/// What half the side may lose. Enlarging the picture takes a third of the noise,
/// and four tenths of what heights lean, whose neighbours lean against each other.
/// A level too coarse by one has half of the rest: a third of it all, or less.
const least = 0.5;

const Case = struct {
    what: []const u8,
    look: Material = .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 1 },
    worn: components.SurfaceWear = .{},
    /// A lit one has the look, and the floor is bare.
    decal: ?components.Decal = null,
    span: f32 = 2.2,
};

fn painted(texture: []const u8, tiles: f32) Material {
    // Off the grid of the pixels, so that they meet the texels everywhere.
    var out = Material{ .unlit = true, .uv_scale = .{ tiles, tiles * 1.03, 0, 0 }, .uv_offset = .{ 0.137, 0.271, 0, 0 } };
    out.setBaseColorTexture(texture);
    return out;
}

test "render_scale: every picture of a surface and of a decal is read as sharply at half the side" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("noise", noise);
    try slab.paint("grains", grains);
    try slab.paint("white", white);
    try slab.sunAt(40);

    // Two texels to a pixel of the screen, or as good as.
    var cases: std.ArrayList(Case) = .empty;
    defer cases.deinit(allocator);
    try cases.append(allocator, .{ .what = "plain", .look = painted("assets/noise.png", 4) });
    var look = painted("assets/noise.png", 4);
    look.setHeightTexture("assets/white.png");
    look.depth = 0.05;
    try cases.append(allocator, .{ .what = "over a height map", .look = look });
    look = painted("assets/noise.png", 2);
    look.mapping = .world;
    try cases.append(allocator, .{ .what = "laid out in metres", .look = look });
    look = painted("assets/noise.png", 16);
    look.far_scale = 4;
    try cases.append(allocator, .{ .what = "laid larger far off", .look = look });
    look = painted("assets/noise.png", 4);
    look.tiling = .scattered;
    try cases.append(allocator, .{ .what = "in patches", .look = look });
    look = .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 1, .detail_scale = 4.1 };
    look.setDetailNormalTexture("assets/grains.png");
    try cases.append(allocator, .{ .what = "its detail", .look = look });
    // Heights lean the light by themselves, without a shadow on it.
    look = .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 1, .depth = 0.006, .depth_shadow = 0, .uv_scale = .{ 4.1, 4.1, 0, 0 } };
    look.setHeightTexture("assets/noise.png");
    try cases.append(allocator, .{ .what = "its heights", .look = look });
    // Over the floor once, and patches of dust far wider than it.
    var worn = components.SurfaceWear{ .dust = 0.7, .dust_color = .{ 1, 1, 1, 1 }, .patch_size = 1000 };
    worn.setMaskTexture("assets/noise.png");
    const dark = Material{ .base_color = .{ 0.02, 0.02, 0.02, 1 }, .roughness = 1 };
    try cases.append(allocator, .{ .what = "the mask of its wear", .look = dark, .worn = worn, .span = 5 });
    try cases.append(allocator, .{ .what = "the patches of its wear", .look = dark, .worn = .{ .snow = 0.5, .patch_size = 0.01 } });
    var picture = components.Decal{ .size = .{ 2.4, 0.5, 2.4, 0 } };
    picture.setTexture("assets/noise.png");
    try cases.append(allocator, .{ .what = "a decal", .decal = picture, .span = 9 });
    try cases.append(allocator, .{ .what = "a lit decal", .look = painted("assets/noise.png", 4.6), .decal = .{ .size = .{ 2.4, 0.5, 2.4, 0 }, .lit = true } });

    const sticker = try slab.world.createNamedEntity("Sticker");
    try slab.world.setComponent(sticker, Transform, Transform.ident.withRotation(math.vec3(0, 1, 0), 0.2));
    var soft: usize = 0;
    var faint: usize = 0;
    for (cases.items) |case| {
        const lit = if (case.decal) |decal| decal.lit else false;
        try slab.world.setComponent(slab.floor, components.SurfaceWear, case.worn);
        if (case.decal) |decal| try slab.world.setComponent(sticker, components.Decal, decal);
        defer if (case.decal != null) slab.world.removeComponent(sticker, components.Decal);
        // An unlit surface makes what lies on it unlit.
        var on_floor = if (lit) Material{ .unlit = true, .base_color = .{ 0, 0, 0, 1 } } else case.look;
        if (case.decal != null and !lit) on_floor.base_color = .{ 0, 0, 0, 1 };
        if (lit) try slab.world.setComponent(sticker, Material, case.look);
        var found: [2]f32 = undefined;
        for (&found, [_]f32{ 1, 0.5 }) |*value, scale| {
            slab.settings = .{ .resolution = .{ .scale = scale } };
            const shot = try slab.shoot(on_floor, above(case.span));
            defer shot.deinit();
            value.* = varies(shot.pixels, size);
        }
        std.debug.print("render scale 0.5, {s}: varies by {d:.1}, with every pixel by {d:.1}\n", .{ case.what, found[1], found[0] });
        if (found[0] < 2) faint += 1;
        if (found[1] < found[0] * least) soft += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), faint);
    try std.testing.expectEqual(@as(usize, 0), soft);
}

/// The first half of the picture is high, the second low.
fn step(_: f32, v: f32) Texel {
    return @splat(if (v < 0.5) 1 else 0);
}

test "render_scale: a surface is as deep at half the side" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("step", step);
    // Two pixels of the screen deep, and one of the scene: that much would be
    // drawn a third as deep. The light comes over the high half, low.
    var look = Material{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 1, .depth = 0.009 };
    look.setHeightTexture("assets/step.png");
    try slab.sunAt(10);
    var long: [2]f32 = undefined;
    for (&long, [_]f32{ 1, 0.5 }) |*rows, scale| {
        slab.settings = .{ .resolution = .{ .scale = scale } };
        const shot = try slab.shoot(look, above(2.2));
        defer shot.deinit();
        // Up from the edge in the middle, as far as it is in the shadow.
        const lit = shot.luma(size / 2, size / 4);
        rows.* = 0;
        for (0..40) |up| rows.* += 1 - @min(shot.luma(size / 2, size / 2 - 1 - up) / lit, 1);
    }
    std.debug.print("render scale 0.5: a step of 9 mm shades {d:.1} rows, with every pixel {d:.1}\n", .{ long[1], long[0] });
    try expect(long[0] > 1.5 and long[1] > long[0] * 0.75);
}

test "render_scale: a map on a mesh's second layout is read as sharply at half the side" {
    var stage: material_tests.Stage = undefined;
    try stage.init();
    defer stage.deinit();
    const side = 160;
    const rgba = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(rgba);
    for (0..side * side) |index| {
        const value: u8 = @intFromFloat(scattered(@as(f32, @floatFromInt(index % side)) / 256, @as(f32, @floatFromInt(index / side)) / 256, 4) * 255);
        rgba[index * 4 ..][0..4].* = .{ value, value, value, 255 };
    }
    // What glows lies by the second layout, a little askew.
    const spec = material_fixture.Spec{
        .uv1 = .{ .{ 0.02, 0.96 }, .{ 0.94, 0.99 }, .{ 0.98, 0.04 }, .{ 0.05, 0.01 } },
        .pictures = &.{.{ .width = side, .height = side, .rgba = rgba }},
        .materials = "{\"pbrMetallicRoughness\":{\"baseColorFactor\":[0,0,0,1],\"metallicFactor\":0},\"emissiveFactor\":[1,1,1],\"emissiveTexture\":{\"index\":0,\"texCoord\":1}}",
    };
    var found: [2]f32 = undefined;
    for (&found, [_]f32{ 1, 0.5 }) |*value, scale| {
        stage.settings = .{ .resolution = .{ .scale = scale } };
        const shot = try stage.draw(spec, .{ .keep_base = true, .far_scale = 4 });
        defer shot.deinit();
        try expect(stage.renderer.pipeline.surfaced.made != null);
        value.* = varies(shot.pixels, material_tests.size);
    }
    std.debug.print("render scale 0.5: a map on the second layout varies by {d:.1}, with every pixel by {d:.1}\n", .{ found[1], found[0] });
    try expect(found[0] > 5 and found[1] > found[0] * least);
}

test "render_scale: no shader of the scene picks a mip level by the pixels it is drawn with" {
    const sources = [_]struct { []const u8, []const u8 }{
        .{ "pbr.wgsl", @embedFile("../shaders/pbr.wgsl") },
        .{ "pbr_layers.wgsl", @embedFile("../shaders/pbr_layers.wgsl") },
        .{ "pbr_surface.wgsl", @embedFile("../shaders/pbr_surface.wgsl") },
        .{ "surface_layout.wgsl", @embedFile("../shaders/surface_layout.wgsl") },
        .{ "surface_wear.wgsl", @embedFile("../shaders/surface_wear.wgsl") },
        .{ "height_ground.wgsl", @embedFile("../shaders/height_ground.wgsl") },
        .{ "decal_box.wgsl", @embedFile("../shaders/decal_box.wgsl") },
        .{ "decals.wgsl", @embedFile("../shaders/decals.wgsl") },
        .{ "decals_lit.wgsl", @embedFile("../shaders/decals_lit.wgsl") },
        .{ "decal_surface.wgsl", @embedFile("../shaders/decal_surface.wgsl") },
        .{ "decal_surface_deep.wgsl", @embedFile("../shaders/decal_surface_deep.wgsl") },
        .{ "reflection_surface.wgsl", @embedFile("../shaders/reflection_surface.wgsl") },
        .{ "reflection_deep.wgsl", @embedFile("../shaders/reflection_deep.wgsl") },
        .{ "sprites.wgsl", @embedFile("../shaders/sprites.wgsl") },
        .{ "particles.wgsl", @embedFile("../shaders/particles.wgsl") },
    };
    var unsharp: usize = 0;
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source[1], '\n');
        var number: usize = 0;
        while (lines.next()) |line| {
            number += 1;
            // `textureSampleBias(…, scene.mip_bias)` is what they take.
            if (std.mem.indexOf(u8, line, "textureSample(") == null) continue;
            unsharp += 1;
            std.debug.print("{s}:{d}: {s}\n", .{ source[0], number, std.mem.trim(u8, line, " ") });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), unsharp);
}
