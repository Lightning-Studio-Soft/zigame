const std = @import("std");
const remap = @import("entity_remap.zig");
const World = @import("../ecs/world.zig").World;
const Registry = @import("../ecs/component_registry.zig").ComponentRegistry;
const meta = @import("../ecs/component_meta.zig");
const allocator = std.testing.allocator;

const Row = struct { target: remap.Entity = 0, number: i32 = 0 };
const Links = struct { target: remap.Entity = 0, rows: [2]Row = @splat(.{}), count: u8 = 0 };
const links_meta = meta.describeWithRows(Links, .{ .name = "Links", .category = "Test" }, &.{
    .{ .name = "target", .field_type = .entity },
}, &.{.{ .name = "rows", .count_field = "count", .fields = &.{
    .{ .name = "target", .field_type = .entity }, .{ .name = "number", .field_type = .int },
} }});

test "entity remapping covers row references without rewriting unrelated numbers" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = Registry.init(allocator);
    defer registry.deinit();
    try registry.register(links_meta);
    const entity = try world.createEntity();
    try world.setComponent(entity, Links, .{ .target = 4, .rows = .{ .{ .target = 7, .number = 7 }, .{ .target = 99, .number = 4 } }, .count = 2 });
    var mapping = remap.Map.init(allocator);
    defer mapping.deinit();
    try mapping.put(4, 40);
    try mapping.put(7, 70);
    try remap.entity(&world, &registry, entity, &mapping, .keep);
    const result = world.getComponent(entity, Links).?;
    try std.testing.expectEqual(@as(remap.Entity, 40), result.target);
    try std.testing.expectEqual(@as(remap.Entity, 70), result.rows[0].target);
    try std.testing.expectEqual(@as(i32, 7), result.rows[0].number);
    try std.testing.expectEqual(@as(remap.Entity, 99), result.rows[1].target);
}
