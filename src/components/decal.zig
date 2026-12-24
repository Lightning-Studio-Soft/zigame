//! Decal — a picture projected onto whatever opaque surface lies inside a
//! box: a scorch mark on the floor, a poster on a wall, a puddle across two
//! crates (docs/RENDERING.md → "Decals").
//!
//! The box is the entity's `Transform` times `size`: the picture spans the
//! box's local X (width) and Z (height, the texture's top row at −Z) and is
//! projected DOWN its local −Y through `size.y` metres, like a sticker
//! dropped onto what is below it. Turn the entity to put one on a wall.
//! Nothing is stored at runtime: the renderer reconstructs every pixel's
//! position from the opaque pass's depth, so a decal lands on moving
//! objects that pass through its box too, unless it is for its parent alone.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// How the picture meets the surface under it.
pub const Blend = enum(u8) {
    /// Painted over the surface (`color × texture`, opacity from its alpha),
    /// unlit — a sign, a poster, paint.
    alpha = 0,
    /// Multiplies the lit surface — dirt, scorch marks, stains: the light and
    /// shadow under it are kept.
    multiply = 1,
};

pub const Decal = struct {
    /// A PNG under `assets/`; empty projects a plain rectangle of `color`.
    texture: [128]u8 = @splat(0),
    texture_len: u8 = 0,
    /// Multiplies the texture, RGBA 0..1; its alpha scales the opacity.
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// The projection box in metres before `Transform.scale`: X is the
    /// picture's width, Z its height, Y how deep it reaches.
    size: math.Vec = .{ 1, 1, 1, 0 },
    /// How the picture meets the surface.
    blend: Blend = .alpha,
    /// 0 projects onto every surface in the box; 1 fades out surfaces turned
    /// away from the projection axis (the sides of a crate under a floor decal).
    normal_fade: f32 = 0.5,
    /// Draw order among decals: higher lands on top where two overlap.
    order: i32 = 0,
    /// The light falls on it as on what it lies on, and a `Material` beside it
    /// gives it its maps: bumps, roughness, metal, glow. Off, it is as bright
    /// by night as by day.
    lit: bool = false,
    /// It lies on the nearest thing over it that has a mesh, its own or under
    /// it, and on what hangs under that, never on what comes into its box: a
    /// number on a moving car. Without a parent: on its own entity.
    only_parent: bool = false,
    /// Metres from the camera at which it is gone, faded over the last fifth of
    /// them; 0 never fades.
    fade_distance: f32 = 0,

    /// Set the texture path (truncated at 127 bytes, NUL-terminated).
    pub fn setTexture(self: *Decal, path: []const u8) void {
        const copy_len = @min(path.len, self.texture.len - 1);
        @memcpy(self.texture[0..copy_len], path[0..copy_len]);
        self.texture[copy_len] = 0;
        self.texture_len = @intCast(copy_len);
    }

    /// The texture path, without the NUL.
    pub fn getTexture(self: *const Decal) []const u8 {
        return self.texture[0..self.texture_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "texture", .display_name = "Texture", .field_type = .string, .len_field = "texture_len", .tooltip = "A PNG or JPEG under assets/; empty projects a plain rectangle of Color." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "Multiplies the texture, RGBA 0..1; alpha scales the opacity." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .min = 0.001, .max = 10000.0, .speed = 0.05, .tooltip = "The projection box in metres: X width, Z height (texture top at -Z), Y how deep it reaches down its local -Y." },
    .{ .name = "blend", .display_name = "Blend", .field_type = .enum_field, .tooltip = "alpha paints over the surface; multiply darkens the lit surface (dirt, scorch marks)." },
    .{ .name = "normal_fade", .display_name = "Normal Fade", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "0 projects onto every surface in the box; 1 fades out surfaces turned away from the projection axis." },
    .{ .name = "order", .display_name = "Order", .field_type = .int, .tooltip = "Draw order among decals: higher lands on top where two overlap." },
    .{ .name = "lit", .display_name = "Lit", .field_type = .bool, .omit_default = true, .presentation = true, .since = "1.1.0", .tooltip = "The light falls on it, and a Material beside it gives it a normal, roughness, metal and glow map; off, it is as bright by night as by day." },
    .{ .name = "only_parent", .display_name = "Only Parent", .field_type = .bool, .omit_default = true, .presentation = true, .since = "1.1.0", .tooltip = "Lies on the nearest parent with a mesh and what hangs under that, never on what else is in its box: a number on a moving car." },
    .{ .name = "fade_distance", .display_name = "Fade Distance", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .omit_default = true, .presentation = true, .since = "1.1.0", .tooltip = "Metres from the camera at which it is gone, faded over the last fifth; 0 never fades." },
};

pub const meta = component_meta.describe(Decal, .{
    .name = "Decal",
    .category = "Rendering",
    .description = "A picture projected down its box onto the opaque surfaces in it: scorch marks, posters, puddles.",
    .also = "sticker blood bullet hole stain",
}, &fields);
