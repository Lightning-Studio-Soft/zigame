//! Scene serialization — typed JSON generated from the Component Registry.
//! Every registered component is written and read generically
//! from its `FieldDescriptor`s; no component names its own JSON code, so adding a
//! component never touches this file.
//!
//! File shape (pretty-printed, keys in registry order, entities by ascending id,
//! so diffs stay readable):
//!
//! ```json
//! {
//!   "zigame_scene": 1,
//!   "entities": [
//!     {
//!       "id": 3,
//!       "name": "Ball",
//!       "parent": null,
//!       "components": {
//!         "Transform": { "position": [0, 1, 0], "rotation": [0, 0, 0, 1], "scale": [1, 1, 1] },
//!         "MeshRenderer": { "mesh": "sphere", "material": "", "visible": true, ... }
//!       }
//!     }
//!   ]
//! }
//! ```
//!
//! Value conventions (shared with `ops/api.zig`, the MCP tools and the JSON
//! Schema): `float`/`int` → number, `bool` → bool, `vec2`/`vec3`/`vec4`/`color`
//! → array of numbers (color is RGBA 0..1; three values get alpha 1), `string`
//! → string, `enum_field` → the variant name, `entity` → the id (or null for
//! "no entity"). Unknown keys are errors; omitted fields keep their current (or
//! default) value. Entity ids are kept across save/load; `parent` refers to an id.
//!
//! **Sibling order** (the scene tree's order, docs/PROJECT_FORMAT.md → "Sibling
//! order"). Without anything saying otherwise, a parent's children load in the
//! order the file lists them — ascending id, for a file this engine wrote — and
//! the scene roots are by ascending id. When the order is anything else the file
//! says so, compactly and only there: a `"children": [5, 3, 4]` on the parent's
//! entry, and a top-level `"roots": [2, 0, 1]`. A list may be partial (the
//! listed come first, the rest keep their order after them) but may not name an
//! entity that is not that parent's child, or not a root, or name one twice. So
//! a file nobody reordered is byte-for-byte what it always was.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const old_name = @import("../ecs/old_name.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const blocking_io = @import("../util/blocking_io.zig");
const formats = @import("../project/formats.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Stringify = std.json.Stringify;
pub const Value = std.json.Value;

/// The `"zigame_scene"` value this engine writes. An older one is brought to it
/// as it is read (`project/formats.zig`).
pub const scene_version: i64 = formats.released(.scene);

/// Largest scene file `loadScene` reads.
pub const max_scene_bytes: usize = 64 * 1024 * 1024;

/// **The largest entity id a file may name** (a scene, a prefab, a save).
/// Ids are dense in memory: creating entity N reserves every id below it (the
/// allocator's free list, the alive table), so before this bound a 40-byte
/// scene saying `"id": 4000000000` made the loader ask for 16 GiB before one
/// entity existed (found by the fuzz harness, docs/TESTING.md -> "Fuzzing").
/// A million is far past any world the engine can draw; a world that has
/// created more than that cannot be saved as it stands.
pub const max_entity_id: Entity = (1 << 20) - 1;

/// Typed failures of `worldFromJson` / `applyComponentJson`. The `Diag` passed to
/// the `*Diag` variants carries the message and, when known, the entity id,
/// component and field.
pub const LoadError = error{
    /// Not JSON, not an object, or the top-level keys are wrong.
    InvalidJson,
    /// `zigame_scene` is not a version this engine reads.
    UnsupportedVersion,
    /// An entity entry is malformed (missing/invalid id, name or keys).
    InvalidEntity,
    /// Two entities share an id.
    DuplicateEntity,
    /// `parent` names an id that is not in the file.
    UnknownParent,
    /// The parent chain loops back on itself.
    HierarchyCycle,
    /// A parent already has `Children.max_children`.
    TooManyChildren,
    /// A component name is not registered.
    UnknownComponent,
    /// A field name is not one of the component's descriptors.
    UnknownField,
    /// A field value has the wrong JSON type, is out of range, too long, or names
    /// an unknown enum variant.
    InvalidValue,
    OutOfMemory,
};

/// Where a load failed: a human-readable message plus the entity, component and
/// field it points at when those are known. Reset before each call.
pub const Diag = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,
    /// Entity id from the file, when the failure is inside an entity entry.
    entity: ?Entity = null,
    /// Registered component name (static lifetime), when known.
    component: ?[]const u8 = null,
    /// Field name (static lifetime), when known.
    field: ?[]const u8 = null,
    /// What a message calls a table's first row: 0, as JSON counts, or 1 for
    /// rows a script wrote.
    first_row: usize = 0,
    /// Set by whoever reads what a RUNNING world wrote (a save, a snapshot, an
    /// entity a host sends): a number past its field's range is held to it, where
    /// a person's file is refused. The engine's own clocks pass theirs: a looping
    /// clip's after an hour, or at once when it plays backwards.
    hold_range: bool = false,
    /// Set by whoever reads a file whose vectors keep to their fields' ranges as single
    /// numbers do. A scene's never had to, so an older one may hold any.
    vectors_in_range: bool = false,

    /// The message (empty when no failure was recorded).
    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Say why, in place of what was said.
    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // A message longer than the buffer is simply cut.
        writer.print(fmt, args) catch {};
        self.len = writer.buffered().len;
    }
};

// ─── Writing ────────────────────────────────────────────────────────────────

/// The whole world as pretty-printed scene JSON (trailing newline). Caller frees.
pub fn worldToJson(allocator: std.mem.Allocator, world: *const World, registry: *const ComponentRegistry) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeWorld(&jws, world, registry) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// One component's fields as a pretty-printed JSON object. Caller frees.
pub fn componentToJson(allocator: std.mem.Allocator, meta: *const ComponentMeta, ptr: [*]const u8) error{OutOfMemory}![]u8 {
    return componentToJsonWith(allocator, meta, ptr, &.{});
}

