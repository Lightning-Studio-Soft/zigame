//! **What an effect does to the picture behind it and to the whole of it**
//! (docs/EFFECTS.md -> "Heat and shock waves", "Screen effects"): hot air and
//! shock waves bend it, a blast flashes, blurs and tints it. Each reads a copy
//! of the picture, made only in a picture that has such a thing.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_draw = @import("effects_draw.zig");
const effects_strips = @import("effects_strips.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const parts = @import("../effects/parts.zig");

const Growing = buffers.Growing;
const DrawKind = effects_draw.DrawKind;

const common = @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_depth.wgsl");
pub const bend_source = common ++ @embedFile("../shaders/effects_pixel.wgsl") ++ @embedFile("../shaders/effects_soft.wgsl") ++ @embedFile("../shaders/effects_bend.wgsl");
pub const screen_source = common ++ @embedFile("../shaders/effects_screen.wgsl");

/// How far each place is moved, and how far off what moves it is.
const offsets_format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_RGBA16Float;

/// The most screen effects one picture shows; the strongest have it.
pub const most_veils = 4;

const VeilData = extern struct {
    color: [3]f32 = .{ 0, 0, 0 },
    flash: f32 = 0,
    middle: [2]f32 = .{ 0.5, 0.5 },
    edge: f32 = 0,
    tint: f32 = 0,
    grey: f32 = 0,
    blur: f32 = 0,
    split: f32 = 0,
    share: f32 = 1,
};

const VeilsData = extern struct {
    count: [4]f32,
    list: [most_veils]VeilData = @splat(.{}),
};

comptime {
    std.debug.assert(@sizeOf(VeilData) == 48);
}

/// A part of the picture, in pixels.
pub const Rect = struct {
    left: u32,
    top: u32,
    width: u32,
    height: u32,

    /// The pixels `share` (left, top, right, bottom, from 0 to 1) touches.
    pub fn of(share: [4]f32, width: u32, height: u32) Rect {
        const wide: f32 = @floatFromInt(width);
        const high: f32 = @floatFromInt(height);
        const left: u32 = @intFromFloat(@floor(std.math.clamp(share[0], 0, 1) * wide));
        const top: u32 = @intFromFloat(@floor(std.math.clamp(share[1], 0, 1) * high));
        const right: u32 = @intFromFloat(@ceil(std.math.clamp(share[2], 0, 1) * wide));
        const bottom: u32 = @intFromFloat(@ceil(std.math.clamp(share[3], 0, 1) * high));
        return .{ .left = left, .top = top, .width = @min(right, width) -| left, .height = @min(bottom, height) -| top };
    }

    /// The same part of a picture half as large, a pixel more on each side.
    pub fn halved(self: Rect, width: u32, height: u32) Rect {
        const left = self.left / 2 -| 1;
        const top = self.top / 2 -| 1;
        return .{
            .left = left,
            .top = top,
            .width = @min((self.left + self.width) / 2 + 2, width) -| left,
            .height = @min((self.top + self.height) / 2 + 2, height) -| top,
        };
    }

    pub fn set(self: Rect, pass: wgpu.WGPURenderPassEncoder) void {
        wgpu.wgpuRenderPassEncoderSetScissorRect(pass, self.left, self.top, self.width, self.height);
    }

    pub fn empty(self: Rect) bool {
        return self.width == 0 or self.height == 0;
    }
};

/// A picture these passes write and read.
pub const Sheet = struct {
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,
    width: u32 = 0,
    height: u32 = 0,
    format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_Undefined,

    pub fn deinit(self: *Sheet) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) wgpu.wgpuTextureRelease(self.texture);
        self.* = .{};
    }

    pub fn ensure(self: *Sheet, device: wgpu.WGPUDevice, label: []const u8, width: u32, height: u32, format: wgpu.WGPUTextureFormat) void {
        if (self.texture != null and self.width == width and self.height == height and self.format == format) return;
        self.deinit();
        self.texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = buffers.view(label),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_RenderAttachment,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        self.view = wgpu.wgpuTextureCreateView(self.texture, null);
        self.width = width;
        self.height = height;
        self.format = format;
    }
};

