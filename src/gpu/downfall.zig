//! **Rain, snow and sand, on the graphics card** (docs/RENDERING.md → "Rain,
//! snow and sand"): the map from above, the compute pass that places and lights
//! every drop, and the one draw that shows them. `shaders/downfall.wgsl` says
//! how, `environment/downfall.zig` holds the numbers, and `world_downfall.zig`
//! asks for them.
//!
//! **While nothing falls there is nothing**: no pipeline, no texture, no
//! buffer, and what was held is given back in the frame that has none.
//!
//! **The map belongs to one view**, by the name its host gives it, as the
//! clouds do, and is drawn again only when the camera has left its middle or a
//! caster in it changed. A picture by itself has its own, drawn for it.
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const gpu_errors = @import("gpu_errors.zig");
const gpu_types = @import("gpu_types.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const air = @import("air.zig");
const math = @import("../math/vec.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const numbers = @import("../environment/downfall.zig");
const log = @import("../util/log.zig").scoped(.render);

pub const ViewName = air.ViewName;
const Above = numbers.Above;

const picture_slot = air.max_views;
const slot_count = air.max_views + 1;
/// A map no view asked for in this many frames gives its texture back.
const map_patience = 240;
const map_format = wgpu.WGPUTextureFormat_Depth32Float;
/// `FallDrop` in `shaders/downfall_frame.wgsl`.
const drop_bytes = 48;
const whole = std.math.maxInt(u64);

/// `FallFrame` in `shaders/downfall_frame.wgsl`.
pub const Params = extern struct {
    view_proj: [16]f32,
    eye: [4]f32,
    eye_velocity: [4]f32,
    up: [4]f32,
    map_u: [4]f32,
    map_v: [4]f32,
    map_up: [4]f32,
    /// `.w` is `begin`'s to fill.
    map: [4]f32,
    splash: [4]f32,
    drawn: [4]f32,
    count: [4]u32,
    layers: [numbers.most_layers]numbers.Layer,
};

comptime {
    std.debug.assert(@sizeOf(numbers.Layer) == 80);
    std.debug.assert(@sizeOf(Params) == 224 + 80 * numbers.most_layers);
}

/// One frame of one view.
pub const Frame = struct {
    view: ViewName,
    world_identity: u64,
    texels: u32,
    above: Above,
    /// Drops in all layers; 0 when nothing falls and the ground is still wet.
    total: u32,
    params: Params,
};

/// One view's map from above.
pub const Map = struct {
    name: ViewName,
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,
    /// The same numbers for the lit surfaces (`env_rain_map` in `pbr.wgsl`),
    /// which have no texture binding left; copied whenever the map is drawn.
    numbers: wgpu.WGPUBuffer = null,
    made: u32 = 0,
    texels: u32,
    above: Above,
    world_identity: u64,
    /// The casters' mark when it was drawn, and how often the ground was made
    /// (`world_downfall.zig`); null has to be drawn.
    mark: ?[2]u64 = null,
    last_used: u64 = 0,

    /// As `ForwardPipeline.bindRainMap` takes it.
    pub fn forGround(self: *const Map) forward.RainMap {
        return .{ .buffer = self.numbers, .size = bytesOf(self.texels), .made = self.made };
    }

    fn free(self: *Map) void {
        if (self.numbers != null) {
            wgpu.wgpuBufferDestroy(self.numbers);
            wgpu.wgpuBufferRelease(self.numbers);
        }
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) {
            wgpu.wgpuTextureDestroy(self.texture);
            wgpu.wgpuTextureRelease(self.texture);
        }
        self.* = undefined;
    }
};

fn bytesOf(texels: u32) u64 {
    return @as(u64, texels) * texels * @sizeOf(f32);
}

/// A picture drops are drawn over: whether it holds light or what the screen
/// shows, and whether it is the whole one, for which the scene's depth is looked
/// up by the drawn pixel.
pub const Picture = struct { light: bool, whole: bool = false };

/// What a driver has to compile, apart from what takes memory: a host that
/// warmed up keeps it over a dry hour, so that no shower compiles it again.
const Compiled = struct {
    scene_layout: wgpu.WGPUBindGroupLayout,
    place_layout: wgpu.WGPUBindGroupLayout,
    show_layout: wgpu.WGPUBindGroupLayout,
    place: wgpu.WGPUComputePipeline,
    /// The same with the scene's depth beside them, which is of another size than
    /// a whole picture.
    whole_layout: wgpu.WGPUBindGroupLayout,
    /// By whether the picture is whole, and whether it holds light; made when a
    /// frame asks for one, or by `warmUp`.
    show: [2][2]wgpu.WGPURenderPipeline = .{ .{ null, null }, .{ null, null } },

    fn init(device: wgpu.WGPUDevice) Compiled {
        const uniform = wgpu.WGPUBufferBindingType_Uniform;
        const scene_layout = air.sceneLayout(device, "rain_scene_bgl");
        var written = air.bufferEntry(10, wgpu.WGPUBufferBindingType_Storage);
        written.visibility = wgpu.WGPUShaderStage_Compute;
        const place_layout = air.groupLayout(device, "rain_place_bgl", &.{
            air.bufferEntry(8, uniform),
            air.textureEntry(9, wgpu.WGPUTextureSampleType_Depth, wgpu.WGPUTextureViewDimension_2D),
            written,
        });
        var shown = [_]wgpu.WGPUBindGroupLayoutEntry{
            air.bufferEntry(0, uniform),
            air.bufferEntry(1, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
        };
        for (&shown) |*entry| entry.visibility = wgpu.WGPUShaderStage_Vertex;
        var depth = air.textureEntry(2, wgpu.WGPUTextureSampleType_Depth, wgpu.WGPUTextureViewDimension_2D);
        depth.visibility = wgpu.WGPUShaderStage_Fragment;
        var over_whole = [_]wgpu.WGPUBindGroupLayoutEntry{ shown[0], shown[1], depth };
        over_whole[0].visibility = wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment;
        return .{
            .scene_layout = scene_layout,
            .place_layout = place_layout,
            .show_layout = air.groupLayout(device, "rain_show_bgl", &shown),
            .whole_layout = air.groupLayout(device, "rain_whole_bgl", &over_whole),
            .place = air.computePipeline(device, "rain_drops", place_source, "cs_downfall", &.{ scene_layout, place_layout }),
        };
    }

    /// The pipeline that draws into a picture of `format`.
    fn showing(self: *Compiled, device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat, picture: Picture) wgpu.WGPURenderPipeline {
        const slot = &self.show[@intFromBool(picture.whole)][@intFromBool(picture.light)];
        if (slot.* == null) slot.* = if (picture.whole)
            createShowPipeline(device, self.whole_layout, format, if (picture.light) "fs_downfall_whole_hdr" else "fs_downfall_whole", false)
        else
            createShowPipeline(device, self.show_layout, format, if (picture.light) "fs_downfall_hdr" else "fs_downfall", true);
        return slot.*;
    }

    fn deinit(self: *Compiled) void {
        pipeline_share.releaseComputePipeline(self.place);
        for (self.show) |by_light| for (by_light) |pipeline| if (pipeline != null) pipeline_share.releaseRenderPipeline(pipeline);
        for ([_]wgpu.WGPUBindGroupLayout{ self.scene_layout, self.place_layout, self.show_layout, self.whole_layout }) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }
};

const Pipelines = struct {
    params: wgpu.WGPUBuffer,
    /// The map's matrix, as a shadow pass has its light's.
    map_params: wgpu.WGPUBuffer,
    map_group: wgpu.WGPUBindGroup,
    scene_group: wgpu.WGPUBindGroup = null,
    scene_generation: u64 = 0,
    place_group: wgpu.WGPUBindGroup = null,
    /// The map `place_group` reads.
    placed: wgpu.WGPUTextureView = null,
    show_group: wgpu.WGPUBindGroup = null,
    drops: wgpu.WGPUBuffer = null,
    room: u32 = 0,

    fn init(device: wgpu.WGPUDevice, scene: *const forward.ForwardPipeline) Pipelines {
        const written_to = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst;
        const map_params = air.createBuffer(device, "rain_map_view", written_to, 64);
        return .{
            .params = air.createBuffer(device, "rain_params", written_to, @sizeOf(Params)),
            .map_params = map_params,
            .map_group = air.group(device, "rain_map_bg", scene.shadow_bind_group_layout, &.{air.bufferBinding(0, map_params, 64)}),
        };
    }

    fn deinit(self: *Pipelines) void {
        self.dropGroups();
        for ([_]wgpu.WGPUBindGroup{ self.scene_group, self.map_group }) |held| if (held != null) wgpu.wgpuBindGroupRelease(held);
        for ([_]wgpu.WGPUBuffer{ self.params, self.map_params, self.drops }) |buffer| if (buffer != null) {
            wgpu.wgpuBufferDestroy(buffer);
            wgpu.wgpuBufferRelease(buffer);
        };
        self.* = undefined;
    }

    fn dropGroups(self: *Pipelines) void {
        for ([_]wgpu.WGPUBindGroup{ self.place_group, self.show_group }) |held| if (held != null) wgpu.wgpuBindGroupRelease(held);
        self.place_group = null;
        self.show_group = null;
        self.placed = null;
    }

    /// Room for `total` drops, and not for many more: a change of weather has
    /// two kinds for a while.
    fn hold(self: *Pipelines, device: wgpu.WGPUDevice, total: u32) void {
        if (self.room == total) return;
        self.dropGroups();
        if (self.drops != null) {
            wgpu.wgpuBufferDestroy(self.drops);
            wgpu.wgpuBufferRelease(self.drops);
        }
        self.drops = null;
        self.room = total;
        if (total == 0) return;
        self.drops = air.createBuffer(device, "rain_drops", wgpu.WGPUBufferUsage_Storage, @as(u64, total) * drop_bytes);
    }
};

const place_source = air.light_source ++ @embedFile("../shaders/downfall_frame.wgsl") ++ @embedFile("../shaders/downfall.wgsl");
const show_source = @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/downfall_frame.wgsl") ++ @embedFile("../shaders/downfall_draw.wgsl");

pub const Downfall = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    compiled: ?Compiled = null,
    /// `compiled` stays when nothing falls (`warmUp`).
    warm: bool = false,
    pipelines: ?Pipelines = null,
    maps: [slot_count]?Map = @splat(null),
    /// The map of the frame `begin` readied, until `show`.
    begun: ?usize = null,
    total: u32 = 0,
    /// What the map is drawn from this frame, if it is, and the mark it has then.
    casters: []const forward.DrawCommand = &.{},
    /// Water that blends: no caster, and what falls ends there all the same.
    waters: []const forward.DrawCommand = &.{},
    redraw: ?[2]u64 = null,
    /// It is drawn among the kept shadow maps, by whoever lists those casters.
    planned: bool = false,
    frame: u64 = 0,
    /// Something failed: nothing falls from this renderer any more.
    broken: bool = false,
    /// Maps drawn, ever: what a test reads.
    maps_drawn: u32 = 0,
    maps_made: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Downfall {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *Downfall) void {
        self.warm = false;
        self.release();
    }

    /// Compile now what the first drop would wait for, and keep it; `whole`: over
    /// a picture that is rebuilt or made larger, too.
    pub fn warmUp(self: *Downfall, scene: *const forward.ForwardPipeline, over_whole: bool) void {
        if (self.broken) return;
        self.warm = true;
        if (self.compiled == null) self.compiled = .init(self.device);
        for ([_]wgpu.WGPUTextureFormat{ scene.surface_format, scene.hdr_format }, [_]bool{ false, true }) |format, light| {
            _ = self.compiled.?.showing(self.device, format, .{ .light = light });
            if (over_whole) _ = self.compiled.?.showing(self.device, format, .{ .light = light, .whole = true });
        }
    }

    /// Nothing falls (any more): give everything back.
    pub fn release(self: *Downfall) void {
        self.begun = null;
        self.redraw = null;
        self.casters = &.{};
        self.waters = &.{};
        for (&self.maps) |*slot| {
            if (slot.*) |*map| map.free();
            slot.* = null;
        }
        if (self.pipelines) |*pipelines| pipelines.deinit();
        self.pipelines = null;
        if (self.warm) return;
        if (self.compiled) |*compiled| compiled.deinit();
        self.compiled = null;
    }

    pub fn holdsMemory(self: *const Downfall) bool {
        return self.pipelines != null;
    }

    /// What is on the card (`held_memory.zig`).
    pub const Held = struct {
        maps: [slot_count]wgpu.WGPUTexture = @splat(null),
        numbers: [slot_count]wgpu.WGPUBuffer = @splat(null),
        buffers: [3]wgpu.WGPUBuffer = @splat(null),
    };

    pub fn held(self: *const Downfall) Held {
        var all: Held = .{};
        for (&all.maps, &all.numbers, &self.maps) |*texture, *buffer, *slot| if (slot.*) |*map| {
            texture.* = map.texture;
            buffer.* = map.numbers;
        };
        if (self.pipelines) |*pipelines| all.buffers = .{ pipelines.params, pipelines.map_params, pipelines.drops };
        return all;
    }

    /// The map a frame of `view` reads that has it lie around `place`: over flat ground the
    /// one it has, while the place is still about its middle.
    pub fn aboveFor(self: *const Downfall, view: ViewName, world_identity: u64, place: [3]f32, ground: numbers.Ground) Above {
        const next: Above = .around(place, ground);
        if (view != .live or ground.radius > 0) return next;
        for (&self.maps) |*slot| {
            const map = if (slot.*) |*one| one else continue;
            if (!std.meta.eql(map.name, view) or map.world_identity != world_identity) continue;
            if (std.meta.eql(map.above.up, next.up) and map.above.stillAround(place)) return map.above;
        }
        return next;
    }

    /// Ready this frame; false when the card cannot.
    pub fn begin(self: *Downfall, frame: *const Frame, scene: *const forward.ForwardPipeline) bool {
        self.begun = null;
        self.redraw = null;
        if (self.broken) return false;
        self.frame += 1;
        const errors = gpu_errors.count();
        if (self.compiled == null) self.compiled = .init(self.device);
        if (self.pipelines == null) self.pipelines = .init(self.device, scene);
        const pipelines = &self.pipelines.?;
        const index = self.mapFor(frame);
        pipelines.hold(self.device, frame.total);
        const map = if (self.maps[index]) |*map| map else null;
        if (map == null or map.?.numbers == null or (pipelines.drops == null and frame.total > 0) or gpu_errors.count() != errors) {
            log.warn("the graphics card could not hold the scene's rain and snow; it draws without them", .{});
            self.warm = false;
            self.release();
            self.broken = true;
            return false;
        }
        map.?.last_used = self.frame;
        var params = frame.params;
        params.map[3] = @floatFromInt(frame.texels);
        wgpu.wgpuQueueWriteBuffer(self.queue, pipelines.params, 0, &params, @sizeOf(Params));
        self.begun = index;
        self.total = frame.total;
        return true;
    }

    /// The map this frame reads, or null in one without weather.
    pub fn mapOfFrame(self: *Downfall) ?*Map {
        return &self.maps[self.begun orelse return null].?;
    }

    /// The map is drawn this frame, and is then as new as `mark`.
    pub fn drawMap(self: *Downfall, mark: [2]u64) void {
        const map = self.mapOfFrame() orelse return;
        var matrix: math.Mat = undefined;
        for (&matrix, map.above.viewProj()) |*row, lane| row.* = lane;
        const bytes = math.matToBytes(matrix);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.pipelines.?.map_params, 0, &bytes, bytes.len);
        self.redraw = mark;
        self.planned = false;
    }

    /// A GPU error dropped the frame, and what it drew with it.
    pub fn lost(self: *Downfall) void {
        for (&self.maps) |*slot| if (slot.*) |*map| {
            map.mark = null;
        };
    }

    /// The map and the drops, into `encoder`: after the shadow passes, whose
    /// maps say which lamp reaches a drop.
    pub fn record(self: *Downfall, encoder: wgpu.WGPUCommandEncoder, scene: *const forward.ForwardPipeline) void {
        const map = self.mapOfFrame() orelse return;
        const pipelines = &self.pipelines.?;
        if (self.redraw) |mark| {
            // Among the kept shadow maps it has the casters by now, and no light has
            // the waters.
            if (!self.planned) {
                drawFromAbove(encoder, map.view, pipelines.map_group, scene, .{ self.casters, self.waters }, true);
            } else if (self.waters.len > 0) drawFromAbove(encoder, map.view, pipelines.map_group, scene, .{ &.{}, self.waters }, false);
            copyNumbers(encoder, map);
            map.mark = mark;
            self.maps_drawn +%= 1;
        }
        self.redraw = null;
        self.casters = &.{};
        self.waters = &.{};
        if (self.total == 0) return;
        const compiled = &self.compiled.?;
        if (pipelines.scene_group == null or pipelines.scene_generation != scene.scene_group_generation) {
            if (pipelines.scene_group != null) wgpu.wgpuBindGroupRelease(pipelines.scene_group);
            pipelines.scene_group = air.sceneGroup(self.device, compiled.scene_layout, scene);
            pipelines.scene_generation = scene.scene_group_generation;
        }
        if (pipelines.place_group == null or pipelines.placed != map.view) {
            if (pipelines.place_group != null) wgpu.wgpuBindGroupRelease(pipelines.place_group);
            pipelines.place_group = air.group(self.device, "rain_place_bg", compiled.place_layout, &.{
                air.bufferBinding(8, pipelines.params, whole),
                air.viewBinding(9, map.view),
                air.bufferBinding(10, pipelines.drops, whole),
            });
            pipelines.placed = map.view;
        }
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = air.label("rain_drops"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, compiled.place);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, pipelines.scene_group, 0, null);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, pipelines.place_group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, air.groups(self.total, 64), 1, 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }

    /// Whether this frame has drops that were placed and not shown yet.
    pub fn falls(self: *const Downfall) bool {
        return self.begun != null and self.total > 0;
    }

    /// The drops over `target`, tested against `depth` and leaving it as it is.
    pub fn show(self: *Downfall, target: wgpu.WGPUTextureView, depth: wgpu.WGPUTextureView, format: wgpu.WGPUTextureFormat, picture: Picture) void {
        if (self.falls()) self.lay(target, depth, format, picture);
        self.begun = null;
    }

    /// `show` in the middle of a frame, which has them again at its end: in the
    /// picture behind glass.
    pub fn lay(self: *Downfall, target: wgpu.WGPUTextureView, depth: wgpu.WGPUTextureView, format: wgpu.WGPUTextureFormat, picture: Picture) void {
        const pipelines = &self.pipelines.?;
        const compiled = &self.compiled.?;
        const pipeline = compiled.showing(self.device, format, picture);
        // The scene's depth is another one whenever the picture's size changes.
        const over_whole = if (picture.whole) air.group(self.device, "rain_whole_bg", compiled.whole_layout, &.{
            air.bufferBinding(0, pipelines.params, whole),
            air.bufferBinding(1, pipelines.drops, whole),
            air.viewBinding(2, depth),
        }) else null;
        defer if (over_whole != null) wgpu.wgpuBindGroupRelease(over_whole);
        if (!picture.whole and pipelines.show_group == null) pipelines.show_group = air.group(self.device, "rain_show_bg", compiled.show_layout, &.{
            air.bufferBinding(0, pipelines.params, whole),
            air.bufferBinding(1, pipelines.drops, whole),
        });
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = air.label("rain") });
        const color = wgpu.WGPURenderPassColorAttachment{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const tested = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = depth,
            .depthLoadOp = wgpu.WGPULoadOp_Undefined,
            .depthStoreOp = wgpu.WGPUStoreOp_Undefined,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(true),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = air.label(if (picture.whole) "rain_whole" else "rain"),
            .colorAttachmentCount = 1,
            .colorAttachments = &color,
            .depthStencilAttachment = if (picture.whole) null else &tested,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, if (picture.whole) over_whole else pipelines.show_group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, self.total * 6, 1, 0, 0);
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "rain");
    }

    /// The slot of the view's map, made when it is new, or of another size. A
    /// slot left null could not be made.
    fn mapFor(self: *Downfall, frame: *const Frame) usize {
        for (&self.maps) |*slot| {
            const map = if (slot.*) |*one| one else continue;
            if (self.frame - map.last_used <= map_patience) continue;
            self.drop(slot);
        }
        const index = if (frame.view == .live) self.liveSlot(frame.view) else picture_slot;
        if (self.maps[index]) |*map| {
            if (!std.meta.eql(map.name, frame.view) or map.texels != frame.texels) {
                self.drop(&self.maps[index]);
            } else {
                // A picture by itself knows nothing of the frames before it.
                const same = frame.view == .live and map.world_identity == frame.world_identity and std.meta.eql(map.above, frame.above);
                if (!same) map.mark = null;
                map.above = frame.above;
                map.world_identity = frame.world_identity;
                return index;
            }
        }
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .nextInChain = null,
            .label = air.label("rain_map"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = frame.texels, .height = frame.texels, .depthOrArrayLayers = 1 },
            .format = map_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (texture == null) return index;
        self.maps_made +%= 1;
        self.maps[index] = .{
            .made = self.maps_made,
            .name = frame.view,
            .texture = texture,
            .view = wgpu.wgpuTextureCreateView(texture, null),
            .numbers = air.createBuffer(self.device, "rain_map_numbers", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, bytesOf(frame.texels)),
            .texels = frame.texels,
            .above = frame.above,
            .world_identity = frame.world_identity,
        };
        return index;
    }

    fn drop(self: *Downfall, slot: *?Map) void {
        // A new view can stand at an old one's address.
        if (self.pipelines) |*pipelines| if (slot.*.?.view == pipelines.placed) pipelines.dropGroups();
        slot.*.?.free();
        slot.* = null;
    }

    /// The live view's own slot, else an empty one, else the one unused for
    /// longest.
    fn liveSlot(self: *const Downfall, name: ViewName) usize {
        var oldest: usize = 0;
        var empty: ?usize = null;
        for (self.maps[0..air.max_views], 0..) |slot, index| {
            const map = slot orelse {
                if (empty == null) empty = index;
                continue;
            };
            if (std.meta.eql(map.name, name)) return index;
            if (self.maps[oldest] == null or map.last_used < self.maps[oldest].?.last_used) oldest = index;
        }
        return empty orelse oldest;
    }
};

