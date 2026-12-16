//! **Copying one entity, inside a tick.**
//!
//! A `Spawner` makes enemies and a `Shooter` makes bullets, and both need the
//! same thing: a new entity carrying exactly the components of a template one.
//! `ops.duplicate` already does this for the editor, but it plans a whole
//! subtree through an allocator — the wrong shape for something that runs sixty
//! times a second inside the behaviour phase.
//!
//! This is the small version: **one entity, every registered component, byte for
//! byte, no children and no allocation beyond the entity itself.** It is generic
//! over the registry, so a component added tomorrow is copied with no change
//! here.
//!
//! Two things it deliberately does not do. It does not copy the template's
//! children (Phase 12's prefabs are the answer to "a thing made of parts"), and
//! it does not reset the runtime state inside a component — a template that has
//! been ticking hands its clone whatever state it had, which is why a template
//! is best parked somewhere inert.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const entity_remap = @import("../scene/entity_remap.zig");

pub const World = world_mod.World;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const Entity = sparse_set.Entity;

/// Copy `source` into a brand-new entity and return it, or null when the
/// template is gone or the world cannot grow. The copy keeps the template's
/// name, so the outliner reads "Bat" three times rather than "Bat_2, Bat_3".
pub fn cloneEntity(
    world: *World,
    registry: *const ComponentRegistry,
    source: Entity,
) ?Entity {
    if (!world.isAlive(source)) return null;
    const clone = world.createEntity() catch return null;
    if (world.getName(source)) |name| {
        world.setName(clone, name) catch {};
    }
    for (registry.allMetas()) |*meta| {
        const bytes = world.getComponentByMeta(source, meta) orelse continue;
        world.setComponentByMeta(clone, meta, bytes[0..meta.size]) catch {
            // Out of room for this component: the clone is still a usable
            // entity, just missing one part, and the caller sees it.
            continue;
        };
    }
    return clone;
}

/// Maximum entities copied in one `cloneTree` call (root plus descendants).
pub const max_clone_tree: usize = 64;

/// Copy `source` AND its full child subtree into new entities, preserving
/// parent-child links (capped at `max_clone_tree` entities). Entity fields
/// that point inside the subtree point at the copies.
pub fn cloneTree(
    world: *World,
    registry: *const ComponentRegistry,
    source: Entity,
) ?Entity {
    const root_clone = cloneEntity(world, registry, source) orelse return null;
    const Pair = struct { src: Entity, dst: Entity };
    var queue: [max_clone_tree]Pair = undefined;
    queue[0] = .{ .src = source, .dst = root_clone };
    var head: usize = 0;
    var tail: usize = 1;
    while (head < tail) {
        const pair = queue[head];
        head += 1;
        // Snapshot child IDs before creating entities (entity creation can reallocate stores).
        const children = world.getChildren(pair.src) orelse continue;
        var snap: [max_clone_tree]Entity = undefined;
        const count = @min(children.len, snap.len);
        @memcpy(snap[0..count], children[0..count]);
        for (snap[0..count]) |child_src| {
            if (tail >= max_clone_tree) break;
            const child_dst = cloneEntity(world, registry, child_src) orelse continue;
            world.setParent(child_dst, pair.dst) catch {};
            queue[tail] = .{ .src = child_src, .dst = child_dst };
            tail += 1;
        }
    }
    // An entity field that names an entity of the copied subtree names its
    // copy, as `ops.duplicate` does (a sword's BoneAttachment follows the new
    // knight, not the parked template); one naming anything else is kept.
    // The map lives on the stack: no allocation in a tick.
    var map_bytes: [8 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&map_bytes);
    var mapping = entity_remap.Map.init(fixed.allocator());
    mapping.ensureTotalCapacity(@intCast(tail)) catch return root_clone;
    for (queue[0..tail]) |pair| mapping.putAssumeCapacity(pair.src, pair.dst);
    for (queue[0..tail]) |pair| entity_remap.entity(world, registry, pair.dst, &mapping, .keep) catch {};
    return root_clone;
}

/// A repeatable pseudo-random number in −1 … 1 from two integers. Spawn scatter
/// has to be *varied* but not *random*: two runs of the same game must place the
/// same enemy in the same spot, so this is a hash, not a generator with state.
pub fn scatter(seed: u64, index: u64) f32 {
    var hash = seed *% 0x9E3779B97F4A7C15 +% index *% 0xBF58476D1CE4E5B9;
    hash ^= hash >> 30;
    hash *%= 0xBF58476D1CE4E5B9;
    hash ^= hash >> 27;
    hash *%= 0x94D049BB133111EB;
    hash ^= hash >> 31;
    // 24 bits is plenty of spread and keeps the float exact.
    const bits: f32 = @floatFromInt(hash & 0xFFFFFF);
    return bits / @as(f32, 0x7FFFFF) - 1.0;
}

test "the same seed and index always scatter to the same place" {
    try std.testing.expectEqual(scatter(7, 3), scatter(7, 3));
    try std.testing.expect(scatter(7, 3) != scatter(7, 4));
    for (0..64) |index| {
        const value = scatter(11, index);
        try std.testing.expect(value >= -1.0 and value <= 1.0);
    }
}
