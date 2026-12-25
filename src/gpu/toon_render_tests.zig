//! What the toon model does to the picture, measured on a real device
//! (docs/RENDERING.md → "Toon shading"): bands are flat and countable, the
//! shadow side wears the tint, a shadow map feeds the bands, the rim and the
//! specular dot land where they should, a ramp replaces the bands — and a
//! material that stays PBR renders what it did, whatever toon
//! fields it carries. Every probe is projected through the renderer's own
//! view-projection (the house rule of `material_render_tests.zig`).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const reference_picture = @import("reference_picture.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const Material = components.MaterialComponent;
const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 320;

/// Straight at the ball from +Z, level with it.
fn ballCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 4), math.vec3(0, 1, 0));
}

fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec) struct { x: usize, y: usize } {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const px = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    const py = (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height));
    return .{
        .x = @intFromFloat(std.math.clamp(px, 1.0, @as(f32, @floatFromInt(width - 2)))),
        .y = @intFromFloat(std.math.clamp(py, 1.0, @as(f32, @floatFromInt(height - 2)))),
    };
}

fn rgbAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) [3]f32 {
    const center = pixelOf(camera, point);
    var total = [3]f32{ 0, 0, 0 };
    for (center.y - 1..center.y + 2) |row| {
        for (center.x - 1..center.x + 2) |column| {
            const index = (row * width + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
        }
    }
    for (&total) |*channel| channel.* /= 9;
    return total;
}

fn luma(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    return luma(rgbAt(pixels, camera, point));
}

/// A directional light from a direction (unit, surface → light is `-direction`).
fn addSunAlong(world: *World, direction: Vec, cast_shadows: bool) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(direction)) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = cast_shadows });
}

/// A unit ball at (0, 1, 0) wearing `material` (a white base).
fn addBall(world: *World, material: ?Material) !Entity {
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, Transform.ident.withScale(2).translate(math.vec3(0, 1, 0)));
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("sphere");
    renderer.setMaterial("white");
    try world.setComponent(ball, components.MeshRenderer, renderer);
    if (material) |value| try world.setComponent(ball, Material, value);
    return ball;
}

fn renderWorld(device: *headless.HeadlessDevice, world: *const World, root: ?[]const u8) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    if (root) |path| renderer.setAssetRoot(path);
    const camera = ballCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// A point on the ball's surface at `angle` degrees from +Z toward +X, in
/// the horizontal plane through its centre.
fn onBall(angle_degrees: f32) Vec {
    const angle = math.toRadians(angle_degrees);
    return math.vec3(@sin(angle), 1, @cos(angle));
}

/// How many distinct luma levels (in steps of 6/255) the centre row of the
/// ball shows: the count of tones.
fn tonesAcross(pixels: []const u8, camera: *const world_renderer.EntityCamera) usize {
    var seen: [64]bool = @splat(false);
    var count: usize = 0;
    const left = pixelOf(camera, onBall(-88));
    const right = pixelOf(camera, onBall(88));
    var column = left.x + 3;
    while (column + 3 < right.x) : (column += 1) {
        const index = (left.y * width + column) * 4;
        const value = luma(.{ @floatFromInt(pixels[index]), @floatFromInt(pixels[index + 1]), @floatFromInt(pixels[index + 2]) });
        const bucket: usize = @intFromFloat(value / 6.0);
        if (!seen[@min(bucket, 63)]) {
            seen[@min(bucket, 63)] = true;
            count += 1;
        }
    }
    return count;
}

