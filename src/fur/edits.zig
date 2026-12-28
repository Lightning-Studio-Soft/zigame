//! Simulation-owned, independent of draw order. A renderer may miss any
//! number of revisions. Restoring a snapshot changes the generation.
const std = @import("std");
const Fur = @import("../components/fur.zig").Fur;
const Allocator = std.mem.Allocator;
pub const side = 16;
pub const Pixel = [4]u8;
pub const Tile = struct {
    revision: u64,
    pixels: [side * side]Pixel,
};

/// Identifies a UV layout and the pictures under the edits.
pub fn source(mesh: []const u8, coat: *const Fur) u64 {
    var hash = std.hash.Wyhash.init(1);
    for ([_][]const u8{ mesh, coat.partName(), coat.shapeMap(), coat.colorMap(), coat.stateMap() }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    return hash.final();
}

/// Tiles in deterministic picture, row, column order. Null means authored.
pub const Patch = struct {
    width: u32,
    height: u32,
    key: u64,
    generation: u64 = 0,
    revision: u64 = 0,
    tiles: []?*Tile,

    pub fn init(alloc: Allocator, width: u32, height: u32, key: u64) !Patch {
        const tiles = try alloc.alloc(?*Tile, 3 * across(width) * across(height));
        @memset(tiles, null);
        return .{ .tiles = tiles, .width = width, .height = height, .key = key };
    }
    pub fn deinit(self: *Patch, alloc: Allocator) void {
        for (self.tiles) |item| if (item) |tile| alloc.destroy(tile);
        alloc.free(self.tiles);
    }
    pub fn across(size: u32) u32 {
        return (size + side - 1) / side;
    }
    pub fn index(self: *const Patch, map: usize, x: u32, y: u32) usize {
        return map * (self.tiles.len / 3) + (y / side) * across(self.width) + x / side;
    }
    pub fn location(self: *const Patch, index_in: usize) [3]u32 {
        const per: u32 = @intCast(self.tiles.len / 3);
        const at: u32 = @intCast(index_in);
        return .{ at / per, at % across(self.width) * side, (at % per) / across(self.width) * side };
    }
    pub fn apply(self: *const Patch, pixels: [3][]Pixel) void {
        for (self.tiles, 0..) |item, idx| if (item) |tile| {
            const map, const left, const top = self.location(idx);
            const count = @min(side, self.width - left);
            for (0..@min(side, self.height - top)) |row| {
                @memcpy(pixels[map][(top + row) * self.width + left ..][0..count], tile.pixels[row * side ..][0..count]);
            }
        };
    }
    /// The first write to a tile takes the untouched neighbours too, so a
    /// sparse save is immediately drawable even before the first Lua tick.
    pub fn write(self: *Patch, alloc: Allocator, pixels: []Pixel, map: usize, x: u32, y: u32, value: Pixel) !void {
        const idx = self.index(map, x, y);
        const slot = &self.tiles[idx];
        if (slot.* == null) {
            const tile = try alloc.create(Tile);
            tile.* = .{ .revision = 0, .pixels = @splat(@splat(0)) };
            const left = x - x % side;
            const top = y - y % side;
            const count = @min(side, self.width - left);
            for (0..@min(side, self.height - top)) |row| {
                @memcpy(tile.pixels[row * side ..][0..count], pixels[(top + row) * self.width + left ..][0..count]);
            }
            slot.* = tile;
        }
        const tile = slot.*.?;
        tile.pixels[(y % side) * side + x % side] = value;
        tile.revision = self.revision;
        pixels[y * self.width + x] = value;
    }
    pub fn digest(self: *const Patch) u64 {
        var hash = std.hash.Wyhash.init(self.key);
        for (self.tiles, 0..) |item, idx| if (item) |tile| {
            const number: u32 = @intCast(idx);
            hash.update(std.mem.asBytes(&number));
            hash.update(std.mem.asBytes(&tile.pixels));
        };
        return hash.final();
    }
};

/// No allocations for an unedited world.
pub const Store = struct {
    by_entity: std.AutoHashMapUnmanaged(u32, Patch) = .empty,
    serial: u64 = 0,

    pub fn deinit(self: *Store, alloc: Allocator) void {
        var it = self.by_entity.valueIterator();
        while (it.next()) |patch| patch.deinit(alloc);
        self.by_entity.deinit(alloc);
        self.by_entity = .empty;
    }
    pub fn remove(self: *Store, alloc: Allocator, entity: u32) void {
        if (self.by_entity.fetchRemove(entity)) |old| {
            var value = old.value;
            value.deinit(alloc);
        }
    }
    pub fn put(self: *Store, alloc: Allocator, entity: u32, patch: Patch) !*Patch {
        const result = try self.by_entity.getOrPut(alloc, entity);
        if (result.found_existing) result.value_ptr.deinit(alloc);
        result.value_ptr.* = patch;
        self.serial +%= 1;
        result.value_ptr.generation = self.serial;
        return result.value_ptr;
    }
    pub fn get(self: *const Store, entity: u32, key: u64) ?*Patch {
        const patch = self.by_entity.getPtr(entity) orelse return null;
        return if (patch.key == key) patch else null;
    }
};
