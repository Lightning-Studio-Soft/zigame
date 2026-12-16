//! Foot IK, rendered (docs/RENDERING.md → "Animation" → "Foot IK"): the
//! walker's boot — a triangle skinned to its foot — drawn where the IK
//! target puts it, and a planted walker kept out of the pose cache. Needs a
//! GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const animation = @import("../animation/animation.zig");
const WalkerDir = @import("pose_cache_render_tests.zig").WalkerDir;

const allocator = std.testing.allocator;
const width: u32 = 192;
const height: u32 = 192;

fn camera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0.1, 0.4, 2.2), math.vec3(0.1, 0.4, 0));
}

/// Mean blue channel of a 3×3 patch at a world point: the boot's material is
/// (0.2, 0.4, 0.9), the clear colour's blue about 26.
fn blueAt(pixels: []const u8, point: math.Vec) f32 {
    const view = camera();
    const view_proj = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, width) / @as(f32, height)));
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    const px: usize = @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, width));
    const py: usize = @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * @as(f32, height));
    var total: f32 = 0;
    for (0..3) |dy| {
        for (0..3) |dx| total += @floatFromInt(pixels[((py + dy - 1) * width + (px + dx - 1)) * 4 + 2]);
    }
    return total / 9.0;
}

/// One walker playing Idle; with `lift`, the tick's targets for its left
/// foot put it `lift` metres up (set by hand here: the tick's ray is
/// `animation/foot_ik_tick_tests.zig`'s and the session's subject).
fn walkerWorld(lift: ?f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, Transform.ident);
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("assets/walker.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var state = components.Animator{};
    state.setClip("Idle");
    try world.setComponent(entity, components.Animator, state);
    if (lift) |height_up| {
        var targets = animation.foot_ik.Targets{ .weight = 1 };
        targets.chains[0] = .{ .hip = 1, .knee = 2, .foot = 3 };
        targets.positions[0] = math.vec3(0.1, height_up, 0);
        targets.active[0] = true;
        try world.setComponent(entity, animation.foot_ik.Targets, targets);
    }
    return world;
}

test "foot IK lifts the boot onto its target: drawn 0.35 m up, gone from the floor" {
    const device = try headless.sharedDevice();
    var dir = try WalkerDir.init();
    defer dir.deinit();
    var flat = try walkerWorld(null);
    defer flat.deinit();
    var stepped = try walkerWorld(0.35);
    defer stepped.deinit();

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(dir.root());
    const view = camera();
    const flat_pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &flat, view.camera(), width, height, 0, null);
    defer allocator.free(flat_pixels);
    const flat_evaluations = renderer.pose_evaluations;
    const stepped_pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &stepped, view.camera(), width, height, 0, null);
    defer allocator.free(stepped_pixels);

    // The boot is the triangle (0,0)-(0.2,0)-(0.1,0.2) on the foot joint.
    const at_rest = math.vec3(0.1, 0.06, 0);
    const lifted = math.vec3(0.1, 0.35 + 0.06, 0);
    try std.testing.expect(blueAt(flat_pixels, at_rest) > 80.0);
    try std.testing.expect(blueAt(flat_pixels, lifted) < 60.0);
    try std.testing.expect(blueAt(stepped_pixels, at_rest) < 60.0);
    try std.testing.expect(blueAt(stepped_pixels, lifted) > 80.0);
    try std.testing.expectEqual(@as(u32, 1), flat_evaluations);
    try std.testing.expectEqual(@as(u32, 1), renderer.pose_evaluations);
}
