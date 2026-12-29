//! Simulation-owned, independent of draw order. A renderer may miss any
//! number of revisions. Restoring a snapshot changes the generation.
const std = @import("std");
const Fur = @import("../components/fur.zig").Fur;
const Journal = @import("edit_journal.zig").Journal;
const log = @import("../util/log.zig").scoped(.fur);
const Allocator = std.mem.Allocator;
pub const side = 16;
pub const Pixel = [4]u8;
pub const Tile = struct {
    revision: u64,
    /// How many patches have it. One that several have is copied before it is painted (`Patch.own`).
    owners: u32 = 1,
    /// It is as its file again: no change, but whoever drew what it was has to draw it once more.
    authored: bool = false,
    /// Of `pixels`, for `Patch.digest`. 0: not reckoned yet.
    sum: u64 = 0,
    pixels: [side * side]Pixel,

    pub fn copy(self: *const Tile, alloc: Allocator) error{OutOfMemory}!*Tile {
        const other = try alloc.create(Tile);
        other.* = self.*;
        other.owners = 1;
        return other;
    }
};

pub fn isChange(slot: ?*const Tile) bool {
    return if (slot) |tile| !tile.authored else false;
}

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
    /// How it was when code that may be taken back began to run (`edit_journal.zig`): a square that is painted for the first
    /// time leaves its file's pixels there.
    before: ?*Patch = null,

    pub fn init(alloc: Allocator, width: u32, height: u32, key: u64) !Patch {
        const tiles = try alloc.alloc(?*Tile, 3 * across(width) * across(height));
        @memset(tiles, null);
        return .{ .tiles = tiles, .width = width, .height = height, .key = key };
    }
    pub fn deinit(self: *Patch, alloc: Allocator) void {
        for (self.tiles) |item| if (item) |tile| drop(alloc, tile);
        alloc.free(self.tiles);
    }
    fn drop(alloc: Allocator, tile: *Tile) void {
        tile.owners -= 1;
        if (tile.owners == 0) alloc.destroy(tile);
    }
    /// The same squares, not a copy of them.
    pub fn share(self: *const Patch, alloc: Allocator) error{OutOfMemory}!Patch {
        var other = self.*;
        other.tiles = try alloc.dupe(?*Tile, self.tiles);
        other.before = null;
        for (other.tiles) |item| if (item) |tile| {
            tile.owners += 1;
        };
        return other;
    }
    /// Squares of its own, out of another allocator.
    pub fn copy(self: *const Patch, alloc: Allocator) error{OutOfMemory}!Patch {
        var other = try Patch.init(alloc, self.width, self.height, self.key);
        errdefer other.deinit(alloc);
        other.revision = self.revision;
        for (self.tiles, other.tiles) |item, *slot| if (item) |tile| {
            slot.* = try tile.copy(alloc);
        };
        return other;
    }
    /// `tile` in place of the square there. It is the patch's from here on.
    pub fn set(self: *Patch, alloc: Allocator, idx: usize, tile: ?*Tile) void {
        if (self.tiles[idx]) |old| drop(alloc, old);
        self.tiles[idx] = tile;
    }
    /// The square there, no other patch's, to be painted.
    pub fn own(self: *Patch, alloc: Allocator, idx: usize) error{OutOfMemory}!*Tile {
        const tile = self.tiles[idx].?;
        if (tile.owners > 1) self.set(alloc, idx, try tile.copy(alloc));
        self.tiles[idx].?.sum = 0;
        return self.tiles[idx].?;
    }
    /// Whether every square is as its file has it.
    pub fn isPlain(self: *const Patch) bool {
        return for (self.tiles) |slot| {
            if (isChange(slot)) break false;
        } else true;
    }
    /// Whether a square of the one is the same square of the other.
    pub fn fits(self: *const Patch, other: *const Patch) bool {
        return self.key == other.key and self.width == other.width and self.height == other.height;
    }
    /// Whether the same is changed in both, to the same.
    pub fn isLike(self: *const Patch, other: *const Patch) bool {
        if (!self.fits(other)) return false;
        for (self.tiles, other.tiles) |one, second| if (!sameSquare(one, second)) return false;
        return true;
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
        if (self.tiles[idx] == null) {
            const tile = try alloc.create(Tile);
            errdefer alloc.destroy(tile);
            tile.* = .{ .revision = 0, .authored = true, .pixels = @splat(@splat(0)) };
            const left = x - x % side;
            const top = y - y % side;
            const count = @min(side, self.width - left);
            for (0..@min(side, self.height - top)) |row| {
                @memcpy(tile.pixels[row * side ..][0..count], pixels[(top + row) * self.width + left ..][0..count]);
            }
            if (self.before) |before| if (before.tiles[idx] == null) {
                before.tiles[idx] = try tile.copy(alloc);
            };
            self.tiles[idx] = tile;
        }
        const tile = try self.own(alloc, idx);
        tile.authored = false;
        tile.pixels[(y % side) * side + x % side] = value;
        tile.revision = self.revision;
        pixels[y * self.width + x] = value;
    }
    /// 0 when nothing is changed, as for no patch.
    pub fn digest(self: *const Patch) u64 {
        var total: u64 = 0;
        for (self.tiles, 1..) |item, number| if (item) |tile| {
            if (tile.authored) continue;
            if (tile.sum == 0) tile.sum = std.hash.Wyhash.hash(self.key, std.mem.asBytes(&tile.pixels)) | 1;
            total = std.hash.int(total ^ tile.sum) +% number;
        };
        return total;
    }
};

