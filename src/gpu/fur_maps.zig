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
const texture_mod = @import("../assets/texture.zig");
const Texture = texture_mod.Texture;
const fur_map = @import("../assets/fur_map.zig");
const png = @import("../image/png.zig");
const log = @import("../util/log.zig").scoped(.render);
const Allocator = std.mem.Allocator;
const forward = @import("forward_pipeline.zig");
const culling = @import("culling.zig");
const ShadowFrameData = @import("shadow_system.zig").ShadowFrameData;

const edits = @import("../fur/edits.zig");
const longest_mod = @import("../fur/longest.zig");
const Longest = longest_mod.Longest;
const undercoat_mod = @import("../fur/undercoat.zig");
const Maps = struct {
    /// Its first level is the map. Those under it hold the longest hair near each place.
    shape: Texture,
    longest: Longest,
    color: Texture,
    state: Texture,
    /// How long the hair is, texel by texel: the shape map's alpha.
    hair: []u8,
    /// Counts what changed the hair, and where it did so the last time.
    turn: u32 = 0,
    changed: longest_mod.Rect = .none,
    /// Counts the textures that were made anew.
    made: u32 = 0,
    allocator: Allocator,

    fn deinit(self: *Maps) void {
        self.allocator.free(self.hair);
        self.shape.deinit();
        self.longest.deinit();
        self.color.deinit();
        self.state.deinit();
    }
};

/// The undercoat of one mesh in one coat, and the groups that hold it.
const Undercoat = struct {
    live: undercoat_mod.Undercoat,
    /// Its height at every corner of the mesh, as the shader reads it.
    heights: Buffer,
    /// `Maps.turn` it is of.
    turn: u32,
    groups: ?Groups = null,

    fn write(self: *const Undercoat, owner: *WorldRenderer, arena: Allocator, places: *const undercoat_mod.Places) !void {
        const heights = try arena.alloc(f32, places.of.len);
        for (heights, places.of) |*height, place| height.* = self.live.heights[place];
        const bytes = std.mem.sliceAsBytes(heights);
        wgpu.wgpuQueueWriteBuffer(owner.queue, self.heights.handle, 0, bytes.ptr, bytes.len);
    }

    fn deinit(self: *Undercoat) void {
        if (self.groups) |*groups| groups.release();
        self.heights.deinit();
        self.live.deinit();
    }
};

/// What the passes ask of a coat over one mesh: `all` for the hair, and for the undercoat itself its heights alone.
const Groups = struct {
    all: wgpu.WGPUBindGroup,
    undercoat: wgpu.WGPUBindGroup,
    /// Which of the sun's maps `all` holds (`ForwardPipeline.coat_maps_made`), and which of the coat's own (`Maps.made`).
    sun: u32,
    made: u32,

    fn release(self: *const Groups) void {
        wgpu.wgpuBindGroupRelease(self.all);
        wgpu.wgpuBindGroupRelease(self.undercoat);
    }
};

pub const Part = struct { hull: wgpu.WGPUBuffer, primitive: ?Primitive, mesh: ?Mesh };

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

