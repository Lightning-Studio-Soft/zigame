//! Who has a shadow in a scene that sets no number (`lamp_count.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const lamp_count = @import("lamp_count.zig");
const World = @import("../ecs/world.zig").World;

const expectEqual = std.testing.expectEqual;

/// What a scene with so many lamps and spots asks for, and effects that throw `thrown` more.
fn asked(environment: ?components.Environment, lamps: usize, spots: usize, thrown: usize) !lamp_count.Asked {
    var world: World = .init(std.testing.allocator);
    defer world.deinit();
    if (environment) |value| try world.setComponent(try world.createEntity(), components.Environment, value);
    // A sun, and a lamp that casts no shadow, are none of them.
    try world.setComponent(try world.createEntity(), components.LightComponent, .{});
    try world.setComponent(try world.createEntity(), components.LightComponent, .{ .kind = .point, .cast_shadows = false });
    // Every second one is switched off.
    for (0..lamps) |index| try world.setComponent(try world.createEntity(), components.LightComponent, .{ .kind = .point, .intensity = @floatFromInt(index % 2) });
    for (0..spots) |index| try world.setComponent(try world.createEntity(), components.LightComponent, .{ .kind = .spot, .intensity = @floatFromInt(index % 2) });
    try expectEqual(lamps + spots, lamp_count.Held.of(&world).all());
    return .of(&world, thrown);
}

test "lamp_count: more than eight of a kind get their shadow by themselves where light bounces" {
    const bounces = components.Environment{ .bounced_light = .medium };
    for ([_][4]usize{ .{ 0, 0, 0, 0 }, .{ 8, 0, 0, 0 }, .{ 8, 8, 0, 0 }, .{ 9, 0, 0, 16 }, .{ 0, 9, 0, 16 }, .{ 9, 8, 0, 16 }, .{ 40, 3, 0, 16 }, .{ 7, 0, 1, 0 }, .{ 8, 0, 1, 16 }, .{ 0, 8, 1, 0 } }) |case| {
        errdefer std.debug.print("\n{d} lamps, {d} spots, {d} of effects\n", .{ case[0], case[1], case[2] });
        try expectEqual(lamp_count.Asked{ .lamps = @intCast(case[3]), .by_scene = true }, try asked(bounces, case[0], case[1], case[2]));
    }
    // Without bounced light, or without an Environment, nothing changes.
    try expectEqual(lamp_count.Asked{}, try asked(.{}, 40, 40, 1));
    try expectEqual(lamp_count.Asked{}, try asked(null, 40, 40, 1));
}

test "lamp_count: a number that is set wins, whatever the scene holds" {
    for ([_]u32{ 1, 4, 64 }) |set| for ([_]usize{ 2, 30 }) |lamps| for ([_]components.EnvironmentBouncedLight{ .off, .high }) |bounced| {
        try expectEqual(lamp_count.Asked{ .lamps = set }, try asked(.{ .bounced_light = bounced, .shadow_lights = set }, lamps, 0, 9));
    };
}
