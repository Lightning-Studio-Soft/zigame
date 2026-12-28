//! A camera's own full-screen pass. The pipeline belongs to the file, the
//! inputs to this frame. Only a camera with a working shader needs a surface.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const log = @import("../util/log.zig").scoped(.render);
const asset_path = @import("../assets/asset_path.zig");
const shader_check = @import("../project/shader_check.zig");
const PostProcess = @import("../components/post_process.zig").PostProcess;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const forward = @import("forward_pipeline.zig");
const post = @import("post_pipeline.zig");
const custom_module = @import("custom_module.zig");
const share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const Allocator = std.mem.Allocator;

const engine = custom_module.Engine{
    .before = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ "\n",
    .after = @embedFile("../shaders/custom_screen.wgsl"),
    .entry = "screen",
};

const Uniforms = extern struct {
    clip_to_eye: [16]f32,
    values: [16]f32 = @splat(0),
    grain: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 144);
    }
};

// Both output formats share a compiler answer. A camera cut can switch
// stages without compiling again. A failed entry stays until invalidated.
const Entry = struct {
    pipelines: [2]wgpu.WGPURenderPipeline = @splat(null),
    pending: ?struct { answer: *forward.ShaderAnswer, file: []u8 } = null,
    failed: bool = false,

    fn releaseAnswer(self: *Entry, allocator: Allocator) void {
        if (self.pending) |pending| {
            pending.answer.release();
            allocator.free(pending.file);
            self.pending = null;
        }
    }

    fn deinit(self: *Entry, allocator: Allocator) void {
        self.releaseAnswer(allocator);
        for (self.pipelines) |pipeline| if (pipeline != null) share.releaseRenderPipeline(pipeline);
    }

    fn compile(self: *Entry, renderer: *WorldRenderer, layout: wgpu.WGPUBindGroupLayout, path: []const u8) !void {
        const allocator = renderer.allocator;
        if (asset_path.escapesProject(path) or asset_path.kindOf(path) != .shader) return error.ExpectedWgsl;
        const file = renderer.assets.readTextQuiet(allocator, path, shader_check.max_bytes + 1) orelse return error.UnreadableShader;
        errdefer allocator.free(file);
        if (shader_check.checkScreen(file)) |finding| {
            log.err("{s}:{d}: {f}", .{ path, finding.line, finding });
            self.failed = true;
            allocator.free(file);
            return;
        }
        const source = try custom_module.composeWith(allocator, engine, file);
        defer allocator.free(source);
        const answer = try forward.ShaderAnswer.create(allocator);
        self.pending = .{ .file = file, .answer = answer };
        forward.ShaderAnswer.push(renderer.device);
        defer answer.pop(renderer.device, renderer.instance);
        const module = post.createShaderModule(renderer.device, "custom_screen", source);
        defer share.releaseShaderModule(module);
        for (&self.pipelines, [_]wgpu.WGPUTextureFormat{ renderer.post.ldr_format, post.hdr_format }) |*pipeline, format| {
            pipeline.* = post.createFullscreenPipelineWith(renderer.device, module, &.{ renderer.pipeline.scene_bind_group_layout, layout }, format, "vs_screen", "fs_screen", null);
        }
    }

    fn ready(self: *Entry, renderer: *WorldRenderer, path: []const u8) bool {
        const pending = self.pending orelse return !self.failed;
        if (renderer.shaders_unheard or !pending.answer.isIn()) return false;
        defer self.releaseAnswer(renderer.allocator);
        const message = pending.answer.problem() orelse return true;
        var arena: std.heap.ArenaAllocator = .init(renderer.allocator);
        defer arena.deinit();
        const told = custom_module.tellWith(arena.allocator(), pending.file, engine, message) catch custom_module.Told{ .line = null, .words = "screen shader did not compile" };
        log.err("{s}:{d}: {s}", .{ path, told.line orelse 1, told.words });
        self.failed = true;
        renderer.custom_failures += 1;
        return false;
    }
};

/// Owned by one renderer. Allocates nothing until a camera asks for a shader.
pub const Cache = struct {
    files: std.StringHashMapUnmanaged(Entry) = .empty,
    layout: wgpu.WGPUBindGroupLayout = null,
    buffer: wgpu.WGPUBuffer = null,
    scratch: [2]?post.Surface = @splat(null),

    /// Release project files, pending compiler answers and GPU resources.
    pub fn deinit(self: *Cache, allocator: Allocator) void {
        var files = self.files.iterator();
        while (files.next()) |file| {
            allocator.free(file.key_ptr.*);
            file.value_ptr.deinit(allocator);
        }
        self.files.deinit(allocator);
        if (self.layout != null) share.releaseBindGroupLayout(self.layout);
        if (self.buffer != null) wgpu.wgpuBufferRelease(self.buffer);
        for (&self.scratch) |*slot| if (slot.*) |*surface| surface.deinit();
        self.* = .{};
    }

    /// A file changed on disk. Pictures are invalidated by the asset cache.
    pub fn invalidate(self: *Cache, allocator: Allocator, key: []const u8) void {
        var removed = self.files.fetchRemove(key) orelse return;
        allocator.free(removed.key);
        removed.value.deinit(allocator);
    }

    /// On the web the compiler answers on a later frame. Until then keep the
    /// original picture, as on any other failure.
    pub fn prepare(self: *Cache, renderer: *WorldRenderer, look: *const PostProcess, clip_to_eye: math.Mat, params: post.Params) ?Pass {
        var path_buffer: [asset_path.max_path_len]u8 = undefined;
        // Remember a refused path as well. Logging it again each frame can
        // drown out the line the project needs to fix.
        const key = asset_path.normalize(&path_buffer, look.getShader()) orelse look.getShader();
        const allocator = renderer.allocator;
        const slot = self.files.getOrPut(allocator, key) catch return null;
        if (!slot.found_existing) {
            slot.key_ptr.* = allocator.dupe(u8, key) catch {
                _ = self.files.remove(key);
                return null;
            };
            if (self.layout == null) self.layout = makeLayout(renderer.device);
            slot.value_ptr.* = .{};
            slot.value_ptr.compile(renderer, self.layout, key) catch |err| {
                log.err("{s}:1: cannot load screen shader ({s})", .{ key, @errorName(err) });
                slot.value_ptr.failed = true;
            };
            if (slot.value_ptr.failed) renderer.custom_failures += 1;
        }
        if (!slot.value_ptr.ready(renderer, key)) return null;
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
            .pipeline = slot.value_ptr.pipelines[index],
            .scratch = scratch.*.?.view,
            .first = picture(renderer, look.shader_texture1[0..look.shader_texture1_len]),
            .second = picture(renderer, look.shader_texture2[0..look.shader_texture2_len]),
        };
    }
};

fn picture(renderer: *WorldRenderer, path: []const u8) wgpu.WGPUTextureView {
    if (path.len != 0) {
        if (renderer.assets.texture(path)) |texture| return texture.view;
    }
    return renderer.pipeline.white_texture.view;
}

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
