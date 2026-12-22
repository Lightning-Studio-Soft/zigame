//! Drawing surfaces that are more than their maps laid flat on the mesh once:
//! depth from a height map, detail, layouts that do not repeat for the eye, and
//! what time leaves on them (docs/RENDERING.md → "Depth in a surface", "Close
//! and far", "Wear").
//!
//! **Costs nothing unused**, as the layers (`layered_pipeline.zig`): two more
//! shader files (`shaders/pbr_surface.wgsl`, `surface_wear.wgsl`) after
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
const texture_mod = @import("../assets/texture.zig");

const ForwardPipeline = forward.ForwardPipeline;

/// After `forward.main_shader_src` or its skinned twin.
pub const surface_src = @embedFile("../shaders/pbr_surface.wgsl") ++ @embedFile("../shaders/surface_wear.wgsl");
const module_src = [2][]const u8{ forward.main_shader_src ++ surface_src, forward.skin_main_shader_src ++ surface_src };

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

/// The numbers of one surface, as the shader reads them: `pbr_surface.wgsl`'s
/// `Surface`, which says what each lane is.
pub const SurfaceParams = extern struct {
    depth: [4]f32,
    bounds: [4]f32,
    range: [4]f32,
    tile: [4]f32,
    place_x: [4]f32,
    place_y: [4]f32,
    place_z: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(SurfaceParams) == 112);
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

    comptime {
        std.debug.assert(@sizeOf(WearParams) == 176);
    }
};

/// What a worn draw brings of its own.
pub const WearMaps = struct {
    /// Where somebody painted it; null is everywhere.
    mask: wgpu.WGPUTextureView = null,
    /// The mesh's own colours, when they are the mask.
    colors: wgpu.WGPUBuffer = null,
    /// Some of it is water: it can mirror whatever it is made of.
    wet: bool = false,

    pub fn eql(one: WearMaps, two: WearMaps) bool {
        return one.mask == two.mask and one.colors == two.colors and one.wet == two.wet;
    }

    fn isPlain(self: WearMaps) bool {
        return self.mask == null and self.colors == null;
    }
};

/// The vertex stage of a surface with `parts`.
pub fn vertexEntry(parts: PartSet) []const u8 {
    return if (parts.contains(.wear)) "vs_worn" else "vs_main";
}