test "toon, one band: the lit side is one flat tone, the shadow side the tint; PBR falls off" {
    const device = try headless.sharedDevice();
    const camera = ballCamera();
    // The light from the right and a little in front: the +X half is lit.
    const light_direction = math.vec3(-1, -0.2, -0.4);
    // A mid grey: white under a 2.5 sun saturates in both models and a
    // saturated lit side hides the fall-off; a dark grey squeezes the
    // shadow's blue tint into the tone curve's toe.
    const grey: math.Vec = .{ 0.5, 0.5, 0.5, 1 };
    var pbr_world = World.init(allocator);
    defer pbr_world.deinit();
    try addSunAlong(&pbr_world, light_direction, false);
    _ = try addBall(&pbr_world, .{ .base_color = grey });
    const pbr = try renderWorld(device, &pbr_world, null);
    defer allocator.free(pbr);

    var toon_world = World.init(allocator);
    defer toon_world.deinit();
    try addSunAlong(&toon_world, light_direction, false);
    _ = try addBall(&toon_world, .{ .model = .toon, .toon_bands = 1, .base_color = grey, .shadow_tint = .{ 0.3, 0.3, 0.9, 1 } });
    const toon = try renderWorld(device, &toon_world, null);
    defer allocator.free(toon);

    // Two points on the lit half at different N.L: flat in toon, a fall-off in PBR.
    const near_light = lumaAt(toon, &camera, onBall(60));
    const oblique = lumaAt(toon, &camera, onBall(15));
    const pbr_near = lumaAt(pbr, &camera, onBall(60));
    const pbr_oblique = lumaAt(pbr, &camera, onBall(15));
    const shadow = rgbAt(toon, &camera, onBall(-60));
    std.debug.print("\n[toon] lit {d:.1} vs oblique {d:.1} (PBR {d:.1} vs {d:.1}); shadow {d:.0},{d:.0},{d:.0}\n", .{ near_light, oblique, pbr_near, pbr_oblique, shadow[0], shadow[1], shadow[2] });
    try std.testing.expect(@abs(near_light - oblique) <= 3);
    // Measured 12.6 luma apart in PBR on the rig (227.0 vs 214.4): a clear
    // fall-off against the toon's 0.
    try std.testing.expect(@abs(pbr_near - pbr_oblique) > 8);
    // The shadow side: darker than the lit side and tinted blue.
    try std.testing.expect(luma(shadow) < near_light - 40);
    try std.testing.expect(shadow[2] > shadow[0] + 20);
    try std.testing.expect(std.mem.indexOfDiff(u8, pbr, toon) != null);
}

test "bands are countable: one band two tones, three bands four, PBR many" {
    const device = try headless.sharedDevice();
    const camera = ballCamera();
    const light_direction = math.vec3(-1, 0, -0.15);
    var counts: [3]usize = undefined;
    const materials = [_]?Material{
        .{ .model = .toon, .toon_bands = 1, .toon_softness = .{ 0, 0, 0, 0 } },
        .{ .model = .toon, .toon_bands = 3, .toon_thresholds = .{ 0.35, 0.6, 0.85, 0.95 }, .toon_softness = .{ 0, 0, 0, 0 } },
        .{},
    };
    for (materials, 0..) |material, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addSunAlong(&world, light_direction, false);
        _ = try addBall(&world, material);
        const pixels = try renderWorld(device, &world, null);
        defer allocator.free(pixels);
        counts[index] = tonesAcross(pixels, &camera);
    }
    std.debug.print("\n[toon] tones across the ball: one band {d}, three bands {d}, PBR {d}\n", .{ counts[0], counts[1], counts[2] });
    try std.testing.expect(counts[0] >= 2 and counts[0] <= 4);
    try std.testing.expect(counts[1] >= 4 and counts[1] <= 7);
    try std.testing.expect(counts[2] > counts[1] + 2);
}

test "a shadow feeds the bands: the shadowed patch of a toon floor is the shadow tone, not a gradient" {
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 4, 4), math.vec3(0, 0, 0));
    var readings: [2]f32 = undefined;
    for ([_]bool{ true, false }, 0..) |casting, index| {
        var world = World.init(allocator);
        defer world.deinit();
        // Straight down and a little toward -X.
        try addSunAlong(&world, math.vec3(0.4, -1, 0.1), true);
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, Transform.ident);
        var floor_renderer = components.MeshRenderer{ .cast_shadows = false };
        floor_renderer.setMesh("plane");
        floor_renderer.setMaterial("white");
        try world.setComponent(floor, components.MeshRenderer, floor_renderer);
        try world.setComponent(floor, Material, .{ .model = .toon, .toon_bands = 1, .shadow_tint = .{ 0.4, 0.4, 0.4, 1 } });
        const crate = try world.createNamedEntity("Crate");
        try world.setComponent(crate, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
        var crate_renderer = components.MeshRenderer{ .cast_shadows = casting };
        crate_renderer.setMesh("cube");
        crate_renderer.setMaterial("blue");
        try world.setComponent(crate, components.MeshRenderer, crate_renderer);
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(pixels);
        // Where the crate's shadow falls: beside it, toward +X. The sun's
        // 0.4 of lean throws the crate's top edge (y = 1) 0.4 m out, so
        // x = 0.75 lies well inside the patch (0.9 was its soft edge: 7 luma).
        readings[index] = lumaAt(pixels, &camera, math.vec3(0.75, 0, 0.05));
    }
    std.debug.print("\n[toon] floor under the crate's shadow: casting {d:.1}, not casting {d:.1}\n", .{ readings[0], readings[1] });
    try std.testing.expect(readings[0] < readings[1] - 40);
}

