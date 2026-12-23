//! What the card holds, by file and by use: every texture and buffer the
//! renderer made is in the list once, and the sizes are the ones it counts
//! itself.
const std = @import("std");
const headless = @import("headless.zig");
const fixtures = @import("../assets/fixtures.zig");
const png = @import("../image/png.zig");
const report = @import("../harness/memory_report.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;

const testing = std.testing;
const allocator = std.testing.allocator;
const Held = report.Held;

const width = 320;
const height = 180;

fn find(held: []const Held, kind: report.Kind, name: []const u8) !*const Held {
    for (held) |*one| if (one.kind == kind and std.mem.eql(u8, one.name, name)) return one;
    std.debug.print("no {t} row called \"{s}\" among:\n", .{ kind, name });
    for (held) |*one| std.debug.print("  {t} \"{s}\" {d}\n", .{ one.kind, one.name, one.room.card });
    return error.NoSuchRow;
}

fn checkered(side: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, side) * side * 4);
    defer allocator.free(pixels);
    for (0..side * side) |index| {
        const light: u8 = if ((index % side / 8 + index / side / 8) % 2 == 0) 220 else 40;
        pixels[index * 4 ..][0..4].* = .{ light, light, 255 - light, 255 };
    }
    return png.encodeRgbaOptions(allocator, side, side, pixels, .{ .filter = .none, .compression = .fastest });
}

test "every texture and every buffer the renderer made is in the list, once" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    const picture = try checkered(64);
    defer allocator.free(picture);
    try scene.write("assets/tile.png", picture);
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try scene.write("assets/crate.glb", cube);
    try scene.write("assets/warm.cube", "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n");

    // One of everything that has a texture or a buffer of its own.
    const parts = [_]struct { []const u8, []const u8 }{
        .{ "Tiles", "{\"Transform\":{\"scale\":[9,1,9]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/tile.png\",\"normal_texture\":\"assets/tile.png\",\"roughness\":0.1}}" },
        .{ "Crate", "{\"Transform\":{\"position\":[1,1,0]},\"MeshRenderer\":{\"mesh\":\"assets/crate.glb\"}}" },
        .{ "Window", "{\"Transform\":{\"position\":[0,1,1]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"white\"},\"Material\":{\"transmission\":1,\"thickness\":0.5}}" },
        .{ "Badge", "{\"Transform\":{\"position\":[-1,1,0]},\"Sprite\":{\"texture\":\"assets/tile.png\"}}" },
        .{ "Stain", "{\"Transform\":{},\"Decal\":{\"texture\":\"assets/tile.png\",\"size\":[2,2,2]}}" },
        .{ "Smoke", "{\"Transform\":{\"position\":[0,1,0]},\"ParticleEmitter\":{\"rate\":60}}" },
        .{ "Sparks", "{\"Transform\":{\"position\":[0,1,0]},\"ParticleEmitter\":{\"rate\":60,\"simulation\":\"gpu\"}}" },
        .{ "Comet", "{\"Transform\":{\"position\":[0,1,0]},\"ParticleEmitter\":{\"rate\":60,\"render\":\"trail\"}}" },
        .{ "Hills", "{\"Transform\":{\"position\":[0,-9,0]},\"Terrain\":{\"size\":32,\"resolution\":16}}" },
        .{ "Lake", "{\"Transform\":{\"position\":[0,-1,0]},\"Water\":{\"resolution\":8}}" },
        .{ "Flag", "{\"Transform\":{\"position\":[2,2,0]},\"Cloth\":{\"cols\":6,\"rows\":6}}" },
        .{ "Moon", "{\"Transform\":{\"position\":[0,-60,-60]},\"Planet\":{\"radius\":30,\"max_height\":3,\"resolution\":8,\"detail\":2}}" },
        .{ "Swarm", "{\"Transform\":{},\"Crowd\":{\"capacity\":64,\"spawn_at_start\":16,\"region_size\":32,\"cell_size\":2}}" },
        .{ "Mirror", "{\"Transform\":{\"position\":[0,1,0]},\"ReflectionProbe\":{\"resolution\":32}}" },
        .{ "Lamp", "{\"Transform\":{\"position\":[0,3,0]},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}" },
        .{ "Torch", "{\"Transform\":{\"position\":[1,3,0]},\"Light\":{\"kind\":\"spot\",\"cast_shadows\":true}}" },
        .{ "Score", "{\"Label\":{\"text\":\"1,200\"}}" },
        // Far behind all of that, something behind a wall, for a view's boxes.
        .{ "Wall", "{\"Transform\":{\"position\":[0,-4,-30],\"scale\":[9,9,1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Occluder\":{}}" },
        .{ "Unseen", "{\"Transform\":{\"position\":[0,-4,-34]},\"MeshRenderer\":{\"mesh\":\"sphere\"}}" },
    };
    for (parts) |part| _ = scene.spawn(part[0], part[1]) catch |err| {
        std.debug.print("{s} was not made: {s}\n", .{ part[0], @errorName(err) });
        return err;
    };
    const camera = @import("../ui/bindings.zig").findByName(&scene.session.world, "Camera").?;
    try scene.session.ops().setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json = "{\"bloom\":0.5,\"ssao\":0.5,\"ssr\":0.5,\"depth_of_field\":0.5,\"motion_blur\":0.5,\"taa\":true,\"edges\":0.5,\"painterly\":0.5,\"god_rays\":0.5,\"fxaa\":true,\"lut\":\"assets/warm.cube\"}" });

    try scene.session.ops().setPlayState(.playing);
    const renderer = scene.session.renderer.?;
    scene.renderer.world.views.shown = .hidden;
    for (0..6) |_| {
        try scene.session.ops().step(1);
        _ = try renderer.renderFrame(scene.session, width, height);
    }
    try testing.expect(scene.renderer.world.views.made.?.box_buffer != null);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
    const after = headless.census(device.instance);
    const textures = after.textures - before.textures;
    const buffers = after.buffers - before.buffers;
    if (textures != list.textures or buffers != list.buffers) {
        std.debug.print(
            "the renderer has {d} textures and {d} buffers, and the list has {d} and {d}: a part that keeps one is not named in gpu/held_memory.zig (`parts`, or `grounds` for what is made for an entity)\n",
            .{ textures, buffers, list.textures, list.buffers },
        );
        for (list.held.items) |*held| std.debug.print("  {t} \"{s}\" {d} bytes\n", .{ held.kind, held.name, held.room.card });
        return error.NotInTheList;
    }
    for ([_][]const u8{ "the ground of Hills", "the water of Lake", "the cloth of Flag", "the chunks of Moon", "the particles of Sparks", "the crowd of Swarm" }) |name| _ = try find(list.held.items, .models, name);
    for ([_][]const u8{ "the sun's shadows", "the lamps' shadows", "screen effects", "reflections on wet and shiny things", "reflection probes", "what is behind glass", "the view of what a picture costs", "the picture as it is shown" }) |name| _ = try find(list.held.items, .picture, name);
    _ = try find(list.held.items, .textures, "assets/warm.cube");
}

