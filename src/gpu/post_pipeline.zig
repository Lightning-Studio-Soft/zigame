//! Post-processing (docs/RENDERING.md → "Post-processing"): a bloom chain
//! (threshold → 4-level downsample/upsample, half resolution) plus one
//! full-screen composite pass that turns the world's linear HDR intermediate
//! into the final display-referred image `WorldRenderer` hands the caller.
//!
//! The built-in passes only need a device, a queue and the two colour formats.
//! A project's optional display pass brings its own scene bindings and scratch
//! picture. It sits between the composite and FXAA.
//!
//! **The dynamic-offset uniform scheme.** The bloom chain is up to 7 draws
//! (threshold, 3 downsamples, 3 upsamples) recorded into ONE encoder and
//! submitted ONCE at the end of `render` — the same shape
//! `gpu/forward_pipeline.zig`'s shadow passes already use. Rewriting ONE
//! small uniform buffer between those draws with `wgpuQueueWriteBuffer`
//! would NOT give each draw its own value: every `wgpuQueueWriteBuffer` call
//! made before the single `wgpuQueueSubmit` lands on the buffer strictly
//! before that submitted command buffer executes at all, so by the time any
//! of its recorded passes actually run, the buffer holds only the LAST
//! write — every draw would read that one value. `gpu/forward_pipeline.zig`
//! avoids this for its shared joint buffer with a per-draw **dynamic
//! offset**; this file does the same: every pass's own `BlurUniforms` is
//! written into one buffer in a SINGLE `wgpuQueueWriteBuffer` call before any
//! pass is recorded (`uploadBlurUniforms`), each at its own
//! `blur_slot_stride`-aligned slot, and each pass's bind group is set with
//! that slot's offset (`wgpuRenderPassEncoderSetBindGroup`'s dynamic-offset
//! parameter).
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const gpu_types = @import("gpu_types.zig");
const FrameSize = @import("render_scale.zig").FrameSize;

const BlurUniforms = gpu_types.BlurUniforms;
const PostUniforms = gpu_types.PostUniforms;
const fxaa_reference = @import("fxaa_reference.zig");

/// The FXAA pass's uniform: `shaders/fxaa.wgsl`'s `FxaaUniforms`.
const FxaaUniforms = extern struct {
    /// .xy = 1/width, 1/height; .z subpix; .w edge threshold.
    rcp_frame: [4]f32,
    /// .x edge threshold min.
    tuning: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(FxaaUniforms) == 32);
    }
};

/// Colour format of the HDR intermediate and every bloom mip. `f16` gives
/// bloom genuine headroom above 1.0 to threshold against — an `Unorm` target
/// would already have clamped everything the tone-mapper is meant to see.
pub const hdr_format = wgpu.WGPUTextureFormat_RGBA16Float;

/// Levels in the bloom chain (docs/RENDERING.md → "Post-processing" wants
/// exactly this many): mip 0 is half the HDR intermediate's resolution, each
/// following level is half the one before.
const bloom_mip_count: usize = 4;

/// Byte stride between two passes' slots in the shared blur-uniform buffer —
/// `minUniformBufferOffsetAlignment` on every real wgpu backend is 256 or
/// less, so this is safe without a device-limit query at runtime (the exact
/// reasoning `gpu/constants.zig`'s `JOINT_DRAW_STRIDE_BYTES` uses).
const blur_slot_stride: usize = 256;
/// Threshold + 3 downsamples + 3 upsamples.
const blur_slot_count: usize = 7;

/// How the composite pass compresses HDR radiance into 0..1 — mirrors
/// `components.Tonemap` (kept as its own type so this file has no dependency
/// on the ECS/component layer, the same reasoning `particle_pipeline.Blend`
/// already documents for itself).
pub const Tonemap = enum(u32) {
    aces = 0,
    reinhard = 1,
    none = 2,
};

