//! A yard with everything a smaller picture has trouble with, made by code:
//! wires a few millimetres thick, leaves cut out of cards, a paved ground and
//! a printed chart, polished metal, a fox running across, sparks and a lamp
//! that moves. For the tests of the render scale and of what rebuilds the
//! picture (docs/RENDERING.md → "Render scale"), which draw it small and
//! compare it with many samples a pixel. Not a test file itself.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const png = @import("../image/png.zig");

const allocator = std.testing.allocator;

/// Seconds between two frames.
pub const step_seconds: f32 = 1.0 / 60.0;

/// How many frames the walk is measured over: on the last one the camera is at
/// the same place at any pace.
pub const walk_frames = 24;

/// Where between the wall and the camera, which is at 5.4, the ball flies past the
/// cables; the post stands there too.
const passes_at: f32 = 2.4;

/// What the camera does.
pub const View = enum {
    /// Stands still.
    still,
    /// Walks slowly sideways, looking ahead.
    walk,
    /// Walks slowly ahead, so the ground comes down the picture row by row.
    ahead,
    /// Rises slowly, so what is equally far goes down the picture at one speed.
    rise,
};

/// What is in the yard besides the things that never move.
pub const Options = struct {
    view: View = .still,
    /// How many times as fast as a slow walk the camera walks.
    pace: f32 = 1,
    /// The fox runs, the sparks fly and the lamp moves.
    alive: bool = true,
    /// Whether the fox is there at all.
    fox: bool = true,
    /// Nothing but the fox and a plain ground, where whatever it leaves shows.
    bare: bool = false,
    /// Nothing but cables before a plain wall; nothing may be `alive` then.
    cables: ?Cables = null,
    /// Nothing but two boards of printed stripes so many metres from one to the next:
    /// upright ones on the left that go away to the right, and level ones on the right
    /// that go away upwards. Nothing may be `alive` then.
    stripes: ?f32 = null,
    /// A string of bright bulbs hangs across.
    bulbs: bool = false,
    /// How thick a bulb is, in metres; a pixel of these pictures is 0.025 there.
    bulb: f32 = 0.05,
    /// The camera's own post-processing; null draws straight for the screen.
    post: ?components.PostProcess = .{},
};

/// Cables far thinner than a pixel.
pub const Cables = struct {
    /// How far before the wall they hang, in metres.
    before: f32,
    /// In metres; half a pixel of these pictures is 0.02.
    thick: f32 = 0.008,
    /// Whether they are there at all.
    there: bool = true,
    /// They stand upright instead, a ball flies past them, and the camera walks
    /// past a post.
    passed: bool = false,
    /// Without the wall they hang before the sky.
    wall: bool = true,
};

