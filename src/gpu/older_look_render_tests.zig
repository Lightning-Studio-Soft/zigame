//! A project without a `rendering.resolution` block goes on being drawn as zigame
//! 1.0 drew it, on a device (docs/RENDERING.md → "Render scale"): its motion blur
//! and its TAA follow the camera and whole meshes and nothing else, and a second
//! screenshot shows what a first one would.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const scenes = @import("motion_scenes.zig");
const Yard = @import("yard_scene.zig").Yard;
const picture_error = @import("picture_error.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const width: u32 = 384;
const height: u32 = 216;

/// One frame the way the editor's preview draws it, seen from `by` metres aside.
fn windowFrame(renderer: *world_renderer.WorldRenderer, yard: *const Yard, target: *world_renderer.ColorTarget, by: f32) !void {
    const loading = renderer.assets.resolveEverything();
    defer renderer.assets.restoreLoading(loading);
    try renderer.renderWithSettings(&yard.world, aside(by).camera(), target, yard.seconds(), .{});
}

fn aside(by: f32) world_renderer.EntityCamera {
    return .lookingAt(math.vec3(-0.6 + by, 1.35, 5.4), math.vec3(0.05 + by * 0.8, 1.0, 0));
}

test "an older project's second screenshot is the picture it would be alone" {
    // Blur was measured from the screenshot before, however long ago that was and
    // wherever the camera stood then: the second one came out streaked.
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .alive = false, .post = .{ .motion_blur = 0.5 } });
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    renderer.film = false;
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    for ([_]f32{ 0, 1.5, 0.4 }) |stands_at| {
        // The game goes on in the window, and the camera comes to rest.
        for (0..4) |_| {
            yard.step();
            try windowFrame(&renderer, &yard, &target, stands_at);
        }
        const asked = try yard.drawFrom(aside(stands_at), &renderer, device, width, height, .{});
        defer allocator.free(asked);
        var other = yard.renderer(device);
        defer other.deinit();
        const alone = try yard.drawFrom(aside(stands_at), &other, device, width, height, .{});
        defer allocator.free(alone);
        const off = picture_error.rms(alone, asked);
        errdefer std.debug.print("\n[older project] a screenshot from {d} m aside is {d:.2} of 255 off the same one alone\n", .{ stands_at, off });
        try reference_picture.expectExact(device.repeats, alone, asked);
    }
}

test "an older project's motion blur follows whole meshes and the camera, as it did" {
    const device = try headless.sharedDevice();
    var changed: usize = 0;
    for (scenes.Mover.all) |mover| {
        var pictures: [2][]u8 = undefined;
        for (&pictures, [_]f32{ 0, 1 }) |*picture, shutter| {
            var scene = try scenes.Scene.init(mover, .{ .motion_blur = shutter });
            defer scene.deinit();
            scene.settings = .{};
            var renderer = scene.renderer(device);
            defer renderer.deinit();
            allocator.free(try scene.draw(&renderer, device, scene.camera()));
            try scene.step();
            picture.* = try scene.draw(&renderer, device, scene.camera());
            // Nothing newer was made for it.
            try std.testing.expect(renderer.velocity == null);
        }
        defer for (pictures) |picture| allocator.free(picture);
        const blurred = picture_error.rms(pictures[0], pictures[1]);
        const follows = mover == .body or mover == .outline;
        if ((blurred > 1) == follows) continue;
        changed += 1;
        std.debug.print("\n[older project, {t}] blur changes the picture by {d:.2} of 255\n", .{ mover, blurred });
    }
    try std.testing.expectEqual(@as(usize, 0), changed);
}

test "an older project's TAA looks for nothing without a surface" {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(.body, .{ .taa = true });
    defer scene.deinit();
    scene.settings = .{};
    const sprite = try scene.world.createNamedEntity("Sprite");
    try scene.world.setComponent(sprite, Transform, .{ .position = math.vec3(0, 0, 1) });
    try scene.world.setComponent(sprite, components.Sprite, .{});
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    for (0..3) |_| {
        allocator.free(try scene.draw(&renderer, device, scene.camera()));
        try scene.step();
    }
    try std.testing.expect(renderer.layer_change == null);
    try std.testing.expect(renderer.velocity == null);
}
