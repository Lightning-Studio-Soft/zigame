//! The small pictures rays read (`gpu/trace_tiles.zig`), on a real device: each
//! keeps its own source's colour while the array grows under it, and a tile
//! nobody wears goes to another one.
const std = @import("std");
const zm = @import("zmath");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const texture_mod = @import("../assets/texture.zig");
const texture_stream = @import("texture_stream.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const support = @import("trace_test_support.zig");
const trace_scene = @import("trace_scene.zig");
const trace_tiles = @import("trace_tiles.zig");
const log = @import("../util/log.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const testing = std.testing;
const allocator = testing.allocator;

fn solid(device: *const headless.HeadlessDevice, colour: [4]u8, space: texture_mod.ColorSpace) texture_mod.Texture {
    var pixels: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |pixel| pixels[pixel * 4 ..][0..4].* = colour;
    return .init(device.device, device.queue, 16, 16, &pixels, space);
}

/// What is here of a streamed picture `side` texels wide: its levels from `top` on,
/// each of one grey.
fn partOf(device: *const headless.HeadlessDevice, streamed: *texture_stream.Streamed, side: u32, top: u8, greys: []const u8) !texture_mod.Texture {
    const slots = try allocator.alloc(mip_chain.Level, greys.len);
    var chain: mip_chain.Chain = .{ .wanted = @intCast(greys.len), .slots = slots, .built = 0, .skipped = top, .picture = .{ .width = side, .height = side } };
    defer chain.deinit(allocator);
    for (greys, slots, top..) |grey, *slot, level| {
        const across = side >> @intCast(level);
        const pixels = try allocator.alloc(u8, across * across * 4);
        @memset(pixels, grey);
        slot.* = .{ .width = across, .height = across, .rgba = pixels };
        chain.built += 1;
    }
    var texture: texture_mod.Texture = .fromChain(device.device, device.queue, &chain, .linear);
    texture.stream = streamed;
    return texture;
}

/// Give it back without telling a stream, which there is none of.
fn letGo(texture: *texture_mod.Texture) void {
    texture.stream = null;
    texture.deinit();
}

test "trace_tiles: a streamed picture is the same one whichever of its levels are here, and its copy holds none of them" {
    const device = try headless.sharedDevice();
    // A copy of 8 texels is made from 32 of the picture.
    var scene = try support.sceneWith(allocator, .{ .tile = 8, .background = false });
    defer scene.deinit();
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &plane));
    var streamed: texture_stream.Streamed = .{ .stream = undefined, .number = 5, .size_log = 6, .index = 0, .rest = undefined, .key = &.{} };

    // Of 64 texels across the two finest levels aren't here yet: 16 have to do.
    var start = try partOf(device, &streamed, 64, 2, &.{ 200, 90, 90 });
    const tile = try scene.tiles.tileOf(&start);
    _ = try scene.place(mesh, zm.identity(), .{ .base = .{ 1, 1, 1 }, .base_tile = tile });
    try scene.commit();
    try testing.expect(scene.tiles.slots.items[tile].source == null);
    letGo(&start);

    // They come, so another texture is in its place. It is the picture that is known.
    var later = try partOf(device, &streamed, 64, 0, &.{ 90, 90, 90, 90 });
    defer letGo(&later);
    try testing.expectEqual(tile, try scene.tiles.tileOf(&later));
    try scene.commit();
    const answers = try support.ask(allocator, &scene, &.{.{ .origin = .{ 0.1, 1, 0.1 }, .direction = .{ 0, -1, 0 } }}, support.Wanted.nearest);
    defer allocator.free(answers);
    try testing.expectApproxEqAbs(@as(f32, 200.0 / 255.0), answers[0].base[0], 0.01);

    // Another picture is not taken for it, though its view may be at that address.
    streamed.number = 6;
    try testing.expect(try scene.tiles.tileOf(&later) != tile);
}

