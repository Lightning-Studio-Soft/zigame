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

test "a picture where nothing casts a shadow names nobody for one" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident);
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional });
    const floor = try place(&world, "Floor", "plane", "white", .{ 0, -1, 0 });
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 1, 6, 1 }, .{ 0, 0, 0, 1 });
    // A window pane lets the light through, and names nobody either.
    for ([_]bool{ true, false, false }, [_]bool{ true, false, true }, [_]f32{ 0, 0, 1 }) |casts, told, transmission| {
        world.getComponentMut(floor, components.MeshRenderer).?.cast_shadows = told;
        try world.setComponent(floor, components.MaterialComponent, .{ .transmission = transmission });
        testing.allocator.free(try headless.renderToPixels(testing.allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null));
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const picture = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width, .height = height });
        try testing.expectEqual(if (casts) @as(u64, 2) else 0, picture.casting_triangles);
        if (casts) try testing.expectEqualStrings("Floor", picture.caster.?.name) else try testing.expectEqual(null, picture.caster);
    }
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

test "a texture of which only a part is here is told with the size that is" {
    var yard = try @import("texture_stream_render_tests.zig").Yard.init();
    defer yard.deinit();
    yard.streamIn(4);
    testing.allocator.free(try yard.shot());
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const picture = try frame_costs.collect(&yard.renderer, arena_state.allocator(), &yard.world, .{ .camera = yard.camera.camera(), .width = yard.size[0], .height = yard.size[1] });
    try testing.expectEqual(4, picture.textures.len);
    var parts: usize = 0;
    for (picture.textures) |*texture| {
        const assets = &yard.renderer.assets;
        const held = (assets.color_maps.get(texture.path) orelse assets.normal_maps.get(texture.path).?).?;
        try testing.expectEqual([2]u32{ 512, 512 }, [2]u32{ texture.width, texture.height });
        try testing.expectEqual(held.byteCount(), texture.bytes);
        const side = @as(u32, 512) >> @intCast(held.top);
        try testing.expectEqual(if (side == 512) null else [2]u32{ side, side }, texture.here);
        parts += @intFromBool(texture.here != null);
    }
    try testing.expect(parts != 0);
}

/// 64 pixels a side with something in every one, so that heights have slopes.
fn writePicture(folder: std.Io.Dir, path: []const u8) !void {
    const png = @import("../image/png.zig");
    var pixels: [64 * 64 * 4]u8 = undefined;
    for (&pixels, 0..) |*byte, index| byte.* = if (index % 4 == 3) 255 else @truncate(index / 4 * 37);
    const bytes = try png.encodeRgba(testing.allocator, 64, 64, &pixels);
    defer testing.allocator.free(bytes);
    try folder.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

test "what a picture's surfaces have beyond their maps is told, with its pictures and whether a file says it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "assets/materials");
    for ([_][]const u8{ "assets/heights.png", "assets/grain.png", "assets/painted.png" }) |path| try writePicture(tmp.dir, path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/materials/cobbles.json", .data = "{\"height_texture\":\"assets/heights.png\",\"depth\":0.1}" });

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try place(&world, "Plain", "cube", "red", .{ -3, 0, 0 });
    // One by its own Material, one by the file.
    const own = try place(&world, "Wall", "cube", "white", .{ -1.5, 0, 0 });
    var deep = components.MaterialComponent{ .depth = 0.1, .detail_scale = 4 };
    deep.setHeightTexture("assets/heights.png");
    deep.setDetailNormalTexture("assets/grain.png");
    try world.setComponent(own, components.MaterialComponent, deep);
    _ = try place(&world, "Path 1", "plane", "assets/materials/cobbles.json", .{ 0, -1, 0 });
    _ = try place(&world, "Path 2", "plane", "assets/materials/cobbles.json", .{ 1, -1, 0 });
    // Of two alike one is worn, and one of the street's wears what the street does.
    var wear = components.SurfaceWear{ .dirt = 0.5 };
    wear.setMaskTexture("assets/painted.png");
    _ = try place(&world, "Barrel 1", "cylinder", "white", .{ 1.5, 0, 0 });
    const worn = try place(&world, "Barrel 2", "cylinder", "white", .{ 2.5, 0, 0 });
    try world.setComponent(worn, components.SurfaceWear, wear);
    const street = try world.createNamedEntity("Street");
    try world.setComponent(street, Transform, Transform.ident);
    try world.setComponent(street, components.SurfaceWear, .{ .snow = 0.4 });
    const lamp = try place(&world, "Post", "cone", "white", .{ 0, 1, 0 });
    try world.setParent(lamp, street);
    // A clean one has nothing on it, whatever its street has.
    const clean = try place(&world, "Sign", "torus", "white", .{ 0, 2, 0 });
    try world.setParent(clean, street);
    try world.setComponent(clean, components.SurfaceWear, .{});
    // With no heights there is no depth.
    const flat = try place(&world, "Flat", "sphere", "white", .{ 3, 0, 0 });
    try world.setComponent(flat, components.MaterialComponent, .{ .depth = 0.1 });

    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 1, 8, 1 }, .{ 0, 0, 0, 1 });
    testing.allocator.free(try headless.renderToPixels(testing.allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const picture = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width, .height = height });

    const Told = struct { name: []const u8, deep: bool = false, worn: bool = false, of_file: bool = false };
    for (&[_]Told{
        .{ .name = "Plain" },
        .{ .name = "Wall", .deep = true },
        .{ .name = "Path", .deep = true, .of_file = true },
        .{ .name = "Barrel", .worn = true },
        .{ .name = "Post", .worn = true },
        .{ .name = "Sign" },
        .{ .name = "Flat" },
    }) |*told| {
        errdefer std.debug.print("{s}\n", .{told.name});
        const row = try find(&picture, told.name);
        try testing.expectEqual(told.*, Told{ .name = told.name, .deep = row.deep, .worn = row.worn, .of_file = row.of_file });
    }
    // Each of their pictures says who wears it.
    const Wears = struct { []const u8, []const u8, u32 };
    for ([_]Wears{ .{ "assets/heights.png", "Wall", 3 }, .{ "assets/grain.png", "Wall", 1 }, .{ "assets/painted.png", "Barrel 2", 1 } }) |one| {
        errdefer std.debug.print("{s}\n", .{one[0]});
        const texture = for (picture.textures) |*texture| {
            if (std.mem.eql(u8, texture.path, one[0])) break texture;
        } else return error.NotInTheReport;
        try testing.expectEqualStrings(one[1], texture.who.name);
        try testing.expectEqual(one[2], texture.who.copies);
        try testing.expect(texture.drawn_px > 0);
    }

    // The snow has gone since the frame, and nobody asks for where it was.
    world.removeComponent(street, components.SurfaceWear);
    const after = try frame_costs.collect(&renderer, arena_state.allocator(), &world, .{ .camera = camera.camera(), .width = width, .height = height });
    try testing.expect(!(try find(&after, "Post")).worn);
}

