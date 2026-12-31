//! What the crowd's draw path actually puts on screen, measured on a real
//! device (docs/SCALE.md → "Drawing"): a crowd's units are drawn where their
//! rows say, wearing the crowd's material; a crowd with no units draws
//! nothing; and the debug `flow_field` layer reaches the picture through the
//! same overlay pass as every other layer. The same "render, change one thing,
//! render again" approach as `gpu/particle_render_tests.zig`.
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const crowd = @import("crowd.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const refused_stills = @import("../gpu/refused_stills.zig");
const render_support = @import("../gpu/render_test_support.zig");
const crowd_draw_mod = @import("../gpu/crowd_draw.zig");
const gpu_errors = @import("../gpu/gpu_errors.zig");

const allocator = std.testing.allocator;
const width: u32 = 160;
const height: u32 = 120;

/// Mean RGB (0..255) of the 9×9 patch around a pixel.
fn patchRgb(pixels: []const u8, cx: u32, cy: u32) [3]f32 {
    var total = [3]f32{ 0, 0, 0 };
    var samples: f32 = 0;
    var row = cy - 4;
    while (row <= cy + 4) : (row += 1) {
        var column = cx - 4;
        while (column <= cx + 4) : (column += 1) {
            const index = (row * width + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
            samples += 1;
        }
    }
    for (&total) |*channel| channel.* /= samples;
    return total;
}

fn lumaOf(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

/// Straight down at the origin from 12 m up: the ground plane fills the frame.
fn topCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 12, 0.01), math.vec3(0, 0, 0));
}

fn renderWorld(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = topCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

const Scene = struct {
    world: World,
    crowds: crowd.Crowds,
    swarm: u32,

    /// A ground plane, a sun and a crowd of `count` units packed in a 2 m disc
    /// west of the origin, wearing `material`.
    fn init(count: u32, material: []const u8) !Scene {
        return initSpread(count, 2, material);
    }

    /// `init` over a disc of `spread` metres.
    fn initSpread(count: u32, spread: f32, material: []const u8) !Scene {
        var world = World.init(allocator);
        errdefer world.deinit();
        const ground = try world.createNamedEntity("Ground");
        try world.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0) });
        var floor = components.MeshRenderer{};
        floor.setMesh("plane");
        floor.setMaterial("black");
        try world.setComponent(ground, components.MeshRenderer, floor);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1.2) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
        const swarm = try world.createNamedEntity("Swarm");
        try world.setComponent(swarm, Transform, .{ .position = math.vec3(-3, 0, 0) });
        var settings = components.Crowd{ .capacity = 4096, .spawn_at_start = count, .spawn_radius = spread, .region_size = 40, .radius = 0.4, .unit_height = 1 };
        @memcpy(settings.material[0..material.len], material);
        settings.material[material.len] = 0;
        settings.material_len = @intCast(material.len);
        try world.setComponent(swarm, components.Crowd, settings);
        var crowds = crowd.Crowds.init(allocator, std.testing.io);
        crowds.threads = 1;
        errdefer crowds.deinit();
        try crowds.sync(&world);
        return .{ .world = world, .crowds = crowds, .swarm = swarm };
    }

    fn deinit(self: *Scene) void {
        self.crowds.deinit();
        self.world.deinit();
    }
};

test "a crowd's units are drawn where their rows are, in the crowd's material; none draws nothing" {
    const device = try headless.sharedDevice();

    var empty = try Scene.init(0, "orange");
    defer empty.deinit();
    const bare = try renderWorld(device, &empty.world);
    defer allocator.free(bare);

    var packed_scene = try Scene.init(2000, "orange");
    defer packed_scene.deinit();
    try std.testing.expectEqual(@as(u32, 2000), packed_scene.crowds.instanceOf(packed_scene.swarm).?.sim.aliveCount());
    const drawn = try renderWorld(device, &packed_scene.world);
    defer allocator.free(drawn);

    // The disc is 3 m west of the centre: at 12 m up with a 60° lens the
    // frame spans about 13.9 m, so it sits around a third of the way in.
    const west_x: u32 = width / 2 - 34;
    const west_y: u32 = height / 2;
    const bare_west = patchRgb(bare, west_x, west_y);
    const drawn_west = patchRgb(drawn, west_x, west_y);
    std.debug.print("crowd render: west patch {d:.0}/{d:.0}/{d:.0} bare -> {d:.0}/{d:.0}/{d:.0} drawn\n", .{ bare_west[0], bare_west[1], bare_west[2], drawn_west[0], drawn_west[1], drawn_west[2] });
    try std.testing.expect(lumaOf(drawn_west) > lumaOf(bare_west) + 30);
    // Orange: red above blue by a wide margin.
    try std.testing.expect(drawn_west[0] > drawn_west[2] + 40);
    // East of the origin nothing stands: the two frames agree there.
    const east = patchRgb(drawn, width / 2 + 40, height / 2);
    const bare_east = patchRgb(bare, width / 2 + 40, height / 2);
    try std.testing.expect(@abs(lumaOf(east) - lumaOf(bare_east)) < 4);

    // Another material reads as another colour on the same rows.
    var blue_scene = try Scene.init(2000, "blue");
    defer blue_scene.deinit();
    const blue = try renderWorld(device, &blue_scene.world);
    defer allocator.free(blue);
    const blue_west = patchRgb(blue, west_x, west_y);
    try std.testing.expect(blue_west[2] > blue_west[0] + 40);
}

test "in a still picture a crowd stands on the hill it is on, not at its own height inside it, drawn either way" {
    const device = try headless.sharedDevice();
    var scene = try Scene.init(2000, "orange");
    defer scene.deinit();
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.removeComponent(ground, components.MeshRenderer);
    try scene.world.setComponent(ground, components.Terrain, .{ .size = 40, .resolution = 32, .height = 2, .frequency = 0.05, .octaves = 2, .seed = 4 });
    // The lowest of the ground is three metres above the crowd's own height.
    try scene.world.setComponent(ground, Transform, .{ .position = math.vec3(0, 4, 0) });
    try scene.crowds.sync(&scene.world);
    for ([_]bool{ true, false }) |gpu_driven| {
        const pixels = try renderWith(device, &scene.world, topCamera(), gpu_driven, true);
        defer allocator.free(pixels);
        // Three metres west, seen from eight metres above instead of twelve.
        const west = patchRgb(pixels, width / 2 - 50, height / 2);
        errdefer std.debug.print("drawn by the graphics card {}: {d:.0}/{d:.0}/{d:.0}\n", .{ gpu_driven, west[0], west[1], west[2] });
        try std.testing.expect(west[0] > west[2] + 40);
    }
}

test "a crowd is drawn GPU-driven: not one of its rows reaches the CPU's instance list" {
    const device = try headless.sharedDevice();
    var scene = try Scene.init(2000, "orange");
    defer scene.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = topCamera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    // The ground plane is the only instance the CPU placed: the 2,000 units
    // went up as rows and were placed by the GPU (docs/SCALE.md → "Drawing").
    std.debug.print("crowd render: {d} CPU instances for 2000 units\n", .{renderer.instances.items.len});
    try std.testing.expectEqual(@as(usize, 1), renderer.instances.items.len);
}

/// The frame of `world` drawn GPU-driven (`gpu_driven`) or by part 1's CPU
/// walk, with frustum culling on or off.
fn renderWith(device: *headless.HeadlessDevice, world: *const World, camera: world_renderer.EntityCamera, gpu_driven: bool, culled: bool) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.crowd_gpu_driven = gpu_driven;
    renderer.culling_enabled = culled;
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// Fail unless two pictures of one crowd are the same but for a tie's pixels.
/// Units are one mesh on one flat ground, so overlapping ones have coplanar
/// faces at exactly one depth; there the first drawn wins, and the cull pass
/// appends in whatever order its atomics land: 3 bytes of 76,800 in most runs
/// on a Radeon 8060S (RADV), in few on a software adapter, 0 on NVIDIA. A unit
/// that is missing or stands elsewhere costs far more than 8 pixels, even at the
/// far edge of these frames.
fn expectSameButForTies(one: []const u8, other: []const u8) !void {
    if (render_support.differingBytes(one, other) <= 24) return;
    try reference_picture.expectSame(one, other);
}

test "the GPU-driven crowd is part 1's picture, shadows included" {
    const device = try headless.sharedDevice();
    var scene = try Scene.init(2000, "orange");
    defer scene.deinit();
    // A low, slanted camera: side faces, top faces and the sun's shadows of
    // the units on the ground all in the frame.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(3, 5, 9), math.vec3(-3, 0, 0));
    const reference = try renderWith(device, &scene.world, camera, false, true);
    defer allocator.free(reference);
    const driven = try renderWith(device, &scene.world, camera, true, true);
    defer allocator.free(driven);
    const differing = render_support.differingBytes(reference, driven);
    std.debug.print("crowd render: GPU-driven vs part 1: {d} of {d} bytes differ\n", .{ differing, reference.len });
    try expectSameButForTies(reference, driven);
}

test "the cull pass keeps what the camera sees and nothing else, and culling changes no pixel" {
    const device = try headless.sharedDevice();
    // 4,000 units over a 36 m disc; the camera looks at a corner of it.
    var scene = try Scene.initSpread(4000, 18, "orange");
    defer scene.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 6, 6), math.vec3(-3, 0, -2));

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const culled = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(culled);
    const counts = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    std.debug.print("crowd cull: {d} considered, {d} drawn, {d} culled, sun list {d}\n", .{ counts.considered, counts.mesh, counts.culled(), counts.shadow[0] });
    try std.testing.expectEqual(@as(u32, 4000), counts.considered);
    try std.testing.expect(counts.mesh > 0);
    try std.testing.expect(counts.mesh < 2000);
    try std.testing.expectEqual(@as(u32, 0), counts.impostor);

    const whole = try renderWith(device, &scene.world, camera, true, false);
    defer allocator.free(whole);
    const differing = render_support.differingBytes(whole, culled);
    std.debug.print("crowd cull: {d} of {d} bytes differ from the unculled picture\n", .{ differing, whole.len });
    try expectSameButForTies(whole, culled);
}

/// The crowd's cascade-list counts: mesh and card casters over every sun
/// cascade.
fn cascadeEntries(counts: anytype) u64 {
    var total: u64 = 0;
    for (counts.shadow[0..crowd_draw.max_cascades]) |value| total += value;
    for (counts.card_shadow[0..crowd_draw.max_cascades]) |value| total += value;
    return total;
}

