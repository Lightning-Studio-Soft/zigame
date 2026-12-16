//! What the sun's shadow map actually does to the picture, measured on a real
//! device: render the sandbox, then compare the ground where the cube's shadow
//! falls with open ground the same distance away.
//!
//! Pixel positions are not guessed — every probe projects a world point through the
//! same view-projection the renderer uses, so the assertions survive a camera tweak.
//! These need a GPU; without an adapter they skip. The numbers this pins down:
//! before the cascade fit was corrected both probes read the same luma (168.0 in the
//! sandbox capture); afterwards the shadowed one reads 84.9 and the open one is
//! unchanged, which is what "the shadow is real and there is no acne" looks like.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const Vec = math.Vec;

const width: u32 = 320;
const height: u32 = 200;

test "visual quality: close shadows keep contact and a narrow filtered edge" {
    const allocator = std.testing.allocator;
    const device = try headless.sharedDevice();
    const size: u32 = 640;
    var world = try shadowWorld(allocator, .{});
    defer world.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 10, 0), math.vec3(0, 0, 0));
    camera.up = math.vec3(0, 0, -1);
    camera.mode = .orthographic;
    camera.ortho_size = 2;
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(pixels);
    const png = try @import("../image/png.zig").encodeRgba(allocator, size, size, pixels);
    defer allocator.free(png);
    try std.Io.Dir.cwd().createDirPath(@import("../util/blocking_io.zig").io(), ".zig-cache/ui-review");
    try std.Io.Dir.cwd().writeFile(@import("../util/blocking_io.zig").io(), .{ .sub_path = ".zig-cache/ui-review/shadow-quality.png", .data = png });

    // The top-down view maps one metre to 160 pixels. Below the cube's
    // silhouette (z = -0.5), its shadow must reach the ground immediately.
    const contact = qualityLuma(pixels, size, 320, 320 - 93);
    const shadowed = qualityLuma(pixels, size, 320, 160);
    const lit = qualityLuma(pixels, size, 500, 160);
    var transition: usize = 0;
    for (380..421) |column| {
        const sample = qualityLuma(pixels, size, column, 160);
        const fraction = (sample - shadowed) / @max(1, lit - shadowed);
        if (fraction > 0.1 and fraction < 0.9) transition += 1;
    }
    std.debug.print("shadow quality: contact={d:.1}, interior={d:.1}, lit={d:.1}, 10-90% edge={d}px\n", .{ contact, shadowed, lit, transition });
    try std.testing.expect(shadowed < lit - 40);
    try std.testing.expect(contact < lit - 30);
    try std.testing.expect(transition > 0 and transition <= 6);
}

fn qualityLuma(pixels: []const u8, size: usize, column: usize, row: usize) f32 {
    const offset = (row * size + column) * 4;
    return 0.2126 * @as(f32, @floatFromInt(pixels[offset])) + 0.7152 * @as(f32, @floatFromInt(pixels[offset + 1])) + 0.0722 * @as(f32, @floatFromInt(pixels[offset + 2]));
}

/// Ground where the cube's shadow lands: the cube spans x,z in [-0.5, 0.5] and y in
/// [0, 1], and a 45° sun towards -Z maps (x, y, z) to (x, 0, z - y), so the shadow
/// covers z in [-1.5, -0.5].
const shadow_probe = math.vec3(0, 0, -1.0);
/// Open ground, level with it and well clear of the cube.
const lit_probe = math.vec3(2.5, 0, -1.0);

/// Ground + a 1 m cube + a sun rotated 45° down towards -Z.
fn shadowWorld(allocator: std.mem.Allocator, options: struct {
    ground_receives: bool = true,
    cube_casts: bool = true,
    sun_casts: bool = true,
    /// An optional `Material` on the cube (the alpha-mode tests).
    cube_material: ?components.MaterialComponent = null,
}) !World {
    var world = World.init(allocator);
    errdefer world.deinit();

    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, Transform.ident.withScaleVec(math.vec3(3, 1, 3)));
    var ground_mesh = components.MeshRenderer{ .receive_shadows = options.ground_receives, .cast_shadows = false };
    ground_mesh.setMesh("plane");
    ground_mesh.setMaterial("ground");
    try world.setComponent(ground, components.MeshRenderer, ground_mesh);

    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    var cube_mesh = components.MeshRenderer{ .cast_shadows = options.cube_casts };
    cube_mesh.setMesh("cube");
    cube_mesh.setMaterial("white");
    try world.setComponent(cube, components.MeshRenderer, cube_mesh);
    if (options.cube_material) |material| try world.setComponent(cube, components.MaterialComponent, material);

    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-45)));
    try world.setComponent(sun, components.LightComponent, .{
        .kind = .directional,
        .intensity = 3.0,
        .cast_shadows = options.sun_casts,
    });
    return world;
}

/// Off to the +X side, so neither probe is hidden behind the cube (a camera on
/// the shadow's own axis looks straight down the cube at the dark patch).
fn probeCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(7, 5, 4), math.vec3(0, 0, -1));
}

