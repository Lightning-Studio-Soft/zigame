//! Motion vectors as zigame 1.0 drew them, for a project without a
//! `rendering.resolution` block (docs/RENDERING.md → "Screen-space effects" →
//! "Motion vectors"): an older game keeps its picture to the byte, so its
//! motion blur and its TAA go on reading these. Every opaque, unskinned mesh
//! of the frame is drawn a second time with this frame's and the last frame's
//! model matrix, each through its own unjittered camera, into an `RGBA16Float`
//! target of screen-space motion; where no mesh wrote (`.a` 0: the sky,
//! sprites, particles, crowds, translucent and skinned meshes) the effects take
//! the camera's motion from the depth buffer. `velocity_pass.zig` is the way of
//! every other project.
//!
//! It keeps its own depth buffer so it never has to reproduce the main pass's
//! depth bit for bit; it costs one more pass over the opaque geometry, paid
//! only on frames that ask for motion blur or TAA. Every instance brings where
//! it was, so a draw the GPU lays out has that laid out beside it
//! (`kept_gather.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const PreviousModel = @import("velocity_pass.zig").PreviousModel;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Mat = math.Mat;

/// The target's format: two signed channels of uv motion plus a "a mesh wrote
/// here" flag, with headroom a fast pan needs.
const format = wgpu.WGPUTextureFormat_RGBA16Float;

const Uniforms = extern struct {
    view_proj: [16]f32,
    previous_view_proj: [16]f32,
};

