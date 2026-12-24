//! **The HDR sky loading in the background, on a real device**
//! (docs/RENDERING.md → "Environment", docs/ASSETS.md → "Loading in the
//! background"): an HDRI's read, decode and image-based-lighting build never
//! hold a frame — the sky draws its own gradient until the maps land, and then
//! the frame is exactly the synchronous one; a hot reload keeps the old sky up
//! until the new one lands; a readback finishes the build first; a sky changed
//! while one builds throws that build away; and the state digest never
//! depends on when the maps landed.
//!
//! Every test hands the renderer a `SlowDisk` (the asset cache's `reader`,
//! which the sky reads through too) that holds a worker's read until the test
//! opens it, and refuses at once (and counts) a read made on the frame's own
//! thread while it is held. That is how "no frame waits on the file" is
//! proved rather than timed: the frames render while not one read has
//! completed, and none was made on their thread.
//!
//! No wait here has a deadline. A frame takes what the machine takes (on a
//! busy software adapter, over a minute), so a clock could only fail a slow
//! machine; a build that never ends is named by CI's hang stop.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const decode = @import("../assets/decode.zig");
const hdr = @import("../image/hdr.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");
const reflection_probes = @import("reflection_probes.zig");

const allocator = std.testing.allocator;
const size: u32 = 96;
const Environment = components.Environment;

/// A disk whose every read waits until `open`, except one on the thread that
/// made it (the test's, where every frame runs): that one would hold the
/// frame, so while the disk is held it is refused at once and counted in
/// `frame_reads`. With `hold_ms`, every read instead waits that long and
/// goes through, on any thread.
pub const SlowDisk = struct {
    opened: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    frame_reads: std.atomic.Value(u32) = .init(0),
    frame_thread: std.Thread.Id,
    hold_ms: ?i64 = null,

    pub fn init() SlowDisk {
        return .{ .frame_thread = std.Thread.getCurrentId() };
    }

    pub fn reader(self: *SlowDisk) decode.Reader {
        return .{ .ctx = self, .readFn = read };
    }

    pub fn open(self: *SlowDisk) void {
        self.opened.store(true, .release);
    }

    pub fn close(self: *SlowDisk) void {
        self.opened.store(false, .release);
    }

    fn read(ctx: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        const self: *SlowDisk = @ptrCast(@alignCast(ctx.?));
        _ = self.started.fetchAdd(1, .acq_rel);
        if (self.hold_ms) |ms| {
            std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
        } else if (!self.opened.load(.acquire)) {
            if (std.Thread.getCurrentId() == self.frame_thread) {
                _ = self.frame_reads.fetchAdd(1, .acq_rel);
                return error.FrameWouldWaitOnTheFile;
            }
            while (!self.opened.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        defer _ = self.completed.fetchAdd(1, .acq_rel);
        return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
    }
};

/// A temp project; `writeSky` puts an `assets/sky.hdr` in it.
const Project = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Project {
        var project: Project = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets");
        return project;
    }

    /// A 64 x 32 panorama: `ahead` around -Z (u 0.25..0.75), `behind` elsewhere.
    fn writeSky(self: *Project, ahead: [3]f32, behind: [3]f32) !void {
        const width = 64;
        const height = 32;
        var rgb: [width * height * 3]f32 = undefined;
        for (0..height) |row| {
            for (0..width) |column| {
                const u = (@as(f32, @floatFromInt(column)) + 0.5) / width;
                const color = if (u >= 0.25 and u < 0.75) ahead else behind;
                @memcpy(rgb[(row * width + column) * 3 ..][0..3], &color);
            }
        }
        const bytes = try hdr.encode(allocator, width, height, &rgb, .rle);
        defer allocator.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/sky.hdr", .data = bytes });
    }

    fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }
};

const red = [3]f32{ 0.8, 0.05, 0.05 };
const blue = [3]f32{ 0.05, 0.05, 0.8 };
const green = [3]f32{ 0.05, 0.8, 0.05 };

