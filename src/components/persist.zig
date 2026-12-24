//! **Persist** — "this entity is part of a saved game"
//! (docs/PROJECT_FORMAT.md → "Saves").
//!
//! `zigame.save.write(slot)` records the scene's game variables and **every
//! entity carrying this component**, with all of its components. Loading puts
//! them back: found by id, or re-created with that id when the game destroyed
//! them, and anything marked that the save does not know about is destroyed —
//! it did not exist when the player saved.
//!
//! **Why a component and not a flag on the entity.** A per-entity flag would
//! need a column in the World, a key in the scene format, a case in the
//! inspector and a line in the digest, and every one of those is code that
//! only this feature would use. A component gets serialisation, the JSON
//! Schema, the drawer, `set_component`, `zigame check`, the state digest and
//! MCP for free, because the registry is the spine (docs/ARCHITECTURE.md); it
//! also survives `clone.zig`, so a spawned enemy that should be saved is one
//! field on the prefab. The registry is what the engine already believes, so
//! this is the answer that stays true.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Longest label a save carries for an entity.
pub const max_key_len: usize = 31;

pub const Persist = struct {
    /// A label for this entity in the save file, so a person reading one can
    /// tell what a row is. Empty is fine: a load matches a saved entity by its
    /// id (stable across save and load, like a scene file's) when this key is
    /// the same (empty only matches empty), then by this key when that is
    /// unique, and the entity carries the saved key afterwards.
    key: [max_key_len + 1]u8 = @splat(0),
    key_len: u8 = 0,
    /// Off leaves the entity out of the save entirely — a decoration that
    /// happens to sit on a prefab that is otherwise saved.
    active: bool = true,

    /// The label ("" when it has none).
    pub fn getKey(self: *const Persist) []const u8 {
        return self.key[0..self.key_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "key", .display_name = "Key", .field_type = .string, .len_field = "key_len", .tooltip = "A label for this entity in the save file, so a person can read one. The save itself is keyed by entity id." },
    .{ .name = "active", .display_name = "Active", .field_type = .bool, .tooltip = "Off leaves this entity out of the save entirely." },
};

pub const meta = component_meta.describe(Persist, .{
    .name = "Persist",
    .category = "Behaviour",
    .description = "Marks an entity as part of a saved game: save writes all of its components, load puts them back.",
    .also = "save load",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
