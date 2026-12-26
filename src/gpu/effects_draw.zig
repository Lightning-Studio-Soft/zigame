//! **An effect's particles on the screen** (docs/EFFECTS.md -> "How it
//! runs"): what each one looks like now, sorted by how far off it is, lit
//! once each, and drawn by one call however many effects there are.
//!
//! Smoke covers what is behind it and sparks add their light to it, and the
//! two are sorted among each other: everything is written already multiplied
//! by how solid it is, with one blend for both.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const buffers = @import("effects_buffers.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const effects_sim = @import("effects_sim.zig");
const effects_cloud = @import("effects_cloud.zig");
const trace_pass = @import("trace_pass.zig");
const params = @import("../effects/params.zig");
const instance_mod = @import("../effects/instance.zig");

const Allocator = std.mem.Allocator;
const Growing = buffers.Growing;

const common = @embedFile("../shaders/effects_common.wgsl");
pub const gather_source = common ++ @embedFile("../shaders/effects_rows.wgsl") ++ @embedFile("../shaders/effects_gather.wgsl");
pub const sort_source = common ++ @embedFile("../shaders/effects_sort.wgsl");
/// What lies in the air before a place, with the scene it looks at: group 0,
/// `SceneLight.layout` or `airLayout`.
pub const veil_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/effects_veil.wgsl");
/// The world's lights, for whoever lights something that has no surface (`LitPass`).
pub const world_light_source = veil_source ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/effects_world_light.wgsl");
pub const light_source = world_light_source ++ common ++ @embedFile("../shaders/effects_bell.wgsl") ++ @embedFile("../shaders/effects_light.wgsl");
/// What smoke before a thing leaves of it, for a shader that has a `look`.
pub const through_source = @embedFile("../shaders/effects_bell.wgsl") ++ @embedFile("../shaders/effects_through.wgsl");
pub const draw_source = common ++ @embedFile("../shaders/effects_depth.wgsl") ++ @embedFile("../shaders/effects_soft.wgsl") ++ @embedFile("../shaders/effects_pixel.wgsl") ++ @embedFile("../shaders/effects_draw.wgsl");

/// `Show` of effects_common.wgsl: one emitter that is drawn.
pub const Show = extern struct {
    place: [4]f32,
    turned: [4]f32,
    /// Seconds behind the last step, the share drawn, the size made up for
    /// it, how much is left.
    more: [4]f32,
    /// Its emitter, its picture, how much denser each is for those left out (an
    /// f32), its layer of the picture.
    ids: [4]u32,
    /// How far the top of each leans in the wind, in metres for each metre it
    /// is high (`Instance.leanIn`); 0.
    lean: [4]f32 = .{ 0, 0, 0, 0 },
};

/// `Drawn` of effects_common.wgsl.
const drawn_size = 128;
/// The most clouds that hide what is drawn after them (`effects_through.wgsl`).
pub const most_smoke = 128;
/// One of them: whose particles, in which layer of the picture, and whether
/// they are drawn at half the resolution where a picture halves some.
const Smoke = struct { emitter: u32, layer: u32, coarse: bool };
const Block = extern struct { show: u32, number: u32 };
const Round = extern struct { shift: u32, entries: u32, tiles: u32, is_packed: u32 };
const round_stride = 256;
const tile = 256;
const digits = 128;