/// `componentToJson` including this instance's runtime fields (the caller gets
/// them from `registry.extraFields`).
pub fn componentToJsonWith(allocator: std.mem.Allocator, meta: *const ComponentMeta, ptr: [*]const u8, extra: []const FieldDescriptor) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeComponentWith(&jws, meta, ptr, extra) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Every component of `entity` as one JSON object keyed by component name
/// (`{"Transform": {...}, ...}`), pretty-printed. Caller frees.
pub fn entityComponentsToJson(allocator: std.mem.Allocator, world: *const World, registry: *const ComponentRegistry, entity: Entity) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeComponents(&jws, world, registry, entity) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Stream the scene document into an open `Stringify` (for embedding).
pub fn writeWorld(jws: *Stringify, world: *const World, registry: *const ComponentRegistry) Stringify.Error!void {
    try jws.beginObject();
    try formats.write(jws, .scene);
    // Only when somebody put the roots in an order that is not by id: a file
    // that never needed the list never grows one (see "Sibling order" above).
    if (!world.rootsAscending()) {
        try jws.objectField("roots");
        try writeIdList(jws, world.rootOrder());
    }
    try jws.objectField("entities");
    try jws.beginArray();
    var iter = world.entityIterator();
    while (iter.next()) |entity| try writeEntity(jws, world, registry, entity);
    try jws.endArray();
    try jws.endObject();
}

/// Stream one entity entry (`id`, `name`, `parent`, `children` when its
/// children are not in id order, `components`).
pub fn writeEntity(jws: *Stringify, world: *const World, registry: *const ComponentRegistry, entity: Entity) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("id");
    try jws.write(entity);
    try jws.objectField("name");
    try writeText(jws, world.getName(entity));
    try jws.objectField("parent");
    try jws.write(world.getParent(entity));
    const children = world.getChildren(entity) orelse &[_]Entity{};
    if (!world_mod.isAscending(children)) {
        try jws.objectField("children");
        try writeIdList(jws, children);
    }
    try jws.objectField("components");
    try writeComponentsAs(jws, world, registry, entity, .file);
    try jws.endObject();
}

/// **A string field or a name, always as a JSON string** (or `null`). Bytes
/// that are not UTF-8 — a script's `string.char(255)`, a name cut inside a
/// character by `Name.max_len` — are written as `?`, one for one, so the text
/// still fits its field and the file still loads. `jws.write` would write
/// them as an ARRAY of numbers, which no string field accepts: the engine
/// could not read back its own save (found by the fuzz harness's property
/// test, docs/TESTING.md -> "Fuzzing").
pub fn writeText(jws: *Stringify, text: ?[]const u8) Stringify.Error!void {
    const bytes = text orelse return jws.write(null);
    if (std.unicode.utf8ValidateSlice(bytes)) return jws.write(bytes);
    try jws.beginWriteRaw();
    try jws.writer.writeByte('"');
    var at: usize = 0;
    var valid_from: usize = 0;
    while (at < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[at]) catch 0;
        const whole = length != 0 and at + length <= bytes.len and
            (if (std.unicode.utf8Decode(bytes[at..][0..length])) |_| true else |_| false);
        if (whole) {
            at += length;
            continue;
        }
        try Stringify.encodeJsonStringChars(bytes[valid_from..at], jws.options, jws.writer);
        try jws.writer.writeByte('?');
        at += 1;
        valid_from = at;
    }
    try Stringify.encodeJsonStringChars(bytes[valid_from..], jws.options, jws.writer);
    try jws.writer.writeByte('"');
    jws.endWriteRaw();
}

/// An id list on one line (`[5, 3, 4]`), the way vectors are written, so a
/// reorder is a one-line diff.
fn writeIdList(jws: *Stringify, ids: []const Entity) Stringify.Error!void {
    try jws.beginWriteRaw();
    try jws.writer.writeByte('[');
    for (ids, 0..) |id, index| {
        if (index != 0) try jws.writer.writeAll(", ");
        try jws.writer.print("{d}", .{id});
    }
    try jws.writer.writeByte(']');
    jws.endWriteRaw();
}

/// Stream `{"Name": {fields}, ...}` for every registered component the entity has,
/// in registry order. A component with runtime fields (a `Script` and what its
/// file declares) writes those after its own, so the scene file holds the
/// values and the script never does.
pub fn writeComponents(jws: *Stringify, world: *const World, registry: *const ComponentRegistry, entity: Entity) Stringify.Error!void {
    return writeComponentsAs(jws, world, registry, entity, .every);
}

/// **Which fields a writer writes.** A file (a scene, a screen, a prefab) is
/// read into components that start from their defaults, so it leaves out a
/// field marked `omit_default` while that field holds its default: a field
/// added after 1.0.0 never appears in an old scene the person did not change.
/// Everything else writes every field: a save is applied onto the live world
/// as a partial update, where a missing key would keep the live value, and
/// `get_entity` shows the whole component. A **spawn** on the wire is read
/// into a component made new, like a file, and is kept by nobody: it says only
/// what is not at its default (`changed`), marked or not.
pub const Fields = enum {
    every,
    file,
    changed,

    /// Whether a value at its default is left out: `marked` is the field's or
    /// the table's `omit_default`.
    fn leavesOut(self: Fields, marked: bool) bool {
        return switch (self) {
            .every => false,
            .file => marked,
            .changed => true,
        };
    }
};

/// `writeComponents` with the choice of `Fields`.
pub fn writeComponentsAs(jws: *Stringify, world: *const World, registry: *const ComponentRegistry, entity: Entity, fields: Fields) Stringify.Error!void {
    try jws.beginObject();
    for (registry.allMetas()) |*meta| {
        const ptr = world.getComponentByMeta(entity, meta) orelse continue;
        try jws.objectField(meta.name);
        try writeComponentAs(jws, meta, ptr, registry.extraFields(meta, ptr), fields);
    }
    try jws.endObject();
}

/// Stream one component's fields as an object, in descriptor order, followed by
/// its row tables (`Reactions`, `Variables`) as JSON arrays.
pub fn writeComponent(jws: *Stringify, meta: *const ComponentMeta, ptr: [*]const u8) Stringify.Error!void {
    return writeComponentWith(jws, meta, ptr, &.{});
}