/// The composite pass's per-frame parameters — `gpu/world_renderer.zig`
/// builds one of these from the active camera's `components.PostProcess`
/// (and the frame's own elapsed time, folded into `grain_time`) each frame
/// post-processing is active.
pub const Params = struct {
    exposure: f32 = 0.0,
    tonemap: Tonemap = .aces,
    bloom: f32 = 0.0,
    bloom_threshold: f32 = 1.0,
    vignette: f32 = 0.0,
    saturation: f32 = 1.0,
    contrast: f32 = 1.0,
    color_tint: [3]f32 = .{ 1, 1, 1 },
    chromatic_aberration: f32 = 0.0,
    film_grain: f32 = 0.0,
    /// Already includes `PostProcess.grain_seed` — see the file comment on
    /// `components/post_process.zig` for why this is folded in by the caller
    /// rather than advanced by a system.
    grain_time: f32 = 0.0,
    fxaa: bool = false,
    /// Half a level of still noise at the end, against bands in a dark sky and
    /// in fog: the renderer's, while either is drawn.
    smooth_bands: bool = false,
    /// Screen-space ambient occlusion strength, 0 = off (`gpu/post_effects.zig`).
    ssao: f32 = 0.0,
    /// SSAO's search radius in metres.
    ssao_radius: f32 = 0.5,
    /// Screen-space reflections, 0 = off (`gpu/post_reflections.zig`); how far
    /// a ray goes and how deep what it meets is, in metres; and the roughness
    /// from which nothing mirrors.
    ssr: f32 = 0.0,
    ssr_distance: f32 = 30.0,
    ssr_thickness: f32 = 0.25,
    ssr_max_roughness: f32 = 0.5,
    /// Depth of field strength, 0 = off.
    depth_of_field: f32 = 0.0,
    /// Metres in perfect focus, and the depth of the sharp band around it.
    focus_distance: f32 = 10.0,
    focus_range: f32 = 3.0,
    /// Motion blur: the fraction of the frame's motion smeared, 0 = off.
    motion_blur: f32 = 0.0,
    /// Temporal anti-aliasing (a jittered camera and a reprojected history).
    taa: bool = false,

    // ─── The stylized set (docs/RENDERING.md → "Stylized post") ────────────

    /// Screen-space edge lines over depth and normal jumps, 0 = off.
    edges: f32 = 0.0,
    edge_color: [3]f32 = .{ 0, 0, 0 },
    /// Edge line width in pixels at 1080p.
    edge_thickness: f32 = 1.5,
    /// How much of a bound LUT is applied; the renderer hands the LUT itself
    /// to `renderFrom`, and 0 (or no LUT) applies none.
    lut_strength: f32 = 0.0,
    /// Pixel block size at 1080p; 0 or 1 = off.
    pixelate: f32 = 0.0,
    /// Levels per channel; 0 = off.
    posterize: f32 = 0.0,
    /// Ordered dither strength; 0 = off.
    dither: f32 = 0.0,
    /// Halftone strength (0 = off) and its grid pitch at 1080p.
    halftone: f32 = 0.0,
    halftone_size: f32 = 6.0,
    /// Kuwahara radius at 1080p; 0 = off.
    painterly: f32 = 0.0,
    /// CRT scanlines (0 = off) and barrel curvature (0 = flat).
    crt: f32 = 0.0,
    crt_curvature: f32 = 0.0,
    /// God rays from the sun (0 = off) and how fast they fade.
    god_rays: f32 = 0.0,
    god_rays_density: f32 = 0.9,
    /// Radial speed lines, 0 = off.
    speed_lines: f32 = 0.0,
    /// Whether this frame is an impact frame, and its look
    /// (`components.ImpactStyle` as its integer).
    impact: bool = false,
    impact_style: u32 = 0,
    /// How much of it whoever looks has asked for (`ecs/viewer.zig`).
    impact_share: f32 = 1.0,

    /// Whether any pass of `gpu/post_effects.zig` runs this frame.
    pub fn wantsEffects(self: Params) bool {
        return self.ssao > 0 or self.depth_of_field > 0 or self.motion_blur > 0 or self.taa or self.edges > 0 or self.painterly > 0 or self.god_rays > 0;
    }

    /// Whether an effect blends the last frames into this one, and has to be
    /// told where they are of something else (`gpu/layer_change.zig`).
    pub fn keepsHistory(self: Params) bool {
        return self.taa;
    }

    /// Whether this frame needs per-pixel motion (`gpu/velocity_pass.zig`).
    pub fn wantsVelocity(self: Params) bool {
        return self.motion_blur > 0 or self.taa;
    }
};

/// A colour grading LUT on the GPU (docs/RENDERING.md → "Stylized post" →
/// "LUT grading"): a `size`³ RGBA8 3D texture the composite samples
/// trilinearly. `identity` (2³, every entry its own coordinate) is bound when
/// a frame has none, so the composite's bind group layout never changes.
pub const LutTexture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    size: u32,

    /// Upload `rgba` (`size * size * size * 4` bytes, red fastest — what
    /// `assets/cube_lut.Lut.toRgba8` writes).
    pub fn create(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, size: u32, rgba: []const u8) LutTexture {
        const desc = wgpu.WGPUTextureDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "post_lut", .length = 8 },
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst,
            .dimension = wgpu.WGPUTextureDimension_3D,
            .size = .{ .width = size, .height = size, .depthOrArrayLayers = size },
            .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        };
        const texture = wgpu.wgpuDeviceCreateTexture(device, &desc);
        const destination = wgpu.WGPUTexelCopyTextureInfo{
            .texture = texture,
            .mipLevel = 0,
            .origin = .{ .x = 0, .y = 0, .z = 0 },
            .aspect = wgpu.WGPUTextureAspect_All,
        };
        const layout = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = size * 4, .rowsPerImage = size };
        const extent = wgpu.WGPUExtent3D{ .width = size, .height = size, .depthOrArrayLayers = size };
        wgpu.wgpuQueueWriteTexture(queue, &destination, rgba.ptr, rgba.len, &layout, &extent);
        const view_desc = wgpu.WGPUTextureViewDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "post_lut_view", .length = 13 },
            .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
            .dimension = wgpu.WGPUTextureViewDimension_3D,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = 1,
            .aspect = wgpu.WGPUTextureAspect_All,
            .usage = wgpu.WGPUTextureUsage_None,
        };
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, &view_desc), .size = size };
    }

    /// The 2³ LUT that changes nothing.
    pub fn identity(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) LutTexture {
        var rgba: [8 * 4]u8 = undefined;
        for (0..8) |entry| {
            rgba[entry * 4] = if (entry & 1 != 0) 255 else 0;
            rgba[entry * 4 + 1] = if (entry & 2 != 0) 255 else 0;
            rgba[entry * 4 + 2] = if (entry & 4 != 0) 255 else 0;
            rgba[entry * 4 + 3] = 255;
        }
        return create(device, queue, 2, &rgba);
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    pub fn deinit(self: *LutTexture) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

/// A single-format, single-mip 2D texture + view: the HDR intermediate and
/// each bloom mip. Sampled (`TextureBinding`) and rendered into
/// (`RenderAttachment`); never copied to a CPU buffer.
pub const Surface = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    /// A sampleable intermediate for a full-screen pass.
    pub fn create(device: wgpu.WGPUDevice, width: u32, height: u32, format: wgpu.WGPUTextureFormat, label: []const u8) Surface {
        const desc = wgpu.WGPUTextureDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        };
        const texture = wgpu.wgpuDeviceCreateTexture(device, &desc);
        const view = wgpu.wgpuTextureCreateView(texture, null);
        return .{ .texture = texture, .view = view, .width = width, .height = height };
    }

    /// ⚠ `wgpuTextureDestroy` frees the GPU allocation but does NOT drop the
    /// handle's reference — the `WGPUTexture` object itself stays alive
    /// forever without the matching `wgpuTextureRelease` (this is what every
    /// other texture in the engine does, `assets/texture.zig` included). A
    /// window drag resizes the HDR intermediate and four bloom mips per size
    /// step, so the missing release leaked five texture objects per pixel of
    /// drag; `post_pipeline_tests.zig` watches `wgpuGenerateReport`.
    pub fn deinit(self: *Surface) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }

    fn texelSize(self: Surface) [2]f32 {
        return .{
            1.0 / @as(f32, @floatFromInt(self.width)),
            1.0 / @as(f32, @floatFromInt(self.height)),
        };
    }
};