/// An HDRI sky whose own gradient (what draws until it lands) is a warm
/// orange band — nothing like the panorama.
fn hdriSky() Environment {
    var value = Environment{
        .sky = .hdri,
        .zenith_color = .{ 0.9, 0.5, 0.1, 1 },
        .horizon_color = .{ 0.6, 0.3, 0.1, 1 },
        .ground_color = .{ 0.2, 0.1, 0.05, 1 },
    };
    value.setHdri("assets/sky.hdr");
    return value;
}

/// A dark sun (a scene with no light gets the editor's default one), the sky,
/// and a mirror ball that shows the image-based lighting.
fn skyWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-60)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0, .cast_shadows = false });
    const holder = try world.createNamedEntity("Environment");
    try world.setComponent(holder, Environment, hdriSky());
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.translate(math.vec3(0.6, 0, -3)));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    try world.setComponent(ball, components.MaterialComponent, .{ .base_color = .{ 0.95, 0.95, 0.95, 1 }, .metallic = 1, .roughness = 0.1 });
    return world;
}

fn environmentOf(world: *World) *Environment {
    return world.getComponentMut(world.entitiesWith(Environment)[0], Environment).?;
}

const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));

/// A renderer on `root` that loads in the background through `disk`.
fn backgroundRenderer(device: *headless.HeadlessDevice, root: []const u8, disk: *SlowDisk) world_renderer.WorldRenderer {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    renderer.setAssetRoot(root);
    renderer.assets.reader = disk.reader();
    renderer.setAssetLoading(.background);
    return renderer;
}

/// One frame through `render` (never a readback helper, which resolves
/// everything first) and its pixels.
fn frame(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *const World, target: *const world_renderer.ColorTarget) ![]u8 {
    try renderer.render(world, camera.camera(), target, 0);
    return headless.readback(allocator, device.instance, device.device, device.queue, target);
}

/// Wait until the worker has built the sky's maps, however long that takes,
/// then render the one frame that lands them: its first `pump` takes the
/// build and its `prepare` uploads it.
fn renderUntilLanded(renderer: *world_renderer.WorldRenderer, world: *const World, target: *const world_renderer.ColorTarget) !void {
    renderer.environment_maps.building.waitBuilt();
    try renderer.render(world, camera.camera(), target, 0);
    if (renderer.environment_maps.isPending()) return error.NotLandedByTheNextFrame;
}

/// `world` from a fresh synchronous renderer on `root`: the picture a
/// background renderer must end up drawing.
fn synchronousPicture(device: *headless.HeadlessDevice, root: []const u8, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), size, size, 0, null);
}

