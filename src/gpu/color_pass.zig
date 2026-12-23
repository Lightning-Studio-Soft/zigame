//! **A player's own change of the picture's colours** (docs/CONTROLS.md →
//! "Colours"), over everything the game shows: the world, its labels and its
//! screens, already in one frame.
//!
//! The frame is drawn through the change (`runtime/color_vision.zig`, one
//! matrix over linear light) into a picture of this pass's own, and that one
//! copied back, so every host has it by painting the screens as it always did
//! (`screen_overlay.draw`). Nothing is made until somebody asks for it, and
//! with the option off not a byte of a frame moves.
const std = @import("std");
const wgpu = @import("wgpu");
const color_vision = @import("../runtime/color_vision.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit_mod = @import("submit.zig");
const world_renderer = @import("world_renderer.zig");
const log = @import("../util/log.zig").scoped(.gpu);

const ColorTarget = world_renderer.ColorTarget;

/// The matrix as the shader has it.
const Uniforms = extern struct {
    rows: [3][4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 48);
    }
};

pub const ColorPass = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    change: wgpu.WGPURenderPipeline,
    copy: wgpu.WGPURenderPipeline,
    uniforms: wgpu.WGPUBuffer,
    /// The changed picture on its way back; as large as the last frame.
    changed: ?ColorTarget = null,

    /// Ready for frames of `world_renderer.target_format`.
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) error{BufferCreate}!ColorPass {
        const uniforms = wgpu.wgpuDeviceCreateBuffer(device, &wgpu.WGPUBufferDescriptor{
            .nextInChain = null,
            .label = label,
            .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
            .size = @sizeOf(Uniforms),
            .mappedAtCreation = @intFromBool(false),
        }) orelse return error.BufferCreate;
        const layout = createLayout(device);
        return .{
            .device = device,
            .queue = queue,
            .layout = layout,
            .change = createPipeline(device, layout, "fs_change"),
            .copy = createPipeline(device, layout, "fs_copy"),
            .uniforms = uniforms,
        };
    }

    /// Before the device.
    pub fn deinit(self: *ColorPass) void {
        if (self.changed) |*target| target.deinit();
        pipeline_share.releaseRenderPipeline(self.change);
        pipeline_share.releaseRenderPipeline(self.copy);
        pipeline_share.releaseBindGroupLayout(self.layout);
        wgpu.wgpuBufferRelease(self.uniforms);
        self.* = undefined;
    }

    /// **The frame in `view` through `matrix`.** `view` is a whole frame that
    /// can be read as well as drawn into, as every `ColorTarget` is; a
    /// swapchain's own is not (`Presenter.readBack`).
    pub fn apply(self: *ColorPass, view: wgpu.WGPUTextureView, width: u32, height: u32, matrix: *const color_vision.Matrix) void {
        if (color_vision.isUnchanged(matrix) or width == 0 or height == 0) return;
        const changed = self.sized(width, height) orelse return;
        const uniforms = Uniforms{ .rows = matrix.* };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, &uniforms, @sizeOf(Uniforms));
        const there = self.bind(view) orelse return;
        defer wgpu.wgpuBindGroupRelease(there);
        const back = self.bind(changed.view) orelse return;
        defer wgpu.wgpuBindGroupRelease(back);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = label }) orelse return;
        draw(encoder, self.change, there, changed.view);
        draw(encoder, self.copy, back, view);
        submit_mod.submitEncoder(self.queue, encoder, "color change");
    }

    fn sized(self: *ColorPass, width: u32, height: u32) ?*const ColorTarget {
        if (self.changed) |*target| {
            if (target.width == width and target.height == height) return target;
            target.deinit();
            self.changed = null;
        }
        self.changed = ColorTarget.create(self.device, width, height) catch |err| {
            log.err("the player's colours are not shown: {s}", .{@errorName(err)});
            return null;
        };
        return &self.changed.?;
    }

    fn bind(self: *ColorPass, view: wgpu.WGPUTextureView) ?wgpu.WGPUBindGroup {
        var entries: [2]wgpu.WGPUBindGroupEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupEntry));
        entries[0].binding = 0;
        entries[0].textureView = view;
        entries[1].binding = 1;
        entries[1].buffer = self.uniforms;
        entries[1].size = @sizeOf(Uniforms);
        return wgpu.wgpuDeviceCreateBindGroup(self.device, &wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = label,
            .layout = self.layout,
            .entryCount = entries.len,
            .entries = &entries,
        });
    }
};

const label = wgpu.WGPUStringView{ .data = "color_change", .length = 12 };

fn draw(encoder: wgpu.WGPUCommandEncoder, pipeline: wgpu.WGPURenderPipeline, bind_group: wgpu.WGPUBindGroup, view: wgpu.WGPUTextureView) void {
    const attachment = wgpu.WGPURenderPassColorAttachment{
        .view = view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        // Every pixel is written.
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    };
    const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
        .nextInChain = null,
        .label = label,
        .colorAttachmentCount = 1,
        .colorAttachments = &attachment,
        .depthStencilAttachment = null,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    });
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, bind_group, 0, null);
    wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
}

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    // Zeroed first, as every layout here: the `*_Undefined` values are 1.
    var entries: [2]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
    entries[0].binding = 0;
    entries[0].visibility = wgpu.WGPUShaderStage_Fragment;
    entries[0].texture = .{
        .nextInChain = null,
        .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat,
        .viewDimension = wgpu.WGPUTextureViewDimension_2D,
        .multisampled = @intFromBool(false),
    };
    entries[1].binding = 1;
    entries[1].visibility = wgpu.WGPUShaderStage_Fragment;
    entries[1].buffer = .{
        .nextInChain = null,
        .type = wgpu.WGPUBufferBindingType_Uniform,
        .hasDynamicOffset = @intFromBool(false),
        .minBindingSize = @sizeOf(Uniforms),
    };
    return pipeline_share.bindGroupLayout(device, &wgpu.WGPUBindGroupLayoutDescriptor{
        .nextInChain = null,
        .label = label,
        .entryCount = entries.len,
        .entries = &entries,
    });
}

fn createPipeline(device: wgpu.WGPUDevice, bind_group_layout: wgpu.WGPUBindGroupLayout, fragment_entry: []const u8) wgpu.WGPURenderPipeline {
    const source = @embedFile("../shaders/color_change.wgsl");
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = .{ .data = source.ptr, .length = source.len },
    };
    const shader = pipeline_share.shaderModule(device, &wgpu.WGPUShaderModuleDescriptor{ .nextInChain = @ptrCast(&wgsl), .label = label });
    defer pipeline_share.releaseShaderModule(shader);
    const layouts = [_]wgpu.WGPUBindGroupLayout{bind_group_layout};
    const pipeline_layout = pipeline_share.pipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = label,
        .bindGroupLayoutCount = layouts.len,
        .bindGroupLayouts = &layouts,
    });
    defer pipeline_share.releasePipelineLayout(pipeline_layout);
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = world_renderer.target_format,
        .blend = null,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };
    return pipeline_share.renderPipeline(device, &wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = label,
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = .{ .data = "vs_main", .length = 7 },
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
            .entryPoint = .{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    });
}

test {
    _ = @import("color_pass_tests.zig");
}