/// What a frame with such surfaces needs besides the scene's own.
pub const SurfacePipelines = struct {
    /// What the first such frame makes.
    made: ?Made = null,
    keys: [max_pipelines]Key = undefined,
    pipelines: [max_pipelines]wgpu.WGPURenderPipeline = undefined,
    /// How many pipelines there are.
    built: u32 = 0,
    /// Whoever draws such surfaces, for `groups`.
    allocator: ?std.mem.Allocator = null,
    /// Group 3 for each mask and mesh with colours seen since `groups_of`.
    groups: std.AutoHashMapUnmanaged(GroupKey, wgpu.WGPUBindGroup) = .empty,
    /// The cache's count of the pictures that went (`AssetCache.views_changed`)
    /// when `groups` was begun: what is at an address may be another by now.
    groups_of: u32 = 0,

    const GroupKey = struct { mask: usize, colors: usize };

    const Key = struct {
        variant: forward.LitVariant,
        parts: PartSet,

        fn eql(a: Key, b: Key) bool {
            return a.variant == b.variant and a.parts.eql(b.parts);
        }
    };

    const Made = struct {
        layout: wgpu.WGPUBindGroupLayout,
        modules: [2]wgpu.WGPUShaderModule = .{ null, null },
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
        for (self.pipelines[0..self.built]) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        self.forgetGroups();
        if (self.allocator) |allocator| self.groups.deinit(allocator);
        if (self.made) |*made| {
            for (made.modules) |module| if (module) |there| pipeline_share.releaseShaderModule(there);
            wgpu.wgpuBindGroupRelease(made.group);
            wgpu.wgpuBufferRelease(made.params);
            wgpu.wgpuBufferRelease(made.wears);
            wgpu.wgpuBufferRelease(made.blank_color);
            made.blank.deinit();
            pipeline_share.releaseBindGroupLayout(made.layout);
        }
        self.* = .{};
    }

    fn forgetGroups(self: *SurfacePipelines) void {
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

    /// Every pipeline and bind group `draws` need, before a pass records them.
    pub fn prepare(owner: *ForwardPipeline, draws: []const forward.DrawCommand, hdr: bool) void {
        const self = &owner.surfaced;
        for (draws) |draw| {
            if (draw.surface.eql(.empty)) continue;
            const made = self.ensureMade(owner.device, owner.queue);
            if (!draw.wear.isPlain()) if (self.allocator) |allocator| {
                if (self.groups.getOrPut(allocator, groupKey(draw.wear))) |slot| {
                    if (!slot.found_existing) slot.value_ptr.* = createGroup(owner.device, made, draw.wear);
                } else |_| {}
            };
            var key = keyOf(owner, draw, hdr);
            self.ensurePipeline(owner, key);
            // With its twin, as `ensureVariantsFor` does: one that starts to
            // fade must find it there.
            key.variant.holes = true;
            self.ensurePipeline(owner, key);
        }
    }

    /// The pipeline `draw` goes through, or null: the plain surface, for a draw
    /// with no part and one past `max_pipelines`.
    pub fn pipelineFor(self: *const SurfacePipelines, owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) ?wgpu.WGPURenderPipeline {
        if (draw.surface.eql(.empty)) return null;
        return self.find(keyOf(owner, draw, hdr));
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
        return .{ .mask = @intFromPtr(maps.mask), .colors = @intFromPtr(maps.colors) };
    }

    fn keyOf(owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) Key {
        var variant = owner.litVariant(draw, hdr);
        // What the draw itself has, whichever of the plain ones are built.
        variant.toon = false;
        variant.holes = draw.holes or draw.translucent;
        return .{ .variant = variant, .parts = draw.surface };
    }

    fn find(self: *const SurfacePipelines, key: Key) ?wgpu.WGPURenderPipeline {
        for (self.keys[0..self.built], self.pipelines[0..self.built]) |known, pipeline| if (known.eql(key)) return pipeline;
        return null;
    }

    fn ensurePipeline(self: *SurfacePipelines, owner: *const ForwardPipeline, key: Key) void {
        if (self.built == max_pipelines or self.find(key) != null) return;
        const made = &self.made.?;
        const skinned = @intFromBool(key.variant.skinned);
        if (made.modules[skinned] == null) made.modules[skinned] = forward.createShaderModule(owner.device, "surface_shader", module_src[skinned]);
        self.keys[self.built] = key;
        self.pipelines[self.built] = owner.createLayeredPipeline(made.modules[skinned].?, key.variant, .{
            .layout = made.layout,
            .vertex_entry = vertexEntry(key.parts),
            .fragment_entry = if (key.variant.hdr) "fs_surface_hdr" else "fs_surface",
            .constants = &partConstants(key.parts),
        });
        self.built += 1;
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

/// `pbr_surface.wgsl`'s switches for a surface with `parts`.
pub fn partConstants(parts: PartSet) [part_count]wgpu.WGPUConstantEntry {
    var constants: [part_count]wgpu.WGPUConstantEntry = undefined;
    inline for (&constants, comptime std.enums.values(Part)) |*constant, part| constant.* = forward.constantEntry(comptime part.constant(), parts.contains(part));
    return constants;
}

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    // Unused parts stay all-zero: "not used".
    var entries: [4]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
    for (&entries, 0..) |*entry, binding| {
        entry.binding = @intCast(binding);
        entry.visibility = wgpu.WGPUShaderStage_Fragment;
    }
    const sizes = [_]struct { usize, u64 }{ .{ 0, @sizeOf(SurfaceParams) }, .{ 1, @sizeOf(WearParams) }, .{ 3, @sizeOf(u32) } };
    for (sizes) |one| entries[one[0]].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = one[1] };
    entries[2].texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
    entries[3].visibility = wgpu.WGPUShaderStage_Vertex;
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("surfaces"), .entryCount = entries.len, .entries = &entries });
}

fn createGroup(device: wgpu.WGPUDevice, made: *const SurfacePipelines.Made, maps: WearMaps) wgpu.WGPUBindGroup {
    const entries = [_]wgpu.WGPUBindGroupEntry{
        bufferEntry(0, made.params),
        bufferEntry(1, made.wears),
        .{ .nextInChain = null, .binding = 2, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = maps.mask orelse made.blank.view },
        bufferEntry(3, maps.colors orelse made.blank_color),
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
