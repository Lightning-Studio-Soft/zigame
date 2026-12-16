//! What a native library declares, as the engine keeps it (the rule (2)).
//!
//! `read` walks the library's `sdk.Module`, **checks every descriptor** (a size
//! that fits its type, an offset inside the struct, an alignment the stores
//! take, names that are unique and non-empty, a range that is a range) and
//! **copies** every name, tooltip, enum name and default into an arena the
//! engine owns. The `ComponentMeta`s it returns are therefore exactly the kind
//! `component_meta.describe` builds for a built-in — the registry, the
//! serializer, the schema, the inspector, Lua and the digest take them as they
//! are — and none of them points into the library, which a rebuild unloads.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sdk = @import("sdk.zig");
const guard = @import("guard.zig");

const Allocator = std.mem.Allocator;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;

comptime {
    // The SDK's field types are the engine's, in the same order: the ABI
    // carries the tag as a number.
    const engine = @typeInfo(component_meta.FieldType).@"enum".field_names;
    const native = @typeInfo(sdk.FieldType).@"enum".field_names;
    if (engine.len != native.len) @compileError("sdk.FieldType and component_meta.FieldType disagree");
    for (engine, native) |engine_name, native_name| {
        if (!std.mem.eql(u8, engine_name, native_name)) @compileError("sdk.FieldType and component_meta.FieldType disagree at " ++ engine_name);
    }
}

/// One system, as the engine calls it.
pub const System = struct {
    name: []const u8,
    run: guard.System,
};

/// A library's declarations, owned by the engine.
pub const Declared = struct {
    arena: std.heap.ArenaAllocator,
    metas: []ComponentMeta,
    /// Per meta, in the same order: where the library wants its id written.
    id_slots: []*u64,
    systems: []System,
    /// The compiler that built the library.
    zig_version: []const u8,

    pub fn deinit(self: *Declared) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The declared component called `name`, or null.
    pub fn meta(self: *const Declared, name: []const u8) ?*const ComponentMeta {
        for (self.metas) |*candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return candidate;
        }
        return null;
    }
};

/// Why a library was refused, in a sentence (`read`'s `error.Refused`).
pub const Refusal = struct {
    buffer: [320]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Refusal) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Refusal, comptime format: []const u8, args: anytype) error{Refused} {
        const text = std.fmt.bufPrint(&self.buffer, format, args) catch self.buffer[0..];
        self.len = text.len;
        return error.Refused;
    }
};

pub const ReadError = error{ Refused, OutOfMemory };

/// Where the engine's own `Transform` fields are, for the layout check.
pub const TransformLayout = sdk.TransformLayout;

/// The engine's `Transform` layout, from its metadata.
pub fn transformLayout(transform: *const ComponentMeta) TransformLayout {
    return .{
        .size = @intCast(transform.size),
        .position = @intCast(transform.field("position").?.offset),
        .rotation = @intCast(transform.field("rotation").?.offset),
        .scale = @intCast(transform.field("scale").?.offset),
    };
}

