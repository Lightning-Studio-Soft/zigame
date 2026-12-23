//! **Parts of a picture that meet in one scene** (docs/RENDERING.md): the air
//! and the particles a smaller scene leaves to the whole picture, the lamps'
//! one atlas under a scale that changes, all kept shadow maps beside a picture
//! somebody asks for, the sky of a picture rebuilt over time, and all of it at
//! once. What each does by itself, its own tests say.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const picture_error = @import("picture_error.zig");
const reference_picture = @import("reference_picture.zig");
const hdr = @import("../image/hdr.zig");
const shadow_atlas = @import("shadow_atlas.zig");
const world_renderer = @import("world_renderer.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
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

    /// The worse of two.
    fn over(self: Apart, other: Apart) Apart {
        return .{ .pixels = @max(self.pixels, other.pixels), .most = @max(self.most, other.most), .rms = @max(self.rms, other.rms) };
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

    /// How large the lamps' maps are, by their place in the atlas.
    fn sides(self: *const Window) [shadow_atlas.most_lights]u32 {
        var all: [shadow_atlas.most_lights]u32 = @splat(0);
        if (self.renderer.shadow_maps.atlas) |atlas| for (&all, &atlas.slots) |*side, *slot| {
            side.* = slot.side;
        };
        return all;
    }
};

fn place(world: *World, mesh: []const u8, material: []const u8, position: [3]f32, scale: [3]f32) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{
        .position = math.vec3(position[0], position[1], position[2]),
        .scale = math.vec3(scale[0], scale[1], scale[2]),
    });
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// A light that looks straight down.
fn hang(world: *World, position: [3]f32, light: components.LightComponent) !Entity {
    const entity = try world.createEntity();
    var at = Transform.ident.withRotation(math.vec3(1, 0, 0), -std.math.pi / 2.0);
    at.position = math.vec3(position[0], position[1], position[2]);
    try world.setComponent(entity, Transform, at);
    try world.setComponent(entity, components.LightComponent, light);
    return entity;
}

/// A long floor with things on it, and `lamps` lamps over it, near and far.
fn furnish(world: *World, lamps: usize) !void {
    _ = try place(world, "cube", "white", .{ 0, -0.25, -6 }, .{ 40, 0.5, 50 });
    for (0..24) |index| {
        const across: f32 = @floatFromInt(index % 6);
        const along: f32 = @floatFromInt(index / 6);
        _ = try place(world, if (index % 2 == 0) "cube" else "sphere", "white", .{ across * 2.4 - 6, 0.6, 7 - along * 4 }, .{ 0.8, 1.2, 0.8 });
    }
    for (0..lamps) |index| {
        const number: f32 = @floatFromInt(index);
        const wide: f32 = @floatFromInt(index % 5);
        _ = try hang(world, .{ @sin(number * 2.4) * 6, 2.4, 9 - number * 1.3 }, .{ .kind = if (index % 4 == 0) .spot else .point, .intensity = 8, .range = 5 + wide });
    }
}

const over_the_floor = EntityCamera.lookingAt(math.vec3(0, 6, 13), math.vec3(0, 0, 0));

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

// ─── The lamps' atlas, the scale and a picture somebody asks for ────────────

test "joined parts: lamps keep their shadow maps when the scene is drawn with fewer pixels" {
    var world = World.init(allocator);
    defer world.deinit();
    try furnish(&world, 16);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, Environment, .{ .shadow_lights = 40 });
    var window = try Window.open(480, 270);
    defer window.close();
    // What it settles at: only a few lamps change their size in one frame.
    for (0..48) |_| try window.show(&world, &over_the_floor, 0, scaled(1, .temporal));
    const settled = window.sides();
    const maps = &window.renderer.shadow_maps;
    const drawn = maps.drawnPasses();
    for (0..4) |_| try window.show(&world, &over_the_floor, 0, scaled(1, .temporal));
    try expectEqual(drawn, maps.drawnPasses());
    var changed: usize = 0;
    for ([_]f32{ 0.8, 0.67, 0.5 }) |scale| {
        for (0..24) |_| try window.show(&world, &over_the_floor, 0, scaled(scale, .temporal));
        const now = window.sides();
        var other: usize = 0;
        for (settled, now) |one, two| other += @intFromBool(one != two);
        std.debug.print("lamps at scale {d}: {d} of 16 have maps of another size, {d} passes drawn since they rested\n", .{ scale, other, maps.drawnPasses() - drawn });
        changed += other;
    }
    try expectEqual(0, changed);
    try expectEqual(drawn, maps.drawnPasses());
}