/// The light from over the camera's shoulder: the highlight faces us.
const shoulder_light_direction = math.vec3(-0.3, -0.5, -1);

test "the rim light brightens the silhouette and the specular dot the highlight" {
    const device = try headless.sharedDevice();
    const camera = ballCamera();
    const light_direction = shoulder_light_direction;
    const Probe = struct {
        fn render(dev: *headless.HeadlessDevice, material: Material) ![]u8 {
            var world = World.init(allocator);
            defer world.deinit();
            try addSunAlong(&world, shoulder_light_direction, false);
            _ = try addBall(&world, material);
            return renderWorld(dev, &world, null);
        }
    };
    // A grey base: a white ball under a 2.5 sun saturates at 248 and no
    // rim or dot could add to it.
    const grey: math.Vec = .{ 0.25, 0.25, 0.25, 1 };
    const plain = try Probe.render(device, .{ .model = .toon, .toon_bands = 1, .base_color = grey });
    defer allocator.free(plain);
    const rimmed = try Probe.render(device, .{ .model = .toon, .toon_bands = 1, .base_color = grey, .rim_width = 0.35, .rim_color = .{ 1, 0, 0, 1 } });
    defer allocator.free(rimmed);
    // A glossy surface: the dot follows roughness (the next test).
    const dotted = try Probe.render(device, .{ .model = .toon, .toon_bands = 1, .base_color = grey, .roughness = 0.2, .specular_size = 0.3, .specular_sharpness = 1 });
    defer allocator.free(dotted);
    // The silhouette: a point near the ball's edge on the lit side. From 4 m
    // the tangent is at 75.5 degrees, so 62 is the last band inside it where
    // 1 - N.V passes the rim's 0.65.
    const edge = onBall(62);
    const rim_plain = rgbAt(plain, &camera, edge);
    const rim_lit = rgbAt(rimmed, &camera, edge);
    // The highlight: where the half vector meets the normal.
    const to_light = math.normalize3(-light_direction);
    const to_eye = math.normalize3(camera.pos - math.vec3(0, 1, 0));
    const half = math.normalize3(to_light + to_eye);
    const highlight = math.vec3(0, 1, 0) + half;
    const dot_plain = lumaAt(plain, &camera, highlight);
    const dot_lit = lumaAt(dotted, &camera, highlight);
    std.debug.print("\n[toon] rim {d:.0},{d:.0},{d:.0} -> {d:.0},{d:.0},{d:.0}; specular {d:.1} -> {d:.1}\n", .{ rim_plain[0], rim_plain[1], rim_plain[2], rim_lit[0], rim_lit[1], rim_lit[2], dot_plain, dot_lit });
    try std.testing.expect(rim_lit[0] > rim_plain[0] + 20);
    try std.testing.expect(rim_lit[0] - rim_lit[2] > rim_plain[0] - rim_plain[2] + 15);
    try std.testing.expect(dot_lit > dot_plain + 15);
}

/// Pixels where `dotted` is 10+ luma brighter than `plain`: the highlight.
fn highlightPixels(dotted: []const u8, plain: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index + 3 < dotted.len) : (index += 4) {
        const bright = luma(.{ @floatFromInt(dotted[index]), @floatFromInt(dotted[index + 1]), @floatFromInt(dotted[index + 2]) });
        const base = luma(.{ @floatFromInt(plain[index]), @floatFromInt(plain[index + 1]), @floatFromInt(plain[index + 2]) });
        if (bright - base >= 10) count += 1;
    }
    return count;
}