/// The picture the effects are drawn onto.
pub const Onto = struct {
    view: wgpu.WGPUTextureView,
    format: wgpu.WGPUTextureFormat,
    depth: wgpu.WGPUTextureView,
    /// How straight on that depth's surfaces are seen (`effects_facing.zig`).
    facing: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    pub fn behind(self: *const Onto) effects_draw.Behind {
        return .{ .depth = self.depth, .facing = self.facing };
    }
};

/// Which places of the drawn particles bend: `instances` from `first` on.
pub const Bends = struct { first: u32, count: u32 };

pub const Screen = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    bend_layout: wgpu.WGPUBindGroupLayout = null,
    screen_layout: wgpu.WGPUBindGroupLayout = null,
    bend_particles: wgpu.WGPURenderPipeline = null,
    bend_strips: wgpu.WGPURenderPipeline = null,
    copy: effects_draw.TwoPipelines = .{},
    bent: effects_draw.TwoPipelines = .{},
    veil: effects_draw.TwoPipelines = .{},
    behind: Sheet = .{},
    offsets: Sheet = .{},
    veils: Growing = .{ .label = "effects veils", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(VeilsData) },

    /// Nothing is made on the device before a picture needs it.
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Screen {
        return .{ .device = device, .queue = queue };
    }

    /// Give back its buffer and its sheets; the next picture asks for them
    /// again.
    pub fn letGo(self: *Screen) void {
        self.behind.deinit();
        self.offsets.deinit();
        self.veils.deinit();
    }

    pub fn deinit(self: *Screen) void {
        self.letGo();
        for ([_]wgpu.WGPURenderPipeline{ self.bend_particles, self.bend_strips }) |pipeline| if (pipeline != null) pipeline_share.releaseRenderPipeline(pipeline);
        for ([_]wgpu.WGPUBindGroupLayout{ self.bend_layout, self.screen_layout }) |layout| if (layout != null) pipeline_share.releaseBindGroupLayout(layout);
        self.copy.deinit();
        self.bent.deinit();
        self.veil.deinit();
        self.* = undefined;
    }

    fn prepare(self: *Screen) void {
        // (Given back with the sheets, unlike the rest.)
        _ = self.veils.ensure(self.device, 0, null);
        if (self.bend_layout != null) return;
        const vertex = wgpu.WGPUShaderStage_Vertex;
        const fragment = wgpu.WGPUShaderStage_Fragment;
        const binding = buffers.binding;
        self.bend_layout = buffers.layoutOf(self.device, "effects bend", &.{
            binding(0, vertex | fragment, .uniform),
            binding(1, vertex, .read),
            binding(2, vertex, .read),
            binding(3, vertex, .read),
            binding(4, vertex | fragment, .depth),
            binding(5, fragment, .pictures),
            binding(6, fragment, .pictures),
            binding(7, fragment, .linear),
            binding(8, vertex | fragment, .picture),
            binding(9, fragment, .linear),
        });
        self.screen_layout = buffers.layoutOf(self.device, "effects screen", &.{
            binding(0, fragment, .uniform),
            binding(1, fragment, .uniform),
            binding(2, fragment, .picture),
            binding(3, fragment, .picture),
            binding(4, fragment, .depth),
            binding(5, fragment, .linear),
        });
        const sum: wgpu.WGPUBlendState = .{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        };
        var kind: DrawKind = .{
            .label = "effects bend",
            .source = bend_source,
            .vertex = "vs_bend",
            .fragment = "fs_bend",
            .format = offsets_format,
            .blend = &sum,
            .layouts = &.{self.bend_layout},
            .in_world = false,
        };
        self.bend_particles = kind.pipeline(self.device);
        kind.vertex = "vs_bend_strip";
        self.bend_strips = kind.pipeline(self.device);
    }

    /// Make what bending a picture of `format` takes, before something does.
    pub fn prepareBend(self: *Screen, format: wgpu.WGPUTextureFormat) void {
        self.prepare();
        _ = self.whole(&self.copy, "fs_copy", format);
        _ = self.whole(&self.bent, "fs_bent", format);
    }

    /// The same for what lies over the whole picture.
    pub fn prepareVeils(self: *Screen, format: wgpu.WGPUTextureFormat) void {
        self.prepare();
        _ = self.whole(&self.copy, "fs_copy", format);
        _ = self.whole(&self.veil, "fs_veil", format);
    }

    fn whole(self: *Screen, pipelines: *effects_draw.TwoPipelines, entry: []const u8, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        return pipelines.of(self.device, &.{
            .label = "effects screen",
            .source = screen_source,
            .vertex = "vs_whole",
            .fragment = entry,
            .format = format,
            .blend = null,
            .layouts = &.{self.screen_layout},
            .in_world = false,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
        });
    }

    fn screenGroup(self: *Screen, look: *const Growing, source: wgpu.WGPUTextureView, offsets: wgpu.WGPUTextureView, depth: wgpu.WGPUTextureView, sampler: wgpu.WGPUSampler) wgpu.WGPUBindGroup {
        return buffers.groupOf(self.device, "effects screen", self.screen_layout, &.{
            .{ .buffer = look },
            .{ .buffer = &self.veils },
            .{ .texture = source },
            .{ .texture = offsets },
            .{ .texture = depth },
            .{ .sampler = sampler },
        }, null);
    }

    /// One full-screen triangle within `rect`.
    fn cover(self: *Screen, encoder: wgpu.WGPUCommandEncoder, pipeline: wgpu.WGPURenderPipeline, group: wgpu.WGPUBindGroup, target: wgpu.WGPUTextureView, rect: Rect) void {
        _ = self;
        const pass = effects_draw.beginOn(encoder, "effects screen", target, null);
        rect.set(pass);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
    }

    /// `rect` of `onto` into `behind`.
    fn take(self: *Screen, encoder: wgpu.WGPUCommandEncoder, onto: *const Onto, look: *const Growing, sampler: wgpu.WGPUSampler, rect: Rect) void {
        self.behind.ensure(self.device, "effects behind", onto.width, onto.height, onto.format);
        const group = self.screenGroup(look, onto.view, onto.view, onto.depth, sampler);
        defer wgpu.wgpuBindGroupRelease(group);
        self.cover(encoder, self.whole(&self.copy, "fs_copy", onto.format), group, self.behind.view, rect);
    }

    /// Bend `rect` of the picture behind `bends`, some of what was gathered by
    /// `drawing`, and `bending`, some of `strips`; nothing outside of it is
    /// touched.
    pub fn bend(self: *Screen, encoder: wgpu.WGPUCommandEncoder, onto: *const Onto, drawing: *effects_draw.EffectsDraw, strips: *effects_strips.Strips, bends: []const Bends, bending: effects_strips.Strips.Pieces, pictures: *const effects_draw.PictureViews, rect: Rect) void {
        if (rect.empty() or bends.len == 0 and bending.count == 0) return;
        self.prepare();
        const width = (onto.width + 1) / 2;
        const height = (onto.height + 1) / 2;
        self.offsets.ensure(self.device, "effects offsets", width, height, offsets_format);
        _ = drawing.drawn.ensure(self.device, 0, null);
        _ = strips.lines.ensure(self.device, 0, null);
        _ = strips.pieces.ensure(self.device, 0, null);
        const group = buffers.groupOf(self.device, "effects bend", self.bend_layout, &.{
            .{ .buffer = &drawing.look },
            .{ .buffer = &drawing.drawn },
            .{ .buffer = &strips.lines },
            .{ .buffer = &strips.pieces },
            .{ .texture = onto.depth },
            .{ .texture = pictures.small },
            .{ .texture = pictures.large },
            .{ .sampler = pictures.sampler },
            .{ .texture = onto.facing },
            .{ .sampler = pictures.slanted },
        }, null);
        defer wgpu.wgpuBindGroupRelease(group);
        {
            var color = std.mem.zeroes(wgpu.WGPURenderPassColorAttachment);
            color.view = self.offsets.view;
            color.depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED;
            color.loadOp = wgpu.WGPULoadOp_Clear;
            color.storeOp = wgpu.WGPUStoreOp_Store;
            var desc = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
            desc.label = buffers.view("effects bend");
            desc.colorAttachmentCount = 1;
            desc.colorAttachments = &color;
            const pass = passes.beginRender(encoder, &desc);
            rect.halved(width, height).set(pass);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
            if (bends.len > 0) wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.bend_particles);
            for (bends) |stretch| wgpu.wgpuRenderPassEncoderDraw(pass, 4, stretch.count, 0, stretch.first);
            if (bending.count > 0) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.bend_strips);
                wgpu.wgpuRenderPassEncoderDraw(pass, 4, bending.count, 0, bending.first);
            }
            passes.endRender(pass);
        }
        self.take(encoder, onto, &drawing.look, pictures.sampler, rect);
        const seen = self.screenGroup(&drawing.look, self.behind.view, self.offsets.view, onto.depth, pictures.sampler);
        defer wgpu.wgpuBindGroupRelease(seen);
        self.cover(encoder, self.whole(&self.bent, "fs_bent", onto.format), seen, onto.view, rect);
    }

    /// Lay `list` over the whole picture. `as_light`: it is written as light,
    /// for the post pass.
    pub fn lay(self: *Screen, encoder: wgpu.WGPUCommandEncoder, onto: *const Onto, look: *const effects_draw.Look, look_buffer: *const Growing, list: []const parts.Veil, as_light: bool, sampler: wgpu.WGPUSampler) void {
        if (list.len == 0) return;
        self.prepare();
        // The post pass brings a light of one to about four fifths of white:
        // a flash is as bright as it takes.
        var data: VeilsData = .{ .count = .{ @floatFromInt(@min(list.len, most_veils)), if (as_light) 1.4 else 1, if (as_light) 4 else 1, 0 } };
        for (list[0..@min(list.len, most_veils)], data.list[0..@min(list.len, most_veils)]) |*from, *slot| {
            slot.* = .{
                .color = if (as_light) from.color else .{ encoded(from.color[0]), encoded(from.color[1]), encoded(from.color[2]) },
                .flash = from.flash,
                .middle = middleOf(look, from.middle),
                .edge = from.edge,
                .tint = from.tint,
                .grey = from.grey,
                .blur = from.blur,
                .split = from.split,
                .share = from.share,
            };
        }
        self.veils.write(self.queue, 0, std.mem.asBytes(&data));
        const all: Rect = .{ .left = 0, .top = 0, .width = onto.width, .height = onto.height };
        self.take(encoder, onto, look_buffer, sampler, all);
        const group = self.screenGroup(look_buffer, self.behind.view, self.behind.view, onto.depth, sampler);
        defer wgpu.wgpuBindGroupRelease(group);
        self.cover(encoder, self.whole(&self.veil, "fs_veil", onto.format), group, onto.view, all);
    }

    fn encoded(light: f32) f32 {
        return std.math.pow(f32, std.math.clamp(light, 0, 1), 1.0 / 2.2);
    }

    /// Where `place` is on the screen; its middle when that is far outside of
    /// it or behind the camera.
    fn middleOf(look: *const effects_draw.Look, place: [3]f32) [2]f32 {
        const view_proj = &look.view_proj;
        var clip: [4]f32 = undefined;
        for (&clip, 0..) |*lane, row| lane.* = view_proj[row] * place[0] + view_proj[4 + row] * place[1] + view_proj[8 + row] * place[2] + view_proj[12 + row];
        if (!(clip[3] > 1e-3)) return .{ 0.5, 0.5 };
        const out: [2]f32 = .{ 0.5 + 0.5 * clip[0] / clip[3], 0.5 - 0.5 * clip[1] / clip[3] };
        for (out) |lane| if (!(lane > -0.25 and lane < 1.25)) return .{ 0.5, 0.5 };
        return out;
    }
};

test {
    _ = @import("effects_screen_tests.zig");
}
