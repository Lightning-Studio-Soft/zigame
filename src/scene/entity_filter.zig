//! **The scene tree's filter grammar** — what the drawer's filter field reads
//! and what the `select` op's `filter` selects by, so "show me the enemies" in
//! the tree and "select every enemy" from the agent are one rule.
//!
//! | Text | Matches |
//! | --- | --- |
//! | (empty) | everything |
//! | `#12` | the entity whose id is exactly 12 |
//! | `@enemy` | `Tag.value` contains "enemy" (case-insensitive) |
//! | `%player` | the collision layer (`Collider.layer`, else `CharacterBody.layer`; empty is `default`) contains "player" |
//! | `:rigid` | the entity has a component whose registered name contains "rigid" |
//! | `crate` | the name contains "crate" (case-insensitive), or — for an all-digit needle — the id contains it |
//!
//! A sigil with nothing after it matches everything, so the list does not blink
//! empty while the sigil is being typed.
//!
//! Pure over a `World`: core tier, no dvui, browser-clean.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const ComponentMeta = component_meta.ComponentMeta;

/// A parsed filter string.
pub const Filter = struct {
    pub const Kind = enum { all, id, tag, layer, component, name };

    kind: Kind = .all,
    needle: []const u8 = "",
    /// Parsed once for `.id`; `null` when the digits did not parse.
    id: ?Entity = null,

    /// Split a raw filter field into its kind and its needle.
    pub fn parse(text: []const u8) Filter {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return .{};
        const rest = trimmed[1..];
        return switch (trimmed[0]) {
            '#' => if (rest.len == 0) .{} else .{
                .kind = .id,
                .needle = rest,
                .id = std.fmt.parseInt(Entity, rest, 10) catch null,
            },
            '@' => if (rest.len == 0) .{} else .{ .kind = .tag, .needle = rest },
            '%' => if (rest.len == 0) .{} else .{ .kind = .layer, .needle = rest },
            ':' => if (rest.len == 0) .{} else .{ .kind = .component, .needle = rest },
            else => .{ .kind = .name, .needle = trimmed },
        };
    }

    /// True when nothing is filtered out.
    pub fn isAll(self: Filter) bool {
        return self.kind == .all;
    }
};

/// The layer an empty `layer` field means (docs/PHYSICS.md → "Collision
/// layers").
pub const default_layer = "default";

/// **The collision layer `entity` is on**, or null when it has neither a
/// `Collider` nor a `CharacterBody` (nothing collides, so it has no layer). A
/// `Collider` wins when it has both — it is the shape the layer matrix is
/// applied to — and an empty field is `default`.
pub fn layerOf(world: *const World, entity: Entity) ?[]const u8 {
    if (world.getComponent(entity, components.Collider)) |collider| {
        const layer = collider.getLayer();
        return if (layer.len == 0) default_layer else layer;
    }
    if (world.getComponent(entity, components.CharacterBody)) |character| {
        const layer = character.getLayer();
        return if (layer.len == 0) default_layer else layer;
    }
    return null;
}

/// `Tag.value`, or null when the entity has no `Tag` (or an empty one).
pub fn tagOf(world: *const World, entity: Entity) ?[]const u8 {
    const tag = world.getComponent(entity, components.Tag) orelse return null;
    const value = tag.slice();
    return if (value.len == 0) null else value;
}

/// Does `entity` match `filter` on its own (the tree keeps ancestors of a
/// match itself)? `metas` is the registry's list, used only by `:Component`.
pub fn matches(world: *const World, metas: []const ComponentMeta, entity: Entity, filter: Filter) bool {
    return switch (filter.kind) {
        .all => true,
        .id => filter.id != null and filter.id.? == entity,
        .tag => blk: {
            const tag = world.getComponent(entity, components.Tag) orelse break :blk false;
            break :blk containsIgnoreCase(tag.slice(), filter.needle);
        },
        .layer => blk: {
            const layer = layerOf(world, entity) orelse break :blk false;
            break :blk containsIgnoreCase(layer, filter.needle);
        },
        .component => blk: {
            for (metas) |*meta| {
                if (!containsIgnoreCase(meta.name, filter.needle)) continue;
                if (world.hasComponentByMeta(entity, meta)) break :blk true;
            }
            break :blk false;
        },
        .name => blk: {
            const name = world.getName(entity) orelse "";
            if (containsIgnoreCase(name, filter.needle)) break :blk true;
            // A numeric needle also matches the id, which is how the flat list
            // the tree replaced behaved.
            for (filter.needle) |byte| {
                if (!std.ascii.isDigit(byte)) break :blk false;
            }
            var id_buffer: [12]u8 = undefined;
            const id_text = std.fmt.bufPrint(&id_buffer, "{d}", .{entity}) catch break :blk false;
            break :blk std.mem.indexOf(u8, id_text, filter.needle) != null;
        },
    };
}

/// ASCII case-insensitive substring test.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

/// **Every entity `filter` matches, in ascending id order**, appended to
/// `out` — what `select` with a `filter` selects. An `.all` filter matches
/// nothing here: "select everything" is not what an empty field means.
pub fn collect(
    allocator: std.mem.Allocator,
    world: *const World,
    metas: []const ComponentMeta,
    filter: Filter,
    out: *std.ArrayList(Entity),
) error{OutOfMemory}!void {
    if (filter.isAll()) return;
    const first = out.items.len;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (matches(world, metas, entity, filter)) try out.append(allocator, entity);
    }
    std.mem.sort(Entity, out.items[first..], {}, std.sort.asc(Entity));
}

test {
    _ = @import("entity_filter_tests.zig");
}
