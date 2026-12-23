//! Motion blur on a device (docs/RENDERING.md → "Screen-space effects" →
//! "Motion blur"): two frames through one renderer — a white cube moved 0.6 m
//! to the right between them, or the camera moved while the cube stands still —
//! and the second frame's edges measured. Blur along the motion widens the
//! cube's left and right edges; its top and bottom edges, parallel to the
//! motion, stay as sharp as without it.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const scenes = @import("motion_scenes.zig");
const Settings = @import("../project/rendering_settings.zig").Settings;

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 240;

fn frontCamera(x: f32) world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(x, 0, 4), math.vec3(x, 0, 0));
}

fn cubeWorld(post: components.PostProcess) !struct { world: World, cube: Entity } {
    var world = World.init(allocator);
    errdefer world.deinit();
    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, Transform.ident.withScale(0.8));
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("white");
    try world.setComponent(cube, components.MeshRenderer, mesh);
    try world.setComponent(cube, components.MaterialComponent, .{ .unlit = true });
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, post);
    return .{ .world = world, .cube = cube };
}

fn luma(pixels: []const u8, x: usize, y: usize) f32 {
    const index = (y * width + x) * 4;
    return 0.2126 * @as(f32, @floatFromInt(pixels[index])) + 0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) + 0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
}

/// Pixels between 10 % and 90 % of the way from background to cube along a
/// line of `count` pixels from (`x`, `y`) stepping (`dx`, `dy`).
fn transition(pixels: []const u8, x: usize, y: usize, dx: i32, dy: i32, count: usize) usize {
    var low: f32 = 255;
    var high: f32 = 0;
    for (0..count) |step| {
        const px: usize = @intCast(@as(i32, @intCast(x)) + dx * @as(i32, @intCast(step)));
        const py: usize = @intCast(@as(i32, @intCast(y)) + dy * @as(i32, @intCast(step)));
        const value = luma(pixels, px, py);
        low = @min(low, value);
        high = @max(high, value);
    }
    var inside: usize = 0;
    for (0..count) |step| {
        const px: usize = @intCast(@as(i32, @intCast(x)) + dx * @as(i32, @intCast(step)));
        const py: usize = @intCast(@as(i32, @intCast(y)) + dy * @as(i32, @intCast(step)));
        const fraction = (luma(pixels, px, py) - low) / @max(high - low, 1);
        if (fraction > 0.1 and fraction < 0.9) inside += 1;
    }
    return inside;
}

const Edges = struct { horizontal: usize, vertical: usize };

/// The second frame's edge widths: across the whole row through the image's
/// centre (both of the cube's vertical edges), and down the centre column
/// (its top and bottom edges).
fn edges(pixels: []const u8) Edges {
    return .{
        .horizontal = transition(pixels, 0, height / 2, 1, 0, width),
        .vertical = transition(pixels, width / 2, 0, 0, 1, height),
    };
}

/// A project without a `rendering.resolution` block has the motion vectors of
/// 1.0, one with it those of everything that moves (docs/RENDERING.md → "Motion
/// vectors"): what these tests ask of a moving cube and camera both do.
const every_way = [_]Settings{ .{}, .{ .resolution = .{ .upscaler = .spatial } } };

/// Render the world twice through one renderer, moving the cube in between
/// or the camera, and return the second frame.
fn twoFrames(world: *World, cube: Entity, first: world_renderer.EntityCamera, second: world_renderer.EntityCamera, move_cube: bool, settings: Settings) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.film = true;
    if (move_cube) world.getComponentMut(cube, Transform).?.position = math.vec3(-0.3, 0, 0);
    const before = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, world, first.camera(), width, height, 0, null, settings);
    allocator.free(before);
    if (move_cube) world.getComponentMut(cube, Transform).?.position = math.vec3(0.3, 0, 0);
    return headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, world, second.camera(), width, height, 0, null, settings);
}

test "motion blur smears a moving cube along its motion and not across it" {
    for (every_way) |settings| {
        var readings: [2]Edges = undefined;
        for ([_]f32{ 0, 1 }, 0..) |shutter, case| {
            var scene = try cubeWorld(.{ .motion_blur = shutter });
            defer scene.world.deinit();
            const pixels = try twoFrames(&scene.world, scene.cube, frontCamera(0), frontCamera(0), true, settings);
            defer allocator.free(pixels);
            readings[case] = edges(pixels);
        }
        std.debug.print("motion blur, moving cube: edge pixels along the motion {d} -> {d}, across it {d} -> {d}\n", .{ readings[0].horizontal, readings[1].horizontal, readings[0].vertical, readings[1].vertical });
        // 0.6 m at 4 m is 35 px of motion. A box filter over that path would
        // spend 2 x 28 px between 10 % and 90 %; the reconstruction filter keeps
        // the object's own core more solid, so less — but tens, where a sharp
        // frame has none.
        try std.testing.expect(readings[1].horizontal >= readings[0].horizontal + 20);
        try std.testing.expect(readings[1].vertical <= readings[0].vertical + 2);
    }
}

