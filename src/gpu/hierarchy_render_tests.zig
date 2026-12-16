//! What parenting actually puts on screen (docs/RENDERING.md → "Hierarchy"),
//! measured on a real device.
//!
//! Every test here failed before `scene/world_matrices.zig` existed, and each
//! failed differently, which is the point: the renderer read the raw
//! `Transform` as if it were world space, so
//!
//! - parenting a crate under an empty **teleported** it to its local
//!   coordinates and moving the parent moved nothing on screen;
//! - a camera parented to a moving entity stayed at the origin;
//! - a sprite under a parent ignored it entirely.
//!
//! The probes follow the house rule from `material_render_tests.zig`: project
//! a world point through the renderer's own view-projection and read a 3×3
//! patch, so an assertion survives a camera tweak instead of guessing a pixel.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const Vec = math.Vec;
const allocator = std.testing.allocator;
const width: u32 = 128;
const height: u32 = 128;

/// The gate scene's own number: `zigame scene move Pile 1.35 0 0`.
const pile_shift: f32 = 1.35;

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

fn renderWorld(
    device: *headless.HeadlessDevice,
    world: *const World,
    camera: world_renderer.EntityCamera,
) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

/// A camera looking down -Z at `at`, showing `2*ortho_half` across.
fn orthoCamera(at: Vec, ortho_half: f32) world_renderer.EntityCamera {
    return .{
        .pos = math.vec3(at[0], at[1], at[2] + 8),
        .forward = math.vec3(0, 0, -1),
        .up = math.vec3_up,
        .fov_y = 0,
        .near = 0.1,
        .far = 100,
        .mode = .orthographic,
        .ortho_size = ortho_half,
    };
}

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

/// Mean luma (0..255) of the 3×3 patch centred on `point`.
fn lumaAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) f32 {
    const center = pixelOf(camera, point);
    var total: f32 = 0;
    var samples: f32 = 0;
    var row = center.y - 1;
    while (row <= center.y + 1) : (row += 1) {
        var column = center.x - 1;
        while (column <= center.x + 1) : (column += 1) {
            const index = (row * width + column) * 4;
            total += 0.299 * @as(f32, @floatFromInt(pixels[index])) +
                0.587 * @as(f32, @floatFromInt(pixels[index + 1])) +
                0.114 * @as(f32, @floatFromInt(pixels[index + 2]));
            samples += 1;
        }
    }
    return total / samples;
}

/// How many pixels are brighter than the (dark) clear colour — the crate's
/// footprint, independent of where it landed.
fn litPixels(pixels: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (pixels[index] > 60 or pixels[index + 1] > 60 or pixels[index + 2] > 60) count += 1;
    }
    return count;
}

fn spawn(world: *World, name: []const u8, transform: Transform, parent: ?Entity) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, transform);
    if (parent) |live| try world.setParent(entity, live);
    return entity;
}

/// A white cube on `entity` (the strings are fixed buffers, so this is a
/// two-setter dance rather than a literal).
fn addCube(world: *World, entity: Entity) !void {
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    mesh.setMaterial("white");
    try world.setComponent(entity, components.MeshRenderer, mesh);
}

fn addSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = math.quatFromAxisAngle(math.vec3_right, math.toRadians(-35.0)) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3.0, .cast_shadows = false });
}

test "a crate under a moving parent moves on screen" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    // The gate scene in miniature: an empty, a crate under it at a local
    // offset of zero, so "the crate is where the parent is" is unambiguous.
    const pile = try spawn(&world, "Pile", .{}, null);
    const crate = try spawn(&world, "Crate", .{}, pile);
    try addCube(&world, crate);

    const camera = orthoCamera(math.vec3_zero, 3.0);
    const before = try renderWorld(device, &world, camera);
    defer allocator.free(before);

    world.getComponentMut(pile, Transform).?.position = math.vec3(pile_shift, 0, 0);
    const after = try renderWorld(device, &world, camera);
    defer allocator.free(after);

    // The crate is at the origin first and at +1.35 after. Before this change
    // the second frame was pixel-identical to the first.
    const origin = math.vec3_zero;
    const shifted = math.vec3(pile_shift, 0, 0);
    try std.testing.expect(lumaAt(before, &camera, origin) > 90);
    try std.testing.expect(lumaAt(before, &camera, shifted) < 40);
    try std.testing.expect(lumaAt(after, &camera, shifted) > 90);
    try std.testing.expect(lumaAt(after, &camera, origin) < 40);
    // It moved, it did not grow or vanish: the same footprint, elsewhere.
    const lit_before = litPixels(before);
    const lit_after = litPixels(after);
    try std.testing.expect(lit_before > 100);
    const drift = @abs(@as(i64, @intCast(lit_before)) - @as(i64, @intCast(lit_after)));
    try std.testing.expect(drift * 20 < @as(i64, @intCast(lit_before)));
}