fn copyNumbers(encoder: wgpu.WGPUCommandEncoder, map: *const Map) void {
    const source = wgpu.WGPUTexelCopyTextureInfo{ .texture = map.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_DepthOnly };
    // A row of either size is whole 256ths, as a copy asks.
    const target = wgpu.WGPUTexelCopyBufferInfo{ .layout = .{ .offset = 0, .bytesPerRow = map.texels * @sizeOf(f32), .rowsPerImage = map.texels }, .buffer = map.numbers };
    wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &source, &target, &.{ .width = map.texels, .height = map.texels, .depthOrArrayLayers = 1 });
}

/// Every solid thing that casts and stands still in its own shape: no skinned
/// body, which would have the map drawn every frame, and no crowd, whose lists
/// are made for the eye and the lights.
pub fn stopsRain(draw: *const forward.DrawCommand) bool {
    return draw.cast_shadows and draw.indirect == null and draw.skin_vertex_buffer == null;
}

/// What stops rain, seen from above, in a map that is `empty` or over what it has.
fn drawFromAbove(encoder: wgpu.WGPUCommandEncoder, view: wgpu.WGPUTextureView, group: wgpu.WGPUBindGroup, scene: *const forward.ForwardPipeline, lists: [2][]const forward.DrawCommand, empty: bool) void {
    const attachment = wgpu.WGPURenderPassDepthStencilAttachment{
        .view = view,
        .depthLoadOp = if (empty) wgpu.WGPULoadOp_Clear else wgpu.WGPULoadOp_Load,
        .depthStoreOp = wgpu.WGPUStoreOp_Store,
        .depthClearValue = 1.0,
        .depthReadOnly = @intFromBool(false),
        .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
        .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
        .stencilClearValue = 0,
        .stencilReadOnly = @intFromBool(true),
    };
    const pass = passes.beginRender(encoder, &.{
        .nextInChain = null,
        .label = air.label("rain_map"),
        .colorAttachmentCount = 0,
        .colorAttachments = null,
        .depthStencilAttachment = &attachment,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    });
    var offset: u32 = 0;
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 1, &offset);
    var current: ?wgpu.WGPURenderPipeline = null;
    for (lists) |draws| for (draws) |*draw| {
        if (!stopsRain(draw)) continue;
        const cutout = draw.alpha_cutoff > 0;
        const pipeline = if (cutout) scene.cutout_shadow_pipeline else scene.shadow_pipeline;
        if (current == null or current.? != pipeline) {
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            current = pipeline;
        }
        if (cutout) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group orelse scene.default_material_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(gpu_types.InstanceData), @as(u64, draw.instance_count) * @sizeOf(gpu_types.InstanceData));
        if (draw.index_buffer) |indices| {
            wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, indices, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
            wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.instance_count, 0, 0, 0);
        } else wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.instance_count, 0, 0);
    };
    passes.endRender(pass);
}

