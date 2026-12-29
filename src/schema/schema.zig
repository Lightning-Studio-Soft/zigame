//! JSON Schema (draft 2020-12) generated from the Component Registry: one
//! document per component and one for the whole scene file. The agent reads
//! these (`get_schema`, `.zigame/schema/`) to learn field names, types, ranges
//! and defaults; the same descriptors drive the serializer, so the schema can
//! never drift from what the loader accepts.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const serialization = @import("../scene/serialization.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const blocking_io = @import("../util/blocking_io.zig");
const import_settings = @import("../assets/import_settings.zig");

pub const ComponentMeta = component_meta.ComponentMeta;
pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
const Stringify = std.json.Stringify;

/// The dialect every exported document declares.
pub const draft = "https://json-schema.org/draft/2020-12/schema";

/// `$id` prefix; component schemas are `zigame://schema/<Name>`.
pub const id_prefix = "zigame://schema/";

/// File name of the scene schema inside the export directory.
pub const scene_file_name = "scene.schema.json";

/// The schema of one component's fields object. Caller frees.
pub fn componentSchema(allocator: std.mem.Allocator, meta: *const ComponentMeta) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeComponentDocument(&jws, meta) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The schema of a whole scene file, with every registered component under
/// `$defs/components`. Caller frees.
pub fn sceneSchema(allocator: std.mem.Allocator, registry: *const ComponentRegistry) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeSceneDocument(&jws, registry) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Write `<dir>/scene.schema.json`, `<dir>/import-settings.schema.json` and
/// `<dir>/components/<Name>.json` for every registered component, creating the
/// directories.
pub fn exportAll(allocator: std.mem.Allocator, registry: *const ComponentRegistry, dir: []const u8) !void {
    const io = blocking_io.io();
    const components_dir = try std.fs.path.join(allocator, &.{ dir, "components" });
    defer allocator.free(components_dir);
    try std.Io.Dir.cwd().createDirPath(io, components_dir);

    const scene_json = try sceneSchema(allocator, registry);
    defer allocator.free(scene_json);
    const scene_path = try std.fs.path.join(allocator, &.{ dir, scene_file_name });
    defer allocator.free(scene_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scene_path, .data = scene_json });

    // The asset sidecar is not a component, but it is a file people and agents
    // write by hand, so it ships its schema in the same place (docs/ASSETS.md).
    const settings_path = try std.fs.path.join(allocator, &.{ dir, import_settings.schema_file_name });
    defer allocator.free(settings_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = settings_path, .data = import_settings.schema_json });

    const creature_path = try std.fs.path.join(allocator, &.{ dir, "creature.schema.json" });
    defer allocator.free(creature_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = creature_path, .data = @import("../creature/places.zig").schema });

    for (registry.allMetas()) |*meta| {
        const json = try componentSchema(allocator, meta);
        defer allocator.free(json);
        const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{meta.name});
        defer allocator.free(file_name);
        const path = try std.fs.path.join(allocator, &.{ components_dir, file_name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
    }
}

fn writeComponentDocument(jws: *Stringify, meta: *const ComponentMeta) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("$schema");
    try jws.write(draft);
    try jws.objectField("$id");
    try jws.print("\"{s}{s}\"", .{ id_prefix, meta.name });
    try writeComponentBody(jws, meta);
    try jws.endObject();
}

/// The members of a component's object schema (no surrounding braces), shared
/// by the standalone document and the scene `$defs`.
pub fn writeComponentBody(jws: *Stringify, meta: *const ComponentMeta) Stringify.Error!void {
    try jws.objectField("title");
    try jws.write(meta.name);
    if (meta.description.len != 0) {
        try jws.objectField("description");
        try jws.write(meta.description);
    }
    try jws.objectField("type");
    try jws.write("object");
    try jws.objectField("additionalProperties");
    try jws.write(false);
    try jws.objectField("properties");
    try jws.beginObject();
    for (meta.fields) |*descriptor| {
        try jws.objectField(descriptor.name);
        try writeFieldSchema(jws, descriptor, meta.default_bytes);
    }
    for (meta.rows) |*table| {
        try jws.objectField(table.name);
        try writeRowsSchema(jws, table);
    }
    try jws.endObject();
}

