//! What an `Environment` does to the picture, measured on a real device
//! (docs/RENDERING.md → "Environment"): every assertion probes pixels at points
//! projected through the renderer's own view-projection, never "looks right".
//!
//! The first two tests are the promise every older project leans on: **a scene
//! with no `Environment` looks as it did before the component existed.** Five
//! such scenes are compared with their recorded pictures, on every GPU, and an
//! `Environment` taken away again leaves nothing behind: the frame is byte for
//! byte the one before it was added.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const compare = @import("../image/compare.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const templates = @import("../project/templates.zig");
const template_test_support = @import("../project/template_test_support.zig");
const particles = @import("../particles/particles.zig");
const environment = @import("../environment/environment.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const bench = @import("../harness/bench.zig");

const allocator = std.testing.allocator;

/// The size of the recorded pictures.
const identity_width: u32 = 192;
const identity_height: u32 = 108;

// ─── The identity scenes ────────────────────────────────────────────────────

fn addMesh(world: *World, name: []const u8, mesh: []const u8, material: []const u8, position: math.Vec) !@import("../ecs/world.zig").Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident.translate(position));
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

fn addCamera(world: *World, position: math.Vec, pitch_degrees: f32) !@import("../ecs/world.zig").Entity {
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(pitch_degrees)).translate(position));
    try world.setComponent(camera, components.CameraComponent, .{ .fov = 55, .near = 0.1, .far = 200 });
    return camera;
}

/// A lit, shadowed scene covering every material path: rough and metal,
/// translucent, unlit, emissive, a point light with a cube shadow, and a
/// sprite.
fn materialScene(world: *World) !void {
    _ = try addCamera(world, math.vec3(0, 3, 7), -18);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(-2, 1.5, 1)));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.6, 0.3, 1 }, .intensity = 6, .range = 8 });
    _ = try addMesh(world, "Ground", "plane", "ground", math.vec3(0, 0, 0));
    _ = try addMesh(world, "Metal", "sphere", "metal", math.vec3(-1.5, 0.5, 0));
    _ = try addMesh(world, "Gold", "torus", "gold", math.vec3(0, 0.5, 0));
    _ = try addMesh(world, "Blue", "cube", "blue", math.vec3(1.5, 0.5, 0));
    const glass = try addMesh(world, "Glass", "cube", "#88ccff", math.vec3(0.4, 0.5, 1.6));
    try world.setComponent(glass, components.MaterialComponent, .{ .alpha = 0.4, .roughness = 0.1 });
    const neon = try addMesh(world, "Neon", "cylinder", "", math.vec3(-0.8, 0.5, 1.8));
    try world.setComponent(neon, components.MaterialComponent, .{ .emissive = .{ 0.2, 1, 0.4, 1 }, .emissive_strength = 3 });
    const flat = try addMesh(world, "Flat", "cone", "#ff3366", math.vec3(2.4, 0.5, 1.4));
    try world.setComponent(flat, components.MaterialComponent, .{ .unlit = true });
    const card = try world.createNamedEntity("Card");
    try world.setComponent(card, Transform, Transform.ident.translate(math.vec3(0, 2.2, -1)));
    try world.setComponent(card, components.Sprite, .{ .size = .{ 1.2, 0.6, 0, 0 }, .color = .{ 1, 0.8, 0.2, 0.9 } });
}

/// `materialScene` through the post-processing path (HDR intermediate,
/// bloom and the composite pass).
fn postScene(world: *World) !void {
    try materialScene(world);
    const camera = cameraOf(world);
    try world.setComponent(camera, components.PostProcess, .{ .bloom = 0.4, .exposure = 0.5, .vignette = 0.3 });
}

fn cameraOf(world: *const World) @import("../ecs/world.zig").Entity {
    return world.entitiesWith(components.CameraComponent)[0];
}

/// A particle burst over a plane: the billboard pass.
fn particleScene(world: *World) !void {
    _ = try addCamera(world, math.vec3(0, 2, 5), -10);
    _ = try addMesh(world, "Ground", "plane", "ground", math.vec3(0, 0, 0));
    const fountain = try world.createNamedEntity("Fountain");
    try world.setComponent(fountain, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    try world.setComponent(fountain, components.ParticleEmitter, .{ .burst = 64, .rate = 0, .seed = 7 });
    for (0..10) |_| particles.tick(world, 1.0 / 60.0);
}

/// A template's own scene, as embedded in the binary — loaded with a registry
/// that knows the Script fields its packages declare, as `check` does.
fn templateScene(world: *World, name: []const u8) !void {
    const template = templates.find(name) orelse return error.NoSuchTemplate;
    var loaded = try template_test_support.TemplateRegistry.init(allocator, template.name);
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, world, loaded.registry(), templates.sceneOf(template).?);
}

fn renderScene(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.gameCamera(world);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), identity_width, identity_height, 0, null);
}

/// Build the recorded scene `name`.
fn identityScene(world: *World, name: []const u8) !void {
    if (std.mem.eql(u8, name, "materials")) return materialScene(world);
    if (std.mem.eql(u8, name, "post")) return postScene(world);
    if (std.mem.eql(u8, name, "particles")) return particleScene(world);
    if (std.mem.eql(u8, name, "template_empty")) return templateScene(world, "empty");
    return templateScene(world, "top_down_2d");
}

