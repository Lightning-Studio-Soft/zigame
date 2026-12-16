//! The layers a surface can have over plain metal and roughness
//! (docs/RENDERING.md → "Surface layers"): a clear coat, sheen, a coloured or
//! weak highlight, brushed metal, a thin film, glass and thin leaves. The one
//! description a glTF material (`gltf_material.zig`) and the `Material`
//! component both fill, under the same field names, and the renderer draws
//! (`gpu/layered_pipeline.zig`).
//!
//! Core layer: no GPU, no C.
const std = @import("std");
const gltf = @import("gltf.zig");
const gltf_material = @import("gltf_material.zig");

const Map = gltf_material.Map;

/// One thing a surface can have besides its metal and roughness. Each is code
/// of its own in the shader, compiled in only where a material has it.
pub const Layer = enum {
    /// How strong and what colour the highlight is, the index of refraction
    /// included (`KHR_materials_specular`, `KHR_materials_ior`).
    specular,
    /// A clear varnish over everything (`KHR_materials_clearcoat`).
    coat,
    /// Cloth fibres that catch the light at the edge (`KHR_materials_sheen`).
    sheen,
    /// A grain that stretches the highlight (`KHR_materials_anisotropy`).
    anisotropy,
    /// A film whose colour turns with the view (`KHR_materials_iridescence`).
    iridescence,
    /// Glass (`KHR_materials_transmission`, `KHR_materials_volume`).
    transmission,
    /// Light through a leaf or paper (`KHR_materials_diffuse_transmission`).
    diffuse_transmission,

    /// Where a glTF material names the maps of its layers: the extension, the
    /// property, the map.
    pub const named_maps = [_]struct { extension: []const u8, property: []const u8, map: Map }{
        .{ .extension = "KHR_materials_clearcoat", .property = "clearcoatTexture", .map = .clearcoat },
        .{ .extension = "KHR_materials_clearcoat", .property = "clearcoatRoughnessTexture", .map = .clearcoat_roughness },
        .{ .extension = "KHR_materials_clearcoat", .property = "clearcoatNormalTexture", .map = .clearcoat_normal },
        .{ .extension = "KHR_materials_sheen", .property = "sheenColorTexture", .map = .sheen_color },
        .{ .extension = "KHR_materials_sheen", .property = "sheenRoughnessTexture", .map = .sheen_roughness },
        .{ .extension = "KHR_materials_specular", .property = "specularTexture", .map = .specular },
        .{ .extension = "KHR_materials_specular", .property = "specularColorTexture", .map = .specular_color },
        .{ .extension = "KHR_materials_transmission", .property = "transmissionTexture", .map = .transmission },
        .{ .extension = "KHR_materials_volume", .property = "thicknessTexture", .map = .thickness },
        .{ .extension = "KHR_materials_anisotropy", .property = "anisotropyTexture", .map = .anisotropy },
        .{ .extension = "KHR_materials_iridescence", .property = "iridescenceTexture", .map = .iridescence },
        .{ .extension = "KHR_materials_iridescence", .property = "iridescenceThicknessTexture", .map = .iridescence_thickness },
        .{ .extension = "KHR_materials_diffuse_transmission", .property = "diffuseTransmissionTexture", .map = .diffuse_transmission },
        .{ .extension = "KHR_materials_diffuse_transmission", .property = "diffuseTransmissionColorTexture", .map = .diffuse_transmission_color },
    };

    /// The layer that reads `map`; null for one of the plain surface's.
    pub fn of(map: Map) ?Layer {
        for (std.enums.values(Layer)) |layer| {
            if (std.mem.indexOfScalar(Map, layer.maps(), map) != null) return layer;
        }
        return null;
    }

    /// The maps that only this layer reads.
    pub fn maps(self: Layer) []const Map {
        return switch (self) {
            .specular => &.{ .specular, .specular_color },
            .coat => &.{ .clearcoat, .clearcoat_roughness, .clearcoat_normal },
            .sheen => &.{ .sheen_color, .sheen_roughness },
            .anisotropy => &.{.anisotropy},
            .iridescence => &.{ .iridescence, .iridescence_thickness },
            .transmission => &.{ .transmission, .thickness },
            .diffuse_transmission => &.{ .diffuse_transmission, .diffuse_transmission_color },
        };
    }
};

pub const LayerSet = std.EnumSet(Layer);

/// The highest index of refraction drawn, at which the surface reflects all of
/// the light: what an `ior` of 0 means in a glTF file.
pub const most_ior: f32 = 1000;

