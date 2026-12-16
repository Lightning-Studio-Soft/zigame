//! Point and spot shadows **on a device** (docs/RENDERING.md → "Shadows"):
//! render a floor lit by one local light with cubes around it, and compare the
//! floor straight behind each cube with open floor at the same distance from
//! the light — the same "dark vs lit luma" measure `shadow_render_tests.zig`
//! uses for the sun. Every probe is a world point projected through the
//! renderer's own view-projection.
//!
//! These exist because the local shadows had only ever been tested as maths
//! (`shadow_system_tests.zig`): the matrices were right, the picture was not.
//! Every shadow pass of a frame wrote its light's view-projection into ONE
//! uniform buffer with `wgpuQueueWriteBuffer` and all of them were recorded
//! into one encoder, so every pass read the LAST matrix written — each face of
//! a point light's cube was rendered from the -Z face's view, and the sun's
//! cascade from whatever local light came last.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const size: u32 = 256;

/// Straight down on the floor, orthographic: world X to the right, world -Z up
/// the image, 10 m across.
fn topCamera() world_renderer.EntityCamera {
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 12, 0), math.vec3(0, 0, 0));
    camera.up = math.vec3(0, 0, -1);
    camera.mode = .orthographic;
    camera.ortho_size = 5;
    return camera;
}

fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec) struct { x: usize, y: usize } {
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(1.0));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const px = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(size));
    const py = (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(size));
    return .{
        .x = @intFromFloat(std.math.clamp(px, 2.0, @as(f32, @floatFromInt(size - 3)))),
        .y = @intFromFloat(std.math.clamp(py, 2.0, @as(f32, @floatFromInt(size - 3)))),
    };
}

/// Mean Rec.709 luma (0..255) of the 5x5 patch centred on `point`.
fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    const center = pixelOf(camera, point);
    var total: f32 = 0;
    var row = center.y - 2;
    while (row <= center.y + 2) : (row += 1) {
        var column = center.x - 2;
        while (column <= center.x + 2) : (column += 1) {
            const index = (row * size + column) * 4;
            total += 0.2126 * @as(f32, @floatFromInt(pixels[index])) +
                0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) +
                0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
        }
    }
    return total / 25.0;
}

fn addFloor(world: *World) !void {
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident);
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("plane");
    mesh.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, mesh);
}

fn addCube(world: *World, position: Vec, casts: bool) !void {
    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, Transform.ident.translate(position));
    var mesh = components.MeshRenderer{ .cast_shadows = casts };
    mesh.setMesh("cube");
    mesh.setMaterial("red");
    try world.setComponent(cube, components.MeshRenderer, mesh);
}

fn render(world: *const World, camera: world_renderer.EntityCamera) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), size, size, 0, null);
}

/// The four cubes around the light, one per horizontal cube face.
const cube_directions = [4]Vec{
    math.vec3(1, 0, 0),
    math.vec3(-1, 0, 0),
    math.vec3(0, 0, 1),
    math.vec3(0, 0, -1),
};

/// A point light 1.5 m over the origin and a cube 2 m out along each of the
/// four horizontal axes, so each cube's shadow falls into a different face of
/// the light's cube map.
fn pointWorld(cubes_cast: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addFloor(&world);
    for (cube_directions) |direction| try addCube(&world, direction * math.splat3(2.0) + math.vec3(0, 0.5, 0), cubes_cast);
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 1.5, 0)));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 40, .range = 12 });
    return world;
}

/// Floor 3.5 m out along `direction` (behind that cube, seen from the light),
/// and floor at the same distance halfway between two cubes (nothing between
/// it and the light), so both see the light at the same angle and distance.
fn behindAndBeside(direction: Vec) struct { behind: Vec, beside: Vec } {
    const beside_direction = math.normalize3(direction + math.vec3(direction[2], 0, -direction[0]));
    return .{ .behind = direction * math.splat3(3.5), .beside = beside_direction * math.splat3(3.5) };
}

