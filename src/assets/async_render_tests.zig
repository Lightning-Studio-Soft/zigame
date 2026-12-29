//! **Loading in the background, on a real device** (docs/ASSETS.md → "Loading
//! in the background"): a model that is not loaded yet draws a placeholder and
//! the model appears when its decode lands; no frame waits on a slow file; a
//! readback resolves everything first; a hot reload keeps drawing the old
//! asset until the new one lands; and the state digest never depends on when
//! an asset loaded (assets are not world state).
//!
//! Every test hands the cache a `SlowDisk` — a `Reader` that holds each read
//! until the test opens its gate, however long that takes — which is how "the
//! frame never blocks on a file" is proved rather than hoped: the frames
//! render while not one read has completed, and a frame that waited on a held
//! read would never return (CI's hang stop names it).
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const fixtures = @import("fixtures.zig");
const decode = @import("decode.zig");
const model_bounds = @import("model_bounds.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const size: u32 = 96;

/// A disk whose every read waits until `open`, however long the test takes
/// to get there: no deadline, so a busy machine never lets through a read the
/// test means to hold (every test opens it on every path before its renderer
/// goes). `slow` makes a disk whose every read takes a while and then goes.
const SlowDisk = struct {
    opened: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    delay_ms: u32 = 0,
    /// What a read that was held still takes once the disk is open.
    rest_ms: u32 = 0,

    /// Open from the start, every read `ms` long.
    fn slow(ms: u32) SlowDisk {
        return .{ .opened = .init(true), .delay_ms = ms };
    }

    fn reader(self: *SlowDisk) decode.Reader {
        return .{ .ctx = self, .readFn = read };
    }

    fn open(self: *SlowDisk) void {
        self.opened.store(true, .release);
    }

    fn read(ctx: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        const self: *SlowDisk = @ptrCast(@alignCast(ctx.?));
        _ = self.started.fetchAdd(1, .acq_rel);
        if (self.delay_ms > 0) std.Io.sleep(io, .fromMilliseconds(self.delay_ms), .awake) catch {};
        var patience: Patience = .start(io, "the test to open the slow disk");
        while (!self.opened.load(.acquire)) {
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        if (self.rest_ms > 0) std.Io.sleep(io, .fromMilliseconds(self.rest_ms), .awake) catch {};
        defer _ = self.completed.fetchAdd(1, .acq_rel);
        return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
    }
};

/// A temp project with the fixture models and pictures.
const Project = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Project {
        var project: Project = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets/materials");
        const cube = try fixtures.cubeGlb(allocator);
        defer allocator.free(cube);
        try project.write("assets/cube.glb", cube);
        // A long, thin box: a placeholder of ITS measured bounds is obviously
        // not the unit box.
        const beam = try fixtures.boxGlb(allocator, .{ 1.2, 0.15, 0.15 });
        defer allocator.free(beam);
        try project.write("assets/beam.glb", beam);
        const white = try fixtures.checkerPng(allocator, 2, 4, .{ 255, 255, 255, 255 }, .{ 255, 255, 255, 255 });
        defer allocator.free(white);
        try project.write("assets/paint.png", white);
        const tiles = try fixtures.checkerPng(allocator, 2, 8, .{ 20, 220, 20, 255 }, .{ 220, 20, 220, 255 });
        defer allocator.free(tiles);
        try project.write("assets/tiles.png", tiles);
        try project.write("assets/level.map", "0,1\n1,0\n");
        try project.write("assets/materials/red.json", "{\"base_color\": [1, 0, 0, 1], \"unlit\": true}");
        return project;
    }

    fn write(self: *Project, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }
};

fn sunWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    return world;
}

fn addModel(world: *World, mesh: []const u8, material: []const u8) !Entity {
    const entity = try world.createNamedEntity("Model");
    try world.setComponent(entity, Transform, Transform.ident);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.4, 0.9, 3.4), math.vec3(0, 0, 0));

/// One frame through `render` (never a readback helper, which would resolve
/// everything first) and its pixels.
fn frame(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *const World, target: *const world_renderer.ColorTarget) ![]u8 {
    try renderer.render(world, camera.camera(), target, 0);
    return headless.readback(allocator, device.instance, device.device, device.queue, target);
}

