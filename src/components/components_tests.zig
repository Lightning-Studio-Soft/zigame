/// Tests for built-in components.
const std = @import("std");
const components = @import("mod.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

test "registerBuiltins succeeds" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try components.registerBuiltins(&reg);
    try std.testing.expectEqual(@as(usize, 100), reg.count());
}

test "MeshRenderer get/set mesh" {
    var mr = components.MeshRenderer{};
    mr.setMesh("cube");
    try std.testing.expectEqualStrings("cube", mr.getMesh());
}

test "MeshRenderer get/set material" {
    var mr = components.MeshRenderer{};
    mr.setMaterial("default_pbr");
    try std.testing.expectEqualStrings("default_pbr", mr.getMaterial());
}

test "CameraComponent defaults" {
    const cam = components.CameraComponent{};
    try std.testing.expectEqual(components.ProjectionMode.perspective, cam.mode);
    try std.testing.expectEqual(@as(f32, 60.0), cam.fov);
    try std.testing.expect(cam.active);
}

test "LightComponent defaults" {
    const light = components.LightComponent{};
    try std.testing.expectEqual(components.LightKind.directional, light.kind);
    try std.testing.expectEqual(@as(f32, 1.0), light.intensity);
    try std.testing.expect(light.cast_shadows);
}

test "Tag init and slice" {
    const tag = components.Tag.init("player");
    try std.testing.expectEqualStrings("player", tag.slice());
}

test "ScriptComponent path" {
    var sc = components.ScriptComponent{};
    sc.setPath("scripts/player.lua");
    try std.testing.expectEqualStrings("scripts/player.lua", sc.getPath());
    try std.testing.expect(sc.enabled);
}

test "transform_meta has correct fields" {
    try std.testing.expectEqualStrings("Transform", components.transform_meta.name);
    try std.testing.expectEqual(@as(usize, 3), components.transform_meta.fields.len);
}

test "all metas have valid type_ids, layouts and defaults" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try components.registerBuiltins(&reg);

    for (reg.allMetas()) |m| {
        try std.testing.expect(m.type_id != 0);
        try std.testing.expect(m.size > 0);
        // Every component exposes SOMETHING: fields, row tables, or both
        // (`Variables` is only a row table).
        try std.testing.expect(m.fields.len > 0 or m.rows.len > 0);
        try std.testing.expectEqual(m.size, m.default_bytes.?.len);
        for (m.rows) |table| {
            try std.testing.expect(table.stride > 0);
            try std.testing.expect(table.capacity > 0);
            try std.testing.expect(table.fields.len > 0);
            try std.testing.expect(table.offset + table.stride * table.capacity <= m.size);
            try std.testing.expect(table.count_offset < m.size);
            try std.testing.expectEqual(table.stride, table.default_row.len);
            for (table.fields) |field| {
                try std.testing.expect(field.size > 0);
                try std.testing.expect(field.offset + field.size <= table.stride);
            }
        }
        for (m.fields) |field| {
            try std.testing.expect(field.size > 0);
            try std.testing.expect(field.offset + field.size <= m.size);
            switch (field.field_type) {
                .string => try std.testing.expect(field.capacity == field.size),
                .enum_field => try std.testing.expect(field.enum_names.len > 0),
                .vec2, .vec3, .vec4, .color => try std.testing.expectEqual(@as(usize, 16), field.size),
                else => {},
            }
        }
    }
}

test "builtin field names are unique per component" {
    for (components.builtin_metas) |m| {
        for (m.fields, 0..) |field, index| {
            for (m.fields[index + 1 ..]) |other| {
                try std.testing.expect(!std.mem.eql(u8, field.name, other.name));
            }
        }
    }
}

test "isPrimitiveMesh" {
    try std.testing.expect(components.mesh_renderer_mod.isPrimitiveMesh("cube"));
    try std.testing.expect(components.mesh_renderer_mod.isPrimitiveMesh("torus"));
    try std.testing.expect(!components.mesh_renderer_mod.isPrimitiveMesh("Cube"));
    try std.testing.expect(!components.mesh_renderer_mod.isPrimitiveMesh(""));
}