/// Every number of every layer. The defaults are the plain surface.
pub const Layers = struct {
    /// The index of refraction: 1.5 is glass and most plastics.
    ior: f32 = 1.5,
    specular: f32 = 1,
    specular_color: [3]f32 = .{ 1, 1, 1 },
    clearcoat: f32 = 0,
    clearcoat_roughness: f32 = 0,
    /// The coat's own normal map; a file's alone.
    clearcoat_normal_scale: f32 = 1,
    sheen_color: [3]f32 = .{ 0, 0, 0 },
    sheen_roughness: f32 = 0,
    anisotropy: f32 = 0,
    /// Degrees the grain is turned from the mesh's u, counter-clockwise.
    anisotropy_rotation: f32 = 0,
    iridescence: f32 = 0,
    iridescence_ior: f32 = 1.3,
    /// Nanometres; the thinnest is a file's alone, for its map.
    iridescence_thickness_min: f32 = 100,
    iridescence_thickness: f32 = 400,
    transmission: f32 = 0,
    /// Metres of it the light crosses, in the mesh's own size. 0 is a pane so
    /// thin it bends and tints nothing.
    thickness: f32 = 0,
    /// After how many metres inside, white light is `attenuation_color`. 0:
    /// never, it takes nothing away.
    attenuation_distance: f32 = 0,
    attenuation_color: [3]f32 = .{ 1, 1, 1 },
    diffuse_transmission: f32 = 0,
    diffuse_transmission_color: [3]f32 = .{ 1, 1, 1 },

    /// Every number held to what its layer can draw.
    pub fn sane(self: Layers) Layers {
        var out = self;
        const defaults = Layers{};
        inline for (comptime std.meta.fieldNames(Layers)) |name| {
            const highest: f32 = comptime if (std.mem.endsWith(u8, name, "ior"))
                most_ior
            else if (std.mem.startsWith(u8, name, "iridescence_thickness"))
                5000
            else if (std.mem.eql(u8, name, "thickness") or std.mem.eql(u8, name, "attenuation_distance"))
                1e6
            else if (std.mem.eql(u8, name, "specular_color"))
                // Above 1 a texture may bring it back down; the reflectance it
                // makes is held to 1 where it is drawn.
                100
            else
                1;
            const lowest: f32 = comptime if (std.mem.endsWith(u8, name, "ior")) 1 else 0;
            if (comptime std.mem.eql(u8, name, "anisotropy_rotation")) {
                if (!std.math.isFinite(out.anisotropy_rotation)) out.anisotropy_rotation = 0;
            } else if (comptime std.mem.eql(u8, name, "clearcoat_normal_scale")) {
                out.clearcoat_normal_scale = if (std.math.isFinite(out.clearcoat_normal_scale)) std.math.clamp(out.clearcoat_normal_scale, -8, 8) else 1;
            } else if (@FieldType(Layers, name) == f32) {
                const value = &@field(out, name);
                value.* = if (std.math.isFinite(value.*)) std.math.clamp(value.*, lowest, highest) else @field(defaults, name);
            } else {
                for (&@field(out, name), @field(defaults, name)) |*lane, default| {
                    lane.* = if (std.math.isFinite(lane.*)) std.math.clamp(lane.*, 0, highest) else default;
                }
            }
        }
        return out;
    }

    /// What a glTF material's extensions ask for; `object` is its JSON.
    pub fn read(object: std.json.ObjectMap) Layers {
        var out = Layers{};
        if (gltf.extensionOf(object, "KHR_materials_ior")) |extension| {
            out.ior = number(extension, "ior", 1.5);
            if (out.ior == 0) out.ior = most_ior;
        }
        if (gltf.extensionOf(object, "KHR_materials_specular")) |extension| {
            out.specular = number(extension, "specularFactor", 1);
            out.specular_color = color(extension, "specularColorFactor", out.specular_color);
        }
        if (gltf.extensionOf(object, "KHR_materials_clearcoat")) |extension| {
            out.clearcoat = number(extension, "clearcoatFactor", 0);
            out.clearcoat_roughness = number(extension, "clearcoatRoughnessFactor", 0);
            if (gltf.getObject(extension.get("clearcoatNormalTexture"))) |info| out.clearcoat_normal_scale = number(info, "scale", 1);
        }
        if (gltf.extensionOf(object, "KHR_materials_sheen")) |extension| {
            out.sheen_color = color(extension, "sheenColorFactor", out.sheen_color);
            out.sheen_roughness = number(extension, "sheenRoughnessFactor", 0);
        }
        if (gltf.extensionOf(object, "KHR_materials_anisotropy")) |extension| {
            out.anisotropy = number(extension, "anisotropyStrength", 0);
            out.anisotropy_rotation = std.math.radiansToDegrees(number(extension, "anisotropyRotation", 0));
        }
        if (gltf.extensionOf(object, "KHR_materials_iridescence")) |extension| {
            out.iridescence = number(extension, "iridescenceFactor", 0);
            out.iridescence_ior = number(extension, "iridescenceIor", 1.3);
            out.iridescence_thickness_min = number(extension, "iridescenceThicknessMinimum", 100);
            out.iridescence_thickness = number(extension, "iridescenceThicknessMaximum", 400);
        }
        if (gltf.extensionOf(object, "KHR_materials_transmission")) |extension| {
            out.transmission = number(extension, "transmissionFactor", 0);
        }
        if (gltf.extensionOf(object, "KHR_materials_volume")) |extension| {
            out.thickness = number(extension, "thicknessFactor", 0);
            out.attenuation_distance = number(extension, "attenuationDistance", 0);
            out.attenuation_color = color(extension, "attenuationColor", out.attenuation_color);
        }
        if (gltf.extensionOf(object, "KHR_materials_diffuse_transmission")) |extension| {
            out.diffuse_transmission = number(extension, "diffuseTransmissionFactor", 0);
            out.diffuse_transmission_color = color(extension, "diffuseTransmissionColorFactor", out.diffuse_transmission_color);
        }
        return out.sane();
    }

    fn number(object: std.json.ObjectMap, key: []const u8, default: f32) f32 {
        return gltf.numberOf(object, key, default, -1e6, 1e6);
    }

    fn color(object: std.json.ObjectMap, key: []const u8, default: [3]f32) [3]f32 {
        var out = default;
        const list = gltf.getArray(object.get(key)) orelse return out;
        for (&out, 0..) |*lane, index| {
            if (index < list.len) lane.* = @floatCast(std.math.clamp(gltf.getNumber(list[index]) orelse lane.*, -1e6, 1e6));
        }
        return out;
    }

    /// Which layers these numbers draw; none is the plain surface.
    pub fn worn(self: *const Layers) LayerSet {
        const white = [3]f32{ 1, 1, 1 };
        var set = LayerSet.empty;
        if (self.ior != 1.5 or self.specular != 1 or !std.meta.eql(self.specular_color, white)) set.insert(.specular);
        if (self.clearcoat > 0) set.insert(.coat);
        if (!std.meta.eql(self.sheen_color, .{ 0, 0, 0 })) set.insert(.sheen);
        if (self.anisotropy > 0) set.insert(.anisotropy);
        if (self.iridescence > 0) set.insert(.iridescence);
        if (self.transmission > 0) set.insert(.transmission);
        if (self.diffuse_transmission > 0) set.insert(.diffuse_transmission);
        return set;
    }

    /// The numbers that belong to `layer`.
    fn fieldsOf(comptime layer: Layer) []const []const u8 {
        return switch (layer) {
            .specular => &.{ "ior", "specular", "specular_color" },
            .coat => &.{ "clearcoat", "clearcoat_roughness", "clearcoat_normal_scale" },
            .sheen => &.{ "sheen_color", "sheen_roughness" },
            .anisotropy => &.{ "anisotropy", "anisotropy_rotation" },
            .iridescence => &.{ "iridescence", "iridescence_ior", "iridescence_thickness_min", "iridescence_thickness" },
            .transmission => &.{ "transmission", "thickness", "attenuation_distance", "attenuation_color" },
            .diffuse_transmission => &.{ "diffuse_transmission", "diffuse_transmission_color" },
        };
    }

    /// These, with each layer of `set` as `other` has it.
    pub fn replacing(self: Layers, set: LayerSet, other: *const Layers) Layers {
        var out = self;
        inline for (comptime std.enums.values(Layer)) |layer| {
            if (set.contains(layer)) {
                inline for (comptime fieldsOf(layer)) |name| @field(out, name) = @field(other, name);
            }
        }
        return out;
    }

    /// The layers a `Material` component spells out (any struct with fields
    /// of these names; a colour may have a fourth lane).
    pub fn from(source: anytype) Layers {
        var out = Layers{};
        inline for (comptime std.meta.fieldNames(Layers)) |name| {
            if (@hasField(@TypeOf(source.*), name)) {
                const value = @field(source, name);
                if (@FieldType(Layers, name) == f32) {
                    @field(out, name) = value;
                } else {
                    inline for (0..3) |index| @field(out, name)[index] = value[index];
                }
            }
        }
        return out.sane();
    }
};