test "joined parts: a picture somebody asks for leaves the lamps' shadows alone, and two of a moment are the same" {
    var world = World.init(allocator);
    defer world.deinit();
    try furnish(&world, 16);
    const sky = try world.createNamedEntity("Sky");
    const from_afar = EntityCamera.lookingAt(math.vec3(-14, 9, 20), math.vec3(-30, 0, 30));
    var wrong: usize = 0;
    // Eight lamps with maps of their own first: what an atlas has to be as good as.
    for ([_]u32{ 0, 40 }) |lamps| for ([_]*const EntityCamera{ &over_the_floor, &from_afar }, [_][]const u8{ "from where the window looks", "from elsewhere" }) |asked_from, where| {
        try world.setComponent(sky, Environment, .{ .shadow_lights = lamps });
        const settings = scaled(1, .temporal);
        var alone = try Window.open(480, 270);
        defer alone.close();
        var busy = try Window.open(480, 270);
        defer busy.close();
        for (0..48) |_| for ([_]*Window{ &alone, &busy }) |window| try window.show(&world, &over_the_floor, 0, settings);
        const settled = busy.sides();
        // Half as high as the window, as an agent asks for one.
        var asked: [3][]u8 = .{ &.{}, &.{}, &.{} };
        defer for (asked) |picture| allocator.free(picture);
        for (&asked) |*picture| picture.* = try busy.ask(&world, asked_from, 240, 135, 0, settings);
        const moment = Apart.of(asked[0], asked[1]).over(.of(asked[0], asked[2]));
        // And by a renderer that never drew anything else.
        var fresh = try Window.open(240, 135);
        defer fresh.close();
        fresh.renderer.kept.patient = true;
        const first = try fresh.ask(&world, asked_from, 240, 135, 0, settings);
        defer allocator.free(first);
        const from_fresh = Apart.of(first, asked[0]);
        var shown = Apart{};
        var last = Apart{};
        for (0..24) |_| {
            var pictures: [2][]u8 = .{ &.{}, &.{} };
            defer for (pictures) |picture| allocator.free(picture);
            for ([_]*Window{ &alone, &busy }, &pictures) |window, *picture| {
                try window.show(&world, &over_the_floor, 0, settings);
                picture.* = try window.pixels();
            }
            last = .of(pictures[0], pictures[1]);
            shown = shown.over(last);
        }
        var resized: usize = 0;
        for (settled, busy.sides()) |one, two| resized += @intFromBool(one != two);
        // What it costs by turns, in a world that stands still.
        const maps = &busy.renderer.shadow_maps;
        var before = maps.drawnPasses();
        for (0..24) |turn| {
            if (turn == 16) before = maps.drawnPasses();
            allocator.free(try busy.ask(&world, asked_from, 240, 135, 0, settings));
            try busy.show(&world, &over_the_floor, 0, settings);
        }
        const by_turns = maps.drawnPasses() - before;
        // And what is measured, which is a frame like the window's.
        var small = try world_renderer.ColorTarget.create(busy.device.device, 240, 135);
        defer small.deinit();
        for (0..24) |turn| {
            if (turn == 16) before = maps.drawnPasses();
            busy.renderer.measured = true;
            try busy.renderer.renderWithSettings(&world, asked_from.camera(), &small, 0, settings);
            busy.renderer.measured = false;
            try busy.show(&world, &over_the_floor, 0, settings);
        }
        const while_measured = maps.drawnPasses() - before;
        // The window goes on from its own maps after those too.
        for (0..48) |_| try alone.show(&world, &over_the_floor, 0, settings);
        var ends: [2][]u8 = .{ &.{}, &.{} };
        defer for (ends) |picture| allocator.free(picture);
        for ([_]*Window{ &alone, &busy }, &ends) |window, *picture| picture.* = try window.pixels();
        const beside = Apart.of(ends[0], ends[1]);
        std.debug.print("measured {s}, {d} lamps: the window's after it {d} pixels ({d} of 255)\n", .{ where, lamps, beside.pixels, beside.most });
        if (beside.pixels > 0) wrong += 1;
        std.debug.print("asked for {s}, {d} lamps: three of one moment {d} pixels apart (at most {d} of 255), {d} from a new renderer's ({d} of 255), the window's after it {d} pixels ({d} of 255), {d} a frame later still ({d} of 255); {d} lamps of another size; by turns {d} passes in 8 pictures, beside measured ones {d}\n", .{ where, lamps, moment.pixels, moment.most, from_fresh.pixels, from_fresh.most, shown.pixels, shown.most, last.pixels, last.most, resized, by_turns, while_measured });
        if (moment.pixels > 0) wrong += 1;
        if (from_fresh.pixels > 0) wrong += 1;
        if (shown.pixels > 0) wrong += 1;
    };
    try expectEqual(0, wrong);
}

