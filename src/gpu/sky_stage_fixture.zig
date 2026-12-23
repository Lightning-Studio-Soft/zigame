//! What the render tests of the sky's weather share: flat land under a sky and
//! a sun, a window's target, and the measures of a picture
//! (`clouds_render_tests.zig`, `downfall_render_tests.zig`).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
pub const width: u32 = 160;
pub const height: u32 = 90;
const Clouds = components.Clouds;
const Environment = components.Environment;
const EntityCamera = world_renderer.EntityCamera;

/// A sky over flat land, a sun, a renderer and a window's target.
pub const Stage = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    world: World,
    target: world_renderer.ColorTarget,
    view: EntityCamera,
    sky: Entity,
    time: f32 = 0,
    /// All there is to draw, also on a processor that plays a graphics card.
    settings: rendering_settings.Settings = .{ .weather_quality = .high },

    pub fn init(described: Environment) !Stage {
        const device = headless.sharedDevice() catch |err| {
            std.debug.print("no GPU ({s}); skipping a render test of the sky\n", .{@errorName(err)});
            return error.SkipZigTest;
        };
        var world = World.init(allocator);
        errdefer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, Environment, described);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .ident);
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        errdefer renderer.deinit();
        return .{
            .device = device,
            .renderer = renderer,
            .world = world,
            .target = try .create(device.device, width, height),
            .view = lookingFrom(.{ 0, 30, 0 }, .{ 0, 280, -1000 }),
            .sky = sky,
        };
    }

    pub fn deinit(self: *Stage) void {
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
    }

    pub fn cloud(self: *Stage, described: Clouds) !void {
        try self.world.setComponent(self.sky, Clouds, described);
    }

    pub fn block(self: *Stage, at: [3]f32, size: [3]f32, material: []const u8) !void {
        const entity = try self.world.createNamedEntity("Block");
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial(material);
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(size[0], size[1], size[2])));
        try self.world.setComponent(entity, components.MeshRenderer, mesh);
    }

    /// One of the engine's own shapes with a `Material` of its own.
    pub fn thing(self: *Stage, shape: []const u8, at: [3]f32, size: [3]f32, material: components.MaterialComponent) !void {
        const entity = try self.world.createNamedEntity("Thing");
        var mesh = components.MeshRenderer{};
        mesh.setMesh(shape);
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(size[0], size[1], size[2])));
        try self.world.setComponent(entity, components.MeshRenderer, mesh);
        try self.world.setComponent(entity, components.MaterialComponent, material);
    }

    pub fn land(self: *Stage) !void {
        try self.block(.{ 0, -0.5, 0 }, .{ 60_000, 1, 60_000 }, "#6f8a55");
    }

    /// One frame of the window, a sixtieth of a second after the last.
    pub fn frame(self: *Stage) !void {
        try self.renderer.renderWithSettings(&self.world, self.view.camera(), &self.target, self.time, self.settings);
        self.time += 1.0 / 60.0;
    }

    /// What the window shows. Caller frees.
    pub fn shown(self: *Stage) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    /// One picture taken by itself. Caller frees.
    pub fn picture(self: *Stage) ![]u8 {
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &self.world, self.view.camera(), width, height, self.time, null, self.settings);
    }
};

pub fn lookingFrom(eye: [3]f32, at: [3]f32) EntityCamera {
    var view = EntityCamera.lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(at[0], at[1], at[2]));
    view.far = 60_000;
    return view;
}

pub const noon = Environment{ .sky = .atmosphere, .time_of_day = 12, .sun_tilt = 0 };

/// The mean of a rectangle of a picture `wide` pixels across, 0 to 255.
pub fn mean(pixels: []const u8, wide: u32, x0: u32, y0: u32, w: u32, h: u32) [3]f64 {
    var sum: [3]f64 = @splat(0);
    for (y0..y0 + h) |y| for (x0..x0 + w) |x| {
        for (0..3) |channel| sum[channel] += @floatFromInt(pixels[(y * wide + x) * 4 + channel]);
    };
    for (&sum) |*channel| channel.* /= @floatFromInt(@as(u64, w) * h);
    return sum;
}

pub fn brightness(pixels: []const u8, x0: u32, y0: u32, w: u32, h: u32) f64 {
    const color = mean(pixels, width, x0, y0, w, h);
    return (color[0] + color[1] + color[2]) / 3;
}

/// The mean step between two pictures' bytes.
pub fn apart(one: []const u8, other: []const u8) f64 {
    var sum: f64 = 0;
    for (one, other) |a, b| sum += @abs(@as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b)));
    return sum / @as(f64, @floatFromInt(one.len));
}

