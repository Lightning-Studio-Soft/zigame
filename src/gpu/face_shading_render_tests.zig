//! Anime face shading on a real device (docs/RENDERING.md → "Anime face
//! shading"): the SDF map's threshold sweeps with the light's angle, so the
//! humanoid's head shows the cheek toward the light lit and the other in the
//! tinted shadow, mirrored when the light swings to the other side, all lit
//! from the front and all dark from behind — where N·L alone would light the
//! whole flat face evenly.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const zm = @import("zmath");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 320;

const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const humanoid = try toon_fixtures.humanoidGlb(allocator);
        defer allocator.free(humanoid);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/humanoid.glb", .data = humanoid });
        const face = try toon_fixtures.faceShadowPng(allocator, 64);
        defer allocator.free(face);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face_shadow.png", .data = face });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

/// Straight at the head's front face.
fn faceCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.76, 1.6), math.vec3(0, 1.76, 0));
}

fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const px: usize = @intFromFloat(std.math.clamp((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width)), 1.0, @as(f32, @floatFromInt(width - 2))));
    const py: usize = @intFromFloat(std.math.clamp((1.0 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height)), 1.0, @as(f32, @floatFromInt(height - 2))));
    var total: f32 = 0;
    for (py - 1..py + 2) |row| {
        for (px - 1..px + 2) |column| {
            const index = (row * width + column) * 4;
            total += 0.2126 * @as(f32, @floatFromInt(pixels[index])) + 0.7152 * @as(f32, @floatFromInt(pixels[index + 1])) + 0.0722 * @as(f32, @floatFromInt(pixels[index + 2]));
        }
    }
    return total / 9;
}

/// The head alone, toon-shaded, lit along `light_direction`, with or without
/// the face map.
fn renderHead(device: *headless.HeadlessDevice, root: []const u8, light_direction: Vec, shaded: bool) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(light_direction)) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
    const head = try world.createNamedEntity("Head");
    try world.setComponent(head, Transform, Transform.ident);
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("assets/humanoid.glb#" ++ toon_fixtures.head_node);
    try world.setComponent(head, components.MeshRenderer, renderer);
    try world.setComponent(head, components.MaterialComponent, .{ .model = .toon, .toon_bands = 1, .shadow_tint = .{ 0.3, 0.3, 0.5, 1 } });
    if (shaded) {
        var face = components.FaceShading{ .softness = 0.02 };
        face.setTexture("assets/face_shadow.png");
        try world.setComponent(head, components.FaceShading, face);
    }
    var world_renderer_instance = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer world_renderer_instance.deinit();
    world_renderer_instance.setAssetRoot(root);
    const camera = faceCamera();
    return headless.renderToPixels(allocator, &world_renderer_instance, device.instance, &world, camera.camera(), width, height, 0, null);
}

/// The two cheeks on the front face (z = +0.16): the +X side and the -X side.
const plus_cheek = math.vec3(0.11, 1.76, 0.16);
const minus_cheek = math.vec3(-0.11, 1.76, 0.16);

test "with the light from +X the +X cheek is lit and the -X cheek in shadow; N.L alone lights both" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const camera = faceCamera();
    // From the +X side and a little in front: light travels toward -X, -Z.
    const from_plus_x = math.vec3(-1, -0.1, -0.35);
    const shaded = try renderHead(device, assets.root(), from_plus_x, true);
    defer allocator.free(shaded);
    const plain = try renderHead(device, assets.root(), from_plus_x, false);
    defer allocator.free(plain);
    const lit = lumaAt(shaded, &camera, plus_cheek);
    const dark = lumaAt(shaded, &camera, minus_cheek);
    const plain_plus = lumaAt(plain, &camera, plus_cheek);
    const plain_minus = lumaAt(plain, &camera, minus_cheek);
    std.debug.print("\n[face] light from +X: cheeks {d:.1} / {d:.1}; N.L alone {d:.1} / {d:.1}\n", .{ lit, dark, plain_plus, plain_minus });
    try std.testing.expect(lit > dark + 40);
    // The flat front face has one normal: N.L gives both cheeks one value.
    try std.testing.expect(@abs(plain_plus - plain_minus) <= 3);
}

test "swing the light to -X and the shadow mirrors" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const camera = faceCamera();
    const from_minus_x = math.vec3(1, -0.1, -0.35);
    const shaded = try renderHead(device, assets.root(), from_minus_x, true);
    defer allocator.free(shaded);
    const plus = lumaAt(shaded, &camera, plus_cheek);
    const minus = lumaAt(shaded, &camera, minus_cheek);
    std.debug.print("\n[face] light from -X: cheeks {d:.1} / {d:.1}\n", .{ plus, minus });
    try std.testing.expect(minus > plus + 40);
}

test "from the front the whole face is lit; from behind, all of it is shadow" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const camera = faceCamera();
    const front = try renderHead(device, assets.root(), math.vec3(0, -0.2, -1), true);
    defer allocator.free(front);
    const behind = try renderHead(device, assets.root(), math.vec3(0, -0.2, 1), true);
    defer allocator.free(behind);
    const front_plus = lumaAt(front, &camera, plus_cheek);
    const front_minus = lumaAt(front, &camera, minus_cheek);
    const behind_plus = lumaAt(behind, &camera, plus_cheek);
    const behind_minus = lumaAt(behind, &camera, minus_cheek);
    std.debug.print("\n[face] from the front {d:.1} / {d:.1}; from behind {d:.1} / {d:.1}\n", .{ front_plus, front_minus, behind_plus, behind_minus });
    try std.testing.expect(@abs(front_plus - front_minus) <= 4);
    try std.testing.expect(front_plus > behind_plus + 40);
    try std.testing.expect(@abs(behind_plus - behind_minus) <= 4);
}