const identity_scenes = [_][]const u8{ "materials", "post", "particles", "template_empty", "template_top_down_2d" };

test "a scene with no Environment looks as it did before Environment existed" {
    const device = try headless.sharedDevice();
    var wrong: usize = 0;
    for (identity_scenes) |name| {
        var world = World.init(allocator);
        defer world.deinit();
        try identityScene(&world, name);
        // The pictures are of scenes WITHOUT the component.
        try std.testing.expectEqual(@as(usize, 0), components.environment_mod.count(&world));
        const pixels = try renderScene(device, &world);
        defer allocator.free(pixels);
        var buffer: [64]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "no_environment_{s}", .{name});
        if (!(try reference_picture.check(.render, key, identityPicture(pixels))).ok()) wrong += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "the tolerance sees a shadow that is gone and a material a little off" {
    const device = try headless.sharedDevice();
    const standard = compare.standard;
    var world = World.init(allocator);
    defer world.deinit();
    try materialScene(&world);
    const as_is = try renderScene(device, &world);
    defer allocator.free(as_is);

    const blue = entityNamed(&world, "Blue");
    const repainted = world.getComponentMut(blue, components.MeshRenderer).?;
    const colour = repainted.*;
    repainted.setMaterial("#2f5fb0");
    const other_blue = try renderScene(device, &world);
    defer allocator.free(other_blue);
    world.getComponentMut(blue, components.MeshRenderer).?.* = colour;

    world.getComponentMut(entityNamed(&world, "Sun"), components.LightComponent).?.cast_shadows = false;
    const no_shadow = try renderScene(device, &world);
    defer allocator.free(no_shadow);

    const recorded = identityPicture(as_is);
    const recoloured = compare.compare(recorded, identityPicture(other_blue), standard);
    const unshaded = compare.compare(recorded, identityPicture(no_shadow), standard);
    std.debug.print("[pictures] a darker blue: {f}\n[pictures] no shadow: {f}\n", .{ recoloured, unshaded });
    try std.testing.expect(!recoloured.ok);
    try std.testing.expect(!unshaded.ok);
}

fn identityPicture(pixels: []const u8) compare.Picture {
    return .{ .pixels = pixels, .width = identity_width, .height = identity_height };
}

fn entityNamed(world: *const World, name: []const u8) @import("../ecs/world.zig").Entity {
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (std.mem.eql(u8, world.getName(entity) orelse continue, name)) return entity;
    }
    unreachable;
}

test "an Environment taken away again leaves nothing behind: the frame is the one before it" {
    const device = try headless.sharedDevice();
    for ([_][]const u8{ "materials", "post" }) |name| {
        var world = World.init(allocator);
        defer world.deinit();
        try identityScene(&world, name);
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        const camera = world_renderer.gameCamera(&world);
        const before = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), identity_width, identity_height, 0, null);
        defer allocator.free(before);
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, components.Environment, .{ .fog = .linear, .shadow_quality = .low });
        const with = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), identity_width, identity_height, 0, null);
        defer allocator.free(with);
        try reference_picture.expectNotSame(before, with);
        world.destroyEntity(sky);
        const after = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), identity_width, identity_height, 0, null);
        defer allocator.free(after);
        try reference_picture.expectSame(before, after);
    }
}

// ─── Probes ─────────────────────────────────────────────────────────────────

const zm = @import("zmath");
const Environment = components.Environment;
const Entity = @import("../ecs/world.zig").Entity;

const probe_width: u32 = 256;
const probe_height: u32 = 256;

/// A rendered frame and the camera it was rendered from.
const Frame = struct {
    pixels: []u8,
    camera: world_renderer.EntityCamera,
    width: u32 = probe_width,
    height: u32 = probe_height,

    fn deinit(self: *Frame) void {
        allocator.free(self.pixels);
    }

    /// Where `point` lands in the image (rows top to bottom), clamped a pixel in.
    fn pixelOf(self: *const Frame, point: math.Vec) [2]usize {
        const aspect = @as(f32, @floatFromInt(self.width)) / @as(f32, @floatFromInt(self.height));
        const view_proj = zm.mul(self.camera.viewMatrix(), self.camera.projectionMatrix(aspect));
        const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
        const x = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(self.width));
        const y = (1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(self.height));
        return .{
            @intFromFloat(std.math.clamp(x, 1.0, @as(f32, @floatFromInt(self.width - 2)))),
            @intFromFloat(std.math.clamp(y, 1.0, @as(f32, @floatFromInt(self.height - 2)))),
        };
    }

    /// Mean RGB (0..255) of the 3×3 patch at pixel (`x`, `y`).
    fn rgbAtPixel(self: *const Frame, x: usize, y: usize) [3]f32 {
        var total = [3]f32{ 0, 0, 0 };
        for (y - 1..y + 2) |row| {
            for (x - 1..x + 2) |column| {
                const index = (row * self.width + column) * 4;
                for (0..3) |channel| total[channel] += @floatFromInt(self.pixels[index + channel]);
            }
        }
        for (&total) |*channel| channel.* /= 9;
        return total;
    }

    /// Mean RGB of the 3×3 patch where `point` lands.
    fn rgbAt(self: *const Frame, point: math.Vec) [3]f32 {
        const at = self.pixelOf(point);
        return self.rgbAtPixel(at[0], at[1]);
    }

    fn centre(self: *const Frame) [3]f32 {
        return self.rgbAtPixel(self.width / 2, self.height / 2);
    }
};