/// A window beside one that nobody asks anything of, and a renderer that is
/// new for each picture that is asked for.
const Asked = struct {
    /// The pictures asked for that are not a new renderer's, and the window's
    /// frames that are not those of the window left alone.
    pictures: usize = 0,
    frames: usize = 0,
    worst: Apart = .{},

    fn compare(self: *Asked, count: *usize, device: *const headless.HeadlessDevice, one: []const u8, other: []const u8) void {
        self.worst = self.worst.over(.of(one, other));
        reference_picture.expectExact(device.repeats, one, other) catch {
            count.* += 1;
        };
    }
};

test "joined parts: the sun's shadows in a picture somebody asks for are a new renderer's, and the window's go on where they were" {
    var world = World.init(allocator);
    defer world.deinit();
    try furnish(&world, 0);
    const sun = try hang(&world, .{ 0, 20, 0 }, .{ .kind = .directional, .intensity = 2, .shadow_cascades = 3, .shadow_distance = 40 });
    world.getComponentMut(sun, Transform).?.* = Transform.ident.withRotation(math.vec3(1, 0.3, 0), -0.6);
    const elsewhere = EntityCamera.lookingAt(math.vec3(-9, 4, -12), math.vec3(0, 0, 0));
    var wrong: usize = 0;
    // As a game of 1.0 has it, and with a block for how many pixels are drawn.
    for ([_]Settings{ .{}, scaled(1, .spatial), scaled(0.5, .temporal) }) |settings| {
        var alone = try Window.open(320, 180);
        defer alone.close();
        var busy = try Window.open(320, 180);
        defer busy.close();
        var asked = Asked{};
        for (0..20) |frame| {
            const along = @as(f32, @floatFromInt(frame)) * 0.13;
            const view = EntityCamera.lookingAt(math.vec3(along, 6, 13 - along), math.vec3(along * 0.7, 0, 0));
            if (frame % 5 == 4) for ([_]*const EntityCamera{ &view, &elsewhere }) |from| {
                const picture = try busy.ask(&world, from, 240, 135, 0, settings);
                defer allocator.free(picture);
                var fresh = try Window.open(240, 135);
                defer fresh.close();
                fresh.renderer.kept.patient = true;
                const first = try fresh.ask(&world, from, 240, 135, 0, settings);
                defer allocator.free(first);
                asked.compare(&asked.pictures, busy.device, first, picture);
            };
            var pictures: [2][]u8 = .{ &.{}, &.{} };
            defer for (pictures) |picture| allocator.free(picture);
            for ([_]*Window{ &alone, &busy }, &pictures) |window, *picture| {
                try window.show(&world, &view, @as(f32, @floatFromInt(frame)) / 60.0, settings);
                picture.* = try window.pixels();
            }
            asked.compare(&asked.frames, busy.device, pictures[0], pictures[1]);
        }
        const scale = if (settings.resolution) |resolution| resolution.scale else 0;
        std.debug.print("asked for under a sun, scale {d}: {d} of 8 pictures are not a new renderer's, {d} of 20 frames not those of a window left alone; {d} of 255 at most\n", .{ scale, asked.pictures, asked.frames, asked.worst.most });
        wrong += asked.pictures + asked.frames;
    }
    try expectEqual(0, wrong);
}

