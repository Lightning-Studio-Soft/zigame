//! `assets/mesh_prepare.zig` on the GPU: models as the file orders them and
//! models arranged for the GPU are the same picture: plain,
//! skinned, outlined and morphed ones, with their shadows.
const std = @import("std");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const components = @import("../components/mod.zig");
const dense_models = @import("../harness/dense_models.zig");
const headless = @import("headless.zig");
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const world_mod = @import("../ecs/world.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const Transform = @import("../math/transform.zig").Transform;
const World = world_mod.World;

const width = 640;
const height = 360;
const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

fn put(world: *World, mesh: []const u8, at: math.Vec, scale: f32) !world_mod.Entity {
    const entity = try world.createNamedEntity(mesh);
    try world.setComponent(entity, Transform, .{ .position = at, .scale = math.vec3(scale, scale, scale) });
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// A statue, a tree and a house, a walking fox, an inked figure and a morphed blob.
fn gallery() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    _ = try put(&world, "assets/statue.glb", math.vec3(-3, 0, 0), 1);
    _ = try put(&world, "assets/broadleaf.glb", math.vec3(3.2, 0, -3), 0.7);
    _ = try put(&world, "assets/house.glb", math.vec3(0, 0, -14), 1);
    const fox = try put(&world, "assets/fox.glb", math.vec3(-1.2, 0, 1), 0.014);
    var walk = components.Animator{ .playing = false, .time = 0.35 };
    walk.setClip("Walk");
    try world.setComponent(fox, components.Animator, walk);
    const figure = try put(&world, "assets/humanoid.glb", math.vec3(0.6, 0, 0.5), 1);
    try world.setComponent(figure, components.Outline, .{ .width = 6, .vertex_alpha_width = true });
    const blob = try put(&world, "assets/morph.glb", math.vec3(2, 0.6, 1.5), 0.8);
    var weights = components.Morph{};
    weights.weights[0] = 0.6;
    try world.setComponent(blob, components.Morph, weights);
    _ = try put(&world, "plane", math.vec3(0, 0, 0), 40);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true });
    return world;
}

fn writeModels(dir: std.Io.Dir) !void {
    const io = std.testing.io;
    try dir.createDirPath(io, "assets");
    inline for (.{ .statue, .broadleaf, .house }) |family| {
        const entry = for (dense_models.models) |entry| {
            if (entry.family == family) break entry;
        } else unreachable;
        const bytes = try dense_models.glb(allocator, entry, 64);
        defer allocator.free(bytes);
        try dir.writeFile(io, .{ .sub_path = "assets/" ++ @tagName(family) ++ ".glb", .data = bytes });
    }
    try dir.writeFile(io, .{ .sub_path = "assets/fox.glb", .data = fox_bytes });
    const humanoid = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(humanoid);
    try dir.writeFile(io, .{ .sub_path = "assets/humanoid.glb", .data = humanoid });
    const morph = try anim_fixtures.morphGlb(allocator);
    defer allocator.free(morph);
    try dir.writeFile(io, .{ .sub_path = "assets/morph.glb", .data = morph });
}

test "mesh_order: arranged models are the same picture" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeModels(tmp.dir);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var world = try gallery();
    defer world.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.5, 2.2, 6.5), math.vec3(0, 1, 0));

    var pictures: [2][]u8 = undefined;
    var vertices: [2]usize = .{ 0, 0 };
    for (&pictures, &vertices, [_]bool{ false, true }) |*picture, *count, arrange| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(root);
        renderer.assets.prepare.arrange = arrange;
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        for ([_][]const u8{ "assets/statue.glb", "assets/broadleaf.glb", "assets/house.glb", "assets/fox.glb", "assets/humanoid.glb", "assets/morph.glb" }) |name| {
            const asset = renderer.assets.mesh(name) orelse return error.ModelMissing;
            for (asset.buffers) |mesh| count.* += mesh.vertex_count;
        }
    }
    defer for (pictures) |picture| allocator.free(picture);
    var background: usize = 0;
    for (std.mem.bytesAsSlice([4]u8, pictures[0])) |plain| {
        background += @intFromBool(std.mem.eql(u8, &plain, pictures[0][0..4]));
    }
    try std.testing.expect(background < width * height * 3 / 4);
    try std.testing.expect(vertices[1] <= vertices[0]);
    // Not `expectSame`: the same triangle from another corner rounds its edges
    // and its light another way on an Apple M5 (1,423 of 230,400 pixels, 19 of
    // 255 at most), and to the same bytes on a Radeon.
    try reference_picture.expectClose(
        .{ .pixels = pictures[0], .width = width, .height = height },
        .{ .pixels = pictures[1], .width = width, .height = height },
    );
}
