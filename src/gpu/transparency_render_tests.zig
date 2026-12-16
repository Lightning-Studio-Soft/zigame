//! **Transparency on a real device** (docs/RENDERING.md → "Transparency"):
//! translucent meshes drawn in a pass of their own after the opaque one,
//! consecutive equals in the back-to-front order merged into one instanced
//! draw — pixel for pixel what one draw each was.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;

const width: u32 = 128;
const height: u32 = 96;

fn addMesh(world: *World, mesh: []const u8, material: []const u8, position: math.Vec) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 2, 6, 0 },
    .forward = .{ 0, -0.2, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

fn litGround(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
    _ = try addMesh(world, "plane", "ground", math.vec3(0, 0, 0));
}

/// What `glassRow` puts in the row.
const Row = struct {
    /// Every other one is a sphere, so no two neighbours in the sorted order
    /// are the same mesh.
    alternate: bool = false,
    /// Every other one wears a white texture: the same picture from a material
    /// of its own, so no two neighbours can share a draw.
    separate: bool = false,
    /// Created nearest first instead of farthest last.
    reversed: bool = false,
};

/// Forty glass cubes on a diagonal, overlapping on screen so the order they
/// blend in shows.
fn glassRow(world: *World, row: Row) !void {
    try litGround(world);
    for (0..40) |count| {
        const index = if (row.reversed) 39 - count else count;
        const step: f32 = @floatFromInt(index);
        const odd = index % 2 == 1;
        const glass = try addMesh(world, if (row.alternate and odd) "sphere" else "cube", "#88ccff", math.vec3(step * 0.2 - 4, 0.5, -step * 0.3));
        var material: components.MaterialComponent = .{ .alpha = 0.35, .roughness = 0.2 };
        if (row.separate and odd) material.setBaseColorTexture(white_texture);
        try world.setComponent(glass, components.MaterialComponent, material);
    }
}

const white_texture = "assets/white.png";

/// A temp project holding `white_texture`. Give it back with `cleanup`.
fn projectWithWhite(root_buffer: *[std.Io.Dir.max_path_bytes]u8) !struct { std.testing.TmpDir, []const u8 } {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, root_buffer)];
    const white: [4 * 4 * 4]u8 = @splat(255);
    const bytes = try @import("../image/png.zig").encodeRgba(allocator, 4, 4, &white);
    defer allocator.free(bytes);
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = white_texture, .data = bytes });
    return .{ tmp, root };
}

fn render(world: *const World, stats: *world_renderer.FrameStats) ![]u8 {
    return renderIn(null, world, stats);
}

/// `render` with the project at `root` to load assets from.
fn renderIn(root: ?[]const u8, world: *const World, stats: *world_renderer.FrameStats) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    if (root) |path| renderer.setAssetRoot(path);
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
    stats.* = renderer.frameStats();
    return pixels;
}

/// Draw a glass row into pixels the caller frees.
fn renderRow(root: ?[]const u8, row: Row, stats: *world_renderer.FrameStats) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    try glassRow(&world, row);
    return renderIn(root, &world, stats);
}

test "forty glass cubes of one material are one instanced draw, the picture forty draws are" {
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var tmp, const root = try projectWithWhite(&root_buffer);
    defer tmp.cleanup();
    var stats: world_renderer.FrameStats = .{};
    const merged = try renderRow(root, .{}, &stats);
    defer allocator.free(merged);
    // The ground, and ONE draw for the forty sorted cubes.
    try std.testing.expectEqual(@as(u32, 2), stats.draw_calls);
    try std.testing.expectEqual(@as(u64, 41), stats.instances);

    // The same picture from cubes that cannot share a draw.
    const separate = try renderRow(root, .{ .separate = true }, &stats);
    defer allocator.free(separate);
    try std.testing.expectEqual(@as(u32, 41), stats.draw_calls);
    try reference_picture.expectSame(separate, merged);
}

test "neighbours that differ in the sorted order stay separate draws, in depth order whatever order they were made in" {
    var stats: world_renderer.FrameStats = .{};
    const forward_made = try renderRow(null, .{ .alternate = true }, &stats);
    defer allocator.free(forward_made);
    try std.testing.expectEqual(@as(u32, 41), stats.draw_calls);
    const backward_made = try renderRow(null, .{ .alternate = true, .reversed = true }, &stats);
    defer allocator.free(backward_made);
    try std.testing.expectEqual(@as(u32, 41), stats.draw_calls);
    try reference_picture.expectSame(forward_made, backward_made);
    // The spheres are there: the row of cubes is another picture.
    const cubes = try renderRow(null, .{}, &stats);
    defer allocator.free(cubes);
    try std.testing.expect(support.differingBytes(cubes, forward_made) > 1000);
}

