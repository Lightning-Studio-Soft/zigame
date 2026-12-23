//! Temporal anti-aliasing on a device (docs/RENDERING.md → "Screen-space
//! effects" → "TAA"): a white panel with a slightly slanted edge creeping
//! right by a tenth of a pixel a frame, forty frames through one renderer,
//! with and without `PostProcess.taa`, and rebuilt over time ("Render scale").
//! Without anti-aliasing every pixel the
//! edge crosses jumps from dark to light in one frame — a crawling staircase;
//! with TAA the jittered frames accumulate into partial coverage that moves
//! smoothly. Measured as flicker energy: the sum over frames and over the
//! pixels along the edge of the squared change since the previous frame.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;

const width: u32 = 160;
const height: u32 = 120;
/// Metres per pixel under the orthographic camera below (4 m across 120 px).
const metres_per_pixel: f32 = 4.0 / @as(f32, @floatFromInt(height));

fn camera() world_renderer.EntityCamera {
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    view.mode = .orthographic;
    view.ortho_size = 2;
    return view;
}

/// A 2 m white panel turned 4° about the view axis, its right edge near the
/// middle of the image.
fn panelWorld(taa: bool) !struct { world: World, panel: Entity } {
    var world = World.init(allocator);
    errdefer world.deinit();
    const panel = try world.createNamedEntity("Panel");
    try world.setComponent(panel, Transform, Transform.ident.withScaleVec(math.vec3(2, 3, 0.1)).withRotation(math.vec3(0, 0, 1), math.toRadians(4)));
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("white");
    try world.setComponent(panel, components.MeshRenderer, mesh);
    try world.setComponent(panel, components.MaterialComponent, .{ .unlit = true });
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .taa = taa });
    return .{ .world = world, .panel = panel };
}

const Measure = struct {
    /// Sum of squared frame-to-frame luma changes (0..1 scale) over the band
    /// the edge crosses, frames 16..39.
    flicker: f64,
    /// Mean luma of that band in the last frame (0..1).
    mean: f64,
};

fn measure(taa: bool, settings: rendering_settings.Settings) !Measure {
    const device = try headless.sharedDevice();
    var scene = try panelWorld(taa);
    defer scene.world.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.film = true;
    const view = camera();
    var previous: ?[]u8 = null;
    defer if (previous) |pixels| allocator.free(pixels);
    var flicker: f64 = 0;
    var mean: f64 = 0;
    // The band: the columns the edge sweeps (it starts ~1 m right of centre
    // and moves 4 px), rows away from the panel's corners.
    const band_left = width / 2 + 24;
    const band_right = width / 2 + 40;
    for (0..40) |frame| {
        const x = @as(f32, @floatFromInt(frame)) * 0.1 * metres_per_pixel;
        scene.world.getComponentMut(scene.panel, Transform).?.position = math.vec3(x, 0, 0);
        const pixels = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &scene.world, view.camera(), width, height, @as(f32, @floatFromInt(frame)) / 60.0, null, settings);
        if (previous) |before| {
            if (frame >= 16) {
                for (20..height - 20) |row| {
                    for (band_left..band_right) |column| {
                        const index = (row * width + column) * 4;
                        const change = (@as(f64, @floatFromInt(pixels[index + 1])) - @as(f64, @floatFromInt(before[index + 1]))) / 255.0;
                        flicker += change * change;
                    }
                }
            }
            allocator.free(before);
        }
        previous = pixels;
    }
    const last = previous.?;
    var total: f64 = 0;
    var count: f64 = 0;
    for (20..height - 20) |row| {
        for (band_left..band_right) |column| {
            total += @as(f64, @floatFromInt(last[(row * width + column) * 4 + 1])) / 255.0;
            count += 1;
        }
    }
    mean = total / count;
    return .{ .flicker = flicker, .mean = mean };
}

test "TAA turns a crawling edge's per-pixel jumps into a smooth creep" {
    const without = try measure(false, .{});
    const with = try measure(true, .{});
    std.debug.print("taa: edge flicker energy {d:.2} -> {d:.2}; band mean {d:.3} -> {d:.3}\n", .{ without.flicker, with.flicker, without.mean, with.mean });
    // Something really crawled without it.
    try std.testing.expect(without.flicker > 5);
    try std.testing.expect(with.flicker < without.flicker * 0.4);
    // And the picture is the same picture: the band holds as much panel.
    try std.testing.expectApproxEqAbs(without.mean, with.mean, 0.03);
}

test "a picture rebuilt over time lets a crawling edge creep, drawn at half the side too" {
    const without = try measure(false, .{});
    for ([_]f32{ 1, 0.5 }, [_]f64{ 0.25, 0.35 }) |scale, most| {
        const rebuilt = try measure(false, .{ .resolution = .{ .scale = scale } });
        std.debug.print("rebuilt at {d}: edge flicker energy {d:.2} -> {d:.2}; band mean {d:.3} -> {d:.3}\n", .{ scale, without.flicker, rebuilt.flicker, without.mean, rebuilt.mean });
        try std.testing.expect(rebuilt.flicker < without.flicker * most);
        try std.testing.expectApproxEqAbs(without.mean, rebuilt.mean, 0.03);
    }
}
