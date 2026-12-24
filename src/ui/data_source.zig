//! **A component as a list's rows** (docs/UI.md -> "Lists"): what the game
//! already keeps, shown with no script and no copy to look after.
//!
//! ```
//! "items": "Player/Inventory.items"   the rows of a component's table
//! "items": "Inventory.items"          …of the first entity that has one
//! "items": "*/Health"                 a row for every entity with a Health
//! ```
//!
//! The Component Registry says what a component holds, so a component nobody
//! had written when this was is a list's source too. A row's values carry the
//! fields' own names; a colour is `#rrggbbaa`, a vector is `size.x`, `size.y`,
//! and an entity is its name. A row made of an entity also has its `name` and,
//! as its `id`, its number, so it stays the same row when others come and go.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const theme_mod = @import("theme.zig");
const bindings = @import("bindings.zig");
const data = @import("data.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;

/// What an address says, before anything is looked up.
pub const Address = struct {
    /// The entity's name; `*` for every one; empty for the first that fits.
    entity: []const u8 = "",
    component: []const u8,
    /// The component's table; empty for the component itself (with `*`).
    table: []const u8 = "",

    /// Null when `source` has not the shape of one: a table's plain name.
    pub fn of(source: []const u8) ?Address {
        var rest = source;
        var entity: []const u8 = "";
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            entity = rest[0..slash];
            rest = rest[slash + 1 ..];
            if (entity.len == 0) return null;
        }
        if (std.mem.eql(u8, entity, "*")) {
            if (rest.len == 0 or std.mem.indexOfScalar(u8, rest, '.') != null) return null;
            return .{ .entity = entity, .component = rest };
        }
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
        if (dot == 0 or dot + 1 == rest.len) return null;
        return .{ .entity = entity, .component = rest[0..dot], .table = rest[dot + 1 ..] };
    }

    pub fn isEveryEntity(self: Address) bool {
        return std.mem.eql(u8, self.entity, "*");
    }
};

/// Why an address has no rows; what `zigame check` says about it.
pub const Miss = enum { component, table, entity };

/// What is wrong with an address, or null when it has rows to give (none yet
/// included).
pub fn missing(world: ?*const World, registry: *const ComponentRegistry, address: Address) ?Miss {
    const meta = registry.getMetaByName(address.component) orelse return .component;
    if (!address.isEveryEntity() and meta.rowTable(address.table) == null) return .table;
    const live = world orelse return null;
    if (address.entity.len == 0 or address.isEveryEntity()) return null;
    return if (bindings.findByName(live, address.entity) == null) .entity else null;
}

/// The names of the values the rows of `address` have, without a row at hand; null
/// for a component or a table there is none of.
pub fn names(arena: std.mem.Allocator, registry: *const ComponentRegistry, address: Address) error{OutOfMemory}!?[]const []const u8 {
    const meta = registry.getMetaByName(address.component) orelse return null;
    const fields = if (address.isEveryEntity()) meta.fields else (meta.rowTable(address.table) orelse return null).fields;
    var out: std.ArrayList([]const u8) = .empty;
    for (fields) |*field| switch (field.field_type) {
        .vec2, .vec3, .vec4 => for (lane_names[0..field.field_type.lanes()]) |axis| {
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}.{s}", .{ field.name, axis }));
        },
        else => try out.append(arena, field.name),
    };
    if (address.isEveryEntity()) try out.appendSlice(arena, &.{ "name", data.id_field });
    return out.items;
}

/// What `read` would be made from now, as one number: while it is the same, so
/// are the rows. A look at the components' own bytes costs a small part of
/// reading them.
pub fn fingerprint(world: *const World, registry: *const ComponentRegistry, address: Address) u64 {
    var hasher = std.hash.Wyhash.init(11);
    const meta = registry.getMetaByName(address.component) orelse return 1;
    if (address.isEveryEntity()) {
        var iter = world.entityIterator();
        while (iter.next()) |entity| {
            const base = world.getComponentByMeta(entity, meta) orelse continue;
            hasher.update(std.mem.asBytes(&entity));
            hasher.update(world.getName(entity) orelse "");
            hasher.update(base[0..meta.size]);
        }
        return hasher.final() | 1;
    }
    const owner = (if (address.entity.len != 0) bindings.findByName(world, address.entity) else bindings.firstWith(world, meta)) orelse return 1;
    const base = world.getComponentByMeta(owner, meta) orelse return 1;
    hasher.update(std.mem.asBytes(&owner));
    hasher.update(base[0..meta.size]);
    return hasher.final() | 1;
}

