//! **Buoyancy** — a body of water that floats what falls into it
//! (docs/PHYSICS.md → "Buoyancy").
//!
//! Put it on an entity with a `Transform`: the water is the axis-aligned box
//! `size` half-extents around the entity's position plus `offset`, and its
//! **surface is the top face**. Every dynamic body whose bounds reach into the
//! box is pushed up by the water it displaces and slowed by the water it moves
//! through, every step, by the physics engine itself — no script, no trigger.
//!
//! `buoyancy` is a ratio, not a density, because that is the number a person can
//! reason about: **1 is neutral** (a body stays where it is put), **2** floats
//! half out of the water, **0.5** sinks at half its weight. It is the ratio of
//! the water's density to the BODY's, so a 1 kg crate and a 1000 kg barge with
//! the same buoyancy float the same way.
//!
//! On an entity with a `Water` it can be that water instead of a box
//! (`follow_water`): what floats goes up and down with its waves and its tide and
//! drifts with its current, on the surface one sees (`water/surface.zig`).
//!
//! In 3D it is Jolt's own `ApplyBuoyancyImpulse`, which works out the submerged
//! volume and its centre from the shape (a tipped boat rights itself); in 2D the
//! same formula over the submerged area of each body's polygon or circle, so the
//! two engines agree on where a crate floats.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Buoyancy = struct {
    /// Half-extents of the water, metres: a 10 × 2 × 10 m pool by default.
    size: math.Vec = .{ 5, 1, 5, 0 },
    /// The water's centre relative to the entity's position, metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Water density over the body's: 1 neutral, 2 floats half out, 0.5 sinks.
    buoyancy: f32 = 1.5,
    /// How hard moving through the water slows a body (quadratic drag).
    linear_drag: f32 = 0.5,
    /// How hard the water slows a body's spin.
    angular_drag: f32 = 0.05,
    /// The current, metres per second: what a floating body drifts with.
    flow: math.Vec = .{ 0, 0, 0, 0 },
    /// Off drains the pool without deleting it.
    enabled: bool = true,
    /// The water is the `Water` on this entity, not the box of `size` and `offset`.
    follow_water: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of the water in metres. The surface is the top face." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "The water's centre relative to this entity, in metres." },
    .{ .name = "buoyancy", .display_name = "Buoyancy", .field_type = .float, .min = 0.0, .max = 20.0, .speed = 0.01, .tooltip = "Water density over the body's: 1 stays put, 2 floats half out of the water, 0.5 sinks." },
    .{ .name = "linear_drag", .display_name = "Linear Drag", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.01, .tooltip = "How hard moving through the water slows a body." },
    .{ .name = "angular_drag", .display_name = "Angular Drag", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.01, .tooltip = "How hard the water slows a body's spin." },
    .{ .name = "flow", .display_name = "Flow", .field_type = .vec3, .speed = 0.05, .tooltip = "The current in metres per second: what a floating body drifts with." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off drains the pool without deleting it." },
    .{ .name = "follow_water", .display_name = "Follow Water", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "The water is the Water on this entity: as wide and as deep, with its waves, its tide and its current, and Flow on top. Size and Offset are not used." },
};

pub const meta = component_meta.describe(Buoyancy, .{
    .name = "Buoyancy",
    .category = "Physics",
    .description = "A body of water: every dynamic body reaching into its box floats (by the ratio Buoyancy), feels drag, and drifts with the flow. The surface is the top face, or with Follow Water the waves of the Water on the same entity.",
    .also = "swim float boat waves",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