/// `writeComponent` plus this instance's runtime fields (`extra`), written
/// after the metadata's own so the file reads in a stable order.
pub fn writeComponentWith(jws: *Stringify, meta: *const ComponentMeta, ptr: [*]const u8, extra: []const FieldDescriptor) Stringify.Error!void {
    return writeComponentAs(jws, meta, ptr, extra, .every);
}

/// `writeComponentWith` with the choice of `Fields`.
pub fn writeComponentAs(jws: *Stringify, meta: *const ComponentMeta, ptr: [*]const u8, extra: []const FieldDescriptor, fields: Fields) Stringify.Error!void {
    try jws.beginObject();
    for (meta.fields) |*descriptor| {
        if (fields.leavesOut(descriptor.omit_default) and meta.default_bytes != null and
            atDefault(descriptor, ptr, meta.default_bytes.?.ptr)) continue;
        try jws.objectField(descriptor.name);
        try writeField(jws, descriptor, ptr);
    }
    for (meta.rows) |*table| {
        if (fields.leavesOut(table.omit_default) and field_access.rowCount(ptr, table) == 0) continue;
        try jws.objectField(table.name);
        try writeRowsAs(jws, table, ptr, fields);
    }
    for (extra) |*descriptor| {
        try jws.objectField(descriptor.name);
        try writeField(jws, descriptor, ptr);
    }
    try jws.endObject();
}

/// Stream one row table as an array of objects — only the rows in use, each
/// written exactly like a component (its descriptors are relative to the row).
pub fn writeRows(jws: *Stringify, table: *const RowsDescriptor, ptr: [*]const u8) Stringify.Error!void {
    return writeRowsAs(jws, table, ptr, .every);
}

fn writeRowsAs(jws: *Stringify, table: *const RowsDescriptor, ptr: [*]const u8, fields: Fields) Stringify.Error!void {
    try jws.beginArray();
    for (0..field_access.rowCount(ptr, table)) |index| {
        const row = field_access.rowPtr(ptr, table, index);
        if (table.numbers) {
            try writeField(jws, &table.fields[0], row);
            continue;
        }
        try jws.beginObject();
        for (table.fields) |*descriptor| {
            if (fields.leavesOut(descriptor.omit_default) and table.default_row.len == table.stride and
                atDefault(descriptor, row, table.default_row.ptr)) continue;
            try jws.objectField(descriptor.name);
            try writeField(jws, descriptor, row);
        }
        try jws.endObject();
    }
    try jws.endArray();
}

/// Whether a field holds its default, as the file would spell it.
pub const atDefault = field_access.atDefault;

/// Stream one field's value per the conventions above.
pub fn writeField(jws: *Stringify, descriptor: *const FieldDescriptor, ptr: [*]const u8) Stringify.Error!void {
    switch (descriptor.field_type) {
        .float => {
            try jws.beginWriteRaw();
            try writeNumber(jws.writer, field_access.readFloat(ptr, descriptor), descriptor.size == 4);
            jws.endWriteRaw();
        },
        .int => try jws.write(field_access.readInt(ptr, descriptor)),
        .bool => try jws.write(field_access.readBool(ptr, descriptor)),
        .vec2, .vec3, .vec4, .color => {
            const lanes = field_access.readLanes(ptr, descriptor);
            try jws.beginWriteRaw();
            try jws.writer.writeByte('[');
            for (lanes[0..descriptor.field_type.lanes()], 0..) |lane, index| {
                if (index != 0) try jws.writer.writeAll(", ");
                try writeNumber(jws.writer, lane, true);
            }
            try jws.writer.writeByte(']');
            jws.endWriteRaw();
        },
        .string => try writeText(jws, field_access.readString(ptr, descriptor)),
        .enum_field => try jws.write(field_access.readEnumName(ptr, descriptor)),
        .entity => {
            const entity = field_access.readEntity(ptr, descriptor);
            if (entity == null_entity) try jws.write(null) else try jws.write(entity);
        },
    }
}

/// Shortest round-trip decimal for the stored precision; non-finite values
/// (not representable in JSON) are written as 0, and so is negative zero: the
/// state digest already calls it 0, and `-0` reads back as the integer 0, so a
/// save of a reloaded world wrote different bytes (found by the fuzz harness).
fn writeNumber(writer: *std.Io.Writer, value: f64, single_precision: bool) std.Io.Writer.Error!void {
    if (!std.math.isFinite(value) or value == 0) return writer.writeByte('0');
    if (single_precision) {
        try writer.print("{d}", .{@as(f32, @floatCast(value))});
    } else {
        try writer.print("{d}", .{value});
    }
}

// ─── Reading ────────────────────────────────────────────────────────────────

/// Replace the world's contents with the scene in `json`. On any error the world
/// is left untouched (the file is loaded into a scratch world first).
pub fn worldFromJson(allocator: std.mem.Allocator, world: *World, registry: *const ComponentRegistry, json: []const u8) LoadError!void {
    var diag = Diag{};
    return worldFromJsonDiag(allocator, world, registry, json, &diag);
}