test "the specular dot follows roughness: a matte toon ball shows no highlight, a glossy one its dot" {
    const device = try headless.sharedDevice();
    const Probe = struct {
        fn render(dev: *headless.HeadlessDevice, roughness: f32, specular_size: f32) ![]u8 {
            var world = World.init(allocator);
            defer world.deinit();
            try addSunAlong(&world, shoulder_light_direction, false);
            _ = try addBall(&world, .{ .model = .toon, .toon_bands = 1, .base_color = .{ 0.25, 0.25, 0.25, 1 }, .roughness = roughness, .specular_size = specular_size, .specular_sharpness = 0.9 });
            return renderWorld(dev, &world, null);
        }
    };
    // Grass, rock, fur (the art pipeline's 0.85), a surface left at the
    // engine's default 0.5, an eye or a gem (0.15).
    var counts: [3]usize = undefined;
    for ([_]f32{ 0.85, 0.5, 0.15 }, 0..) |roughness, index| {
        const plain = try Probe.render(device, roughness, 0);
        defer allocator.free(plain);
        const dotted = try Probe.render(device, roughness, 0.3);
        defer allocator.free(dotted);
        counts[index] = highlightPixels(dotted, plain);
    }
    std.debug.print("\n[toon] highlight pixels: roughness 0.85 {d}, roughness 0.5 {d}, roughness 0.15 {d}\n", .{ counts[0], counts[1], counts[2] });
    try std.testing.expectEqual(@as(usize, 0), counts[0]);
    try std.testing.expectEqual(@as(usize, 0), counts[1]);
    try std.testing.expect(counts[2] > 200);
}

/// The shadow-edge picture: square and big, so one shadow-map texel spans
/// several pixels of a raked floor, as it does on a cliff under a low sun.
const edge_size: u32 = 640;

/// Where `point` lands in the `edge_size` square picture through `camera`,
/// in fractional pixels.
fn edgePixel(camera: *const world_renderer.EntityCamera, point: Vec) [2]f32 {
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(1.0));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const size: f32 = @floatFromInt(edge_size);
    return .{ (clip[0] / clip[3] * 0.5 + 0.5) * size, (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * size };
}

/// Luma at a fractional column of row `row`, linear between its two pixels.
fn lumaInRow(pixels: []const u8, column: f32, row: usize) f32 {
    const last: f32 = @floatFromInt(edge_size - 2);
    const clamped = std.math.clamp(column, 0, last);
    const left: usize = @intFromFloat(@floor(clamped));
    const fraction = clamped - @floor(clamped);
    var values: [2]f32 = undefined;
    for (0..2) |step| {
        const index = (row * edge_size + left + step) * 4;
        values[step] = luma(.{ @floatFromInt(pixels[index]), @floatFromInt(pixels[index + 1]), @floatFromInt(pixels[index + 2]) });
    }
    return values[0] * (1 - fraction) + values[1] * fraction;
}

/// A shadow edge read off the picture, row by row.
const EdgeReading = struct {
    /// Rows the edge was found in.
    rows: usize,
    /// The lit floor's luma less the shadowed floor's.
    contrast: f32,
    /// The sharpest turn the edge takes between neighbouring rows: the most
    /// its crossing's step from one row to the next changes, in pixels per
    /// row. A straight or gently waving line turns by a few tenths; the
    /// corner of a stair-step (a riser meeting its tread) by most of two.
    turn: f32,
    /// The median distance across the edge from 10 % to 90 % of the way
    /// from shadow to light, in pixels.
    width: f32,
};

