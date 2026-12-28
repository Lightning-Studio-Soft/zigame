//! Component metadata — self-describing field information for the inspector,
//! scene serialization, the JSON Schema export, the MCP tools and the future
//! Lua bindings (one source of truth).
//!
//! The registry stores one `ComponentMeta` per component type. Each meta carries
//! `FieldDescriptor`s with the byte layout of every exposed field, so generic
//! code can read and write a component it has never seen at compile time
//! (see `field_access.zig`). Authors write the descriptors without layout facts
//! and `describe` fills them in from the struct at comptime.
//!
//! Storage conventions the descriptors express:
//! - `float`: `f32` (or `f64`), `int`: any 8/16/32/64-bit integer, `bool`: `bool`.
//! - `vec2`/`vec3`/`vec4`/`color`: `math.Vec` = `@Vector(4, f32)`; only the first
//!   `FieldType.lanes()` lanes are meaningful (color is RGBA 0..1).
//! - `string`: a fixed `[N]u8` buffer, NUL-terminated, with an optional sibling
//!   `u8` length field (`len_field` → `len_offset`); the longest storable string is
//!   `capacity - 1` bytes.
//! - `enum_field`: an `enum(u8)` (any integer tag) whose tag values are `0..n-1` in
//!   declaration order; `enum_names` holds the variant names in that order.
//! - `entity`: an `Entity` (`u32`) id.
const std = @import("std");
const old_name = @import("old_name.zig");

pub const OldName = old_name.OldName;
pub const OldWord = old_name.OldWord;

/// Supported field types for the inspector/serializer.
pub const FieldType = enum {
    float,
    int,
    bool,
    vec2,
    vec3,
    vec4,
    color,
    string,
    enum_field,
    entity,

    /// Number of meaningful `f32` lanes for vector-like types, 0 otherwise.
    pub fn lanes(self: FieldType) usize {
        return switch (self) {
            .vec2 => 2,
            .vec3 => 3,
            .vec4, .color => 4,
            else => 0,
        };
    }

    /// True for the `math.Vec`-backed types.
    pub fn isVector(self: FieldType) bool {
        return self.lanes() != 0;
    }
};

/// Whether a string field's text names components and their fields, so the old
/// names in it are rewritten with the rest (`scene/old_names.zig`).
pub const Names = enum {
    /// It is only text.
    nothing,
    /// `Component.field`, `Component`, either of them after `Entity/`.
    one,
    /// Several of them, comma-separated (`Replicated.fields`).
    list,
    /// `one`, in a reaction row whose `do` acts on a component.
    reaction_target,
    /// The value such a row writes: a word, when its target is an enum field.
    reaction_value,
};

