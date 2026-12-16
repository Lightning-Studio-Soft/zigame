//! What a camera's `PostProcess` actually does to the picture, measured on a
//! real device — the same rig/probe pattern `material_render_tests.zig`
//! already established: render twice with one field changed, compare pixels
//! projected through the renderer's own view-projection so the numbers
//! survive a camera tweak. `PostProcess` sits on a **`CameraComponent`
//! entity**, independent of whatever `Camera` the render call actually views
//! through (`gpu/world_renderer.zig`'s `activePostParams` looks it up
//! separately) — every test below adds one just to activate the feature.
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
const PostProcess = components.PostProcess;
const allocator = std.testing.allocator;

const width: u32 = 256;
const height: u32 = 256;

fn probeCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 3, 3), math.vec3(0, 0, 0));
}

/// Straight down -Z, so world Y lines up with screen Y with no perspective
/// skew at the image centre column — used by the bloom test to pick a
/// predictable "just outside the sphere" ring pixel.
fn frontCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));
}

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

fn rgbAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) [3]f32 {
    const center = pixelOf(camera, point);
    return rgbAtPixel(pixels, center.x, center.y);
}

fn rgbAtPixel(pixels: []const u8, x: usize, y: usize) [3]f32 {
    var total = [3]f32{ 0, 0, 0 };
    var samples: f32 = 0;
    var row = y - 1;
    while (row <= y + 1) : (row += 1) {
        var column = x - 1;
        while (column <= x + 1) : (column += 1) {
            const index = (row * width + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
            samples += 1;
        }
    }
    for (&total) |*channel| channel.* /= samples;
    return total;
}

fn lumaOf(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    return lumaOf(rgbAt(pixels, camera, point));
}

/// Mean Rec.709 luma (0..255) over the whole image.
fn meanLuma(pixels: []const u8) f32 {
    var total: f64 = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const r: f64 = @floatFromInt(pixels[index]);
        const g: f64 = @floatFromInt(pixels[index + 1]);
        const b: f64 = @floatFromInt(pixels[index + 2]);
        total += 0.2126 * r + 0.7152 * g + 0.0722 * b;
    }
    return @floatCast(total / @as(f64, @floatFromInt(pixels.len / 4)));
}

fn renderWorld(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    return renderWorldWithCamera(device, world, probeCamera());
}

fn renderWorldWithCamera(device: *headless.HeadlessDevice, world: *const World, camera: world_renderer.EntityCamera) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

fn addSun(world: *World, degrees: f32, intensity: f32) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(degrees)));
    try world.setComponent(sun, components.LightComponent, .{
        .kind = .directional,
        .intensity = intensity,
        .cast_shadows = false,
    });
}

fn addPlane(world: *World, name: []const u8, material: Material) !void {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("plane");
    try world.setComponent(entity, components.MeshRenderer, mesh);
    try world.setComponent(entity, Material, material);
}

/// The camera entity `activePostParams` looks up — independent of whichever
/// `EntityCamera` the render call actually views through (see the file
/// comment). `post = null` adds only the `CameraComponent` (post-processing
/// stays off, exactly the no-component case).
fn addCamera(world: *World, post: ?PostProcess) !void {
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{ .active = true });
    if (post) |value| try world.setComponent(camera, PostProcess, value);
}

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "(a) a default PostProcess renders identically to no component at all" {
    const device = try gpuOrSkip();

    var without = World.init(allocator);
    defer without.deinit();
    try addSun(&without, -90, 2.0);
    try addPlane(&without, "Ground", .{ .base_color = math.vec4(0.6, 0.3, 0.2, 1), .roughness = 0.6 });
    try addCamera(&without, null);
    const pixels_without = try renderWorld(device, &without);
    defer allocator.free(pixels_without);

    var with = World.init(allocator);
    defer with.deinit();
    try addSun(&with, -90, 2.0);
    try addPlane(&with, "Ground", .{ .base_color = math.vec4(0.6, 0.3, 0.2, 1), .roughness = 0.6 });
    try addCamera(&with, PostProcess{});
    // Without this the test is a tautology: if `activePostParams` ever
    // returned null for a default component, both renders would take the LDR
    // path and "identical" would prove nothing.
    try std.testing.expect(world_renderer.activePostParams(&with, 0.0) != null);
    try std.testing.expect(world_renderer.activePostParams(&without, 0.0) == null);
    const pixels_with = try renderWorld(device, &with);
    defer allocator.free(pixels_with);

    try std.testing.expectEqual(pixels_without.len, pixels_with.len);
    var max_diff: u32 = 0;
    for (pixels_without, pixels_with) |a, b| {
        const diff: u32 = @abs(@as(i32, a) - @as(i32, b));
        if (diff > max_diff) max_diff = diff;
    }
    // A hair of tolerance for the RGBA16Float round-trip (HDR intermediate →
    // composite) versus the direct LDR path computing the same curve once,
    // in full f32 precision, in a single shader invocation.
    try std.testing.expect(max_diff <= 2);
}