/// The camera as the shaders read it: `Look` of effects_common.wgsl.
pub const Look = extern struct {
    view_proj: [16]f32,
    eye: [4]f32,
    right: [4]f32,
    /// Which particles are drawn: 0 all, `only_coarse` or `all_but_coarse`.
    up: [4]f32,
    /// Which layer of them: 0 all, `only(layer)`.
    forward: [4]f32,
    reach: [4]f32,
    size: [4]f32,
    /// For the small particles that go onto another picture (`smallOnto`). The
    /// last: 1 when the picture is written as light, 0 as it is shown.
    written: [4]f32,

    /// For `forward`'s last lane: only what is in `layer` is drawn.
    pub fn only(layer: u32) f32 {
        return @floatFromInt(layer + 1);
    }

    /// Of a camera at `eye` whose picture is `width` by `height`. `as_light`:
    /// the picture is written as light, for the post pass, not as it is shown.
    pub fn of(proj: zm.Mat, view_proj: zm.Mat, eye: [3]f32, width: u32, height: u32, as_light: bool) Look {
        const inverse = zm.inverse(view_proj);
        const middle = unproject(inverse, 0, 0, 0.5);
        const right = unit(sub(unproject(inverse, 1, 0, 0.5), middle));
        const up = unit(sub(unproject(inverse, 0, 1, 0.5), middle));
        const forward = unit(sub(unproject(inverse, 0, 0, 0.9), unproject(inverse, 0, 0, 0.1)));
        const perspective = proj[2][3] != 0;
        const depth_a = if (perspective) proj[2][2] * proj[2][3] else @abs(proj[2][2]);
        const depth_b = proj[3][2];
        const near = if (perspective) -depth_b / depth_a else -depth_b / depth_a;
        const far = if (perspective) depth_b / (1 - depth_a) else (1 - depth_b) / depth_a;
        const reach_x = 1 / @abs(proj[0][0]);
        const reach_y = 1 / @abs(proj[1][1]);
        return .{
            .view_proj = math.matToColMajor(view_proj),
            .eye = .{ eye[0], eye[1], eye[2], if (perspective) 1 else 0 },
            .right = .{ right[0], right[1], right[2], 2 * reach_y / @as(f32, @floatFromInt(@max(height, 1))) },
            .up = .{ up[0], up[1], up[2], 0 },
            .forward = .{ forward[0], forward[1], forward[2], 0 },
            .reach = .{ reach_x, reach_y, @max(near, 1e-3), if (far > near) far else 1e5 },
            .size = .{ @floatFromInt(width), @floatFromInt(height), depth_a, depth_b },
            .written = writtenAs(as_light),
        };
    }

    pub fn writtenAs(as_light: bool) [4]f32 {
        return .{ 1, 0, 0, if (as_light) 1 else 0 };
    }

    /// The small particles of `layer` go onto the whole picture, a pixel of
    /// which is `pixel` of this one's: that is as thin as they may get.
    pub fn smallOnto(self: *Look, pixel: f32, layer: u32) void {
        self.written[0] = pixel;
        self.written[1] = only(layer);
    }

    fn unproject(inverse: zm.Mat, x: f32, y: f32, z: f32) [3]f32 {
        const place = zm.mul(zm.f32x4(x, y, z, 1), inverse);
        return .{ place[0] / place[3], place[1] / place[3], place[2] / place[3] };
    }

    fn sub(left: [3]f32, right: [3]f32) [3]f32 {
        return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
    }

    fn unit(vector: [3]f32) [3]f32 {
        const length = @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
        return .{ vector[0] / length, vector[1] / length, vector[2] / length };
    }

    /// How far in front of the camera `place` is, in metres.
    pub fn depthOf(self: *const Look, place: [3]f32) f32 {
        const from = sub(place, self.eye[0..3].*);
        return from[0] * self.forward[0] + from[1] * self.forward[1] + from[2] * self.forward[2];
    }

    /// The part of the picture that what lies within `radius` of `place` can
    /// cover: left, top, right and bottom as shares of it, or all of it.
    pub fn shareOf(self: *const Look, place: [3]f32, radius: f32) [4]f32 {
        const from = sub(place, self.eye[0..3].*);
        const perspective = self.eye[3] > 0.5;
        const nearest = if (perspective) self.depthOf(place) - radius else 1;
        if (nearest <= self.reach[2]) return .{ 0, 0, 1, 1 };
        const across = from[0] * self.right[0] + from[1] * self.right[1] + from[2] * self.right[2];
        const above = from[0] * self.up[0] + from[1] * self.up[1] + from[2] * self.up[2];
        const wide = nearest * self.reach[0];
        const high = nearest * self.reach[1];
        // Seen at its near side, a ball is widest; at its far side its middle
        // is nearer to the middle of the picture.
        const far = if (perspective) nearest / (nearest + 2 * radius) else 1;
        const left = @min((across - radius) / wide, (across - radius) / wide * far);
        const right = @max((across + radius) / wide, (across + radius) / wide * far);
        const bottom = @min((above - radius) / high, (above - radius) / high * far);
        const top = @max((above + radius) / high, (above + radius) / high * far);
        return .{ 0.5 + 0.5 * left, 0.5 - 0.5 * top, 0.5 + 0.5 * right, 0.5 - 0.5 * bottom };
    }

    /// Whether anything within `radius` of `place` can be in the picture.
    pub fn sees(self: *const Look, place: [3]f32, radius: f32) bool {
        const from = sub(place, self.eye[0..3].*);
        const depth = self.depthOf(place);
        if (depth + radius < self.reach[2] or depth - radius > self.reach[3]) return false;
        const perspective = self.eye[3] > 0.5;
        const spread = if (perspective) @max(depth, 0) else 1;
        const across = from[0] * self.right[0] + from[1] * self.right[1] + from[2] * self.right[2];
        const above = from[0] * self.up[0] + from[1] * self.up[1] + from[2] * self.up[2];
        // How much wider the ball is seen where the picture's edge leans out.
        const lean_x = if (perspective) @sqrt(1 + self.reach[0] * self.reach[0]) else 1;
        const lean_y = if (perspective) @sqrt(1 + self.reach[1] * self.reach[1]) else 1;
        return @abs(across) <= spread * self.reach[0] + radius * lean_x and @abs(above) <= spread * self.reach[1] + radius * lean_y;
    }
};

comptime {
    std.debug.assert(@sizeOf(Show) == 80);
    std.debug.assert(@sizeOf(Look) == 176);
    std.debug.assert(@sizeOf(Round) == 16);
}

