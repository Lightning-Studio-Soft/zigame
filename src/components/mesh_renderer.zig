//! Which mesh to render and with what material.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Mesh names the engine can build without an asset file.
pub const primitive_meshes = [_][]const u8{ "cube", "sphere", "plane", "cylinder", "cone", "torus" };

/// True when `name` is one of `primitive_meshes`.
pub fn isPrimitiveMesh(name: []const u8) bool {
    for (primitive_meshes) |primitive| {
        if (std.mem.eql(u8, primitive, name)) return true;
    }
    return false;
}

pub const MeshRenderer = struct {
    /// Mesh name: a primitive (`cube`, `sphere`, `plane`, `cylinder`, `cone`,
    /// `torus`) or a glTF file under `assets/` (`assets/x.glb`, optionally
    /// `assets/x.glb#Node` for one node of it).
    mesh: [128]u8 = @splat(0),
    mesh_len: u8 = 0,
    /// Material: a preset name, `#rrggbb`, or a PNG under `assets/` used as the
    /// base-colour texture. Empty keeps the mesh file's own materials.
    material: [128]u8 = @splat(0),
    material_len: u8 = 0,
    /// One of the looks the mesh file offers (`KHR_materials_variants`), by
    /// name, whatever its case. Empty is the file's own look.
    variant: [64]u8 = @splat(0),
    variant_len: u8 = 0,
    /// Whether this renderer is active.
    visible: bool = true,
    /// Cast shadows.
    cast_shadows: bool = true,
    /// Receive shadows.
    receive_shadows: bool = true,
    /// Draw the model's detail levels as the camera moves away (docs/ASSETS.md
    /// → "Detail levels"). Off: every triangle, at any distance.
    detail_levels: bool = true,
    /// Decals lie on it (docs/RENDERING.md → "Decals"). Off for whoever walks
    /// through one: a footprint stays on the ground and off the boot.
    receive_decals: bool = true,

    pub fn setMesh(self: *MeshRenderer, name: []const u8) void {
        const copy_len = @min(name.len, self.mesh.len - 1);
        @memcpy(self.mesh[0..copy_len], name[0..copy_len]);
        self.mesh[copy_len] = 0;
        self.mesh_len = @intCast(copy_len);
    }

    pub fn getMesh(self: *const MeshRenderer) []const u8 {
        return self.mesh[0..self.mesh_len];
    }

    pub fn setMaterial(self: *MeshRenderer, name: []const u8) void {
        const copy_len = @min(name.len, self.material.len - 1);
        @memcpy(self.material[0..copy_len], name[0..copy_len]);
        self.material[copy_len] = 0;
        self.material_len = @intCast(copy_len);
    }

    pub fn getMaterial(self: *const MeshRenderer) []const u8 {
        return self.material[0..self.material_len];
    }

    pub fn setVariant(self: *MeshRenderer, name: []const u8) void {
        const copy_len = @min(name.len, self.variant.len - 1);
        @memcpy(self.variant[0..copy_len], name[0..copy_len]);
        self.variant[copy_len] = 0;
        self.variant_len = @intCast(copy_len);
    }

    pub fn getVariant(self: *const MeshRenderer) []const u8 {
        return self.variant[0..self.variant_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "cube, sphere, plane, cylinder, cone, torus, or a glTF/GLB under assets/ (assets/x.glb, assets/x.glb#Node)." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "A preset (ground, blue, orange, red, green, yellow, white, black, metal, gold), #rrggbb, or a PNG or JPEG under assets/ as the base-colour texture; empty keeps the mesh file's materials." },
    .{ .name = "variant", .display_name = "Variant", .field_type = .string, .len_field = "variant_len", .presentation = true, .omit_default = true, .tooltip = "One of the looks a glTF file offers (KHR_materials_variants), by name; `zigame asset <dir> render <file>` lists them. Empty is the file's own look." },
    .{ .name = "visible", .display_name = "Visible", .field_type = .bool, .tooltip = "Off hides the mesh without removing it." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .tooltip = "Whether this mesh casts a shadow onto the rest of the scene." },
    .{ .name = "receive_shadows", .display_name = "Receive Shadows", .field_type = .bool, .tooltip = "Whether other objects' shadows fall on this mesh." },
    .{ .name = "detail_levels", .display_name = "Detail Levels", .field_type = .bool, .presentation = true, .omit_default = true, .tooltip = "Draw a model with fewer triangles as the camera moves away, never so few that a pixel shows it. Off draws all of them; a Lod beside it wins." },
    .{ .name = "receive_decals", .display_name = "Receive Decals", .field_type = .bool, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "Whether a Decal whose box it is in lies on it. Off for a character on a floor with decals." },
};

pub const meta = component_meta.describe(MeshRenderer, .{
    .name = "MeshRenderer",
    .category = "Rendering",
    .description = "Renders a mesh with a material.",
    .also = "model 3d object shape cube sphere visible",
}, &fields);

const std = @import("std");