pub const PostPipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,

    // Pipelines, built once — none of them depend on the resizable surfaces.
    threshold_pipeline: wgpu.WGPURenderPipeline,
    downsample_pipeline: wgpu.WGPURenderPipeline,
    upsample_pipeline: wgpu.WGPURenderPipeline,
    composite_pipeline: wgpu.WGPURenderPipeline,
    /// FXAA 3.11 (docs/RENDERING.md → "Post-processing" → "FXAA"): reads the
    /// composite's output from `ldr` and writes the caller's target. Built the
    /// first frame FXAA is asked for (`ensureLdr`): a compile a web game's
    /// first seconds should not wait on unless it uses it.
    fxaa_pipeline: ?wgpu.WGPURenderPipeline = null,
    fxaa_bind_group_layout: wgpu.WGPUBindGroupLayout,
    fxaa_uniform_buffer: wgpu.WGPUBuffer,
    /// The final target's format — the composite's, and `ldr`'s.
    ldr_format: wgpu.WGPUTextureFormat,

    blur_bind_group_layout: wgpu.WGPUBindGroupLayout,
    composite_bind_group_layout: wgpu.WGPUBindGroupLayout,
    /// Clamp-to-edge, linear — shared by every bloom and composite sample so
    /// nothing bleeds around from the opposite edge of the image.
    sampler: wgpu.WGPUSampler,

    /// One `BlurUniforms` per bloom-chain pass, at `blur_slot_stride`-aligned
    /// offsets — see the file comment.
    blur_uniform_buffer: wgpu.WGPUBuffer,
    composite_uniform_buffer: wgpu.WGPUBuffer,
    /// The LUT bound when a frame grades with none (docs/RENDERING.md →
    /// "Stylized post"): the identity, so the layout is one layout.
    identity_lut: LutTexture,

    // Resized to match the final target; null until the first `ensureSize`.
    // `hdr` alone may be another size (`ensureSizes`).
    width: u32 = 0,
    height: u32 = 0,
    hdr: ?Surface = null,
    bloom_mips: [bloom_mip_count]?Surface = @splat(null),
    /// `hdr` → `bloom_mips[0]`.
    threshold_bg: wgpu.WGPUBindGroup = null,
    /// `bloom_mips[i]` → `bloom_mips[i + 1]`.
    downsample_bg: [bloom_mip_count - 1]wgpu.WGPUBindGroup = @splat(null),
    /// `bloom_mips[i + 1]` → `bloom_mips[i]` (additive).
    upsample_bg: [bloom_mip_count - 1]wgpu.WGPUBindGroup = @splat(null),
    /// Reads `hdr` and `bloom_mips[0]`, writes the caller's final target.
    composite_bg: wgpu.WGPUBindGroup = null,
    /// The composite's output while FXAA is on (the FXAA pass reads it), made
    /// the first frame FXAA is asked for at this size.
    ldr: ?Surface = null,
    /// Reads `ldr`.
    fxaa_bg: wgpu.WGPUBindGroup = null,
    /// How many times the sized resources above have actually been built:
    /// 0 before the first `ensureSize`, +1 on every real (re)creation, and
    /// unchanged when `ensureSize` is asked for the size it already holds.
    /// ⚠ This exists because handle identity proves nothing: wgpu is free to
    /// hand back the address of a texture object it has just released, so
    /// `new_texture != old_texture` is not a test that a new texture was made
    /// (it flaked in `post_pipeline_tests.zig`). Anything that caches a view
    /// across frames should key on this counter, not on the handle.
    generation: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, ldr_format: wgpu.WGPUTextureFormat) PostPipeline {
        const shader_src = @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/postprocess.wgsl");
        const shader = createShaderModule(device, "postprocess_shader", shader_src);
        defer pipeline_share.releaseShaderModule(shader);

        const blur_bind_group_layout = createBlurBindGroupLayout(device);
        const composite_bind_group_layout = createCompositeBindGroupLayout(device);

        const threshold_pipeline = createFullscreenPipeline(device, shader, blur_bind_group_layout, hdr_format, "fs_threshold", null);
        const downsample_pipeline = createFullscreenPipeline(device, shader, blur_bind_group_layout, hdr_format, "fs_downsample", null);
        const additive_blend = wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        };
        const upsample_pipeline = createFullscreenPipeline(device, shader, blur_bind_group_layout, hdr_format, "fs_upsample", &additive_blend);
        const composite_pipeline = createFullscreenPipeline(device, shader, composite_bind_group_layout, ldr_format, "fs_composite", null);

        const fxaa_bind_group_layout = createFxaaBindGroupLayout(device);
        const fxaa_uniform_buffer = createBuffer(device, "post_fxaa_uniforms", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(FxaaUniforms));

        const sampler = createClampSampler(device);
        const blur_uniform_buffer = createBuffer(device, "post_blur_uniforms", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, blur_slot_count * blur_slot_stride);
        const composite_uniform_buffer = createBuffer(device, "post_composite_uniforms", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(PostUniforms));

        return .{
            .device = device,
            .queue = queue,
            .threshold_pipeline = threshold_pipeline,
            .downsample_pipeline = downsample_pipeline,
            .upsample_pipeline = upsample_pipeline,
            .composite_pipeline = composite_pipeline,
            .fxaa_bind_group_layout = fxaa_bind_group_layout,
            .fxaa_uniform_buffer = fxaa_uniform_buffer,
            .ldr_format = ldr_format,
            .blur_bind_group_layout = blur_bind_group_layout,
            .composite_bind_group_layout = composite_bind_group_layout,
            .sampler = sampler,
            .blur_uniform_buffer = blur_uniform_buffer,
            .composite_uniform_buffer = composite_uniform_buffer,
            .identity_lut = LutTexture.identity(device, queue),
        };
    }

    pub fn deinit(self: *PostPipeline) void {
        self.releaseSizedResources();
        self.identity_lut.deinit();
        wgpu.wgpuBufferRelease(self.blur_uniform_buffer);
        wgpu.wgpuBufferRelease(self.composite_uniform_buffer);
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseBindGroupLayout(self.blur_bind_group_layout);
        pipeline_share.releaseBindGroupLayout(self.composite_bind_group_layout);
        pipeline_share.releaseRenderPipeline(self.threshold_pipeline);
        pipeline_share.releaseRenderPipeline(self.downsample_pipeline);
        pipeline_share.releaseRenderPipeline(self.upsample_pipeline);
        pipeline_share.releaseRenderPipeline(self.composite_pipeline);
        if (self.fxaa_pipeline) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        pipeline_share.releaseBindGroupLayout(self.fxaa_bind_group_layout);
        wgpu.wgpuBufferRelease(self.fxaa_uniform_buffer);
    }

    /// The view every draw this frame should render into instead of the
    /// final target, while post-processing is active. Valid only after
    /// `ensureSize`/`render` has run at least once at this size.
    pub fn hdrView(self: *const PostPipeline) wgpu.WGPUTextureView {
        return self.hdr.?.view;
    }

    /// (Re)create the HDR intermediate, the bloom mip chain and every bind
    /// group that references them, only when the requested size actually
    /// changed (or nothing exists yet). Called by `render`, and safe to call
    /// early (`WorldRenderer` does not — it only calls this indirectly).
    /// Bumps `generation` exactly on the frames it rebuilds, which is the only
    /// honest way to observe that from outside (see the field).
    pub fn ensureSize(self: *PostPipeline, width: u32, height: u32) void {
        self.ensureSizes(.native(width, height));
    }

    /// `ensureSize` for a scene drawn at another size than it is shown at
    /// (docs/RENDERING.md → "Render scale"): the HDR intermediate at the first,
    /// bloom and the rest at the second. Another drawn size alone keeps the
    /// bloom chain, so a scale that follows the frame rate costs one texture.
    pub fn ensureSizes(self: *PostPipeline, size: FrameSize) void {
        const width = size.shown_width;
        const height = size.shown_height;
        const same_target = self.hdr != null and self.width == width and self.height == height;
        if (same_target and self.hdr.?.width == size.width and self.hdr.?.height == size.height) return;
        self.generation +%= 1;
        if (same_target) {
            wgpu.wgpuBindGroupRelease(self.threshold_bg.?);
            wgpu.wgpuBindGroupRelease(self.composite_bg.?);
            self.hdr.?.deinit();
            self.hdr = Surface.create(self.device, size.width, size.height, hdr_format, "post_hdr");
            self.threshold_bg = self.createBlurBindGroup(self.hdr.?.view);
            self.composite_bg = self.createCompositeBindGroup(self.hdr.?.view, self.bloom_mips[0].?.view, self.identity_lut.view);
            return;
        }
        self.releaseSizedResources();
        self.width = width;
        self.height = height;
        self.hdr = Surface.create(self.device, size.width, size.height, hdr_format, "post_hdr");
        var mip_width = @max(width / 2, 1);
        var mip_height = @max(height / 2, 1);
        for (0..bloom_mip_count) |i| {
            self.bloom_mips[i] = Surface.create(self.device, mip_width, mip_height, hdr_format, "post_bloom_mip");
            mip_width = @max(mip_width / 2, 1);
            mip_height = @max(mip_height / 2, 1);
        }
        self.rebuildBindGroups();
    }

    /// Bind groups first, then the surfaces they bind — the same order
    /// `assets/cache.zig`'s `clear` documents. wgpu refcounts a view a bind
    /// group holds, so the reverse order does not crash, but it does leave
    /// live bind groups pointing at textures whose memory `wgpuTextureDestroy`
    /// has already released; using one then is a validation error rather than
    /// a clean "already released".
    fn releaseSizedResources(self: *PostPipeline) void {
        if (self.threshold_bg) |bg| wgpu.wgpuBindGroupRelease(bg);
        self.threshold_bg = null;
        for (&self.downsample_bg) |*bg| {
            if (bg.*) |handle| wgpu.wgpuBindGroupRelease(handle);
            bg.* = null;
        }
        for (&self.upsample_bg) |*bg| {
            if (bg.*) |handle| wgpu.wgpuBindGroupRelease(handle);
            bg.* = null;
        }
        if (self.composite_bg) |bg| wgpu.wgpuBindGroupRelease(bg);
        self.composite_bg = null;
        if (self.fxaa_bg) |bg| wgpu.wgpuBindGroupRelease(bg);
        self.fxaa_bg = null;
        if (self.ldr) |*surface| surface.deinit();
        self.ldr = null;
        if (self.hdr) |*surface| surface.deinit();
        self.hdr = null;
        for (&self.bloom_mips) |*slot| {
            if (slot.*) |*surface| surface.deinit();
            slot.* = null;
        }
    }

    fn rebuildBindGroups(self: *PostPipeline) void {
        const hdr = self.hdr.?;
        const mips = [bloom_mip_count]Surface{ self.bloom_mips[0].?, self.bloom_mips[1].?, self.bloom_mips[2].?, self.bloom_mips[3].? };
        self.threshold_bg = self.createBlurBindGroup(hdr.view);
        for (0..bloom_mip_count - 1) |i| {
            self.downsample_bg[i] = self.createBlurBindGroup(mips[i].view);
            self.upsample_bg[i] = self.createBlurBindGroup(mips[i + 1].view);
        }
        self.composite_bg = self.createCompositeBindGroup(hdr.view, mips[0].view, self.identity_lut.view);
    }

    fn createBlurBindGroup(self: *const PostPipeline, source_view: wgpu.WGPUTextureView) wgpu.WGPUBindGroup {
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.blur_uniform_buffer, .offset = 0, .size = @sizeOf(BlurUniforms), .sampler = null, .textureView = null },
            .{ .nextInChain = null, .binding = 1, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = source_view },
            .{ .nextInChain = null, .binding = 2, .buffer = null, .offset = 0, .size = 0, .sampler = self.sampler, .textureView = null },
        };
        const desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "post_blur_bg", .length = 12 },
            .layout = self.blur_bind_group_layout,
            .entryCount = entries.len,
            .entries = &entries,
        };
        return wgpu.wgpuDeviceCreateBindGroup(self.device, &desc);
    }

    fn createCompositeBindGroup(self: *const PostPipeline, hdr_view: wgpu.WGPUTextureView, bloom_view: wgpu.WGPUTextureView, lut_view: wgpu.WGPUTextureView) wgpu.WGPUBindGroup {
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.composite_uniform_buffer, .offset = 0, .size = @sizeOf(PostUniforms), .sampler = null, .textureView = null },
            .{ .nextInChain = null, .binding = 1, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = hdr_view },
            .{ .nextInChain = null, .binding = 2, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = bloom_view },
            .{ .nextInChain = null, .binding = 3, .buffer = null, .offset = 0, .size = 0, .sampler = self.sampler, .textureView = null },
            .{ .nextInChain = null, .binding = 4, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = lut_view },
        };
        const desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "post_composite_bg", .length = 17 },
            .layout = self.composite_bind_group_layout,
            .entryCount = entries.len,
            .entries = &entries,
        };
        return wgpu.wgpuDeviceCreateBindGroup(self.device, &desc);
    }

    /// Run the bloom chain (only while `params.bloom > 0`) and the composite
    /// pass, writing the final graded image into `target_view` — which must
    /// be `ldr_format` (the format `init` was built for). `width`/`height`
    /// must match `target_view`'s actual size (used to size/resize the HDR
    /// intermediate and to fill `PostUniforms.texel_size`).
    pub fn render(self: *PostPipeline, target_view: wgpu.WGPUTextureView, params: Params, width: u32, height: u32) void {
        self.ensureSize(width, height);
        self.renderFrom(target_view, params, width, height, self.hdr.?.view, null, null);
    }

    /// `render`, with bloom and the composite reading `source` instead of the
    /// HDR intermediate — the output of the screen-space effects
    /// (`gpu/post_effects.zig`) or of the upscaler, `width` by `height` and of
    /// the same format, or smaller when the composite itself enlarges it at
    /// minimum quality — and grading through
    /// `lut` when the frame has one (docs/RENDERING.md → "Stylized post"). For
    /// any other view than `hdrView()`, or with a LUT, the bind groups that
    /// read them are made for this frame and released after the submit.
    pub fn renderFrom(self: *PostPipeline, target_view: wgpu.WGPUTextureView, params: Params, width: u32, height: u32, source: wgpu.WGPUTextureView, lut: ?*const LutTexture, screen: ?@import("screen_shader.zig").Pass) void {
        if (self.hdr == null or self.width != width or self.height != height) self.ensureSize(width, height);
        const own_source = source == self.hdr.?.view;
        const threshold_bg = if (own_source) self.threshold_bg.? else self.createBlurBindGroup(source);
        defer if (!own_source) wgpu.wgpuBindGroupRelease(threshold_bg);
        const own_composite = own_source and lut == null;
        const lut_view = if (lut) |table| table.view else self.identity_lut.view;
        const composite_bg = if (own_composite) self.composite_bg.? else self.createCompositeBindGroup(source, self.bloom_mips[0].?.view, lut_view);
        defer if (!own_composite) wgpu.wgpuBindGroupRelease(composite_bg);
        // FXAA reads the composite's output, so the composite writes `ldr`
        // first; without it, straight into the target as always.
        if (params.fxaa) self.ensureLdr();
        const graded = if (params.fxaa) self.ldr.?.view else target_view;
        const composite_view = if (screen) |pass| pass.scratch else graded;
        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "postprocess", .length = 11 } };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &encoder_desc);

        if (params.bloom > 0) {
            self.uploadBlurUniforms(params.bloom_threshold);
            const mips = [bloom_mip_count]Surface{ self.bloom_mips[0].?, self.bloom_mips[1].?, self.bloom_mips[2].?, self.bloom_mips[3].? };
            runFullscreenPass(encoder, "bloom_threshold", self.threshold_pipeline, threshold_bg, mips[0].view, .clear, 0 * blur_slot_stride);
            runFullscreenPass(encoder, "bloom_down0", self.downsample_pipeline, self.downsample_bg[0].?, mips[1].view, .clear, 1 * blur_slot_stride);
            runFullscreenPass(encoder, "bloom_down1", self.downsample_pipeline, self.downsample_bg[1].?, mips[2].view, .clear, 2 * blur_slot_stride);
            runFullscreenPass(encoder, "bloom_down2", self.downsample_pipeline, self.downsample_bg[2].?, mips[3].view, .clear, 3 * blur_slot_stride);
            runFullscreenPass(encoder, "bloom_up2", self.upsample_pipeline, self.upsample_bg[2].?, mips[2].view, .load, 4 * blur_slot_stride);
            runFullscreenPass(encoder, "bloom_up1", self.upsample_pipeline, self.upsample_bg[1].?, mips[1].view, .load, 5 * blur_slot_stride);
            runFullscreenPass(encoder, "bloom_up0", self.upsample_pipeline, self.upsample_bg[0].?, mips[0].view, .load, 6 * blur_slot_stride);
        }

        var composite = params;
        if (screen != null) composite.film_grain = 0; // the screen pass adds it last
        self.uploadCompositeUniforms(composite, width, height, if (lut) |table| table.size else 0);
        {
            const color_attachment = wgpu.WGPURenderPassColorAttachment{
                .view = composite_view,
                .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
                .resolveTarget = null,
                .loadOp = wgpu.WGPULoadOp_Clear,
                .storeOp = wgpu.WGPUStoreOp_Store,
                .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
            };
            const desc = wgpu.WGPURenderPassDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "postprocess_composite", .length = 21 },
                .colorAttachmentCount = 1,
                .colorAttachments = &color_attachment,
                .depthStencilAttachment = null,
                .occlusionQuerySet = null,
                .timestampWrites = null,
            };
            const pass = passes.beginRender(encoder, &desc);
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.composite_pipeline);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, composite_bg, 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
            passes.endRender(pass);
        }

        if (screen) |pass| pass.draw(encoder, composite_view, graded);

        if (params.fxaa) {
            const defaults = fxaa_reference.Settings{};
            const uniforms = FxaaUniforms{
                .rcp_frame = .{ 1.0 / @as(f32, @floatFromInt(width)), 1.0 / @as(f32, @floatFromInt(height)), defaults.subpix, defaults.edge_threshold },
                .tuning = .{ defaults.edge_threshold_min, 0, 0, 0 },
            };
            wgpu.wgpuQueueWriteBuffer(self.queue, self.fxaa_uniform_buffer, 0, std.mem.asBytes(&uniforms), @sizeOf(FxaaUniforms));
            const color_attachment = wgpu.WGPURenderPassColorAttachment{
                .view = target_view,
                .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
                .resolveTarget = null,
                .loadOp = wgpu.WGPULoadOp_Clear,
                .storeOp = wgpu.WGPUStoreOp_Store,
                .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
            };
            const desc = wgpu.WGPURenderPassDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "postprocess_fxaa", .length = 16 },
                .colorAttachmentCount = 1,
                .colorAttachments = &color_attachment,
                .depthStencilAttachment = null,
                .occlusionQuerySet = null,
                .timestampWrites = null,
            };
            const pass = passes.beginRender(encoder, &desc);
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.fxaa_pipeline.?);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.fxaa_bg.?, 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
            passes.endRender(pass);
        }

        submit.submitEncoder(self.queue, encoder, "postprocess");
    }

    /// The FXAA pipeline built now rather than on the first frame that asks
    /// for it (`WorldRenderer.warmUp`); its sized input still waits for one.
    pub fn warmUp(self: *PostPipeline) void {
        if (self.fxaa_pipeline != null) return;
        const shader = createShaderModule(self.device, "fxaa_shader", @embedFile("../shaders/fxaa.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        self.fxaa_pipeline = createFullscreenPipelineWith(self.device, shader, &.{self.fxaa_bind_group_layout}, self.ldr_format, "vs_fxaa", "fs_fxaa", null);
    }

    /// The FXAA pass's input at the current size, and its bind group; kept
    /// until the size changes (released with the other sized resources).
    fn ensureLdr(self: *PostPipeline) void {
        self.warmUp();
        if (self.ldr != null) return;
        self.ldr = Surface.create(self.device, self.width, self.height, self.ldr_format, "post_ldr");
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.fxaa_uniform_buffer, .offset = 0, .size = @sizeOf(FxaaUniforms), .sampler = null, .textureView = null },
            .{ .nextInChain = null, .binding = 1, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = self.ldr.?.view },
            .{ .nextInChain = null, .binding = 2, .buffer = null, .offset = 0, .size = 0, .sampler = self.sampler, .textureView = null },
        };
        const desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "post_fxaa_bg", .length = 12 },
            .layout = self.fxaa_bind_group_layout,
            .entryCount = entries.len,
            .entries = &entries,
        };
        self.fxaa_bg = wgpu.wgpuDeviceCreateBindGroup(self.device, &desc);
    }

    /// One write covering every bloom-chain pass's own `BlurUniforms` (see
    /// the file comment on why this must be a single call before any pass in
    /// the chain is recorded).
    fn uploadBlurUniforms(self: *PostPipeline, threshold: f32) void {
        const picture = [2]f32{ 1.0 / @as(f32, @floatFromInt(self.width)), 1.0 / @as(f32, @floatFromInt(self.height)) };
        const mips = [bloom_mip_count]Surface{ self.bloom_mips[0].?, self.bloom_mips[1].?, self.bloom_mips[2].?, self.bloom_mips[3].? };
        var scratch: [blur_slot_count * blur_slot_stride]u8 = @splat(0);
        const slots = [blur_slot_count]BlurUniforms{
            .{ .params = .{ picture[0], picture[1], threshold, 0 } },
            .{ .params = .{ mips[0].texelSize()[0], mips[0].texelSize()[1], 0, 0 } },
            .{ .params = .{ mips[1].texelSize()[0], mips[1].texelSize()[1], 0, 0 } },
            .{ .params = .{ mips[2].texelSize()[0], mips[2].texelSize()[1], 0, 0 } },
            .{ .params = .{ mips[3].texelSize()[0], mips[3].texelSize()[1], 0, 0 } },
            .{ .params = .{ mips[2].texelSize()[0], mips[2].texelSize()[1], 0, 0 } },
            .{ .params = .{ mips[1].texelSize()[0], mips[1].texelSize()[1], 0, 0 } },
        };
        for (slots, 0..) |slot, i| {
            const bytes = std.mem.asBytes(&slot);
            @memcpy(scratch[i * blur_slot_stride ..][0..bytes.len], bytes);
        }
        wgpu.wgpuQueueWriteBuffer(self.queue, self.blur_uniform_buffer, 0, &scratch, scratch.len);
    }

    fn uploadCompositeUniforms(self: *PostPipeline, params: Params, width: u32, height: u32, lut_size: u32) void {
        const width_f: f32 = @floatFromInt(width);
        const height_f: f32 = @floatFromInt(height);
        // Sizes authored at 1080p, scaled with this target's height.
        const scale = height_f / 1080.0;
        const uniforms = PostUniforms{
            .params0 = .{ params.exposure, params.bloom, params.bloom_threshold, params.vignette },
            .params1 = .{ params.saturation, params.contrast, params.chromatic_aberration, params.film_grain },
            .params2 = .{ params.grain_time, @floatFromInt(@backingInt(params.tonemap)), if (params.fxaa) 1.0 else 0.0, if (params.smooth_bands) 1.0 else 0.0 },
            .color_tint = .{ params.color_tint[0], params.color_tint[1], params.color_tint[2], 1 },
            .texel_size = .{ 1.0 / width_f, 1.0 / height_f, width_f, height_f },
            .stylize0 = .{ params.pixelate * scale, params.posterize, params.dither, params.halftone },
            .stylize1 = .{ @max(params.halftone_size * scale, 2.0), params.crt, params.crt_curvature, params.speed_lines },
            .stylize2 = .{ if (params.impact) params.impact_share else 0.0, @floatFromInt(params.impact_style), if (lut_size > 0) params.lut_strength else 0.0, @floatFromInt(lut_size) },
        };
        const bytes = std.mem.asBytes(&uniforms);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.composite_uniform_buffer, 0, bytes.ptr, bytes.len);
    }
};