test "a point light's cube shadow darkens the floor behind a cube on every face" {
    var open = try pointWorld(false);
    defer open.deinit();
    const open_pixels = try render(&open, topCamera());
    defer allocator.free(open_pixels);

    var world = try pointWorld(true);
    defer world.deinit();
    const pixels = try render(&world, topCamera());
    defer allocator.free(pixels);

    const camera = topCamera();
    for (cube_directions, 0..) |direction, face| {
        const probes = behindAndBeside(direction);
        const behind_open = lumaAt(open_pixels, &camera, probes.behind);
        const beside_open = lumaAt(open_pixels, &camera, probes.beside);
        const behind = lumaAt(pixels, &camera, probes.behind);
        const beside = lumaAt(pixels, &camera, probes.beside);
        std.debug.print("point shadow face {d}: behind {d:.1} (no caster {d:.1}), beside {d:.1} (no caster {d:.1})\n", .{ face, behind, behind_open, beside, beside_open });
        // Without casters the two probes see the same light.
        try std.testing.expectApproxEqAbs(behind_open, beside_open, 3.0);
        // Behind the cube the light is gone...
        try std.testing.expect(behind < beside - 30.0);
        // ...and open floor is untouched (no acne, no stray shadow).
        try std.testing.expectApproxEqAbs(beside_open, beside, 3.0);
    }
}

/// Ground + a 1 m cube + a sun 45° down towards -Z, as in `shadow_render_tests`.
fn sunWorld(with_point_light: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addFloor(&world);
    try addCube(&world, math.vec3(0, 0.5, 0), true);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-45)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3.0 });
    if (with_point_light) {
        // Far off to the side and dim: it must not light the probes, only
        // exist, cast, and so run six shadow passes after the sun's.
        const lamp = try world.createNamedEntity("Lamp");
        try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(-20, 2, 20)));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 0.01, .range = 2 });
    }
    return world;
}

test "a casting point light elsewhere leaves the sun's shadow where it was" {
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(7, 5, 4), math.vec3(0, 0, -1));
    const shadow_probe = math.vec3(0, 0, -1.0);
    const lit_probe = math.vec3(2.5, 0, -1.0);

    var alone = try sunWorld(false);
    defer alone.deinit();
    const alone_pixels = try render(&alone, camera);
    defer allocator.free(alone_pixels);

    var both = try sunWorld(true);
    defer both.deinit();
    const both_pixels = try render(&both, camera);
    defer allocator.free(both_pixels);

    const alone_shadow = lumaAt(alone_pixels, &camera, shadow_probe);
    const alone_lit = lumaAt(alone_pixels, &camera, lit_probe);
    const both_shadow = lumaAt(both_pixels, &camera, shadow_probe);
    const both_lit = lumaAt(both_pixels, &camera, lit_probe);
    std.debug.print("sun shadow: alone {d:.1}/{d:.1}, with a point light {d:.1}/{d:.1}\n", .{ alone_shadow, alone_lit, both_shadow, both_lit });
    try std.testing.expect(alone_shadow < alone_lit - 40.0);
    try std.testing.expectApproxEqAbs(alone_shadow, both_shadow, 3.0);
    try std.testing.expectApproxEqAbs(alone_lit, both_lit, 3.0);
}

/// A spot 3 m over the origin pointing straight down, a cube beside the cone's
/// axis, and the floor.
fn spotWorld(cube_casts: bool, light_casts: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addFloor(&world);
    try addCube(&world, math.vec3(1, 0.5, 0), cube_casts);
    const lamp = try world.createNamedEntity("Spot");
    // Transform -Z turned 90° about X points down.
    try world.setComponent(lamp, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-90)).translate(math.vec3(0, 3, 0)));
    try world.setComponent(lamp, components.LightComponent, .{
        .kind = .spot,
        .intensity = 40,
        .range = 10,
        .inner_cone = 40,
        .outer_cone = 50,
        .cast_shadows = light_casts,
    });
    return world;
}

test "a spot light's shadow darkens the floor behind a cube" {
    const camera = topCamera();
    // Seen from the spot at (0, 3, 0), the cube (x 0.5..1.5, top at 1 m)
    // shades the floor from x = 1.5 out to 2.25; the mirror point is open.
    const behind = math.vec3(1.9, 0, 0);
    const mirror = math.vec3(-1.9, 0, 0);

    var open = try spotWorld(false, true);
    defer open.deinit();
    const open_pixels = try render(&open, camera);
    defer allocator.free(open_pixels);
    var world = try spotWorld(true, true);
    defer world.deinit();
    const pixels = try render(&world, camera);
    defer allocator.free(pixels);
    var off = try spotWorld(true, false);
    defer off.deinit();
    const off_pixels = try render(&off, camera);
    defer allocator.free(off_pixels);

    const open_behind = lumaAt(open_pixels, &camera, behind);
    const open_mirror = lumaAt(open_pixels, &camera, mirror);
    const shadowed = lumaAt(pixels, &camera, behind);
    const lit = lumaAt(pixels, &camera, mirror);
    const not_casting = lumaAt(off_pixels, &camera, behind);
    std.debug.print("spot shadow: behind {d:.1} (no caster {d:.1}, light not casting {d:.1}), mirror {d:.1} (no caster {d:.1})\n", .{ shadowed, open_behind, not_casting, lit, open_mirror });
    try std.testing.expectApproxEqAbs(open_behind, open_mirror, 3.0);
    try std.testing.expect(shadowed < lit - 30.0);
    try std.testing.expectApproxEqAbs(open_mirror, lit, 3.0);
    // `Light.cast_shadows = false` on the spot takes the shadow away again.
    try std.testing.expectApproxEqAbs(open_behind, not_casting, 3.0);
}