test "(b) exposure +1 brightens and -1 darkens the mean image luma" {
    const device = try gpuOrSkip();

    var lumas: [3]f32 = undefined;
    for ([_]f32{ -1.0, 0.0, 1.0 }, 0..) |exposure, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 2.0);
        try addPlane(&world, "Ground", .{ .base_color = math.vec4(0.5, 0.5, 0.5, 1), .roughness = 0.8 });
        try addCamera(&world, .{ .exposure = exposure });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        lumas[index] = meanLuma(pixels);
    }
    try std.testing.expect(lumas[0] < lumas[1]);
    try std.testing.expect(lumas[1] < lumas[2]);
}

test "(c) vignette darkens the corners more than the centre" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    // No geometry: the vignette is a purely screen-space effect over the
    // WHOLE image, background included (the composite pass runs over every
    // pixel of the HDR intermediate, not just drawn geometry), so the clear
    // colour alone is enough to measure it.
    try addSun(&world, -90, 1.0);
    try addCamera(&world, .{ .vignette = 1.0 });
    const pixels = try renderWorld(device, &world);
    defer allocator.free(pixels);

    const corner = lumaOf(rgbAtPixel(pixels, 3, 3));
    const centre = lumaOf(rgbAtPixel(pixels, width / 2, height / 2));
    try std.testing.expect(corner < centre - 5.0);
}

test "(d) bloom spreads a bright emissive sphere's light into neighbouring pixels" {
    const device = try gpuOrSkip();

    // A world point just outside the (radius 0.5) sphere's silhouette, along
    // +Y so `frontCamera`'s straight-on view keeps the projection undistorted.
    const ring_point = math.vec3(0, 0.75, 0);

    var readings: [2]f32 = undefined;
    for ([_]f32{ 0.0, 1.0 }, 0..) |bloom, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 0.0); // no direct light or ambient contribution (black albedo)
        const sphere = try world.createNamedEntity("Sphere");
        try world.setComponent(sphere, Transform, Transform.ident);
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("sphere");
        try world.setComponent(sphere, components.MeshRenderer, mesh);
        try world.setComponent(sphere, Material, .{
            .base_color = math.vec4(0, 0, 0, 1),
            .emissive = math.vec4(1, 1, 1, 1),
            .emissive_strength = 30,
            .unlit = true,
        });
        try addCamera(&world, .{ .bloom = bloom, .bloom_threshold = 1.0 });
        const pixels = try renderWorldWithCamera(device, &world, frontCamera());
        defer allocator.free(pixels);
        const camera = frontCamera();
        readings[index] = lumaAt(pixels, &camera, ring_point);
    }
    try std.testing.expect(readings[1] > readings[0] + 5.0);
}

test "(e) saturation 0 desaturates a coloured surface to grey" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world, -90, 2.0);
    try addPlane(&world, "Ground", .{ .base_color = math.vec4(1.0, 0.2, 0.1, 1), .unlit = true });
    try addCamera(&world, .{ .saturation = 0.0 });
    const pixels = try renderWorld(device, &world);
    defer allocator.free(pixels);
    const rgb = rgbAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    try std.testing.expectApproxEqAbs(rgb[0], rgb[1], 3.0);
    try std.testing.expectApproxEqAbs(rgb[1], rgb[2], 3.0);
}

test "(f) tonemap none differs from aces on a bright, saturated emissive input" {
    const device = try gpuOrSkip();

    var readings: [2][3]f32 = undefined;
    for ([_]components.Tonemap{ .aces, .none }, 0..) |tonemap, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 0.0);
        try addPlane(&world, "Ground", .{
            .base_color = math.vec4(0, 0, 0, 1),
            .emissive = math.vec4(1.0, 0.6, 0.2, 1),
            .emissive_strength = 6,
            .unlit = true,
        });
        try addCamera(&world, .{ .tonemap = tonemap });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = rgbAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    }
    // "none" hard-clips every channel above 1.0 to the same white, losing the
    // orange cast; "aces" compresses smoothly and keeps it — so ACES's own
    // red-minus-blue gap must be well clear of "none"'s (near zero).
    const aces_gap = @abs(readings[0][0] - readings[0][2]);
    const none_gap = @abs(readings[1][0] - readings[1][2]);
    try std.testing.expect(aces_gap > none_gap + 10.0);
}

/// The largest per-pixel channel spread (max - min of R,G,B) anywhere in the
/// image: 0 means every pixel is a pure grey.
fn maxChannelSpread(pixels: []const u8) u32 {
    var worst: u32 = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const low = @min(pixels[index], @min(pixels[index + 1], pixels[index + 2]));
        const high = @max(pixels[index], @max(pixels[index + 1], pixels[index + 2]));
        const spread: u32 = high - low;
        if (spread > worst) worst = spread;
    }
    return worst;
}

