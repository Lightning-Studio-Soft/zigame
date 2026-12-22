//! **Worlds drawn with streamed textures** (docs/ASSETS.md → "Streamed
//! textures"): with only the levels it shows in memory, a picture is the one
//! drawn with all of them, whoever draws it. The pictures are noise, so a level
//! too coarse by one shows at once, and keep their texels, so nothing else does.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const texture_stream = @import("texture_stream.zig");
const world_renderer = @import("world_renderer.zig");
const material_tests = @import("gltf_material_render_tests.zig");
const png = @import("../image/png.zig");
const cooked = @import("../assets/cooked.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const Texture = @import("../assets/texture.zig").Texture;
const AssetCache = @import("../assets/cache.zig").AssetCache;
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Transform = @import("../math/transform.zig").Transform;
const height_map = @import("../terrain/height_map.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

const side = 512;
const width = 400;
const height = 240;

fn noise(seed: u64, normals: bool, rgba: []u8) void {
    var random = std.Random.DefaultPrng.init(seed);
    for (std.mem.bytesAsSlice([4]u8, rgba)) |*texel| {
        const value = random.random().int(u8);
        texel.* = if (normals)
            .{ 128 -| value / 6 + 20, 128 -| random.random().int(u8) / 6 + 20, 240, 255 }
        else
            .{ value, value / 2 + 60, 255 - value, 255 };
    }
}

fn writePicture(folder: std.Io.Dir, name: []const u8, seed: u64, normals: bool) !void {
    const rgba = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(rgba);
    noise(seed, normals, rgba);
    const bytes = try png.encodeRgba(allocator, side, side, rgba);
    defer allocator.free(bytes);
    var buffer: [64]u8 = undefined;
    try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/{s}.png", .{name}), .data = bytes });
    try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/{s}.png.import.json", .{name}), .data = "{\"compress\": false}" });
}

/// A floor to the horizon, a wall in front of the camera and one far away,
/// each with pictures of its own.
const Yard = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    renderer: world_renderer.WorldRenderer,
    world: World,
    settings: rendering_settings.Settings = .{},
    /// Pixels of a picture across and down.
    size: [2]u32 = .{ width, height },
    camera: world_renderer.EntityCamera = .{ .pos = .{ 0, 1.6, 0, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 1, .near = 0.05, .far = 500 },

    fn init() !Yard {
        const shared = try headless.sharedDevice();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "assets");
        for ([_][]const u8{ "floor", "near", "far", "bumps" }, 0..) |name, index| try writePicture(tmp.dir, name, index + 1, index == 3);
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(root);
        var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
        errdefer renderer.deinit();
        renderer.setAssetRoot(root);

        var world = World.init(allocator);
        errdefer world.deinit();
        try hang(&world, "Floor", "plane", "assets/floor.png", "", .{ 20, 20 }, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(60, 1, 60) });
        try hang(&world, "Near", "cube", "assets/near.png", "assets/bumps.png", .{ 1, 1 }, .{ .position = math.vec3(-0.6, 1.4, -2.6), .scale = math.vec3(1.6, 2.4, 0.3) });
        try hang(&world, "Far", "cube", "assets/far.png", "", .{ 1, 1 }, .{ .position = math.vec3(9, 3, -28), .scale = math.vec3(5, 5, 1) });
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .rotation = .{ -0.3, 0.3, 0.1, 0.9 } });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional });
        return .{ .tmp = tmp, .root = root, .renderer = renderer, .world = world };
    }

    fn hang(world: *World, name: []const u8, mesh_name: []const u8, picture: []const u8, bumps: []const u8, tiles: [2]f32, at: Transform) !void {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, at);
        var mesh = components.MeshRenderer{};
        mesh.setMesh(mesh_name);
        try world.setComponent(entity, components.MeshRenderer, mesh);
        var material = components.MaterialComponent{ .roughness = 0.7, .uv_scale = .{ tiles[0], tiles[1], 0, 0 } };
        material.setBaseColorTexture(picture);
        if (bumps.len > 0) material.setNormalTexture(bumps);
        try world.setComponent(entity, components.MaterialComponent, material);
    }

    fn deinit(self: *Yard) void {
        self.world.deinit();
        self.renderer.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn shot(self: *Yard) ![]u8 {
        const shared = try headless.sharedDevice();
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, shared.instance, &self.world, self.camera.camera(), self.size[0], self.size[1], 0, null, self.settings);
    }

    /// One frame of a host that never waits.
    fn frame(self: *Yard, target: *const world_renderer.ColorTarget) !void {
        try self.renderer.renderWithSettings(&self.world, self.camera.camera(), target, 0, self.settings);
    }

    /// The picture with every texel of every level in memory.
    fn exact(self: *Yard) ![]u8 {
        self.renderer.assets.clear();
        self.renderer.assets.setTextures(.exact);
        return self.shot();
    }

    /// Stream from now on, within so many megabytes, as `project.json` says it.
    fn streamIn(self: *Yard, megabytes: u32) void {
        self.renderer.assets.clear();
        self.renderer.assets.setTextures(.cook);
        self.settings.textures = .{ .budget_mb = megabytes };
    }

    fn color(self: *Yard, comptime name: []const u8) *const Texture {
        return self.renderer.assets.color_maps.get("assets/" ++ name ++ ".png").?.?;
    }

    /// Frames of a host that never waits, until every texture shows what is
    /// asked of it.
    fn frames(self: *Yard, target: *const world_renderer.ColorTarget) !void {
        var sharp: usize = 0;
        for (0..4000) |_| {
            try self.frame(target);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            const assets = &self.renderer.assets;
            const stream = assets.stream orelse continue;
            // One that just landed was not asked for anything yet.
            sharp = if (assets.pendingCount() == 0 and stream.known > 2 and stream.flying.items.len == 0 and stream.numbers().blurred == 0) sharp + 1 else 0;
            if (sharp > 3) return;
        }
        return error.NeverSharp;
    }
};

