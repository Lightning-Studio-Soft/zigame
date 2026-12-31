//! **Air that light shines through** (docs/RENDERING.md): the textures and the
//! two compute passes behind `Environment.air`, between a frame's shadow passes
//! and its main pass. `shaders/air.wgsl` says what the passes do,
//! `environment/air.zig` holds the numbers.
//!
//! **Off, there is nothing**: no pipeline, no texture, no buffer, and a scene
//! that turns the air off gives everything back in that frame.
//!
//! **A history belongs to one view**, by the name its host gives it
//! (`ViewName`), never by the texture it is drawn into: a window's swapchain
//! hands out another one every frame. A picture by itself and the captures of
//! reflection probes have places of their own, so nothing drawn between two
//! frames of a window changes anything in it. It starts anew after a cut: another world, a
//! camera that jumped, time that ran back or stood still for long. A cell with
//! no history takes several samples instead of one, so a single picture is as
//! steady as a settled one.
//!
//! **An error turns the air off**, once and with a line in the log; the scene
//! draws on without it.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Builder = @import("pipeline_builder.zig").Builder;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const world_matrices_mod = @import("../scene/world_matrices.zig");
const numbers = @import("../environment/air.zig");
const sky_model = @import("../environment/sky_model.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const gpu_errors = @import("gpu_errors.zig");
const passes = @import("passes.zig");
const trace_pass = @import("trace_pass.zig");
const adapter_class = @import("adapter_class.zig");
const air_behind = @import("air_behind.zig");
const air_seen = @import("air_seen.zig");
const air_blocks = @import("air_blocks.zig");
const air_moves = @import("air_moves.zig");
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const log = @import("../util/log.zig").scoped(.render);

const Mat = math.Mat;
pub const Quality = numbers.Quality;
pub const Grid = numbers.Grid;

/// Views whose history is kept at once: a window, the editor's second view and
/// the pictures measured beside them.
pub const max_views = 3;
/// The slots after them: every picture taken by itself, and every reflection
/// probe's capture. Neither ever takes a named view's place.
const picture_slot = max_views;
const capture_slot = max_views + 1;
/// A view not drawn for this many renders gives its textures back.
const view_patience = 240;
/// Seconds of scene time between two frames past which the older says nothing.
const longest_step: f32 = 0.25;
/// Frames at rest past which a cell keeps no more of what it had.
const longest_rest = 1000;

/// A binding of all of a buffer.
const whole_buffer = std.math.maxInt(u64);

const cell_format = wgpu.WGPUTextureFormat_RGBA16Float;

/// `AirParams` in `shaders/air.wgsl`.
const Params = extern struct {
    rays: numbers.Rays,
    previous_view_proj: [16]f32,
    cells: [4]u32,
    jitter: [4]f32,
    color: [4]f32,
    wind: [4]f32,
    previous_eye: [4]f32,
    previous_forward: [4]f32,
    /// How many volumes there are, the light from all around, how many of
    /// `moves` there are, and the share of the older frame kept behind them.
    others: [4]f32,
    /// `Air.map_points`, `AirBlocks.across`, and `Frame.depth` where this frame has drawn what hides the most: 0 and 0 else.
    sun_map: [4]f32,
    /// Where the sun's blocks lie.
    sheet: air_blocks.Sheet,
    /// Written by `heard`, after all the others.
    moves: [air_moves.most]air_moves.GpuMove,
};

comptime {
    std.debug.assert(@offsetOf(Params, "sun_map") == 256 and @offsetOf(Params, "sheet") == 272 and @offsetOf(Params, "moves") == 1104);
    std.debug.assert(@sizeOf(Params) == 1104 + air_moves.most * 48);
}

/// Whose history a frame goes on with.
pub const ViewName = union(enum) {
    /// A view that is drawn frame after frame (`WorldRenderer.air_view`).
    live: u32,
    /// One picture taken by itself (a screenshot, a thumbnail): it neither
    /// reads a history nor leaves one, whatever was drawn before it.
    picture,
    /// A reflection probe's face: the full sky alone, which has no history.
    capture,
};

/// One frame of one view.
pub const Frame = struct {
    /// Which view: the name the host gives it, never the texture it is drawn
    /// into, which a window's swapchain hands out anew each frame.
    view: ViewName,
    /// The picture's size, in pixels: another one starts anew.
    size: [2]u32,
    world: *const World,
    world_identity: u64,
    matrices: *const world_matrices_mod.WorldMatrices,
    environment: *const components.Environment,
    /// Whether the fog is drawn; off, the atlas holds the full sky alone.
    fog: bool,
    /// The full sky's tables (docs/RENDERING.md → "The full sky"), or null.
    sky: ?*const sky_model.Tables,
    quality: Quality,
    time: f32,
    eye: [3]f32,
    forward: [3]f32,
    view_proj: Mat,
    near: f32,
    /// What the picture's depth is at a view depth: the first and the second divided by it, or times it for a camera
    /// that draws a thing as large far away as near by.
    depth: [2]f32,
    sun: numbers.Sun,
    /// The mean light from all around.
    sky_light: [3]f32,
    /// Light bounces, and the scene's group has its probes: they say what comes
    /// from all around to the cells (docs/RENDERING.md → "Bounced light").
    probes: bool = false,
    /// How much light bounces, 0 where none does, and whether it is just coming in. What a cell remembers is of other light then.
    bounces: u8 = 0,
    coming_in: bool = false,
    /// Texels along the sun's map and how many layers it has; 0 without a sun
    /// that casts shadows.
    sun_map: [2]u32,
    /// Whose workers make what a frame of a live window goes on without for now; null: the picture waits for all of it.
    behind: ?*Builder = null,
};

/// What a frame with air binds and packs.
pub const Begun = struct {
    atlas: wgpu.WGPUTextureView,
    /// Another number whenever `atlas` is another texture, whatever its address.
    generation: u32,
    lookup: numbers.Lookup,
    /// The atlas row the full sky begins at.
    sky_row: u32,
};

const Cells = struct {
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,

    /// Only a test looks into the passes' own cells.
    const read_back = if (builtin.is_test) wgpu.WGPUTextureUsage_CopySrc else 0;

    fn make(device: wgpu.WGPUDevice, name: []const u8, width: u32, height: u32, depth: u32) Cells {
        return makeWith(device, name, width, height, depth, wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopyDst | read_back);
    }

    fn makeWith(device: wgpu.WGPUDevice, name: []const u8, width: u32, height: u32, depth: u32, usage: wgpu.WGPUTextureUsage) Cells {
        const flat = depth == 1;
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label(name),
            .usage = usage,
            .dimension = if (flat) wgpu.WGPUTextureDimension_2D else wgpu.WGPUTextureDimension_3D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = depth },
            .format = cell_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (texture == null) return .{};
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    /// Destroyed and released: a release alone keeps the memory.
    fn free(self: *Cells) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) {
            wgpu.wgpuTextureDestroy(self.texture);
            wgpu.wgpuTextureRelease(self.texture);
        }
        self.* = .{};
    }
};