/// Owned by the world renderer. A coat has nothing here until it is drawn or, if nobody sees it yet, has its turn (`wait`).
pub const Cache = struct {
    coats: std.AutoHashMapUnmanaged(Entity, Entry) = .empty,
    edges: std.AutoHashMapUnmanaged(usize, Buffer) = .empty,
    places: std.AutoHashMapUnmanaged(usize, undercoat_mod.Places) = .empty,
    undercoats: std.AutoArrayHashMapUnmanaged(Key, Undercoat) = .empty,
    /// Those of `WorldRenderer.fur_draws`, in its order.
    drawn: std.ArrayListUnmanaged(Key) = .empty,
    /// The world the coats are of, and whether this is its first picture.
    world: u64 = std.math.maxInt(u64),
    first: bool = true,
    /// Whether it has a coat, in view or not, on a mesh that is there or on one that still comes.
    any: bool = false,
    /// The coats that nobody sees and that are not ready, and the one whose turn it is.
    waiting: std.ArrayListUnmanaged(Waiting) = .empty,
    turn: ?Entity = null,
    generation: u32 = 0,
    texture_bytes: u64 = 0,
    /// Of the edges and of the undercoats' heights.
    edge_bytes: u64 = 0,

    const Key = struct { entity: Entity, hull: usize };

    pub const Waiting = struct {
        id: Entity,
        /// From the camera.
        far: f32,

        pub fn isNearer(_: void, one: Waiting, other: Waiting) bool {
            return one.far < other.far;
        }
    };

    fn release(self: *Cache, id: Entity, entry: *Entry) void {
        // Its undercoats are of maps that are gone.
        var index = self.undercoats.count();
        while (index > 0) {
            index -= 1;
            if (self.undercoats.keys()[index].entity != id) continue;
            self.edge_bytes -= self.undercoats.values()[index].heights.size;
            self.undercoats.values()[index].deinit();
            self.undercoats.swapRemoveAt(index);
        }
        if (entry.maps) |*maps| self.texture_bytes -= maps.shape.byteCount() + maps.color.byteCount() + maps.state.byteCount();
        entry.clear();
    }

    pub fn deinit(self: *Cache, allocator: Allocator) void {
        var entries = self.coats.valueIterator();
        while (entries.next()) |entry| entry.clear();
        self.coats.deinit(allocator);
        self.clearMeshes(allocator);
        self.edges.deinit(allocator);
        self.places.deinit(allocator);
        self.undercoats.deinit(allocator);
        self.drawn.deinit(allocator);
        self.waiting.deinit(allocator);
        self.* = .{};
    }

    /// What is made of the meshes, which are other ones from now on.
    fn clearMeshes(self: *Cache, allocator: Allocator) void {
        for (self.undercoats.values()) |*one| one.deinit();
        self.undercoats.clearRetainingCapacity();
        var places = self.places.valueIterator();
        while (places.next()) |one| one.deinit(allocator);
        self.places.clearRetainingCapacity();
        var buffers = self.edges.valueIterator();
        while (buffers.next()) |buffer| buffer.deinit();
        self.edges.clearRetainingCapacity();
        self.edge_bytes = 0;
    }

    /// A coat over a mesh that nobody sees, `far` from the camera, waits for a turn if it isn't ready (`dressWaiting` in `world_instances.zig`), so that
    /// the picture in which it comes in view doesn't wait for it.
    pub fn wait(self: *Cache, allocator: Allocator, world: *const World, id: Entity, source: *const Fur, hull: ?wgpu.WGPUBuffer, far: f32) !void {
        const buffer = @intFromPtr(hull orelse return);
        if (self.undercoats.contains(.{ .entity = id, .hull = buffer })) return;
        if (self.isPainted(world, id, source) and self.edges.contains(buffer)) return;
        // Its maps can't be read, and will not be the next time.
        if (self.coats.getPtr(id)) |coat| if (coat.maps == null) return;
        try self.waiting.append(allocator, .{ .id = id, .far = far });
    }

    /// Whether a coat has painted maps that aren't read yet. Reading them holds up a picture, so nobody but the coat in view asks for them:
    /// ahead of that it gets what its mesh gives.
    pub fn isPainted(self: *const Cache, world: *const World, id: Entity, coat: *const Fur) bool {
        if (self.coats.contains(id)) return false;
        return coat.shapeMap().len + coat.colorMap().len + coat.stateMap().len > 0 or world.fur_edits.by_entity.contains(id);
    }

    /// Keep a coat even out of view. Drop it when its owner goes away.
    pub fn begin(self: *Cache, allocator: Allocator, world: *const World, generation: u32) void {
        self.drawn.clearRetainingCapacity();
        self.first = self.world != world.write_revision >> 40;
        self.world = world.write_revision >> 40;
        self.any = for (world.entitiesWith(Fur)) |id| {
            if (world.getComponent(id, Fur).?.active()) break true;
        } else false;
        self.waiting.clearRetainingCapacity();
        if (self.generation != generation) {
            self.clearMeshes(allocator);
            self.generation = generation;
        }
        var entries = self.coats.iterator();
        while (entries.next()) |slot| {
            const entry = slot.value_ptr;
            const id = slot.key_ptr.*;
            if (world.write_revision >> 40 == entry.born >> 40 and !world.bornAfter(id, entry.born)) {
                if (world.getComponent(id, Fur)) |coat| if (entry.matches(coat)) continue;
            }
            self.release(id, entry);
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
                self.release(slot.key_ptr.*, slot.value_ptr);
                self.coats.removeByPtr(slot.key_ptr);
                break;
            }
        }
    }

    pub fn pictures(self: *Cache, owner: *WorldRenderer, world: *const World, id: Entity, coat: *const Fur) !?*Maps {
        const slot = try self.coats.getOrPut(owner.allocator, id);
        const patch = if (world.fur_edits.by_entity.count() == 0) null else world.fur_edits.get(id, edits.source(world.getComponent(id, @import("../components/mesh_renderer.zig").MeshRenderer).?.getMesh(), coat));
        const generation = if (patch) |saved| saved.generation else 0;
        const replace = slot.found_existing and slot.value_ptr.generation != 0 and slot.value_ptr.generation != generation;
        if (replace) self.release(id, slot.value_ptr);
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
        return maps;
    }

    /// The table of a mesh's places, for all coats over it.
    pub fn placesOf(self: *Cache, owner: *WorldRenderer, arena: Allocator, part: Part) !*const undercoat_mod.Places {
        const slot = try self.places.getOrPut(owner.allocator, @intFromPtr(part.hull));
        if (!slot.found_existing) {
            errdefer self.places.removeByPtr(slot.key_ptr);
            slot.value_ptr.* = try .init(owner.allocator, arena, part.mesh orelse try part.primitive.?.build(arena));
        }
        return slot.value_ptr;
    }

    /// Have the coat's undercoat over one mesh, made anew where the hair is.
    pub fn undercoat(self: *Cache, owner: *WorldRenderer, arena: Allocator, id: Entity, maps: *Maps, part: Part, length: f32, scale: f32) !void {
        const hull = @intFromPtr(part.hull);
        const of = try self.placesOf(owner, arena, part);
        const hair: undercoat_mod.Lengths = .{ .width = maps.shape.width, .height = maps.shape.height, .texels = maps.hair };
        const slot = try self.undercoats.getOrPut(owner.allocator, .{ .entity = id, .hull = hull });
        const one = slot.value_ptr;
        // A body that breathes or is squeezed by a hair's breadth keeps its undercoat.
        const alike = slot.found_existing and one.live.length == length and @abs(one.live.scale - scale) <= 0.01 * scale;
        if (!alike or (one.turn != maps.turn and one.turn +% 1 != maps.turn)) {
            const live = undercoat_mod.Undercoat.init(owner.allocator, arena, of, &hair, length, scale) catch |err| {
                if (!slot.found_existing) self.undercoats.swapRemoveAt(slot.index);
                return err;
            };
            if (slot.found_existing) one.live.deinit() else {
                one.* = .{ .live = live, .heights = Buffer.initEmpty(owner.device, "fur_undercoat", wgpu.WGPUBufferUsage_Storage, of.of.len * @sizeOf(f32)), .turn = undefined };
                self.edge_bytes += one.heights.size;
            }
            one.live = live;
            // Not that of the maps before it is written.
            one.turn = maps.turn -% 2;
            try one.write(owner, arena, of);
        } else if (one.turn != maps.turn) {
            // Made anew if this one fails half way.
            one.turn = maps.turn -% 2;
            if (try one.live.change(arena, of, &hair, maps.changed)) try one.write(owner, arena, of);
        }
        one.turn = maps.turn;
    }

    /// Give the coats in view the maps they ask (`ForwardPipeline.ensureCoatMaps`), of which this frame draws as many as they reach. The maps are
    /// there as long as the scene has a coat: they are large, and making them costs a picture.
    /// After the frame's draws are collected, before its shadows are planned.
    pub fn bind(self: *Cache, owner: *WorldRenderer, frame: *const ShadowFrameData, camera: [3]f32) void {
        const draws = owner.fur_draws.items;
        const pipeline = &owner.pipeline;
        const sunny = frame.has_directional;
        pipeline.ensureCoatMaps(if (!self.any) .none else .of(pipeline.sun_shadow_size, if (sunny) pipeline.sun_shadow_layers else 0));
        pipeline.coat_reach = reach: {
            var layers: u32 = 0;
            if (sunny) for (draws) |*draw| {
                if (!draw.shadow_only) layers = @max(layers, @min(cascadesTo(frame, camera, draw.shadow_box), pipeline.sun_shadow_layers));
            };
            break :reach layers;
        };
        owner.crowd_draw.shadowsOnCoats(pipeline);
        const copies = owner.draws.items[owner.opaque_count - draws.len ..][0..draws.len];
        for (draws, copies, self.drawn.items) |*draw, *copy, key| {
            const one = self.undercoats.getPtr(key).?;
            const maps = &self.coats.getPtr(key.entity).?.maps.?;
            if (one.groups) |*old| if (old.sun != pipeline.coat_maps_made or old.made != maps.made) {
                old.release();
                one.groups = null;
            };
            if (one.groups == null) one.groups = groupsOf(owner, maps, one.heights);
            draw.material_bind_group = one.groups.?.all;
            draw.undercoat_group = one.groups.?.undercoat;
            std.debug.assert(copy.fur);
            copy.* = draw.*;
        }
    }

    /// The same texture and bindings survive every ordinary stroke.
    /// Only a missing one-pixel default needs expanding on first use.
    fn upload(self: *Cache, owner: *WorldRenderer, maps: *Maps, patch: *const edits.Patch, revision: u64) !void {
        const planes = [3]*Texture{ &maps.shape, &maps.color, &maps.state };
        var changed: longest_mod.Rect = .none;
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
                // Before the texture is another: nothing may be missing for a map of its size.
                if (map == 0) maps.hair = try owner.allocator.realloc(maps.hair, @max(maps.hair.len, blank.len));
                const fresh = if (map == 0) try lengths(owner, &maps.longest, patch.width, patch.height, blank) else Texture.init(owner.device, owner.queue, patch.width, patch.height, std.mem.sliceAsBytes(blank), texture.space);
                self.texture_bytes -= texture.byteCount();
                texture.deinit();
                texture.* = fresh;
                self.texture_bytes += texture.byteCount();
                maps.made +%= 1;
                if (map == 0) {
                    for (maps.hair[0..blank.len], blank) |*hair, pixel| hair.* = pixel[3];
                    maps.turn +%= 1;
                }
            }
            const destination = wgpu.WGPUTexelCopyTextureInfo{ .texture = texture.texture, .mipLevel = 0, .origin = .{ .x = left, .y = top, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All };
            const layout = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = edits.side * 4, .rowsPerImage = edits.side };
            const extent = wgpu.WGPUExtent3D{ .width = @min(edits.side, patch.width - left), .height = @min(edits.side, patch.height - top), .depthOrArrayLayers = 1 };
            const bytes = std.mem.asBytes(&tile.pixels);
            wgpu.wgpuQueueWriteTexture(owner.queue, &destination, bytes.ptr, bytes.len, &layout, &extent);
            if (map != 0) continue;
            const under: longest_mod.Rect = .{ .left = left, .top = top, .right = left + extent.width, .bottom = top + extent.height };
            maps.longest.change(under, &tile.pixels, edits.side);
            for (under.top..under.bottom, 0..) |y, line| for (maps.hair[y * patch.width + under.left ..][0 .. under.right - under.left], tile.pixels[line * edits.side ..][0 .. under.right - under.left]) |*hair, pixel| {
                hair.* = pixel[3];
            };
            changed = changed.with(under);
        }
        if (!changed.isNone()) {
            maps.turn +%= 1;
            maps.changed = changed;
            maps.longest.renew(changed);
            try writeLongest(owner, maps.shape.texture, &maps.longest, changed);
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
    const plain: edits.Pixel = .{ 128, 128, 128, 255 };
    var longest: Longest = undefined;
    const shape = if (images[0]) |im| try lengths(owner, &longest, im.width, im.height, std.mem.bytesAsSlice(edits.Pixel, im.rgba)) else try lengths(owner, &longest, 1, 1, &.{plain});
    const color = if (images[1]) |im| Texture.init(device, queue, im.width, im.height, im.rgba, .srgb) else Texture.solid(device, queue, .{ 255, 255, 255, 255 }, .srgb);
    const state = if (images[2]) |im| Texture.init(device, queue, im.width, im.height, im.rgba, .linear) else Texture.solid(device, queue, .{ 0, 0, 0, 0 }, .linear);
    const pixels: []const edits.Pixel = if (images[0]) |im| std.mem.bytesAsSlice(edits.Pixel, im.rgba) else &.{plain};
    const hair = try allocator.alloc(u8, pixels.len);
    for (hair, pixels) |*texel, pixel| texel.* = pixel[3];
    return .{ .shape = shape, .longest = longest, .color = color, .state = state, .hair = hair, .allocator = allocator };
}

