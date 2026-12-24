//! **Image** — a picture on a screen: a logo, an icon, a panel background
//! (docs/UI.md).
//!
//! The texture is a project-relative path under `assets/` — the same string a
//! `Sprite` or a `MeshRenderer` material takes, so a picture dropped into the
//! project is usable on a screen with no import step of its own
//! (docs/ASSETS.md).
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const Fit = ui_common.Fit;

pub const Image = struct {
    /// The picture: a project-relative path (`assets/textures/logo.png`).
    texture: [ui_common.max_source_len + 1]u8 = @splat(0),
    texture_len: u8 = 0,
    /// How it fills its box.
    fit: Fit = .contain,
    /// Multiplied into every pixel: a theme role or `#rrggbbaa`. Empty is
    /// white (the picture as it is).
    tint: ui_common.ColorText = @splat(0),
    tint_len: u8 = 0,
    /// Corner radius in pixels at 1080p; −1 takes the theme's, 0 is square.
    radius: f32 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 256, 256, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getTexture(self: *const Image) []const u8 {
        return self.texture[0..self.texture_len];
    }

    pub fn setTexture(self: *Image, text: []const u8) void {
        ui_common.setString(&self.texture, &self.texture_len, text);
    }

    pub fn getTint(self: *const Image) []const u8 {
        return self.tint[0..self.tint_len];
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "texture", .display_name = "Texture", .field_type = .string, .len_field = "texture_len", .tooltip = "The picture: a project-relative path under assets/, e.g. assets/textures/logo.png." },
    .{ .name = "fit", .display_name = "Fit", .field_type = .enum_field, .tooltip = "stretch (fill, distorting), contain (the whole picture, no bigger than its file at 1080p) or cover (fill, cropping)." },
    .{ .name = "tint", .display_name = "Tint", .field_type = .string, .len_field = "tint_len", .tooltip = "Multiplied into every pixel: a theme role or #rrggbbaa. Empty leaves the picture as it is." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = -1, .max = 256, .speed = 0.5, .tooltip = "Corner radius in pixels at 1080p; -1 takes the theme's." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const meta = component_meta.describe(Image, .{
    .name = "Image",
    .category = "UI",
    .description = "A picture on a screen: a logo, an icon or a panel background, from a file under assets/.",
    .also = "logo icon",
}, &fields);
