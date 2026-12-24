/// GPU data types — extern structs for byte-exact GPU upload.
///
/// These types match the WGSL shader struct layouts exactly.
/// Matrices upload in zmath's memory order, which WGSL reads as column-major (see
/// `math.matToColMajor`).
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const constants = @import("constants.zig");
const occluder_fade = @import("occluder_fade.zig");

pub const INITIAL_LIGHT_CAPACITY = constants.INITIAL_LIGHT_CAPACITY;

/// Per-instance data: model matrix + normal matrix + material + render flags. 176 bytes.
///
/// Every material parameter rides here rather than in a per-draw uniform: it is
/// one contiguous buffer write per frame and zero extra binding work per draw,
/// where a uniform would cost a 256-byte-aligned slot and a `setBindGroup` per
/// draw (`docs/RENDERING.md` → "Materials"). What cannot ride here are the
/// texture maps, which are bind-group state (group 1).
///
/// Layout (column-major for GPU):
/// - model: mat4x4<f32> (64 bytes)
/// - normal_0..2: mat3x3 stored as 3x vec4 (48 bytes, padding slots carry PBR params)
///   - normal_c0.w = metallic (0-1)
///   - normal_c1.w = roughness (0-1)
///   - normal_c2.w = occlusion strength (0 = no occlusion map)
/// - material: vec4<f32> (16 bytes) — rgb albedo + alpha
/// - flags: vec4<f32> (16 bytes) — .x = receive shadows (bit 0) + the occluder fade (bits 1–8 and 13,
///   `occluder_fade.packFlag`) + the maps read by the second UV layout (bits 9–12) + the weather turned away (bits 14–20), .y = unlit (bit 0) + whose it is, for the decals (`setReceiver`), .z = alpha cutoff, .w = style index (0 = PBR)
/// - emissive: vec4<f32> (16 bytes) — rgb emitted radiance + normal-map scale
/// - uv: vec4<f32> (16 bytes) — .xy = UV scale, .zw = UV offset
pub const InstanceData = extern struct {
    // Model matrix (column-major) — 16 floats = 64 bytes
    model_c0: [4]f32,
    model_c1: [4]f32,
    model_c2: [4]f32,
    model_c3: [4]f32,
    // Normal matrix (mat3x3 stored as 3 x vec4; .w = PBR params) — 48 bytes
    normal_c0: [4]f32, // .w = metallic
    normal_c1: [4]f32, // .w = roughness
    normal_c2: [4]f32, // .w = occlusion strength
    // Material: rgb albedo + alpha — 16 bytes
    material: [4]f32,
    // Per-instance render flags — 16 bytes
    flags: [4]f32, // .x = receive shadows + occluder fade (packed), .y = unlit, .z = alpha cutoff, .w = style index
    // Emitted radiance + the normal-map scale — 16 bytes
    emissive: [4]f32, // .xyz = emissive, .w = normal scale (0 = no normal map)
    // UV transform applied to every material map — 16 bytes
    uv: [4]f32, // .xy = scale, .zw = offset

    /// What one of `Flags.receiver` is worth in `flags.y`: over whether it is lit.
    const receiver_lane = 2;

    /// Per-instance rendering switches that are not material properties.
    pub const Flags = struct {
        /// Whether the shadow maps darken this instance (`MeshRenderer.receive_shadows`).
        receive_shadows: bool = true,
        /// The share of its pixels the occluder fade removes, 0 … 1
        /// (docs/RENDERING.md → "Fading what is in the way"). **0 — every
        /// instance nothing stands in front of — leaves `flags.x` the exact
        /// 0 or 1 it always was**, which is what keeps every other frame
        /// byte for byte. Below 0 it is the other pixels of the screen door
        /// that go: a detail level coming in (docs/ASSETS.md → "Detail levels").
        fade: f32 = 0,
        /// Whose it is, for a decal that lies on some meshes only
        /// (`gpu/world_decals.zig`). Only the pass that asks for the decals
        /// reads it: what the main pass draws goes without.
        receiver: u10 = 0,
    };

    /// PBR material parameters. `components/material.zig` is the authored form;
    /// `world_renderer.resolveMaterial` folds it (and the `MeshRenderer.material`
    /// preset it multiplies) into this.
    pub const Material = struct {
        /// Base color / albedo (linear RGB).
        albedo: math.Vec = math.vec4(1, 1, 1, 1),
        /// Metallic: 0.0 = dielectric, 1.0 = metal.
        metallic: f32 = 0.0,
        /// Roughness: 0.0 = mirror, 1.0 = fully rough.
        roughness: f32 = 0.5,
        /// How much of the occlusion map darkens the light from around, 0 to
        /// 1. **0 means there is none**: the map's red channel is then not
        /// read as occlusion, whatever is in it.
        occlusion: f32 = 0.0,
        /// The maps the second UV layout lays out, as `pbr.wgsl`'s `UV1_*`.
        second_uv: u4 = 0,
        /// How much of the weather it turns away, in 127ths
        /// (`environment/wet_ground.zig`'s `turnedAway` of `Material.weather`).
        turned_away: u7 = 0,
        /// Radiance the surface emits on its own (linear RGB, already scaled by
        /// the authored strength). Black = no emission.
        emissive: math.Vec = math.vec4(0, 0, 0, 0),
        /// Opacity: below 1 the draw belongs in the sorted translucent pass.
        alpha: f32 = 1.0,
        /// Normal-map strength. **0 means no normal map is bound**, and the
        /// shader skips the tangent-frame reconstruction entirely.
        normal_scale: f32 = 0.0,
        /// Flat colour: no lighting, no shadows (`Material.unlit`).
        unlit: bool = false,
        /// **0 means no alpha test.** Above 0, a fragment whose final alpha is
        /// below this is discarded and the draw stays in the opaque and shadow
        /// passes (`Material.alpha_mode = cutout`).
        alpha_cutoff: f32 = 0.0,
        /// Multiplies the mesh's UVs before a map is sampled. The second UV
        /// layout, which is a model's own, is left as the file has it.
        uv_scale: [2]f32 = .{ 1, 1 },
        /// Added after `uv_scale`.
        uv_offset: [2]f32 = .{ 0, 0 },
        /// Index into the frame's style buffer (`StyleParams`, group 0 binding
        /// 14) for a toon or face-shaded surface; **0 means PBR**, the shader
        /// path every scene had (docs/RENDERING.md → "Toon shading").
        style: u32 = 0,

        /// Whether this material draws in the sorted translucent pass: opacity
        /// below 1 **and** no alpha test. A cutout is binary, so it belongs in
        /// the opaque pass however low its `alpha` is.
        pub fn isTranslucent(self: Material) bool {
            return self.alpha < 1.0 and self.alpha_cutoff <= 0.0;
        }
    };

    /// Create instance data from a model matrix and PBR material.
    ///
    /// zmath's row-major storage with the row-vector convention (`p * M`,
    /// translation in row 3) has the same memory layout as the column-major
    /// `mat4x4<f32>` WGSL multiplies as `M * p`, so the rows upload as the GPU's
    /// columns without a transpose (see `math.matToColMajor`). The normal matrix is
    /// the inverse-transpose of that column-vector matrix, whose columns are the
    /// rows of `transpose(inverse(model))`.
    pub fn fromMatrix(model: math.Mat, mat_params: Material) InstanceData {
        return fromMatrixWithFlags(model, mat_params, .{});
    }

    /// What `flags[0]` holds above `occluder_fade.packFlag`'s bits 0–8 and 13:
    /// the maps the second UV layout lays out (9–12) and how much of the weather
    /// is turned away (14–20). 0 for a material with neither.
    pub fn packRest(second_uv: u4, turned_away: u7) f32 {
        return @floatFromInt((@as(u32, second_uv) << 9) | (@as(u32, turned_away) << 14));
    }

    /// `fromMatrix` plus the per-instance render flags.
    pub fn fromMatrixWithFlags(model: math.Mat, mat_params: Material, flags: Flags) InstanceData {
        const norm = zm.transpose(zm.inverse(model));

        return .{
            .model_c0 = model[0],
            .model_c1 = model[1],
            .model_c2 = model[2],
            .model_c3 = model[3],
            .normal_c0 = .{ norm[0][0], norm[0][1], norm[0][2], mat_params.metallic },
            .normal_c1 = .{ norm[1][0], norm[1][1], norm[1][2], mat_params.roughness },
            .normal_c2 = .{ norm[2][0], norm[2][1], norm[2][2], mat_params.occlusion },
            .material = .{ mat_params.albedo[0], mat_params.albedo[1], mat_params.albedo[2], mat_params.alpha },
            .flags = .{
                occluder_fade.packFlag(flags.receive_shadows, flags.fade) + packRest(mat_params.second_uv, mat_params.turned_away),
                @floatFromInt(@intFromBool(mat_params.unlit) + receiver_lane * @as(u32, flags.receiver)),
                mat_params.alpha_cutoff,
                @floatFromInt(mat_params.style),
            },
            .emissive = .{ mat_params.emissive[0], mat_params.emissive[1], mat_params.emissive[2], mat_params.normal_scale },
            .uv = .{ mat_params.uv_scale[0], mat_params.uv_scale[1], mat_params.uv_offset[0], mat_params.uv_offset[1] },
        };
    }

    /// What takes the mesh into the world, as it was given.
    pub fn modelMatrix(self: *const InstanceData) math.Mat {
        return .{ self.model_c0, self.model_c1, self.model_c2, self.model_c3 };
    }

    /// Say whose it is (`Flags.receiver`) of one made for `anyone`.
    pub fn setReceiver(self: *InstanceData, receiver: u10) void {
        self.flags[1] += receiver_lane * @as(f32, @floatFromInt(receiver));
    }

    /// Create instance data from a Transform and PBR material.
    pub fn fromTransform(transform: anytype, mat_params: Material) InstanceData {
        return fromMatrix(transform.toMat4(), mat_params);
    }

    /// Identity instance (no transform, white dielectric material).
    pub fn identity() InstanceData {
        return fromMatrix(zm.identity(), .{});
    }
};