/// **A yard a person would like to see**, for a picture large enough to judge
/// a look by: a house with a porch, a tree, a lamp, a fence, and a hollow in the
/// paving where water stands; by day, or lit by the lamp and the porch's light.
pub fn yard(name: []const u8, hour: f32, there: components.Weather) !void {
    const wide = 1280;
    const tall = 720;
    const night = hour < 5 or hour > 19;
    var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = hour });
    defer stage.deinit();
    try stage.cloud(.{});
    const paving = components.MaterialComponent{ .base_color = .{ 0.2, 0.19, 0.18, 1 }, .roughness = 0.9 };
    const grass = components.MaterialComponent{ .base_color = .{ 0.13, 0.2, 0.07, 1 }, .roughness = 1 };
    const plaster = components.MaterialComponent{ .base_color = .{ 0.55, 0.47, 0.36, 1 }, .roughness = 0.9 };
    const wood = components.MaterialComponent{ .base_color = .{ 0.2, 0.11, 0.06, 1 }, .roughness = 0.75 };
    const tiles = components.MaterialComponent{ .base_color = .{ 0.33, 0.1, 0.06, 1 }, .roughness = 0.7 };
    const leaves = components.MaterialComponent{ .base_color = .{ 0.07, 0.16, 0.04, 1 }, .roughness = 0.9 };
    const metal = components.MaterialComponent{ .base_color = .{ 0.12, 0.13, 0.14, 1 }, .roughness = 0.4, .metallic = 1 };
    // Paving around a hollow five centimetres deep, and grass beyond it.
    try stage.thing("cube", .{ 0, -0.55, 0 }, .{ 400, 1, 400 }, paving);
    try stage.thing("cube", .{ -5.4, -0.05, 0 }, .{ 9, 0.1, 30 }, paving);
    try stage.thing("cube", .{ 5.6, -0.05, 0 }, .{ 9, 0.1, 30 }, paving);
    try stage.thing("cube", .{ 0.1, -0.05, 7 }, .{ 2, 0.1, 16 }, paving);
    try stage.thing("cube", .{ 0.1, -0.05, -9.5 }, .{ 2, 0.1, 11 }, paving);
    for ([_][3]f32{ .{ -60, 0, 0 }, .{ 60, 0, 0 }, .{ 0, 0, -65 } }) |at| try stage.thing("cube", at, .{ if (at[0] == 0) 220 else 100, 0.2, if (at[0] == 0) 100 else 200 }, grass);
    // The house, its roof and its porch.
    try stage.thing("cube", .{ -5.5, 1.75, -9 }, .{ 6, 3.5, 6 }, plaster);
    try stage.thing("cube", .{ -5.5, 3.6, -9 }, .{ 7, 0.25, 7 }, tiles);
    try stage.thing("cube", .{ -5.5, 2.75, -4.7 }, .{ 6.6, 0.15, 3 }, tiles);
    for ([_]f32{ -8.5, -2.5 }) |x| try stage.thing("cube", .{ x, 1.35, -3.4 }, .{ 0.18, 2.7, 0.18 }, wood);
    try stage.thing("cube", .{ -5.5, 1.05, -5.98 }, .{ 1.1, 2.1, 0.1 }, wood);
    try stage.thing("cube", .{ -7.2, 0.35, -4.6 }, .{ 1.5, 0.5, 0.6 }, wood);
    // The tree.
    try stage.thing("cylinder", .{ 4.6, 1.2, -8 }, .{ 0.45, 2.6, 0.45 }, wood);
    for ([_][4]f32{ .{ 4.6, 3.6, -8, 3.4 }, .{ 5.7, 3.1, -7.4, 2.3 }, .{ 3.6, 3.2, -8.6, 2.4 }, .{ 4.8, 4.8, -8.2, 2.3 } }) |crown|
        try stage.thing("sphere", crown[0..3].*, @splat(crown[3]), leaves);
    // A fence, crates and a ball.
    for (0..9) |index| {
        const x = -1.5 + @as(f32, @floatFromInt(index)) * 1.6;
        try stage.thing("cube", .{ x, 0.55, -13 }, .{ 0.14, 1.1, 0.14 }, wood);
    }
    for ([_]f32{ 0.45, 0.9 }) |y| try stage.thing("cube", .{ 5, y, -13 }, .{ 13.2, 0.12, 0.06 }, wood);
    try stage.thing("cube", .{ 3.1, 0.4, -3.6 }, .{ 0.8, 0.8, 0.8 }, wood);
    try stage.thing("cube", .{ 3.9, 0.3, -3.1 }, .{ 0.6, 0.6, 0.6 }, tiles);
    try stage.thing("sphere", .{ -1.6, 0.35, -2.2 }, @splat(0.7), .{ .base_color = .{ 0.6, 0.08, 0.05, 1 }, .roughness = 0.35 });
    // The lamp.
    try stage.thing("cylinder", .{ 1.9, 1.7, -6.2 }, .{ 0.12, 3.4, 0.12 }, metal);
    const shine: f32 = if (night) 12 else 0;
    try stage.thing("sphere", .{ 1.9, 3.5, -6.2 }, @splat(0.34), .{ .base_color = .{ 0.9, 0.85, 0.7, 1 }, .emissive = .{ 1, 0.7, 0.38, 1 }, .emissive_strength = shine });
    if (night) {
        for (stage.world.entitiesWith(components.LightComponent)) |entity| stage.world.getComponentMut(entity, components.LightComponent).?.intensity = 0;
        for ([_][4]f32{ .{ 1.9, 3.15, -6.0, 45 }, .{ -5.5, 2.4, -4.6, 9 } }) |lamp| {
            const light = try stage.world.createNamedEntity("Lamp");
            try stage.world.setComponent(light, Transform, Transform.ident.translate(math.vec3(lamp[0], lamp[1], lamp[2])));
            try stage.world.setComponent(light, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.72, 0.4, 1 }, .intensity = lamp[3], .range = 20 });
        }
    }
    try stage.world.setComponent(stage.sky, components.Weather, there);
    stage.view = lookingFrom(.{ 0.2, 1.7, 4.2 }, .{ -0.1, 1.35, -6 });
    stage.time = 3;
    const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, .{
        .weather_quality = .high,
        .post_process = .{ .ssr = 1, .bloom = 0.2, .fxaa = true },
    });
    defer allocator.free(pixels);
    try keep(name, wide, tall, pixels);
}

/// Write a picture for a person to look at, where one is asked for.
pub fn keep(name: []const u8, wide: u32, tall: u32, pixels: []const u8) !void {
    const io = blocking_io.io();
    const folder = if (std.c.getenv("ZIGAME_TRY_OUT")) |asked| std.mem.span(asked) else "try-out";
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch return;
    defer dir.close(io);
    const bytes = try png.encodeRgba(allocator, wide, tall, pixels);
    defer allocator.free(bytes);
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
}
