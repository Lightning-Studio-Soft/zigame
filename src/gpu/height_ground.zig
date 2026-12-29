//! **The materials of a height-mapped terrain on the GPU** (docs/RENDERING.md
//! → "Ground materials"): the pipelines that draw a tile with its
//! `TerrainMaterials` (`shaders/height_ground.wgsl` after `pbr.wgsl`), and
//! each terrain's own group 3, its numbers and its pictures in three arrays.
//!
//! **Costs nothing unused.** The module, the pipelines and everything else
//! here are made the first time a frame draws such a terrain; a terrain
//! without the component is the one mesh draw it was.
//!
//! **One draw a tile still.** A tile's pixel weighs every material itself, so
//! the tiles of a terrain share one group 3 and draw as before.
//!
//! The pictures are copied into their arrays on the GPU, each layer and level
//! a pass that reads the asset cache's own texture at the level its size asks
//! for (its mips were made in linear light), whatever its size or coding; the
//! masks come from the Session's copies in memory (`terrain/ground_rules.Mask`),
//! the same numbers the scatter grows by.
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const sun_asks = @import("sun_asks.zig");
const texture_mod = @import("../assets/texture.zig");
const ground_rules = @import("../terrain/ground_rules.zig");

const Texture = texture_mod.Texture;

const module_src = forward.main_shader_src ++ @embedFile("../shaders/height_ground.wgsl");

/// Slots a terrain has: its own material and every row.
pub const slots = ground_rules.max_shares;
/// The largest side of a layer of the picture arrays.
pub const most_picture_side: u32 = 1024;
/// The largest side of a layer of the mask array.
pub const most_mask_side: u32 = 2048;
/// Variants kept; a draw past them is the plain surface.
const max_pipelines = 32;

/// One material as `height_ground.wgsl` reads it (`GroundLayer`), 64 bytes.
pub const Layer = extern struct {
    /// .rgb the albedo factor (linear), .a the picture's layer + 1 (0: none).
    color: [4]f32 = .{ 1, 1, 1, 0 },
    /// .x roughness, .y metallic, .z repeats a metre, .w the normal map's layer + 1.
    surface: [4]f32 = .{ 0.5, 0, 0.25, 0 },
    /// Degrees: the gentlest, the steepest, the blend; .w the mask's layer + 1 (-1: missing).
    slope: [4]f32 = .{ 0, 90, 0, 0 },
    /// Metres over black: the lowest, the highest, the blend; .w the normal map's strength.
    height: [4]f32 = .{ -10000, 10000, 0, 1 },
};

/// A terrain's numbers (`Ground`), 640 bytes.
pub const Params = extern struct {
    /// The terrain's inverse model, the row that gives its own height.
    local_y: [4]f32 = .{ 0, 1, 0, 0 },
    /// .x the map's side in metres, .y rows in use, .z 1 when the terrain's own
    /// material is read as any surface reads it.
    shape: [4]f32 = .{ 1, 0, 0, 0 },
    layers: [slots]Layer = @splat(.{}),
    /// The other rows of the terrain's inverse model, for the ground of a volume.
    local_x: [4]f32 = .{ 1, 0, 0, 0 },
    local_z: [4]f32 = .{ 0, 0, 1, 0 },
};

comptime {
    std.debug.assert(@sizeOf(Layer) == 64);
    std.debug.assert(@sizeOf(Params) == 64 + slots * 64);
}

/// What one slot reads besides its numbers.
pub const Pictures = struct {
    color: ?*const Texture = null,
    normal: ?*const Texture = null,
};

/// A row's mask, if it names one: the picture in memory and the channel read,
/// or `missing` while it is not there.
pub const MaskSource = union(enum) {
    none,
    missing,
    there: struct { mask: *const ground_rules.Mask, channel: ground_rules.MaskChannel },
};

