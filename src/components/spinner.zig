//! Spinner — rotates the entity about an axis while the scene plays. The first
//! behaviour expressible in data alone: "a spinning cube" is a
//! `Transform` plus a `Spinner`, no script needed.
//!
//! ⚠ **Superseded by `Mover` in `rotate` mode** (Phase 10, 2026-09-05), which
//! does exactly this and three other things besides. `Spinner` still loads, is
//! still ticked and still round-trips, so a scene written before that release
//! keeps working; `zigame check` names every one of them and asks for the swap,
//! and the templates already use `Mover`. An entity carrying both runs only the
//! `Mover` — the rule below — so a half-finished migration never spins twice as
//! fast. It goes for good one release after the drawer can do the swap for you.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const mover_mod = @import("mover.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const World = world_mod.World;

pub const Spinner = struct {
    /// Axis of rotation in the entity's local space; need not be normalised.
    axis: math.Vec = math.vec3_up,
    /// Angular speed in degrees per second (negative spins the other way).
    degrees_per_second: f32 = 90.0,
    /// Whether the spinner is active.
    enabled: bool = true,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "axis", .display_name = "Axis", .field_type = .vec3, .tooltip = "Local rotation axis, e.g. [0, 1, 0] for a turntable." },
    .{ .name = "degrees_per_second", .display_name = "Speed", .field_type = .float, .min = -3600.0, .max = 3600.0, .speed = 1.0, .tooltip = "Degrees per second." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off stops the rotation where it is." },
};

pub const meta = component_meta.describe(Spinner, .{
    .name = "Spinner",
    .category = "Animation",
    .description = "Rotates the entity about an axis while playing. Superseded by Mover in rotate mode.",
}, &fields);

/// Axes shorter than this are ignored (a zero axis has no direction).
const min_axis_length: f32 = 1e-6;

/// Advance every enabled `Spinner` that sits on an entity with a `Transform` by
/// `dt` seconds: the rotation composes about the entity's local axis.
///
/// An entity that also carries a `Mover` is skipped: the `Mover` is the one
/// that moves it, and a half-migrated entity must not turn twice as fast as the
/// number in either component says.
pub fn tick(world: *World, dt: f32) void {
    for (world.entitiesWith(Spinner)) |entity| {
        if (world.getComponent(entity, mover_mod.Mover) != null) continue;
        const spinner = world.getComponent(entity, Spinner) orelse continue;
        if (!spinner.enabled or spinner.degrees_per_second == 0 or dt == 0) continue;
        if (math.length3(spinner.axis)[0] < min_axis_length) continue;
        const transform = world.getComponentMut(entity, Transform) orelse continue;
        const angle = math.toRadians(spinner.degrees_per_second * dt);
        const delta = math.quatFromAxisAngle(spinner.axis, angle);
        // zmath's qmul(a, b) applies `a` first: rotate about the local axis, then
        // by the existing orientation. Renormalise so drift never accumulates.
        transform.rotation = normalize4(math.qmul(delta, transform.rotation));
    }
}

fn normalize4(quat: math.Quat) math.Quat {
    const len_sq = quat[0] * quat[0] + quat[1] * quat[1] + quat[2] * quat[2] + quat[3] * quat[3];
    if (len_sq <= 0) return math.qidentity;
    return quat / math.splat(@sqrt(len_sq));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spinner_tests.zig");
}