pub const Yard = struct {
    options: Options,
    world: World,
    fox: Entity = undefined,
    lamp: Entity = undefined,
    sparks: Entity = undefined,
    ball: Entity = undefined,
    sun: Entity = undefined,
    /// How many frames the yard has moved on.
    frame: u32 = 0,
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    pub fn init(options: Options) !Yard {
        var yard = Yard{ .options = options, .world = World.init(allocator), .tmp = std.testing.tmpDir(.{}) };
        errdefer yard.deinit();
        yard.root_len = try yard.tmp.dir.realPath(std.testing.io, &yard.root_buffer);
        try writeAssets(yard.tmp.dir);
        try yard.build();
        yard.place();
        return yard;
    }

    pub fn deinit(self: *Yard) void {
        self.world.deinit();
        self.tmp.cleanup();
    }

    /// A renderer that finds the yard's files and films it: each picture goes on
    /// from the one before, unless its `film` is turned off.
    pub fn renderer(self: *const Yard, device: *headless.HeadlessDevice) world_renderer.WorldRenderer {
        var made = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        made.setAssetRoot(self.root_buffer[0..self.root_len]);
        made.film = true;
        return made;
    }

    /// Move everything on by a frame.
    pub fn step(self: *Yard) void {
        self.frame += 1;
        if (self.options.alive) particles.tick(&self.world, step_seconds);
        self.place();
    }

    pub fn seconds(self: *const Yard) f32 {
        return @as(f32, @floatFromInt(self.frame)) * step_seconds;
    }

    pub fn camera(self: *const Yard) world_renderer.EntityCamera {
        const end: f32 = (walk_frames - 1) * step_seconds;
        const along: f32 = (end + (self.seconds() - end) * self.options.pace) * 0.9;
        return switch (self.options.view) {
            .still => .lookingAt(math.vec3(-0.6, 1.35, 5.4), math.vec3(0.05, 1.0, 0)),
            .walk => .lookingAt(math.vec3(-0.6 + along, 1.35, 5.4), math.vec3(0.05 + along * 0.8, 1.0, 0)),
            .ahead => .lookingAt(math.vec3(-0.6, 1.35, 5.4 - along), math.vec3(0.05, 1.0, -along)),
            .rise => .lookingAt(math.vec3(-0.6, 1.0 + along, 5.4), math.vec3(0.05, 1.0 + along, 0)),
        };
    }

    /// A camera at the other end of the yard, looking back.
    pub fn otherCamera() world_renderer.EntityCamera {
        return .lookingAt(math.vec3(2.4, 1.7, -5.5), math.vec3(-0.4, 0.7, 0));
    }

    /// One frame of the yard as it is, as `settings` ask for it.
    pub fn draw(self: *const Yard, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, width: u32, height: u32, settings: rendering_settings.Settings) ![]u8 {
        return self.drawFrom(self.camera(), through, device, width, height, settings);
    }

    /// The same, seen from somewhere else.
    pub fn drawFrom(self: *const Yard, from: world_renderer.EntityCamera, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, width: u32, height: u32, settings: rendering_settings.Settings) ![]u8 {
        return headless.renderToPixelsWithSettings(allocator, through, device.instance, &self.world, from.camera(), width, height, self.seconds(), null, settings);
    }

    /// `frames` frames, each a step on from the one before; the last one.
    pub fn run(self: *Yard, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, width: u32, height: u32, settings: rendering_settings.Settings, frames: u32) ![]u8 {
        var picture = try self.draw(through, device, width, height, settings);
        for (1..frames) |_| {
            allocator.free(picture);
            self.step();
            picture = try self.draw(through, device, width, height, settings);
        }
        return picture;
    }

    /// The yard as it is with `side` × `side` samples in every pixel, averaged as
    /// light: what every other way of drawing it is measured against. Drawn
    /// that many times as large, so its textures are as fine as its samples.
    pub fn reference(self: *const Yard, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, width: u32, height: u32, side: u32) ![]u8 {
        var light: [256]f32 = undefined;
        for (&light, 0..) |*value, code| value.* = std.math.pow(f32, @as(f32, @floatFromInt(code)) / 255.0, 2.2);
        const samples = try self.draw(through, device, width * side, height * side, .{});
        defer allocator.free(samples);
        const picture = try allocator.alloc(u8, @as(usize, width) * height * 4);
        const share = 1.0 / @as(f32, @floatFromInt(side * side));
        for (0..height) |row| for (0..width) |column| for (0..4) |channel| {
            var sum: f32 = 0;
            for (0..side) |down| for (0..side) |along| {
                sum += light[samples[((row * side + down) * width * side + column * side + along) * 4 + channel]];
            };
            picture[(row * width + column) * 4 + channel] = @round(std.math.pow(f32, sum * share, 1.0 / 2.2) * 255.0);
        };
        return picture;
    }

    /// Put what moves where it is at this frame.
    fn place(self: *Yard) void {
        const at = self.seconds();
        const world = &self.world;
        if (self.options.cables) |cables| if (cables.passed) {
            world.getComponentMut(self.ball, Transform).?.position = math.vec3(at * 9 - 1.6, 1.1, passes_at);
        };
        if (!self.options.alive) return;
        // Across in a second and a half, then from the left again.
        const lap = @mod(at * 5.2 + 1.4, 8.0);
        world.getComponentMut(self.fox, Transform).?.position = math.vec3(lap - 4.0, 0, 1.0);
        world.getComponentMut(self.fox, components.Animator).?.time = at;
        if (self.options.bare) return;
        const turn = at * 1.6;
        world.getComponentMut(self.lamp, Transform).?.position = math.vec3(@cos(turn) * 1.5 + 0.4, 1.5, @sin(turn) * 1.1 + 0.6);
    }

    fn build(self: *Yard) !void {
        const world = &self.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        if (self.options.post) |post| try world.setComponent(eye, components.PostProcess, post);
        const air = try world.createNamedEntity("Air");
        try world.setComponent(air, components.Environment, .{ .sky_intensity = 1.4 });
        const sun = try world.createNamedEntity("Sun");
        self.sun = sun;
        try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.qmul(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.75), math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 0.6)) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.93, 0.82, 1 }, .intensity = 3.2, .cast_shadows = true });

        if (self.options.cables) |cables| return self.hang(cables);
        if (self.options.stripes) |apart| return self.printStripes(apart);
        if (self.options.bare) {
            _ = try self.thing("Ground", "cube", math.vec3(0, -0.05, -8), math.vec3(40, 0.1, 40), .{ .color = .{ 0.55, 0.6, 0.45, 1 }, .roughness = 0.8 });
            return self.addFox();
        }
        _ = try self.thing("Ground", "cube", math.vec3(0, -0.05, -8), math.vec3(40, 0.1, 40), .{ .texture = "assets/paving.png", .repeat = 20, .roughness = 0.8 });
        _ = try self.thing("Post left", "cube", math.vec3(-3.4, 1.1, -2), math.vec3(0.09, 2.2, 0.09), .{ .color = .{ 0.25, 0.16, 0.1, 1 } });
        _ = try self.thing("Post right", "cube", math.vec3(3.4, 1.1, -2), math.vec3(0.09, 2.2, 0.09), .{ .color = .{ 0.25, 0.16, 0.1, 1 } });
        for (0..7) |index| {
            const row: f32 = @floatFromInt(index);
            const wire = try self.thing("Wire", "cube", math.vec3(0, 0.55 + row * 0.25, -2), math.vec3(6.8, 0.009, 0.009), .{ .color = .{ 0.03, 0.03, 0.035, 1 }, .roughness = 0.4 });
            world.getComponentMut(wire, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), (row - 3) * 0.012 + 0.004);
        }
        // Rods against the sky, thinner the further right.
        for (0..6) |index| {
            const row: f32 = @floatFromInt(index);
            const rod = try self.thing("Rod", "cylinder", math.vec3(0.9 + row * 0.42, 1.6, -3.5), math.vec3(0.024 - row * 0.003, 3.2, 0.024 - row * 0.003), .{ .color = .{ 0.75, 0.75, 0.78, 1 }, .metallic = 1, .roughness = 0.35 });
            world.getComponentMut(rod, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), 0.03 + row * 0.02);
        }
        try self.bush(math.vec3(-2.35, 0.62, -0.2), 46, 1);
        try self.bush(math.vec3(2.75, 0.5, -0.7), 40, 2);
        const board = try self.thing("Chart", "cube", math.vec3(-0.95, 0.95, -0.9), math.vec3(1.35, 1.35, 0.05), .{ .texture = "assets/chart.png", .roughness = 0.9 });
        world.getComponentMut(board, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 0.25);
        _ = try self.thing("Ball", "sphere", math.vec3(1.05, 0.42, 0.1), math.splat3(0.84), .{ .color = .{ 0.95, 0.8, 0.55, 1 }, .metallic = 1, .roughness = 0.18 });
        _ = try self.thing("Cone", "cone", math.vec3(0.25, 0.35, -0.2), math.vec3(0.5, 0.7, 0.5), .{ .color = .{ 0.85, 0.2, 0.12, 1 }, .roughness = 0.5 });
        if (self.options.bulbs) for (0..9) |index| {
            const along: f32 = @floatFromInt(index);
            _ = try self.thing("Bulb", "sphere", math.vec3(-2.4 + along * 0.6, 1.95 + 0.05 * @abs(along - 4), 0.8), math.splat3(self.options.bulb), .{ .color = .{ 1, 0.8, 0.5, 1 }, .glow = 14 });
        };
        if (!self.options.alive) return;
        try self.addFox();

        self.lamp = try self.thing("Lamp", "sphere", math.vec3(0, 1.5, 0), math.splat3(0.07), .{ .color = .{ 1, 0.7, 0.3, 1 }, .glow = 14 });
        try world.setComponent(self.lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.65, 0.3, 1 }, .intensity = 5, .range = 5, .cast_shadows = false });

        self.sparks = try world.createNamedEntity("Sparks");
        try world.setComponent(self.sparks, Transform, .{ .position = math.vec3(1.9, 0.15, 0.7) });
        try world.setComponent(self.sparks, components.ParticleEmitter, .{
            .rate = 90,
            .seed = 7,
            .lifetime = 0.9,
            .speed = 3.4,
            .speed_jitter = 1.2,
            .spread_deg = 28,
            .size_start = 0.03,
            .size_end = 0.012,
            .color_start = .{ 6, 3, 0.8, 1 },
            .color_end = .{ 3, 0.6, 0.1, 0 },
            .blend = .additive,
        });
        // The fountain is running when the first frame is drawn.
        for (0..60) |_| particles.tick(world, step_seconds);
    }

    fn hang(self: *Yard, cables: Cables) !void {
        const world = &self.world;
        if (cables.wall) _ = try self.thing("Wall", "cube", math.vec3(0, 1, -2), math.vec3(40, 40, 0.1), .{ .color = .{ 0.7, 0.68, 0.62, 1 }, .roughness = 0.9 });
        if (cables.passed) {
            self.ball = try self.thing("Ball", "sphere", math.vec3(0, 0, 0), math.splat3(0.3), .{ .color = .{ 0.8, 0.75, 0.7, 1 } });
            const post = try self.thing("Post", "cube", math.vec3(-0.45, 1, passes_at), math.vec3(0.05, 5, 0.05), .{ .color = .{ 0.75, 0.72, 0.68, 1 } });
            for ([_]Entity{ self.ball, post }) |passes| world.getComponentMut(passes, components.MeshRenderer).?.cast_shadows = false;
        }
        if (cables.there) for (0..5) |index| {
            const row: f32 = @floatFromInt(index);
            const at = if (cables.passed) math.vec3(row * 0.5 - 1, 1, -1.95 + cables.before) else math.vec3(0, 0.4 + row * 0.3, -1.95 + cables.before);
            const upright: f32 = if (cables.passed) std.math.pi / 2.0 else 0;
            const cable = try self.thing("Cable", "cube", at, math.vec3(5, cables.thick, cables.thick), .{ .color = .{ 0.03, 0.03, 0.035, 1 } });
            world.getComponentMut(cable, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), upright + (row - 2) * 0.03 + 0.007);
            world.getComponentMut(cable, components.MeshRenderer).?.cast_shadows = false;
        };
    }

    fn printStripes(self: *Yard, apart: f32) !void {
        const side = 2.4;
        const look = Look{ .texture = "assets/stripes.png", .repeat = side / (apart * texture_side / 2), .roughness = 0.9 };
        const upright = try self.thing("Upright", "cube", math.vec3(-1.45, 1.1, 0), math.vec3(side, side, 0.05), look);
        self.world.getComponentMut(upright, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 0.5);
        const level = try self.thing("Level", "cube", math.vec3(1.45, 1.1, 0), math.vec3(side, side, 0.05), look);
        self.world.getComponentMut(level, Transform).?.rotation = math.qmul(math.quatFromNormAxisAngle(math.vec3(0, 0, 1), std.math.pi / 2.0), math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.5));
    }

    fn addFox(self: *Yard) !void {
        const world = &self.world;
        self.fox = try world.createNamedEntity("Fox");
        try world.setComponent(self.fox, Transform, .{ .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.pi / 2.0), .scale = math.splat3(0.0105) });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("assets/fox.glb");
        if (self.options.fox) try world.setComponent(self.fox, components.MeshRenderer, mesh);
        var animator = components.Animator{ .speed = 1, .playing = false, .loop = true };
        animator.setClip("Run");
        try world.setComponent(self.fox, components.Animator, animator);
    }

    const Look = struct {
        color: math.Vec = .{ 1, 1, 1, 1 },
        texture: []const u8 = "",
        repeat: f32 = 1,
        metallic: f32 = 0,
        roughness: f32 = 0.6,
        glow: f32 = 0,
        cut_out: bool = false,
    };

    fn thing(self: *Yard, name: []const u8, shape: []const u8, position: math.Vec, scale: math.Vec, look: Look) !Entity {
        const world = &self.world;
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, .{ .position = position, .scale = scale });
        var mesh = components.MeshRenderer{};
        mesh.setMesh(shape);
        if (look.texture.len > 0) mesh.setMaterial(look.texture);
        try world.setComponent(entity, components.MeshRenderer, mesh);
        try world.setComponent(entity, components.MaterialComponent, .{
            .base_color = look.color,
            .metallic = look.metallic,
            .roughness = look.roughness,
            .uv_scale = .{ look.repeat, look.repeat, 0, 0 },
            .emissive = .{ look.color[0], look.color[1], look.color[2], 1 },
            .emissive_strength = look.glow,
            .alpha_mode = if (look.cut_out) .cutout else .blend,
            .double_sided = look.cut_out,
        });
        return entity;
    }

    /// Cards of cut-out leaves every way round a middle.
    fn bush(self: *Yard, middle: math.Vec, cards: usize, seed: u64) !void {
        var random = std.Random.DefaultPrng.init(seed);
        const roll = random.random();
        for (0..cards) |_| {
            const away = math.vec3((roll.float(f32) - 0.5) * 1.0, (roll.float(f32) - 0.5) * 0.9, (roll.float(f32) - 0.5) * 0.8);
            const green = 0.55 + roll.float(f32) * 0.45;
            const card = try self.thing("Leaves", "cube", middle + away, math.vec3(0.5, 0.5, 0.002), .{ .texture = "assets/leaves.png", .color = .{ green * 0.85, green, green * 0.6, 1 }, .roughness = 0.7, .cut_out = true });
            const turn = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), roll.float(f32) * std.math.tau);
            self.world.getComponentMut(card, Transform).?.rotation = math.qmul(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), (roll.float(f32) - 0.5) * 1.6), turn);
        }
    }
};

