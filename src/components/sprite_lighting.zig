//! SpriteLighting — how the `Sprite` or `Tilemap` beside it takes the
//! scene's 2D lights (docs/RENDERING.md → "2D lighting"): a normal map that
//! gives flat art relief, and the switch that keeps a sprite out of the
//! lighting altogether. Without one a sprite is lit flat whenever the scene
//! has a `Light2D`, and unlit when it has none.
//!
//! The normal map is laid out exactly like the sprite's texture (same sheet,
//! same frames — a `Tilemap`'s is a second tileset in the tileset's layout)
//! and uses the common convention: red is right, green is UP the picture,
//! blue out of it; a flat texel is (128, 128, 255).
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const SpriteLighting = struct {
    /// A tangent-space normal map (PNG under `assets/`) laid out like the
    /// sprite's texture; empty lights the sprite flat.
    normal_map: [128]u8 = @splat(0),
    normal_map_len: u8 = 0,
    /// How strongly the normal map bends the light: 0 flat, 1 as painted.
    normal_strength: f32 = 1,
    /// Off: the sprite ignores every `Light2D` and draws as it would unlit
    /// (a sign that glows, a sprite used as UI in the world).
    lit: bool = true,

    /// Set the normal map path (truncated at 127 bytes, NUL-terminated).
    pub fn setNormalMap(self: *SpriteLighting, path: []const u8) void {
        const copy_len = @min(path.len, self.normal_map.len - 1);
        @memcpy(self.normal_map[0..copy_len], path[0..copy_len]);
        self.normal_map[copy_len] = 0;
        self.normal_map_len = @intCast(copy_len);
    }

    /// The normal map path, without the NUL.
    pub fn getNormalMap(self: *const SpriteLighting) []const u8 {
        return self.normal_map[0..self.normal_map_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "normal_map", .display_name = "Normal Map", .field_type = .string, .len_field = "normal_map_len", .tooltip = "A tangent-space normal map (PNG or JPEG under assets/, green up) laid out like the sprite's texture; empty lights it flat." },
    .{ .name = "normal_strength", .display_name = "Normal Strength", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .tooltip = "How strongly the normal map bends the light: 0 flat, 1 as painted." },
    .{ .name = "lit", .display_name = "Lit", .field_type = .bool, .tooltip = "Off: ignores every Light2D and draws unlit." },
};

pub const meta = component_meta.describe(SpriteLighting, .{
    .name = "SpriteLighting",
    .category = "Rendering",
    .description = "A normal map for the Sprite or Tilemap beside it under 2D lights, or its way out of them.",
}, &fields);
