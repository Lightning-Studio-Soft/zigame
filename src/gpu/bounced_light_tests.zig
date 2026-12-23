//! Light that bounces, in the picture a renderer makes (`gpu/bounced_light.zig`):
//! where the path tracer and the renderer must agree they do, to the last shade
//! an eye could tell, so that where they don't it is the light that bounced.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const path_tracer = @import("path_tracer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const support = @import("trace_test_support.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 192;
const height: u32 = 128;

fn newRenderer() !WorldRenderer {
    const device = try headless.sharedDevice();
    return .init(allocator, device.device, device.queue);
}

fn stand(world: *World, mesh: []const u8, transform: Transform, material: components.MaterialComponent) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, material);
}

fn painted(colour: [3]f32, metallic: f32, roughness: f32) components.MaterialComponent {
    return .{ .base_color = .{ colour[0], colour[1], colour[2], 1 }, .metallic = metallic, .roughness = roughness };
}

fn shine(world: *World, kind: @FieldType(components.LightComponent, "kind"), transform: Transform, colour: [3]f32, intensity: f32) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    try world.setComponent(entity, components.LightComponent, .{ .kind = kind, .color = .{ colour[0], colour[1], colour[2], 1 }, .intensity = intensity, .range = 14, .inner_cone = 18, .outer_cone = 30 });
}

/// Turned by `yaw`, then tipped by `pitch`: degrees.
fn aimed(position: [3]f32, pitch: f32, yaw: f32) Transform {
    const tipped = Transform.ident.withRotation(math.vec3_right, math.toRadians(pitch));
    const turned = Transform.ident.withRotation(math.vec3_up, math.toRadians(yaw));
    var both = tipped;
    both.rotation = @import("zmath").qmul(tipped.rotation, turned.rotation);
    both.position = math.vec3(position[0], position[1], position[2]);
    return both;
}

/// A sun, a lamp and a spot over shapes of every kind of surface.
fn mixedScene(world: *World) !void {
    try stand(world, "plane", .{ .position = math.vec3(0, 0, 0), .rotation = Transform.ident.rotation, .scale = math.vec3(14, 1, 14) }, painted(.{ 0.6, 0.6, 0.55 }, 0, 0.9));
    try stand(world, "cube", Transform.ident.translate(math.vec3(-1.6, 0.5, 0)), painted(.{ 0.8, 0.2, 0.15 }, 0, 0.5));
    try stand(world, "sphere", Transform.ident.translate(math.vec3(0, 0.6, -0.4)), painted(.{ 0.9, 0.7, 0.3 }, 1, 0.35));
    try stand(world, "cylinder", Transform.ident.translate(math.vec3(1.6, 0.5, 0.2)), painted(.{ 0.2, 0.4, 0.8 }, 0, 0.3));
    var neon = painted(.{ 0.1, 0.1, 0.1 }, 0, 0.6);
    neon.emissive = .{ 0.2, 1, 0.4, 1 };
    neon.emissive_strength = 0.6;
    try stand(world, "torus", Transform.ident.translate(math.vec3(0.4, 0.3, 1.4)), neon);
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -50, 30), .{ 1, 0.95, 0.85 }, 1.6);
    try shine(world, .point, aimed(.{ -2.5, 1.6, 1.8 }, 0, 0), .{ 1, 0.6, 0.3 }, 5);
    try shine(world, .spot, aimed(.{ 3, 3.4, 2 }, -52, 48), .{ 0.4, 0.7, 1 }, 14);
}

/// A sky that lights nothing, so that only the lights do.
fn darkSky(world: *World) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Environment, .{ .sky = .color, .sky_color = .{ 0.05, 0.07, 0.1, 1 }, .ambient_intensity = 0, .reflection_intensity = 0 });
}

/// Looks at the middle of the scenes here.
fn front() world_renderer.EntityCamera {
    return .lookingAt(math.vec3(0, 2.6, 5.4), math.vec3(0, 0.4, 0));
}

fn pixelsOf(renderer: *WorldRenderer, world: *const World, options: ?path_tracer.Options) ![]u8 {
    return pixelsFrom(renderer, world, front(), options);
}

fn pixelsFrom(renderer: *WorldRenderer, world: *const World, view: world_renderer.EntityCamera, options: ?path_tracer.Options) ![]u8 {
    const device = try headless.sharedDevice();
    renderer.path_traced = options;
    defer renderer.path_traced = null;
    return headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), width, height, 0, null);
}

