//! **Joint** — holds this entity's body to another one, or to the world
//! (docs/PHYSICS.md → "Joints").
//!
//! Put it on an entity that has a `RigidBody` + `Collider`, name the `target`
//! (another entity with a body, or none for the world) and pick a `kind`:
//!
//! | kind | keeps | frees |
//! | --- | --- | --- |
//! | `fixed` | position and rotation | nothing — two bodies welded into one |
//! | `point` | the anchor point | every rotation — a ball joint, a pendulum |
//! | `hinge` | the anchor and the axis | rotation about `axis` — a door, a wheel |
//! | `slider` | rotation, and every direction but one | motion along `axis` — a drawer, a piston |
//! | `distance` | the distance between two points | everything else — a rope, a spring |
//! | `cone` | the anchor, inside a cone | swing up to `cone_angle`, twist within the limits — a shoulder, a hip |
//!
//! **The rest pose is where the two stand when Play starts.** `anchor` and
//! `axis` are in THIS entity's own space and are turned into world space when
//! the joint is built, so a hinge's angle is 0 and a slider's position is 0 in
//! the scene as it was saved; limits and motor targets count from there.
//!
//! One joint per entity. A chain is one joint per link, each naming the link
//! before it; a bridge plank held at both ends has a joint to its neighbour, and
//! the far anchor a joint back to the last plank. Both engines honour it: Jolt
//! (3D) with its own constraints, Box2D (2D) with the matching joint in the XY
//! plane (a hinge turns about z whatever `axis` says).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

/// What the joint keeps and what it frees (the table in the file header).
pub const JointKind = enum(u8) {
    fixed = 0,
    point = 1,
    hinge = 2,
    slider = 3,
    distance = 4,
    cone = 5,
};

/// Whether a hinge or a slider drives itself.
pub const MotorMode = enum(u8) {
    /// Free: only friction and the limits.
    off = 0,
    /// Turn (or slide) at `motor_target` per second.
    velocity = 1,
    /// Turn (or slide) to `motor_target` and hold it there.
    position = 2,
};