test "motion blur follows the camera moving past a still cube, and a still frame stays sharp" {
    for (every_way) |settings| {
        var scene = try cubeWorld(.{ .motion_blur = 1 });
        defer scene.world.deinit();
        const still = try twoFrames(&scene.world, scene.cube, frontCamera(0), frontCamera(0), false, settings);
        defer allocator.free(still);
        const panned = try twoFrames(&scene.world, scene.cube, frontCamera(-0.6), frontCamera(0), false, settings);
        defer allocator.free(panned);
        const still_edges = edges(still);
        const panned_edges = edges(panned);
        std.debug.print("motion blur, camera: still frame edges {d}/{d}, panned {d}/{d}\n", .{ still_edges.horizontal, still_edges.vertical, panned_edges.horizontal, panned_edges.vertical });
        try std.testing.expect(still_edges.horizontal <= 4);
        try std.testing.expect(panned_edges.horizontal >= still_edges.horizontal + 30);
        try std.testing.expect(panned_edges.vertical <= still_edges.vertical + 2);
    }
}

test "motion vectors stay in step with every instance, mesh particles included" {
    // Mesh particles append their instances outside `pushDraw`; each needs
    // its previous model too, or the velocity pass reads another instance's
    // matrix (the renderer falls back to camera-only motion and warns).
    const device = try headless.sharedDevice();
    var scene = try cubeWorld(.{ .motion_blur = 1 });
    defer scene.world.deinit();
    const fountain = try scene.world.createNamedEntity("Fountain");
    try scene.world.setComponent(fountain, Transform, Transform.ident.translate(math.vec3(0, -1, 0)));
    // Opaque, so they are one instanced draw appended outside `pushDraw`.
    var emitter = components.ParticleEmitter{ .burst = 24, .rate = 0, .seed = 3, .render = .mesh, .color_start = .{ 1, 1, 1, 1 }, .color_end = .{ 1, 1, 1, 1 } };
    emitter.setMesh("cube");
    try scene.world.setComponent(fountain, components.ParticleEmitter, emitter);
    for (0..5) |_| @import("../particles/particles.zig").tick(&scene.world, 1.0 / 60.0);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const view = frontCamera(0);
    for (0..2) |_| {
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, view.camera(), width, height, 0, null);
        allocator.free(pixels);
    }
    try std.testing.expect(renderer.velocity_frame);
    // The particles really took the path outside `pushDraw`: more instances
    // than the one cube.
    try std.testing.expect(renderer.instances.items.len > 1);
    try std.testing.expectEqual(renderer.instances.items.len, renderer.instance_previous.items.len);
    try std.testing.expect(!renderer.warned_previous_mismatch);
}

test "a reflection probe's capture renders do not break the motion history" {
    // A probe re-renders the world before each frame it captures; those
    // renders move the renderer's frame counter too, and the history used to
    // be keyed on it — so a scene with a probe never had a "last frame" and
    // the camera's pan did not blur (nor did TAA ever accumulate).
    for (every_way) |settings| {
        var scene = try cubeWorld(.{ .motion_blur = 1 });
        defer scene.world.deinit();
        const probe = try scene.world.createNamedEntity("Probe");
        try scene.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 0, 2)));
        try scene.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 16, .realtime = true });
        const panned = try twoFrames(&scene.world, scene.cube, frontCamera(-0.6), frontCamera(0), false, settings);
        defer allocator.free(panned);
        const panned_edges = edges(panned);
        std.debug.print("motion blur with a probe: panned {d}/{d}\n", .{ panned_edges.horizontal, panned_edges.vertical });
        try std.testing.expect(panned_edges.horizontal >= 30);
    }
}

test "motion blur follows whatever moves by itself, not only what its transform moves" {
    // A limb of a walking fox, a morph, a wave, cloth, a crowd's units, mesh
    // particles and an outline's line all went by the camera's motion alone:
    // under a still camera, none.
    const device = try headless.sharedDevice();
    var sharp_still: usize = 0;
    for (scenes.Mover.all) |mover| {
        var pictures: [2][]u8 = undefined;
        for ([_]f32{ 0, 1 }, 0..) |shutter, case| {
            var scene = try scenes.Scene.init(mover, .{ .motion_blur = shutter });
            defer scene.deinit();
            var renderer = scene.renderer(device);
            defer renderer.deinit();
            allocator.free(try scene.draw(&renderer, device, scene.camera()));
            try scene.step();
            pictures[case] = try scene.draw(&renderer, device, scene.camera());
        }
        defer for (pictures) |picture| allocator.free(picture);
        var blurred: usize = 0;
        for (0..scenes.width * scenes.height) |index| {
            const sharp: i32 = pictures[0][index * 4 + 1];
            blurred += @intFromBool(@abs(sharp - pictures[1][index * 4 + 1]) > 6);
        }
        std.debug.print("motion blur, {s}: {d} pixels blurred\n", .{ @tagName(mover), blurred });
        sharp_still += @intFromBool(blurred <= 150);
    }
    try std.testing.expectEqual(@as(usize, 0), sharp_still);
}
