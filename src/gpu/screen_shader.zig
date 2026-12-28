//! A camera's own full-screen pass. The pipeline belongs to the file, the
//! inputs to this frame. Only a camera with a working shader needs a surface.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const log = @import("../util/log.zig").scoped(.render);
const asset_path = @import("../assets/asset_path.zig");
const shader_check = @import("../project/shader_check.zig");
const blocking_io = @import("../util/blocking_io.zig");
const meanwhile = @import("meanwhile.zig");
const world_camera = @import("world_camera.zig");
const World = @import("../ecs/world.zig").World;
const PostProcess = @import("../components/post_process.zig").PostProcess;
const Stage = @FieldType(PostProcess, "shader_stage");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const forward = @import("forward_pipeline.zig");
const gpu_errors = @import("gpu_errors.zig");
const post = @import("post_pipeline.zig");
const custom_module = @import("custom_module.zig");
const share = @import("pipeline_share.zig");
const shader_steps = @import("shader_steps.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const Allocator = std.mem.Allocator;

const engine = custom_module.Engine{
    .before = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ "\n" ++ shader_steps.declaration,
    .after = @embedFile("../shaders/custom_screen.wgsl"),
    .entry = "screen",
};

/// The whole module of a project's file. In a program that a lost card would take along no loop in it goes on for ever.
fn moduleOf(arena: Allocator, file: []const u8) error{OutOfMemory}![]const u8 {
    return custom_module.composeWith(arena, engine, if (builtin.cpu.arch.isWasm()) file else try shader_steps.counted(arena, file));
}

/// Both pipelines of `file`, the one for the display and the one for linear light, on this thread: what
/// `d3d12_fxc_pipelines_tests.zig` gives its compiler.
pub fn makeBoth(renderer: *WorldRenderer, file: []const u8) error{OutOfMemory}![2]wgpu.WGPURenderPipeline {
    var arena: std.heap.ArenaAllocator = .init(renderer.allocator);
    defer arena.deinit();
    const module = post.createShaderModule(renderer.device, "custom_screen", try moduleOf(arena.allocator(), file));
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

/// How long a picture that has to be whole (a screenshot, a test) waits for its shader, counted from when that was begun.
/// Then it goes on without, and so does every one after it: a file can hold a compiler for ever.
const whole_picture_ms = 60_000;
/// After so long in a window the log names the file, once.
const told_after_ms = 10_000;

/// **One pipeline on a thread of its own, which nobody has to wait for.** The old compiler of Direct3D 12 takes seconds
/// for some files, and there may be one that it never ends. So this isn't a job of `pipeline_builder.zig`, whose workers
/// are few and joined at the end: whoever is last to let go of it, the thread or the renderer, frees it.
const Making = struct {
    device: wgpu.WGPUDevice,
    instance: wgpu.WGPUInstance,
    module: wgpu.WGPUShaderModule,
    layouts: [2]wgpu.WGPUBindGroupLayout,
    format: wgpu.WGPUTextureFormat,
    /// Null when the driver refused it. Read once `done` is set.
    pipeline: wgpu.WGPURenderPipeline = null,
    /// And what it said then.
    words: [gpu_errors.max_message_bytes]u8 = undefined,
    words_len: usize = 0,
    done: std.Io.Event = .unset,
    holders: std.atomic.Value(u8) = .init(2),
    began_ms: i64,
    told: bool = false,

    /// It outlives the renderer, and so the renderer's allocator.
    const allocator = if (builtin.cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;

    fn begin(renderer: *WorldRenderer, module: wgpu.WGPUShaderModule, format: wgpu.WGPUTextureFormat) ?*Making {
        const self = allocator.create(Making) catch return null;
        self.* = .{
            .device = renderer.device,
            .instance = renderer.instance orelse null,
            .module = module,
            .layouts = .{ renderer.pipeline.scene_bind_group_layout, renderer.screen_shaders.layout },
            .format = format,
            .began_ms = nowMs(),
        };
        // The window may close, and all of it go, while the thread is at work.
        if (self.instance != null) wgpu.wgpuInstanceAddRef(self.instance);
        wgpu.wgpuDeviceAddRef(self.device);
        wgpu.wgpuShaderModuleAddRef(self.module);
        for (self.layouts) |layout| wgpu.wgpuBindGroupLayoutAddRef(layout);
        const thread = std.Thread.spawn(.{}, make, .{self}) catch {
            self.make();
            return self;
        };
        thread.detach();
        return self;
    }

    fn make(self: *Making) void {
        const before = share.alone;
        share.alone = true;
        defer share.alone = before;
        const errors = gpu_errors.count();
        const made = post.createFullscreenPipelineWith(self.device, self.module, &self.layouts, self.format, "vs_screen", "fs_screen", null);
        if (share.isWhole(self.device, self.instance, made)) {
            self.pipeline = made;
        } else {
            if (made != null) share.releaseRenderPipeline(made);
            if (gpu_errors.count() != errors) self.words_len = gpu_errors.lastMessage(&self.words).len;
        }
        self.done.set(blocking_io.io());
        self.letGo();
    }

    /// Milliseconds since it was begun.
    fn age(self: *const Making) u32 {
        return std.math.lossyCast(u32, nowMs() - self.began_ms);
    }

    fn letGo(self: *Making) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        if (self.pipeline != null) share.releaseRenderPipeline(self.pipeline);
        for (self.layouts) |layout| wgpu.wgpuBindGroupLayoutRelease(layout);
        wgpu.wgpuShaderModuleRelease(self.module);
        wgpu.wgpuDeviceRelease(self.device);
        if (self.instance != null) wgpu.wgpuInstanceRelease(self.instance);
        allocator.destroy(self);
    }
};

fn nowMs() i64 {
    return std.Io.Timestamp.now(blocking_io.io(), .awake).toMilliseconds();
}

/// One file. The module is checked at once, a pipeline is made for the stage a camera asks for. A failed entry stays
/// until its file changes.
const Entry = struct {
    text: []u8 = &.{},
    module: wgpu.WGPUShaderModule = null,
    /// By `shader_stage`.
    pipelines: [2]wgpu.WGPURenderPipeline = @splat(null),
    making: [2]?*Making = @splat(null),
    /// What the compiler says of the module, and in a browser of the pipelines.
    answer: ?*forward.ShaderAnswer = null,
    failed: bool = false,

    fn deinit(self: *Entry, allocator: Allocator) void {
        if (self.answer) |answer| answer.release();
        for (self.making) |slot| if (slot) |making| making.letGo();
        for (self.pipelines) |pipeline| if (pipeline != null) share.releaseRenderPipeline(pipeline);
        if (self.module != null) share.releaseShaderModule(self.module);
        allocator.free(self.text);
    }

    fn load(self: *Entry, renderer: *WorldRenderer, path: []const u8) !void {
        const allocator = renderer.allocator;
        if (asset_path.escapesProject(path) or asset_path.kindOf(path) != .shader) return error.ExpectedWgsl;
        self.text = renderer.assets.readTextQuiet(allocator, path, shader_check.max_bytes + 1) orelse return error.UnreadableShader;
        if (shader_check.checkScreen(self.text)) |finding| {
            log.err("{s}:{d}: {f}", .{ path, finding.line, finding });
            self.failed = true;
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const source = try moduleOf(arena.allocator(), self.text);
        const answer = try forward.ShaderAnswer.create(allocator);
        self.answer = answer;
        forward.ShaderAnswer.push(renderer.device);
        defer answer.pop(renderer.device, renderer.instance);
        self.module = post.createShaderModule(renderer.device, "custom_screen", source);
    }

    /// Whether the compiler has answered, and takes it.
    fn isAccepted(self: *Entry, renderer: *WorldRenderer, path: []const u8) bool {
        if (self.failed) return false;
        const answer = self.answer orelse return true;
        if (renderer.shaders_unheard or !answer.isIn()) return false;
        defer {
            answer.release();
            self.answer = null;
        }
        self.refuse(renderer, path, answer.problem() orelse return true);
        return false;
    }

    fn refuse(self: *Entry, renderer: *WorldRenderer, path: []const u8, message: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(renderer.allocator);
        defer arena.deinit();
        const told = custom_module.tellWith(arena.allocator(), self.text, engine, message) catch custom_module.Told{ .line = null, .words = "screen shader did not compile" };
        log.err("{s}:{d}: {s}", .{ path, told.line orelse 1, told.words });
        self.failed = true;
        renderer.custom_failures += 1;
    }

    /// The pipeline of `stage`, or null: it isn't there `patience_ms` after it was begun, or never will be.
    fn pipelineOf(self: *Entry, renderer: *WorldRenderer, path: []const u8, stage: Stage, patience_ms: u32) wgpu.WGPURenderPipeline {
        if (!self.isAccepted(renderer, path)) return null;
        const index = @backingInt(stage);
        if (self.pipelines[index] != null) return self.pipelines[index];
        const format: wgpu.WGPUTextureFormat = if (stage == .before_tonemap) post.hdr_format else renderer.post.ldr_format;
        if (comptime builtin.single_threaded) {
            // A browser compiles beside the page and answers in a later frame.
            const answer = forward.ShaderAnswer.create(renderer.allocator) catch return null;
            self.answer = answer;
            forward.ShaderAnswer.push(renderer.device);
            defer answer.pop(renderer.device, renderer.instance);
            self.pipelines[index] = post.createFullscreenPipelineWith(renderer.device, self.module, &.{ renderer.pipeline.scene_bind_group_layout, renderer.screen_shaders.layout }, format, "vs_screen", "fs_screen", null);
            return null;
        }
        const making = self.making[index] orelse blk: {
            self.making[index] = Making.begin(renderer, self.module, format);
            break :blk self.making[index] orelse return null;
        };
        if (!meanwhile.waitAtMost(&making.done, patience_ms -| making.age())) {
            if (!making.told and making.age() > told_after_ms) {
                making.told = true;
                log.warn("{s}: the graphics driver is still compiling it after {d} s; the picture goes without it until then", .{ path, making.age() / 1000 });
            }
            return null;
        }
        self.making[index] = null;
        defer making.letGo();
        self.pipelines[index] = making.pipeline;
        making.pipeline = null;
        if (self.pipelines[index] == null) self.refuse(renderer, path, if (making.words_len > 0) making.words[0..making.words_len] else "the graphics driver refused it");
        return self.pipelines[index];
    }
};

/// Owned by one renderer. Allocates nothing until a camera asks for a shader.
pub const Cache = struct {
    files: std.StringHashMapUnmanaged(Entry) = .empty,
    layout: wgpu.WGPUBindGroupLayout = null,
    buffer: wgpu.WGPUBuffer = null,
    scratch: [2]?post.Surface = @splat(null),
    /// How long a scene's first frame waits for the shader it begins with, counted as `whole_picture_ms`.
    first_frame_ms: u32 = 3_000,
    whole_picture_ms: u32 = whole_picture_ms,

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
        const entry = self.entryOf(look) orelse return false;
        const making = entry.making[@backingInt(look.shader_stage)] orelse return false;
        return making.age() < self.whole_picture_ms;
    }

    fn entryOf(self: *Cache, look: *const PostProcess) ?*Entry {
        var path_buffer: [asset_path.max_path_len]u8 = undefined;
        return self.files.getPtr(asset_path.normalize(&path_buffer, look.getShader()) orelse look.getShader());
    }

    fn pipelineOf(self: *Cache, renderer: *WorldRenderer, look: *const PostProcess, patience_ms: u32) wgpu.WGPURenderPipeline {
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
            slot.value_ptr.load(renderer, key) catch |err| {
                log.err("{s}:1: cannot load screen shader ({s})", .{ key, @errorName(err) });
                slot.value_ptr.failed = true;
            };
            if (slot.value_ptr.failed) renderer.custom_failures += 1;
        }
        return slot.value_ptr.pipelineOf(renderer, key, look.shader_stage, patience_ms);
    }

    /// The pass of a frame, or null while the shader isn't there: a window shows the picture without it meanwhile, as on
    /// any failure. A picture that has to be whole waits.
    pub fn prepare(self: *Cache, renderer: *WorldRenderer, look: *const PostProcess, clip_to_eye: math.Mat, params: post.Params) ?Pass {
        const pipeline = self.pipelineOf(renderer, look, if (renderer.pipeline.builder.beside and !renderer.measured) 0 else self.whole_picture_ms) orelse return null;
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