/// Describes a single field within a component.
pub const FieldDescriptor = struct {
    /// Field name (matches the Zig struct field name).
    name: []const u8,
    /// **What it was called before**: files, scripts and tools that say the old
    /// name go on working (`old_name.zig`). A renamed field keeps its type,
    /// its default and its bytes' meaning; anything more is a migration.
    was: []const OldName = &.{},
    /// Display name in the inspector (human-readable).
    display_name: []const u8 = "",
    /// Type for UI generation and serialization.
    field_type: FieldType,
    /// Byte offset within the component struct (filled by `describe`).
    offset: usize = 0,
    /// Byte size of the field (filled by `describe`).
    size: usize = 0,
    /// Minimum value (for numeric types).
    min: f64 = -std.math.inf(f64),
    /// Maximum value (for numeric types).
    max: f64 = std.math.inf(f64),
    /// Enforce min and max per vector lane. Older vector fields used these
    /// bounds only in the inspector and accept wider values in scenes.
    bounded_lanes: bool = false,
    /// Drag speed for numeric fields in the inspector.
    speed: f32 = 0.1,
    /// Tooltip shown on hover in the inspector.
    tooltip: []const u8 = "",
    /// `enum_field`: variant names in tag order (filled by `describe` from the enum
    /// when left empty; when given, must match the enum's field count).
    enum_names: []const []const u8 = &.{},
    /// `enum_field`: the words it took before (filled by `describe` from the
    /// enum's own `was`).
    old_words: []const OldWord = &.{},
    /// `int`: whether the integer is signed (filled by `describe`).
    signed: bool = true,
    /// `string`: name of the sibling `u8` field holding the string length, or null
    /// when the string is only NUL-terminated. Authors set this; `describe`
    /// resolves `len_offset` from it.
    len_field: ?[]const u8 = null,
    /// `string`: byte offset of the `u8` length field (filled by `describe`).
    len_offset: ?usize = null,
    /// `string`: buffer capacity in bytes; the longest storable string is
    /// `capacity - 1` because the NUL terminator is kept (filled by `describe`).
    capacity: usize = 0,
    /// `vec4`: the four lanes are a rotation quaternion (`x, y, z, w`), not four
    /// independent numbers. **Storage and serialization are unaffected** — the
    /// scene file, the Lua API and `zigame scene` still see the quaternion; it
    /// is the INSPECTOR that reads the flag and shows three Euler degree lanes
    /// instead (`math/euler.zig`), because
    /// nobody turns a crate 45° by typing 0.3826.
    quaternion: bool = false,
    /// `float`: the steps it travels to another machine in (docs/NETWORKING.md →
    /// "State sync"), where it has no `min` and `max` but nobody sees less than a
    /// step of it. 0 sends it whole.
    sent_step: f32 = 0,
    /// **Draw-only**: the field changes what is drawn and nothing the
    /// simulation reads (a crowd's visual followers, its impostor distance).
    /// The state digest skips it, in a row as in the component itself
    /// (`harness/digest.zig`, D35: the GPU only draws), so two machines that
    /// draw differently still agree; the scene file, the schema, the inspector
    /// and `set_component` see it as usual.
    presentation: bool = false,
    /// **Left out of a scene file while it holds its default.** Every field
    /// added to a component after 1.0.0 sets it, so a scene an older engine
    /// wrote opens and saves byte-for-byte as it was: no change the person
    /// never made, as the input map's flags are. A reader starts each
    /// component from its defaults, so the missing key means the same value.
    /// Only the file writers leave it out (scenes, screens, prefabs); a save,
    /// the network and `get_entity` write every field. Held by
    /// `src/scene/fixtures/format-1.0.0.json`, which must round-trip byte for
    /// byte (docs/PROJECT_FORMAT.md -> "Fields at their defaults").
    omit_default: bool = false,
    /// **The release that added the field** (`"1.1.0"`); "" for one 1.0.0 had.
    /// The state digest skips it while it holds its default, so a replay an
    /// older zigame recorded still verifies. Set it with `omit_default` on
    /// every field added to a component a release already had
    /// (`surface/surface_tests.zig` holds that).
    since: []const u8 = "",
    /// **The heading this field is drawn under in the inspector**, closed while
    /// every field under it holds its default (`editor/drawer_sections.zig`);
    /// "" draws it with no heading. Neighbours with the same section share one
    /// heading. The scene file, the schema, Lua and the digest do not see it.
    section: []const u8 = "",
    /// `string`: whether its text names components and their fields.
    names: Names = .nothing,
    /// **Sent to the other players along with this field** of the same
    /// component, when a `Replicated.fields` names that one alone:
    /// `Effect.starts` goes with `Effect.playing`, which says too little by
    /// itself (`net/replication.zig`).
    sent_with: []const u8 = "",

    /// `enum_field`: the index of the word `text`, one it took before included;
    /// null when it is no word of this field.
    pub fn word(self: *const FieldDescriptor, text: []const u8) ?usize {
        for (self.enum_names, 0..) |candidate, index| {
            if (std.mem.eql(u8, candidate, text)) return index;
        }
        for (self.old_words) |old| {
            if (!std.mem.eql(u8, old.word, text)) continue;
            old_name.tell(.{ .kind = .word, .owner = self.name, .was = old.word, .now = old.now, .since = old.since });
            return self.word(old.now);
        }
        return null;
    }
};