const crowd_draw = @import("../gpu/crowd_draw.zig");

/// Make every unit of `scene` a sphere and stand the units on a square grid
/// `spacing` metres apart around `centre`, facing +X. Two units that
/// intersect have pixels where their depths are the same float, and which
/// wins such a tie is the draw order — the cull pass's atomics, different
/// from run to run; spheres apart never tie (cubes' tops all lie in one
/// plane). The rows are only written, never stepped after.
fn gridUnits(scene: *Scene, spacing: f32, centre: [2]f32) void {
    const shape = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    @memcpy(shape.mesh[0..6], "sphere");
    shape.mesh_len = 6;
    const rows = &scene.crowds.instanceOf(scene.swarm).?.sim.units;
    const side: usize = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(rows.count)))));
    const half = @as(f32, @floatFromInt(side - 1)) * 0.5;
    for (0..rows.count) |index| {
        rows.x[index] = centre[0] + (@as(f32, @floatFromInt(index % side)) - half) * spacing;
        rows.z[index] = centre[1] + (@as(f32, @floatFromInt(index / side)) - half) * spacing;
        rows.y[index] = 0;
        rows.hx[index] = 1;
        rows.hz[index] = 0;
    }
}

test "cascades: a unit casts only into the cascades whose receivers its shadow can reach, and not one pixel changes" {
    const device = try headless.sharedDevice();
    // 3,600 units on a 51 m square, seen low from the south: view depths up
    // to about 50 m, across both splits of a three-cascade sun that reaches
    // 60 m (10.5 m and 23.6 m) and both blend bands before them. The far
    // half are cards, which cast their quads into the same cascades.
    var scene = try Scene.init(3600, "orange");
    defer scene.deinit();
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(6, 1, 6);
    gridUnits(&scene, 0.85, .{ -3, 0 });
    const sun = scene.world.entitiesWith(components.LightComponent)[0];
    const light = scene.world.getComponentMut(sun, components.LightComponent).?;
    light.shadow_cascades = 3;
    light.shadow_distance = 60;
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 4, 22), math.vec3(-3, 0, 0));
    const wide: u32 = 320;
    const tall: u32 = 240;

    // Units stand on both sides of every split and in every blend band.
    const splits = [_]f32{ 10.45, 23.57 };
    const forward = math.normalize3(math.vec3(0, -4, -22));
    const rows = &scene.crowds.instanceOf(scene.swarm).?.sim.units;
    var near_side = [_]u32{ 0, 0 };
    var far_side = [_]u32{ 0, 0 };
    var banded = [_]u32{ 0, 0 };
    for (0..rows.count) |index| {
        const depth = math.dot3(math.vec3(rows.x[index], rows.y[index], rows.z[index]) - math.vec3(-3, 4, 22), forward)[0];
        for (splits, 0..) |split, which| {
            if (depth < split) near_side[which] += 1 else far_side[which] += 1;
            if (depth < split and depth > split - 1.0) banded[which] += 1;
        }
    }
    std.debug.print("crowd cascades: units each side of the splits {d}/{d}, {d}/{d}; in the blend bands {d}, {d}\n", .{ near_side[0], far_side[0], near_side[1], far_side[1], banded[0], banded[1] });
    for (near_side, far_side, banded) |near, far, band| {
        try std.testing.expect(near > 50 and far > 50 and band > 5);
    }

    // A sun behind the camera (shadows fall away from it), then one ahead of
    // it (shadows fall toward it): the sweep runs the other way along the view.
    for ([_]f32{ -0.6, -(std.math.pi - 0.6) }) |angle| {
        scene.world.getComponentMut(sun, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), angle);

        const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        settings.impostor_distance = 24;
        const sliced = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(sliced);
        const kept = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
        renderer.crowd_cascade_slices = false;
        const whole = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(whole);
        const every = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
        // Part 1's walk draws no cards: the same units as meshes, sliced and
        // not, against it.
        settings.impostor_distance = 0;
        const meshes_whole = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(meshes_whole);
        renderer.crowd_cascade_slices = true;
        const meshes = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(meshes);
        renderer.crowd_gpu_driven = false;
        const walked = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(walked);
        try dumpPng(if (angle > -1) "cascades-away" else "cascades-toward", sliced, wide, tall);

        const against_whole = render_support.differingBytes(sliced, whole);
        const meshes_against_whole = render_support.differingBytes(meshes, meshes_whole);
        const against_walk = render_support.differingBytes(meshes, walked);
        const whole_against_walk = render_support.differingBytes(meshes_whole, walked);
        std.debug.print("crowd cascades (sun {d:.2} rad): {d} instances, {d} meshes + {d} cards drawn; cascade lists {d}/{d}/{d} meshes, {d}/{d}/{d} cards = {d} (every caster in each cascade's volume: {d}); differing bytes against that {d} (cards) and {d} (meshes); against part 1's walk {d} sliced, {d} not\n", .{
            angle,               kept.considered,      kept.mesh,            kept.impostor,
            kept.shadow[0],      kept.shadow[1],       kept.shadow[2],       kept.card_shadow[0],
            kept.card_shadow[1], kept.card_shadow[2],  cascadeEntries(kept), cascadeEntries(every),
            against_whole,       meshes_against_whole, against_walk,         whole_against_walk,
        });
        try reference_picture.expectSame(sliced, whole);
        try reference_picture.expectSame(meshes, meshes_whole);
        // Part 1's walk casts every face of a unit, the GPU path the faces
        // toward the light: a texel exactly on a unit's silhouette in the
        // light's view can land on either side of that edge, so a few bytes
        // differ, sliced or not.
        try std.testing.expect(against_walk < 64 and whole_against_walk < 64);
        try std.testing.expect(kept.impostor > 0 and kept.mesh > 0);
        // Every caster in at most about one and a half lists, where the
        // overlapping volumes put most in two or three.
        try std.testing.expect(cascadeEntries(kept) * 2 <= @as(u64, kept.considered) * 3);
        try std.testing.expect(cascadeEntries(kept) * 3 <= cascadeEntries(every) * 2);
    }
}

/// A grid of 900 sphere units (`gridUnits`) behind a wall, seen low from the
/// south: the wall a box (`plane` false) or a one-sided plane turned away
/// from the camera, which the main pass never draws (`plane` true).
fn walledSwarm(plane: bool) !Scene {
    var scene = try Scene.init(900, "orange");
    errdefer scene.deinit();
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(3, 1, 3);
    gridUnits(&scene, 0.85, .{ -3, 0 });
    const wall = try scene.world.createNamedEntity("Wall");
    var renderer = components.MeshRenderer{};
    if (plane) {
        // Its face looks north, away from the camera: the main pass culls it.
        try scene.world.setComponent(wall, Transform, .{ .position = math.vec3(-3, 1.5, 2), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -std.math.pi / 2.0), .scale = math.vec3(1.6, 1, 0.3) });
        renderer.setMesh("plane");
    } else {
        try scene.world.setComponent(wall, Transform, .{ .position = math.vec3(-3, 1.5, 2), .scale = math.vec3(16, 3, 0.4) });
        renderer.setMesh("cube");
    }
    renderer.setMaterial("white");
    try scene.world.setComponent(wall, components.MeshRenderer, renderer);
    return scene;
}

test "occlusion: a wall hides part of a swarm, the cull pass leaves those units out, and not one pixel changes" {
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 1.6, 18), math.vec3(-3, 0.6, -2));
    const wide: u32 = 320;
    const tall: u32 = 240;
    for ([_]bool{ false, true }) |plane| {
        var scene = try walledSwarm(plane);
        defer scene.deinit();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        const hidden = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(hidden);
        const tested = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
        const occluders = renderer.hiding.pyramid.occluders;
        renderer.crowd_hiz = false;
        const plain = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
        defer allocator.free(plain);
        const untested = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
        try dumpPng(if (plane) "occlusion-plane" else "occlusion-wall", hidden, wide, tall);
        std.debug.print("crowd occlusion ({s}): {d} instances, {d} occluder draws; with the pyramid {d} drawn, {d} occluded, {d} culled; without {d} drawn, {d} culled; {d} bytes differ\n", .{
            if (plane) "a plane turned away" else "a wall",
            tested.considered,
            occluders,
            tested.drawn(),
            tested.occluded,
            tested.culled(),
            untested.drawn(),
            untested.culled(),
            render_support.differingBytes(hidden, plain),
        });
        try reference_picture.expectSame(hidden, plain);
        try std.testing.expectEqual(@as(u32, 0), untested.occluded);
        try std.testing.expectEqual(untested.drawn(), tested.drawn() + tested.occluded);
        if (plane) {
            // The main pass never draws the plane's back: it hides nothing.
            try std.testing.expectEqual(@as(u32, 0), tested.occluded);
        } else {
            // About half the swarm is behind the wall, and more than half
            // of what the frustum keeps is found hidden (a level read two by
            // two texels reached over the wall's top for 62 of them).
            try std.testing.expect(tested.occluded * 2 > untested.drawn());
            try std.testing.expect(tested.drawn() > 0);
        }
    }

    // Each follower is tested by its own sphere: behind the wall, a unit's
    // follower is hidden with it. (Counts only: a follower stands closer to
    // its unit than two spheres' width now and then, and an intersecting
    // pair can tie for a pixel — see `gridUnits`.)
    var scene = try walledSwarm(false);
    defer scene.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const alone_pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    allocator.free(alone_pixels);
    const alone = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.followers = 2;
    const followed_pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    allocator.free(followed_pixels);
    const followed = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    std.debug.print("crowd occlusion (two followers each): {d} instances, {d} drawn, {d} occluded (units alone: {d} occluded)\n", .{ followed.considered, followed.drawn(), followed.occluded, alone.occluded });
    try std.testing.expectEqual(alone.considered * 3, followed.considered);
    try std.testing.expect(followed.occluded > alone.occluded * 2);
}

