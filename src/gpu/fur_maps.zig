//! Per-entity writable level-zero pictures. Keys follow a world's lifetime,
//! including a recycled entity id. The immutable mesh neighbourhood is shared.
const std = @import("std");
const wgpu = @import("wgpu");
const Buffer = @import("buffer.zig").Buffer;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Fur = @import("../components/fur.zig").Fur;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const Mesh = @import("../scene/mesh/mesh.zig").Mesh;
const Primitive = @import("world_renderer.zig").Primitive;
const Texture = @import("../assets/texture.zig").Texture;
const fur_map = @import("../assets/fur_map.zig");
const png = @import("../image/png.zig");
const log = @import("../util/log.zig").scoped(.render);
const Allocator = std.mem.Allocator;
const forward = @import("forward_pipeline.zig");

const edits = @import("../fur/edits.zig");
const Maps = struct {
    shape: Texture,
    color: Texture,
    state: Texture,
    group: wgpu.WGPUBindGroup,

    fn deinit(self: *Maps) void {
        wgpu.wgpuBindGroupRelease(self.group);
        self.shape.deinit();
        self.color.deinit();
        self.state.deinit();
    }
};

const Entry = struct {
    source: Fur,
    born: u64,
    maps: ?Maps,
    generation: u64 = 0,
    revision: u64 = 0,

    fn clear(self: *Entry) void {
        if (self.maps) |*maps| maps.deinit();
    }

    fn matches(self: *const Entry, coat: *const Fur) bool {
        return std.mem.eql(u8, self.source.shapeMap(), coat.shapeMap()) and
            std.mem.eql(u8, self.source.colorMap(), coat.colorMap()) and
            std.mem.eql(u8, self.source.stateMap(), coat.stateMap());
    }
};

/// Owned by the world renderer. No mesh or map allocates anything until drawn.
pub const Cache = struct {
    coats: std.AutoHashMapUnmanaged(Entity, Entry) = .empty,
    edges: std.AutoHashMapUnmanaged(usize, Buffer) = .empty,
    generation: u32 = 0,
    texture_bytes: u64 = 0,
    edge_bytes: u64 = 0,

    fn release(self: *Cache, entry: *Entry) void {
        if (entry.maps) |*maps| self.texture_bytes -= maps.shape.byteCount() + maps.color.byteCount() + maps.state.byteCount();
        entry.clear();
    }

    pub fn deinit(self: *Cache, allocator: Allocator) void {
        var entries = self.coats.valueIterator();
        while (entries.next()) |entry| entry.clear();
        self.coats.deinit(allocator);
        self.clearEdges();
        self.edges.deinit(allocator);
        self.* = .{};
    }

    fn clearEdges(self: *Cache) void {
        var buffers = self.edges.valueIterator();
        while (buffers.next()) |buffer| buffer.deinit();
        self.edges.clearRetainingCapacity();
        self.edge_bytes = 0;
    }

    /// Keep a coat even out of view. Drop it when its owner goes away.
    pub fn begin(self: *Cache, world: *const World, generation: u32) void {
        if (self.generation != generation) {
            self.clearEdges();
            self.generation = generation;
        }
        var entries = self.coats.iterator();
        while (entries.next()) |slot| {
            const entry = slot.value_ptr;
            const id = slot.key_ptr.*;
            if (world.write_revision >> 40 == entry.born >> 40 and !world.bornAfter(id, entry.born)) {
                if (world.getComponent(id, Fur)) |coat| if (entry.matches(coat)) continue;
            }
            self.release(entry);
            self.coats.removeByPtr(slot.key_ptr);
        }
    }

    /// Invalidate only the entities that actually reference this file.
    pub fn invalidate(self: *Cache, path: []const u8) void {
        var entries = self.coats.iterator();
        while (entries.next()) |slot| {
            const coat = &slot.value_ptr.source;
            for ([_][]const u8{ coat.shapeMap(), coat.colorMap(), coat.stateMap() }) |name| {
                if (!std.mem.eql(u8, name, path)) continue;
                self.release(slot.value_ptr);
                self.coats.removeByPtr(slot.key_ptr);
                break;
            }
        }
    }

    pub fn pictures(self: *Cache, owner: *WorldRenderer, world: *const World, id: Entity, coat: *const Fur) !?wgpu.WGPUBindGroup {
        const slot = try self.coats.getOrPut(owner.allocator, id);
        const patch = if (world.fur_edits.by_entity.count() == 0) null else world.fur_edits.get(id, edits.source(world.getComponent(id, @import("../components/mesh_renderer.zig").MeshRenderer).?.getMesh(), coat));
        const generation = if (patch) |saved| saved.generation else 0;
        const replace = slot.found_existing and slot.value_ptr.generation != 0 and slot.value_ptr.generation != generation;
        if (replace) self.release(slot.value_ptr);
        if (!slot.found_existing or replace) {
            slot.value_ptr.* = .{ .source = coat.*, .born = world.write_revision, .maps = null };
            slot.value_ptr.maps = load(owner, coat) catch |err| {
                log.warn("entity {d}: Fur needs matching RGBA8 PNGs under assets/ ({s}), showing bare skin", .{ id, @errorName(err) });
                return null;
            };
            const maps = &slot.value_ptr.maps.?;
            self.texture_bytes += maps.shape.byteCount() + maps.color.byteCount() + maps.state.byteCount();
        }
        const maps = if (slot.value_ptr.maps) |*loaded| loaded else return null;
        if (patch) |saved| if (slot.value_ptr.revision != saved.revision) {
            try self.upload(owner, maps, saved, slot.value_ptr.revision);
            slot.value_ptr.generation = saved.generation;
            slot.value_ptr.revision = saved.revision;
        };
        return maps.group;
    }

    /// The same texture and bindings survive every ordinary stroke.
    /// Only a missing one-pixel default needs expanding on first use.
    fn upload(self: *Cache, owner: *WorldRenderer, maps: *Maps, patch: *const edits.Patch, revision: u64) !void {
        const planes = [3]*Texture{ &maps.shape, &maps.color, &maps.state };
        var rebound = false;
        defer if (rebound) {
            wgpu.wgpuBindGroupRelease(maps.group);
            maps.group = bind(owner, maps.shape, maps.color, maps.state);
        };
        for (patch.tiles, 0..) |item, idx| {
            const tile = item orelse continue;
            if (tile.revision <= revision) continue;
            const map, const left, const top = patch.location(idx);
            const texture = planes[map];
            if (texture.width != patch.width or texture.height != patch.height) {
                if (texture.width != 1 or texture.height != 1) {
                    log.warn("Fur save dimensions changed. Skipping stale paint", .{});
                    return;
                }
                const blank = try owner.allocator.alloc(edits.Pixel, patch.width * patch.height);
                defer owner.allocator.free(blank);
                @memset(blank, @import("../fur/maps.zig").defaults[map]);
                const space = texture.space;
                self.texture_bytes -= texture.byteCount();
                texture.deinit();
                texture.* = Texture.init(owner.device, owner.queue, patch.width, patch.height, std.mem.sliceAsBytes(blank), space);
                self.texture_bytes += texture.byteCount();
                rebound = true;
            }
            const destination = wgpu.WGPUTexelCopyTextureInfo{ .texture = texture.texture, .mipLevel = 0, .origin = .{ .x = left, .y = top, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All };
            const layout = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = edits.side * 4, .rowsPerImage = edits.side };
            const extent = wgpu.WGPUExtent3D{ .width = @min(edits.side, patch.width - left), .height = @min(edits.side, patch.height - top), .depthOrArrayLayers = 1 };
            const bytes = std.mem.asBytes(&tile.pixels);
            wgpu.wgpuQueueWriteTexture(owner.queue, &destination, bytes.ptr, bytes.len, &layout, &extent);
        }
    }

    /// Four taps about two thirds of an edge from the vertex. All are inside incident
    /// triangles, including at a UV cut. A fixed texel offset can jump islands.
    pub fn neighbours(self: *Cache, owner: *WorldRenderer, arena: Allocator, hull: wgpu.WGPUBuffer, primitive: ?Primitive, cpu: ?Mesh) !wgpu.WGPUBuffer {
        const slot = try self.edges.getOrPut(owner.allocator, @intFromPtr(hull));
        if (!slot.found_existing) {
            errdefer self.edges.removeByPtr(slot.key_ptr);
            const mesh = cpu orelse try primitive.?.build(arena);
            const taps = try @import("../fur/neighbours.zig").build(arena, mesh);
            slot.value_ptr.* = Buffer.initWithData(owner.device, "fur_edges", wgpu.WGPUBufferUsage_Vertex, std.mem.sliceAsBytes(taps));
            self.edge_bytes += slot.value_ptr.size;
        }
        return slot.value_ptr.handle;
    }
};

