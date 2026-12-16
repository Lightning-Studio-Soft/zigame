//! **Relevance** (interest management, docs/NETWORKING.md → "Relevance"):
//! which replicated entities a state-sync client has at all — not only how
//! soon it hears of them, which the priority accumulator decides.
//!
//! `Replicated.relevance` is a radius in metres from the client's player (the
//! mass-weighted centre of the replicated entities in its `PlayerSlot`); 0,
//! the default, is **always** — the score, the round timer, anything the whole
//! match must know. A tree decides as one: the topmost `Replicated` ancestor's
//! radius and position count for every replicated entity under it, so a
//! player's parts leave and come back together. The client's own player is
//! always relevant to it, and a client with no player yet has everything.
//!
//! An entity leaves a client's relevance only past `leave_factor` × its
//! radius, so one standing at the edge does not leave and come back every
//! snapshot. What leaves is despawned on that client (reliably), and what
//! comes back is spawned again — its components whole, then its state in full
//! against the default record (`state_sync_host.zig` → `updateRelevance`).
//!
//! Pure decisions over the world, no I/O: the host asks them once a snapshot.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const sync = @import("state_sync.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;

/// A relevant entity stays until it is this many times its radius away.
pub const leave_factor: f32 = 1.2;
/// Parents walked at most (a cycle in a stranger's scene ends here).
const max_depth: usize = 64;

/// The entity whose radius and position decide for `entity`: its topmost
/// `Replicated` ancestor, itself when it has none.
pub fn rootOf(world: *const World, entity: Entity) Entity {
    var root = entity;
    var current = world.getParent(entity);
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) break;
        if (world.getComponent(at, components.Replicated) != null) root = at;
        current = world.getParent(at);
    }
    return root;
}

/// How many parents `entity` has (spawns go parents first, leaves deepest
/// first).
pub fn depthOf(world: *const World, entity: Entity) u32 {
    var depth: u32 = 0;
    var current = world.getParent(entity);
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) break;
        current = world.getParent(at);
    }
    return depth;
}

/// The radius that decides for `root`, or null when it is always relevant
/// (0, no `Replicated`, nowhere: no `Transform`).
pub fn radiusOf(world: *const World, root: Entity) ?f32 {
    const replicated = world.getComponent(root, components.Replicated) orelse return null;
    if (!(replicated.relevance > 0)) return null;
    if (world.getComponent(root, components.Transform) == null) return null;
    return replicated.relevance;
}

/// Where the client playing `slot` is: the mass-weighted centre of the
/// replicated entities in its slot, or null when it has none.
pub fn anchorOf(world: *const World, slot: u8) ?[3]f32 {
    if (slot == 0) return null;
    var sum: [3]f32 = .{ 0, 0, 0 };
    var weight: f32 = 0;
    for (world.entitiesWith(components.Replicated)) |entity| {
        if (sync.ownerSlot(world, entity) != slot) continue;
        const mass: f32 = if (world.getComponent(entity, components.RigidBody)) |body| @max(body.mass, 0.001) else 1;
        const position: [4]f32 = world_matrices.positionOf(world, entity);
        for (&sum, position[0..3]) |*lane, value| lane.* += value * mass;
        weight += mass;
    }
    if (!(weight > 0)) return null;
    return .{ sum[0] / weight, sum[1] / weight, sum[2] / weight };
}

/// The distance from `anchor` to `root`, metres.
pub fn distanceTo(world: *const World, root: Entity, anchor: [3]f32) f32 {
    const position: [4]f32 = world_matrices.positionOf(world, root);
    var squared: f32 = 0;
    for (anchor, position[0..3]) |value, here| {
        const delta = here - value;
        squared += delta * delta;
    }
    return @sqrt(squared);
}

/// **Whether the client playing `slot` (its player at `anchor`) should have
/// `entity`**, given whether it has its tree now (`was_in`: the radius to
/// leave is `leave_factor` times the one to enter).
pub fn decide(world: *const World, entity: Entity, slot: u8, anchor: ?[3]f32, was_in: bool) bool {
    if (slot != 0 and sync.ownerSlot(world, entity) == slot) return true;
    const root = rootOf(world, entity);
    const radius = radiusOf(world, root) orelse return true;
    const at = anchor orelse return true;
    const limit = if (was_in) radius * leave_factor else radius;
    return distanceTo(world, root, at) <= limit;
}

test {
    _ = @import("relevance_tests.zig");
}