/// What a view's textures are made for.
const Shape = struct {
    grid: ?Grid,
    sky: bool,

    fn skyRow(self: Shape) u32 {
        return if (self.grid) |grid| grid.atlas()[1] else 0;
    }

    fn atlas(self: Shape) [2]u32 {
        const fog = if (self.grid) |grid| grid.atlas() else [2]u32{ 0, 0 };
        if (!self.sky) return fog;
        return .{ @max(fog[0], sky_model.atlas_width), fog[1] + sky_model.atlas_height };
    }
};

const View = struct {
    /// Whose it is.
    name: ViewName,
    size: [2]u32 = .{ 0, 0 },
    /// Frames in a row that the camera has not moved and the light that bounces has been the same.
    rested: u32 = 0,
    bounces: u8 = 0,
    /// `Frame.depth` in a frame whose fog spares the cells nobody sees.
    depth: ?[2]f32 = null,
    shape: Shape,
    /// The fog's own, none of it in a view of the full sky alone.
    light: Cells = .{},
    kept: [2]Cells = .{ .{}, .{} },
    params: wgpu.WGPUBuffer = null,
    volumes: wgpu.WGPUBuffer = null,
    seen: ?air_seen.Seen = null,
    atlas: Cells,
    /// The atlas as the full sky's passes write it.
    sky_group: wgpu.WGPUBindGroup = null,
    scene_group: wgpu.WGPUBindGroup = null,
    scene_generation: u64 = 0,
    light_group: wgpu.WGPUBindGroup = null,
    /// Of which `AirBlocks.generation` it is.
    light_blocks: u32 = 0,
    params_group: wgpu.WGPUBindGroup = null,
    /// Group 2 of the second pass, reading `kept[i]` and writing the other.
    sum_groups: [2]wgpu.WGPUBindGroup = .{ null, null },
    generation: u32,
    /// Frames drawn since its history began; 0 has none.
    frames: u32 = 0,
    last_used: u64 = 0,
    world_identity: u64 = 0,
    time: f32 = 0,
    eye: [3]f32 = .{ 0, 0, 0 },
    forward: [3]f32 = .{ 0, 0, 1 },
    view_proj: Mat = math.identity(),
    rays: numbers.Rays = undefined,
    reach: f32 = 0,

    fn free(self: *View) void {
        for ([_]wgpu.WGPUBindGroup{ self.scene_group, self.light_group, self.params_group, self.sum_groups[0], self.sum_groups[1], self.sky_group }) |held| {
            if (held != null) wgpu.wgpuBindGroupRelease(held);
        }
        self.light.free();
        for (&self.kept) |*cells| cells.free();
        if (self.seen) |*seen| seen.free();
        self.atlas.free();
        if (self.params != null) wgpu.wgpuBufferRelease(self.params);
        if (self.volumes != null) wgpu.wgpuBufferRelease(self.volumes);
        self.* = undefined;
    }
};

/// What the cells of the first pass ask: the sun's blocks, and the probes of the light that bounces.
const Asks = struct { by_blocks: bool, probes: bool };

const Pipelines = struct {
    scene_layout: wgpu.WGPUBindGroupLayout,
    light_layout: wgpu.WGPUBindGroupLayout,
    params_layout: wgpu.WGPUBindGroupLayout,
    sum_layout: wgpu.WGPUBindGroupLayout,
    /// The first pass, whose cells ask the sun's map point by point, and the one whose cells ask its blocks: each
    /// for a scene where no light bounces and for one where it does, and made when a frame is first drawn through it.
    lights: [2][2]wgpu.WGPUComputePipeline = @splat(@splat(null)),
    /// What tells the second of those which cells nobody sees.
    seen: ?air_seen.Passes = null,
    sum: wgpu.WGPUComputePipeline,
    sampler: wgpu.WGPUSampler,
    between_blocks: wgpu.WGPUSampler,

    fn init(device: wgpu.WGPUDevice, sum_shader: []const u8) Pipelines {
        const float = wgpu.WGPUTextureSampleType_Float;
        const scene_layout, const light_layout = lightLayouts(device);
        const params_layout = groupLayout(device, "air_params_bgl", &.{bufferEntry(0, wgpu.WGPUBufferBindingType_Uniform)});
        const sum_layout = groupLayout(device, "air_sum_bgl", &.{
            textureEntry(0, float, wgpu.WGPUTextureViewDimension_3D),
            textureEntry(1, float, wgpu.WGPUTextureViewDimension_3D),
            samplerEntry(2, wgpu.WGPUSamplerBindingType_Filtering),
            storageEntry(3, wgpu.WGPUTextureViewDimension_3D),
            storageEntry(4, wgpu.WGPUTextureViewDimension_2D),
        });
        const sum = computePipeline(device, "air_sum", sum_shader, "cs_sum", &.{ scene_layout, params_layout, sum_layout });
        var sampler = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
        sampler.label = label("air_cells");
        sampler.addressModeU = wgpu.WGPUAddressMode_ClampToEdge;
        sampler.addressModeV = wgpu.WGPUAddressMode_ClampToEdge;
        sampler.addressModeW = wgpu.WGPUAddressMode_ClampToEdge;
        sampler.magFilter = wgpu.WGPUFilterMode_Linear;
        sampler.minFilter = wgpu.WGPUFilterMode_Linear;
        sampler.mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest;
        sampler.lodMaxClamp = 32;
        sampler.maxAnisotropy = 1;
        return .{
            .scene_layout = scene_layout,
            .light_layout = light_layout,
            .params_layout = params_layout,
            .sum_layout = sum_layout,
            .sum = sum,
            .sampler = wgpu.wgpuDeviceCreateSampler(device, &sampler),
            .between_blocks = air_blocks.nearest(device),
        };
    }

    /// Whether there is a first pass of any kind.
    fn hasLight(self: *const Pipelines) bool {
        for (self.lights) |kind| for (kind) |light| if (light != null) return true;
        return false;
    }

    fn lightOf(self: *Pipelines, device: wgpu.WGPUDevice, asks: Asks, shader: []const u8) wgpu.WGPUComputePipeline {
        const light = &self.lights[@intFromBool(asks.by_blocks)][@intFromBool(asks.probes)];
        if (light.* == null) light.* = lightPipeline(device, .{ self.scene_layout, self.light_layout }, if (asks.by_blocks) shader else point_source, asks.probes);
        return light.*;
    }

    fn deinit(self: *Pipelines) void {
        wgpu.wgpuSamplerRelease(self.sampler);
        wgpu.wgpuSamplerRelease(self.between_blocks);
        for (self.lights) |kind| for (kind) |light| if (light != null) pipeline_share.releaseComputePipeline(light);
        if (self.seen) |*seen| seen.deinit();
        pipeline_share.releaseComputePipeline(self.sum);
        for ([_]wgpu.WGPUBindGroupLayout{ self.scene_layout, self.light_layout, self.params_layout, self.sum_layout }) |layout| {
            pipeline_share.releaseBindGroupLayout(layout);
        }
        self.* = undefined;
    }
};

