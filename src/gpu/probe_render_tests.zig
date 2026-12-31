//! **Reflection probes on a real device** (docs/RENDERING.md → "Reflection
//! probes"): a mirror ball in a room of coloured walls reflects the room —
//! the wall behind the camera at its centre, the side walls at its sides —
//! when a `ReflectionProbe` holds it, and is captured again only when the
//! probe changes. Every probe is read at points projected through the
//! renderer's own view-projection.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const gpu_errors = @import("gpu_errors.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const width: u32 = 160;
const height: u32 = 160;

/// Inside the room, 2.5 m in front of the ball, looking at it.
const camera: world_renderer.EntityCamera = .{
    .pos = .{ 0, 0, 2.5, 0 },
    .forward = .{ 0, 0, -1, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.2,
    .near = 0.05,
    .far = 100,
};

fn wall(world: *World, colour: []const u8, position: math.Vec, scale: math.Vec) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = position, .scale = scale });
    var renderer = components.MeshRenderer{ .cast_shadows = false, .receive_shadows = false };
    renderer.setMesh("cube");
    renderer.setMaterial(colour);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, .{ .unlit = true });
}

/// A 6 m room: +X red, -X green, +Y white, -Y grey, +Z blue (behind the
/// camera), -Z yellow; a mirror ball of radius 1 at its centre.
fn room(world: *World) !Entity {
    const thick: f32 = 0.2;
    const span: f32 = 6.4;
    try wall(world, "#ff0000", math.vec3(3, 0, 0), math.vec3(thick, span, span));
    try wall(world, "#00ff00", math.vec3(-3, 0, 0), math.vec3(thick, span, span));
    try wall(world, "#ffffff", math.vec3(0, 3, 0), math.vec3(span, thick, span));
    try wall(world, "#404040", math.vec3(0, -3, 0), math.vec3(span, thick, span));
    try wall(world, "#0000ff", math.vec3(0, 0, 3), math.vec3(span, span, thick));
    try wall(world, "#ffff00", math.vec3(0, 0, -3), math.vec3(span, span, thick));
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(2, 2, 2) });
    var renderer = components.MeshRenderer{};
    renderer.setMesh("sphere");
    renderer.setMaterial("#ffffff");
    try world.setComponent(ball, components.MeshRenderer, renderer);
    try world.setComponent(ball, components.MaterialComponent, .{ .metallic = 1, .roughness = 0 });
    return ball;
}

fn addProbe(world: *World) !Entity {
    const probe = try world.createNamedEntity("Probe");
    try world.setComponent(probe, Transform, Transform.ident);
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 5, 5, 5, 0 }, .resolution = 64 });
    return probe;
}

/// Mean colour of the 3x3 patch where the ball's surface point with outward
/// normal `normal` lands.
fn ballColour(pixels: []const u8, normal: math.Vec) [3]f64 {
    var view = camera;
    const view_proj = zm.mul(view.viewMatrix(), view.projectionMatrix(1));
    const point = math.normalize3(normal);
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    const x: u32 = @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)));
    const y: u32 = @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * @as(f32, @floatFromInt(height)));
    return support.meanColor(pixels, width, x - 1, x + 2, y - 1, y + 2);
}

const Reading = struct { centre: [3]f64, right: [3]f64, left: [3]f64, above: [3]f64 };

fn read(pixels: []const u8) Reading {
    return .{
        .centre = ballColour(pixels, math.vec3(0, 0, 1)),
        .right = ballColour(pixels, math.vec3(0.5, 0, 0.866)),
        .left = ballColour(pixels, math.vec3(-0.5, 0, 0.866)),
        .above = ballColour(pixels, math.vec3(0, 0.5, 0.866)),
    };
}

fn report(label: []const u8, reading: Reading) void {
    std.debug.print("\n[probe] {s}: centre {d:.0},{d:.0},{d:.0} right {d:.0},{d:.0},{d:.0} left {d:.0},{d:.0},{d:.0} above {d:.0},{d:.0},{d:.0}\n", .{
        label,
        reading.centre[0],
        reading.centre[1],
        reading.centre[2],
        reading.right[0],
        reading.right[1],
        reading.right[2],
        reading.left[0],
        reading.left[1],
        reading.left[2],
        reading.above[0],
        reading.above[1],
        reading.above[2],
    });
}

/// The ball shows the room, each wall where a mirror puts it.
fn expectRoomReflected(reading: Reading) !void {
    // Straight back at the camera: the blue wall behind it.
    try std.testing.expect(reading.centre[2] > reading.centre[0] + 60 and reading.centre[2] > reading.centre[1] + 60);
    // Turned right, it looks right: the red wall; left, the green one.
    try std.testing.expect(reading.right[0] > reading.right[1] + 60 and reading.right[0] > reading.right[2] + 60);
    try std.testing.expect(reading.left[1] > reading.left[0] + 60 and reading.left[1] > reading.left[2] + 60);
    // Turned up: the white ceiling — bright in every channel.
    try std.testing.expect(reading.above[0] > 120 and reading.above[1] > 120 and reading.above[2] > 120);
}

test "a mirror ball inside a probe reflects the room around it; without one it does not" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try room(&world);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;

    const bare = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    defer allocator.free(bare);
    const without = read(bare);
    if (support.printMode()) report("no probe", without);
    // No probe, no Environment: the flat ambient grey, the same everywhere.
    try std.testing.expect(@abs(without.centre[2] - without.centre[0]) < 20);

    _ = try addProbe(&world);
    const probed = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    defer allocator.free(probed);
    const with = read(probed);
    errdefer report("probe", with);
    if (support.printMode()) report("probe", with);
    try expectRoomReflected(with);
}