fn luma(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

/// Render `world` from `camera` with a fresh renderer.
fn renderFrom(device: *headless.HeadlessDevice, world: *const World, camera: world_renderer.EntityCamera) !Frame {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), probe_width, probe_height, 0, null);
    return .{ .pixels = pixels, .camera = camera };
}

/// What `pbr.wgsl`'s `fs_main` does to a lit radiance: ACES, then gamma, 0..255.
fn displayed(radiance: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (radiance, 0..) |value, index| {
        const aces = std.math.clamp((value * (2.51 * value + 0.03)) / (value * (2.43 * value + 0.59) + 0.14), 0.0, 1.0);
        out[index] = std.math.pow(f32, aces, 1.0 / 2.2) * 255.0;
    }
    return out;
}

/// A directional light that lights nothing: a scene with no light at all gets
/// the editor's default sun, and these tests want the sky alone.
fn addDarkSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-60)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0, .cast_shadows = false });
}

fn addEnvironment(world: *World, value: Environment) !Entity {
    const entity = try world.createNamedEntity("Environment");
    try world.setComponent(entity, Environment, value);
    return entity;
}

/// Blue straight up, neutral at eye level, green straight down: which way a
/// surface reflects reads straight off its colour.
const signpost_sky = Environment{
    .sky = .gradient,
    .zenith_color = .{ 0.02, 0.06, 0.9, 1 },
    .horizon_color = .{ 0.3, 0.3, 0.3, 1 },
    .ground_color = .{ 0.02, 0.6, 0.04, 1 },
};

fn addMetal(world: *World, name: []const u8, mesh: []const u8, position: math.Vec, roughness: f32) !Entity {
    const entity = try addMesh(world, name, mesh, "", position);
    try world.setComponent(entity, components.MaterialComponent, .{ .base_color = .{ 0.95, 0.95, 0.95, 1 }, .metallic = 1, .roughness = roughness });
    return entity;
}

test "a metal crate reflects the sky: blue on its lid, green on its face, never the flat grey" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    _ = try addEnvironment(&world, signpost_sky);
    _ = try addMetal(&world, "Crate", "cube", math.vec3(0, 0.5, 0), 0.15);

    // Above and in front: the lid mirrors the sky over the crate, the front
    // face the ground in front of it.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 2.2, 3.2), math.vec3(0, 0.5, 0));
    var frame = try renderFrom(device, &world, camera);
    defer frame.deinit();
    const lid = frame.rgbAt(math.vec3(0, 1.0, 0));
    const face = frame.rgbAt(math.vec3(0, 0.45, 0.5));
    std.debug.print("\n[environment] metal crate: lid {d:.0},{d:.0},{d:.0}  face {d:.0},{d:.0},{d:.0}\n", .{ lid[0], lid[1], lid[2], face[0], face[1], face[2] });
    // Not black, and not one flat colour: each face shows what it faces.
    try std.testing.expect(luma(lid) > 40 and luma(face) > 40);
    try std.testing.expect(lid[2] > lid[1] + 30 and lid[2] > lid[0] + 30);
    try std.testing.expect(face[1] > face[2] + 30 and face[1] > face[0] + 30);
}

test "roughness blurs the reflection: a rough metal ball shows less of the sky's contrast" {
    const device = try headless.sharedDevice();
    var contrast: [3]f32 = undefined;
    for ([_]f32{ 0.05, 0.5, 1.0 }, 0..) |roughness, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addDarkSun(&world);
        _ = try addEnvironment(&world, signpost_sky);
        _ = try addMetal(&world, "Ball", "sphere", math.vec3(0, 1, 0), roughness);
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 3), math.vec3(0, 1, 0));
        var frame = try renderFrom(device, &world, camera);
        defer frame.deinit();
        // Near the top of the ball the normal leans up (it mirrors the sky),
        // near the bottom it leans down (it mirrors the ground).
        const top = frame.rgbAt(math.vec3(0, 1.4, 0.3));
        const bottom = frame.rgbAt(math.vec3(0, 0.6, 0.3));
        contrast[index] = (top[2] - top[1]) - (bottom[2] - bottom[1]);
    }
    std.debug.print("\n[environment] blue-green contrast top vs bottom: roughness 0.05 {d:.0}, 0.5 {d:.0}, 1 {d:.0}\n", .{ contrast[0], contrast[1], contrast[2] });
    // A mirror shows nearly the whole sky's swing; every step rougher shows
    // less of it. Even roughness 1 keeps a swing — its lobe is a wide
    // cosine, not a uniform average — so the bound is relative.
    try std.testing.expect(contrast[0] > 200);
    try std.testing.expect(contrast[1] < contrast[0] - 20);
    try std.testing.expect(contrast[2] < contrast[1] - 10);
    try std.testing.expect(contrast[2] < contrast[0] * 0.75);
}

