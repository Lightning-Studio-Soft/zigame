//! **Prefab** — "this entity came from a prefab file" (docs/PROJECT_FORMAT.md → "Prefabs").
//!
//! A prefab is a scene file with one root under `prefabs/`; a scene that uses
//! one stores an **instance**: one entry naming the file, the ids its entities
//! have in this scene, and only what differs from the prefab. The loader
//! (`scene/prefab.zig`) expands that entry into ordinary entities, and every
//! one of them carries this component so the engine can tell, later, which
//! entity of the prefab it is:
//!
//! - on the instance ROOT, `source` names the prefab file and `root` is itself;
//! - on every other entity of the instance, `source` is empty and `root` is the
//!   instance root;
//! - `local` is the id the entity has INSIDE the prefab file, which is what the
//!   scene file's `ids` and `overrides` are keyed by.
//!
//! **Why a component and not a column in the World.** For the same reason
//! `Persist` is one: serialisation, the play snapshot, the state digest,
//! `duplicate`'s reference remapping, `get_entity` and the drawer all come for
//! free. `root` is an `entity` field, so duplicating a whole instance remaps it
//! to the copy's root and the copy is a second instance with no code here.
//!
//! **It never reaches a scene file as a component.** Saving collapses every
//! instance back into its one entry (`scene/prefab.zig` → `writeDocument`); a
//! link that no longer describes an instance (a copied member, an entity moved
//! out of one) is dropped on that save. It is written as a component only in
//! the EXPANDED form — the play snapshot and `snapshots/*.json` — which load
//! back exactly because it is there.
//!
//! Its category is `Prefab`, which the drawer's Add-component picker does not
//! list: a link is made by `make_prefab` and `instantiate`, never by hand.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Entity = sparse_set.Entity;

/// Longest prefab path a link can name (`prefabs/enemies/goblin.json`) — the
/// same ceiling a scene path has everywhere else.
pub const max_source_len: usize = 127;

pub const Prefab = struct {
    /// The prefab file, project-relative (`prefabs/player.json`). Set on the
    /// instance root only; empty on every other entity of the instance.
    source: [max_source_len + 1]u8 = @splat(0),
    source_len: u8 = 0,
    /// The instance root this entity belongs to (itself, on the root).
    root: Entity = sparse_set.null_entity,
    /// This entity's id inside the prefab file.
    local: u32 = 0,

    /// The prefab file ("" on a member that is not the root).
    pub fn getSource(self: *const Prefab) []const u8 {
        return self.source[0..self.source_len];
    }

    /// Set the prefab file; a path longer than `max_source_len` is refused.
    pub fn setSource(self: *Prefab, path: []const u8) error{PathTooLong}!void {
        if (path.len > max_source_len) return error.PathTooLong;
        @memset(&self.source, 0);
        @memcpy(self.source[0..path.len], path);
        self.source_len = @intCast(path.len);
    }

    /// A link for one entity of an instance: `source` only on the root.
    pub fn link(source: []const u8, root: Entity, local: u32) error{PathTooLong}!Prefab {
        var value = Prefab{ .root = root, .local = local };
        try value.setSource(source);
        return value;
    }

    /// True on an instance root: it names a file and it is its own root.
    pub fn isRootOf(self: *const Prefab, entity: Entity) bool {
        return self.source_len > 0 and self.root == entity;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "source", .display_name = "Source", .field_type = .string, .len_field = "source_len", .tooltip = "The prefab file this instance was made from, e.g. prefabs/player.json. Set on the instance root only." },
    .{ .name = "root", .display_name = "Root", .field_type = .entity, .tooltip = "The instance root this entity belongs to (itself, on the root)." },
    .{ .name = "local", .display_name = "Prefab id", .field_type = .int, .min = 0, .tooltip = "This entity's id inside the prefab file: what the scene file's ids and overrides are keyed by." },
};

pub const meta = component_meta.describe(Prefab, .{
    .name = "Prefab",
    .category = "Prefab",
    .description = "Marks an entity as part of a prefab instance: which file, which instance and which of the prefab's entities it is. Written by make_prefab and instantiate; a saved scene stores the instance as one entry instead.",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
