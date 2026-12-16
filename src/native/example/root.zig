//! A project's native code (docs/PROJECT_FORMAT.md -> "Native
//! code"): `Wobble`, a component written in Zig, and the system that moves
//! every entity carrying one. This file is `src/root.zig` of the engine's own
//! example project — the tests write it into a fresh project and build it with
//! the pinned Zig — and it is the shape every project's `src/root.zig` has.
const std = @import("std");
const zigame = @import("zigame");

/// Bobs an entity along an axis around where it stood when play started.
pub const Wobble = struct {
    amplitude: f32 = 0.5,
    frequency: f32 = 1.0,
    axis: zigame.Vec = .{ 0, 1, 0, 0 },
    enabled: bool = true,
    /// Runtime only (no descriptor, so never saved and not in the digest):
    /// seconds of wobbling, and where it started from.
    elapsed: f32 = 0,
    origin: zigame.Vec = .{ 0, 0, 0, 0 },
    started: bool = false,

    pub const component = zigame.describe(@This(), .{
        .name = "Wobble",
        .category = "Motion",
        .description = "Bobs the entity along an axis while the scene plays (native code: src/root.zig).",
    }, &.{
        .{ .name = "amplitude", .display_name = "Amplitude", .field_type = .float, .min = 0, .max = 100, .speed = 0.01, .tooltip = "How far from where it started it goes, in metres." },
        .{ .name = "frequency", .display_name = "Frequency", .field_type = .float, .min = 0, .max = 60, .speed = 0.01, .tooltip = "Round trips per second." },
        .{ .name = "axis", .display_name = "Axis", .field_type = .vec3, .tooltip = "The direction it moves along, e.g. [0, 1, 0] for up and down." },
        .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off holds it where it is." },
    });
};

/// What this library registers, in the order the registry lists them.
pub const components = .{Wobble};

/// What runs every fixed step while the scene plays, in this order.
pub const systems = .{zigame.system("wobble", wobble)};

fn wobble(ctx: *zigame.Context) void {
    for (ctx.query(Wobble)) |entity| {
        const state = ctx.get(entity, Wobble) orelse continue;
        if (!state.enabled) continue;
        const transform = ctx.get(entity, zigame.Transform) orelse continue;
        if (!state.started) {
            state.origin = transform.position;
            state.started = true;
        }
        state.elapsed += ctx.dt();
        const offset = @sin(state.elapsed * state.frequency * std.math.tau) * state.amplitude;
        transform.position = state.origin + state.axis * @as(zigame.Vec, @splat(offset));
    }
}