test "trace_tiles: every picture keeps its colour as more of them come and the array grows" {
    const device = try headless.sharedDevice();
    // One picture a layer, so each new one asks for another layer.
    var scene = try support.sceneWith(allocator, .{ .tile = 1024, .background = false });
    defer scene.deinit();
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &plane));
    const greys = [_]u8{ 10, 60, 110, 160, 210, 255 };
    var rays: [greys.len]support.Ray = undefined;
    var ids: [greys.len]trace_scene.InstanceId = undefined;
    for (greys, &rays, &ids, 0..) |grey, *ray, *id, number| {
        var texture = solid(device, .{ grey, 0, 255 - grey, 255 }, .linear);
        const across: f32 = @floatFromInt(number * 2);
        id.* = try scene.place(mesh, zm.translation(across, 0, 0), .{ .base = .{ 1, 1, 1 }, .base_tile = try scene.tiles.tileOf(&texture) });
        try scene.commit();
        // The source goes: its tile was made in the commit.
        texture.deinit();
        ray.* = .{ .origin = .{ across + 0.1, 1, 0.1 }, .direction = .{ 0, -1, 0 } };
    }
    try testing.expect(scene.tiles.layers >= greys.len);
    const answers = try support.ask(allocator, &scene, &rays, support.Wanted.nearest);
    defer allocator.free(answers);
    for (greys, answers) |grey, answer| {
        const share = @as(f32, @floatFromInt(grey)) / 255;
        try testing.expectApproxEqAbs(share, answer.base[0], 0.01);
        try testing.expectApproxEqAbs(1 - share, answer.base[2], 0.01);
    }

    // Two go, and after a while their places are free for others.
    const held = scene.tiles.count();
    for (ids[1..3]) |id| scene.remove(id);
    for (0..300) |_| try scene.commit();
    try testing.expectEqual(held - 2, scene.tiles.count());
    const layers = scene.tiles.layers;
    var late = solid(device, .{ 188, 188, 188, 255 }, .srgb);
    defer late.deinit();
    const tile = try scene.tiles.tileOf(&late);
    try testing.expect(tile == 1 or tile == 2);
    scene.repaint(ids[0], .{ .base = .{ 1, 1, 1 }, .base_tile = tile });
    try scene.commit();
    try testing.expectEqual(layers, scene.tiles.layers);
    const repainted = try support.ask(allocator, &scene, rays[0..1], support.Wanted.nearest);
    defer allocator.free(repainted);
    // An sRGB source is read as light: 188 is half of it.
    try testing.expectApproxEqAbs(@as(f32, 0.5), repainted[0].base[1], 0.01);
}

test "trace_tiles: a GPU error that has a copy dropped loses no picture" {
    const device = try headless.sharedDevice();
    gpu_errors.test_expects_errors = true;
    defer gpu_errors.resetForTest();
    // One picture a layer: the third asks for a larger array, the fourth finds room.
    var scene = try support.sceneWith(allocator, .{ .tile = 1024, .background = false });
    defer scene.deinit();
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &plane));
    const greys = [_]u8{ 40, 100, 170, 230 };
    var rays: [greys.len]support.Ray = undefined;
    for (greys, &rays, 0..) |grey, *ray, number| {
        var texture = solid(device, .{ grey, 0, 255 - grey, 255 }, .linear);
        const across: f32 = @floatFromInt(number * 2);
        _ = try scene.place(mesh, zm.translation(across, 0, 0), .{ .base = .{ 1, 1, 1 }, .base_tile = try scene.tiles.tileOf(&texture) });
        const layers = scene.tiles.layers;
        const dropped = gpu_errors.droppedSubmits();
        if (number >= 2) gpu_errors.report("validation", "one a test makes");
        try scene.commit();
        if (number >= 2) {
            try testing.expectEqual(dropped + 1, gpu_errors.droppedSubmits());
            try testing.expectEqual(layers, scene.tiles.layers);
        }
        texture.deinit();
        try scene.commit();
        ray.* = .{ .origin = .{ across + 0.1, 1, 0.1 }, .direction = .{ 0, -1, 0 } };
    }
    try testing.expectEqual(@as(u32, 4), scene.tiles.layers);
    const answers = try support.ask(allocator, &scene, &rays, support.Wanted.nearest);
    defer allocator.free(answers);
    for (greys, answers) |grey, answer| {
        const share = @as(f32, @floatFromInt(grey)) / 255;
        try testing.expectApproxEqAbs(share, answer.base[0], 0.01);
        try testing.expectApproxEqAbs(1 - share, answer.base[2], 0.01);
    }
}

test "trace_tiles: with more pictures than there is room for large copies of, each has a smaller one with its own colour" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var scene = try support.sceneWith(allocator, .{ .tile = 1024, .background = false });
    defer scene.deinit();
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &plane));
    // An array texture has 256 layers at most, and one such copy fills one.
    var textures: [257]texture_mod.Texture = undefined;
    var rays: [textures.len]support.Ray = undefined;
    for (&textures, &rays, 0..) |*texture, *ray, number| {
        const across: f32 = @floatFromInt(number * 2);
        texture.* = solid(device, .{ @truncate(number), 90, @intCast(number >> 8 << 7), 255 }, .linear);
        ray.* = .{ .origin = .{ across + 0.1, 1, 0.1 }, .direction = .{ 0, -1, 0 } };
    }
    defer for (&textures) |*texture| texture.deinit();
    var without: usize = 0;
    for (&textures, 0..) |*texture, number| {
        const tile = try scene.tiles.tileOf(texture);
        without += @intFromBool(tile == trace_tiles.no_tile);
        _ = try scene.place(mesh, zm.translation(@floatFromInt(number * 2), 0, 0), .{ .base = .{ 1, 1, 1 }, .base_tile = tile });
    }
    try testing.expectEqual(@as(usize, 0), without);
    try scene.commit();
    try testing.expect(scene.tiles.byteCount() <= trace_tiles.most_bytes);
    const answers = try support.ask(allocator, &scene, &rays, support.Wanted.nearest);
    defer allocator.free(answers);
    for (answers, 0..) |answer, number| {
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(number & 0xff)) / 255, answer.base[0], 0.01);
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(number >> 8 << 7)) / 255, answer.base[2], 0.01);
    }
}

