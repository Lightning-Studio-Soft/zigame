//! A camera's own full-screen pass. The pipeline belongs to the file, the
//! inputs to this frame. Only a camera with a working shader needs a surface.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const shader_check = @import("../project/shader_check.zig");
const world_camera = @import("world_camera.zig");
const World = @import("../ecs/world.zig").World;
const PostProcess = @import("../components/post_process.zig").PostProcess;
const Stage = @FieldType(PostProcess, "shader_stage");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const forward = @import("forward_pipeline.zig");
const post = @import("post_pipeline.zig");
const custom_module = @import("custom_module.zig");
const picture_shader = @import("picture_shader.zig");
const share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const Allocator = std.mem.Allocator;

const engine = custom_module.Engine{
    .before = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ picture_shader.declaration,
    .after = @embedFile("../shaders/custom_screen.wgsl"),
    .entry = "screen",
};

/// Both pipelines of `file`, the one for the display and the one for linear light, on this thread: what
/// `d3d12_fxc_pipelines_tests.zig` gives its compiler.
pub fn makeBoth(renderer: *WorldRenderer, file: []const u8) error{OutOfMemory}![2]wgpu.WGPURenderPipeline {
    var arena: std.heap.ArenaAllocator = .init(renderer.allocator);
    defer arena.deinit();
    const module = post.createShaderModule(renderer.device, "custom_screen", try picture_shader.moduleOf(arena.allocator(), engine, file));
    defer share.releaseShaderModule(module);
    const layout = makeLayout(renderer.device);
    defer share.releaseBindGroupLayout(layout);
    var made: [2]wgpu.WGPURenderPipeline = undefined;
    for (&made, [_]wgpu.WGPUTextureFormat{ renderer.post.ldr_format, post.hdr_format }) |*pipeline, format| {
        pipeline.* = post.createFullscreenPipelineWith(renderer.device, module, &.{ renderer.pipeline.scene_bind_group_layout, layout }, format, "vs_screen", "fs_screen", null);
    }
    return made;
}

const Uniforms = extern struct {
    clip_to_eye: [16]f32,
    values: [16]f32 = @splat(0),
    grain: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 144);
    }
};

/// One of `picture_shader.zig`, by `shader_stage`.
const Kind = struct {
    pub const what = "screen shader";
    pub const label = "custom_screen";
    pub const slots = 2;
    pub const check = shader_check.checkScreen;

    pub const Recipe = struct {
        module: wgpu.WGPUShaderModule,
        layouts: [2]wgpu.WGPUBindGroupLayout,
        format: wgpu.WGPUTextureFormat,

        pub fn groups(self: *const Recipe) []const wgpu.WGPUBindGroupLayout {
            return &self.layouts;
        }

        pub fn make(self: *const Recipe, device: wgpu.WGPUDevice) wgpu.WGPURenderPipeline {
            return post.createFullscreenPipelineWith(device, self.module, &self.layouts, self.format, "vs_screen", "fs_screen", null);
        }
    };

    pub fn engineOf(_: *const WorldRenderer, _: []const u8, _: usize) custom_module.Engine {
        return engine;
    }

    pub fn recipeOf(renderer: *const WorldRenderer, module: wgpu.WGPUShaderModule, slot: usize) Recipe {
        return .{
            .module = module,
            .layouts = .{ renderer.pipeline.scene_bind_group_layout, renderer.screen_shaders.layout },
            .format = if (slot == @backingInt(Stage.before_tonemap)) post.hdr_format else renderer.post.ldr_format,
        };
    }
};

