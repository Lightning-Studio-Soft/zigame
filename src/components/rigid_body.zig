//! RigidBody — makes the entity take part in the physics simulation.
//!
//! Pairs with a `Collider` (the shape) and a `Transform` (where it starts).
//! An entity with all three gets a Jolt body while the scene plays; see
//! `docs/PHYSICS.md`. Units are metres, kilograms and seconds, Y up.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// How the body is driven.
pub const MotionType = enum(u8) {
    /// Never moves; collides with everything dynamic. Walls, floors, terrain.
    static = 0,
    /// Moved by its `Transform` (a script, an animation), pushes dynamic bodies
    /// and is never pushed back. Moving platforms, doors.
    kinematic = 1,
    /// Moved by the simulation: gravity, contacts, impulses.
    dynamic = 2,
};

pub const RigidBody = struct {
    /// Static, kinematic or dynamic (see `MotionType`).
    motion: MotionType = .dynamic,
    /// Mass in kilograms; ignored for static and kinematic bodies.
    mass: f32 = 1.0,
    /// Bounciness: 0 keeps no energy on impact, 1 keeps all of it.
    restitution: f32 = 0.3,
    /// Surface friction: 0 slides forever, 1 grips hard.
    friction: f32 = 0.5,
    /// Fraction of linear velocity shed per second (air drag).
    linear_damping: f32 = 0.05,
    /// Fraction of angular velocity shed per second.
    angular_damping: f32 = 0.05,
    /// Multiplier on world gravity: 0 floats, 1 is normal, 2 falls twice as hard.
    gravity_scale: f32 = 1.0,
    /// Keep the body upright: it may move but never rotate (characters, coins).
    lock_rotation: bool = false,
    /// Detect overlaps but never push anything: a trigger volume. Collision
    /// events still fire, so a pickup or a checkpoint is a trigger plus a script.
    is_trigger: bool = false,
    /// Continuous collision detection (swept motion): prevents fast dynamic
    /// bodies like bullets from tunnelling through thin walls. Ignored for
    /// static and kinematic bodies.
    ccd: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "motion", .display_name = "Motion", .field_type = .enum_field, .tooltip = "static never moves, kinematic is driven by its Transform, dynamic is driven by the simulation." },
    .{ .name = "mass", .display_name = "Mass", .field_type = .float, .min = 0.001, .max = 100000.0, .speed = 0.1, .tooltip = "Kilograms. Ignored for static and kinematic bodies." },
    .{ .name = "restitution", .display_name = "Bounciness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "0 does not bounce, 1 bounces back to the same height." },
    .{ .name = "friction", .display_name = "Friction", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "0 is ice, 1 is rubber." },
    .{ .name = "linear_damping", .display_name = "Linear Damping", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Air drag on movement, per second." },
    .{ .name = "angular_damping", .display_name = "Angular Damping", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Air drag on spin, per second." },
    .{ .name = "gravity_scale", .display_name = "Gravity Scale", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.01, .tooltip = "0 floats, 1 is normal gravity, negative falls upward." },
    .{ .name = "lock_rotation", .display_name = "Lock Rotation", .field_type = .bool, .tooltip = "Stay upright: the body moves but never tips over." },
    .{ .name = "is_trigger", .display_name = "Is Trigger", .field_type = .bool, .tooltip = "Overlap without pushing; collision events still fire." },
    .{ .name = "ccd", .display_name = "CCD", .field_type = .bool, .tooltip = "Continuous collision detection: stops fast projectiles tunnelling through thin walls." },
};

pub const meta = component_meta.describe(RigidBody, .{
    .name = "RigidBody",
    .category = "Physics",
    .description = "Takes part in the physics simulation. Needs a Collider and a Transform.",
    .also = "gravity fall falling mass weight force body bounce",
}, &fields);