const mb = 1024 * 1024;

fn expectAtMost(most: u64, found: u64) !void {
    if (found <= most) return;
    std.debug.print("expected at most {d} bytes, found {d}\n", .{ most, found });
    return error.TestExpectedLess;
}

/// What a stream holds, for a test that failed.
fn say(assets: *const AssetCache) void {
    const stream = assets.stream orelse return std.debug.print("nothing is streamed\n", .{});
    std.debug.print("{any}\n", .{stream.numbers()});
    for (stream.records.items, stream.items.items, stream.first.items) |record, *item, first| {
        std.debug.print("  {s}: from {?d}, asked {d}, planned {d}, smallest {d}, covers {d}\n", .{ record.key, if (record.texture) |held| held.top else null, item.need, first, item.last, item.cover });
    }
}

test "streamed textures: a picture drawn with only the levels it shows is the one drawn with all of them, from anywhere" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const places = [_]struct { eye: [3]f32, forward: [3]f32 }{
        .{ .eye = .{ 0, 1.6, 0 }, .forward = .{ 0, 0, -1 } },
        .{ .eye = .{ 0.4, 0.3, 1 }, .forward = .{ -0.3, -0.2, -0.93 } },
        .{ .eye = .{ 6, 2, -20 }, .forward = .{ 0.35, 0.1, -0.93 } },
        .{ .eye = .{ -9, 12, 9 }, .forward = .{ 0.5, -0.5, -0.7 } },
    };
    var pictures: [places.len][]u8 = undefined;
    for (places, &pictures) |place, *picture| {
        yard.camera.pos = .{ place.eye[0], place.eye[1], place.eye[2], 0 };
        yard.camera.forward = .{ place.forward[0], place.forward[1], place.forward[2], 0 };
        picture.* = try yard.exact();
    }
    defer for (pictures) |picture| allocator.free(picture);
    const whole = yard.renderer.gpuMemory().textures;
    try std.testing.expect(whole > 5 * mb);

    // Less than all of it takes, so only what is asked for is loaded.
    yard.streamIn(4);
    var least: u64 = std.math.maxInt(u64);
    for (places, pictures) |place, wanted| {
        yard.camera.pos = .{ place.eye[0], place.eye[1], place.eye[2], 0 };
        yard.camera.forward = .{ place.forward[0], place.forward[1], place.forward[2], 0 };
        const seen = try yard.shot();
        defer allocator.free(seen);
        // What the last place needed is remembered for a while.
        for (0..texture_stream.patience) |_| allocator.free(try yard.shot());
        const numbers = yard.renderer.assets.stream.?.numbers();
        try std.testing.expectEqual(@as(u64, 0), numbers.short);
        try std.testing.expect(numbers.held <= 4 * mb);
        const use = yard.renderer.frameStats().textures;
        try std.testing.expectEqual(numbers.held, use.held_bytes);
        try std.testing.expect(use.streaming and use.blocks == .bc and use.streamed == 4 and use.budget_bytes == 4 * mb);
        least = @min(least, numbers.wanted);
        try reference_picture.expectSame(wanted, seen);
    }
    try std.testing.expect(least < whole / 3);
}

