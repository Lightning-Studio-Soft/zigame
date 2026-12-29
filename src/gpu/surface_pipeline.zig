//! Drawing surfaces that are more than their maps laid flat on the mesh once:
//! depth from a height map, detail, layouts that do not repeat for the eye, and
//! what time leaves on them (docs/RENDERING.md → "Depth in a surface", "Close
//! and far", "Wear").
//!
//! **Costs nothing unused**, as the layers (`layered_pipeline.zig`): two more
//! shader files (`shaders/surface_layout.wgsl`, `pbr_surface.wgsl`, `surface_wear.wgsl`) after
//! `pbr.wgsl` in a module of its own, each part of it an `override`, and the
//! module, the pipelines and the buffers made by the first frame that draws
//! such a surface. Its maps are in the material's own group, where no surface
//! has both: the heights are in the toon ramp's place, the detail in the face
//! shadow's. A wear's own mask and the mesh's colours are in group 3, with the
//! numbers.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const texture_mod = @import("../assets/texture.zig");
const Adapter = @import("adapter_class.zig").Adapter;
const log = @import("../util/log.zig").scoped(.render);

const ForwardPipeline = forward.ForwardPipeline;

/// `forward.main_shader_src` and its skinned twin with these surfaces behind
/// them, and one thing more that a vertex hands on: where it is at rest.
pub const module_src = [2][]const u8{
    handingOnRest(forward.main_shader_src, @embedFile("../shaders/vertex_io.wgsl")) ++ surface_src,
    handingOnRest(forward.skin_main_shader_src, @embedFile("../shaders/vertex_io_skin.wgsl")) ++ surface_src,
};
pub const surface_src = @embedFile("../shaders/surface_layout.wgsl") ++ @embedFile("../shaders/pbr_surface.wgsl") ++ @embedFile("../shaders/surface_wear.wgsl");

/// `source` with a slot more at the end of `VertexOut`, which `io` ends with.
fn handingOnRest(comptime source: []const u8, comptime io: []const u8) []const u8 {
    const close = "};\n";
    const at = @embedFile("../shaders/scene_uniforms.wgsl").len + @embedFile("../shaders/environment.wgsl").len + @embedFile("../shaders/light_probes.wgsl").len + io.len - close.len;
    if (!std.mem.eql(u8, source[at..][0..close.len], close) or !std.mem.eql(u8, io[io.len - close.len ..], close)) @compileError("VertexOut is not the last thing of its file");
    return source[0..at] ++ "    @location(12) at_rest: vec3<f32>,\n" ++ source[at..];
}

/// Combinations of parts and pipeline variants kept; a draw past them is the
/// plain surface.
const max_pipelines = 96;
/// Entries the two parameter buffers start with.
const initial_params: u32 = 32;
const initial_wears: u32 = 4;

/// What a surface has beyond its maps: a switch of the shader each.
pub const Part = enum {
    /// Heights under the mesh.
    depth,
    /// Nothing past the mesh's own layout.
    cut,
    /// A second normal map, many times over in a repeat of the others.
    detail,
    /// Maps laid larger where a repeat is small in the picture.
    far,
    /// Every patch of the maps shifted its own way.
    scatter,
    /// A layout in metres, from three sides.
    world,
    /// What time left on it.
    wear,
    /// Heights that only say where that gathers: the surface itself is flat.
    hollows,

    /// Its `override` in `surface_src`.
    pub fn constant(self: Part) []const u8 {
        return switch (self) {
            .depth => "SURFACE_DEPTH",
            .cut => "SURFACE_CUT",
            .detail => "SURFACE_DETAIL",
            .far => "SURFACE_FAR",
            .scatter => "SURFACE_SCATTER",
            .world => "SURFACE_WORLD",
            .wear => "SURFACE_WEAR",
            .hollows => "SURFACE_HOLLOWS",
        };
    }
};