// ─── Across queues: a particle emitter behind a pane ────────────────────────

const particles = @import("../particles/particles.zig");
const reference_picture = @import("reference_picture.zig");

/// A half-opaque unlit red pane at z = 0 facing the camera, and a white
/// cloud of particles at `cloud_z` straight behind (or in front of) it.
fn paneAndCloud(world: *World, cloud_z: f32) !void {
    const pane = try world.createNamedEntity("Pane");
    try world.setComponent(pane, Transform, .{ .position = math.vec3(0, 1, 0), .scale = math.vec3(4, 3, 0.05) });
    var pane_mesh = components.MeshRenderer{ .cast_shadows = false };
    pane_mesh.setMesh("cube");
    pane_mesh.setMaterial("#ff0000");
    try world.setComponent(pane, components.MeshRenderer, pane_mesh);
    try world.setComponent(pane, components.MaterialComponent, .{ .alpha = 0.5, .unlit = true });
    const cloud = try world.createNamedEntity("Cloud");
    try world.setComponent(cloud, Transform, Transform.ident.translate(math.vec3(0, 1, cloud_z)));
    try world.setComponent(cloud, components.ParticleEmitter, .{
        .rate = 0,
        .burst = 30,
        .lifetime = 10,
        .speed = 0,
        .speed_jitter = 0,
        .gravity = .{ 0, 0, 0, 0 },
        .size_start = 1.5,
        .size_end = 1.5,
        .color_end = .{ 1, 1, 1, 1 },
        .seed = 5,
    });
    particles.tick(world, 1.0 / 60.0);
}

const straight_on: world_renderer.EntityCamera = .{
    .pos = .{ 0, 1, 6, 0 },
    .forward = .{ 0, 0, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

fn centreColor(world: *const World) ![3]f64 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, straight_on.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    return support.meanColor(pixels, width, width / 2 - 2, width / 2 + 2, height / 2 - 2, height / 2 + 2);
}

test "a particle cloud behind a red pane is seen through the pane, tinted" {
    var world = World.init(allocator);
    defer world.deinit();
    try paneAndCloud(&world, -3);
    const colour = try centreColor(&world);
    errdefer std.debug.print("\n[transparency] centre behind the pane: {d:.1} {d:.1} {d:.1}\n", .{ colour[0], colour[1], colour[2] });
    if (support.printMode()) std.debug.print("\n[transparency] centre behind the pane: {d:.1} {d:.1} {d:.1}\n", .{ colour[0], colour[1], colour[2] });
    // Through half-opaque red, white reads (255, 128, 128): the pane blends
    // OVER the cloud. Drawn queue after queue, the cloud landed on top of
    // the pane instead and the centre read white.
    try std.testing.expect(colour[0] > 230);
    try std.testing.expect(colour[1] < 170);
    try std.testing.expect(colour[2] < 170);
}

test "a particle cloud in front of the pane still covers it" {
    var world = World.init(allocator);
    defer world.deinit();
    try paneAndCloud(&world, 2);
    const colour = try centreColor(&world);
    try std.testing.expect(colour[1] > 230);
    try std.testing.expect(colour[2] > 230);
}

test "translucent meshes ride the main pass unless a decal or an emitter behind a pane needs them apart" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    // Glass alone: no pass of its own (it was one extra pass and submit a frame).
    var glass = World.init(allocator);
    defer glass.deinit();
    try glassRow(&glass, .{});
    var view = camera;
    const alone = try headless.renderToPixels(allocator, &renderer, device.instance, &glass, view.camera(), width, height, 0, null);
    allocator.free(alone);
    try std.testing.expectEqual(@as(u32, 0), renderer.translucent_passes);

    // A decal needs the opaque depth before any glass: one pass after it.
    const decal = try glass.createNamedEntity("Decal");
    try glass.setComponent(decal, Transform, Transform.ident);
    try glass.setComponent(decal, components.Decal, .{ .size = .{ 2, 1, 2, 0 } });
    const with_decal = try headless.renderToPixels(allocator, &renderer, device.instance, &glass, view.camera(), width, height, 0, null);
    allocator.free(with_decal);
    try std.testing.expectEqual(@as(u32, 1), renderer.translucent_passes);

    // A cloud behind a pane: the pane is its own pass, after the cloud.
    var pane = World.init(allocator);
    defer pane.deinit();
    try paneAndCloud(&pane, -3);
    var straight = straight_on;
    const behind = try headless.renderToPixels(allocator, &renderer, device.instance, &pane, straight.camera(), width, height, 0, null);
    allocator.free(behind);
    try std.testing.expectEqual(@as(u32, 1), renderer.translucent_passes);
}