test "a picture's Decals are told by their names, with what is drawn a second time under them" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try place(&world, "Crate", "cube", "white", .{ 0, 0, 0 });
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(testing.allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 6, 1 }, .{ 0, 0, 0, 1 });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Look = struct {
        fn at(self: *world_renderer.WorldRenderer, arena: std.mem.Allocator, of: *World, eye: *world_renderer.EntityCamera) !report.Picture {
            const shared = try headless.sharedDevice();
            testing.allocator.free(try headless.renderToPixels(testing.allocator, self, shared.instance, of, eye.camera(), width, height, 0, null));
            return frame_costs.collect(self, arena, of, .{ .camera = eye.camera(), .width = width, .height = height });
        }
    };
    const stains = [_]components.Decal{
        .{ .size = .{ 1, 1, 2, 0 } },
        // Too far off to be seen, and behind the camera.
        .{ .size = .{ 1, 1, 2, 0 }, .fade_distance = 2 },
        .{ .size = .{ 1, 1, 2, 0 } },
    };
    for (stains, [_][]const u8{ "Stain 1", "Stain 2", "Stain 3" }, [_]f32{ 0, 0, 40 }) |decal, name, away| {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, Transform.ident.translate(.{ 0, 0, away, 0 }));
        try world.setComponent(entity, components.Decal, decal);
    }
    // With no light on it, a Decal needs to know nothing of what lies there.
    const plain = try Look.at(&renderer, arena_state.allocator(), &world, &camera);
    try testing.expectEqual(1, plain.decals.len);
    try testing.expectEqualStrings("Stain 1", plain.decals[0].who.name);
    try testing.expectEqual(1, plain.decals[0].who.copies);
    try testing.expectEqual(0, plain.decals[0].lit);
    try testing.expect(plain.decals[0].pixels > 200 and plain.decals[0].pixels < width * height / 2);
    try testing.expectEqual(0, plain.under_decals);

    const Named = struct { []const u8, components.Decal };
    for ([_]Named{
        .{ "Puddle 1", .{ .size = .{ 1, 1, 2, 0 }, .lit = true } },
        .{ "Puddle 2", .{ .size = .{ 1, 1, 2, 0 } } },
        .{ "Label", .{ .size = .{ 1, 1, 2, 0 }, .only_parent = true } },
    }) |one| {
        const entity = try world.createNamedEntity(one[0]);
        try world.setComponent(entity, Transform, Transform.ident);
        try world.setComponent(entity, components.Decal, one[1]);
        if (one[1].only_parent) try world.setParent(entity, world.entitiesWith(components.MeshRenderer)[0]);
    }
    const lit = try Look.at(&renderer, arena_state.allocator(), &world, &camera);
    try testing.expectEqual(3, lit.decals.len);
    const puddles = &lit.decals[1];
    try testing.expectEqualStrings("Puddle", puddles.who.name);
    try testing.expectEqual(2, puddles.who.copies);
    try testing.expectEqual(1, puddles.lit);
    try testing.expectEqual(0, puddles.only_parent);
    try testing.expectEqual(2 * plain.decals[0].pixels, puddles.pixels);
    try testing.expectEqualStrings("Label", lit.decals[2].who.name);
    try testing.expectEqual(1, lit.decals[2].only_parent);
    // The crate, once more.
    try testing.expectEqual(12, lit.under_decals);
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