pub fn sameSquare(one: ?*const Tile, other: ?*const Tile) bool {
    if (one == other) return true;
    if (isChange(one) != isChange(other)) return false;
    return !isChange(one) or std.mem.eql(u8, std.mem.asBytes(&one.?.pixels), std.mem.asBytes(&other.?.pixels));
}

/// No allocations for an unedited world.
pub const Store = struct {
    by_entity: std.AutoHashMapUnmanaged(u32, Patch) = .empty,
    serial: u64 = 0,
    /// The last revision a patch got (`stamp`).
    stamps: u64 = 0,
    /// Hears of a patch before it is read, painted, put on or taken off.
    journal: ?*Journal = null,
    /// A rollback match (docs/NETWORKING.md → "Rollback"): it runs ticks again, and a stroke that is taken back has the
    /// pictures read anew, which takes about a tenth of a second. No script changes fur there.
    fixed: bool = false,
    warned_fixed: bool = false,

    /// Whether a script may change fur now. Says once why not.
    pub fn takes(self: *Store, asked: []const u8) bool {
        if (!self.fixed) return true;
        if (!self.warned_fixed) log.warn("{s} changes nothing in a rollback match: fur stays as it was when the match began", .{asked});
        self.warned_fixed = true;
        return false;
    }

    pub fn deinit(self: *Store, alloc: Allocator) void {
        var it = self.by_entity.valueIterator();
        while (it.next()) |patch| patch.deinit(alloc);
        self.by_entity.deinit(alloc);
        self.by_entity = .empty;
    }
    pub fn remove(self: *Store, alloc: Allocator, entity: u32) void {
        if (!self.by_entity.contains(entity)) return;
        if (self.journal) |journal| journal.note(self, entity);
        if (self.by_entity.fetchRemove(entity)) |old| {
            var value = old.value;
            value.deinit(alloc);
        }
    }
    pub fn put(self: *Store, alloc: Allocator, entity: u32, patch: Patch) !*Patch {
        if (self.journal) |journal| journal.note(self, entity);
        const result = try self.by_entity.getOrPut(alloc, entity);
        if (result.found_existing) result.value_ptr.deinit(alloc);
        result.value_ptr.* = patch;
        self.renew(result.value_ptr);
        if (self.journal) |journal| journal.follow(entity, result.value_ptr);
        return result.value_ptr;
    }
    /// `patch` is about to change: it gets a revision that none had before. A generation with a revision names one state of
    /// the pixels for good, also when a change is taken back: whoever has a picture of it compares the two and no more.
    pub fn stamp(self: *Store, patch: *Patch) void {
        self.stamps = @max(self.stamps, patch.revision) +% 1;
        patch.revision = self.stamps;
    }
    /// Whoever drew `patch` starts again from the files.
    pub fn renew(self: *Store, patch: *Patch) void {
        self.serial +%= 1;
        patch.generation = self.serial;
    }
    /// `patch` as it was: whoever drew it has it still.
    pub fn putBack(self: *Store, alloc: Allocator, entity: u32, patch: Patch) error{OutOfMemory}!void {
        const result = try self.by_entity.getOrPut(alloc, entity);
        if (result.found_existing) result.value_ptr.deinit(alloc);
        result.value_ptr.* = patch;
    }
    pub fn get(self: *const Store, entity: u32, key: u64) ?*Patch {
        const patch = self.by_entity.getPtr(entity) orelse return null;
        if (self.journal) |journal| journal.note(self, entity);
        return if (patch.key == key) patch else null;
    }
};