test "trace_tiles: a copy is as large as the room for all of them lets it be, and who finds none is counted" {
    const device = try headless.sharedDevice();
    var streamed: texture_stream.Streamed = .{ .stream = undefined, .number = 0, .size_log = 0, .index = 0, .rest = undefined, .key = &.{} };
    var texture = solid(device, .{ 9, 9, 9, 255 }, .linear);
    defer letGo(&texture);
    texture.stream = &streamed;
    const Case = struct { pictures: u32, size: u32, without: usize = 0 };
    for ([_]Case{
        .{ .pictures = 1, .size = 1024 },
        .{ .pictures = 96, .size = 1024 },
        .{ .pictures = 97, .size = 512 },
        .{ .pictures = 384, .size = 512 },
        .{ .pictures = 385, .size = 256 },
        .{ .pictures = 1537, .size = 128 },
        .{ .pictures = 6144, .size = 128 },
        .{ .pictures = 6147, .size = 128, .without = 3 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var tiles: trace_tiles.Tiles = .init(allocator, device.device, device.queue, 1024);
        defer tiles.deinit();
        var without: usize = 0;
        for (0..case.pictures) |number| {
            streamed.number = number;
            without += @intFromBool(try tiles.tileOf(&texture) == trace_tiles.no_tile);
        }
        try testing.expectEqual(case.without, without);
        var buffer: [256]u8 = undefined;
        _ = log.last.take(&buffer);
        tiles.settle();
        try testing.expectEqual(case.size, tiles.size);
        const said = log.last.take(&buffer);
        try testing.expectEqual(case.without > 0, std.mem.indexOf(u8, said, "6144 pictures are all it keeps and 3 more found no room") != null);
        // Once.
        tiles.settle();
        try testing.expectEqualStrings("", log.last.take(&buffer));
    }
}

test "trace_tiles: a path-traced picture of a hundred things that each wear a picture stays within its memory" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(testing.io, "assets");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try files.dir.realPath(testing.io, &buffer)];
    var renderer: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    var world = World.init(allocator);
    defer world.deinit();
    for (0..100) |number| {
        const pixels: [8 * 8][4]u8 = @splat(.{ @intCast(number * 2), 90, 200, 255 });
        const bytes = try png.encodeRgba(allocator, 8, 8, std.mem.sliceAsBytes(&pixels));
        defer allocator.free(bytes);
        var name: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "assets/{d}.png", .{number});
        try files.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{ .position = math.vec3(@floatFromInt(number % 10), @floatFromInt(number / 10), -12) });
        var shown = components.MeshRenderer{};
        shown.setMesh("cube");
        shown.setMaterial(path);
        try world.setComponent(entity, components.MeshRenderer, shown);
    }
    const view: world_renderer.EntityCamera = .lookingAt(math.vec3(5, 5, 4), math.vec3(5, 5, -12));
    renderer.path_traced = .{ .samples = 1, .part = .start };
    defer renderer.path_traced = null;
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), 32, 32, 0, null));
    defer renderer.bounced.dropJob();
    const tiles = &renderer.bounced.job.?.collector.scene.tiles;
    try testing.expectEqual(@as(usize, 100), tiles.count());
    try testing.expect(tiles.byteCount() <= trace_tiles.most_bytes);
}

test "trace_tiles: a tile is a place of its own in the array" {
    var tiles: trace_tiles.Tiles = .init(allocator, undefined, undefined, 64);
    defer tiles.deinit();
    try testing.expectEqual(@as(u32, 16), tiles.across());
    try testing.expectEqual([3]u32{ 0, 0, 0 }, tiles.placeOf(0));
    try testing.expectEqual([3]u32{ 960, 960, 0 }, tiles.placeOf(255));
    try testing.expectEqual([3]u32{ 64, 0, 1 }, tiles.placeOf(257));
    try testing.expectEqual(trace_tiles.no_tile, try tiles.tileOf(null));
}
