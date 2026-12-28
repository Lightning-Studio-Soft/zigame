//! The screen-space effects that run between the scene and the composite
//! (docs/RENDERING.md → "Screen-space effects"): ambient occlusion, temporal
//! anti-aliasing, motion blur and depth of field, from the depth buffer and
//! the motion vectors. Each is a full-screen pass over the HDR (linear) image that
//! reads the main pass's depth; `run` chains the ones a frame asks for through
//! two scratch surfaces and hands back the view the composite should read.
//!
//! Nothing is allocated until a frame asks for an effect, and a frame that
//! asks for none never calls `run` — the composite reads the scene's own HDR
//! intermediate exactly as before.
//!
//! **Bind groups are made per frame** and released after the submit: the
//! inputs are other objects' views (the depth buffer is recreated on every
//! resize, the HDR intermediate too), and wgpu can hand a new view back at a
//! released one's address (docs/RENDERING.md → "Traps"), so caching them by
//! pointer would eventually bind a destroyed texture. Five small bind groups
//! a frame is nothing next to the passes themselves.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const forward_pipeline = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const post_pipeline = @import("post_pipeline.zig");
const Over = @import("forward_pipeline.zig").Over;

const Mat = math.Mat;

/// The effects' one uniform: `shaders/post_effects.wgsl`'s `EffectsUniforms`.
pub const EffectsUniforms = extern struct {
    inv_proj: [16]f32,
    proj: [16]f32,
    reproject: [16]f32,
    texel: [4]f32,
    ssao: [4]f32,
    dof: [4]f32,
    motion: [4]f32,
    flags: [4]f32,
    /// Edge lines (docs/RENDERING.md → "Stylized post"): .x strength, .y
    /// thickness in this target's pixels, .z the relative depth step that is
    /// an edge, .w the normal cosine below which two neighbours are an edge.
    edges: [4]f32,
    /// .rgb the edge lines' colour.
    edge_color: [4]f32,
    /// .x the Kuwahara radius in this target's pixels.
    paint: [4]f32,
    /// God rays: .xy the sun's position in uv, .z strength, .w decay per sample.
    sun: [4]f32,
    /// .rgb the sun's colour × intensity, .w 1 when the sun is in front of the camera.
    sun_color: [4]f32,
    /// .xy the depth's pixels in one of the picture's: 1, unless the picture
    /// was made larger than its scene was drawn (`Inputs.drawn`).
    under: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(EffectsUniforms) == 368);
    }
};

/// The god rays' sun as `run` wants it: where it is on screen and its colour.
pub const Sun = struct {
    /// The sun's position in uv (0..1 from the top left); may lie outside.
    uv: [2]f32,
    /// Colour × intensity (linear).
    color: [3]f32,
};

/// What one frame's effects read.
pub const Inputs = struct {
    /// The scene, linear HDR (`post_pipeline.hdr_format`).
    scene: wgpu.WGPUTextureView,
    /// The main pass's depth (`Depth32Float`, sampled with `textureLoad`).
    depth: wgpu.WGPUTextureView,
    /// Motion vectors (`gpu/velocity_pass.zig`), when the frame drew them.
    velocity: ?wgpu.WGPUTextureView = null,
    /// The project has a `rendering.resolution` block, so `velocity` is
    /// `gpu/velocity_pass.zig`'s; without one it is `gpu/mesh_velocity.zig`'s,
    /// and the passes that read it are 1.0's to the last bit.
    follows_all: bool = false,
    /// Where a layer without a surface changed (`gpu/layer_change.zig`), on a
    /// frame that has one.
    layers: ?wgpu.WGPUTextureView = null,
    width: u32,
    height: u32,
    /// The size of the depth and the motion vectors, when it is not the
    /// picture's. Motion blur alone reads them at another size.
    drawn: ?[2]u32 = null,
    params: post_pipeline.Params,
    /// The camera's projection this frame (unjittered).
    projection: Mat,
    /// This frame's clip space to the last frame's for a point that stood
    /// still (the camera's own motion); identity on a first frame.
    reproject: Mat = math.identity(),
    /// The renderer's frame counter and the world's identity: TAA's history
    /// is only good for the very next frame of the same world.
    frame: u64 = 0,
    world: u64 = 0,
    /// The sun for god rays, when there is a directional light in front of
    /// the camera; null draws no rays.
    sun: ?Sun = null,
    /// What is drawn once `taa` has smoothed the picture, and never gets into the
    /// next frame's history. Without `taa` it is in `scene`.
    over: ?Over = null,
};