/// Scene-wide uniform data uploaded to GPU. Matches WGSL SceneUniforms struct.
///
/// Contains camera matrices, timing, screen info, lighting metadata, and cluster params.
/// 144 bytes total (mat4x4 + five 16-byte rows), matching `shaders/scene_uniforms.wgsl`.
pub const SceneUniforms = extern struct {
    // View-projection matrix (column-major) — 64 bytes
    vp_c0: [4]f32,
    vp_c1: [4]f32,
    vp_c2: [4]f32,
    vp_c3: [4]f32,
    // Camera position + time — 16 bytes
    camera_pos: [3]f32,
    time: f32,
    // Screen size + ambient + light count — 16 bytes
    screen_width: f32,
    screen_height: f32,
    ambient: f32,
    light_count: u32,
    // Shadow map size + cluster near/far + padding — 16 bytes
    shadow_map_size: f32,
    cluster_z_near: f32 = 0.1,
    cluster_z_far: f32 = 100.0,
    cluster_log_ratio: f32 = 0,
    // Cluster grid dimensions — 16 bytes
    cluster_x: u32 = 16,
    cluster_y: u32 = 9,
    cluster_z: u32 = 24,
    /// 1 when the camera is orthographic: its depth is even, not a perspective's.
    orthographic: u32 = 0,
    // How sharply textures are read — 16 bytes
    /// Levels added to every texture read of a surface: 0, or less when the
    /// scene is drawn smaller than it is shown (docs/RENDERING.md → "Render
    /// scale").
    mip_bias: f32 = 0,
    /// What a read with gradients of its own multiplies them by: two to the
    /// power of `mip_bias`.
    gradient_scale: f32 = 1,
    _pad: [2]f32 = .{ 0, 0 },
};

