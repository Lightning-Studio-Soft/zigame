//! **Worlds drawn with streamed textures** (docs/ASSETS.md → "Streamed
//! textures"): with only the levels it shows in memory, a picture is the one
//! drawn with all of them, whoever draws it. The pictures are noise, so a level
//! too coarse by one shows at once, and keep their texels, so nothing else does.
const std = @import("std");
const headless = @import("headless.zig");
const gpu_errors = @import("gpu_errors.zig");
const Refusal = @import("texture_stream_tests.zig").Refusal;
const reference_picture = @import("reference_picture.zig");
const compare = @import("../image/compare.zig");
const texture_stream = @import("texture_stream.zig");
const world_renderer = @import("world_renderer.zig");
const material_tests = @import("gltf_material_render_tests.zig");
const png_fixture = @import("../image/png_fixture.zig");
const cooked = @import("../assets/cooked.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const Texture = @import("../assets/texture.zig").Texture;
const AssetCache = @import("../assets/cache.zig").AssetCache;
const cloth = @import("../cloth/cloth.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Looked = @import("frame_others_tests.zig").Looked;
const SlowDisk = @import("environment_async_render_tests.zig").SlowDisk;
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

/// `assets/<name>.png` in `folder`, one that no compression takes.
pub fn writePicture(folder: std.Io.Dir, name: []const u8, seed: u64, normals: bool) !void {
    const rgba = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(rgba);
    noise(seed, normals, rgba);
    const bytes = try png_fixture.encodeStored(allocator, side, side, rgba);
    defer allocator.free(bytes);
    var buffer: [64]u8 = undefined;
    try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/{s}.png", .{name}), .data = bytes });
    try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/{s}.png.import.json", .{name}), .data = "{\"compress\": false}" });
}

/// A floor to the horizon, a wall in front of the camera and one far away,
/// each with pictures of its own.
pub const Yard = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    renderer: world_renderer.WorldRenderer,
    world: World,
    settings: rendering_settings.Settings = .{},
    /// Pixels of a picture across and down.
    size: [2]u32 = .{ width, height },
    camera: world_renderer.EntityCamera = .{ .pos = .{ 0, 1.6, 0, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 1, .near = 0.05, .far = 500 },

    pub fn init() !Yard {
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

    pub fn hang(world: *World, name: []const u8, mesh_name: []const u8, picture: []const u8, bumps: []const u8, tiles: [2]f32, at: Transform) !void {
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

    pub fn deinit(self: *Yard) void {
        self.world.deinit();
        self.renderer.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn named(self: *const Yard, name: []const u8) Entity {
        for (self.world.entitiesWith(Transform)) |entity| if (std.mem.eql(u8, self.world.getName(entity) orelse continue, name)) return entity;
        unreachable;
    }

    /// The eye is at `eye` from now on and looks along `forward`. A shadow map
    /// that is kept stands where it was first needed, so a picture hangs by a
    /// hair on where the eye was before (`gpu/shadow_keep.zig`): each place has
    /// maps of its own here, and pictures from it are the same to the last bit.
    pub fn stand(self: *Yard, eye: [3]f32, forward: [3]f32) void {
        self.camera.pos = .{ eye[0], eye[1], eye[2], 0 };
        self.camera.forward = .{ forward[0], forward[1], forward[2], 0 };
        self.renderer.shadow_maps.forget();
    }

    pub fn shot(self: *Yard) ![]u8 {
        const shared = try headless.sharedDevice();
        const picture = try headless.renderToPixelsWithSettings(allocator, &self.renderer, shared.instance, &self.world, self.camera.camera(), self.size[0], self.size[1], 0, null, self.settings);
        errdefer allocator.free(picture);
        try self.expectKept();
        return picture;
    }

    /// One frame of a host that never waits.
    pub fn frame(self: *Yard, target: *const world_renderer.ColorTarget) !void {
        try self.renderer.renderWithSettings(&self.world, self.camera.camera(), target, 0, self.settings);
        try self.expectKept();
    }

    /// Whatever becomes of the textures, what did not change is kept.
    fn expectKept(self: *const Yard) !void {
        try std.testing.expect(self.renderer.kept.ready);
    }

    /// The picture with every texel of every level in memory.
    pub fn exact(self: *Yard) ![]u8 {
        const assets = &self.renderer.assets;
        if (assets.prepare.textures != .exact) assets.clear();
        assets.setTextures(.exact);
        return self.shot();
    }

    /// Stream from now on, within so many megabytes, as `project.json` says it.
    pub fn streamIn(self: *Yard, megabytes: u32) void {
        self.renderer.assets.clear();
        self.renderer.assets.setTextures(.cook);
        self.settings.textures = .{ .budget_mb = megabytes };
    }

    pub fn color(self: *Yard, comptime name: []const u8) *const Texture {
        return self.renderer.assets.color_maps.get("assets/" ++ name ++ ".png").?.?;
    }

    /// Frames of a host that never waits, until every texture shows what is
    /// asked of it.
    pub fn frames(self: *Yard, target: *const world_renderer.ColorTarget) !void {
        var sharp: usize = 0;
        for (0..4000) |_| {
            try self.frame(target);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            sharp = if (self.isSharp()) sharp + 1 else 0;
            if (sharp > 3) return;
        }
        return error.NeverSharp;
    }

    /// Whether every texture shows what is asked of it, and none is on its way.
    pub fn isSharp(self: *const Yard) bool {
        const assets = &self.renderer.assets;
        const stream = assets.stream orelse return false;
        // One that just landed was not asked for anything yet; where all of
        // them are whole, none is.
        const known = stream.known > 2 or !stream.asking;
        return assets.pendingCount() == 0 and known and stream.flying.items.len == 0 and stream.numbers().blurred == 0;
    }
};

const mb = 1024 * 1024;

fn expectAtMost(most: u64, found: u64) !void {
    if (found <= most) return;
    std.debug.print("expected at most {d} bytes, found {d}\n", .{ most, found });
    return error.TestExpectedLess;
}

/// What a stream holds, for a test that failed.
pub fn say(assets: *const AssetCache) void {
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
        yard.stand(place.eye, place.forward);
        picture.* = try yard.exact();
    }
    defer for (pictures) |picture| allocator.free(picture);
    const whole = yard.renderer.gpuMemory().textures;
    try std.testing.expect(whole > 5 * mb);

    // Less than all of it takes, so only what is asked for is loaded.
    yard.streamIn(4);
    var least: u64 = std.math.maxInt(u64);
    for (places, pictures) |place, wanted| {
        yard.stand(place.eye, place.forward);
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

/// Lay the yard's maps larger far off, in patches, in metres and with a detail.
fn layAnew(yard: *Yard) void {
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
}

test "streamed textures: maps laid larger far off, in patches, in metres and with a detail are loaded as far as that shows" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    layAnew(&yard);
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
        yard.stand(place.eye, place.forward);
        picture.* = try yard.exact();
    }
    defer for (pictures) |picture| allocator.free(picture);
    const whole = yard.renderer.gpuMemory().textures;

    var least: u64 = std.math.maxInt(u64);
    for (places, pictures) |place, wanted| {
        yard.stand(place.eye, place.forward);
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

test "streamed textures: a scene drawn at half its size has the levels that the whole one shows" {
    const names = [_][]const u8{ "floor", "near", "far", "bumps" };
    for ([_]bool{ false, true }) |laid_anew| {
        var yard = try Yard.init();
        defer yard.deinit();
        errdefer say(&yard.renderer.assets);
        if (laid_anew) layAnew(&yard);
        var asked: [2][names.len]f32 = undefined;
        for (&asked, [_]f32{ 1, 0.5 }) |*levels, scale| {
            yard.settings.resolution = .{ .scale = scale };
            const wanted = try yard.exact();
            defer allocator.free(wanted);
            yard.streamIn(5);
            const seen = try yard.shot();
            defer allocator.free(seen);
            try reference_picture.expectSame(wanted, seen);
            const stream = yard.renderer.assets.stream.?;
            try std.testing.expectEqual(@as(u64, 0), stream.numbers().short);
            for (levels, names) |*level, name| level.* = for (stream.records.items) |record| {
                if (std.mem.indexOf(u8, record.key, name) != null) break record.needed().level;
            } else unreachable;
        }
        for (names, asked[0], asked[1]) |name, whole, half| {
            errdefer std.debug.print("{s}: level {d:.3} for the whole scene, {d:.3} at half its size\n", .{ name, whole, half });
            try std.testing.expectApproxEqAbs(whole, half, 0.01);
        }
    }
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
        yard.stand(place.eye, place.forward);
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

/// A mirror in the yard, and a probe in its middle, which shows it the floor
/// behind the camera.
fn hangMirror(yard: *Yard, seen: components.ReflectionProbe) !Entity {
    const middle = math.vec3(1.1, 1.2, -2.2);
    const ball = try yard.world.createNamedEntity("Mirror");
    try yard.world.setComponent(ball, Transform, .{ .position = middle, .scale = math.vec3(1.6, 1.6, 1.6) });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    try yard.world.setComponent(ball, components.MeshRenderer, mesh);
    try yard.world.setComponent(ball, components.MaterialComponent, .{ .metallic = 1, .roughness = 0 });
    const probe = try yard.world.createNamedEntity("Probe");
    try yard.world.setComponent(probe, Transform, .{ .position = middle });
    try yard.world.setComponent(probe, components.ReflectionProbe, seen);
    return probe;
}

test "streamed textures: a still probe that was taken without its pictures is taken again as they come, and for a picture that is read back" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const still = components.ReflectionProbe{ .size = .{ 2, 2, 2, 0 }, .resolution = 512 };
    const probe = try hangMirror(&yard, still);
    const exact = try yard.exact();
    defer allocator.free(exact);
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();

    // Room for all of them, and each is kept from an earlier run.
    yard.streamIn(64);
    allocator.free(try yard.shot());
    const renderer = &yard.renderer;
    var disk = SlowDisk.init();
    defer disk.open();
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    renderer.assets.setTextures(.kept);
    for ([_]bool{ true, false }) |in_window| {
        // A new probe, and nothing it sees is there yet.
        disk.close();
        yard.world.removeComponent(probe, components.ReflectionProbe);
        try yard.frame(&target);
        renderer.assets.clear();
        try yard.world.setComponent(probe, components.ReflectionProbe, still);
        const before = renderer.probe_captures_total;
        for (0..3) |_| try yard.frame(&target);
        try std.testing.expectEqual(before + 1, renderer.probe_captures_total);
        try std.testing.expectEqual(.files, renderer.assets.coming());
        disk.open();
        if (!in_window) {
            const at_once = try yard.shot();
            defer allocator.free(at_once);
            try reference_picture.expectSame(exact, at_once);
            continue;
        }
        // Until nothing is on its way, then two captures more, a side a frame.
        var quiet: usize = 0;
        for (0..4000) |_| {
            try yard.frame(&target);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            quiet = if (renderer.assets.coming() == .nothing) quiet + 1 else 0;
            if (quiet == 16) break;
        } else return error.NeverThere;
        const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
        defer allocator.free(live);
        try reference_picture.expectSame(exact, live);
        // Once with the files and once with all of their levels, and no more.
        const taken = renderer.probe_captures_total;
        try std.testing.expect(taken > before + 1 and taken <= before + 3);
        for (0..20) |_| try yard.frame(&target);
        try std.testing.expectEqual(taken, renderer.probe_captures_total);
    }
}

test "streamed textures: a frame is one frame for the stream, however many sides of a probe are drawn in it" {
    var yard = try Yard.init();
    defer yard.deinit();
    _ = try hangMirror(&yard, .{ .size = .{ 2, 2, 2, 0 }, .resolution = 16, .realtime = true });
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    yard.streamIn(4);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    const stream = yard.renderer.assets.stream.?;
    const before = .{ stream.frame, yard.renderer.probe_captures_total };
    for (0..5) |_| try yard.frame(&target);
    try std.testing.expectEqual(before[1] + 5, yard.renderer.probe_captures_total);
    try std.testing.expectEqual(before[0] + 5, stream.frame);
}

test "streamed textures: bringing them in is timed for itself, and costs nothing once all of them are there" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    const assets = &yard.renderer.assets;
    // Kept from an earlier run, so what is left is to read them.
    yard.streamIn(2048);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    assets.setTextures(.kept);
    assets.clear();

    var looked: Looked = .{};
    yard.renderer.work = .{ .clock = looked.clock() };
    try yard.frames(&target);
    try std.testing.expect(yard.renderer.work.times.get(.loading) != 0);
    // There is room for every level of each.
    for (assets.stream.?.records.items) |record| try std.testing.expectEqual(0, record.texture.?.top);
    yard.renderer.work = .{ .clock = looked.clock() };
    for (0..texture_stream.patience) |_| try yard.frame(&target);
    try std.testing.expectEqual(0, yard.renderer.work.times.get(.loading));

    // And what comes back to the scene is brought in once more.
    assets.clear();
    try yard.frames(&target);
    try std.testing.expect(yard.renderer.work.times.get(.loading) != 0);

    // A picture that is read back waits for its levels after it asked for them,
    // and that is their time as well. Nothing is on its way when it begins.
    assets.clear();
    try std.testing.expect(!assets.isBringing());
    yard.renderer.work = .{ .clock = looked.clock() };
    allocator.free(try yard.shot());
    try std.testing.expect(yard.renderer.work.times.get(.loading) != 0);
    yard.renderer.work = .{};
}

test "picture quality: Auto measures a full scene even when the texture budget keeps the stream busy" {
    var yard = try Yard.init();
    defer yard.deinit();
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    yard.streamIn(1);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    yard.settings.resolution = .{ .quality = .auto, .frame_rate = 60 };
    yard.renderer.frame_rate.on = true;
    for (0..40) |_| {
        try std.testing.expect(yard.renderer.assets.isBringing());
        try std.testing.expectEqual(0, yard.renderer.assets.pendingCount());
        try yard.frame(&target);
        yard.renderer.frame_clock.finish();
        if (yard.renderer.frame_clock.cannot) return error.SkipZigTest;
        if (yard.renderer.frame_rate.quality.fixed) break;
    }
    try std.testing.expect(yard.renderer.frame_rate.quality.fixed);
}

test "streamed textures: a frame says whether the budget has room for what the draws ask for" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    for ([_]u32{ 4, 1 }) |megabytes| {
        yard.streamIn(megabytes);
        allocator.free(try yard.shot());
        const use = yard.renderer.frameStats().textures;
        const numbers = yard.renderer.assets.stream.?.numbers();
        errdefer std.debug.print("{d} MB: {any}\n", .{ megabytes, use });
        try std.testing.expectEqual(megabytes * mb, use.budget_bytes);
        try std.testing.expectEqual(use.budget_bytes - numbers.room, use.fixed_bytes);
        try std.testing.expect(use.fixed_bytes > 0 and use.fixed_bytes < use.budget_bytes / 4);
        // The scene asks for more than one megabyte, and less than three.
        try std.testing.expect(use.wanted_bytes > mb and use.wanted_bytes < 3 * mb);
        try std.testing.expectEqual(megabytes == 1, use.isFull());
    }
}

test "streamed textures: a cloth that hangs out of the picture asks for what it would show there" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    try writePicture(yard.tmp.dir, "sheet", 5, false);
    const sheet = try yard.world.createEntity();
    try yard.world.setComponent(sheet, Transform, .{ .position = math.vec3(1.4, 2.2, -4) });
    try yard.world.setComponent(sheet, components.Cloth, .{ .cols = 10, .rows = 10, .cast_shadows = false });
    var look = components.MaterialComponent{ .roughness = 0.8 };
    look.setBaseColorTexture("assets/sheet.png");
    try yard.world.setComponent(sheet, components.MaterialComponent, look);
    var cloths = cloth.Cloths.init(allocator, io);
    defer cloths.deinit();
    try cloths.tick(&yard.world, null, 1.0 / 60.0);
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();

    yard.streamIn(4);
    try yard.frames(&target);
    const seen = yard.color("sheet").stream.?.needed();
    try std.testing.expect(seen.cover > 0);
    // The eye turns about. Whatever is not asked for by then is forgotten.
    yard.camera.forward = .{ 0, 0, 1, 0 };
    for (0..texture_stream.patience + 2) |_| try yard.frame(&target);
    const behind = yard.color("sheet").stream.?.needed();
    try std.testing.expectEqual(0, behind.cover);
    // What is out of the picture is taken as if it came in at its corner.
    try std.testing.expect(behind.level < seen.level + 0.01 and behind.level > seen.level - 0.5);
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

test "streamed textures: a packaged game loads what was spoiled from the picture itself, and writes nothing" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const assets = &yard.renderer.assets;
    const exact = try yard.exact();
    defer allocator.free(exact);
    // What a packaged game brings is made first; then a part of it is spoiled.
    yard.streamIn(16);
    allocator.free(try yard.shot());
    const path = try std.fmt.allocPrint(allocator, cooked.folder ++ "/{s}", .{&yard.color("near").stream.?.rest.key});
    defer allocator.free(path);
    {
        const file = try yard.tmp.dir.openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "spoiled", (try file.stat(io)).size - 300_000);
    }
    const spoiled = try yard.tmp.dir.readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(spoiled);

    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    yard.renderer.setAssetUse(.packaged);
    // Beside the frame, as a game loads, and at once.
    for ([_]bool{ true, false }) |beside| {
        assets.clear();
        yard.renderer.setAssetLoading(if (beside) .background else .synchronous);
        try yard.frames(&target);
        const near = yard.color("near");
        std.debug.print("streamed textures: what was spoiled has {d} pixels a side again, beside the frame {}\n", .{ near.side(), beside });
        try std.testing.expectEqual(@as(u32, side), near.side());
        const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
        defer allocator.free(live);
        try reference_picture.expectSame(exact, live);
    }
    const after = try yard.tmp.dir.readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, spoiled, after);
}