/// Reads the shadow edge that runs from `from` to `to` (pixels; shadow on
/// the left, light on the right): each row's mid-tone crossing, then how
/// sharply that line of crossings turns and how wide the edge is across it.
fn readEdge(pixels: []const u8, from: [2]f32, to: [2]f32) EdgeReading {
    // The rows the line crosses with 50 px of picture either side of it.
    const size: f32 = @floatFromInt(edge_size);
    const slope = (to[0] - from[0]) / (to[1] - from[1]);
    var first = @max(@min(from[1], to[1]) + 8, 2);
    var last = @min(@max(from[1], to[1]) - 8, size - 3);
    for ([2]f32{ 50, size - 50 }) |column| {
        const row = from[1] + (column - from[0]) / slope;
        if (slope > 0) {
            if (column < size / 2) first = @max(first, row) else last = @min(last, row);
        } else {
            if (column < size / 2) last = @min(last, row) else first = @max(first, row);
        }
    }
    if (last <= first + 2) return .{ .rows = 0, .contrast = 0, .turn = 99, .width = 0 };
    const top: usize = @intFromFloat(first);
    const bottom: usize = @intFromFloat(last);
    var lit_total: f32 = 0;
    var shadow_total: f32 = 0;
    for (top..bottom) |row| {
        const expected = from[0] + slope * (@as(f32, @floatFromInt(row)) - from[1]);
        lit_total += lumaInRow(pixels, expected + 30, row);
        shadow_total += lumaInRow(pixels, expected - 30, row);
    }
    const row_count: f32 = @floatFromInt(bottom - top);
    const lit = lit_total / row_count;
    const shadow = shadow_total / row_count;
    const contrast = lit - shadow;
    const mid = (lit + shadow) / 2;
    // Each row's last shadow-to-light crossing of the mid tone near the line.
    var crossings: [edge_size]f32 = undefined;
    var crossing_rows: [edge_size]f32 = undefined;
    var widths: [edge_size]f32 = undefined;
    var found: usize = 0;
    for (top..bottom) |row| {
        const expected = from[0] + slope * (@as(f32, @floatFromInt(row)) - from[1]);
        var column = expected - 40;
        var crossing: ?f32 = null;
        while (column < expected + 40) : (column += 1) {
            const here = lumaInRow(pixels, column, row);
            const next = lumaInRow(pixels, column + 1, row);
            if (here < mid and next >= mid) crossing = column + (mid - here) / (next - here);
        }
        const at = crossing orelse continue;
        var left = at;
        while (left > at - 40 and lumaInRow(pixels, left, row) > shadow + 0.1 * contrast) left -= 0.5;
        var right = at;
        while (right < at + 40 and lumaInRow(pixels, right, row) < shadow + 0.9 * contrast) right += 0.5;
        crossings[found] = at;
        crossing_rows[found] = @floatFromInt(row);
        widths[found] = right - left;
        found += 1;
    }
    if (found < 3) return .{ .rows = found, .contrast = contrast, .turn = 99, .width = 0 };
    // The second difference of the crossings over three neighbouring rows.
    var turn: f32 = 0;
    for (1..found - 1) |index| {
        if (crossing_rows[index + 1] - crossing_rows[index - 1] != 2) continue;
        turn = @max(turn, @abs(crossings[index + 1] - 2 * crossings[index] + crossings[index - 1]));
    }
    std.mem.sort(f32, widths[0..found], {}, std.sort.asc(f32));
    return .{ .rows = found, .contrast = contrast, .turn = turn, .width = widths[found / 2] };
}