/// The direction the centre of pixel (`x`, `y`) looks along — the sky pass's
/// `sky_direction`, on the CPU.
fn pixelDirection(frame: *const Frame, x: usize, y: usize) [3]f32 {
    const aspect = @as(f32, @floatFromInt(frame.width)) / @as(f32, @floatFromInt(frame.height));
    const inverse = zm.inverse(zm.mul(frame.camera.viewMatrix(), frame.camera.projectionMatrix(aspect)));
    const ndc_x = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(frame.width)) * 2.0 - 1.0;
    const ndc_y = 1.0 - (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(frame.height)) * 2.0;
    const near = zm.mul(math.vec4(ndc_x, ndc_y, 0, 1), inverse);
    const far = zm.mul(math.vec4(ndc_x, ndc_y, 1, 1), inverse);
    const direction = math.normalize3(far / math.splat(far[3]) - near / math.splat(near[3]));
    return .{ direction[0], direction[1], direction[2] };
}

/// One pixel's RGB, exactly (no patch: the gradient is steep at the horizon).
fn pixelRgb(frame: *const Frame, x: usize, y: usize) [3]f32 {
    const index = (y * frame.width + x) * 4;
    return .{ @floatFromInt(frame.pixels[index]), @floatFromInt(frame.pixels[index + 1]), @floatFromInt(frame.pixels[index + 2]) };
}

test "a gradient sky: the zenith overhead, the horizon at eye level, each pixel the CPU twin's colour" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    const value = Environment{ .sky = .gradient, .zenith_color = .{ 0.05, 0.2, 0.7, 1 }, .horizon_color = .{ 0.8, 0.5, 0.3, 1 }, .ground_color = .{ 0.1, 0.1, 0.1, 1 } };
    _ = try addEnvironment(&world, value);
    const twin = environment.uniforms.gradientOf(&value);

    // Straight up: the centre is the zenith.
    const overhead = world_renderer.EntityCamera{ .pos = math.vec3(0, 0, 0), .forward = math.vec3(0, 1, 0), .up = math.vec3(0, 0, -1), .fov_y = math.toRadians(55), .near = 0.1, .far = 100 };
    var up = try renderFrom(device, &world, overhead);
    defer up.deinit();
    const zenith = up.centre();
    const want_zenith = displayed(twin.zenith);
    // Level: rows from the top of the picture (sky) through the horizon to
    // the bottom (ground), each checked against the CPU gradient.
    var level = try renderFrom(device, &world, world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1)));
    defer level.deinit();
    const want_horizon = displayed(twin.at(pixelDirection(&level, 128, 127)[1]));
    const horizon = pixelRgb(&level, 128, 127);
    std.debug.print("\n[environment] zenith {d:.0},{d:.0},{d:.0} (want {d:.0},{d:.0},{d:.0}); horizon {d:.0},{d:.0},{d:.0} (want {d:.0},{d:.0},{d:.0})\n", .{
        zenith[0],  zenith[1],  zenith[2],  want_zenith[0],  want_zenith[1],  want_zenith[2],
        horizon[0], horizon[1], horizon[2], want_horizon[0], want_horizon[1], want_horizon[2],
    });
    for (0..3) |channel| try std.testing.expectApproxEqAbs(want_zenith[channel], zenith[channel], 3);
    for ([_]usize{ 2, 60, 120, 127, 128, 135, 200, 253 }) |row| {
        const want = displayed(twin.at(pixelDirection(&level, 40, row)[1]));
        const got = pixelRgb(&level, 40, row);
        for (0..3) |channel| try std.testing.expectApproxEqAbs(want[channel], got[channel], 3);
    }
}

test "fog: far things fade into the fog colour, near things keep theirs" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    // From behind the camera and above, so every face turned to it is lit.
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-30)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
    _ = try addEnvironment(&world, .{ .fog = .exponential, .fog_density = 0.05, .fog_color = .{ 0.9, 0.1, 0.1, 1 }, .ambient_intensity = 0, .reflection_intensity = 0 });
    // White cubes at 5, 20 and 60 m, scaled with distance so each fills
    // about the same part of the picture, side by side.
    const distances = [_]f32{ 5, 20, 60 };
    for (distances, 0..) |distance, index| {
        var name_buffer: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "Cube{d}", .{index}) catch unreachable;
        const cube = try addMesh(&world, name, "cube", "white", math.vec3(0, 0, 0));
        const across = (@as(f32, @floatFromInt(index)) - 1) * distance * 0.25;
        try world.setComponent(cube, Transform, Transform.ident.withScale(distance * 0.15).translate(math.vec3(across, 0, -distance)));
    }
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));
    var frame = try renderFrom(device, &world, camera);
    defer frame.deinit();
    const fog_seen = displayed(.{ 0.9, 0.1, 0.1 });
    var redness: [3]f32 = undefined;
    for (distances, 0..) |distance, index| {
        const across = (@as(f32, @floatFromInt(index)) - 1) * distance * 0.25;
        // The middle of the face turned to the camera.
        const face = frame.rgbAt(math.vec3(across, 0, -distance + distance * 0.075));
        redness[index] = face[0] - face[1];
        std.debug.print("\n[environment] fog at {d} m: {d:.0},{d:.0},{d:.0}", .{ distance, face[0], face[1], face[2] });
    }
    std.debug.print("  (full fog {d:.0},{d:.0},{d:.0})\n", .{ fog_seen[0], fog_seen[1], fog_seen[2] });
    // The further, the redder.
    try std.testing.expect(redness[0] < redness[1] and redness[1] < redness[2]);
    // 60 m at 0.05/m is 95 % fog.
    try std.testing.expect(redness[2] > (fog_seen[0] - fog_seen[1]) * 0.85);
    // 5 m is 22 % fog: still mostly the lit white face.
    try std.testing.expect(redness[0] < (fog_seen[0] - fog_seen[1]) * 0.4);
}

