//! The sun's cascades on a device (docs/RENDERING.md → "Cascades"): the same
//! scene with one map and with four, measured — how sharp a shadow edge 10 m
//! away is, whether a shadow 100 m away exists at all, and whether the edge
//! jumps where one cascade hands over to the next.
//!
//! Every probe is a world point projected through the renderer's own
//! view-projection; the edge width is the number of pixels a scanline spends
//! between 10 % and 90 % of the way from shadow to light.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const presets = @import("../environment/presets.zig");
const shadow = @import("shadow_system.zig");
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 640;
/// 45° up from -X: shadows fall toward +X.
const sun_direction = math.vec3(1, -1, 0);
const height: u32 = 360;

fn camera() world_renderer.EntityCamera {
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 5, 8), math.vec3(0, 0, -25));
    view.far = 400;
    return view;
}

const Pixel = struct { x: f32, y: f32 };

fn project(view: *const world_renderer.EntityCamera, point: Vec) Pixel {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(view.viewMatrix(), view.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    return .{
        .x = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)),
        .y = (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height)),
    };
}

fn luma(pixels: []const u8, column: usize, row: usize) f32 {
    const index = (row * width + column) * 4;
    return 0.2126 * @as(f32, @floatFromInt(pixels[index])) +
        0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) +
        0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
}

/// Mean luma of the 3x3 patch at `point`.
fn lumaAt(pixels: []const u8, view: *const world_renderer.EntityCamera, point: Vec) f32 {
    const pixel = project(view, point);
    const column: usize = @intFromFloat(std.math.clamp(pixel.x, 1, @as(f32, @floatFromInt(width - 2))));
    const row: usize = @intFromFloat(std.math.clamp(pixel.y, 1, @as(f32, @floatFromInt(height - 2))));
    var total: f32 = 0;
    for (row - 1..row + 2) |y| {
        for (column - 1..column + 2) |x| total += luma(pixels, x, y);
    }
    return total / 9.0;
}

/// Pixels between 10 % and 90 % of the way from the shadow to the light along
/// the scanline through the shadow edge at `point`, 24 pixels either side.
fn edgeWidth(pixels: []const u8, view: *const world_renderer.EntityCamera, point: Vec) f32 {
    const pixel = project(view, point);
    const row: usize = @intFromFloat(std.math.clamp(pixel.y, 0, @as(f32, @floatFromInt(height - 1))));
    const center: usize = @intFromFloat(std.math.clamp(pixel.x, 30, @as(f32, @floatFromInt(width - 31))));
    var dark: f32 = std.math.floatMax(f32);
    var light: f32 = 0;
    for (center - 24..center + 25) |column| {
        const value = luma(pixels, column, row);
        dark = @min(dark, value);
        light = @max(light, value);
    }
    if (light - dark < 20) return -1; // no edge here at all
    // Sub-pixel: the summed fraction of each pixel's way from 10 % to 90 %.
    var transition: f32 = 0;
    for (center - 24..center + 25) |column| {
        const fraction = (luma(pixels, column, row) - dark) / (light - dark);
        transition += std.math.clamp((fraction - 0.1) / 0.8, 0, 1) * std.math.clamp((0.9 - fraction) / 0.8, 0, 1) * 4.0;
    }
    return transition;
}

fn addBox(world: *World, name: []const u8, center: Vec, size: Vec) !void {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident.withScaleVec(size).translate(center));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    mesh.setMaterial("white");
    try world.setComponent(entity, components.MeshRenderer, mesh);
}

/// A 400 m white floor, a sun 45° up from -X (shadows fall toward +X), a wall
/// running away from the camera from 7 m out and one 100 m away.
fn cascadeWorld(light: components.LightComponent) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident.withScaleVec(math.vec3(40, 1, 40)));
    var floor_mesh = components.MeshRenderer{ .cast_shadows = false };
    floor_mesh.setMesh("plane");
    floor_mesh.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, floor_mesh);
    // Near wall: x -1, 3 m tall, z -40..2: its shadow's far edge is x = 2.
    try addBox(&world, "NearWall", math.vec3(-1.1, 1.5, -19), math.vec3(0.2, 3, 42));
    // Far wall: x -4, 8 m tall, z -110..-90: shadow from x = -3.5 to 4.5.
    try addBox(&world, "FarWall", math.vec3(-4, 4, -100), math.vec3(1, 8, 20));
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(sun_direction) });
    var value = light;
    value.kind = .directional;
    value.intensity = 3;
    try world.setComponent(sun, components.LightComponent, value);
    return world;
}

