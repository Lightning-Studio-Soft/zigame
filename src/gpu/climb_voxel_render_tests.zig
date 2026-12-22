//! The climb on voxel rock, drawn (docs/RENDERING.md → "Limb IK"): the run of
//! `ops/climb_voxel_fixture.zig` rendered at six moments, from its first holds to
//! standing on the ledge, as the game's camera has the rock at that moment, and
//! the mantle seen along the wall. Every planted contact is on the rock that is
//! drawn, whichever level of detail that has around it: a pea 4 mm out of it is
//! in the picture, and one as far inside is behind the rock.
//!
//! `ZIGAME_CLIMB_PNG_DIR=<folder>` writes `climb_voxel_strip.png` (a magenta dot
//! on every planted contact), `climb_voxel_strip_plain.png` and
//! `climb_voxel_side.png` there to look at. Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const route = @import("../animation/climb_route.zig");
const climb = @import("../animation/climb_fixture.zig");
const fixture = @import("../ops/climb_voxel_fixture.zig");
const Entity = @import("../ecs/world.zig").Entity;
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const presets = @import("../environment/presets.zig");

const allocator = std.testing.allocator;
const frame_width: u32 = 320;
const frame_height: u32 = 400;
/// The moves before which a frame is drawn: those of the mesh climb's strip.
const moments = [_]usize{ 7, 11, 15, 19, 25, route.route.len };
/// And before which it is seen along the wall.
const side_moments = [_]usize{ 18, 19, 21, 23, 24, 26 };

fn cameraFor(at: math.Vec) world_renderer.EntityCamera {
    const target = at + math.vec3(0, 1.0, 0.3);
    return world_renderer.EntityCamera.lookingAt(target + math.vec3(1.7, 0.6, -2.1), target);
}

/// Along the wall, square to it and without perspective.
fn sideCamera() world_renderer.EntityCamera {
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(4, climb.height, 0.35), math.vec3(0, climb.height, 0.35));
    view.mode = .orthographic;
    view.ortho_size = 0.7;
    return view;
}

/// A dot on each planted contact.
fn markContacts(run: *fixture.Run, dots: *std.ArrayList(Entity)) !void {
    const world = &run.session.world;
    for (run.ik().list()) |*limb| {
        if (!limb.planted or !limb.has_contact) continue;
        const dot = try world.createEntity();
        try world.setComponent(dot, components.Transform, .{ .position = limb.contact, .scale = math.vec3(0.08, 0.08, 0.08) });
        var renderer = components.MeshRenderer{ .cast_shadows = false };
        renderer.setMesh("sphere");
        renderer.setMaterial("#ff20e0");
        try world.setComponent(dot, components.MeshRenderer, renderer);
        try dots.append(allocator, dot);
    }
}

/// How far a contact may be from the rock that is drawn there, metres.
const near: f32 = 0.004;
/// The pea's radius, metres.
const pea: f32 = 0.002;

/// Whether the rock is drawn where a limb touches it: a pea whose nearest point
/// is `near` out of it, seen along its normal, is in the picture, and one as far
/// inside is not. The climber is left out of both.
fn drawnUnder(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, run: *fixture.Run, limb: *const components.LimbIkLimb) !bool {
    const world = &run.session.world;
    world.getComponentMut(run.climber, components.MeshRenderer).?.visible = false;
    defer world.getComponentMut(run.climber, components.MeshRenderer).?.visible = true;
    const ball = try world.createEntity();
    defer world.destroyEntity(ball);
    var look = components.MeshRenderer{ .cast_shadows = false };
    look.setMesh("sphere");
    look.setMaterial("#ff20e0");
    try world.setComponent(ball, components.MeshRenderer, look);
    const out = math.normalize3(limb.goal_normal);
    var view = world_renderer.EntityCamera.lookingAt(limb.contact + out * math.splat3(0.04), limb.contact);
    if (@abs(out[1]) > 0.9) view.up = math.vec3(1, 0, 0);
    view.mode = .orthographic;
    view.ortho_size = 0.01;
    view.near = 0.001;
    var in_sight: [2]bool = undefined;
    for ([_]f32{ near, -near }, &in_sight) |way, *seen| {
        try world.setComponent(ball, components.Transform, .{ .position = limb.contact + out * math.splat3(way - pea), .scale = math.vec3(2 * pea, 2 * pea, 2 * pea) });
        const pixels = try headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), 16, 16, 0, null);
        defer allocator.free(pixels);
        const middle = pixels[(8 * 16 + 8) * 4 ..][0..3];
        const green = @as(u32, middle[1]) + 30;
        seen.* = middle[0] > green and middle[2] > green;
    }
    return in_sight[0] and !in_sight[1];
}

