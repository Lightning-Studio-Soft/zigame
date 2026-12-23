//! **Parts of a picture that meet in one scene** (docs/RENDERING.md): the air
//! and the particles a smaller scene leaves to the whole picture, and the sky
//! of a picture rebuilt over time. What each does by itself, its own tests say.
const std = @import("std");
const headless = @import("headless.zig");
const picture_error = @import("picture_error.zig");
const hdr = @import("../image/hdr.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Settings = rendering_settings.Settings;
const Environment = components.Environment;
const EntityCamera = world_renderer.EntityCamera;
const WorldRenderer = world_renderer.WorldRenderer;

fn scaled(scale: f32, upscaler: rendering_settings.Resolution.Upscaler) Settings {
    return .{ .resolution = .{ .scale = scale, .upscaler = upscaler } };
}

/// How two pictures of one size differ.
const Apart = struct {
    /// Pixels with a channel more than two steps of 255 off.
    pixels: usize = 0,
    /// The largest step of any channel.
    most: u8 = 0,
    rms: f64 = 0,

    fn of(one: []const u8, other: []const u8) Apart {
        var apart = Apart{ .rms = picture_error.rms(one, other) };
        for (0..one.len / 4) |pixel| {
            var here: u8 = 0;
            for (one[pixel * 4 ..][0..3], other[pixel * 4 ..][0..3]) |a, b| here = @max(here, @max(a, b) - @min(a, b));
            apart.pixels += @intFromBool(here > 2);
            apart.most = @max(apart.most, here);
        }
        return apart;
    }
};

/// A renderer that draws one window, frame after frame, and is asked for a
/// picture now and then.
const Window = struct {
    device: *headless.HeadlessDevice,
    renderer: WorldRenderer,
    target: world_renderer.ColorTarget,

    fn open(across: u32, down: u32) !Window {
        const device = try headless.sharedDevice();
        return .{
            .device = device,
            .renderer = WorldRenderer.init(allocator, device.device, device.queue),
            .target = try world_renderer.ColorTarget.create(device.device, across, down),
        };
    }

    fn close(self: *Window) void {
        self.renderer.deinit();
        self.target.deinit();
    }

    fn show(self: *Window, world: *const World, view: *const EntityCamera, time: f32, settings: Settings) !void {
        try self.renderer.renderWithSettings(world, view.camera(), &self.target, time, settings);
    }

    /// What it shows. Caller frees.
    fn pixels(self: *Window) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    /// A picture by itself, of another size. Caller frees.
    fn ask(self: *Window, world: *const World, view: *const EntityCamera, across: u32, down: u32, time: f32, settings: Settings) ![]u8 {
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, world, view.camera(), across, down, time, null, settings);
    }
};

// ─── Fog, and the particles of a scene drawn smaller ────────────────────────

/// Particles forty-eight metres away, or none there. The picture after a few
/// frames of a film.
fn cloudPicture(there: bool, emitter: components.ParticleEmitter, weather: Environment, post: ?components.PostProcess, settings: Settings) ![]u8 {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, Environment, weather);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    if (post) |look| try world.setComponent(eye, components.PostProcess, look);
    const cloud = try world.createNamedEntity("Cloud");
    try world.setComponent(cloud, Transform, Transform.ident.translate(math.vec3(0, 2, -40)));
    var made = emitter;
    if (!there) made.rate = 0;
    try world.setComponent(cloud, components.ParticleEmitter, made);
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.film = true;
    const view = EntityCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, 2, 0));
    var last: ?[]u8 = null;
    errdefer if (last) |pixels| allocator.free(pixels);
    for (1..7) |frame| {
        particles.tick(&world, 1.0 / 60.0);
        const pixels = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &world, view.camera(), 192, 108, @as(f32, @floatFromInt(frame)) / 60.0, null, settings);
        if (last) |before| allocator.free(before);
        last = pixels;
    }
    return last.?;
}

