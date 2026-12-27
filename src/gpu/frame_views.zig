//! **Drawing a view of what a picture costs** (docs/RENDERING.md → "Views of
//! what a picture costs"; `debug_draw/views.zig` has the names, the colours
//! and the words). The frame is drawn as ever; then what it drew is drawn once
//! more, through the frame's own vertex stages, into a picture of numbers
//! (`shaders/frame_views.wgsl`): how many lights reach this pixel, which detail
//! level it is. The numbers are then shown as colours in place of the game's
//! picture, under the editor's handles.
//!
//! The frame's own pipelines and shaders know nothing of it. While no view is
//! asked for, nothing here is made and nothing is kept.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const views = @import("../debug_draw/views.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_cache = @import("../assets/cache.zig");
const gltf = @import("../assets/gltf.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const crowd_draw = @import("crowd_draw.zig");
const culling = @import("culling.zig");
const effects_draw = @import("effects_draw.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const particle_pipeline = @import("particle_pipeline.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_system = @import("shadow_system.zig");
const meshKey = @import("world_shadows.zig").meshKey;
const sprite_pipeline = @import("sprite_pipeline.zig");
const submit = @import("submit.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const world_renderer = @import("world_renderer.zig");

const Allocator = std.mem.Allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const DrawCommand = forward.DrawCommand;
const InstanceData = gpu_types.InstanceData;
const View = views.View;

/// Nobody can ask for a view in a browser: its build carries none of this.
const native = builtin.cpu.arch != .wasm32;

/// The numbers' format: 11 bits hold a count exactly to 2,048, and shadows are
/// told in thousands of triangles.
pub const numbers_format = wgpu.WGPUTextureFormat_RGBA16Float;
/// Bytes a pixel of it takes.
pub const numbers_pixel_bytes = 8;
/// The largest number put in a pixel: past 65,504 an f16 is infinite.
const largest = 60_000;

/// The most boxes of hidden things drawn.
const most_boxes = 4096;

/// What a renderer keeps of the views.
pub const Views = struct {
    /// What its pictures show.
    shown: View = .none,
    /// The boxes of what this frame's occluders hid, while `View.hidden` is
    /// shown.
    hidden: std.ArrayList(culling.Box) = .empty,
    /// What draws them, while one is shown.
    made: ?Pass = null,

    pub fn deinit(self: *Views, allocator: Allocator) void {
        self.hidden.deinit(allocator);
        self.release();
    }

    /// Before anything of a frame is culled.
    pub fn beginFrame(self: *Views) void {
        self.hidden.clearRetainingCapacity();
    }

    /// `box` stands behind an occluder.
    pub fn noteHidden(self: *Views, allocator: Allocator, box: culling.Box) void {
        if (self.shown != .hidden or self.hidden.items.len >= most_boxes) return;
        // Without the memory for it, the picture has a box less.
        self.hidden.append(allocator, box) catch return;
    }

    /// Whether the picture is of detail levels, so that a readback must choose
    /// them as the game does.
    pub fn needsLevels(self: *const Views) bool {
        return self.shown == .detail or self.shown == .shadows;
    }

    /// Put the view in place of the finished picture, or give back what the
    /// last one took.
    pub fn draw(self: *Views, renderer: *WorldRenderer, world: *const World, target: *const world_renderer.ColorTarget, shadows: *const shadow_system.ShadowFrameData, view_proj: math.Mat) error{OutOfMemory}!void {
        if (comptime !native) return;
        if (self.shown == .none) return self.release();
        if (self.made == null) self.made = .init(renderer.allocator, renderer.device, renderer.queue);
        try self.made.?.draw(self, renderer, world, target, shadows, view_proj);
    }

    /// The numbers under the last picture of a view, for who reads them back.
    pub fn numbers(self: *const Views) ?wgpu.WGPUTexture {
        const made = self.made orelse return null;
        const sized = made.sized orelse return null;
        return sized.numbers.texture;
    }

    fn release(self: *Views) void {
        if (comptime !native) return;
        if (self.made) |*made| made.deinit();
        self.made = null;
    }
};

/// Whose vertices a draw's are: the frame's own vertex stage for it.
pub const Stage = enum {
    mesh,
    skinned,
    crowd,
    crowd_vat,
    crowd_vat_lod,
    card,
    sprite,
    particle,
    strip,
    gpu_particle,

    fn entry(self: Stage) []const u8 {
        return switch (self) {
            .mesh, .skinned, .sprite, .particle => "vs_main",
            .crowd => "vs_crowd",
            .crowd_vat => "vs_crowd_vat",
            .crowd_vat_lod => "vs_crowd_vat_lod",
            .card => "vs_impostor",
            .strip => "vs_ribbon",
            .gpu_particle => "vs_gpu",
        };
    }

    fn source(self: Stage) []const u8 {
        return switch (self) {
            .mesh => mesh_source,
            .skinned => skinned_source,
            .crowd, .crowd_vat, .crowd_vat_lod, .card => crowd_source,
            .sprite => sprite_source,
            .particle, .strip, .gpu_particle => particle_source,
        };
    }

    fn of(draw: *const DrawCommand) Stage {
        if (draw.indirect) |indirect| return switch (indirect.stage) {
            .mesh => .crowd,
            .vat => .crowd_vat,
            .vat_lod => .crowd_vat_lod,
            .card => .card,
        };
        return if (draw.skin_vertex_buffer != null) .skinned else .mesh;
    }
};

/// What a view asks of each of a draw's pixels.
pub const Fragment = enum {
    number,
    lights,
    texels,
    laid_texels,
    sprite_texels,
    count,
    count_solid,
    count_holes,
    card_number,
    card_lights,
    card_solid,
    card_holes,

    fn entry(self: Fragment) []const u8 {
        return switch (self) {
            inline else => |tag| "fs_" ++ @tagName(tag),
        };
    }

    /// The card's read the crowd's own picture of a unit.
    fn source(self: Fragment) []const u8 {
        return switch (self) {
            .card_number, .card_lights, .card_solid, .card_holes => crowd_source,
            .laid_texels => laid_source,
            else => fragment_source,
        };
    }
};

const mesh_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/vertex_io.wgsl") ++ @embedFile("../shaders/standard_vs.wgsl");
const skinned_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/vertex_io_skin.wgsl") ++ @embedFile("../shaders/standard_skin_vs.wgsl");
const fragment_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/frame_views.wgsl");
const laid_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/surface_layout.wgsl") ++ @embedFile("../shaders/frame_views.wgsl") ++ @embedFile("../shaders/frame_view_laid.wgsl");
const crowd_source = crowd_draw.main_source ++ @embedFile("../shaders/frame_views.wgsl") ++ @embedFile("../shaders/frame_view_cards.wgsl");
const sprite_source = sprite_pipeline.shader_source;
const particle_source = particle_pipeline.shader_source;
const colors_source = @embedFile("../shaders/frame_view_colors.wgsl");

/// What a draw does to the numbers and the depth.
const Mode = enum {
    /// The nearest wins.
    cover,
    /// Counted with what is already there, and hides what comes after.
    add,
    /// Counted, and hides nothing.
    add_over,
    /// The last one drawn wins, and hides nothing: a sprite over a sprite.
    over,

    fn adds(self: Mode) bool {
        return self == .add or self == .add_over;
    }

    fn writesDepth(self: Mode) bool {
        return self == .cover or self == .add;
    }
};

const Key = struct {
    stage: Stage,
    fragment: Fragment,
    mode: Mode,
    two_sided: bool = false,
    /// Of `Fragment.laid_texels`: the maps laid larger far off, and in metres.
    far: bool = false,
    world: bool = false,
};

/// `frame_view_colors.wgsl`'s `ViewColors`, byte for byte.
const Colors = extern struct {
    head: [4]f32,
    empty: [4]f32,
    steps: [views.most_steps][4]f32 = @splat(@splat(0)),
    boxes: [4]f32,
    view_proj: [16]f32,

    comptime {
        std.debug.assert(@sizeOf(Colors) == 240);
    }

    fn of(view: View, view_proj: math.Mat) Colors {
        var colors: Colors = .{
            .head = .{ @floatFromInt(view.steps().len), @floatFromInt(@intFromBool(view == .overdraw)), 0, 0 },
            .empty = shade(views.empty_color, 0),
            .boxes = shade(views.hidden_box_color, 0),
            .view_proj = math.matToColMajor(view_proj),
        };
        for (view.steps(), colors.steps[0..view.steps().len]) |step, *slot| slot.* = shade(step.color, step.from);
        return colors;
    }

    fn shade(color: [3]u8, last: f32) [4]f32 {
        return .{ @as(f32, @floatFromInt(color[0])) / 255, @as(f32, @floatFromInt(color[1])) / 255, @as(f32, @floatFromInt(color[2])) / 255, last };
    }
};

const Surface = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,

    fn init(device: wgpu.WGPUDevice, name: []const u8, width: u32, height: u32, format: wgpu.WGPUTextureFormat, usage: wgpu.WGPUTextureUsage) Surface {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label(name),
            .usage = usage,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn deinit(self: Surface) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
    }
};

/// What the view of one size of picture is drawn into.
const Sized = struct {
    width: u32,
    height: u32,
    numbers: Surface,
    depth: Surface,
    /// The uniform and the numbers, for the colours.
    group: wgpu.WGPUBindGroup,

    fn deinit(self: Sized) void {
        wgpu.wgpuBindGroupRelease(self.group);
        self.numbers.deinit();
        self.depth.deinit();
    }
};

/// The pass itself: made for the first picture of a view.
pub const Pass = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    sized: ?Sized = null,
    pipelines: std.AutoHashMapUnmanaged(Key, wgpu.WGPURenderPipeline) = .empty,
    /// What counts the pixels of effects.
    effects: effects_draw.Counting = .{ .format = numbers_format },
    /// The numbers' colours, and the boxes over them.
    picture: ?wgpu.WGPURenderPipeline = null,
    boxes: ?wgpu.WGPURenderPipeline = null,
    colors_layout: wgpu.WGPUBindGroupLayout,
    uniforms: wgpu.WGPUBuffer,
    box_buffer: ?wgpu.WGPUBuffer = null,
    box_capacity: usize = 0,

    fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Pass {
        var entries = [_]wgpu.WGPUBindGroupLayoutEntry{ std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry), std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry) };
        entries[0].binding = 0;
        entries[0].visibility = wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment;
        entries[0].buffer.type = wgpu.WGPUBufferBindingType_Uniform;
        entries[1].binding = 1;
        entries[1].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[1].texture.sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat;
        entries[1].texture.viewDimension = wgpu.WGPUTextureViewDimension_2D;
        return .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .colors_layout = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("view_colors"), .entryCount = entries.len, .entries = &entries }),
            .uniforms = createBuffer(device, "view_colors", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Colors)),
        };
    }

    fn deinit(self: *Pass) void {
        if (self.sized) |sized| sized.deinit();
        var made = self.pipelines.valueIterator();
        while (made.next()) |pipeline| pipeline_share.releaseRenderPipeline(pipeline.*);
        self.pipelines.deinit(self.allocator);
        self.effects.deinit();
        if (self.picture) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        if (self.boxes) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        pipeline_share.releaseBindGroupLayout(self.colors_layout);
        if (self.box_buffer) |buffer| wgpu.wgpuBufferRelease(buffer);
        wgpu.wgpuBufferRelease(self.uniforms);
        self.* = undefined;
    }

    fn ensureSize(self: *Pass, width: u32, height: u32) Sized {
        if (self.sized) |sized| {
            if (sized.width == width and sized.height == height) return sized;
            sized.deinit();
        }
        const attachment = wgpu.WGPUTextureUsage_RenderAttachment;
        const numbers: Surface = .init(self.device, "view_numbers", width, height, numbers_format, attachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc);
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.uniforms, .offset = 0, .size = @sizeOf(Colors), .sampler = null, .textureView = null },
            .{ .nextInChain = null, .binding = 1, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = numbers.view },
        };
        self.sized = .{
            .width = width,
            .height = height,
            .numbers = numbers,
            .depth = .init(self.device, "view_depth", width, height, wgpu.WGPUTextureFormat_Depth32Float, attachment),
            .group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("view_colors"), .layout = self.colors_layout, .entryCount = entries.len, .entries = &entries }),
        };
        return self.sized.?;
    }

    fn draw(self: *Pass, asked: *const Views, renderer: *WorldRenderer, world: *const World, target: *const world_renderer.ColorTarget, shadows: *const shadow_system.ShadowFrameData, view_proj: math.Mat) error{OutOfMemory}!void {
        const view = asked.shown;
        const sized = self.ensureSize(target.width, target.height);
        const colors: Colors = .of(view, view_proj);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, &colors, @sizeOf(Colors));
        const per_draw: PerDraw = try .of(renderer.frame_arena.allocator(), view, renderer, world, shadows);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("view") });
        {
            const color = attach(sized.numbers.view, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
            const depth = wgpu.WGPURenderPassDepthStencilAttachment{
                .view = sized.depth.view,
                .depthLoadOp = wgpu.WGPULoadOp_Clear,
                .depthStoreOp = wgpu.WGPUStoreOp_Discard,
                .depthClearValue = 1.0,
                .depthReadOnly = @intFromBool(false),
                .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
                .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
                .stencilClearValue = 0,
                .stencilReadOnly = @intFromBool(true),
            };
            const pass = passes.beginRender(encoder, &.{
                .nextInChain = null,
                .label = label("view"),
                .colorAttachmentCount = 1,
                .colorAttachments = &color,
                .depthStencilAttachment = &depth,
                .occlusionQuerySet = null,
                .timestampWrites = null,
            });
            var recorder: Recorder = .{ .pass = pass, .owner = self, .renderer = renderer };
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, renderer.pipeline.scene_bind_group, 0, null);
            if (view == .overdraw) try recorder.count() else try recorder.number(view, &per_draw);
            passes.endRender(pass);
        }
        {
            const color = attach(target.view, .{ .r = 0, .g = 0, .b = 0, .a = 1 });
            const pass = passes.beginRender(encoder, &.{
                .nextInChain = null,
                .label = label("view_colors"),
                .colorAttachmentCount = 1,
                .colorAttachments = &color,
                .depthStencilAttachment = null,
                .occlusionQuerySet = null,
                .timestampWrites = null,
            });
            if (self.picture == null) self.picture = self.colorsPipeline(renderer.pipeline.surface_format, .picture);
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.picture.?);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, sized.group, 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
            const hidden = asked.hidden.items;
            if (view == .hidden and hidden.len != 0) {
                if (self.boxes == null) self.boxes = self.colorsPipeline(renderer.pipeline.surface_format, .boxes);
                const bytes = try self.uploadBoxes(renderer.frame_arena.allocator(), hidden);
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.boxes.?);
                wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.box_buffer.?, 0, bytes);
                wgpu.wgpuRenderPassEncoderDraw(pass, 36, @intCast(hidden.len), 0, 0);
            }
            passes.endRender(pass);
        }
        submit.submitEncoder(self.queue, encoder, "view");
    }

    /// Answers how many bytes of `box_buffer` they take.
    fn uploadBoxes(self: *Pass, arena: Allocator, hidden: []const culling.Box) error{OutOfMemory}!u64 {
        const corners = try arena.alloc([6]f32, hidden.len);
        for (corners, hidden) |*slot, box| slot.* = box.min ++ box.max;
        if (self.box_capacity < hidden.len) {
            if (self.box_buffer) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.box_capacity = std.math.ceilPowerOfTwoAssert(usize, hidden.len);
            self.box_buffer = createBuffer(self.device, "view_boxes", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, self.box_capacity * @sizeOf([6]f32));
        }
        const bytes = std.mem.sliceAsBytes(corners);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.box_buffer.?, 0, bytes.ptr, bytes.len);
        return bytes.len;
    }

    fn colorsPipeline(self: *Pass, format: wgpu.WGPUTextureFormat, what: enum { picture, boxes }) wgpu.WGPURenderPipeline {
        const module = createShaderModule(self.device, "view_colors", colors_source);
        defer pipeline_share.releaseShaderModule(module);
        const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("view_colors"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &self.colors_layout });
        defer pipeline_share.releasePipelineLayout(layout);
        const corners = [_]wgpu.WGPUVertexAttribute{
            .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
            .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        };
        const buffer = wgpu.WGPUVertexBufferLayout{ .arrayStride = @sizeOf([6]f32), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = corners.len, .attributes = &corners };
        return createPipeline(self.device, .{
            .name = "view_colors",
            .layout = layout,
            .vertex = module,
            .vertex_entry = if (what == .picture) "vs_picture" else "vs_box",
            .buffers = if (what == .picture) &.{} else &.{buffer},
            .fragment = module,
            .fragment_entry = if (what == .picture) "fs_picture" else "fs_box",
            .format = format,
        });
    }

    fn pipelineFor(self: *Pass, renderer: *const WorldRenderer, key: Key) error{OutOfMemory}!wgpu.WGPURenderPipeline {
        const slot = try self.pipelines.getOrPut(self.allocator, key);
        if (!slot.found_existing) slot.value_ptr.* = numbersPipeline(self.device, renderer, key);
        return slot.value_ptr.*;
    }
};

