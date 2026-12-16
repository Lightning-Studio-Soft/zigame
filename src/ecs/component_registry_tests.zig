/// Tests for component_registry.zig
const std = @import("std");
const registry_mod = @import("component_registry.zig");

const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = registry_mod.ComponentMeta;
const FieldDescriptor = registry_mod.FieldDescriptor;
const typeId = registry_mod.typeId;

const Position = struct { x: f32, y: f32, z: f32 };
const Velocity = struct { vx: f32, vy: f32, vz: f32 };
const Health = struct { current: i32, max: i32 };

const pos_fields = [_]FieldDescriptor{
    .{ .name = "x", .display_name = "X", .field_type = .float, .offset = 0, .size = 4 },
    .{ .name = "y", .display_name = "Y", .field_type = .float, .offset = 4, .size = 4 },
    .{ .name = "z", .display_name = "Z", .field_type = .float, .offset = 8, .size = 4 },
};

const vel_fields = [_]FieldDescriptor{
    .{ .name = "vx", .display_name = "VX", .field_type = .float, .offset = 0, .size = 4 },
    .{ .name = "vy", .display_name = "VY", .field_type = .float, .offset = 4, .size = 4 },
    .{ .name = "vz", .display_name = "VZ", .field_type = .float, .offset = 8, .size = 4 },
};

const health_fields = [_]FieldDescriptor{
    .{ .name = "current", .display_name = "Current HP", .field_type = .int, .offset = 0, .size = 4, .min = 0, .max = 9999 },
    .{ .name = "max", .display_name = "Max HP", .field_type = .int, .offset = 4, .size = 4, .min = 1, .max = 9999 },
};

test "register and retrieve component" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerType(Position, .{
        .type_id = 0,
        .name = "Position",
        .category = "Transform",
        .size = 0,
        .alignment = 0,
        .fields = &pos_fields,
    });

    try std.testing.expectEqual(@as(usize, 1), reg.count());

    const meta = reg.getMeta(typeId(Position));
    try std.testing.expect(meta != null);
    try std.testing.expectEqualStrings("Position", meta.?.name);
    try std.testing.expectEqual(@as(usize, 3), meta.?.fields.len);
    try std.testing.expectEqual(@as(usize, @sizeOf(Position)), meta.?.size);
}

test "retrieve by name" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerType(Health, .{
        .type_id = 0,
        .name = "Health",
        .category = "Gameplay",
        .size = 0,
        .alignment = 0,
        .fields = &health_fields,
    });

    const meta = reg.getMetaByName("Health");
    try std.testing.expect(meta != null);
    try std.testing.expectEqualStrings("Health", meta.?.name);
    try std.testing.expectEqual(@as(usize, 2), meta.?.fields.len);
}

test "duplicate registration returns error" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerType(Position, .{
        .type_id = 0,
        .name = "Position",
        .size = 0,
        .alignment = 0,
        .fields = &pos_fields,
    });

    const result = reg.registerType(Position, .{
        .type_id = 0,
        .name = "Position",
        .size = 0,
        .alignment = 0,
        .fields = &pos_fields,
    });
    try std.testing.expectError(error.AlreadyRegistered, result);
}

test "multiple registrations and allMetas" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerType(Position, .{ .type_id = 0, .name = "Position", .category = "Transform", .size = 0, .alignment = 0, .fields = &pos_fields });
    try reg.registerType(Velocity, .{ .type_id = 0, .name = "Velocity", .category = "Physics", .size = 0, .alignment = 0, .fields = &vel_fields });
    try reg.registerType(Health, .{ .type_id = 0, .name = "Health", .category = "Gameplay", .size = 0, .alignment = 0, .fields = &health_fields });

    try std.testing.expectEqual(@as(usize, 3), reg.count());

    const all = reg.allMetas();
    try std.testing.expectEqual(@as(usize, 3), all.len);
}

test "getByCategory filters correctly" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerType(Position, .{ .type_id = 0, .name = "Position", .category = "Transform", .size = 0, .alignment = 0, .fields = &pos_fields });
    try reg.registerType(Velocity, .{ .type_id = 0, .name = "Velocity", .category = "Physics", .size = 0, .alignment = 0, .fields = &vel_fields });
    try reg.registerType(Health, .{ .type_id = 0, .name = "Health", .category = "Gameplay", .size = 0, .alignment = 0, .fields = &health_fields });

    var results: std.ArrayList([]const u8) = .empty;
    defer results.deinit(std.testing.allocator);

    try reg.getByCategory("Transform", &results);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("Position", results.items[0]);
}

test "unknown type returns null" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const meta = reg.getMeta(999999);
    try std.testing.expect(meta == null);

    const meta2 = reg.getMetaByName("NonExistent");
    try std.testing.expect(meta2 == null);
}

test "truncate drops every registration from an index on, by id and by name, and keeps the rest" {
    // What a native rebuild does (the rule (8)): the project's components
    // sit after the built-ins, so dropping them is a truncation, and the
    // same names can be registered again under new ids.
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.registerType(Position, .{ .type_id = 0, .name = "Position", .size = 0, .alignment = 0, .fields = &pos_fields });
    try reg.registerType(Velocity, .{ .type_id = 0, .name = "Velocity", .size = 0, .alignment = 0, .fields = &vel_fields });
    try reg.registerType(Health, .{ .type_id = 0, .name = "Health", .size = 0, .alignment = 0, .fields = &health_fields });

    reg.truncate(1);
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.getMetaByName("Position") != null);
    try std.testing.expect(reg.getMetaByName("Velocity") == null);
    try std.testing.expect(reg.getMeta(typeId(Health)) == null);

    // The dropped names are free again, under another id.
    try reg.register(.{ .type_id = 42, .name = "Velocity", .size = 12, .alignment = 4, .fields = &vel_fields });
    try std.testing.expectEqual(@as(u64, 42), reg.getMetaByName("Velocity").?.type_id);
    try std.testing.expectEqual(@as(usize, 2), reg.count());

    // Past the end, or at it, is nothing to drop.
    reg.truncate(5);
    reg.truncate(2);
    try std.testing.expectEqual(@as(usize, 2), reg.count());
}