/// What the world is lit by: `scene_uniforms.wgsl`'s own buffers and maps.
pub const SceneLight = struct {
    scene: wgpu.WGPUBuffer,
    scene_size: u64,
    lights: wgpu.WGPUBuffer,
    lights_size: u64,
    indices: wgpu.WGPUBuffer,
    indices_size: u64,
    offsets: wgpu.WGPUBuffer,
    offsets_size: u64,
    shadow: wgpu.WGPUBuffer,
    shadow_size: u64,
    environment: wgpu.WGPUBuffer,
    environment_size: u64,
    sun_map: wgpu.WGPUTextureView,
    /// A lamp's six sides, for up to eight of them.
    lamp_maps: wgpu.WGPUTextureView,
    /// Those of the spots, or of all lamps and spots when there are many.
    spot_maps: wgpu.WGPUTextureView,
    /// Where each lies in there (`shadow_atlas.zig`).
    atlas: wgpu.WGPUBuffer,
    atlas_size: u64,
    /// The air and the sky, worked out for this picture (`air.zig`).
    air: wgpu.WGPUTextureView,
    /// The ambient's table, or in its place the light probes (`BouncedLight.tableOf`).
    table: wgpu.WGPUTextureView,
    /// Light bounces (`Environment.bounced_light`): the probes are there, and say what
    /// comes from all around.
    bounces: bool = false,
    compare: wgpu.WGPUSampler,
    /// The same, going round at the edges: the sun's map is kept so.
    compare_round: wgpu.WGPUSampler,
    smooth: wgpu.WGPUSampler,

    const numbers = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13, 15, 16 };
    const air_numbers = [_]u32{ 0, 8, 10, 12 };

    /// How a compute pass has them, in its group 0.
    pub fn layout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
        const stage = wgpu.WGPUShaderStage_Compute;
        const binding = buffers.binding;
        return buffers.layoutOf(device, "effects scene light", &.{
            binding(0, stage, .uniform),
            binding(1, stage, .read),
            binding(2, stage, .read),
            binding(3, stage, .read),
            binding(4, stage, .uniform),
            binding(5, stage, .shadows),
            binding(6, stage, .shadow_cubes),
            binding(7, stage, .compare),
            binding(8, stage, .uniform),
            binding(10, stage, .picture),
            binding(11, stage, .picture),
            binding(12, stage, .linear),
            binding(13, stage, .shadows),
            binding(15, stage, .compare),
            binding(16, stage, .uniform),
        });
    }

    /// The part of it a pixel asks what lies in the air before it, in group 0
    /// of whoever draws.
    pub fn airLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
        const stage = wgpu.WGPUShaderStage_Fragment;
        const binding = buffers.binding;
        return buffers.layoutOf(device, "effects scene air", &.{
            binding(0, stage, .uniform),
            binding(8, stage, .uniform),
            binding(10, stage, .picture),
            binding(12, stage, .linear),
        });
    }

    /// The group for `airLayout`; the caller lets it go.
    pub fn airGroup(self: *const SceneLight, device: wgpu.WGPUDevice, how: wgpu.WGPUBindGroupLayout) wgpu.WGPUBindGroup {
        return buffers.groupOf(device, "effects scene air", how, &.{
            .{ .part = .{ .handle = self.scene, .size = self.scene_size } },
            .{ .part = .{ .handle = self.environment, .size = self.environment_size } },
            .{ .texture = self.air },
            .{ .sampler = self.smooth },
        }, &air_numbers);
    }

    /// The group for `layout`; the caller lets it go.
    pub fn group(self: *const SceneLight, device: wgpu.WGPUDevice, how: wgpu.WGPUBindGroupLayout) wgpu.WGPUBindGroup {
        return buffers.groupOf(device, "effects scene light", how, &.{
            .{ .part = .{ .handle = self.scene, .size = self.scene_size } },
            .{ .part = .{ .handle = self.lights, .size = self.lights_size } },
            .{ .part = .{ .handle = self.indices, .size = self.indices_size } },
            .{ .part = .{ .handle = self.offsets, .size = self.offsets_size } },
            .{ .part = .{ .handle = self.shadow, .size = self.shadow_size } },
            .{ .texture = self.sun_map },
            .{ .texture = self.lamp_maps },
            .{ .sampler = self.compare },
            .{ .part = .{ .handle = self.environment, .size = self.environment_size } },
            .{ .texture = self.air },
            .{ .texture = self.table },
            .{ .sampler = self.smooth },
            .{ .texture = self.spot_maps },
            .{ .sampler = self.compare_round },
            .{ .part = .{ .handle = self.atlas, .size = self.atlas_size } },
        }, &numbers);
    }
};

/// Where the pictures are (`effects_pictures.zig`).
pub const PictureViews = struct {
    small: wgpu.WGPUTextureView,
    large: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
    /// For what does not face the camera (`effects_pictures.slanted`).
    slanted: wgpu.WGPUSampler,
};

/// What the world has behind what is drawn onto it.
pub const Behind = struct {
    depth: wgpu.WGPUTextureView,
    /// How straight on it is seen (`effects_facing.zig`).
    facing: wgpu.WGPUTextureView,
};

/// `Look.up[3]`, for a picture whose large soft particles are drawn at half
/// the resolution (`effects_half.zig`): those, and all the others.
pub const only_coarse: f32 = 1;
pub const all_but_coarse: f32 = 2;

