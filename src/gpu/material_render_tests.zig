//! What the `Material` component actually does to the picture, measured on a
//! real device: each test renders the same rig twice with one field changed and
//! compares luma at a probe projected through the renderer's own
//! view-projection, so the numbers survive a camera tweak.
//!
//! The rig is deliberately a flat `plane` rather than a sphere. On a sphere the
//! specular peak of a roughness-0.05 surface is a fraction of a pixel wide and a
//! probe misses it; on a plane whose normal bisects the light and the eye, N·H is
//! 1 over the *whole* surface, so the peak is what every pixel reads.
//!
//! These need a GPU; without an adapter they skip. Measured on an RTX 4080 SUPER
//! (Vulkan) at 256×256, the numbers the assertions are drawn from:
//!
//! | Test | changed | luma |
//! | --- | --- | --- |
//! | (a) specular | roughness 0.05 → 0.95 | 255.0 → 156.2 |
//! | (b) diffuse | metallic 0 → 1 | 210.0 → 170.0 |
//! | (c) emission | strength 0 → 4, no light | 0.0 → 251.1 |
//! | (d) blending | alpha 0.5 blue over red | (128, 0, 128) |
//! | (e) unlit | sun swung 90° | 202.0 → 202.0 |
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const Material = components.MaterialComponent;
const allocator = std.testing.allocator;

const width: u32 = 256;
const height: u32 = 256;

/// Eye at 45° above the +Z axis, aimed at the origin.
fn probeCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 3, 3), math.vec3(0, 0, 0));
}

/// Where `point` lands in the readback image (rows top to bottom).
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

/// Mean Rec.709 luma (0..255) of the 3×3 patch centred on `point`.
fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    const rgb = rgbAt(pixels, camera, point);
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

/// Render `world` from `probeCamera` and return the pixels (caller frees).
fn renderWorld(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = probeCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// A directional light rotated `degrees` about +X (0° shines along -Z).
fn addSun(world: *World, degrees: f32, intensity: f32) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(degrees)));
    try world.setComponent(sun, components.LightComponent, .{
        .kind = .directional,
        .intensity = intensity,
        .cast_shadows = false,
    });
}

/// A ground plane at the origin carrying `material`.
fn addPlane(world: *World, name: []const u8, material: Material) !void {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("plane");
    try world.setComponent(entity, components.MeshRenderer, mesh);
    try world.setComponent(entity, Material, material);
}

/// The device every test in this file shares (see `headless.sharedDevice`).
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "roughness: a smooth surface reflects a far brighter highlight than a rough one" {
    const device = try gpuOrSkip();

    // The sun at -135° about +X shines along (0, -0.707, +0.707), so the light
    // direction is the mirror of the eye about the plane's +Y normal: N·H is 1
    // everywhere and every pixel of the plane sits on the specular peak.
    var readings: [2]f32 = undefined;
    for ([_]f32{ 0.05, 0.95 }, 0..) |roughness, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -135, 3.0);
        try addPlane(&world, "Ground", .{ .base_color = math.vec4(0.5, 0.5, 0.5, 1), .roughness = roughness });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = lumaAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }
    // Measured 255.0 (clipped by the tone mapper) vs 156.2.
    try std.testing.expect(readings[0] > readings[1] + 40.0);
}

test "metallic: a metal loses its diffuse term and reads darker off the mirror angle" {
    const device = try gpuOrSkip();

    // Sun straight down: N·H is 0.92, so at roughness 0.9 the specular lobe is
    // weak and what changes between the two renders is the diffuse term.
    var readings: [2]f32 = undefined;
    for ([_]f32{ 0.0, 1.0 }, 0..) |metallic, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 3.0);
        try addPlane(&world, "Ground", .{
            .base_color = math.vec4(0.5, 0.5, 0.5, 1),
            .metallic = metallic,
            .roughness = 0.9,
        });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = lumaAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }
    // Measured 210.0 (dielectric) vs 170.0 (metal) — a real, repeatable 40-luma
    // drop from losing the diffuse term; the margin below is deliberately
    // narrower so cross-hardware GGX/Fresnel rounding cannot flip the sign.
    try std.testing.expect(readings[1] < readings[0] - 25.0);
}