const LoadKind = enum { clear, load };

fn runFullscreenPass(
    encoder: wgpu.WGPUCommandEncoder,
    label: []const u8,
    pipeline: wgpu.WGPURenderPipeline,
    bind_group: wgpu.WGPUBindGroup,
    dest_view: wgpu.WGPUTextureView,
    load: LoadKind,
    dynamic_offset: u32,
) void {
    const color_attachment = wgpu.WGPURenderPassColorAttachment{
        .view = dest_view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        .loadOp = switch (load) {
            .clear => wgpu.WGPULoadOp_Clear,
            .load => wgpu.WGPULoadOp_Load,
        },
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    };
    const desc = wgpu.WGPURenderPassDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .colorAttachmentCount = 1,
        .colorAttachments = &color_attachment,
        .depthStencilAttachment = null,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    };
    const pass = passes.beginRender(encoder, &desc);
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    var offset = dynamic_offset;
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, bind_group, 1, &offset);
    wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    passes.endRender(pass);
}

fn createBlurBindGroupLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var uniform_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    uniform_entry.binding = 0;
    uniform_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    uniform_entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(true), .minBindingSize = @sizeOf(BlurUniforms) };

    // `rgba16float` is filterable in core WebGPU (unlike `rgba32float`, which
    // needs an extra feature), so this is `Float`/`Filtering` — a genuinely
    // linear-sampled bind group, not the placeholder `Unfilterable`/
    // `NonFiltering` pair a storage-style read would use.
    var texture_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    texture_entry.binding = 1;
    texture_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    texture_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };

    var sampler_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    sampler_entry.binding = 2;
    sampler_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    sampler_entry.sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };

    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{ uniform_entry, texture_entry, sampler_entry };
    const desc = wgpu.WGPUBindGroupLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "post_blur_bgl", .length = 13 },
        .entryCount = entries.len,
        .entries = &entries,
    };
    return pipeline_share.bindGroupLayout(device, &desc);
}