/// One terrain's materials on the GPU.
pub const Ground = struct {
    /// What the arrays were made from: rebuilt when it changes.
    key: u64 = 0,
    /// The numbers alone: written over when only they change (`rewrite`).
    numbers: u64 = 0,
    /// The numbers as written, the codes of its pictures and masks with them.
    filled: Params = .{},
    params: wgpu.WGPUBuffer = null,
    colors: ?Texture = null,
    normals: ?Texture = null,
    masks: ?Texture = null,
    group: wgpu.WGPUBindGroup = null,
    /// The renderer's frame it was last drawn in.
    seen: u64 = 0,

    pub fn deinit(self: *Ground) void {
        if (self.group) |group| wgpu.wgpuBindGroupRelease(group);
        if (self.colors) |*texture| texture.deinit();
        if (self.normals) |*texture| texture.deinit();
        if (self.masks) |*texture| texture.deinit();
        if (self.params) |buffer| wgpu.wgpuBufferRelease(buffer);
        self.* = .{};
    }

    /// Bytes it holds on the GPU.
    pub fn bytes(self: *const Ground) u64 {
        var total: u64 = @sizeOf(Params);
        if (self.colors) |*texture| total += texture.byteCount();
        if (self.normals) |*texture| total += texture.byteCount();
        if (self.masks) |*texture| total += texture.byteCount();
        return total;
    }
};

/// All that one of these pipelines is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    base: forward.PipelineBase,
    layout: wgpu.WGPUBindGroupLayout,
    /// Null has the shader compiled for this pipeline alone.
    module: wgpu.WGPUShaderModule,
    variant: forward.LitVariant,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const own = if (self.module == null) createModule(self.base, self.variant) else null;
        defer if (own) |module| pipeline_share.releaseShaderModule(module);
        return self.base.createLayered(own orelse self.module, self.variant, .{
            .layout = self.layout,
            .fragment_entry = if (self.variant.hdr) "fs_ground_hdr" else "fs_ground",
            .constants = &.{},
        });
    }
};

/// Which suns the module of `variant` has to draw. Where light bounces Windows' software
/// driver drew the ground nearly black with a soft sun's rays in its shader, whichever sun
/// shone: there it has a hard edge under a soft one too (docs/RENDERING.md -> "Traps"). It has it
/// before that light is in as well, which comes in shaders made from the same text (`pipeline_share.Twin`).
pub fn sunsOf(base: forward.PipelineBase, variant: forward.LitVariant) sun_asks.Suns {
    return if (base.misreads_rays) .hard else base.suns(variant);
}

fn createModule(base: forward.PipelineBase, variant: forward.LitVariant) wgpu.WGPUShaderModule {
    return forward.createLitShader(base.device, "height_ground_shader", module_src, sunsOf(base, variant));
}

