//! Contact-hardening shadows (PCSS) on a device (docs/RENDERING.md → "Soft
//! shadows"): a tall thin pole's shadow seen from straight above, its edge
//! width measured near the pole's foot and near the shadow's far tip. A hard
//! shadow has the same edge everywhere; a light with a size (`Light.shadow_softness`)
//! keeps the edge sharp where the shadow touches its caster and widens it with
//! the distance the light travels past the caster.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const presets = @import("../environment/presets.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const size: u32 = 512;
/// Metres the orthographic view is across.
const view_metres: f32 = 6;

/// Straight down on the floor around the shadow: world X to the right,
/// world -Z up the image.
fn topCamera() world_renderer.EntityCamera {
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(2, 10, 0), math.vec3(2, 0, 0));
    camera.up = math.vec3(0, 0, -1);
    camera.mode = .orthographic;
    camera.ortho_size = view_metres / 2;
    return camera;
}

fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec) [2]f32 {
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(1.0));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    return .{
        (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(size)),
        (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(size)),
    };
}

fn luma(pixels: []const u8, column: usize, row: usize) f32 {
    const index = (row * size + column) * 4;
    return 0.2126 * @as(f32, @floatFromInt(pixels[index])) +
        0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) +
        0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
}

/// The shadow's edge across its width at `x` metres along it: walking the
/// image column through `(x, 0, 0)` from the shadow's centre line toward -Z,
/// the pixels spent between 10 % and 90 % of the way from shadow to light
/// (the mean of the column and its two neighbours).
fn edgeWidth(pixels: []const u8, camera: *const world_renderer.EntityCamera, x: f32) f32 {
    const center = pixelOf(camera, math.vec3(x, 0, 0));
    const column: usize = @intFromFloat(center[0]);
    const row: usize = @intFromFloat(center[1]);
    var total: f32 = 0;
    for (column - 1..column + 2) |sample_column| {
        // From the centre line out to 60 px (0.7 m): the pole is 0.6 m wide.
        const dark = luma(pixels, sample_column, row);
        const light = luma(pixels, sample_column, row - 60);
        var transition: f32 = 0;
        for (row - 60..row + 1) |sample_row| {
            const fraction = (luma(pixels, sample_column, sample_row) - dark) / @max(light - dark, 1);
            if (fraction > 0.1 and fraction < 0.9) transition += 1;
        }
        total += transition;
    }
    return total / 3.0;
}

/// A white floor, a 0.6 m pole 4 m tall at the origin, and `light` 45° up
/// from -X, so the pole's shadow runs 4 m along +X.
fn poleWorld(light: components.LightComponent) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident);
    var floor_mesh = components.MeshRenderer{ .cast_shadows = false };
    floor_mesh.setMesh("plane");
    floor_mesh.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, floor_mesh);
    const pole = try world.createNamedEntity("Pole");
    try world.setComponent(pole, Transform, Transform.ident.withScaleVec(math.vec3(0.6, 4, 0.6)).translate(math.vec3(0, 2, 0)));
    var pole_mesh = components.MeshRenderer{};
    pole_mesh.setMesh("cube");
    pole_mesh.setMaterial("white");
    try world.setComponent(pole, components.MeshRenderer, pole_mesh);
    const sun = try world.createNamedEntity("Light");
    try world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.vec3(1, -1, 0)) });
    try world.setComponent(sun, components.LightComponent, light);
    return world;
}

fn render(world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = topCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), size, size, 0, null);
}

