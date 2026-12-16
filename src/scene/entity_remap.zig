//! Typed entity references share one remapping path across subtree duplication,
//! prefab expansion and additive scene imports. Ordinary text is never an ID.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const access = @import("../ecs/field_access.zig");
const meta_mod = @import("../ecs/component_meta.zig");

pub const Entity = world_mod.Entity;
pub const Map = std.AutoHashMap(Entity, Entity);
pub const External = enum { keep, clear, reject };
pub const Error = error{UnknownEntityReference};

/// Rewrite references on one destination entity after every destination ID
/// exists. External references may remain, be cleared, or invalidate an import.
pub fn entity(world: *world_mod.World, registry: *const registry_mod.ComponentRegistry, target: Entity, mapping: *const Map, external: External) Error!void {
    for (registry.allMetas()) |*meta| {
        const bytes = world.getComponentByMetaMut(target, meta) orelse continue;
        try component(registry, meta, bytes, mapping, external);
    }
}

/// Rewrite the references inside ONE component's bytes — its own fields, the
/// runtime fields the registry answers for it and its row tables. The bytes
/// need not live in a world: a prefab diff remaps a scratch copy of the
/// prefab's value into the scene's ids before comparing (scene/prefab.zig).
pub fn component(registry: *const registry_mod.ComponentRegistry, meta: *const meta_mod.ComponentMeta, bytes: [*]u8, mapping: *const Map, external: External) Error!void {
    try fields(bytes, meta.fields, mapping, external);
    try fields(bytes, registry.extraFields(meta, bytes), mapping, external);
    for (meta.rows) |*table| {
        for (0..access.rowCount(bytes, table)) |index| {
            try fields(access.rowPtrMut(bytes, table, index), table.fields, mapping, external);
        }
    }
}

fn fields(bytes: [*]u8, descriptors: []const meta_mod.FieldDescriptor, mapping: *const Map, external: External) Error!void {
    for (descriptors) |*descriptor| {
        if (descriptor.field_type != .entity) continue;
        const original = access.readEntity(bytes, descriptor);
        if (original == world_mod.null_entity) continue;
        const replacement = mapping.get(original) orelse switch (external) {
            .keep => continue,
            .clear => world_mod.null_entity,
            .reject => return error.UnknownEntityReference,
        };
        access.writeEntity(bytes, descriptor, replacement);
    }
}

test {
    _ = @import("entity_remap_tests.zig");
}