test "streamed textures: the budget holds where nothing can be kept of them" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const assets = &yard.renderer.assets;
    const places = [_][3]f32{ .{ 0, 1.6, 0 }, .{ 7, 2.4, -22 }, .{ 0, 1.6, 0 } };
    var exact: [places.len][]u8 = undefined;
    for (places, &exact) |eye, *picture| {
        yard.stand(eye, .{ 0, 0, -1 });
        picture.* = try yard.exact();
    }
    defer for (exact) |picture| allocator.free(picture);
    // A file where their folder would be. All of them take 5.6 MB.
    try yard.tmp.dir.writeFile(io, .{ .sub_path = std.fs.path.dirname(cooked.folder).?, .data = "" });
    yard.streamIn(4);
    for (places, exact) |eye, wanted| {
        yard.stand(eye, .{ 0, 0, -1 });
        const seen = try yard.shot();
        defer allocator.free(seen);
        try reference_picture.expectSame(wanted, seen);
        try expectAtMost(4 * mb, assets.textureBytes());
        try std.testing.expectEqual(@as(usize, 4), assets.stream.?.numbers().textures);
    }
}

test "streamed textures: a model's own pictures keep to the budget where nothing can be kept of them" {
    var stage: material_tests.Stage = undefined;
    try stage.init();
    defer stage.deinit();
    const rgba = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(rgba);
    noise(5, false, rgba);
    const spec = material_fixture.Spec{
        .pictures = &.{.{ .width = side, .height = side, .rgba = rgba }},
        .materials = "{\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0},\"metallicFactor\":0}}",
    };
    try stage.tmp.dir.writeFile(io, .{ .sub_path = std.fs.path.dirname(cooked.folder).?, .data = "" });
    try stage.tmp.dir.writeFile(io, .{ .sub_path = "assets/model0.glb.import.json", .data = "{\"compress\": false}" });
    stage.settings.textures = .{ .budget_mb = 1 };
    stage.renderer.assets.setTextures(.cook);
    const shot = try stage.draw(spec, null);
    defer shot.deinit();
    // It is 1.4 MB, and is given half of what there is.
    const held = &stage.renderer.assets.meshes.get("assets/model0.glb").?.?.textures[0].?;
    try expectAtMost(1 * mb, stage.renderer.assets.textureBytes());
    try std.testing.expectEqual(@as(u32, side / 2), held.side());
}