fn writeAssets(dir: std.Io.Dir) !void {
    const io = std.testing.io;
    try dir.createDirPath(io, "assets");
    try dir.writeFile(io, .{ .sub_path = "assets/fox.glb", .data = @embedFile("../assets/fixtures/Fox.glb") });
    inline for (.{ .{ "assets/paving.png", paving }, .{ "assets/leaves.png", leaves }, .{ "assets/chart.png", chart }, .{ "assets/stripes.png", stripes } }) |file| {
        const pixels = try allocator.alloc(u8, texture_side * texture_side * 4);
        defer allocator.free(pixels);
        for (0..texture_side) |row| for (0..texture_side) |column| {
            pixels[(row * texture_side + column) * 4 ..][0..4].* = file[1](@as(u32, @intCast(column)), @as(u32, @intCast(row)));
        };
        const bytes = try png.encodeRgba(allocator, texture_side, texture_side, pixels);
        defer allocator.free(bytes);
        try dir.writeFile(io, .{ .sub_path = file[0], .data = bytes });
    }
}

const texture_side = 256;

/// A number from 0 to 1 that only `first` and `second` decide.
fn noise(first: u32, second: u32) f32 {
    var bits = first *% 0x9E3779B1 ^ (second *% 0x85EBCA77);
    bits = (bits ^ (bits >> 15)) *% 0xC2B2AE3D;
    return @as(f32, @floatFromInt((bits ^ (bits >> 13)) & 0xFFFF)) / 65535.0;
}