pub const PartSet = std.EnumSet(Part);

/// Whether `adapter` is given such a surface without its depth. Windows'
/// software renderer was seen never to end a frame of one with these four at
/// once, for no reason anybody knows (docs/RENDERING.md → "Depth in a surface"),
/// and whoever waits for that frame waits for good.
pub fn isDrawnFlat(parts: PartSet, adapter: Adapter) bool {
    return adapter.isWindowsSoftware() and parts.supersetOf(.initMany(&.{ .depth, .scatter, .far, .wear }));
}

/// The numbers of one surface, as the shader reads them: `surface_layout.wgsl`'s
/// `Surface`, which says what each lane is.
pub const SurfaceParams = extern struct {
    depth: [4]f32,
    bounds: [4]f32,
    range: [4]f32,
    tile: [4]f32,
    place_x: [4]f32,
    place_y: [4]f32,
    place_z: [4]f32,
    away: [4][4]f32,

    comptime {
        std.debug.assert(@sizeOf(SurfaceParams) == 176);
    }
};

/// The numbers of one worn surface: `surface_wear.wgsl`'s `Wear`, which says
/// what each lane is.
pub const WearParams = extern struct {
    amounts: [4]f32,
    more: [4]f32,
    dirt: [4]f32,
    dust: [4]f32,
    moss: [4]f32,
    snow: [4]f32,
    edge: [4]f32,
    place_x: [4]f32,
    place_y: [4]f32,
    place_z: [4]f32,
    mask: [4]f32,
    maps: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(WearParams) == 192);
    }
};

/// What a worn draw brings of its own.
pub const WearMaps = struct {
    /// Where somebody painted it; null is everywhere.
    mask: wgpu.WGPUTextureView = null,
    /// The mesh's own colours, when they are the mask.
    colors: wgpu.WGPUBuffer = null,
    /// Where a morphed mesh's vertices are at rest, when that is asked for.
    rest: wgpu.WGPUBuffer = null,
    /// Some of it is water: it can mirror whatever it is made of.
    wet: bool = false,

    pub fn eql(one: WearMaps, two: WearMaps) bool {
        return one.mask == two.mask and one.colors == two.colors and one.rest == two.rest and one.wet == two.wet;
    }

    fn isPlain(self: WearMaps) bool {
        return self.mask == null and self.colors == null and self.rest == null;
    }
};

/// The vertex stage of a surface with `parts`.
pub fn vertexEntry(parts: PartSet) []const u8 {
    return if (parts.contains(.wear)) "vs_worn" else "vs_main";
}

/// All that one of these pipelines is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    base: forward.PipelineBase,
    layout: wgpu.WGPUBindGroupLayout,
    /// Null has the shader compiled for this pipeline alone.
    module: wgpu.WGPUShaderModule,
    variant: forward.LitVariant,
    parts: PartSet,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const own = if (self.module == null) createModule(self.base, self.variant) else null;
        defer if (own) |module| pipeline_share.releaseShaderModule(module);
        return self.base.createLayered(own orelse self.module, self.variant, .{
            .layout = self.layout,
            .vertex_entry = vertexEntry(self.parts),
            .fragment_entry = if (self.variant.hdr) "fs_surface_hdr" else "fs_surface",
            .constants = &partConstants(self.parts),
        });
    }
};

fn createModule(base: forward.PipelineBase, variant: forward.LitVariant) wgpu.WGPUShaderModule {
    return forward.createLitShader(base.device, "surface_shader", module_src[@intFromBool(variant.skinned)], base.suns(variant));
}

