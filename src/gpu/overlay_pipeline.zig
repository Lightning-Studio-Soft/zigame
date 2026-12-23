//! The editor overlay pass: world-
//! space lines and triangles with a per-vertex colour, drawn **after**
//! post-processing and **before** the HUD, depth-tested against the scene the
//! forward pipeline just filled.
//!
//! Two things make it read as an editor gizmo rather than as geometry:
//!
//! 1. **Two visibility passes.** The shader samples the scene depth: visible
//!    fragments draw at full alpha, hidden ones at `fs_occluded`'s faded alpha.
//!    Neither writes depth. Both draw into a four-sample transparent surface,
//!    resolved and composited over the game, so edges stay smooth even when
//!    game post-processing is off. `overlay_surface.zig` owns those targets.
//! 2. **The CPU owns the size.** Nothing here knows about screen-constant
//!    handles: `editor/gizmo.zig` builds a `Batch` of world-space vertices
//!    already scaled for the camera's distance, and this file only draws it.
//!
//! Cost when nothing is selected is zero: `WorldRenderer.overlay_batch` is null
//! for every non-editor host (`zigame run`, `zigame screenshot`, the MCP
//! screenshot tool), and `render` returns before creating an encoder when the
//! batch is empty.
//!
//! Colour space: the target already holds display-referred pixels by the time
//! this pass runs (docs/RENDERING.md → "The frame"), and the shader converts
//! nothing, so a `Vertex.color` lands as itself.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const overlay_surface = @import("overlay_surface.zig");
const overlay_batch = @import("overlay_batch.zig");
const FrameSize = @import("render_scale.zig").FrameSize;

const Mat = math.Mat;
const Vec = math.Vec;

/// One overlay vertex and a frame's worth of them live in `overlay_batch.zig`,
/// which imports no GPU code: the gizmo and the debug draw build a `Batch`,
/// and the debug draw is core tier, so its geometry is tested with no device.
pub const Vertex = overlay_batch.Vertex;
pub const Batch = overlay_batch.Batch;

/// The uniform the vertex shader reads. Matches `OverlayUniforms` in
/// `shaders/overlay.wgsl` byte for byte.
pub const OverlayUniforms = extern struct {
    /// zmath's row-major memory order, uploaded untransposed (docs/RENDERING.md
    /// → "Traps": WGSL reads that as a column-major matrix used `M * p`).
    view_proj: [4][4]f32,
    /// The scene's depth pixels in one of the overlay's, along each side: 1
    /// unless the scene is drawn at another size (docs/RENDERING.md → "Render
    /// scale").
    depth_scale: [2]f32 = .{ 1, 1 },
    _pad: [2]f32 = .{ 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(OverlayUniforms) == 80);
}

/// Which depth relationship a pass draws.
const Depth = enum { in_front, behind };

