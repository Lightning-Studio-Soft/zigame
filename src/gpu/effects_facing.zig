//! **How straight on every surface is seen** that an effect may touch, and
//! which way it looks (docs/EFFECTS.md -> "How it runs"): one small pass over
//! the part of the picture effects are in. What is soft reads it for each of
//! its pixels; doing that sum there instead is five looks at the world's
//! depth, over and over where puffs lie on puffs.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_draw = @import("effects_draw.zig");
const effects_screen = @import("effects_screen.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");

pub const source = @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_facing.wgsl") ++ @embedFile("../shaders/effects_face.wgsl");

pub const format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_RGBA8Unorm;

pub const Facing = struct {
    device: wgpu.WGPUDevice,
    layout: wgpu.WGPUBindGroupLayout = null,
    pipeline: wgpu.WGPURenderPipeline = null,
    sheet: effects_screen.Sheet = .{},

    /// Nothing is made on the device before a picture needs it.
    pub fn init(device: wgpu.WGPUDevice) Facing {
        return .{ .device = device };
    }

    pub fn deinit(self: *Facing) void {
        if (self.pipeline != null) pipeline_share.releaseRenderPipeline(self.pipeline);
        if (self.layout != null) pipeline_share.releaseBindGroupLayout(self.layout);
        self.sheet.deinit();
        self.* = undefined;
    }

    pub fn prepare(self: *Facing) void {
        if (self.pipeline != null) return;
        const fragment = wgpu.WGPUShaderStage_Fragment;
        self.layout = buffers.layoutOf(self.device, "effects surfaces", &.{
            buffers.binding(0, fragment, .uniform),
            buffers.binding(1, fragment, .depth),
        });
        const kind: effects_draw.DrawKind = .{
            .label = "effects surfaces",
            .source = source,
            .vertex = "vs_all",
            .fragment = "fs_face",
            .format = format,
            .blend = null,
            .layouts = &.{self.layout},
            .in_world = false,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
        };
        self.pipeline = kind.pipeline(self.device);
    }

    /// Work it out for `rect` of a picture `width` by `height`, seen by `look`,
    /// whose depth is `depth`.
    pub fn of(self: *Facing, encoder: wgpu.WGPUCommandEncoder, look: *const buffers.Growing, depth: wgpu.WGPUTextureView, width: u32, height: u32, rect: effects_screen.Rect) effects_draw.Behind {
        self.prepare();
        self.sheet.ensure(self.device, "effects surfaces", width, height, format);
        const behind: effects_draw.Behind = .{ .depth = depth, .facing = self.sheet.view };
        if (rect.empty()) return behind;
        const group = buffers.groupOf(self.device, "effects surfaces", self.layout, &.{ .{ .buffer = look }, .{ .texture = depth } }, null);
        defer wgpu.wgpuBindGroupRelease(group);
        var color = std.mem.zeroes(wgpu.WGPURenderPassColorAttachment);
        color.view = self.sheet.view;
        color.depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED;
        color.loadOp = wgpu.WGPULoadOp_Clear;
        color.storeOp = wgpu.WGPUStoreOp_Store;
        color.clearValue = .{ .r = 1, .g = 0.5, .b = 0.5, .a = 1 };
        var desc = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
        desc.label = buffers.view("effects surfaces");
        desc.colorAttachmentCount = 1;
        desc.colorAttachments = &color;
        const pass = passes.beginRender(encoder, &desc);
        defer passes.endRender(pass);
        rect.set(pass);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        return behind;
    }
};
