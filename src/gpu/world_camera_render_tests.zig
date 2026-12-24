//! **A film's camera on a device** (docs/STORY.md → "The picture"): the first
//! frame after a cut has nothing of the shot before it in it, and a shot's focus
//! leaves every colour of the game as it is.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Lens = @import("../story/film_lens.zig").Lens;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const width: u32 = 320;
const height: u32 = 240;

/// A lit cube at the origin, and the camera of a film four metres before it.
const Set = struct {
    world: World,
    film: Entity,

    fn init(post: ?components.PostProcess) !Set {
        var world = World.init(allocator);
        errdefer world.deinit();
        const cube = try world.createNamedEntity("Cube");
        try world.setComponent(cube, components.Transform, .{});
        var mesh: components.MeshRenderer = .{ .cast_shadows = false };
        mesh.setMesh("cube");
        try world.setComponent(cube, components.MeshRenderer, mesh);
        try world.setComponent(cube, components.MaterialComponent, .{ .base_color = .{ 0.7, 0.4, 0.2, 1 } });
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, components.Transform, .{});
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2 });
        const film = try world.createNamedEntity("Film");
        try world.setComponent(film, components.Timeline, .{});
        try world.setComponent(film, components.CameraComponent, .{ .active = true, .priority = 100, .fov = 50 });
        try world.setComponent(film, Lens, .{ .film = 1, .before = 50 });
        if (post) |settings| try world.setComponent(film, components.PostProcess, settings);
        var set: Set = .{ .world = world, .film = film };
        try set.stand(0);
        return set;
    }

    fn deinit(self: *Set) void {
        self.world.deinit();
    }

    fn stand(self: *Set, across: f32) !void {
        try self.world.setComponent(self.film, components.Transform, .{ .position = math.vec3(across, 0, 4) });
    }

    fn lens(self: *Set) *Lens {
        return self.world.getComponentMut(self.film, Lens).?;
    }

    fn frame(self: *Set, renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice) ![]u8 {
        var camera = world_renderer.gameCamera(&self.world);
        return headless.renderToPixels(allocator, renderer, device.instance, &self.world, camera.camera(), width, height, 0, null);
    }
};

/// How far apart two pictures are, at the pixel where they are furthest.
fn furthest(first: []const u8, second: []const u8) u8 {
    var most: u8 = 0;
    for (first, second) |one, other| most = @max(most, @max(one, other) - @min(one, other));
    return most;
}

test "the first frame after a cut is not smeared from the shot before, as one the camera travelled to is" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var set = try Set.init(.{ .motion_blur = 1 });
    defer set.deinit();
    const sharp = blk: {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        break :blk try set.frame(&renderer, device);
    };
    defer allocator.free(sharp);
    var differences: [2]u8 = undefined;
    for (&differences, [_]u32{ 1, 0 }) |*difference, cuts| {
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        try set.stand(-0.6);
        allocator.free(try set.frame(&renderer, device));
        try set.stand(0);
        set.lens().cuts += cuts;
        const second = try set.frame(&renderer, device);
        defer allocator.free(second);
        difference.* = furthest(sharp, second);
    }
    std.debug.print("a film's cut with motion blur: the furthest pixel is {d} from a still frame's; {d} where the camera travelled\n", .{ differences[0], differences[1] });
    try std.testing.expectEqual(@as(u8, 0), differences[0]);
    try std.testing.expect(differences[1] > 40);
}

test "after a cut nothing of the shot before is left in the picture, with temporal anti-aliasing on" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var set = try Set.init(.{ .taa = true });
    defer set.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // A picture with nothing in it, then the cube: were the two mixed, the cube
    // would be see-through, or its edge a mixture for some frames.
    try set.stand(50);
    for (0..4) |_| allocator.free(try set.frame(&renderer, device));
    try set.stand(0);
    set.lens().cuts += 1;
    const second = try set.frame(&renderer, device);
    defer allocator.free(second);
    // The frame that has no history at all, jittered as this one is.
    var alone = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer alone.deinit();
    alone.view_frame = 4;
    const first = try set.frame(&alone, device);
    defer allocator.free(first);
    try std.testing.expectEqual(@as(u8, 0), furthest(first, second));
}

test "a shot with a focus has every colour of the picture without one" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var set = try Set.init(null);
    defer set.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const without = try set.frame(&renderer, device);
    defer allocator.free(without);
    set.lens().* = .{ .film = 1, .before = 50, .focus = 4, .blur = 1 };
    const with = try set.frame(&renderer, device);
    defer allocator.free(with);
    // The face of the cube, which is sharp, and the empty corners.
    var most: u8 = 0;
    for ([_][2]usize{ .{ 160, 120 }, .{ 140, 100 }, .{ 180, 140 }, .{ 8, 8 }, .{ 311, 231 } }) |place| {
        const at = (place[1] * width + place[0]) * 4;
        most = @max(most, furthest(without[at..][0..3], with[at..][0..3]));
    }
    std.debug.print("a shot's focus: the furthest colour is {d} of 255 from the picture without\n", .{most});
    try std.testing.expect(most <= 1);
    // It is no black picture that is compared.
    const middle = (120 * width + 160) * 4;
    try std.testing.expect(with[middle] > 60 and with[middle] > with[middle + 2] + 30);
}