test "a toon shadow's edge under a low sun is smooth, not stair-steps along the shadow map's texels" {
    const device = try headless.sharedDevice();
    // A crisp one-band floor (the anime preset's threshold and softness) and
    // a thin slab yawed 20 degrees off the shadow map's axes, lit 15 degrees
    // above the horizon: each shadow texel lies across the floor several
    // pixels long, the way a cliff under a low sun shows them.
    var world = World.init(allocator);
    defer world.deinit();
    const elevation = math.toRadians(15.0);
    const azimuth = math.toRadians(10.0);
    const travel = math.vec3(@cos(elevation) * @cos(azimuth), -@sin(elevation), @cos(elevation) * @sin(azimuth));
    try addSunAlong(&world, travel, true);
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident.withScaleVec(math.vec3(30, 0.2, 30)).translate(math.vec3(0, -0.1, 0)));
    var floor_renderer = components.MeshRenderer{ .cast_shadows = false };
    floor_renderer.setMesh("cube");
    floor_renderer.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, floor_renderer);
    try world.setComponent(floor, Material, .{
        .model = .toon,
        .toon_bands = 1,
        .toon_thresholds = .{ 0.52, 0.72, 0.88, 0.96 },
        .toon_softness = .{ 0.008, 0.008, 0.008, 0.008 },
        .shadow_tint = .{ 0.4, 0.4, 0.4, 1 },
        .base_color = .{ 0.8, 0.8, 0.8, 1 },
        .roughness = 0.9,
    });
    const yaw = math.toRadians(20.0);
    const slab = try world.createNamedEntity("Slab");
    try world.setComponent(slab, Transform, Transform.ident.withRotation(math.vec3(0, 1, 0), yaw).withScaleVec(math.vec3(3, 0.1, 3)).translate(math.vec3(0, 0.5, 0)));
    var slab_renderer = components.MeshRenderer{ .receive_shadows = false };
    slab_renderer.setMesh("cube");
    slab_renderer.setMaterial("blue");
    try world.setComponent(slab, components.MeshRenderer, slab_renderer);

    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(2.6, 2.2, 1.8), math.vec3(2.6, 0, 0));
    camera.fov_y = math.toRadians(40.0);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), edge_size, edge_size, 0, null);
    defer allocator.free(pixels);
    // `ZIGAME_TOON_EDGE_DUMP=<file.png>` writes the picture, to look at.
    if (std.c.getenv("ZIGAME_TOON_EDGE_DUMP")) |path| {
        const encoded = try @import("../image/png.zig").encodeRgba(allocator, edge_size, edge_size, pixels);
        defer allocator.free(encoded);
        std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = std.mem.span(path), .data = encoded }) catch {};
    }

    // The far edge of the shadow: the slab's top edge on its +X side (y =
    // 0.55), thrown along the light onto the floor (y = 0).
    const reach = 0.55 / @tan(elevation);
    const thrown = math.vec3(reach * @cos(azimuth), -0.55, reach * @sin(azimuth));
    const corners = [2]Vec{
        math.vec3(1.5 * @cos(yaw) - 1.5 * @sin(yaw), 0.55, -1.5 * @sin(yaw) - 1.5 * @cos(yaw)),
        math.vec3(1.5 * @cos(yaw) + 1.5 * @sin(yaw), 0.55, -1.5 * @sin(yaw) + 1.5 * @cos(yaw)),
    };
    const reading = readEdge(pixels, edgePixel(&camera, corners[0] + thrown), edgePixel(&camera, corners[1] + thrown));
    std.debug.print("\n[toon] shadow edge: {d} rows, contrast {d:.1}, turn {d:.2} px/row, width {d:.1} px\n", .{ reading.rows, reading.contrast, reading.turn, reading.width });
    try std.testing.expect(reading.rows > 100);
    try std.testing.expect(reading.contrast > 40);
    // No stair-step corners: the hard band cutting the filtered shadow near
    // its tail turned the edge 1.9 px/row at each riser. The map's texels
    // still show at 15 px each, as a wave the edge follows without corners.
    try std.testing.expect(reading.turn < 1.2);
    // Still a toon edge, not a blur: well under the plain filtered shadow's
    // 21 px.
    try std.testing.expect(reading.width < 12);
}

test "a ramp texture replaces the bands: the lit tone is the ramp's warm end, the shadow its cool end" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const ramp = try toon_fixtures.rampPng(allocator, 64);
    defer allocator.free(ramp);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/ramp.png", .data = ramp });

    const camera = ballCamera();
    var world = World.init(allocator);
    defer world.deinit();
    try addSunAlong(&world, math.vec3(-1, -0.2, -0.4), false);
    // A mid grey, so the ramp's warm end is neither lost to saturation nor
    // flattened at the dark end of the tone curve.
    var material = Material{ .model = .toon, .base_color = .{ 0.5, 0.5, 0.5, 1 } };
    material.setRampTexture("assets/ramp.png");
    _ = try addBall(&world, material);
    const pixels = try renderWorld(device, &world, buffer[0..len]);
    defer allocator.free(pixels);
    const lit = rgbAt(pixels, &camera, onBall(60));
    const shadow = rgbAt(pixels, &camera, onBall(-60));
    std.debug.print("\n[toon] ramp lit {d:.0},{d:.0},{d:.0}; shadow {d:.0},{d:.0},{d:.0}\n", .{ lit[0], lit[1], lit[2], shadow[0], shadow[1], shadow[2] });
    try std.testing.expect(lit[0] > lit[2] + 15);
    try std.testing.expect(shadow[2] > shadow[0] + 20);
}