test "fog reaches sprites and particles the way it reaches meshes" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    _ = try addEnvironment(&world, .{ .fog = .linear, .fog_start = 0, .fog_end = 30, .fog_color = .{ 0.1, 0.1, 0.9, 1 } });
    // A white sprite and a white alpha particle cloud, both 27 m out (90 % fog).
    const card = try world.createNamedEntity("Card");
    try world.setComponent(card, Transform, Transform.ident.translate(math.vec3(-4, 0, -27)));
    try world.setComponent(card, components.Sprite, .{ .size = .{ 5, 5, 0, 0 }, .color = .{ 1, 1, 1, 1 } });
    const cloud = try world.createNamedEntity("Cloud");
    try world.setComponent(cloud, Transform, Transform.ident.translate(math.vec3(4, 0, -27)));
    try world.setComponent(cloud, components.ParticleEmitter, .{
        .burst = 200,
        .rate = 0,
        .speed = 0,
        .speed_jitter = 0,
        .gravity = .{ 0, 0, 0, 0 },
        .size_start = 3,
        .size_end = 3,
        .color_start = .{ 1, 1, 1, 1 },
        .color_end = .{ 1, 1, 1, 1 },
        .lifetime = 100,
        .seed = 3,
    });
    particles.tick(&world, 1.0 / 60.0);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -27));
    var frame = try renderFrom(device, &world, camera);
    defer frame.deinit();
    const sprite = frame.rgbAt(math.vec3(-4, 0, -27));
    const particle = frame.rgbAt(math.vec3(4, 0, -27));
    std.debug.print("\n[environment] fogged sprite {d:.0},{d:.0},{d:.0}; particle {d:.0},{d:.0},{d:.0}\n", .{ sprite[0], sprite[1], sprite[2], particle[0], particle[1], particle[2] });
    // White at 90 % fog is mostly the (blue) fog colour.
    try std.testing.expect(sprite[2] > sprite[0] + 60);
    try std.testing.expect(particle[2] > particle[0] + 60);
}

// ─── HDRI skies ─────────────────────────────────────────────────────────────

const hdr = @import("../image/hdr.zig");

/// A temporary project folder whose `assets/sky.hdr` a renderer can load.
const SkyFolder = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !SkyFolder {
        var folder: SkyFolder = .{ .tmp = std.testing.tmpDir(.{}) };
        folder.len = try folder.tmp.dir.realPath(std.testing.io, &folder.buffer);
        try folder.tmp.dir.createDirPath(std.testing.io, "assets");
        return folder;
    }

    fn root(self: *const SkyFolder) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Write a 64 × 32 panorama whose four compass quarters are the four
    /// colours given: `ahead` around -Z (u = 0.5), `right` around +X (0.75),
    /// `behind` around +Z (0 and 1), `left` around -X (0.25).
    fn writeCompass(self: *SkyFolder, ahead: [3]f32, right: [3]f32, behind: [3]f32, left: [3]f32) !void {
        const width = 64;
        const height = 32;
        var rgb: [width * height * 3]f32 = undefined;
        for (0..height) |row| {
            for (0..width) |column| {
                const u = (@as(f32, @floatFromInt(column)) + 0.5) / width;
                const color = if (u >= 0.375 and u < 0.625) ahead else if (u >= 0.625 and u < 0.875) right else if (u >= 0.125 and u < 0.375) left else behind;
                @memcpy(rgb[(row * width + column) * 3 ..][0..3], &color);
            }
        }
        const bytes = try hdr.encode(allocator, width, height, &rgb, .rle);
        defer allocator.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/sky.hdr", .data = bytes });
    }

    fn deinit(self: *SkyFolder) void {
        self.tmp.cleanup();
    }
};

const compass_ahead = [3]f32{ 0.8, 0.05, 0.05 };
const compass_right = [3]f32{ 0.05, 0.8, 0.05 };
const compass_behind = [3]f32{ 0.05, 0.05, 0.8 };
const compass_left = [3]f32{ 0.8, 0.8, 0.05 };

fn hdriSky(rotation: f32) Environment {
    var value = Environment{ .sky = .hdri, .hdri_rotation = rotation };
    value.setHdri("assets/sky.hdr");
    return value;
}

fn expectNear(want: [3]f32, got: [3]f32, tolerance: f32) !void {
    for (0..3) |channel| try std.testing.expectApproxEqAbs(want[channel], got[channel], tolerance);
}

