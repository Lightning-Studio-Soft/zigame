//! PostProcess — the screen-space effects stack applied to a camera's final
//! image: exposure, tone mapping, bloom, colour grading (saturation/contrast/
//! tint), vignette, chromatic aberration, film grain, FXAA, screen-space
//! ambient occlusion and reflections, depth of field, motion blur and temporal
//! anti-aliasing.
//!
//! Sits on a **camera entity** (next to its `CameraComponent`) rather than on
//! the scene as a whole, so a split-screen or a cutscene camera can carry its
//! own look. `gpu/world_renderer.zig` picks the same entity `gameCamera`
//! would (the active `CameraComponent` with the highest priority) and reads
//! its `PostProcess`, if any — a scene with **no** component on that entity,
//! or one whose `enabled` is false, renders exactly the path that existed
//! before this component did (see `docs/RENDERING.md` → "Post-processing").
//!
//! Every field defaults to a no-op: `exposure` 0 EV (×1), `tonemap` `.aces`
//! (the curve `pbr.wgsl` already bakes into every lit pixel, so a freshly
//! added `PostProcess` with every field left at its default renders
//! pixel-identical to no component at all), `bloom`/`vignette`/
//! `chromatic_aberration`/`film_grain` all 0, `saturation`/`contrast` 1,
//! `color_tint` white, `fxaa` off.
//!
//! `grain_seed` is authored data (so two cameras can carry different grain
//! patterns), not a value the engine advances — the renderer combines it with
//! the frame's own elapsed time (`WorldRenderer.render`'s `time` parameter) to
//! get a value that changes every rendered frame, without needing a
//! per-frame ECS system (`Session.tickSystems` is outside this component's
//! layer; see `gpu/post_pipeline.zig`'s `Params.grain_time`).
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// How the graded HDR image is compressed into the display's 0..1 range.
pub const Tonemap = enum(u8) {
    /// Narkowicz's ACES filmic approximation — the same curve every lit pixel
    /// already goes through today, so this is the default that keeps the
    /// picture unchanged.
    aces = 0,
    /// `x / (1 + x)`: a softer, cheaper roll-off with less saturation loss at
    /// the top of the range than ACES.
    reinhard = 1,
    /// No curve at all — the linear colour is clamped to 0..1 and gamma
    /// encoded. Anything brighter than 1.0 blows out to flat white.
    none = 2,
};

/// Which picture the project sees after temporal anti-aliasing.
pub const ShaderStage = enum(u8) { after_tonemap, before_tonemap };

const ShaderValue = struct { value: f32 = 0 };