test "a texture and a model are told by their file, with what the renderer counts for them" {
    var scene = try Scene.init();
    defer scene.deinit();
    const large = try checkered(256);
    defer allocator.free(large);
    try scene.write("assets/large.png", large);
    try scene.write("assets/large.png.import.json", "{\"mipmaps\": false, \"compress\": false}\n");
    const crate = try fixtures.cubeGlb(allocator);
    defer allocator.free(crate);
    try scene.write("assets/crate.glb", crate);
    _ = try scene.spawn("Wall", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/large.png\"}}");
    _ = try scene.spawn("Crate", "{\"Transform\":{\"position\":[1,1,0]},\"MeshRenderer\":{\"mesh\":\"assets/crate.glb\"}}");
    const renderer = scene.session.renderer.?;
    _ = try renderer.renderFrame(scene.session, width, height);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const held = try renderer.describeMemory(arena.allocator(), scene.session, width, height);
    const wall = try find(held, .textures, "assets/large.png");
    try testing.expectEqual(256 * 256 * 4, wall.room.card);
    try testing.expectEqual(256, wall.about.texture.width);
    try testing.expect(wall.about.texture.compress_off and !wall.about.texture.compressed);
    try testing.expect(wall.about.texture.drawn_px > 0);
    try testing.expectEqual(12, (try find(held, .models, "assets/crate.glb")).about.model.triangles);

    var textures: u64 = 0;
    var models: u64 = 0;
    for (held) |*one| switch (one.kind) {
        .textures => textures += one.room.card,
        .models => models += one.room.card,
        else => {},
    };
    const counted = scene.renderer.world.gpuMemory();
    try testing.expectEqual(counted.textures, textures);
    // The built-in shapes are the picture's here. The renderer's own count,
    // which the budget is held against, leaves out what an outline is drawn
    // from: 12 bytes for each corner of the box and of the plane.
    const outlines = (24 + 4) * @sizeOf([3]f32);
    try testing.expectEqual(counted.meshes + outlines, models + (try find(held, .picture, "the built-in shapes")).room.card);
}