/// What a draw's pixels say in a view that has one number for the whole of it.
const PerDraw = union(enum) {
    none,
    /// By index buffer, or by vertex buffer for a mesh without one.
    detail: std.AutoHashMapUnmanaged(usize, views.Detail),
    /// Thousands of triangles of shadow, by mesh.
    shadows: std.AutoHashMapUnmanaged(usize, f64),

    fn of(arena: Allocator, view: View, renderer: *WorldRenderer, world: *const World, shadows: *const shadow_system.ShadowFrameData) error{OutOfMemory}!PerDraw {
        return switch (view) {
            .detail => .{ .detail = try detailLevels(arena, renderer, world) },
            .shadows => .{ .shadows = try shadowTriangles(arena, renderer, shadows) },
            else => .none,
        };
    }

    fn number(self: *const PerDraw, draw: *const DrawCommand) f64 {
        return switch (self.*) {
            .none => 0,
            .detail => |*levels| @floatFromInt(@backingInt(levelOf(levels, draw))),
            .shadows => |*meshes| if (draw.cast_shadows and !draw.lets_light) @min(meshes.get(meshKey(draw)) orelse 0, largest) else 0,
        };
    }

    fn levelOf(levels: *const std.AutoHashMapUnmanaged(usize, views.Detail), draw: *const DrawCommand) views.Detail {
        if (draw.indirect) |indirect| switch (indirect.stage) {
            .card => return .card,
            .vat_lod => return .second,
            .mesh, .vat => if (indirect.has_further) return .finest,
        } else if (levels.get(levelKey(draw.index_buffer, draw.vertex_buffer))) |level| return level;
        // What the engine makes itself (a cube, a ground, water) has as many
        // triangles as it needs.
        return .none;
    }
};