pub const PostProcess = struct {
    /// Master switch. Off (or no component at all): the frame renders through
    /// exactly the path that existed before this component — no HDR
    /// intermediate, no extra pass, no cost.
    enabled: bool = true,
    /// Exposure in stops (EV); the linear scene colour is multiplied by
    /// `2^exposure` before tone mapping. 0 changes nothing.
    exposure: f32 = 0.0,
    /// The tone-mapping curve.
    tonemap: Tonemap = .aces,
    /// Strength of the bloom added back over the image, 0 = off. Above 0 the
    /// renderer runs a threshold + 4-level downsample/upsample chain at half
    /// resolution before the composite (`docs/RENDERING.md` →
    /// "Post-processing"); at 0 that chain does not run at all.
    bloom: f32 = 0.0,
    /// Linear-light luminance a pixel must exceed before it contributes to
    /// bloom. Only meaningful while `bloom > 0`.
    bloom_threshold: f32 = 1.0,
    /// Strength of the vignette darkening the frame's corners, 0 = off.
    vignette: f32 = 0.0,
    /// Colour saturation multiplier after tone mapping: 0 desaturates fully
    /// (grey), 1 (the default) changes nothing, above 1 oversaturates.
    saturation: f32 = 1.0,
    /// Contrast multiplier around mid-grey after tone mapping: 1 (the
    /// default) changes nothing.
    contrast: f32 = 1.0,
    /// Multiplies the graded colour; white (the default) changes nothing.
    color_tint: math.Vec = .{ 1, 1, 1, 1 },
    /// Strength of the RGB-channel UV offset that fringes the image toward
    /// its edges, 0 = off.
    chromatic_aberration: f32 = 0.0,
    /// Strength of the animated per-pixel noise added over the image, 0 = off.
    film_grain: f32 = 0.0,
    /// An offset folded into the grain's per-frame animation (see the file
    /// comment) so two cameras with grain on do not show identical noise.
    grain_seed: f32 = 0.0,
    /// NVIDIA FXAA 3.11 (quality preset 12, its default tuning) over the
    /// graded image, as its own pass after the composite (docs/RENDERING.md →
    /// "Post-processing" → "FXAA"; held pixel for pixel to a CPU reference).
    fxaa: bool = false,
    /// Screen-space ambient occlusion, 0 = off (docs/RENDERING.md →
    /// "Screen-space effects"): creases, corners and contact points darkened by
    /// how much nearby geometry hides them, read from the depth buffer.
    ssao: f32 = 0.0,
    /// How far, in metres, SSAO looks for geometry that hides a point.
    ssao_radius: f32 = 0.5,
    /// Screen-space reflections, 0 = off (docs/RENDERING.md → "Screen-space
    /// reflections"): how much of what is on screen a glossy surface mirrors.
    /// Where a reflected ray finds nothing on screen the surface keeps the
    /// reflection probe's picture, then the sky's, as it had without this.
    ssr: f32 = 0.0,
    /// How far, in metres, a reflected ray is followed; the reflection fades
    /// over the last quarter of it.
    ssr_distance: f32 = 30.0,
    /// How deep, in metres, what is on screen is taken to be behind its
    /// visible face: a ray that passes further behind it goes on past it.
    /// Smaller for a scene of small or thin things.
    ssr_thickness: f32 = 0.25,
    /// The roughness at which a surface stops mirroring the screen: whole up
    /// to half of it, nothing from it on.
    ssr_max_roughness: f32 = 0.5,
    /// Depth of field, 0 = off: how blurred what is out of focus gets (1 =
    /// a 16-pixel blur radius at 1080p, scaled with the image).
    depth_of_field: f32 = 0.0,
    /// Metres from the camera that are in perfect focus.
    focus_distance: f32 = 10.0,
    /// How deep, in metres, the sharp band around `focus_distance` is; the
    /// blur then grows to its full radius over as many metres again.
    focus_range: f32 = 3.0,
    /// Motion blur, 0 = off: the fraction of each frame's motion smeared into
    /// the picture (a film camera's shutter; 0.5 is a 180° shutter), from the
    /// camera's and every mesh's movement since the last frame.
    motion_blur: f32 = 0.0,
    /// Temporal anti-aliasing: the camera shifts by a fraction of a pixel
    /// every frame and each frame is blended into a history reprojected
    /// along the motion vectors, so edges and fine detail stop crawling.
    taa: bool = false,

    // ─── Stylized (docs/RENDERING.md → "Stylized post") — every default a no-op ───

    /// Screen-space edge lines, 0 = off: a line of `edge_color` wherever the
    /// depth or the depth-rebuilt normal jumps between neighbouring pixels —
    /// every silhouette and crease at once, without an `Outline` per mesh.
    edges: f32 = 0.0,
    /// The edge lines' colour (linear RGB).
    edge_color: math.Vec = .{ 0, 0, 0, 1 },
    /// How wide the edge lines are, in pixels at 1080p (1–4).
    edge_thickness: f32 = 1.5,
    /// A colour grading LUT: an Adobe `.cube` file under `assets/`, applied
    /// after tone mapping. Empty = none.
    lut: [lut_path_capacity]u8 = @splat(0),
    lut_len: u8 = 0,
    /// How much of the LUT's grade is applied, 0 (none) to 1 (all of it).
    lut_strength: f32 = 1.0,
    /// Pixelation: the size of each block in pixels at 1080p (scaled with the
    /// picture); 0 or 1 = off.
    pixelate: f32 = 0.0,
    /// Posterize: how many levels each channel is quantised to; 0 = off.
    posterize: f32 = 0.0,
    /// Ordered (Bayer 4×4) dithering strength added before posterizing, 0 = off.
    dither: f32 = 0.0,
    /// Halftone: the picture as dots whose size follows the luma, 0 = off
    /// (1 = full dots); the dot grid is `halftone_size` pixels at 1080p.
    halftone: f32 = 0.0,
    halftone_size: f32 = 6.0,
    /// Painterly: the Kuwahara filter's radius in pixels at 1080p, 0 = off
    /// (a flat, brushed look; larger is blurrier and slower).
    painterly: f32 = 0.0,
    /// CRT: scanline darkening strength, 0 = off.
    crt: f32 = 0.0,
    /// CRT: barrel curvature of the picture, 0 = flat.
    crt_curvature: f32 = 0.0,
    /// God rays: screen-space light shafts from the sun through what hides
    /// it, 0 = off (1 = strong).
    god_rays: f32 = 0.0,
    /// God rays: how quickly the shafts fade along their length, 0.5–1.
    god_rays_density: f32 = 0.9,
    /// Speed lines: a radial overlay of streaks racing outward from the
    /// centre, 0 = off (1 = dense and bright); animated by the frame time.
    speed_lines: f32 = 0.0,
    /// Impact frames left: while above 0 the whole frame is drawn in
    /// `impact_style`; the engine counts it down one per tick
    /// (`components/presentation.zig`). Set it to 3 on a heavy hit.
    impact_frames: i32 = 0,
    /// What an impact frame looks like.
    impact_style: ImpactStyle = .invert,

    shader: [128]u8 = @splat(0),
    shader_len: u8 = 0,
    shader_stage: ShaderStage = .after_tonemap,
    shader_texture1: [128]u8 = @splat(0),
    shader_texture1_len: u8 = 0,
    shader_texture2: [128]u8 = @splat(0),
    shader_texture2_len: u8 = 0,
    shader_values: [16]ShaderValue = @splat(.{}),
    shader_value_count: u8 = 0,

    /// Project-relative WGSL path, empty to leave the picture alone.
    pub fn getShader(self: *const PostProcess) []const u8 {
        return self.shader[0..self.shader_len];
    }

    /// Change the screen shader without touching its inputs.
    pub fn setShader(self: *PostProcess, path: []const u8) void {
        const len = @min(path.len, self.shader.len - 1);
        @memcpy(self.shader[0..len], path[0..len]);
        self.shader[len] = 0;
        self.shader_len = @intCast(len);
    }

    pub fn setLut(self: *PostProcess, path: []const u8) void {
        const copy_len = @min(path.len, lut_path_capacity - 1);
        @memcpy(self.lut[0..copy_len], path[0..copy_len]);
        self.lut[copy_len] = 0;
        self.lut_len = @intCast(copy_len);
    }

    pub fn getLut(self: *const PostProcess) []const u8 {
        return self.lut[0..self.lut_len];
    }
};

