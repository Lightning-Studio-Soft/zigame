//! Tests for the JSON Schema export.
const std = @import("std");
const schema = @import("schema.zig");
const components = @import("../components/mod.zig");
const registry_mod = @import("../ecs/component_registry.zig");

const Value = std.json.Value;

fn builtinRegistry() !registry_mod.ComponentRegistry {
    var registry = registry_mod.ComponentRegistry.init(std.testing.allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

fn getPath(root: Value, path: []const []const u8) ?Value {
    var current = root;
    for (path) |key| {
        current = switch (current) {
            .object => |object| object.get(key) orelse return null,
            else => return null,
        };
    }
    return current;
}

test "Transform schema: draft, id, properties with defaults, no extra keys" {
    const json = try schema.componentSchema(std.testing.allocator, &components.transform_meta);
    defer std.testing.allocator.free(json);

    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value;
    try std.testing.expectEqualStrings(schema.draft, getPath(root, &.{"$schema"}).?.string);
    try std.testing.expectEqualStrings("zigame://schema/Transform", getPath(root, &.{"$id"}).?.string);
    try std.testing.expectEqualStrings("Transform", getPath(root, &.{"title"}).?.string);
    try std.testing.expectEqualStrings("object", getPath(root, &.{"type"}).?.string);
    try std.testing.expect(!getPath(root, &.{"additionalProperties"}).?.bool);

    const position = getPath(root, &.{ "properties", "position" }).?;
    try std.testing.expectEqualStrings("array", getPath(position, &.{"type"}).?.string);
    try std.testing.expectEqual(@as(i64, 3), getPath(position, &.{"minItems"}).?.integer);
    try std.testing.expectEqual(@as(i64, 3), getPath(position, &.{"maxItems"}).?.integer);
    try std.testing.expectEqual(@as(usize, 3), getPath(position, &.{"default"}).?.array.items.len);

    const rotation_default = getPath(root, &.{ "properties", "rotation", "default" }).?.array.items;
    try std.testing.expectEqual(@as(usize, 4), rotation_default.len);
    try std.testing.expectEqual(@as(i64, 1), rotation_default[3].integer);
    try std.testing.expectEqualStrings("Rotation", getPath(root, &.{ "properties", "rotation", "title" }).?.string);
    try std.testing.expect(getPath(root, &.{ "properties", "rotation", "description" }) != null);
    try std.testing.expectEqual(@as(usize, 3), getPath(root, &.{"properties"}).?.object.count());
}

test "field kinds: number bounds, enum variants, string length, integer, boolean, color" {
    const camera_json = try schema.componentSchema(std.testing.allocator, &components.camera_meta);
    defer std.testing.allocator.free(camera_json);
    var camera = try std.json.parseFromSlice(Value, std.testing.allocator, camera_json, .{});
    defer camera.deinit();

    const fov = getPath(camera.value, &.{ "properties", "fov" }).?;
    try std.testing.expectEqualStrings("number", getPath(fov, &.{"type"}).?.string);
    try std.testing.expectEqual(@as(i64, 1), getPath(fov, &.{"minimum"}).?.integer);
    try std.testing.expectEqual(@as(i64, 179), getPath(fov, &.{"maximum"}).?.integer);
    try std.testing.expectEqual(@as(i64, 60), getPath(fov, &.{"default"}).?.integer);

    const mode = getPath(camera.value, &.{ "properties", "mode" }).?;
    const variants = getPath(mode, &.{"enum"}).?.array.items;
    try std.testing.expectEqual(@as(usize, 2), variants.len);
    try std.testing.expectEqualStrings("perspective", variants[0].string);
    try std.testing.expectEqualStrings("perspective", getPath(mode, &.{"default"}).?.string);

    const priority = getPath(camera.value, &.{ "properties", "priority" }).?;
    try std.testing.expectEqualStrings("integer", getPath(priority, &.{"type"}).?.string);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i32)), getPath(priority, &.{"minimum"}).?.integer);
    try std.testing.expectEqualStrings("boolean", getPath(camera.value, &.{ "properties", "active", "type" }).?.string);

    const renderer_json = try schema.componentSchema(std.testing.allocator, &components.mesh_renderer_meta);
    defer std.testing.allocator.free(renderer_json);
    var renderer = try std.json.parseFromSlice(Value, std.testing.allocator, renderer_json, .{});
    defer renderer.deinit();
    try std.testing.expectEqualStrings("string", getPath(renderer.value, &.{ "properties", "mesh", "type" }).?.string);
    try std.testing.expectEqual(@as(i64, 127), getPath(renderer.value, &.{ "properties", "mesh", "maxLength" }).?.integer);

    const light_json = try schema.componentSchema(std.testing.allocator, &components.light_meta);
    defer std.testing.allocator.free(light_json);
    var light = try std.json.parseFromSlice(Value, std.testing.allocator, light_json, .{});
    defer light.deinit();
    try std.testing.expectEqual(@as(i64, 3), getPath(light.value, &.{ "properties", "color", "minItems" }).?.integer);
    try std.testing.expectEqual(@as(i64, 4), getPath(light.value, &.{ "properties", "color", "maxItems" }).?.integer);
}