fn createCompositeBindGroupLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var uniform_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    uniform_entry.binding = 0;
    uniform_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    uniform_entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(PostUniforms) };

    var hdr_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    hdr_entry.binding = 1;
    hdr_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    hdr_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };

    var bloom_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    bloom_entry.binding = 2;
    bloom_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    bloom_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };

    var sampler_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    sampler_entry.binding = 3;
    sampler_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    sampler_entry.sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };

    // The colour grading LUT (docs/RENDERING.md → "Stylized post"): a 3D
    // texture, the identity when the frame has none.
    var lut_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    lut_entry.binding = 4;
    lut_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    lut_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_3D, .multisampled = @intFromBool(false) };

    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{ uniform_entry, hdr_entry, bloom_entry, sampler_entry, lut_entry };
    const desc = wgpu.WGPUBindGroupLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "post_composite_bgl", .length = 18 },
        .entryCount = entries.len,
        .entries = &entries,
    };
    return pipeline_share.bindGroupLayout(device, &desc);
}

fn createFxaaBindGroupLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var uniform_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    uniform_entry.binding = 0;
    uniform_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    uniform_entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(FxaaUniforms) };

    var texture_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    texture_entry.binding = 1;
    texture_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    texture_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };

    var sampler_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    sampler_entry.binding = 2;
    sampler_entry.visibility = wgpu.WGPUShaderStage_Fragment;
    sampler_entry.sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };

    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{ uniform_entry, texture_entry, sampler_entry };
    const desc = wgpu.WGPUBindGroupLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "post_fxaa_bgl", .length = 13 },
        .entryCount = entries.len,
        .entries = &entries,
    };
    return pipeline_share.bindGroupLayout(device, &desc);
}