/// One row table's schema: an array of row objects, each described exactly like
/// a component is (`Reactions`, `Variables` — docs/PROJECT_FORMAT.md).
pub fn writeRowsSchema(jws: *Stringify, table: *const RowsDescriptor) Stringify.Error!void {
    try jws.beginObject();
    if (table.display_name.len != 0) {
        try jws.objectField("title");
        try jws.write(table.display_name);
    }
    if (table.tooltip.len != 0) {
        try jws.objectField("description");
        try jws.write(table.tooltip);
    }
    try jws.objectField("type");
    try jws.write("array");
    try jws.objectField("maxItems");
    try jws.write(table.capacity);
    try jws.objectField("items");
    if (table.numbers) {
        try writeFieldSchema(jws, &table.fields[0], table.default_row);
        return jws.endObject();
    }
    try jws.beginObject();
    try jws.objectField("title");
    try jws.write(table.row_name);
    try jws.objectField("type");
    try jws.write("object");
    try jws.objectField("additionalProperties");
    try jws.write(false);
    try jws.objectField("properties");
    try jws.beginObject();
    for (table.fields) |*descriptor| {
        try jws.objectField(descriptor.name);
        try writeFieldSchema(jws, descriptor, table.default_row);
    }
    try jws.endObject();
    try jws.endObject();
    try jws.endObject();
}

fn intBounds(descriptor: *const FieldDescriptor) struct { min: i64, max: i64 } {
    const bits: u6 = @intCast(@min(descriptor.size * 8, 63));
    if (descriptor.signed) {
        if (descriptor.size >= 8) return .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) };
        const half = @as(i64, 1) << (bits - 1);
        return .{ .min = -half, .max = half - 1 };
    }
    if (descriptor.size >= 8) return .{ .min = 0, .max = std.math.maxInt(i64) };
    return .{ .min = 0, .max = (@as(i64, 1) << bits) - 1 };
}

/// One field's schema: type, bounds, enum variants, title/description from the
/// descriptor, and the default read from `defaults` when available.
pub fn writeFieldSchema(jws: *Stringify, descriptor: *const FieldDescriptor, defaults: ?[]const u8) Stringify.Error!void {
    try jws.beginObject();
    if (descriptor.display_name.len != 0) {
        try jws.objectField("title");
        try jws.write(descriptor.display_name);
    }
    if (descriptor.tooltip.len != 0) {
        try jws.objectField("description");
        try jws.write(descriptor.tooltip);
    }
    switch (descriptor.field_type) {
        .float => {
            try jws.objectField("type");
            try jws.write("number");
            try writeBounds(jws, descriptor);
        },
        .int => {
            const bounds = intBounds(descriptor);
            try jws.objectField("type");
            try jws.write("integer");
            try jws.objectField("minimum");
            if (std.math.isFinite(descriptor.min)) try jws.print("{d}", .{descriptor.min}) else try jws.write(bounds.min);
            try jws.objectField("maximum");
            if (std.math.isFinite(descriptor.max)) try jws.print("{d}", .{descriptor.max}) else try jws.write(bounds.max);
        },
        .bool => {
            try jws.objectField("type");
            try jws.write("boolean");
        },
        .vec2, .vec3, .vec4, .color => {
            const lanes = descriptor.field_type.lanes();
            try jws.objectField("type");
            try jws.write("array");
            try jws.objectField("items");
            try jws.beginObject();
            try jws.objectField("type");
            try jws.write("number");
            if (descriptor.bounded_lanes) try writeBounds(jws, descriptor);
            try jws.endObject();
            try jws.objectField("minItems");
            try jws.write(if (descriptor.field_type == .color) @as(usize, 3) else lanes);
            try jws.objectField("maxItems");
            try jws.write(lanes);
        },
        .string => {
            try jws.objectField("type");
            try jws.write("string");
            try jws.objectField("maxLength");
            try jws.write(descriptor.capacity -| 1);
        },
        .enum_field => {
            try jws.objectField("type");
            try jws.write("string");
            try jws.objectField("enum");
            try jws.beginArray();
            for (descriptor.enum_names) |name| try jws.write(name);
            try jws.endArray();
        },
        .entity => {
            try jws.objectField("type");
            try jws.beginArray();
            try jws.write("integer");
            try jws.write("null");
            try jws.endArray();
            try jws.objectField("minimum");
            try jws.write(0);
            try jws.objectField("maximum");
            try jws.write(sparse_set.null_entity - 1);
        },
    }
    if (defaults) |bytes| {
        try jws.objectField("default");
        try serialization.writeField(jws, descriptor, bytes.ptr);
    }
    try jws.endObject();
}

fn writeBounds(jws: *Stringify, descriptor: *const FieldDescriptor) Stringify.Error!void {
    if (std.math.isFinite(descriptor.min)) {
        try jws.objectField("minimum");
        try jws.print("{d}", .{descriptor.min});
    }
    if (std.math.isFinite(descriptor.max)) {
        try jws.objectField("maximum");
        try jws.print("{d}", .{descriptor.max});
    }
}