/// **A small table inside a component**: a fixed-capacity array of rows plus a
/// `u8` count, shown as a JSON array in the scene file and as a list of rows in
/// the drawer (Phase 10's `Reactions` and `Variables`).
///
/// A row is described exactly like a component — a slice of `FieldDescriptor`s
/// — except that the offsets are relative to the ROW, not to the component. So
/// every generic reader and writer already knows how to handle one: give it the
/// row's base pointer (`field_access.rowPtr`) and its descriptors, and the
/// serializer, the schema, the digest and the Lua bindings need no new cases.
///
/// Storage convention: `rows: [N]Row = @splat(.{})` plus a `u8` count field
/// named in `count_field`. Rows past the count are ignored and never written.
pub const RowsDescriptor = struct {
    /// Field name of the array (and the JSON key on the component).
    name: []const u8,
    /// What it was called before (`FieldDescriptor.was`, for a whole table).
    was: []const OldName = &.{},
    /// Display name for the drawer.
    display_name: []const u8 = "",
    /// Tooltip / schema description for the whole table.
    tooltip: []const u8 = "",
    /// What one row is called, for the drawer's "Add …" button and the schema.
    row_name: []const u8 = "Row",
    /// One row's fields (offsets relative to the row; filled by `describeRows`).
    fields: []const FieldDescriptor = &.{},
    /// Byte offset of the array within the component (filled).
    offset: usize = 0,
    /// Bytes per row (filled).
    stride: usize = 0,
    /// How many rows fit (filled).
    capacity: usize = 0,
    /// Name of the sibling `u8` field holding how many rows are in use.
    count_field: []const u8,
    /// Byte offset of that count field (filled).
    count_offset: usize = 0,
    /// The bytes of a default-initialised row, exactly `stride` long (filled),
    /// so a new row can be added without knowing the type.
    default_row: []const u8 = &.{},
    /// A single float per row, written as a flat list in JSON and Lua.
    numbers: bool = false,
    /// A table added to a component after 1.0.0: a file leaves it out while it
    /// has no rows (`FieldDescriptor.omit_default`, for a whole table).
    omit_default: bool = false,
    /// The release that added the table (`FieldDescriptor.since`): the digest
    /// skips it while it has no rows.
    since: []const u8 = "",

    /// A row's field by name, or by a name it had before.
    pub fn field(self: *const RowsDescriptor, name: []const u8) ?*const FieldDescriptor {
        return fieldIn(self.fields, name) orelse fieldThatWas(self.name, self.fields, name);
    }
};

fn fieldIn(fields: []const FieldDescriptor, name: []const u8) ?*const FieldDescriptor {
    for (fields) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, name)) return descriptor;
    }
    return null;
}

/// The field of `owner` that was called `name`, and whoever asked is told.
fn fieldThatWas(owner: []const u8, fields: []const FieldDescriptor, name: []const u8) ?*const FieldDescriptor {
    for (fields) |*descriptor| {
        const old = old_name.find(descriptor.was, name) orelse continue;
        old_name.tell(.{ .kind = .field, .owner = owner, .was = old.name, .now = descriptor.name, .since = old.since });
        return descriptor;
    }
    return null;
}

/// Metadata for a registered component type.
pub const ComponentMeta = struct {
    /// Unique type identifier (comptime type name hash).
    type_id: u64,
    /// Component name as shown in the editor and used as the JSON key.
    name: []const u8,
    /// **What it was called before**: `ComponentRegistry.getMetaByName` answers
    /// to these too (`old_name.zig`).
    was: []const OldName = &.{},
    /// Whether a field, a table or a word in it had another name (filled by
    /// `describe`): what a name that is not there costs is this one branch.
    renamed_inside: bool = false,
    /// Category for grouping in "Add Component" menu.
    category: []const u8 = "General",
    /// Icon identifier (future use).
    icon: []const u8 = "",
    /// Tooltip / description.
    description: []const u8 = "",
    /// The words people use for it that its name, its category and its
    /// description lack ("collision" for a Collider): what the editor's "Add
    /// component" finds it by. Never shown, never written to a file.
    also: []const u8 = "",
    /// Size of the component struct in bytes.
    size: usize,
    /// Alignment of the component struct (at most `max_component_alignment`).
    alignment: usize,
    /// Field descriptors for each exposed field.
    fields: []const FieldDescriptor,
    /// Row tables inside the component (`Reactions`, `Variables`), in the order
    /// they are written after the plain fields. Usually empty.
    rows: []const RowsDescriptor = &.{},
    /// The bytes of a default-initialised instance (`T{}`), exactly `size` long,
    /// so a component can be added with its defaults without knowing the type.
    /// `null` means "zero-filled" (hand-written metas in tests).
    default_bytes: ?[]const u8 = null,

    /// Find a field descriptor by name, or by a name it had before.
    pub fn field(self: *const ComponentMeta, name: []const u8) ?*const FieldDescriptor {
        if (fieldIn(self.fields, name)) |descriptor| return descriptor;
        if (!self.renamed_inside) return null;
        return fieldThatWas(self.name, self.fields, name);
    }

    /// Find a row table by name (`reactions`, `vars`), or by one it had before.
    pub fn rowTable(self: *const ComponentMeta, name: []const u8) ?*const RowsDescriptor {
        for (self.rows) |*descriptor| {
            if (std.mem.eql(u8, descriptor.name, name)) return descriptor;
        }
        if (!self.renamed_inside) return null;
        for (self.rows) |*descriptor| {
            const old = old_name.find(descriptor.was, name) orelse continue;
            old_name.tell(.{ .kind = .field, .owner = self.name, .was = old.name, .now = descriptor.name, .since = old.since });
            return descriptor;
        }
        return null;
    }
};