fn levelKey(index_buffer: ?wgpu.WGPUBuffer, vertex_buffer: wgpu.WGPUBuffer) usize {
    return @intFromPtr(index_buffer orelse vertex_buffer);
}

/// Every loaded model's levels, by what each is drawn from.
fn detailLevels(arena: Allocator, renderer: *WorldRenderer, world: *const World) error{OutOfMemory}!std.AutoHashMapUnmanaged(usize, views.Detail) {
    var levels: std.AutoHashMapUnmanaged(usize, views.Detail) = .empty;
    var assets = renderer.assets.meshes.valueIterator();
    while (assets.next()) |slot| {
        const asset: *const asset_cache.MeshAsset = slot.* orelse continue;
        for (asset.buffers) |*mesh| {
            const dense = trianglesOf(mesh.index_buffer != null, mesh.index_count, mesh.vertex_count) >= views.Detail.dense_triangles;
            try levels.put(arena, levelKey(mesh.index_buffer, mesh.vertex_buffer), if (mesh.level_count != 0) .finest else if (dense) .none_and_dense else .none);
            for (mesh.levels[0..mesh.level_count], 1..) |level, index| try levels.put(arena, @intFromPtr(level.index_buffer), .at(index));
        }
    }
    // The ones somebody made by hand.
    for (world.entitiesWith(components.Lod)) |entity| {
        const lod = world.getComponent(entity, components.Lod) orelse continue;
        const base = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (lod.mesh1_len == 0 and lod.mesh2_len == 0) continue;
        try markLevel(arena, &levels, renderer, base.getMesh(), .finest);
        try markLevel(arena, &levels, renderer, lod.getMesh1(), .second);
        try markLevel(arena, &levels, renderer, lod.getMesh2(), if (lod.mesh1_len == 0) .second else .third);
    }
    return levels;
}

