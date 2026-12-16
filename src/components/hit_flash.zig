//! HitFlash — the white flash a thing gives when it is hit (docs/RENDERING.md
//! → "Presentation").
//!
//! `strength` is how much of `color` is added to the mesh's emission this
//! frame, and it **decays** every tick by `decay` per second toward 0
//! (`components/presentation.zig`). A script or a reaction row sets
//! `strength = 1` on the hit and does nothing else: the flash fades on its
//! own. At 0 the renderer adds nothing and the picture is what it was.
//!
//! The flash rides the emission (linear radiance before the tone map), so on a
//! post-processed camera with bloom a strong flash blooms too.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const HitFlash = struct {
    /// The flash's colour (linear RGB), added to the emission times `strength`.
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// How much of `color` is added right now; set it to 1 (or more, for a
    /// glow that blooms) when the hit lands. Decays to 0.
    strength: f32 = 0.0,
    /// How much `strength` loses per second.
    decay: f32 = 6.0,

    /// One tick: the flash fades toward 0, never below it.
    pub fn tick(self: *HitFlash, dt: f32) void {
        if (!(self.strength > 0)) {
            self.strength = 0;
            return;
        }
        const rate = if (std.math.isFinite(self.decay)) @max(self.decay, 0.0) else 0.0;
        self.strength = @max(self.strength - rate * dt, 0.0);
    }

    /// The radiance added to the mesh this frame (linear RGB).
    pub fn radiance(self: *const HitFlash) math.Vec {
        const amount = if (std.math.isFinite(self.strength)) @max(self.strength, 0.0) else 0.0;
        return math.vec3(self.color[0] * amount, self.color[1] * amount, self.color[2] * amount);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "The flash's colour (linear RGB), added to the emission times Strength." },
    .{ .name = "strength", .display_name = "Strength", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .tooltip = "How much of the colour is added right now; set to 1 on a hit. Fades to 0 by Decay per second." },
    .{ .name = "decay", .display_name = "Decay", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .tooltip = "How much Strength loses per second." },
};

pub const meta = component_meta.describe(HitFlash, .{
    .name = "HitFlash",
    .category = "Rendering",
    .description = "A per-entity emissive flash with decay: set strength to 1 on a hit and it fades on its own.",
}, &fields);
