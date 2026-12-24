//! Light2D — a light for the sprite pass: sprites and tile maps are lit by
//! it, 3D meshes are not (docs/RENDERING.md → "2D lighting").
//!
//! **A scene with no `Light2D` draws its sprites exactly as before**: flat,
//! unlit, the texture times the tint. The first `Light2D` switches 2D
//! lighting on for the whole scene: every sprite is then lit by the
//! `ambient` lights (a colour everywhere) plus every `point` light near it
//! — so a scene with only point lights is dark away from them, a night with
//! torches. A sprite opts out with a `SpriteLighting` whose `lit` is off, and
//! one with a normal map there catches the light by its relief.
//!
//! A point light sits at its entity's position; `radius` is how far it
//! reaches in the world and `falloff` how it fades to that edge. `height`
//! lifts it toward the viewer, off the sprite's plane, which is how steeply
//! it rakes across a normal-mapped sprite (a flat sprite ignores it).
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// What the light is.
pub const Kind = enum(u8) {
    /// A light at the entity, fading to nothing at `radius`.
    point = 0,
    /// The same light on every sprite, everywhere (a sky, a mood).
    ambient = 1,
};

pub const Light2D = struct {
    /// Point (at the entity) or ambient (everywhere).
    kind: Kind = .point,
    /// RGBA 0..1 (alpha unused), linear light.
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// Multiplies the colour; 0 turns the light off.
    intensity: f32 = 1,
    /// Metres the point light reaches; nothing past it.
    radius: f32 = 5,
    /// How it fades to the edge: 1 is linear, 2 (the default) softer at
    /// the rim, higher keeps the light in a tighter pool.
    falloff: f32 = 2,
    /// Metres above the sprite plane, toward the viewer: how steeply the
    /// light rakes across a normal map.
    height: f32 = 1,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "kind", .display_name = "Type", .field_type = .enum_field, .tooltip = "point (at the entity, fading to Radius) or ambient (the same light on every sprite)." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "RGBA 0..1, linear light." },
    .{ .name = "intensity", .display_name = "Intensity", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .tooltip = "Multiplies the colour; 0 turns the light off." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.01, .max = 10000.0, .speed = 0.05, .tooltip = "Metres the point light reaches." },
    .{ .name = "falloff", .display_name = "Falloff", .field_type = .float, .min = 0.1, .max = 16.0, .speed = 0.05, .tooltip = "How it fades to the edge: 1 linear, 2 softer at the rim, higher a tighter pool." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .tooltip = "Metres above the sprite plane: how steeply it rakes across a normal map." },
};

pub const meta = component_meta.describe(Light2D, .{
    .name = "Light2D",
    .category = "Rendering",
    .description = "A light for sprites and tile maps; the first one turns 2D lighting on for the scene.",
    .also = "lamp torch bright 2d",
}, &fields);