/// Eight lamps of one kind, each over its own patch of the floor with a small
/// cube beside it: as many as own a shadow map at once.
const lamp_spots = [8][2]f32{ .{ -3.6, -2 }, .{ -1.2, -2 }, .{ 1.2, -2 }, .{ 3.6, -2 }, .{ -3.6, 2 }, .{ -1.2, 2 }, .{ 1.2, 2 }, .{ 3.6, 2 } };

fn eightLamps(kind: components.LightKind, cubes_cast: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    try addFloor(&world);
    for (lamp_spots) |at| {
        const cube = try world.createNamedEntity("Cube");
        try world.setComponent(cube, Transform, Transform.ident.withScale(0.3).translate(.{ at[0] + 0.4, 0.15, at[1], 0 }));
        var mesh = components.MeshRenderer{ .cast_shadows = cubes_cast };
        mesh.setMesh("cube");
        mesh.setMaterial("red");
        try world.setComponent(cube, components.MeshRenderer, mesh);
        const lamp = try world.createNamedEntity("Lamp");
        // A spot looks down -Z: turned to face the floor.
        try world.setComponent(lamp, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-90)).translate(.{ at[0], 0.8, at[1], 0 }));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = kind, .intensity = 12, .range = 1.6, .inner_cone = 60, .outer_cone = 70 });
    }
    return world;
}

test "eight lamps with a shadow map each: every one reads its own" {
    const camera = topCamera();
    for ([_]components.LightKind{ .point, .spot }) |kind| {
        var open = try eightLamps(kind, false);
        defer open.deinit();
        const open_pixels = try render(&open, camera);
        defer allocator.free(open_pixels);
        var world = try eightLamps(kind, true);
        defer world.deinit();
        const pixels = try render(&world, camera);
        defer allocator.free(pixels);
        for (lamp_spots, 0..) |at, index| {
            const behind = math.vec3(at[0] + 0.72, 0, at[1]);
            const beside = math.vec3(at[0] - 0.72, 0, at[1]);
            const behind_open = lumaAt(open_pixels, &camera, behind);
            const behind_cast = lumaAt(pixels, &camera, behind);
            std.debug.print("{s} lamp {d}: behind its cube {d:.1} (no caster {d:.1}), the other side {d:.1}\n", .{ @tagName(kind), index, behind_cast, behind_open, lumaAt(pixels, &camera, beside) });
            try std.testing.expect(behind_cast < behind_open * 0.6);
            try std.testing.expectApproxEqAbs(lumaAt(open_pixels, &camera, beside), lumaAt(pixels, &camera, beside), 2);
        }
    }
}

test "a far lamp's pool of light is the same whatever the camera's far plane is" {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident.withScale(12));
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("plane");
    mesh.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, mesh);
    for ([_]f32{ 6, -4, -16 }, 0..) |z, index| {
        const lamp = try world.createNamedEntity("Lamp");
        try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(@as(f32, @floatFromInt(index)) * 4 - 4, 1.2, z)));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 40, .range = 8, .cast_shadows = false });
    }
    // Lamplighter's own view: high and behind, its far plane at 1000.
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 14, 22), math.vec3(0, 0, -4));
    camera.far = 100;
    const near_plane = try render(&world, camera);
    defer allocator.free(near_plane);
    camera.far = 1000;
    const pixels = try render(&world, camera);
    defer allocator.free(pixels);
    var worst: u8 = 0;
    var lit: usize = 0;
    for (near_plane, pixels) |a, b| {
        worst = @max(worst, @max(a, b) - @min(a, b));
        if (b > 60 and b < 255) lit += 1;
    }
    std.debug.print("far plane 100 vs 1000: worst channel difference {d}, {d} lit\n", .{ worst, lit });
    try std.testing.expect(lit > 1000);
    try std.testing.expect(worst <= 3);
}
