//! **FogVolume** — a box or a ball of fog an artist places (docs/RENDERING.md →
//! "Air that light shines through"): haze under a street lamp, mist over a pond,
//! or, with a density below 0, a clear pocket in the scene's air.
//!
//! It is drawn by the scene's volumetric air, so it shows only where the
//! `Environment` has `air` on (`zigame check` says so when it is off). The
//! entity's `Transform` places, turns and scales it. Every field is
//! presentation: the simulation never reads the fog.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// What a `FogVolume` fills.
pub const Shape = enum(u8) {
    /// `size` is its width, height and depth.
    box = 0,
    /// The ellipsoid that touches the sides of `size`.
    sphere = 1,
};

pub const FogVolume = struct {
    shape: Shape = .box,
    /// Metres across, before `Transform.scale`.
    size: math.Vec = .{ 10, 4, 10, 0 },
    /// Added to the air's density inside, per metre; below 0 it takes fog away.
    density: f32 = 0.1,
    /// What the fog in it scatters: white keeps the light's own colour.
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// The share of the way in from the edge over which it fades: 0 is a hard
    /// edge, 1 fades from the very middle.
    softness: f32 = 0.5,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "shape", .display_name = "Shape", .field_type = .enum_field, .presentation = true, .tooltip = "box or sphere (an ellipsoid when Size is not even)." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .min = 0.01, .max = 100000.0, .speed = 0.1, .presentation = true, .tooltip = "Width, height and depth in metres, before the Transform's scale." },
    .{ .name = "density", .display_name = "Density", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.005, .presentation = true, .tooltip = "Fog added inside, per metre. 0.1 hides things ~30 m away. Below 0 it takes the scene's fog away." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .presentation = true, .tooltip = "What the fog scatters. White keeps the colour of the light in it." },
    .{ .name = "softness", .display_name = "Softness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "How soft the edge is: 0 is hard, 1 fades from the very middle." },
};

pub const meta = component_meta.describe(FogVolume, .{
    .name = "FogVolume",
    .category = "Rendering",
    .description = "A box or sphere of fog that light shines through; Density below 0 clears the air. Needs Environment.air.",
}, &fields);

test {
    _ = @import("fog_volume_tests.zig");
}
