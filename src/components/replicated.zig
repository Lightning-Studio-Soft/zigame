//! **Replicated** — this entity is part of a networked game's shared state
//! (docs/NETWORKING.md → "State sync").
//!
//! In a match run in **state sync** (`zigame net host --model state_sync`),
//! the host simulates and every client draws: the host sends, many times a
//! second, what changed about each `Replicated` entity — the components and
//! fields `fields` names, quantised by what the registry says about each
//! field (a position to the millimetre, a rotation in 32 bits, a bounded
//! number over its range) and as a difference from what that client last
//! acknowledged. A client draws the others about 100 ms in the past,
//! smoothly, and predicts its own player (the entities under the
//! `PlayerSlot` it plays) from its own keys.
//!
//! `fields` is a comma-separated list: `Transform` sends every field of a
//! component, `Rope.length` one field, and naming a component also sends
//! whether the entity HAS it (a wall that lost its `MeshRenderer` on the
//! host loses it on every client). Empty is `Transform`. `velocity` adds the
//! physics body's velocity, which is what a client extrapolates with when
//! snapshots are late and corrects its own player by. When there is more to
//! send than the bandwidth allows, `priority` decides, together with how
//! close the entity is to each client's own player and how long since that
//! client last heard of it. `relevance` decides whether a client gets it at
//! all: farther than that from the client's player, it leaves that client's
//! world, and it comes back whole once it is near again; 0 is always.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Longest `fields` list.
pub const max_fields_len: usize = 95;

pub const Replicated = struct {
    fields: [max_fields_len + 1]u8 = @splat(0),
    fields_len: u8 = 0,
    velocity: bool = true,
    priority: f32 = 1,
    precision: f32 = 0.001,
    /// How far from a client's player this is sent at all, metres; 0 is
    /// always (the score, a round timer). Its topmost `Replicated` ancestor's
    /// decides for a whole tree (docs/NETWORKING.md → "Relevance").
    relevance: f32 = 0,

    /// The `fields` list as written (empty means `Transform`).
    pub fn getFields(self: *const Replicated) []const u8 {
        return self.fields[0..self.fields_len];
    }

    /// Set the `fields` list (cut to the capacity).
    pub fn setFields(self: *Replicated, text: []const u8) void {
        const length = @min(text.len, max_fields_len);
        @memcpy(self.fields[0..length], text[0..length]);
        @memset(self.fields[length..], 0);
        self.fields_len = @intCast(length);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "fields", .display_name = "Fields", .field_type = .string, .len_field = "fields_len", .names = .list, .tooltip = "What the host sends: components (Transform) or single fields (Rope.length), comma-separated. Empty is Transform." },
    .{ .name = "velocity", .display_name = "Velocity", .field_type = .bool, .tooltip = "Send the physics body's velocity too: clients extrapolate with it and correct their own player by it." },
    .{ .name = "priority", .display_name = "Priority", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .tooltip = "How much this entity matters next to the others when a snapshot is full; nearer the player and longer unsent count too." },
    .{ .name = "precision", .display_name = "Precision", .field_type = .float, .min = 0.0001, .max = 1.0, .speed = 0.0001, .tooltip = "The step a position is sent in, metres: 0.001 is a millimetre." },
    .{ .name = "relevance", .display_name = "Relevance", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "How far from a client's player this is sent at all, metres; 0 is always (the score, a round timer). Farther, that client does not have it: it leaves and comes back whole when near." },
};

pub const meta = component_meta.describe(Replicated, .{
    .name = "Replicated",
    .category = "Network",
    .description = "Part of a networked game's shared state: the host sends what changed (fields named, velocity) to every client.",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
