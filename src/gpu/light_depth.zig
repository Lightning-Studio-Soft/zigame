//! **The depth before the light** (docs/RENDERING.md → "The picture of the light"): what the
//! scene's own pass is about to draw that is solid, for the picture of the light that has bounced
//! (`light_picture.zig`). A pixel of a lit surface has its light from the texels of that picture
//! that show the same surface, so this depth has to be of the very pixels the scene shows: a wall
//! seen from its back isn't in it, nor what an alpha test or a fade takes away. The shadows'
//! passes draw all of those, so they can't do it.
//!
//! **And the way each of those pixels faces** (`faces_format`, `shaders/light_faces.wgsl`): smoothly,
//! by its vertices, and as its triangle does. A guess from the depth of the pixels around goes wrong
//! wherever a thing is a few pixels wide, as a lath, a page or a joint between two tiles.
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const forward = @import("forward_pipeline.zig");
const gltf = @import("../assets/gltf.zig");
const gpu_types = @import("gpu_types.zig");
const math = @import("../math/vec.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const trace_pass = @import("trace_pass.zig");

const DrawCommand = forward.DrawCommand;
const InstanceData = gpu_types.InstanceData;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const label = trace_pass.text;

const source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/light_faces.wgsl") ++ @embedFile("../shaders/light_depth.wgsl");

/// How the way a pixel faces is kept (`shaders/light_faces.wgsl`).
pub const faces_format = wgpu.WGPUTextureFormat_R32Uint;

/// What light_depth.wgsl knows of the camera, as far apart as the offsets of a uniform have to be.
const Camera = extern struct {
    view_proj: [16]f32,
    smoother: [4]f32,
    rest: [256 - 20 * @sizeOf(f32)]u8 = @splat(0),

    const told = @offsetOf(Camera, "rest");
};

/// What a draw may leave out of its triangles: nothing, what fades, or what its alpha says.
const Kind = enum { whole, fades, cuts };

/// Whether `draw` is in this depth. What isn't has pipelines that take the light in the air
/// (`PROBE_IN_AIR`): what blends, glass, a crowd's cards, and a game's own shader that throws
/// pixels away as only it knows.
pub fn holds(draw: *const DrawCommand) bool {
    if (draw.shadow_only or draw.translucent or draw.seesThrough()) return false;
    if (draw.custom) |custom| return !custom.shape.cuts;
    if (draw.indirect) |indirect| return indirect.seen != null;
    return true;
}

pub const LightDepth = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The camera twice: for what is as its numbers say, and for what may be smoother.
    camera: wgpu.WGPUBuffer,
    camera_layout: wgpu.WGPUBindGroupLayout,
    camera_group: wgpu.WGPUBindGroup,
    /// Its matrix alone, as a shadow pass has its light's: for a crowd.
    crowd_group: wgpu.WGPUBindGroup,
    /// One for every `placeOf`; null until `make`.
    pipelines: [pipeline_count]?wgpu.WGPURenderPipeline = @splat(null),

    pub const pipeline_count = 3 * 2 * 2;

    pub fn init(pipeline: *const forward.ForwardPipeline) LightDepth {
        const device = pipeline.device;
        const camera = wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = label("light_depth"), .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .size = @sizeOf([2]Camera) });
        var entry = compute.uniformBufferEntry(0);
        entry.visibility = wgpu.WGPUShaderStage_Vertex;
        entry.buffer.hasDynamicOffset = @intFromBool(true);
        entry.buffer.minBindingSize = Camera.told;
        const camera_layout = trace_pass.bindGroupLayout(device, "light_depth", &.{entry});
        return .{
            .device = device,
            .queue = pipeline.queue,
            .camera = camera,
            .camera_layout = camera_layout,
            .camera_group = trace_pass.bindGroup(device, "light_depth", camera_layout, &.{trace_pass.bufferEntry(0, camera, 0, Camera.told)}),
            .crowd_group = trace_pass.bindGroup(device, "light_depth", pipeline.shadow_bind_group_layout, &.{trace_pass.bufferEntry(0, camera, 0, @sizeOf([16]f32))}),
        };
    }

    /// Make the pipeline at `place`, on whatever thread.
    pub fn make(self: *LightDepth, base: forward.PipelineBase, place: usize) void {
        self.pipelines[place] = create(base, self.camera_layout, @fromBackingInt(@intCast(place / 4)), place & 2 != 0, place & 1 != 0);
    }

    fn placeOf(kind: Kind, skinned: bool, both_sides: bool) usize {
        return @as(usize, @backingInt(kind)) * 4 + @as(usize, if (skinned) 2 else 0) + @intFromBool(both_sides);
    }

    pub fn deinit(self: *LightDepth) void {
        for (self.pipelines) |held| if (held) |one| pipeline_share.releaseRenderPipeline(one);
        for ([_]wgpu.WGPUBindGroup{ self.camera_group, self.crowd_group }) |group| wgpu.wgpuBindGroupRelease(group);
        pipeline_share.releaseBindGroupLayout(self.camera_layout);
        trace_pass.dropBuffer(self.camera);
        self.* = undefined;
    }

    /// Where the camera of the next `record` stands.
    pub fn prepare(self: *LightDepth, view_proj: math.Mat) void {
        const matrix = math.matToColMajor(view_proj);
        const both = [2]Camera{ .{ .view_proj = matrix, .smoother = @splat(0) }, .{ .view_proj = matrix, .smoother = @splat(1) } };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.camera, 0, &both, @sizeOf(@TypeOf(both)));
    }

    /// Draw into `view` what the scene's pass will show of `draws`, and into `faces` the way it faces.
    pub fn record(self: *const LightDepth, encoder: wgpu.WGPUCommandEncoder, view: wgpu.WGPUTextureView, faces: wgpu.WGPUTextureView, scene: *const forward.ForwardPipeline, draws: []const DrawCommand) void {
        const color = wgpu.WGPURenderPassColorAttachment{
            .view = faces,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = view,
            .depthLoadOp = wgpu.WGPULoadOp_Clear,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{ .label = label("light_depth"), .colorAttachmentCount = 1, .colorAttachments = &color, .depthStencilAttachment = &attachment });
        const nowhere: u32 = 0;
        var sees: ?Sees = null;
        var current: wgpu.WGPURenderPipeline = null;
        // Whether group 1 holds joints, which every pipeline but a crowd's has there.
        var jointed = false;
        for (draws) |*draw| {
            // A coat has the light of the skin under it, and that is a draw of its own. Here the coat's draw would be the
            // bare body once for every layer, without the holes of a fade.
            if (!holds(draw) or draw.fur) continue;
            const wanted: Sees = if (draw.indirect != null) .crowd else if (scene.wet or maybeSmoother(draw)) .smoother else .told;
            if (sees != wanted) {
                const at: u32 = if (wanted == .smoother) @sizeOf(Camera) else 0;
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, if (wanted == .crowd) self.crowd_group else self.camera_group, 1, &at);
                sees = wanted;
            }
            const pipeline = if (draw.indirect) |indirect| indirect.seen.? else self.pipelineOf(draw);
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            if (draw.indirect) |indirect| {
                jointed = false;
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, indirect.main_group, 0, null);
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, draw.index_buffer.?, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
                wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, indirect.args, indirect.main_offset);
                continue;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(InstanceData), @as(u64, draw.instance_count) * @sizeOf(InstanceData));
            const skin = draw.skin_vertex_buffer;
            if (skin) |weights| wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, weights, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
            if (skin != null or !jointed) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, scene.joint_bind_group, 1, if (skin != null) &draw.joint_offset else &nowhere);
            jointed = true;
            if (kindOf(draw) == .cuts) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, draw.material_bind_group orelse scene.default_material_bind_group, 0, null);
            forward.encodeSeen(pass, draw);
        }
        passes.endRender(pass);
    }

    fn pipelineOf(self: *const LightDepth, draw: *const DrawCommand) wgpu.WGPURenderPipeline {
        // A game of 1.0's own shader shows one side, whatever its material says.
        const both = if (draw.custom) |custom| custom.shape.double_sided else draw.double_sided;
        return self.pipelines[placeOf(kindOf(draw), draw.skin_vertex_buffer != null, both)].?;
    }
};

