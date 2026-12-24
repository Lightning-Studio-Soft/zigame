//! Sprite — a flat, textured quad drawn from the entity's `Transform`
//! (position, rotation, scale). Renders through a dedicated billboard-style
//! pass (`gpu/sprite_pipeline.zig`), alpha-blended and depth-tested against
//! the 3D scene but never writing depth, drawn after opaque meshes and before
//! particles (`docs/RENDERING.md` → "Sprites and tilemaps").
//!
//! The component is authored settings only, exactly like `ParticleEmitter` and
//! `MeshRenderer` — there is no runtime state to hide anywhere: `frame`
//! animates a sheet by being written from Lua (`self:set("Sprite", {frame =
//! n})`), and everything else about placement (`Transform`) already lives on
//! the entity.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// How the sprite's texture is sampled. `nearest` keeps pixel art crisp at any
/// scale; `linear` (the default, matching every other textured surface in the
/// renderer) softens magnified edges.
pub const Filter = enum(u8) {
    /// Smooth magnification.
    linear = 0,
    /// Crisp pixel art at any scale.
    nearest = 1,
    /// Whatever the texture's `<file>.import.json` sidecar says (`linear`
    /// when there is none) — the default, so a pixel-art project sets
    /// `filter: "nearest"` once per file instead of once per entity
    /// (docs/ASSETS.md -> "Import settings").
    auto = 2,
};

pub const Sprite = struct {
    /// A PNG under `assets/`; empty draws a plain white quad (tinted by `color`).
    texture: [128]u8 = @splat(0),
    texture_len: u8 = 0,
    /// Full width/height in world metres, before `Transform.scale`.
    size: math.Vec = .{ 1, 1, 0, 0 },
    /// Where `Transform.position` sits within the quad, 0..1 on each axis:
    /// `{0, 0}` is the bottom-left corner, `{0.5, 0.5}` (the default) is the
    /// centre, `{1, 1}` is the top-right corner.
    pivot: math.Vec = .{ 0.5, 0.5, 0, 0 },
    /// Multiplies the sampled texture (or the plain quad when `texture` is
    /// empty), RGBA 0..1.
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// Mirror the sampled UVs horizontally.
    flip_x: bool = false,
    /// Mirror the sampled UVs vertically.
    flip_y: bool = false,
    /// Which cell of the sheet to draw: `frame % frames.x` is the column,
    /// `frame / frames.x` the row, both from the top-left, row-major. Animate
    /// a sheet by writing this from Lua on a timer.
    frame: u32 = 0,
    /// Columns × rows the texture is cut into. `{1, 1}` (the default) is "the
    /// whole texture is the sprite" — no sheet at all.
    frames: math.Vec = .{ 1, 1, 0, 0 },
    /// Draw order within the sprite pass: higher draws on top of lower on any
    /// overlap (ties broken by `Transform.position.y`, ascending).
    layer: i32 = 0,
    /// On: the quad always faces the camera (for a sprite in an otherwise-3D
    /// scene). Off (the default): the quad lies flat in the entity's own
    /// local XY plane, following `Transform.rotation` like any other mesh —
    /// the natural choice for a 2D game.
    billboard: bool = false,
    /// How the texture is sampled.
    filter: Filter = .auto,

    /// Set the texture path (truncated at 127 bytes, NUL-terminated).
    pub fn setTexture(self: *Sprite, path: []const u8) void {
        const copy_len = @min(path.len, self.texture.len - 1);
        @memcpy(self.texture[0..copy_len], path[0..copy_len]);
        self.texture[copy_len] = 0;
        self.texture_len = @intCast(copy_len);
    }

    /// The texture path, without the NUL.
    pub fn getTexture(self: *const Sprite) []const u8 {
        return self.texture[0..self.texture_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "texture", .display_name = "Texture", .field_type = .string, .len_field = "texture_len", .tooltip = "A PNG or JPEG under assets/; empty draws a plain white quad tinted by Color." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec2, .min = 0.001, .max = 10000.0, .speed = 0.05, .tooltip = "Full width/height in world metres, before Transform.scale." },
    .{ .name = "pivot", .display_name = "Pivot", .field_type = .vec2, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Where Transform.position sits in the quad, 0..1 (0.5, 0.5 is the centre)." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "Multiplies the sampled texture (or the plain quad), RGBA 0..1." },
    .{ .name = "flip_x", .display_name = "Flip X", .field_type = .bool, .tooltip = "Mirror the sampled UVs horizontally." },
    .{ .name = "flip_y", .display_name = "Flip Y", .field_type = .bool, .tooltip = "Mirror the sampled UVs vertically." },
    .{ .name = "frame", .display_name = "Frame", .field_type = .int, .min = 0.0, .max = 65535.0, .tooltip = "Which cell of the sheet to draw (row-major from the top-left)." },
    .{ .name = "frames", .display_name = "Frames", .field_type = .vec2, .min = 1.0, .max = 1024.0, .speed = 1.0, .tooltip = "Columns x rows the texture is cut into; {1, 1} is the whole texture." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .int, .tooltip = "Draw order within the sprite pass: higher draws on top on overlap." },
    .{ .name = "billboard", .display_name = "Billboard", .field_type = .bool, .tooltip = "On: always faces the camera. Off: lies flat in the entity's local XY plane." },
    .{ .name = "filter", .display_name = "Filter", .field_type = .enum_field, .tooltip = "auto (the texture's import sidecar decides), linear (smooth) or nearest (crisp pixel art)." },
};

pub const meta = component_meta.describe(Sprite, .{
    .name = "Sprite",
    .category = "Rendering",
    .description = "A flat, textured quad. Renders through its own alpha-blended pass, after opaque meshes and before particles.",
    .also = "picture image 2d",
}, &fields);