/// One particle billboard, per instance: world position, size, colour and an
/// in-plane rotation (docs/RENDERING.md → "Particles"). No mesh vertex buffer
/// backs a particle draw — the quad's four corners are generated in
/// `shaders/particles.wgsl` from `@builtin(vertex_index)`, so this is the
/// *entire* per-draw vertex state. 48 bytes.
pub const ParticleInstance = extern struct {
    /// World-space centre of the billboard.
    position: [3]f32,
    /// Full width/height in metres (the shader halves it for the corners).
    size: f32,
    /// Straight (non-premultiplied) RGBA 0..1, already the lerp of
    /// `color_start`/`color_end` at this particle's age.
    color: [4]f32,
    /// Radians, rotates the quad about the view axis before billboarding —
    /// the particle's own `rotation` (`ParticleEmitter.rotation_deg` at birth,
    /// turned by `spin_deg` per second).
    rotation: f32,
    _pad: [3]f32 = .{ 0, 0, 0 },

    pub fn init(position: math.Vec, size: f32, color: math.Vec, rotation: f32) ParticleInstance {
        return .{
            .position = .{ position[0], position[1], position[2] },
            .size = size,
            .color = .{ color[0], color[1], color[2], color[3] },
            .rotation = rotation,
        };
    }
};

/// One sprite/tile quad, per instance (docs/RENDERING.md → "Sprites and
/// tilemaps"). No mesh vertex buffer backs it — same fully procedural
/// triangle-strip corners as `ParticleInstance`
/// (`shaders/sprites.wgsl`'s `@builtin(vertex_index)`), but the world-space
/// basis (`right`/`up`) is computed on the CPU from the entity's `Transform`
/// (or, for a `Sprite.billboard`-true instance, only their *length* is used —
/// the shader recomputes a camera-facing direction, exactly like
/// `ParticleInstance`). 80 bytes.
pub const SpriteInstance = extern struct {
    /// `.xyz` = world-space centre of the quad (pivot already applied);
    /// `.w` is 1.0 to re-orient the quad to face the camera each frame
    /// (`Sprite.billboard`), 0.0 to keep the given `right`/`up` basis as-is
    /// (the entity's own local XY plane — the 2D default).
    center: [4]f32,
    /// `.xyz` = world-space half-width vector when not billboarded; when
    /// billboarded only its LENGTH is read (the shader discards the
    /// direction). `.w` = 1 when the sprite ignores the 2D lights
    /// (`SpriteLighting.lit` off; docs/RENDERING.md → "2D lighting").
    right: [4]f32,
    /// Same convention as `right`, for the half-height. `.w` = the normal
    /// map's strength, 0 when the sprite has none (lit flat).
    up: [4]f32,
    /// `.xy` = UV of the frame/tile's top-left texel, `.zw` = its UV size.
    /// Flipping (`Sprite.flip_x`/`flip_y`) is baked in here as a negative
    /// scale plus a matching offset, so the shader never branches on it.
    uv_rect: [4]f32,
    /// Straight (non-premultiplied) RGBA 0..1 tint.
    color: [4]f32,

    pub fn init(center: math.Vec, right: math.Vec, up: math.Vec, billboard: bool, uv_offset: [2]f32, uv_scale: [2]f32, color: math.Vec) SpriteInstance {
        return .{
            .center = .{ center[0], center[1], center[2], if (billboard) 1.0 else 0.0 },
            .right = .{ right[0], right[1], right[2], 0 },
            .up = .{ up[0], up[1], up[2], 0 },
            .uv_rect = .{ uv_offset[0], uv_offset[1], uv_scale[0], uv_scale[1] },
            .color = .{ color[0], color[1], color[2], color[3] },
        };
    }

    /// This instance with its 2D-lighting switches (docs/RENDERING.md → "2D
    /// lighting"): `lit` false ignores every `Light2D`; `normal_strength` 0
    /// lights it flat.
    pub fn withLighting(self: SpriteInstance, lit: bool, normal_strength: f32) SpriteInstance {
        var out = self;
        out.right[3] = if (lit) 0 else 1;
        out.up[3] = normal_strength;
        return out;
    }
};