test "joined parts: a mirror of every frame under many lamps shows a picture somebody asks for no other's shadows" {
    var world = World.init(allocator);
    defer world.deinit();
    try furnish(&world, 12);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, Environment, .{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 40 });
    const ball = try place(&world, "sphere", "white", .{ 0, 2.2, 3 }, .{ 3.2, 3.2, 3.2 });
    try world.setComponent(ball, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.02 });
    try world.setComponent(ball, components.ReflectionProbe, .{ .size = .{ 30, 30, 30, 0 }, .resolution = 32, .realtime = true });
    var alone = try Window.open(240, 135);
    defer alone.close();
    var busy = try Window.open(240, 135);
    defer busy.close();
    const settings = Settings{};
    for (0..12) |_| for ([_]*Window{ &alone, &busy }) |window| try window.show(&world, &over_the_floor, 0, settings);
    var asked = Asked{};
    var first: []u8 = &.{};
    defer allocator.free(first);
    for (0..3) |_| {
        const picture = try busy.ask(&world, &over_the_floor, 160, 90, 0, settings);
        if (first.len == 0) {
            first = picture;
            continue;
        }
        defer allocator.free(picture);
        asked.compare(&asked.pictures, busy.device, first, picture);
    }
    // The mirror in the window's first frame after them has eight lamps of each
    // (docs/RENDERING.md → "Kept shadow maps"); the second is as ever.
    try busy.show(&world, &over_the_floor, 0, settings);
    for (0..2) |_| {
        var pictures: [2][]u8 = .{ &.{}, &.{} };
        defer for (pictures) |picture| allocator.free(picture);
        for ([_]*Window{ &alone, &busy }, &pictures) |window, *picture| {
            try window.show(&world, &over_the_floor, 0, settings);
            picture.* = try window.pixels();
        }
        asked.compare(&asked.frames, busy.device, pictures[0], pictures[1]);
    }
    std.debug.print("asked for beside a mirror: {d} of 2 pictures are not the first one, {d} of 2 frames not those of a window left alone; {d} of 255 at most\n", .{ asked.pictures, asked.frames, asked.worst.most });
    try expectEqual(0, asked.pictures + asked.frames);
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

// ─── Everything at once ─────────────────────────────────────────────────────

/// Every part that is off by default, on.
const everything = Environment{
    .sky = .atmosphere,
    .atmosphere_model = .full,
    .time_of_day = 17,
    .fog = .exponential,
    .fog_density = 0.004,
    .air = true,
    .air_density = 0.03,
    .shadow_lights = 40,
    .contact_shadows = 0.4,
};