/// A `[N]u8` string field's default: the text, NUL-padded. Component structs
/// use it for a default that is not the empty string
/// (`collector_tag: [32]u8 = component_meta.fixedString(32, "player")`), and
/// the matching `_len` field carries the length.
pub fn fixedString(comptime capacity: usize, comptime text: []const u8) [capacity]u8 {
    comptime {
        if (text.len >= capacity) @compileError("default string \"" ++ text ++ "\" does not fit its buffer");
        var out: [capacity]u8 = @splat(0);
        @memcpy(out[0..text.len], text);
        return out;
    }
}

/// **Fields a component grows at runtime**, per instance: the descriptors a
/// `Script` gains from the `zigame.fields { … }` its file declares
/// (`scripting/script_fields.zig`, docs/SCRIPTING.md).
///
/// The registry holds one of these, and everything generic asks it: the
/// serializer writes those fields into the scene file, `set_component`
/// validates them against their declared range, the digest covers them and the
/// drawer draws them through its ordinary field path. They are keyed by the
/// component's OWN bytes (a script's path), not by entity, so nothing has to
/// pass an entity id around to find them.
pub const DynamicFields = struct {
    ctx: *anyopaque,
    /// The extra descriptors of THIS instance. The slice must stay valid until
    /// the source is told the file changed; the offsets are relative to the
    /// component, like every other descriptor's.
    fieldsFor: *const fn (ctx: *anyopaque, meta: *const ComponentMeta, ptr: [*]const u8) []const FieldDescriptor,
    /// Write this instance's DECLARED defaults into it. Called when the set of
    /// runtime fields changes -- a `Script` that just got its path -- so a
    /// slider starts where the script said it should, and a scene file that
    /// omits the value means "the declared default" like every other field.
    applyDefaults: *const fn (ctx: *anyopaque, meta: *const ComponentMeta, ptr: [*]u8) void,
};

/// The largest component alignment the runtime stores support (`math.Vec` needs 16).
pub const max_component_alignment: usize = 16;

/// Compute a stable type ID from a type name string.
pub fn typeId(comptime T: type) u64 {
    const name = @typeName(T);
    return std.hash.Fnv1a_64.hash(name);
}

/// The non-layout facts of a component, as `describe` takes them.
pub const MetaInfo = struct {
    name: []const u8,
    /// What it was called before (`ComponentMeta.was`).
    was: []const OldName = &.{},
    category: []const u8 = "General",
    icon: []const u8 = "",
    description: []const u8 = "",
    also: []const u8 = "",
};

/// Build a complete `ComponentMeta` for `T`: every descriptor in `specs` gets its
/// `offset`/`size` (and the type-specific facts: `capacity`, `len_offset`,
/// `enum_names`, `signed`) from the struct, and `default_bytes` comes from `T{}`.
/// Mismatches between a descriptor and the struct are compile errors, so a
/// descriptor can never silently point at the wrong bytes.
pub fn describe(comptime T: type, comptime info: MetaInfo, comptime specs: []const FieldDescriptor) ComponentMeta {
    return describeWithRows(T, info, specs, &.{});
}

/// `describe` for a component that also carries row tables (`Reactions`,
/// `Variables`): every `RowsDescriptor` gets its `offset`, `stride`,
/// `capacity`, `count_offset` and `default_row` from the struct, and its row
/// fields are resolved against the ROW type — so a row descriptor naming a
/// field the row does not have is the same compile error a component's is.
pub fn describeWithRows(
    comptime T: type,
    comptime info: MetaInfo,
    comptime specs: []const FieldDescriptor,
    comptime row_specs: []const RowsDescriptor,
) ComponentMeta {
    comptime {
        if (@alignOf(T) > max_component_alignment) {
            @compileError("component " ++ @typeName(T) ++ " is over-aligned for the runtime stores (max 16)");
        }
    }
    const Holder = struct {
        const resolved = describeFields(T, specs);
        const rows = describeRows(T, row_specs);
        const instance: T = .{};
    };
    return .{
        .type_id = typeId(T),
        .name = info.name,
        .was = info.was,
        .renamed_inside = comptime renamedInside(T, info, &Holder.resolved, &Holder.rows),
        .category = info.category,
        .icon = info.icon,
        .description = info.description,
        .also = info.also,
        .size = @sizeOf(T),
        .alignment = @alignOf(T),
        .fields = &Holder.resolved,
        .rows = &Holder.rows,
        .default_bytes = std.mem.asBytes(&Holder.instance),
    };
}