fn writeSceneDocument(jws: *Stringify, registry: *const ComponentRegistry) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("$schema");
    try jws.write(draft);
    try jws.objectField("$id");
    try jws.write(id_prefix ++ "scene");
    try jws.objectField("title");
    try jws.write("zigame scene");
    try jws.objectField("description");
    try jws.write("A zigame scene file (scenes/*.json): entities with components. Entity ids are stable; parent refers to an id.");
    try jws.objectField("type");
    try jws.write("object");
    try jws.objectField("required");
    try jws.beginArray();
    try jws.write("zigame_scene");
    try jws.write("entities");
    try jws.endArray();
    try jws.objectField("additionalProperties");
    try jws.write(false);

    try jws.objectField("properties");
    try jws.beginObject();
    try jws.objectField("$schema");
    try jws.beginObject();
    try jws.objectField("type");
    try jws.write("string");
    try jws.endObject();
    try jws.objectField("zigame_scene");
    try jws.beginObject();
    try jws.objectField("description");
    try jws.write("Scene format version.");
    try jws.objectField("const");
    try jws.write(serialization.scene_version);
    try jws.endObject();
    try jws.objectField("roots");
    try writeIdListSchema(jws, "The scene roots in the scene tree's order, when it is not ascending id. Roots not listed follow by id.", null);
    try jws.objectField("entities");
    try jws.beginObject();
    try jws.objectField("type");
    try jws.write("array");
    try jws.objectField("items");
    try jws.beginObject();
    try jws.objectField("$ref");
    try jws.write("#/$defs/entity");
    try jws.endObject();
    try jws.endObject();
    try jws.endObject();

    try jws.objectField("$defs");
    try jws.beginObject();
    try jws.objectField("entity");
    try writeEntitySchema(jws, registry);
    try jws.objectField("components");
    try jws.beginObject();
    for (registry.allMetas()) |*meta| {
        try jws.objectField(meta.name);
        try jws.beginObject();
        try writeComponentBody(jws, meta);
        try jws.endObject();
    }
    try jws.endObject();
    try jws.endObject();
    try jws.endObject();
}

fn writeEntitySchema(jws: *Stringify, registry: *const ComponentRegistry) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("type");
    try jws.write("object");
    try jws.objectField("required");
    try jws.beginArray();
    try jws.write("id");
    try jws.endArray();
    try jws.objectField("additionalProperties");
    try jws.write(false);
    try jws.objectField("properties");
    try jws.beginObject();

    try jws.objectField("id");
    try jws.beginObject();
    try jws.objectField("description");
    try jws.write("Stable entity id, unique within the file; kept across save and load.");
    try jws.objectField("type");
    try jws.write("integer");
    try jws.objectField("minimum");
    try jws.write(0);
    try jws.objectField("maximum");
    try jws.write(serialization.max_entity_id);
    try jws.endObject();

    try jws.objectField("name");
    try jws.beginObject();
    try jws.objectField("type");
    try jws.beginArray();
    try jws.write("string");
    try jws.write("null");
    try jws.endArray();
    try jws.objectField("maxLength");
    try jws.write(world_mod.Name.max_len);
    try jws.endObject();

    try jws.objectField("parent");
    try jws.beginObject();
    try jws.objectField("description");
    try jws.write("id of the parent entity, or null.");
    try jws.objectField("type");
    try jws.beginArray();
    try jws.write("integer");
    try jws.write("null");
    try jws.endArray();
    try jws.objectField("minimum");
    try jws.write(0);
    try jws.endObject();

    try jws.objectField("children");
    try writeIdListSchema(jws, "This entity's children in the scene tree's order, when it is not the order of the file. Children not listed follow them.", world_mod.Children.max_children);

    try jws.objectField("components");
    try jws.beginObject();
    try jws.objectField("description");
    try jws.write("Component name -> fields. Omitted fields keep their defaults.");
    try jws.objectField("type");
    try jws.write("object");
    try jws.objectField("additionalProperties");
    try jws.write(false);
    try jws.objectField("properties");
    try jws.beginObject();
    for (registry.allMetas()) |*meta| {
        try jws.objectField(meta.name);
        try jws.beginObject();
        try jws.objectField("$ref");
        try jws.print("\"#/$defs/components/{s}\"", .{meta.name});
        try jws.endObject();
    }
    try jws.endObject();
    try jws.endObject();

    try jws.endObject();
    try jws.endObject();
}

/// A sibling-order list: unique entity ids (`roots`, an entity's `children`).
fn writeIdListSchema(jws: *Stringify, description: []const u8, max_items: ?usize) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("description");
    try jws.write(description);
    try jws.objectField("type");
    try jws.write("array");
    try jws.objectField("items");
    try jws.beginObject();
    try jws.objectField("type");
    try jws.write("integer");
    try jws.objectField("minimum");
    try jws.write(0);
    try jws.endObject();
    try jws.objectField("uniqueItems");
    try jws.write(true);
    if (max_items) |limit| {
        try jws.objectField("maxItems");
        try jws.write(limit);
    }
    try jws.endObject();
}

test {
    _ = @import("schema_tests.zig");
}