/// Owned by one renderer. Allocates nothing until a camera asks for a shader.
pub const Cache = struct {
    files: picture_shader.Files(Kind) = .{},
    layout: wgpu.WGPUBindGroupLayout = null,
    buffer: wgpu.WGPUBuffer = null,
    scratch: [2]?post.Surface = @splat(null),
    /// How long a scene's first frame waits for the shader it begins with, counted as `whole_picture_ms`.
    first_frame_ms: u32 = 3_000,
    whole_picture_ms: u32 = picture_shader.whole_picture_ms,

    /// Release project files, pending compiler answers and GPU resources.
    pub fn deinit(self: *Cache, allocator: Allocator) void {
        self.files.deinit(allocator);
        if (self.layout != null) share.releaseBindGroupLayout(self.layout);
        if (self.buffer != null) wgpu.wgpuBufferRelease(self.buffer);
        for (&self.scratch) |*slot| if (slot.*) |*surface| surface.deinit();
        self.* = .{};
    }

    /// A file changed on disk. Pictures are invalidated by the asset cache.
    pub fn invalidate(self: *Cache, allocator: Allocator, key: []const u8) void {
        self.files.invalidate(allocator, key);
    }

    /// Before a scene's first frame: have the shaders of all its cameras made, each on a thread, and with `wait` go on
    /// when the active camera's is there, or after `first_frame_ms`.
    pub fn warm(self: *Cache, renderer: *WorldRenderer, world: *const World, wait: bool) void {
        for (world.entitiesWith(PostProcess)) |entity| {
            const look = world.getComponent(entity, PostProcess).?;
            if (look.enabled and look.shader_len != 0) _ = self.pipelineOf(renderer, look, 0);
        }
        if (!wait) return;
        if (world_camera.activeScreen(world)) |look| _ = self.pipelineOf(renderer, look, self.first_frame_ms);
    }

    /// Whether a picture of `world` that has to be whole would wait for its shader now. It is begun if it wasn't yet.
    pub fn isMaking(self: *Cache, renderer: *WorldRenderer, world: *const World) bool {
        const look = world_camera.activeScreen(world) orelse return false;
        if (self.pipelineOf(renderer, look, 0) != null) return false;
        return self.files.isMaking(look.getShader(), @backingInt(look.shader_stage), self.whole_picture_ms);
    }

    fn pipelineOf(self: *Cache, renderer: *WorldRenderer, look: *const PostProcess, patience_ms: u32) wgpu.WGPURenderPipeline {
        if (self.layout == null) self.layout = makeLayout(renderer.device);
        return self.files.pipelineOf(renderer, look.getShader(), @backingInt(look.shader_stage), patience_ms);
    }

    /// The pass of a frame, or null while the shader isn't there: a window shows the picture without it meanwhile, as on
    /// any failure. A picture that has to be whole waits.
    pub fn prepare(self: *Cache, renderer: *WorldRenderer, look: *const PostProcess, clip_to_eye: math.Mat, params: post.Params) ?Pass {
        const pipeline = self.pipelineOf(renderer, look, picture_shader.patienceOf(renderer, self.whole_picture_ms)) orelse return null;
        const index = @backingInt(look.shader_stage);
        const scratch = &self.scratch[index];
        const width = renderer.post.width;
        const height = renderer.post.height;
        if (scratch.*) |*surface| {
            if (surface.width != width or surface.height != height) {
                surface.deinit();
                scratch.* = null;
            }
        }
        const linear = look.shader_stage == .before_tonemap;
        if (scratch.* == null) scratch.* = post.Surface.create(renderer.device, width, height, if (linear) post.hdr_format else renderer.post.ldr_format, "screen_shader");
        if (self.buffer == null) self.buffer = post.createBuffer(renderer.device, "screen_data", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Uniforms));
        var uniforms = Uniforms{
            .clip_to_eye = math.matToColMajor(clip_to_eye),
            .grain = .{ if (linear) 0 else params.film_grain, params.grain_time, 0, 0 },
        };
        for (look.shader_values[0..look.shader_value_count], 0..) |number, lane| {
            if (std.math.isFinite(number.value)) uniforms.values[lane] = number.value;
        }
        wgpu.wgpuQueueWriteBuffer(renderer.queue, self.buffer, 0, std.mem.asBytes(&uniforms), @sizeOf(Uniforms));
        return .{
            .renderer = renderer,
            .pipeline = pipeline,
            .scratch = scratch.*.?.view,
            .first = picture_shader.pictureAt(renderer, look.shader_texture1[0..look.shader_texture1_len]),
            .second = picture_shader.pictureAt(renderer, look.shader_texture2[0..look.shader_texture2_len]),
        };
    }
};