pub const OverlayPipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// `[Depth][topology]`: 0 = lines, 1 = triangles.
    pipelines: [2][2]wgpu.WGPURenderPipeline,
    uniform_buffer: wgpu.WGPUBuffer,
    bind_group_layout: wgpu.WGPUBindGroupLayout,
    bind_group: wgpu.WGPUBindGroup,
    vertex_buffer: wgpu.WGPUBuffer,
    /// Vertices the buffer currently holds room for.
    vertex_capacity: u32,
    surface: overlay_surface.OverlaySurface,

    /// Vertices the first buffer holds; it grows 2× on demand like every other
    /// instance buffer in `gpu/`.
    pub const initial_vertex_capacity: u32 = 4096;

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, color_format: wgpu.WGPUTextureFormat) OverlayPipeline {
        const shader = createShaderModule(device, "overlay_shader", @embedFile("../shaders/overlay.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);

        const layout_entry = wgpu.WGPUBindGroupLayoutEntry{
            .nextInChain = null,
            .binding = 0,
            .visibility = wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment,
            .buffer = .{
                .nextInChain = null,
                .type = wgpu.WGPUBufferBindingType_Uniform,
                .hasDynamicOffset = @intFromBool(false),
                .minBindingSize = @sizeOf(OverlayUniforms),
            },
            // Every other member must stay zeroed: the `*_Undefined` enum values
            // are 1, not 0, so a partly-initialised entry reads as a buffer AND a
            // texture AND a sampler (docs/RENDERING.md → "Traps").
            .sampler = .{ .nextInChain = null, .type = 0 },
            .texture = .{ .nextInChain = null, .sampleType = 0, .viewDimension = 0, .multisampled = 0 },
            .storageTexture = .{ .nextInChain = null, .access = 0, .format = 0, .viewDimension = 0 },
        };
        const bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "overlay_bgl", .length = 11 },
            .entryCount = 1,
            .entries = &layout_entry,
        };
        const bind_group_layout = pipeline_share.bindGroupLayout(device, &bgl_desc);

        const uniform_buffer = createBuffer(
            device,
            "overlay_uniforms",
            wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
            @sizeOf(OverlayUniforms),
        );
        const bind_entry = wgpu.WGPUBindGroupEntry{
            .nextInChain = null,
            .binding = 0,
            .buffer = uniform_buffer,
            .offset = 0,
            .size = @sizeOf(OverlayUniforms),
            .sampler = null,
            .textureView = null,
        };
        const bind_desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "overlay_bg", .length = 10 },
            .layout = bind_group_layout,
            .entryCount = 1,
            .entries = &bind_entry,
        };
        const bind_group = wgpu.wgpuDeviceCreateBindGroup(device, &bind_desc);

        const surface = overlay_surface.OverlaySurface.init(device, color_format);
        const layouts = [_]wgpu.WGPUBindGroupLayout{ bind_group_layout, surface.depth_layout };
        const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "overlay_pl", .length = 10 },
            .bindGroupLayoutCount = layouts.len,
            .bindGroupLayouts = &layouts,
        };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
        defer pipeline_share.releasePipelineLayout(pipeline_layout);

        var pipelines: [2][2]wgpu.WGPURenderPipeline = undefined;
        inline for ([_]Depth{ .in_front, .behind }, 0..) |depth, depth_index| {
            pipelines[depth_index][0] = createPipeline(device, shader, pipeline_layout, color_format, depth, wgpu.WGPUPrimitiveTopology_LineList);
            pipelines[depth_index][1] = createPipeline(device, shader, pipeline_layout, color_format, depth, wgpu.WGPUPrimitiveTopology_TriangleList);
        }

        return .{
            .device = device,
            .queue = queue,
            .pipelines = pipelines,
            .uniform_buffer = uniform_buffer,
            .bind_group_layout = bind_group_layout,
            .bind_group = bind_group,
            .vertex_buffer = createVertexBuffer(device, initial_vertex_capacity),
            .vertex_capacity = initial_vertex_capacity,
            .surface = surface,
        };
    }

    pub fn deinit(self: *OverlayPipeline) void {
        self.surface.deinit();
        for (self.pipelines) |row| {
            for (row) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        wgpu.wgpuBindGroupRelease(self.bind_group);
        pipeline_share.releaseBindGroupLayout(self.bind_group_layout);
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        wgpu.wgpuBufferRelease(self.vertex_buffer);
    }

    /// Draw `batch` with four-sample edge coverage and read-only scene depth.
    /// Visibility, resolve and composite share one encoder and one submit.
    /// A no-op on an empty batch. `depth_generation` is the forward
    /// pipeline's resize counter (`OverlaySurface.ensure` says why). `size` is
    /// the target's, and the one the scene's depth was drawn at.
    pub fn render(
        self: *OverlayPipeline,
        target_view: wgpu.WGPUTextureView,
        depth_view: wgpu.WGPUTextureView,
        depth_generation: u64,
        batch: *const Batch,
        view_proj: Mat,
        size: FrameSize,
    ) void {
        if (batch.isEmpty()) return;
        self.surface.ensure(size.shown_width, size.shown_height, depth_view, depth_generation);

        const total: u32 = @intCast(batch.lines.items.len + batch.triangles.items.len);
        self.ensureVertexCapacity(total);

        // One buffer, lines first then triangles, so each pipeline draws a
        // contiguous run and the whole frame is a single `writeBuffer`.
        const line_count: u32 = @intCast(batch.lines.items.len);
        if (line_count > 0) self.uploadVertices(0, batch.lines.items);
        if (batch.triangles.items.len > 0) self.uploadVertices(line_count, batch.triangles.items);

        // `Mat` is `[4]@Vector(4, f32)`; the uniform is a plain `[4][4]f32` (an
        // `extern struct` may not hold a vector). Same memory order either way:
        // no transpose (docs/RENDERING.md → "Traps").
        var uniforms: OverlayUniforms = .{ .view_proj = undefined, .depth_scale = size.ratio() };
        inline for (0..4) |row| {
            uniforms.view_proj[row] = .{ view_proj[row][0], view_proj[row][1], view_proj[row][2], view_proj[row][3] };
        }
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniform_buffer, 0, @ptrCast(&uniforms), @sizeOf(OverlayUniforms));

        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "overlay", .length = 7 } };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &encoder_desc);

        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = self.surface.multisampled.?.view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = self.surface.resolved.?.view,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Discard,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const desc = wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "overlay", .length = 7 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = passes.beginRender(encoder, &desc);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, self.surface.depth_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.vertex_buffer, 0, @as(u64, total) * @sizeOf(Vertex));

        // Behind first, in front second: the visible part paints over the faded
        // one wherever they overlap on screen.
        const triangle_count: u32 = @intCast(batch.triangles.items.len);
        inline for ([_]usize{ 1, 0 }) |depth_index| {
            if (line_count > 0) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelines[depth_index][0]);
                wgpu.wgpuRenderPassEncoderDraw(pass, line_count, 1, 0, 0);
            }
            if (triangle_count > 0) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelines[depth_index][1]);
                wgpu.wgpuRenderPassEncoderDraw(pass, triangle_count, 1, line_count, 0);
            }
        }

        passes.endRender(pass);
        self.surface.composite(encoder, target_view);

        submit.submitEncoder(self.queue, encoder, "overlay");
    }

    /// Grow the vertex buffer to hold `wanted`, doubling. Called before any
    /// upload — never in the middle of one, which would release the buffer the
    /// already-written vertices live in (docs/RENDERING.md → "Traps").
    fn ensureVertexCapacity(self: *OverlayPipeline, wanted: u32) void {
        if (wanted <= self.vertex_capacity) return;
        var capacity = self.vertex_capacity;
        while (capacity < wanted) capacity *= 2;
        wgpu.wgpuBufferRelease(self.vertex_buffer);
        self.vertex_buffer = createVertexBuffer(self.device, capacity);
        self.vertex_capacity = capacity;
    }

    fn uploadVertices(self: *const OverlayPipeline, first: u32, vertices: []const Vertex) void {
        const bytes: []const u8 = @as([*]const u8, @ptrCast(vertices.ptr))[0 .. vertices.len * @sizeOf(Vertex)];
        wgpu.wgpuQueueWriteBuffer(self.queue, self.vertex_buffer, @as(u64, first) * @sizeOf(Vertex), bytes.ptr, bytes.len);
    }
};

