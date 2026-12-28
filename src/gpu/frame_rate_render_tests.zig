//! A window that holds a frame rate, on a device (docs/RENDERING.md → "Render
//! scale" → "Holding a frame rate"): it draws smaller when the GPU is late and
//! larger when it has time, no step is seen, and a picture somebody asks for is
//! always the project's own.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const Yard = @import("yard_scene.zig").Yard;
const picture_error = @import("picture_error.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");

const allocator = std.testing.allocator;
const width: u32 = 320;
const height: u32 = 180;

const Resolution = rendering_settings.Resolution;
const Settings = rendering_settings.Settings;

fn holding(rate: f32) Settings {
    return .{ .resolution = .{ .scale = 1, .min_scale = 0.4, .max_scale = 1, .frame_rate = rate } };
}

/// A printed sprite, a pane of glass and hanging sparks: what has no surface is
/// known to have changed by how it looks (docs/RENDERING.md → "What has no
/// surface"), and at another size everything looks a little different.
fn hangWithoutSurface(world: *World) !void {
    const sign = try world.createNamedEntity("Sign");
    try world.setComponent(sign, Transform, .{ .position = math.vec3(0.75, 1.2, 2.6) });
    var sprite = components.Sprite{ .size = .{ 1.3, 1.3, 0, 0 } };
    sprite.setTexture("assets/chart.png");
    try world.setComponent(sign, components.Sprite, sprite);
    const pane = try world.createNamedEntity("Pane");
    try world.setComponent(pane, Transform, .{ .position = math.vec3(-0.9, 0.8, 1.8), .scale = math.vec3(1.1, 1.3, 0.01) });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try world.setComponent(pane, components.MeshRenderer, mesh);
    try world.setComponent(pane, components.MaterialComponent, .{ .roughness = 0.05, .transmission = 1 });
    const sparks = try world.createNamedEntity("Sparks");
    try world.setComponent(sparks, Transform, .{ .position = math.vec3(0, 0.3, 2.4) });
    try world.setComponent(sparks, components.ParticleEmitter, .{ .rate = 60, .seed = 5, .lifetime = 1, .speed = 1.6, .spread_deg = 50, .size_start = 0.05, .size_end = 0.03, .color_start = .{ 4, 2, 0.6, 1 }, .color_end = .{ 2, 0.5, 0.1, 0.5 }, .blend = .additive });
    for (0..50) |_| particles.tick(world, 1.0 / 60.0);
}

/// A window on a yard where nothing moves.
const Window = struct {
    yard: Yard,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,

    fn open(watched: bool) !Window {
        const device = try headless.sharedDevice();
        var yard = try Yard.init(.{ .alive = false });
        errdefer yard.deinit();
        try hangWithoutSurface(&yard.world);
        var renderer = yard.renderer(device);
        errdefer renderer.deinit();
        renderer.film = false;
        renderer.frame_rate.on = watched;
        return .{ .yard = yard, .renderer = renderer, .target = try world_renderer.ColorTarget.create(device.device, width, height) };
    }

    fn close(self: *Window) void {
        self.target.deinit();
        self.renderer.deinit();
        self.yard.deinit();
    }

    /// The next frame; how wide its scene was drawn.
    fn draw(self: *Window, settings: Settings) !u32 {
        const loading = self.renderer.assets.resolveEverything();
        defer self.renderer.assets.restoreLoading(loading);
        self.yard.step();
        try self.renderer.renderWithSettings(&self.yard.world, self.yard.camera().camera(), &self.target, self.yard.seconds(), settings);
        return self.renderer.pipeline.width;
    }

    fn picture(self: *Window) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.readback(allocator, device.instance, device.device, device.queue, &self.target);
    }
};

test "picture quality: only the menu measures, manual overrides it and Auto remembers the choice" {
    const variables = @import("../components/variables.zig");
    var window = try Window.open(true);
    defer window.close();
    const renderer = &window.renderer;
    const world = &window.yard.world;
    const rate = &renderer.frame_rate;
    var settings = holding(60);
    settings.resolution.?.quality = .auto;
    settings.resolution.?.quality_when = "menu";
    _ = try window.draw(settings);
    try std.testing.expect(rate.quality.frozen);
    try std.testing.expect(renderer.frame_clock.timers == null);
    const game = try world.createEntity();
    var vars: components.Variables = .{};
    vars.declare("menu").?.number = 1;
    try world.setComponent(game, components.Variables, vars);
    for (0..40) |_| {
        _ = try window.draw(settings);
        renderer.frame_clock.finish();
        if (rate.quality.fixed) break;
    }
    if (renderer.frame_clock.cannot) return error.SkipZigTest;
    try std.testing.expect(rate.quality.fixed);
    try std.testing.expect(rate.heard >= 3);
    const choice = rate.quality.level;
    const scale = rate.hold.scale;
    _ = variables.setNumber(world, "menu", 0);
    _ = try window.draw(settings);
    try std.testing.expect(rate.quality.frozen);
    try std.testing.expectEqual(choice, renderer.picture_quality);
    _ = try window.draw(.{ .resolution = .{ .quality = .low, .scale = 0.6 } });
    try std.testing.expectEqual(.low, renderer.picture_quality);
    _ = try window.draw(settings);
    try std.testing.expectEqual(choice, renderer.picture_quality);
    try std.testing.expectEqual(scale, rate.hold.scale);
    try std.testing.expect(rate.quality.fixed);
    try std.testing.expect(rate.quality.frozen);
}