fn markLevel(arena: Allocator, levels: *std.AutoHashMapUnmanaged(usize, views.Detail), renderer: *const WorldRenderer, reference: []const u8, level: views.Detail) error{OutOfMemory}!void {
    const ref = asset_path.parseRef(reference);
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const key = asset_cache.keyOf(&buffer, ref.path) orelse return;
    const asset = (renderer.assets.meshes.get(key) orelse return) orelse return;
    for (asset.model.primitives, asset.buffers) |*primitive, *mesh| {
        if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
        try levels.put(arena, levelKey(mesh.index_buffer, mesh.vertex_buffer), level);
    }
}

fn trianglesOf(indexed: bool, index_count: u32, vertex_count: u32) u64 {
    return (if (indexed) index_count else vertex_count) / 3;
}

/// Of maps that are kept, what this frame drew of them. Of any other, every pass
/// draws every caster whole: what a mesh adds is its triangles, times its
/// copies, times the passes.
fn shadowTriangles(arena: Allocator, renderer: *const WorldRenderer, shadows: *const shadow_system.ShadowFrameData) error{OutOfMemory}!std.AutoHashMapUnmanaged(usize, f64) {
    if (renderer.shadow_maps.triangles_by_mesh) |drawn| return drawn;
    const cascades: u32 = if (shadows.has_directional) @min(shadows.cascade_count, renderer.pipeline.sun_shadow_layers) else 0;
    const tiles: u32 = if (shadows.under != null) 4 else 0;
    var others: u32 = shadows.spot_shadow_count;
    for (shadows.local_shadows[0..shadows.local_shadow_count]) |*local| others += local.face_count;
    var meshes: std.AutoHashMapUnmanaged(usize, f64) = .empty;
    for (renderer.draws.items) |*draw| {
        if (!draw.cast_shadows or draw.lets_light) continue;
        var copies: u64 = 0;
        if (draw.indirect) |indirect| {
            for (indirect.shadow_copies, 0..) |count, list| {
                const times: u64 = switch (list) {
                    forward.under_list => tiles,
                    forward.lamp_list => others,
                    else => @intFromBool(list < cascades),
                };
                copies += count * times;
            }
        } else copies = @as(u64, draw.instance_count) * (cascades + others + tiles);
        const slot = try meshes.getOrPutValue(arena, meshKey(draw), 0);
        slot.value_ptr.* += @as(f64, @floatFromInt(copies * trianglesOf(draw.index_buffer != null, draw.index_count, draw.vertex_count))) / 1000;
    }
    return meshes;
}