test "an HDRI sky shows the panorama behind the scene, and hdri_rotation turns it" {
    const device = try headless.sharedDevice();
    var folder = try SkyFolder.init();
    defer folder.deinit();
    try folder.writeCompass(compass_ahead, compass_right, compass_behind, compass_left);

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(folder.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));
    var readings: [2][3]f32 = undefined;
    for ([_]f32{ 0, 90 }, 0..) |rotation, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addDarkSun(&world);
        _ = try addEnvironment(&world, hdriSky(rotation));
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), probe_width, probe_height, 0, null);
        var frame = Frame{ .pixels = pixels, .camera = camera };
        defer frame.deinit();
        readings[index] = frame.centre();
    }
    std.debug.print("\n[environment] HDRI ahead: rotation 0 {d:.0},{d:.0},{d:.0}; rotation 90 {d:.0},{d:.0},{d:.0}\n", .{ readings[0][0], readings[0][1], readings[0][2], readings[1][0], readings[1][1], readings[1][2] });
    // Looking ahead: the file's forward quarter.
    try expectNear(displayed(compass_ahead), readings[0], 4);
    // Turned 90°, the file's +X quarter has come round to the front.
    try expectNear(displayed(compass_right), readings[1], 4);
}

test "a metal ball reflects the HDRI: straight back at the camera is what is behind it" {
    const device = try headless.sharedDevice();
    var folder = try SkyFolder.init();
    defer folder.deinit();
    try folder.writeCompass(compass_ahead, compass_right, compass_behind, compass_left);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(folder.root());

    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    _ = try addEnvironment(&world, hdriSky(0));
    _ = try addMetal(&world, "Ball", "sphere", math.vec3(0, 0, -3), 0.05);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -3));
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), probe_width, probe_height, 0, null);
    var frame = Frame{ .pixels = pixels, .camera = camera };
    defer frame.deinit();
    const middle = frame.rgbAt(math.vec3(0, 0, -2.5));
    const background = frame.rgbAt(math.vec3(2.5, 1.5, -3));
    std.debug.print("\n[environment] HDRI ball: middle {d:.0},{d:.0},{d:.0}; beside it {d:.0},{d:.0},{d:.0}\n", .{ middle[0], middle[1], middle[2], background[0], background[1], background[2] });
    // The middle of the ball mirrors +Z — the blue quarter behind the camera —
    // while the sky beside it is the red one ahead.
    try std.testing.expect(middle[2] > middle[0] + 60 and middle[2] > middle[1] + 60);
    try std.testing.expect(background[0] > background[2] + 60);
}

test "the IBL cache: a changed HDRI file rebuilds it, dimming or turning the sky does not" {
    const device = try headless.sharedDevice();
    var folder = try SkyFolder.init();
    defer folder.deinit();
    try folder.writeCompass(compass_ahead, compass_right, compass_behind, compass_left);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(folder.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));

    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    const holder = try addEnvironment(&world, hdriSky(0));

    const Probe = struct {
        fn centre(r: *world_renderer.WorldRenderer, d: *headless.HeadlessDevice, w: *const World, c: world_renderer.EntityCamera) ![3]f32 {
            const pixels = try headless.renderToPixels(allocator, r, d.instance, w, c.camera(), probe_width, probe_height, 0, null);
            var frame = Frame{ .pixels = pixels, .camera = c };
            defer frame.deinit();
            return frame.centre();
        }
    };
    const first = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 1), renderer.environment_maps.builds);
    _ = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 1), renderer.environment_maps.builds);

    // Brighter and turned: the shader's business, not a rebuild.
    world.getComponentMut(holder, Environment).?.sky_intensity = 2;
    world.getComponentMut(holder, Environment).?.hdri_rotation = 45;
    const brighter = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 1), renderer.environment_maps.builds);
    try std.testing.expect(luma(brighter) > luma(first) + 5);
    world.getComponentMut(holder, Environment).?.sky_intensity = 1;
    world.getComponentMut(holder, Environment).?.hdri_rotation = 0;

    // Some other asset changed: nothing to do with the sky.
    renderer.invalidateAsset("assets/crate.png");
    _ = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 1), renderer.environment_maps.builds);

    // The file itself changed on disk (what the watcher reports): rebuilt,
    // and the new panorama is what shows.
    try folder.writeCompass(compass_right, compass_right, compass_right, compass_right);
    renderer.invalidateAsset("assets/sky.hdr");
    const after = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 2), renderer.environment_maps.builds);
    std.debug.print("\n[environment] HDRI before {d:.0},{d:.0},{d:.0}, after the file changed {d:.0},{d:.0},{d:.0}\n", .{ first[0], first[1], first[2], after[0], after[1], after[2] });
    try expectNear(displayed(compass_right), after, 4);

    // A gradient colour is part of what the maps are built from.
    world.getComponentMut(holder, Environment).?.sky = .gradient;
    _ = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 3), renderer.environment_maps.builds);
    world.getComponentMut(holder, Environment).?.zenith_color = .{ 1, 0, 0, 1 };
    _ = try Probe.centre(&renderer, device, &world, camera);
    try std.testing.expectEqual(@as(u32, 4), renderer.environment_maps.builds);
    std.debug.print("[environment] last rebuild (gradient) {d:.2} ms\n", .{renderer.environment_maps.last_build_ms});
}