test "occlusion: the picture after one that a GPU error spoiled has the crowd and what is kept where they are" {
    const device = try headless.sharedDevice();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 1.6, 18), math.vec3(-3, 0.6, -2));
    var scene = try walledSwarm(false);
    defer scene.deinit();
    const wall = scene.world.entitiesWith(components.MeshRenderer)[1];
    // One keeps its draws and hides what the wall does, the other neither.
    var renderers: [2]world_renderer.WorldRenderer = undefined;
    for (&renderers) |*renderer| renderer.* = .init(allocator, device.device, device.queue);
    defer for (&renderers) |*renderer| renderer.deinit();
    renderers[0].kept.gather_from = 1;
    renderers[0].hiding.mode = .always;
    renderers[1].keep_draws = false;
    renderers[1].hiding.mode = .never;
    var target = try world_renderer.ColorTarget.create(device.device, 320, 240);
    defer target.deinit();
    for (0..4) |step| {
        // The wall moves once, in a window's frame that is spoiled: nobody draws that one again.
        if (step == 2) {
            scene.world.getComponentMut(wall, Transform).?.position[1] += 0.6;
            for (&renderers) |*renderer| {
                gpu_errors.report("validation", "one a test makes");
                try renderer.renderWithSettings(&scene.world, camera.camera(), &target, 0, .{});
            }
            continue;
        }
        var pictures: [2][]u8 = undefined;
        for (&renderers, &pictures) |*renderer, *picture| {
            picture.* = try headless.renderToPixels(allocator, renderer, device.instance, &scene.world, camera.camera(), 320, 240, 0, null);
        }
        defer for (pictures) |picture| allocator.free(picture);
        try reference_picture.expectSame(pictures[1], pictures[0]);
    }
    try std.testing.expect(renderers[0].kept.gather != null);
    try std.testing.expectEqual(2, gpu_errors.droppedSubmits());
}

/// Debugging aid: a frame as a PNG under `ZIGAME_CROWD_DUMP`, when set.
fn dumpPng(name: []const u8, pixels: []const u8, wide: u32, tall: u32) !void {
    const folder = std.c.getenv("ZIGAME_CROWD_DUMP") orelse return;
    const bytes = try @import("../image/png.zig").encodeRgba(allocator, wide, tall, pixels);
    defer allocator.free(bytes);
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ std.mem.sliceTo(folder, 0), name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

/// Mean of each channel over rows `[top, bottom)` of a `wide`-pixel frame.
fn bandMean(pixels: []const u8, wide: u32, top: u32, bottom: u32) [3]f64 {
    var total = [3]f64{ 0, 0, 0 };
    var row = top;
    while (row < bottom) : (row += 1) {
        for (0..wide) |column| {
            const index = (row * wide + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
        }
    }
    const count: f64 = @floatFromInt((bottom - top) * wide);
    for (&total) |*channel| channel.* /= count;
    return total;
}

test "impostors: the far half of a crowd is cards, baked once, and the picture stays within tolerance" {
    const device = try headless.sharedDevice();
    var scene = try Scene.initSpread(1200, 18, "orange");
    defer scene.deinit();
    // The ground under all of them, and a second of separation spreading
    // the spawn disc out.
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(5, 1, 5);
    for (0..30) |_| try scene.crowds.tick(&scene.world, 1.0 / 30.0);
    // Low and to the south, looking north across the whole disc: the near
    // units are 4 m away, the far ones 40.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 4, 22), math.vec3(-3, 0, 0));
    const wide: u32 = 320;
    const tall: u32 = 240;

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const meshes = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    defer allocator.free(meshes);
    const all_meshes = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);

    scene.world.getComponentMut(scene.swarm, components.Crowd).?.impostor_distance = 24;
    const carded = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    defer allocator.free(carded);
    const again = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    defer allocator.free(again);
    const split = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    try dumpPng("impostor-meshes", meshes, wide, tall);
    try dumpPng("impostor-cards", carded, wide, tall);
    std.debug.print("crowd impostors: {d} meshes alone; then {d} meshes + {d} cards; atlases baked {d}\n", .{ all_meshes.mesh, split.mesh, split.impostor, renderer.crowd_draw.atlas_bakes });
    try std.testing.expectEqual(@as(u32, 0), all_meshes.impostor);
    try std.testing.expect(split.impostor > split.drawn() / 4);
    try std.testing.expect(split.mesh > split.drawn() / 4);
    try std.testing.expectEqual(all_meshes.drawn(), split.drawn());
    // The atlas is baked once, not every frame.
    try std.testing.expectEqual(@as(u32, 1), renderer.crowd_draw.atlas_bakes);

    // The far band (the top of the frame) is cards now; it reads as the
    // same crowd: each channel's mean within 4 of the meshes'.
    const far_meshes = bandMean(meshes, wide, tall / 4, tall / 2);
    const far_cards = bandMean(carded, wide, tall / 4, tall / 2);
    std.debug.print("crowd impostors: far band {d:.1}/{d:.1}/{d:.1} meshes, {d:.1}/{d:.1}/{d:.1} cards\n", .{ far_meshes[0], far_meshes[1], far_meshes[2], far_cards[0], far_cards[1], far_cards[2] });
    for (far_meshes, far_cards) |mesh_channel, card_channel| try std.testing.expect(@abs(mesh_channel - card_channel) < 4);
    // The band nearest the camera is untouched: meshes, both times.
    const near_meshes = bandMean(meshes, wide, tall * 7 / 8, tall);
    const near_cards = bandMean(carded, wide, tall * 7 / 8, tall);
    for (near_meshes, near_cards) |mesh_channel, card_channel| try std.testing.expect(@abs(mesh_channel - card_channel) < 0.5);
}

test "impostors: a still has the far half, whichever piece of its work is refused" {
    const device = try headless.sharedDevice();
    var scene = try Scene.initSpread(400, 18, "orange");
    defer scene.deinit();
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.impostor_distance = 24;
    for (0..30) |_| try scene.crowds.tick(&scene.world, 1.0 / 30.0);
    const stills: refused_stills.Scene = .{ .device = device, .world = &scene.world, .camera = .lookingAt(math.vec3(-3, 4, 22), math.vec3(-3, 0, 0)) };
    try stills.expectWhole();
}

/// The row phase a vertex-animated unit needs to draw walk phase `drawn`:
/// the draw adds the unit's own offset (`crowd_draw.leaderPhaseOffset`).
fn rowPhaseDrawing(drawn: f32, id: u32, seed: u32) f32 {
    const phase = drawn - crowd_draw_mod.leaderPhaseOffset(id, seed);
    return phase - @floor(phase);
}

/// A temporary project folder holding a skinned fixture as `assets/<name>`.
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init(name: []const u8, bytes: []const u8) !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        var path_buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "assets/{s}", .{name});
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

test "vertex animation: a crowd of a skinned model renders, baked once, and its idle clip moves with the clock" {
    const device = try headless.sharedDevice();
    var dir = try AssetDir.init("fox.glb", @embedFile("../assets/fixtures/Fox.glb"));
    defer dir.deinit();
    var scene = try Scene.initSpread(60, 4, "orange");
    defer scene.deinit();
    var bare_scene = try Scene.initSpread(0, 4, "orange");
    defer bare_scene.deinit();
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.setModel("assets/fox.glb");
    settings.setWalkClip("Walk");
    settings.setIdleClip("Survey");
    settings.followers = 1;

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 7, 7), math.vec3(-3, 0, 0));
    const bare = try headless.renderToPixels(allocator, &renderer, device.instance, &bare_scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(bare);
    const early = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(early);
    const later = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 1.3, null);
    defer allocator.free(later);
    try dumpPng("vat-early", early, width, height);
    const counts = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    const covered = coveredPixels(early, bare);
    const moved = render_support.differingBytes(early, later);
    std.debug.print("crowd vat: {d} drawn, {d} pixels covered, {d} bytes change between t=0 and t=1.3; baked {d}\n", .{ counts.mesh, covered, moved, renderer.crowd_draw.vat_bakes });
    try std.testing.expectEqual(@as(u32, 120), counts.mesh);
    try std.testing.expect(covered > 400);
    // Standing still, the units play the idle clip on the clock.
    try std.testing.expect(moved > 100);
    try std.testing.expectEqual(@as(u32, 1), renderer.crowd_draw.vat_bakes);
}

test "vertex animation: one unit is the skinned pipeline's picture of the same pose" {
    const device = try headless.sharedDevice();
    var dir = try AssetDir.init("rigged.glb", @embedFile("../assets/fixtures/RiggedSimple.glb"));
    defer dir.deinit();
    var file = try @import("../assets/gltf.zig").parse(allocator, @embedFile("../assets/fixtures/RiggedSimple.glb"), null, null);
    defer file.deinit();
    // One unit, standing (no target, so no idle clip either): the walk
    // clip's frame of its phase. Half way through, exactly on a baked frame.
    var scene = try Scene.initSpread(1, 0, "orange");
    defer scene.deinit();
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.setModel("assets/rigged.glb");
    settings.unit_height = 1.5;
    const rows = &scene.crowds.instanceOf(scene.swarm).?.sim.units;
    const clip = file.animations[0];
    const frames = @import("../assets/vat.zig").framesFor(clip.duration, 30);
    const half_way = frames / 2;
    // A unit walks out of step by its own offset (`leaderPhaseOffset`): the
    // row's phase that draws the half-way frame.
    rows.phase[0] = rowPhaseDrawing(@as(f32, @floatFromInt(half_way)) / @as(f32, @floatFromInt(frames)), rows.id[0], settings.seed);
    const clip_time = @import("../assets/vat.zig").frameTime(half_way, frames, clip.duration);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-1, 1.2, 4), math.vec3(-3, 0.7, 0));
    const vat_frame = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(vat_frame);
    const baked = renderer.crowd_draw.vats.items[0].gpu;
    // Its first frame, for contrast: the pose half way is another picture.
    rows.phase[0] = 0;
    const rest_frame = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(rest_frame);

    // The same model as an entity: that time of the clip through the skinned
    // pipeline, scaled to the unit's height, feet on the row, facing its way.
    var reference = World.init(allocator);
    defer reference.deinit();
    const ground = try reference.createNamedEntity("Ground");
    try reference.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0) });
    var floor = components.MeshRenderer{};
    floor.setMesh("plane");
    floor.setMaterial("black");
    try reference.setComponent(ground, components.MeshRenderer, floor);
    const sun = try reference.createNamedEntity("Sun");
    try reference.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1.2) });
    try reference.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    const model_height = baked.bounds.max[1] - baked.bounds.min[1];
    const scale = 1.5 / model_height;
    const yaw = std.math.atan2(rows.hx[0], rows.hz[0]);
    const unit = try reference.createNamedEntity("Unit");
    try reference.setComponent(unit, Transform, .{
        .position = math.vec3(rows.x[0], rows.y[0] - baked.bounds.min[1] * scale, rows.z[0]),
        .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), yaw),
        .scale = math.vec3(scale, scale, scale),
    });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/rigged.glb");
    mesh.setMaterial("orange");
    try reference.setComponent(unit, components.MeshRenderer, mesh);
    var animator = components.Animator{ .playing = false, .loop = true, .time = clip_time };
    animator.setClip(file.animations[0].name);
    try reference.setComponent(unit, components.Animator, animator);
    var skinned_renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer skinned_renderer.deinit();
    skinned_renderer.setAssetRoot(dir.root());
    const skinned = try headless.renderToPixels(allocator, &skinned_renderer, device.instance, &reference, camera.camera(), width, height, 0, null);
    defer allocator.free(skinned);
    try dumpPng("vat-one", vat_frame, width, height);
    try dumpPng("vat-skinned", skinned, width, height);

    const covered = coveredPixels(skinned, vat_frame);
    const posed = coveredPixels(rest_frame, vat_frame);
    std.debug.print("crowd vat: one unit at {d:.3} s vs the skinned pipeline: {d} pixels differ ({d} from the clip's first frame)\n", .{ clip_time, covered, posed });
    try std.testing.expect(posed > 20);
    try std.testing.expect(covered < 10);
}