/// One entry of the frame's **style buffer** (docs/RENDERING.md → "Toon
/// shading", "Anime face shading"): everything a toon or face-shaded surface
/// needs beyond what `InstanceData` carries, read by `pbr.wgsl` through the
/// instance's `flags.w` index (group 0, binding 14). Entry 0 is never read:
/// index 0 means PBR. Mirrors `scene_uniforms.wgsl`'s `StyleParams`. 128 bytes.
pub const StyleParams = extern struct {
    /// .x band count (1–4), .y 1 for the toon model, .z 1 for face shading,
    /// .w 1 when a ramp texture is bound (the bands are then ignored).
    kind: [4]f32,
    /// Where each band begins on the half-Lambert scale, lane `i` for band `i + 1`.
    thresholds: [4]f32,
    /// Each band's edge softness (half the transition), lane `i` for band `i + 1`.
    softness: [4]f32,
    /// .rgb the shadow side's tint, .w the rim width (0 = no rim).
    shadow_tint: [4]f32,
    /// .rgb the rim colour, .w the specular dot's size (0 = none).
    rim: [4]f32,
    /// .x the specular dot's sharpness, .y the face shadow's softness, .zw unused.
    specular: [4]f32,
    /// .xyz the head's forward axis (the way a glTF model faces, its +Z), unit.
    face_forward: [4]f32,
    /// .xyz the head's +X axis (the shadow map's `u` runs along it), unit.
    face_side: [4]f32,

    /// The PBR entry at index 0: never read, all zero.
    pub const none = std.mem.zeroes(StyleParams);
};

