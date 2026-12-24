//! **NavArea**: ground that is dearer to walk on, cheaper, or closed
//! (docs/NAVIGATION.md → "Areas").
//!
//! `name` is the kind of ground, any word: `mud`, `road`, `water`, `danger`.
//! `cost` is the price of a metre of it beside 1 for plain ground, so an agent
//! walks round mud at 4 when the way round is less than four times as long.
//! An agent's own `costs` go before it. `blocked` closes the ground to all.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Longest kind name.
pub const max_name_len: usize = 23;

/// Which ground it is about.
pub const Covers = enum(u8) {
    /// All ground inside a box of half size `size`, turned with the entity.
    box = 0,
    /// The ground this entity's own `Collider`, `Terrain` or `TerrainVolume` gives.
    own_ground = 1,
};

pub const NavArea = struct {
    /// The kind of ground, any word. Empty is a kind of its own, called `area`.
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    covers: Covers = .box,
    /// Half the box's size in metres, as a `Collider`'s.
    size: math.Vec = .{ 2, 1, 2, 0 },
    /// The price of a metre; plain ground is 1.
    cost: f32 = 4,
    /// Nobody walks here.
    blocked: bool = false,
    enabled: bool = true,

    pub fn getName(self: *const NavArea) []const u8 {
        return if (self.name_len == 0) "area" else self.name[0..@min(self.name_len, max_name_len)];
    }

    /// Set the kind (truncated at 23 bytes).
    pub fn setName(self: *NavArea, text: []const u8) void {
        const length = @min(text.len, max_name_len);
        self.name = @splat(0);
        @memcpy(self.name[0..length], text[0..length]);
        self.name_len = @intCast(length);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "The kind of ground, any word: mud, road, water, danger. An agent's costs name it." },
    .{ .name = "covers", .display_name = "Covers", .field_type = .enum_field, .tooltip = "box is all ground inside size; own_ground is what this entity's own Collider or Terrain gives." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half the box's size in metres, as a Collider's. Turned with the entity." },
    .{ .name = "cost", .display_name = "Cost", .field_type = .float, .min = 0.05, .max = 1000, .speed = 0.1, .tooltip = "The price of a metre here; plain ground is 1. Below 1 draws agents to it, as a road does." },
    .{ .name = "blocked", .display_name = "Blocked", .field_type = .bool, .tooltip = "Nobody walks here, whatever it costs them." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off leaves the ground as it is." },
};

pub const meta = component_meta.describe(NavArea, .{
    .name = "NavArea",
    .category = "Behaviour",
    .description = "Marks ground as a kind of its own for NavAgents: dearer (mud), cheaper (a road) or closed. A box, or the ground of the entity's own Collider or Terrain.",
    .also = "mud road danger avoid forbidden slow",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