fn grey(value: f32) u8 {
    return @round(std.math.clamp(value, 0, 1) * 255.0);
}

/// Stones in rows, each its own shade, with dark joints and grain.
fn paving(column: u32, row: u32) [4]u8 {
    const course = row / 32;
    const shifted = (column + course * 24) % texture_side;
    const stone = shifted / 48;
    if (row % 32 < 2 or shifted % 48 < 2) return .{ 38, 34, 32, 255 };
    const shade = 0.42 + noise(stone, course + 91) * 0.3 + (noise(column, row) - 0.5) * 0.16;
    return .{ grey(shade), grey(shade * 0.94), grey(shade * 0.86), 255 };
}

/// Upright stripes, dark and light, each as fine as can be printed.
fn stripes(column: u32, row: u32) [4]u8 {
    _ = row;
    return if (column % 2 == 0) .{ 24, 24, 24, 255 } else .{ 232, 232, 232, 255 };
}

/// Pointed leaves on nothing.
fn leaves(column: u32, row: u32) [4]u8 {
    var best: f32 = 0;
    var tone: f32 = 0;
    for (0..13) |index| {
        const leaf: u32 = @intCast(index);
        const middle_x = (0.14 + 0.72 * noise(leaf, 1)) * texture_side;
        const middle_y = (0.14 + 0.72 * noise(leaf, 2)) * texture_side;
        const lean = noise(leaf, 3) * std.math.pi;
        const away_x = @as(f32, @floatFromInt(column)) - middle_x;
        const away_y = @as(f32, @floatFromInt(row)) - middle_y;
        const along = (away_x * @cos(lean) + away_y * @sin(lean)) / 34.0;
        const across = (away_y * @cos(lean) - away_x * @sin(lean)) / 11.0;
        if (@abs(along) >= 1) continue;
        const inside = 1.0 - @abs(across) / @max(1.0 - along * along, 0.001);
        if (inside > best) {
            best = inside;
            tone = 0.35 + noise(leaf, 4) * 0.4 + inside * 0.12;
        }
    }
    return .{ grey(tone * 0.62), grey(tone), grey(tone * 0.38), if (best > 0) 255 else 0 };
}

/// A printed chart: a star of spokes, bars from coarse to fine, and rows of
/// small marks like text.
fn chart(column: u32, row: u32) [4]u8 {
    const ink = [4]u8{ 22, 24, 30, 255 };
    const paper = [4]u8{ 236, 232, 222, 255 };
    if (column < 6 or row < 6 or column >= texture_side - 6 or row >= texture_side - 6) return .{ 170, 30, 24, 255 };
    const x = @as(f32, @floatFromInt(column)) - 82;
    const y = @as(f32, @floatFromInt(row)) - 82;
    if (x * x + y * y < 66 * 66) return if (@sin(std.math.atan2(y, x) * 24) > 0) ink else paper;
    if (row < 160 and column > 160) {
        const period: u32 = 4 + (row / 28) * 3;
        return if (column % period < period / 2) ink else paper;
    }
    if (row > 168) {
        const line = (row - 168) / 11;
        const mark = column / 5;
        if ((row - 168) % 11 < 7 and column > 14 and column < 240 and noise(mark, line * 7) > 0.28 and (column % 5 > 0) and noise(column, row / 2) > 0.25) return ink;
    }
    return paper;
}