/// One pass being recorded over the frame's lists.
const Recorder = struct {
    pass: wgpu.WGPURenderPassEncoder,
    owner: *Pass,
    renderer: *WorldRenderer,
    bound: ?wgpu.WGPURenderPipeline = null,

    /// The nearest mesh's number.
    fn number(self: *Recorder, view: View, per_draw: *const PerDraw) error{OutOfMemory}!void {
        for (self.renderer.draws.items) |*draw| {
            if (draw.shadow_only) continue;
            const stage: Stage = .of(draw);
            const laid = view == .textures and self.laysItsMaps(draw);
            const fragment: Fragment = switch (view) {
                .lights => if (stage == .card) .card_lights else .lights,
                // A card's picture is the unit's own, made at the size it is seen at.
                .textures => if (stage == .card) .card_number else if (laid) .laid_texels else .texels,
                else => if (stage == .card) .card_number else .number,
            };
            try self.use(.{
                .stage = stage,
                .fragment = fragment,
                .mode = .cover,
                .two_sided = draw.double_sided,
                .far = laid and draw.surface.contains(.far),
                .world = laid and draw.surface.contains(.world),
            });
            if (laid) self.surface(draw);
            // What a stage works out itself is taken as it is.
            const own: f64 = if (fragment == .number or fragment == .card_number) per_draw.number(draw) else 1;
            self.factor(own);
            self.mesh(draw);
        }
        if (view != .textures) return;
        self.factor(1);
        try self.sprites(.sprite_texels, .over);
    }

    /// Every fragment there was.
    fn count(self: *Recorder) error{OutOfMemory}!void {
        const renderer = self.renderer;
        for (renderer.draws.items[0..renderer.opaque_count]) |*draw| {
            if (draw.shadow_only or draw.seesThrough()) continue;
            const stage: Stage = .of(draw);
            const holes = draw.holes or stage == .card;
            try self.use(.{ .stage = stage, .fragment = if (stage == .card) .card_solid else if (holes) .count_solid else .count, .mode = .add, .two_sided = draw.double_sided });
            self.mesh(draw);
            if (!holes) continue;
            try self.use(.{ .stage = stage, .fragment = if (stage == .card) .card_holes else .count_holes, .mode = .add_over, .two_sided = draw.double_sided });
            self.mesh(draw);
        }
        for (renderer.draws.items, 0..) |*draw, index| {
            if (draw.shadow_only or (index < renderer.opaque_count and !draw.seesThrough())) continue;
            try self.use(.{ .stage = .of(draw), .fragment = .count, .mode = .add_over, .two_sided = draw.double_sided });
            self.mesh(draw);
        }
        try self.sprites(.count, .add_over);
        try self.particles();
        // Last: they stand in lists of their own, with a layout of their own.
        renderer.effect_draw.countPixels(self.pass, &self.owner.effects);
    }

    fn use(self: *Recorder, key: Key) error{OutOfMemory}!void {
        const pipeline = try self.owner.pipelineFor(self.renderer, key);
        if (self.bound == pipeline) return;
        wgpu.wgpuRenderPassEncoderSetPipeline(self.pass, pipeline);
        self.bound = pipeline;
    }

    /// What the next draws' `.x` is multiplied by.
    fn factor(self: *Recorder, value: f64) void {
        wgpu.wgpuRenderPassEncoderSetBlendConstant(self.pass, &.{ .r = value, .g = 1, .b = 1, .a = 1 });
    }

    /// Whether the maps of `draw` lie elsewhere than its mesh's UVs say: larger
    /// far off, or in metres (`gpu/surface_pipeline.zig`).
    fn laysItsMaps(self: *const Recorder, draw: *const DrawCommand) bool {
        if (self.renderer.pipeline.surfaced.made == null or draw.indirect != null or draw.custom != null or draw.ground != null or !draw.layers.eql(.empty)) return false;
        return draw.surface.contains(.far) or draw.surface.contains(.world);
    }

    /// The numbers of such a surface, bound as the main pass binds them.
    fn surface(self: *Recorder, draw: *const DrawCommand) void {
        const pipeline = &self.renderer.pipeline;
        const unused: u32 = 0;
        if (draw.skin_vertex_buffer == null) wgpu.wgpuRenderPassEncoderSetBindGroup(self.pass, 2, pipeline.joint_bind_group, 1, &unused);
        wgpu.wgpuRenderPassEncoderSetBindGroup(self.pass, 3, pipeline.surfaced.groupFor(draw.*), 0, null);
    }

    /// `draw` as the main pass draws it (`ForwardPipeline.encodeMainDraw`).
    fn mesh(self: *Recorder, draw: *const DrawCommand) void {
        const pass = self.pass;
        const pipeline = &self.renderer.pipeline;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group orelse pipeline.default_material_bind_group, 0, null);
        if (draw.indirect) |indirect| {
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, indirect.main_group, 0, null);
            if (!indirect.indexed) return wgpu.wgpuRenderPassEncoderDrawIndirect(pass, indirect.args, indirect.main_offset);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, draw.index_buffer.?, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
            return wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, indirect.args, indirect.main_offset);
        }
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(InstanceData), @as(u64, draw.instance_count) * @sizeOf(InstanceData));
        if (draw.skin_vertex_buffer) |skin| {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, skin, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
            var joints: u32 = draw.joint_offset;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, pipeline.joint_bind_group, 1, &joints);
        }
        forward.encodeSeen(pass, draw);
    }

    fn sprites(self: *Recorder, fragment: Fragment, mode: Mode) error{OutOfMemory}!void {
        const renderer = self.renderer;
        if (renderer.sprite_draws.items.len == 0) return;
        try self.use(.{ .stage = .sprite, .fragment = fragment, .mode = mode });
        for (renderer.sprite_draws.items) |draw| {
            wgpu.wgpuRenderPassEncoderSetBindGroup(self.pass, 1, draw.material_bind_group, 0, null);
            self.instances(renderer.sprite_instance_buffer, draw.instance_offset, draw.instance_count, @sizeOf(gpu_types.SpriteInstance));
            wgpu.wgpuRenderPassEncoderDraw(self.pass, 4, draw.instance_count, 0, 0);
        }
    }

    fn particles(self: *Recorder) error{OutOfMemory}!void {
        const renderer = self.renderer;
        for (renderer.particle_draws.items) |draw| {
            // Its layout is made with its pipelines (`ensureGpu`).
            if (draw.kind == .gpu and renderer.particle_pipeline.gpu_pipelines == null) continue;
            try self.use(.{ .stage = switch (draw.kind) {
                .billboard => .particle,
                .strip => .strip,
                .gpu => .gpu_particle,
            }, .fragment = .count, .mode = .add_over });
            wgpu.wgpuRenderPassEncoderSetBindGroup(self.pass, 1, draw.material_bind_group, 0, null);
            switch (draw.kind) {
                .billboard => {
                    self.instances(renderer.particle_instance_buffer, draw.instance_offset, draw.instance_count, @sizeOf(gpu_types.ParticleInstance));
                    wgpu.wgpuRenderPassEncoderDraw(self.pass, 4, draw.instance_count, 0, 0);
                },
                .strip => {
                    self.instances(renderer.strip_buffer, draw.instance_offset, draw.instance_count, @sizeOf(particle_pipeline.StripVertex));
                    wgpu.wgpuRenderPassEncoderDraw(self.pass, draw.instance_count, 1, 0, 0);
                },
                .gpu => {
                    wgpu.wgpuRenderPassEncoderSetBindGroup(self.pass, 2, draw.gpu_group, 0, null);
                    wgpu.wgpuRenderPassEncoderDraw(self.pass, 4, draw.instance_count, 0, 0);
                },
            }
        }
    }

    fn instances(self: *Recorder, buffer: wgpu.WGPUBuffer, first: u32, len: u32, stride: u64) void {
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(self.pass, 0, buffer, first * stride, len * stride);
    }
};

