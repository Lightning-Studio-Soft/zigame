//! Tests for `shown_shapes.zig`: what one machine alone sees is no part of the game.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const digest = @import("../harness/digest.zig");
const shown_shapes = @import("shown_shapes.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "shapes for the picture alone leave the digest as it is, those of the game do not" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(allocator);
    defer world.deinit();
    const head = try world.createNamedEntity("Head");
    try world.setComponent(head, components.BlendShapes, .{});
    const before = digest.worldDigest(&world, &registry);
    var shown = shown_shapes.ShownShapes{};
    for ([_]f32{ 0.25, 0.75 }) |weight| {
        try shown.worn.set("CheekFromTheLeft", weight);
        try world.setComponent(head, shown_shapes.ShownShapes, shown);
        try expectEqual(before, digest.worldDigest(&world, &registry));
        try expectEqual(weight, shown_shapes.of(&world, head).?.weight("CheekFromTheLeft"));
    }
    try world.getComponentMut(head, components.BlendShapes).?.set("Smile", 0.5);
    try expect(before != digest.worldDigest(&world, &registry));
}

test "a face taken back in time has the shapes it wore there" {
    var world = World.init(allocator);
    defer world.deinit();
    const head = try world.createNamedEntity("Head");
    var worn = components.BlendShapes{};
    for (0..200) |index| {
        var buffer: [16]u8 = undefined;
        try worn.set(try std.fmt.bufPrint(&buffer, "Shape{d:0>3}", .{index}), 0.5);
    }
    try world.setComponent(head, components.BlendShapes, worn);
    var then = try WorldSnapshot.capture(allocator, &world);
    defer then.deinit(allocator);
    world.getComponentMut(head, components.BlendShapes).?.clear();
    try then.restore(&world);
    try expectEqual(worn, world.getComponent(head, components.BlendShapes).?.*);
}
