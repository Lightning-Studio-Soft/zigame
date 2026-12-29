//! A mesh's material, resolved: the named presets and `#rrggbb` (`materialFor`),
//! glTF factors, material files and PNG textures (`resolveMaterial`); and Phase
//! 22's per-draw styles — toon and face shading in the style buffer, the hit
//! flash, custom WGSL materials, `.cube` LUTs and inverted-hull outlines
//! (docs/RENDERING.md -> "Toon shading" ... "Custom materials"). Methods of
//! `WorldRenderer` are re-declared there.

const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const material_file = @import("../assets/material_file.zig");
const texture_mod = @import("../assets/texture.zig");
const gltf = @import("../assets/gltf.zig");
const post_pipeline_mod = @import("post_pipeline.zig");
const reflection_probes = @import("reflection_probes.zig");
const surface_layers = @import("../assets/surface_layers.zig");
const gltf_material = @import("../assets/gltf_material.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const world_surface = @import("world_surface.zig");
const height_ground = @import("height_ground.zig");
const LayerTextures = layered_pipeline.LayerTextures;
const LayerParams = layered_pipeline.LayerParams;
const velocity_pass_mod = @import("velocity_pass.zig");
const occluder_fade = @import("occluder_fade.zig");
const cube_lut = @import("../assets/cube_lut.zig");
const wet_ground = @import("../environment/wet_ground.zig");
const shader_check = @import("../project/shader_check.zig");
const custom_module = @import("custom_module.zig");
const Vec = math.Vec;
const Mat = math.Mat;
const InstanceData = gpu_types.InstanceData;
const Texture = asset_cache.Texture;
const log = @import("../util/log.zig").scoped(.render);

const world_renderer = @import("world_renderer.zig");
const world_camera = @import("world_camera.zig");
const WorldRenderer = world_renderer.WorldRenderer;
const deinit = WorldRenderer.deinit;
const finite = world_camera.finite;

/// PBR material for a `MeshRenderer.material` name: a named preset, `#rrggbb`,
/// or the default grey (also for an empty name and for a texture path, whose
/// albedo is the texture).
pub fn materialFor(name: []const u8) InstanceData.Material {
    if (name.len == 7 and name[0] == '#') {
        if (parseHexColor(name[1..])) |albedo| return .{ .albedo = albedo, .roughness = default_roughness };
    }
    for (material_presets) |preset| {
        if (std.mem.eql(u8, preset.name, name)) return preset.material;
    }
    return default_material;
}

/// The one roughness the engine's defaults agree on. `Material{}`'s own
/// default is this number, which is what makes **adding a bare `Material`
/// component a no-op**: the base it starts from is whatever named the surface,
/// and every field it carries is already what that base had
/// (docs/RENDERING.md → "Materials").
pub const default_roughness: f32 = 0.5;

/// What an untextured mesh with no material name gets.
pub const default_material = InstanceData.Material{ .albedo = math.vec4(0.8, 0.8, 0.8, 1), .roughness = default_roughness };

/// `Material.base_color`'s own default. A component still carrying it has not
/// named a colour, so the base keeps whatever it already had.
pub const white_base_color = math.vec4(1, 1, 1, 1);

/// The material under a base-colour texture: white albedo (the texture is the colour).
pub const textured_material = InstanceData.Material{ .albedo = math.vec4(1, 1, 1, 1), .roughness = default_roughness };

/// What a model still loading in the background is drawn in: a flat, matte,
/// mid grey that reads as "something goes here" beside any real surface
/// (docs/ASSETS.md → "Loading in the background").
pub const placeholder_material = InstanceData.Material{ .albedo = math.vec4(0.5, 0.5, 0.5, 1), .roughness = 0.9 };

/// The placeholder's box when nothing has measured the model yet: 1 m, on the
/// entity's origin (the size of the `cube` primitive).
pub const unit_box = gltf.Bounds{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };

/// A flat model (a quad, a decal) still gets a placeholder you can see.
pub const min_placeholder_extent: f32 = 0.01;

/// The PBR material a glTF material describes: its factors and its glow
/// (`emissiveFactor` × `KHR_materials_emissive_strength`, docs/ASSETS.md).
pub fn materialFromGltf(source: *const gltf.Material) InstanceData.Material {
    return .{
        .albedo = math.vec4(source.base_color[0], source.base_color[1], source.base_color[2], source.base_color[3]),
        .metallic = std.math.clamp(source.metallic, 0.0, 1.0),
        .roughness = std.math.clamp(source.roughness, 0.0, 1.0),
        .emissive = math.vec4(source.emissive[0], source.emissive[1], source.emissive[2], 0),
        .alpha_cutoff = std.math.clamp(source.alpha_cutoff, 0.0, 1.0),
        .unlit = source.unlit,
        .normal_scale = source.normal_scale,
        .occlusion = std.math.clamp(source.occlusion_strength, 0.0, 1.0),
    };
}

/// What a material the scene names (`MeshRenderer.material`) takes from the
/// file whose mesh wears it: the relief and the shading baked into that mesh,
/// which are about its shape and not about what it is made of.
pub fn bakedInto(named: InstanceData.Material, source: ?*const gltf.Material) InstanceData.Material {
    var material = named;
    if (source) |file| {
        material.normal_scale = file.normal_scale;
        material.occlusion = std.math.clamp(file.occlusion_strength, 0.0, 1.0);
    }
    return material;
}

const MaterialPreset = struct { name: []const u8, material: InstanceData.Material };

/// Named materials a scene can ask for by `MeshRenderer.material`.
pub const material_presets = [_]MaterialPreset{
    .{ .name = "ground", .material = .{ .albedo = math.vec4(0.42, 0.44, 0.48, 1), .roughness = 0.9 } },
    .{ .name = "blue", .material = .{ .albedo = math.vec4(0.12, 0.45, 1.0, 1), .roughness = 0.35, .metallic = 0.1 } },
    .{ .name = "orange", .material = .{ .albedo = math.vec4(1.0, 0.55, 0.2, 1), .roughness = 0.25, .metallic = 0.6 } },
    .{ .name = "red", .material = .{ .albedo = math.vec4(0.9, 0.15, 0.12, 1), .roughness = 0.4 } },
    .{ .name = "green", .material = .{ .albedo = math.vec4(0.2, 0.8, 0.3, 1), .roughness = 0.5 } },
    .{ .name = "yellow", .material = .{ .albedo = math.vec4(1.0, 0.85, 0.2, 1), .roughness = 0.4 } },
    .{ .name = "white", .material = .{ .albedo = math.vec4(0.95, 0.95, 0.95, 1), .roughness = 0.6 } },
    .{ .name = "black", .material = .{ .albedo = math.vec4(0.05, 0.05, 0.06, 1), .roughness = 0.5 } },
    .{ .name = "metal", .material = .{ .albedo = math.vec4(0.7, 0.7, 0.75, 1), .roughness = 0.3, .metallic = 1.0 } },
    .{ .name = "gold", .material = .{ .albedo = math.vec4(1.0, 0.78, 0.35, 1), .roughness = 0.3, .metallic = 1.0 } },
};

fn parseHexColor(hex: []const u8) ?Vec {
    if (hex.len != 6) return null;
    const red = std.fmt.parseInt(u8, hex[0..2], 16) catch return null;
    const green = std.fmt.parseInt(u8, hex[2..4], 16) catch return null;
    const blue = std.fmt.parseInt(u8, hex[4..6], 16) catch return null;
    return math.vec4(
        @as(f32, @floatFromInt(red)) / 255.0,
        @as(f32, @floatFromInt(green)) / 255.0,
        @as(f32, @floatFromInt(blue)) / 255.0,
        1,
    );
}

/// What `MeshRenderer.material` resolved to: an override for every drawn
/// primitive, or nothing (`material` empty: glTF primitives keep their own).
pub const MaterialChoice = struct {
    material: ?InstanceData.Material = null,
    texture: ?*const Texture = null,
    /// The sampler `texture`'s import sidecar asked for.
    filter: texture_mod.Filter = .linear,
};

/// One primitive's material, ready to draw: the per-instance parameters, the
/// maps of its bind group, and the switches that pick the pipeline.
/// The layers of one surface and where their maps come from.
pub const SurfaceLayers = struct {
    numbers: surface_layers.Layers = .{},
    /// The maps of the file's material, for the layers that are still its own.
    textures: ?*LayerTextures = null,
    /// The layers the scene named: their numbers are its, with no map.
    renamed: surface_layers.LayerSet = .empty,

    /// These with the layers of a `Material` component over them: in place of
    /// all of them, or of the ones it names when it keeps the base.
    fn under(self: SurfaceLayers, material: *const components.MaterialComponent) SurfaceLayers {
        const named = surface_layers.Layers.from(material);
        if (!material.keep_base) return .{ .numbers = named };
        const worn = named.worn();
        return .{ .numbers = self.numbers.replacing(worn, &named), .textures = self.textures, .renamed = worn };
    }

    /// Whether any map of theirs lies over the mesh by its second UV layout.
    pub fn readsSecondUv(self: *const SurfaceLayers, worn: surface_layers.LayerSet, second: gltf_material.MapSet) bool {
        const textures = self.textures orelse return false;
        var kept = worn.differenceWith(self.renamed).iterator();
        while (kept.next()) |layer| {
            for (layer.maps()) |map| if (second.contains(map) and textures.layer.get(map) != null) return true;
        }
        return false;
    }
};

pub const ResolvedMaterial = struct {
    params: InstanceData.Material = .{},
    maps: texture_mod.MaterialMaps = .{},
    double_sided: bool = false,
    /// The occlusion is a texture of its own (`LitVariant.occlusion_map`).
    occlusion_map: bool = false,
    /// The sampler the base-colour map asked for through its import sidecar
    /// (docs/ASSETS.md -> "Import settings"); `linear` for everything else.
    filter: texture_mod.Filter = .linear,
    /// A custom material's pipelines (docs/RENDERING.md → "Custom
    /// materials"), or null for the built-in models.
    custom: ?*forward.CustomPipelines = null,
    /// What it wears over metal and roughness (docs/RENDERING.md → "Surface
    /// layers"). Nothing for a toon, unlit or custom material, whose shading
    /// is not metal and roughness.
    layers: SurfaceLayers = .{},
    /// What it is beyond its maps (docs/RENDERING.md → "Depth in a surface"):
    /// nothing for a surface that is drawn by another shader.
    surface: world_surface.Look = .{},
    /// A height-mapped terrain's materials (`gpu/height_ground.zig`), set by
    /// the terrain's own collector alone.
    ground: ?*const height_ground.Ground = null,

    /// Alpha below 1 and no alpha test — the draw belongs in the sorted
    /// translucent pass. A cutout is binary and stays with the opaque draws,
    /// which is what keeps its shadow.
    pub fn isTranslucent(self: *const ResolvedMaterial) bool {
        return self.params.isTranslucent();
    }

    /// Whether light goes by as though it were not there: what is blended, and
    /// clear glass, which shows more of what is behind it than of itself. Glass
    /// that glows is there for its light, and one that a map says is glass in
    /// places may be the wall around the window too, or the car's body.
    pub fn letsLightBy(self: *const ResolvedMaterial) bool {
        if (self.isTranslucent()) return true;
        if (self.layers.numbers.transmission <= 0.5) return false;
        if (self.layers.textures) |maps| if (!self.layers.renamed.contains(.transmission) and maps.layer.get(.transmission) != null) return false;
        const glow = self.params.emissive;
        return glow[0] + glow[1] + glow[2] <= 0;
    }

    /// Whether it throws no shadow for that: not in a project where
    /// `glass_casts`, as it did in 1.0.
    pub fn letsLight(self: *const ResolvedMaterial, glass_casts: bool) bool {
        return !glass_casts and self.letsLightBy();
    }

    /// Whether any of its maps, or its layers', lies by the mesh's second UV
    /// layout.
    pub fn readsSecondUv(self: *const ResolvedMaterial) bool {
        const worn = self.layers.numbers.worn();
        return self.params.second_uv != 0 or (!worn.eql(.empty) and self.layers.readsSecondUv(worn, self.maps.second_uv));
    }

    /// Settle what the shader is told about the maps from the maps there are:
    /// a scale or a strength of 0 is its word for "none".
    fn settleMaps(self: *ResolvedMaterial) void {
        if (self.maps.normal == null) self.params.normal_scale = 0;
        if (self.maps.occlusion == null or self.params.occlusion <= 0) {
            self.params.occlusion = 0;
            self.maps.occlusion = null;
        }
        self.occlusion_map = self.maps.separateOcclusion();
        self.params.second_uv = self.maps.secondUvBits();
    }

    /// The same for a custom material, whose pipelines have no variants: it
    /// reads every map by the first UV layout, and an occlusion only from the
    /// red of the metallic-roughness map.
    fn settleCustom(self: *ResolvedMaterial) void {
        self.flatten();
        if (self.occlusion_map) self.params.occlusion = 0;
        self.occlusion_map = false;
        self.params.second_uv = 0;
    }

    /// Without its depth, for a shader that has none.
    fn flatten(self: *ResolvedMaterial) void {
        if (self.surface.parts().eql(.empty)) return;
        self.surface = .{};
        self.maps.ramp = null;
        self.maps.face_shadow = null;
    }
};

/// A morphed primitive's own vertex buffer, and the `MeshBuffer` view a draw
/// takes (its indices and skin influences are the shared buffer's).
/// A custom material's compiled pipelines, by shader path (docs/RENDERING.md →
/// "Custom materials"): each variant built the first frame a draw asks for
/// it, a failure remembered (one log line) until the file changes.
pub const CustomEntry = struct {
    path: []u8,
    unskinned: ?Variant = null,
    skinned: ?Variant = null,
    two_sided: [2]?Variant = @splat(null),
    /// The file could not be read, broke the contract or did not compile:
    /// every draw naming it is magenta until `invalidateAsset` names it.
    failed: bool = false,

    pub const Variant = struct {
        pipelines: forward.CustomPipelines,
        /// Until the compiler has said that it takes the shader: nothing is
        /// drawn with the pipelines before.
        asked: ?Asked,

        fn deinit(self: *Variant, allocator: std.mem.Allocator) void {
            self.pipelines.deinit();
            if (self.asked) |asked| asked.deinit(allocator);
        }
    };

    /// What the compiler was given, and where it answers.
    const Asked = struct {
        source: []u8,
        answer: *forward.ShaderAnswer,

        fn deinit(self: Asked, allocator: std.mem.Allocator) void {
            allocator.free(self.source);
            self.answer.release();
        }
    };

    pub fn variant(self: *CustomEntry, skinned: bool, double_sided: bool) *?Variant {
        if (double_sided) return &self.two_sided[@intFromBool(skinned)];
        return if (skinned) &self.skinned else &self.unskinned;
    }

    /// Its file changed.
    pub fn forget(self: *const CustomEntry) void {
        for ([_]?Variant{ self.unskinned, self.skinned } ++ self.two_sided) |made| if (made) |one| one.pipelines.forget();
    }

    pub fn deinit(self: *CustomEntry, allocator: std.mem.Allocator) void {
        for (&self.two_sided) |*slot| if (slot.*) |*made| made.deinit(allocator);
        if (self.unskinned) |*made| made.deinit(allocator);
        if (self.skinned) |*made| made.deinit(allocator);
        allocator.free(self.path);
    }
};

/// What a draw that names a custom shader is drawn with.
pub const CustomLook = union(enum) {
    ready: *forward.CustomPipelines,
    /// The browser has not said yet whether it compiles.
    waiting,
    failed,
};

/// The active camera's colour grading LUT on the GPU, by path
/// (docs/RENDERING.md → "Stylized post"); `texture` null when the file could
/// not be read or parsed (logged once).
pub const LutEntry = struct {
    path: []u8,
    texture: ?post_pipeline_mod.LutTexture,

    pub fn deinit(self: *LutEntry, allocator: std.mem.Allocator) void {
        if (self.texture) |*texture| texture.deinit();
        allocator.free(self.path);
    }
};

/// A custom material that failed draws in this: unlit magenta, the colour no
/// scene means (docs/RENDERING.md → "Custom materials").
pub const failed_shader_material = InstanceData.Material{ .albedo = math.vec4(1, 0, 1, 1), .unlit = true, .roughness = default_roughness };

/// The alpha test a resolved material keeps: the component's, unless the
/// component asks for none and keeps the base (`keep_base`, what an art style
/// adds) — then the glTF's own cut-out stays. Without this, dressing a model in
/// a style dropped its decals' cut-out and they drew as opaque rectangles.
pub fn keptCutoff(base: ?InstanceData.Material, material: *const components.MaterialComponent) f32 {
    const own = std.math.clamp(material.effectiveCutoff(), 0.0, 1.0);
    if (own > 0 or !material.keep_base) return own;
    const source = base orelse return own;
    return std.math.clamp(source.alpha_cutoff, 0.0, 1.0);
}

/// Fold the optional `Material` component over the colour `MeshRenderer.material`
/// (or the glTF file) resolved to.
///
/// Precedence, per field: the component wins on every scalar it names, and
/// `base_color` **multiplies** the base rather than replacing it, so
/// `material: "gold"` plus `base_color: [1, 0.5, 0.5, 1]` is a redder gold.
/// With no `MeshRenderer.material` and no glTF factor the base is
/// `default_material` — the same grey the mesh would have drawn without the
/// component — so a bare `Material{}` **keeps the mesh's colour** instead of
/// bleaching it white. That was the v1 wart; it is gone.
/// `base_filter` is the sampler the base texture's own sidecar asked for
/// (`.linear` when there is no base texture); the component's own
/// base-colour map, when it has one, overrides it with its own.
pub fn resolveMaterial(
    self: *WorldRenderer,
    base: ?InstanceData.Material,
    base_texture: ?*const Texture,
    overrides: ?*const components.MaterialComponent,
    base_filter: texture_mod.Filter,
) ResolvedMaterial {
    return self.resolveMaterialMaps(base, .{ .base_color = base_texture }, overrides, base_filter, .{});
}

/// `resolveMaterial` over a surface that brings every map of its own (a
/// glTF's). Whatever names the metal, the roughness and the glow drops the
/// maps of them the base brings, unless it keeps the base (`keep_base`): a
/// component's 0.2 is 0.2, not 0.2 of a picture. The base colour, the relief
/// and the baked shading stay under it, and it scales them.
pub fn resolveMaterialMaps(
    self: *WorldRenderer,
    base: ?InstanceData.Material,
    base_maps: texture_mod.MaterialMaps,
    overrides: ?*const components.MaterialComponent,
    base_filter: texture_mod.Filter,
    base_layers: SurfaceLayers,
) ResolvedMaterial {
    const material = overrides orelse {
        var plain = ResolvedMaterial{ .params = base orelse default_material, .maps = base_maps, .filter = base_filter, .layers = base_layers };
        plain.settleMaps();
        return plain;
    };

    var params = base orelse default_material;
    // With nothing else naming a colour, an **authored** base colour IS the
    // colour: it multiplies white so `[1, 0, 0, 1]` is #ff0000 rather than a
    // dimmed version of the default grey. A base colour left at its default
    // (white) multiplies that grey and changes nothing — which is what makes
    // a bare `Material{}` a no-op (docs/RENDERING.md -> "Materials").
    if (base == null and !std.meta.eql(material.base_color, white_base_color)) {
        params.albedo = white_base_color;
    }
    params.albedo = params.albedo * material.base_color;
    // `keep_base` (what an art style adds, docs/RENDERING.md -> "Art
    // styles"): the base's own metal, roughness and glow stay — a glTF
    // primitive keeps the emission it was exported with.
    if (!material.keep_base) {
        params.metallic = std.math.clamp(material.metallic, 0.0, 1.0);
        params.roughness = std.math.clamp(material.roughness, 0.0, 1.0);
        params.emissive = material.emissiveRadiance();
    }
    params.alpha = std.math.clamp(material.effectiveAlpha(), 0.0, 1.0);
    params.alpha_cutoff = keptCutoff(base, material);
    params.uv_scale = .{ finite(material.uv_scale[0], 1), finite(material.uv_scale[1], 1) };
    params.uv_offset = .{ finite(material.uv_offset[0], 0), finite(material.uv_offset[1], 0) };
    // An art style (`keep_base`) keeps a file's flat colour flat.
    params.unlit = material.unlit or (material.keep_base and params.unlit);

    var maps = base_maps;
    if (!material.keep_base) {
        maps.metallic_roughness = null;
        maps.emissive = null;
    }
    var filter = base_filter;
    if (material.getBaseColorTexture().len > 0) {
        if (self.assets.materialTexture(material.getBaseColorTexture(), .color)) |loaded| {
            maps.base_color = loaded;
            filter = self.assets.filterFor(material.getBaseColorTexture());
        }
    }
    if (material.getMetallicRoughnessTexture().len > 0) {
        maps.metallic_roughness = self.assets.materialTexture(material.getMetallicRoughnessTexture(), .numbers);
        maps.second_uv.remove(.metallic_roughness);
    }
    if (material.getEmissiveTexture().len > 0) {
        maps.emissive = self.assets.materialTexture(material.getEmissiveTexture(), .color);
        maps.second_uv.remove(.emissive);
    }
    var file_normal_scale = params.normal_scale;
    var file_occlusion = params.occlusion;
    if (material.getNormalTexture().len > 0) {
        maps.normal = self.assets.materialTexture(material.getNormalTexture(), .normal);
        maps.second_uv.remove(.normal);
        file_normal_scale = 1;
    }
    if (material.getOcclusionTexture().len > 0) {
        // The red of the roughness's own picture, or a picture of one number.
        const packed_in = std.mem.eql(u8, material.getOcclusionTexture(), material.getMetallicRoughnessTexture());
        maps.occlusion = self.assets.materialTexture(material.getOcclusionTexture(), if (packed_in) .numbers else .single);
        maps.second_uv.remove(.occlusion);
        file_occlusion = 1;
    }
    params.normal_scale = file_normal_scale * std.math.clamp(material.normal_scale, 0.0, 2.0);
    params.occlusion = file_occlusion * std.math.clamp(material.occlusion_strength, 0.0, 1.0);
    params.turned_away = wet_ground.turnedAway(material.weather);

    var resolved = ResolvedMaterial{ .params = params, .maps = maps, .double_sided = material.double_sided, .filter = filter };
    if (!params.unlit) resolved.layers = base_layers.under(material);
    resolved.settleMaps();
    world_surface.resolve(self, material, &resolved);
    return resolved;
}

/// What a primitive of a model is drawn in: what its file says it wears
/// (`gltf.Primitive.wear`), under what the scene names.
pub fn modelMaterial(
    self: *WorldRenderer,
    asset: *const asset_cache.MeshAsset,
    wear: gltf.Wear,
    choice: MaterialChoice,
    overrides: ?*const components.MaterialComponent,
) ResolvedMaterial {
    const source = asset.materialOf(wear);
    var maps = asset.mapsOf(wear);
    if (choice.texture) |texture| maps.base_color = texture;
    // A material the scene names is what the mesh is made of now.
    if (choice.material != null) {
        maps.metallic_roughness = null;
        maps.emissive = null;
    }
    const base = if (choice.material) |named| bakedInto(named, source) else if (source) |file| materialFromGltf(file) else null;
    const file_layers: SurfaceLayers = if (source != null and choice.material == null) .{ .numbers = source.?.layers, .textures = asset.layerTexturesOf(wear) } else .{};
    var material = self.resolveMaterialMaps(base, maps, overrides, .linear, file_layers);
    // The file's own two-sided sheets stay two-sided (a collar's inside).
    if (choice.material == null) {
        if (source) |file| material.double_sided = material.double_sided or file.double_sided;
    }
    return material;
}

// ─── Phase 22: toon, face shading, hit flash, custom materials, outlines ───

/// The style, flash and custom shader of one draw (docs/RENDERING.md →
/// "Toon shading", "Anime face shading", "Presentation", "Custom
/// materials"), folded into the resolved material. A material naming a
/// shader is custom before it is anything else; a toon material or a face
/// gets a style entry; a hit flash adds to the emission; nothing here
/// touches a plain PBR surface.
pub fn stylizeMaterial(
    self: *WorldRenderer,
    material: *ResolvedMaterial,
    overrides: ?*const components.MaterialComponent,
    face: ?*const components.FaceShading,
    head_model: Mat,
    flash: ?*const components.HitFlash,
    skinned: bool,
) void {
    if (flash) |hit| {
        material.params.emissive = material.params.emissive + hit.radiance() * math.splat(self.viewer.flash);
    }
    if (overrides) |authored| {
        if (authored.getShader().len > 0) {
            switch (self.customFor(authored.getShader(), skinned, material.double_sided and self.shades_all)) {
                .ready => |pipelines| {
                    material.layers = .{};
                    material.custom = pipelines;
                    material.settleCustom();
                },
                // A moment without its shader, not a flash of magenta over
                // every good one at the start of a game. Nor with a depth it
                // never has again: that is a pipeline of its own.
                .waiting => material.flatten(),
                .failed => {
                    material.layers = .{};
                    material.flatten();
                    // The failure: unlit magenta, the colour no scene means.
                    material.params = failed_shader_material;
                    material.maps = .{};
                    material.occlusion_map = false;
                },
            }
            return;
        }
    }
    if (!isStyled(overrides, face)) return world_surface.putWear(self, overrides, material);
    const toon = if (overrides) |authored| authored.isToon() else false;
    const face_active = if (face) |shading| shading.active() else false;
    material.layers = .{};
    material.flatten();
    var style = gpu_types.StyleParams.none;
    const defaults = components.MaterialComponent{};
    const source: *const components.MaterialComponent = overrides orelse &defaults;
    style.kind[0] = @floatFromInt(source.bandCount());
    style.kind[1] = 1;
    const thresholds: [4]f32 = source.toon_thresholds;
    const softness: [4]f32 = source.toon_softness;
    const shadow_tint: [4]f32 = source.shadow_tint;
    const rim_color: [4]f32 = source.rim_color;
    for (0..4) |lane| {
        style.thresholds[lane] = std.math.clamp(finite(thresholds[lane], 0.5), 0.0, 1.0);
        style.softness[lane] = std.math.clamp(finite(softness[lane], 0.04), 0.0, 0.5);
    }
    for (0..3) |channel| {
        style.shadow_tint[channel] = @max(finite(shadow_tint[channel], 0.5), 0.0);
        style.rim[channel] = @max(finite(rim_color[channel], 1.0), 0.0);
    }
    style.shadow_tint[3] = std.math.clamp(finite(source.rim_width, 0.0), 0.0, 1.0);
    style.rim[3] = std.math.clamp(finite(source.specular_size, 0.0), 0.0, 1.0);
    style.specular[0] = std.math.clamp(finite(source.specular_sharpness, 0.8), 0.0, 1.0);
    if (toon and source.getRampTexture().len > 0) {
        if (self.assets.texture(source.getRampTexture())) |ramp| {
            material.maps.ramp = ramp;
            style.kind[3] = 1;
        }
    }
    if (face_active) {
        const shading = face.?;
        if (self.assets.linearTexture(shading.getTexture())) |map| {
            material.maps.face_shadow = map;
            style.kind[2] = 1;
            style.specular[1] = std.math.clamp(finite(shading.softness, 0.02), 0.0, 0.5);
            // The head's axes: +Z the way a glTF model faces, +X its side
            // (row vectors: the world matrix's rows ARE the axes).
            const forward_axis = math.normalize3(math.vec3(head_model[2][0], head_model[2][1], head_model[2][2]));
            const side_axis = math.normalize3(math.vec3(head_model[0][0], head_model[0][1], head_model[0][2]));
            style.face_forward = .{ forward_axis[0], forward_axis[1], forward_axis[2], 0 };
            style.face_side = .{ side_axis[0], side_axis[1], side_axis[2], 0 };
        }
    }
    material.params.style = self.internStyle(style);
}

/// Whether what wears these is drawn with toon or face shading, and so through
/// the lit pipelines that hold it.
pub fn isStyled(overrides: ?*const components.MaterialComponent, face: ?*const components.FaceShading) bool {
    if (overrides) |authored| if (authored.isToon()) return true;
    return if (face) |shading| shading.active() else false;
}

/// The index of `style` in this frame's buffer, adding it once; 0 (PBR)
/// when the buffer's reserved room is used up (logged once).
pub fn internStyle(self: *WorldRenderer, style: gpu_types.StyleParams) u32 {
    // A kept draw holds its own entry: any number but the plain surface's does.
    if (self.kept.recorder) |into| {
        into.style = style;
        return 1;
    }
    const digest = std.hash.Wyhash.hash(0x5713e, std.mem.asBytes(&style));
    if (self.style_lookup.get(digest)) |index| {
        if (std.mem.eql(u8, std.mem.asBytes(&self.styles.items[index]), std.mem.asBytes(&style))) return index;
    }
    if (self.styles.items.len >= self.pipeline.style_capacity) {
        if (!self.warned_style_overflow) {
            log.warn("more styled surfaces than the style buffer was reserved for ({d}); the rest draw PBR this frame", .{self.pipeline.style_capacity});
            self.warned_style_overflow = true;
        }
        return 0;
    }
    const index: u32 = @intCast(self.styles.items.len);
    self.styles.append(self.allocator, style) catch return 0;
    self.style_lookup.put(self.allocator, digest, index) catch {};
    return index;
}

/// The same for the numbers of a surface's layers (`LayeredPipelines`), whose
/// buffer grows with them; 0, the plain surface, with no memory for one more.
pub fn internLayers(self: *WorldRenderer, params: LayerParams) u32 {
    const digest = std.hash.Wyhash.hash(0x1a7e5, std.mem.asBytes(&params));
    if (self.layer_lookup.get(digest)) |index| {
        if (std.mem.eql(u8, std.mem.asBytes(&self.layer_params.items[index]), std.mem.asBytes(&params))) return index;
    }
    if (self.layer_params.items.len == 0) self.layer_params.append(self.allocator, std.mem.zeroes(LayerParams)) catch return 0;
    const index: u32 = @intCast(self.layer_params.items.len);
    self.layer_params.append(self.allocator, params) catch return 0;
    self.layer_lookup.put(self.allocator, digest, index) catch {};
    return index;
}

/// The world matrix whose axes are the face's: the `head` entity's when
/// it names a live one, else the face mesh's own.
pub fn headMatrix(self: *WorldRenderer, world: *const World, shading: *const components.FaceShading, entity: Entity, own: Mat) Mat {
    _ = entity;
    if (shading.head != @import("../ecs/sparse_set.zig").null_entity and world.isAlive(shading.head)) {
        return self.world_matrices.worldOf(shading.head);
    }
    return own;
}

/// The pipelines of the custom material at `path` for `skinned` draws,
/// built on first use (docs/RENDERING.md → "Custom materials"); `.failed` when
/// the file cannot be read, breaks the contract or does not compile — one
/// log line naming the file (and the line), and magenta until it changes.
pub fn customFor(self: *WorldRenderer, path: []const u8, skinned: bool, double_sided: bool) CustomLook {
    const entry = entryFor(self, path) orelse return .failed;
    if (entry.failed) return .failed;
    const variant = entry.variant(skinned, double_sided);
    // Bounced light went on or off since.
    if (variant.*) |*made| if (made.pipelines.shape.probes != self.pipeline.probes) {
        made.deinit(self.allocator);
        variant.* = null;
    };
    if (variant.* == null) {
        if (!buildCustom(self, entry, skinned, double_sided)) {
            entry.failed = true;
            self.custom_failures += 1;
            return .failed;
        }
        // wgpu-native has answered by now, a browser never has.
        if (!takeAnswer(self, entry, skinned, double_sided)) self.shaders_waiting = true;
        if (entry.failed) return .failed;
    }
    const made = &variant.*.?;
    if (made.pipelines.soft) |*soft| if (!soft.said and (soft.refused[0] or soft.refused[1])) {
        soft.said = true;
        log.warn("{s}: the graphics driver refuses it with a soft sun's shadows; its shadows keep a hard edge", .{entry.path});
    };
    return if (made.asked == null) .{ .ready = &made.pipelines } else .waiting;
}

/// What is known of the shader at `path`; null when that names no file of the
/// project, or there is no memory for it.
pub fn entryFor(self: *WorldRenderer, path: []const u8) ?*CustomEntry {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const key = asset_path.normalize(&buffer, path) orelse return null;
    const slot = self.custom_pipelines.getOrPut(self.allocator, key) catch return null;
    if (!slot.found_existing) {
        const owned_key = self.allocator.dupe(u8, key) catch {
            _ = self.custom_pipelines.remove(key);
            return null;
        };
        const entry = self.allocator.create(CustomEntry) catch {
            self.allocator.free(owned_key);
            _ = self.custom_pipelines.remove(key);
            return null;
        };
        entry.* = .{ .path = owned_key };
        slot.key_ptr.* = owned_key;
        slot.value_ptr.* = entry;
    }
    return slot.value_ptr.*;
}

/// Give one variant of `entry` to the compiler. False, and one log line, when
/// it does not come to that.
fn buildCustom(self: *WorldRenderer, entry: *CustomEntry, skinned: bool, double_sided: bool) bool {
    const source = self.assets.readText(self.allocator, entry.path, shader_check.max_bytes) orelse {
        log.err("{s}: custom material shader could not be read; drawing magenta", .{entry.path});
        return false;
    };
    if (shader_check.check(source)) |finding| {
        defer self.allocator.free(source);
        log.err("{s}:{d}: {f}; drawing magenta", .{ entry.path, finding.line, finding });
        return false;
    }
    const build = self.pipeline.buildCustomPipelines(self.allocator, source, skinned, double_sided, self.instance) catch {
        self.allocator.free(source);
        log.err("{s}: out of memory building the custom material; drawing magenta", .{entry.path});
        return false;
    };
    entry.variant(skinned, double_sided).* = .{ .pipelines = build.pipelines, .asked = .{ .source = source, .answer = build.answer } };
    return true;
}

/// Hear what the compiler says of one variant of `entry`; false while it has
/// said nothing. What it refuses is dropped, and told once a file.
fn takeAnswer(self: *WorldRenderer, entry: *CustomEntry, skinned: bool, double_sided: bool) bool {
    const variant = entry.variant(skinned, double_sided);
    const made = if (variant.*) |*made| made else return true;
    const asked = made.asked orelse return true;
    if (self.shaders_unheard or !asked.answer.isIn()) return false;
    const message = asked.answer.problem() orelse {
        asked.deinit(self.allocator);
        made.asked = null;
        return true;
    };
    if (!entry.failed) {
        entry.failed = true;
        self.custom_failures += 1;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const told = custom_module.tell(arena_state.allocator(), asked.source, skinned, message) catch custom_module.Told{ .line = null, .words = "it does not compile" };
        if (told.line) |line| {
            log.err("{s}:{d}: {s}; drawing magenta", .{ entry.path, line, told.words });
        } else {
            log.err("{s}: {s}; drawing magenta", .{ entry.path, told.words });
        }
    }
    made.deinit(self.allocator);
    variant.* = null;
    return true;
}

/// **Hear what a browser has said since the last frame** of the shaders it was
/// given: what waited is drawn with its shader from this frame on, or magenta.
pub fn takeShaderAnswers(self: *WorldRenderer) void {
    if (!self.shaders_waiting) return;
    self.shaders_waiting = false;
    var is_heard = false;
    var entries = self.custom_pipelines.valueIterator();
    while (entries.next()) |entry| {
        for ([_]bool{ false, true }) |skinned| for ([_]bool{ false, true }) |double_sided| {
            const made = if (entry.*.variant(skinned, double_sided).*) |*made| made else continue;
            if (made.asked == null) continue;
            if (takeAnswer(self, entry.*, skinned, double_sided)) is_heard = true else self.shaders_waiting = true;
        };
    }
    // Kept draws and the probes' pictures have it the way it was until now.
    if (is_heard) {
        self.forgetKept();
        self.probes_owed = true;
    }
    // A probe's picture is six of the scene, and a browser may answer for one shader a
    // frame: the probes wait for the last answer and take one for all of them.
    if (self.shaders_waiting or !self.probes_owed) return;
    self.probes_owed = false;
    for ([_]*reflection_probes.Captures{ &self.probes, &self.still_probes }) |captures| {
        var probes = captures.valueIterator();
        while (probes.next()) |capture| capture.captured_key = null;
    }
}

/// The outline hull of one drawn mesh (docs/RENDERING.md → "Outlines"):
/// one more instance carrying the line's colour and width, one draw for
/// the outline pass. Nothing when the width is 0.
pub fn pushOutline(
    self: *WorldRenderer,
    mesh: *const forward.MeshBuffer,
    model: Mat,
    previous_model: Mat,
    outline: *const components.Outline,
    skin_vertex_buffer: ?wgpu.WGPUBuffer,
    joint_offset: u32,
    /// Its mesh's occluder fade: the hull drops the same pixels.
    fade: f32,
) !void {
    const width = outline.effectiveWidth();
    if (width <= 0) return;
    // No hull normals (a mesh no `MeshRenderer` names, or the upload's
    // scratch failed): no hull.
    const hull_normals = mesh.outline_normal_buffer orelse return;
    var instance = InstanceData.fromMatrix(model, .{});
    instance.material = .{ @max(finite(outline.color[0], 0), 0), @max(finite(outline.color[1], 0), 0), @max(finite(outline.color[2], 0), 0), 1 };
    instance.flags = .{ width, if (mesh.color_buffer != null) 1 else 0, if (outline.vertex_alpha_width) 1 else 0, occluder_fade.quantized(fade) };
    const index: u32 = @intCast(self.instances.items.len);
    try self.instances.append(self.allocator, instance);
    // In step with the instances, for the velocity pass's bookkeeping.
    if (self.velocity_frame) try self.instance_previous.append(self.allocator, velocity_pass_mod.PreviousModel.of(previous_model));
    try self.outline_draws.append(self.allocator, .{
        .vertex_buffer = mesh.vertex_buffer,
        .vertex_count = mesh.vertex_count,
        .index_buffer = mesh.index_buffer,
        .index_count = mesh.index_count,
        .instance_buffer = self.instance_buffer,
        .instance_offset = index,
        .instance_count = 1,
        .skin_vertex_buffer = skin_vertex_buffer,
        .joint_offset = joint_offset,
        .previous_vertex_buffer = mesh.previous_vertex_buffer,
        .previous_joint_offset = if (skin_vertex_buffer != null) self.motion.pose_before else null,
        .color_buffer = mesh.color_buffer,
        .outline_normal_buffer = hull_normals,
    });
}

/// The LUT at `path` on the GPU (docs/RENDERING.md → "Stylized post"),
/// read and built the first frame a camera names it, kept until the file
/// changes or another is named; null when it cannot be read or parsed
/// (one log line with the reason and its line).
pub fn lutFor(self: *WorldRenderer, path: []const u8) ?*const post_pipeline_mod.LutTexture {
    if (path.len == 0) return null;
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const key = asset_path.normalize(&buffer, path) orelse return null;
    if (self.lut) |*entry| {
        if (std.mem.eql(u8, entry.path, key)) return if (entry.texture) |*texture| texture else null;
        self.dropLut();
    }
    const owned = self.allocator.dupe(u8, key) catch return null;
    self.lut = .{ .path = owned, .texture = null };
    const text = self.assets.readText(self.allocator, key, cube_lut.max_bytes) orelse {
        log.err("{s}: the LUT could not be read; grading without one", .{key});
        return null;
    };
    defer self.allocator.free(text);
    var diag = cube_lut.Diag{};
    var parsed = cube_lut.parse(self.allocator, text, &diag) catch {
        log.err("{s}:{d}: not a .cube LUT this engine reads: {s}; grading without one", .{ key, diag.line, diag.message() });
        return null;
    };
    defer parsed.deinit();
    const rgba = parsed.toRgba8(self.allocator) catch return null;
    defer self.allocator.free(rgba);
    self.lut.?.texture = post_pipeline_mod.LutTexture.create(self.device, self.queue, parsed.size, rgba);
    return &self.lut.?.texture.?;
}

/// The `Material` a `MeshRenderer.material` naming a `.json` resolves to,
/// or null when it names anything else (a preset, `#rrggbb`, a PNG).
pub fn materialFileFor(self: *WorldRenderer, name: []const u8) ?*const components.MaterialComponent {
    if (!material_file.isMaterialFile(name)) return null;
    return self.assets.materialFile(name);
}

pub fn materialChoice(self: *WorldRenderer, name: []const u8) MaterialChoice {
    if (name.len == 0) return .{};
    // A material file names no colour of its own here: it arrives as the
    // `overrides` and behaves exactly like an inline `Material` component.
    if (material_file.isMaterialFile(name)) return .{};
    if (asset_path.isAssetRef(name)) {
        const texture = self.assets.materialTexture(name, .color);
        return .{
            .material = if (texture != null) textured_material else default_material,
            .texture = texture,
            .filter = if (texture != null) self.assets.filterFor(name) else .linear,
        };
    }
    return .{ .material = materialFor(name) };
}
