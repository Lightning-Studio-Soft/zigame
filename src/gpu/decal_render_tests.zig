//! **Decals on a real device** (docs/RENDERING.md → "Decals"): a `Decal`
//! projects its picture down its box onto the opaque surfaces inside it —
//! measured by the colour of pixels projected through the renderer's own
//! view-projection, never by "it rendered".
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;

const width: u32 = 128;
const height: u32 = 128;

/// Looking straight down at the origin from 8 m up, the picture's top toward -Z.
const overhead: world_renderer.EntityCamera = .{
    .pos = .{ 0, 8, 0, 0 },
    .forward = .{ 0, -1, 0, 0 },
    .up = .{ 0, 0, -1, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

/// Up the +Z axis and above, looking down at the origin at 45 degrees.
const oblique: world_renderer.EntityCamera = .{
    .pos = .{ 3, 4, 5, 0 },
    .forward = .{ -0.4243, -0.5657, -0.7071, 0 },
    .up = .{ 0, 1, 0, 0 },
    .fov_y = 1.0,
    .near = 0.1,
    .far = 100,
};

fn addMesh(world: *World, mesh: []const u8, material: []const u8, transform: Transform) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

/// A white floor under a sun: what every decal lands on.
fn floor(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-60)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
    _ = try addMesh(world, "plane", "white", Transform.ident);
}

fn addDecal(world: *World, position: math.Vec, decal: components.Decal) !Entity {
    const entity = try world.createNamedEntity("Decal");
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    try world.setComponent(entity, components.Decal, decal);
    return entity;
}

fn render(world: *const World, camera: world_renderer.EntityCamera) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var view = camera;
    return headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
}

/// The pixel a world point lands on, through `camera`'s own view-projection.
fn project(camera: world_renderer.EntityCamera, point: math.Vec) [2]u32 {
    var view = camera;
    const view_proj = zm.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height))));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    const x = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    const y = (0.5 - ndc_y * 0.5) * @as(f32, @floatFromInt(height));
    return .{ @intFromFloat(std.math.clamp(x, 2, @as(f32, @floatFromInt(width - 3)))), @intFromFloat(std.math.clamp(y, 2, @as(f32, @floatFromInt(height - 3)))) };
}

/// Mean colour of the 3x3 patch around where `point` lands.
fn colourAt(pixels: []const u8, camera: world_renderer.EntityCamera, point: math.Vec) [3]f64 {
    const at = project(camera, point);
    return support.meanColor(pixels, width, at[0] - 1, at[0] + 2, at[1] - 1, at[1] + 2);
}

test "a red decal paints the floor inside its box and nothing outside it" {
    var world = World.init(allocator);
    defer world.deinit();
    try floor(&world);
    const bare = try render(&world, overhead);
    defer allocator.free(bare);
    _ = try addDecal(&world, math.vec3(0, 0.2, 0), .{ .color = .{ 1, 0, 0, 1 }, .size = .{ 2, 1, 2, 0 } });
    const painted = try render(&world, overhead);
    defer allocator.free(painted);

    const inside = colourAt(painted, overhead, math.vec3(0.5, 0, 0.5));
    errdefer std.debug.print("\n[decal] inside {d:.1} {d:.1} {d:.1}\n", .{ inside[0], inside[1], inside[2] });
    if (support.printMode()) std.debug.print("\n[decal] inside {d:.1} {d:.1} {d:.1}\n", .{ inside[0], inside[1], inside[2] });
    // An unlit red, painted opaque: #ff0000.
    try std.testing.expect(inside[0] > 250 and inside[1] < 5 and inside[2] < 5);
    // Outside the box's footprint the floor is untouched, byte for byte.
    const outside = colourAt(painted, overhead, math.vec3(2.5, 0, 0));
    const before = colourAt(bare, overhead, math.vec3(2.5, 0, 0));
    try std.testing.expectEqualSlices(f64, &before, &outside);
}

test "a multiply decal darkens the lit floor by its colour, keeping the light" {
    var world = World.init(allocator);
    defer world.deinit();
    try floor(&world);
    const bare = try render(&world, overhead);
    defer allocator.free(bare);
    _ = try addDecal(&world, math.vec3(0, 0.2, 0), .{ .color = .{ 0.25, 0.25, 0.25, 1 }, .size = .{ 2, 1, 2, 0 }, .blend = .multiply });
    const stained = try render(&world, overhead);
    defer allocator.free(stained);
    const lit = support.meanLuma(bare, width, 60, 68, 60, 68);
    const dark = support.meanLuma(stained, width, 60, 68, 60, 68);
    errdefer std.debug.print("\n[decal] multiply: {d:.1} -> {d:.1}\n", .{ lit, dark });
    if (support.printMode()) std.debug.print("\n[decal] multiply: {d:.1} -> {d:.1}\n", .{ lit, dark });
    // x0.25 in linear light is x0.25^(1/2.2) = 0.53 of the encoded value.
    try std.testing.expectApproxEqAbs(lit * 0.533, dark, 3.0);
}

test "a decal whose box misses every surface changes nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    try floor(&world);
    const bare = try render(&world, overhead);
    defer allocator.free(bare);
    // A metre above the floor, half a metre deep: the floor is not inside.
    _ = try addDecal(&world, math.vec3(0, 1.5, 0), .{ .color = .{ 1, 0, 0, 1 }, .size = .{ 2, 1, 2, 0 } });
    const hovering = try render(&world, overhead);
    defer allocator.free(hovering);
    try reference_picture.expectSame(bare, hovering);
}

test "normal fade keeps a floor decal off the side of a crate standing in it" {
    var world = World.init(allocator);
    defer world.deinit();
    try floor(&world);
    _ = try addMesh(&world, "cube", "white", Transform.ident.translate(math.vec3(0, 0.5, 0)));
    const decal = try addDecal(&world, math.vec3(0, 0.5, 0), .{ .color = .{ 0, 0, 1, 1 }, .size = .{ 3, 2, 3, 0 }, .normal_fade = 0 });
    // The crate's +Z face, seen from the oblique camera.
    const side = math.vec3(0.1, 0.5, 0.5);
    const everywhere = try render(&world, oblique);
    defer allocator.free(everywhere);
    const painted_side = colourAt(everywhere, oblique, side);
    const decal_value = world.getComponentMut(decal, components.Decal) orelse return error.NoDecal;
    decal_value.normal_fade = 1;
    const faded = try render(&world, oblique);
    defer allocator.free(faded);
    const clean_side = colourAt(faded, oblique, side);
    const top = colourAt(faded, oblique, math.vec3(0, 1, 0));
    const report = "\n[decal] side painted {d:.1},{d:.1},{d:.1}; side faded {d:.1},{d:.1},{d:.1}; top {d:.1},{d:.1},{d:.1}\n";
    const values = .{ painted_side[0], painted_side[1], painted_side[2], clean_side[0], clean_side[1], clean_side[2], top[0], top[1], top[2] };
    errdefer std.debug.print(report, values);
    if (support.printMode()) std.debug.print(report, values);
    // normal_fade 0: the side is painted blue.
    try std.testing.expect(painted_side[2] > 200 and painted_side[0] < 30);
    // normal_fade 1: the side is its own white again, the top still blue.
    try std.testing.expect(clean_side[0] > 100 and clean_side[1] > 100);
    try std.testing.expect(top[2] > 200 and top[0] < 30);
}