fn createFullscreenPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    bind_group_layout: wgpu.WGPUBindGroupLayout,
    color_format: wgpu.WGPUTextureFormat,
    fragment_entry: []const u8,
    blend: ?*const wgpu.WGPUBlendState,
) wgpu.WGPURenderPipeline {
    return createFullscreenPipelineWith(device, shader, &.{bind_group_layout}, color_format, "vs_main", fragment_entry, blend);
}

/// A full-screen-triangle pipeline with a named vertex entry point too.
pub fn createFullscreenPipelineWith(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    bind_group_layouts: []const wgpu.WGPUBindGroupLayout,
    color_format: wgpu.WGPUTextureFormat,
    vertex_entry: []const u8,
    fragment_entry: []const u8,
    blend: ?*const wgpu.WGPUBlendState,
) wgpu.WGPURenderPipeline {
    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "post_pl", .length = 7 },
        .bindGroupLayoutCount = bind_group_layouts.len,
        .bindGroupLayouts = bind_group_layouts.ptr,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = color_format,
        .blend = blend,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };

    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "postprocess", .length = 11 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = vertex_entry.ptr, .length = vertex_entry.len },
            .constantCount = 0,
            .constants = null,
            .bufferCount = 0,
            .buffers = null,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    };
    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// Compile the WGSL of a full-screen pass.
