//! **Grab** — a hand that holds on (docs/PHYSICS.md → "Grabbing").
//!
//! Put it on a ragdoll's hand part (a forearm). While `grab` is on, the first
//! thing the hand touches — or `target`, when one is named — is welded to it
//! with a fixed joint that snaps at `break_force`; off lets go. With an
//! `ActiveRagdoll` on the root and `reach` on, the arm's shoulder and elbow
//! motors are aimed at `target` first (two-bone IK), so a script that names a
//! crate and sets `grab` sees the hand go to it and close on it.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

pub const Grab = struct {
    /// Hold on to what the hand touches (or to `target`).
    grab: bool = false,
    /// The one thing to reach for and hold. None: whatever the hand touches.
    target: Entity = sparse_set.null_entity,
    /// Aim the arm at `target` through the root's ActiveRagdoll.
    reach: bool = true,
    /// The force, in newtons, that tears the grip loose. 0 never lets go.
    break_force: f32 = 400,

    /// Runtime only (never serialised): what the hand is holding.
    holding: Entity = sparse_set.null_entity,
    /// Runtime only: the grip is closed on something.
    held: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "grab", .display_name = "Grab", .field_type = .bool, .tooltip = "Hold on to what the hand touches (or to the target). Off lets go." },
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "The one thing to reach for and hold. None grabs whatever the hand touches." },
    .{ .name = "reach", .display_name = "Reach", .field_type = .bool, .tooltip = "Aim the arm at the target through the root's ActiveRagdoll (two-bone IK)." },
    .{ .name = "break_force", .display_name = "Break Force", .field_type = .float, .min = 0.0, .max = 1.0e9, .speed = 1.0, .tooltip = "The force in newtons that tears the grip loose. 0 never lets go." },
};

pub const meta = component_meta.describe(Grab, .{
    .name = "Grab",
    .category = "Physics",
    .description = "On a ragdoll's hand: holds what it touches (or reaches for a target) with a grip that tears past a force.",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
