//! **A planet drawn** (docs/PROCGEN.md → "Drawing"): the renderer's chunk pass
//! over a `planet.Registry` — every visible chunk's parts drawn with their
//! biome's material, uploaded once and kept while the chunk stands, dropped
//! with the instance; a renderer with no source renders exactly as before.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const planet = @import("../procgen/planet.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 160;
const height: u32 = 120;

fn sun(world: *World) !void {
    const light = try world.createNamedEntity("Sun");
    try world.setComponent(light, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
    try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
}

/// A camera 12 m above the north pole of a 40 m planet, looking down at it.
fn render(renderer: *world_renderer.WorldRenderer, world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    var view = world_renderer.EntityCamera.fallback();
    view.pos = math.vec3(0, 56, 0.01);
    view.forward = math.vec3(0, -1, 0);
    view.up = math.vec3(0, 0, -1);
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, 0, null);
}

const hills_json =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3},
    \\  {"name": "biome", "kind": "biome", "rules": [{"id": 1, "height_min": 0.2}, {"id": 0}]}
    \\], "biome": "biome"}
;

test "a planet's visible chunks draw through the forward pipeline, once uploaded, and go with the instance" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try sun(&world);
    const entity = try world.createNamedEntity("World");
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.Planet, .{ .radius = 40, .max_height = 4, .resolution = 8, .detail = 3 });

    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    const graph = try planet.Graph.parse(allocator, hills_json);
    const instance = try registry.create(entity, graph, .{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 }, .{}, 1);
    instance.setFallbackMaterial("ground");

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // No source: nothing of the planet is drawn, as every host rendered before.
    const empty = try render(&renderer, &world);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(u64, 0), renderer.frameStats().triangles);

    renderer.chunk_source = &registry;
    renderer.chunk_stream_on_render = true;
    const first = try render(&renderer, &world);
    defer allocator.free(first);
    const triangles = renderer.frameStats().triangles;
    try std.testing.expect(triangles > 500);
    try std.testing.expect(instance.world.stats().visible > 0);
    const uploads = renderer.chunk_uploads_total;
    try std.testing.expect(uploads > 0);
    // Two biomes, two materials: more draws than chunks with a mesh.
    try std.testing.expect(renderer.frameStats().draw_calls > 1);
    try std.testing.expect(support.differingBytes(empty, first) > 1000);

    // The same frame again: nothing re-uploaded, the same bytes.
    const again = try render(&renderer, &world);
    defer allocator.free(again);
    try std.testing.expectEqual(uploads, renderer.chunk_uploads_total);
    try std.testing.expectEqual(triangles, renderer.frameStats().triangles);
    try reference_picture.expectSame(first, again);

    // A dig changes the chunks it touches: those parts are uploaded again, no others.
    const surface = instance.world.surfacePoint(.{ 0, 1, 0 });
    const dug = try instance.world.edit(.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 2 });
    const crater = try render(&renderer, &world);
    defer allocator.free(crater);
    try std.testing.expect(renderer.chunk_uploads_total > uploads);
    try std.testing.expect(renderer.chunk_uploads_total - uploads <= dug.chunks * 2);
    try std.testing.expect(support.differingBytes(first, crater) > 100);

    // The instance gone: its buffers are dropped and nothing of it is drawn.
    registry.remove(entity);
    const gone = try render(&renderer, &world);
    defer allocator.free(gone);
    try std.testing.expectEqual(@as(u64, 0), renderer.frameStats().triangles);
    try std.testing.expectEqual(@as(usize, 0), renderer.chunk_buffers.count());
    try reference_picture.expectSame(empty, gone);
}

const level_json =
    \\{"surface": "level", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "level", "kind": "constant", "value": 0}
    \\]}
;

test "a planet made anew from another graph is drawn as it is now, not as it was" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try sun(&world);
    const entity = try world.createNamedEntity("World");
    try world.setComponent(entity, Transform, .{});
    var registry = planet.Registry.init(allocator);
    defer registry.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.chunk_source = &registry;
    renderer.chunk_stream_on_render = true;

    var pictures: [2][]u8 = undefined;
    for (&pictures, [_][]const u8{ hills_json, level_json }) |*picture, json| {
        const spec = planet.Spec{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 };
        const instance = try registry.create(entity, try planet.Graph.parse(allocator, json), spec, .{}, 1);
        instance.setFallbackMaterial("ground");
        picture.* = try render(&renderer, &world);
    }
    defer for (pictures) |picture| allocator.free(picture);
    try std.testing.expect(support.differingBytes(pictures[0], pictures[1]) > 1000);

    // What a renderer that never saw the first one draws.
    var fresh = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer fresh.deinit();
    fresh.chunk_source = &registry;
    fresh.chunk_stream_on_render = true;
    const right = try render(&fresh, &world);
    defer allocator.free(right);
    try reference_picture.expectSame(right, pictures[1]);
}