/// What a frame with ground materials needs besides the scene's own; one in
/// every `ForwardPipeline`.
pub const GroundPipelines = struct {
    made: ?Made = null,
    keys: [max_pipelines]forward.LitVariant = undefined,
    pipelines: [max_pipelines]pipeline_builder.Slot = undefined,
    built: u32 = 0,

    const Made = struct {
        layout: wgpu.WGPUBindGroupLayout,
        modules: forward.LitModules = .{},
        sampler: wgpu.WGPUSampler,
        mask_sampler: wgpu.WGPUSampler,
        blank_colors: Texture,
        blank_normals: Texture,
        blank_masks: Texture,
        copy: ?Copy = null,

        fn ensureCopy(self: *Made, device: wgpu.WGPUDevice) *Copy {
            if (self.copy == null) self.copy = copyOf(device);
            return &self.copy.?;
        }
    };

    pub fn deinit(self: *GroundPipelines) void {
        for (self.pipelines[0..self.built]) |*slot| slot.release();
        if (self.made) |*made| {
            if (made.copy) |*copy| copy.deinit();
            made.blank_colors.deinit();
            made.blank_normals.deinit();
            made.blank_masks.deinit();
            made.modules.deinit();
            wgpu.wgpuSamplerRelease(made.sampler);
            wgpu.wgpuSamplerRelease(made.mask_sampler);
            pipeline_share.releaseBindGroupLayout(made.layout);
        }
        self.* = .{};
    }

    /// Every pipeline `draws` need, before a pass records them.
    pub fn prepare(owner: *forward.ForwardPipeline, draws: []const forward.DrawCommand, hdr: bool) void {
        const self = &owner.ground;
        for (draws) |draw| {
            if (draw.ground == null) continue;
            _ = self.ensureMade(owner.device, owner.queue);
            var variant = variantOf(owner, draw, hdr);
            self.ensurePipeline(owner, variant);
            variant.holes = true;
            self.ensurePipeline(owner, variant);
        }
    }

    /// The pipeline `draw` goes through with its materials, or null: the
    /// plain surface, for a draw without and one past `max_pipelines`.
    pub fn pipelineFor(self: *const GroundPipelines, owner: *const forward.ForwardPipeline, draw: forward.DrawCommand, hdr: bool) ?wgpu.WGPURenderPipeline {
        if (draw.ground == null) return null;
        const variant = variantOf(owner, draw, hdr);
        return self.ready(variant) orelse self.ready(variant.underOtherSun());
    }

    fn variantOf(owner: *const forward.ForwardPipeline, draw: forward.DrawCommand, hdr: bool) forward.LitVariant {
        var variant = owner.litVariant(draw, hdr);
        variant.toon = false;
        // One pipeline for either sun, whose texts are the same.
        if (owner.misreads_rays) variant.soft_sun = false;
        return variant;
    }

    fn find(self: *const GroundPipelines, variant: forward.LitVariant) ?usize {
        return std.mem.indexOfScalar(forward.LitVariant, self.keys[0..self.built], variant);
    }

    /// The pipeline of `variant`, if that is there.
    fn ready(self: *const GroundPipelines, variant: forward.LitVariant) ?wgpu.WGPURenderPipeline {
        const place = self.find(variant) orelse return null;
        return if (self.pipelines[place].pipeline) |made| made else null;
    }

    fn ensurePipeline(self: *GroundPipelines, owner: *forward.ForwardPipeline, variant: forward.LitVariant) void {
        if (self.ready(variant) != null or variant.skinned) return;
        const stands = owner.makesDo() and self.ready(variant.underOtherSun()) != null;
        if (stands and !owner.misses(variant.soft_sun)) return;
        if (self.find(variant) == null) {
            if (self.built == max_pipelines) return;
            self.keys[self.built] = variant;
            self.pipelines[self.built] = .{};
            self.built += 1;
        }
        const made = &self.made.?;
        const base = owner.base();
        const module = made.modules.place(sunsOf(base, variant), false);
        // A thread compiles its own.
        if (module.* == null and !stands) module.* = createModule(base, variant);
        const other = if (self.find(variant.underOtherSun())) |place| &self.pipelines[place] else null;
        _ = owner.eitherOf(&self.pipelines[self.find(variant).?], other, true, .{ .ground = .{ .base = base, .layout = made.layout, .module = module.*, .variant = variant } });
    }

    fn ensureMade(self: *GroundPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) *Made {
        if (self.made == null) {
            self.made = .{
                .layout = createLayout(device),
                .sampler = createSampler(device, wgpu.WGPUAddressMode_Repeat, 8),
                .mask_sampler = createSampler(device, wgpu.WGPUAddressMode_ClampToEdge, 1),
                .blank_colors = .solidArray(device, queue, .{ 255, 255, 255, 255 }, .srgb),
                .blank_normals = .solidArray(device, queue, .{ 128, 128, 255, 255 }, .linear),
                .blank_masks = .solidArray(device, queue, .{ 0, 0, 0, 255 }, .linear),
            };
        }
        return &self.made.?;
    }

    /// Make `ground`'s arrays, numbers and group anew from `pictures` (one a
    /// slot, the terrain's own first) and `masks` (one a row): the codes in
    /// `params` that name a picture, a normal map or a mask are filled in here.
    pub fn build(self: *GroundPipelines, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, ground: *Ground, params: Params, pictures: []const Pictures, masks: []const MaskSource) void {
        const made = self.ensureMade(device, queue);
        const key = ground.key;
        const numbers = ground.numbers;
        const seen = ground.seen;
        ground.deinit();
        ground.key = key;
        ground.numbers = numbers;
        ground.seen = seen;
        var filled = params;

        // The pictures, each texture once, in the order the slots name them.
        var colors: [slots]*const Texture = undefined;
        var normals: [slots]*const Texture = undefined;
        var color_count: usize = 0;
        var normal_count: usize = 0;
        for (pictures[0..@min(pictures.len, slots)], 0..) |slot, index| {
            if (slot.color) |texture| filled.layers[index].color[3] = @floatFromInt(1 + layerOf(&colors, &color_count, texture));
            if (slot.normal) |texture| filled.layers[index].surface[3] = @floatFromInt(1 + layerOf(&normals, &normal_count, texture));
        }
        if (color_count > 0 or normal_count > 0) {
            const copy = made.ensureCopy(device);
            if (color_count > 0) ground.colors = copy.array(device, queue, colors[0..color_count], .srgb);
            if (normal_count > 0) ground.normals = copy.array(device, queue, normals[0..normal_count], .linear);
        }

        // The masks, one layer a row that has one.
        var mask_rows: [ground_rules.max_materials]usize = undefined;
        var mask_count: usize = 0;
        var side: u32 = 1;
        for (masks[0..@min(masks.len, ground_rules.max_materials)], 0..) |source, row| switch (source) {
            .none => {},
            .missing => filled.layers[1 + row].slope[3] = -1,
            .there => |there| {
                filled.layers[1 + row].slope[3] = @floatFromInt(1 + mask_count);
                mask_rows[mask_count] = row;
                mask_count += 1;
                side = @max(side, @max(there.mask.width, there.mask.height));
            },
        };
        if (mask_count > 0) ground.masks = uploadMasks(allocator, device, queue, @min(side, most_mask_side), masks, mask_rows[0..mask_count]) catch null;
        // Out of memory for them: the rows lie nowhere rather than everywhere.
        if (mask_count > 0 and ground.masks == null) {
            for (mask_rows[0..mask_count]) |row| filled.layers[1 + row].slope[3] = -1;
        }

        ground.params = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .nextInChain = null,
            .label = label("ground_params"),
            .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
            .size = @sizeOf(Params),
            .mappedAtCreation = @intFromBool(false),
        });
        ground.filled = filled;
        wgpu.wgpuQueueWriteBuffer(queue, ground.params, 0, &filled, @sizeOf(Params));
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = ground.params, .offset = 0, .size = @sizeOf(Params), .sampler = null, .textureView = null },
            textureEntry(1, (if (ground.colors) |*texture| texture else &made.blank_colors).view),
            textureEntry(2, (if (ground.normals) |*texture| texture else &made.blank_normals).view),
            textureEntry(3, (if (ground.masks) |*texture| texture else &made.blank_masks).view),
            samplerEntry(4, made.sampler),
            samplerEntry(5, made.mask_sampler),
        };
        ground.group = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label("ground"), .layout = made.layout, .entryCount = entries.len, .entries = &entries });
    }

    /// Only the numbers changed (a slope, a colour), the pictures and masks
    /// the same: written over with the codes `build` gave them, nothing made.
    pub fn rewrite(queue: wgpu.WGPUQueue, ground: *Ground, params: Params) void {
        var filled = params;
        for (&filled.layers, ground.filled.layers) |*layer, known| {
            layer.color[3] = known.color[3];
            layer.surface[3] = known.surface[3];
            layer.slope[3] = known.slope[3];
        }
        ground.filled = filled;
        wgpu.wgpuQueueWriteBuffer(queue, ground.params, 0, &filled, @sizeOf(Params));
    }
};