/// One emitter to draw, and where its particles lie.
pub const Item = struct {
    show: Show,
    slot: effects_sim.Slot,
    stretch: instance_mod.Stretch,
    places: u32,
    /// The world's lights shade it.
    lit: bool,
    /// It bends the picture instead of covering it.
    bends: bool,
    /// Large and soft: at half the resolution, where a picture halves those.
    coarse: bool = false,

    fn before(_: void, left: Item, right: Item) bool {
        return left.slot.first_block < right.slot.first_block;
    }
};

/// A pass that lights something by the world (`world_light_source`): one for a scene
/// where light bounces and one for any other, each made when it is first asked for.
pub const LitPass = struct {
    label: []const u8,
    source: []const u8,
    entry: []const u8,
    made: [2]wgpu.WGPUComputePipeline = .{ null, null },

    pub fn of(self: *LitPass, device: wgpu.WGPUDevice, layouts: []const wgpu.WGPUBindGroupLayout, bounces: bool) wgpu.WGPUComputePipeline {
        const slot = &self.made[@intFromBool(bounces)];
        if (slot.* == null) slot.* = trace_pass.pipeline(device, self.label, self.source, self.entry, layouts, if (bounces) &.{.{ .name = "PROBE_LIT", .value = 1 }} else &.{});
        return slot.*;
    }

    pub fn deinit(self: *LitPass) void {
        for (self.made) |pipeline| if (pipeline != null) pipeline_share.releaseComputePipeline(pipeline);
        self.made = .{ null, null };
    }
};

/// What whoever draws particles reads (`effects_draw.wgsl`), in the order of
/// `EffectsDraw.drawHeld`.
pub fn drawBindings() [11]wgpu.WGPUBindGroupLayoutEntry {
    const vertex = wgpu.WGPUShaderStage_Vertex;
    const fragment = wgpu.WGPUShaderStage_Fragment;
    const binding = buffers.binding;
    return .{
        binding(0, vertex | fragment, .uniform),
        binding(1, vertex, .read),
        binding(2, vertex, .read),
        binding(3, vertex, .read),
        binding(4, fragment, .read),
        binding(5, vertex | fragment, .depth),
        binding(6, fragment, .pictures),
        binding(7, fragment, .pictures),
        binding(8, fragment, .linear),
        binding(9, vertex | fragment, .picture),
        binding(10, fragment, .linear),
    };
}

const Pipelines = struct {
    gather_layout: wgpu.WGPUBindGroupLayout,
    sort_layout: wgpu.WGPUBindGroupLayout,
    light_layouts: [2]wgpu.WGPUBindGroupLayout,
    draw_layout: wgpu.WGPUBindGroupLayout,
    gather: wgpu.WGPUComputePipeline,
    count: wgpu.WGPUComputePipeline,
    sum: wgpu.WGPUComputePipeline,
    sums: wgpu.WGPUComputePipeline,
    scatter: wgpu.WGPUComputePipeline,
    light: LitPass = .{ .label = "effects light", .source = light_source, .entry = "cs_light" },

    fn init(device: wgpu.WGPUDevice) Pipelines {
        const stage = wgpu.WGPUShaderStage_Compute;
        const binding = buffers.binding;
        const gather_layout = buffers.layoutOf(device, "effects gather", &.{
            binding(0, stage, .read),
            binding(1, stage, .read),
            binding(2, stage, .read),
            binding(3, stage, .read),
            binding(4, stage, .read),
            binding(5, stage, .write),
            binding(6, stage, .write),
            binding(7, stage, .uniform),
        });
        const sort_layout = buffers.layoutOf(device, "effects sort", &.{
            binding(0, stage, .read),
            binding(1, stage, .write),
            binding(2, stage, .write),
            binding(3, stage, .write),
            binding(4, stage, .write),
            binding(5, stage, .moving_uniform),
        });
        const scene_layout = SceneLight.layout(device);
        const lit_layout = buffers.layoutOf(device, "effects light", &.{
            binding(0, stage, .write),
            binding(1, stage, .read),
            binding(2, stage, .read),
            binding(3, stage, .read),
            binding(4, stage, .read),
        });
        const draw_layout = buffers.layoutOf(device, "effects draw", &drawBindings());
        const gather = buffers.computePipelines(device, "effects gather", gather_source, &.{gather_layout}, &.{"cs_gather"});
        const sort = buffers.computePipelines(device, "effects sort", sort_source, &.{sort_layout}, &.{ "cs_count", "cs_sum", "cs_sums", "cs_scatter" });
        return .{
            .gather_layout = gather_layout,
            .sort_layout = sort_layout,
            .light_layouts = .{ scene_layout, lit_layout },
            .draw_layout = draw_layout,
            .gather = gather[0],
            .count = sort[0],
            .sum = sort[1],
            .sums = sort[2],
            .scatter = sort[3],
        };
    }

    fn deinit(self: *Pipelines) void {
        for ([_]wgpu.WGPUComputePipeline{ self.gather, self.count, self.sum, self.sums, self.scatter }) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        self.light.deinit();
        for ([_]wgpu.WGPUBindGroupLayout{ self.gather_layout, self.sort_layout, self.light_layouts[0], self.light_layouts[1], self.draw_layout }) |layout| pipeline_share.releaseBindGroupLayout(layout);
    }
};

/// The blend for what is already multiplied by how solid it is.
pub const covered_blend: wgpu.WGPUBlendState = .{
    .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
    .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
};