/// Read and check `module`; `refusal` says why on `error.Refused`.
pub fn read(gpa: Allocator, module: *const sdk.Module, transform: TransformLayout, refusal: *Refusal) ReadError!Declared {
    if (module.abi_version != sdk.abi_version) {
        return refusal.set("the library speaks native ABI {d}; this engine speaks {d} (rebuild it with this engine)", .{ module.abi_version, sdk.abi_version });
    }
    if (!std.meta.eql(module.transform, transform)) {
        return refusal.set("the library's zigame.Transform layout ({d} bytes, fields at {d}/{d}/{d}) is not this engine's ({d} bytes, {d}/{d}/{d})", .{
            module.transform.size, module.transform.position, module.transform.rotation, module.transform.scale,
            transform.size,        transform.position,        transform.rotation,        transform.scale,
        });
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    const components = module.components[0..module.component_count];
    const metas = try allocator.alloc(ComponentMeta, components.len);
    const id_slots = try allocator.alloc(*u64, components.len);
    for (components, 0..) |*desc, index| {
        metas[index] = try readComponent(allocator, desc, refusal);
        id_slots[index] = desc.type_id_out;
        for (metas[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, metas[index].name)) return refusal.set("two components are called \"{s}\"", .{earlier.name});
        }
    }

    const declared_systems = module.systems[0..module.system_count];
    const systems = try allocator.alloc(System, declared_systems.len);
    for (declared_systems, 0..) |desc, index| {
        const name = desc.name.slice();
        if (name.len == 0) return refusal.set("system {d} has no name", .{index});
        systems[index] = .{ .name = try allocator.dupe(u8, name), .run = desc.run };
    }

    // Every allocation BEFORE the arena is copied into the result: one made
    // while building the literal would land in this function's copy only (and
    // leak, when it is the arena's first).
    const zig_version = try allocator.dupe(u8, module.zig_version.slice());
    return .{
        .arena = arena,
        .metas = metas,
        .id_slots = id_slots,
        .systems = systems,
        .zig_version = zig_version,
    };
}

fn readComponent(allocator: Allocator, desc: *const sdk.ComponentDesc, refusal: *Refusal) ReadError!ComponentMeta {
    const name = desc.name.slice();
    if (name.len == 0) return refusal.set("a component has no name", .{});
    if (desc.size == 0) return refusal.set("component \"{s}\" is empty", .{name});
    if (desc.alignment == 0 or !std.math.isPowerOfTwo(desc.alignment) or desc.alignment > component_meta.max_component_alignment) {
        return refusal.set("component \"{s}\" has alignment {d}; the stores take 1, 2, 4, 8 or 16", .{ name, desc.alignment });
    }
    if (desc.size % desc.alignment != 0) return refusal.set("component \"{s}\": size {d} is not a multiple of its alignment {d}", .{ name, desc.size, desc.alignment });

    const fields = try allocator.alloc(FieldDescriptor, desc.field_count);
    for (desc.fields[0..desc.field_count], 0..) |*field_desc, index| {
        fields[index] = try readField(allocator, name, desc.size, field_desc, refusal);
        for (fields[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, fields[index].name)) return refusal.set("component \"{s}\" describes \"{s}\" twice", .{ name, earlier.name });
        }
    }
    return .{
        .type_id = typeIdOf(name, desc.size, desc.alignment, fields),
        .name = try allocator.dupe(u8, name),
        .category = try allocator.dupe(u8, desc.category.slice()),
        .description = try allocator.dupe(u8, desc.description.slice()),
        .size = desc.size,
        .alignment = desc.alignment,
        .fields = fields,
        .default_bytes = try allocator.dupe(u8, desc.default_bytes[0..desc.size]),
    };
}

