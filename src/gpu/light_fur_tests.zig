//! A coat of fur has the light that has bounced, as the skin under it (docs/RENDERING.md → "Fur").
const std = @import("std");
const support = @import("trace_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Live = @import("light_follow_tests.zig").Live;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const width = 192;
const height = 128;

/// Two rooms without a window under a bright sky, a door between them, a lamp in one and a ball in the other, where the lamp doesn't
/// shine on it.
const Rooms = struct {
    live: *Live,
    ball: Entity,

    const grey = [3]f32{ 0.6, 0.6, 0.6 };

    fn init(quality: components.EnvironmentBouncedLight) !Rooms {
        const live = try Live.init();
        errdefer live.deinit();
        const plaster: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -0.2, -0.2, -0.2 }, .{ 8.4, 0, 5.2 }, plaster);
        _ = try live.build(.{ -0.2, 2.7, -0.2 }, .{ 8.4, 2.9, 5.2 }, plaster);
        _ = try live.build(.{ -0.2, 0, -0.2 }, .{ 0, 2.7, 5.2 }, plaster);
        _ = try live.build(.{ 8.2, 0, -0.2 }, .{ 8.4, 2.7, 5.2 }, plaster);
        _ = try live.build(.{ 0, 0, -0.2 }, .{ 8.2, 2.7, 0 }, plaster);
        _ = try live.build(.{ 0, 0, 5 }, .{ 8.2, 2.7, 5.2 }, plaster);
        _ = try live.build(.{ 4, 0, 0 }, .{ 4.2, 2.7, 2 }, plaster);
        _ = try live.build(.{ 4, 0, 3 }, .{ 4.2, 2.7, 5 }, plaster);
        _ = try live.build(.{ 4, 2.1, 2 }, .{ 4.2, 2.7, 3 }, plaster);
        const lamp = try live.lampAt(.{ 6.5, 2.2, 1 }, .{ 1, 1, 1 }, 6);
        try live.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 1, 1, 1 }, .intensity = 6, .range = 12, .cast_shadows = true });
        const ball = try live.stand("sphere", Transform.ident.translate(math.vec3(1.6, 1, 1.1)), .{ .base_color = grey ++ .{1}, .roughness = 0.95 });
        try live.daylightFrom(quality, 200);
        live.from = .lookingAt(math.vec3(3.4, 1.4, 4.2), math.vec3(1.6, 1, 1.1));
        live.from.fov_y = math.toRadians(24);
        return .{ .live = live, .ball = ball };
    }

    /// How bright the middle of the ball is, as light and not as a number on the screen.
    fn middle(picture: []const u8) f64 {
        var sum: f64 = 0;
        const side = height / 3;
        for ((height - side) / 2..(height + side) / 2) |row| for ((width - side) / 2..(width + side) / 2) |column| {
            for (picture[(row * width + column) * 4 ..][0..3]) |lane| sum += std.math.pow(f64, @as(f64, @floatFromInt(lane)) / 255, 2.2);
        };
        return sum / @as(f64, @floatFromInt(side * side * 3));
    }
};

/// Water all over the side of a coat that `eye` sees.
fn soak(world: *@import("../ecs/world.zig").World, entity: Entity, eye: math.Vec) !void {
    const surface = @import("../fur/surface.zig");
    var library = @import("../animation/library.zig").Library.init(allocator);
    defer library.deinit();
    var cache: surface.Cache = .{};
    defer cache.deinit(allocator);
    const middle = world.getComponent(entity, Transform).?.position;
    for (0..6) |_| {
        const coat = try cache.get(allocator, world, &library, entity, 0);
        const hit = coat.raycast(surface.Ray.init(eye, middle - eye), 20) orelse return error.NoContact;
        _ = try @import("../fur/stroke.zig").apply(world, entity, coat, hit, .{ .tool = .wet, .radius = 3 });
    }
}

test "light_fur: a coat in a closed room has the light of that room and not the sky's, dry and soaked" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        const rooms: Rooms = try .init(quality);
        const live = rooms.live;
        defer live.deinit();
        try live.frames(300);
        const bare = try live.shown();
        defer allocator.free(bare);
        try live.world.setComponent(rooms.ball, components.Fur, .{ .length = 0.03, .root_tint = Rooms.grey ++ .{1}, .tip_tint = Rooms.grey ++ .{1} });
        try live.frames(60);
        const coated = try live.shown();
        defer allocator.free(coated);
        try testing.expect(live.renderer.fur_draws.items.len == 1);
        // The water on a lock is a mirror. What is around it here is the room, and the bright sky outside is not seen.
        try soak(&live.world, rooms.ball, live.from.pos);
        try live.frames(60);
        const soaked = try live.shown();
        defer allocator.free(soaked);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "fur-{t}", .{quality}), width, height, &.{ bare, coated, soaked });
        const skin, const coat, const wet = .{ Rooms.middle(bare), Rooms.middle(coated), Rooms.middle(soaked) };
        const said = "a coat in a closed room, {t}: {d:.4}, soaked {d:.4}, its skin {d:.4}\n";
        lab.say(said, .{ quality, coat, wet, skin });
        if (coat > skin * 0.4 and coat < skin * 1.3 and wet > coat * 0.1 and wet < coat) continue;
        std.debug.print(said, .{ quality, coat, wet, skin });
        good = false;
    }
    try testing.expect(good);
}