test "streamed textures: pictures nobody compressed yet stay within what there is, sharp where they are seen, and go on from their files once they have them" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    const assets = &yard.renderer.assets;
    const places = [_][3]f32{ .{ 0, 1.6, 0 }, .{ 7, 2.4, -22 }, .{ 0, 1.6, 0 } };
    var exact: [places.len][]u8 = undefined;
    for (places, &exact) |eye, *picture| {
        yard.stand(eye, .{ 0, 0, -1 });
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
        yard.stand(eye, .{ 0, 0, -1 });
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
        yard.stand(.{ 7, 2.4, -22 }, .{ 0, 0, -1 });
        try yard.frame(&target);
    }
    yard.stand(.{ 0, 1.6, 0 }, .{ 0, 0, -1 });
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

test "streamed textures: a still picture fails when the graphics card takes none of its textures, and does not wait for ever" {
    for ([_]bool{ false, true }) |lost| {
        var yard = try Yard.init();
        defer yard.deinit();
        // The pictures are kept from now on: what is left is to read them.
        yard.streamIn(2048);
        const before = try yard.shot();
        defer allocator.free(before);
        yard.renderer.assets.clear();

        var refusal = Refusal{ .lost = lost };
        yard.renderer.assets.reader = refusal.begin();
        defer gpu_errors.resetForTest();
        try std.testing.expectError(if (lost) error.DeviceLost else error.RenderFailed, yard.shot());
        gpu_errors.resetForTest();
        yard.renderer.assets.reader = .disk;
        yard.renderer.assets.clear();

        const after = try yard.shot();
        defer allocator.free(after);
        try reference_picture.expectSame(before, after);
    }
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

test "streamed textures: a scene that is loaded while another holds the budget gets its levels, and so does that one after it" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    // The same place with pictures of its own.
    for ([_][]const u8{ "floor2", "near2", "far2", "bumps2" }, 0..) |name, index| try writePicture(yard.tmp.dir, name, index + 11, index == 3);
    var other = World.init(allocator);
    defer other.deinit();
    try Yard.hang(&other, "Floor", "plane", "assets/floor2.png", "", .{ 20, 20 }, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(60, 1, 60) });
    try Yard.hang(&other, "Near", "cube", "assets/near2.png", "assets/bumps2.png", .{ 1, 1 }, .{ .position = math.vec3(-0.6, 1.4, -2.6), .scale = math.vec3(1.6, 2.4, 0.3) });
    try Yard.hang(&other, "Far", "cube", "assets/far2.png", "", .{ 1, 1 }, .{ .position = math.vec3(9, 3, -28), .scale = math.vec3(5, 5, 1) });
    const sun = try other.createNamedEntity("Sun");
    try other.setComponent(sun, Transform, .{ .rotation = .{ -0.3, 0.3, 0.1, 0.9 } });
    try other.setComponent(sun, components.LightComponent, .{ .kind = .directional });

    var exact: [2][]u8 = undefined;
    exact[0] = try yard.exact();
    defer allocator.free(exact[0]);
    std.mem.swap(World, &yard.world, &other);
    exact[1] = try yard.exact();
    defer allocator.free(exact[1]);

    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, width, height);
    defer target.deinit();
    // Room for what one of them shows. Everything is kept from an earlier run.
    yard.streamIn(4);
    allocator.free(try yard.shot());
    std.mem.swap(World, &yard.world, &other);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    yard.renderer.assets.setTextures(.kept);
    yard.renderer.assets.clear();
    try yard.frames(&target);

    for (1..5) |turn| {
        std.mem.swap(World, &yard.world, &other);
        var frames: usize = 0;
        var sharp: usize = 0;
        while (sharp <= 3) : (frames += 1) {
            if (frames == 4000) return error.NeverSharp;
            try yard.frame(&target);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            // What is asked is known a frame after it is drawn.
            sharp = if (frames > 1 and yard.isSharp()) sharp + 1 else 0;
        }
        const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
        defer allocator.free(live);
        try reference_picture.expectSame(exact[turn % 2], live);
        // Two seconds for what is ahead of what is seen, then it is to rest.
        const stream = yard.renderer.assets.stream.?;
        var before: u64 = 0;
        for (0..180) |index| {
            if (index == 120) before = stream.raised + stream.lowered;
            try yard.frame(&target);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(before, stream.raised + stream.lowered);
    }
}