/// `texture`'s layer among `list`, added when it is not there yet.
fn layerOf(list: *[slots]*const Texture, count: *usize, texture: *const Texture) usize {
    for (list[0..count.*], 0..) |known, index| if (known == texture) return index;
    list[count.*] = texture;
    count.* += 1;
    return count.* - 1;
}

fn levelsOf(side: u32) u32 {
    return std.math.log2_int(u32, @max(side, 1)) + 1;
}

/// The masks' channels in one array of single numbers, `side` a side, every
/// level averaged from the one before.
fn uploadMasks(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, side: u32, masks: []const MaskSource, rows: []const usize) !Texture {
    const levels = levelsOf(side);
    const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
        .nextInChain = null,
        .label = label("ground_masks"),
        .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = side, .height = side, .depthOrArrayLayers = @intCast(rows.len) },
        .format = wgpu.WGPUTextureFormat_R8Unorm,
        .mipLevelCount = levels,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    });
    errdefer wgpu.wgpuTextureRelease(texture);
    const plane = try allocator.alloc(u8, @as(usize, side) * side);
    defer allocator.free(plane);
    const smaller = try allocator.alloc(u8, @as(usize, side) * side);
    defer allocator.free(smaller);
    for (rows, 0..) |row, layer| {
        const there = masks[row].there;
        const step = 1 / @as(f32, @floatFromInt(side));
        for (0..side) |y| for (0..side) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) * step;
            const v = (@as(f32, @floatFromInt(y)) + 0.5) * step;
            plane[y * side + x] = @intFromFloat(@round(std.math.clamp(there.mask.value(u, v, there.channel), 0, 1) * 255));
        };
        var width = side;
        var level: u32 = 0;
        var current = plane;
        while (true) {
            writeMask(queue, texture, @intCast(layer), level, width, current[0 .. @as(usize, width) * width]);
            if (width == 1) break;
            const half = @max(width / 2, 1);
            for (0..half) |y| for (0..half) |x| {
                const x0 = @min(x * 2, width - 1);
                const y0 = @min(y * 2, width - 1);
                const x1 = @min(x0 + 1, width - 1);
                const y1 = @min(y0 + 1, width - 1);
                const sum: u32 = @as(u32, current[y0 * width + x0]) + current[y0 * width + x1] + current[y1 * width + x0] + current[y1 * width + x1];
                smaller[y * half + x] = @intCast((sum + 2) / 4);
            };
            @memcpy(plane[0 .. @as(usize, half) * half], smaller[0 .. @as(usize, half) * half]);
            current = plane;
            width = half;
            level += 1;
        }
    }
    const view = wgpu.wgpuTextureCreateView(texture, &.{
        .nextInChain = null,
        .label = label("ground_masks"),
        .format = wgpu.WGPUTextureFormat_R8Unorm,
        .dimension = wgpu.WGPUTextureViewDimension_2DArray,
        .baseMipLevel = 0,
        .mipLevelCount = levels,
        .baseArrayLayer = 0,
        .arrayLayerCount = @intCast(rows.len),
        .aspect = wgpu.WGPUTextureAspect_All,
        .usage = wgpu.WGPUTextureUsage_TextureBinding,
    });
    return .{ .texture = texture, .view = view, .width = side, .height = side, .space = .linear, .mip_levels = levels, .layers = @intCast(rows.len) };
}