fn fill(world: *World, effects: bool) !void {
    try furnish(world, 30);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, Environment, everything);
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    if (effects) try world.setComponent(eye, components.PostProcess, .{ .bloom = 0.4, .ssao = 0.6, .ssr = 1, .motion_blur = 0.4, .edges = 0.4, .god_rays = 0.4, .chromatic_aberration = 0.2, .film_grain = 0.1, .fxaa = true });
    const sun = try hang(world, .{ 0, 20, 0 }, .{ .kind = .directional, .intensity = 2, .shadow_cascades = 4, .shadow_distance = 60 });
    world.getComponentMut(sun, Transform).?.* = Transform.ident.withRotation(math.vec3(1, 0.3, 0), -0.9);
    const pane = try place(world, "cube", "#80c0ff", .{ -3, 1.5, 9 }, .{ 2, 2, 0.1 });
    try world.setComponent(pane, components.MaterialComponent, .{ .alpha = 0.4, .roughness = 0.1 });
    const car = try place(world, "sphere", "#c02020", .{ 1.4, 0.9, 8.6 }, .{ 1.6, 1.6, 1.6 });
    try world.setComponent(car, components.MaterialComponent, .{ .clearcoat = 1, .metallic = 0.6, .roughness = 0.3 });
    const line = try place(world, "cube", "gold", .{ 3.4, 0.8, 9 }, .{ 1, 1.6, 1 });
    try world.setComponent(line, components.Outline, .{ .width = 6 });
    const poster = try world.createNamedEntity("Poster");
    try world.setComponent(poster, Transform, Transform.ident.translate(math.vec3(0, 0, 9)));
    try world.setComponent(poster, components.Decal, .{ .color = .{ 1, 0.5, 0, 1 }, .size = .{ 2, 2, 2, 0 }, .normal_fade = 0 });
    const card = try world.createNamedEntity("Card");
    try world.setComponent(card, Transform, Transform.ident.translate(math.vec3(-5, 2, 6)));
    try world.setComponent(card, components.Sprite, .{ .size = .{ 1.5, 1.5, 0, 0 }, .color = .{ 0.4, 1, 0.6, 1 } });
    const lake = try world.createNamedEntity("Lake");
    try world.setComponent(lake, Transform, Transform.ident.translate(math.vec3(0, 0.05, -20)));
    try world.setComponent(lake, components.Water, .{ .resolution = 16 });
    const mist = try world.createNamedEntity("Mist");
    try world.setComponent(mist, Transform, Transform.ident.translate(math.vec3(3, 1, 2)));
    try world.setComponent(mist, components.FogVolume, .{ .size = .{ 5, 3, 5, 0 }, .density = 0.4 });
    const probe = try world.createNamedEntity("Probe");
    try world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(1, 1.5, 8)));
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 12, 8, 12, 0 }, .resolution = 16 });
    for ([_]components.ParticleSimulation{ .cpu, .gpu, .cpu }, [_]components.ParticleRender{ .billboard, .billboard, .mesh }, 0..) |simulation, drawn_as, index| {
        const fire = try world.createNamedEntity("Fire");
        const across: f32 = @floatFromInt(index);
        try world.setComponent(fire, Transform, Transform.ident.translate(math.vec3(across * 3 - 3, 0.3, 5)));
        var emitter = components.ParticleEmitter{ .simulation = simulation, .render = drawn_as, .rate = 60, .seed = 3, .size_start = 0.2, .size_end = 0.1, .blend = if (index == 1) .additive else .alpha };
        if (drawn_as == .mesh) emitter.setMesh("cube");
        try world.setComponent(fire, components.ParticleEmitter, emitter);
    }
}

test "joined parts: all of it in one scene is drawn without an error, in passes that each have a name" {
    for ([_]bool{ true, false }) |effects| try everythingAtOnce(effects);
}

fn everythingAtOnce(effects: bool) !void {
    const down: u32 = 180;
    var native: []u8 = &.{};
    defer allocator.free(native);
    for ([_]Settings{ .{}, scaled(1, .spatial), scaled(1, .temporal), scaled(0.5, .temporal), scaled(0.5, .spatial), scaled(2, .temporal) }) |settings| {
        var world = World.init(allocator);
        defer world.deinit();
        try fill(&world, effects);
        var window = try Window.open(320, down);
        defer window.close();
        const runner = try place(&world, "cube", "blue", .{ -2, 0.6, 7 }, .{ 0.8, 1.2, 0.8 });
        var time: f32 = 0;
        for (0..20) |_| {
            time += 1.0 / 60.0;
            particles.tick(&world, 1.0 / 60.0);
            world.getComponentMut(runner, Transform).?.position[0] += 0.04;
            try window.show(&world, &over_the_floor, time, settings);
        }
        const clock = &window.renderer.frame_clock;
        clock.begin(allocator, window.device.device, window.device.queue);
        try window.show(&world, &over_the_floor, time, settings);
        clock.end();
        _ = wgpu.wgpuDevicePoll(window.device.device, @intFromBool(true), null);
        clock.finish();
        const scale = if (settings.resolution) |resolution| resolution.scale else 0;
        if (clock.latest()) |frame| {
            std.debug.print("everything at scale {d}, effects {}: {d} passes under {d} names:", .{ scale, effects, frame.count, frame.len });
            for (frame.passes[0..frame.len]) |*pass| std.debug.print(" {s} x{d}", .{ pass.name.slice(), pass.count });
            std.debug.print("\n", .{});
            try expect(frame.len < gpu_timings.max_passes);
        } else std.debug.print("everything: this device times no pass\n", .{});
        const picture = try window.pixels();
        var name: [64]u8 = undefined;
        try picture_error.dump(try std.fmt.bufPrint(&name, "joined-everything{s}-{d}-{s}", .{ if (effects) "" else "-plain", scale, if (settings.resolution) |resolution| @tagName(resolution.upscaler) else "native" }), picture, 320, down);
        if (native.len == 0) {
            native = picture;
            continue;
        }
        defer allocator.free(picture);
        const apart = Apart.of(native, picture);
        std.debug.print("everything at scale {d}, effects {}: {d:.2} of 255 off the picture with every pixel, {d} pixels\n", .{ scale, effects, apart.rms, apart.pixels });
        try expect(apart.rms < 24);
    }
}