/// Render until nothing is loading any more, however long the loader's
/// threads take: no deadline and no count of frames (CI's hang stop names a
/// wait that never ends).
fn renderUntilLoaded(renderer: *world_renderer.WorldRenderer, world: *const World, target: *const world_renderer.ColorTarget) !void {
    var patience: Patience = .start(std.testing.io, "the background loads to land");
    while (renderer.assets.pendingCount() > 0) {
        if (patience.due()) std.debug.print("  {d} still loading\n", .{renderer.assets.pendingCount()});
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
        try renderer.render(world, camera.camera(), target, 0);
    }
}

/// The same world rendered by a fresh, synchronous renderer: the picture the
/// background renderer must end up drawing.
fn synchronousPicture(device: *headless.HeadlessDevice, root: []const u8, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), size, size, 0, null);
}

/// The box around every pixel that is not the clear colour, and its mean colour.
const Silhouette = struct { drawn: usize, width: u32, height: u32, mean: [3]f32 };

fn silhouetteOf(pixels: []const u8) Silhouette {
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    const clear_g: u8 = @intFromFloat(@round(world_renderer.clear_color[1] * 255.0));
    var low_x: u32 = std.math.maxInt(u32);
    var low_y: u32 = std.math.maxInt(u32);
    var high_x: u32 = 0;
    var high_y: u32 = 0;
    var drawn: usize = 0;
    var total = [3]f32{ 0, 0, 0 };
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (pixels[index] == clear_r and pixels[index + 1] == clear_g) continue;
        const pixel: u32 = @intCast(index / 4);
        low_x = @min(low_x, pixel % size);
        high_x = @max(high_x, pixel % size);
        low_y = @min(low_y, pixel / size);
        high_y = @max(high_y, pixel / size);
        for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
        drawn += 1;
    }
    if (drawn == 0) return .{ .drawn = 0, .width = 0, .height = 0, .mean = .{ 0, 0, 0 } };
    const count: f32 = @floatFromInt(drawn);
    return .{ .drawn = drawn, .width = high_x - low_x + 1, .height = high_y - low_y + 1, .mean = .{ total[0] / count, total[1] / count, total[2] / count } };
}

fn isGrey(mean: [3]f32) bool {
    const low = @min(mean[0], @min(mean[1], mean[2]));
    const high = @max(mean[0], @max(mean[1], mean[2]));
    return high - low < 12 and high > 30;
}

test "ModelScatter returns the first frame while both places and mesh reads are held" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var bytes: [52]u8 = @splat(0);
    @memcpy(bytes[0..12], "ZPLC\x01\x00\x00\x00\x01\x00\x00\x00");
    for (6..10) |field| std.mem.writeInt(u32, bytes[12 + 4 * field ..][0..4], @bitCast(@as(f32, 1)), .little);
    try project.write("assets/one.places", &bytes);
    var disk = SlowDisk{};
    var world = try sunWorld();
    defer world.deinit();
    const owner = try world.createEntity();
    const fixed = @import("../ecs/component_meta.zig").fixedString;
    try world.setComponent(owner, Transform, .{});
    try world.setComponent(owner, components.ModelScatter, .{
        .mesh = comptime fixed(256, "assets/cube.glb"),
        .mesh_len = "assets/cube.glb".len,
        .places = comptime fixed(256, "assets/one.places"),
        .places_len = "assets/one.places".len,
    });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    defer disk.open();
    renderer.setAssetRoot(project.root());
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expect(renderer.assets.isPending("assets/cube.glb"));
    try std.testing.expect(renderer.assets.isPending("assets/one.places"));
    try std.testing.expectEqual(0, disk.completed.load(.acquire));
    try std.testing.expectEqual(0, renderer.frameStats().draw_calls);
    disk.open();
    try renderUntilLoaded(&renderer, &world, &target);
    try std.testing.expectEqual(1, renderer.frameStats().draw_calls);
    try std.testing.expectEqual(1, renderer.assets.places("assets/one.places").?.places.len);
}