/// The pixels a scene of units changes against its bare frame, with the sun
/// casting or not, for one impostor distance: the units' own and their
/// shadows'.
fn shadowedPixels(device: *headless.HeadlessDevice, impostor_distance: f32, casting: bool, sun_angle: f32) !usize {
    var scene = try Scene.initSpread(12, 2, "orange");
    defer scene.deinit();
    var bare = try Scene.initSpread(0, 2, "orange");
    defer bare.deinit();
    inline for (.{ &scene, &bare }) |each| {
        for (each.world.entitiesWith(components.LightComponent)) |entity| {
            const light = each.world.getComponentMut(entity, components.LightComponent).?;
            light.cast_shadows = casting;
            each.world.getComponentMut(entity, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), sun_angle);
        }
    }
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.impostor_distance = impostor_distance;
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 12, 0.01), math.vec3(-3, 0, 0));
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const without = try headless.renderToPixels(allocator, &renderer, device.instance, &bare.world, camera.camera(), width, height, 0, null);
    defer allocator.free(without);
    const with = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(with);
    return coveredPixels(with, without);
}

test "impostors: a card casts its unit's shadow, about the mesh's size, under a low sun and a high one" {
    const device = try headless.sharedDevice();
    // A low sun throws long shadows across the ground; a high one short ones
    // next to the feet, where a quad pushed a whole half size away from the
    // sun stood under the ground and shaded a sliver beyond each unit.
    for ([_]f32{ -0.6, -1.2 }) |angle| {
        const mesh_lit = try shadowedPixels(device, 0, false, angle);
        const mesh_cast = try shadowedPixels(device, 0, true, angle);
        // Every unit 12 m away is a card past 6 m.
        const card_lit = try shadowedPixels(device, 6, false, angle);
        const card_cast = try shadowedPixels(device, 6, true, angle);
        std.debug.print("crowd card shadows (sun {d:.1} rad): meshes {d} pixels unlit, {d} casting; cards {d} unlit, {d} casting\n", .{ angle, mesh_lit, mesh_cast, card_lit, card_cast });
        const mesh_shadow = mesh_cast -| mesh_lit;
        const card_shadow = card_cast -| card_lit;
        try std.testing.expect(mesh_shadow > 20);
        try std.testing.expect(card_shadow * 2 > mesh_shadow);
        try std.testing.expect(card_shadow < mesh_shadow * 2);
    }
}

/// How much of a picture the sun's shadows take: of the pixels that show a figure,
/// and of the ground between them; and how light the figures are without.
const InShadow = struct {
    figures: f64,
    ground: f64,
    light: f64,

    /// Of `cast` against `lit`, the same without shadows; `empty` has nobody in it.
    fn of(empty: []const u8, lit: []const u8, cast: []const u8) InShadow {
        var seen = [2]f64{ 0, 0 };
        var dark = [2]f64{ 0, 0 };
        var light: f64 = 0;
        var index: usize = 0;
        while (index < lit.len) : (index += 4) {
            var apart: u32 = 0;
            for (0..3) |channel| apart += @abs(@as(i32, lit[index + channel]) - empty[index + channel]);
            const what: usize = if (apart > 24) 0 else 1;
            seen[what] += 1;
            if (what == 0) light += lumaAt(lit, index);
            if (lumaAt(cast, index) < 0.7 * lumaAt(lit, index)) dark[what] += 1;
        }
        return .{ .figures = dark[0] / @max(seen[0], 1), .ground = dark[1] / @max(seen[1], 1), .light = light / @max(seen[0], 1) };
    }

    fn lumaAt(pixels: []const u8, index: usize) f32 {
        return lumaOf(.{ @floatFromInt(pixels[index]), @floatFromInt(pixels[index + 1]), @floatFromInt(pixels[index + 2]) });
    }
};

test "impostors: a crowd of figures seen from above throws the figures' shadows from its cards and its mid level, past the limit too, and its cards are no darker than its models" {
    // Each threw its whole box: past the distance the cards begin at, the ground
    // under a crowd turned dark, and a quarter of the cards stood in the boxes of
    // their neighbours. A shape that fills its box, as in the test above, shows
    // nothing of it.
    const device = try headless.sharedDevice();
    var dir = try AssetDir.init("fox.glb", @embedFile("../assets/fixtures/Fox.glb"));
    defer dir.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 12, 12), math.vec3(-3, 0, 0));
    const wide: u32 = 480;
    const tall: u32 = 360;

    // The last two as a crowd past `cut_shadow_cap` throws them.
    const Drawn = enum { models, cards, mid_level, cards_of_many, mid_level_of_many };
    var shares: [5]InShadow = undefined;
    for (std.enums.values(Drawn), &shares) |drawn, *share| {
        renderer.crowd_draw.cuts_shadows_to = if (drawn == .cards_of_many or drawn == .mid_level_of_many) 0 else crowd_draw.cut_shadow_cap;
        var pictures: [3][]u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made]) |picture| allocator.free(picture);
        // Nobody; the crowd with a sun that casts nothing; the crowd and its shadows.
        for ([_]u32{ 0, 90, 90 }, [_]bool{ false, false, true }) |count, casting| {
            var scene = try Scene.initSpread(count, 6, "orange");
            defer scene.deinit();
            const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
            scene.world.getComponentMut(ground, components.MeshRenderer).?.setMaterial("white");
            scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(3, 1, 3);
            const sun = scene.world.entitiesWith(components.LightComponent)[0];
            scene.world.getComponentMut(sun, components.LightComponent).?.cast_shadows = casting;
            // From the side and 45 degrees up.
            scene.world.getComponentMut(sun, Transform).?.rotation = math.qmul(math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.8), math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 1.1));
            const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
            settings.setModel("assets/fox.glb");
            settings.setWalkClip("Walk");
            settings.setIdleClip("Walk");
            switch (drawn) {
                .models => {},
                .cards, .cards_of_many => settings.impostor_distance = 1,
                // The model itself as its mid level: all that changes are its shadows, past twice this.
                .mid_level, .mid_level_of_many => {
                    settings.setLodModel("assets/fox.glb");
                    settings.lod_distance = 1;
                },
            }
            pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
            made += 1;
            if (casting) {
                var name: [32]u8 = undefined;
                try dumpPng(try std.fmt.bufPrint(&name, "from-above-{t}", .{drawn}), pictures[made - 1], wide, tall);
                const counts = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
                try std.testing.expectEqual(drawn != .models, counts.card_shadow[0] > 0);
            }
        }
        share.* = .of(pictures[0], pictures[1], pictures[2]);
        std.debug.print("crowd from above, {t}: {d:.1} % of the figures and {d:.1} % of the ground in shadow, {d:.1} levels light without\n", .{ drawn, share.figures * 100, share.ground * 100, share.light });
    }
    const models = shares[0];
    try std.testing.expect(models.ground > 0.02);
    for (shares[1..], [_]f64{ 1.3, 1.3, 1.4, 1.4 }) |far, most| {
        // A rectangle is as wide at a tail as at a body, so it shows a little more.
        try std.testing.expect(far.ground < models.ground * most);
        try std.testing.expect(far.ground > models.ground * 0.7);
        try std.testing.expect(far.figures < models.figures + 0.02);
        try std.testing.expect(@abs(far.light - models.light) < models.light * 0.04);
    }
}

test "impostors: a far unit doesn't stand in the shadow it throws, with the light behind who looks" {
    // The low part of what it throws lies above its feet, towards the light: a card,
    // or a mid level, lit lower than that had a dark foot.
    const device = try headless.sharedDevice();
    var dir = try AssetDir.init("post.glb", @embedFile("../assets/fixtures/RiggedSimple.glb"));
    defer dir.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 2.5, 4), math.vec3(-3, 0.4, 0));
    var most: f64 = 0;
    for ([_][]const u8{ "cube", "post as a model", "post as a card", "post as a mid level" }, 0..) |what, kind| for ([_]f32{ -0.5, -0.9 }) |down| for ([_]u32{ crowd_draw.cut_shadow_cap, 0 }) |cut_to| {
        renderer.crowd_draw.cuts_shadows_to = cut_to;
        var pictures: [3][]u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made]) |picture| allocator.free(picture);
        for ([_]u32{ 0, 1, 1 }, [_]bool{ false, false, true }) |count, casting| {
            var scene = try Scene.initSpread(count, 0, "orange");
            defer scene.deinit();
            scene.world.getComponentMut(scene.world.entitiesWith(components.MeshRenderer)[0], components.MeshRenderer).?.setMaterial("white");
            const sun = scene.world.entitiesWith(components.LightComponent)[0];
            scene.world.getComponentMut(sun, components.LightComponent).?.cast_shadows = casting;
            scene.world.getComponentMut(sun, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), down);
            const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
            if (kind > 0) settings.setModel("assets/post.glb");
            if (kind == 0 or kind == 2) settings.impostor_distance = 1;
            if (kind == 3) {
                settings.setLodModel("assets/post.glb");
                settings.lod_distance = 1;
            }
            pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), 240, 180, 0, null);
            made += 1;
        }
        const share: InShadow = .of(pictures[0], pictures[1], pictures[2]);
        std.debug.print("crowd in its own shadow, {s}, sun {d} rad, cut up to {d}: {d:.1} %\n", .{ what, down, cut_to, share.figures * 100 });
        var name: [64]u8 = undefined;
        try dumpPng(try std.fmt.bufPrint(&name, "own-foot-{d}-{d}-{d}", .{ kind, @abs(down), cut_to }), pictures[2], 240, 180);
        if (kind != 1) most = @max(most, share.figures);
    };
    try std.testing.expect(most < 0.01);
}