/// How a pipeline that draws onto the scene is made.
pub const DrawKind = struct {
    label: []const u8,
    source: []const u8,
    vertex: []const u8,
    fragment: []const u8,
    format: wgpu.WGPUTextureFormat,
    blend: ?*const wgpu.WGPUBlendState = &covered_blend,
    layouts: []const wgpu.WGPUBindGroupLayout,
    /// It is drawn against the world's depth.
    in_world: bool = true,
    /// It draws a depth of its own, whatever was there.
    writes_depth: bool = false,
    vertex_buffers: []const wgpu.WGPUVertexBufferLayout = &.{},
    topology: wgpu.WGPUPrimitiveTopology = wgpu.WGPUPrimitiveTopology_TriangleStrip,

    pub fn pipeline(self: *const DrawKind, device: wgpu.WGPUDevice) wgpu.WGPURenderPipeline {
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = buffers.view(self.source),
        };
        const module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = buffers.view(self.label) });
        defer pipeline_share.releaseShaderModule(module);
        const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = buffers.view(self.label), .bindGroupLayoutCount = self.layouts.len, .bindGroupLayouts = self.layouts.ptr });
        defer pipeline_share.releasePipelineLayout(layout);
        var target = std.mem.zeroes(wgpu.WGPUColorTargetState);
        target.format = self.format;
        target.blend = self.blend;
        target.writeMask = wgpu.WGPUColorWriteMask_All;
        var fragment = std.mem.zeroes(wgpu.WGPUFragmentState);
        fragment.module = module;
        fragment.entryPoint = buffers.view(self.fragment);
        fragment.targetCount = 1;
        fragment.targets = &target;
        var depth = std.mem.zeroes(wgpu.WGPUDepthStencilState);
        depth.format = wgpu.WGPUTextureFormat_Depth32Float;
        depth.depthWriteEnabled = if (self.writes_depth) wgpu.WGPUOptionalBool_True else wgpu.WGPUOptionalBool_False;
        depth.depthCompare = if (self.writes_depth) wgpu.WGPUCompareFunction_Always else wgpu.WGPUCompareFunction_LessEqual;
        depth.stencilFront.compare = wgpu.WGPUCompareFunction_Always;
        depth.stencilBack.compare = wgpu.WGPUCompareFunction_Always;
        var desc = std.mem.zeroes(wgpu.WGPURenderPipelineDescriptor);
        desc.label = buffers.view(self.label);
        desc.layout = layout;
        desc.vertex.module = module;
        desc.vertex.entryPoint = buffers.view(self.vertex);
        desc.vertex.bufferCount = self.vertex_buffers.len;
        desc.vertex.buffers = self.vertex_buffers.ptr;
        desc.primitive.topology = self.topology;
        desc.primitive.frontFace = wgpu.WGPUFrontFace_CCW;
        desc.primitive.cullMode = wgpu.WGPUCullMode_None;
        desc.depthStencil = if (self.in_world) &depth else null;
        desc.multisample.count = 1;
        desc.multisample.mask = 0xffffffff;
        desc.fragment = &fragment;
        return pipeline_share.renderPipeline(device, &desc);
    }
};

/// What counts the pixels of effects instead of shading them, onto a picture
/// of numbers of `format` (`frame_views.zig`, which keeps it as long as it is
/// asked for).
pub const Counting = struct {
    format: wgpu.WGPUTextureFormat,
    particles: wgpu.WGPURenderPipeline = null,
    strips: wgpu.WGPURenderPipeline = null,
    air: wgpu.WGPURenderPipeline = null,

    /// Each pixel adds what it counts for, the pass's blend constant.
    const adding_up: wgpu.WGPUBlendState = .{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Constant, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
    };

    pub fn deinit(self: *Counting) void {
        for ([_]wgpu.WGPURenderPipeline{ self.particles, self.strips, self.air }) |made| if (made != null) pipeline_share.releaseRenderPipeline(made);
        self.* = undefined;
    }

    /// What each pixel counts for from here on.
    pub fn weigh(pass: wgpu.WGPURenderPassEncoder, each: f64) void {
        wgpu.wgpuRenderPassEncoderSetBlendConstant(pass, &.{ .r = each, .g = 1, .b = 1, .a = 1 });
    }

    /// What is drawn next in `pass` covers what `vertex` of `source` places,
    /// with the pipeline in `slot`, one of these.
    pub fn use(self: *const Counting, pass: wgpu.WGPURenderPassEncoder, device: wgpu.WGPUDevice, slot: *wgpu.WGPURenderPipeline, comptime source: []const u8, vertex: []const u8, layouts: []const wgpu.WGPUBindGroupLayout) void {
        if (slot.* == null) {
            const kind: DrawKind = .{
                .label = "effects count",
                .source = source ++ @embedFile("../shaders/effects_count.wgsl"),
                .vertex = vertex,
                .fragment = "fs_count",
                .format = self.format,
                .blend = &adding_up,
                .layouts = layouts,
            };
            slot.* = kind.pipeline(device);
        }
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, slot.*);
    }
};