test "a model that is still loading draws a placeholder box, then the model when its decode lands" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var disk = SlowDisk{};
    var world = try sunWorld();
    defer world.deinit();
    _ = try addModel(&world, "assets/cube.glb", "red");

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    defer disk.open();
    renderer.setAssetRoot(project.root());
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();

    // Frame 1: nothing has been read, the model is on its way, and what is on
    // screen is a neutral grey box where it will be.
    const early = try frame(device, &renderer, &world, &target);
    defer allocator.free(early);
    try std.testing.expect(renderer.assets.isPending("assets/cube.glb"));
    try std.testing.expectEqual(@as(u32, 0), disk.completed.load(.acquire));
    const placeholder = silhouetteOf(early);
    try std.testing.expect(placeholder.drawn > size * size / 16);
    try std.testing.expect(isGrey(placeholder.mean));
    try std.testing.expectEqual(@as(u32, 1), renderer.frameStats().draw_calls);

    // The decode finishes; the next frames upload it and draw the model.
    disk.open();
    try renderUntilLoaded(&renderer, &world, &target);
    try std.testing.expect(renderer.assets.mesh("assets/cube.glb") != null);
    try std.testing.expectEqual(@as(u32, 1), renderer.assets.landed);
    const late = try frame(device, &renderer, &world, &target);
    defer allocator.free(late);
    const model = silhouetteOf(late);
    try std.testing.expect(model.mean[0] > model.mean[1] + 40);

    // And it is exactly the picture a synchronous renderer draws.
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, late);
}

test "a placeholder has the model's measured bounds when they are known, a unit box when not" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var disk = SlowDisk{};
    var world = try sunWorld();
    defer world.deinit();
    _ = try addModel(&world, "assets/beam.glb", "");

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    defer disk.open();
    renderer.setAssetRoot(project.root());
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();

    // Never measured: the unit box, about as wide as it is tall.
    const unknown = try frame(device, &renderer, &world, &target);
    defer allocator.free(unknown);
    const unit = silhouetteOf(unknown);
    try std.testing.expect(unit.drawn > 0);
    try std.testing.expect(unit.width < unit.height * 2);

    // Loaded and measured once (the editor's hit tests do this every frame)...
    disk.open();
    try renderUntilLoaded(&renderer, &world, &target);
    try std.testing.expect(renderer.assets.modelBounds("assets/beam.glb") != null);
    // ...then everything is dropped and the disk is slow again: the
    // placeholder now has the beam's own proportions.
    disk.opened.store(false, .release);
    renderer.assets.clear();
    const known = try frame(device, &renderer, &world, &target);
    defer allocator.free(known);
    try std.testing.expect(renderer.assets.isPending("assets/beam.glb"));
    const beam = silhouetteOf(known);
    try std.testing.expect(isGrey(beam.mean));
    try std.testing.expect(beam.width > beam.height * 3);
    disk.open();
}

test "a model something is making draws a plain box of its size and is no missing file, then the model once it is there" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var world = try sunWorld();
    defer world.deinit();
    _ = try addModel(&world, "assets/post.glb", "red");
    // Both ways of loading: the editor's, and a picture's.
    for ([_]bool{ true, false }) |in_background| {
        project.tmp.dir.deleteFile(std.testing.io, "assets/post.glb") catch {};
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(project.root());
        if (in_background) renderer.setAssetLoading(.background);
        var target = try world_renderer.ColorTarget.create(device.device, size, size);
        defer target.deinit();

        // Nothing is on disk. (The suite fails on an error logged about it.)
        renderer.expectAsset("assets/post.glb", .{ .min = .{ -0.15, -1, -0.15 }, .max = .{ 0.15, 1, 0.15 } });
        const early = try frame(device, &renderer, &world, &target);
        defer allocator.free(early);
        try std.testing.expect(renderer.assets.isPending("assets/post.glb"));
        const box = silhouetteOf(early);
        try std.testing.expect(box.drawn > 0);
        try std.testing.expect(isGrey(box.mean));
        try std.testing.expect(box.height > box.width * 2);

        // Made: the file is there and the renderer is told.
        const cube = try fixtures.cubeGlb(allocator);
        defer allocator.free(cube);
        try project.write("assets/post.glb", cube);
        renderer.invalidateAsset("assets/post.glb");
        try renderer.render(&world, camera.camera(), &target, 0);
        try renderUntilLoaded(&renderer, &world, &target);
        const late = try frame(device, &renderer, &world, &target);
        defer allocator.free(late);
        const model = silhouetteOf(late);
        try std.testing.expect(model.mean[0] > model.mean[1] + 40);
        try std.testing.expect(model.height < model.width * 2);
    }
}

