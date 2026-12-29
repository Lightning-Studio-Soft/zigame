//! Material — the PBR surface parameters of an entity, sitting next to its
//! `MeshRenderer`.
//!
//! `MeshRenderer.material` names *what* a mesh is made of in one word (a preset,
//! `#rrggbb`, a PNG). `Material` is the dial box on top of it: the same
//! metallic/roughness model the shader already runs, spelled out per entity, plus
//! emission, opacity and the three extra texture maps. It is **optional** — a
//! scene without it renders exactly as before — and where both exist the
//! component wins, except `base_color`, which **multiplies** whatever
//! `MeshRenderer.material` resolved to (a preset, a hex colour, the base-colour
//! texture, or the glTF file's own factor). See `docs/RENDERING.md` → "Materials".
//!
//! Colours are **linear** RGB in 0..1, like the renderer's presets: `base_color`
//! `[1, 0, 0, 1]` is the same red as `#ff0000`, not an sRGB byte triple.
//!
//! The component is data only. `gpu/world_renderer.zig` folds it into the
//! per-instance `InstanceData` and picks the texture bind group; nothing here
//! knows about the GPU, so a `Material` round-trips through scene JSON, the
//! inspector, the JSON Schema and `self:set("Material", {roughness = 0.2})` like
//! any other component.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Buffer size of every texture-path field; the longest storable path is one
/// byte less (the NUL is kept), matching `MeshRenderer.mesh`.
pub const texture_path_capacity: usize = 128;

/// Longest texture path a slot can hold, in bytes.
pub const max_texture_path_len: usize = texture_path_capacity - 1;

/// The smallest cutoff a `cutout` material can ask for. Exactly 0 is the
/// shader's "no alpha test at all" signal, so a material that says `cutout`
/// always gets *some* test rather than silently becoming opaque.
pub const min_alpha_cutoff: f32 = 1.0 / 255.0;

/// Which lighting model the surface is shaded with (docs/RENDERING.md →
/// "Toon shading"). `pbr` is the metallic/roughness model every scene has
/// always had; `toon` quantises the light into bands.
pub const Model = enum(u8) {
    /// Cook-Torrance GGX + Lambert: the default, byte for byte the old picture.
    pbr = 0,
    /// Stepped diffuse (bands or a ramp texture), a tinted shadow side, a rim
    /// light and a stylized specular dot — the sun, the point and spot lights
    /// and their shadows all feed the bands.
    toon = 1,
};

/// How many light bands a toon material may step into (`toon_bands`).
pub const max_toon_bands: u8 = 4;

/// How a surface's opacity is resolved (docs/RENDERING.md → "Materials").
pub const AlphaMode = enum(u8) {
    /// `alpha` below 1 moves the draw into the sorted translucent pass, where
    /// it blends and casts no shadow. The default, and what every scene
    /// written before alpha modes existed means.
    blend = 0,
    /// Alpha test: a pixel whose final alpha (this component's `alpha` times
    /// the base-colour map's) is below `alpha_cutoff` is **discarded**, and the
    /// draw stays in the opaque pass and casts a real, cut-out shadow. The
    /// answer for leaves, fences, grass cards and hair.
    cutout = 1,
    /// Ignore `alpha` entirely: always opaque.
    @"opaque" = 2,
};

/// How the maps cover a surface (docs/RENDERING.md → "Close and far").
pub const Tiling = enum(u8) {
    /// Side by side, as a tile is.
    repeat = 0,
    /// In patches, each shifted its own way: no tile shows. For stone, soil and
    /// grass; bricks and planks do not meet across two patches.
    scattered = 1,
};

/// What the maps are laid out on (docs/RENDERING.md → "Close and far").
pub const Mapping = enum(u8) {
    /// The mesh's own texture layout.
    mesh = 0,
    /// The world, in metres from three sides, so a mesh needs no layout and
    /// neighbours match whatever they are scaled to.
    world = 1,
    /// The same, on the thing itself: it goes where the thing goes.
    object = 2,
};