fn readField(allocator: Allocator, component: []const u8, struct_size: u32, desc: *const sdk.FieldDesc, refusal: *Refusal) ReadError!FieldDescriptor {
    const name = desc.name.slice();
    if (name.len == 0) return refusal.set("component \"{s}\" has a field with no name", .{component});
    const raw_type: u32 = @backingInt(desc.field_type);
    if (raw_type >= @typeInfo(sdk.FieldType).@"enum".field_names.len) {
        return refusal.set("{s}.{s}: field type {d} does not exist", .{ component, name, raw_type });
    }
    const native_type: sdk.FieldType = @fromBackingInt(raw_type);
    const field_type: component_meta.FieldType = switch (native_type) {
        inline else => |tag| @field(component_meta.FieldType, @tagName(tag)),
    };
    if (@as(u64, desc.offset) + desc.size > struct_size) {
        return refusal.set("{s}.{s}: bytes {d}..{d} are outside the {d}-byte struct", .{ component, name, desc.offset, @as(u64, desc.offset) + desc.size, struct_size });
    }
    const size_ok = switch (field_type) {
        .float => desc.size == 4 or desc.size == 8,
        .int => desc.size == 1 or desc.size == 2 or desc.size == 4 or desc.size == 8,
        .bool => desc.size == 1,
        .vec2, .vec3, .vec4, .color => desc.size == 16,
        .string => desc.size >= 1 and desc.capacity == desc.size,
        .enum_field => (desc.size == 1 or desc.size == 2 or desc.size == 4 or desc.size == 8) and desc.enum_count >= 1,
        .entity => desc.size == 4,
    };
    if (!size_ok) return refusal.set("{s}.{s}: {d} bytes is not a {s} field", .{ component, name, desc.size, @tagName(field_type) });
    if (!(desc.min <= desc.max)) return refusal.set("{s}.{s}: min {d} is not at or below max {d}", .{ component, name, desc.min, desc.max });

    const has_len = desc.flags & sdk.field_has_len != 0;
    if (has_len and (field_type != .string or @as(u64, desc.len_offset) + 1 > struct_size)) {
        return refusal.set("{s}.{s}: its length byte is outside the struct", .{ component, name });
    }
    var enum_names: []const []const u8 = &.{};
    if (field_type == .enum_field) {
        const names = try allocator.alloc([]const u8, desc.enum_count);
        for (desc.enum_names[0..desc.enum_count], 0..) |variant, index| {
            if (variant.len == 0) return refusal.set("{s}.{s}: enum variant {d} has no name", .{ component, name, index });
            names[index] = try allocator.dupe(u8, variant.slice());
        }
        enum_names = names;
    }
    return .{
        .name = try allocator.dupe(u8, name),
        .display_name = try allocator.dupe(u8, desc.display_name.slice()),
        .field_type = field_type,
        .offset = desc.offset,
        .size = desc.size,
        .min = desc.min,
        .max = desc.max,
        .speed = desc.speed,
        .tooltip = try allocator.dupe(u8, desc.tooltip.slice()),
        .enum_names = enum_names,
        // Only an integer has a sign; every other descriptor keeps the
        // default the engine's `describe` leaves (true).
        .signed = if (field_type == .int) desc.flags & sdk.field_signed != 0 else true,
        .len_field = if (has_len) try allocator.dupe(u8, desc.len_field.slice()) else null,
        .len_offset = if (has_len) desc.len_offset else null,
        .capacity = if (field_type == .string) desc.capacity else 0,
        .quaternion = desc.flags & sdk.field_quaternion != 0,
    };
}

/// A native component's store id: FNV-1a over `native:`, its name and its
/// layout. The same struct gets the same id in every process and after every
/// rebuild that leaves it alone; a changed struct gets a new one, and so a new
/// store (D30 (2), (8)).
pub fn typeIdOf(name: []const u8, size: u32, alignment: u32, fields: []const FieldDescriptor) u64 {
    var hasher: std.hash.Fnv1a_64 = .init();
    hasher.update("native:");
    hasher.update(name);
    hashNumber(&hasher, size);
    hashNumber(&hasher, alignment);
    for (fields) |descriptor| {
        hasher.update(descriptor.name);
        hashNumber(&hasher, @backingInt(descriptor.field_type));
        hashNumber(&hasher, descriptor.offset);
        hashNumber(&hasher, descriptor.size);
        hashNumber(&hasher, descriptor.capacity);
        hashNumber(&hasher, descriptor.len_offset orelse std.math.maxInt(u64));
        hashNumber(&hasher, @intFromBool(descriptor.signed));
        hashNumber(&hasher, descriptor.enum_names.len);
    }
    const id = hasher.final();
    // 0 means "none" across the boundary (`WorldApi.find`).
    return if (id == 0) 1 else id;
}

fn hashNumber(hasher: *std.hash.Fnv1a_64, value: u64) void {
    const little = std.mem.nativeToLittle(u64, value);
    hasher.update(std.mem.asBytes(&little));
}
