//! Animation layers on screen (docs/RENDERING.md → "Animation" → "Layers"):
//! a layer moves the bones it names and nothing else, a layer with no weight
//! is the same picture to the byte, and characters in one state still share
//! one pose. Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const puppet = @import("../animation/puppet_fixture.zig");

const allocator = std.testing.allocator;
const width: u32 = 320;
const height: u32 = 320;

const Arms = struct { clip: []const u8 = "Point", weight: f32 = 1, bones: []const u8 = "Arm" };

/// A puppet at `x`, standing, with `arms` laid over it (null: no layers at all).
fn addPuppet(world: *World, x: f32, arms: ?Arms) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = math.vec3(x, 0, 0) });
    var renderer = components.MeshRenderer{ .cast_shadows = false };
    renderer.setMesh("assets/puppet.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    var animator = components.Animator{};
    animator.setClip("Stand");
    try world.setComponent(entity, components.Animator, animator);
    const wanted = arms orelse return;
    var stack = components.AnimationLayers{};
    const layer = stack.add("Arms", wanted.clip).?;
    layer.weight = wanted.weight;
    layer.setBones(wanted.bones);
    try world.setComponent(entity, components.AnimationLayers, stack);
}

fn camera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0.2, 0.9, 3), math.vec3(0.2, 0.9, 0));
}

const Rendered = struct { pixels: []u8, evaluations: u32 };

fn render(device: *headless.HeadlessDevice, project: *const puppet.PuppetProject, world: *const World) !Rendered {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(project.root());
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, world, camera().camera(), width, height, 0, null);
    return .{ .pixels = pixels, .evaluations = renderer.pose_evaluations };
}

fn renderOne(device: *headless.HeadlessDevice, project: *const puppet.PuppetProject, arms: ?Arms) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    try addPuppet(&world, 0, arms);
    return (try render(device, project, &world)).pixels;
}

/// How many pixels of the picture's rows `from` to `to` differ.
fn differing(one: []const u8, other: []const u8, from: usize, to: usize) usize {
    var count: usize = 0;
    for (from * width..to * width) |index| {
        if (!std.mem.eql(u8, one[index * 4 ..][0..4], other[index * 4 ..][0..4])) count += 1;
    }
    return count;
}

test "a layer moves the hand it names on screen and leaves the foot; at weight 0 it is the same picture" {
    const device = try headless.sharedDevice();
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    const plain = try renderOne(device, &project, null);
    defer allocator.free(plain);
    const pointing = try renderOne(device, &project, .{});
    defer allocator.free(pointing);
    const silent = try renderOne(device, &project, .{ .weight = 0 });
    defer allocator.free(silent);

    // The hand is at 1.5 m and the foot at 0 m: the top and the bottom third.
    try std.testing.expect(differing(plain, pointing, 0, height / 2) > 100);
    try std.testing.expectEqual(@as(usize, 0), differing(plain, pointing, height * 2 / 3, height));
    try std.testing.expectEqualSlices(u8, plain, silent);
    // A picture of nothing would pass the two lines above.
    var lit: usize = 0;
    for (height * 2 / 3 * width..height * width) |index| {
        if (!std.mem.eql(u8, plain[index * 4 ..][0..4], plain[0..4])) lit += 1;
    }
    try std.testing.expect(lit > 50);
}

test "characters whose layers are the same share one pose; another weight, bone list or mode is another pose" {
    const device = try headless.sharedDevice();
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try addPuppet(&world, -0.4, .{});
    try addPuppet(&world, 0, .{});
    try addPuppet(&world, 0.4, .{});
    const same = try render(device, &project, &world);
    defer allocator.free(same.pixels);
    try std.testing.expectEqual(@as(u32, 1), same.evaluations);

    try addPuppet(&world, 0.8, .{ .weight = 0.5 });
    try addPuppet(&world, 0.8, .{ .bones = "Arm, -Hand" });
    // Silent, and none at all: the same pose as each other.
    try addPuppet(&world, 0.8, .{ .weight = 0 });
    try addPuppet(&world, 0.8, null);
    const apart = try render(device, &project, &world);
    defer allocator.free(apart.pixels);
    try std.testing.expectEqual(@as(u32, 4), apart.evaluations);
}