pub fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = wgpu.WGPUStringView{ .data = source.ptr, .length = source.len },
    };
    const desc = wgpu.WGPUShaderModuleDescriptor{
        .nextInChain = @ptrCast(&wgsl),
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
    };
    return pipeline_share.shaderModule(device, &desc);
}

/// Allocate a buffer for a post effect.
pub fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = usage,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

fn createClampSampler(device: wgpu.WGPUDevice) wgpu.WGPUSampler {
    const desc = wgpu.WGPUSamplerDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "post_sampler", .length = 12 },
        .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
        .magFilter = wgpu.WGPUFilterMode_Linear,
        .minFilter = wgpu.WGPUFilterMode_Linear,
        .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
        .lodMinClamp = 0.0,
        .lodMaxClamp = 1.0,
        .compare = wgpu.WGPUCompareFunction_Undefined,
        .maxAnisotropy = 1,
    };
    return wgpu.wgpuDeviceCreateSampler(device, &desc);
}

test {
    _ = @import("post_pipeline_tests.zig");
    // FXAA against the reference FXAA 3.11 (docs/RENDERING.md -> "Post-processing").
    _ = @import("fxaa_reference.zig");
    _ = @import("post_fxaa_render_tests.zig");
    // The screen-space effects on a device (docs/RENDERING.md -> "Screen-space effects").
    _ = @import("ssao_render_tests.zig");
    _ = @import("post_reflections_render_tests.zig");
    _ = @import("dof_render_tests.zig");
    _ = @import("motion_blur_render_tests.zig");
    _ = @import("taa_render_tests.zig");
    _ = @import("taa_jitter.zig");
    _ = @import("render_scale.zig");
    _ = @import("render_scale_render_tests.zig");
    _ = @import("render_scale_frame_render_tests.zig");
    _ = @import("render_scale_surface_render_tests.zig");
}
