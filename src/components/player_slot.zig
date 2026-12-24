//! **PlayerSlot** — "this entity is driven by player N" (docs/NETWORKING.md →
//! "Players").
//!
//! A session has `input.max_players` player slots, each with its own action
//! state fed from the same input map: slot 1 is `zigame.input`, the others
//! `zigame.input.player(n)`. This component says which slot an entity belongs
//! to, so a script can read its own player's input generically
//! (`zigame.input.player(self:get("PlayerSlot").slot)`), the netcode knows
//! which entity each peer drives, and `zigame check` can say when two entities
//! claim the same slot. Data only: nothing ticks it.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const input = @import("../scripting/input.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// The most players a session has (`scripting/input.zig`).
pub const max_players: u8 = input.max_players;

pub const PlayerSlot = struct {
    /// Which player drives this entity, counted from 1.
    slot: u8 = 1,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "slot", .display_name = "Player", .field_type = .int, .min = 1, .max = @floatFromInt(max_players), .tooltip = "Which player drives this entity, from 1: the slot zigame.input.player(n) reads and a network peer is given." },
};

pub const meta = component_meta.describe(PlayerSlot, .{
    .name = "PlayerSlot",
    .category = "Behaviour",
    .description = "Marks the entity player N drives: the input slot its script reads and the one a network peer is assigned.",
}, &fields);

/// The player `entity` belongs to: its own `PlayerSlot`'s or its nearest
/// ancestor's, 0 for none (the world).
pub fn ownerOf(world: *const World, entity: Entity) u8 {
    var current: ?Entity = entity;
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth > 64) return 0;
        if (world.getComponent(at, PlayerSlot)) |slot| return slot.slot;
        current = world.getParent(at);
    }
    return 0;
}

/// The entity player `slot` drives: of those that name it the one that walks or
/// steers (`isDriven`) before a chest of theirs, then the oldest id; null for
/// none.
pub fn playerOf(world: *const World, slot: u8) ?Entity {
    if (slot == 0) return null;
    var found: ?Entity = null;
    var found_driven = false;
    for (world.entitiesWith(PlayerSlot)) |entity| {
        const named = world.getComponent(entity, PlayerSlot) orelse continue;
        if (named.slot != slot) continue;
        const driven = isDriven(world, entity);
        if (found) |best| {
            if (found_driven != driven) {
                if (found_driven) continue;
            } else if (entity > best) continue;
        }
        found = entity;
        found_driven = driven;
    }
    return found;
}

/// Whether the engine walks or steers it by somebody's keys.
fn isDriven(world: *const World, entity: Entity) bool {
    inline for (.{
        @import("character_body.zig").CharacterBody,
        @import("player_controller.zig").PlayerController,
        @import("vehicle.zig").Vehicle,
        @import("fighter.zig").Fighter,
    }) |Driven| {
        if (world.getComponent(entity, Driven) != null) return true;
    }
    return false;
}

/// Everything player `slot` drives: the entities that name it and all under
/// them, in entity order from the oldest root, as many as `out` takes.
pub fn entitiesOf(world: *const World, slot: u8, out: []Entity) []Entity {
    var count: usize = 0;
    if (slot == 0) return out[0..0];
    for (world.entitiesWith(PlayerSlot)) |entity| {
        const named = world.getComponent(entity, PlayerSlot) orelse continue;
        if (named.slot != slot or count == out.len) continue;
        out[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, out[0..count], {}, std.sort.asc(Entity));
    var next: usize = 0;
    while (next < count) : (next += 1) {
        const children = world.getChildren(out[next]) orelse continue;
        for (children) |child| {
            if (count == out.len) return out[0..count];
            if (world.getComponent(child, PlayerSlot) != null) continue;
            out[count] = child;
            count += 1;
        }
    }
    return out[0..count];
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("player_slot_tests.zig");
}
