//! Light source component for scene illumination.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Light type.
pub const LightKind = enum(u8) {
    directional = 0,
    point = 1,
    spot = 2,
};

/// Light source component.
pub const LightComponent = struct {
    /// Type of light.
    kind: LightKind = .directional,
    /// Light color (RGBA, 0-1; alpha unused).
    color: math.Vec = .{ 1.0, 1.0, 1.0, 1.0 },
    /// Intensity multiplier.
    intensity: f32 = 1.0,
    /// Range (point/spot only).
    range: f32 = 10.0,
    /// Inner cone angle in degrees (spot only).
    inner_cone: f32 = 30.0,
    /// Outer cone angle in degrees (spot only).
    outer_cone: f32 = 45.0,
    /// Cast shadows.
    cast_shadows: bool = true,
    /// A sun's shadow cascades, 1..4 (docs/RENDERING.md → "Cascades"): the
    /// view out to `shadow_distance` split into this many maps, near ones
    /// sharp and far ones coarse. 1 is the single map every scene had.
    shadow_cascades: u32 = 1,
    /// How far from the camera a sun's shadows reach, in metres.
    shadow_distance: f32 = 40.0,
    /// The fraction of each cascade, at its far end, over which it fades into
    /// the next one, so the split never shows as a seam. 0 = a hard switch.
    cascade_blend: f32 = 0.1,
    /// How big the light is, for contact-hardening (PCSS) shadows that are
    /// sharp where they touch their caster and soft further away
    /// (docs/RENDERING.md → "Soft shadows"): degrees of sky for a sun (the
    /// real one is 0.5), metres of radius for a spot. 0 = the fixed 3×3 filter
    /// every shadow had; point lights ignore it.
    shadow_softness: f32 = 0.0,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "kind", .display_name = "Type", .field_type = .enum_field, .tooltip = "directional (sun, uses the Transform's -Z), point or spot." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "RGBA, 0..1." },
    .{ .name = "intensity", .display_name = "Intensity", .field_type = .float, .min = 0.0, .max = 100.0, .tooltip = "How bright the light is; 0 turns it off." },
    .{ .name = "range", .display_name = "Range", .field_type = .float, .min = 0.1, .max = 10000.0, .tooltip = "Metres (point and spot)." },
    .{ .name = "inner_cone", .display_name = "Inner Cone", .field_type = .float, .min = 0.0, .max = 90.0, .tooltip = "Degrees (spot)." },
    .{ .name = "outer_cone", .display_name = "Outer Cone", .field_type = .float, .min = 0.0, .max = 90.0, .tooltip = "Degrees (spot)." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .tooltip = "Off lights the scene without casting any shadow (cheaper)." },
    .{ .name = "shadow_cascades", .display_name = "Shadow Cascades", .field_type = .int, .min = 1.0, .max = 4.0, .tooltip = "Sun only: how many shadow maps split the view out to Shadow Distance (1-4). More = sharp near shadows over a long reach." },
    .{ .name = "shadow_distance", .display_name = "Shadow Distance", .field_type = .float, .min = 1.0, .max = 2000.0, .tooltip = "Sun only: metres from the camera the shadows reach." },
    .{ .name = "cascade_blend", .display_name = "Cascade Blend", .field_type = .float, .min = 0.0, .max = 0.5, .speed = 0.01, .tooltip = "Sun only: the fraction of each cascade over which it fades into the next, hiding the seam. 0 = hard switch." },
    .{ .name = "shadow_softness", .display_name = "Shadow Softness", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .tooltip = "Light size for soft shadows that sharpen where they touch their caster: degrees for a sun (0.5 is the real sun), metres of radius for a spot. 0 = fixed hard filter. Wider than 3 degrees (1.4 at low): take 3 Shadow Cascades at Shadow Quality high, or the sun can shine through thin walls as in 1.0." },
};

pub const meta = component_meta.describe(LightComponent, .{
    .name = "Light",
    .category = "Rendering",
    .description = "Light source for scene illumination.",
    .also = "lamp sun spot spotlight bulb torch lantern bright shadow",
}, &fields);
