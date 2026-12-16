//! FaceShading — anime face shadows from an SDF map (docs/RENDERING.md →
//! "Anime face shading").
//!
//! A toon-shaded face lit by N·L alone shows every nose and cheek as a blob.
//! The anime answer is a hand-drawn shadow: a grey-scale map where each texel
//! holds the light angle (0..1 for 0..180° around the head) at which that spot
//! falls into shadow as the light swings from the front toward the head's +X
//! side — the side the map's `u` runs toward. The renderer projects the light
//! onto the head's horizontal plane, takes its angle from the head's forward
//! vector (+Z, the way a glTF model faces), mirrors the map when the light
//! comes from the -X side, and a texel is lit while its value is past the
//! angle — that threshold sweep replaces the N·L term on this mesh, for every
//! light. The head's axes are the `head` entity's own (this entity when `head`
//! is unset), so a turned head shades right.
//!
//! Only the mesh carrying this component reads the map; the material's
//! shadow tint (or its ramp) still colours the shadow side, so the face and
//! the body stay one palette.
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

/// Buffer size of the map path; the longest storable path is one byte less.
pub const texture_path_capacity: usize = 128;

pub const FaceShading = struct {
    /// Off: the mesh is lit like any other toon surface.
    enabled: bool = true,
    /// The SDF face-shadow map: a grey PNG under `assets/` (see the file
    /// comment for what a texel means). Empty shades the face by N·L.
    texture: [texture_path_capacity]u8 = @splat(0),
    texture_len: u8 = 0,
    /// The entity whose axes are the head's — +Z forward (the way a glTF
    /// model faces), +X the side the map's `u` runs toward; unset means this
    /// entity.
    head: Entity = sparse_set.null_entity,
    /// How soft the shadow's edge is, in map units (0 is a hard line).
    softness: f32 = 0.02,

    pub fn setTexture(self: *FaceShading, path: []const u8) void {
        const copy_len = @min(path.len, texture_path_capacity - 1);
        @memcpy(self.texture[0..copy_len], path[0..copy_len]);
        self.texture[copy_len] = 0;
        self.texture_len = @intCast(copy_len);
    }

    pub fn getTexture(self: *const FaceShading) []const u8 {
        return self.texture[0..self.texture_len];
    }

    /// Whether the renderer has a map to shade with.
    pub fn active(self: *const FaceShading) bool {
        return self.enabled and self.texture_len > 0;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off: the face is lit by N.L like any toon surface." },
    .{ .name = "texture", .display_name = "Shadow Map", .field_type = .string, .len_field = "texture_len", .tooltip = "Grey PNG or JPEG under assets/: each texel is the light angle (0..1 for 0..180 degrees from the front toward the head's +X side, the way u runs) at which it falls into shadow. Empty = N.L." },
    .{ .name = "head", .display_name = "Head", .field_type = .entity, .tooltip = "The entity whose axes are the head's: +Z forward (the way a glTF model faces), +X the side u runs toward; unset = this entity." },
    .{ .name = "softness", .display_name = "Softness", .field_type = .float, .min = 0.0, .max = 0.5, .speed = 0.005, .tooltip = "How soft the shadow's edge is (0 = a hard line)." },
};

pub const meta = component_meta.describe(FaceShading, .{
    .name = "FaceShading",
    .category = "Rendering",
    .description = "Anime face shadows on a toon head: an SDF shadow map, its threshold swept by the light's angle around the head, replaces N.L on this mesh.",
}, &fields);