test "streamed textures: maps laid larger far off, in patches, in metres and with a detail are loaded as far as that shows" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    for (yard.world.entitiesWith(components.MaterialComponent)) |entity| {
        const material = yard.world.getComponentMut(entity, components.MaterialComponent).?;
        const placed = yard.world.getComponentMut(entity, Transform).?;
        const name = yard.world.getName(entity).?;
        if (std.mem.eql(u8, name, "Floor")) {
            material.far_scale = 4;
            material.tiling = .scattered;
        } else if (std.mem.eql(u8, name, "Near")) {
            // A box of 40 cm with a quarter of a repeat a metre: a tenth of
            // what its own layout has.
            material.mapping = .object;
            material.uv_scale = .{ 0.25, 0.25, 0, 0 };
            material.setNormalTexture("");
            material.setDetailNormalTexture("assets/bumps.png");
            material.detail_scale = 2;
            placed.* = .{ .position = math.vec3(-0.5, 1.4, -1.6), .scale = math.vec3(0.4, 0.4, 0.4) };
        } else {
            material.mapping = .world;
            material.far_scale = 3;
        }
    }
    const places = [_]struct { eye: [3]f32, forward: [3]f32, size: [2]u32 = .{ width, height } }{
        .{ .eye = .{ 0, 1.6, 0 }, .forward = .{ 0, 0, -1 } },
        .{ .eye = .{ 6, 2, -20 }, .forward = .{ 0.35, 0.1, -0.93 } },
        .{ .eye = .{ -9, 12, 9 }, .forward = .{ 0.5, -0.5, -0.7 } },
        // So far over the floor that all of it is laid larger, in a picture
        // large enough to show more of it than the levels a texture always has.
        .{ .eye = .{ 0, 330, 20 }, .forward = .{ 0, -0.99, -0.14 }, .size = .{ 1280, 1280 } },
    };
    var pictures: [places.len][]u8 = undefined;
    for (places, &pictures) |place, *picture| {
        yard.size = place.size;
        yard.camera.pos = .{ place.eye[0], place.eye[1], place.eye[2], 0 };
        yard.camera.forward = .{ place.forward[0], place.forward[1], place.forward[2], 0 };
        picture.* = try yard.exact();
    }
    defer for (pictures) |picture| allocator.free(picture);
    const whole = yard.renderer.gpuMemory().textures;

    var least: u64 = std.math.maxInt(u64);
    for (places, pictures) |place, wanted| {
        yard.camera.pos = .{ place.eye[0], place.eye[1], place.eye[2], 0 };
        yard.camera.forward = .{ place.forward[0], place.forward[1], place.forward[2], 0 };
        // From nothing: a picture loads the levels that were asked for and no
        // others, which one that was elsewhere before may still have.
        yard.size = place.size;
        yard.streamIn(5);
        const seen = try yard.shot();
        defer allocator.free(seen);
        const numbers = yard.renderer.assets.stream.?.numbers();
        try std.testing.expectEqual(@as(u64, 0), numbers.short);
        least = @min(least, numbers.wanted);
        try reference_picture.expectSame(wanted, seen);
    }
    try std.testing.expect(least < whole * 2 / 3);
}