test "emissive: strength 4 lights a black surface with no light in the scene" {
    const device = try gpuOrSkip();

    // A light of intensity 0 counts as a light, so the renderer does not add its
    // default sun: the scene really is dark and the only radiance is emission.
    var readings: [2]f32 = undefined;
    for ([_]f32{ 0.0, 4.0 }, 0..) |strength, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 0.0);
        try addPlane(&world, "Ground", .{
            .base_color = math.vec4(0, 0, 0, 1),
            .emissive = math.vec4(1, 1, 1, 1),
            .emissive_strength = strength,
        });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = lumaAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }
    // Measured 0.0 (black, darker than the clear colour) vs 251.1.
    try std.testing.expect(readings[0] < 5.0);
    try std.testing.expect(readings[1] > 200.0);
}

test "alpha: a half-transparent blue quad over red ground reads as the blend of both" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world, -90, 1.0);
    // Both unlit, so the expected pixel is arithmetic rather than a light model:
    // 0.5 * blue + 0.5 * red, in the display-referred values the target holds.
    try addPlane(&world, "Ground", .{ .base_color = math.vec4(1, 0, 0, 1), .unlit = true });

    const quad = try world.createNamedEntity("Glass");
    try world.setComponent(quad, Transform, Transform.ident.translate(math.vec3(0, 1, 0)).withScaleVec(math.vec3(2, 2, 2)));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try world.setComponent(quad, components.MeshRenderer, mesh);
    try world.setComponent(quad, Material, .{ .base_color = math.vec4(0, 0, 1, 1), .alpha = 0.5, .unlit = true });

    const pixels = try renderWorld(device, &world);
    defer allocator.free(pixels);
    const camera = probeCamera();

    // Ground away from the cube: pure red.
    const ground = rgbAt(pixels, &camera, math.vec3(-3.5, 0, 0));
    try std.testing.expect(ground[0] > 250.0);
    try std.testing.expect(ground[2] < 5.0);

    // Through the cube: half of each, and no green from anywhere.
    const blended = rgbAt(pixels, &camera, math.vec3(0, 1, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 128), blended[0], 6.0);
    try std.testing.expectApproxEqAbs(@as(f32, 128), blended[2], 6.0);
    try std.testing.expect(blended[1] < 5.0);
}

test "unlit: the same pixel whichever way the sun points" {
    const device = try gpuOrSkip();

    var readings: [2]f32 = undefined;
    for ([_]f32{ -135, -45 }, 0..) |degrees, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, degrees, 3.0);
        try addPlane(&world, "Ground", .{ .base_color = math.vec4(0.6, 0.6, 0.6, 1), .unlit = true });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = lumaAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }
    // A lit plane would swing tens of luma between these two sun angles.
    try std.testing.expectApproxEqAbs(readings[0], readings[1], 0.5);
    // ...and the value is the authored colour, gamma-encoded: 0.6 ^ (1/2.2) * 255
    // = 202.16 (measured 201.99998; the fractional 8-bit quantization is the gap).
    try std.testing.expectApproxEqAbs(@as(f32, 202), readings[0], 3.0);
}

test "base_color multiplies the MeshRenderer preset instead of replacing it" {
    const device = try gpuOrSkip();

    // "red" is the preset (0.9, 0.15, 0.12); halving the red channel through the
    // component must halve the rendered red, not paint the surface white.
    var readings: [2][3]f32 = undefined;
    for ([_]f32{ 1.0, 0.5 }, 0..) |scale, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 2.0);
        const entity = try world.createNamedEntity("Ground");
        try world.setComponent(entity, Transform, Transform.ident);
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("plane");
        mesh.setMaterial("red");
        try world.setComponent(entity, components.MeshRenderer, mesh);
        try world.setComponent(entity, Material, .{ .base_color = math.vec4(scale, scale, scale, 1), .roughness = 0.8 });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = rgbAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }
    try std.testing.expect(readings[1][0] < readings[0][0] - 20.0);
    // Still red: the green channel stays far below the red one in both.
    try std.testing.expect(readings[0][1] < readings[0][0] * 0.7);
    try std.testing.expect(readings[1][1] < readings[1][0] * 0.7);
}