/// `worldFromJson` that also fills `diag` with the message and location of a failure.
pub fn worldFromJsonDiag(allocator: std.mem.Allocator, world: *World, registry: *const ComponentRegistry, json: []const u8, diag: *Diag) LoadError!void {
    diag.* = .{};
    var parsed = std.json.parseFromSlice(Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("scene is not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();

    try worldFromValueDiag(world, registry, parsed.value, diag);
}

/// `worldFromJsonDiag` for an already-parsed document (`std.json.Value`).
pub fn worldFromValueDiag(world: *World, registry: *const ComponentRegistry, root: Value, diag: *Diag) LoadError!void {
    var arena: std.heap.ArenaAllocator = .init(world.allocator);
    defer arena.deinit();
    const document = try sceneOfToday(arena.allocator(), root, diag);
    var loaded = World.init(world.allocator);
    errdefer loaded.deinit();
    try loadInto(&loaded, registry, document, diag);
    world.deinit();
    world.* = loaded;
}

/// A parsed scene, screen or prefab as this zigame would have written it
/// (`project/formats.zig`): itself, or a copy in `arena`. Anything that looks
/// into a scene before `worldFromValueDiag` does calls this first.
pub fn sceneOfToday(arena: std.mem.Allocator, root: Value, diag: *Diag) LoadError!Value {
    return formats.today(arena, .scene, root) catch |err| {
        var words: [256]u8 = undefined;
        if (err != error.OutOfMemory) diag.set("{s}", .{formats.why(&words, .scene, root, err)});
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NewerFile => error.UnsupportedVersion,
            error.NoNumber => error.InvalidJson,
        };
    };
}

const top_level_keys = [_][]const u8{ "zigame_scene", "roots", "entities", "$schema" };
const entity_keys = [_][]const u8{ "id", "name", "parent", "children", "components" };

fn isOneOf(key: []const u8, allowed: []const []const u8) bool {
    for (allowed) |candidate| {
        if (std.mem.eql(u8, candidate, key)) return true;
    }
    return false;
}

fn loadInto(world: *World, registry: *const ComponentRegistry, root: Value, diag: *Diag) LoadError!void {
    const object = switch (root) {
        .object => |object| object,
        else => {
            diag.set("scene root must be an object", .{});
            return error.InvalidJson;
        },
    };
    for (object.keys()) |key| {
        if (!isOneOf(key, &top_level_keys)) {
            diag.set("unknown top-level key \"{s}\" (expected zigame_scene, roots, entities)", .{key});
            return error.InvalidJson;
        }
    }
    const entities_value = object.get("entities") orelse {
        diag.set("missing \"entities\" array", .{});
        return error.InvalidJson;
    };
    const entities = switch (entities_value) {
        .array => |array| array.items,
        else => {
            diag.set("\"entities\" must be an array", .{});
            return error.InvalidJson;
        },
    };

    // Pass 1: entities, names and components (so every id exists before parents).
    for (entities, 0..) |entity_value, index| {
        const entity_object = switch (entity_value) {
            .object => |entity_object| entity_object,
            else => {
                diag.set("entities[{d}] must be an object", .{index});
                return error.InvalidEntity;
            },
        };
        const id = try parseEntityId(entity_object, index, diag);
        diag.entity = id;
        for (entity_object.keys()) |key| {
            if (!isOneOf(key, &entity_keys)) {
                diag.set("entity {d}: unknown key \"{s}\" (expected id, name, parent, children, components)", .{ id, key });
                return error.InvalidEntity;
            }
        }
        world.createEntityWithId(id) catch |err| switch (err) {
            error.EntityInUse => {
                diag.set("duplicate entity id {d}", .{id});
                return error.DuplicateEntity;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        if (entity_object.get("name")) |name_value| switch (name_value) {
            .string => |name| {
                if (name.len > world_mod.Name.max_len) {
                    diag.set("entity {d}: name is longer than {d} bytes", .{ id, world_mod.Name.max_len });
                    return error.InvalidEntity;
                }
                world.setName(id, name) catch return error.OutOfMemory;
            },
            .null => {},
            else => {
                diag.set("entity {d}: \"name\" must be a string or null", .{id});
                return error.InvalidEntity;
            },
        };
        if (entity_object.get("components")) |components_value| {
            const components = switch (components_value) {
                .object => |components| components,
                .null => continue,
                else => {
                    diag.set("entity {d}: \"components\" must be an object", .{id});
                    return error.InvalidEntity;
                },
            };
            var iter = components.iterator();
            while (iter.next()) |entry| {
                const meta = registry.getMetaByName(entry.key_ptr.*) orelse {
                    diag.set("entity {d}: unknown component \"{s}\"", .{ id, entry.key_ptr.* });
                    return error.UnknownComponent;
                };
                if (saidAnew(components, entry.key_ptr.*, meta)) continue;
                diag.component = meta.name;
                const ptr = world.ensureComponentByMeta(id, meta) catch return error.OutOfMemory;
                try applyComponentJsonRegistryDiag(registry, meta, ptr, entry.value_ptr.*, diag);
                diag.component = null;
            }
        }
        diag.entity = null;
    }

    // Pass 2: parents.
    for (entities, 0..) |entity_value, index| {
        const entity_object = entity_value.object;
        const id = try parseEntityId(entity_object, index, diag);
        const parent_value = entity_object.get("parent") orelse continue;
        diag.entity = id;
        const parent: Entity = switch (parent_value) {
            .null => continue,
            .integer => |raw| std.math.cast(Entity, raw) orelse null_entity,
            else => {
                diag.set("entity {d}: \"parent\" must be an entity id or null", .{id});
                return error.InvalidEntity;
            },
        };
        if (parent == null_entity or !world.isAlive(parent)) {
            diag.set("entity {d}: parent {d} is not in the scene", .{ id, parentForMessage(parent_value) });
            return error.UnknownParent;
        }
        world.setParent(id, parent) catch |err| switch (err) {
            error.HierarchyCycle => {
                diag.set("entity {d}: parent {d} creates a cycle", .{ id, parent });
                return error.HierarchyCycle;
            },
            error.TooManyChildren => {
                diag.set("entity {d}: parent {d} already has {d} children", .{ id, parent, world_mod.Children.max_children });
                return error.TooManyChildren;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        diag.entity = null;
    }

    // Pass 3: sibling order, now that every parent link exists.
    for (entities, 0..) |entity_value, index| {
        const entity_object = entity_value.object;
        const id = try parseEntityId(entity_object, index, diag);
        const order_value = entity_object.get("children") orelse continue;
        diag.entity = id;
        var ids: [world_mod.Children.max_children]Entity = undefined;
        const listed = try orderList(order_value, &ids, diag, id);
        const current = world.getChildren(id) orelse &[_]Entity{};
        for (listed, 0..) |child, position| {
            if (std.mem.indexOfScalar(Entity, current, child) == null) {
                diag.set("entity {d}: \"children\" lists {d}, which is not its child", .{ id, child });
                return error.InvalidEntity;
            }
            if (std.mem.indexOfScalar(Entity, listed[0..position], child) != null) {
                diag.set("entity {d}: \"children\" lists {d} twice", .{ id, child });
                return error.InvalidEntity;
            }
        }
        // Validated above, so the only failure left is memory.
        world.setChildOrder(id, listed) catch return error.OutOfMemory;
        diag.entity = null;
    }
    if (object.get("roots")) |roots_value| try loadRootOrder(world, roots_value, diag);
}

/// The ids of a `"children"` list, into `out` (a parent holds at most
/// `Children.max_children`, so a longer list must name a stranger or a repeat).
fn orderList(value: Value, out: []Entity, diag: *Diag, owner: Entity) LoadError![]const Entity {
    const items = switch (value) {
        .array => |array| array.items,
        else => {
            diag.set("entity {d}: \"children\" must be an array of entity ids", .{owner});
            return error.InvalidEntity;
        },
    };
    if (items.len > out.len) {
        diag.set("entity {d}: \"children\" lists {d} entities, more than the {d} a parent can hold", .{ owner, items.len, out.len });
        return error.InvalidEntity;
    }
    for (items, 0..) |item, position| {
        out[position] = idOf(item) orelse {
            diag.set("entity {d}: \"children\" must be an array of entity ids", .{owner});
            return error.InvalidEntity;
        };
    }
    return out[0..items.len];
}

/// Apply the top-level `"roots"` list: every entry an entity of this file that
/// has no parent, each once.
fn loadRootOrder(world: *World, value: Value, diag: *Diag) LoadError!void {
    const items = switch (value) {
        .array => |array| array.items,
        else => {
            diag.set("\"roots\" must be an array of entity ids", .{});
            return error.InvalidEntity;
        },
    };
    const allocator = world.allocator;
    const ids = try allocator.alloc(Entity, items.len);
    defer allocator.free(ids);
    for (items, ids) |item, *slot| {
        slot.* = idOf(item) orelse {
            diag.set("\"roots\" must be an array of entity ids", .{});
            return error.InvalidEntity;
        };
    }
    world.setRootOrder(ids) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotASibling, error.DuplicateEntity => {
            // Find which entry, for the message.
            for (ids, 0..) |id, position| {
                diag.entity = id;
                if (!world.isAlive(id) or world.getParent(id) != null) {
                    diag.set("\"roots\" lists {d}, which is not a root of this scene", .{id});
                    return error.InvalidEntity;
                }
                if (std.mem.indexOfScalar(Entity, ids[0..position], id) != null) {
                    diag.set("\"roots\" lists {d} twice", .{id});
                    return error.InvalidEntity;
                }
            }
            diag.set("\"roots\" is not a list of this scene's roots", .{});
            return error.InvalidEntity;
        },
    };
}

/// A JSON entity id, or null when the value is not one.
fn idOf(value: Value) ?Entity {
    return switch (value) {
        .integer => |raw| if (raw >= 0 and raw <= max_entity_id) @intCast(raw) else null,
        else => null,
    };
}

fn parentForMessage(value: Value) i64 {
    return switch (value) {
        .integer => |raw| raw,
        else => -1,
    };
}

fn parseEntityId(entity_object: std.json.ObjectMap, index: usize, diag: *Diag) LoadError!Entity {
    const id_value = entity_object.get("id") orelse {
        diag.set("entities[{d}]: missing \"id\"", .{index});
        return error.InvalidEntity;
    };
    const raw = switch (id_value) {
        .integer => |raw| raw,
        else => {
            diag.set("entities[{d}]: \"id\" must be a non-negative integer", .{index});
            return error.InvalidEntity;
        },
    };
    if (raw < 0 or raw > max_entity_id) {
        diag.set("entities[{d}]: id {d} is out of range (0..{d})", .{ index, raw, max_entity_id });
        return error.InvalidEntity;
    }
    return @intCast(raw);
}

/// Partial update: set the listed fields of one component from a JSON object;
/// unlisted fields are untouched. Validates every field before writing any, so a
/// failed call changes nothing.
pub fn applyComponentJson(meta: *const ComponentMeta, ptr: [*]u8, value: Value) LoadError!void {
    var diag = Diag{};
    return applyComponentJsonDiag(meta, ptr, value, &diag);
}

/// `applyComponentJson` that also fills `diag`.
pub fn applyComponentJsonDiag(meta: *const ComponentMeta, ptr: [*]u8, value: Value, diag: *Diag) LoadError!void {
    const object = switch (value) {
        .object => |object| object,
        else => {
            diag.set("{s} must be an object of fields", .{meta.name});
            return error.InvalidValue;
        },
    };
    // Validate everything first so a bad field never leaves a half-applied component.
    inline for (.{ true, false }) |dry_run| {
        var iter = object.iterator();
        while (iter.next()) |entry| {
            if (meta.field(entry.key_ptr.*)) |descriptor| {
                if (saidAnew(object, entry.key_ptr.*, descriptor)) continue;
                diag.field = descriptor.name;
                try applyField(meta, descriptor, ptr, entry.value_ptr.*, diag, dry_run);
                diag.field = null;
                continue;
            }
            const table = meta.rowTable(entry.key_ptr.*) orelse {
                diag.set("{s} has no field \"{s}\"", .{ meta.name, entry.key_ptr.* });
                return error.UnknownField;
            };
            if (saidAnew(object, entry.key_ptr.*, table)) continue;
            diag.field = table.name;
            try applyRows(meta, table, ptr, entry.value_ptr.*, diag, dry_run);
            diag.field = null;
        }
    }
}

/// One row field by name.
pub fn rowField(table: *const RowsDescriptor, name: []const u8) ?*const FieldDescriptor {
    return table.field(name);
}

/// Whether the member `key` of `object`, an old name of `what` (a component, a
/// field, a table), says nothing: a newer name of it is there too
/// (`old_name.isSaidAnew`).
pub inline fn saidAnew(object: std.json.ObjectMap, key: []const u8, what: anytype) bool {
    return old_name.isSaidAnew(object, key, what.name, what.was);
}

/// Longest row a scene file may carry, in bytes. The dry run validates into a
/// scratch buffer this size, so a rejected table cannot leave half its rows
/// written; every built-in row type is far below it.
pub const max_row_bytes: usize = 1024;

/// Apply a JSON array to a row table: the whole list is **replaced**, so a
/// scene file (or a `set_component`) always says what the table is, never what
/// to append to it. Rows are validated into scratch first.
fn applyRows(
    meta: *const ComponentMeta,
    table: *const RowsDescriptor,
    ptr: [*]u8,
    value: Value,
    diag: *Diag,
    dry_run: bool,
) LoadError!void {
    const items = switch (value) {
        .array => |array| array.items,
        else => {
            diag.set("{s}.{s} must be an array of rows", .{ meta.name, table.name });
            return error.InvalidValue;
        },
    };
    if (items.len > table.capacity) {
        diag.set("{s}.{s} holds at most {d} rows (got {d})", .{ meta.name, table.name, table.capacity, items.len });
        return error.InvalidValue;
    }
    if (table.stride > max_row_bytes) {
        diag.set("{s}.{s}: one row is {d} bytes, over the {d}-byte limit", .{ meta.name, table.name, table.stride, max_row_bytes });
        return error.InvalidValue;
    }
    for (items, 0..) |item, index| {
        if (table.numbers) {
            const row = if (dry_run) ptr else field_access.rowPtrMut(ptr, table, index);
            const descriptor = &table.fields[0];
            applyField(meta, descriptor, row, item, diag, dry_run) catch |err| {
                nameRow(diag, meta.name, table.name, index + diag.first_row, descriptor.name);
                return err;
            };
            continue;
        }
        const row_object = switch (item) {
            .object => |row_object| row_object,
            else => {
                diag.set("{s}.{s}[{d}] must be an object", .{ meta.name, table.name, index + diag.first_row });
                return error.InvalidValue;
            },
        };
        // The row starts from its defaults, so an omitted key means the default
        // — the same rule a component's omitted field follows.
        var scratch: [max_row_bytes]u8 = @splat(0);
        const row: [*]u8 = if (dry_run) &scratch else field_access.rowPtrMut(ptr, table, index);
        if (table.default_row.len == table.stride) {
            @memcpy(row[0..table.stride], table.default_row);
        } else {
            @memset(row[0..table.stride], 0);
        }
        var row_iter = row_object.iterator();
        while (row_iter.next()) |entry| {
            const field_descriptor = rowField(table, entry.key_ptr.*) orelse {
                diag.set("{s}.{s}[{d}] has no field \"{s}\"", .{ meta.name, table.name, index + diag.first_row, entry.key_ptr.* });
                return error.UnknownField;
            };
            if (saidAnew(row_object, entry.key_ptr.*, field_descriptor)) continue;
            diag.field = field_descriptor.name;
            applyField(meta, field_descriptor, row, entry.value_ptr.*, diag, false) catch |err| {
                nameRow(diag, meta.name, table.name, index + diag.first_row, field_descriptor.name);
                return err;
            };
            diag.field = table.name;
        }
    }
    if (!dry_run) {
        field_access.setRowCount(ptr, table, items.len);
        // Rows past the count keep whatever they held; blank them so the bytes
        // (and so the state digest and the saved file) are deterministic.
        for (items.len..table.capacity) |index| field_access.clearRow(ptr, table, index);
    }
}

/// A row field's failure says which row: `applyField` wrote
/// `Component.field …`, which names no row of a table with eight of them;
/// this rewrites it as `Component.table[index].field …`.
fn nameRow(diag: *Diag, component: []const u8, table: []const u8, index: usize, field: []const u8) void {
    const said = diag.message();
    const prefix_len = component.len + 1 + field.len;
    if (said.len < prefix_len or !std.mem.startsWith(u8, said, component) or said[component.len] != '.') return;
    if (!std.mem.eql(u8, said[component.len + 1 .. prefix_len], field)) return;
    var rest_buffer: [256]u8 = undefined;
    const rest_len = @min(said.len - prefix_len, rest_buffer.len);
    @memcpy(rest_buffer[0..rest_len], said[prefix_len..][0..rest_len]);
    diag.set("{s}.{s}[{d}].{s}{s}", .{ component, table, index, field, rest_buffer[0..rest_len] });
}

/// Largest component `applyComponentJsonRegistryDiag` can apply atomically. It
/// works on a copy so that a bad runtime field leaves nothing half-written, and
/// the copy is a stack buffer; a component bigger than this (there is none) is
/// applied in place instead.
pub const max_component_scratch: usize = 8192;

/// **`applyComponentJson` for a component that may carry runtime fields.** The
/// metadata's own fields are applied first, because the runtime ones are keyed
/// by what those say (a `Script`'s `path` decides which fields it has), and
/// then the rest of the object is applied against the descriptors the registry
/// answers with. The whole thing happens on a copy, so a rejected field leaves
/// the component exactly as it was — the same promise the plain version makes.
pub fn applyComponentJsonRegistryDiag(
    registry: *const ComponentRegistry,
    meta: *const ComponentMeta,
    ptr: [*]u8,
    value: Value,
    diag: *Diag,
) LoadError!void {
    if (registry.dynamic == null or meta.size > max_component_scratch) {
        return applyComponentJsonDiag(meta, ptr, value, diag);
    }
    const object = switch (value) {
        .object => |object| object,
        else => {
            diag.set("{s} must be an object of fields", .{meta.name});
            return error.InvalidValue;
        },
    };
    var scratch: [max_component_scratch]u8 align(16) = undefined;
    @memcpy(scratch[0..meta.size], ptr[0..meta.size]);
    const copy: [*]u8 = &scratch;

    // Pass 1: everything the metadata knows about, on the copy.
    inline for (.{ true, false }) |dry_run| {
        var iter = object.iterator();
        while (iter.next()) |entry| {
            if (meta.field(entry.key_ptr.*)) |descriptor| {
                if (saidAnew(object, entry.key_ptr.*, descriptor)) continue;
                diag.field = descriptor.name;
                try applyField(meta, descriptor, copy, entry.value_ptr.*, diag, dry_run);
                diag.field = null;
            } else if (meta.rowTable(entry.key_ptr.*)) |table| {
                if (saidAnew(object, entry.key_ptr.*, table)) continue;
                diag.field = table.name;
                try applyRows(meta, table, copy, entry.value_ptr.*, diag, dry_run);
                diag.field = null;
            }
        }
    }

    // Pass 2: what this instance declares, now that pass 1 has decided what
    // that is. When pass 1 CHANGED that (a `Script` that just got its path),
    // the new declaration's defaults land first, so an omitted value means the
    // default the script declared rather than a zero.
    const before = registry.extraFields(meta, ptr);
    const extra_after = registry.extraFields(meta, copy);
    if (before.ptr != extra_after.ptr or before.len != extra_after.len) {
        registry.applyDynamicDefaults(meta, copy);
    }
    const extra = registry.extraFields(meta, copy);
    inline for (.{ true, false }) |dry_run| {
        var iter = object.iterator();
        while (iter.next()) |entry| {
            if (meta.field(entry.key_ptr.*) != null or meta.rowTable(entry.key_ptr.*) != null) continue;
            const descriptor = findField(extra, entry.key_ptr.*) orelse {
                diag.set("{s} has no field \"{s}\"", .{ meta.name, entry.key_ptr.* });
                return error.UnknownField;
            };
            diag.field = descriptor.name;
            try applyField(meta, descriptor, copy, entry.value_ptr.*, diag, dry_run);
            diag.field = null;
        }
    }
    @memcpy(ptr[0..meta.size], scratch[0..meta.size]);
}

fn findField(list: []const FieldDescriptor, name: []const u8) ?*const FieldDescriptor {
    for (list) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, name)) return descriptor;
    }
    return null;
}

/// Parse and apply a JSON document that holds one component object.
pub fn applyComponentJsonText(allocator: std.mem.Allocator, meta: *const ComponentMeta, ptr: [*]u8, json: []const u8, diag: *Diag) LoadError!void {
    diag.* = .{};
    var parsed = std.json.parseFromSlice(Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("{s}: fields are not valid JSON ({s})", .{ meta.name, @errorName(err) });
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    return applyComponentJsonDiag(meta, ptr, parsed.value, diag);
}

/// A JSON number as an `f64`, or null. `.number_string` is how std.json hands
/// back a number past `i64` — including the `9223372036854776000` std.json
/// itself writes for a large float, so without it the engine could not read a
/// file it wrote (found by the fuzz harness). `1e999` parses to infinity here
/// and is refused by the range and float checks after.
fn numberOf(value: Value) ?f64 {
    return switch (value) {
        .integer => |raw| @floatFromInt(raw),
        .float => |raw| raw,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn applyField(meta: *const ComponentMeta, descriptor: *const FieldDescriptor, ptr: [*]u8, value: Value, diag: *Diag, dry_run: bool) LoadError!void {
    switch (descriptor.field_type) {
        .float => {
            const number = numberOf(value) orelse {
                diag.set("{s}.{s} must be a number", .{ meta.name, descriptor.name });
                return error.InvalidValue;
            };
            const held = try inRange(meta, descriptor, number, diag);
            if (descriptor.size == 4) try checkSingle(meta, descriptor, held, diag);
            if (!dry_run) field_access.writeFloat(ptr, descriptor, held);
        },
        .int => {
            const written = numberOf(value) orelse {
                diag.set("{s}.{s} must be an integer", .{ meta.name, descriptor.name });
                return error.InvalidValue;
            };
            if (@floor(written) != written or !std.math.isFinite(written)) {
                diag.set("{s}.{s} must be an integer (got {d})", .{ meta.name, descriptor.name, written });
                return error.InvalidValue;
            }
            const number = try inRange(meta, descriptor, written, diag);
            // `"priority": 1e19` is integral, finite and inside an open range,
            // and `@intFromFloat` of it panicked (found by the fuzz harness):
            // no field is wider than 64 bits, so past `i64` it cannot fit.
            if (number < -9.223372036854775808e18 or number >= 9.223372036854775808e18) {
                diag.set("{s}.{s}: {d} does not fit a {d}-bit {s} integer", .{ meta.name, descriptor.name, number, descriptor.size * 8, if (descriptor.signed) "signed" else "unsigned" });
                return error.InvalidValue;
            }
            const integer: i64 = switch (value) {
                .integer => |raw| if (number == written) raw else @intFromFloat(number),
                else => @intFromFloat(number),
            };
            if (dry_run) {
                var scratch: [8]u8 = @splat(0);
                var probe = descriptor.*;
                probe.offset = 0;
                field_access.writeInt(&scratch, &probe, integer) catch {
                    diag.set("{s}.{s}: {d} does not fit a {d}-bit {s} integer", .{ meta.name, descriptor.name, integer, descriptor.size * 8, if (descriptor.signed) "signed" else "unsigned" });
                    return error.InvalidValue;
                };
            } else {
                field_access.writeInt(ptr, descriptor, integer) catch return error.InvalidValue;
            }
        },
        .bool => switch (value) {
            .bool => |flag| if (!dry_run) field_access.writeBool(ptr, descriptor, flag),
            else => {
                diag.set("{s}.{s} must be true or false", .{ meta.name, descriptor.name });
                return error.InvalidValue;
            },
        },
        .vec2, .vec3, .vec4, .color => {
            const wanted = descriptor.field_type.lanes();
            const items = switch (value) {
                .array => |array| array.items,
                else => {
                    diag.set("{s}.{s} must be an array of {d} numbers", .{ meta.name, descriptor.name, wanted });
                    return error.InvalidValue;
                },
            };
            const rgb_ok = descriptor.field_type == .color and items.len == 3;
            if (items.len != wanted and !rgb_ok) {
                diag.set("{s}.{s} must have {d} numbers (got {d})", .{ meta.name, descriptor.name, wanted, items.len });
                return error.InvalidValue;
            }
            var lanes = [4]f32{ 0, 0, 0, 1 };
            for (items, 0..) |item, lane| {
                const number = numberOf(item) orelse {
                    diag.set("{s}.{s}[{d}] must be a number", .{ meta.name, descriptor.name, lane });
                    return error.InvalidValue;
                };
                const held = if (descriptor.bounded_lanes or diag.vectors_in_range) try inRange(meta, descriptor, number, diag) else number;
                lanes[lane] = @floatCast(held);
                if (!std.math.isFinite(lanes[lane])) {
                    diag.set("{s}.{s}[{d}] is past what a 32-bit float holds (got {d})", .{ meta.name, descriptor.name, lane, number });
                    return error.InvalidValue;
                }
            }
            if (!dry_run) field_access.writeLanes(ptr, descriptor, lanes);
        },
        .string => {
            const text = switch (value) {
                .string => |text| text,
                else => {
                    diag.set("{s}.{s} must be a string", .{ meta.name, descriptor.name });
                    return error.InvalidValue;
                },
            };
            if (descriptor.capacity == 0 or text.len > descriptor.capacity - 1) {
                diag.set("{s}.{s} is too long ({d} bytes, max {d})", .{ meta.name, descriptor.name, text.len, descriptor.capacity -| 1 });
                return error.InvalidValue;
            }
            if (!dry_run) field_access.writeString(ptr, descriptor, text) catch return error.InvalidValue;
        },
        .enum_field => {
            const name = switch (value) {
                .string => |name| name,
                else => {
                    diag.set("{s}.{s} must be one of the variant names", .{ meta.name, descriptor.name });
                    return error.InvalidValue;
                },
            };
            if (descriptor.word(name) == null) {
                diag.set("{s}.{s}: unknown variant \"{s}\" (expected one of: ", .{ meta.name, descriptor.name, name });
                appendVariants(diag, descriptor);
                return error.InvalidValue;
            }
            if (!dry_run) field_access.writeEnumName(ptr, descriptor, name) catch return error.InvalidValue;
        },
        .entity => {
            const entity: Entity = switch (value) {
                .null => null_entity,
                .integer => |raw| std.math.cast(Entity, raw) orelse {
                    diag.set("{s}.{s} must be an entity id (got {d})", .{ meta.name, descriptor.name, raw });
                    return error.InvalidValue;
                },
                else => {
                    diag.set("{s}.{s} must be an entity id or null", .{ meta.name, descriptor.name });
                    return error.InvalidValue;
                },
            };
            if (!dry_run) field_access.writeEntity(ptr, descriptor, entity);
        },
    }
}

fn appendVariants(diag: *Diag, descriptor: *const FieldDescriptor) void {
    var writer: std.Io.Writer = .fixed(diag.buffer[diag.len..]);
    for (descriptor.enum_names, 0..) |name, index| {
        writer.print("{s}{s}", .{ if (index == 0) "" else ", ", name }) catch break;
    }
    writer.writeByte(')') catch {};
    diag.len += writer.buffered().len;
}

/// A number for a 32-bit float field must BE a 32-bit float: `1e300` passes a
/// field with no range, narrows to infinity, and the writer — which has no
/// JSON for infinity — saves it as 0, so the next load is another world
/// (found by the fuzz harness's round trip, docs/TESTING.md -> "Fuzzing").
fn checkSingle(meta: *const ComponentMeta, descriptor: *const FieldDescriptor, number: f64, diag: *Diag) LoadError!void {
    const narrowed: f32 = @floatCast(number);
    if (std.math.isFinite(narrowed)) return;
    diag.set("{s}.{s} is past what a 32-bit float holds (got {d})", .{ meta.name, descriptor.name, number });
    return error.InvalidValue;
}

/// `number` as the field takes it: itself inside the range, and outside it
/// refused, or the nearest the field has (`Diag.hold_range`).
fn inRange(meta: *const ComponentMeta, descriptor: *const FieldDescriptor, number: f64, diag: *Diag) LoadError!f64 {
    if (!std.math.isFinite(number)) {
        diag.set("{s}.{s} must be a finite number", .{ meta.name, descriptor.name });
        return error.InvalidValue;
    }
    if (number >= descriptor.min and number <= descriptor.max) return number;
    if (diag.hold_range) return std.math.clamp(number, descriptor.min, descriptor.max);
    diag.set("{s}.{s} must be between {d} and {d} (got {d})", .{ meta.name, descriptor.name, descriptor.min, descriptor.max, number });
    return error.InvalidValue;
}

// ─── Files ──────────────────────────────────────────────────────────────────

/// Write the world to `path` (absolute or cwd-relative), creating parent
/// directories. Overwrites.
pub fn saveScene(allocator: std.mem.Allocator, world: *const World, registry: *const ComponentRegistry, path: []const u8) !void {
    const json = try worldToJson(allocator, world, registry);
    defer allocator.free(json);
    const io = blocking_io.io();
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
}

/// Replace the world with the scene file at `path`. File errors (e.g.
/// `error.FileNotFound`) pass through; format errors are `LoadError`s.
pub fn loadScene(allocator: std.mem.Allocator, world: *World, registry: *const ComponentRegistry, path: []const u8) !void {
    var diag = Diag{};
    return loadSceneDiag(allocator, world, registry, path, &diag);
}

/// `loadScene` that also fills `diag` on a format error.
pub fn loadSceneDiag(allocator: std.mem.Allocator, world: *World, registry: *const ComponentRegistry, path: []const u8, diag: *Diag) !void {
    const io = blocking_io.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_scene_bytes));
    defer allocator.free(bytes);
    try worldFromJsonDiag(allocator, world, registry, bytes, diag);
}

test {
    _ = @import("serialization_tests.zig");
}
