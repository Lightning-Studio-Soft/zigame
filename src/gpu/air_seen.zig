//! **Which cells of the air nobody sees** (docs/RENDERING.md → "Air that light shines through"): those behind the
//! large still things of the picture, in a hall half of them. Such a cell asks one point of the sun's map in place of
//! its blocks.
//!
//! **Only what this very frame draws counts.** Before anything else of it is drawn, the few meshes that cover the most
//! of its picture have their depth drawn by the main pass's own matrix (`world_hiding.zig`), and a cell is behind when
//! it ends farther away than the farthest of that depth in its column and those beside it, whose air a pixel mixes
//! with its own (`shaders/air_seen.wgsl`). So nothing that moves, goes or comes can show a cell that was spared, nor
//! can the camera: no frame before this one is asked. A mesh that is not among those few, a figure or a crowd hides
//! nothing here, and the cells behind it ask for all of themselves.
const wgpu = @import("wgpu");
const air = @import("air.zig");
const compute = @import("compute.zig");
const passes = @import("passes.zig");

const source = @embedFile("../shaders/air_seen.wgsl");
const format = wgpu.WGPUTextureFormat_R32Float;

/// What both passes are made of, for all views.
pub const Passes = struct {
    farthest: compute.ComputePipeline,
    around: compute.ComputePipeline,

    /// On whatever thread.
    pub fn init(device: wgpu.WGPUDevice) Passes {
        return .{
            .farthest = .init(device, "air_seen", source, "cs_farthest", &.{
                air.textureEntry(0, wgpu.WGPUTextureSampleType_Depth, wgpu.WGPUTextureViewDimension_2D),
                air.samplerEntry(1, wgpu.WGPUSamplerBindingType_NonFiltering),
                outEntry(2),
            }),
            .around = .init(device, "air_around", source, "cs_around", &.{
                air.textureEntry(3, wgpu.WGPUTextureSampleType_UnfilterableFloat, wgpu.WGPUTextureViewDimension_2D),
                outEntry(4),
            }),
        };
    }

    pub fn deinit(self: *Passes) void {
        self.farthest.deinit();
        self.around.deinit();
    }
};

fn outEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    var entry = air.emptyEntry(binding);
    entry.storageTexture.access = wgpu.WGPUStorageTextureAccess_WriteOnly;
    entry.storageTexture.format = format;
    entry.storageTexture.viewDimension = wgpu.WGPUTextureViewDimension_2D;
    return entry;
}

/// One number for each column of a view's cells.
const Columns = struct {
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,

    fn make(device: wgpu.WGPUDevice, size: [2]u32) Columns {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = air.label("air_seen"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = size[0], .height = size[1], .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (texture == null) return .{};
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    fn free(self: *Columns) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) {
            wgpu.wgpuTextureDestroy(self.texture);
            wgpu.wgpuTextureRelease(self.texture);
        }
        self.* = .{};
    }
};

/// How far one sees in each column of one view.
pub const Seen = struct {
    farthest: Columns,
    /// The same with the columns beside each: what the cells ask.
    around: Columns,
    farthest_group: wgpu.WGPUBindGroup = null,
    /// Of which picture's depth that group is.
    depth_generation: u64 = 0,
    around_group: wgpu.WGPUBindGroup = null,

    pub fn make(device: wgpu.WGPUDevice, size: [2]u32) Seen {
        return .{ .farthest = .make(device, size), .around = .make(device, size) };
    }

    pub fn isMade(self: *const Seen) bool {
        return self.farthest.view != null and self.around.view != null;
    }

    pub fn textures(self: *const Seen) [2]wgpu.WGPUTexture {
        return .{ self.farthest.texture, self.around.texture };
    }

    pub fn free(self: *Seen) void {
        for ([_]wgpu.WGPUBindGroup{ self.farthest_group, self.around_group }) |group| if (group != null) wgpu.wgpuBindGroupRelease(group);
        self.farthest.free();
        self.around.free();
        self.* = undefined;
    }

    /// Before the cells ask: what one sees past the hiders, whose `depth` this frame has drawn.
    pub fn look(self: *Seen, encoder: wgpu.WGPUCommandEncoder, made: *const Passes, sampler: wgpu.WGPUSampler, depth: wgpu.WGPUTextureView, depth_generation: u64, size: [2]u32) void {
        if (self.farthest_group == null or self.depth_generation != depth_generation) {
            if (self.farthest_group != null) wgpu.wgpuBindGroupRelease(self.farthest_group);
            self.farthest_group = made.farthest.createBindGroup(&.{
                air.viewBinding(0, depth),
                air.samplerBinding(1, sampler),
                air.viewBinding(2, self.farthest.view),
            });
            self.depth_generation = depth_generation;
        }
        if (self.around_group == null) self.around_group = made.around.createBindGroup(&.{
            air.viewBinding(3, self.farthest.view),
            air.viewBinding(4, self.around.view),
        });
        run(encoder, "air_seen", &made.farthest, self.farthest_group, size);
        run(encoder, "air_around", &made.around, self.around_group, size);
    }
};

fn run(encoder: wgpu.WGPUCommandEncoder, name: []const u8, pipeline: *const compute.ComputePipeline, group: wgpu.WGPUBindGroup, size: [2]u32) void {
    const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = air.label(name), .timestampWrites = null });
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, air.groups(size[0], 8), air.groups(size[1], 8), 1);
    wgpu.wgpuComputePassEncoderEnd(pass);
    wgpu.wgpuComputePassEncoderRelease(pass);
}