test "a translucent or unlit mesh is kept out of the shadow passes" {
    const device = try gpuOrSkip();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    const opaque_material = renderer.resolveMaterial(null, null, &Material{}, .linear);
    try std.testing.expect(!opaque_material.isTranslucent());
    // A bare `Material{}` keeps the mesh's own default grey rather than
    // bleaching it white (the v1 wart, fixed in Phase 9).
    try std.testing.expectApproxEqAbs(world_renderer.default_material.albedo[0], opaque_material.params.albedo[0], 0.001);

    // An alpha-tested surface is NOT translucent however low its alpha: that is
    // what keeps it in the opaque pass and casting a real shadow.
    const leaf = renderer.resolveMaterial(null, null, &Material{ .alpha = 0.2, .alpha_mode = .cutout, .alpha_cutoff = 0.4 }, .linear);
    try std.testing.expect(!leaf.isTranslucent());
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), leaf.params.alpha_cutoff, 0.001);
    // ...and every other mode uploads a cutoff of 0, the shader's "no test".
    try std.testing.expectEqual(@as(f32, 0), glassCutoff(&renderer));

    const glass = renderer.resolveMaterial(null, null, &Material{ .alpha = 0.25 }, .linear);
    try std.testing.expect(glass.isTranslucent());

    const flat = renderer.resolveMaterial(null, null, &Material{ .unlit = true }, .linear);
    try std.testing.expect(flat.params.unlit);

    // No component at all: the base is used untouched and nothing is translucent.
    const plain = renderer.resolveMaterial(world_renderer.materialFor("gold"), null, null, .linear);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), plain.params.metallic, 0.001);
    try std.testing.expect(!plain.isTranslucent());

    // A normal scale only reaches the shader when a map is actually bound.
    const no_map = renderer.resolveMaterial(null, null, &Material{ .normal_scale = 1.5 }, .linear);
    try std.testing.expectApproxEqAbs(@as(f32, 0), no_map.params.normal_scale, 0.001);
}

test "keep_base keeps the mesh's own metal, roughness and glow under a restyled surface" {
    // docs/RENDERING.md -> "Art styles": the toon surface an art style adds
    // to a glTF model must not put out the glow it was made with, nor turn
    // a gold preset to plastic.
    const device = try gpuOrSkip();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    var glowing = world_renderer.materialFor("gold");
    glowing.emissive = math.vec4(0.2, 0.9, 1.5, 0);
    const restyled = Material{ .model = .toon, .toon_bands = 2, .base_color = math.vec4(1, 0.5, 0.5, 1), .keep_base = true };
    const kept = renderer.resolveMaterial(glowing, null, &restyled, .linear);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), kept.params.metallic, 0.001);
    try std.testing.expectApproxEqAbs(glowing.roughness, kept.params.roughness, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), kept.params.emissive[2], 0.001);
    // base_color still multiplies, as it always does.
    try std.testing.expectApproxEqAbs(glowing.albedo[1] * 0.5, kept.params.albedo[1], 0.001);

    // Without it the component's own values win, as documented.
    var plain = restyled;
    plain.keep_base = false;
    const replaced = renderer.resolveMaterial(glowing, null, &plain, .linear);
    try std.testing.expectApproxEqAbs(@as(f32, 0), replaced.params.metallic, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), replaced.params.emissive[2], 0.001);
}

test "keep_base keeps an unlit model unlit under a restyled surface" {
    const device = try gpuOrSkip();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    var flat = world_renderer.materialFor("blue");
    flat.unlit = true;
    var styled = Material{ .model = .toon, .toon_bands = 2, .keep_base = true };
    try std.testing.expect(renderer.resolveMaterial(flat, null, &styled, .linear).params.unlit);
    styled.keep_base = false;
    try std.testing.expect(!renderer.resolveMaterial(flat, null, &styled, .linear).params.unlit);
}

/// The rig of the two "defaults" tests below, with `material` naming the
/// `MeshRenderer.material` word and `overrides` optionally adding a
/// `Material` component next to it.
fn defaultsWorld(mesh_material: []const u8, overrides: ?Material) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addSun(&world, -135, 3.0);
    const entity = try world.createNamedEntity("Ground");
    try world.setComponent(entity, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("plane");
    mesh.setMaterial(mesh_material);
    try world.setComponent(entity, components.MeshRenderer, mesh);
    if (overrides) |value| try world.setComponent(entity, Material, value);
    return world;
}

/// The largest per-channel difference between two same-size readbacks.
fn maxChannelDiff(left: []const u8, right: []const u8) u32 {
    var worst: u32 = 0;
    for (left, right) |a, b| {
        const diff: u32 = @abs(@as(i32, a) - @as(i32, b));
        if (diff > worst) worst = diff;
    }
    return worst;
}