/// An edge is a depth step past this share of the depth, or two normals
/// whose cosine is under `edge_normal_cosine`.
const edge_depth_step: f32 = 0.04;
const edge_normal_cosine: f32 = 0.8;

/// The painterly filter's largest radius in pixels, `PAINT_MARGIN` in
/// `post_effects.wgsl`.
const paint_margin = 8;

/// The painterly filter's radius in this picture's pixels: authored at 1080
/// tall, whole, and 0 where it would be less than half a pixel.
fn paintRadius(params: post_pipeline.Params, height: u32) f32 {
    const scaled = params.painterly * @as(f32, @floatFromInt(height)) / 1080.0;
    return @min(@round(scaled), paint_margin);
}

/// How many samples a god ray walks toward the sun.
pub const god_ray_samples: u32 = 48;

/// TAA's weight of the current frame in the blend: about a tenth, the usual
/// balance between how fast the history follows and how much it smooths.
const taa_current_weight: f32 = 0.1;

/// SSAO's depth bias, in metres: a sample must be this far behind the depth
/// buffer's surface to count, so a flat surface does not hide itself.
const ssao_bias: f32 = 0.025;

/// Depth of field's largest blur radius at `depth_of_field = 1`, in pixels of
/// a 1080-pixel-tall image (scaled with the image, so it looks the same at
/// every size).
const dof_radius_at_1080: f32 = 16.0;

/// What the half-size occlusion is kept in: how open a pixel is, and how far
/// away. Filterable, which the shader's gathers need.
const ao_format = wgpu.WGPUTextureFormat_RG16Float;

/// What SSAO reads its samples' distances from. A half float is centimetres
/// out at 40 m, as much as `ssao_bias` allows.
const distance_format = wgpu.WGPUTextureFormat_R32Float;

/// What the fastest motion around each block of pixels is kept in.
const streak_format = wgpu.WGPUTextureFormat_RG16Float;

/// How many pixels square a block is: `MOTION_BLOCK` in the shader.
const motion_block = 8;