/// The pass and what it draws into.
pub const MeshVelocity = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipeline: wgpu.WGPURenderPipeline,
    layout: wgpu.WGPUBindGroupLayout,
    bind_group: wgpu.WGPUBindGroup,
    uniform_buffer: wgpu.WGPUBuffer,
    width: u32 = 0,
    height: u32 = 0,
    velocity_texture: ?wgpu.WGPUTexture = null,
    velocity_view: ?wgpu.WGPUTextureView = null,
    depth_texture: ?wgpu.WGPUTexture = null,
    depth_view: ?wgpu.WGPUTextureView = null,
    /// How often the textures were made anew: a new one can have the address
    /// of one that is gone.
    generation: u64 = 0,
    /// The previous model matrix of every instance of the frame's own buffer, at
    /// its index (`upload`): the pass's third vertex buffer.
    previous: ?wgpu.WGPUBuffer = null,
    previous_capacity: usize = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) MeshVelocity {
        const layout_entries = [_]wgpu.WGPUBindGroupLayoutEntry{blk: {
            var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
            entry.binding = 0;
            entry.visibility = wgpu.WGPUShaderStage_Vertex;
            entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(Uniforms) };
            break :blk entry;
        }};
        const layout = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("velocity_bgl"), .entryCount = layout_entries.len, .entries = &layout_entries });
        const uniform_buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label("velocity_uniforms"), .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .size = @sizeOf(Uniforms), .mappedAtCreation = @intFromBool(false) });
        const group_entries = [_]wgpu.WGPUBindGroupEntry{.{ .nextInChain = null, .binding = 0, .buffer = uniform_buffer, .offset = 0, .size = @sizeOf(Uniforms), .sampler = null, .textureView = null }};
        const bind_group = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label("velocity_bg"), .layout = layout, .entryCount = group_entries.len, .entries = &group_entries });
        return .{
            .device = device,
            .queue = queue,
            .pipeline = createPipeline(device, layout),
            .layout = layout,
            .bind_group = bind_group,
            .uniform_buffer = uniform_buffer,
        };
    }

    pub fn deinit(self: *MeshVelocity) void {
        self.releaseTargets();
        if (self.previous) |buffer| wgpu.wgpuBufferRelease(buffer);
        wgpu.wgpuBindGroupRelease(self.bind_group);
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        pipeline_share.releaseBindGroupLayout(self.layout);
        pipeline_share.releaseRenderPipeline(self.pipeline);
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn releaseTargets(self: *MeshVelocity) void {
        if (self.velocity_view) |view| wgpu.wgpuTextureViewRelease(view);
        if (self.velocity_texture) |texture| {
            wgpu.wgpuTextureDestroy(texture);
            wgpu.wgpuTextureRelease(texture);
        }
        if (self.depth_view) |view| wgpu.wgpuTextureViewRelease(view);
        if (self.depth_texture) |texture| {
            wgpu.wgpuTextureDestroy(texture);
            wgpu.wgpuTextureRelease(texture);
        }
        self.velocity_view = null;
        self.velocity_texture = null;
        self.depth_view = null;
        self.depth_texture = null;
    }

    /// The textures for a picture of this size. `render` asks itself; before
    /// it, the depth is anyone's to draw into (`depth_pyramid.Beside`).
    pub fn ensureSize(self: *MeshVelocity, width: u32, height: u32) void {
        if (self.velocity_texture != null and width == self.width and height == self.height) return;
        self.releaseTargets();
        self.generation += 1;
        self.width = width;
        self.height = height;
        self.velocity_texture = createTexture(self.device, width, height, format, "velocity");
        self.velocity_view = wgpu.wgpuTextureCreateView(self.velocity_texture.?, null);
        self.depth_texture = createTexture(self.device, width, height, wgpu.WGPUTextureFormat_Depth32Float, "velocity_depth");
        self.depth_view = wgpu.wgpuTextureCreateView(self.depth_texture.?, null);
    }

    /// Put where each of the frame's own instances was into `previous`, grown like
    /// the instance buffer: for `render`, and before it for what lays out the
    /// others on the GPU. A buffer for no instance as well: where every draw is
    /// kept, each brings its own.
    pub fn upload(self: *MeshVelocity, previous: []const PreviousModel) void {
        if (self.previous == null or previous.len > self.previous_capacity) {
            var capacity = @max(self.previous_capacity, 64);
            while (capacity < previous.len) capacity *= 2;
            if (self.previous) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.previous = wgpu.wgpuDeviceCreateBuffer(self.device, &.{ .nextInChain = null, .label = label("previous_models"), .usage = wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, .size = capacity * @sizeOf(PreviousModel), .mappedAtCreation = @intFromBool(false) });
            self.previous_capacity = capacity;
        }
        if (previous.len == 0) return;
        const bytes = std.mem.sliceAsBytes(previous);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.previous.?, 0, bytes.ptr, bytes.len);
    }

    /// Draw every opaque, unskinned command of `draws` into the velocity target
    /// and return its view. A draw of the frame's own instances finds where they
    /// were in what `upload` took; one from another buffer brings its own
    /// (`DrawCommand.previous_buffer`).
    pub fn render(
        self: *MeshVelocity,
        draws: []const forward.DrawCommand,
        view_proj: Mat,
        previous_view_proj: Mat,
        width: u32,
        height: u32,
    ) wgpu.WGPUTextureView {
        self.ensureSize(width, height);
        const uniforms = Uniforms{ .view_proj = math.matToColMajor(view_proj), .previous_view_proj = math.matToColMajor(previous_view_proj) };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniform_buffer, 0, std.mem.asBytes(&uniforms), @sizeOf(Uniforms));

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("velocity") });
        const color = wgpu.WGPURenderPassColorAttachment{
            .view = self.velocity_view.?,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const depth = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = self.depth_view.?,
            .depthLoadOp = wgpu.WGPULoadOp_Clear,
            .depthStoreOp = wgpu.WGPUStoreOp_Discard,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label("velocity"),
            .colorAttachmentCount = 1,
            .colorAttachments = &color,
            .depthStencilAttachment = &depth,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.bind_group, 0, null);
        for (draws) |draw| {
            // Not seen by the camera (kept for its shadow): no motion to draw.
            // A GPU-driven crowd has no instances in the instance buffer, and
            // no history (docs/SCALE.md → "Drawing"): the effects take its
            // pixels' motion from the depth buffer, the camera's alone.
            if (draw.fur or draw.translucent or draw.skin_vertex_buffer != null or draw.shadow_only or draw.indirect != null) continue;
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(gpu_types.InstanceData), @as(u64, draw.instance_count) * @sizeOf(gpu_types.InstanceData));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, draw.previous_buffer orelse self.previous.?, @as(u64, draw.instance_offset) * @sizeOf(PreviousModel), @as(u64, draw.instance_count) * @sizeOf(PreviousModel));
            forward.encodeSeen(pass, &draw);
        }
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "velocity");
        return self.velocity_view.?;
    }
};

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createTexture(device: wgpu.WGPUDevice, width: u32, height: u32, texture_format: wgpu.WGPUTextureFormat, name: []const u8) wgpu.WGPUTexture {
    return wgpu.wgpuDeviceCreateTexture(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = texture_format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    });
}

fn createPipeline(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout) wgpu.WGPURenderPipeline {
    var wgsl = wgpu.WGPUShaderSourceWGSL{ .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL }, .code = label(@embedFile("../shaders/mesh_velocity.wgsl")) };
    const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label("velocity") });
    defer pipeline_share.releaseShaderModule(shader);
    const layouts = [_]wgpu.WGPUBindGroupLayout{layout};
    const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("velocity_pl"), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = &layouts });
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
    };
    const instance_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 2 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 4 },
        // flags: the occluder fade drops the same pixels here as in the main pass.
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 9 },
    };
    const previous_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 6 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 7 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 8 },
    };
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(gpu_types.InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attributes.len, .attributes = &instance_attributes },
        .{ .arrayStride = @sizeOf(PreviousModel), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = previous_attributes.len, .attributes = &previous_attributes },
    };
    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("velocity"),
        .layout = pipeline_layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label("vs_velocity"), .constantCount = 0, .constants = null, .bufferCount = buffers.len, .buffers = &buffers },
        // No culling: a double-sided material's back faces are drawn in the
        // main pass, and a closed mesh's hide behind its front faces anyway.
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label("fs_velocity"), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
    });
}