test "impostors: a crowd that grows past the limit throws plain rectangles only a good bit past it, and is back in shape under it" {
    const cap = crowd_draw.cut_shadow_cap;
    var cuts = true;
    // Up and down around the limit: always the same shadows.
    for ([_]u32{ 1, cap, cap + 1, cap - 1, cap + cap / 8, cap - cap / 8, cap + cap / 4 }) |drawn| {
        cuts = crowd_draw.cutsShadows(cuts, drawn, cap);
        try std.testing.expect(cuts);
    }
    for ([_]u32{ cap + cap / 4 + 1, cap + cap / 8, cap + 1, cap * 20 }) |drawn| {
        cuts = crowd_draw.cutsShadows(cuts, drawn, cap);
        try std.testing.expect(!cuts);
    }
    try std.testing.expect(crowd_draw.cutsShadows(cuts, cap, cap));
}

/// What a crowd of twelve units does to the frame under a casting point or
/// spot light (the sun casts nothing), for one impostor distance: the pixels
/// it changes against the bare frame with the light casting and not, and its
/// counts.
const LocalShadow = struct {
    casting: usize,
    lit: usize,
    counts: @import("../gpu/crowd_draw.zig").Counts,

    fn shadow(self: LocalShadow) usize {
        return self.casting -| self.lit;
    }
};

fn localShadowedPixels(device: *headless.HeadlessDevice, impostor_distance: f32, spot: bool) !LocalShadow {
    var result: LocalShadow = undefined;
    for ([_]bool{ true, false }) |casting| {
        var scene = try Scene.initSpread(12, 2, "orange");
        defer scene.deinit();
        var bare = try Scene.initSpread(0, 2, "orange");
        defer bare.deinit();
        inline for (.{ &scene, &bare }) |each| {
            const ground = each.world.entitiesWith(components.MeshRenderer)[0];
            each.world.getComponentMut(ground, components.MeshRenderer).?.setMaterial("white");
            for (each.world.entitiesWith(components.LightComponent)) |entity| {
                const light = each.world.getComponentMut(entity, components.LightComponent).?;
                light.cast_shadows = false;
                light.intensity = 0.3;
            }
            const lamp = try each.world.createNamedEntity("Lamp");
            if (spot) {
                try each.world.setComponent(lamp, Transform, .{ .position = math.vec3(-3, 3, 0.5), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -std.math.pi / 2.0) });
                try each.world.setComponent(lamp, components.LightComponent, .{ .kind = .spot, .intensity = 40, .range = 12, .outer_cone = 70, .inner_cone = 60, .cast_shadows = casting });
            } else {
                try each.world.setComponent(lamp, Transform, .{ .position = math.vec3(-3, 3, 0.5) });
                try each.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 40, .range = 12, .cast_shadows = casting });
            }
        }
        scene.world.getComponentMut(scene.swarm, components.Crowd).?.impostor_distance = impostor_distance;
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 12, 0.01), math.vec3(-3, 0, 0));
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        const without = try headless.renderToPixels(allocator, &renderer, device.instance, &bare.world, camera.camera(), width, height, 0, null);
        defer allocator.free(without);
        const with = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
        defer allocator.free(with);
        if (casting) {
            result.casting = coveredPixels(with, without);
            result.counts = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
            try dumpPng(if (spot) (if (impostor_distance > 0) "spot-cards" else "spot-meshes") else (if (impostor_distance > 0) "point-cards" else "point-meshes"), with, width, height);
        } else {
            result.lit = coveredPixels(with, without);
        }
    }
    return result;
}

test "impostors: a card casts its unit's quad into point and spot lights' maps too, about the mesh's shadow" {
    const device = try headless.sharedDevice();
    const local = @import("../gpu/crowd_draw.zig").max_cascades;
    for ([_]bool{ false, true }) |spot| {
        const meshes = try localShadowedPixels(device, 0, spot);
        // Every unit 12 m away is a card past 6 m.
        const cards = try localShadowedPixels(device, 6, spot);
        std.debug.print("crowd card shadows ({s}): meshes {d} pixels lit, {d} casting ({d} in the mesh list, {d} in the card list); cards {d} lit, {d} casting ({d} in the mesh list, {d} in the card list)\n", .{
            if (spot) "spot" else "point",
            meshes.lit,
            meshes.casting,
            meshes.counts.shadow[local],
            meshes.counts.card_shadow[local],
            cards.lit,
            cards.casting,
            cards.counts.shadow[local],
            cards.counts.card_shadow[local],
        });
        // A mesh unit casts its mesh; a card unit its quad, never the mesh.
        try std.testing.expectEqual(@as(u32, 12), meshes.counts.shadow[local]);
        try std.testing.expectEqual(@as(u32, 0), meshes.counts.card_shadow[local]);
        try std.testing.expectEqual(@as(u32, 12), cards.counts.impostor);
        try std.testing.expectEqual(@as(u32, 0), cards.counts.shadow[local]);
        try std.testing.expectEqual(@as(u32, 12), cards.counts.card_shadow[local]);
        // And the quads shade about what the meshes shade.
        try std.testing.expect(meshes.shadow() > 20);
        try std.testing.expect(cards.shadow() * 2 > meshes.shadow());
        try std.testing.expect(cards.shadow() < meshes.shadow() * 2);
    }
}

/// Pixels of `pixels` that are not the bare frame's (a unit, or its shadow).
fn coveredPixels(pixels: []const u8, bare: []const u8) usize {
    var covered: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (!std.mem.eql(u8, pixels[index..][0..3], bare[index..][0..3])) covered += 1;
    }
    return covered;
}

test "followers: every unit draws its followers behind it, and the rows and the digest are the ones without them" {
    const device = try headless.sharedDevice();
    // A sparse crowd: a unit's followers land on open ground.
    var bare_scene = try Scene.initSpread(0, 8, "orange");
    defer bare_scene.deinit();
    var alone = try Scene.initSpread(20, 8, "orange");
    defer alone.deinit();
    var followed = try Scene.initSpread(20, 8, "orange");
    defer followed.deinit();
    followed.world.getComponentMut(followed.swarm, components.Crowd).?.followers = 3;

    // The same rows, with or without followers, step for step.
    for (0..20) |_| {
        try alone.crowds.tick(&alone.world, 1.0 / 30.0);
        try followed.crowds.tick(&followed.world, 1.0 / 30.0);
    }
    try std.testing.expectEqual(alone.crowds.digest(), followed.crowds.digest());

    // High enough that every follower is in the frame.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 30, 0.01), math.vec3(-3, 0, 0));
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const bare = try headless.renderToPixels(allocator, &renderer, device.instance, &bare_scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(bare);
    const one = try headless.renderToPixels(allocator, &renderer, device.instance, &alone.world, camera.camera(), width, height, 0, null);
    defer allocator.free(one);
    const four = try headless.renderToPixels(allocator, &renderer, device.instance, &followed.world, camera.camera(), width, height, 0, null);
    defer allocator.free(four);
    const counts = try renderer.crowd_draw.readCountsNow(device.instance, followed.swarm);
    const covered_alone = coveredPixels(one, bare);
    const covered_followed = coveredPixels(four, bare);
    std.debug.print("crowd followers: {d} considered, {d} drawn; {d} pixels covered alone, {d} with 3 followers each\n", .{ counts.considered, counts.mesh, covered_alone, covered_followed });
    try std.testing.expectEqual(@as(u32, 20 * 4), counts.considered);
    try std.testing.expectEqual(@as(u32, 20 * 4), counts.mesh);
    // Followers stand where no unit does: the crowd covers far more ground.
    try std.testing.expect(covered_followed > covered_alone * 2);
}

// ─── The model's look (`Crowd.look = model`) ────────────────────────────────

const swarmling_glb = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb");

/// Pixels bright and orange: a glowing accent after the tone mapper.
fn glowingPixels(pixels: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const red: f32 = @floatFromInt(pixels[index]);
        const green: f32 = @floatFromInt(pixels[index + 1]);
        const blue: f32 = @floatFromInt(pixels[index + 2]);
        if (red > 200 and green > 120 and red > blue + 50) count += 1;
    }
    return count;
}

/// Pixels whose red stands well above their blue: the shell's burnt orange,
/// lit or glowing.
fn orangePixels(pixels: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const red: i32 = pixels[index];
        const blue: i32 = pixels[index + 2];
        if (red > blue + 40) count += 1;
    }
    return count;
}