test "a sun with a size softens the far end of a shadow and keeps the foot sharp" {
    const camera = topCamera();
    // Found with 1.0's bias, and where a shadow meets what throws it (`World.shadows_meet_casters`).
    var ways: [2][2][2]f32 = undefined;
    for ([_]bool{ false, true }, &ways) |meets, *widths| {
        for ([_]f32{ 0, 3 }, widths) |softness, *width| {
            var world = try poleWorld(.{ .kind = .directional, .intensity = 3, .shadow_softness = softness });
            defer world.deinit();
            world.shadows_meet_casters = meets;
            const pixels = try render(&world);
            defer allocator.free(pixels);
            // Near the foot (0.4 m out) and near the tip (3.6 m out).
            width.* = .{ edgeWidth(pixels, &camera, 0.4), edgeWidth(pixels, &camera, 3.6) };
            // Still a shadow down the middle, far from the edge.
            const middle = pixelOf(&camera, math.vec3(2, 0, 0));
            const open = pixelOf(&camera, math.vec3(2, 0, -1.5));
            try std.testing.expect(luma(pixels, @intFromFloat(middle[0]), @intFromFloat(middle[1])) < luma(pixels, @intFromFloat(open[0]), @intFromFloat(open[1])) - 40);
        }
        std.debug.print("sun shadow edge (px), meets {}: hard foot {d:.1} tip {d:.1}; softness 3 deg foot {d:.1} tip {d:.1}\n", .{ meets, widths[0][0], widths[0][1], widths[1][0], widths[1][1] });
        // Hard: the same filter everywhere.
        try std.testing.expectApproxEqAbs(widths[0][0], widths[0][1], 1.5);
        // Soft: the tip's penumbra is several times the foot's.
        try std.testing.expect(widths[1][1] > widths[1][0] * 3);
    }
    // The foot stays within a few pixels of the hard shadow's (the blocker
    // search averages in a little of the pole above the contact)...
    try std.testing.expect(ways[0][1][0] < ways[0][0][0] + 4);
    // ...and where the shadow meets the pole no hard edge is wider, nor is the soft one at the foot.
    for ([_][2]usize{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 } }) |at| try std.testing.expect(ways[1][at[0]][at[1]] <= ways[0][at[0]][at[1]] + 0.5);
}

/// How wide the edge along the middle of `pixels` is, a picture `metres` wide that is light at one end and dark at the other: from a
/// tenth of the light to nine tenths of it, in metres. `down`: it goes on from row to row.
fn edgeMetres(pixels: []const u8, metres: f32, down: bool) f32 {
    var light: [size]f32 = @splat(0);
    for (0..size) |at| {
        // Over an eighth of a picture, for a filter's reads leave grain in it.
        for (size / 2 - size / 16..size / 2 + size / 16) |beside| {
            const pixel = if (down) at * size + beside else beside * size + at;
            const level = @as(f32, @floatFromInt(pixels[pixel * 4 + 1])) / 255.0;
            light[at] += if (level <= 0.04045) level / 12.92 else std.math.pow(f32, (level + 0.055) / 1.055, 2.4);
        }
    }
    const span = light[size - 1] - light[0];
    var ends: [2]f32 = undefined;
    for ([_]f32{ 0.1, 0.9 }, &ends) |part, *end| {
        const level = light[0] + span * part;
        const past = for (1..size) |at| {
            if ((light[at] - level) * span >= 0) break at;
        } else size - 1;
        end.* = @as(f32, @floatFromInt(past)) - (light[past] - level) / (light[past] - light[past - 1]);
    }
    return (ends[1] - ends[0]) * metres / size;
}