fn render(world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const view = camera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
}

test "four cascades sharpen a near shadow edge that one map over the same reach blurs" {
    // Both reach 120 m; one map spreads its 4096 texels over all of it.
    var one = try cascadeWorld(.{ .shadow_cascades = 1, .shadow_distance = 120 });
    defer one.deinit();
    // So near what throws it one map's edge is sharp as well where it is found without
    // 1.0's bias (`the sun meets what throws the shadow`): the filter is what is measured.
    one.shadows_meet_casters = false;
    const one_pixels = try render(&one);
    defer allocator.free(one_pixels);
    var four = try cascadeWorld(.{ .shadow_cascades = 4, .shadow_distance = 120 });
    defer four.deinit();
    four.shadows_meet_casters = false;
    const four_pixels = try render(&four);
    defer allocator.free(four_pixels);

    const view = camera();
    // 10.6 m ahead of the camera: inside the first of four cascades.
    const edge = math.vec3(1.9, 0, -2);
    const one_width = edgeWidth(one_pixels, &view, edge);
    const four_width = edgeWidth(four_pixels, &view, edge);
    std.debug.print("near shadow edge at 10 m: one cascade {d:.2} px, four {d:.2} px\n", .{ one_width, four_width });
    try std.testing.expect(one_width > 0 and four_width > 0);
    try std.testing.expect(four_width < one_width * 0.6);
    // Both still put the shadow where it belongs.
    try std.testing.expect(lumaAt(four_pixels, &view, math.vec3(0.5, 0, -2)) < lumaAt(four_pixels, &view, math.vec3(3.5, 0, -2)) - 40);
}

test "shadow_distance reaches a shadow 100 m away that the default 40 m does not" {
    var near = try cascadeWorld(.{});
    defer near.deinit();
    const near_pixels = try render(&near);
    defer allocator.free(near_pixels);
    var far = try cascadeWorld(.{ .shadow_cascades = 4, .shadow_distance = 150 });
    defer far.deinit();
    const far_pixels = try render(&far);
    defer allocator.free(far_pixels);

    const view = camera();
    const shadowed = math.vec3(1, 0, -100);
    const open = math.vec3(1, 0, -80);
    const default_shadowed = lumaAt(near_pixels, &view, shadowed);
    const default_open = lumaAt(near_pixels, &view, open);
    const reach_shadowed = lumaAt(far_pixels, &view, shadowed);
    const reach_open = lumaAt(far_pixels, &view, open);
    std.debug.print("shadow at 100 m: default {d:.1} vs open {d:.1}; distance 150 {d:.1} vs open {d:.1}\n", .{ default_shadowed, default_open, reach_shadowed, reach_open });
    try std.testing.expectApproxEqAbs(default_shadowed, default_open, 4.0);
    try std.testing.expect(reach_shadowed < reach_open - 40);
}

/// The sun's frame for `camera()` exactly as the renderer builds it.
fn sunFrame(settings: shadow.SunSettings) shadow.ShadowFrameData {
    const view = camera();
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_matrix = view.viewMatrix();
    const view_proj = zm.mul(view_matrix, view.projectionMatrix(aspect));
    const camera_view = shadow.CameraView{
        .position = view.pos,
        .forward = shadow.viewForward(view_matrix),
        .view_proj = view_proj,
        .inv_view_proj = zm.inverse(view_proj),
    };
    const direction = math.normalize3(sun_direction);
    const lights = [_]GpuLight{.{ .dir_x = direction[0], .dir_y = direction[1], .dir_z = direction[2], .dir_w = 0, .col_w = 3, .param_z = 1 }};
    return shadow.buildShadowFrameWith(&lights, camera_view, settings, @import("constants.zig").CSM_CASCADE_SIZE);
}

/// The floor point on `x = 6` (clear of both walls' shadows) at view depth `depth`.
fn floorAtDepth(depth: f32) Vec {
    const view = camera();
    const forward = math.normalize3(view.forward);
    const x: f32 = 6;
    // dot((x, 0, z) - eye, forward) = depth, solved for z.
    const z = (depth - (x - view.pos[0]) * forward[0] + view.pos[1] * forward[1]) / forward[2] + view.pos[2];
    return math.vec3(x, 0, z);
}

