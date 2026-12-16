//! **The atmosphere sky drawn** (docs/RENDERING.md → "The atmosphere sky"),
//! measured in pixels on the headless renderer: from the ground at noon the
//! sky over the horizon is blue and bright, at midnight it is dark; from orbit
//! space is black around a planet whose air glows at the limb; a scene's
//! scatter and ruins are drawn as batched primitives over its chunks.
//!
//! Run first with the renderer's atmosphere hunk left out: the sky pass drew
//! the component's own gradient colours (sky kind 1), noon and midnight gave
//! the same pixels and the "midnight is dark" comparison failed.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const planet = @import("../procgen/planet.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const width: u32 = 160;
const height: u32 = 90;

/// Mean red, green, blue (0…1) over a rectangle of an RGBA8 frame.
fn meanColor(pixels: []const u8, x0: u32, y0: u32, w: u32, h: u32) [3]f64 {
    var sum: [3]f64 = .{ 0, 0, 0 };
    for (y0..y0 + h) |y| {
        for (x0..x0 + w) |x| {
            const index = (y * width + x) * 4;
            for (0..3) |channel| sum[channel] += @as(f64, @floatFromInt(pixels[index + channel])) / 255.0;
        }
    }
    const count: f64 = @floatFromInt(w * h);
    return .{ sum[0] / count, sum[1] / count, sum[2] / count };
}

fn skyWorld(world: *World, hours: f32) !void {
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{ .sky = .atmosphere, .time_of_day = hours, .sun_tilt = 0 });
    const light = try world.createNamedEntity("Sun");
    try world.setComponent(light, Transform, .{});
    try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    const ground = try world.createNamedEntity("World");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, components.Planet, .{ .radius = 240, .max_height = 20, .collision = false });
}

fn renderFrom(renderer: *world_renderer.WorldRenderer, world: *const World, eye: math.Vec, forward: math.Vec, up: math.Vec) ![]u8 {
    const device = try headless.sharedDevice();
    var view = world_renderer.EntityCamera.fallback();
    view.pos = eye;
    view.forward = forward;
    view.up = up;
    view.far = 6000;
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, 0, null);
}

test "from the ground the noon sky over the horizon is blue and bright, and at midnight it is dark" {
    const device = headless.sharedDevice() catch |err| {
        std.debug.print("no GPU ({s}); skipping the atmosphere render test\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const eye = math.vec3(0, 243, 0);
    const level = math.vec3(0, 0.25, -1);

    var noon_world = World.init(allocator);
    defer noon_world.deinit();
    try skyWorld(&noon_world, 12);
    const noon = try renderFrom(&renderer, &noon_world, eye, math.normalize3(level), math.vec3(0, 1, 0));
    defer allocator.free(noon);
    const noon_sky = meanColor(noon, 0, 0, width, height / 3);

    var night_world = World.init(allocator);
    defer night_world.deinit();
    try skyWorld(&night_world, 0);
    const night = try renderFrom(&renderer, &night_world, eye, math.normalize3(level), math.vec3(0, 1, 0));
    defer allocator.free(night);
    const night_sky = meanColor(night, 0, 0, width, height / 3);

    std.debug.print("atmosphere sky: noon {d:.3} {d:.3} {d:.3}, midnight {d:.3} {d:.3} {d:.3}\n", .{ noon_sky[0], noon_sky[1], noon_sky[2], night_sky[0], night_sky[1], night_sky[2] });
    try std.testing.expect(noon_sky[2] > noon_sky[0]);
    try std.testing.expect(noon_sky[2] > 0.3);
    try std.testing.expect(night_sky[2] < noon_sky[2] * 0.25);
}

test "from orbit space is black and the planet's air glows at the limb" {
    const device = headless.sharedDevice() catch |err| {
        std.debug.print("no GPU ({s}); skipping the atmosphere render test\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try skyWorld(&world, 12);
    // 1,160 m over the north pole, looking straight down.
    const frame = try renderFrom(&renderer, &world, math.vec3(0, 1400, 0.01), math.vec3(0, -1, 0), math.vec3(0, 0, -1));
    defer allocator.free(frame);
    const corner = meanColor(frame, 0, 0, 12, 12);
    const centre = meanColor(frame, width / 2 - 6, height / 2 - 6, 12, 12);
    std.debug.print("atmosphere from orbit: corner {d:.3} {d:.3} {d:.3}, centre {d:.3} {d:.3} {d:.3}\n", .{ corner[0], corner[1], corner[2], centre[0], centre[1], centre[2] });
    try std.testing.expect(corner[0] + corner[1] + corner[2] < 0.15);
    // Looking down through the sunlit air over the pole: blue light.
    try std.testing.expect(centre[2] > corner[2] + 0.1);
}

test "a planet's scatter and ruins are drawn as batched primitives over its chunks" {
    const device = headless.sharedDevice() catch |err| {
        std.debug.print("no GPU ({s}); skipping the scatter render test\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    var world = World.init(allocator);
    defer world.deinit();
    const light = try world.createNamedEntity("Sun");
    try world.setComponent(light, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
    try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    const entity = try world.createNamedEntity("World");
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.Planet, .{ .radius = 40, .max_height = 4, .resolution = 8, .detail = 3 });

    const forest =
        \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3}],
        \\ "scatter": [{"name": "pine", "mesh": "cone", "material": "#2d5a27", "density": 0.2, "slope_max": 1, "scale": [0.6, 1.8, 0.6]}]}
    ;
    const ruins =
        \\{"size": [3, 3], "tile_size": 2, "placement": {"count": 4, "slope_max": 5},
        \\ "tiles": [{"name": "pillar", "sockets": ["o", "o", "o", "o"], "pieces": [{"mesh": "cylinder", "material": "#b5ad9c", "offset": [0, 1, 0], "scale": [0.5, 2, 0.5]}]}]}
    ;
    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    const graph = try planet.Graph.parse(allocator, forest);
    const instance = try registry.create(entity, graph, .{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 }, .{}, 1);
    instance.setFallbackMaterial("ground");
    try instance.setTileSet(try planet.wfc.TileSet.parse(ruins, allocator));

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.chunk_source = &registry;
    renderer.chunk_stream_on_render = true;
    var view = world_renderer.EntityCamera.fallback();
    view.pos = math.vec3(0, 56, 0.01);
    view.forward = math.vec3(0, -1, 0);
    view.up = math.vec3(0, 0, -1);
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    const stats = instance.world.stats();
    try std.testing.expect(stats.scatter_instances > 20);
    try std.testing.expectEqual(@as(u32, 4), stats.structures);
    // Every pine and pillar is an instance of one of two meshes: the draws
    // batch them, so there are far fewer draw calls than instances.
    const frame = renderer.frameStats();
    try std.testing.expect(frame.draw_calls < stats.scatter_instances);
    try std.testing.expect(frame.triangles > instance.world.stats().triangles);
}
