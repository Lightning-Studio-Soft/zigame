//! Outline — an inked line around a mesh (docs/RENDERING.md → "Outlines").
//!
//! Drawn as an **inverted hull**: the same mesh again, its vertices pushed out
//! along their normals by `width` screen pixels (measured at 1080p, scaled with
//! the picture), front faces culled, in one flat `color`. So the line follows
//! the silhouette and the creases the depth test lets through, and it stays
//! the same thickness as the camera moves. Nothing about the PBR or toon
//! shading changes: a scene without an `Outline` renders exactly as before.
//!
//! `vertex_alpha_width` reads the mesh's `COLOR_0` vertex colours (a glTF
//! file's; `assets/gltf.zig` carries them): the alpha lane scales the width
//! per vertex, so an artist paints thin lines at the fingers and none inside
//! the hair by painting alpha. A mesh with no vertex colours draws the full
//! width everywhere.
//!
//! The other kind of line — a screen-space edge over depth and normal
//! discontinuities, for everything at once — is `PostProcess.edges`.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// The widest line, in pixels at 1080p.
pub const max_width: f32 = 32.0;

pub const Outline = struct {
    /// Off: no hull is drawn (the component stays).
    enabled: bool = true,
    /// Line width in pixels of a 1080-pixel-tall picture, scaled with the
    /// picture's height so a 4K capture keeps the look.
    width: f32 = 2.0,
    /// The line's colour (linear RGB); black is the ink.
    color: math.Vec = .{ 0, 0, 0, 1 },
    /// Multiply the width by each vertex's `COLOR_0` alpha (a glTF mesh's
    /// vertex colours); a mesh without them keeps the full width.
    vertex_alpha_width: bool = false,

    /// The width the renderer draws: clamped, 0 when off.
    pub fn effectiveWidth(self: *const Outline) f32 {
        if (!self.enabled) return 0;
        const finite = if (self.width == self.width) self.width else 0;
        return @min(@max(finite, 0.0), max_width);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off: no line is drawn." },
    .{ .name = "width", .display_name = "Width", .field_type = .float, .min = 0.0, .max = 32.0, .speed = 0.1, .tooltip = "Line width in pixels at 1080p (scaled with the picture's height)." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "The line's colour (linear RGB)." },
    .{ .name = "vertex_alpha_width", .display_name = "Vertex Alpha Width", .field_type = .bool, .tooltip = "Multiply the width by each vertex's COLOR_0 alpha (a glTF mesh's vertex colours), so a painted alpha thins or removes the line." },
};

pub const meta = component_meta.describe(Outline, .{
    .name = "Outline",
    .category = "Rendering",
    .description = "An inked line around the mesh (an inverted hull): a width in screen pixels, one colour, thinned by the vertex colours' alpha when asked.",
    .also = "toon ink edge highlight border",
}, &fields);