test "no frame waits on a slow file: models, textures, a tile map and a material file all load behind the frames" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var disk = SlowDisk{};
    var world = try sunWorld();
    defer world.deinit();
    _ = try addModel(&world, "assets/cube.glb", "");
    const painted = try addModel(&world, "sphere", "assets/paint.png");
    try world.setComponent(painted, Transform, Transform.ident.translate(math.vec3(-1, 0, 0)));
    const red = try addModel(&world, "cube", "assets/materials/red.json");
    try world.setComponent(red, Transform, Transform.ident.translate(math.vec3(1, 0, 0)));
    const level = try world.createNamedEntity("Level");
    try world.setComponent(level, Transform, Transform.ident.translate(math.vec3(-1, -1.5, -1)));
    var tile_map = components.Tilemap{ .tile_size = math.vec2(8, 8), .columns = 2, .width = 2, .height = 2 };
    tile_map.setTileset("assets/tiles.png");
    tile_map.setMap("assets/level.map");
    try world.setComponent(level, components.Tilemap, tile_map);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    defer disk.open();
    renderer.setAssetRoot(project.root());
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();

    // Three frames while every read is held: the disk opens only after them,
    // so a frame that waited on a file would never return.
    for (0..3) |_| try renderer.render(&world, camera.camera(), &target, 0);
    // Not one read has completed, and all five files are on their way.
    try std.testing.expectEqual(@as(u32, 0), disk.completed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 5), renderer.assets.pendingCount());
    // ...with no "failed to load" warning spent on any of them.
    try std.testing.expect(!renderer.warned_unknown_tileset);
    try std.testing.expect(!renderer.warned_unknown_map);

    disk.open();
    try renderUntilLoaded(&renderer, &world, &target);
    const late = try frame(device, &renderer, &world, &target);
    defer allocator.free(late);
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, late);
}

test "a readback on a background renderer resolves every asset first" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var disk = SlowDisk.slow(30);
    var world = try sunWorld();
    defer world.deinit();
    _ = try addModel(&world, "assets/cube.glb", "assets/paint.png");

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(project.root());
    // Every read takes 30 ms: slow, but it finishes.
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    // A live frame queues the loads...
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expect(renderer.assets.pendingCount() > 0);

    // ...and the screenshot in between waits for them: no placeholder in it.
    const shot = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(shot);
    try std.testing.expectEqual(@as(usize, 0), renderer.assets.pendingCount());
    try std.testing.expectEqual(@import("cache.zig").Loading.background, renderer.assets.loading);
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, shot);
}