fn load(owner: *WorldRenderer, coat: *const Fur) !Maps {
    const allocator = owner.allocator;
    var images: [3]?png.Image = @splat(null);
    defer for (&images) |*item| if (item.*) |*im| im.deinit(allocator);
    var size: ?[2]u32 = null;
    for ([_][]const u8{ coat.shapeMap(), coat.colorMap(), coat.stateMap() }, &images, 0..) |name, *item, i| {
        if (name.len == 0) continue;
        if (!fur_map.validPath(name)) return error.InvalidPath;
        const bytes = owner.assets.readText(allocator, name, fur_map.max_bytes) orelse return error.Unreadable;
        defer allocator.free(bytes);
        item.* = try fur_map.decode(allocator, bytes, i == 1);
        const dims = [2]u32{ item.*.?.width, item.*.?.height };
        if (size) |before| if (!std.meta.eql(before, dims)) return error.DifferentDimensions;
        size = dims;
    }
    const device = owner.device;
    const queue = owner.queue;
    const shape = if (images[0]) |im| Texture.init(device, queue, im.width, im.height, im.rgba, .linear) else Texture.solid(device, queue, .{ 128, 128, 128, 255 }, .linear);
    const color = if (images[1]) |im| Texture.init(device, queue, im.width, im.height, im.rgba, .srgb) else Texture.solid(device, queue, .{ 255, 255, 255, 255 }, .srgb);
    const state = if (images[2]) |im| Texture.init(device, queue, im.width, im.height, im.rgba, .linear) else Texture.solid(device, queue, .{ 0, 0, 0, 0 }, .linear);
    return .{ .shape = shape, .color = color, .state = state, .group = bind(owner, shape, color, state) };
}

fn bind(owner: *WorldRenderer, shape: Texture, color: Texture, state: Texture) wgpu.WGPUBindGroup {
    const device = owner.device;
    const entries = [_]wgpu.WGPUBindGroupEntry{
        forward.bindGroupEntry(8, .{ .textureView = shape.view }),
        forward.bindGroupEntry(9, .{ .textureView = color.view }),
        forward.bindGroupEntry(10, .{ .textureView = state.view }),
        forward.bindGroupEntry(11, .{ .sampler = owner.pipeline.material_sampler }),
    };
    const group = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = .{ .data = "fur", .length = 3 }, .layout = owner.pipeline.fur.layout(device), .entryCount = entries.len, .entries = &entries });
    return group;
}