test "scene schema references every registered component" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const json = try schema.sceneSchema(std.testing.allocator, &registry);
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value;

    try std.testing.expectEqualStrings("zigame://schema/scene", getPath(root, &.{"$id"}).?.string);
    try std.testing.expectEqual(@as(i64, 1), getPath(root, &.{ "properties", "zigame_scene", "const" }).?.integer);
    try std.testing.expectEqualStrings("#/$defs/entity", getPath(root, &.{ "properties", "entities", "items", "$ref" }).?.string);

    const defs = getPath(root, &.{ "$defs", "components" }).?.object;
    const props = getPath(root, &.{ "$defs", "entity", "properties", "components", "properties" }).?.object;
    try std.testing.expectEqual(registry.count(), defs.count());
    try std.testing.expectEqual(registry.count(), props.count());
    for (registry.allMetas()) |meta| {
        try std.testing.expect(defs.get(meta.name) != null);
        const ref = getPath(props.get(meta.name).?, &.{"$ref"}).?.string;
        try std.testing.expect(std.mem.endsWith(u8, ref, meta.name));
    }
    try std.testing.expect(getPath(root, &.{ "$defs", "components", "Spinner", "properties", "degrees_per_second" }) != null);
}

test "scene schema accepts the sibling-order lists the serializer writes" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const json = try schema.sceneSchema(std.testing.allocator, &registry);
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value;
    // Both objects are `additionalProperties: false`, so a key the schema does
    // not name is a red squiggle in every editor that reads it.
    try std.testing.expectEqualStrings("array", getPath(root, &.{ "properties", "roots", "type" }).?.string);
    try std.testing.expectEqualStrings("integer", getPath(root, &.{ "properties", "roots", "items", "type" }).?.string);
    try std.testing.expectEqual(true, getPath(root, &.{ "properties", "roots", "uniqueItems" }).?.bool);
    const children = getPath(root, &.{ "$defs", "entity", "properties", "children" }).?;
    try std.testing.expectEqualStrings("array", getPath(children, &.{"type"}).?.string);
    try std.testing.expectEqual(@as(i64, 16), getPath(children, &.{"maxItems"}).?.integer);
}

test "exportAll writes the scene schema and one file per component" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const dir = try std.fs.path.join(std.testing.allocator, &.{ path_buffer[0..dir_len], "schema" });
    defer std.testing.allocator.free(dir);

    try schema.exportAll(std.testing.allocator, &registry, dir);

    const scene = try tmp.dir.readFileAlloc(std.testing.io, "schema/scene.schema.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(scene);
    try std.testing.expect(std.mem.indexOf(u8, scene, "\"zigame_scene\"") != null);
    for (registry.allMetas()) |meta| {
        const name = try std.fmt.allocPrint(std.testing.allocator, "schema/components/{s}.json", .{meta.name});
        defer std.testing.allocator.free(name);
        const text = try tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, meta.name) != null);
    }
}