/// One sized, sampled, renderable 2D texture.
const Surface = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,

    fn create(device: wgpu.WGPUDevice, width: u32, height: u32, format: wgpu.WGPUTextureFormat, name: []const u8) Surface {
        const desc = wgpu.WGPUTextureDescriptor{
            .nextInChain = null,
            .label = label(name),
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
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn deinit(self: *Surface) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

pub const PostEffects = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    sampler: wgpu.WGPUSampler,
    uniform_buffer: wgpu.WGPUBuffer,
    distances_pipeline: wgpu.WGPURenderPipeline,
    ssao_pipeline: wgpu.WGPURenderPipeline,
    ssao_apply_pipeline: wgpu.WGPURenderPipeline,
    dof_half_pipeline: wgpu.WGPURenderPipeline,
    dof_pipeline: wgpu.WGPURenderPipeline,
    dof_apply_pipeline: wgpu.WGPURenderPipeline,
    motion_fastest_pipeline: wgpu.WGPURenderPipeline,
    /// The passes that read motion vectors: 1.0's, and those of a project with
    /// a `rendering.resolution` block (`Inputs.follows_all`), each made for the
    /// first frame of its kind.
    moving: [2]?MovingPasses = .{ null, null },
    /// The stylized passes (docs/RENDERING.md → "Stylized post").
    edges_pipeline: wgpu.WGPURenderPipeline,
    paint_rows_pipeline: wgpu.WGPURenderPipeline,
    paint_windows_pipeline: wgpu.WGPURenderPipeline,
    paint_pipeline: wgpu.WGPURenderPipeline,
    god_rays_pipeline: wgpu.WGPURenderPipeline,
    /// Bound to the texture slots a pass does not read.
    placeholder: Surface,

    width: u32 = 0,
    height: u32 = 0,
    /// Ping-pong HDR outputs, made on first use at this size.
    scratch: [2]?Surface = .{ null, null },
    /// The painterly filter's rows and windows, made on first use at this
    /// size and the margin their windows start in.
    paint: [2]?Surface = .{ null, null },
    /// SSAO's distances and its occlusion, at half this size, made on first use.
    distances: ?Surface = null,
    ao: ?Surface = null,
    /// Depth of field's picture at half this size, sharp and then blurred.
    half: [2]?Surface = .{ null, null },
    /// Motion blur's motion of each block of pixels, and the fastest near it.
    streaks: [2]?Surface = .{ null, null },
    /// TAA's history, ping-ponged: this frame writes one and reads the other.
    history: [2]?Surface = .{ null, null },
    /// Which of `history` the last TAA frame wrote.
    history_written: usize = 0,
    /// The frame and world that write was for (`Inputs.frame`/`world`).
    history_frame: u64 = 0,
    history_world: u64 = 0,
    /// Whether `history` holds anything at this size.
    history_ready: bool = false,
    /// Bumped on every real (re)creation of the sized surfaces.
    generation: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) PostEffects {
        const shader = createShaderModule(device, "post_effects", @embedFile("../shaders/fur_velocity_tag.wgsl") ++ @embedFile("../shaders/post_effects.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        const layout = createLayout(device);
        return .{
            .device = device,
            .queue = queue,
            .layout = layout,
            .sampler = createSampler(device),
            .uniform_buffer = createBuffer(device, "post_effects_uniforms", @sizeOf(EffectsUniforms)),
            .distances_pipeline = createPass(device, shader, layout, distance_format, "fs_distances"),
            .ssao_pipeline = createPass(device, shader, layout, ao_format, "fs_ssao"),
            .ssao_apply_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_ssao_apply"),
            .dof_half_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_dof_half"),
            .dof_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_dof"),
            .dof_apply_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_dof_apply"),
            .motion_fastest_pipeline = createPass(device, shader, layout, streak_format, "fs_motion_fastest"),
            .edges_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_edges"),
            .paint_rows_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_paint_rows"),
            .paint_windows_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_paint_windows"),
            .paint_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_paint"),
            .god_rays_pipeline = createPass(device, shader, layout, post_pipeline.hdr_format, "fs_god_rays"),
            .placeholder = Surface.create(device, 1, 1, post_pipeline.hdr_format, "post_effects_placeholder"),
        };
    }

    pub fn deinit(self: *PostEffects) void {
        self.releaseSized();
        self.placeholder.deinit();
        pipeline_share.releaseRenderPipeline(self.distances_pipeline);
        pipeline_share.releaseRenderPipeline(self.ssao_pipeline);
        pipeline_share.releaseRenderPipeline(self.ssao_apply_pipeline);
        pipeline_share.releaseRenderPipeline(self.dof_half_pipeline);
        pipeline_share.releaseRenderPipeline(self.dof_pipeline);
        pipeline_share.releaseRenderPipeline(self.dof_apply_pipeline);
        pipeline_share.releaseRenderPipeline(self.motion_fastest_pipeline);
        for (self.moving) |passes_made| if (passes_made) |made| made.release();
        pipeline_share.releaseRenderPipeline(self.edges_pipeline);
        pipeline_share.releaseRenderPipeline(self.paint_rows_pipeline);
        pipeline_share.releaseRenderPipeline(self.paint_windows_pipeline);
        pipeline_share.releaseRenderPipeline(self.paint_pipeline);
        pipeline_share.releaseRenderPipeline(self.god_rays_pipeline);
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseBindGroupLayout(self.layout);
    }

    /// The passes that read motion vectors, for a project with or without a
    /// `rendering.resolution` block. `run` makes them; public so a test can
    /// compile both (`d3d12_fxc_pipelines_tests.zig`).
    pub fn movingPasses(self: *PostEffects, follows_all: bool) MovingPasses {
        const slot = &self.moving[@intFromBool(follows_all)];
        if (slot.* == null) slot.* = MovingPasses.create(self.device, self.layout, follows_all);
        return slot.*.?;
    }

    /// Give back what is as large as a picture; the next frame has no past.
    pub fn releaseSized(self: *PostEffects) void {
        for ([_]*?Surface{
            &self.scratch[0], &self.scratch[1],
            &self.paint[0],   &self.paint[1],
            &self.distances,  &self.ao,
            &self.half[0],    &self.half[1],
            &self.streaks[0], &self.streaks[1],
            &self.history[0], &self.history[1],
        }) |slot| {
            if (slot.*) |*surface| surface.deinit();
            slot.* = null;
        }
        self.history_ready = false;
        self.width = 0;
        self.height = 0;
    }

    fn historyView(self: *PostEffects, index: usize) wgpu.WGPUTextureView {
        if (self.history[index] == null) self.history[index] = Surface.create(self.device, self.width, self.height, post_pipeline.hdr_format, "post_effects_history");
        return self.history[index].?.view;
    }

    fn ensureSize(self: *PostEffects, width: u32, height: u32) void {
        if (width == self.width and height == self.height) return;
        self.releaseSized();
        self.width = width;
        self.height = height;
        self.generation +%= 1;
    }

    fn scratchView(self: *PostEffects, index: usize) wgpu.WGPUTextureView {
        if (self.scratch[index] == null) self.scratch[index] = Surface.create(self.device, self.width, self.height, post_pipeline.hdr_format, "post_effects_scratch");
        return self.scratch[index].?.view;
    }

    fn paintView(self: *PostEffects, index: usize) wgpu.WGPUTextureView {
        // The rows are as many as the picture's; the windows start above it.
        const margins = [2]u32{ 0, paint_margin };
        if (self.paint[index] == null) self.paint[index] = Surface.create(self.device, self.width + paint_margin, self.height + margins[index], post_pipeline.hdr_format, "post_effects_paint");
        return self.paint[index].?.view;
    }

    /// The surface in `slot`, a texel for every `share` by `share` pixels.
    fn smallView(self: *PostEffects, slot: *?Surface, share: u32, format: wgpu.WGPUTextureFormat) wgpu.WGPUTextureView {
        if (slot.* == null) slot.* = Surface.create(self.device, (self.width + share - 1) / share, (self.height + share - 1) / share, format, "post_effects_small");
        return slot.*.?.view;
    }

    /// Run every effect `inputs.params` asks for, in order, and return the
    /// view the composite should read: `inputs.scene` itself when none runs.
    pub fn run(self: *PostEffects, inputs: Inputs) wgpu.WGPUTextureView {
        const params = inputs.params;
        if (!params.wantsEffects()) return inputs.scene;
        self.ensureSize(inputs.width, inputs.height);
        const moving = self.movingPasses(inputs.follows_all);
        // Last frame's history is only this frame's past if nothing came
        // between (`ensureSize` drops it on a resize).
        const history_valid = params.taa and self.history_ready and self.history_frame +% 1 == inputs.frame and self.history_world == inputs.world;
        self.uploadUniforms(inputs, history_valid);

        var encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("post_effects") });
        var groups: BindGroups = .{};
        var source = inputs.scene;
        var next_scratch: usize = 0;

        if (params.ssao > 0) {
            const distances = self.smallView(&self.distances, 2, distance_format);
            const ao = self.smallView(&self.ao, 2, ao_format);
            self.pass(encoder, &groups, "ssao", self.distances_pipeline, distances, .{ .source = source, .depth = inputs.depth });
            self.pass(encoder, &groups, "ssao", self.ssao_pipeline, ao, .{ .source = source, .depth = inputs.depth, .exact = distances });
            const out = self.scratchView(next_scratch);
            self.pass(encoder, &groups, "ssao_apply", self.ssao_apply_pipeline, out, .{ .source = source, .depth = inputs.depth, .aux = ao });
            source = out;
            next_scratch = 1 - next_scratch;
        }

        if (params.taa) {
            // Read the last frame's history (when it is the last frame's, of
            // this world, at this size), write the other one; the effects
            // after this read the result, and the next frame reads it back.
            const read = self.history_written;
            const write = 1 - read;
            const out = self.historyView(write);
            const from = Bindings{ .source = source, .depth = inputs.depth, .aux = if (self.history_ready) self.historyView(read) else null, .exact = inputs.velocity, .layers = inputs.layers };
            self.pass(encoder, &groups, "taa", moving.taa, out, from);
            self.history_written = write;
            self.history_frame = inputs.frame;
            self.history_world = inputs.world;
            self.history_ready = true;
            source = out;
            if (inputs.over) |over| {
                // The same once more, in a picture of this frame alone: in the
                // history it would leave a trace.
                const alone = self.scratchView(next_scratch);
                self.pass(encoder, &groups, "taa", moving.taa, alone, from);
                submit.submitEncoder(self.queue, encoder, "post_effects");
                over.draw(over.context, alone);
                encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("post_effects") });
                source = alone;
                next_scratch = 1 - next_scratch;
            }
        }

        if (params.motion_blur > 0) {
            const out = self.scratchView(next_scratch);
            const blocks = self.smallView(&self.streaks[0], motion_block, streak_format);
            const fastest = self.smallView(&self.streaks[1], motion_block, streak_format);
            self.pass(encoder, &groups, "motion_search", moving.blocks, blocks, .{ .source = source, .depth = inputs.depth, .exact = inputs.velocity });
            self.pass(encoder, &groups, "motion_search", self.motion_fastest_pipeline, fastest, .{ .source = source, .depth = inputs.depth, .aux = blocks });
            self.pass(encoder, &groups, "motion_blur", moving.blur, out, .{ .source = source, .depth = inputs.depth, .aux = fastest, .exact = inputs.velocity });
            source = out;
            next_scratch = 1 - next_scratch;
        }

        if (params.depth_of_field > 0) {
            const out = self.scratchView(next_scratch);
            const sharp = self.smallView(&self.half[0], 2, post_pipeline.hdr_format);
            const blurred = self.smallView(&self.half[1], 2, post_pipeline.hdr_format);
            self.pass(encoder, &groups, "depth_of_field", self.dof_half_pipeline, sharp, .{ .source = source, .depth = inputs.depth });
            self.pass(encoder, &groups, "depth_of_field", self.dof_pipeline, blurred, .{ .source = sharp, .depth = inputs.depth });
            self.pass(encoder, &groups, "depth_of_field_apply", self.dof_apply_pipeline, out, .{ .source = source, .depth = inputs.depth, .aux = blurred });
            source = out;
            next_scratch = 1 - next_scratch;
        }

        // The stylized passes (docs/RENDERING.md → "Stylized post"): the
        // paint first (the lines stay crisp over it), then the edge lines,
        // then the god rays over everything.
        if (paintRadius(params, inputs.height) > 0) {
            const out = self.scratchView(next_scratch);
            const rows = self.paintView(0);
            const windows = self.paintView(1);
            self.pass(encoder, &groups, "painterly", self.paint_rows_pipeline, rows, .{ .source = source, .depth = inputs.depth });
            self.pass(encoder, &groups, "painterly", self.paint_windows_pipeline, windows, .{ .source = source, .depth = inputs.depth, .aux = rows });
            self.pass(encoder, &groups, "painterly", self.paint_pipeline, out, .{ .source = source, .depth = inputs.depth, .aux = windows });
            source = out;
            next_scratch = 1 - next_scratch;
        }
        if (params.edges > 0) {
            const out = self.scratchView(next_scratch);
            self.pass(encoder, &groups, "edges", self.edges_pipeline, out, .{ .source = source, .depth = inputs.depth });
            source = out;
            next_scratch = 1 - next_scratch;
        }
        if (params.god_rays > 0 and inputs.sun != null) {
            const out = self.scratchView(next_scratch);
            self.pass(encoder, &groups, "god_rays", self.god_rays_pipeline, out, .{ .source = source, .depth = inputs.depth });
            source = out;
            next_scratch = 1 - next_scratch;
        }

        submit.submitEncoder(self.queue, encoder, "post_effects");
        groups.release();
        return source;
    }

    fn uploadUniforms(self: *PostEffects, inputs: Inputs, history_valid: bool) void {
        const width: f32 = @floatFromInt(inputs.width);
        const height: f32 = @floatFromInt(inputs.height);
        const uniforms = EffectsUniforms{
            .inv_proj = math.matToColMajor(zm.inverse(inputs.projection)),
            .proj = math.matToColMajor(inputs.projection),
            .reproject = math.matToColMajor(inputs.reproject),
            .texel = .{ 1.0 / width, 1.0 / height, width, height },
            .ssao = .{ inputs.params.ssao, inputs.params.ssao_radius, ssao_bias, 0 },
            // The largest blur radius, in this image's pixels.
            .dof = .{ inputs.params.depth_of_field * dof_radius_at_1080 * height / 1080.0, inputs.params.focus_distance, inputs.params.focus_range, 0 },
            .motion = .{ inputs.params.motion_blur, taa_current_weight, 0, 0 },
            .flags = .{ if (history_valid) 1 else 0, if (inputs.velocity != null) 1 else 0, @floatFromInt(inputs.frame % 1024), if (inputs.layers != null) 1 else 0 },
            // Widths authored at 1080p, scaled with this target's height.
            .edges = .{ inputs.params.edges, @max(inputs.params.edge_thickness * height / 1080.0, 1.0), edge_depth_step, edge_normal_cosine },
            .edge_color = .{ inputs.params.edge_color[0], inputs.params.edge_color[1], inputs.params.edge_color[2], 0 },
            .paint = .{ paintRadius(inputs.params, inputs.height), 0, 0, 0 },
            .sun = .{
                if (inputs.sun) |sun| sun.uv[0] else 0.5,
                if (inputs.sun) |sun| sun.uv[1] else 0.5,
                inputs.params.god_rays,
                std.math.clamp(inputs.params.god_rays_density, 0.5, 1.0),
            },
            .sun_color = .{
                if (inputs.sun) |sun| sun.color[0] else 0,
                if (inputs.sun) |sun| sun.color[1] else 0,
                if (inputs.sun) |sun| sun.color[2] else 0,
                if (inputs.sun != null) 1 else 0,
            },
            .under = if (inputs.drawn) |drawn| .{ @as(f32, @floatFromInt(drawn[0])) / width, @as(f32, @floatFromInt(drawn[1])) / height, 0, 0 } else .{ 1, 1, 0, 0 },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniform_buffer, 0, std.mem.asBytes(&uniforms), @sizeOf(EffectsUniforms));
    }

    const Bindings = struct {
        source: wgpu.WGPUTextureView,
        depth: wgpu.WGPUTextureView,
        aux: ?wgpu.WGPUTextureView = null,
        /// Only ever read texel by texel, so it need not be filterable: the
        /// motion vectors, or SSAO's distances.
        exact: ?wgpu.WGPUTextureView = null,
        /// Where a layer without a surface changed.
        layers: ?wgpu.WGPUTextureView = null,
    };

    /// One full-screen pass of `pipeline` into `target`.
    fn pass(self: *PostEffects, encoder: wgpu.WGPUCommandEncoder, groups: *BindGroups, name: []const u8, pipeline: wgpu.WGPURenderPipeline, target: wgpu.WGPUTextureView, bindings: Bindings) void {
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.uniform_buffer, .offset = 0, .size = @sizeOf(EffectsUniforms), .sampler = null, .textureView = null },
            .{ .nextInChain = null, .binding = 1, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = bindings.source },
            .{ .nextInChain = null, .binding = 2, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = bindings.depth },
            .{ .nextInChain = null, .binding = 3, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = bindings.aux orelse self.placeholder.view },
            .{ .nextInChain = null, .binding = 4, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = bindings.exact orelse self.placeholder.view },
            .{ .nextInChain = null, .binding = 5, .buffer = null, .offset = 0, .size = 0, .sampler = self.sampler, .textureView = null },
            .{ .nextInChain = null, .binding = 6, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = bindings.layers orelse self.placeholder.view },
        };
        const group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{
            .nextInChain = null,
            .label = label("post_effects_bg"),
            .layout = self.layout,
            .entryCount = entries.len,
            .entries = &entries,
        });
        groups.add(group);
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const render_pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = .{ .data = name.ptr, .length = name.len },
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(render_pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(render_pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(render_pass, 3, 1, 0, 0);
        passes.endRender(render_pass);
    }
};