/// Where `point` lands in a cascade's map: NDC x, y and depth.
fn inCascadeNdc(frame: *const shadow.ShadowFrameData, cascade: usize, point: Vec) [3]f32 {
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), frame.cascades[cascade].view_proj);
    return .{ clip[0] / clip[3], clip[1] / clip[3], clip[2] / clip[3] };
}

test "the blend band fades one cascade into the next across the split instead of switching" {
    // A slab high up toward the sun that cascade 1's box holds and cascade
    // 0's does not (its depth range ends 50 m above its own slice): on the
    // floor it shadows, cascade 0 says "lit" and cascade 1 "shadowed". So
    // walking the floor across the split, a hard switch is a one-step jump
    // from light to shadow; the blend band is a ramp as long as the band.
    const settings = shadow.SunSettings{ .cascades = 4, .distance = 120, .blend = 0.3 };
    const frame = sunFrame(settings);
    const split = frame.cascade_splits[0];
    const band = settings.blend * split;
    const receiver = floorAtDepth(split - band * 0.5);
    const toward_sun = -math.normalize3(sun_direction);
    var slab: ?Vec = null;
    var distance: f32 = 20;
    while (distance < 400) : (distance += 1) {
        const center = receiver + toward_sun * math.splat3(distance);
        var fits = true;
        for ([_]f32{ -3, 3 }) |dx| for ([_]f32{ -0.25, 0.25 }) |dy| for ([_]f32{ -8, 8 }) |dz| {
            const corner = center + math.vec3(dx, dy, dz);
            // Nearer the sun than cascade 0's near plane (clipped out of its
            // map), and wholly inside cascade 1's box.
            const first = inCascadeNdc(&frame, 0, corner);
            const second = inCascadeNdc(&frame, 1, corner);
            if (first[2] > -0.02) fits = false;
            if (second[2] < 0.02 or second[2] > 0.98 or @abs(second[0]) > 0.95 or @abs(second[1]) > 0.95) fits = false;
        };
        if (fits) {
            slab = center;
            break;
        }
    }
    const slab_center = slab orelse return error.NoSlabPosition;

    var profiles: [2][24]f32 = undefined;
    for ([_]f32{ 0.0, settings.blend }, 0..) |blend, case| {
        var world = try cascadeWorld(.{ .shadow_cascades = settings.cascades, .shadow_distance = settings.distance, .cascade_blend = blend });
        defer world.deinit();
        try addBox(&world, "Slab", slab_center, math.vec3(6, 0.5, 16));
        const pixels = try render(&world);
        defer allocator.free(pixels);
        const view = camera();
        for (&profiles[case], 0..) |*value, step| {
            // From 1.5 bands before the split to half a band past it.
            const depth = split - band * 1.5 + band * 2.0 * @as(f32, @floatFromInt(step)) / 23.0;
            value.* = lumaAt(pixels, &view, floorAtDepth(depth));
        }
    }
    var jumps = [2]f32{ 0, 0 };
    var ramp = [2]usize{ 0, 0 };
    const lit = profiles[0][0];
    const dark = std.mem.min(f32, &profiles[0]);
    for (0..2) |case| {
        for (profiles[case], 0..) |value, step| {
            if (step > 0) jumps[case] = @max(jumps[case], @abs(value - profiles[case][step - 1]));
            const fraction = (value - dark) / @max(lit - dark, 1);
            if (fraction > 0.1 and fraction < 0.9) ramp[case] += 1;
        }
    }
    std.debug.print("split {d:.1} m, band {d:.1} m, slab at {d:.1},{d:.1},{d:.1}\nhard switch: {any}\nblend 0.3:   {any}\nlargest step: hard {d:.1}, blended {d:.1}; samples mid-way: hard {d}, blended {d}\n", .{ split, band, slab_center[0], slab_center[1], slab_center[2], profiles[0], profiles[1], jumps[0], jumps[1], ramp[0], ramp[1] });
    // The slab really is only in cascade 1: lit before the split, dark after.
    try std.testing.expect(lit > dark + 40);
    try std.testing.expect(ramp[0] <= 1);
    try std.testing.expect(ramp[1] >= 5);
    try std.testing.expect(jumps[1] < jumps[0] * 0.5);
}
