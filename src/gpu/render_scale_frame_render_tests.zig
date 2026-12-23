//! What a whole frame draws when its scene has fewer pixels than the screen
//! (docs/RENDERING.md → "Render scale"): decals, glass, reflections, sprites,
//! particles and outlines land where they do at the screen's own size, a
//! reflection probe is captured as ever, and the HUD and what a tool reads off
//! the picture are at the screen's size.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const particles = @import("../particles/particles.zig");
const picture_error = @import("picture_error.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;

const width: u32 = 384;
const height: u32 = 216;

const half = rendering_settings.Settings{ .resolution = .{ .scale = 0.5 } };

/// Down at the floor from the front, the wall at the back of the picture.
fn camera() world_renderer.EntityCamera {
    return .lookingAt(math.vec3(0, 2.6, 5.2), math.vec3(0, 0.7, 0));
}

fn thing(world: *World, name: []const u8, shape: []const u8, position: math.Vec, scale: math.Vec, material: components.MaterialComponent) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{ .position = position, .scale = scale });
    var mesh = components.MeshRenderer{};
    mesh.setMesh(shape);
    try world.setComponent(entity, components.MeshRenderer, mesh);
    try world.setComponent(entity, components.MaterialComponent, material);
    return entity;
}

/// Something of every pass of a frame: a floor with a square painted on it, a
/// wall of three colours behind a pane of glass, a ball with an outline, a
/// sprite and a cloud of soft particles.
fn everything(post: ?components.PostProcess) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const eye = try world.createNamedEntity("Camera");
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    if (post) |params| try world.setComponent(eye, components.PostProcess, params);
    try world.setComponent(try world.createNamedEntity("Air"), components.Environment, .{});
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-55)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true });
    _ = try thing(&world, "Floor", "plane", math.vec3(0, 0, 0), math.splat3(1), .{ .base_color = .{ 0.4, 0.42, 0.45, 1 }, .roughness = 0.12 });
    for ([_]math.Vec{ .{ 0.8, 0.1, 0.1, 1 }, .{ 0.1, 0.7, 0.2, 1 }, .{ 0.15, 0.25, 0.9, 1 } }, 0..) |colour, index| {
        const column: f32 = @floatFromInt(index);
        _ = try thing(&world, "Wall", "cube", math.vec3((column - 1) * 1.6, 1, -1.8), math.vec3(1.6, 2, 0.2), .{ .base_color = colour, .roughness = 0.8 });
    }
    _ = try thing(&world, "Pane", "cube", math.vec3(-0.9, 1, -0.6), math.vec3(1.5, 1.6, 0.004), .{ .roughness = 0.05, .transmission = 1 });
    const ball = try thing(&world, "Ball", "sphere", math.vec3(1.7, 0.6, 0.4), math.splat3(1.2), .{ .base_color = .{ 0.9, 0.7, 0.2, 1 }, .roughness = 0.5 });
    try world.setComponent(ball, components.Outline, .{ .width = 20, .color = .{ 0, 0, 0, 1 } });
    const mark = try world.createNamedEntity("Mark");
    try world.setComponent(mark, Transform, Transform.ident.translate(math.vec3(-1.4, 0.1, 1.6)));
    try world.setComponent(mark, components.Decal, .{ .color = .{ 0.95, 0.1, 0.6, 1 }, .size = .{ 1.6, 1, 1.2, 0 } });
    const sign = try world.createNamedEntity("Sign");
    try world.setComponent(sign, Transform, Transform.ident.translate(math.vec3(0.6, 1.5, 0.8)));
    try world.setComponent(sign, components.Sprite, .{ .size = .{ 0.7, 0.5, 0, 0 }, .color = .{ 1, 0.9, 0.1, 1 } });
    const cloud = try world.createNamedEntity("Cloud");
    try world.setComponent(cloud, Transform, Transform.ident.translate(math.vec3(0.5, 0.3, 1.6)));
    try world.setComponent(cloud, components.ParticleEmitter, .{ .rate = 40, .seed = 3, .lifetime = 1, .speed = 0.4, .spread_deg = 40, .size_start = 0.35, .size_end = 0.5, .color_start = .{ 1, 1, 1, 0.5 }, .color_end = .{ 1, 1, 1, 0.3 } });
    for (0..30) |_| particles.tick(&world, 1.0 / 60.0);
    return world;
}

fn draw(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, world: *const World, view: *const world_renderer.EntityCamera, settings: rendering_settings.Settings) ![]u8 {
    return headless.renderToPixelsWithSettings(allocator, renderer, device.instance, world, view.camera(), width, height, 0.5, null, settings);
}

/// The side of the squares two pictures are compared by: what a smaller scene
/// cannot show is the finest detail, not where anything is.
const square = 12;

const Away = struct { most: f64 = 0, column: u32 = 0, row: u32 = 0 };

fn furthestSquare(left: []const u8, right: []const u8) Away {
    var away = Away{};
    for (0..height / square) |row| for (0..width / square) |column| {
        const x: u32 = @intCast(column * square);
        const y: u32 = @intCast(row * square);
        const one = support.meanColor(left, width, x, x + square, y, y + square);
        const other = support.meanColor(right, width, x, x + square, y, y + square);
        for (one, other) |a, b| if (@abs(a - b) > away.most) {
            away = .{ .most = @abs(a - b), .column = x, .row = y };
        };
    };
    return away;
}