/// The full sky's two passes, and the tables they walk the air with.
const SkyPasses = struct {
    const tables_width = sky_model.Tables.transmittance_width + sky_model.Tables.scattering_side;
    const tables_height = sky_model.Tables.transmittance_height;

    scene_layout: wgpu.WGPUBindGroupLayout,
    out_layout: wgpu.WGPUBindGroupLayout,
    view: wgpu.WGPUComputePipeline,
    haze: wgpu.WGPUComputePipeline,
    tables: Cells,
    /// The air the uploaded tables are of.
    air: ?sky_model.Air = null,
    group: wgpu.WGPUBindGroup = null,
    group_buffer: wgpu.WGPUBuffer = null,

    fn init(device: wgpu.WGPUDevice) SkyPasses {
        const scene_layout = groupLayout(device, "sky_tables_bgl", &.{
            bufferEntry(8, wgpu.WGPUBufferBindingType_Uniform),
            textureEntry(10, wgpu.WGPUTextureSampleType_Float, wgpu.WGPUTextureViewDimension_2D),
            samplerEntry(12, wgpu.WGPUSamplerBindingType_Filtering),
        });
        const out_layout = groupLayout(device, "sky_atlas_bgl", &.{storageEntry(0, wgpu.WGPUTextureViewDimension_2D)});
        return .{
            .scene_layout = scene_layout,
            .out_layout = out_layout,
            .view = computePipeline(device, "sky_view", sky_source, "cs_sky_view", &.{ scene_layout, out_layout }),
            .haze = computePipeline(device, "sky_haze", sky_source, "cs_sky_haze", &.{ scene_layout, out_layout }),
            .tables = .makeWith(device, "sky_tables", tables_width, tables_height, 1, wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst | wgpu.WGPUTextureUsage_CopySrc),
        };
    }

    fn deinit(self: *SkyPasses) void {
        if (self.group != null) wgpu.wgpuBindGroupRelease(self.group);
        self.tables.free();
        pipeline_share.releaseComputePipeline(self.view);
        pipeline_share.releaseComputePipeline(self.haze);
        pipeline_share.releaseBindGroupLayout(self.scene_layout);
        pipeline_share.releaseBindGroupLayout(self.out_layout);
        self.* = undefined;
    }

    /// Send the tables, when they are another air's.
    fn upload(self: *SkyPasses, queue: wgpu.WGPUQueue, tables: *const sky_model.Tables) void {
        if (self.air) |held| if (std.meta.eql(held, tables.air)) return;
        self.air = tables.air;
        var halves: [tables_width * tables_height][4]f16 = undefined;
        for (0..tables_height) |row| for (0..tables_width) |column| {
            const beside = column >= sky_model.Tables.transmittance_width;
            const color = if (beside)
                tables.scattering[row * sky_model.Tables.scattering_side + column - sky_model.Tables.transmittance_width]
            else
                tables.transmittance[row * sky_model.Tables.transmittance_width + column];
            halves[row * tables_width + column] = .{ @floatCast(color[0]), @floatCast(color[1]), @floatCast(color[2]), 1 };
        };
        const bytes = std.mem.sliceAsBytes(&halves);
        wgpu.wgpuQueueWriteTexture(
            queue,
            &.{ .texture = self.tables.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            bytes.ptr,
            bytes.len,
            &.{ .offset = 0, .bytesPerRow = tables_width * 8, .rowsPerImage = tables_height },
            &.{ .width = tables_width, .height = tables_height, .depthOrArrayLayers = 1 },
        );
    }

    fn record(self: *SkyPasses, device: wgpu.WGPUDevice, encoder: wgpu.WGPUCommandEncoder, scene: *const forward.ForwardPipeline, view: *const View) void {
        if (self.group == null or self.group_buffer != scene.env_uniform_buffer) {
            if (self.group != null) wgpu.wgpuBindGroupRelease(self.group);
            self.group = group(device, "sky_tables_bg", self.scene_layout, &.{
                bufferBinding(8, scene.env_uniform_buffer, whole_buffer),
                viewBinding(10, self.tables.view),
                samplerBinding(12, scene.env_sampler),
            });
            self.group_buffer = scene.env_uniform_buffer;
        }
        // The scene's shaders find the tables beside what these passes make.
        wgpu.wgpuCommandEncoderCopyTextureToTexture(
            encoder,
            &.{ .texture = self.tables.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .texture = view.atlas.texture, .mipLevel = 0, .origin = .{ .x = sky_model.view_width, .y = view.shape.skyRow(), .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .width = tables_width, .height = tables_height, .depthOrArrayLayers = 1 },
        );
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("sky_tables"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.group, 0, null);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, view.sky_group, 0, null);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.view);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, sky_model.view_width / 8, groups(sky_model.view_height, 8), 1);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.haze);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 32 / 8, 32 / 8, 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }
};

const scene_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl");
pub const light_source = scene_source ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/air.wgsl") ++ air_blocks.sheet_source ++ @embedFile("../shaders/air_sun.wgsl");
/// The same without the blocks' part, for a map that isn't cut into any.
pub const point_source = scene_source ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/air.wgsl") ++ @embedFile("../shaders/air_sun_points.wgsl");
pub const sum_source = light_source ++ @embedFile("../shaders/air_sum.wgsl");
const sky_source = scene_source ++ @embedFile("../shaders/sky_tables.wgsl");