fn paste(strip: []u8, strip_width: usize, slot: usize, frame: []const u8) void {
    for (0..frame_height) |row| {
        @memcpy(strip[(row * strip_width + slot * frame_width) * 4 ..][0 .. frame_width * 4], frame[row * frame_width * 4 ..][0 .. frame_width * 4]);
    }
}

test "climb_voxel_render: six moments of the climb on voxel rock and the mantle from the side" {
    const device = try headless.sharedDevice();
    var run: fixture.Run = undefined;
    try run.init(allocator);
    defer run.deinit();
    run.measured = false;
    const session = run.session;
    // From behind the climber, high on the left: the face is in the sun.
    for (session.world.entitiesWith(components.LightComponent)) |light| session.world.destroyEntity(light);
    const sun = try session.world.createNamedEntity("Sun");
    try session.world.setComponent(sun, components.Transform, .{ .rotation = presets.rotationToward(math.normalize3(math.vec3(-0.5, -0.75, 0.6))) });
    try session.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.4 });
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(run.root);
    renderer.chunk_source = &session.procgen.registry;

    const strip_width = frame_width * moments.len;
    const strip = try allocator.alloc(u8, strip_width * frame_height * 4);
    defer allocator.free(strip);
    const plain_strip = try allocator.alloc(u8, strip_width * frame_height * 4);
    defer allocator.free(plain_strip);
    const side_width = frame_width * side_moments.len;
    const side_strip = try allocator.alloc(u8, side_width * frame_height * 4);
    defer allocator.free(side_strip);

    var on_the_rock: usize = 0;
    var off_the_rock: usize = 0;
    var index: usize = 0;
    var side_index: usize = 0;
    while (index < moments.len or side_index < side_moments.len) {
        const moment = @min(if (index < moments.len) moments[index] else route.route.len + 1, if (side_index < side_moments.len) side_moments[side_index] else route.route.len + 1);
        while (run.driver.move < moment and run.frames < 60 * 60) try run.step();
        session.flushProcgen(null);
        if (side_index < side_moments.len and side_moments[side_index] == moment) {
            const seen = try headless.renderToPixels(allocator, &renderer, device.instance, &session.world, sideCamera().camera(), frame_width, frame_height, 0, null);
            defer allocator.free(seen);
            paste(side_strip, side_width, side_index, seen);
            side_index += 1;
        }
        for (run.ik().list()) |*limb| {
            if (!limb.planted or !limb.has_contact) continue;
            if (try drawnUnder(device, &renderer, &run, limb)) {
                on_the_rock += 1;
                continue;
            }
            std.debug.print("before move {d}: the rock drawn at the {s} is more than {d:.0} mm away from it\n", .{ moment, limb.getName(), near * 1000 });
            off_the_rock += 1;
        }
        if (index >= moments.len or moments[index] != moment) continue;
        defer index += 1;
        const at = session.world.getComponent(run.climber, components.Transform).?.position;
        const view = cameraFor(at);
        const plain = try headless.renderToPixels(allocator, &renderer, device.instance, &session.world, view.camera(), frame_width, frame_height, 0, null);
        defer allocator.free(plain);
        paste(plain_strip, strip_width, index, plain);
        var dots: std.ArrayList(Entity) = .empty;
        defer dots.deinit(allocator);
        try markContacts(&run, &dots);
        const marked = try headless.renderToPixels(allocator, &renderer, device.instance, &session.world, view.camera(), frame_width, frame_height, 0, null);
        defer allocator.free(marked);
        for (dots.items) |dot| session.world.destroyEntity(dot);
        paste(strip, strip_width, index, marked);
    }
    keep("climb_voxel_strip", strip, strip_width);
    keep("climb_voxel_strip_plain", plain_strip, strip_width);
    keep("climb_voxel_side", side_strip, side_width);
    try std.testing.expectEqual(@as(usize, 0), off_the_rock);
    try std.testing.expect(on_the_rock >= 24);
}

/// With `ZIGAME_CLIMB_PNG_DIR` set, a strip is written there to look at.
fn keep(name: []const u8, rgba: []u8, width: usize) void {
    const folder = std.c.getenv("ZIGAME_CLIMB_PNG_DIR") orelse return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{ std.mem.span(folder), name }) catch return;
    for (0..rgba.len / 4) |pixel| rgba[pixel * 4 + 3] = 255;
    const encoded = png.encodeRgba(allocator, @intCast(width), frame_height, rgba) catch return;
    defer allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded }) catch return;
    std.debug.print("wrote {s}\n", .{path});
}