fn writeMask(queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, layer: u32, level: u32, side: u32, bytes: []const u8) void {
    const destination = wgpu.WGPUTexelCopyTextureInfo{ .texture = texture, .mipLevel = level, .origin = .{ .x = 0, .y = 0, .z = layer }, .aspect = wgpu.WGPUTextureAspect_All };
    const layout_info = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = side, .rowsPerImage = side };
    const extent = wgpu.WGPUExtent3D{ .width = side, .height = side, .depthOrArrayLayers = 1 };
    wgpu.wgpuQueueWriteTexture(queue, &destination, bytes.ptr, bytes.len, &layout_info, &extent);
}

// ─── Copying pictures into an array ─────────────────────────────────────────

const copy_src =
    \\@group(0) @binding(0) var source: texture_2d<f32>;
    \\@group(0) @binding(1) var source_sampler: sampler;
    \\struct Out {
    \\    @builtin(position) position: vec4<f32>,
    \\    @location(0) uv: vec2<f32>,
    \\};
    \\@vertex
    \\fn vs_copy(@builtin(vertex_index) index: u32) -> Out {
    \\    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    \\    var out: Out;
    \\    out.position = vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
    \\    out.uv = vec2<f32>(corner.x, 1.0 - corner.y);
    \\    return out;
    \\}
    \\// The source at the level the target's size asks for: the sampler's own
    \\// choice from the pixel's footprint, so each level is the source's mips.
    \\@fragment
    \\fn fs_copy(in: Out) -> @location(0) vec4<f32> {
    \\    return textureSample(source, source_sampler, in.uv);
    \\}
