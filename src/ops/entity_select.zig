//! **A selector instead of an id** (docs/PROJECT_FORMAT.md → "Many entities in
//! one call"): an `edit_entities` row, or a `get_entities` call, may name the
//! entities it means by what they are rather than one by one: `where` (a tag
//! or a name), `prefab` (every instance of a prefab file), `spawner` (the
//! copies a Spawner made) or `has` (every entity holding a component). Every
//! key given must hold. A selector that matches nothing is refused, so a typo
//! never edits nothing quietly; and a Spawner's copies are not in the scene
//! while it is stopped, so a selector naming them then says where the change
//! belongs instead.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const spawner_mod = components.spawner_mod;
const ComponentMeta = component_meta.ComponentMeta;
const Entity = api.Entity;
const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;

/// Every entity `selector` matches, in id order (at least one), or the
/// refusal in `why`.
pub fn matches(self: *Session, arena: Allocator, selector: api.EntitySelector, why: *api.SelectorWhy) error{ OutOfMemory, Refused }![]Entity {
    const holding: ?*const ComponentMeta = if (selector.has.len == 0) null else self.registry.getMetaByName(selector.has) orelse
        return why.set("has: no component \"{s}\" (get_schema lists them)", .{selector.has});
    if (selector.spawner) |spawner| try spawnerReady(self, spawner, why);

    var found: std.ArrayList(Entity) = .empty;
    var iter = self.world.entityIterator();
    while (iter.next()) |entity| {
        if (holding) |meta| {
            if (!self.world.hasComponentByMeta(entity, meta)) continue;
        }
        if (selector.name.len > 0 and !std.mem.eql(u8, self.world.getName(entity) orelse "", selector.name)) continue;
        if (selector.tag.len > 0) {
            const tag = self.world.getComponent(entity, components.Tag) orelse continue;
            if (!std.mem.eql(u8, tag.slice(), selector.tag)) continue;
        }
        if (selector.prefab.len > 0) {
            const link = self.world.getComponent(entity, components.Prefab) orelse continue;
            if (!link.isRootOf(entity) or !std.mem.eql(u8, link.getSource(), selector.prefab)) continue;
        }
        if (selector.spawner) |spawner| {
            const marker = self.world.getComponent(entity, spawner_mod.SpawnCopy) orelse continue;
            if (marker.spawner != spawner) continue;
        }
        try found.append(arena, entity);
    }
    if (found.items.len == 0) {
        var described: [200]u8 = undefined;
        return why.set("the selector ({s}) matches no entity", .{describe(selector, &described)});
    }
    return found.items;
}

/// A Spawner's copies are live only while the game plays: stopped, the
/// selector says where a change to all of them belongs.
fn spawnerReady(self: *Session, spawner: Entity, why: *api.SelectorWhy) error{Refused}!void {
    if (!self.world.isAlive(spawner)) return why.set("spawner {d} is not alive", .{spawner});
    const settings = self.world.getComponent(spawner, components.Spawner) orelse return why.set("entity {d} has no Spawner", .{spawner});
    if (self.play_state != .stopped) return;
    if (settings.prefab != sparse_set.null_entity) {
        return why.set("spawner {d}'s copies are made at Play and are not in the scene: to change them all, edit its template (entity {d}) or its variation rows (Spawner.variations); unpack_spawner makes them ordinary entities", .{ spawner, settings.prefab });
    }
    return why.set("spawner {d}'s copies are made at Play and are not in the scene: to change them all, edit its template ({s}) or its variation rows (Spawner.variations); unpack_spawner makes them ordinary entities", .{ spawner, settings.getPrefabPath() });
}

/// The selector in a few words: "tag ball, spawner 12".
pub fn describe(selector: api.EntitySelector, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var parts: usize = 0;
    const separator = ", ";
    if (selector.tag.len > 0) {
        writer.print("tag {s}", .{selector.tag}) catch {};
        parts += 1;
    }
    if (selector.name.len > 0) {
        writer.print("{s}name {s}", .{ if (parts > 0) separator else "", selector.name }) catch {};
        parts += 1;
    }
    if (selector.prefab.len > 0) {
        writer.print("{s}prefab {s}", .{ if (parts > 0) separator else "", selector.prefab }) catch {};
        parts += 1;
    }
    if (selector.spawner) |spawner| {
        writer.print("{s}spawner {d}", .{ if (parts > 0) separator else "", spawner }) catch {};
        parts += 1;
    }
    if (selector.has.len > 0) writer.print("{s}has {s}", .{ if (parts > 0) separator else "", selector.has }) catch {};
    return writer.buffered();
}

/// **Which fields differ** among `entities`: `Component.field` for every
/// field whose value is not the same in all of them, and `Component` alone
/// for a component some hold and some do not, in registry order. What a
/// summary of many similar entities needs to say.
pub fn differing(self: *Session, arena: Allocator, entities: []const Entity) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (entities.len < 2) return names.items;
    for (self.registry.allMetas()) |*meta| {
        var holders: usize = 0;
        var first: ?[*]const u8 = null;
        var differs: std.ArrayList(bool) = .empty;
        try differs.appendNTimes(arena, false, meta.fields.len);
        for (entities) |entity| {
            const ptr = self.world.getComponentByMeta(entity, meta) orelse continue;
            holders += 1;
            const base = first orelse {
                first = ptr;
                continue;
            };
            for (meta.fields, differs.items) |*descriptor, *flag| {
                if (!flag.* and !serialization.atDefault(descriptor, ptr, base)) flag.* = true;
            }
        }
        if (holders == 0) continue;
        if (holders != entities.len) {
            try names.append(arena, try std.fmt.allocPrint(arena, "{s} (held by {d} of {d})", .{ meta.name, holders, entities.len }));
            continue;
        }
        for (meta.fields, differs.items) |*descriptor, flag| {
            if (flag) try names.append(arena, try std.fmt.allocPrint(arena, "{s}.{s}", .{ meta.name, descriptor.name }));
        }
    }
    return names.items;
}