test "defaults: Material{} over a fully-specified base is a no-op, pixel for pixel" {
    const device = try gpuOrSkip();

    // `#cc7733` gives the base every PBR field the component also carries:
    // albedo from the hex, roughness 0.5, metallic 0, alpha 1, no emission,
    // no normal map. `Material{}`'s defaults are exactly those values (its
    // `base_color` is white and MULTIPLIES), so adding the component must not
    // move a single channel — the invariant docs/RENDERING.md → "Materials"
    // states as "a scene with no Material renders exactly as before".
    var without = try defaultsWorld("#cc7733", null);
    defer without.deinit();
    const pixels_without = try renderWorld(device, &without);
    defer allocator.free(pixels_without);

    var with = try defaultsWorld("#cc7733", .{});
    defer with.deinit();
    const pixels_with = try renderWorld(device, &with);
    defer allocator.free(pixels_with);

    // The plane has to be lit and on screen, or "identical" is trivially true
    // for two identical clears.
    const lit = lumaAt(pixels_without, &probeCamera(), math.vec3(0, 0, 0));
    try std.testing.expect(lit > 30.0);

    const worst = maxChannelDiff(pixels_without, pixels_with);
    if (worst > 2) std.debug.print("Material{{}} over #cc7733: max channel diff {d}\n", .{worst});
    try std.testing.expect(worst <= 2);
}

test "defaults: Material{} over NO base is a no-op too — it keeps the mesh's colour" {
    const device = try gpuOrSkip();

    // The other half of the same rule, and the one that used to be a wart: a
    // `Material` component with nothing else naming a colour used to start from
    // WHITE, so adding one to tweak the roughness bleached the mesh. It now
    // starts from `default_material` — exactly what the mesh would have drawn
    // without the component — so `Material{}` changes nothing at all.
    var without = try defaultsWorld("", null);
    defer without.deinit();
    const pixels_without = try renderWorld(device, &without);
    defer allocator.free(pixels_without);

    var with = try defaultsWorld("", .{});
    defer with.deinit();
    const pixels_with = try renderWorld(device, &with);
    defer allocator.free(pixels_with);

    const plain = lumaAt(pixels_without, &probeCamera(), math.vec3(0, 0, 0));
    try std.testing.expect(plain > 30.0);
    const worst = maxChannelDiff(pixels_without, pixels_with);
    if (worst > 2) std.debug.print("Material{{}} over no base: max channel diff {d}\n", .{worst});
    try std.testing.expect(worst <= 2);

    // And an AUTHORED base colour is still the colour exactly as written, not a
    // dimmed version of the default grey: red is #ff0000.
    var red = try defaultsWorld("", .{ .base_color = math.vec4(1, 0, 0, 1), .unlit = true });
    defer red.deinit();
    const pixels_red = try renderWorld(device, &red);
    defer allocator.free(pixels_red);
    const channels = rgbAt(pixels_red, &probeCamera(), math.vec3(0, 0, 0));
    try std.testing.expect(channels[0] > 250.0);
    try std.testing.expect(channels[1] < 5.0);
}

/// The cutoff a blended material uploads, which must be 0 — the shader reads a
/// non-zero cutoff as "alpha test on".
fn glassCutoff(renderer: *world_renderer.WorldRenderer) f32 {
    return renderer.resolveMaterial(null, null, &Material{ .alpha = 0.25 }, .linear).params.alpha_cutoff;
}

// ─── Alpha test and the UV transform (Phase 9) ───────────────────────────────

/// `renderWorld`, with the renderer pointed at a project root so
/// `assets/...` references load.
fn renderWorldIn(device: *headless.HeadlessDevice, world: *const World, asset_root: []const u8) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(asset_root);
    const camera = probeCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// A temp directory holding `assets/checker.png` (a 256 x 256 black/white
/// checkerboard of four cells) plus its absolute root. Big on purpose: a small
/// texture stretched over a 10 m plane is minified past its own mip chain and
/// reads as a flat grey, which would make a tiling test measure nothing.
const CheckerDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !CheckerDir {
        var dir: CheckerDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const checker = try @import("../assets/fixtures.zig").checkerPng(allocator, 2, 128, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
        defer allocator.free(checker);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/checker.png", .data = checker });
        return dir;
    }

    fn root(self: *const CheckerDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *CheckerDir) void {
        self.tmp.cleanup();
    }
};

