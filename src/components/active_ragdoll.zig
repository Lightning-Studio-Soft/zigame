//! **ActiveRagdoll** — a ragdoll that stands up and holds a pose
//! (docs/PHYSICS.md → "Active ragdolls").
//!
//! Put it on the ROOT of a ragdoll (`make_ragdoll`'s entity, or any entity
//! whose children are jointed bodies). Every joint under it becomes a motor
//! that chases a pose — the standing pose the doll was built in unless a
//! script or the `ragdoll_pose` tool says otherwise — and a balance
//! controller keeps the pelvis over the feet and upright, so a shove makes it
//! stumble and recover instead of collapsing. `limp` switches all of it off
//! (the doll falls like an ordinary ragdoll) and back on again.
//!
//! **On a skinned character** (beside its `Ragdoll`, or on what carries it) the
//! pose is what its clips play, and what is drawn is what its strength makes of
//! them (`physics/jolt_standing.zig`, docs/PHYSICS.md → "Standing by its own
//! strength").
//!
//! The pose itself is runtime state (never saved): `zigame.ragdoll.set_pose`
//! and the `ragdoll_pose` tool write it, indexed by the root's children in
//! order — a hinge (an elbow, a knee) by one angle in degrees, a cone (a
//! shoulder, a hip, the spine) by three degrees about the part's own axes.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Most jointed parts one active ragdoll drives (the humanoid has ten).
pub const max_parts: usize = 16;

/// One joint's target, by the part's index among the root's children.
pub const PoseTarget = struct {
    /// A hinge's target angle, degrees, counted from the rest pose.
    angle: f32 = 0,
    /// A cone's target orientation relative to the rest pose (x, y, z, w).
    orientation: [4]f32 = .{ 0, 0, 0, 1 },
    /// Per-joint strength, a multiplier on `ActiveRagdoll.strength`.
    strength: f32 = 1,
    /// Whether a pose was set for this part; unset parts chase the rest pose.
    set: bool = false,
};

pub const ActiveRagdoll = struct {
    /// How hard every joint chases its pose: 0 is limp, 1 normal, 2 stiff.
    strength: f32 = 1,
    /// The torque one joint may use at strength 1, newton-metres.
    max_torque: f32 = 20,
    /// How quickly a joint reaches its pose, hertz: 2 is soft, 6 snappy.
    frequency: f32 = 4,
    /// How hard the pelvis is kept over the feet and upright: 0 is off, 1
    /// normal, 2 planted.
    balance: f32 = 1,
    /// Go limp: no motors, no balance, an ordinary ragdoll. Off again and it
    /// stands back up.
    limp: bool = false,

    /// Runtime only (never serialised): the pose the joints chase, by the
    /// root's child index.
    pose: [max_parts]PoseTarget = @splat(.{}),
    /// Runtime only: the pelvis's height above the feet after the last step.
    pelvis_height: f32 = 0,
    /// Runtime only: where the balance controller is pulling the pelvis to.
    target: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: the pelvis is within 15 cm of its standing height.
    standing: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "strength", .display_name = "Strength", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .tooltip = "How hard every joint chases its pose: 0 is limp, 1 normal, 2 stiff." },
    .{ .name = "max_torque", .display_name = "Max Torque", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 1.0, .tooltip = "The torque one joint may use at strength 1, in newton-metres." },
    .{ .name = "frequency", .display_name = "Frequency", .field_type = .float, .min = 0.1, .max = 30.0, .speed = 0.1, .tooltip = "How quickly a joint reaches its pose, in hertz: 2 is soft, 6 snappy." },
    .{ .name = "balance", .display_name = "Balance", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .tooltip = "How hard the pelvis is kept over the feet and upright: 0 off, 1 normal, 2 planted." },
    .{ .name = "limp", .display_name = "Limp", .field_type = .bool, .tooltip = "Go limp: no motors, no balance, an ordinary ragdoll. Off again and it stands back up." },
};

pub const meta = component_meta.describe(ActiveRagdoll, .{
    .name = "ActiveRagdoll",
    .category = "Physics",
    .description = "On a ragdoll's root, or a skinned character with a Ragdoll: its joints chase a pose (the character's: its clips) and a balance controller keeps it standing; limp turns both off.",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