/// Which camera is bound: a crowd's, or that of what is as rough as its numbers say, or may be smoother.
const Sees = enum { crowd, told, smoother };

/// Whether something may make `draw` smoother than the numbers of its instances say, which are all that
/// light_depth.wgsl reads: a map, water, a coat, or a game's own shader.
fn maybeSmoother(draw: *const DrawCommand) bool {
    return draw.roughness_map or draw.wear.wet or draw.custom != null or !draw.layers.eql(.empty);
}

fn kindOf(draw: *const DrawCommand) Kind {
    // Nor does one know of the alpha test.
    if (draw.alpha_cutoff > 0 and draw.custom == null) return .cuts;
    return if (draw.holes) .fades else .whole;
}

fn create(base: forward.PipelineBase, camera_layout: wgpu.WGPUBindGroupLayout, kind: Kind, skinned: bool, both_sides: bool) wgpu.WGPURenderPipeline {
    const module = forward.createShaderModule(base.device, "light_depth", source);
    defer pipeline_share.releaseShaderModule(module);
    const group_layouts = [_]wgpu.WGPUBindGroupLayout{ camera_layout, base.joints, base.material };
    const layout = pipeline_share.pipelineLayout(base.device, &.{ .label = label("light_depth"), .bindGroupLayoutCount = if (kind == .cuts) 3 else 2, .bindGroupLayouts = &group_layouts });
    defer pipeline_share.releasePipelineLayout(layout);
    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    // Its matrices, and what decides which of its pixels are there: every lane that
    // light_depth.wgsl reads.
    const lanes = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    var instance_attributes: [lanes.len]wgpu.WGPUVertexAttribute = undefined;
    for (&instance_attributes, lanes) |*attribute, lane| attribute.* = .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = lane * 16, .shaderLocation = 3 + lane };
    const skin_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attributes.len, .attributes = &instance_attributes },
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = skin_attributes.len, .attributes = &skin_attributes },
    };
    const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = keep,
        .stencilBack = keep,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
    };
    const target = wgpu.WGPUColorTargetState{ .format = faces_format, .writeMask = wgpu.WGPUColorWriteMask_All };
    const fragment = wgpu.WGPUFragmentState{
        .module = module,
        .entryPoint = label(switch (kind) {
            .whole => "fs_light_depth_whole",
            .fades => "fs_light_depth_fades",
            .cuts => "fs_light_depth_cuts",
        }),
        .targetCount = 1,
        .targets = &target,
    };
    return pipeline_share.renderPipeline(base.device, &.{
        .label = label("light_depth"),
        .layout = layout,
        .vertex = .{ .module = module, .entryPoint = label(if (skinned) "vs_light_depth_skin" else "vs_light_depth"), .bufferCount = if (skinned) 3 else 2, .buffers = &buffers },
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = if (both_sides) wgpu.WGPUCullMode_None else wgpu.WGPUCullMode_Back },
        .depthStencil = &depth,
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &fragment,
    });
}

test {
    _ = @import("light_depth_tests.zig");
}