test "a sun's shadow has an edge as wide as the sun makes it, and in a project from 1.0 twice as wide" {
    // Behind a post 0.6 m thick, and behind the edge of a roof 4 m up: 4 m from its foot, with the sun 45 degrees high. So much of the
    // half-shadow of an even disc lies between a tenth of its light and nine tenths.
    const between = 0.687;
    var least: [2]f32 = @splat(9);
    var most: [2]f32 = @splat(0);
    for ([_]bool{ false, true }) |roof| for ([_]f32{ 0.5, 2, 4, 10 }) |softness| for ([_]u32{ 1, 3 }) |maps| {
        // A wider sun leaves no core behind the post, and three maps of the little that is seen here are so fine that its filter ends
        // at its most (`PCSS_MAX_TEXELS`).
        if (softness > 2 and (!roof or maps > 1)) continue;
        const across = 2 * @tan(std.math.degreesToRadians(softness) / 2) * 4 * @sqrt(2.0) * @as(f32, if (roof) @sqrt(2.0) else 1);
        const metres = @max(4 * across, 0.4);
        var world = try poleWorld(.{ .kind = .directional, .intensity = 2, .shadow_softness = softness, .shadow_cascades = maps });
        defer world.deinit();
        // The picture of a wide sun's edge is wider than the floor.
        const things = world.entitiesWith(components.MeshRenderer);
        const thing = things[1];
        try world.setComponent(things[0], Transform, Transform.ident.withScaleVec(math.vec3(4, 1, 4)));
        // Its shadow's edge lies along the middle of the picture. A post's far face is where the light leaves it last.
        if (roof) try world.setComponent(thing, Transform, .{ .position = math.vec3(-3, 2, 0), .scale = math.vec3(6, 4, 12) });
        var camera = world_renderer.EntityCamera.lookingAt(math.vec3(4, 10, if (roof) 0 else -0.3), math.vec3(4, 0, if (roof) 0 else -0.3));
        camera.up = math.vec3(0, 0, -1);
        camera.mode = .orthographic;
        camera.ortho_size = metres / 2;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .tonemap = .none });
        var widths: [2]f32 = undefined;
        for ([_]bool{ true, false }, &widths) |meets, *width| {
            world.shadows_meet_casters = meets;
            const device = try headless.sharedDevice();
            var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
            defer renderer.deinit();
            const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
            defer allocator.free(pixels);
            width.* = edgeMetres(pixels, metres, !roof) / (between * across);
            least[@intFromBool(!meets)] = @min(least[@intFromBool(!meets)], width.*);
            most[@intFromBool(!meets)] = @max(most[@intFromBool(!meets)], width.*);
        }
        errdefer std.debug.print("{s}, a sun {d} degrees wide, {d} maps: the edge is {d:.2} times as wide as the sun makes it, and {d:.2} times in 1.0\n", .{ if (roof) "roof" else "post", softness, maps, widths[0], widths[1] });
        try std.testing.expect(widths[0] > 0.7 and widths[0] < 1.3);
        // 1.0's ends there in one map as well.
        if (softness < 10) try std.testing.expect(widths[1] > 1.4 and widths[1] < 2.4);
    };
    std.debug.print("a sun's shadow edge against its own width: {d:.2} to {d:.2}, in 1.0 {d:.2} to {d:.2}\n", .{ least[0], most[0], least[1], most[1] });
}

test "a spot with a radius softens the far end of its shadow too" {
    const camera = topCamera();
    var widths: [2][2]f32 = undefined;
    for ([_]f32{ 0, 0.3 }, 0..) |softness, case| {
        var world = try poleWorld(.{ .kind = .spot, .intensity = 400, .range = 40, .inner_cone = 30, .outer_cone = 40, .shadow_softness = softness });
        defer world.deinit();
        // The spot sits up the light's ray, 12 m back from the pole's top,
        // aimed down it (the Transform already points along (1, -1, 0)).
        const spot = world.entitiesWith(components.LightComponent)[0];
        const transform = world.getComponentMut(spot, Transform).?;
        transform.position = math.vec3(0, 4, 0) - math.normalize3(math.vec3(1, -1, 0)) * math.splat3(12);
        const pixels = try render(&world);
        defer allocator.free(pixels);
        widths[case] = .{ edgeWidth(pixels, &camera, 0.4), edgeWidth(pixels, &camera, 3.6) };
    }
    std.debug.print("spot shadow edge (px): hard foot {d:.1} tip {d:.1}; radius 0.3 m foot {d:.1} tip {d:.1}\n", .{ widths[0][0], widths[0][1], widths[1][0], widths[1][1] });
    try std.testing.expect(widths[1][1] > widths[1][0] * 2);
    try std.testing.expect(widths[1][1] > widths[0][1] + 4);
}