/// Mean RGB of the 3x3 patch at pixel (`x`, `y`).
fn patch(pixels: []const u8, x: usize, y: usize) [3]f32 {
    var total = [3]f32{ 0, 0, 0 };
    for (y - 1..y + 2) |row| {
        for (x - 1..x + 2) |column| {
            const index = (row * size + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
        }
    }
    for (&total) |*channel| channel.* /= 9;
    return total;
}

test "no frame waits on a slow HDR read: the sky draws its gradient until the maps land, then the synchronous frame" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    try project.writeSky(red, blue);
    var disk = SlowDisk.init();
    var world = try skyWorld();
    defer world.deinit();

    var renderer = backgroundRenderer(device, project.root(), &disk);
    defer renderer.deinit();
    defer disk.open();
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();

    // Three frames while the read is held. A frame that read the file itself
    // would be refused (and counted); one that waited for the worker's read
    // would never end.
    var early: ?[]u8 = null;
    defer if (early) |pixels| allocator.free(pixels);
    for (0..3) |_| {
        const pixels = try frame(device, &renderer, &world, &target);
        if (early) |old| allocator.free(old);
        early = pixels;
    }
    const frame_reads = disk.frame_reads.load(.acquire);
    if (frame_reads > 0) std.debug.print("\na frame read the HDR file itself {d} time(s): it would have waited on it\n", .{frame_reads});
    try std.testing.expectEqual(@as(u32, 0), frame_reads);
    try std.testing.expectEqual(@as(u32, 0), disk.completed.load(.acquire));
    try std.testing.expect(renderer.environment_maps.isPending());
    try std.testing.expect(!renderer.environment_maps.hdri_ready);

    // Meanwhile the frame is the sky's own gradient, lighting and all: byte
    // for byte the frame of an HDRI that cannot load.
    var empty = try Project.init();
    defer empty.deinit();
    const gradient = try synchronousPicture(device, empty.root(), &world);
    defer allocator.free(gradient);
    try std.testing.expectEqualSlices(u8, gradient, early.?);

    // The read lands; the next frames upload the maps and draw the panorama.
    disk.open();
    try renderUntilLanded(&renderer, &world, &target);
    try std.testing.expect(renderer.environment_maps.hdri_ready);
    try std.testing.expectEqual(@as(u32, 1), renderer.environment_maps.building.landed);
    const late = try frame(device, &renderer, &world, &target);
    defer allocator.free(late);
    const ahead = patch(late, 12, size / 2);
    try std.testing.expect(ahead[0] > ahead[2] + 60);

    // And it is exactly the picture a synchronous renderer draws.
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, late);
}

test "a hot-reloaded HDRI keeps the old sky on screen until the new one lands" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    try project.writeSky(red, blue);
    var disk = SlowDisk.init();
    disk.open();
    var world = try skyWorld();
    defer world.deinit();

    var renderer = backgroundRenderer(device, project.root(), &disk);
    defer renderer.deinit();
    defer disk.open();
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    try renderer.render(&world, camera.camera(), &target, 0);
    try renderUntilLanded(&renderer, &world, &target);
    const before = try frame(device, &renderer, &world, &target);
    defer allocator.free(before);

    // The file turns green on disk; the watcher says so; the disk is slow.
    try project.writeSky(green, green);
    disk.close();
    renderer.invalidateAsset("assets/sky.hdr");

    // The old sky is still what is drawn — no gradient flash.
    const during = try frame(device, &renderer, &world, &target);
    defer allocator.free(during);
    try std.testing.expect(renderer.environment_maps.isPending());
    try std.testing.expect(renderer.environment_maps.hdri_ready);
    try reference_picture.expectSame(before, during);

    disk.open();
    try renderUntilLanded(&renderer, &world, &target);
    const after = try frame(device, &renderer, &world, &target);
    defer allocator.free(after);
    const ahead = patch(after, 12, size / 2);
    try std.testing.expect(ahead[1] > ahead[0] + 60);
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, after);
}

test "a readback on a background renderer finishes the HDRI first: a screenshot never shows the fallback" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    try project.writeSky(red, blue);
    // Every read takes a 30 ms hold: slow, but it finishes, on whatever thread
    // the screenshot makes it.
    var disk = SlowDisk.init();
    disk.hold_ms = 30;
    var world = try skyWorld();
    defer world.deinit();

    var renderer = backgroundRenderer(device, project.root(), &disk);
    defer renderer.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    // A live frame queues the build...
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expect(renderer.environment_maps.isPending());

    // ...and the screenshot in between waits for it.
    const shot = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(shot);
    try std.testing.expect(!renderer.environment_maps.isPending());
    try std.testing.expectEqual(@import("../assets/cache.zig").Loading.background, renderer.assets.loading);
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, shot);
}