test "look model: one swarmling unit wears its own carapace and glow — the skinned pipeline's picture of the same pose" {
    const device = try headless.sharedDevice();
    var dir = try AssetDir.init("swarmling.glb", swarmling_glb);
    defer dir.deinit();
    var file = try @import("../assets/gltf.zig").parse(allocator, swarmling_glb, null, null);
    defer file.deinit();
    // One unit standing still (no idle clip: the walk's frame of its phase),
    // half way through the walk, exactly on a baked frame.
    var scene = try Scene.initSpread(1, 0, "black");
    defer scene.deinit();
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.setModel("assets/swarmling.glb");
    settings.setWalkClip("walk");
    settings.unit_height = 0.7;
    const rows = &scene.crowds.instanceOf(scene.swarm).?.sim.units;
    var walk_index: usize = 0;
    for (file.animations, 0..) |clip, index| {
        if (std.mem.eql(u8, clip.name, "walk")) walk_index = index;
    }
    const clip = file.animations[walk_index];
    const frames = @import("../assets/vat.zig").framesFor(clip.duration, 30);
    const half_way = frames / 2;
    rows.phase[0] = rowPhaseDrawing(@as(f32, @floatFromInt(half_way)) / @as(f32, @floatFromInt(frames)), rows.id[0], settings.seed);
    const clip_time = @import("../assets/vat.zig").frameTime(half_way, frames, clip.duration);

    // From the front and a little above: the visor, the shell, the legs.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3.4, 0.9, -1.4), math.vec3(-3, 0.3, 0));
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const in_material = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(in_material);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.look = .model;
    const in_look = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, 0, null);
    defer allocator.free(in_look);
    const baked = renderer.crowd_draw.vats.items[0].gpu;

    // The same model as an entity in its own materials (the file's glow
    // included), that time of the walk, scaled to the unit, facing its way.
    var reference = World.init(allocator);
    defer reference.deinit();
    const ground = try reference.createNamedEntity("Ground");
    try reference.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0) });
    var floor = components.MeshRenderer{};
    floor.setMesh("plane");
    floor.setMaterial("black");
    try reference.setComponent(ground, components.MeshRenderer, floor);
    const sun = try reference.createNamedEntity("Sun");
    try reference.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1.2) });
    try reference.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    const model_height = baked.bounds.max[1] - baked.bounds.min[1];
    const scale = 0.7 / model_height;
    const yaw = std.math.atan2(rows.hx[0], rows.hz[0]);
    const unit = try reference.createNamedEntity("Unit");
    try reference.setComponent(unit, Transform, .{
        .position = math.vec3(rows.x[0], rows.y[0] - baked.bounds.min[1] * scale, rows.z[0]),
        .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), yaw),
        .scale = math.vec3(scale, scale, scale),
    });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/swarmling.glb");
    try reference.setComponent(unit, components.MeshRenderer, mesh);
    // Root motion on, as the bake takes the walk's travel out.
    var animator = components.Animator{ .playing = false, .loop = true, .time = clip_time, .root_motion = true };
    animator.setClip("walk");
    try reference.setComponent(unit, components.Animator, animator);
    var skinned_renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer skinned_renderer.deinit();
    skinned_renderer.setAssetRoot(dir.root());
    const skinned = try headless.renderToPixels(allocator, &skinned_renderer, device.instance, &reference, camera.camera(), width, height, 0, null);
    defer allocator.free(skinned);
    try dumpPng("look-material", in_material, width, height);
    try dumpPng("look-model", in_look, width, height);
    try dumpPng("look-skinned", skinned, width, height);

    const differ = coveredPixels(skinned, in_look);
    const glow_material = glowingPixels(in_material);
    const glow_look = glowingPixels(in_look);
    const glow_skinned = glowingPixels(skinned);
    std.debug.print("crowd look: one swarmling vs the skinned pipeline in its own materials: {d} pixels differ; glowing pixels {d} in Material, {d} in its look, {d} as an entity; orange {d} / {d}\n", .{ differ, glow_material, glow_look, glow_skinned, orangePixels(in_material), orangePixels(in_look) });
    // Its look: the glowing visor and seam where the model has them, and
    // none in a black Material.
    try std.testing.expectEqual(@as(usize, 0), glow_material);
    try std.testing.expect(glow_look >= 6);
    try std.testing.expect(orangePixels(in_look) > orangePixels(in_material) + 20);
    // The entity's picture: the same pixels within a handful.
    try std.testing.expect(differ < 12);
}

test "look model: the far cards wear the look too — baked from the same colours and glow, the far band reads as the meshes do" {
    const device = try headless.sharedDevice();
    var dir = try AssetDir.init("swarmling.glb", swarmling_glb);
    defer dir.deinit();
    var scene = try Scene.initSpread(1200, 18, "black");
    defer scene.deinit();
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(5, 1, 5);
    for (0..30) |_| try scene.crowds.tick(&scene.world, 1.0 / 30.0);
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.setModel("assets/swarmling.glb");
    settings.setWalkClip("walk");
    settings.unit_height = 0.7;
    settings.look = .model;
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 4, 22), math.vec3(-3, 0, 0));
    const wide: u32 = 320;
    const tall: u32 = 240;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());

    const meshes = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    defer allocator.free(meshes);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.impostor_distance = 24;
    const cards = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    defer allocator.free(cards);
    const split = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.look = .material;
    const plain_cards = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0, null);
    defer allocator.free(plain_cards);
    try dumpPng("look-far-meshes", meshes, wide, tall);
    try dumpPng("look-far-cards", cards, wide, tall);
    try dumpPng("look-far-plain", plain_cards, wide, tall);

    const far_meshes = bandMean(meshes, wide, tall / 4, tall / 2);
    const far_cards = bandMean(cards, wide, tall / 4, tall / 2);
    const far_plain = bandMean(plain_cards, wide, tall / 4, tall / 2);
    const near_meshes = bandMean(meshes, wide, tall * 7 / 8, tall);
    const near_cards = bandMean(cards, wide, tall * 7 / 8, tall);
    const orange_meshes = orangePixels(meshes[wide * 4 * (tall / 4) .. wide * 4 * (tall / 2)]);
    const orange_cards = orangePixels(cards[wide * 4 * (tall / 4) .. wide * 4 * (tall / 2)]);
    const orange_plain = orangePixels(plain_cards[wide * 4 * (tall / 4) .. wide * 4 * (tall / 2)]);
    const glow_meshes = glowingPixels(meshes[wide * 4 * (tall / 4) .. wide * 4 * (tall / 2)]);
    const glow_cards = glowingPixels(cards[wide * 4 * (tall / 4) .. wide * 4 * (tall / 2)]);
    std.debug.print("crowd look cards: {d} meshes + {d} cards; far band {d:.1}/{d:.1}/{d:.1} meshes, {d:.1}/{d:.1}/{d:.1} cards in the look, {d:.1}/{d:.1}/{d:.1} cards in black; orange pixels {d} / {d} / {d}; glowing {d} / {d}\n", .{ split.mesh, split.impostor, far_meshes[0], far_meshes[1], far_meshes[2], far_cards[0], far_cards[1], far_cards[2], far_plain[0], far_plain[1], far_plain[2], orange_meshes, orange_cards, orange_plain, glow_meshes, glow_cards });
    try std.testing.expect(split.impostor > split.drawn() / 4);
    // The cards wear the look: far from the same cards in black (no orange
    // at all there), and the far band's colour within 4 of the meshes', as
    // the cubes keep (the impostor test above). The look is the nearest
    // cell's: blended over four cells, a dark flank and the orange back met
    // in one pixel the meshes give to one or the other, and the band read +5
    // red on 42.
    try std.testing.expect(orange_plain * 20 < orange_cards);
    try std.testing.expect(far_cards[0] > far_plain[0] + 8);
    for (far_meshes, far_cards) |mesh_channel, card_channel| try std.testing.expect(@abs(mesh_channel - card_channel) < 4);
    // The glow, baked compressed and expanded after the blend, lights about
    // 1.6 times the meshes' glowing pixels (2.7 times when blended as
    // radiance): held within twice.
    try std.testing.expect(glow_cards < glow_meshes * 2);
    try std.testing.expect(glow_cards * 2 > glow_meshes);
    // The near band is meshes both times.
    for (near_meshes, near_cards) |mesh_channel, card_channel| try std.testing.expect(@abs(mesh_channel - card_channel) < 0.5);
}

// ─── Attack and climb (`Crowd.attack_clip`, `climb_clip`) ───────────────────

const swarmling_lod_glb = @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb");
const culling = @import("../gpu/culling.zig");

/// A project folder with the swarmling and its mid-distance level under
/// `assets/`.
fn swarmlingAssets() !AssetDir {
    var dir = try AssetDir.init("swarmling.glb", swarmling_glb);
    errdefer dir.deinit();
    try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/swarmling_lod.glb", .data = swarmling_lod_glb });
    return dir;
}

/// Dress `scene`'s crowd as Swarmfall's: the swarmling in its own look, 0.7 m
/// tall, walking, idling, attacking and climbing.
fn dressAsSwarmling(scene: *Scene) void {
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.setModel("assets/swarmling.glb");
    settings.setWalkClip("walk");
    settings.setIdleClip("idle");
    settings.setAttackClip("attack");
    settings.setClimbClip("climb");
    settings.unit_height = 0.7;
    settings.look = .model;
}

/// The swarmling as an entity — the skinned pipeline — at `time` of `clip`,
/// standing where row 0 of `rows` stands, facing its way, scaled as the crowd
/// scales it (`bounds`: the walk and idle's box): what a unit showing that
/// clip at that time must look like.
fn skinnedSwarmling(device: *headless.HeadlessDevice, root: []const u8, rows: anytype, clip: []const u8, time: f32, bounds: culling.Box, camera: world_renderer.EntityCamera, wide: u32, tall: u32) ![]u8 {
    var reference = World.init(allocator);
    defer reference.deinit();
    const ground = try reference.createNamedEntity("Ground");
    try reference.setComponent(ground, Transform, .{ .position = math.vec3(0, 0, 0) });
    var floor = components.MeshRenderer{};
    floor.setMesh("plane");
    floor.setMaterial("black");
    try reference.setComponent(ground, components.MeshRenderer, floor);
    const sun = try reference.createNamedEntity("Sun");
    try reference.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -1.2) });
    try reference.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    const scale = 0.7 / (bounds.max[1] - bounds.min[1]);
    const yaw = std.math.atan2(rows.hx[0], rows.hz[0]);
    const unit = try reference.createNamedEntity("Unit");
    try reference.setComponent(unit, Transform, .{
        .position = math.vec3(rows.x[0], rows.y[0] - bounds.min[1] * scale, rows.z[0]),
        .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), yaw),
        .scale = math.vec3(scale, scale, scale),
    });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/swarmling.glb");
    try reference.setComponent(unit, components.MeshRenderer, mesh);
    var animator = components.Animator{ .playing = false, .loop = true, .time = time, .root_motion = true };
    animator.setClip(clip);
    try reference.setComponent(unit, components.Animator, animator);
    var skinned_renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer skinned_renderer.deinit();
    skinned_renderer.setAssetRoot(root);
    return headless.renderToPixels(allocator, &skinned_renderer, device.instance, &reference, camera.camera(), wide, tall, 0, null);
}