pub const Joint = struct {
    /// What the joint keeps and what it frees.
    kind: JointKind = .hinge,
    /// The other body. None: the world, which never moves.
    target: Entity = sparse_set.null_entity,
    /// Where the joint sits, in this entity's own space (metres from its
    /// origin). A door's hinge is at its edge, not its middle.
    anchor: math.Vec = .{ 0, 0, 0, 0 },
    /// The hinge axis, the slider's direction or the cone's centre line, in
    /// this entity's own space. Need not be unit length.
    axis: math.Vec = .{ 0, 1, 0, 0 },
    /// Whether `limit_min` / `limit_max` apply (hinge, slider, cone twist).
    limited: bool = false,
    /// Lowest angle (degrees: hinge, cone twist) or position (metres: slider),
    /// counted from the rest pose.
    limit_min: f32 = -45,
    /// Highest angle or position.
    limit_max: f32 = 45,
    /// Cone only: how far, in degrees, the body may swing off `axis`.
    cone_angle: f32 = 45,
    /// Distance only: the other end, in the target's own space — or a world
    /// position when there is no target.
    target_anchor: math.Vec = .{ 0, 0, 0, 0 },
    /// Distance only: the shortest the two ends may get, metres.
    min_distance: f32 = 0,
    /// Distance only: the longest. Both 0: a rod exactly as long as the two
    /// ends are apart when Play starts.
    max_distance: f32 = 0,
    /// Softness of the limits and of a distance joint, in hertz: 0 is rigid,
    /// 2 a lazy spring, 10 a stiff one.
    spring_frequency: f32 = 0,
    /// How quickly that spring stops bouncing: 0 forever, 1 not at all.
    spring_damping: f32 = 0.5,
    /// Whether a hinge or a slider drives itself.
    motor: MotorMode = .off,
    /// Velocity motor: degrees (or metres) per second. Position motor: the
    /// angle (or position) to hold.
    motor_target: f32 = 0,
    /// Strongest the motor may push, newton-metres (or newtons). 0: as strong
    /// as it needs to be.
    motor_max_force: f32 = 0,
    /// Friction in a free hinge, slider or cone, newton-metres (or newtons): a
    /// door that stays where it is pushed.
    friction: f32 = 0,
    /// The force, in newtons, that snaps the joint. 0 never breaks.
    break_force: f32 = 0,
    /// Whether the two bodies still collide with each other. Off (the default)
    /// is what a chain or a ragdoll wants: links that touch where they meet.
    collide_connected: bool = false,
    /// Off takes the joint out of the simulation without forgetting it.
    enabled: bool = true,

    /// Runtime only (never serialised): the angle of a hinge (degrees), the
    /// position of a slider or the length of a distance joint (metres), as
    /// the last step left it.
    value: f32 = 0,
    /// Runtime only: the force the joint snapped at is exceeded. It stays
    /// broken until Stop.
    broken: bool = false,
    /// Runtime only: `broken` has been announced (the `broke` event).
    reported: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "fixed welds, point is a ball joint, hinge turns about the axis, slider moves along it, distance keeps two points apart, cone swings within a cone." },
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "The other body (an entity with a RigidBody). None holds this one to the world." },
    .{ .name = "anchor", .display_name = "Anchor", .field_type = .vec3, .speed = 0.01, .tooltip = "Where the joint sits, in this entity's own space. A door's hinge is at its edge." },
    .{ .name = "axis", .display_name = "Axis", .field_type = .vec3, .speed = 0.01, .tooltip = "The hinge axis, the slider's direction or the cone's centre line, in this entity's own space." },
    .{ .name = "limited", .display_name = "Limited", .field_type = .bool, .tooltip = "Whether the limits below apply (hinge, slider, cone twist)." },
    .{ .name = "limit_min", .display_name = "Limit Min", .field_type = .float, .min = -3600.0, .max = 3600.0, .speed = 0.5, .tooltip = "Lowest angle in degrees (hinge, cone twist) or position in metres (slider), from where it starts." },
    .{ .name = "limit_max", .display_name = "Limit Max", .field_type = .float, .min = -3600.0, .max = 3600.0, .speed = 0.5, .tooltip = "Highest angle in degrees or position in metres." },
    .{ .name = "cone_angle", .display_name = "Cone Angle", .field_type = .float, .min = 0.0, .max = 179.0, .speed = 0.5, .tooltip = "Cone only: how far in degrees the body may swing off the axis." },
    .{ .name = "target_anchor", .display_name = "Target Anchor", .field_type = .vec3, .speed = 0.01, .tooltip = "Distance only: the other end, in the target's own space, or a world position when there is no target." },
    .{ .name = "min_distance", .display_name = "Min Distance", .field_type = .float, .min = 0.0, .max = 10000.0, .speed = 0.01, .tooltip = "Distance only: the shortest the two ends may get, in metres." },
    .{ .name = "max_distance", .display_name = "Max Distance", .field_type = .float, .min = 0.0, .max = 10000.0, .speed = 0.01, .tooltip = "Distance only: the longest, in metres. Both 0 is a rod as long as the ends are apart at the start." },
    .{ .name = "spring_frequency", .display_name = "Spring", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.1, .tooltip = "Softness of the limits and of a distance joint, in hertz: 0 is rigid, 2 a lazy spring." },
    .{ .name = "spring_damping", .display_name = "Spring Damping", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How quickly the spring stops bouncing: 0 forever, 1 not at all." },
    .{ .name = "motor", .display_name = "Motor", .field_type = .enum_field, .tooltip = "Hinge and slider: off, turn at a velocity, or turn to a position and hold it." },
    .{ .name = "motor_target", .display_name = "Motor Target", .field_type = .float, .min = -100000.0, .max = 100000.0, .speed = 0.5, .tooltip = "Velocity motor: degrees (or metres) per second. Position motor: the angle (or position) to hold." },
    .{ .name = "motor_max_force", .display_name = "Motor Force", .field_type = .float, .min = 0.0, .max = 1.0e9, .speed = 1.0, .tooltip = "Strongest the motor may push, in newton-metres or newtons. 0 is as strong as it needs to be." },
    .{ .name = "friction", .display_name = "Friction", .field_type = .float, .min = 0.0, .max = 1.0e9, .speed = 0.1, .tooltip = "Friction in a free hinge, slider or cone: a door that stays where it is pushed." },
    .{ .name = "break_force", .display_name = "Break Force", .field_type = .float, .min = 0.0, .max = 1.0e9, .speed = 1.0, .tooltip = "The force in newtons that snaps the joint (it emits broke). 0 never breaks." },
    .{ .name = "collide_connected", .display_name = "Collide Connected", .field_type = .bool, .tooltip = "Whether the two bodies still collide with each other. Off suits chains and ragdolls." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off takes the joint out of the simulation without forgetting it." },
};

pub const meta = component_meta.describe(Joint, .{
    .name = "Joint",
    .category = "Physics",
    .description = "Holds this body to another one or to the world: fixed, ball, hinge, slider, distance or cone, with limits, springs, a motor and a break force.",
    .also = "chain spring connect attach",
}, &fields);

/// The event a joint emits the frame it snaps, about its own entity.
pub const broke_event = "broke";

/// **A snapped joint, as an event.** Physics marks `broken` in its write-back;
/// the change becomes `broke` here, once, so a reaction row can play the crack
/// with no script (the same shape as `CharacterBody`'s `landed`).
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    for (ctx.world.entitiesWith(Joint)) |entity| {
        const joint = ctx.world.getComponentMut(entity, Joint) orelse continue;
        // Whole again, a break the host refused: the next one is news.
        if (!joint.broken) joint.reported = false;
        if (!joint.broken or joint.reported) continue;
        joint.reported = true;
        var event = event_bus.Event{ .kind = .custom, .source = entity, .other = joint.target };
        event.setName(broke_event);
        ctx.bus.emit(event);
    }
}

/// The joint's axis as a unit vector in the entity's own space, or +Y when the
/// field is zero (a hinge with no axis is still a hinge).
pub fn unitAxis(joint: Joint) math.Vec {
    const lanes: [4]f32 = joint.axis;
    const length = @sqrt(lanes[0] * lanes[0] + lanes[1] * lanes[1] + lanes[2] * lanes[2]);
    if (!(length > 1.0e-6)) return .{ 0, 1, 0, 0 };
    return .{ lanes[0] / length, lanes[1] / length, lanes[2] / length, 0 };
}

test {
    std.testing.refAllDecls(@This());
}