/// A pipeline for a picture as it is shown, and one for a picture written as
/// light: a renderer draws both, now this, now that.
pub const TwoPipelines = struct {
    made: [2]wgpu.WGPURenderPipeline = .{ null, null },
    formats: [2]wgpu.WGPUTextureFormat = .{ wgpu.WGPUTextureFormat_Undefined, wgpu.WGPUTextureFormat_Undefined },
    next: usize = 0,

    pub fn deinit(self: *TwoPipelines) void {
        for (self.made) |pipeline| if (pipeline != null) pipeline_share.releaseRenderPipeline(pipeline);
        self.* = .{};
    }

    /// The one `kind` describes, made when nobody asked for its format before.
    pub fn of(self: *TwoPipelines, device: wgpu.WGPUDevice, kind: *const DrawKind) wgpu.WGPURenderPipeline {
        for (self.formats, self.made) |known, pipeline| if (known == kind.format and pipeline != null) return pipeline;
        const index = self.next;
        self.next = 1 - index;
        if (self.made[index] != null) pipeline_share.releaseRenderPipeline(self.made[index]);
        self.formats[index] = kind.format;
        self.made[index] = kind.pipeline(device);
        return self.made[index];
    }
};

/// What the last picture took.
pub const Counts = struct {
    emitters: u32 = 0,
    /// Places looked at.
    places: u32 = 0,
    bends: u32 = 0,
};