test "streamed textures: a lit decal's maps are loaded as far as it shows them, from the first picture on" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    // The picture of the block far away is the decal's here, and the wall is
    // where the block was: all four whole are still too much.
    var wall: ?u32 = null;
    var block: ?u32 = null;
    for (yard.world.entitiesWith(components.MaterialComponent)) |entity| {
        const name = yard.world.getName(entity).?;
        if (std.mem.eql(u8, name, "Near")) wall = entity;
        if (std.mem.eql(u8, name, "Far")) block = entity;
    }
    yard.world.getComponentMut(wall.?, Transform).?.* = yard.world.getComponent(block.?, Transform).?.*;
    yard.world.destroyEntity(block.?);
    const mark = try yard.world.createNamedEntity("Mark");
    try yard.world.setComponent(mark, Transform, .{ .position = math.vec3(0.5, 0, -2.2) });
    try yard.world.setComponent(mark, components.Decal, .{ .lit = true, .size = math.vec3(1.6, 0.4, 1.6) });
    var look = components.MaterialComponent{ .roughness = 0.5 };
    look.setBaseColorTexture("assets/far.png");
    look.setNormalTexture("assets/bumps.png");
    try yard.world.setComponent(mark, components.MaterialComponent, look);

    // From right over it, and from so far off that it is a speck.
    const places = [_]struct { eye: [3]f32, forward: [3]f32 }{
        .{ .eye = .{ 0.4, 0.5, -1.5 }, .forward = .{ 0, -0.55, -0.83 } },
        .{ .eye = .{ -9, 12, 9 }, .forward = .{ 0.5, -0.5, -0.7 } },
    };
    var asked: [places.len]u32 = undefined;
    for (places, &asked) |place, *level| {
        yard.camera.pos = .{ place.eye[0], place.eye[1], place.eye[2], 0 };
        yard.camera.forward = .{ place.forward[0], place.forward[1], place.forward[2], 0 };
        const wanted = try yard.exact();
        defer allocator.free(wanted);
        yard.streamIn(5);
        const seen = try yard.shot();
        defer allocator.free(seen);
        try reference_picture.expectSame(wanted, seen);
        const stream = yard.renderer.assets.stream.?;
        try std.testing.expectEqual(@as(u64, 0), stream.numbers().short);
        level.* = for (stream.records.items, stream.items.items) |record, *item| {
            if (std.mem.indexOf(u8, record.key, "far.png") != null) break item.need;
        } else unreachable;
    }
    try std.testing.expectEqual(@as(u32, 0), asked[0]);
    try std.testing.expect(asked[1] >= 2);
}

test "streamed textures: a host that never waits is sharp after some frames, and a picture taken of it at any moment is right" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const exact = try yard.exact();
    defer allocator.free(exact);
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();

    yard.streamIn(4);
    // Everything is kept from an earlier run.
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    yard.renderer.assets.setTextures(.kept);
    yard.renderer.assets.clear();
    try yard.frames(&target);
    const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
    defer allocator.free(live);
    try reference_picture.expectSame(exact, live);
    // Which of them is whole hangs on which came first; all of them have no room.
    var whole = true;
    for (yard.renderer.assets.stream.?.records.items) |record| whole = whole and record.texture.?.top == 0;
    try std.testing.expect(!whole);

    // A picture taken while nothing is loaded yet waits for what it shows.
    yard.renderer.assets.clear();
    try yard.frame(&target);
    const at_once = try yard.shot();
    defer allocator.free(at_once);
    try reference_picture.expectSame(exact, at_once);
    const stats = yard.renderer.frameStats();
    // It was collected more than once; what it counts is one frame.
    const again = try yard.shot();
    defer allocator.free(again);
    try std.testing.expectEqual(yard.renderer.frameStats().draw_calls, stats.draw_calls);
    try std.testing.expectEqual(yard.renderer.frameStats().instances, stats.instances);
}