/// The layouts of the first pass, one group each.
pub fn lightLayouts(device: wgpu.WGPUDevice) [2]wgpu.WGPUBindGroupLayout {
    return .{ sceneLayout(device, "air_scene_bgl"), groupLayout(device, "air_light_bgl", &.{
        bufferEntry(0, wgpu.WGPUBufferBindingType_Uniform),
        bufferEntry(1, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
        storageEntry(2, wgpu.WGPUTextureViewDimension_3D),
        textureEntry(3, wgpu.WGPUTextureSampleType_Uint, wgpu.WGPUTextureViewDimension_2D),
        samplerEntry(4, wgpu.WGPUSamplerBindingType_NonFiltering),
        textureEntry(5, wgpu.WGPUTextureSampleType_UnfilterableFloat, wgpu.WGPUTextureViewDimension_2D),
    }) };
}

/// The first pass by `shader`, `light_source` or `point_source`, for a scene where light bounces (`probes`) or for any
/// other, on whatever thread.
pub fn lightPipeline(device: wgpu.WGPUDevice, layouts: [2]wgpu.WGPUBindGroupLayout, shader: []const u8, probes: bool) wgpu.WGPUComputePipeline {
    return trace_pass.pipeline(device, "air_light", shader, "cs_light", &layouts, &.{.{ .name = "PROBE_LIT", .value = if (probes) 1 else 0 }});
}

pub const Air = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipelines: ?Pipelines = null,
    sky: ?SkyPasses = null,
    /// The sun's map as the fog's cells ask it.
    blocks: air_blocks.AirBlocks,
    /// The two passes it takes to ask them, while workers make them.
    coming: ?*air_behind.Coming = null,
    views: [max_views + 2]?View = @splat(null),
    /// The view `begin` readied, until `record` has drawn its air, and whether
    /// light bounces in it.
    begun: ?usize = null,
    probes: bool = false,
    frame: u64 = 0,
    generations: u32 = 0,
    /// A grid in place of the quality's (a test asks for one no card holds).
    grid_asked: ?numbers.Grid = null,
    /// Whether a picture keeps a history it never reads (a test compares the two).
    pictures_keep: bool = false,
    /// Points of the sun's map every cell asks, one by one, in place of its
    /// blocks; 0 for none. Many say what is right (a test compares the two).
    map_points: u32 = 0,
    /// Cells that nobody sees take one point of the sun's map (a test compares the two).
    spares: bool = true,
    /// What the cells ask the sun's blocks by, and what adds them up; a test hands ones that count.
    light_shader: []const u8 = light_source,
    sum_shader: []const u8 = sum_source,
    /// Something failed: no more air from this renderer.
    broken: bool = false,
    /// Frames begun with a history and without, ever: what a test reads.
    steadied: u32 = 0,
    fresh: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Air {
        return .{ .device = device, .queue = queue, .blocks = .init(device, queue) };
    }

    /// ⚠ After the end of the workers that `coming` was lent to.
    pub fn deinit(self: *Air) void {
        self.release();
        if (self.coming) |coming| coming.destroy();
        self.coming = null;
    }

    /// The scene has no air (any more): give everything back.
    pub fn release(self: *Air) void {
        self.begun = null;
        for (&self.views) |*slot| {
            if (slot.*) |*view| view.free();
            slot.* = null;
        }
        if (self.pipelines) |*pipelines| pipelines.deinit();
        self.pipelines = null;
        if (self.sky) |*sky| sky.deinit();
        self.sky = null;
        self.blocks.release();
        // What a worker has in hand is there for the next fog.
        const coming = self.coming orelse return;
        if (!coming.isThere()) return;
        coming.destroy();
        self.coming = null;
    }

    /// Have the two passes made that a cell asks the sun's blocks through, by the workers of `builder`.
    pub fn orderBlocks(self: *Air, builder: *Builder) void {
        if (self.coming == null and !self.hasBlockPasses()) self.coming = .order(builder, self.device, self.blocks.shader, self.probes);
    }

    fn hasBlockPasses(self: *const Air) bool {
        return self.blocks.made != null and self.pipelines != null and self.pipelines.?.lights[1][@intFromBool(self.probes)] != null and self.pipelines.?.seen != null;
    }

    /// Whether this frame's cells may ask the sun's blocks. A live window's frame goes on without them until the
    /// workers of `behind` have made both passes; any other waits for these, or makes them itself.
    fn mayAskBlocks(self: *Air, behind: ?*Builder) bool {
        if (!self.hasBlockPasses()) if (behind) |builder| {
            // The first frame with fog makes what it draws it through, and has the processors to itself for that.
            if (self.coming == null and !self.pipelines.?.hasLight()) return false;
            self.orderBlocks(builder);
        };
        const coming = self.coming orelse return true;
        if (behind == null) coming.finish();
        if (!coming.isThere()) return self.hasBlockPasses();
        // Where something went wrong meanwhile the frame makes them once more and sees for itself whether the card
        // refuses them (`begin`): it may have been another's error.
        if (coming.doubted.load(.acquire) and !self.hasBlockPasses()) return true;
        const light = &self.pipelines.?.lights[1][@intFromBool(coming.probes)];
        if (light.* == null) {
            light.* = coming.light;
            coming.light = null;
        }
        const seen = &self.pipelines.?.seen;
        if (seen.* == null) {
            seen.* = coming.seen;
            coming.seen = null;
        }
        if (self.blocks.made == null) {
            self.blocks.take(coming.blocks.?);
            coming.blocks = null;
        }
        // Light began to bounce, or stopped, while the workers made them: a window has the other pass made as well.
        const others = coming.probes != self.probes and !self.hasBlockPasses();
        coming.destroy();
        self.coming = null;
        if (!others or behind == null) return true;
        self.orderBlocks(behind.?);
        return false;
    }

    /// Whether a cell asks for all of itself, of the sun's blocks or of many points, or for each of its points.
    fn asksByCell(self: *const Air) bool {
        return self.blocks.across > 0 or self.map_points > 0;
    }

    /// Whether anything of the air is on the GPU.
    pub fn holdsMemory(self: *const Air) bool {
        for (self.views) |slot| if (slot != null) return true;
        return self.pipelines != null or self.sky != null;
    }

    /// What is on the card for the fog, and what for the full sky; the atlas
    /// is the fog's where there is any (`held_memory.zig`).
    pub const Held = struct {
        fog: [max_views + 2][6]wgpu.WGPUTexture = @splat(@splat(null)),
        numbers: [max_views + 2][2]wgpu.WGPUBuffer = @splat(@splat(null)),
        blocks: wgpu.WGPUTexture = null,
        block_tiles: wgpu.WGPUBuffer = null,
        sky: [max_views + 3]wgpu.WGPUTexture = @splat(null),
    };

    pub fn held(self: *const Air) Held {
        var all: Held = .{ .blocks = self.blocks.texture, .block_tiles = if (self.blocks.made) |*made| made.tiles else null };
        if (self.sky) |*sky| all.sky[self.views.len] = sky.tables.texture;
        for (&self.views, 0..) |*slot, index| {
            const view = if (slot.*) |*view| view else continue;
            if (view.shape.grid == null) {
                all.sky[index] = view.atlas.texture;
            } else {
                all.fog[index] = .{ view.light.texture, view.kept[0].texture, view.kept[1].texture, view.atlas.texture } ++ view.seen.?.textures();
                all.numbers[index] = .{ view.params, view.volumes };
            }
        }
        return all;
    }

    /// Ready this frame's air for the view it is drawn into, or null when
    /// there is none to draw. The caller binds the atlas and packs the lookup,
    /// then `record`s after the shadows.
    pub fn begin(self: *Air, frame: Frame) ?Begun {
        self.begun = null;
        if (self.broken) return null;
        self.frame += 1;
        self.probes = frame.probes;
        const shape = Shape{ .grid = if (frame.fog) self.grid_asked orelse frame.quality.grid(!adapter_class.isOwnCard()) else null, .sky = frame.sky != null };
        const errors = gpu_errors.count();
        if (frame.fog and self.pipelines == null) self.pipelines = .init(self.device, self.sum_shader);
        if (shape.grid) |grid| {
            const side = if (air_blocks.wide(frame.size)) 0 else frame.sun_map[0];
            const by_blocks = air_blocks.acrossOf(side, grid.height) > 0 and self.mayAskBlocks(frame.behind);
            self.blocks.resize(if (by_blocks) side else 0, frame.sun_map[1], grid.height);
            _ = self.pipelines.?.lightOf(self.device, .{ .by_blocks = self.asksByCell(), .probes = self.probes }, self.light_shader);
            if (by_blocks and self.pipelines.?.seen == null) self.pipelines.?.seen = .init(self.device);
        }
        if (frame.sky != null and self.sky == null) self.sky = .init(self.device);
        self.dropUnasked(&frame);
        const index = self.viewFor(frame.view, shape);
        if (self.views[index]) |*view| self.bindBlocks(view);
        self.dropSky();
        const refused = self.views[index] == null or (frame.sky != null and self.sky.?.tables.view == null);
        if (refused or gpu_errors.count() != errors) {
            log.warn("the graphics card could not hold the scene's air; it draws without it", .{});
            self.release();
            self.broken = true;
            return null;
        }
        const view = &self.views[index].?;
        view.last_used = self.frame;
        if (frame.sky) |tables| self.sky.?.upload(self.queue, tables);
        const sky_row = shape.skyRow();
        const grid = shape.grid orelse {
            view.world_identity = frame.world_identity;
            self.begun = index;
            return .{ .atlas = view.atlas.view, .generation = view.generation, .lookup = .{}, .sky_row = sky_row };
        };
        const medium = numbers.Medium.of(frame.environment);
        const alone = frame.view != .live;
        const known = !alone and view.frames > 0 and !cut(view, &frame, medium.reach);
        if (known) self.steadied +%= 1 else self.fresh +%= 1;
        if (!known) view.frames = 0;

        var volumes: [numbers.max_volumes]numbers.GpuVolume = undefined;
        const volume_count = collectVolumes(&frame, medium.reach, &volumes);
        if (volume_count > 0) wgpu.wgpuQueueWriteBuffer(self.queue, view.volumes, 0, &volumes, volume_count * @sizeOf(numbers.GpuVolume));

        const relit = frame.coming_in or view.bounces != frame.bounces;
        view.rested = if (known and !relit and rests(view, &frame)) @min(view.rested + 1, longest_rest) else 0;
        const spread = numbers.jitter(view.frames);
        const rays = numbers.Rays.of(frame.view_proj, frame.eye, frame.forward);
        view.depth = if (self.spares and self.blocks.across > 0 and self.map_points == 0) frame.depth else null;
        view.rays = rays;
        const drift = numbers.windOffset(&medium, frame.time, numbers.carriedIn(frame.world));
        const params = Params{
            .rays = rays,
            .previous_view_proj = math.matToColMajor(if (known) view.view_proj else frame.view_proj),
            .cells = .{ grid.width, grid.height, grid.slices, if (alone) @max(grid.fresh_samples, numbers.picture_samples) else grid.fresh_samples },
            .jitter = .{ spread[0], spread[1], spread[2], if (known) numbers.keptShare(view.rested) else 0 },
            .color = .{ medium.color[0], medium.color[1], medium.color[2], medium.noise },
            .wind = .{ drift[0], drift[1], drift[2], medium.noise_size },
            .previous_eye = .{ view.eye[0], view.eye[1], view.eye[2], medium.light },
            .previous_forward = .{ view.forward[0], view.forward[1], view.forward[2], view.reach },
            .others = .{ @floatFromInt(volume_count), medium.ambient, 0, numbers.keptShare(0) },
            .sun_map = .{ @floatFromInt(self.map_points), @floatFromInt(self.blocks.across), 0, 0 },
            .sheet = .{},
            .moves = undefined,
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, view.params, 0, &params, @offsetOf(Params, "moves"));

        view.world_identity = frame.world_identity;
        view.size = frame.size;
        view.time = frame.time;
        view.eye = frame.eye;
        view.forward = frame.forward;
        view.view_proj = frame.view_proj;
        view.reach = medium.reach;
        view.bounces = frame.bounces;
        self.begun = index;
        return .{
            .atlas = view.atlas.view,
            .generation = view.generation,
            .lookup = numbers.lookup(&medium, grid, frame.forward, frame.sun, frame.sky_light),
            .sky_row = sky_row,
        };
    }

    /// Whether this frame's fog asks what hides the most of the picture (`world_hiding.zig`): the cells behind that are spared.
    pub fn asksForHiders(self: *const Air) bool {
        return self.views[self.begun orelse return false].?.depth != null;
    }

    /// What moved among the casters is known, once the frame's shadow maps are
    /// planned: behind it, seen from `lights`, the cells remember a few frames.
    pub fn heard(self: *Air, moves: *air_moves.Moves, lights: []const GpuLight) void {
        const view = &self.views[self.begun orelse return].?;
        if (view.shape.grid == null) return;
        moves.listen();
        // A picture by itself remembers nothing, and after a cut there is nothing that has to go.
        if (view.name != .live) return;
        if (view.frames == 0) return moves.cut();
        // While the camera moves it is a few everywhere.
        if (view.rested == 0) return;
        var behind: [air_moves.most]air_moves.GpuMove = undefined;
        const count = moves.behind(lights, view.view_proj, view.eye, &behind);
        if (count == 0) return;
        wgpu.wgpuQueueWriteBuffer(self.queue, view.params, @offsetOf(Params, "moves"), &behind, count * @sizeOf(air_moves.GpuMove));
        const told: f32 = @floatFromInt(count);
        wgpu.wgpuQueueWriteBuffer(self.queue, view.params, @offsetOf(Params, "others") + 2 * @sizeOf(f32), &told, @sizeOf(f32));
    }

    /// The fog's first pass reads this frame's blocks. ⚠ In `begin`, which draws
    /// the scene without air when the card refuses a part of it: refused in
    /// `record`, the frame is dropped, and so is every one after it.
    fn bindBlocks(self: *Air, view: *View) void {
        if (view.shape.grid == null or (view.light_group != null and view.light_blocks == self.blocks.generation)) return;
        const pipelines = &self.pipelines.?;
        if (view.light_group != null) wgpu.wgpuBindGroupRelease(view.light_group);
        view.light_group = group(self.device, "air_light_bg", pipelines.light_layout, &.{
            bufferBinding(0, view.params, @sizeOf(Params)),
            bufferBinding(1, view.volumes, numbers.max_volumes * @sizeOf(numbers.GpuVolume)),
            viewBinding(2, view.light.view),
            viewBinding(3, self.blocks.view),
            samplerBinding(4, pipelines.between_blocks),
            viewBinding(5, view.seen.?.around.view),
        });
        view.light_blocks = self.blocks.generation;
    }

    /// The two passes, into `encoder`: after the shadow passes, before the
    /// first pass that looks the air up.
    pub fn record(self: *Air, encoder: wgpu.WGPUCommandEncoder, scene: *const forward.ForwardPipeline) void {
        const index = self.begun orelse return;
        self.begun = null;
        const view = &self.views[index].?;
        if (view.shape.sky) self.sky.?.record(self.device, encoder, scene, view);
        const grid = view.shape.grid orelse return;
        const pipelines = &self.pipelines.?;
        if (view.scene_group == null or view.scene_generation != scene.scene_group_generation) {
            if (view.scene_group != null) wgpu.wgpuBindGroupRelease(view.scene_group);
            view.scene_group = sceneGroup(self.device, pipelines.scene_layout, scene);
            view.scene_generation = scene.scene_group_generation;
        }
        if (self.blocks.record(encoder, scene.csm_view, view.frames == 0, &view.rays, view.reach)) |sheet| {
            wgpu.wgpuQueueWriteBuffer(self.queue, view.params, @offsetOf(Params, "sheet"), &sheet, @sizeOf(air_blocks.Sheet));
        }
        const reads = view.frames % 2;
        // Only behind what this frame has drawn of them (`ForwardPipeline.depth_begun`): with nothing to hide, or after
        // an error, every cell asks for all of itself.
        if (view.depth) |*depth| if (scene.depth_begun) {
            view.seen.?.look(encoder, &pipelines.seen.?, pipelines.between_blocks, scene.depth_view, scene.depth_generation, .{ grid.width, grid.height });
            wgpu.wgpuQueueWriteBuffer(self.queue, view.params, @offsetOf(Params, "sun_map") + 2 * @sizeOf(f32), depth, @sizeOf([2]f32));
        };
        {
            const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("air_light"), .timestampWrites = null });
            wgpu.wgpuComputePassEncoderSetPipeline(pass, pipelines.lightOf(self.device, .{ .by_blocks = self.asksByCell(), .probes = self.probes }, self.light_shader));
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, view.scene_group, 0, null);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, view.light_group, 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, groups(grid.width, 4), groups(grid.height, 4), groups(grid.slices, 4));
            wgpu.wgpuComputePassEncoderEnd(pass);
            wgpu.wgpuComputePassEncoderRelease(pass);
        }
        {
            const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("air_sum"), .timestampWrites = null });
            wgpu.wgpuComputePassEncoderSetPipeline(pass, pipelines.sum);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, view.scene_group, 0, null);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, view.params_group, 0, null);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 2, view.sum_groups[reads], 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, groups(grid.width, 8), groups(grid.height, 8), 1);
            wgpu.wgpuComputePassEncoderEnd(pass);
            wgpu.wgpuComputePassEncoderRelease(pass);
        }
        view.frames +%= 1;
        // Even again, past 0: which of the two was written last stays told.
        if (view.frames > 1 << 20) view.frames = 2 + view.frames % 2;
    }

    /// Work of the last frame never reached the card: what it kept of its fog is no
    /// history for the next one.
    pub fn lost(self: *Air) void {
        for (&self.views) |*slot| if (slot.*) |*view| {
            if (view.last_used == self.frame) view.frames = 0;
        };
    }

    /// A scene that turned its fog or its full sky off has it in no view, so
    /// its other views (a screenshot, a probe's capture) give theirs back now
    /// and not when `view_patience` is over. A capture never has fog, and says
    /// nothing about the scene's; the full sky it asks for whenever the scene
    /// does, so nothing is given back only to be made again for the next one.
    fn dropUnasked(self: *Air, frame: *const Frame) void {
        const no_fog = !frame.fog and frame.view != .capture;
        if (no_fog) self.blocks.release();
        for (&self.views) |*slot| {
            const view = if (slot.*) |*one| one else continue;
            if (view.world_identity != frame.world_identity) continue;
            const unasked = (view.shape.sky and frame.sky == null) or (view.shape.grid != null and no_fog);
            if (!unasked) continue;
            view.free();
            slot.* = null;
        }
    }

    /// The full sky's tables, given back with the last view that has any of it.
    fn dropSky(self: *Air) void {
        for (&self.views) |*slot| {
            if (slot.*) |*view| if (view.shape.sky) return;
        }
        if (self.sky) |*sky| sky.deinit();
        self.sky = null;
    }

    /// The slot of the view called `name`, made when it is new. A slot left
    /// null could not be made.
    fn viewFor(self: *Air, name: ViewName, shape: Shape) usize {
        for (&self.views) |*slot| {
            const view = if (slot.*) |*one| one else continue;
            if (self.frame - view.last_used <= view_patience) continue;
            view.free();
            slot.* = null;
        }
        const index = switch (name) {
            .live => self.liveSlot(name),
            .picture => picture_slot,
            .capture => capture_slot,
        };
        if (self.views[index]) |*view| {
            if (std.meta.eql(view.name, name) and std.meta.eql(view.shape, shape)) return index;
            view.free();
        }
        self.generations +%= 1;
        self.views[index] = makeView(self, name, shape, self.generations);
        return index;
    }

    /// The live view's own slot, else an empty one, else the one unused for
    /// longest.
    fn liveSlot(self: *const Air, name: ViewName) usize {
        var oldest: usize = 0;
        var empty: ?usize = null;
        for (self.views[0..max_views], 0..) |slot, index| {
            const view = slot orelse {
                if (empty == null) empty = index;
                continue;
            };
            if (std.meta.eql(view.name, name)) return index;
            if (self.views[oldest] == null or view.last_used < self.views[oldest].?.last_used) oldest = index;
        }
        return empty orelse oldest;
    }
};