test "attack: a swarmling in reach of what its crowd attacks strikes — the attack clip's very frame, the skinned pipeline's picture of the same pose — and out of reach it idles" {
    const device = try headless.sharedDevice();
    var dir = try swarmlingAssets();
    defer dir.deinit();
    // One unit at (-3, 0, 0) facing +X, standing still; a base 1.5 m east of
    // it — a bare attackable, a half-metre disc — so it stands 1 m from the
    // edge, inside the crowd's 1.2 m attack range.
    var scene = try Scene.initSpread(1, 0, "black");
    defer scene.deinit();
    dressAsSwarmling(&scene);
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.attack_damage = 1;
    settings.attack_range = 1.2;
    settings.setAttackTags("base");
    const base = try scene.world.createNamedEntity("Base");
    try scene.world.setComponent(base, Transform, .{ .position = math.vec3(-1.5, 0, 0) });
    try scene.world.setComponent(base, components.Health, .{});
    try scene.world.setComponent(base, components.Tag, components.Tag.init("base"));
    try scene.crowds.sync(&scene.world);
    const sim = &scene.crowds.instanceOf(scene.swarm).?.sim;
    try std.testing.expectEqual(@as(usize, 1), sim.attackables.items.len);
    const rows = &sim.units;
    // Its own walk offset taken out: the clock alone says which frame — the
    // strike, frame 13 of the attack's 30.
    rows.phase[0] = rowPhaseDrawing(0, rows.id[0], settings.seed);
    const strike: f32 = 13.0 / 30.0;

    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-1.9, 0.8, 1.1), math.vec3(-3, 0.3, 0));
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const attacking = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, strike, null);
    defer allocator.free(attacking);
    const baked = renderer.crowd_draw.vats.items[0].gpu;
    try std.testing.expectEqual(@as(u32, 30), baked.attack_frames);
    const skinned = try skinnedSwarmling(device, dir.root(), rows, "attack", strike, baked.bounds, camera, width, height);
    defer allocator.free(skinned);

    // With no attack clip named, the same unit idles: another picture.
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.setAttackClip("");
    const idling = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, strike, null);
    defer allocator.free(idling);
    // Out of reach, 4 m from the base, the attack clip named: it idles too,
    // the very picture of the crowd with no attack clip there.
    rows.x[0] = -6.5;
    rows.nx[0] = -6.5;
    const away_camera = world_renderer.EntityCamera.lookingAt(math.vec3(-5.4, 0.8, 1.1), math.vec3(-6.5, 0.3, 0));
    const away_plain = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, away_camera.camera(), width, height, strike, null);
    defer allocator.free(away_plain);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.setAttackClip("attack");
    const away = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, away_camera.camera(), width, height, strike, null);
    defer allocator.free(away);
    try dumpPng("attack-crowd", attacking, width, height);
    try dumpPng("attack-skinned", skinned, width, height);
    try dumpPng("attack-idle", idling, width, height);

    const differ = coveredPixels(skinned, attacking);
    const posed = coveredPixels(idling, attacking);
    const away_differ = render_support.differingBytes(away_plain, away);
    std.debug.print("crowd attack: in reach, one swarmling vs the skinned attack at frame 13: {d} pixels differ ({d} from its idle); out of reach {d} bytes from the crowd with no attack clip\n", .{ differ, posed, away_differ });
    try std.testing.expect(posed > 40);
    try std.testing.expect(differ < 12);
    try reference_picture.expectSame(away_plain, away);
}

test "climb: a swarmling up the pile scrambles — the climb clip's very frame — and one barely off the ground walks and idles as before" {
    const device = try headless.sharedDevice();
    var dir = try swarmlingAssets();
    defer dir.deinit();
    var scene = try Scene.initSpread(1, 0, "black");
    defer scene.deinit();
    dressAsSwarmling(&scene);
    try scene.crowds.sync(&scene.world);
    const settings = scene.world.getComponent(scene.swarm, components.Crowd).?;
    const rows = &scene.crowds.instanceOf(scene.swarm).?.sim.units;
    // A metre up the pile (the climb row; its height with it), far past a
    // quarter of its 0.7 m. The hook, frame 7 of the climb's 24.
    rows.climb[0] = 1.0;
    rows.y[0] = 1.0;
    rows.ny[0] = 1.0;
    rows.phase[0] = rowPhaseDrawing(0, rows.id[0], settings.seed);
    const hook: f32 = 7.0 / 30.0;

    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-1.9, 1.8, 1.1), math.vec3(-3, 1.3, 0));
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const climbing = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, hook, null);
    defer allocator.free(climbing);
    const baked = renderer.crowd_draw.vats.items[0].gpu;
    try std.testing.expectEqual(@as(u32, 24), baked.climb_frames);
    const skinned = try skinnedSwarmling(device, dir.root(), rows, "climb", hook, baked.bounds, camera, width, height);
    defer allocator.free(skinned);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.setClimbClip("");
    const idling = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, hook, null);
    defer allocator.free(idling);

    // Ten centimetres up — under a quarter of its height — it idles, the
    // picture of the crowd with no climb clip.
    rows.climb[0] = 0.1;
    rows.y[0] = 0.1;
    rows.ny[0] = 0.1;
    const low_plain = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, hook, null);
    defer allocator.free(low_plain);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.setClimbClip("climb");
    const low = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), width, height, hook, null);
    defer allocator.free(low);
    try dumpPng("climb-crowd", climbing, width, height);
    try dumpPng("climb-skinned", skinned, width, height);
    try dumpPng("climb-idle", idling, width, height);

    const differ = coveredPixels(skinned, climbing);
    const posed = coveredPixels(idling, climbing);
    const low_differ = render_support.differingBytes(low_plain, low);
    std.debug.print("crowd climb: a metre up the pile, one swarmling vs the skinned climb at frame 7: {d} pixels differ ({d} from its idle); ten centimetres up {d} bytes from the crowd with no climb clip\n", .{ differ, posed, low_differ });
    try std.testing.expect(posed > 40);
    try std.testing.expect(differ < 12);
    try reference_picture.expectSame(low_plain, low);
}

// ─── The mid-distance mesh (`Crowd.lod_model`, `lod_distance`) ──────────────

/// Mean of each channel's absolute difference over a band of rows, and the
/// share of its pixels some channel of which moved more than `jump` levels.
const BandDifference = struct { mean: f64, jumped: f64 };

fn bandDifference(first: []const u8, second: []const u8, wide: u32, top: u32, bottom: u32, jump: i32) BandDifference {
    var total: f64 = 0;
    var jumped: usize = 0;
    var row = top;
    while (row < bottom) : (row += 1) {
        for (0..wide) |column| {
            const index = (row * wide + column) * 4;
            var worst: i32 = 0;
            for (0..3) |channel| {
                const step = @abs(@as(i32, first[index + channel]) - @as(i32, second[index + channel]));
                total += @floatFromInt(step);
                worst = @max(worst, @as(i32, @intCast(step)));
            }
            if (worst > jump) jumped += 1;
        }
    }
    const pixels: f64 = @floatFromInt((bottom - top) * wide);
    return .{ .mean = total / (pixels * 3), .jumped = @as(f64, @floatFromInt(jumped)) / pixels };
}

test "mid-distance mesh: past lod_distance a swarm draws its mid level from the model's frames — the counts split, its shadows with it, the far band reads as the full creature, and culling changes no pixel" {
    const device = try headless.sharedDevice();
    var dir = try swarmlingAssets();
    defer dir.deinit();
    var scene = try Scene.initSpread(1200, 18, "black");
    defer scene.deinit();
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(5, 1, 5);
    for (0..30) |_| try scene.crowds.tick(&scene.world, 1.0 / 30.0);
    dressAsSwarmling(&scene);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.setLodModel("assets/swarmling_lod.glb");
    // Low and to the south across the whole disc: the near units 4 m away,
    // the far ones 40.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 4, 22), math.vec3(-3, 0, 0));
    const wide: u32 = 320;
    const tall: u32 = 240;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());

    // No distance: the model all the way.
    const full = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(full);
    const all_full = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.lod_distance = 22;
    const mid = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(mid);
    const again = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(again);
    const split = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    try dumpPng("lod-full", full, wide, tall);
    try dumpPng("lod-mid", mid, wide, tall);

    var lod_casters: u64 = 0;
    var mesh_casters: u64 = 0;
    for (split.lod_shadow) |value| lod_casters += value;
    for (split.shadow) |value| mesh_casters += value;
    const far_full = bandMean(full, wide, tall / 4, tall / 2);
    const far_mid = bandMean(mid, wide, tall / 4, tall / 2);
    const near_full = bandMean(full, wide, tall * 7 / 8, tall);
    const near_mid = bandMean(mid, wide, tall * 7 / 8, tall);
    const far = bandDifference(full, mid, wide, tall / 4, tall / 2, 32);
    std.debug.print("crowd lod: {d} meshes alone; then {d} meshes + {d} mid meshes (casting {d} + {d}); bakes {d}; far band {d:.2}/{d:.2}/{d:.2} full, {d:.2}/{d:.2}/{d:.2} mid; mean difference {d:.3} levels, {d:.3}% of its pixels past 32\n", .{ all_full.mesh, split.mesh, split.lod, mesh_casters, lod_casters, renderer.crowd_draw.vat_bakes, far_full[0], far_full[1], far_full[2], far_mid[0], far_mid[1], far_mid[2], far.mean, far.jumped * 100 });
    try std.testing.expectEqual(@as(u32, 0), all_full.lod);
    try std.testing.expect(split.lod > split.drawn() / 4);
    try std.testing.expect(split.mesh > split.drawn() / 4);
    try std.testing.expectEqual(all_full.drawn(), split.drawn());
    // The mid level casts its own shadow.
    try std.testing.expect(lod_casters > 0);
    // The model and its mid level baked once each, not once a frame.
    try std.testing.expectEqual(@as(u32, 2), renderer.crowd_draw.vat_bakes);
    // The far band reads as the full creature: each channel's mean within a
    // level (cards are held to 4), and under 5 % of its pixels — creatures a
    // few pixels tall there — jump past 32 levels.
    for (far_full, far_mid) |full_channel, mid_channel| try std.testing.expect(@abs(full_channel - mid_channel) < 1);
    try std.testing.expect(far.jumped < 0.05);
    // The near band is the model both times.
    for (near_full, near_mid) |full_channel, mid_channel| try std.testing.expect(@abs(full_channel - mid_channel) < 0.01);

    // Culling decides nothing about the levels: the frame with every
    // instance in every list is this one (units apart on a
    // grid, so no two tie in depth).
    gridUnits(&scene, 1.8, .{ -3, -6 });
    dressAsSwarmling(&scene);
    const settings = scene.world.getComponentMut(scene.swarm, components.Crowd).?;
    settings.setLodModel("assets/swarmling_lod.glb");
    settings.lod_distance = 22;
    const whole = try renderWithAssets(device, &scene.world, camera, dir.root(), false);
    defer allocator.free(whole);
    const culled_assets = try renderWithAssets(device, &scene.world, camera, dir.root(), true);
    defer allocator.free(culled_assets);
    try reference_picture.expectSame(whole, culled_assets);
}