// ─── What the parts do to one another over time ─────────────────────────────

test "joined parts: a world that stands still stands still in the picture, with each part and with all of them" {
    const Part = enum { none, air, contact, atlas, full_sky, all };
    for (std.enums.values(Part)) |part| for ([_]Settings{ .{}, scaled(1, .temporal), scaled(0.5, .temporal) }) |settings| {
        var world = World.init(allocator);
        defer world.deinit();
        try furnish(&world, 12);
        const sun = try hang(&world, .{ 0, 20, 0 }, .{ .kind = .directional, .intensity = 2, .shadow_cascades = 2, .shadow_distance = 40 });
        world.getComponentMut(sun, Transform).?.* = Transform.ident.withRotation(math.vec3(1, 0.3, 0), -0.6);
        var weather = Environment{};
        if (part == .air or part == .all) weather.air = true;
        if (part == .contact or part == .all) weather.contact_shadows = 0.4;
        if (part == .atlas or part == .all) weather.shadow_lights = 40;
        if (part == .full_sky or part == .all) {
            weather.sky = .atmosphere;
            weather.atmosphere_model = .full;
            weather.time_of_day = 9;
        }
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, Environment, weather);
        var window = try Window.open(320, 180);
        defer window.close();
        for (0..48) |_| try window.show(&world, &over_the_floor, 0, settings);
        const drawn = window.renderer.shadow_maps.drawnPasses();
        var before = try window.pixels();
        defer allocator.free(before);
        var worst = Apart{};
        for (0..8) |_| {
            try window.show(&world, &over_the_floor, 0, settings);
            const now = try window.pixels();
            worst = worst.over(.of(before, now));
            allocator.free(before);
            before = now;
        }
        const again = window.renderer.shadow_maps.drawnPasses() - drawn;
        const scale = if (settings.resolution) |resolution| resolution.scale else 0;
        std.debug.print("standing still, {t} at scale {d}: a frame is up to {d:.3} of 255 off the last, {d} pixels, {d} at most; {d} shadow passes\n", .{ part, scale, worst.rms, worst.pixels, worst.most, again });
        try expectEqual(0, again);
        try expect(worst.rms < 3);
    };
}

/// The light of `picture`, all pixels together.
fn lightOf(picture: []const u8) f64 {
    var sum: f64 = 0;
    for (picture, 0..) |value, index| if (index % 4 != 3) {
        sum += std.math.pow(f64, @as(f64, @floatFromInt(value)) / 255, 2.2);
    };
    return sum;
}

test "joined parts: lamps in the air give as much light in a scene drawn smaller" {
    var shaft: f64 = 0;
    for ([_]Settings{ .{}, scaled(1, .temporal), scaled(0.67, .temporal), scaled(0.5, .temporal), scaled(0.5, .spatial) }, 0..) |settings, which| {
        var world = World.init(allocator);
        defer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .ambient_intensity = 0, .reflection_intensity = 0, .air = true, .air_density = 0.05, .air_distance = 40, .shadow_lights = 40 });
        _ = try place(&world, "cube", "#000000", .{ 0, 4, 0 }, .{ 3, 0.1, 3 });
        for ([_]f32{ -5, 0, 5 }) |across| _ = try hang(&world, .{ across, 5, 0 }, .{ .kind = .spot, .intensity = 60, .range = 8, .inner_cone = 15, .outer_cone = 25 });
        const level = EntityCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, 2, 0));
        var window = try Window.open(320, 180);
        defer window.close();
        for (0..32) |_| try window.show(&world, &level, 0, settings);
        const picture = try window.pixels();
        defer allocator.free(picture);
        const seen = lightOf(picture);
        if (which == 0) shaft = seen;
        const scale = if (settings.resolution) |resolution| resolution.scale else 0;
        std.debug.print("light at scale {d}: lamps in the air {d:.2} of {d:.2}\n", .{ scale, seen, shaft });
        try std.testing.expectApproxEqRel(shaft, seen, 0.05);
    }
}
