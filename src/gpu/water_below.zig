//! What water one sees into does past its surface (docs/RENDERING.md → "Water one
//! sees into", "Under water"): the ground it has wetted, darker, and the whole
//! picture from a camera that is in it. Two full-screen passes, each made the
//! first time a frame has one.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const post_pipeline = @import("post_pipeline.zig");
const screen_pass = @import("screen_pass.zig");
const water_pipeline = @import("water_pipeline.zig");
const submit = @import("submit.zig");
const Plane = @import("../water/plane.zig").Plane;

const label = screen_pass.label;
const wet_src = @embedFile("../shaders/water_wet.wgsl");

/// Mirrors `Wet` in `water_wet.wgsl`.
pub const Wet = extern struct {
    from_clip: [16]f32,
    along: [4]f32,
    over: [4]f32,
    across: [4]f32,
    size: [4]f32,
    deep: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Wet) == 144);
    }

    /// By an `eye` that sees by `from_clip`: `strip` metres over the surface are as
    /// dark as what is under it for `deep` metres, `dark` of 0 to 1.
    pub fn of(plane: *const Plane, from_clip: [16]f32, eye: [3]f32, strip: f32, deep: f32, dark: f32) Wet {
        var seen = plane.*;
        for (&seen.middle, eye) |*lane, from| lane.* -= from;
        return .{
            .from_clip = from_clip,
            .along = axisOf(&seen, seen.right),
            .over = axisOf(&seen, seen.up),
            .across = axisOf(&seen, seen.ahead),
            .size = .{ plane.half[0], plane.half[1], strip, dark },
            .deep = .{ deep, 0, 0, 0 },
        };
    }
};

/// What turns a point of the world into how far along `way` it is from the middle.
pub fn axisOf(plane: *const Plane, way: [3]f32) [4]f32 {
    return .{ way[0], way[1], way[2], -(way[0] * plane.middle[0] + way[1] * plane.middle[1] + way[2] * plane.middle[2]) };
}

/// One in every `WaterPipelines`.
pub const Passes = struct {
    wet: ?One = null,

    /// A pass's layout, its numbers, and its pipelines by `[hdr]`.
    const One = struct {
        layout: wgpu.WGPUBindGroupLayout,
        numbers: wgpu.WGPUBuffer,
        module: wgpu.WGPUShaderModule,
        pipelines: [2]?wgpu.WGPURenderPipeline = .{ null, null },

        fn deinit(self: *One) void {
            for (self.pipelines) |pipeline| if (pipeline) |made| pipeline_share.releaseRenderPipeline(made);
            pipeline_share.releaseShaderModule(self.module);
            wgpu.wgpuBufferRelease(self.numbers);
            pipeline_share.releaseBindGroupLayout(self.layout);
        }
    };

    pub fn deinit(self: *Passes) void {
        if (self.wet) |*one| one.deinit();
        self.* = .{};
    }

    /// The buffers, for `held_memory.zig`.
    pub fn buffers(self: *const Passes) [1]wgpu.WGPUBuffer {
        return .{if (self.wet) |one| one.numbers else null};
    }

    /// Darken what `numbers` has wet in `picture`, by the scene's `depth`.
    pub fn drawWet(self: *Passes, owner: *const forward.ForwardPipeline, picture: wgpu.WGPUTextureView, numbers: *const Wet, hdr: bool) void {
        const one = self.wetOne(owner, hdr);
        // Of its own submit, so the next water's numbers are not this one's.
        wgpu.wgpuQueueWriteBuffer(owner.queue, one.numbers, 0, numbers, @sizeOf(Wet));
        const group = screen_pass.createGroup(owner.device, "water_wet", one.layout, &.{
            .{ .uniform = .{ .buffer = one.numbers, .size = @sizeOf(Wet) } },
            .{ .view = owner.depth_view },
        });
        defer wgpu.wgpuBindGroupRelease(group);
        over(owner, picture, "water_wet", one.pipelines[@intFromBool(hdr)].?, &.{group}, null);
    }

    pub fn hasWet(self: *const Passes, hdr: bool) bool {
        return if (self.wet) |*one| one.pipelines[@intFromBool(hdr)] != null else false;
    }

    /// What the ground is wetted with, there from here on.
    pub fn wetOne(self: *Passes, owner: *const forward.ForwardPipeline, hdr: bool) *One {
        const device = owner.device;
        if (self.wet == null) self.wet = .{
            .layout = screen_pass.createLayout(device, "water_wet", &.{ .uniform, .depth }),
            .numbers = screen_pass.createUniforms(device, "water_wet", @sizeOf(Wet)),
            .module = forward.createShaderModule(device, "water_wet", wet_src),
        };
        const one = &self.wet.?;
        const pipeline = &one.pipelines[@intFromBool(hdr)];
        if (pipeline.* == null) pipeline.* = pipelineOf(device, one.module, &.{one.layout}, "vs_wet", if (hdr) "fs_wet" else "fs_wet_shown", if (hdr) post_pipeline.hdr_format else owner.surface_format, &darkening, &.{});
        return one;
    }

    /// The picture from inside of a water, whose `group` has its numbers and the
    /// picture before it (`WaterPipelines.groupOf`).
    pub fn drawBelow(_: *Passes, owner: *forward.ForwardPipeline, picture: wgpu.WGPUTextureView, group: wgpu.WGPUBindGroup, hdr: bool) void {
        const pipeline = owner.water.own(owner, .under, hdr);
        const made = &owner.water.made.?;
        over(owner, picture, "water_below", pipeline, &.{ owner.scene_bind_group, made.lit, made.nothing, group }, null);
    }
};