fn createShowPipeline(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout, format: wgpu.WGPUTextureFormat, entry: []const u8, tests_depth: bool) wgpu.WGPURenderPipeline {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = air.label(show_source),
    };
    const module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = air.label("rain") });
    defer pipeline_share.releaseShaderModule(module);
    var held_desc = std.mem.zeroes(wgpu.WGPUPipelineLayoutDescriptor);
    held_desc.label = air.label("rain");
    held_desc.bindGroupLayoutCount = 1;
    held_desc.bindGroupLayouts = &layout;
    const pipeline_layout = pipeline_share.pipelineLayout(device, &held_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);
    // Its light is already multiplied by the share it hides.
    const over = wgpu.WGPUBlendComponent{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add };
    const blend = wgpu.WGPUBlendState{ .color = over, .alpha = over };
    const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = &blend, .writeMask = wgpu.WGPUColorWriteMask_All };
    const face = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(false),
        .depthCompare = wgpu.WGPUCompareFunction_LessEqual,
        .stencilFront = face,
        .stencilBack = face,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = air.label("rain"),
        .layout = pipeline_layout,
        .vertex = .{ .nextInChain = null, .module = module, .entryPoint = air.label("vs_downfall"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = if (tests_depth) &depth else null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = module, .entryPoint = air.label(entry), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
    });
}
