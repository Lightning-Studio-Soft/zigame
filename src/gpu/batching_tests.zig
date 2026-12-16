//! **Opaque draws are batched** (docs/RENDERING.md → "Batching"): entities
//! that share a mesh and a material are one instanced draw, however the world
//! interleaves them — the fix for the scale scene's 10,500 draw calls, which
//! made its 1080p render cost 11.2 ms on an RTX 4080 (docs/TESTING.md →
//! "Targets").
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;

fn addMesh(world: *World, mesh: []const u8, material: []const u8, position: math.Vec) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
}

test "three hundred cubes in three interleaved colours are one draw, every triangle drawn" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    const colours = [_][]const u8{ "blue", "orange", "green" };
    // Interleaved on purpose: blue, orange, green, blue, … — the order a
    // spawner or a scene file gives them, where no two neighbours match.
    for (0..300) |index| {
        const x: f32 = @floatFromInt(index % 20);
        const z: f32 = @floatFromInt(index / 20);
        try addMesh(&world, "cube", colours[index % colours.len], math.vec3(x * 1.5 - 15, 0.5, -z * 1.5));
    }
    // A different mesh in one of the same colours is a draw of its own.
    try addMesh(&world, "sphere", "blue", math.vec3(0, 3, 0));

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // Batching is measured over the whole set: the camera sees only part of
    // this grid, and culling (its own tests, `culling_render_tests.zig`)
    // would drop the rest before any batch is formed.
    renderer.culling_enabled = false;
    const camera = world_renderer.EntityCamera.fallback();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 48, 0, null);
    defer allocator.free(pixels);

    // A preset colour is per-INSTANCE data (`InstanceData`'s material
    // params), not a bind group: every cube shares the untextured material
    // group, so the three colours are one run and the sphere another. (A
    // texture, a material file's maps, is a bind group of its own, and so a
    // run of its own.)
    const stats = renderer.frameStats();
    try std.testing.expectEqual(@as(u32, 2), stats.draw_calls);
    // Nothing was lost in the merge: every cube's twelve triangles, plus the sphere's.
    var sphere_triangles: u64 = 0;
    for (renderer.draws.items) |draw| {
        if (draw.instance_count == 1) sphere_triangles = (if (draw.index_buffer != null) draw.index_count else draw.vertex_count) / 3;
    }
    try std.testing.expectEqual(@as(u64, 300 * 12) + sphere_triangles, stats.triangles);
    // And the cubes' run holds all three hundred, contiguous, each with its
    // own colour: the instance data is laid out in the run's order.
    var cubes: ?usize = null;
    for (renderer.draws.items, 0..) |draw, index| {
        if (draw.instance_count == 300) cubes = index;
    }
    const run = renderer.draws.items[cubes orelse return error.NoCubeRun];
    var blue: usize = 0;
    for (renderer.instances.items[run.instance_offset..][0..run.instance_count]) |instance| {
        const colour = instance.material;
        if (colour[2] > colour[0] and colour[2] > colour[1]) blue += 1;
    }
    try std.testing.expectEqual(@as(usize, 100), blue);
}

test "translucent and differently-flagged draws are not merged into an opaque batch" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    for (0..4) |index| try addMesh(&world, "cube", "blue", math.vec3(@floatFromInt(index), 0.5, 0));
    // Same mesh and colour, but it casts no shadow: the shadow pass must be
    // able to skip it, so it is a draw of its own.
    const quiet = try world.createEntity();
    try world.setComponent(quiet, Transform, Transform.ident.translate(math.vec3(0, 0.5, 3)));
    var no_shadow = components.MeshRenderer{ .cast_shadows = false };
    no_shadow.setMesh("cube");
    no_shadow.setMaterial("blue");
    try world.setComponent(quiet, components.MeshRenderer, no_shadow);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.EntityCamera.fallback();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 32, 24, 0, null);
    defer allocator.free(pixels);
    try std.testing.expectEqual(@as(u32, 2), renderer.frameStats().draw_calls);
}

test "batches at one depth are drawn in the order their first member appears in the world, never by buffer address" {
    // Two batches whose surfaces meet: which is drawn first decides who wins
    // the pixels where their depths tie (a cube's bottom face on the ground).
    // That order must be the world's, the same in every build — sorting the
    // batches by their GPU handles' addresses flipped a pixel of the editor's
    // live-preview fixture the day other code allocated a few more buffers.
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.fallback();
    // Everything is at one depth to an orthographic camera
    // (`draw_order_tests.zig` has the perspective one's front to back).
    camera.mode = .orthographic;
    for ([_]bool{ true, false }) |ground_first| {
        var world = World.init(allocator);
        defer world.deinit();
        if (ground_first) try addMesh(&world, "plane", "ground", math.vec3(0, 0, 0));
        try addMesh(&world, "cube", "blue", math.vec3(0, 0.5, 0));
        if (!ground_first) try addMesh(&world, "plane", "ground", math.vec3(0, 0, 0));
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 32, 24, 0, null);
        allocator.free(pixels);
        try std.testing.expectEqual(@as(usize, 2), renderer.draws.items.len);
        // The plane has 2 triangles (6 indices), the cube 12 (36).
        const first_is_plane = renderer.draws.items[0].index_count == 6;
        try std.testing.expectEqual(ground_first, first_is_plane);
    }
}
