//! What a picture was made of (docs/TESTING.md → "Why is it slow?"), from a
//! real frame: who is behind each row, and how much of the picture is theirs.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const frame_costs = @import("frame_costs.zig");
const report = @import("../harness/frame_report.zig");
const components = @import("../components/mod.zig");
const Settings = @import("../project/rendering_settings.zig").Settings;
const WorkClock = @import("../harness/work_clock.zig").WorkClock;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const width = 128;
const height = 128;

fn place(world: *World, name: []const u8, mesh: []const u8, material: []const u8, position: [3]f32) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident.translate(.{ position[0], position[1], position[2], 0 }));
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

fn find(picture: *const report.Picture, name: []const u8) !*const report.Drawn {
    for (picture.drawn) |*drawn| if (std.mem.eql(u8, drawn.who.name, name)) return drawn;
    return error.NotInTheReport;
}

test "a picture's models are told by mesh and material, with their copies, triangles and room" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const first = try place(&world, "Statue 1", "sphere", "gold", .{ -1, 0, 0 });
    _ = try place(&world, "Statue 2", "sphere", "gold", .{ 1, 0, 0 });
    // Behind the camera: not in the picture, though its shadow could be.
    _ = try place(&world, "Statue 3", "sphere", "gold", .{ 0, 0, 40 });
    const wall = try place(&world, "Wall 7", "cube", "white", .{ 0, 0, -3 });
    try world.setComponent(wall, Transform, Transform.ident.translate(.{ 0, 0, -3, 0 }).withScale(20));
    const hidden = try place(&world, "Hidden", "torus", "gold", .{ 0, 1, 0 });
    world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;
    const pane = try place(&world, "Pane", "plane", "white", .{ 0, 0, 1 });
    try world.setComponent(pane, components.MaterialComponent, .{ .alpha = 0.5 });
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(.{ 0, 2, 0, 0 }));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .range = 25 });
    const street = [2]Entity{ try world.createNamedEntity("Street 1"), try world.createNamedEntity("Street 2") };
    for (street) |entity| try world.setComponent(entity, components.LightComponent, .{ .kind = .spot, .range = 10 });
    const out = try world.createNamedEntity("Lamp that is out");
    try world.setComponent(out, components.LightComponent, .{ .kind = .point, .intensity = 0 });

    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    const eye = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 6, 1 }, .{ 0, 0, 0, 1 });
    var camera = eye;
    const pixels = try headless.renderToPixels(testing.allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    testing.allocator.free(pixels);
    const culled = renderer.cull_stats;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const picture = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width, .height = height });

    const statues = try find(&picture, "Statue");
    try testing.expectEqual(@as(?u32, first), statues.who.entity);
    try testing.expectEqual(3, statues.who.copies);
    try testing.expectEqual(3, statues.members.len);
    try testing.expectEqualStrings("sphere", statues.mesh);
    try testing.expectEqualStrings("gold", statues.material);
    // Two of the three are in the picture.
    const stats = renderer.frameStats();
    const wall_row = try find(&picture, "Wall 7");
    const pane_row = try find(&picture, "Pane");
    try testing.expectEqual(12, wall_row.triangles);
    try testing.expect(pane_row.see_through and !wall_row.see_through);
    try testing.expectEqual(stats.triangles, statues.triangles + wall_row.triangles + pane_row.triangles);
    // The wall fills the picture; a statue does not.
    try testing.expectEqual(width * height, wall_row.pixels);
    try testing.expect(statues.pixels > 100 and statues.pixels < width * height / 2);
    try testing.expectError(error.NotInTheReport, find(&picture, "Hidden"));

    // Each shadow is drawn from every caster near enough, in view or not.
    try testing.expect(picture.casting_triangles >= statues.triangles + wall_row.triangles);
    try testing.expectEqualStrings("Statue", picture.caster.?.name);
    try testing.expectEqual(2, picture.lights.len);
    try testing.expectEqual(@as(?u32, lamp), picture.lights[0].who.entity);
    try testing.expectEqual(report.LightKind.point, picture.lights[0].kind);
    try testing.expectEqual(25, picture.lights[0].range);
    // Lights alike are one row.
    try testing.expectEqualStrings("Street", picture.lights[1].who.name);
    // Their shadows stay from one frame to the next.
    try testing.expect(picture.shadows_kept and picture.lights[0].shadow_kept and picture.lights[1].shadow_kept);
    try testing.expectEqualSlices(Entity, &street, picture.lights[1].members);
    // Asking changed nothing the frame counted.
    try testing.expectEqual(culled, renderer.cull_stats);
}

/// Of one light each, a name no other has: its number in letters, for a name
/// that ends in one is one of several.
fn letters(buffer: *[8]u8, number: usize) []const u8 {
    var left = number;
    for (buffer) |*letter| {
        letter.* = 'a' + @as(u8, @intCast(left % 26));
        left /= 26;
    }
    return buffer;
}

/// How long the lights of a world with `count` of them take to tell, the
/// quickest of a few times.
fn tellingLights(count: usize) !u64 {
    var world = World.init(testing.allocator);
    defer world.deinit();
    for (0..count) |number| {
        var name: [8]u8 = undefined;
        const lamp = try world.createNamedEntity(letters(&name, number));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = if (number % 2 == 0) .point else .spot });
    }
    var clock: WorkClock = .init(.{ .real = testing.io });
    defer clock.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var quickest: u64 = std.math.maxInt(u64);
    for (0..4) |_| {
        _ = arena.reset(.retain_capacity);
        const began = clock.clock().now();
        const told = try frame_costs.lights(arena.allocator(), &world);
        quickest = @min(quickest, @as(u64, @intCast(clock.clock().now() - began)));
        try testing.expectEqual(count, told.len);
        var name: [8]u8 = undefined;
        try testing.expectEqualStrings(letters(&name, 2), told[1].who.name);
    }
    return @max(quickest, 1);
}

