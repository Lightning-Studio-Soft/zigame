//! What a glTF material names besides its numbers: its maps, and how each is
//! laid out over the mesh (docs/ASSETS.md → "glTF materials"). A map has a UV
//! set of its own (`texCoord`) and may move it (`KHR_texture_transform`); a
//! mesh carries two such layouts, so `Plan` picks the two its materials use.
//!
//! Core layer: no GPU, no C.
const std = @import("std");
const gltf = @import("gltf.zig");

const ObjectMap = std.json.ObjectMap;

/// Every map a material may name.
pub const Map = enum {
    base_color,
    /// Green is the roughness, blue the metal; linear.
    metallic_roughness,
    /// Tangent-space normals; linear.
    normal,
    emissive,
    /// Red is how much light from around reaches the surface; linear.
    occlusion,
    // The maps of the layers over them (`surface_layers.zig`), read from the
    // channel each comment names.
    /// Red.
    clearcoat,
    /// Green.
    clearcoat_roughness,
    clearcoat_normal,
    sheen_color,
    /// Alpha.
    sheen_roughness,
    /// Alpha.
    specular,
    specular_color,
    /// Red.
    transmission,
    /// Green.
    thickness,
    /// Red and green the direction, blue the strength.
    anisotropy,
    /// Red.
    iridescence,
    /// Green.
    iridescence_thickness,
    /// Alpha.
    diffuse_transmission,
    diffuse_transmission_color,

    /// Whether its pixels are sRGB colours rather than numbers.
    pub fn isColor(self: Map) bool {
        return switch (self) {
            .base_color, .emissive, .sheen_color, .specular_color, .diffuse_transmission_color => true,
            else => false,
        };
    }

    /// What a sentence calls it.
    pub fn label(self: Map) []const u8 {
        return switch (self) {
            .base_color => "base-colour",
            .metallic_roughness => "metallic-roughness",
            .normal => "normal",
            .emissive => "emissive",
            .occlusion => "occlusion",
            .clearcoat => "clear-coat",
            .clearcoat_roughness => "clear-coat roughness",
            .clearcoat_normal => "clear-coat normal",
            .sheen_color => "sheen-colour",
            .sheen_roughness => "sheen-roughness",
            .specular => "specular",
            .specular_color => "specular-colour",
            .transmission => "transmission",
            .thickness => "thickness",
            .anisotropy => "anisotropy",
            .iridescence => "iridescence",
            .iridescence_thickness => "iridescence-thickness",
            .diffuse_transmission => "diffuse-transmission",
            .diffuse_transmission_color => "diffuse-transmission colour",
        };
    }
};

/// A set of maps, as the bits a shader tests.
pub const MapSet = std.EnumSet(Map);

/// `KHR_texture_transform`: scale, then rotate, then move the UVs (the matrix
/// `T * R * S` of the extension's text, with its counter-clockwise turn).
pub const UvTransform = struct {
    /// `u = x[0]*u + x[1]*v + x[2]`, and `v` the same with `y`.
    x: [3]f32 = .{ 1, 0, 0 },
    y: [3]f32 = .{ 0, 1, 0 },

    fn of(extension: ObjectMap) UvTransform {
        const offset = pair(extension.get("offset"), 0);
        const scale = pair(extension.get("scale"), 1);
        const turn = number(extension.get("rotation"), 0);
        const c = @cos(turn);
        const s = @sin(turn);
        return .{
            .x = .{ @floatCast(c * scale[0]), @floatCast(s * scale[1]), @floatCast(offset[0]) },
            .y = .{ @floatCast(-s * scale[0]), @floatCast(c * scale[1]), @floatCast(offset[1]) },
        };
    }

    fn pair(value: ?std.json.Value, default: f64) [2]f64 {
        const list = gltf.getArray(value) orelse return .{ default, default };
        return .{ if (list.len > 0) number(list[0], default) else default, if (list.len > 1) number(list[1], default) else default };
    }

    /// A file's number, or `default` when it is not one a texture could mean.
    fn number(value: ?std.json.Value, default: f64) f64 {
        const given = gltf.getNumber(value) orelse return default;
        return if (@abs(given) <= 1e6) given else default;
    }

    pub fn apply(self: *const UvTransform, uv: [2]f32) [2]f32 {
        // Untouched, so a UV no file moves is the file's to the bit.
        if (std.meta.eql(self.*, UvTransform{})) return uv;
        return .{ self.x[0] * uv[0] + self.x[1] * uv[1] + self.x[2], self.y[0] * uv[0] + self.y[1] * uv[1] + self.y[2] };
    }
};

