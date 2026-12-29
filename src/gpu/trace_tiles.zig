//! **Material pictures for rays** (docs/RENDERING.md → "The scene rays are traced
//! through"): a small copy of every texture a traced surface wears, all in one
//! array texture. A ray may meet any material, and a shader can't choose between
//! textures, so what it reads has to be in one.
//!
//! A copy is made once, by a compute pass that averages the source, and stays
//! while an instance wears it. The source may go: nothing here reads it twice. Nor
//! does the copy of a streamed texture change with the levels of it that come and
//! go (docs/ASSETS.md → "Streamed textures"): those it starts with are finer than
//! the light needs.
//! Colours are kept as their square root, so eight bits do for the dark ones
//! (`trace_tile` in `shaders/trace_scene.wgsl` squares them).
const std = @import("std");
const wgpu = @import("wgpu");
const texture_mod = @import("../assets/texture.zig");
const SmallPicture = @import("../assets/small_picture.zig").SmallPicture;
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const trace_pass = @import("trace_pass.zig");
const log = @import("../util/log.zig").scoped(.render);

const Allocator = std.mem.Allocator;
const Texture = texture_mod.Texture;

/// The tile of a material with no picture of its own. Tiles fit in 16 bits.
pub const no_tile: u32 = 0xffff;

const format = wgpu.WGPUTextureFormat_RGBA8Unorm;
/// Texels along a layer that holds many tiles.
const layer_side = 1024;
/// Bytes the array takes at most, and layers. Every WebGPU lets it have more than those.
pub const most_bytes: u64 = 384 << 20;
const most_layers = most_bytes / (layer_side * layer_side * 4);
/// Texels along the side of a tile that is made smaller so that all find room, at least.
const least_size = 128;
/// What a uniform buffer may be bound at in every WebGPU.
const stride = 256;
/// Bakes a tile nobody wears is kept for, in case it comes back.
const keep_bakes = 240;

/// `Bake` in `shaders/trace_tiles.wgsl`.
const Bake = extern struct {
    corner: [2]u32,
    layer: u32,
    size: u32,
    level: f32,
    spare: [3]f32 = .{ 0, 0, 0 },
};

/// The layout entry of the pictures for a pass that traces.
pub fn layoutEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    return trace_pass.textureEntry(binding, wgpu.WGPUTextureViewDimension_2DArray, wgpu.WGPUTextureSampleType_Float);
}