test "a picture with thousands of lights of different names is told in a time that goes by their number" {
    const few = try tellingLights(500);
    const many = try tellingLights(16_000);
    errdefer std.debug.print("500 lights: {d} ns, 16,000 lights: {d} ns\n", .{ few, many });
    // 32 times as many. Each looked for among all before it, it is 1,000 times.
    try testing.expect(many / few < 200);
}

test "a picture's textures are told with who wears them and how tall they get" {
    const image = @import("../image/png.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "assets");
    const pixels = try testing.allocator.alloc(u8, 256 * 128 * 4);
    defer testing.allocator.free(pixels);
    @memset(pixels, 200);
    const bytes = try image.encodeRgba(testing.allocator, 256, 128, pixels);
    defer testing.allocator.free(bytes);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/bricks.png", .data = bytes });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/rough.png", .data = bytes });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/rough.png.import.json", .data = "{\"mipmaps\": false}" });

    var world = World.init(testing.allocator);
    defer world.deinit();
    const near = try place(&world, "Wall 1", "cube", "assets/bricks.png", .{ -1, 0, 0 });
    _ = try place(&world, "Wall 2", "cube", "assets/bricks.png", .{ 2, 0, -10 });
    const rough = try place(&world, "Floor", "cube", "white", .{ 0, -2, 0 });
    var material = components.MaterialComponent{};
    material.setBaseColorTexture("assets/rough.png");
    try world.setComponent(rough, components.MaterialComponent, material);

    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const eye = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 6, 1 }, .{ 0, 0, 0, 1 });
    var camera = eye;
    testing.allocator.free(try headless.renderToPixels(testing.allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const picture = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width, .height = height });
    try testing.expectEqual(2, picture.textures.len);
    // The larger first: the one with its mipmaps.
    const bricks = &picture.textures[0];
    try testing.expectEqualStrings("assets/bricks.png", bricks.path);
    try testing.expectEqual([2]u32{ 256, 128 }, [2]u32{ bricks.width, bricks.height });
    try testing.expect(bricks.mipmaps);
    try testing.expectEqual(@as(?u32, near), bricks.who.entity);
    try testing.expectEqualStrings("Wall", bricks.who.name);
    try testing.expectEqual(2, bricks.who.copies);
    // The near wall, a metre across at five and a half metres.
    try testing.expect(bricks.drawn_px > 15 and bricks.drawn_px < 40);
    const plain = &picture.textures[1];
    try testing.expectEqualStrings("assets/rough.png", plain.path);
    try testing.expect(!plain.mipmaps);
    try testing.expectEqualStrings("Floor", plain.who.name);
    try testing.expectEqual(256 * 128 * 4, plain.bytes);
}

test "what a picture shows covers the pixels the scene is drawn with, and is as tall as it is shown" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const wall = try place(&world, "Wall 7", "cube", "white", .{ 0, 0, -3 });
    try world.setComponent(wall, Transform, Transform.ident.translate(.{ 0, 0, -3, 0 }).withScale(20));
    _ = try place(&world, "Barrel", "cylinder", "assets/bricks.png", .{ 0.5, 0, 0 });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "assets");
    const grey: [16 * 16 * 4]u8 = @splat(200);
    const bytes = try @import("../image/png.zig").encodeRgba(testing.allocator, 16, 16, &grey);
    defer testing.allocator.free(bytes);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/bricks.png", .data = bytes });

    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 6, 1 }, .{ 0, 0, 0, 1 });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var plain: ?report.Picture = null;
    for ([_]struct { settings: Settings, side: u32 }{
        .{ .settings = .{}, .side = width },
        .{ .settings = .{ .resolution = .{} }, .side = width },
        .{ .settings = .{ .resolution = .{ .scale = 0.5 } }, .side = width / 2 },
        .{ .settings = .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } }, .side = width / 2 },
        .{ .settings = .{ .resolution = .{ .scale = 2 } }, .side = width * 2 },
    }) |case| {
        errdefer std.debug.print("\nthe scene at {d} x {d}\n", .{ case.side, case.side });
        testing.allocator.free(try headless.renderToPixelsWithSettings(testing.allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null, case.settings));
        const picture = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width, .height = height });
        const across = @as(f64, @floatFromInt(case.side)) / width;
        try testing.expectEqual(report.Scene{ .across = across, .down = across }, picture.scene);
        try testing.expectEqual(@as(u64, case.side) * case.side, (try find(&picture, "Wall 7")).pixels);
        if (plain == null) plain = picture;
        const barrel = try find(&picture, "Barrel");
        const share = @as(f64, @floatFromInt(barrel.pixels)) / @as(f64, @floatFromInt((try find(&plain.?, "Barrel")).pixels));
        try testing.expectApproxEqRel(@as(f64, @floatFromInt(case.side * case.side)) / (width * height), share, 0.05);
        // Its texture is as good as it has to be for the window.
        try testing.expectEqual(plain.?.textures[0].drawn_px, picture.textures[0].drawn_px);
        try testing.expect(picture.textures[0].drawn_px > 15);
        // A picture of another size has the same share of its pixels drawn.
        const larger = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width * 2, .height = height * 2 });
        try testing.expectEqual(picture.scene, larger.scene);
        try testing.expectEqual(@as(u64, case.side) * case.side * 4, (try find(&larger, "Wall 7")).pixels);
    }
}