fn createVertexBuffer(device: wgpu.WGPUDevice, capacity: u32) wgpu.WGPUBuffer {
    return createBuffer(
        device,
        "overlay_vertices",
        wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst,
        @as(u64, capacity) * @sizeOf(Vertex),
    );
}

fn createPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUPipelineLayout,
    color_format: wgpu.WGPUTextureFormat,
    depth: Depth,
    topology: wgpu.WGPUPrimitiveTopology,
) wgpu.WGPURenderPipeline {
    const attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = @offsetOf(Vertex, "color"), .shaderLocation = 1 },
    };
    const vertex_layout = wgpu.WGPUVertexBufferLayout{
        .arrayStride = @sizeOf(Vertex),
        .stepMode = wgpu.WGPUVertexStepMode_Vertex,
        .attributeCount = attributes.len,
        .attributes = &attributes,
    };

    const blend_state = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = color_format,
        .blend = &blend_state,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };

    const fragment_entry: []const u8 = switch (depth) {
        .in_front => "fs_main",
        .behind => "fs_occluded",
    };
    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "overlay", .length = 7 },
        .layout = layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = "vs_main", .length = 7 },
            .constantCount = 0,
            .constants = null,
            .bufferCount = 1,
            .buffers = &vertex_layout,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = topology,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            // A gizmo is seen from every side; nothing here has an inside.
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = overlay_surface.sample_count, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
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

fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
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

fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = usage,
        .size = @max(size, @sizeOf(Vertex)), // never a zero-size buffer
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

test {
    _ = @import("overlay_render_tests.zig");
    // The batch's own tests (it moved out of this file, 2026-09-24).
    _ = @import("overlay_batch.zig");
}