/// Whether anything in the component had another name, after checking that
/// each old name can work: nobody else's in the same object, and since a release.
fn renamedInside(comptime T: type, comptime info: MetaInfo, comptime fields: []const FieldDescriptor, comptime rows: []const RowsDescriptor) bool {
    @setEvalBranchQuota(100_000);
    const where = @typeName(T);
    old_name.checkList(where, info.was);
    var renamed = fieldsRenamed(where, fields, rows);
    for (rows) |table| {
        if (fieldsRenamed(where ++ "." ++ table.name, table.fields, &.{})) renamed = true;
        old_name.checkList(where, table.was);
        for (table.was) |old| {
            checkFree(where, old, fields, rows);
            renamed = true;
        }
    }
    return renamed;
}

fn fieldsRenamed(comptime where: []const u8, comptime fields: []const FieldDescriptor, comptime rows: []const RowsDescriptor) bool {
    var renamed = false;
    for (fields) |descriptor| {
        if (descriptor.old_words.len > 0) renamed = true;
        old_name.checkList(where, descriptor.was);
        for (descriptor.was) |old| {
            checkFree(where, old, fields, rows);
            renamed = true;
        }
    }
    return renamed;
}

fn checkFree(comptime where: []const u8, comptime old: OldName, comptime fields: []const FieldDescriptor, comptime rows: []const RowsDescriptor) void {
    for (fields) |descriptor| {
        if (std.mem.eql(u8, descriptor.name, old.name)) @compileError(where ++ ": the old name '" ++ old.name ++ "' is still a field's");
    }
    for (rows) |table| {
        if (std.mem.eql(u8, table.name, old.name)) @compileError(where ++ ": the old name '" ++ old.name ++ "' is still a table's");
    }
}

/// Resolve the layout facts of every row table against `T` (see `describeWithRows`).
pub fn describeRows(comptime T: type, comptime specs: []const RowsDescriptor) [specs.len]RowsDescriptor {
    var out: [specs.len]RowsDescriptor = undefined;
    inline for (specs, 0..) |spec, index| {
        out[index] = resolveRows(T, spec);
    }
    return out;
}

fn resolveRows(comptime T: type, comptime spec: RowsDescriptor) RowsDescriptor {
    if (!@hasField(T, spec.name)) {
        @compileError("component " ++ @typeName(T) ++ " has no field '" ++ spec.name ++ "'");
    }
    const where = @typeName(T) ++ "." ++ spec.name;
    const Array = @FieldType(T, spec.name);
    const array_info = switch (@typeInfo(Array)) {
        .array => |info| info,
        else => @compileError(where ++ ": a row table must be a [N]Row array"),
    };
    const Row = array_info.child;
    if (spec.numbers and (spec.fields.len != 1 or spec.fields[0].field_type != .float))
        @compileError(where ++ ": a number list needs one float per row");
    if (@typeInfo(Row) != .@"struct") @compileError(where ++ ": a row must be a struct");
    if (!@hasField(T, spec.count_field)) {
        @compileError(where ++ ": count_field '" ++ spec.count_field ++ "' does not exist");
    }
    if (@FieldType(T, spec.count_field) != u8) {
        @compileError(where ++ ": count_field '" ++ spec.count_field ++ "' must be u8");
    }
    if (array_info.len > 255) @compileError(where ++ ": at most 255 rows fit a u8 count");
    const Holder = struct {
        const resolved = describeFields(Row, spec.fields);
        const blank: Row = .{};
    };
    var out = spec;
    out.fields = &Holder.resolved;
    out.offset = @offsetOf(T, spec.name);
    out.stride = @sizeOf(Row);
    out.capacity = array_info.len;
    out.count_offset = @offsetOf(T, spec.count_field);
    out.default_row = std.mem.asBytes(&Holder.blank);
    return out;
}

/// Resolve the layout facts of every descriptor against `T` (see `describe`).
pub fn describeFields(comptime T: type, comptime specs: []const FieldDescriptor) [specs.len]FieldDescriptor {
    var out: [specs.len]FieldDescriptor = undefined;
    inline for (specs, 0..) |spec, index| {
        out[index] = resolveField(T, spec);
    }
    return out;
}