fn attach(view: wgpu.WGPUTextureView, clear: wgpu.WGPUColor) wgpu.WGPURenderPassColorAttachment {
    return .{
        .view = view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = clear,
    };
}

/// The frame's own vertex layout of each stage, with a view's fragment stage.
fn numbersPipeline(device: wgpu.WGPUDevice, renderer: *const WorldRenderer, key: Key) wgpu.WGPURenderPipeline {
    const pipeline = &renderer.pipeline;
    var groups = [4]wgpu.WGPUBindGroupLayout{ pipeline.scene_bind_group_layout, pipeline.material_bind_group_layout, null, null };
    var group_count: usize = 3;
    switch (key.stage) {
        .skinned => groups[2] = pipeline.joint_bind_group_layout,
        .crowd, .crowd_vat, .crowd_vat_lod, .card => groups[2] = renderer.crowd_draw.render_layout.?,
        .gpu_particle => groups[2] = renderer.particle_pipeline.gpu_pipelines.?.group_layout,
        .mesh, .sprite, .particle, .strip => group_count = 2,
    }
    const laid = key.fragment == .laid_texels;
    if (laid) {
        groups[2] = pipeline.joint_bind_group_layout;
        groups[3] = pipeline.surfaced.groupLayout();
        group_count = 4;
    }
    const lays = [_]wgpu.WGPUConstantEntry{
        forward.constantEntry(surface_pipeline.Part.far.constant(), key.far),
        forward.constantEntry(surface_pipeline.Part.world.constant(), key.world),
    };
    const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("view"), .bindGroupLayoutCount = group_count, .bindGroupLayouts = &groups });
    defer pipeline_share.releasePipelineLayout(layout);
    const vertex = createShaderModule(device, "view_vertex", key.stage.source());
    defer pipeline_share.releaseShaderModule(vertex);
    const fragment = createShaderModule(device, "view_fragment", key.fragment.source());
    defer pipeline_share.releaseShaderModule(fragment);

    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const instance_attributes = vec4s(@sizeOf(InstanceData) / 16, 3);
    const skin_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    const sprite_attributes = vec4s(5, 0);
    const particle_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 2 },
        .{ .format = wgpu.WGPUVertexFormat_Float32, .offset = 32, .shaderLocation = 3 },
    };
    const by_vertex = wgpu.WGPUVertexStepMode_Vertex;
    const by_instance = wgpu.WGPUVertexStepMode_Instance;
    const meshes = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = by_vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = by_instance, .attributeCount = instance_attributes.len, .attributes = &instance_attributes },
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = by_vertex, .attributeCount = skin_attributes.len, .attributes = &skin_attributes },
    };
    const sprites = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(gpu_types.SpriteInstance), .stepMode = by_instance, .attributeCount = sprite_attributes.len, .attributes = &sprite_attributes },
    };
    const billboards = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(gpu_types.ParticleInstance), .stepMode = by_instance, .attributeCount = particle_attributes.len, .attributes = &particle_attributes },
    };
    const strips = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(particle_pipeline.StripVertex), .stepMode = by_vertex, .attributeCount = particle_attributes.len, .attributes = &particle_attributes },
    };
    const quads = switch (key.stage) {
        .sprite, .particle, .strip, .gpu_particle => true,
        else => false,
    };
    return createPipeline(device, .{
        .name = "view",
        .layout = layout,
        .vertex = vertex,
        .vertex_entry = key.stage.entry(),
        .buffers = switch (key.stage) {
            .mesh => meshes[0..2],
            .skinned => &meshes,
            .crowd, .crowd_vat, .crowd_vat_lod => meshes[0..1],
            .sprite => &sprites,
            .particle => &billboards,
            .strip => &strips,
            .card, .gpu_particle => &.{},
        },
        .fragment = fragment,
        .fragment_entry = key.fragment.entry(),
        .constants = if (laid) &lays else &.{},
        .format = numbers_format,
        .blend = if (key.mode.adds())
            blendOf(wgpu.WGPUBlendFactor_One, wgpu.WGPUBlendFactor_One)
        else
            blendOf(wgpu.WGPUBlendFactor_Constant, wgpu.WGPUBlendFactor_Zero),
        .strip = quads,
        .cull = !quads and key.stage != .card and !key.two_sided,
        .depth = if (key.mode.writesDepth()) .written else .tested,
    });
}