test "an HDRI that cannot load draws the gradient instead of a black sky" {
    const device = try headless.sharedDevice();
    var folder = try SkyFolder.init();
    defer folder.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(folder.root());
    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    var value = hdriSky(0);
    value.horizon_color = .{ 0.6, 0.3, 0.1, 1 };
    _ = try addEnvironment(&world, value);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), probe_width, probe_height, 0, null);
    var frame = Frame{ .pixels = pixels, .camera = camera };
    defer frame.deinit();
    const want = displayed(environment.uniforms.gradientOf(&value).at(pixelDirection(&frame, 40, 127)[1]));
    try expectNear(want, pixelRgb(&frame, 40, 127), 3);
}

// ─── The sun: presets and shadow quality ────────────────────────────────────

/// A cube on a ground plane, seen from the front-left and above.
fn presetWorld(world: *World) !void {
    _ = try addMesh(world, "Ground", "plane", "ground", math.vec3(0, 0, 0));
    _ = try addMesh(world, "Crate", "cube", "white", math.vec3(0, 0.5, 0));
}

test "each sun preset moves the light: noon lights the lid, sunset the side, night dims both" {
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3, 3, 4), math.vec3(0, 0.5, 0));
    var lid: [3][3]f32 = undefined;
    var side: [3][3]f32 = undefined;
    for ([_]environment.Preset{ .noon, .sunset, .night }, 0..) |preset, index| {
        var world = World.init(allocator);
        defer world.deinit();
        try presetWorld(&world);
        _ = try environment.presets.apply(&world, preset);
        var frame = try renderFrom(device, &world, camera);
        defer frame.deinit();
        lid[index] = frame.rgbAt(math.vec3(0, 1.0, 0));
        side[index] = frame.rgbAt(math.vec3(-0.5, 0.5, 0));
        std.debug.print("\n[environment] {s}: lid {d:.0},{d:.0},{d:.0}  side {d:.0},{d:.0},{d:.0}", .{ @tagName(preset), lid[index][0], lid[index][1], lid[index][2], side[index][0], side[index][1], side[index][2] });
    }
    std.debug.print("\n", .{});
    // Noon: the high sun lights the lid more than the side.
    try std.testing.expect(luma(lid[0]) > luma(side[0]) + 20);
    // Sunset: the low sun from the left lights the side, orange.
    try std.testing.expect(luma(side[1]) > luma(lid[1]) + 20);
    try std.testing.expect(side[1][0] > side[1][2] + 40);
    // Night: a dim blue moon.
    try std.testing.expect(luma(lid[2]) < luma(lid[0]) * 0.5);
    try std.testing.expect(lid[2][2] > lid[2][0]);
}

test "shadow quality sets the sun's map size and filter, and the shadow stays" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 6, 6), math.vec3(0, 0, 0));
    const Case = struct { quality: ?components.EnvironmentShadowQuality, size: u32 };
    const cases = [_]Case{
        .{ .quality = .low, .size = 1024 },
        .{ .quality = .medium, .size = 2048 },
        .{ .quality = .high, .size = 4096 },
        .{ .quality = null, .size = 4096 },
    };
    var images: [cases.len][]u8 = undefined;
    var made: usize = 0;
    defer for (images[0..made]) |pixels| allocator.free(pixels);
    for (cases, 0..) |case, index| {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try addMesh(&world, "Ground", "plane", "ground", math.vec3(0, 0, 0));
        _ = try addMesh(&world, "Crate", "cube", "white", math.vec3(0, 0.5, 0));
        const sun = try world.createNamedEntity("Sun");
        // Straight down and a little toward -X: the shadow sits under and
        // beside the crate.
        try world.setComponent(sun, Transform, .{ .rotation = environment.presets.rotationToward(math.normalize3(math.vec3(0.6, -1, 0.2))) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
        if (case.quality) |quality| _ = try addEnvironment(&world, .{ .shadow_quality = quality, .ambient_intensity = 0.3, .reflection_intensity = 0 });
        images[index] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), probe_width, probe_height, 0, null);
        made += 1;
        try std.testing.expectEqual(case.size, renderer.pipeline.sun_shadow_size);
        const frame = Frame{ .pixels = images[index], .camera = camera };
        const shadowed = frame.rgbAt(math.vec3(0.9, 0, 0.3));
        const lit = frame.rgbAt(math.vec3(-2, 0, -2));
        try std.testing.expect(luma(shadowed) < luma(lit) - 30);
    }
    // Low and high rasterise the penumbra differently.
    var difference: u64 = 0;
    for (images[0], images[2]) |low, high| difference += @abs(@as(i32, low) - @as(i32, high));
    std.debug.print("\n[environment] shadow low vs high: {d} summed channel difference\n", .{difference});
    try std.testing.expect(difference > 500);
}

// ─── The HDR path, an orthographic camera, the cost ─────────────────────────

