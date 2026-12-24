//! **NavLink**: a way between two places that is not walked
//! (docs/NAVIGATION.md → "Links").
//!
//! Jumps, drops and ledges are found by rule and need none of these. Place one
//! for what no rule can see: a ladder, a zip line, a jump the designer wants.
//! `start` and `end` are metres from the entity, turned with it, each on or
//! near walkable ground. An agent takes it when it does that kind of thing at
//! all, however far this one goes: `jump` with a `jump_far` or a `jump_up`
//! above 0, `climb` with `jump_up`, `drop` with `drop`, `ladder` and `door` by
//! its switches, `custom` always.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const link_mod = @import("../nav/link.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Entity = sparse_set.Entity;
pub const Kind = link_mod.Kind;

pub const NavLink = struct {
    kind: Kind = .jump,
    /// Where it begins and ends, in metres from the entity.
    start: math.Vec = .{ 0, 0, 0, 0 },
    end: math.Vec = .{ 0, 0, 3, 0 },
    /// Whether it is also taken from the end to the start.
    both_ways: bool = true,
    /// Metres walked that taking it is worth, beside its own length.
    cost: f32 = 0,
    /// `door`: the entity with the `Door` to open; empty is this one.
    door: Entity = sparse_set.null_entity,
    enabled: bool = true,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "What the agent does: jump, drop, climb, ladder, door, or custom (the game does it on the link event)." },
    .{ .name = "start", .display_name = "Start", .field_type = .vec3, .speed = 0.05, .tooltip = "Where it begins, in metres from the entity, on or near walkable ground." },
    .{ .name = "end", .display_name = "End", .field_type = .vec3, .speed = 0.05, .tooltip = "Where it ends, in metres from the entity, on or near walkable ground." },
    .{ .name = "both_ways", .display_name = "Both Ways", .field_type = .bool, .tooltip = "Whether it is also taken from the end to the start." },
    .{ .name = "cost", .display_name = "Cost", .field_type = .float, .min = 0, .max = 1000, .speed = 0.1, .tooltip = "Metres walked that taking it is worth, beside its own length: agents walk round rather than take a dear one." },
    .{ .name = "door", .display_name = "Door", .field_type = .entity, .tooltip = "Kind door: the entity with the Door to open. Empty is this entity." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off takes the link away." },
};

pub const meta = component_meta.describe(NavLink, .{
    .name = "NavLink",
    .category = "Behaviour",
    .description = "A way between two places that is not walked: a ladder, a jump, a door, or something of the game's own. Jumps, drops and ledges are found without one.",
    .also = "ladder climb shortcut connection off-mesh",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