test "gltf_material: a surface wears the layers its numbers ask for, and no others" {
    const expect = std.testing.expect;
    try expect((Layers{}).worn().eql(.empty));
    // A coat's roughness is nothing without a coat.
    try expect((Layers{ .clearcoat_roughness = 0.5, .thickness = 2, .iridescence_ior = 2 }).worn().eql(.empty));
    const varnished = Layers{ .ior = 1.2, .clearcoat = 1, .clearcoat_roughness = 0.1 };
    try expect(varnished.worn().eql(.initMany(&.{ .specular, .coat })));
    // A file's numbers are a stranger's.
    const wild = (Layers{ .ior = std.math.nan(f32), .clearcoat = 7, .sheen_color = .{ -1, std.math.inf(f32), 2 }, .thickness = -3, .anisotropy_rotation = std.math.inf(f32) }).sane();
    try expect(wild.ior == 1.5 and wild.clearcoat == 1 and wild.thickness == 0 and wild.anisotropy_rotation == 0);
    try expect(std.meta.eql(wild.sheen_color, .{ 0, 0, 1 }));
    // One layer taken from another surface, the rest kept.
    const both = varnished.replacing(.initOne(.coat), &.{ .clearcoat = 0.5 });
    try expect(both.ior == 1.2 and both.clearcoat == 0.5 and both.clearcoat_roughness == 0);
    // Every number belongs to exactly one layer.
    comptime var total: usize = 0;
    inline for (comptime std.enums.values(Layer)) |layer| total += comptime Layers.fieldsOf(layer).len;
    try expect(total == std.meta.fieldNames(Layers).len);
}