test "with post-processing on, the sky and a reflection match the plain path" {
    const device = try headless.sharedDevice();
    var readings: [2][2][3]f32 = undefined;
    for (0..2) |index| {
        var world = World.init(allocator);
        defer world.deinit();
        try addDarkSun(&world);
        _ = try addEnvironment(&world, signpost_sky);
        _ = try addMetal(&world, "Ball", "sphere", math.vec3(0, 1, 0), 0.3);
        const lens = try addCamera(&world, math.vec3(0, 1, 3), 0);
        if (index == 1) try world.setComponent(lens, components.PostProcess, .{});
        const camera = world_renderer.gameCamera(&world);
        var frame = try renderFrom(device, &world, camera);
        defer frame.deinit();
        readings[index][0] = frame.rgbAt(math.vec3(1.5, 1.8, 0));
        readings[index][1] = frame.rgbAt(math.vec3(0, 1.4, 0.3));
    }
    std.debug.print("\n[environment] plain sky {d:.0},{d:.0},{d:.0} vs post {d:.0},{d:.0},{d:.0}\n", .{ readings[0][0][0], readings[0][0][1], readings[0][0][2], readings[1][0][0], readings[1][0][1], readings[1][0][2] });
    try expectNear(readings[0][0], readings[1][0], 3);
    try expectNear(readings[0][1], readings[1][1], 3);
}

test "an orthographic camera looking down sees the ground colour of the sky, not a NaN" {
    const device = try headless.sharedDevice();
    var world = World.init(allocator);
    defer world.deinit();
    try addDarkSun(&world);
    const value = Environment{ .sky = .gradient, .ground_color = .{ 0.3, 0.2, 0.05, 1 } };
    _ = try addEnvironment(&world, value);
    const camera = world_renderer.EntityCamera{ .pos = math.vec3(0, 20, 0), .forward = math.vec3(0, -1, 0), .up = math.vec3(0, 0, -1), .fov_y = 1, .near = 0.1, .far = 100, .mode = .orthographic, .ortho_size = 10 };
    var frame = try renderFrom(device, &world, camera);
    defer frame.deinit();
    try expectNear(displayed(.{ 0.3, 0.2, 0.05 }), frame.centre(), 3);
}

test "measured: what the sky, image-based lighting and fog cost a 1280x720 frame" {
    const device = try headless.sharedDevice();
    const io = @import("../util/blocking_io.zig").io();
    var plain = World.init(allocator);
    defer plain.deinit();
    try materialScene(&plain);
    var lit = World.init(allocator);
    defer lit.deinit();
    try materialScene(&lit);
    _ = try addEnvironment(&lit, .{ .fog = .exponential, .fog_density = 0.02, .fog_height_falloff = 0.1 });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.gameCamera(&plain);
    var best = [2]i128{ std.math.maxInt(i128), std.math.maxInt(i128) };
    // Warm up both (pipelines, the IBL build), then alternate so drift hits both.
    for (0..3) |_| {
        for ([_]*const World{ &plain, &lit }) |world| {
            const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), 1280, 720, 0, null);
            allocator.free(pixels);
        }
    }
    for (0..20) |_| {
        for ([_]*const World{ &plain, &lit }, 0..) |world, index| {
            const started: std.Io.Timestamp = .now(io, .awake);
            const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), 1280, 720, 0, null);
            const elapsed = started.durationTo(.now(io, .awake)).toNanoseconds();
            allocator.free(pixels);
            best[index] = @min(best[index], elapsed);
        }
    }
    const plain_ms = @as(f64, @floatFromInt(best[0])) / 1e6;
    const lit_ms = @as(f64, @floatFromInt(best[1])) / 1e6;
    std.debug.print("\n[environment] 1280x720 frame (render + readback, best of 20): no Environment {d:.3} ms, sky + IBL + fog {d:.3} ms, delta {d:.3} ms\n", .{ plain_ms, lit_ms, lit_ms - plain_ms });
    // Printed for the doc; asserted only against a catastrophe, and only on a
    // clock `bench.clockVerdict` trusts: a ratio of two clocks still fails
    // when a busy machine stalls only one of them.
    if (bench.clockVerdict().trusted) try std.testing.expect(lit_ms < plain_ms * 4 + 20);
}

test "a renderer that drew environments gives the device back" {
    const device = try headless.sharedDevice();
    var folder = try SkyFolder.init();
    defer folder.deinit();
    try folder.writeCompass(compass_ahead, compass_right, compass_behind, compass_left);
    const Cycle = struct {
        fn run(d: *headless.HeadlessDevice, root: []const u8) !void {
            var renderer = world_renderer.WorldRenderer.init(allocator, d.device, d.queue);
            defer renderer.deinit();
            renderer.setAssetRoot(root);
            var world = World.init(allocator);
            defer world.deinit();
            try addDarkSun(&world);
            const holder = try addEnvironment(&world, hdriSky(0));
            world.getComponentMut(holder, Environment).?.shadow_quality = .low;
            const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 0), math.vec3(0, 0, -1));
            for (0..2) |_| {
                const pixels = try headless.renderToPixels(allocator, &renderer, d.instance, &world, camera.camera(), 32, 32, 0, null);
                allocator.free(pixels);
                world.getComponentMut(holder, Environment).?.sky = .gradient;
                world.getComponentMut(holder, Environment).?.shadow_quality = .medium;
            }
        }
    };
    try Cycle.run(device, folder.root());
    const guard = headless.CensusGuard.take(device.instance);
    for (0..3) |_| try Cycle.run(device, folder.root());
    try guard.expectFlat("three renderers with environments");
}
