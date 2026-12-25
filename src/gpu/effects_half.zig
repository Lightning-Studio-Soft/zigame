//! **Soft pictures at half the resolution** (docs/EFFECTS.md -> "Budgets"): a
//! puff that fills the screen has a picture of 128 pixels, so half the pixels
//! across and down show all there is in it, for a quarter of the price. Such
//! things are drawn onto a small picture of their own, against a small copy of
//! the world's depth, and laid over the world before the rest is drawn:
//! sparks, beams and whatever is small stay as sharp as they were.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_draw = @import("effects_draw.zig");
const effects_facing = @import("effects_facing.zig");
const effects_screen = @import("effects_screen.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");

const Growing = buffers.Growing;
const Look = effects_draw.Look;
const Onto = effects_screen.Onto;
const Rect = effects_screen.Rect;

pub const source = @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_facing.wgsl") ++ @embedFile("../shaders/effects_half.wgsl");

/// What the small picture is written in: light, and how solid it is.
pub const format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_RGBA16Float;
const depth_format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_Depth32Float;

/// Pictures without it after which its room is given back.
const kept_pictures = 300;

pub const Half = struct {
    device: wgpu.WGPUDevice,
    shrink_layout: wgpu.WGPUBindGroupLayout = null,
    lay_layout: wgpu.WGPUBindGroupLayout = null,
    shrink: wgpu.WGPURenderPipeline = null,
    over: effects_draw.TwoPipelines = .{},
    picture: effects_screen.Sheet = .{},
    depth: effects_screen.Sheet = .{},
    facing: effects_screen.Sheet = .{},
    look: Growing = .{ .label = "effects half look", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(Look) },
    /// Pictures since something was drawn onto it.
    idle: u32 = 0,

    /// Nothing is made on the device before a picture needs it.
    pub fn init(device: wgpu.WGPUDevice) Half {
        return .{ .device = device };
    }

    /// Give back its buffer and its sheets; the next picture that needs them
    /// asks for them again.
    pub fn letGo(self: *Half) void {
        self.picture.deinit();
        self.depth.deinit();
        self.facing.deinit();
        self.look.deinit();
    }

    pub fn deinit(self: *Half) void {
        self.letGo();
        if (self.shrink != null) pipeline_share.releaseRenderPipeline(self.shrink);
        for ([_]wgpu.WGPUBindGroupLayout{ self.shrink_layout, self.lay_layout }) |layout| if (layout != null) pipeline_share.releaseBindGroupLayout(layout);
        self.over.deinit();
        self.* = undefined;
    }

    /// What is behind what is drawn onto the small picture.
    pub fn behind(self: *const Half) effects_draw.Behind {
        return .{ .depth = self.depth.view, .facing = self.facing.view };
    }

    pub fn prepare(self: *Half) void {
        if (self.shrink != null) return;
        const fragment = wgpu.WGPUShaderStage_Fragment;
        self.shrink_layout = buffers.layoutOf(self.device, "effects half depth", &.{ buffers.binding(0, fragment, .uniform), buffers.binding(1, fragment, .depth) });
        self.lay_layout = buffers.layoutOf(self.device, "effects half", &.{
            buffers.binding(0, fragment, .uniform),
            buffers.binding(1, fragment, .depth),
            buffers.binding(2, fragment, .depth),
            buffers.binding(3, fragment, .picture),
            buffers.binding(4, fragment, .picture),
            buffers.binding(5, fragment, .picture),
        });
        const kind: effects_draw.DrawKind = .{
            .label = "effects half depth",
            .source = source,
            .vertex = "vs_all",
            .fragment = "fs_shrink",
            .format = effects_facing.format,
            .blend = null,
            .layouts = &.{self.shrink_layout},
            .writes_depth = true,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
        };
        self.shrink = kind.pipeline(self.device);
    }

    pub fn pipelineFor(self: *Half, onto: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        self.prepare();
        return self.over.of(self.device, &.{
            .label = "effects half",
            .source = source,
            .vertex = "vs_all",
            .fragment = "fs_lay",
            .format = onto,
            .layouts = &.{self.lay_layout},
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
        });
    }

    /// What sees the small picture of the one `full` sees. One of its pixels is
    /// two of the world's, also at the end of an odd row: the last one lies half
    /// over the picture's edge, so the camera sees that little past it. (A viewport
    /// that ends in the middle of the last pixels leaves them empty on a card that
    /// cuts there to the letter.)
    pub fn setLook(self: *Half, queue: wgpu.WGPUQueue, full: *const Look) void {
        var look = full.*;
        look.size[0] *= 0.5;
        look.size[1] *= 0.5;
        const across = look.size[0] / @ceil(look.size[0]);
        const down = look.size[1] / @ceil(look.size[1]);
        for (0..4) |column| {
            const lanes = look.view_proj[column * 4 ..][0..4];
            lanes[0] = lanes[0] * across - lanes[3] * (1 - across);
            lanes[1] = lanes[1] * down + lanes[3] * (1 - down);
        }
        look.right[3] *= 2;
        look.up[3] = effects_draw.only_coarse;
        _ = self.look.ensure(self.device, 0, null);
        self.look.write(queue, 0, std.mem.asBytes(&look));
    }

    /// Begin the small picture of `rect` of `onto`, which `full` sees (`whole`
    /// on the device): what is drawn in the pass this returns is seen by
    /// `look` and tested against `depth`.
    pub fn begin(self: *Half, encoder: wgpu.WGPUCommandEncoder, queue: wgpu.WGPUQueue, onto: *const Onto, full: *const Look, whole: *const Growing, rect: Rect) wgpu.WGPURenderPassEncoder {
        self.prepare();
        self.idle = 0;
        const width = (onto.width + 1) / 2;
        const height = (onto.height + 1) / 2;
        self.picture.ensure(self.device, "effects half", width, height, format);
        self.depth.ensure(self.device, "effects half depth", width, height, depth_format);
        self.facing.ensure(self.device, "effects half surfaces", width, height, effects_facing.format);
        self.setLook(queue, full);

        var depth = std.mem.zeroes(wgpu.WGPURenderPassDepthStencilAttachment);
        depth.view = self.depth.view;
        depth.depthLoadOp = wgpu.WGPULoadOp_Clear;
        depth.depthStoreOp = wgpu.WGPUStoreOp_Store;
        depth.depthClearValue = 1;
        depth.stencilReadOnly = @intFromBool(true);
        var color = std.mem.zeroes(wgpu.WGPURenderPassColorAttachment);
        color.view = self.facing.view;
        color.depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED;
        color.loadOp = wgpu.WGPULoadOp_Clear;
        color.storeOp = wgpu.WGPUStoreOp_Store;
        var desc = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
        desc.label = buffers.view("effects half depth");
        desc.colorAttachmentCount = 1;
        desc.colorAttachments = &color;
        desc.depthStencilAttachment = &depth;
        const small = rect.halved(width, height);
        {
            const group = buffers.groupOf(self.device, "effects half depth", self.shrink_layout, &.{ .{ .buffer = whole }, .{ .texture = onto.depth } }, null);
            defer wgpu.wgpuBindGroupRelease(group);
            const pass = passes.beginRender(encoder, &desc);
            defer passes.endRender(pass);
            small.set(pass);
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.shrink);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        }

        color.view = self.picture.view;
        depth = std.mem.zeroes(wgpu.WGPURenderPassDepthStencilAttachment);
        depth.view = self.depth.view;
        depth.depthReadOnly = @intFromBool(true);
        depth.stencilReadOnly = @intFromBool(true);
        desc.label = buffers.view("effects half");
        const pass = passes.beginRender(encoder, &desc);
        small.set(pass);
        return pass;
    }

    /// Lay what was drawn over `rect` of `onto`, in `pass`. `look` is the
    /// whole picture's.
    pub fn lay(self: *Half, pass: wgpu.WGPURenderPassEncoder, onto: *const Onto, look: *const Growing, rect: Rect) void {
        const group = buffers.groupOf(self.device, "effects half", self.lay_layout, &.{
            .{ .buffer = look },
            .{ .texture = onto.depth },
            .{ .texture = self.depth.view },
            .{ .texture = self.picture.view },
            .{ .texture = onto.facing },
            .{ .texture = self.facing.view },
        }, null);
        defer wgpu.wgpuBindGroupRelease(group);
        rect.set(pass);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelineFor(onto.format));
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        const all: Rect = .{ .left = 0, .top = 0, .width = onto.width, .height = onto.height };
        all.set(pass);
    }

    /// A picture went by without it.
    pub fn rest(self: *Half) void {
        self.idle +|= 1;
        if (self.idle == kept_pictures) self.letGo();
    }
};

test {
    _ = @import("effects_half_tests.zig");
    _ = @import("effects_soft_tests.zig");
    _ = @import("effects_ball_tests.zig");
}