/// Whether the frame before says nothing about this one.
fn cut(view: *const View, frame: *const Frame, reach: f32) bool {
    if (view.world_identity != frame.world_identity or !std.meta.eql(view.size, frame.size)) return true;
    const step = frame.time - view.time;
    if (!(step >= 0 and step <= longest_step)) return true;
    var turned: f32 = 0;
    var moved: f32 = 0;
    for (0..3) |axis| {
        turned += view.forward[axis] * frame.forward[axis];
        const way = view.eye[axis] - frame.eye[axis];
        moved += way * way;
    }
    return !(turned > 0.7) or !(moved < reach * reach * 0.04);
}

/// Whether the camera stands where it stood, but for the fraction of a pixel
/// temporal antialiasing moves it by.
fn rests(view: *const View, frame: *const Frame) bool {
    for (0..3) |axis| {
        if (@abs(view.eye[axis] - frame.eye[axis]) > 1e-4 or @abs(view.forward[axis] - frame.forward[axis]) > 1e-5) return false;
    }
    // The lens as well: a zoom moves every cell.
    for (view.view_proj[0..3], frame.view_proj[0..3]) |before, now| {
        const moved: [4]f32 = @abs(before - now);
        if (moved[0] > 0.02 or moved[1] > 0.02) return false;
    }
    return true;
}

