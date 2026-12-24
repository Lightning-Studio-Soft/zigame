//! **FloatingOrigin** — keep the playing world near zero, where 32-bit floats
//! are fine (docs/PROCGEN.md → "The floating origin").
//!
//! A planet breaks `f32`: 6,000 km from the origin one float step is half a
//! metre, so a camera there jitters and a walker cannot take a 1 cm step. With
//! this component in the scene, every tick while playing looks at the focus
//! (the `focus` entity, or the scene's active camera) and, once it is more
//! than `threshold` metres from zero on any axis, moves the ORIGIN by whole
//! `cell`s to where the focus is: every root entity's `Transform`, every
//! world-space particle and every physics body is shifted back by the same
//! amount, so nothing moves relative to anything else and everything the
//! renderer, the physics and the scripts see stays small.
//!
//! The origin itself is integers — `origin_x/y/z` cells of `cell` metres — so
//! it is exact at any distance, part of the state digest, restored by Stop,
//! and the same on every peer: the shift is decided by the simulation (the
//! focus is an entity the simulation moves), at one fixed point of the tick,
//! so every machine re-centres on the same tick by the same cells.
//! A world position is `origin × cell + Transform.position`
//! in `f64` (`procgen/floating_origin.zig` → `worldOf`).
//!
//! One per scene, like `Environment`: the lowest id wins. Not ticked while
//! stopped — the editor shows the scene as authored.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Entity = sparse_set.Entity;

pub const FloatingOrigin = struct {
    /// Off: the origin stays where it is (the numbers are kept).
    enabled: bool = true,
    /// The entity the world is kept centred on; none is the active camera.
    focus: Entity = sparse_set.null_entity,
    /// Metres from zero, on any axis, the focus may reach before the origin
    /// moves to it.
    threshold: f32 = 1024,
    /// The origin moves in whole cells of this many metres. A power of two
    /// keeps a position that is a whole number of metres exact across a
    /// shift and back.
    cell: f32 = 512,
    /// Where the origin is, in cells along each axis: a world position is
    /// `origin × cell + Transform.position`.
    origin_x: i32 = 0,
    origin_y: i32 = 0,
    origin_z: i32 = 0,
    /// How many times the origin has moved.
    shifts: u32 = 0,
    /// Runtime only (never serialised): where the origin was in the scene's file,
    /// kept the first time it moves (`procgen/floating_origin.zig` → `driftOf`).
    home: ?[3]i32 = null,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Keep the playing world near zero: re-centre when the focus strays past the threshold." },
    .{ .name = "focus", .display_name = "Focus", .field_type = .entity, .tooltip = "The entity the world is kept centred on; empty is the active camera." },
    .{ .name = "threshold", .display_name = "Threshold", .field_type = .float, .min = 16.0, .max = 1000000.0, .speed = 16.0, .tooltip = "Metres from zero, on any axis, the focus may reach before the origin moves to it." },
    .{ .name = "cell", .display_name = "Cell", .field_type = .float, .min = 1.0, .max = 1000000.0, .speed = 16.0, .tooltip = "The origin moves in whole cells of this many metres; a power of two keeps whole-metre positions exact." },
    .{ .name = "origin_x", .display_name = "Origin X", .field_type = .int, .tooltip = "Where the origin is along X, in cells: a world position is origin x cell + the Transform's." },
    .{ .name = "origin_y", .display_name = "Origin Y", .field_type = .int, .tooltip = "Where the origin is along Y, in cells." },
    .{ .name = "origin_z", .display_name = "Origin Z", .field_type = .int, .tooltip = "Where the origin is along Z, in cells." },
    .{ .name = "shifts", .display_name = "Shifts", .field_type = .int, .tooltip = "How many times the origin has moved while playing." },
};

pub const meta = component_meta.describe(FloatingOrigin, .{
    .name = "FloatingOrigin",
    .category = "Rendering",
    .description = "Keeps the playing world near zero for 32-bit floats: past a threshold the origin moves by whole cells to the camera and every root entity shifts back. One per scene.",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
