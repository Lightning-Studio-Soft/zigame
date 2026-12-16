/// Tests for component_meta.zig
const std = @import("std");
const meta = @import("component_meta.zig");

const FieldType = meta.FieldType;
const FieldDescriptor = meta.FieldDescriptor;
const ComponentMeta = meta.ComponentMeta;
const typeId = meta.typeId;

const TestComponent = struct {
    x: f32,
    y: f32,
    z: f32,
};

const AnotherComponent = struct {
    value: i32,
};

test "typeId produces stable hash" {
    const id1 = typeId(TestComponent);
    const id2 = typeId(TestComponent);
    try std.testing.expectEqual(id1, id2);
}

test "typeId produces different hashes for different types" {
    const id1 = typeId(TestComponent);
    const id2 = typeId(AnotherComponent);
    try std.testing.expect(id1 != id2);
}

test "FieldDescriptor defaults" {
    const field = FieldDescriptor{
        .name = "position",
        .field_type = .vec3,
    };
    try std.testing.expectEqualStrings("position", field.name);
    try std.testing.expectEqual(FieldType.vec3, field.field_type);
    try std.testing.expectEqual(@as(f32, 0.1), field.speed);
    try std.testing.expectEqualStrings("", field.tooltip);
}

test "ComponentMeta construction" {
    const fields = [_]FieldDescriptor{
        .{ .name = "x", .field_type = .float, .offset = 0, .size = 4 },
        .{ .name = "y", .field_type = .float, .offset = 4, .size = 4 },
        .{ .name = "z", .field_type = .float, .offset = 8, .size = 4 },
    };
    const m = ComponentMeta{
        .type_id = typeId(TestComponent),
        .name = "TestComponent",
        .size = @sizeOf(TestComponent),
        .alignment = @alignOf(TestComponent),
        .fields = &fields,
    };
    try std.testing.expectEqualStrings("TestComponent", m.name);
    try std.testing.expectEqual(@as(usize, 3), m.fields.len);
    try std.testing.expectEqual(@as(usize, 12), m.size);
}

test "FieldType enum values" {
    // Ensure all expected variants exist
    const types = [_]FieldType{ .float, .int, .bool, .vec2, .vec3, .vec4, .color, .string, .enum_field, .entity };
    try std.testing.expectEqual(@as(usize, 10), types.len);
}

// ─── describe ───────────────────────────────────────────────────────────────

const Mode = enum(u8) { off = 0, on = 1 };

const Described = struct {
    speed: f32 = 3.0,
    hits: u16 = 9,
    visible: bool = false,
    origin: @Vector(4, f32) = .{ 1, 2, 3, 0 },
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    mode: Mode = .on,
    owner: u32 = 4,
};

const described_specs = [_]FieldDescriptor{
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0, .max = 10 },
    .{ .name = "hits", .field_type = .int },
    .{ .name = "visible", .field_type = .bool },
    .{ .name = "origin", .field_type = .vec3 },
    .{ .name = "name", .field_type = .string, .len_field = "name_len" },
    .{ .name = "mode", .field_type = .enum_field },
    .{ .name = "owner", .field_type = .entity },
};

const described = meta.describe(Described, .{ .name = "Described", .category = "Test", .description = "d" }, &described_specs);

test "describe fills offsets and sizes from the struct" {
    try std.testing.expectEqual(typeId(Described), described.type_id);
    try std.testing.expectEqual(@sizeOf(Described), described.size);
    try std.testing.expectEqual(@alignOf(Described), described.alignment);
    try std.testing.expectEqual(@as(usize, 7), described.fields.len);

    const speed = described.field("speed").?;
    try std.testing.expectEqual(@offsetOf(Described, "speed"), speed.offset);
    try std.testing.expectEqual(@as(usize, 4), speed.size);
    try std.testing.expectEqual(@as(f64, 10), speed.max);

    const hits = described.field("hits").?;
    try std.testing.expectEqual(@as(usize, 2), hits.size);
    try std.testing.expect(!hits.signed);

    const origin = described.field("origin").?;
    try std.testing.expectEqual(@offsetOf(Described, "origin"), origin.offset);
    try std.testing.expectEqual(@as(usize, 16), origin.size);
}

test "describe resolves string capacity and length offset" {
    const name = described.field("name").?;
    try std.testing.expectEqual(@as(usize, 16), name.capacity);
    try std.testing.expectEqual(@as(?usize, @offsetOf(Described, "name_len")), name.len_offset);
    try std.testing.expectEqualStrings("name_len", name.len_field.?);
}

test "describe fills enum names from the enum" {
    const mode = described.field("mode").?;
    try std.testing.expectEqual(@as(usize, 2), mode.enum_names.len);
    try std.testing.expectEqualStrings("off", mode.enum_names[0]);
    try std.testing.expectEqualStrings("on", mode.enum_names[1]);
    try std.testing.expectEqual(@as(usize, 1), mode.size);
}

test "describe captures default bytes of T{}" {
    const defaults = described.default_bytes.?;
    try std.testing.expectEqual(@sizeOf(Described), defaults.len);
    const instance: *const Described = @ptrCast(@alignCast(defaults.ptr));
    try std.testing.expectEqual(@as(f32, 3.0), instance.speed);
    try std.testing.expectEqual(@as(u16, 9), instance.hits);
    try std.testing.expectEqual(Mode.on, instance.mode);
}

test "field lookup by name" {
    try std.testing.expect(described.field("owner") != null);
    try std.testing.expect(described.field("nope") == null);
}

test "FieldType lanes" {
    try std.testing.expectEqual(@as(usize, 2), FieldType.vec2.lanes());
    try std.testing.expectEqual(@as(usize, 3), FieldType.vec3.lanes());
    try std.testing.expectEqual(@as(usize, 4), FieldType.vec4.lanes());
    try std.testing.expectEqual(@as(usize, 4), FieldType.color.lanes());
    try std.testing.expectEqual(@as(usize, 0), FieldType.string.lanes());
    try std.testing.expect(FieldType.color.isVector());
    try std.testing.expect(!FieldType.int.isVector());
}