;

/// The pass that copies a picture of any size and coding into one layer and
/// level of an array.
const Copy = struct {
    module: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUBindGroupLayout,
    pipeline_layout: wgpu.WGPUPipelineLayout,
    sampler: wgpu.WGPUSampler,
    /// sRGB and linear targets.
    pipelines: [2]?wgpu.WGPURenderPipeline = .{ null, null },

    fn deinit(self: *Copy) void {
        for (self.pipelines) |made| if (made) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        pipeline_share.releasePipelineLayout(self.pipeline_layout);
        pipeline_share.releaseBindGroupLayout(self.layout);
        pipeline_share.releaseShaderModule(self.module);
        wgpu.wgpuSamplerRelease(self.sampler);
    }

    fn pipelineFor(self: *Copy, device: wgpu.WGPUDevice, space: texture_mod.ColorSpace) wgpu.WGPURenderPipeline {
        const slot = &self.pipelines[@intFromBool(space == .linear)];
        if (slot.* == null) {
            const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = formatOf(space), .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
            slot.* = pipeline_share.renderPipeline(device, &.{
                .nextInChain = null,
                .label = label("ground_copy"),
                .layout = self.pipeline_layout,
                .vertex = .{ .nextInChain = null, .module = self.module, .entryPoint = label("vs_copy"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
                .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
                .depthStencil = null,
                .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
                .fragment = &.{ .nextInChain = null, .module = self.module, .entryPoint = label("fs_copy"), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
            });
        }
        return slot.*.?;
    }

    /// `sources` as the layers of one array, as large as the largest of them
    /// up to `most_picture_side`, with every level.
    fn array(self: *Copy, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, sources: []const *const Texture, space: texture_mod.ColorSpace) Texture {
        var side: u32 = 1;
        for (sources) |source| side = @max(side, @max(source.width, source.height));
        side = @min(side, most_picture_side);
        const levels = levelsOf(side);
        const format = formatOf(space);
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label("ground_pictures"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_RenderAttachment,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = side, .height = side, .depthOrArrayLayers = @intCast(sources.len) },
            .format = format,
            .mipLevelCount = levels,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        const pipeline = self.pipelineFor(device, space);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = label("ground_copy") });
        for (sources, 0..) |source, layer| {
            const entries = [_]wgpu.WGPUBindGroupEntry{
                textureEntry(0, source.view),
                samplerEntry(1, self.sampler),
            };
            const group = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label("ground_copy"), .layout = self.layout, .entryCount = entries.len, .entries = &entries });
            defer wgpu.wgpuBindGroupRelease(group);
            for (0..levels) |level| {
                const target = wgpu.wgpuTextureCreateView(texture, &.{
                    .nextInChain = null,
                    .label = label("ground_copy"),
                    .format = format,
                    .dimension = wgpu.WGPUTextureViewDimension_2D,
                    .baseMipLevel = @intCast(level),
                    .mipLevelCount = 1,
                    .baseArrayLayer = @intCast(layer),
                    .arrayLayerCount = 1,
                    .aspect = wgpu.WGPUTextureAspect_All,
                    .usage = wgpu.WGPUTextureUsage_RenderAttachment,
                });
                defer wgpu.wgpuTextureViewRelease(target);
                const attachment = wgpu.WGPURenderPassColorAttachment{
                    .view = target,
                    .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
                    .resolveTarget = null,
                    .loadOp = wgpu.WGPULoadOp_Clear,
                    .storeOp = wgpu.WGPUStoreOp_Store,
                    .clearValue = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
                };
                const pass = passes.beginRender(encoder, &.{
                    .nextInChain = null,
                    .label = label("ground_copy"),
                    .colorAttachmentCount = 1,
                    .colorAttachments = &attachment,
                    .depthStencilAttachment = null,
                    .occlusionQuerySet = null,
                    .timestampWrites = null,
                });
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
                wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
                passes.endRender(pass);
            }
        }
        submit.submitEncoder(queue, encoder, "ground_copy");
        const view = wgpu.wgpuTextureCreateView(texture, &.{
            .nextInChain = null,
            .label = label("ground_pictures"),
            .format = format,
            .dimension = wgpu.WGPUTextureViewDimension_2DArray,
            .baseMipLevel = 0,
            .mipLevelCount = levels,
            .baseArrayLayer = 0,
            .arrayLayerCount = @intCast(sources.len),
            .aspect = wgpu.WGPUTextureAspect_All,
            .usage = wgpu.WGPUTextureUsage_TextureBinding,
        });
        return .{ .texture = texture, .view = view, .width = side, .height = side, .space = space, .mip_levels = levels, .layers = @intCast(sources.len) };
    }
};