/// The rows `address` means in `world` now, in `arena`; null when nothing
/// answers to it. The words are borrowed from the components.
pub fn read(
    arena: std.mem.Allocator,
    world: *const World,
    registry: *const ComponentRegistry,
    address: Address,
) error{OutOfMemory}!?[]const []const data.Field {
    const meta = registry.getMetaByName(address.component) orelse return null;
    if (address.isEveryEntity()) return try entityRows(arena, world, meta);
    const table = meta.rowTable(address.table) orelse return null;
    const owner = if (address.entity.len != 0)
        bindings.findByName(world, address.entity) orelse return null
    else
        bindings.firstWith(world, meta) orelse return null;
    const base = world.getComponentByMeta(owner, meta) orelse return null;
    const count = field_access.rowCount(base, table);
    const rows = try arena.alloc([]const data.Field, count);
    for (rows, 0..) |*row, index| {
        var builder = data.RowBuilder{ .arena = arena };
        const at = field_access.rowPtr(base, table, index);
        for (table.fields) |*field| try addField(&builder, world, at, field);
        row.* = builder.fields.items;
    }
    return rows;
}

fn entityRows(arena: std.mem.Allocator, world: *const World, meta: *const ComponentMeta) error{OutOfMemory}![]const []const data.Field {
    var found: std.ArrayList(Entity) = .empty;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (world.hasComponentByMeta(entity, meta)) try found.append(arena, entity);
    }
    std.mem.sort(Entity, found.items, {}, std.sort.asc(Entity));
    const rows = try arena.alloc([]const data.Field, @min(found.items.len, data.max_rows));
    for (rows, found.items[0..rows.len]) |*row, entity| {
        var builder = data.RowBuilder{ .arena = arena };
        const base = world.getComponentByMeta(entity, meta) orelse {
            row.* = &.{};
            continue;
        };
        for (meta.fields) |*field| try addField(&builder, world, base, field);
        // Last, so an entity's own name and number win over a field's.
        try builder.add("name", .{ .text = world.getName(entity) orelse "" });
        try builder.add(data.id_field, .{ .number = @floatFromInt(entity) });
        row.* = builder.fields.items;
    }
    return rows;
}

const lane_names = [4][]const u8{ "x", "y", "z", "w" };

fn addField(builder: *data.RowBuilder, world: *const World, base: [*]const u8, field: *const FieldDescriptor) error{OutOfMemory}!void {
    switch (field.field_type) {
        .float => try builder.add(field.name, .ofNumber(field_access.readFloat(base, field))),
        .int => try builder.add(field.name, .{ .number = @floatFromInt(field_access.readInt(base, field)) }),
        .bool => try builder.add(field.name, .{ .boolean = field_access.readBool(base, field) }),
        .string => try builder.add(field.name, .{ .text = field_access.readString(base, field) }),
        .enum_field => try builder.add(field.name, .{ .text = field_access.readEnumName(base, field) orelse "" }),
        .entity => {
            const entity = field_access.readEntity(base, field);
            if (entity == sparse_set.null_entity) return builder.add(field.name, .none);
            const name = world.getName(entity) orelse
                return builder.add(field.name, .{ .number = @floatFromInt(entity) });
            try builder.add(field.name, .{ .text = name });
        },
        .color => {
            const hex = try builder.arena.create([10]u8);
            try builder.add(field.name, .{ .text = theme_mod.formatHex(field_access.readLanes(base, field), hex) });
        },
        .vec2, .vec3, .vec4 => {
            const lanes = field_access.readLanes(base, field);
            for (lanes[0..field.field_type.lanes()], lane_names[0..field.field_type.lanes()]) |lane, axis| {
                const joined = try builder.joined(field.name, axis) orelse continue;
                try builder.add(joined, .{ .number = lane });
            }
        },
    }
}

test {
    _ = @import("data_source_tests.zig");
}