/// A box from corner `low` to corner `high`.
fn build(world: *World, low: [3]f32, high: [3]f32, material: components.MaterialComponent) !void {
    try stand(world, "cube", .{
        .position = math.vec3((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2),
        .rotation = Transform.ident.rotation,
        .scale = math.vec3(high[0] - low[0], high[1] - low[1], high[2] - low[2]),
    }, material);
}

/// A room 6 x 3 x 5 metres, white but for a red wall, with the sun and the sky
/// coming in through a window, a table, a ball of metal and a glossy post.
fn furnishedRoom(world: *World) !void {
    const white = painted(.{ 0.8, 0.8, 0.8 }, 0, 0.9);
    try build(world, .{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, painted(.{ 0.5, 0.4, 0.3 }, 0, 0.7));
    try build(world, .{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, white);
    try build(world, .{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, painted(.{ 0.75, 0.08, 0.06 }, 0, 0.9));
    try build(world, .{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, white);
    try build(world, .{ 0, 0, -0.2 }, .{ 6, 3, 0 }, white);
    try build(world, .{ 0, 0, 5 }, .{ 2, 3, 5.2 }, white);
    try build(world, .{ 4, 0, 5 }, .{ 6, 3, 5.2 }, white);
    try build(world, .{ 2, 0, 5 }, .{ 4, 0.9, 5.2 }, white);
    try build(world, .{ 2, 2.3, 5 }, .{ 4, 3, 5.2 }, white);
    try build(world, .{ -40, -0.4, -40 }, .{ 40, -0.2, 40 }, painted(.{ 0.4, 0.4, 0.4 }, 0, 0.9));
    try build(world, .{ 3.6, 0, 1 }, .{ 4.8, 0.8, 2.2 }, painted(.{ 0.3, 0.5, 0.7 }, 0, 0.6));
    try stand(world, "sphere", Transform.ident.translate(math.vec3(1.3, 0.5, 2.6)), painted(.{ 0.9, 0.75, 0.5 }, 1, 0.3));
    try stand(world, "cylinder", Transform.ident.translate(math.vec3(2.2, 0.5, 0.9)), painted(.{ 0.15, 0.5, 0.25 }, 0, 0.25));
    try shine(world, .directional, aimed(.{ 0, 0, 0 }, -42, 200), .{ 1, 0.92, 0.8 }, 8);
}

const in_room = struct {
    fn view() world_renderer.EntityCamera {
        return .lookingAt(math.vec3(5.4, 1.7, 4.4), math.vec3(0.8, 1.0, 0.6));
    }
};

fn brightSky(world: *World, bounced: components.EnvironmentBouncedLight) !@import("../ecs/sparse_set.zig").Entity {
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.3, 0.5, 1, 1 }, .horizon_color = .{ 0.8, 0.85, 0.9, 1 }, .ground_color = .{ 0.3, 0.28, 0.25, 1 }, .bounced_light = bounced });
    return sky;
}

test "bounced_light: a room lit through its window" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try furnishedRoom(&world);
    const sky = try brightSky(&world, .off);
    const off = try pixelsFrom(&renderer, &world, in_room.view(), null);
    defer allocator.free(off);
    const traced = try pixelsFrom(&renderer, &world, in_room.view(), .{ .samples = 384 });
    defer allocator.free(traced);
    var pictures: [5][]const u8 = undefined;
    pictures[0] = off;
    pictures[4] = traced;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }, pictures[1..4]) |quality, *picture| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        picture.* = try pixelsFrom(&renderer, &world, in_room.view(), null);
    }
    defer for (pictures[1..4]) |picture| allocator.free(picture);
    try lab.showPictures("picture room", width, height, &pictures);
    for (pictures[0..4], [_][]const u8{ "off", "low", "medium", "high" }, [_]f64{ 255, 8, 6.5, 6 }) |picture, name, most| {
        const apart = difference(picture, traced);
        lab.say("picture room {s}: mean {d:.2} over 4 {d:.3} over 16 {d:.3}\n", .{ name, apart.mean, apart.over_4, apart.over_16 });
        try testing.expect(apart.mean < most);
    }
    // Without, the sky lights the room as if it had no walls.
    try testing.expect(difference(off, traced).mean > 100);
}

const Difference = struct {
    /// The mean over every channel, of 255.
    mean: f64,
    /// Shares of the pixels off by more than so much of 255 in some channel.
    over_4: f64,
    over_16: f64,
};

fn difference(first: []const u8, second: []const u8) Difference {
    var sum: f64 = 0;
    var over_4: f64 = 0;
    var over_16: f64 = 0;
    const pixels = first.len / 4;
    for (0..pixels) |pixel| {
        var most: i32 = 0;
        for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |left, right| {
            const apart: i32 = @intCast(@abs(@as(i32, left) - right));
            sum += @floatFromInt(apart);
            most = @max(most, apart);
        }
        over_4 += @floatFromInt(@intFromBool(most > 4));
        over_16 += @floatFromInt(@intFromBool(most > 16));
    }
    const count: f64 = @floatFromInt(pixels);
    return .{ .mean = sum / count / 3, .over_4 = over_4 / count, .over_16 = over_16 / count };
}