fn formatOf(space: texture_mod.ColorSpace) wgpu.WGPUTextureFormat {
    return if (space == .srgb) wgpu.WGPUTextureFormat_RGBA8UnormSrgb else wgpu.WGPUTextureFormat_RGBA8Unorm;
}

fn copyOf(device: wgpu.WGPUDevice) Copy {
    const module = forward.createShaderModule(device, "ground_copy", copy_src);
    var entries: [2]wgpu.WGPUBindGroupLayoutEntry = .{ layoutEntry(0), layoutEntry(1) };
    entries[0].texture = sampled(wgpu.WGPUTextureViewDimension_2D);
    entries[1].sampler = filtering;
    const layout = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("ground_copy"), .entryCount = entries.len, .entries = &entries });
    const layouts = [_]wgpu.WGPUBindGroupLayout{layout};
    const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("ground_copy"), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = &layouts });
    return .{ .module = module, .layout = layout, .pipeline_layout = pipeline_layout, .sampler = createSampler(device, wgpu.WGPUAddressMode_ClampToEdge, 1) };
}

// ─── Group 3 ────────────────────────────────────────────────────────────────

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var entries: [6]wgpu.WGPUBindGroupLayoutEntry = undefined;
    for (&entries, 0..) |*entry, binding| entry.* = layoutEntry(@intCast(binding));
    entries[0].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(Params) };
    entries[1].texture = sampled(wgpu.WGPUTextureViewDimension_2DArray);
    entries[2].texture = sampled(wgpu.WGPUTextureViewDimension_2DArray);
    entries[3].texture = sampled(wgpu.WGPUTextureViewDimension_2DArray);
    entries[4].sampler = filtering;
    entries[5].sampler = filtering;
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("ground"), .entryCount = entries.len, .entries = &entries });
}

/// Smooth across levels; `address` repeats a picture or holds a mask's edge.
fn createSampler(device: wgpu.WGPUDevice, address: wgpu.WGPUAddressMode, anisotropy: u16) wgpu.WGPUSampler {
    return wgpu.wgpuDeviceCreateSampler(device, &.{
        .nextInChain = null,
        .label = label("ground"),
        .addressModeU = address,
        .addressModeV = address,
        .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
        .magFilter = wgpu.WGPUFilterMode_Linear,
        .minFilter = wgpu.WGPUFilterMode_Linear,
        .mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear,
        .lodMinClamp = 0,
        .lodMaxClamp = 32,
        .compare = wgpu.WGPUCompareFunction_Undefined,
        .maxAnisotropy = anisotropy,
    });
}

const filtering = wgpu.WGPUSamplerBindingLayout{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn layoutEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Fragment;
    return entry;
}

fn sampled(dimension: wgpu.WGPUTextureViewDimension) wgpu.WGPUTextureBindingLayout {
    return .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = dimension, .multisampled = @intFromBool(false) };
}

fn textureEntry(binding: u32, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = view };
}

fn samplerEntry(binding: u32, sampler: wgpu.WGPUSampler) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = sampler, .textureView = null };
}