/// The frame's bind groups, released once its commands are submitted.
const BindGroups = struct {
    list: [18]wgpu.WGPUBindGroup = undefined,
    count: usize = 0,

    fn add(self: *BindGroups, group: wgpu.WGPUBindGroup) void {
        std.debug.assert(self.count < self.list.len);
        self.list[self.count] = group;
        self.count += 1;
    }

    fn release(self: *BindGroups) void {
        for (self.list[0..self.count]) |group| wgpu.wgpuBindGroupRelease(group);
        self.count = 0;
    }
};

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var entries: [7]wgpu.WGPUBindGroupLayoutEntry = undefined;
    for (&entries, 0..) |*entry, index| {
        entry.* = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        entry.binding = @intCast(index);
        entry.visibility = wgpu.WGPUShaderStage_Fragment;
    }
    entries[0].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(EffectsUniforms) };
    const float_texture = wgpu.WGPUTextureBindingLayout{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
    entries[1].texture = float_texture;
    entries[2].texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
    entries[3].texture = float_texture;
    entries[4].texture = float_texture;
    entries[4].texture.sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat;
    entries[5].sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };
    entries[6].texture = float_texture;
    return pipeline_share.bindGroupLayout(device, &.{
        .nextInChain = null,
        .label = label("post_effects_bgl"),
        .entryCount = entries.len,
        .entries = &entries,
    });
}