/// The volumes in view, nearest first (then by entity), at most
/// `max_volumes`: how many were written.
fn collectVolumes(frame: *const Frame, reach: f32, out: *[numbers.max_volumes]numbers.GpuVolume) usize {
    var count: usize = 0;
    var far: [numbers.max_volumes]f32 = undefined;
    var owners: [numbers.max_volumes]Entity = undefined;
    for (frame.world.entitiesWith(components.FogVolume)) |entity| {
        const volume = frame.world.getComponent(entity, components.FogVolume) orelse continue;
        const made = numbers.packVolume(volume, frame.matrices.worldOf(entity)) orelse continue;
        var squared: f32 = 0;
        var ahead: f32 = 0;
        for (0..3) |axis| {
            const way = made.bounds[axis] - frame.eye[axis];
            squared += way * way;
            ahead += way * frame.forward[axis];
        }
        const radius = made.bounds[3];
        if (ahead + radius < frame.near or ahead - radius > reach) continue;
        const distance = @max(@sqrt(squared) - radius, 0);
        if (!std.math.isFinite(distance)) continue;
        // Insertion: nearly always short, and the order never depends on how
        // the store keeps them.
        var at = count;
        while (at > 0 and (distance < far[at - 1] or (distance == far[at - 1] and entity < owners[at - 1]))) at -= 1;
        if (at == numbers.max_volumes) continue;
        const last: usize = @min(count, numbers.max_volumes - 1);
        var index = last;
        while (index > at) : (index -= 1) {
            out[index] = out[index - 1];
            far[index] = far[index - 1];
            owners[index] = owners[index - 1];
        }
        out[at] = made;
        far[at] = distance;
        owners[at] = entity;
        count = last + 1;
    }
    return count;
}