/// What a frame with such surfaces needs besides the scene's own.
pub const SurfacePipelines = struct {
    /// What the first such frame makes.
    made: ?Made = null,
    keys: [max_pipelines]Key = undefined,
    pipelines: [max_pipelines]pipeline_builder.Slot = undefined,
    /// How many pipelines there are, or are being made.
    built: u32 = 0,
    /// How many there may be, and whether one past them was said.
    most: u32 = max_pipelines,
    warned: bool = false,
    /// A frame waits for one that nobody foresaw. Where each takes seconds, its
    /// mesh would be flat and clean for as long. Not a frame that is measured,
    /// which the seconds would be charged to.
    waits: bool = false,
    /// Whoever draws such surfaces, for `groups`.
    allocator: ?std.mem.Allocator = null,
    /// Group 3 for each mask and mesh with colours seen since `groups_of`.
    groups: std.AutoHashMapUnmanaged(GroupKey, wgpu.WGPUBindGroup) = .empty,
    /// The cache's count of the pictures that went (`AssetCache.views_changed`)
    /// when `groups` was begun: what is at an address may be another by now.
    groups_of: u32 = 0,

    const GroupKey = struct { mask: usize, colors: usize, rest: usize };

    const Key = struct {
        variant: forward.LitVariant,
        parts: PartSet,

        fn eql(a: Key, b: Key) bool {
            return a.variant == b.variant and a.parts.eql(b.parts);
        }

        /// The one that can stand in for it.
        fn underOtherSun(self: Key) Key {
            return .{ .variant = self.variant.underOtherSun(), .parts = self.parts };
        }
    };

    const Made = struct {
        layout: wgpu.WGPUBindGroupLayout,
        modules: forward.LitModules = .{},
        params: wgpu.WGPUBuffer,
        params_capacity: u32,
        wears: wgpu.WGPUBuffer,
        wears_capacity: u32,
        /// A white pixel and a white vertex, for a wear nobody painted.
        blank: texture_mod.Texture,
        blank_color: wgpu.WGPUBuffer,
        /// Over those two.
        group: wgpu.WGPUBindGroup,
    };

    pub fn deinit(self: *SurfacePipelines) void {
        for (self.pipelines[0..self.built]) |*slot| slot.release();
        self.forgetGroups();
        if (self.allocator) |allocator| self.groups.deinit(allocator);
        if (self.made) |*made| {
            made.modules.deinit();
            wgpu.wgpuBindGroupRelease(made.group);
            wgpu.wgpuBufferRelease(made.params);
            wgpu.wgpuBufferRelease(made.wears);
            wgpu.wgpuBufferRelease(made.blank_color);
            made.blank.deinit();
            pipeline_share.releaseBindGroupLayout(made.layout);
        }
        self.* = .{};
    }

    /// Whoever releases what one of them names says so: another may come to be
    /// at its address.
    pub fn forgetGroups(self: *SurfacePipelines) void {
        var kept = self.groups.valueIterator();
        while (kept.next()) |group| wgpu.wgpuBindGroupRelease(group.*);
        self.groups.clearRetainingCapacity();
    }

    /// The frame's surfaces, entry 0 the plain one, and what is on them. With
    /// none of them nothing is made and nothing is written. `views_changed` is
    /// the cache's.
    pub fn upload(self: *SurfacePipelines, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, params: []const SurfaceParams, wears: []const WearParams, views_changed: u32) void {
        if (params.len <= 1) return;
        self.allocator = allocator;
        const made = self.ensureMade(device, queue);
        const grows = params.len > made.params_capacity or wears.len > made.wears_capacity;
        if (grows or self.groups_of != views_changed) self.forgetGroups();
        self.groups_of = views_changed;
        if (grows) {
            wgpu.wgpuBindGroupRelease(made.group);
            wgpu.wgpuBufferRelease(made.params);
            wgpu.wgpuBufferRelease(made.wears);
            made.params_capacity = @max(made.params_capacity, std.math.ceilPowerOfTwoAssert(u32, @intCast(params.len)));
            made.wears_capacity = @max(made.wears_capacity, std.math.ceilPowerOfTwoAssert(u32, @intCast(@max(wears.len, 1))));
            made.params = createBuffer(device, "surface_params", @as(u64, made.params_capacity) * @sizeOf(SurfaceParams));
            made.wears = createBuffer(device, "surface_wears", @as(u64, made.wears_capacity) * @sizeOf(WearParams));
            made.group = createGroup(device, made, .{});
        }
        wgpu.wgpuQueueWriteBuffer(queue, made.params, 0, params.ptr, params.len * @sizeOf(SurfaceParams));
        if (wears.len > 0) wgpu.wgpuQueueWriteBuffer(queue, made.wears, 0, wears.ptr, wears.len * @sizeOf(WearParams));
    }

    /// When there are many of them, those of another weather than `now` go: no
    /// draw of the scene asks for them. Few of them stay, for a scene may come
    /// back to its own.
    pub fn forgetWeather(self: *SurfacePipelines, now: forward.Weathering) void {
        if (self.built <= self.most / 2) return;
        var kept: u32 = 0;
        for (self.keys[0..self.built], self.pipelines[0..self.built]) |key, *slot| {
            // One that is being made stays: `release` ends no order.
            if (!key.variant.translucent and key.variant.weather != now and slot.order == null) {
                slot.release();
                continue;
            }
            self.keys[kept] = key;
            self.pipelines[kept] = slot.*;
            kept += 1;
        }
        self.built = kept;
    }

    /// Those for the other kind of sun go that no longer stand in for any.
    fn giveBackSpare(self: *SurfacePipelines, soft_sun: bool) void {
        var kept: u32 = 0;
        for (0..self.built) |index| {
            const key = self.keys[index];
            const slot = &self.pipelines[index];
            if (key.variant.soft_sun != soft_sun and slot.order == null and self.standsIn(key) != null) {
                slot.release();
                continue;
            }
            self.keys[kept] = key;
            self.pipelines[kept] = slot.*;
            kept += 1;
        }
        self.built = kept;
    }

    /// Every pipeline and bind group `draws` need, before a pass records them.
    pub fn prepare(owner: *ForwardPipeline, draws: []const forward.DrawCommand, hdr: bool) void {
        const builder = &owner.builder;
        builder.insists = owner.surfaced.waits;
        defer builder.insists = false;
        {
            const gathers = builder.gathers;
            defer builder.gathers = gathers;
            builder.gathers = true;
            order(owner, draws, hdr);
        }
        // All that was put off is ordered by now, so each is waited for.
        if (builder.owes()) order(owner, draws, hdr);
    }

    fn order(owner: *ForwardPipeline, draws: []const forward.DrawCommand, hdr: bool) void {
        const self = &owner.surfaced;
        for (draws) |draw| {
            // A ground of several materials has a shader of its own.
            if (draw.surface.eql(.empty) or draw.ground != null) continue;
            const made = self.ensureMade(owner.device, owner.queue);
            if (!draw.wear.isPlain()) if (self.allocator) |allocator| {
                if (self.groups.getOrPut(allocator, groupKey(draw.wear))) |slot| {
                    if (!slot.found_existing) slot.value_ptr.* = createGroup(owner.device, made, draw.wear);
                } else |_| {}
            };
            const key = keyOf(owner, draw, hdr);
            ask(owner, key.variant, key.parts);
        }
    }

    /// Have the pipeline of such a surface made, and with it its twin, as
    /// `ensureVariantsFor` does: one that starts to fade must find it there.
    pub fn ask(owner: *ForwardPipeline, variant: forward.LitVariant, parts: PartSet) void {
        const self = &owner.surfaced;
        _ = self.ensureMade(owner.device, owner.queue);
        self.ensurePipeline(owner, .{ .variant = variant, .parts = parts });
        var twin = variant;
        twin.holes = true;
        if (!owner.sparing) return self.ensurePipeline(owner, .{ .variant = twin, .parts = parts });
        // Where each takes seconds nothing waits for the twin of what does not
        // fade yet, and a picture that is no window's goes without it.
        if (variant.holes or !owner.builder.beside) return;
        const later = owner.builder.later;
        defer owner.builder.later = later;
        owner.builder.later = true;
        self.ensurePipeline(owner, .{ .variant = twin, .parts = parts });
    }

    /// The pipeline `draw` goes through, or null: the plain surface, for a draw
    /// with no part, one past `max_pipelines`, and one whose own is being made.
    pub fn pipelineFor(self: *const SurfacePipelines, owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) ?wgpu.WGPURenderPipeline {
        if (draw.surface.eql(.empty)) return null;
        const key = keyOf(owner, draw, hdr);
        if (self.find(key)) |place| if (self.pipelines[place].pipeline) |there| return there;
        return self.standsIn(key);
    }

    /// Go on when the pipeline of `draw` is there, where nothing is that could
    /// stand in for it. False: it has none.
    pub fn require(owner: *ForwardPipeline, draw: forward.DrawCommand, hdr: bool) bool {
        const self = &owner.surfaced;
        if (draw.surface.eql(.empty)) return false;
        const place = self.find(keyOf(owner, draw, hdr)) orelse return false;
        owner.builder.require(&self.pipelines[place]);
        return self.pipelines[place].pipeline != null;
    }

    /// Whether `draw` has one, though it may be in the making.
    pub fn knows(self: *const SurfacePipelines, owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) bool {
        const key = keyOf(owner, draw, hdr);
        return !draw.surface.eql(.empty) and (self.find(key) orelse self.find(key.underOtherSun())) != null;
    }

    /// Group 3 of `draw`; `prepare` made it.
    pub fn groupFor(self: *const SurfacePipelines, draw: forward.DrawCommand) wgpu.WGPUBindGroup {
        const plain = self.made.?.group;
        return if (draw.wear.isPlain()) plain else self.groups.get(groupKey(draw.wear)) orelse plain;
    }

    /// The layout of that group, for another pass that asks what a surface is.
    pub fn groupLayout(self: *const SurfacePipelines) wgpu.WGPUBindGroupLayout {
        return self.made.?.layout;
    }

    fn groupKey(maps: WearMaps) GroupKey {
        return .{ .mask = @intFromPtr(maps.mask), .colors = @intFromPtr(maps.colors), .rest = @intFromPtr(maps.rest) };
    }

    fn keyOf(owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) Key {
        var variant = owner.litVariant(draw, hdr);
        // What the draw itself has, whichever of the plain ones are built.
        variant.toon = false;
        variant.holes = draw.holes or draw.translucent;
        return .{ .variant = variant, .parts = draw.surface };
    }

    fn find(self: *const SurfacePipelines, key: Key) ?usize {
        for (self.keys[0..self.built], 0..) |known, place| if (known.eql(key)) return place;
        return null;
    }

    /// The pipeline for the other kind of sun, if that is there.
    fn standsIn(self: *const SurfacePipelines, key: Key) ?wgpu.WGPURenderPipeline {
        const place = self.find(key.underOtherSun()) orelse return null;
        return if (self.pipelines[place].pipeline) |there| there else null;
    }

    fn ensurePipeline(self: *SurfacePipelines, owner: *ForwardPipeline, key: Key) void {
        const stands = owner.makesDo() and self.standsIn(key) != null;
        if (stands and self.find(key) == null and !owner.misses(key.variant.soft_sun)) return;
        const place = self.find(key) orelse place: {
            if (self.built == self.most) self.giveBackSpare(owner.soft_sun);
            if (self.built == self.most) {
                // Two of them for each kind.
                if (!self.warned) log.warn("more than {d} kinds of surface with depth, detail or wear: the rest are drawn without", .{self.most / 2});
                self.warned = true;
                return;
            }
            self.keys[self.built] = key;
            self.pipelines[self.built] = .{};
            self.built += 1;
            break :place self.built - 1;
        };
        const slot = &self.pipelines[place];
        if (slot.pipeline != null) return;
        const made = &self.made.?;
        const base = owner.base();
        const module = made.modules.place(base.suns(key.variant), key.variant.skinned);
        // Kept where one is made after the other; a thread compiles its own.
        if (module.* == null and slot.order == null and !owner.builder.beside) module.* = createModule(base, key.variant);
        const recipe: pipeline_builder.Recipe = .{ .surface = .{ .base = base, .layout = made.layout, .module = module.*, .variant = key.variant, .parts = key.parts } };
        if (stands) owner.builder.behind(slot, recipe) else _ = owner.builder.get(slot, recipe);
    }

    fn ensureMade(self: *SurfacePipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) *Made {
        if (self.made == null) {
            const white = [4]u8{ 255, 255, 255, 255 };
            self.made = .{
                .layout = createLayout(device),
                .params = createBuffer(device, "surface_params", initial_params * @sizeOf(SurfaceParams)),
                .params_capacity = initial_params,
                .wears = createBuffer(device, "surface_wears", initial_wears * @sizeOf(WearParams)),
                .wears_capacity = initial_wears,
                .blank = .solid(device, queue, white, .linear),
                .blank_color = createBuffer(device, "surface_blank_color", white.len),
                .group = undefined,
            };
            const made = &self.made.?;
            wgpu.wgpuQueueWriteBuffer(queue, made.blank_color, 0, &white, white.len);
            made.group = createGroup(device, made, .{});
        }
        return &self.made.?;
    }
};