pub const Material = struct {
    /// Multiplies the colour `MeshRenderer.material` resolved to (preset, hex,
    /// texture or the glTF factor). Linear RGB; the alpha lane is ignored —
    /// opacity is the `alpha` field.
    base_color: math.Vec = .{ 1, 1, 1, 1 },
    /// 0 = dielectric (plastic, stone), 1 = metal. Metals have no diffuse term
    /// and tint their reflection with the base colour.
    metallic: f32 = 0.0,
    /// 0 = mirror, 1 = fully rough. The shader clamps to 0.04 to stay out of the
    /// GGX singularity.
    roughness: f32 = 0.5,
    /// Light the surface emits on its own, linear RGB, scaled by
    /// `emissive_strength`. Black (the default) emits nothing.
    emissive: math.Vec = .{ 0, 0, 0, 1 },
    /// Multiplier on `emissive`. Above 1 the emission survives the tone mapper
    /// and reads as a glow.
    emissive_strength: f32 = 1.0,
    /// How hard `normal_texture` bends the shading normal. Ignored when no
    /// normal map is bound.
    normal_scale: f32 = 1.0,
    /// How much of the occlusion map shows, 0 to 1: `occlusion_texture`, or
    /// the model's own.
    occlusion_strength: f32 = 1.0,
    /// Opacity. Below 1, and with `alpha_mode = blend`, the mesh is drawn in
    /// the sorted translucent pass after everything opaque and stops casting
    /// shadows.
    alpha: f32 = 1.0,
    /// How `alpha` is used: blended (the default), alpha-tested, or ignored.
    alpha_mode: AlphaMode = .blend,
    /// The alpha test's threshold, used only by `alpha_mode = cutout`.
    alpha_cutoff: f32 = 0.5,
    /// Multiplies `TEXCOORD_0` before every map of this material is sampled:
    /// `[4, 4]` repeats a tile four times across the same geometry. The
    /// sampler already repeats, so nothing else has to change.
    uv_scale: math.Vec = .{ 1, 1, 0, 0 },
    /// Added after `uv_scale` — slides the texture across the surface.
    uv_offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Draw back faces too (a leaf card, a single-sided wall seen from behind).
    double_sided: bool = false,
    /// Skip lighting entirely: the pixel is the base colour plus emission, with
    /// no shadows cast or received. For UI-ish props and flat-colour blockouts.
    unlit: bool = false,
    /// How much of the scene's `Weather` this takes: rain wets it, snow lies on
    /// it. 1 all of it, 0 none, as of what stands under glass. The weather
    /// changes no unlit and no blended surface.
    weather: f32 = 1.0,
    /// PNG under `assets/` multiplied into the base colour (sRGB). Empty = none.
    base_color_texture: [texture_path_capacity]u8 = @splat(0),
    base_color_texture_len: u8 = 0,
    /// PNG under `assets/` read linearly, glTF-style: green = roughness,
    /// blue = metallic, both multiplied into the fields above. Empty = none.
    metallic_roughness_texture: [texture_path_capacity]u8 = @splat(0),
    metallic_roughness_texture_len: u8 = 0,
    /// Tangent-space normal map (PNG under `assets/`, read linearly). Empty = none.
    normal_texture: [texture_path_capacity]u8 = @splat(0),
    normal_texture_len: u8 = 0,
    /// PNG or JPEG path under `assets/` whose red channel says how much of the
    /// light from around reaches each spot (baked shading: creases, the inside
    /// of a pocket). Linear. The file of `metallic_roughness_texture` may be
    /// named here too (an ORM picture), and then costs nothing more.
    occlusion_texture: [texture_path_capacity]u8 = @splat(0),
    occlusion_texture_len: u8 = 0,
    /// PNG under `assets/` multiplied into `emissive` (sRGB). Empty = none.
    emissive_texture: [texture_path_capacity]u8 = @splat(0),
    emissive_texture_len: u8 = 0,
    /// The lighting model: `pbr` (the default) or `toon` (docs/RENDERING.md →
    /// "Toon shading"). Every `toon_*`/`rim_*`/`specular_*`/`shadow_tint`
    /// field below is read only by the toon model.
    model: Model = .pbr,
    /// How many lit bands the light steps into, 1–4: one band is the classic
    /// two-tone (shadow / lit); each further band adds a step toward full
    /// light. Ignored when a `ramp_texture` is set.
    toon_bands: u8 = 1,
    /// Where each band begins, on the half-Lambert scale (0 = facing away, 0.5
    /// = the terminator, 1 = facing the light), lane `i` for band `i + 1`.
    toon_thresholds: math.Vec = .{ 0.5, 0.72, 0.88, 0.96 },
    /// How soft each band's edge is (half the width of its transition on the
    /// same scale); 0 is a hard step, lane `i` for band `i + 1`.
    toon_softness: math.Vec = .{ 0.04, 0.04, 0.04, 0.04 },
    /// The colour multiplied into the base colour on the shadow side (linear
    /// RGB); white is a plain darkening, a cool tint the anime look.
    shadow_tint: math.Vec = .{ 0.55, 0.5, 0.7, 1 },
    /// Width of the rim light along the silhouette, 0 (off) to 1 (half the
    /// surface): a bright edge where the surface turns away from the camera.
    rim_width: f32 = 0.0,
    /// The rim light's colour (linear RGB), added where the rim is.
    rim_color: math.Vec = .{ 1, 1, 1, 1 },
    /// Size of the stylized specular dot, 0 (off) to 1 (a broad patch): the
    /// share of the highlight lobe that is painted full white.
    specular_size: f32 = 0.0,
    /// How sharp the dot's edge is, 0 (soft) to 1 (a hard disc).
    specular_sharpness: f32 = 0.8,
    /// PNG under `assets/`, read as sRGB, sampled across `u` by the half-Lambert
    /// light value: its colour replaces the band function and the shadow tint
    /// (a hand-painted gradient). Empty = the bands.
    ramp_texture: [texture_path_capacity]u8 = @splat(0),
    ramp_texture_len: u8 = 0,
    /// A WGSL file under `assets/shaders/` whose `surface` function shades this
    /// material instead of either built-in model (docs/RENDERING.md → "Custom
    /// materials"). Empty = the `model` above.
    shader: [texture_path_capacity]u8 = @splat(0),
    shader_len: u8 = 0,
    /// **Keep the mesh's own surface** (docs/RENDERING.md -> "Materials"): the
    /// metallic, roughness and emission of what `MeshRenderer.material`
    /// resolved to (a preset, a hex colour, each glTF primitive's own
    /// material) win over this component's, so only the lighting model and
    /// its toon dials, the maps and `base_color`'s multiply apply. What an art
    /// style adds to a mesh that had no `Material` ("Art styles"): a toon look
    /// on a kit's models that keeps every glow they were made with. Draw-only.
    keep_base: bool = false,

    // ─── Surface layers (docs/RENDERING.md → "Surface layers") ──────────────
    // Each is drawn only on a material that asks for it, and only by `pbr`.
    // The names are `assets/surface_layers.zig`'s, whose ranges hold them.

    /// The index of refraction: how strongly what is not metal mirrors, and
    /// how far glass bends. 1.5 is glass, 1.33 water, 2.4 diamond.
    ior: f32 = 1.5,
    /// The strength and the tint of the highlight of what is not metal.
    specular: f32 = 1.0,
    specular_color: math.Vec = .{ 1, 1, 1, 1 },
    /// A clear varnish over everything: car paint, lacquered wood.
    clearcoat: f32 = 0.0,
    clearcoat_roughness: f32 = 0.0,
    /// Fibres that catch the light at the edge: velvet, satin. Black is none.
    sheen_color: math.Vec = .{ 0, 0, 0, 1 },
    sheen_roughness: f32 = 0.3,
    /// Stretches the highlight along the grain (brushed metal, hair), which
    /// runs along the mesh's u, turned by so many degrees.
    anisotropy: f32 = 0.0,
    anisotropy_rotation: f32 = 0.0,
    /// A thin film whose colour turns with the view: soap, oil, a beetle. Its
    /// thickness, in nanometres, sets the colours.
    iridescence: f32 = 0.0,
    iridescence_ior: f32 = 1.3,
    iridescence_thickness: f32 = 400.0,
    /// Glass: the share of the light that goes through it instead of
    /// scattering, showing what is behind, blurred by `roughness`.
    transmission: f32 = 0.0,
    /// How much of it the light crosses, in the mesh's own size; 0 is a thin
    /// pane, which bends and tints nothing.
    thickness: f32 = 0.0,
    /// After how many metres inside, white light is `attenuation_color`; 0
    /// takes nothing away.
    attenuation_distance: f32 = 0.0,
    attenuation_color: math.Vec = .{ 1, 1, 1, 1 },
    /// Light that goes through and scatters: leaves, paper, a lampshade.
    diffuse_transmission: f32 = 0.0,
    diffuse_transmission_color: math.Vec = .{ 1, 1, 1, 1 },

    // ── Depth (docs/RENDERING.md → "Depth in a surface") ──
    // Drawn by `pbr`, on a surface with none of the layers above.

    /// How many metres under the mesh the lowest points of the surface lie:
    /// stones stand up and joints sink. 0 is flat.
    depth: f32 = 0.0,
    /// PNG or JPEG under `assets/`, read linearly: its red is how high each
    /// point lies, white at the mesh. Empty: made from `normal_texture`.
    height_texture: [texture_path_capacity]u8 = @splat(0),
    height_texture_len: u8 = 0,
    /// How dark the shadows are its heights throw on each other, 0 to 1.
    depth_shadow: f32 = 1.0,
    /// Draw nothing past the mesh's own texture layout, so the edge of a wall
    /// is its stones' outline.
    depth_cut: bool = false,

    // ── Close and far (docs/RENDERING.md → "Close and far") ──
    // Drawn by `pbr`, on a surface with none of the layers above.

    /// PNG or JPEG under `assets/`, read linearly: a second normal map for the
    /// grain a camera sees up close, `detail_scale` times in one repeat of the
    /// others. Where it is too small to see it dulls the highlight instead.
    detail_normal_texture: [texture_path_capacity]u8 = @splat(0),
    detail_normal_texture_len: u8 = 0,
    detail_scale: f32 = 8.0,
    /// How hard the detail bends the light, 0 to 4.
    detail_strength: f32 = 1.0,
    /// The maps are laid this many times larger each time a repeat gets that
    /// many times smaller in the picture, so no tile shows from afar. 0 never.
    far_scale: f32 = 0.0,
    tiling: Tiling = .repeat,
    /// With `world` and `object`, `uv_scale` is how many repeats a metre holds.
    mapping: Mapping = .mesh,

    pub fn setDetailNormalTexture(self: *Material, path: []const u8) void {
        setPath(&self.detail_normal_texture, &self.detail_normal_texture_len, path);
    }

    pub fn getDetailNormalTexture(self: *const Material) []const u8 {
        return self.detail_normal_texture[0..self.detail_normal_texture_len];
    }

    pub fn setHeightTexture(self: *Material, path: []const u8) void {
        setPath(&self.height_texture, &self.height_texture_len, path);
    }

    pub fn getHeightTexture(self: *const Material) []const u8 {
        return self.height_texture[0..self.height_texture_len];
    }

    /// Whether the toon model shades this surface (and no custom shader does).
    pub fn isToon(self: *const Material) bool {
        return self.model == .toon and self.shader_len == 0;
    }

    /// `toon_bands` clamped to 1..`max_toon_bands`.
    pub fn bandCount(self: *const Material) u8 {
        return std.math.clamp(self.toon_bands, 1, max_toon_bands);
    }

    pub fn setRampTexture(self: *Material, path: []const u8) void {
        setPath(&self.ramp_texture, &self.ramp_texture_len, path);
    }

    pub fn getRampTexture(self: *const Material) []const u8 {
        return self.ramp_texture[0..self.ramp_texture_len];
    }

    pub fn setShader(self: *Material, path: []const u8) void {
        setPath(&self.shader, &self.shader_len, path);
    }

    pub fn getShader(self: *const Material) []const u8 {
        return self.shader[0..self.shader_len];
    }

    /// The emission actually added to the pixel: colour × strength (linear RGB).
    pub fn emissiveRadiance(self: *const Material) math.Vec {
        const strength = @max(self.emissive_strength, 0.0);
        return math.vec3(
            self.emissive[0] * strength,
            self.emissive[1] * strength,
            self.emissive[2] * strength,
        );
    }

    /// Whether this material draws in the sorted translucent pass: blended and
    /// not fully opaque. A `cutout` is binary, so it stays in the opaque pass
    /// (and keeps its shadow) however low its `alpha` is; an `opaque` one
    /// ignores `alpha` altogether.
    pub fn isTranslucent(self: *const Material) bool {
        return self.alpha_mode == .blend and self.alpha < 1.0;
    }

    /// The cutoff the renderer uploads: the authored threshold in `cutout`
    /// mode, **0 everywhere else** — 0 is the shader's "no alpha test" signal,
    /// the same trick `normal_scale` uses for "no normal map".
    pub fn effectiveCutoff(self: *const Material) f32 {
        if (self.alpha_mode != .cutout) return 0;
        return @max(self.alpha_cutoff, min_alpha_cutoff);
    }

    /// The opacity the renderer uploads: 1 in `opaque` mode, the authored
    /// value otherwise.
    pub fn effectiveAlpha(self: *const Material) f32 {
        return if (self.alpha_mode == .@"opaque") 1.0 else self.alpha;
    }

    pub fn setBaseColorTexture(self: *Material, path: []const u8) void {
        setPath(&self.base_color_texture, &self.base_color_texture_len, path);
    }

    pub fn getBaseColorTexture(self: *const Material) []const u8 {
        return self.base_color_texture[0..self.base_color_texture_len];
    }

    pub fn setMetallicRoughnessTexture(self: *Material, path: []const u8) void {
        setPath(&self.metallic_roughness_texture, &self.metallic_roughness_texture_len, path);
    }

    pub fn getMetallicRoughnessTexture(self: *const Material) []const u8 {
        return self.metallic_roughness_texture[0..self.metallic_roughness_texture_len];
    }

    pub fn setNormalTexture(self: *Material, path: []const u8) void {
        setPath(&self.normal_texture, &self.normal_texture_len, path);
    }

    pub fn getNormalTexture(self: *const Material) []const u8 {
        return self.normal_texture[0..self.normal_texture_len];
    }

    /// Set the occlusion map path.
    pub fn setOcclusionTexture(self: *Material, path: []const u8) void {
        setPath(&self.occlusion_texture, &self.occlusion_texture_len, path);
    }

    pub fn getOcclusionTexture(self: *const Material) []const u8 {
        return self.occlusion_texture[0..self.occlusion_texture_len];
    }

    pub fn setEmissiveTexture(self: *Material, path: []const u8) void {
        setPath(&self.emissive_texture, &self.emissive_texture_len, path);
    }

    pub fn getEmissiveTexture(self: *const Material) []const u8 {
        return self.emissive_texture[0..self.emissive_texture_len];
    }
};