test "streamed textures: a file that changes, or was spoiled on the disk, loads again and nothing is blurred meanwhile" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    yard.streamIn(4);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    try yard.frames(&target);
    const sharp = yard.color("near").side();
    try std.testing.expect(sharp > 128);

    try writePicture(yard.tmp.dir, "near", 99, false);
    yard.renderer.assets.invalidate("assets/near.png");
    const landed = yard.renderer.assets.landed;
    while (yard.renderer.assets.landed == landed) {
        try yard.frame(&target);
        try std.testing.expect(yard.color("near").side() >= sharp);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(yard.color("near").side() >= sharp);
    try yard.frames(&target);

    // Its largest levels are changed behind the engine's back, and wanted again.
    const exact_again = blk: {
        var other = try Yard.init();
        defer other.deinit();
        try writePicture(other.tmp.dir, "near", 99, false);
        break :blk try other.exact();
    };
    defer allocator.free(exact_again);
    yard.renderer.assets.clear();
    const path = try std.fmt.allocPrint(allocator, cooked.folder ++ "/{s}", .{&(blk: {
        allocator.free(try yard.shot());
        break :blk yard.color("near").stream.?.rest.key;
    })});
    defer allocator.free(path);
    yard.renderer.assets.clear();
    {
        const file = try yard.tmp.dir.openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "spoiled", (try file.stat(io)).size - 300_000);
    }
    const mended = try yard.shot();
    defer allocator.free(mended);
    try reference_picture.expectSame(exact_again, mended);
}

test "streamed textures: pictures nobody compressed yet stay within what there is, sharp where they are seen, and go on from their files once they have them" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const assets = &yard.renderer.assets;
    const places = [_][3]f32{ .{ 0, 1.6, 0 }, .{ 7, 2.4, -22 }, .{ 0, 1.6, 0 } };
    var exact: [places.len][]u8 = undefined;
    for (places, &exact) |eye, *picture| {
        yard.camera.pos = .{ eye[0], eye[1], eye[2], 0 };
        picture.* = try yard.exact();
    }
    defer for (exact) |picture| allocator.free(picture);
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();

    // A host that draws live and cannot make them: a Debug build's.
    yard.renderer.setAssetLoading(.background);
    yard.streamIn(4);
    assets.setTextures(.kept);
    for (places, exact) |eye, wanted| {
        yard.camera.pos = .{ eye[0], eye[1], eye[2], 0 };
        try yard.frames(&target);
        try expectAtMost(4 * mb, assets.textureBytes());
        const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
        defer allocator.free(live);
        try reference_picture.expectSame(wanted, live);
        for (assets.stream.?.records.items) |record| try std.testing.expect(record.loose);
    }
    // One of them is seen from close by and again from far, and a picture taken
    // the moment the camera is back waits for it to load.
    for (0..texture_stream.patience * 2) |_| {
        yard.camera.pos = .{ 7, 2.4, -22, 0 };
        try yard.frame(&target);
    }
    yard.camera.pos = .{ 0, 1.6, 0, 0 };
    const at_once = try yard.shot();
    defer allocator.free(at_once);
    try reference_picture.expectSame(exact[0], at_once);

    // One that can: each goes on from its file once that is there.
    assets.cooks = true;
    assets.clear();
    for (0..4000) |_| {
        try yard.frame(&target);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        const stream = assets.stream orelse continue;
        if (stream.records.items.len == 4) for (stream.records.items) |record| {
            if (record.loose) break;
        } else break;
    } else return error.NeverMade;
    try yard.frames(&target);
    try expectAtMost(4 * mb, assets.textureBytes());
    const made = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
    defer allocator.free(made);
    try reference_picture.expectSame(exact[0], made);
}

test "streamed textures: a still picture has every texel its files have, or, where there is no room for them, the levels it shows" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const assets = &yard.renderer.assets;
    const exact = try yard.exact();
    defer allocator.free(exact);
    try std.testing.expect(assets.stream == null and assets.textureBytes() > 5 * mb);
    assets.clear();
    yard.settings.textures = .{ .budget_mb = 4 };
    const seen = try yard.shot();
    defer allocator.free(seen);
    try reference_picture.expectSame(exact, seen);
    try expectAtMost(4 * mb, assets.textureBytes());
    // Another project starts as this one did, and one that asks for it whole
    // has it whole.
    try assets.setRoot(yard.root);
    yard.settings.textures = .{ .budget_mb = 4, .streaming = false };
    const whole = try yard.shot();
    defer allocator.free(whole);
    try reference_picture.expectSame(exact, whole);
    try std.testing.expect(assets.stream == null and assets.textureBytes() > 5 * mb);
}