/// A yard after rain and under a little snow, with a lake that blends.
fn afterRain(yard: *Yard) !void {
    yard.settings.weather_quality = .high;
    const sky = try yard.world.createNamedEntity("Sky");
    try yard.world.setComponent(sky, components.Environment, .{});
    try yard.world.setComponent(sky, components.Weather, .{ .kind = .clear, .begun = true, .heading = .clear, .change = 1, .wetness = 0.6, .snow_depth = 0.03 });
    try yard.world.setComponent(yard.named("Near"), components.SurfaceWear, .{ .dirt = 0.5 });
    const lake = try yard.world.createNamedEntity("Lake");
    try yard.world.setComponent(lake, Transform, .{ .position = math.vec3(5, 0.4, -9) });
    try yard.world.setComponent(lake, components.Water, .{ .size = .{ 6, 6, 0, 0 }, .resolution = 8 });
}

test "streamed textures: wet ground, snow, wear and a lake over streamed textures are drawn as with all of their levels" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    try afterRain(&yard);
    const exact = try yard.exact();
    defer allocator.free(exact);
    try std.testing.expect(yard.renderer.pipeline.rain_map != null);
    yard.streamIn(64);
    const streamed = try yard.shot();
    defer allocator.free(streamed);
    try std.testing.expect(yard.renderer.assets.stream != null);
    try reference_picture.expectSame(exact, streamed);
}