pub const part_count = std.enums.values(Part).len;

/// The shader's switches for a surface with `parts`.
pub fn partConstants(parts: PartSet) [part_count]wgpu.WGPUConstantEntry {
    var constants: [part_count]wgpu.WGPUConstantEntry = undefined;
    inline for (&constants, comptime std.enums.values(Part)) |*constant, part| constant.* = forward.constantEntry(comptime part.constant(), parts.contains(part));
    return constants;
}

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    // Unused parts stay all-zero: "not used".
    var entries: [5]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
    for (&entries, 0..) |*entry, binding| {
        entry.binding = @intCast(binding);
        entry.visibility = wgpu.WGPUShaderStage_Fragment;
    }
    const sizes = [_]struct { usize, u64 }{ .{ 0, @sizeOf(SurfaceParams) }, .{ 1, @sizeOf(WearParams) }, .{ 3, @sizeOf(u32) }, .{ 4, @sizeOf(f32) } };
    for (sizes) |one| entries[one[0]].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = one[1] };
    entries[2].texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
    for (entries[3..]) |*entry| entry.visibility = wgpu.WGPUShaderStage_Vertex;
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("surfaces"), .entryCount = entries.len, .entries = &entries });
}

fn createGroup(device: wgpu.WGPUDevice, made: *const SurfacePipelines.Made, maps: WearMaps) wgpu.WGPUBindGroup {
    const entries = [_]wgpu.WGPUBindGroupEntry{
        bufferEntry(0, made.params),
        bufferEntry(1, made.wears),
        .{ .nextInChain = null, .binding = 2, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = maps.mask orelse made.blank.view },
        bufferEntry(3, maps.colors orelse made.blank_color),
        // One number is no vertex: it is at rest where it is.
        bufferEntry(4, maps.rest orelse made.blank_color),
    };
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label("surfaces"), .layout = made.layout, .entryCount = entries.len, .entries = &entries });
}

fn bufferEntry(binding: u32, buffer: wgpu.WGPUBuffer) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = buffer, .offset = 0, .size = wgpu.WGPU_WHOLE_SIZE, .sampler = null, .textureView = null };
}

fn createBuffer(device: wgpu.WGPUDevice, comptime name: []const u8, bytes: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst,
        .size = bytes,
        .mappedAtCreation = @intFromBool(false),
    });
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}