fn textureSlot(binding: u32, sample_type: wgpu.WGPUTextureSampleType) wgpu.WGPUBindGroupLayoutEntry {
    return forward.bindGroupLayoutEntry(binding, wgpu.WGPUShaderStage_Fragment, .{ .texture = .{ .nextInChain = null, .sampleType = sample_type, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = 0 } });
}

fn makeLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    const fragment = wgpu.WGPUShaderStage_Fragment;
    const sampler = wgpu.WGPUSamplerBindingLayout{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };
    const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
        forward.bindGroupLayoutEntry(0, fragment, .{ .uniform = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = 0, .minBindingSize = @sizeOf(Uniforms) } }),
        textureSlot(1, wgpu.WGPUTextureSampleType_Float),
        textureSlot(2, wgpu.WGPUTextureSampleType_Depth),
        forward.bindGroupLayoutEntry(3, fragment, .{ .sampler = sampler }),
        textureSlot(4, wgpu.WGPUTextureSampleType_Float),
        textureSlot(5, wgpu.WGPUTextureSampleType_Float),
        forward.bindGroupLayoutEntry(6, fragment, .{ .sampler = sampler }),
    };
    return share.bindGroupLayout(device, &.{ .nextInChain = null, .label = .{ .data = "screen", .length = 6 }, .entryCount = entries.len, .entries = &entries });
}

/// One frame, using the current camera, scene bindings, depth and pictures.
pub const Pass = struct {
    renderer: *WorldRenderer,
    pipeline: wgpu.WGPURenderPipeline,
    scratch: wgpu.WGPUTextureView,
    first: wgpu.WGPUTextureView,
    second: wgpu.WGPUTextureView,

    /// The linear pass writes what the bloom chain and composite read.
    pub fn linear(self: Pass, source: wgpu.WGPUTextureView) wgpu.WGPUTextureView {
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.renderer.device, null);
        self.draw(encoder, source, self.scratch);
        submit.submitEncoder(self.renderer.queue, encoder, "screen_linear");
        return self.scratch;
    }

    /// Shade the entire source once, with no depth attachment or blending.
    pub fn draw(self: Pass, encoder: wgpu.WGPUCommandEncoder, source: wgpu.WGPUTextureView, target: wgpu.WGPUTextureView) void {
        const renderer = self.renderer;
        const entries = [_]wgpu.WGPUBindGroupEntry{
            forward.bindGroupEntry(0, .{ .buffer = .{ .buffer = renderer.screen_shaders.buffer, .offset = 0, .size = @sizeOf(Uniforms) } }),
            forward.bindGroupEntry(1, .{ .textureView = source }),
            forward.bindGroupEntry(2, .{ .textureView = renderer.pipeline.depth_view }),
            forward.bindGroupEntry(3, .{ .sampler = renderer.post.sampler }),
            forward.bindGroupEntry(4, .{ .textureView = self.first }),
            forward.bindGroupEntry(5, .{ .textureView = self.second }),
            forward.bindGroupEntry(6, .{ .sampler = renderer.pipeline.material_sampler }),
        };
        const label = wgpu.WGPUStringView{ .data = "screen", .length = 6 };
        const group = wgpu.wgpuDeviceCreateBindGroup(renderer.device, &.{ .nextInChain = null, .label = label, .layout = renderer.screen_shaders.layout, .entryCount = entries.len, .entries = &entries });
        defer wgpu.wgpuBindGroupRelease(group);
        const color = wgpu.WGPURenderPassColorAttachment{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = passes.beginRender(encoder, &.{ .nextInChain = null, .label = label, .colorAttachmentCount = 1, .colorAttachments = &color, .depthStencilAttachment = null, .occlusionQuerySet = null, .timestampWrites = null });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, renderer.pipeline.scene_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
    }
};