test "a probe reflects the room under an Environment too, in place of the sky" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try room(&world);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{});
    _ = try addProbe(&world);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    const reading = read(pixels);
    errdefer report("probe + Environment", reading);
    if (support.printMode()) report("probe + Environment", reading);
    try expectRoomReflected(reading);
}

test "a probe reflects a wall the right way up" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    var view = camera;
    _ = try room(&world);
    _ = try addProbe(&world);
    // In front of the blue wall behind the camera: red over the eye's height,
    // green under it. And the same beside the ball, on the right.
    try wall(&world, "#ff0000", math.vec3(0, 1.4, 2.8), math.vec3(5.6, 2.8, 0.1));
    try wall(&world, "#00ff00", math.vec3(0, -1.4, 2.8), math.vec3(5.6, 2.8, 0.1));
    try wall(&world, "#ff0000", math.vec3(2.8, 1.4, 0), math.vec3(0.1, 2.8, 5.4));
    try wall(&world, "#00ff00", math.vec3(2.8, -1.4, 0), math.vec3(0.1, 2.8, 5.4));
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    const back = [2][3]f64{ ballColour(pixels, math.vec3(0, 0.15, 1)), ballColour(pixels, math.vec3(0, -0.15, 1)) };
    const side = [2][3]f64{ ballColour(pixels, math.vec3(0.6, 0.15, 0.866)), ballColour(pixels, math.vec3(0.6, -0.15, 0.866)) };
    std.debug.print("\n[probe] a wall red over green: {any} over {any} behind the camera, {any} over {any} beside\n", .{ back[0], back[1], side[0], side[1] });
    for ([_][2][3]f64{ back, side }) |pair| {
        try std.testing.expect(pair[0][0] > pair[0][1] + 60);
        try std.testing.expect(pair[1][1] > pair[1][0] + 60);
    }
}

test "a probe one of whose pictures a GPU error drops is captured again" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try room(&world);
    _ = try addProbe(&world);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    // The first thing a frame submits is what the probe sees on its first side.
    gpu_errors.report("validation", "one a test makes");
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null));
    try std.testing.expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
    const after = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null);
    defer allocator.free(after);
    try expectRoomReflected(read(after));
    // Once was enough.
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null));
    try std.testing.expectEqual(@as(u32, 2), renderer.probe_captures_total);
}

test "a probe's step to its new capture that a GPU error drops is taken by the next picture" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try room(&world);
    const entity = try addProbe(&world);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null));
    const capture = renderer.probes.getPtr(entity) orelse return error.NoCapture;
    const prefilter = &renderer.probe_prefilter;
    capture.goOver(prefilter, 1);
    for ([_]f32{ 0.6, 1 }, 2..) |shows, second| {
        const before = .{ capture.shows, capture.shown_at };
        const time: f32 = @floatFromInt(second);
        gpu_errors.refuseForTest(0, 1);
        capture.goOn(prefilter, 1, 0, time, 0.6);
        try std.testing.expectEqual(before, .{ capture.shows, capture.shown_at });
        // What it goes over from is still there.
        try std.testing.expect(capture.before != null);
        capture.goOn(prefilter, 1, 0, time, 0.6);
        try std.testing.expectEqual(.{ shows, time }, .{ capture.shows, capture.shown_at });
    }
    try std.testing.expect(capture.before == null);
}

test "a probe whose old capture a GPU error keeps from being copied shows it on, and never goes over from black" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try room(&world);
    const entity = try addProbe(&world);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 0, null));
    const capture = renderer.probes.getPtr(entity) orelse return error.NoCapture;
    const prefilter = &renderer.probe_prefilter;
    // One it goes over from already, and one it doesn't.
    for ([_]bool{ false, true }) |on_its_way| {
        if (on_its_way) capture.goOver(prefilter, 1);
        gpu_errors.refuseForTest(0, 1);
        capture.goOver(prefilter, 2);
        try std.testing.expect(capture.before == null);
        try std.testing.expectEqual(1, capture.shows);
    }
    const after = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), width, height, 3, null);
    defer allocator.free(after);
    try expectRoomReflected(read(after));
    // The next one asks the card anew.
    capture.goOver(prefilter, 4);
    try std.testing.expect(capture.before != null and capture.shows == 0);
}

test "a probe is captured once, again when it moves, and every frame only when realtime" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try room(&world);
    const probe = try addProbe(&world);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    for (0..3) |_| {
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), 32, 32, 0, null);
        allocator.free(pixels);
    }
    try std.testing.expectEqual(@as(u32, 1), renderer.probe_captures_total);

    const transform = world.getComponentMut(probe, Transform) orelse return error.NoTransform;
    transform.position = math.vec3(0.5, 0, 0);
    const moved = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), 32, 32, 0, null);
    allocator.free(moved);
    try std.testing.expectEqual(@as(u32, 2), renderer.probe_captures_total);

    const settings = world.getComponentMut(probe, components.ReflectionProbe) orelse return error.NoProbe;
    settings.realtime = true;
    for (0..2) |_| {
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), 32, 32, 0, null);
        allocator.free(pixels);
    }
    try std.testing.expectEqual(@as(u32, 4), renderer.probe_captures_total);

    // The probe gone: its capture is dropped, and nothing is captured again.
    world.removeComponent(probe, components.ReflectionProbe);
    const after = try headless.renderToPixels(allocator, &renderer, device.instance, &world, view.camera(), 32, 32, 0, null);
    allocator.free(after);
    try std.testing.expectEqual(@as(usize, 0), renderer.probes.count());
    try std.testing.expectEqual(@as(u32, 4), renderer.probe_captures_total);
}