test "a sky changed while an HDRI builds throws that build away: it never lands over the new sky" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    try project.writeSky(red, blue);
    var disk = SlowDisk.init();
    var world = try skyWorld();
    defer world.deinit();

    var renderer = backgroundRenderer(device, project.root(), &disk);
    defer renderer.deinit();
    defer disk.open();
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expect(renderer.environment_maps.isPending());

    // The person picks a gradient sky while the HDRI is still reading.
    environmentOf(&world).sky = .gradient;
    environmentOf(&world).zenith_color = .{ 0.1, 0.2, 0.9, 1 };
    try renderer.render(&world, camera.camera(), &target, 0);
    try std.testing.expect(!renderer.environment_maps.isPending());

    // The read finishes and the worker builds it anyway; frames go on and
    // the gradient stays, until a frame has taken the thrown-away build back
    // (however long the worker takes).
    disk.open();
    while (renderer.environment_maps.building.loader.?.outstanding() > 0) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
        try renderer.render(&world, camera.camera(), &target, 0);
    }
    const shown = try frame(device, &renderer, &world, &target);
    defer allocator.free(shown);
    try std.testing.expectEqual(@as(u32, 0), renderer.environment_maps.building.landed);
    try std.testing.expect(!renderer.environment_maps.hdri_ready);
    const expected = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(expected);
    try reference_picture.expectSame(expected, shown);
}

test "the state digest never depends on when the sky's maps landed" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    try project.writeSky(red, blue);
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const frames = 10;
    const Run = struct { digests: [frames]u64, ready: [frames]bool };
    var runs: [2]Run = undefined;
    for (&runs, 0..) |*run, index| {
        const background = index == 1;
        var disk = SlowDisk.init();
        var world = try skyWorld();
        defer world.deinit();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        defer disk.open();
        renderer.setAssetRoot(project.root());
        renderer.assets.reader = disk.reader();
        if (background) renderer.setAssetLoading(.background) else disk.open();
        var target = try world_renderer.ColorTarget.create(device.device, size, size);
        defer target.deinit();
        const ball = world.entitiesWith(components.MaterialComponent)[0];
        for (0..frames) |step| {
            try renderer.render(&world, camera.camera(), &target, 0);
            world.getComponentMut(ball, Transform).?.position[1] += 0.01;
            run.digests[step] = digest.worldDigest(&world, &registry);
            run.ready[step] = renderer.environment_maps.hdri_ready;
            // The background run's maps land mid-way.
            if (background and step == 4) {
                disk.open();
                try renderUntilLanded(&renderer, &world, &target);
            }
        }
    }
    // The premise: what was drawn really differed between the runs.
    try std.testing.expect(runs[0].ready[0]);
    try std.testing.expect(!runs[1].ready[0]);
    try std.testing.expect(runs[1].ready[frames - 1]);
    // The digest did not.
    try std.testing.expectEqualSlices(u64, &runs[0].digests, &runs[1].digests);
}

test "a still probe that was taken under the gradient is taken again once the panorama is there" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    try project.writeSky(red, blue);
    var world = try skyWorld();
    defer world.deinit();
    const probe = try world.createNamedEntity("Probe");
    try world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0.6, 0, -3)));
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 2, 2, 2, 0 }, .resolution = 64 });
    const wanted = try synchronousPicture(device, project.root(), &world);
    defer allocator.free(wanted);

    var disk = SlowDisk.init();
    var renderer = backgroundRenderer(device, project.root(), &disk);
    defer renderer.deinit();
    defer disk.open();
    var target = try world_renderer.ColorTarget.create(device.device, size, size);
    defer target.deinit();
    // Its first waits for what draws it to be made.
    while (renderer.probe_captures_total == 0) {
        try renderer.render(&world, camera.camera(), &target, 0);
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(renderer.environment_maps.isPending());
    disk.open();
    try renderUntilLanded(&renderer, &world, &target);
    // A side of it a frame.
    for (0..reflection_probes.faces.len) |_| try renderer.render(&world, camera.camera(), &target, 0);
    const late = try frame(device, &renderer, &world, &target);
    defer allocator.free(late);
    try std.testing.expectEqualSlices(u8, wanted, late);
}
