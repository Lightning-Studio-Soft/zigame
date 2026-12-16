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

test {
    std.testing.refAllDecls(@This());
    _ = @import("player_slot_tests.zig");
}