/// Copy `path` into a fixed slot, truncated to `buffer.len - 1` and NUL-terminated.
fn setPath(buffer: *[texture_path_capacity]u8, length: *u8, path: []const u8) void {
    const copy_len = @min(path.len, max_texture_path_len);
    @memcpy(buffer[0..copy_len], path[0..copy_len]);
    buffer[copy_len] = 0;
    length.* = @intCast(copy_len);
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "base_color", .display_name = "Base Color", .field_type = .color, .tooltip = "Linear RGB tint multiplied into whatever MeshRenderer.material resolved to (preset, #rrggbb, texture or the glTF factor). White changes nothing." },
    .{ .name = "metallic", .display_name = "Metallic", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "0 = dielectric, 1 = metal. Metals lose their diffuse term and tint reflections with the base colour." },
    .{ .name = "roughness", .display_name = "Roughness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "0 = mirror-sharp highlight, 1 = fully diffuse. The shader clamps to 0.04." },
    .{ .name = "emissive", .display_name = "Emissive", .field_type = .color, .tooltip = "Light the surface emits on its own (linear RGB), scaled by Emissive Strength. Black emits nothing." },
    .{ .name = "emissive_strength", .display_name = "Emissive Strength", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .tooltip = "Multiplier on Emissive. Above 1 the emission survives tone mapping and reads as a glow. A glow smaller than about a computer screen, as of a strip or a bulb, lights nothing around it: put a Light beside it." },
    .{ .name = "normal_scale", .display_name = "Normal Scale", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .tooltip = "How hard the normal map bends the shading normal: this Normal Texture, or the model's own. Ignored without one." },
    .{ .name = "occlusion_strength", .display_name = "Occlusion Strength", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .tooltip = "How much of the baked shading shows: this Occlusion Texture, or the model's own. Ignored without one." },
    .{ .name = "alpha", .display_name = "Alpha", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Opacity. Below 1 the mesh draws in the sorted translucent pass after all opaque geometry and stops casting shadows." },
    .{ .name = "alpha_mode", .display_name = "Alpha Mode", .field_type = .enum_field, .tooltip = "blend (alpha below 1 blends and casts no shadow), cutout (alpha test: below the cutoff is discarded, the draw stays opaque and casts a cut-out shadow), opaque (alpha ignored)." },
    .{ .name = "alpha_cutoff", .display_name = "Alpha Cutoff", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The alpha test's threshold; only Alpha Mode cutout uses it." },
    .{ .name = "uv_scale", .display_name = "UV Scale", .field_type = .vec2, .min = -1000.0, .max = 1000.0, .speed = 0.05, .tooltip = "Multiplies the mesh's UVs before every map is sampled: [4, 4] repeats a tile four times. A model's maps on its second UV layout stay put." },
    .{ .name = "uv_offset", .display_name = "UV Offset", .field_type = .vec2, .min = -1000.0, .max = 1000.0, .speed = 0.01, .tooltip = "Added after UV Scale — slides the texture across the surface." },
    .{ .name = "double_sided", .display_name = "Double Sided", .field_type = .bool, .tooltip = "Draw back faces too (leaf cards, single-sided walls seen from behind)." },
    .{ .name = "unlit", .display_name = "Unlit", .field_type = .bool, .tooltip = "Skip lighting: the pixel is base colour + emission, no shadows cast or received." },
    .{ .name = "weather", .display_name = "Weather", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .since = "1.1.0", .presentation = true, .omit_default = true, .tooltip = "How much of the scene's Weather this takes: 1 rain wets it and snow lies on it, 0 it stays dry and bare. Changes nothing without a Weather." },
    .{ .name = "base_color_texture", .display_name = "Base Color Texture", .field_type = .string, .len_field = "base_color_texture_len", .tooltip = "PNG or JPEG under assets/ multiplied into the base colour (sRGB). Empty = none." },
    .{ .name = "metallic_roughness_texture", .display_name = "Metallic Roughness Texture", .field_type = .string, .len_field = "metallic_roughness_texture_len", .tooltip = "PNG or JPEG under assets/, read linearly: green = roughness, blue = metallic, multiplied into the fields above. Empty = none." },
    .{ .name = "normal_texture", .display_name = "Normal Texture", .field_type = .string, .len_field = "normal_texture_len", .tooltip = "Tangent-space normal map (PNG or JPEG under assets/, read linearly). Empty = the model's own, if it has one." },
    .{ .name = "occlusion_texture", .display_name = "Occlusion Texture", .field_type = .string, .len_field = "occlusion_texture_len", .presentation = true, .omit_default = true, .tooltip = "Baked shading (PNG or JPEG under assets/): red darkens the light from around. May be the Metallic-Roughness file (ORM). Empty = the model's own, if it has one." },
    .{ .name = "emissive_texture", .display_name = "Emissive Texture", .field_type = .string, .len_field = "emissive_texture_len", .tooltip = "PNG or JPEG under assets/ multiplied into Emissive (sRGB). Empty = none." },
    .{ .name = "model", .display_name = "Model", .field_type = .enum_field, .tooltip = "pbr (metallic/roughness, the default) or toon (light stepped into bands, a tinted shadow side, rim light and a stylized specular dot)." },
    .{ .name = "toon_bands", .display_name = "Toon Bands", .field_type = .int, .min = 1.0, .max = 4.0, .tooltip = "Toon only: how many lit bands (1 = two-tone shadow/lit, up to 4). Ignored with a Ramp Texture." },
    .{ .name = "toon_thresholds", .display_name = "Toon Thresholds", .field_type = .vec4, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Toon only: where band 1..4 begins on the half-Lambert scale (0.5 = the terminator)." },
    .{ .name = "toon_softness", .display_name = "Toon Softness", .field_type = .vec4, .min = 0.0, .max = 0.5, .speed = 0.005, .tooltip = "Toon only: how soft each band's edge is (0 = a hard step); the first also widens a cast shadow's edge." },
    .{ .name = "shadow_tint", .display_name = "Shadow Tint", .field_type = .color, .tooltip = "Toon only: multiplied into the base colour on the shadow side (linear RGB)." },
    .{ .name = "rim_width", .display_name = "Rim Width", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Toon only: width of the bright rim along the silhouette. 0 = off." },
    .{ .name = "rim_color", .display_name = "Rim Color", .field_type = .color, .tooltip = "Toon only: the rim light's colour (linear RGB)." },
    .{ .name = "specular_size", .display_name = "Specular Size", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Toon only: size of the stylized specular dot, painted only on glossy surfaces (roughness under 0.5). 0 = off." },
    .{ .name = "specular_sharpness", .display_name = "Specular Sharpness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Toon only: how hard the dot's edge is (1 = a disc)." },
    .{ .name = "ramp_texture", .display_name = "Ramp Texture", .field_type = .string, .len_field = "ramp_texture_len", .tooltip = "Toon only: PNG or JPEG under assets/ sampled across u by the light value; its colour replaces the bands and the shadow tint. Empty = the bands." },
    .{ .name = "shader", .display_name = "Shader", .field_type = .string, .len_field = "shader_len", .tooltip = "A WGSL file under assets/shaders/: surface() for its colour, mirror() to reflect the screen (PostProcess.ssr). docs/RENDERING.md -> Custom materials. Empty = the Model." },
    .{ .name = "keep_base", .display_name = "Keep Base", .field_type = .bool, .presentation = true, .tooltip = "Keep the mesh's own metallic, roughness and emission (its glTF material, preset or hex colour) instead of this component's: only the model, the toon dials, the maps and the base colour's multiply apply. What an art style adds to a mesh with no Material." },
    .{ .name = "ior", .display_name = "Index Of Refraction", .field_type = .float, .min = 1.0, .max = 1000.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Highlight", .tooltip = "How strongly what is not metal mirrors, and how far glass bends: 1.33 water, 1.5 glass and plastic (the default), 2.4 diamond." },
    .{ .name = "specular", .display_name = "Specular", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Highlight", .tooltip = "Strength of the highlight of what is not metal; 0 removes it." },
    .{ .name = "specular_color", .display_name = "Specular Color", .field_type = .color, .presentation = true, .omit_default = true, .section = "Highlight", .tooltip = "Tint of the highlight of what is not metal (linear RGB)." },
    .{ .name = "clearcoat", .display_name = "Clearcoat", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Clear coat", .tooltip = "A clear varnish over everything: car paint, lacquered wood. 0 = none." },
    .{ .name = "clearcoat_roughness", .display_name = "Clearcoat Roughness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Clear coat", .tooltip = "The varnish's own roughness; 0 is a mirror." },
    .{ .name = "sheen_color", .display_name = "Sheen Color", .field_type = .color, .presentation = true, .omit_default = true, .section = "Sheen", .tooltip = "Fibres that catch the light at the edge: velvet, satin, dust (linear RGB). Black = none." },
    .{ .name = "sheen_roughness", .display_name = "Sheen Roughness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Sheen", .tooltip = "How far in from the edge the sheen reaches: low is a thin rim, high is a haze." },
    .{ .name = "anisotropy", .display_name = "Anisotropy", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Anisotropy", .tooltip = "Stretches the highlight along the surface's grain: brushed metal, hair, satin. 0 = round." },
    .{ .name = "anisotropy_rotation", .display_name = "Anisotropy Rotation", .field_type = .float, .min = -360.0, .max = 360.0, .speed = 1.0, .presentation = true, .omit_default = true, .section = "Anisotropy", .tooltip = "Degrees the grain is turned from the mesh's u direction." },
    .{ .name = "iridescence", .display_name = "Iridescence", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Iridescence", .tooltip = "A thin film whose colour turns with the view: soap, oil, a beetle. 0 = none." },
    .{ .name = "iridescence_ior", .display_name = "Iridescence Index", .field_type = .float, .min = 1.0, .max = 5.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Iridescence", .tooltip = "The film's index of refraction; further from the surface's own makes the colours stronger." },
    .{ .name = "iridescence_thickness", .display_name = "Iridescence Thickness", .field_type = .float, .min = 0.0, .max = 5000.0, .speed = 5.0, .presentation = true, .omit_default = true, .section = "Iridescence", .tooltip = "The film's thickness in nanometres, which sets its colours: 200 to 600 is soap and oil." },
    .{ .name = "transmission", .display_name = "Transmission", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Glass", .tooltip = "Glass: the share of the light that goes through, showing what is behind it, blurred by Roughness. Keep Alpha at 1. 0 = not glass." },
    .{ .name = "thickness", .display_name = "Thickness", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Glass", .tooltip = "How much of it the light crosses, in the mesh's own size, for glass to bend and tint what is behind. 0 = a thin pane, which does neither." },
    .{ .name = "attenuation_distance", .display_name = "Attenuation Distance", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Glass", .tooltip = "Metres inside the glass after which white light is the Attenuation Color; 0 = never. Needs Thickness." },
    .{ .name = "attenuation_color", .display_name = "Attenuation Color", .field_type = .color, .presentation = true, .omit_default = true, .section = "Glass", .tooltip = "What white light has become after the Attenuation Distance inside (linear RGB)." },
    .{ .name = "diffuse_transmission", .display_name = "Diffuse Transmission", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .section = "Thin leaves", .tooltip = "The share of the light that goes through and scatters: leaves, paper, a lampshade lit from behind. 0 = none." },
    .{ .name = "diffuse_transmission_color", .display_name = "Diffuse Transmission Color", .field_type = .color, .presentation = true, .omit_default = true, .section = "Thin leaves", .tooltip = "Tint of the light that came through (linear RGB)." },
    .{ .name = "depth", .display_name = "Depth", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.001, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Depth", .tooltip = "Metres the lowest points lie under the mesh: stones stand up and joints sink, by the Height Texture. 0 = flat." },
    .{ .name = "height_texture", .display_name = "Height Texture", .field_type = .string, .len_field = "height_texture_len", .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Depth", .tooltip = "PNG or JPEG under assets/: red is how high each point is, white at the mesh. Empty = made from the Normal Texture." },
    .{ .name = "depth_shadow", .display_name = "Depth Shadow", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Depth", .tooltip = "How dark the shadows are the heights throw on each other." },
    .{ .name = "depth_cut", .display_name = "Depth Cut", .field_type = .bool, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Depth", .tooltip = "Draw nothing past the mesh's own texture layout: the edge of a wall is its stones' outline." },
    .{ .name = "detail_normal_texture", .display_name = "Detail Normal Texture", .field_type = .string, .len_field = "detail_normal_texture_len", .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Close and far", .tooltip = "Grain for up close: a second normal map (PNG or JPEG under assets/). Too small to see, it dulls the highlight." },
    .{ .name = "detail_scale", .display_name = "Detail Scale", .field_type = .float, .min = 0.01, .max = 1000.0, .speed = 0.1, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Close and far", .tooltip = "How often the detail lies in one repeat of the other maps." },
    .{ .name = "detail_strength", .display_name = "Detail Strength", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Close and far", .tooltip = "How hard the detail bends the light." },
    .{ .name = "far_scale", .display_name = "Far Scale", .field_type = .float, .min = 0.0, .max = 16.0, .speed = 0.1, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Close and far", .tooltip = "No tile shows from afar: the maps are laid this many times larger each time a repeat gets small in the picture. For rock, soil and grass (cobbles would grow). 4 is a good start, 0 = never." },
    .{ .name = "tiling", .display_name = "Tiling", .field_type = .enum_field, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Close and far", .tooltip = "repeat, or scattered: patches each shifted their own way, so no tile shows. For stone, soil, grass and cobbles, not for bricks." },
    .{ .name = "mapping", .display_name = "Mapping", .field_type = .enum_field, .presentation = true, .omit_default = true, .since = "1.1.0", .section = "Close and far", .tooltip = "mesh (its own UVs), or world and object: laid out from three sides, UV Scale repeats a metre. object goes with the thing." },
};

pub const meta = component_meta.describe(Material, .{
    .name = "Material",
    .category = "Rendering",
    .description = "Changes the material of the mesh on the player, a wall or any object, including its colour, tint and surface. The MeshRenderer beside it uses the base colour, metallic, roughness, emission, opacity and texture maps; layers for glass, water, car paint, velvet, brushed metal, soap film and leaves; depth, close detail, hidden tiling; model toon adds bands, a shadow tint, a rim and a stylized specular; shader names a custom WGSL material.",
    .also = "texture paint shiny metal glass",
}, &fields);