/// Buffer size of the LUT path; the longest storable path is one byte less.
pub const lut_path_capacity: usize = 128;

/// How an impact frame is drawn (docs/RENDERING.md → "Presentation").
pub const ImpactStyle = enum(u8) {
    /// The frame's colours inverted.
    invert = 0,
    /// The frame posterized to two levels: black and white.
    posterize = 1,
    /// The frame's colours inverted AND posterized: the classic manga flash.
    invert_posterize = 2,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off (or no component at all): renders exactly today's path, no cost." },
    .{ .name = "exposure", .display_name = "Exposure", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.05, .tooltip = "Stops (EV); the scene is multiplied by 2^exposure before tone mapping. 0 = no change." },
    .{ .name = "tonemap", .display_name = "Tonemap", .field_type = .enum_field, .tooltip = "aces (the default curve), reinhard (softer roll-off) or none (hard clip at 1.0)." },
    .{ .name = "bloom", .display_name = "Bloom", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Strength of the bloom added over the image. 0 skips the bloom chain entirely." },
    .{ .name = "bloom_threshold", .display_name = "Bloom Threshold", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .tooltip = "Linear luminance a pixel must exceed to contribute to bloom." },
    .{ .name = "vignette", .display_name = "Vignette", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Strength of the corner darkening. 0 = off." },
    .{ .name = "saturation", .display_name = "Saturation", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .tooltip = "Colour saturation after tone mapping: 0 = grey, 1 = unchanged." },
    .{ .name = "contrast", .display_name = "Contrast", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .tooltip = "Contrast around mid-grey after tone mapping: 1 = unchanged." },
    .{ .name = "color_tint", .display_name = "Color Tint", .field_type = .color, .tooltip = "Multiplies the graded colour. White = unchanged." },
    .{ .name = "chromatic_aberration", .display_name = "Chromatic Aberration", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Strength of the RGB fringing toward the edges. 0 = off." },
    .{ .name = "film_grain", .display_name = "Film Grain", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Strength of the animated per-pixel noise. 0 = off." },
    .{ .name = "grain_seed", .display_name = "Grain Seed", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 1.0, .tooltip = "Offset folded into the grain's per-frame animation; vary it so cameras don't show identical noise." },
    .{ .name = "fxaa", .display_name = "FXAA", .field_type = .bool, .tooltip = "FXAA 3.11 edge smoothing (quality preset 12) over the graded image." },
    .{ .name = "ssao", .display_name = "SSAO", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Screen-space ambient occlusion: darkens corners and contact points. 0 = off." },
    .{ .name = "ssao_radius", .display_name = "SSAO Radius", .field_type = .float, .min = 0.05, .max = 5.0, .speed = 0.01, .tooltip = "Metres SSAO looks around a point for geometry that hides it." },
    .{ .name = "ssr", .display_name = "SSR", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "Screen-space reflections: glossy surfaces (Material roughness under the limit) mirror what is on screen, then the probe, then the sky. 0 = off." },
    .{ .name = "ssr_distance", .display_name = "SSR Distance", .field_type = .float, .min = 0.1, .max = 1000.0, .speed = 0.5, .omit_default = true, .tooltip = "Metres a reflected ray is followed before the surface falls back to the probe or the sky." },
    .{ .name = "ssr_thickness", .display_name = "SSR Thickness", .field_type = .float, .min = 0.01, .max = 10.0, .speed = 0.01, .omit_default = true, .tooltip = "Metres deep what is on screen is taken to be; smaller for a scene of small or thin things." },
    .{ .name = "ssr_max_roughness", .display_name = "SSR Max Roughness", .field_type = .float, .min = 0.05, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "Roughness at which surfaces stop mirroring the screen (whole up to half of it)." },
    .{ .name = "depth_of_field", .display_name = "Depth of Field", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How blurred what is out of focus gets (1 = a 16 px radius at 1080p). 0 = off." },
    .{ .name = "focus_distance", .display_name = "Focus Distance", .field_type = .float, .min = 0.05, .max = 10000.0, .speed = 0.1, .tooltip = "Metres from the camera that are in perfect focus." },
    .{ .name = "focus_range", .display_name = "Focus Range", .field_type = .float, .min = 0.01, .max = 10000.0, .speed = 0.1, .tooltip = "Depth in metres of the sharp band around the focus distance; the blur grows over as many metres again." },
    .{ .name = "motion_blur", .display_name = "Motion Blur", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The fraction of each frame's motion smeared into the picture (0.5 = a 180 degree shutter). 0 = off." },
    .{ .name = "taa", .display_name = "TAA", .field_type = .bool, .tooltip = "Temporal anti-aliasing: jittered frames blended into a reprojected history, so edges stop crawling." },
    .{ .name = "edges", .display_name = "Edges", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Screen-space edge lines where depth or normals jump: every silhouette and crease at once. 0 = off." },
    .{ .name = "edge_color", .display_name = "Edge Color", .field_type = .color, .tooltip = "The edge lines' colour (linear RGB)." },
    .{ .name = "edge_thickness", .display_name = "Edge Thickness", .field_type = .float, .min = 1.0, .max = 4.0, .speed = 0.1, .tooltip = "Edge line width in pixels at 1080p." },
    .{ .name = "lut", .display_name = "LUT", .field_type = .string, .len_field = "lut_len", .tooltip = "A colour grading LUT: an Adobe .cube file under assets/, applied after tone mapping. Empty = none." },
    .{ .name = "lut_strength", .display_name = "LUT Strength", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How much of the LUT's grade is applied (1 = all of it)." },
    .{ .name = "pixelate", .display_name = "Pixelate", .field_type = .float, .min = 0.0, .max = 64.0, .speed = 0.5, .tooltip = "Block size in pixels at 1080p. 0 or 1 = off." },
    .{ .name = "posterize", .display_name = "Posterize", .field_type = .float, .min = 0.0, .max = 32.0, .speed = 1.0, .tooltip = "Levels per channel. 0 = off." },
    .{ .name = "dither", .display_name = "Dither", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Ordered (Bayer) dithering strength before posterizing. 0 = off." },
    .{ .name = "halftone", .display_name = "Halftone", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The picture as dots sized by luma. 0 = off." },
    .{ .name = "halftone_size", .display_name = "Halftone Size", .field_type = .float, .min = 2.0, .max = 32.0, .speed = 0.5, .tooltip = "The dot grid's pitch in pixels at 1080p." },
    .{ .name = "painterly", .display_name = "Painterly", .field_type = .float, .min = 0.0, .max = 8.0, .speed = 0.25, .tooltip = "Kuwahara filter radius in pixels at 1080p: a brushed, flat look. 0 = off." },
    .{ .name = "crt", .display_name = "CRT", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Scanline darkening. 0 = off." },
    .{ .name = "crt_curvature", .display_name = "CRT Curvature", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Barrel curvature of the picture. 0 = flat." },
    .{ .name = "god_rays", .display_name = "God Rays", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Screen-space light shafts from the sun. 0 = off." },
    .{ .name = "god_rays_density", .display_name = "God Rays Density", .field_type = .float, .min = 0.5, .max = 1.0, .speed = 0.01, .tooltip = "How quickly the shafts fade along their length." },
    .{ .name = "speed_lines", .display_name = "Speed Lines", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Radial streaks racing outward from the centre, animated. 0 = off." },
    .{ .name = "impact_frames", .display_name = "Impact Frames", .field_type = .int, .min = 0.0, .max = 600.0, .tooltip = "Frames left of the impact look (counted down one per tick). Set to 3 on a heavy hit." },
    .{ .name = "impact_style", .display_name = "Impact Style", .field_type = .enum_field, .tooltip = "invert, posterize (black and white) or invert_posterize (the manga flash)." },
    .{ .name = "shader", .display_name = "Shader", .field_type = .string, .len_field = "shader_len", .section = "Screen shader", .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "A WGSL file under assets/shaders/ defining fn screen(in: Screen) -> vec3<f32>. Empty skips this pass." },
    .{ .name = "shader_stage", .display_name = "Shader Stage", .field_type = .enum_field, .section = "Screen shader", .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "after_tonemap sees display colour before grain and FXAA. before_tonemap sees linear light." },
    .{ .name = "shader_texture1", .display_name = "Shader Texture 1", .field_type = .string, .len_field = "shader_texture1_len", .section = "Screen shader", .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "First repeating picture for the screen shader (PNG or JPEG under assets/). Empty is white." },
    .{ .name = "shader_texture2", .display_name = "Shader Texture 2", .field_type = .string, .len_field = "shader_texture2_len", .section = "Screen shader", .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "Second repeating picture for the screen shader (PNG or JPEG under assets/). Empty is white." },
};

const rows = [_]component_meta.RowsDescriptor{.{
    .name = "shader_values",
    .count_field = "shader_value_count",
    .display_name = "Shader Values",
    .tooltip = "Numbers read as in.values[0] through in.values[15]. Missing values are zero.",
    .row_name = "Value",
    .numbers = true,
    .omit_default = true,
    .since = "1.1.0",
    .fields = &.{.{ .name = "value", .display_name = "Value", .field_type = .float, .presentation = true, .tooltip = "One number for the screen shader." }},
}};

pub const meta = component_meta.describeWithRows(PostProcess, .{
    .name = "PostProcess",
    .category = "Rendering",
    .description = "Screen-space post-processing on a camera: exposure, tone mapping, bloom, colour grading, vignette, chromatic aberration, film grain, FXAA, TAA, ambient occlusion, screen-space reflections, depth of field, motion blur, a custom WGSL screen shader and the stylized set (edges, LUT, pixelate, posterize, halftone, painterly, CRT, god rays, speed lines, impact frames).",
    .also = "effect filter glow blur vignette film",
}, &fields, &rows);
