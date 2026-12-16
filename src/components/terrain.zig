//! Terrain — rolling ground generated from noise: a height field of
//! `resolution` x `resolution` vertices over a `size`-metre square, centred
//! on the entity (docs/RENDERING.md → "Terrain and water").
//!
//! The heights are fractal Perlin noise (`procgen/terrain.zig`, the parked
//! procgen tree's CPU generator): `octaves` layers, each twice the frequency
//! and half the height of the last, scaled to `height` metres. The same
//! numbers give the same hills on every machine, so a terrain is fully
//! described by this component — nothing is baked into the project. It is
//! drawn like a mesh: its `material` is any name `MeshRenderer.material`
//! takes, and a `Material` component beside it (`uv_scale` to tile a texture
//! across it) applies as it does to a mesh.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const Terrain = struct {
    /// Side of the square in metres, before `Transform.scale`.
    size: f32 = 64,
    /// Vertices along each side (2..256): 64 is 7,938 triangles.
    resolution: u32 = 64,
    /// Metres from the lowest valley to the highest peak, at most.
    height: f32 = 8,
    /// Features per metre: 0.05 is a hill every twenty metres.
    frequency: f32 = 0.05,
    /// Layers of detail, each twice as fine and half as tall (1..8).
    octaves: u32 = 5,
    /// Which landscape: another seed, other hills.
    seed: i32 = 1,
    /// A preset, `#rrggbb`, a PNG under `assets/` or a material file — the
    /// names `MeshRenderer.material` takes.
    material: [128]u8 = component_meta.fixedString(128, "ground"),
    material_len: u8 = 6,
    /// Cast shadows onto the rest of the scene (and itself).
    cast_shadows: bool = true,
    /// Other objects' shadows fall on it.
    receive_shadows: bool = true,

    /// Set the material name (truncated at 127 bytes).
    pub fn setMaterial(self: *Terrain, name: []const u8) void {
        const copy_len = @min(name.len, self.material.len - 1);
        @memcpy(self.material[0..copy_len], name[0..copy_len]);
        self.material[copy_len] = 0;
        self.material_len = @intCast(copy_len);
    }

    /// The material name, without the NUL.
    pub fn getMaterial(self: *const Terrain) []const u8 {
        return self.material[0..self.material_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .float, .min = 0.1, .max = 100000.0, .speed = 0.5, .tooltip = "Side of the square in metres, centred on the entity." },
    .{ .name = "resolution", .display_name = "Resolution", .field_type = .int, .min = 2.0, .max = 256.0, .tooltip = "Vertices along each side (2..256); 64 is about 8,000 triangles." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0.0, .max = 10000.0, .speed = 0.1, .tooltip = "Metres from the lowest valley to the highest peak, at most." },
    .{ .name = "frequency", .display_name = "Frequency", .field_type = .float, .min = 0.0001, .max = 100.0, .speed = 0.001, .tooltip = "Features per metre: 0.05 is a hill every twenty metres." },
    .{ .name = "octaves", .display_name = "Octaves", .field_type = .int, .min = 1.0, .max = 8.0, .tooltip = "Layers of detail, each twice as fine and half as tall." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .tooltip = "Which landscape: another seed, other hills." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "A preset, #rrggbb, a PNG or JPEG under assets/ or a material file, as for a MeshRenderer." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .tooltip = "Whether the hills cast shadows." },
    .{ .name = "receive_shadows", .display_name = "Receive Shadows", .field_type = .bool, .tooltip = "Whether other objects' shadows fall on it." },
};

pub const meta = component_meta.describe(Terrain, .{
    .name = "Terrain",
    .category = "Rendering",
    .description = "Rolling ground generated from fractal noise over a square, drawn with any material.",
}, &fields);