/// The passes that read motion vectors, made for one of the two ways these are
/// drawn (`FOLLOWS_ALL` in `post_effects.wgsl`).
const MovingPasses = struct {
    blocks: wgpu.WGPURenderPipeline,
    blur: wgpu.WGPURenderPipeline,
    taa: wgpu.WGPURenderPipeline,

    fn create(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout, follows_all: bool) MovingPasses {
        const shader = createShaderModule(device, "post_effects", @embedFile("../shaders/fur_velocity_tag.wgsl") ++ @embedFile("../shaders/post_effects.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        const constants = [_]wgpu.WGPUConstantEntry{forward_pipeline.constantEntry("FOLLOWS_ALL", follows_all)};
        return .{
            .blocks = createPassWith(device, shader, layout, streak_format, "fs_motion_blocks", &constants),
            .blur = createPassWith(device, shader, layout, post_pipeline.hdr_format, "fs_motion_blur", &constants),
            .taa = createPassWith(device, shader, layout, post_pipeline.hdr_format, "fs_taa", &constants),
        };
    }

    fn release(self: MovingPasses) void {
        for ([_]wgpu.WGPURenderPipeline{ self.blocks, self.blur, self.taa }) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
    }
};

fn createPass(device: wgpu.WGPUDevice, shader: wgpu.WGPUShaderModule, layout: wgpu.WGPUBindGroupLayout, format: wgpu.WGPUTextureFormat, fragment_entry: []const u8) wgpu.WGPURenderPipeline {
    return createPassWith(device, shader, layout, format, fragment_entry, &.{});
}

/// `createPass` with the shader's `override` constants set. Naming one the
/// entry point does not use is allowed.
fn createPassWith(device: wgpu.WGPUDevice, shader: wgpu.WGPUShaderModule, layout: wgpu.WGPUBindGroupLayout, format: wgpu.WGPUTextureFormat, fragment_entry: []const u8, constants: []const wgpu.WGPUConstantEntry) wgpu.WGPURenderPipeline {
    const layouts = [_]wgpu.WGPUBindGroupLayout{layout};
    const pipeline_layout = pipeline_share.pipelineLayout(device, &.{
        .nextInChain = null,
        .label = label("post_effects_pl"),
        .bindGroupLayoutCount = layouts.len,
        .bindGroupLayouts = &layouts,
    });
    defer pipeline_share.releasePipelineLayout(pipeline_layout);
    const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("post_effect"),
        .layout = pipeline_layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label("vs_fx"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label(fragment_entry), .constantCount = constants.len, .constants = constants.ptr, .targetCount = 1, .targets = &target },
    });
}

fn createShaderModule(device: wgpu.WGPUDevice, name: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
}

fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    });
}

fn createSampler(device: wgpu.WGPUDevice) wgpu.WGPUSampler {
    return wgpu.wgpuDeviceCreateSampler(device, &.{
        .nextInChain = null,
        .label = label("post_effects_sampler"),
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
    });
}

test {
    _ = @import("painterly_tests.zig");
}
