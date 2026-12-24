//! **Rope** — a chain of small bodies between two anchors (docs/PHYSICS.md →
//! "Ropes and cables").
//!
//! Put it on the entity the rope hangs from (a hook, a crane arm, a post) and
//! name the `target` it holds (a crate, a bucket — an entity with a body), or
//! none for a rope that hangs free. When Play starts the engine builds
//! `segments` capsule bodies joined end to end from `anchor` toward the
//! target, draws each as a tube of `radius`, and writes a `point` joint onto
//! the target so it hangs from the last link. `length` is live: shorten it
//! and the rope winds in (a winch), lengthen it and it pays out. The links
//! are runtime entities — never saved, gone at Stop.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

/// Most links one rope is built from.
pub const max_segments: usize = 32;
/// Longest material name.
pub const max_material_len: usize = 31;

pub const Rope = struct {
    /// The entity the far end holds (one with a RigidBody), or none.
    target: Entity = sparse_set.null_entity,
    /// Where the rope hangs from, in this entity's own space.
    anchor: math.Vec = .{ 0, 0, 0, 0 },
    /// Where it holds the target, in the target's own space.
    target_anchor: math.Vec = .{ 0, 0, 0, 0 },
    /// How long it is, metres. Change it while playing to winch.
    length: f32 = 3,
    /// How fast the winch pays rope in or out toward `length`, metres per
    /// second — a rope is never cut shorter in one frame.
    winch_speed: f32 = 1,
    /// How many links it is built from (1 to 32).
    segments: u8 = 8,
    /// The rope's radius, metres.
    radius: f32 = 0.03,
    /// The whole rope's mass, kilograms.
    mass: f32 = 1,
    /// Softness of the links, hertz: 0 rigid, 4 a springy cable.
    stiffness: f32 = 0,
    /// The material the links are drawn with; empty is black.
    material: [32]u8 = @splat(0),
    material_len: u8 = 0,
    /// Off takes the rope away (and puts it back when on again).
    enabled: bool = true,

    /// Runtime only (never serialised): the links exist.
    built: bool = false,
    /// Runtime only: how many links are out (not wound onto the winch).
    segment_count: u8 = 0,
    /// Runtime only: metres of the first link's slack on the winch.
    slack: f32 = 0,

    pub fn setMaterial(self: *Rope, name: []const u8) void {
        const length = @min(name.len, max_material_len);
        @memcpy(self.material[0..length], name[0..length]);
        self.material[length] = 0;
        self.material_len = @intCast(length);
    }

    pub fn getMaterial(self: *const Rope) []const u8 {
        return if (self.material_len == 0) "black" else self.material[0..self.material_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "The entity the far end holds (one with a RigidBody), or none for a rope that hangs free." },
    .{ .name = "anchor", .display_name = "Anchor", .field_type = .vec3, .speed = 0.01, .tooltip = "Where the rope hangs from, in this entity's own space." },
    .{ .name = "target_anchor", .display_name = "Target Anchor", .field_type = .vec3, .speed = 0.01, .tooltip = "Where it holds the target, in the target's own space." },
    .{ .name = "length", .display_name = "Length", .field_type = .float, .min = 0.05, .max = 1000.0, .speed = 0.05, .tooltip = "How long it is, in metres. Change it while playing to winch in or pay out." },
    .{ .name = "winch_speed", .display_name = "Winch Speed", .field_type = .float, .min = 0.01, .max = 100.0, .speed = 0.1, .tooltip = "How fast the winch pays rope in or out toward Length, in metres per second." },
    .{ .name = "segments", .display_name = "Segments", .field_type = .int, .min = 1.0, .max = 32.0, .tooltip = "How many links it is built from (1 to 32): more bends smoother and costs more." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.005, .max = 1.0, .speed = 0.005, .tooltip = "The rope's radius, in metres." },
    .{ .name = "mass", .display_name = "Mass", .field_type = .float, .min = 0.001, .max = 10000.0, .speed = 0.1, .tooltip = "The whole rope's mass, in kilograms." },
    .{ .name = "stiffness", .display_name = "Stiffness", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .tooltip = "Softness of the links, in hertz: 0 rigid, 4 a springy cable." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "The material the links are drawn with (a preset, #rrggbb or a PNG); empty is black." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off takes the rope away; on again rebuilds it." },
};

pub const meta = component_meta.describe(Rope, .{
    .name = "Rope",
    .category = "Physics",
    .description = "A rope from this entity to a target: jointed links built at Play and drawn as tubes; its length winches live.",
    .also = "cable chain wire",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