/// A shape map as a texture, and the longest hair near each place in the levels under it. `longest` is written only when all went well,
/// over the levels of the one-pixel map it may hold.
fn lengths(owner: *WorldRenderer, longest: *Longest, width: u32, height: u32, pixels: []const edits.Pixel) !Texture {
    var levels = try Longest.init(owner.allocator, width, height, pixels);
    errdefer levels.deinit();
    const texture = texture_mod.createTexture(owner.device, width, height, @as(u32, levels.count) + 1, .linear, .rgba8);
    errdefer {
        wgpu.wgpuTextureDestroy(texture);
        wgpu.wgpuTextureRelease(texture);
    }
    texture_mod.writeRows(owner.queue, texture, 0, 0, width, 0, height, std.mem.sliceAsBytes(pixels), .rgba8);
    try writeLongest(owner, texture, &levels, .{ .left = 0, .top = 0, .right = width, .bottom = height });
    longest.* = levels;
    return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null), .width = width, .height = height, .space = .linear, .mip_levels = @as(u32, levels.count) + 1 };
}

/// The levels under the map, where it changed in `changed`.
fn writeLongest(owner: *WorldRenderer, texture: wgpu.WGPUTexture, longest: *const Longest, changed: longest_mod.Rect) !void {
    if (longest.count == 0) return;
    const most = longest.under(changed, 1);
    const pixels = try owner.allocator.alloc(edits.Pixel, @as(usize, most.right - most.left) * (most.bottom - most.top));
    defer owner.allocator.free(pixels);
    for (longest.levels[0..longest.count], 1..) |texels, index| {
        const level: u5 = @intCast(index);
        const rect = longest.under(changed, level);
        const width = rect.right - rect.left;
        const row = longest.sizeOf(level)[0];
        for (rect.top..rect.bottom, 0..) |y, line| {
            for (pixels[line * width ..][0..width], texels[y * row + rect.left ..][0..width]) |*pixel, length| pixel.* = .{ 128, 128, 128, length };
        }
        const bytes = std.mem.sliceAsBytes(pixels[0 .. @as(usize, width) * (rect.bottom - rect.top)]);
        const destination = wgpu.WGPUTexelCopyTextureInfo{ .texture = texture, .mipLevel = level, .origin = .{ .x = rect.left, .y = rect.top, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All };
        const layout = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = width * 4, .rowsPerImage = rect.bottom - rect.top };
        const extent = wgpu.WGPUExtent3D{ .width = width, .height = rect.bottom - rect.top, .depthOrArrayLayers = 1 };
        wgpu.wgpuQueueWriteTexture(owner.queue, &destination, bytes.ptr, bytes.len, &layout, &extent);
    }
}