/// A file that is new, edited or gone while a live preview draws what wears it.
const Edit = struct {
    file: []const u8,
    mesh: []const u8 = "cube",
    material: []const u8 = "",
    /// What the preview had loaded of it, and what is in it now.
    before: ?[]const u8,
    now: ?[]const u8,

    /// A screenshot taken while the file is still being read is the picture of a
    /// renderer that loads it first. With `outlined`, a second mesh wears it that
    /// is collected anew in every frame, where the first one's draw is kept.
    fn expectInScreenshot(self: *const Edit, outlined: bool) !void {
        const device = try headless.sharedDevice();
        var project = try Project.init();
        defer project.deinit();
        var disk = SlowDisk{ .opened = .init(true), .rest_ms = 60 };
        var world = try sunWorld();
        defer world.deinit();
        _ = try addModel(&world, self.mesh, self.material);
        if (outlined) {
            const beside = try addModel(&world, self.mesh, self.material);
            try world.setComponent(beside, Transform, Transform.ident.translate(math.vec3(-1.2, 0, 0)));
            try world.setComponent(beside, components.Outline, .{});
        }

        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        defer disk.open();
        renderer.setAssetRoot(project.root());
        renderer.assets.reader = disk.reader();
        renderer.setAssetLoading(.background);
        var target = try world_renderer.ColorTarget.create(device.device, size, size);
        defer target.deinit();
        if (self.before) |bytes| {
            try project.write(self.file, bytes);
            try renderer.render(&world, camera.camera(), &target, 0);
            try renderUntilLoaded(&renderer, &world, &target);
        }
        disk.opened.store(false, .release);
        if (self.now) |bytes| try project.write(self.file, bytes) else if (self.before != null) try project.tmp.dir.deleteFile(std.testing.io, self.file);
        renderer.invalidateAsset(self.file);
        for (0..2) |_| try renderer.render(&world, camera.camera(), &target, 0);
        try std.testing.expect(renderer.assets.isPending(self.file));

        disk.open();
        const shot = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
        defer allocator.free(shot);
        const expected = try synchronousPicture(device, project.root(), &world);
        defer allocator.free(expected);
        errdefer std.debug.print("\n[screenshot] {s}, outlined {}\n", .{ self.file, outlined });
        try reference_picture.expectSame(expected, shot);
        try std.testing.expectEqual(@as(usize, 0), renderer.assets.pendingCount());
        // The next live frame goes on from there.
        const after = try frame(device, &renderer, &world, &target);
        defer allocator.free(after);
        try reference_picture.expectSame(expected, after);
    }
};

/// One colour, as a picture file.
fn paint(arena: std.mem.Allocator, color: [4]u8) ![]const u8 {
    return fixtures.checkerPng(arena, 2, 4, color, color);
}

test "a screenshot waits for a file that nothing asks for any more, for its draws are kept" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const white = try paint(arena.allocator(), .{ 255, 255, 255, 255 });
    const blue = try paint(arena.allocator(), .{ 30, 60, 255, 255 });
    const small = try fixtures.boxGlb(arena.allocator(), .{ 0.3, 0.3, 0.3 });
    const large = try fixtures.boxGlb(arena.allocator(), .{ 1, 1, 1 });
    for ([_]Edit{
        .{ .file = "assets/new.png", .material = "assets/new.png", .before = null, .now = blue },
        .{ .file = "assets/paint.png", .material = "assets/paint.png", .before = white, .now = blue },
        .{ .file = "assets/materials/clay.json", .material = "assets/materials/clay.json", .before = "{\"base_color\": [1, 1, 1, 1]}", .now = "{\"base_color\": [1, 0, 0, 1]}" },
        .{ .file = "assets/box.glb", .mesh = "assets/box.glb", .material = "red", .before = small, .now = large },
    }) |edit| try edit.expectInScreenshot(false);
}

test "a file that lands in the middle of a screenshot is not taken from the draws that name it" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const small = try fixtures.boxGlb(arena.allocator(), .{ 0.3, 0.3, 0.3 });
    const large = try fixtures.boxGlb(arena.allocator(), .{ 1, 1, 1 });
    const white = try paint(arena.allocator(), .{ 255, 255, 255, 255 });
    const blue = try paint(arena.allocator(), .{ 30, 60, 255, 255 });
    for ([_]Edit{
        .{ .file = "assets/box.glb", .mesh = "assets/box.glb", .material = "red", .before = small, .now = large },
        .{ .file = "assets/paint.png", .material = "assets/paint.png", .before = white, .now = blue },
    }) |edit| try edit.expectInScreenshot(true);
}