pub const Tiles = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// Texels along a tile's side. The first `bake` may make it less (`settle`).
    size: u32,
    /// Moves when the array texture is another one.
    generation: u32 = 0,
    layers: u32 = 0,
    texture: ?wgpu.WGPUTexture = null,
    view: ?wgpu.WGPUTextureView = null,
    slots: std.ArrayList(Slot) = .empty,
    free: std.ArrayList(u32) = .empty,
    /// The tile of each source.
    by_source: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    pending: std.ArrayList(u32) = .empty,
    /// The last `bake` was dropped with a GPU error, and its copies are made again.
    missed: bool = false,
    /// Larger arrays in a row whose copy was dropped with one.
    lost: u32 = 0,
    bakes: u64 = 0,
    /// Tiles there ever were.
    made: u64 = 0,
    /// The sources that found no room, until it is said how many they are.
    without: std.AutoHashMapUnmanaged(Key, void) = .empty,
    said: bool = false,
    baker: ?Baker = null,

    /// What a source is known by: a streamed one, whose view is another each time its
    /// levels come or go, by its number (`Streamed.number`), any other by its view.
    const Key = struct {
        streamed: bool,
        of: u64,

        fn init(texture: *const Texture) Key {
            return if (texture.stream) |streamed| .{ .streamed = true, .of = streamed.number } else .{ .streamed = false, .of = @intFromPtr(texture.view) };
        }
    };

    const Slot = struct {
        /// Null when the slot is free.
        key: ?Key,
        /// Held until the copy is made. One that is known by it, for as long as it
        /// is, so that no other texture gets the same one; a streamed one's levels
        /// are not to stay in memory for it.
        source: ?wgpu.WGPUTextureView,
        /// Texels along its longer side, and its levels, of those that are here.
        side: u32,
        levels: u32,
        users: u32 = 0,
        seen: u64,
        /// What is in it, for the CPU, when the texture has that.
        small: ?*SmallPicture,
        /// No other tile there ever was has it.
        number: u64,
    };

    /// A tile's picture on the CPU, known by a number that no other ever has.
    pub const Small = struct { picture: *SmallPicture, number: u64 };

    const Baker = struct {
        layout: wgpu.WGPUBindGroupLayout,
        pipeline: wgpu.WGPUComputePipeline,
        sampler: wgpu.WGPUSampler,

        fn init(device: wgpu.WGPUDevice) Baker {
            const layout = trace_pass.bindGroupLayout(device, "trace_tiles", &.{
                trace_pass.textureEntry(0, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
                trace_pass.samplerEntry(1),
                @import("compute.zig").uniformBufferEntry(2),
                trace_pass.storageTextureEntry(3, wgpu.WGPUTextureViewDimension_2DArray, format),
            });
            return .{
                .layout = layout,
                .pipeline = trace_pass.pipeline(device, "trace_tiles", @embedFile("../shaders/trace_tiles.wgsl"), "cs_main", &.{layout}, &.{}),
                .sampler = wgpu.wgpuDeviceCreateSampler(device, &.{
                    .nextInChain = null,
                    .label = trace_pass.text("trace_tiles"),
                    .addressModeU = wgpu.WGPUAddressMode_Repeat,
                    .addressModeV = wgpu.WGPUAddressMode_Repeat,
                    .addressModeW = wgpu.WGPUAddressMode_Repeat,
                    .magFilter = wgpu.WGPUFilterMode_Linear,
                    .minFilter = wgpu.WGPUFilterMode_Linear,
                    .mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear,
                    .lodMinClamp = 0,
                    .lodMaxClamp = 32,
                    .compare = wgpu.WGPUCompareFunction_Undefined,
                    .maxAnisotropy = 1,
                }),
            };
        }

        fn deinit(self: *Baker) void {
            wgpu.wgpuSamplerRelease(self.sampler);
            pipeline_share.releaseComputePipeline(self.pipeline);
            pipeline_share.releaseBindGroupLayout(self.layout);
        }
    };

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, size: u32) Tiles {
        std.debug.assert(std.math.isPowerOfTwo(size) and size >= 8);
        return .{ .allocator = allocator, .device = device, .queue = queue, .size = size };
    }

    pub fn deinit(self: *Tiles) void {
        for (self.slots.items) |*slot| dropHeld(slot);
        self.slots.deinit(self.allocator);
        self.free.deinit(self.allocator);
        self.by_source.deinit(self.allocator);
        self.without.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        if (self.baker) |*baker| baker.deinit();
        trace_pass.dropTexture(self.texture, self.view);
        self.* = undefined;
    }

    fn layerSide(self: *const Tiles) u32 {
        return @max(self.size, layer_side);
    }

    /// Tiles along one side of a layer.
    pub fn across(self: *const Tiles) u32 {
        return self.layerSide() / self.size;
    }

    pub fn byteCount(self: *const Tiles) u64 {
        return @as(u64, self.layers) * self.layerSide() * self.layerSide() * 4;
    }

    /// Tiles in use or kept.
    pub fn count(self: *const Tiles) usize {
        return self.slots.items.len - self.free.items.len;
    }

    /// The tile of `source`, which has to live until the next `bake`. `no_tile`
    /// without a source, and when there is no room for another one.
    pub fn tileOf(self: *Tiles, source: ?*const Texture) Allocator.Error!u32 {
        const texture = source orelse return no_tile;
        if (texture.layers != 1) return no_tile;
        const key: Key = .init(texture);
        if (self.by_source.get(key)) |tile| {
            self.slots.items[tile].seen = self.bakes;
            return tile;
        }
        try self.by_source.ensureUnusedCapacity(self.allocator, 1);
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const tile = self.free.pop() orelse made: {
            const next: u32 = @intCast(self.slots.items.len);
            // Until the first `bake` it is as if tiles were as small as they may get.
            if (next >= @min(no_tile, perLayer(if (self.layers == 0) @min(self.size, least_size) else self.size) * most_layers)) {
                if (!self.said) try self.without.put(self.allocator, key, {});
                return no_tile;
            }
            try self.free.ensureTotalCapacity(self.allocator, next + 1);
            try self.slots.append(self.allocator, undefined);
            break :made next;
        };
        wgpu.wgpuTextureViewAddRef(texture.view);
        self.made += 1;
        self.slots.items[tile] = .{
            .key = key,
            .source = texture.view,
            .side = texture.side(),
            .levels = texture.mip_levels - texture.top,
            .seen = self.bakes,
            .small = if (texture.small) |small| small.retain() else null,
            .number = self.made,
        };
        self.by_source.putAssumeCapacity(key, tile);
        self.pending.appendAssumeCapacity(tile);
        return tile;
    }

    /// What is in `tile`, or null when only the GPU knows.
    pub fn smallOf(self: *const Tiles, tile: u32) ?Small {
        if (tile == no_tile) return null;
        const slot = &self.slots.items[tile];
        return .{ .picture = slot.small orelse return null, .number = slot.number };
    }

    /// Say that something wears `tile`, so it stays.
    pub fn hold(self: *Tiles, tile: u32) void {
        if (tile != no_tile) self.slots.items[tile].users += 1;
    }

    /// Say that something `hold` was called for doesn't wear it any more.
    pub fn drop(self: *Tiles, tile: u32) void {
        if (tile == no_tile) return;
        self.slots.items[tile].users -= 1;
        self.slots.items[tile].seen = self.bakes;
    }

    fn perLayer(size: u32) u32 {
        const along = @max(size, layer_side) / size;
        return along * along;
    }

    /// How many layers all that was asked for takes, in tiles of `size`.
    fn layersOf(self: *const Tiles, size: u32) u32 {
        return @intCast(@max(std.math.divCeil(usize, self.slots.items.len, perLayer(size)) catch unreachable, 1));
    }

    /// What the first `bake` begins with: tiles get smaller until there is room for all that was
    /// asked for so far. So whoever wants sharp ones asks for all of them before that. How many
    /// found no room even so is said once.
    pub fn settle(self: *Tiles) void {
        if (self.layers == 0) while (self.size > least_size and self.layersOf(self.size) > most_layers) {
            self.size /= 2;
        };
        if (self.said or self.without.count() == 0) return;
        self.said = true;
        log.warn("light bouncing off surfaces: {d} pictures are all it keeps and {d} more found no room, so what wears those has the plain colour of its material", .{ self.count(), self.without.count() });
        self.without.clearAndFree(self.allocator);
    }

    /// Make the copies asked for since the last one, and give back those nobody
    /// wears. The array is there afterwards, whatever is in it.
    pub fn bake(self: *Tiles) void {
        self.bakes += 1;
        if (self.bakes % 16 == 0) self.dropUnused();
        self.settle();
        const needed = self.layersOf(self.size);
        if (needed > self.layers) {
            if (!trace_pass.asksAgain(self.bakes, self.lost)) return;
            if (!self.grow(@min(@max(needed, self.layers * 2), most_layers))) return;
        }
        if (self.pending.items.len == 0) return;
        if (self.baker == null) self.baker = .init(self.device);
        const baker = &self.baker.?;

        const uniforms = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
            .nextInChain = null,
            .label = trace_pass.text("trace_tiles"),
            .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
            .size = self.pending.items.len * stride,
            .mappedAtCreation = 0,
        });
        defer trace_pass.dropBuffer(uniforms);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = trace_pass.text("trace_tiles") });
        const pass = trace_pass.begin(encoder, "trace_tiles");
        wgpu.wgpuComputePassEncoderSetPipeline(pass, baker.pipeline);
        for (self.pending.items, 0..) |tile, index| {
            const slot = &self.slots.items[tile];
            const source = slot.source orelse continue;
            const wide: f32 = @floatFromInt(slot.side);
            const place = self.placeOf(tile);
            const values: Bake = .{
                .corner = .{ place[0], place[1] },
                .layer = place[2],
                .size = self.size,
                .level = std.math.clamp(@log2(wide / @as(f32, @floatFromInt(self.size * 4))), 0, @as(f32, @floatFromInt(slot.levels - 1))),
            };
            const at = index * stride;
            wgpu.wgpuQueueWriteBuffer(self.queue, uniforms, at, std.mem.asBytes(&values), @sizeOf(Bake));
            const group = trace_pass.bindGroup(self.device, "trace_tiles", baker.layout, &.{
                trace_pass.viewEntry(0, source),
                trace_pass.samplerBinding(1, baker.sampler),
                trace_pass.bufferEntry(2, uniforms, at, @sizeOf(Bake)),
                trace_pass.viewEntry(3, self.view.?),
            });
            defer wgpu.wgpuBindGroupRelease(group);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, self.size / 8, self.size / 8, 1);
        }
        trace_pass.end(pass);
        // Once more, not for ever: one of them may be what the error was about.
        self.missed = !submit.submitEncoderChecked(self.queue, encoder, "trace_tiles") and !self.missed;
        if (self.missed) return;
        for (self.pending.items) |tile| {
            const slot = &self.slots.items[tile];
            if (slot.key) |key| if (key.streamed) dropSource(slot);
        }
        self.pending.clearRetainingCapacity();
    }

    fn dropHeld(slot: *Slot) void {
        dropSource(slot);
        if (slot.small) |small| small.release();
        slot.small = null;
    }

    fn dropSource(slot: *Slot) void {
        if (slot.source) |source| wgpu.wgpuTextureViewRelease(source);
        slot.source = null;
    }

    /// A tile's first texel and its layer.
    pub fn placeOf(self: *const Tiles, tile: u32) [3]u32 {
        const along = self.across();
        const inside = tile % (along * along);
        return .{ inside % along * self.size, inside / along * self.size, tile / (along * along) };
    }

    fn dropUnused(self: *Tiles) void {
        for (self.slots.items, 0..) |*slot, tile| {
            const key = slot.key orelse continue;
            if (slot.users > 0 or slot.seen + keep_bakes > self.bakes) continue;
            _ = self.by_source.remove(key);
            dropHeld(slot);
            slot.key = null;
            self.free.appendAssumeCapacity(@intCast(tile));
        }
    }

    /// The array with more layers, and what was in it. False when a GPU error had
    /// the copy dropped: then the array is the one it was.
    fn grow(self: *Tiles, layers: u32) bool {
        const side = self.layerSide();
        const larger = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .nextInChain = null,
            .label = trace_pass.text("trace_tiles"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopySrc | wgpu.WGPUTextureUsage_CopyDst,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = side, .height = side, .depthOrArrayLayers = layers },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (self.texture) |old| {
            const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = trace_pass.text("trace_tiles_grow") });
            const from: wgpu.WGPUTexelCopyTextureInfo = .{ .texture = old, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All };
            var into = from;
            into.texture = larger;
            wgpu.wgpuCommandEncoderCopyTextureToTexture(encoder, &from, &into, &.{ .width = side, .height = side, .depthOrArrayLayers = self.layers });
            if (!submit.submitEncoderChecked(self.queue, encoder, "trace_tiles_grow")) {
                trace_pass.dropTexture(larger, null);
                self.lost += 1;
                return false;
            }
        }
        self.lost = 0;
        trace_pass.dropTexture(self.texture, self.view);
        self.texture = larger;
        self.view = wgpu.wgpuTextureCreateView(larger, &.{
            .nextInChain = null,
            .label = trace_pass.text("trace_tiles"),
            .format = format,
            .dimension = wgpu.WGPUTextureViewDimension_2DArray,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = layers,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
        self.layers = layers;
        self.generation +%= 1;
        return true;
    }

    /// The bind group entry of the pictures, after a `bake`.
    pub fn groupEntry(self: *const Tiles, binding: u32) wgpu.WGPUBindGroupEntry {
        return trace_pass.viewEntry(binding, self.view.?);
    }
};

test {
    _ = @import("trace_tiles_tests.zig");
}