test "streamed textures: a model's own pictures stream too, by how its mesh lays them out" {
    var stage: material_tests.Stage = undefined;
    try stage.init();
    defer stage.deinit();
    errdefer say(&stage.renderer.assets);
    stage.sun = 2;
    const rgba = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(rgba);
    noise(5, false, rgba);
    // The whole picture on 74 pixels of the screen, and under half of it on the
    // same through the second layout: that one needs the larger level.
    const spec = material_fixture.Spec{
        .uv1 = .{ .{ 0, 0.41 }, .{ 0.41, 0.41 }, .{ 0.41, 0 }, .{ 0, 0 } },
        .pictures = &.{.{ .width = side, .height = side, .rgba = rgba }},
        .materials = "{\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0,\"texCoord\":1},\"metallicFactor\":0},\"emissiveFactor\":[0.2,0.2,0.2],\"emissiveTexture\":{\"index\":0}}",
    };
    var shots: [2]material_tests.Shot = undefined;
    stage.settings.textures = .{ .budget_mb = 1 };
    for ([_]texture_cook.Mode{ .exact, .cook }, &shots) |mode, *shot| {
        var name: [64]u8 = undefined;
        try stage.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "assets/model{d}.glb.import.json", .{stage.models}), .data = "{\"compress\": false}" });
        stage.renderer.assets.clear();
        stage.renderer.assets.setTextures(mode);
        shot.* = try stage.draw(spec, null);
    }
    defer for (shots) |shot| shot.deinit();
    try reference_picture.expectSame(shots[0].pixels, shots[1].pixels);
    const stream = stage.renderer.assets.stream.?;
    try std.testing.expectEqual(@as(usize, 1), stream.numbers().textures);
    const model = stage.renderer.assets.meshes.get("assets/model1.glb").?.?;
    const held = &model.textures[0].?;
    try std.testing.expectEqual(@as(u8, 1), held.top);
    try std.testing.expect(held.stream != null);
    // The layout the base colour reads comes first: a fifth of a picture a
    // metre, down to the quarter level it is kept in, then half a picture.
    try std.testing.expectApproxEqAbs(@as(f32, 0.19), model.buffers[0].uv_density[0], 0.02);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), model.buffers[0].uv_density[1], 0.01);
}

test "streamed textures: the ground's own copies are made again when the levels they are made from arrive" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const samples = try allocator.alloc(u16, 65 * 65);
    for (samples, 0..) |*sample, index| sample.* = @intCast(index % 65 * 200);
    var map = try height_map.HeightMap.init(allocator, 65, samples);
    defer map.deinit();
    const land = try yard.world.createNamedEntity("Land");
    try yard.world.setComponent(land, Transform, .{ .position = math.vec3(0, 0.2, 0) });
    var terrain = components.Terrain{ .size = 64, .height = 4 };
    terrain.setHeightmap("land.r16");
    try yard.world.setComponent(land, components.Terrain, terrain);
    try yard.world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
    var set = components.TerrainMaterials{};
    var row = components.GroundMaterial{ .tile = 3 };
    row.setMaterial("assets/far.png");
    _ = set.add(row);
    try yard.world.setComponent(land, components.TerrainMaterials, set);

    const exact = try yard.exact();
    defer allocator.free(exact);
    yard.streamIn(4);
    const streamed = try yard.shot();
    defer allocator.free(streamed);
    try reference_picture.expectSame(exact, streamed);
    try std.testing.expectEqual(@as(u8, 0), yard.color("far").top);

    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    yard.renderer.setAssetLoading(.background);
    yard.renderer.assets.clear();
    try yard.frames(&target);
    // One more: the ground is built at the start of the frame after.
    try yard.frame(&target);
    const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
    defer allocator.free(live);
    try reference_picture.expectSame(exact, live);
}

test "streamed textures: whoever binds a picture without saying how near it is gets every level of it" {
    var yard = try Yard.init();
    defer yard.deinit();
    yard.streamIn(4);
    allocator.free(try yard.shot());
    const far = yard.color("far");
    try std.testing.expect(far.top > 0);
    const assets = &yard.renderer.assets;
    for (0..4000) |_| {
        assets.stream.?.begin();
        _ = assets.materialGroup(.{ .base_color = far }, .linear);
        assets.pump();
        if (far.top == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.NeverWhole;
}