fn resolveField(comptime T: type, comptime spec: FieldDescriptor) FieldDescriptor {
    if (!@hasField(T, spec.name)) {
        @compileError("component " ++ @typeName(T) ++ " has no field '" ++ spec.name ++ "'");
    }
    const Field = @FieldType(T, spec.name);
    const where = @typeName(T) ++ "." ++ spec.name;
    var out = spec;
    out.offset = @offsetOf(T, spec.name);
    out.size = @sizeOf(Field);
    if (spec.sent_with.len > 0 and !@hasField(T, spec.sent_with)) @compileError(where ++ ": sent_with '" ++ spec.sent_with ++ "' does not exist");
    switch (spec.field_type) {
        .float => {
            if (Field != f32 and Field != f64) @compileError(where ++ ": a .float field must be f32 or f64");
        },
        .int => switch (@typeInfo(Field)) {
            .int => |int_info| {
                if (int_info.bits != 8 and int_info.bits != 16 and int_info.bits != 32 and int_info.bits != 64) {
                    @compileError(where ++ ": a .int field must be 8, 16, 32 or 64 bits wide");
                }
                out.signed = int_info.signedness == .signed;
            },
            else => @compileError(where ++ ": a .int field must be an integer"),
        },
        .bool => {
            if (Field != bool) @compileError(where ++ ": a .bool field must be bool");
        },
        .vec2, .vec3, .vec4, .color => {
            if (Field != @Vector(4, f32)) @compileError(where ++ ": vector and color fields must be math.Vec (@Vector(4, f32))");
        },
        .string => switch (@typeInfo(Field)) {
            .array => |array_info| {
                if (array_info.child != u8) @compileError(where ++ ": a .string field must be a [N]u8 buffer");
                out.capacity = array_info.len;
                if (spec.len_field) |len_name| {
                    if (!@hasField(T, len_name)) @compileError(where ++ ": len_field '" ++ len_name ++ "' does not exist");
                    if (@FieldType(T, len_name) != u8) @compileError(where ++ ": len_field '" ++ len_name ++ "' must be u8");
                    out.len_offset = @offsetOf(T, len_name);
                }
            },
            else => @compileError(where ++ ": a .string field must be a [N]u8 buffer"),
        },
        .enum_field => switch (@typeInfo(Field)) {
            .@"enum" => |enum_info| {
                if (enum_info.mode != .exhaustive) @compileError(where ++ ": enum fields must be exhaustive");
                for (enum_info.field_values, 0..) |value, index| {
                    if (value != index) @compileError(where ++ ": enum tag values must be 0..n-1 in declaration order");
                }
                if (spec.enum_names.len == 0) {
                    out.enum_names = &nameSlices(enum_info.field_names);
                } else if (spec.enum_names.len != enum_info.field_names.len) {
                    @compileError(where ++ ": enum_names count does not match the enum");
                }
                if (@hasDecl(Field, "was")) out.old_words = &oldWords(where, out.enum_names, &Field.was);
            },
            else => @compileError(where ++ ": a .enum_field field must be an enum"),
        },
        .entity => {
            if (Field != u32) @compileError(where ++ ": a .entity field must be an Entity (u32)");
        },
    }
    return out;
}

/// Drop the sentinels so enum names have the descriptor's slice type.
fn nameSlices(comptime names: []const [:0]const u8) [names.len][]const u8 {
    var out: [names.len][]const u8 = undefined;
    inline for (names, 0..) |name, index| out[index] = name;
    return out;
}

/// An enum's old words, each checked: its new word is there and it is not.
fn oldWords(comptime where: []const u8, comptime words: []const []const u8, comptime olds: []const OldWord) [olds.len]OldWord {
    for (olds) |old| {
        old_name.checkSince(where ++ " \"" ++ old.word ++ "\"", old.since);
        var found = false;
        for (words) |word| {
            if (std.mem.eql(u8, word, old.word)) @compileError(where ++ ": the old word '" ++ old.word ++ "' is still a word");
            if (std.mem.eql(u8, word, old.now)) found = true;
        }
        if (!found) @compileError(where ++ ": '" ++ old.word ++ "' became '" ++ old.now ++ "', which is no word of it");
    }
    return olds[0..olds.len].*;
}

test {
    _ = @import("component_meta_tests.zig");
}