fn makeView(air: *const Air, name: ViewName, shape: Shape, generation: u32) ?View {
    const device = air.device;
    const atlas = shape.atlas();
    var view = View{
        .name = name,
        .shape = shape,
        .atlas = .make(device, "air_atlas", atlas[0], atlas[1], 1),
        .generation = generation,
    };
    if (view.atlas.view == null) {
        view.free();
        return null;
    }
    if (shape.sky) view.sky_group = group(device, "sky_atlas_bg", air.sky.?.out_layout, &.{viewBinding(0, view.atlas.view)});
    const grid = shape.grid orelse return view;
    const pipelines = &air.pipelines.?;
    view.light = .makeWith(device, "air_light", grid.width, grid.height, grid.slices, wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding | Cells.read_back);
    // A picture has no frame before it and none after: `seen_before` never
    // reads its history, and what is written past the edge of a texture is
    // dropped. Two cells stand in for it (one deep would not be 3D).
    const keeps = name == .live or air.pictures_keep;
    const kept: [3]u32 = if (keeps) .{ grid.width, grid.height, grid.slices } else .{ 1, 1, 2 };
    view.kept = .{ .make(device, "air_kept_a", kept[0], kept[1], kept[2]), .make(device, "air_kept_b", kept[0], kept[1], kept[2]) };
    view.params = createBuffer(device, "air_params", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params));
    view.volumes = createBuffer(device, "air_volumes", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, numbers.max_volumes * @sizeOf(numbers.GpuVolume));
    view.seen = .make(device, .{ grid.width, grid.height });
    if (view.light.view == null or view.kept[0].view == null or view.kept[1].view == null or view.params == null or view.volumes == null or !view.seen.?.isMade()) {
        view.free();
        return null;
    }
    view.params_group = group(device, "air_params_bg", pipelines.params_layout, &.{bufferBinding(0, view.params, @sizeOf(Params))});
    for (0..2) |reads| view.sum_groups[reads] = group(device, "air_sum_bg", pipelines.sum_layout, &.{
        viewBinding(0, view.light.view),
        viewBinding(1, view.kept[reads].view),
        samplerBinding(2, pipelines.sampler),
        viewBinding(3, view.kept[1 - reads].view),
        viewBinding(4, view.atlas.view),
    });
    return view;
}