pub const EffectsDraw = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,

    pipelines: ?Pipelines = null,
    draw_pipelines: TwoPipelines = .{},
    clouds: effects_cloud.Clouds = .{},

    shows: Growing = .{ .label = "effects shows" },
    blocks: Growing = .{ .label = "effects drawn blocks" },
    drawn: Growing = .{ .label = "effects drawn", .least = 1 << 17 },
    entries: Growing = .{ .label = "effects entries", .least = 1 << 14 },
    entries_back: Growing = .{ .label = "effects entries back", .least = 1 << 14 },
    counts: Growing = .{ .label = "effects digit counts", .least = 1 << 14 },
    sums: Growing = .{ .label = "effects digit sums", .least = 2048 },
    arguments: Growing = .{ .label = "effects draw arguments", .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Indirect | wgpu.WGPUBufferUsage_CopySrc | wgpu.WGPUBufferUsage_CopyDst, .least = 16 },
    rounds: Growing = .{ .label = "effects rounds", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = 2 * round_stride },
    look: Growing = .{ .label = "effects look", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(Look) },

    show_list: std.ArrayList(Show) = .empty,
    block_list: std.ArrayList(Block) = .empty,
    /// The emitters whose particles are lit: those of them that hide what is
    /// behind them have a cloud (`effects_cloud.zig`).
    smoke: [most_smoke]Smoke = undefined,
    smoke_count: u32 = 0,
    /// Something has been gathered for this picture.
    ready: bool = false,
    last: Counts = .{},

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) EffectsDraw {
        return .{ .allocator = allocator, .device = device, .queue = queue };
    }

    /// Give back its buffers; the next picture asks for them again.
    pub fn letGo(self: *EffectsDraw) void {
        inline for (.{ "shows", "blocks", "drawn", "entries", "entries_back", "counts", "sums", "arguments", "rounds", "look" }) |name| @field(self, name).deinit();
        self.clouds.list.deinit();
    }

    pub fn deinit(self: *EffectsDraw) void {
        self.letGo();
        self.show_list.deinit(self.allocator);
        self.block_list.deinit(self.allocator);
        self.draw_pipelines.deinit();
        self.clouds.deinit();
        if (self.pipelines) |*pipelines| pipelines.deinit();
        self.* = undefined;
    }

    pub fn prepare(self: *EffectsDraw) void {
        if (self.pipelines == null) self.pipelines = Pipelines.init(self.device);
        self.clouds.prepare(self.device);
    }

    /// Make what lights them, for a scene where light bounces or any other.
    pub fn prepareLight(self: *EffectsDraw, bounces: bool) void {
        self.prepare();
        const pipelines = &self.pipelines.?;
        _ = pipelines.light.of(self.device, &pipelines.light_layouts, bounces);
    }

    /// Which of the smoke lies in the picture before a thing that is drawn.
    pub const Before = struct {
        /// The thing's own layer: what is in a later one is drawn over it.
        layer: u32 = std.math.maxInt(u32),
        /// Only what is drawn at half the resolution.
        coarse: bool = false,
    };

    /// The emitters of that smoke into `list`, and how many there are.
    pub fn smokeBefore(self: *const EffectsDraw, which: Before, list: *[most_smoke]u32) u32 {
        var count: u32 = 0;
        for (self.smoke[0..self.smoke_count]) |cloud| {
            if (cloud.layer > which.layer or (which.coarse and !cloud.coarse)) continue;
            list[count] = cloud.emitter;
            count += 1;
        }
        return count;
    }

    /// The camera everything after this is seen by.
    pub fn setLook(self: *EffectsDraw, look: *const Look) void {
        _ = self.look.ensure(self.device, 0, null);
        self.look.write(self.queue, 0, std.mem.asBytes(look));
    }

    /// Work out what every particle of `items` looks like to the camera
    /// (`setLook`), the farthest first, lit by `light`.
    pub fn gather(self: *EffectsDraw, encoder: wgpu.WGPUCommandEncoder, sim: *const effects_sim.Simulation, items: []Item, light: *const SceneLight) error{OutOfMemory}!void {
        self.ready = false;
        self.smoke_count = 0;
        self.last = .{ .emitters = @intCast(items.len) };
        if (items.len == 0) return;
        self.prepare();
        // By where they lie, so two as far off as each other are always drawn
        // in the same order.
        std.mem.sortUnstable(Item, items, {}, Item.before);
        self.show_list.clearRetainingCapacity();
        self.block_list.clearRetainingCapacity();
        var smoke_count: u32 = 0;
        for (items) |*item| {
            if (item.lit and smoke_count < most_smoke) {
                self.smoke[smoke_count] = .{ .emitter = item.slot.emitter, .layer = item.show.ids[3], .coarse = item.coarse };
                smoke_count += 1;
            }
            const number: u32 = @intCast(self.show_list.items.len);
            try self.show_list.append(self.allocator, item.show);
            const runs = item.stretch.blocks(item.places);
            for ([_][2]u32{ runs[1], runs[0] }) |run| {
                for (run[0]..run[1]) |block| try self.block_list.append(self.allocator, .{ .show = number, .number = @intCast(block) });
            }
            self.last.bends += @intFromBool(item.bends);
        }
        const blocks: u32 = @intCast(self.block_list.items.len);
        if (blocks == 0) return;
        self.smoke_count = smoke_count;
        const entries = blocks * params.block_size;
        self.last.places = entries;
        const tiles = (entries + tile - 1) / tile;
        const device = self.device;
        _ = self.shows.ensure(device, self.show_list.items.len * @sizeOf(Show), null);
        _ = self.blocks.ensure(device, self.block_list.items.len * @sizeOf(Block), null);
        _ = self.drawn.ensure(device, sim.particles.size / @sizeOf(params.Particle) * drawn_size, null);
        _ = self.entries.ensure(device, @as(u64, entries) * 4, null);
        _ = self.entries_back.ensure(device, @as(u64, entries) * 4, null);
        _ = self.counts.ensure(device, @as(u64, tiles) * digits * 4, null);
        _ = self.sums.ensure(device, (@as(u64, tiles) * digits + tile - 1) / tile * 4, null);
        _ = self.arguments.ensure(device, 16, null);
        _ = self.rounds.ensure(device, 0, null);
        self.shows.write(self.queue, 0, std.mem.sliceAsBytes(self.show_list.items));
        self.blocks.write(self.queue, 0, std.mem.sliceAsBytes(self.block_list.items));
        for ([_]Round{
            .{ .shift = 18, .entries = entries, .tiles = tiles, .is_packed = 0 },
            .{ .shift = 25, .entries = entries, .tiles = tiles, .is_packed = 1 },
        }, 0..) |round, index| self.rounds.write(self.queue, index * round_stride, std.mem.asBytes(&round));

        const pipelines = &self.pipelines.?;
        const gather_group = buffers.groupOf(device, "effects gather", pipelines.gather_layout, &.{
            .{ .buffer = &sim.particles },
            .{ .buffer = &sim.emitters },
            .{ .buffer = &sim.tables },
            .{ .buffer = &self.shows },
            .{ .buffer = &self.blocks },
            .{ .buffer = &self.drawn },
            .{ .buffer = &self.entries },
            .{ .buffer = &self.look },
        }, null);
        defer wgpu.wgpuBindGroupRelease(gather_group);
        const pass = buffers.beginCompute(encoder, "effects gather");
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipelines.gather);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, gather_group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, blocks, 1, 1);
        buffers.endCompute(pass);
        self.sort(encoder, tiles);
        self.shade(encoder, sim, entries, light);
        self.ready = true;
    }

    fn sort(self: *EffectsDraw, encoder: wgpu.WGPUCommandEncoder, tiles: u32) void {
        const pipelines = &self.pipelines.?;
        const pass = buffers.beginCompute(encoder, "effects sort");
        defer buffers.endCompute(pass);
        for ([_][2]*const Growing{ .{ &self.entries, &self.entries_back }, .{ &self.entries_back, &self.entries } }, 0..) |way, round| {
            const group = buffers.groupOf(self.device, "effects sort", pipelines.sort_layout, &.{
                .{ .buffer = way[0] },
                .{ .buffer = way[1] },
                .{ .buffer = &self.counts },
                .{ .buffer = &self.sums },
                .{ .buffer = &self.arguments },
                .{ .part = .{ .handle = self.rounds.handle, .size = @sizeOf(Round) } },
            }, null);
            defer wgpu.wgpuBindGroupRelease(group);
            const offset: u32 = @intCast(round * round_stride);
            const stretches = (tiles * digits + tile - 1) / tile;
            for ([_]struct { wgpu.WGPUComputePipeline, u32 }{
                .{ pipelines.count, tiles },
                .{ pipelines.sum, stretches },
                .{ pipelines.sums, 1 },
                .{ pipelines.scatter, tiles },
            }) |turn| {
                wgpu.wgpuComputePassEncoderSetPipeline(pass, turn[0]);
                wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &offset);
                wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, turn[1], 1, 1);
            }
        }
    }

    fn shade(self: *EffectsDraw, encoder: wgpu.WGPUCommandEncoder, sim: *const effects_sim.Simulation, entries: u32, light: *const SceneLight) void {
        const pipelines = &self.pipelines.?;
        const scene_group = light.group(self.device, pipelines.light_layouts[0]);
        defer wgpu.wgpuBindGroupRelease(scene_group);
        self.clouds.ensure(self.device, sim);
        const own_group = buffers.groupOf(self.device, "effects light", pipelines.light_layouts[1], &.{
            .{ .buffer = &self.drawn },
            .{ .buffer = &self.entries },
            .{ .buffer = &sim.emitters },
            .{ .buffer = &self.arguments },
            .{ .buffer = &self.clouds.list },
        }, null);
        defer wgpu.wgpuBindGroupRelease(own_group);
        const pass = buffers.beginCompute(encoder, "effects light");
        defer buffers.endCompute(pass);
        self.clouds.measure(self.device, pass, sim, &self.shows, self.show_list.items.len);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipelines.light.of(self.device, &pipelines.light_layouts, light.bounces));
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, scene_group, 0, null);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, own_group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (entries + 63) / 64, 1, 1);
    }

    /// Draw what was gathered in `pass`, which draws onto a picture of
    /// `format`, seen by `look`. The pass tests against `behind`'s depth.
    pub fn draw(self: *EffectsDraw, pass: wgpu.WGPURenderPassEncoder, sim: *const effects_sim.Simulation, format: wgpu.WGPUTextureFormat, look: *const Growing, behind: *const Behind, pictures: *const PictureViews) void {
        if (!self.ready) return;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelineFor(format));
        self.drawAll(pass, sim, look, behind, pictures);
    }

    /// The same once more, its pixels counted.
    pub fn countPixels(self: *const EffectsDraw, pass: wgpu.WGPURenderPassEncoder, counting: *Counting, sim: *const effects_sim.Simulation, look: *const Growing, behind: *const Behind, pictures: *const PictureViews) void {
        if (!self.ready) return;
        counting.use(pass, self.device, &counting.particles, draw_source, "vs_particle", &.{self.pipelines.?.draw_layout});
        self.drawAll(pass, sim, look, behind, pictures);
    }

    pub fn drawAll(self: *const EffectsDraw, pass: wgpu.WGPURenderPassEncoder, sim: *const effects_sim.Simulation, look: *const Growing, behind: *const Behind, pictures: *const PictureViews) void {
        const group = buffers.groupOf(self.device, "effects draw", self.pipelines.?.draw_layout, &self.drawHeld(sim, look, behind, pictures), null);
        defer wgpu.wgpuBindGroupRelease(group);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDrawIndirect(pass, self.arguments.handle, 0);
    }

    pub fn pipelineFor(self: *EffectsDraw, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        self.prepare();
        return self.draw_pipelines.of(self.device, &.{
            .label = "effects",
            .source = draw_source,
            .vertex = "vs_particle",
            .fragment = "fs_particle",
            .format = format,
            .layouts = &.{self.pipelines.?.draw_layout},
        });
    }

    /// What a draw of them holds at `drawBindings`.
    pub fn drawHeld(self: *const EffectsDraw, sim: *const effects_sim.Simulation, look: *const Growing, behind: *const Behind, pictures: *const PictureViews) [11]buffers.Held {
        return .{
            .{ .buffer = look },
            .{ .buffer = &self.drawn },
            .{ .buffer = &self.entries },
            .{ .buffer = &sim.emitters },
            .{ .buffer = &sim.tables },
            .{ .texture = behind.depth },
            .{ .texture = pictures.small },
            .{ .texture = pictures.large },
            .{ .sampler = pictures.sampler },
            .{ .texture = behind.facing },
            .{ .sampler = pictures.slanted },
        };
    }
};

/// A pass that adds to `target`, tested against a depth it may read.
pub fn beginOn(encoder: wgpu.WGPUCommandEncoder, label: []const u8, target: wgpu.WGPUTextureView, depth: ?wgpu.WGPUTextureView) wgpu.WGPURenderPassEncoder {
    var color = std.mem.zeroes(wgpu.WGPURenderPassColorAttachment);
    color.view = target;
    color.depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED;
    color.loadOp = wgpu.WGPULoadOp_Load;
    color.storeOp = wgpu.WGPUStoreOp_Store;
    var depth_attachment = std.mem.zeroes(wgpu.WGPURenderPassDepthStencilAttachment);
    depth_attachment.view = depth orelse null;
    depth_attachment.depthReadOnly = @intFromBool(true);
    depth_attachment.stencilReadOnly = @intFromBool(true);
    var desc = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
    desc.label = buffers.view(label);
    desc.colorAttachmentCount = 1;
    desc.colorAttachments = &color;
    desc.depthStencilAttachment = if (depth != null) &depth_attachment else null;
    return passes.beginRender(encoder, &desc);
}

test {
    _ = @import("effects_draw_tests.zig");
    _ = @import("effects_scene_tests.zig");
    _ = @import("effects_cloud_tests.zig");
}