/// Where `point` lands in the readback image (rows top to bottom).
fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec) struct { x: usize, y: usize } {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    const px = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    const py = (1.0 - (ndc_y * 0.5 + 0.5)) * @as(f32, @floatFromInt(height));
    return .{
        .x = @intFromFloat(std.math.clamp(px, 1.0, @as(f32, @floatFromInt(width - 2)))),
        .y = @intFromFloat(std.math.clamp(py, 1.0, @as(f32, @floatFromInt(height - 2)))),
    };
}

/// Mean Rec.709 luma (0..255) of the 3x3 patch centred on `point`.
fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    const center = pixelOf(camera, point);
    var total: f32 = 0;
    var samples: f32 = 0;
    var row = center.y - 1;
    while (row <= center.y + 1) : (row += 1) {
        var column = center.x - 1;
        while (column <= center.x + 1) : (column += 1) {
            const index = (row * width + column) * 4;
            total += 0.2126 * @as(f32, @floatFromInt(pixels[index])) +
                0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) +
                0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
            samples += 1;
        }
    }
    return total / samples;
}

const Reading = struct { shadowed: f32, lit: f32 };

/// Render `world` and read the two ground probes.
fn readProbes(allocator: std.mem.Allocator, device: *headless.HeadlessDevice, world: *const World) !Reading {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = probeCamera();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    return .{
        .shadowed = lumaAt(pixels, &camera, shadow_probe),
        .lit = lumaAt(pixels, &camera, lit_probe),
    };
}

test "the sun darkens the ground behind a cube and leaves open ground alone" {
    // One device for the whole file (see `headless.sharedDevice`).
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;

    var lit_world = try shadowWorld(allocator, .{ .cube_casts = false });
    defer lit_world.deinit();
    const baseline = try readProbes(allocator, device, &lit_world);
    // Without a caster the two patches see the same sun, so they read the same.
    try std.testing.expectApproxEqAbs(baseline.shadowed, baseline.lit, 2.0);

    var world = try shadowWorld(allocator, .{});
    defer world.deinit();
    const shadowed = try readProbes(allocator, device, &world);

    // The shadowed patch drops to ambient; the margin is deliberately far wider
    // than any dithering or PCF softness at the edge.
    try std.testing.expect(shadowed.shadowed < shadowed.lit - 40.0);
    // Open ground is untouched: a shadow map that self-shadows everything (acne)
    // would darken this one too.
    try std.testing.expectApproxEqAbs(baseline.lit, shadowed.lit, 2.0);
}

test "receive_shadows = false on the ground removes the difference" {
    // One device for the whole file (see `headless.sharedDevice`).
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;

    var world = try shadowWorld(allocator, .{ .ground_receives = false });
    defer world.deinit();
    const reading = try readProbes(allocator, device, &world);
    try std.testing.expectApproxEqAbs(reading.shadowed, reading.lit, 2.0);
}

test "cast_shadows = false on the cube, and on the sun, both remove the shadow" {
    // One device for the whole file (see `headless.sharedDevice`).
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;

    var no_caster = try shadowWorld(allocator, .{ .cube_casts = false });
    defer no_caster.deinit();
    const without_caster = try readProbes(allocator, device, &no_caster);
    try std.testing.expectApproxEqAbs(without_caster.shadowed, without_caster.lit, 2.0);

    var no_sun_shadow = try shadowWorld(allocator, .{ .sun_casts = false });
    defer no_sun_shadow.deinit();
    const without_sun = try readProbes(allocator, device, &no_sun_shadow);
    try std.testing.expectApproxEqAbs(without_sun.shadowed, without_sun.lit, 2.0);
}

test "an alpha-tested caster keeps its shadow where a blended one loses it" {
    // One device for the whole file (see `headless.sharedDevice`).
    const device = try headless.sharedDevice();
    const allocator = std.testing.allocator;

    // The baseline: an ordinary opaque cube, casting.
    var solid = try shadowWorld(allocator, .{});
    defer solid.deinit();
    const solid_reading = try readProbes(allocator, device, &solid);
    try std.testing.expect(solid_reading.shadowed < solid_reading.lit - 40.0);

    // Blended: a half-transparent surface has no single depth to write into a
    // shadow map, so it is kept out of the pass entirely and the ground is lit.
    var blended = try shadowWorld(allocator, .{ .cube_material = .{ .alpha = 0.5 } });
    defer blended.deinit();
    const blended_reading = try readProbes(allocator, device, &blended);
    try std.testing.expectApproxEqAbs(blended_reading.lit, blended_reading.shadowed, 3.0);

    // Alpha-tested: binary coverage, so it goes back into the shadow pass and
    // darkens the ground exactly like the opaque cube (this is the whole point
    // of `alpha_mode = cutout` — docs/RENDERING.md -> "Materials").
    var cut = try shadowWorld(allocator, .{ .cube_material = .{ .alpha = 0.5, .alpha_mode = .cutout, .alpha_cutoff = 0.25 } });
    defer cut.deinit();
    const cut_reading = try readProbes(allocator, device, &cut);
    std.debug.print("shadow: opaque {d}, blended {d}, cutout {d} (lit {d})\n", .{
        solid_reading.shadowed,
        blended_reading.shadowed,
        cut_reading.shadowed,
        cut_reading.lit,
    });
    try std.testing.expect(cut_reading.shadowed < cut_reading.lit - 40.0);
    try std.testing.expectApproxEqAbs(solid_reading.shadowed, cut_reading.shadowed, 6.0);
}