/// Uniform for one bloom-chain pass (threshold / downsample / upsample):
/// `shaders/postprocess.wgsl`'s `BlurUniforms`. `gpu/post_pipeline.zig`
/// writes every pass's own value into one shared buffer, once per frame,
/// each at its own `post_pipeline.blur_slot_stride`-aligned offset, and binds
/// it with a dynamic offset per pass — see that file's comment on why a
/// buffer cannot just be rewritten between passes recorded into one encoder.
pub const BlurUniforms = extern struct {
    /// `.xy` = the pass's SOURCE texture's texel size (1/width, 1/height);
    /// `.z` = the luminance threshold (`fs_threshold` only, ignored by the
    /// down/upsample passes); `.w` unused.
    params: [4]f32,
};

/// The post-processing composite pass's uniform: `shaders/postprocess.wgsl`'s
/// `PostUniforms`. Every field grouped into `vec4`s (no scalar padding to
/// reason about) — `gpu/post_pipeline.zig` builds one of these from
/// `post_pipeline.Params` each frame post-processing is active.
pub const PostUniforms = extern struct {
    /// `.x` = exposure (EV, applied as `2^x`), `.y` = bloom strength, `.z` =
    /// bloom threshold (read by the bloom chain, not the composite shader —
    /// carried here anyway so one `Params` maps to one write), `.w` = vignette.
    params0: [4]f32,
    /// `.x` = saturation, `.y` = contrast, `.z` = chromatic aberration,
    /// `.w` = film grain.
    params1: [4]f32,
    /// `.x` = grain_time (already includes `PostProcess.grain_seed`), `.y` =
    /// the tonemap mode as a float index (0 aces, 1 reinhard, 2 none), `.z` =
    /// fxaa (0/1), `.w` unused.
    params2: [4]f32,
    /// `.rgb` = colour tint, `.a` unused.
    color_tint: [4]f32,
    /// `.xy` = the final target's texel size (1/width, 1/height); `.zw` =
    /// the target's size in pixels.
    texel_size: [4]f32,
    /// The stylized set (docs/RENDERING.md → "Stylized post"), every 0 a
    /// no-op: `.x` pixel block size (pixels of THIS target, 0 or 1 = off),
    /// `.y` posterize levels, `.z` dither strength, `.w` halftone strength.
    stylize0: [4]f32,
    /// `.x` halftone grid pitch (pixels of this target), `.y` CRT scanlines,
    /// `.z` CRT curvature, `.w` speed lines.
    stylize1: [4]f32,
    /// `.x` how much of an impact frame this is (0 none, 1 the whole of it),
    /// `.y` its style (0 invert, 1 posterize,
    /// 2 both), `.z` LUT strength (0 = no LUT bound), `.w` the LUT's size.
    stylize2: [4]f32,
};

// Size assertions — must match WGSL
comptime {
    std.debug.assert(@sizeOf(InstanceData) == 176);
    std.debug.assert(@sizeOf(SceneUniforms) == 144);
    std.debug.assert(@sizeOf(ParticleInstance) == 48);
    std.debug.assert(@sizeOf(SpriteInstance) == 80);
    std.debug.assert(@sizeOf(BlurUniforms) == 16);
    std.debug.assert(@sizeOf(PostUniforms) == 128);
    std.debug.assert(@sizeOf(StyleParams) == 128);
}

test {
    _ = @import("gpu_types_tests.zig");
}