test "alpha_mode cutout discards below the threshold and blend never does" {
    const device = try gpuOrSkip();

    // No texture is bound, so the base-colour map is the pipeline's 1x1 white
    // (alpha 1) and the final alpha is the component's own 0.2.
    var readings: [3]f32 = undefined;
    const cases = [_]Material{
        // Blended: 0.2 opacity over the clear colour, but still DRAWN.
        .{ .alpha = 0.2, .unlit = true },
        // Cut out below the threshold: the surface is gone entirely.
        .{ .alpha = 0.2, .alpha_mode = .cutout, .alpha_cutoff = 0.5, .unlit = true },
        // Cut out above it: fully drawn, and not dimmed — an alpha test is
        // binary, so 0.2 opacity is either all of the pixel or none of it.
        .{ .alpha = 0.2, .alpha_mode = .cutout, .alpha_cutoff = 0.1, .unlit = true },
    };
    for (cases, 0..) |material, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 1.0);
        try addPlane(&world, "Ground", material);
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = lumaAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }

    const cleared = 0.2126 * world_renderer.clear_color[0] + 0.7152 * world_renderer.clear_color[1] + 0.0722 * world_renderer.clear_color[2];
    const clear_luma: f32 = @floatCast(cleared * 255.0);
    // Discarded: what is left is the clear colour, exactly.
    try std.testing.expectApproxEqAbs(clear_luma, readings[1], 4.0);
    // Kept: the mesh's own default grey (0.8), unlit and gamma-encoded — 232 —
    // far above both the clear colour and the blended version of itself.
    std.debug.print("cutout: blend {d}, discarded {d}, kept {d}\n", .{ readings[0], readings[1], readings[2] });
    try std.testing.expect(readings[2] > 225.0);
    try std.testing.expect(readings[0] > readings[1] + 10.0);
    try std.testing.expect(readings[0] < readings[2] - 40.0);
}

test "the UV transform tiles and slides the texture over the same geometry" {
    const device = try gpuOrSkip();
    var assets = try CheckerDir.init();
    defer assets.deinit();

    // Tiling: four times the scale means strictly more black/white transitions
    // across the same scanline of the same quad.
    var edges: [2]usize = undefined;
    for ([_]f32{ 1, 4 }, 0..) |scale, index| {
        const pixels = try renderCheckerPlane(device, assets.root(), .{
            .uv_scale = math.vec4(scale, scale, 0, 0),
            .unlit = true,
        });
        defer allocator.free(pixels);
        edges[index] = countEdgesOnRow(pixels, pixelOf(&probeCamera(), math.vec3(0, 0, 0)).y);
    }
    std.debug.print("uv_scale 1 -> {d} edges, uv_scale 4 -> {d} edges\n", .{ edges[0], edges[1] });
    try std.testing.expect(edges[1] > edges[0]);

    // Sliding: half the texture along a two-cell checker swaps black for white
    // at a probe that sits inside a cell (the plane's middle is where all four
    // meet, and a probe there would measure the blend rather than a cell).
    var samples: [2]f32 = undefined;
    for ([_]f32{ 0, 0.5 }, 0..) |offset, index| {
        const pixels = try renderCheckerPlane(device, assets.root(), .{
            .uv_offset = math.vec4(offset, 0, 0, 0),
            .unlit = true,
        });
        defer allocator.free(pixels);
        samples[index] = lumaAt(pixels, &probeCamera(), math.vec3(2, 0, 2));
    }
    std.debug.print("uv_offset 0 -> {d}, 0.5 -> {d}\n", .{ samples[0], samples[1] });
    try std.testing.expect(@abs(samples[0] - samples[1]) > 60.0);
}

/// A `plane` textured with `assets/checker.png` and carrying `material`,
/// rendered from the probe camera. Caller frees.
fn renderCheckerPlane(device: *headless.HeadlessDevice, asset_root: []const u8, material: Material) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world, -90, 2.0);
    const entity = try world.createNamedEntity("Ground");
    try world.setComponent(entity, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("plane");
    mesh.setMaterial("assets/checker.png");
    try world.setComponent(entity, components.MeshRenderer, mesh);
    try world.setComponent(entity, Material, material);
    return renderWorldIn(device, &world, asset_root);
}

/// How many times the luma crosses the mid-point along one row of the image —
/// a texture-repetition counter that does not care where the edges land.
fn countEdgesOnRow(pixels: []const u8, row: usize) usize {
    var edges: usize = 0;
    var previous: ?bool = null;
    var column: usize = 0;
    while (column < width) : (column += 1) {
        const index = (row * width + column) * 4;
        const luma = 0.2126 * @as(f32, @floatFromInt(pixels[index])) +
            0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) +
            0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
        const bright = luma > 128.0;
        if (previous) |was| {
            if (was != bright) edges += 1;
        }
        previous = bright;
    }
    return edges;
}