test "render_scale: decals, glass, reflections, outlines, sprites and particles land where they do at the screen's size" {
    const device = try headless.sharedDevice();
    for ([_]?components.PostProcess{ null, .{ .ssr = 1, .ssao = 0.6, .bloom = 0.2, .depth_of_field = 0.3, .focus_distance = 5 } }) |post| {
        var world = try everything(post);
        defer world.deinit();
        const view = camera();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        const native = try draw(&renderer, device, &world, &view, .{});
        defer allocator.free(native);
        const smaller = try draw(&renderer, device, &world, &view, half);
        defer allocator.free(smaller);
        const name = if (post == null) "straight" else "post";
        try picture_error.dump(if (post == null) "everything" else "everything-post", native, width, height);
        try picture_error.dump(if (post == null) "everything-half" else "everything-post-half", smaller, width, height);
        const away = furthestSquare(native, smaller);
        if (support.printMode()) std.debug.print("render scale 0.5, everything, {s}: the furthest square is {d:.1} of 255 away, at {d}, {d}\n", .{ name, away.most, away.column, away.row });
        // An edge may land a pixel over, which is a twelfth of a square.
        try std.testing.expect(away.most < 255.0 / @as(f64, square));
    }
}

test "render_scale: a reflection probe is captured as ever, and once" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    for ([_]math.Vec{ .{ 1, 0.1, 0.1, 1 }, .{ 0.1, 1, 0.1, 1 } }, [_]f32{ 2, -2 }) |colour, along| {
        _ = try thing(&world, "Wall", "cube", math.vec3(along, 0, 0), math.vec3(0.1, 4, 4), .{ .base_color = colour, .unlit = true });
    }
    _ = try thing(&world, "Ball", "sphere", math.vec3(0, 0, 0), math.splat3(1.6), .{ .metallic = 1, .roughness = 0 });
    const probe = try world.createNamedEntity("Probe");
    try world.setComponent(probe, Transform, Transform.ident);
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 3.8, 3.8, 3.8, 0 }, .resolution = 64 });
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));

    var plain = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer plain.deinit();
    const wanted = try draw(&plain, device, &world, &view, .{});
    defer allocator.free(wanted);
    // Taken while the scene is drawn smaller, then shown at the screen's size.
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const smaller = try draw(&renderer, device, &world, &view, half);
    defer allocator.free(smaller);
    const later = try draw(&renderer, device, &world, &view, .{});
    defer allocator.free(later);
    try std.testing.expectEqual(@as(u32, 1), renderer.probe_captures_total);
    try reference_picture.expectExact(device.repeats, wanted, later);
    // The ball mirrors the red wall on its right and the green one on its left.
    for ([_][]const u8{ wanted, smaller }) |pixels| {
        const right = support.meanColor(pixels, width, 228, 236, 104, 112);
        const left = support.meanColor(pixels, width, 148, 156, 104, 112);
        try std.testing.expect(right[0] > right[1] + 60 and left[1] > left[0] + 60);
    }
}

test "render_scale: a label is drawn at the screen's size" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer overlay.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    var label = components.Label{ .size = 96, .anchor = .top_left };
    label.setText("Score 128");
    try world.setComponent(try world.createNamedEntity("Readout"), components.Label, label);
    const view = camera();
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]rendering_settings.Settings{ .{}, half }) |*picture, settings| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        picture.* = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, overlay, settings);
    }
    defer for (pictures) |picture| allocator.free(picture);
    try picture_error.dump("label", pictures[0], width, height);
    try picture_error.dump("label-half", pictures[1], width, height);
    var inked: usize = 0;
    var furthest: u32 = 0;
    for (pictures[0], pictures[1], 0..) |one, other, index| {
        furthest = @max(furthest, @abs(@as(i32, one) - other));
        if (index % 4 == 1 and one > 128) inked += 1;
    }
    if (support.printMode()) std.debug.print("render scale 0.5, a label: {d} of 255 at the most away, {d} pixels of ink\n", .{ furthest, inked });
    try std.testing.expect(furthest <= 1);
    try std.testing.expect(inked > 100);
}

test "render_scale: a project's own scale reaches its pictures, and what is read off them is at the size asked for" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Small", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    const Reading = struct {
        fn take(of: *ops_mod.Session) ![2]api.ProbeResult {
            const whole = api.ProbeRequest{ .render_width = width, .render_height = height };
            var corner = whole;
            corner.x = 200;
            corner.y = 120;
            corner.width = 60;
            corner.height = 50;
            return .{ try of.ops().probePixels(whole), try of.ops().probePixels(corner) };
        }
    };
    const native = try Reading.take(session);
    try std.testing.expectEqual(width, renderer.world.pipeline.width);
    try session.ops().setRenderingSettings("{\"resolution\":{\"scale\":0.5}}");
    const smaller = try Reading.take(session);
    try std.testing.expectEqual(width / 2, renderer.world.pipeline.width);
    for (native, smaller) |one, other| {
        try std.testing.expectEqual(one.pixels, other.pixels);
        try std.testing.expectEqual(one.width, other.width);
        try std.testing.expectApproxEqAbs(one.luma_mean, other.luma_mean, 0.01);
        try std.testing.expectApproxEqAbs(one.red_mean, other.red_mean, 0.01);
        try std.testing.expectApproxEqAbs(one.blue_mean, other.blue_mean, 0.01);
    }
}
