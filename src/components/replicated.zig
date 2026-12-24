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
//! world, and it comes back whole once it is near again; 0 is always, or what
//! the project says (`project.json` → `net`). `audience` tells it to a team, a
//! party or its owner only, or to whoever is told of one of its parts, `sight`
//! only to who could see it, `always` to everyone wherever they are, and `rate`
//! sends it less often.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Longest `fields` list.
pub const max_fields_len: usize = 95;
/// The most often a thing is sent, times a second: every snapshot.
pub const max_rate: f32 = 30;

/// Whom a thing is for (docs/NETWORKING.md → "Who is told").
pub const Audience = enum(u8) {
    everyone = 0,
    /// The players on its team: its own `Team`, or the nearest one above it.
    team = 1,
    /// The players in its party.
    party = 2,
    /// The player whose it is (`PlayerSlot` above it); no one's: the host alone.
    owner = 3,
    /// Whoever is told of one of the things under it, and each of those is judged
    /// by itself, not by this one: what only holds them together and does not
    /// go where they go, a ragdoll's root.
    parts = 4,
};

pub const Replicated = struct {
    fields: [max_fields_len + 1]u8 = @splat(0),
    fields_len: u8 = 0,
    velocity: bool = true,
    priority: f32 = 1,
    precision: f32 = 0.001,
    /// How far from a client's player this is sent at all, metres; 0 is
    /// always (the score, a round timer), or as far as the project says of
    /// everything. Its topmost `Replicated` ancestor's decides for a whole tree,
    /// but for one whose `audience` is its parts (docs/NETWORKING.md → "Who is
    /// told").
    relevance: f32 = 0,
    audience: Audience = .everyone,
    /// Told only to a client whose player could see it.
    sight: bool = false,
    /// Told to everyone its audience allows, wherever they are: no distance, no
    /// room and no wall keeps it from them.
    always: bool = false,
    /// Times a second it is sent at most; 0 is every snapshot, thirty.
    rate: f32 = 0,

    /// The `fields` list as written (empty means `Transform`).
    pub fn getFields(self: *const Replicated) []const u8 {
        return self.fields[0..self.fields_len];
    }

    /// Whether `component.field` is among what is sent: named itself, or by its
    /// whole component. With no `field`: whether anything of the component is.
    pub fn sends(self: *const Replicated, component: []const u8, field: []const u8) bool {
        const list = if (self.fields_len == 0) "Transform" else self.getFields();
        var items = std.mem.splitScalar(u8, list, ',');
        while (items.next()) |raw| {
            const item = std.mem.trim(u8, raw, " \t\r\n");
            const dot = std.mem.indexOfScalar(u8, item, '.') orelse {
                if (std.mem.eql(u8, item, component)) return true;
                continue;
            };
            if (!std.mem.eql(u8, item[0..dot], component)) continue;
            if (field.len == 0 or std.mem.eql(u8, item[dot + 1 ..], field)) return true;
        }
        return false;
    }

    /// How much of the component `name` the host sends.
    pub fn howMuchOf(self: *const Replicated, name: []const u8) Sends {
        if (self.fields_len == 0) return if (std.mem.eql(u8, name, "Transform")) .all else .nothing;
        var found: Sends = .nothing;
        var items = std.mem.splitScalar(u8, self.getFields(), ',');
        while (items.next()) |raw| {
            const item = std.mem.trim(u8, raw, " \t\r\n");
            if (std.mem.eql(u8, item, name)) return .all;
            if (item.len > name.len and item[name.len] == '.' and std.mem.startsWith(u8, item, name)) found = .some;
        }
        return found;
    }

    /// Set the `fields` list (cut to the capacity).
    pub fn setFields(self: *Replicated, text: []const u8) void {
        const length = @min(text.len, max_fields_len);
        @memcpy(self.fields[0..length], text[0..length]);
        @memset(self.fields[length..], 0);
        self.fields_len = @intCast(length);
    }
};

/// How much of a component a `fields` list sends.
pub const Sends = enum { nothing, some, all };

pub const fields = [_]FieldDescriptor{
    .{ .name = "fields", .display_name = "Fields", .field_type = .string, .len_field = "fields_len", .names = .list, .tooltip = "What the host sends: components (Transform) or single fields (Rope.length), comma-separated. Empty is Transform." },
    .{ .name = "velocity", .display_name = "Velocity", .field_type = .bool, .tooltip = "Send the physics body's velocity too: clients extrapolate with it and correct their own player by it." },
    .{ .name = "priority", .display_name = "Priority", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .tooltip = "How much this entity matters next to the others when a snapshot is full; nearer the player and longer unsent count too." },
    .{ .name = "precision", .display_name = "Precision", .field_type = .float, .min = 0.0001, .max = 1.0, .speed = 0.0001, .tooltip = "The step a position is sent in, metres: 0.001 is a millimetre." },
    .{ .name = "relevance", .display_name = "Relevance", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "How far from a client's player this is sent at all, metres; 0 is always (the score, a round timer), or the project's own number. Farther, that client does not have it: it leaves and comes back whole when near." },
    .{ .name = "audience", .display_name = "Audience", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "Who is told of it: everyone, its team, its party (Team), only the player it belongs to, or whoever is told of one of its parts (a ragdoll's root)." },
    .{ .name = "sight", .display_name = "Only when seen", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "Told only to a client whose player could see it: no wall between them. Team mates always have it." },
    .{ .name = "always", .display_name = "Always", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "Told wherever the player is: no distance, room or wall keeps it back (the score, a round timer)." },
    .{ .name = "rate", .display_name = "Rate", .field_type = .float, .min = 0.0, .max = max_rate, .speed = 0.5, .omit_default = true, .since = "1.1.0", .tooltip = "Times a second it is sent at most; 0 is every snapshot (30). A client draws it that much later, so it still moves smoothly." },
};

pub const meta = component_meta.describe(Replicated, .{
    .name = "Replicated",
    .category = "Network",
    .description = "Part of a networked game's shared state: the host sends what changed (fields named, velocity) to every client.",
    .also = "multiplayer online sync",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