test "streamed textures: a lake is in the map from above once, however often its frame was collected for its textures" {
    for ([_]bool{ false, true }) |ran_out| {
        var yard = try Yard.init();
        defer yard.deinit();
        try afterRain(&yard);
        if (ran_out) {
            yard.renderer.assets.setTextures(.exact);
            yard.settings.textures = .{ .budget_mb = 4 };
        } else yard.streamIn(64);
        const shown = try yard.shot();
        defer allocator.free(shown);
        try std.testing.expect(yard.renderer.assets.compressed_still == ran_out);
        const waters = yard.renderer.downfall.?.waters.items;
        errdefer std.debug.print("ran out of room {any}: the lake is drawn into the map from above {d} times\n", .{ ran_out, waters.len });
        try std.testing.expectEqual(@as(usize, 1), waters.len);
    }
}

test "streamed textures: what wears a thing lies on it as with all of its levels, by its normal map and by its heights, from anywhere" {
    var failed = false;
    for ([_]enum { normals, heights, deep }{ .normals, .heights, .deep }) |lies_by| {
        var yard = try Yard.init();
        defer yard.deinit();
        errdefer say(&yard.renderer.assets);
        const near = yard.named("Near");
        try yard.world.setComponent(near, components.SurfaceWear, .{ .dirt = 0.6, .moss = 0.4, .wetness = 0.5, .edge_wear = 0.5 });
        const material = yard.world.getComponentMut(near, components.MaterialComponent).?;
        if (lies_by != .normals) material.setHeightTexture("assets/far.png");
        if (lies_by == .deep) material.depth = 0.03;
        for ([_]f32{ 0, 5, 14, 40 }) |back| {
            yard.stand(.{ 0, 1.6, back }, .{ 0, 0, -1 });
            const whole = try yard.exact();
            defer allocator.free(whole);
            yard.streamIn(64);
            const streamed = try yard.shot();
            defer allocator.free(streamed);
            try std.testing.expect(yard.renderer.assets.stream != null);
            const redraw = compare.compareRedraw(whole, streamed);
            if (redraw.same()) continue;
            std.debug.print("{t}, {d} m back: {f}\n", .{ lies_by, back, redraw });
            failed = true;
        }
    }
    try std.testing.expect(!failed);
}