test "a crate keeps its local transform when it is parented" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    // The crate sits at +1.35 with no parent, then gains a parent that is
    // itself at +1.35: it must end up at +2.70, not back at +1.35.
    const crate = try spawn(&world, "Crate", .{ .position = math.vec3(pile_shift, 0, 0) }, null);
    try addCube(&world, crate);

    const camera = orthoCamera(math.vec3(pile_shift, 0, 0), 3.0);
    const alone = try renderWorld(device, &world, camera);
    defer allocator.free(alone);
    try std.testing.expect(lumaAt(alone, &camera, math.vec3(pile_shift, 0, 0)) > 90);

    const pile = try spawn(&world, "Pile", .{ .position = math.vec3(pile_shift, 0, 0) }, null);
    try world.setParent(crate, pile);
    const nested = try renderWorld(device, &world, camera);
    defer allocator.free(nested);
    try std.testing.expect(lumaAt(nested, &camera, math.vec3(2 * pile_shift, 0, 0)) > 90);
    try std.testing.expect(lumaAt(nested, &camera, math.vec3(pile_shift, 0, 0)) < 40);
}

test "a camera parented to a moving entity renders the moved view" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    // Two crates, four metres apart. The camera hangs off a "player" and looks
    // straight down -Z; moving the player has to swing the view from one crate
    // to the other.
    const left = try spawn(&world, "Left", .{ .position = math.vec3(-2, 0, 0) }, null);
    try addCube(&world, left);
    const right = try spawn(&world, "Right", .{ .position = math.vec3(2, 0, 0) }, null);
    try addCube(&world, right);

    const player = try spawn(&world, "Player", .{ .position = math.vec3(-2, 0, 0) }, null);
    const eye = try spawn(&world, "Eye", .{ .position = math.vec3(0, 0, 8) }, player);
    try world.setComponent(eye, components.CameraComponent, .{ .mode = .orthographic, .ortho_size = 1.2, .near = 0.1, .far = 100 });

    // `gameCamera` is the door every host uses to ask "where is the scene's
    // camera"; it has to answer in world space.
    const looking_left = world_renderer.gameCamera(&world);
    try std.testing.expectApproxEqAbs(@as(f32, -2), looking_left.pos[0], 1e-5);
    const left_frame = try renderWorld(device, &world, looking_left);
    defer allocator.free(left_frame);

    world.getComponentMut(player, Transform).?.position = math.vec3(2, 0, 0);
    const looking_right = world_renderer.gameCamera(&world);
    try std.testing.expectApproxEqAbs(@as(f32, 2), looking_right.pos[0], 1e-5);
    const right_frame = try renderWorld(device, &world, looking_right);
    defer allocator.free(right_frame);

    // Each view is filled by the crate the player stands on. Without
    // composition `gameCamera` answered the eye's LOCAL (0, 0, 8), which frames
    // the empty gap between the two crates — both frames came back clear-colour.
    try std.testing.expect(lumaAt(left_frame, &looking_left, math.vec3(-2, 0, 0)) > 90);
    try std.testing.expect(lumaAt(right_frame, &looking_right, math.vec3(2, 0, 0)) > 90);
    try std.testing.expect(litPixels(left_frame) > width * height / 8);
    try std.testing.expect(litPixels(right_frame) > width * height / 8);
}

test "a sprite under a parent is drawn where the parent is" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    const banner = try spawn(&world, "Banner", .{}, null);
    const sprite = try spawn(&world, "Sprite", .{}, banner);
    try world.setComponent(sprite, components.Sprite, .{ .size = math.vec2(1, 1), .color = math.vec4(1, 0, 0, 1) });

    const camera = orthoCamera(math.vec3_zero, 3.0);
    const shifted = math.vec3(pile_shift, 0, 0);
    const before = try renderWorld(device, &world, camera);
    defer allocator.free(before);

    world.getComponentMut(banner, Transform).?.position = shifted;
    const after = try renderWorld(device, &world, camera);
    defer allocator.free(after);

    // Compared against the OTHER probe in the same frame rather than against an
    // absolute floor: the clear colour is already ~20 luma, so "dark" has to
    // mean "darker than the sprite", not "near zero".
    try std.testing.expect(lumaAt(before, &camera, math.vec3_zero) > lumaAt(before, &camera, shifted) + 20);
    try std.testing.expect(lumaAt(after, &camera, shifted) > lumaAt(after, &camera, math.vec3_zero) + 20);
}

test "a light under a rotating parent lights the scene from the parent's angle" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    // One wall facing +Z, and a directional light under a rig. With the rig at
    // rest the light points -Z (into the wall's face); turned 180° about Y it
    // points +Z, away, and the wall goes dark.
    const wall = try spawn(&world, "Wall", .{ .scale = math.vec3(4, 4, 0.2) }, null);
    try addCube(&world, wall);

    const rig = try spawn(&world, "Rig", .{}, null);
    const lamp = try spawn(&world, "Lamp", .{ .position = math.vec3(0, 0, 5) }, rig);
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .directional, .intensity = 4.0, .cast_shadows = false });

    const camera = orthoCamera(math.vec3_zero, 2.0);
    const lit = try renderWorld(device, &world, camera);
    defer allocator.free(lit);
    const front = lumaAt(lit, &camera, math.vec3_zero);

    world.getComponentMut(rig, Transform).?.rotation = math.quatFromAxisAngle(math.vec3_up, math.toRadians(180.0));
    const turned = try renderWorld(device, &world, camera);
    defer allocator.free(turned);
    const back = lumaAt(turned, &camera, math.vec3_zero);

    // The margin is set below the measured delta, not guessed
    // (docs/RENDERING.md → "Traps").
    try std.testing.expect(front > back + 20);
}