test "(g) FXAA grades its neighbour taps: saturation 0 stays grey along a hard edge" {
    const device = try gpuOrSkip();

    // A saturated unlit plane against the background is a hard, high-contrast
    // silhouette edge — exactly where FXAA fires. `saturation = 0` says the
    // whole frame must be grey; FXAA blending toward neighbours that had NOT
    // been graded put the colour straight back at that edge.
    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world, -90, 2.0);
    try addPlane(&world, "Ground", .{ .base_color = math.vec4(1.0, 0.1, 0.05, 1), .unlit = true });
    try addCamera(&world, .{ .saturation = 0.0, .fxaa = true });
    const pixels = try renderWorld(device, &world);
    defer allocator.free(pixels);

    // The plane must actually be in frame, or "all grey" is just a clear.
    const centre = rgbAt(pixels, &probeCamera(), math.vec3(0, 0, 0));
    try std.testing.expect(lumaOf(centre) > 40.0);

    const spread = maxChannelSpread(pixels);
    if (spread > 4) std.debug.print("saturation 0 + fxaa: max channel spread {d}\n", .{spread});
    // 4/255 of slack for the RGBA16Float round trip and the 1/2.2 encode.
    try std.testing.expect(spread <= 4);
}

test "(h) FXAA still softens an edge (it is not a no-op after the grade fix)" {
    const device = try gpuOrSkip();

    // Same silhouette, graded normally, with and without FXAA: the edge must
    // get measurably smoother — otherwise (g) above would pass trivially for
    // an FXAA that had been accidentally disabled.
    var readings: [2]f32 = undefined;
    for ([_]bool{ false, true }, 0..) |fxaa, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 2.0);
        try addPlane(&world, "Ground", .{ .base_color = math.vec4(1.0, 1.0, 1.0, 1), .unlit = true });
        try addCamera(&world, .{ .fxaa = fxaa });
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        readings[index] = maxNeighbourStep(pixels);
    }
    try std.testing.expect(readings[1] < readings[0]);
}

/// The largest luma jump between two vertically adjacent pixels — a proxy for
/// "how hard is the hardest edge in this image".
fn maxNeighbourStep(pixels: []const u8) f32 {
    var worst: f32 = 0;
    for (1..height) |row| {
        for (0..width) |column| {
            const here = lumaOf(rgbAtPixel(pixels, @min(@max(column, 1), width - 2), @min(@max(row, 1), height - 2)));
            const above = lumaOf(rgbAtPixel(pixels, @min(@max(column, 1), width - 2), @min(@max(row - 1, 1), height - 2)));
            const step = @abs(here - above);
            if (step > worst) worst = step;
        }
    }
    return worst;
}

/// The mean RGB of the four image corners — background only, whatever else is
/// (or is not) in the scene.
fn cornerRgb(pixels: []const u8) [3]f32 {
    const corners = [4][2]usize{
        .{ 3, 3 },
        .{ width - 4, 3 },
        .{ 3, height - 4 },
        .{ width - 4, height - 4 },
    };
    var total = [3]f32{ 0, 0, 0 };
    for (corners) |corner| {
        const rgb = rgbAtPixel(pixels, corner[0], corner[1]);
        for (0..3) |channel| total[channel] += rgb[channel];
    }
    for (&total) |*channel| channel.* /= 4.0;
    return total;
}

test "(i) the background colour survives every tone mapper and a non-zero exposure" {
    const device = try gpuOrSkip();

    // The LDR path writes `clear_color` straight into the target, so its
    // corners are the reference every post-processed frame has to match. The
    // HDR clear used to be inverted for ACES at 0 EV only, so `reinhard`,
    // `none` and any exposure shifted the background away from it.
    var plain = World.init(allocator);
    defer plain.deinit();
    try addSun(&plain, -90, 1.0);
    try addCamera(&plain, null);
    const reference_pixels = try renderWorld(device, &plain);
    defer allocator.free(reference_pixels);
    const reference = cornerRgb(reference_pixels);

    // It has to be the real clear colour, not black — otherwise "matches"
    // would hold for a frame that failed to render at all.
    const expected_r = @round(@as(f32, @floatCast(world_renderer.clear_color[0])) * 255.0);
    try std.testing.expectApproxEqAbs(expected_r, reference[0], 2.0);

    const cases = [_]PostProcess{
        .{ .tonemap = .aces },
        .{ .tonemap = .reinhard },
        .{ .tonemap = .none },
        .{ .tonemap = .aces, .exposure = 1.5 },
        .{ .tonemap = .reinhard, .exposure = -1.0 },
        .{ .tonemap = .none, .exposure = 0.75 },
    };
    for (cases) |post| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSun(&world, -90, 1.0);
        try addCamera(&world, post);
        const pixels = try renderWorld(device, &world);
        defer allocator.free(pixels);
        const corners = cornerRgb(pixels);
        for (0..3) |channel| {
            const diff = @abs(corners[channel] - reference[channel]);
            if (diff > 3.0) {
                std.debug.print("tonemap {s} exposure {d}: channel {d} is {d:.1}, LDR is {d:.1}\n", .{ @tagName(post.tonemap), post.exposure, channel, corners[channel], reference[channel] });
            }
            // 3/255: the clear is a dark colour, so one 8-bit step either way
            // is all the f16 round trip and the curve inversion can cost.
            try std.testing.expect(diff <= 3.0);
        }
    }
}