test "a PBR material renders the same whatever toon fields it carries" {
    const device = try headless.sharedDevice();
    var plain_world = World.init(allocator);
    defer plain_world.deinit();
    try addSunAlong(&plain_world, math.vec3(-1, -0.5, -0.5), false);
    _ = try addBall(&plain_world, .{ .roughness = 0.3 });
    const plain = try renderWorld(device, &plain_world, null);
    defer allocator.free(plain);
    var loaded_world = World.init(allocator);
    defer loaded_world.deinit();
    try addSunAlong(&loaded_world, math.vec3(-1, -0.5, -0.5), false);
    _ = try addBall(&loaded_world, .{ .roughness = 0.3, .toon_bands = 4, .rim_width = 1, .specular_size = 1, .shadow_tint = .{ 1, 0, 0, 1 } });
    const loaded = try renderWorld(device, &loaded_world, null);
    defer allocator.free(loaded);
    try reference_picture.expectSame(plain, loaded);
}

test "a warmed-up renderer draws PBR without the toon code, toon with it, and the picture is the same" {
    // A GPU gives every pixel the registers of its shader's worst path, so
    // the toon code cost a PBR pixel a third of its time (docs/RENDERING.md ->
    // "What a lit pixel costs"). Two balls that batch into one draw, one of
    // them toon; a ground that is PBR alone; a pane of glass over them.
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try addSunAlong(&world, math.vec3(-1, -1, -0.5), true);
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0.5, 2.5, 2)));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 6, .range = 8, .cast_shadows = true });
    const pbr = try addBall(&world, .{ .roughness = 0.3 });
    try world.setComponent(pbr, Transform, Transform.ident.translate(math.vec3(-0.7, 1, 0)));
    const toon = try addBall(&world, .{ .model = .toon, .toon_bands = 2, .shadow_tint = .{ 0.3, 0.3, 0.9, 1 } });
    try world.setComponent(toon, Transform, Transform.ident.translate(math.vec3(0.7, 1, 0)));
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, Transform.ident.withScale(8));
    var plane = components.MeshRenderer{};
    plane.setMesh("plane");
    plane.setMaterial("white");
    try world.setComponent(ground, components.MeshRenderer, plane);
    const glass = try world.createNamedEntity("Glass");
    try world.setComponent(glass, Transform, Transform.ident.translate(math.vec3(0, 1.2, 1)));
    var cube = components.MeshRenderer{ .cast_shadows = false };
    cube.setMesh("cube");
    cube.setMaterial("white");
    try world.setComponent(glass, components.MeshRenderer, cube);
    try world.setComponent(glass, Material, .{ .alpha_mode = .blend, .base_color = .{ 0.6, 0.8, 1, 1 }, .alpha = 0.3 });

    const camera = ballCamera();
    var bare = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer bare.deinit();
    const expected = try headless.renderToPixels(allocator, &bare, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(expected);
    var warmed = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer warmed.deinit();
    // With all of them made at the start, whatever card this is.
    warmed.pipeline.sparing = false;
    warmed.warmUp();
    const built = warmed.pipeline.lit.built;
    const pixels = try headless.renderToPixels(allocator, &warmed, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    // Nothing is left to compile on a frame.
    try std.testing.expectEqual(built, warmed.pipeline.lit.built);

    var with_toon: usize = 0;
    var without: usize = 0;
    for (warmed.draws.items) |draw| {
        const variant = warmed.pipeline.litVariant(draw, false);
        if (variant.toon) with_toon += 1 else without += 1;
        // The pair of balls is one draw, and its toon member decides.
        if (draw.instance_count == 2) try std.testing.expect(variant.toon);
        // A renderer that was not warmed up has only the one kind.
        try std.testing.expect(bare.pipeline.litVariant(draw, false).toon);
    }
    try std.testing.expectEqual(@as(usize, 1), with_toon);
    try std.testing.expectEqual(@as(usize, 2), without);

    // Two compiles of the same arithmetic may round differently: a step of
    // one in 255, never more.
    var moved: usize = 0;
    var worst: u8 = 0;
    for (expected, pixels) |left, right| {
        const apart = @max(left, right) - @min(left, right);
        if (apart > 0) moved += 1;
        worst = @max(worst, apart);
    }
    std.debug.print("\n[toon] plain against full pipelines: {d} of {d} bytes moved, worst {d}\n", .{ moved, pixels.len, worst });
    try std.testing.expect(worst <= 1);
}