/// `renderWith` for a crowd that names models under `root`.
fn renderWithAssets(device: *headless.HeadlessDevice, world: *const World, camera: world_renderer.EntityCamera, root: []const u8, culled: bool) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    renderer.culling_enabled = culled;
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0.5, null);
}

/// What switching a rank of creatures from the model to its mid level
/// changes on screen (`switchBand`).
const SwitchBand = struct {
    /// Pixels the creatures or their shadows cover in either frame, and in
    /// each.
    covered: usize,
    covered_full: usize,
    covered_mid: usize,
    /// The mean absolute difference per channel over those pixels.
    mean: f64,
    /// The share of those pixels some channel of which moves more than 32
    /// levels.
    jumped: f64,
    /// The same two numbers for the model against itself one 60 Hz frame of
    /// its own walk later (5 cm along its facing at 3 m/s, the phase with it):
    /// what the creature changes on screen anyway, every frame.
    walk_mean: f64,
    walk_jumped: f64,
};

/// Mean channel difference and the share of pixels moving more than 32
/// levels between `first` and `second`, over the pixels either one covers
/// against `empty`; with each frame's covered pixels.
const Compared = struct { covered: usize, covered_first: usize, covered_second: usize, mean: f64, jumped: f64 };

fn compareCovered(first: []const u8, second: []const u8, empty: []const u8) Compared {
    var result = Compared{ .covered = 0, .covered_first = 0, .covered_second = 0, .mean = 0, .jumped = 0 };
    var jumped: usize = 0;
    var total: f64 = 0;
    var index: usize = 0;
    while (index < first.len) : (index += 4) {
        const in_first = !std.mem.eql(u8, first[index..][0..3], empty[index..][0..3]);
        const in_second = !std.mem.eql(u8, second[index..][0..3], empty[index..][0..3]);
        if (in_first) result.covered_first += 1;
        if (in_second) result.covered_second += 1;
        if (!in_first and !in_second) continue;
        result.covered += 1;
        var worst: i32 = 0;
        for (0..3) |channel| {
            const step = @abs(@as(i32, first[index + channel]) - @as(i32, second[index + channel]));
            total += @floatFromInt(step);
            worst = @max(worst, @as(i32, @intCast(step)));
        }
        if (worst > 32) jumped += 1;
    }
    result.mean = total / @as(f64, @floatFromInt(@max(result.covered, 1) * 3));
    result.jumped = @as(f64, @floatFromInt(jumped)) / @as(f64, @floatFromInt(@max(result.covered, 1)));
    return result;
}

/// A rank of eleven swarmlings, 1.6 m apart, `distance` metres from a camera
/// 6 m up (a builder's height), turned every way and walking, drawn at
/// 1920 x 1080 as the model and then as its mid level: what a person would
/// see change were the switch at that distance.
fn switchBand(device: *headless.HeadlessDevice, root: []const u8, distance: f32, name: []const u8) !SwitchBand {
    var scene = try Scene.initSpread(11, 0, "black");
    defer scene.deinit();
    const ground = scene.world.entitiesWith(components.MeshRenderer)[0];
    scene.world.getComponentMut(ground, Transform).?.scale = math.vec3(8, 1, 8);
    dressAsSwarmling(&scene);
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.setLodModel("assets/swarmling_lod.glb");
    const rows = &scene.crowds.instanceOf(scene.swarm).?.sim.units;
    for (0..rows.count) |index| {
        const along: f32 = @floatFromInt(index);
        rows.x[index] = -11 + along * 1.6;
        rows.z[index] = 0;
        rows.y[index] = 0;
        const turn = along * 1.5707964 + 0.4;
        rows.hx[index] = @cos(turn);
        rows.hz[index] = @sin(turn);
        rows.vx[index] = rows.hx[index] * 3;
        rows.vz[index] = rows.hz[index] * 3;
        rows.phase[index] = along / 11.0;
    }
    const back = @sqrt(@max(distance * distance - 36, 1));
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 6, back), math.vec3(-3, 0, 0));
    const wide: u32 = 1920;
    const tall: u32 = 1080;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const full = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(full);
    // Switched just short of the rank, as a switch at that distance is: every
    // unit its mid level, casting that mesh's shadow (within twice the
    // distance).
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.lod_distance = distance - 3;
    const mid = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(mid);
    const counts = try renderer.crowd_draw.readCountsNow(device.instance, scene.swarm);
    try std.testing.expectEqual(@as(u32, 11), counts.lod);
    var lod_casters: u32 = 0;
    for (counts.lod_shadow) |value| lod_casters += value;
    try std.testing.expect(lod_casters >= 11);
    var bare = try Scene.initSpread(0, 0, "black");
    defer bare.deinit();
    bare.world.getComponentMut(bare.world.entitiesWith(components.MeshRenderer)[0], Transform).?.scale = math.vec3(8, 1, 8);
    const empty = try headless.renderToPixels(allocator, &renderer, device.instance, &bare.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(empty);
    var name_buffer: [64]u8 = undefined;
    try dumpPng(try std.fmt.bufPrint(&name_buffer, "{s}-full", .{name}), full, wide, tall);
    try dumpPng(try std.fmt.bufPrint(&name_buffer, "{s}-mid", .{name}), mid, wide, tall);

    // One 60 Hz frame of walking later, the model again.
    scene.world.getComponentMut(scene.swarm, components.Crowd).?.lod_distance = 0;
    for (0..rows.count) |index| {
        rows.x[index] += rows.hx[index] * 0.05;
        rows.z[index] += rows.hz[index] * 0.05;
        rows.phase[index] = @mod(rows.phase[index] + 0.05 / 1.2, 1.0);
    }
    const walked = try headless.renderToPixels(allocator, &renderer, device.instance, &scene.world, camera.camera(), wide, tall, 0.5, null);
    defer allocator.free(walked);

    const switched = compareCovered(full, mid, empty);
    const walking = compareCovered(full, walked, empty);
    const band = SwitchBand{
        .covered = switched.covered,
        .covered_full = switched.covered_first,
        .covered_mid = switched.covered_second,
        .mean = switched.mean,
        .jumped = switched.jumped,
        .walk_mean = walking.mean,
        .walk_jumped = walking.jumped,
    };
    std.debug.print("crowd lod switch at {d} m, 1920x1080: {d} pixels covered by the creatures or their shadows ({d} full, {d} mid, {d:.1}%); switching: mean difference {d:.2} levels, {d:.2}% move more than 32; one frame of walking: {d:.2} levels, {d:.2}%\n", .{
        distance,
        band.covered,
        band.covered_full,
        band.covered_mid,
        (@as(f64, @floatFromInt(band.covered_mid)) / @as(f64, @floatFromInt(@max(band.covered_full, 1))) - 1) * 100,
        band.mean,
        band.jumped * 100,
        band.walk_mean,
        band.walk_jumped * 100,
    });
    return band;
}

test "mid-distance mesh: at the switch, a rank of creatures against their mid level — the pixels a person could see change, measured at four distances" {
    const device = try headless.sharedDevice();
    var dir = try swarmlingAssets();
    defer dir.deinit();
    const distances = [_]f32{ 12, 18, 24, 32 };
    var bands: [distances.len]SwitchBand = undefined;
    for (distances, &bands, 0..) |distance, *band, index| {
        var name_buffer: [32]u8 = undefined;
        band.* = try switchBand(device, dir.root(), distance, try std.fmt.bufPrint(&name_buffer, "lod-switch-{d}", .{index}));
    }
    // From 18 m on (Swarmfall switches at 24): the switch changes less than
    // half of what one 60 Hz frame of the creature's own walk changes — the
    // mean difference over every pixel either frame covers, and the share of
    // them that move more than 32 levels (measured: 9.3 against 25.3 levels,
    // 9.4 % against 29.4 % at 18 m) — and the mid level covers what the model
    // does within 7 %.
    for (distances[1..], bands[1..]) |distance, band| {
        errdefer std.debug.print("at {d} m\n", .{distance});
        const coverage = @as(f64, @floatFromInt(band.covered_mid)) / @as(f64, @floatFromInt(band.covered_full));
        try std.testing.expect(@abs(coverage - 1) < 0.07);
        try std.testing.expect(band.mean < band.walk_mean * 0.5);
        try std.testing.expect(band.jumped < band.walk_jumped * 0.5);
    }
}

test "adversarial-gpu: removing a crowd while its count readback is in flight never writes freed State memory" {
    const wgpu = @import("wgpu");
    const device = try headless.sharedDevice();

    // Quarantine every freed block filled with 0xDD so any late async callback
    // writing through a dangling *Readback pointer is caught deterministically.
    const PoisonGuard = struct {
        child: std.mem.Allocator,
        freed: std.ArrayList(Freed) = .empty,

        const Freed = struct {
            ptr: [*]u8,
            len: usize,
            alignment: std.mem.Alignment,
        };

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            @memset(memory, 0xdd);
            self.freed.append(self.child, .{ .ptr = memory.ptr, .len = memory.len, .alignment = alignment }) catch {
                self.child.rawFree(memory, alignment, ret_addr);
            };
        }

        fn verifyAndRelease(self: *@This()) !void {
            var corrupted: usize = 0;
            for (self.freed.items) |block| {
                for (block.ptr[0..block.len]) |byte| {
                    if (byte != 0xdd) {
                        corrupted += 1;
                        break;
                    }
                }
                self.child.rawFree(block.ptr[0..block.len], block.alignment, @returnAddress());
            }
            self.freed.deinit(self.child);
            if (corrupted > 0) return error.WriteAfterFree;
        }
    };

    var guard = PoisonGuard{ .child = allocator };
    var verified = false;
    defer if (!verified) {
        guard.verifyAndRelease() catch {};
    };

    var packed_scene = try Scene.init(4096, "orange");
    defer packed_scene.deinit();

    var renderer = world_renderer.WorldRenderer.init(guard.allocator(), device.device, device.queue);
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();

    // Render one frame with a crowd (dispatch queues wgpuBufferMapAsync pointing
    // into *State.readbacks[0]), then immediately drop *State via endFrame()
    // WITHOUT polling first, and poll after *State has been freed & poisoned.
    const camera = topCamera().camera();
    try renderer.renderWithSettings(&packed_scene.world, camera, &target, 0, .{});
    renderer.crowd_draw.frame +%= 1;
    renderer.crowd_draw.endFrame();
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    wgpu.wgpuInstanceProcessEvents(device.instance);
    renderer.deinit();
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    wgpu.wgpuInstanceProcessEvents(device.instance);
    verified = true;
    try guard.verifyAndRelease();
}