test "frame rate: a window draws smaller while the GPU is late and larger when it has time, and no step is seen" {
    var window = try Window.open(true);
    defer window.close();
    // A GPU of this test's own, whose frames cost what their pixels do.
    window.renderer.frame_clock.cannot = true;
    const Spell = struct {
        /// What a frame at the screen's size costs; 56.7 may be used.
        milliseconds: f32,
        frames: u32,
        /// How wide the scene is drawn at the end.
        ends: [2]u32,
    };
    const spells = [_]Spell{
        .{ .milliseconds = 120, .frames = 30, .ends = .{ width * 60 / 100, width * 69 / 100 } },
        .{ .milliseconds = 30, .frames = 80, .ends = .{ width, width } },
        .{ .milliseconds = 64, .frames = 20, .ends = .{ width * 85 / 100, width * 94 / 100 } },
        .{ .milliseconds = 200, .frames = 30, .ends = .{ width * 46 / 100, width * 53 / 100 } },
        .{ .milliseconds = 66, .frames = 80, .ends = .{ width * 80 / 100, width * 92 / 100 } },
    };
    var steps: u32 = 0;
    // How far two frames are apart, where the size stayed and where it changed.
    var apart = [2]f64{ 0, 0 };
    var drawn = try window.draw(holding(Resolution.least_rate));
    var shown = try window.picture();
    defer allocator.free(shown);
    for (spells) |spell| {
        for (0..spell.frames) |frame| {
            const share = @as(f32, @floatFromInt(drawn)) / @as(f32, @floatFromInt(width));
            const hold = &window.renderer.frame_rate.hold;
            hold.heardOf(spell.milliseconds * share * share, hold.number);
            const before = drawn;
            drawn = try window.draw(holding(Resolution.least_rate));
            const next = try window.picture();
            const changed = @intFromBool(drawn != before);
            steps += changed;
            // The first frames of all are still gathering their samples.
            if (steps > 0 or frame > 8) apart[changed] = @max(apart[changed], picture_error.rms(shown, next));
            allocator.free(shown);
            shown = next;
        }
        errdefer std.debug.print("\n[frame rate] {d} pixels wide after {d} frames of {d} ms\n", .{ drawn, spell.frames, spell.milliseconds });
        try std.testing.expect(drawn >= spell.ends[0] and drawn <= spell.ends[1]);
    }
    errdefer std.debug.print("\n[frame rate] {d} steps; two frames differ by {d:.2} of 255 at the most, {d:.2} at a step\n", .{ steps, apart[0], apart[1] });
    if (support.printMode()) std.debug.print("frame rate: {d} steps; two frames differ by {d:.2} of 255 at the most, {d:.2} at a step\n", .{ steps, apart[0], apart[1] });
    try std.testing.expect(steps >= 6);
    // Nothing moves here, so neither does the picture, and least of all at a step.
    try std.testing.expect(apart[0] < 4.5 and apart[1] < 3);
}

test "frame rate: no more frames a second are held than the screen shows" {
    // A little more than half of what a twentieth of a second has, and three
    // times what a 120th has.
    const milliseconds = 25;
    for ([_]f32{ 20, 0 }, [_]u32{ width, width * 4 / 10 }) |screen, wide| {
        var window = try Window.open(true);
        defer window.close();
        window.renderer.frame_clock.cannot = true;
        window.renderer.frame_rate.screen = screen;
        var drawn: u32 = 0;
        for (0..40) |_| {
            drawn = try window.draw(holding(120));
            window.renderer.frame_rate.hold.heardOf(milliseconds, window.renderer.frame_rate.hold.number);
        }
        try std.testing.expectEqual(wide, drawn);
    }
}

test "frame rate: the GPU's own times are heard, and nothing is timed without a rate" {
    var window = try Window.open(true);
    defer window.close();
    for (0..3) |_| _ = try window.draw(.{ .resolution = .{ .scale = 0.5 } });
    try std.testing.expect(window.renderer.frame_clock.timers == null);
    for (0..24) |_| {
        const drawn = try window.draw(holding(60));
        try std.testing.expect(drawn >= width * 4 / 10 and drawn <= width);
        window.renderer.frame_clock.finish();
    }
    if (window.renderer.frame_clock.cannot) return error.SkipZigTest;
    if (support.printMode()) std.debug.print("frame rate: {d} answers of the GPU's in 24 frames, {d:.2} ms the usual one\n", .{ window.renderer.frame_rate.heard, window.renderer.frame_rate.hold.usual() orelse 0 });
    try std.testing.expect(window.renderer.frame_rate.heard >= 12);
    // The answers were about the size they were drawn at, not one before it.
    try std.testing.expect(window.renderer.frame_rate.hold.heard > 0);
}

test "frame rate: a picture somebody asks for, and a host nobody watches, keep the project's scale" {
    const device = try headless.sharedDevice();
    const settings = holding(60);
    var pictures: [2][]u8 = .{ &.{}, &.{} };
    defer for (pictures) |picture| allocator.free(picture);
    for (&pictures, [_]bool{ true, false }) |*picture, watched| {
        var window = try Window.open(watched);
        defer window.close();
        window.renderer.frame_clock.cannot = true;
        var drawn: u32 = 0;
        for (0..30) |_| {
            drawn = try window.draw(settings);
            window.renderer.frame_rate.hold.heardOf(1000, window.renderer.frame_rate.hold.number);
        }
        try std.testing.expectEqual(if (watched) width * 4 / 10 else width, drawn);
        picture.* = try window.yard.draw(&window.renderer, device, width, height, settings);
    }
    try reference_picture.expectExact(device.repeats, pictures[1], pictures[0]);
}