test "a file that is broken or gone holds no screenshot up, and is drawn as one that never was" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const box = try fixtures.boxGlb(arena.allocator(), .{ 1, 1, 1 });
    const blue = try paint(arena.allocator(), .{ 30, 60, 255, 255 });
    for ([_]?[]const u8{ "neither of them", null }) |now| for ([_]Edit{
        .{ .file = "assets/box.glb", .mesh = "assets/box.glb", .material = "red", .before = box, .now = now },
        .{ .file = "assets/paint.png", .material = "assets/paint.png", .before = blue, .now = now },
        .{ .file = "assets/materials/clay.json", .material = "assets/materials/clay.json", .before = "{\"base_color\": [1, 0, 0, 1]}", .now = now },
    }) |edit| try edit.expectInScreenshot(true);
}

test "a hot reload in the background keeps drawing the old picture until the new one lands" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var disk = SlowDisk{};
    var world = try sunWorld();
    defer world.deinit();
    _ = try addModel(&world, "cube", "assets/paint.png");

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    defer disk.open();
    renderer.setAssetRoot(project.root());
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    disk.open();
    // The first frame asks for the texture; the next ones land it.
    try renderer.render(&world, camera.camera(), &target, 0);
    try renderUntilLoaded(&renderer, &world, &target);
    const white = try frame(device, &renderer, &world, &target);
    defer allocator.free(white);
    const old = renderer.assets.texture("assets/paint.png").?;

    // The file becomes blue on disk; the watcher says so; the disk is slow.
    const blue = try fixtures.checkerPng(allocator, 2, 4, .{ 30, 60, 255, 255 }, .{ 30, 60, 255, 255 });
    defer allocator.free(blue);
    try project.write("assets/paint.png", blue);
    disk.opened.store(false, .release);
    renderer.invalidateAsset("assets/paint.png");

    // The old texture is still what is drawn — no placeholder flash.
    const during = try frame(device, &renderer, &world, &target);
    defer allocator.free(during);
    try std.testing.expect(renderer.assets.isPending("assets/paint.png"));
    try std.testing.expectEqual(old, renderer.assets.texture("assets/paint.png").?);
    try reference_picture.expectSame(white, during);

    disk.open();
    try renderUntilLoaded(&renderer, &world, &target);
    const after = try frame(device, &renderer, &world, &target);
    defer allocator.free(after);
    const tinted = silhouetteOf(after);
    try std.testing.expect(tinted.mean[2] > tinted.mean[0] + 40);
}

test "the state digest never depends on when an asset loaded" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const frames = 10;
    const Run = struct { digests: [frames]u64, measured: [frames]bool };
    var runs: [2]Run = undefined;
    for (&runs, 0..) |*run, index| {
        const background = index == 1;
        var disk = SlowDisk{};
        var world = try sunWorld();
        defer world.deinit();
        const beam = try addModel(&world, "assets/beam.glb", "");
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        defer disk.open();
        renderer.setAssetRoot(project.root());
        renderer.assets.reader = disk.reader();
        if (background) renderer.setAssetLoading(.background) else disk.open();
        var target = try world_renderer.ColorTarget.create(device.device, size, size);
        defer target.deinit();
        for (0..frames) |step| {
            // What the editor does every frame: measure models for its hit
            // tests (the ONE place asset data is written into a World), draw.
            model_bounds.sync(&world, renderer.assets.boundsLookup(), renderer.assets.generation);
            try renderer.render(&world, camera.camera(), &target, 0);
            // The world ticks the same way in both runs.
            world.getComponentMut(beam, Transform).?.position[1] += 0.01;
            run.digests[step] = digest.worldDigest(&world, &registry);
            run.measured[step] = model_bounds.of(&world, beam) != null;
            // The background run's model lands mid-way.
            if (background and step == 4) {
                disk.open();
                var patience: Patience = .start(std.testing.io, "the beam to land");
                while (renderer.assets.pendingCount() > 0) {
                    _ = patience.due();
                    std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
                    renderer.assets.pump();
                }
            }
        }
    }
    // The premise: the asset-derived state really differed between the runs —
    // measured from frame 0 synchronously, only after it landed in the other.
    try std.testing.expect(runs[0].measured[0]);
    try std.testing.expect(!runs[1].measured[0]);
    try std.testing.expect(runs[1].measured[frames - 1]);
    // The digest did not.
    try std.testing.expectEqualSlices(u64, &runs[0].digests, &runs[1].digests);
}
