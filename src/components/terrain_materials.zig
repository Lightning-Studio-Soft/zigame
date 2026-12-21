//! **TerrainMaterials** — up to eight surface materials over a height-mapped
//! `Terrain`, each where its rules say: a mask (a grey or colour picture laid
//! over the map, 0…1 across it), a range of slope and a range of height, each
//! with a soft edge (docs/RENDERING.md → "Ground materials").
//!
//! The rows paint in order over the terrain's own `material`: grass under
//! everything, rock where it is steep, snow up high, a path where a mask says.
//! Where two meet they blend. A material is any name `MeshRenderer.material`
//! takes (a preset, `#rrggbb`, a picture, a material file), its picture
//! repeating every `tile` metres, turned and shifted from place to place so
//! no repeat shows across a map of kilometres. The ground stays one draw a
//! tile. Draw-only: nothing in the simulation reads it, but a `TerrainScatter`
//! rule may grow on one of these materials (`on_material`).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Rows one terrain holds.
pub const max_materials = 8;
/// Bytes of a material's name.
pub const name_capacity = 64;
/// Bytes of a mask's path.
pub const path_capacity = 96;

/// Which of a mask picture's channels a rule reads. A grey picture reads the
/// same in red, green and blue.
pub const MaskChannel = enum(u8) { red, green, blue, alpha };

/// Heights past these are no limit.
pub const lowest: f32 = -10000;
pub const highest: f32 = 10000;

/// One material and where it lies.
pub const GroundMaterial = struct {
    /// A preset, `#rrggbb`, a picture under `assets/` or a material file.
    material: [name_capacity]u8 = component_meta.fixedString(name_capacity, "ground"),
    material_len: u8 = 6,
    /// Metres one repeat of its picture covers.
    tile: f32 = 4,
    /// A picture under `assets/` laid over the whole map; "" is everywhere.
    mask: [path_capacity]u8 = @splat(0),
    mask_len: u8 = 0,
    /// The mask's channel this row reads.
    mask_channel: MaskChannel = .red,
    /// The gentlest slope it lies on, in degrees from flat.
    slope_min: f32 = 0,
    /// The steepest slope it lies on, in degrees from flat.
    slope_max: f32 = 90,
    /// Degrees over which it fades in past either slope.
    slope_blend: f32 = 5,
    /// The lowest it lies, metres over the terrain's black.
    height_min: f32 = lowest,
    /// The highest it lies, metres over the terrain's black.
    height_max: f32 = highest,
    /// Metres over which it fades in past either height.
    height_blend: f32 = 10,

    pub fn getMaterial(self: *const GroundMaterial) []const u8 {
        return self.material[0..@min(self.material_len, name_capacity - 1)];
    }

    pub fn setMaterial(self: *GroundMaterial, name: []const u8) void {
        const len = @min(name.len, name_capacity - 1);
        @memset(&self.material, 0);
        @memcpy(self.material[0..len], name[0..len]);
        self.material_len = @intCast(len);
    }

    pub fn getMask(self: *const GroundMaterial) []const u8 {
        return self.mask[0..@min(self.mask_len, path_capacity - 1)];
    }

    pub fn setMask(self: *GroundMaterial, path: []const u8) void {
        const len = @min(path.len, path_capacity - 1);
        @memset(&self.mask, 0);
        @memcpy(self.mask[0..len], path[0..len]);
        self.mask_len = @intCast(len);
    }
};

pub const TerrainMaterials = struct {
    /// The materials, painted in order over the terrain's own.
    materials: [max_materials]GroundMaterial = @splat(.{}),
    material_count: u8 = 0,

    /// The rows in use.
    pub fn rows(self: *const TerrainMaterials) []const GroundMaterial {
        return self.materials[0..@min(self.material_count, max_materials)];
    }

    /// Add a row (dropped past `max_materials`); the new row to fill in.
    pub fn add(self: *TerrainMaterials, row: GroundMaterial) ?*GroundMaterial {
        if (self.material_count >= max_materials) return null;
        self.materials[self.material_count] = row;
        self.material_count += 1;
        return &self.materials[self.material_count - 1];
    }
};

pub const material_fields = [_]FieldDescriptor{
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "A preset, #rrggbb, a PNG or JPEG under assets/ or a material file, as for a MeshRenderer." },
    .{ .name = "tile", .display_name = "Tile", .field_type = .float, .min = 0.05, .max = 1000, .speed = 0.1, .tooltip = "Metres one repeat of its picture covers. Each place turns and shifts it, so no repeat shows from far off." },
    .{ .name = "mask", .display_name = "Mask", .field_type = .string, .len_field = "mask_len", .tooltip = "A picture under assets/ laid over the whole map (its left edge at the map's -X, its top at -Z): the material lies where it is light. Empty: everywhere its slope and height allow." },
    .{ .name = "mask_channel", .display_name = "Mask Channel", .field_type = .enum_field, .tooltip = "The mask's channel this material reads. A grey picture reads the same in red, green and blue; one RGBA picture can hold four masks." },
    .{ .name = "slope_min", .display_name = "Slope Min", .field_type = .float, .min = 0, .max = 90, .speed = 0.5, .tooltip = "The gentlest slope it lies on, in degrees from flat." },
    .{ .name = "slope_max", .display_name = "Slope Max", .field_type = .float, .min = 0, .max = 90, .speed = 0.5, .tooltip = "The steepest slope it lies on, in degrees from flat: rock from 35 to 90, snow up to 50." },
    .{ .name = "slope_blend", .display_name = "Slope Blend", .field_type = .float, .min = 0, .max = 90, .speed = 0.5, .tooltip = "Degrees over which it fades in past either slope." },
    .{ .name = "height_min", .display_name = "Height Min", .field_type = .float, .min = lowest, .max = highest, .speed = 1, .tooltip = "The lowest it lies, in metres over the terrain's black (its entity's own height). -10000 is no limit." },
    .{ .name = "height_max", .display_name = "Height Max", .field_type = .float, .min = lowest, .max = highest, .speed = 1, .tooltip = "The highest it lies, in metres over the terrain's black. 10000 is no limit." },
    .{ .name = "height_blend", .display_name = "Height Blend", .field_type = .float, .min = 0, .max = 1000, .speed = 0.5, .tooltip = "Metres over which it fades in past either height, wavering so the line is not a contour." },
};

pub const rows_descriptor = RowsDescriptor{
    .name = "materials",
    .display_name = "Materials",
    .row_name = "Material",
    .count_field = "material_count",
    .fields = &material_fields,
    .tooltip = "Up to 8 materials painted in order over the terrain's own: each lies where its mask, slope and height say, and blends where they meet.",
};

pub const fields = [_]FieldDescriptor{};

pub const rows = [_]RowsDescriptor{rows_descriptor};

pub const meta = component_meta.describeWithRows(TerrainMaterials, .{
    .name = "TerrainMaterials",
    .category = "Rendering",
    .description = "Up to eight surface materials over a height-mapped Terrain beside it, each by a mask, a slope and a height (rock on cliffs, snow on peaks, a path where a picture says), blended where they meet, with no repeat seen across kilometres.",
}, &fields, &rows);

test {
    _ = @import("terrain_ground_tests.zig");
}