/// The picture from inside of a water, by the `module` that holds its surface too.
pub fn createPipeline(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, groups: []const wgpu.WGPUBindGroupLayout, format: wgpu.WGPUTextureFormat, hdr: bool, switches: []const wgpu.WGPUConstantEntry) wgpu.WGPURenderPipeline {
    return pipelineOf(device, module, groups, "vs_water", if (hdr) "fs_below_hdr" else "fs_below", format, null, switches);
}

/// What is there times what is written; its alpha stays.
const darkening = wgpu.WGPUBlendState{
    .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Dst, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
    .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
};

/// One triangle over a picture of such a `format`, and with no `blend` in the place of
/// what is there.
pub fn pipelineOf(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, groups: []const wgpu.WGPUBindGroupLayout, vertex: []const u8, fragment: []const u8, format: wgpu.WGPUTextureFormat, blend: ?*const wgpu.WGPUBlendState, switches: []const wgpu.WGPUConstantEntry) wgpu.WGPURenderPipeline {
    const layout = pipeline_share.pipelineLayout(device, &.{ .label = label(vertex), .bindGroupLayoutCount = groups.len, .bindGroupLayouts = groups.ptr });
    defer pipeline_share.releasePipelineLayout(layout);
    const target = wgpu.WGPUColorTargetState{ .format = format, .blend = blend, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .label = label(vertex),
        .layout = layout,
        .vertex = .{ .module = module, .entryPoint = label(vertex) },
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &.{ .module = module, .entryPoint = label(fragment), .constantCount = switches.len, .constants = switches.ptr, .targetCount = 1, .targets = &target },
    });
}

/// Draw such a `pipeline` over `picture`. `constant` is what its blend may ask for.
pub fn over(owner: *const forward.ForwardPipeline, picture: wgpu.WGPUTextureView, name: []const u8, pipeline: wgpu.WGPURenderPipeline, groups: []const wgpu.WGPUBindGroup, constant: ?f32) void {
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(owner.device, &.{ .label = label(name) });
    const attachment = wgpu.WGPURenderPassColorAttachment{
        .view = picture,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .loadOp = wgpu.WGPULoadOp_Load,
        .storeOp = wgpu.WGPUStoreOp_Store,
    };
    const pass = passes.beginRender(encoder, &.{ .label = label(name), .colorAttachmentCount = 1, .colorAttachments = &attachment });
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    if (constant) |share| wgpu.wgpuRenderPassEncoderSetBlendConstant(pass, &.{ .r = share, .g = share, .b = share, .a = share });
    for (groups, 0..) |group, index| wgpu.wgpuRenderPassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
    wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    passes.endRender(pass);
    submit.submitEncoder(owner.queue, encoder, name);
}