/// The highest `TEXCOORD_n` a map may name; a higher one reads as the first.
pub const max_uv_sets = 8;

/// How one map lies over a mesh: which `TEXCOORD_n`, moved how.
pub const Layout = struct {
    set: u8 = 0,
    transform: UvTransform = .{},

    /// The layout a `textureInfo` object asks for.
    pub fn of(texture_info: ObjectMap) Layout {
        var out = Layout{};
        var set = gltf.getInt(texture_info.get("texCoord")) orelse 0;
        if (gltf.extensionOf(texture_info, "KHR_texture_transform")) |extension| {
            out.transform = UvTransform.of(extension);
            set = gltf.getInt(extension.get("texCoord")) orelse set;
        }
        if (set > 0 and set < max_uv_sets) out.set = @intCast(set);
        return out;
    }
};

/// Each map's layout, null for one the material does not name.
pub const Layouts = std.EnumArray(Map, ?Layout);

/// The layouts a mesh is built with: its base colour's (else its first map's)
/// and the first other one among its maps.
pub const Plan = struct {
    first: Layout = .{},
    second: ?Layout = null,

    /// The plan for a primitive that may wear any of `worn`, its own material
    /// first (`KHR_materials_variants` gives it more).
    pub fn of(worn: []const Layouts) Plan {
        var plan = Plan{};
        var chosen = false;
        for (worn) |layouts| {
            for (std.enums.values(Map)) |map| {
                const layout = layouts.get(map) orelse continue;
                if (!chosen) {
                    plan.first = layout;
                    chosen = true;
                } else if (plan.second == null and !std.meta.eql(layout, plan.first)) {
                    plan.second = layout;
                }
            }
        }
        return plan;
    }

    pub const Fit = struct {
        /// The maps that read the second layout.
        second: MapSet = .empty,
        /// The maps whose own layout is neither: they read the first.
        misplaced: MapSet = .empty,
    };

    /// Which of the two each of `layouts`' maps reads.
    pub fn fit(self: *const Plan, layouts: *const Layouts) Fit {
        var out = Fit{};
        for (std.enums.values(Map)) |map| {
            const layout = layouts.get(map) orelse continue;
            if (std.meta.eql(layout, self.first)) continue;
            // The base colour is read by the first layout alone: the alpha
            // test of a shadow and every other reader of a mesh's UVs use it.
            if (map != .base_color) {
                if (self.second) |second| if (std.meta.eql(layout, second)) {
                    out.second.insert(map);
                    continue;
                };
            }
            out.misplaced.insert(map);
        }
        return out;
    }
};

/// What a primitive is made of: the file's own choice, or one of its
/// `KHR_materials_variants`.
pub const Wear = struct {
    material: ?u32 = null,
    /// The maps of `material` that read the mesh's second UVs.
    second_uv: MapSet = .empty,
};

/// Looks a file may offer (docs/ASSETS.md → "Variants"). A file with more
/// keeps the first ones.
pub const max_variants = 64;

test "gltf_material: a mesh keeps its base colour's layout and the first other one" {
    const expect = std.testing.expect;
    var layouts = Layouts.initFill(null);
    layouts.set(.base_color, .{});
    layouts.set(.normal, .{});
    layouts.set(.occlusion, .{ .set = 1 });
    layouts.set(.emissive, .{ .transform = .{ .x = .{ 2, 0, 0 } } });
    const plan = Plan.of(&.{layouts});
    try expect(plan.first.set == 0);
    // In the order of `Map`: the emissive map's.
    try expect(plan.second.?.transform.x[0] == 2);
    const fit = plan.fit(&layouts);
    try expect(fit.second.eql(.initOne(.emissive)));
    try expect(fit.misplaced.eql(.initOne(.occlusion)));
    // One layout for all of them is no second one.
    try expect(Plan.of(&.{Layouts.initFill(.{ .set = 1 })}).second == null);
    try expect(Plan.of(&.{Layouts.initFill(.{ .set = 1 })}).first.set == 1);
    try expect(Plan.of(&.{}).first.set == 0);
}