/// `count` vec4s one after another, at `first` and on.
fn vec4s(comptime count: usize, first: u32) [count]wgpu.WGPUVertexAttribute {
    var attributes: [count]wgpu.WGPUVertexAttribute = undefined;
    for (&attributes, 0..) |*attribute, index| attribute.* = .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = index * 16, .shaderLocation = first + @as(u32, @intCast(index)) };
    return attributes;
}

fn blendOf(source: wgpu.WGPUBlendFactor, destination: wgpu.WGPUBlendFactor) wgpu.WGPUBlendState {
    const component: wgpu.WGPUBlendComponent = .{ .srcFactor = source, .dstFactor = destination, .operation = wgpu.WGPUBlendOperation_Add };
    return .{ .color = component, .alpha = component };
}

const Described = struct {
    name: []const u8,
    layout: wgpu.WGPUPipelineLayout,
    vertex: wgpu.WGPUShaderModule,
    vertex_entry: []const u8,
    buffers: []const wgpu.WGPUVertexBufferLayout,
    fragment: wgpu.WGPUShaderModule,
    fragment_entry: []const u8,
    constants: []const wgpu.WGPUConstantEntry = &.{},
    format: wgpu.WGPUTextureFormat,
    blend: ?wgpu.WGPUBlendState = null,
    strip: bool = false,
    cull: bool = false,
    depth: enum { none, tested, written } = .none,
};