/// The scene's group 0 as a compute pass may name it: everything but the
/// pictures, the atlas above all, which the pass itself writes.
/// Group 0 of a compute pass that asks what light reaches a place: a twin of
/// the scene's own, without its pictures (`air.wgsl`'s look-ups).
pub fn sceneLayout(device: wgpu.WGPUDevice, name: []const u8) wgpu.WGPUBindGroupLayout {
    const depth = wgpu.WGPUTextureSampleType_Depth;
    const float = wgpu.WGPUTextureSampleType_Float;
    return groupLayout(device, name, &.{
        bufferEntry(0, wgpu.WGPUBufferBindingType_Uniform),
        bufferEntry(1, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
        bufferEntry(2, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
        bufferEntry(3, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
        bufferEntry(4, wgpu.WGPUBufferBindingType_Uniform),
        textureEntry(5, depth, wgpu.WGPUTextureViewDimension_2DArray),
        textureEntry(6, depth, wgpu.WGPUTextureViewDimension_CubeArray),
        samplerEntry(7, wgpu.WGPUSamplerBindingType_Comparison),
        bufferEntry(8, wgpu.WGPUBufferBindingType_Uniform),
        textureEntry(11, float, wgpu.WGPUTextureViewDimension_2D),
        samplerEntry(12, wgpu.WGPUSamplerBindingType_Filtering),
        textureEntry(13, depth, wgpu.WGPUTextureViewDimension_2DArray),
        samplerEntry(15, wgpu.WGPUSamplerBindingType_Comparison),
        bufferEntry(16, wgpu.WGPUBufferBindingType_Uniform),
    });
}

pub fn sceneGroup(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout, scene: *const forward.ForwardPipeline) wgpu.WGPUBindGroup {
    return group(device, "air_scene_bg", layout, &.{
        bufferBinding(0, scene.uniform_buffer, whole_buffer),
        bufferBinding(1, scene.light_buffer, whole_buffer),
        bufferBinding(2, scene.cluster_indices_buffer, whole_buffer),
        bufferBinding(3, scene.cluster_offsets_buffer, whole_buffer),
        bufferBinding(4, scene.shadow_data_buffer, whole_buffer),
        viewBinding(5, scene.csm_view),
        viewBinding(6, scene.point_shadow_view),
        samplerBinding(7, scene.shadow_sampler),
        bufferBinding(8, scene.env_uniform_buffer, whole_buffer),
        viewBinding(11, scene.env_views[2]),
        samplerBinding(12, scene.env_sampler),
        viewBinding(13, scene.spot_shadow_view),
        samplerBinding(15, scene.shadow_wrap_sampler),
        bufferBinding(16, scene.shadow_atlas_buffer, whole_buffer),
    });
}

pub fn groups(cells: u32, side: u32) u32 {
    return (cells + side - 1) / side;
}

pub fn computePipeline(device: wgpu.WGPUDevice, name: []const u8, source: []const u8, entry: []const u8, layouts: []const wgpu.WGPUBindGroupLayout) wgpu.WGPUComputePipeline {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    const module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
    defer pipeline_share.releaseShaderModule(module);
    var desc = std.mem.zeroes(wgpu.WGPUPipelineLayoutDescriptor);
    desc.label = label(name);
    desc.bindGroupLayoutCount = layouts.len;
    desc.bindGroupLayouts = layouts.ptr;
    const layout = pipeline_share.pipelineLayout(device, &desc);
    defer pipeline_share.releasePipelineLayout(layout);
    return pipeline_share.computePipeline(device, &.{
        .nextInChain = null,
        .label = label(name),
        .layout = layout,
        .compute = .{ .nextInChain = null, .module = module, .entryPoint = label(entry), .constantCount = 0, .constants = null },
    });
}

pub fn groupLayout(device: wgpu.WGPUDevice, name: []const u8, entries: []const wgpu.WGPUBindGroupLayoutEntry) wgpu.WGPUBindGroupLayout {
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label(name), .entryCount = entries.len, .entries = entries.ptr });
}

pub fn group(device: wgpu.WGPUDevice, name: []const u8, layout: wgpu.WGPUBindGroupLayout, entries: []const wgpu.WGPUBindGroupEntry) wgpu.WGPUBindGroup {
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label(name), .layout = layout, .entryCount = entries.len, .entries = entries.ptr });
}

pub fn emptyEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Compute;
    return entry;
}

pub fn bufferEntry(binding: u32, kind: wgpu.WGPUBufferBindingType) wgpu.WGPUBindGroupLayoutEntry {
    var entry = emptyEntry(binding);
    entry.buffer.type = kind;
    return entry;
}

pub fn textureEntry(binding: u32, sample: wgpu.WGPUTextureSampleType, dimension: wgpu.WGPUTextureViewDimension) wgpu.WGPUBindGroupLayoutEntry {
    var entry = emptyEntry(binding);
    entry.texture.sampleType = sample;
    entry.texture.viewDimension = dimension;
    return entry;
}

fn storageEntry(binding: u32, dimension: wgpu.WGPUTextureViewDimension) wgpu.WGPUBindGroupLayoutEntry {
    var entry = emptyEntry(binding);
    entry.storageTexture.access = wgpu.WGPUStorageTextureAccess_WriteOnly;
    entry.storageTexture.format = cell_format;
    entry.storageTexture.viewDimension = dimension;
    return entry;
}

pub fn samplerEntry(binding: u32, kind: wgpu.WGPUSamplerBindingType) wgpu.WGPUBindGroupLayoutEntry {
    var entry = emptyEntry(binding);
    entry.sampler.type = kind;
    return entry;
}

pub fn bufferBinding(binding: u32, buffer: wgpu.WGPUBuffer, size: u64) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = buffer, .offset = 0, .size = size, .sampler = null, .textureView = null };
}

pub fn viewBinding(binding: u32, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = view };
}

pub fn samplerBinding(binding: u32, sampler: wgpu.WGPUSampler) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = sampler, .textureView = null };
}

pub fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, usage: u64, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label(name), .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}

pub fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

test {
    _ = adapter_class;
    _ = air_seen;
    _ = air_moves;
    _ = @import("air_asked_tests.zig");
    _ = @import("air_block_turns_tests.zig");
    _ = @import("air_reads_render_tests.zig");
    _ = @import("air_render_tests.zig");
    _ = @import("air_shafts_render_tests.zig");
    _ = @import("air_seen_render_tests.zig");
}