/// How many of the sun's cascades `box` lies in or before, as `sun_cascades` in `pbr.wgsl` picks them. No box: all.
fn cascadesTo(frame: *const ShadowFrameData, camera: [3]f32, box: ?culling.Box) u32 {
    if (frame.cascade_count <= 1 or box == null) return frame.cascade_count;
    var near: f32 = 0;
    var far: f32 = 0;
    for (box.?.min, box.?.max, camera, @as([4]f32, frame.camera_forward)[0..3]) |low, high, eye, along| {
        const ends = [2]f32{ (low - eye) * along, (high - eye) * along };
        near += @min(ends[0], ends[1]);
        far += @max(ends[0], ends[1]);
    }
    // Nothing of it is as near as the last one's end.
    if (near > frame.cascade_splits[frame.cascade_count - 1]) return 0;
    for (0..frame.cascade_count) |index| {
        const end = frame.cascade_splits[index];
        const start = if (index == 0) 0 else frame.cascade_splits[index - 1];
        // The next one shows through before this one ends.
        if (far <= end - frame.cascade_blend * (end - start)) return @intCast(index + 1);
    }
    return frame.cascade_count;
}

fn groupsOf(owner: *WorldRenderer, maps: *const Maps, heights: Buffer) Groups {
    const device = owner.device;
    const undercoat = forward.bindGroupEntry(13, .{ .buffer = .{ .buffer = heights.handle, .offset = 0, .size = heights.size } });
    const entries = [_]wgpu.WGPUBindGroupEntry{
        forward.bindGroupEntry(8, .{ .textureView = maps.shape.view }),
        forward.bindGroupEntry(9, .{ .textureView = maps.color.view }),
        forward.bindGroupEntry(10, .{ .textureView = maps.state.view }),
        forward.bindGroupEntry(11, .{ .sampler = owner.pipeline.material_sampler }),
        forward.bindGroupEntry(12, .{ .textureView = owner.pipeline.things_view }),
        undercoat,
        forward.bindGroupEntry(14, .{ .textureView = owner.pipeline.coats_view }),
    };
    return .{
        .all = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = .{ .data = "fur", .length = 3 }, .layout = owner.pipeline.fur.layout(device), .entryCount = entries.len, .entries = &entries }),
        .undercoat = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = .{ .data = "fur_undercoat", .length = 13 }, .layout = owner.pipeline.fur.undercoatLayout(device), .entryCount = 1, .entries = &undercoat }),
        .sun = owner.pipeline.coat_maps_made,
        .made = maps.made,
    };
}