fn createPipeline(device: wgpu.WGPUDevice, asked: Described) wgpu.WGPURenderPipeline {
    const color = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = asked.format,
        .blend = if (asked.blend) |*blend| blend else null,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };
    const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(asked.depth == .written),
        // The main pass's own test, so that what it shaded is what is counted.
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = keep,
        .stencilBack = keep,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label(asked.name),
        .layout = asked.layout,
        .vertex = .{
            .nextInChain = null,
            .module = asked.vertex,
            .entryPoint = label(asked.vertex_entry),
            .constantCount = 0,
            .constants = null,
            .bufferCount = asked.buffers.len,
            .buffers = if (asked.buffers.len == 0) null else asked.buffers.ptr,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = if (asked.strip) wgpu.WGPUPrimitiveTopology_TriangleStrip else wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (asked.cull) wgpu.WGPUCullMode_Back else wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = if (asked.depth == .none) null else &depth,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = asked.fragment,
            .entryPoint = label(asked.fragment_entry),
            .constantCount = asked.constants.len,
            .constants = if (asked.constants.len == 0) null else asked.constants.ptr,
            .targetCount = 1,
            .targets = &color,
        },
    });
}

fn createShaderModule(device: wgpu.WGPUDevice, name: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
}

fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, usage: wgpu.WGPUBufferUsage, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = usage,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    });
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

test {
    _ = @import("frame_views_tests.zig");
}