test "bounced_light: off, a picture is what it was before anything bounced" {
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    const sky = try brightSky(&world, .off);
    var renderer = try newRenderer();
    defer renderer.deinit();
    const before = try pixelsOf(&renderer, &world, null);
    defer allocator.free(before);
    // Nothing of it was made: no probes, and no pipeline that knows of them.
    try testing.expectEqual(@as(u64, 0), renderer.bounced.byteCount());
    try testing.expect(!renderer.pipeline.lit.probes_ready);

    world.getComponentMut(sky, components.Environment).?.bounced_light = .low;
    const lit = try pixelsOf(&renderer, &world, null);
    defer allocator.free(lit);
    lab.say("off: {d:.3} from on\n", .{difference(before, lit).mean});
    try testing.expect(difference(before, lit).mean > 0.5);
    try testing.expect(renderer.bounced.byteCount() > 0);

    world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
    const after = try pixelsOf(&renderer, &world, null);
    defer allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

test "bounced_light: light that hasn't bounced is the same in both pictures" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    try darkSky(&world);
    const drawn = try pixelsOf(&renderer, &world, null);
    defer allocator.free(drawn);
    const traced = try pixelsOf(&renderer, &world, .{ .samples = 64, .bounces = 0, .jitter = false });
    defer allocator.free(traced);
    const apart = difference(drawn, traced);
    try testing.expect(apart.mean < 0.6);
    try testing.expect(apart.over_16 < 0.01);
}

test "bounced_light: a lone thing gets from the sky in both pictures the same light" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    // Nothing stands near enough to another to throw light at it.
    try stand(&world, "sphere", Transform.ident.translate(math.vec3(-1.1, 0.6, 0)), painted(.{ 0.8, 0.8, 0.8 }, 0, 1));
    try stand(&world, "sphere", Transform.ident.translate(math.vec3(1.1, 0.6, -40)), painted(.{ 0.9, 0.6, 0.3 }, 1, 0.5));
    try stand(&world, "sphere", Transform.ident.translate(math.vec3(1.1, 0.6, 0)), painted(.{ 0.9, 0.6, 0.3 }, 1, 0.5));
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.2, 0.4, 1, 1 }, .horizon_color = .{ 0.8, 0.8, 0.7, 1 }, .ground_color = .{ 0.3, 0.2, 0.1, 1 } });
    const night = try world.createEntity();
    try world.setComponent(night, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    const drawn = try pixelsOf(&renderer, &world, null);
    defer allocator.free(drawn);
    const traced = try pixelsOf(&renderer, &world, .{ .samples = 256, .bounces = 1, .jitter = false });
    defer allocator.free(traced);
    const apart = difference(drawn, traced);
    try testing.expect(apart.mean < 0.6);
    try testing.expect(apart.over_16 < 0.005);
}

test "bounced_light: what the rays don't know, a drawing without light and the look of the camera stay in a traced picture" {
    var renderer = try newRenderer();
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try mixedScene(&world);
    try darkSky(&world);
    var sign = painted(.{ 0.1, 0.9, 0.9 }, 0, 1);
    sign.unlit = true;
    try stand(&world, "cube", Transform.ident.translate(math.vec3(-0.5, 2.1, 0)), sign);
    // Pieces of a burst, each a mesh of its own: rays go through them.
    const burst = try world.createEntity();
    try world.setComponent(burst, Transform, Transform.ident.translate(math.vec3(1.2, 1.9, 1)));
    try world.setComponent(burst, components.ParticleEmitter, .{ .burst = 24, .rate = 0, .seed = 3, .render = .mesh, .color_start = .{ 1, 0.1, 0.8, 1 }, .color_end = .{ 1, 0.1, 0.8, 1 }, .size_start = 0.2, .size_end = 0.2, .speed = 1, .lifetime = 4, .shape = .box, .shape_size = .{ 0.8, 0.8, 0.8, 0 } });
    @import("../particles/particles.zig").tick(&world, 0);
    @import("../particles/particles.zig").tick(&world, 0.4);
    const eye = try world.createEntity();
    try world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try world.setComponent(eye, components.PostProcess, .{ .exposure = 0.4, .ssao = 1, .vignette = 0.3 });
    const drawn = try pixelsOf(&renderer, &world, null);
    defer allocator.free(drawn);
    const traced = try pixelsOf(&renderer, &world, .{ .samples = 64, .bounces = 0, .jitter = false });
    defer allocator.free(traced);
    // How many pixels show the burst's pink, in each picture.
    var pink = [2]f32{ 0, 0 };
    for ([_][]const u8{ drawn, traced }, &pink) |picture, *count| {
        for (0..picture.len / 4) |pixel| {
            const red: u32, const green: u32, const blue: u32 = .{ picture[pixel * 4], picture[pixel * 4 + 1], picture[pixel * 4 + 2] };
            if (red + blue > 4 * green + 40) count.* += 1;
        }
    }
    try testing.expect(pink[0] > 60);
    try testing.expectApproxEqAbs(pink[0], pink[1], pink[0] * 0.05);
    // The sign's own pixels, but for the last bit (one picture went through the occlusion pass).
    for (24..32) |row| for (78..86) |column| {
        const at = (row * width + column) * 4;
        try testing.expect(drawn[at + 1] > 150 and drawn[at] < 150);
        for (drawn[at..][0..3], traced[at..][0..3]) |shown, kept| try testing.expect(@abs(@as(i32, shown) - kept) <= 1);
    };
}