test "joined parts: fog hides the particles far inside it, however many pixels the scene is drawn with" {
    const clear = Environment{
        .sky = .color,
        .sky_color = .{ 0.4, 0.4, 0.4, 1 },
        .air_density = 0.2,
        .air_height_falloff = 0,
        .air_anisotropy = 0,
        .air_distance = 30,
    };
    var foggy = clear;
    foggy.air = true;
    var shining: usize = 0;
    var tried: usize = 0;
    for ([_]components.ParticleSimulation{ .cpu, .gpu }) |simulation| for ([_]components.ParticleBlend{ .alpha, .additive }) |blend| for ([_]f32{ 1.5, 8 }) |size| for ([_]?components.PostProcess{ null, .{ .tonemap = .none } }) |post| {
        const emitter = components.ParticleEmitter{
            .simulation = simulation,
            .blend = blend,
            .rate = 600,
            .max_particles = 64,
            .seed = 7,
            .lifetime = 10,
            .speed = 0,
            .gravity = math.splat3(0),
            .size_start = size,
            .size_end = size,
            .color_start = .{ 1, 0, 0, 1 },
            .color_end = .{ 1, 0, 0, 1 },
            .shape = .box,
            .shape_size = .{ 16, 8, 1, 0 },
        };
        for ([_]Settings{ .{}, scaled(1, .temporal), scaled(0.5, .temporal), scaled(0.5, .spatial) }) |settings| {
            var seen: [2]Apart = undefined;
            for (&seen, [_]Environment{ clear, foggy }) |*apart, weather| {
                const with = try cloudPicture(true, emitter, weather, post, settings);
                defer allocator.free(with);
                const without = try cloudPicture(false, emitter, weather, post, settings);
                defer allocator.free(without);
                apart.* = .of(with, without);
            }
            const scale = if (settings.resolution) |resolution| resolution.scale else 0;
            std.debug.print("particles in fog: {t}, {t}, {d} m, post {}, scale {d}: {d} of 255 without it ({d} pixels), {d} in it ({d} pixels)\n", .{ simulation, blend, size, post != null, scale, seen[0].most, seen[0].pixels, seen[1].most, seen[1].pixels });
            // They are there to be seen, and the fog leaves nothing of them.
            try expect(seen[0].most > 40);
            tried += 1;
            shining += @intFromBool(seen[1].most > 3);
        }
    };
    std.debug.print("particles in fog: {d} of {d} ways shine through it\n", .{ shining, tried });
    try expectEqual(0, shining);
}

// ─── The sky of a picture rebuilt over time ─────────────────────────────────

/// `samples` with `side` by `side` of them a pixel, averaged as light.
fn averaged(samples: []const u8, across: usize, down: usize, side: usize) ![]u8 {
    const picture = try allocator.alloc(u8, across * down * 4);
    for (0..down) |row| for (0..across) |column| for (0..4) |channel| {
        var sum: f64 = 0;
        for (0..side) |y| for (0..side) |x| {
            sum += std.math.pow(f64, @as(f64, @floatFromInt(samples[((row * side + y) * across * side + column * side + x) * 4 + channel])) / 255, 2.2);
        };
        picture[(row * across + column) * 4 + channel] = @round(std.math.pow(f64, sum / @as(f64, @floatFromInt(side * side)), 1.0 / 2.2) * 255);
    };
    return picture;
}

test "joined parts: a sky drawn smaller is rebuilt as finely as what stands before it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    // Dark and light squares in no order, each two to three pixels wide.
    const texels = [2]u32{ 512, 256 };
    const colors = try allocator.alloc(f32, @as(usize, texels[0]) * texels[1] * 3);
    defer allocator.free(colors);
    var random = std.Random.DefaultPrng.init(7);
    for (0..colors.len / 3) |texel| {
        const light: f32 = if (random.random().boolean()) 0.6 else 0.05;
        @memset(colors[texel * 3 ..][0..3], light);
    }
    const bytes = try hdr.encode(allocator, texels[0], texels[1], colors, .rle);
    defer allocator.free(bytes);
    try tmp.dir.createDirPath(std.testing.io, "assets");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/squares.hdr", .data = bytes });
    var world = World.init(allocator);
    defer world.deinit();
    const sky = try world.createNamedEntity("Sky");
    var weather = Environment{ .sky = .hdri };
    weather.setHdri("assets/squares.hdr");
    try world.setComponent(sky, Environment, weather);
    var view = EntityCamera.lookingAt(math.vec3(0, 2, 0), math.vec3(0, 3, -6));
    view.fov_y = 1;
    var fine = try Window.open(320, 180);
    defer fine.close();
    fine.renderer.setAssetRoot(root);
    const samples = try fine.ask(&world, &view, 1280, 720, 0, .{});
    defer allocator.free(samples);
    const truth = try averaged(samples, 320, 180, 4);
    defer allocator.free(truth);
    var every_pixel: f64 = 0;
    for ([_]Settings{ .{}, scaled(1, .temporal), scaled(0.67, .temporal), scaled(0.5, .temporal), scaled(0.5, .spatial) }) |settings| {
        var window = try Window.open(320, 180);
        defer window.close();
        window.renderer.setAssetRoot(root);
        var picture: []u8 = &.{};
        defer allocator.free(picture);
        var changing: f64 = 0;
        for (0..40) |frame| {
            try window.show(&world, &view, 0, settings);
            if (frame < 32) continue;
            const now = try window.pixels();
            if (picture.len > 0) changing = @max(changing, picture_error.rms(picture, now));
            allocator.free(picture);
            picture = now;
        }
        const off = picture_error.rms(truth, picture);
        const scale = if (settings.resolution) |resolution| resolution.scale else 0;
        std.debug.print("sky at scale {d}: {d:.2} of 255 off the truth, up to {d:.2} from one frame to the next\n", .{ scale, off, changing });
        if (settings.resolution == null) every_pixel = off;
        const over_time = if (settings.resolution) |resolution| resolution.upscaler == .temporal else false;
        if (over_time) try expect(off < every_pixel * 1.5);
    }
}
