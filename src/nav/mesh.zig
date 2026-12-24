//! A navigation mesh: tiles side by side, joined where the ground runs on from
//! one to the next and where a link does (docs/NAVIGATION.md → "Tiles").
//!
//! A tile can be put in, replaced or taken away at any time. Whoever holds a
//! `Ref` into it finds out by the salt: a place that was built again answers
//! null for a ref from before.
const std = @import("std");
const settings_mod = @import("settings.zig");
const tile_mod = @import("tile.zig");
const link_mod = @import("link.zig");
const narrows = @import("narrows.zig");

const open_field = @import("open_field.zig");

const Allocator = std.mem.Allocator;
pub const Settings = settings_mod.Settings;
pub const Tile = tile_mod.Tile;
pub const Polygon = tile_mod.Polygon;
pub const Link = link_mod.Link;
const tile_cells = settings_mod.tile_cells;
const no_polygon = tile_mod.no_polygon;

/// A polygon or a link of one build of one tile.
pub const Ref = packed struct(u64) {
    item: u16 = 0,
    slot: u20 = 0,
    /// Counts the builds of the slot, from 1.
    salt: u28 = 0,

    pub const none: Ref = .{};

    pub fn isNone(self: Ref) bool {
        return self.salt == 0;
    }

    pub fn eql(self: Ref, other: Ref) bool {
        return @as(u64, @bitCast(self)) == @as(u64, @bitCast(other));
    }

    fn with(self: Ref, item: u16) Ref {
        return .{ .item = item, .slot = self.slot, .salt = self.salt };
    }
};

/// The slot number of links that were placed rather than found in a tile.
const placed_slot: u20 = std.math.maxInt(u20);
const no_slot: u32 = std.math.maxInt(u32);

/// A stretch of a tile's side where one of its polygons meets one of the next tile's.
const Crossing = struct {
    polygon: u16,
    edge: u8,
    /// Cells along the side.
    low: u8,
    high: u8,
    other: u16,
};

/// One end of a link, by the polygon it is taken from.
const LinkEnd = struct {
    polygon: u16,
    backwards: bool,
    link: Ref,
    /// The polygon it leads to; `none` when that tile is not built.
    other: Ref,
    /// The link's place in the level: the order links are looked at in is the
    /// same whatever order the tiles were built in.
    place: u64,

    fn before(_: void, left: LinkEnd, right: LinkEnd) bool {
        if (left.polygon != right.polygon) return left.polygon < right.polygon;
        if (left.place != right.place) return left.place < right.place;
        if (left.backwards != right.backwards) return right.backwards;
        return left.link.item < right.link.item;
    }
};

/// A tile and how many keep it: the mesh it lies in, and every save of a match
/// that can go back to when it did (`rewind.zig`). It is never changed.
pub const KeptTile = struct {
    tile: Tile,
    holders: u32 = 1,

    pub fn letGo(self: *KeptTile, allocator: Allocator) void {
        self.holders -= 1;
        if (self.holders > 0) return;
        self.tile.deinit(allocator);
        allocator.destroy(self);
    }
};

const Slot = struct {
    /// The one in `kept`, a step nearer.
    tile: Tile,
    kept: *KeptTile,
    /// The tile as one number.
    digest: u64 = 0,
    used: bool = false,
    salt: u28 = 1,
    /// The slots of the tiles beside it: −x, +z, +x, −z.
    beside: [4]u32 = @splat(no_slot),
    crossings: [4][]Crossing = @splat(&.{}),
    /// Where each of the tile's own links ends.
    landings: []Ref = &.{},
    ends: []LinkEnd = &.{},
    stale: bool = false,
    /// The last tick somebody needed it.
    wanted_at: u64 = 0,
};

/// A link an entity put in the level.
pub const Placed = struct {
    link: Link,
    from: Ref = .none,
    to: Ref = .none,
    /// 0 for a free entry.
    salt: u28 = 0,
};

/// The most links entities can put in one mesh: as many as have a number. The
/// ones past it are no ways.
pub const most_placed = std.math.maxInt(u16);

/// A point on the mesh.
pub const Spot = struct {
    ref: Ref,
    point: [3]f32,
};

pub const Mesh = struct {
    allocator: Allocator,
    /// Where the tiles stand: a save holds on to them and copies the rest.
    outside: Allocator,
    settings: Settings,
    slots: std.ArrayList(Slot) = .empty,
    free: std.ArrayList(u32) = .empty,
    places: std.AutoArrayHashMapUnmanaged([2]i32, u32) = .empty,
    placed: std.ArrayList(Placed) = .empty,
    /// Entries of `placed` that hold no link.
    placed_free: u32 = 0,
    /// Counts every change, so that whoever worked something out from the mesh
    /// can tell that it is old.
    revision: u64 = 0,
    /// What it was at the last change that was more than a tile where none was.
    changed_at: u64 = 0,
    any_stale: bool = false,
    /// All its tiles as one number, whatever order they came in.
    digest: u64 = 0,

    pub fn init(allocator: Allocator, settings: Settings) Mesh {
        return .{ .allocator = allocator, .outside = allocator, .settings = settings };
    }

    pub fn deinit(self: *Mesh) void {
        for (self.slots.items) |*slot| if (slot.used) self.release(slot);
        self.slots.deinit(self.allocator);
        self.free.deinit(self.allocator);
        self.places.deinit(self.allocator);
        self.placed.deinit(self.allocator);
        self.* = undefined;
    }

    fn release(self: *Mesh, slot: *Slot) void {
        slot.kept.letGo(self.outside);
        for (&slot.crossings) |*list| {
            self.allocator.free(list.*);
            list.* = &.{};
        }
        self.allocator.free(slot.landings);
        self.allocator.free(slot.ends);
        slot.landings = &.{};
        slot.ends = &.{};
    }

    // ─── Tiles ───────────────────────────────────────────────────────────────

    /// The slot of the tile at a place, or null when it is not built.
    pub fn slotAt(self: *const Mesh, x: i32, z: i32) ?u32 {
        return self.places.get(.{ x, z });
    }

    pub fn has(self: *const Mesh, x: i32, z: i32) bool {
        return self.places.contains(.{ x, z });
    }

    /// Tiles built, empty ones included.
    pub fn count(self: *const Mesh) usize {
        return self.places.count();
    }

    /// Note that somebody needs the tile at a place: the one asked for longest ago goes first.
    pub fn touch(self: *Mesh, x: i32, z: i32, tick: u64) void {
        const slot = self.slotAt(x, z) orelse return;
        self.slots.items[slot].wanted_at = @max(self.slots.items[slot].wanted_at, tick);
    }

    /// The same for a tile known by its slot, whichever is in that by now.
    pub fn touchSlot(self: *Mesh, slot: u32, tick: u64) void {
        if (slot < self.slots.items.len) self.slots.items[slot].wanted_at = @max(self.slots.items[slot].wanted_at, tick);
    }

    /// True when the tile at its place is the same to the byte. Then it is
    /// left in, and whoever has a way over it keeps that.
    pub fn hasSame(self: *const Mesh, tile: *const Tile) bool {
        const slot = self.slotAt(tile.x, tile.z) orelse return false;
        return self.slots.items[slot].digest == tile.digest();
    }

    /// Put a tile in, in the place of the one that was there. It was made with
    /// `outside` and is the mesh's from now on; should that fail there is no
    /// tile at its place. Call `settle` after the last one of a batch.
    pub fn place(self: *Mesh, tile: Tile, tick: u64) Allocator.Error!void {
        const where = [2]i32{ tile.x, tile.z };
        const kept = self.outside.create(KeptTile) catch |err| {
            var unused = tile;
            unused.deinit(self.outside);
            self.remove(where[0], where[1]);
            return err;
        };
        kept.* = .{ .tile = tile };
        const index = self.places.get(where) orelse self.newSlot(where) catch |err| {
            kept.letGo(self.outside);
            return err;
        };
        // Joined to some of those beside it and not to others it would stay so.
        errdefer self.remove(where[0], where[1]);
        const slot = &self.slots.items[index];
        const beside = slot.beside;
        const salt = slot.salt;
        const wanted_at = slot.wanted_at;
        self.revision += 1;
        if (slot.used) {
            self.release(slot);
            self.changed_at = self.revision;
        }
        const own = tile.digest();
        self.digest = self.digest -% slot.digest +% own;
        slot.* = .{
            .tile = tile,
            .kept = kept,
            .digest = own,
            .used = true,
            .salt = salt +% 1,
            .beside = beside,
            .stale = true,
            .wanted_at = @max(wanted_at, tick),
        };
        if (slot.salt == 0) slot.salt = 1;
        self.any_stale = true;
        for (0..4) |side| {
            const direction: u2 = @intCast(side);
            const other = beside[side];
            if (other == no_slot) continue;
            try self.cross(index, direction, other);
            try self.cross(other, open_field.opposite(direction), index);
        }
        self.markStaleRound(where);
    }

    fn newSlot(self: *Mesh, where: [2]i32) Allocator.Error!u32 {
        try self.places.ensureUnusedCapacity(self.allocator, 1);
        const index = self.free.pop() orelse index: {
            // Room to let go of every slot there is: `remove` never fails.
            try self.free.ensureTotalCapacity(self.allocator, self.slots.items.len + 1);
            try self.slots.append(self.allocator, .{ .tile = undefined, .kept = undefined });
            break :index @as(u32, @intCast(self.slots.items.len - 1));
        };
        self.places.putAssumeCapacity(where, index);
        const slot = &self.slots.items[index];
        slot.wanted_at = 0;
        slot.digest = 0;
        for (0..4) |side| {
            const other = self.places.get(.{ where[0] + open_field.step_x[side], where[1] + open_field.step_z[side] }) orelse no_slot;
            slot.beside[side] = other;
            if (other != no_slot) self.slots.items[other].beside[open_field.opposite(@intCast(side))] = index;
        }
        return index;
    }

    /// Take a tile away. Refs into it are void from now on.
    pub fn remove(self: *Mesh, x: i32, z: i32) void {
        const index = self.places.get(.{ x, z }) orelse return;
        self.free.appendAssumeCapacity(index);
        _ = self.places.swapRemove(.{ x, z });
        const slot = &self.slots.items[index];
        self.release(slot);
        for (slot.beside, 0..) |other, side| {
            if (other == no_slot) continue;
            const back = open_field.opposite(@intCast(side));
            const neighbour = &self.slots.items[other];
            neighbour.beside[back] = no_slot;
            self.allocator.free(neighbour.crossings[back]);
            neighbour.crossings[back] = &.{};
        }
        slot.used = false;
        self.digest -%= slot.digest;
        slot.digest = 0;
        slot.salt +%= 1;
        if (slot.salt == 0) slot.salt = 1;
        slot.beside = @splat(no_slot);
        self.noteChange();
        self.any_stale = true;
        self.markStaleRound(.{ x, z });
    }

    fn markStaleRound(self: *Mesh, where: [2]i32) void {
        var z = where[1] - 1;
        while (z <= where[1] + 1) : (z += 1) {
            var x = where[0] - 1;
            while (x <= where[0] + 1) : (x += 1) {
                if (self.slotAt(x, z)) |index| self.slots.items[index].stale = true;
            }
        }
    }

    /// Work out where the polygons of slot `index` meet those of the tile on
    /// one side of it.
    fn cross(self: *Mesh, index: u32, side: u2, other: u32) Allocator.Error!void {
        const slot = &self.slots.items[index];
        const tile = &slot.tile;
        const next = &self.slots.items[other].tile;
        const back: u8 = open_field.opposite(side);
        const tolerance = self.settings.size.step + self.settings.cell * self.settings.slope_tan + 0.05;
        var list: std.ArrayList(Crossing) = .empty;
        errdefer list.deinit(self.allocator);
        for (tile.polygons, 0..) |*polygon, number| {
            for (0..polygon.count) |edge| {
                if (polygon.sides[edge] != side) continue;
                const mine = alongSide(polygon, edge, side);
                for (next.polygons, 0..) |*beyond, other_number| {
                    for (0..beyond.count) |other_edge| {
                        if (beyond.sides[other_edge] != back) continue;
                        const theirs = alongSide(beyond, other_edge, side);
                        const low = @max(mine[0], theirs[0]);
                        const high = @min(mine[1], theirs[1]);
                        if (low >= high) continue;
                        // Two floors above each other share the side; the height says which goes on.
                        const middle = @as(f32, @floatFromInt(@as(u32, low) + high)) * 0.5;
                        const here = onSide(side, middle);
                        const there = onSide(@intCast(back), middle);
                        const rise = tile.heightAt(polygon, here[0], here[1], tolerance) - next.heightAt(beyond, there[0], there[1], tolerance);
                        if (@abs(rise) > tolerance) continue;
                        try list.append(self.allocator, .{
                            .polygon = @intCast(number),
                            .edge = @intCast(edge),
                            .low = low,
                            .high = high,
                            .other = @intCast(other_number),
                        });
                    }
                }
            }
        }
        const made = try list.toOwnedSlice(self.allocator);
        self.allocator.free(slot.crossings[side]);
        slot.crossings[side] = made;
    }

    /// Bring the links up to date after tiles came or went.
    pub fn settle(self: *Mesh) Allocator.Error!void {
        if (!self.any_stale) return;
        for (self.slots.items) |*slot| {
            if (!slot.used or !slot.stale) continue;
            const landings = try self.allocator.alloc(Ref, slot.tile.links.len);
            self.allocator.free(slot.landings);
            slot.landings = landings;
            for (landings, slot.tile.links) |*landing, *link| {
                landing.* = if (self.landingAt(link.to)) |spot| spot.ref else .none;
            }
        }
        for (self.placed.items) |*entry| if (entry.salt != 0) self.resolve(entry);
        var ends: std.ArrayList(LinkEnd) = .empty;
        defer ends.deinit(self.allocator);
        for (self.slots.items, 0..) |*slot, index| {
            if (!slot.used or !slot.stale) continue;
            ends.clearRetainingCapacity();
            try self.collectEnds(@intCast(index), &ends);
            std.sort.pdq(LinkEnd, ends.items, {}, LinkEnd.before);
            const list = try self.allocator.dupe(LinkEnd, ends.items);
            self.allocator.free(slot.ends);
            slot.ends = list;
        }
        for (self.slots.items) |*slot| slot.stale = false;
        self.any_stale = false;
    }

    fn collectEnds(self: *Mesh, index: u32, ends: *std.ArrayList(LinkEnd)) Allocator.Error!void {
        const slot = &self.slots.items[index];
        const own: Ref = .{ .slot = @intCast(index), .salt = slot.salt };
        for (slot.tile.links, slot.landings, 0..) |*link, landing, number| {
            if (landing.isNone() or link.polygon >= slot.tile.polygons.len) continue;
            const taken = own.with(@intCast(number));
            try ends.append(self.allocator, .{ .polygon = link.polygon, .backwards = false, .link = taken, .other = landing, .place = self.placeOf(taken) });
        }
        // Links of the tiles round it that come down here and can be climbed back.
        var z = slot.tile.z - 1;
        while (z <= slot.tile.z + 1) : (z += 1) {
            var x = slot.tile.x - 1;
            while (x <= slot.tile.x + 1) : (x += 1) {
                const from = self.slotAt(x, z) orelse continue;
                const source = &self.slots.items[from];
                const theirs: Ref = .{ .slot = @intCast(from), .salt = source.salt };
                for (source.tile.links, 0..) |*link, number| {
                    if (!link.both or number >= source.landings.len) continue;
                    const landing = source.landings[number];
                    if (landing.isNone() or landing.slot != index or link.polygon >= source.tile.polygons.len) continue;
                    const taken = theirs.with(@intCast(number));
                    try ends.append(self.allocator, .{ .polygon = landing.item, .backwards = true, .link = taken, .other = theirs.with(link.polygon), .place = self.placeOf(taken) });
                }
            }
        }
        for (self.placed.items, 0..) |*entry, number| {
            if (entry.salt == 0) continue;
            const link: Ref = .{ .item = @intCast(number), .slot = placed_slot, .salt = entry.salt };
            const place_of = self.placeOf(link);
            const leads = !entry.to.isNone() or !self.isBuilt(entry.link.to);
            if (leads and !entry.from.isNone() and entry.from.slot == index) {
                try ends.append(self.allocator, .{ .polygon = entry.from.item, .backwards = false, .link = link, .other = entry.to, .place = place_of });
            }
            const returns = entry.link.both and (!entry.from.isNone() or !self.isBuilt(entry.link.from));
            if (returns and !entry.to.isNone() and entry.to.slot == index) {
                try ends.append(self.allocator, .{ .polygon = entry.to.item, .backwards = true, .link = link, .other = entry.from, .place = place_of });
            }
        }
    }

    fn tileAt(self: *const Mesh, point: [3]f32) [2]i32 {
        return .{ self.settings.tileOf(point[0]), self.settings.tileOf(point[2]) };
    }

    fn isBuilt(self: *const Mesh, point: [3]f32) bool {
        const tile = self.tileAt(point);
        return self.has(tile[0], tile[1]);
    }

    /// The ground a link ends on.
    fn landingAt(self: *const Mesh, point: [3]f32) ?Spot {
        const reach = self.settings.size.radius + self.settings.cell * 2;
        return self.nearest(point, .{ reach, self.settings.size.step + 0.3, reach });
    }

    fn resolve(self: *Mesh, entry: *Placed) void {
        const from: Ref = if (self.landingAt(entry.link.from)) |spot| spot.ref else .none;
        const to: Ref = if (self.landingAt(entry.link.to)) |spot| spot.ref else .none;
        if (from.eql(entry.from) and to.eql(entry.to)) return;
        for ([4]Ref{ entry.from, entry.to, from, to }) |ref| self.markStale(ref);
        entry.from = from;
        entry.to = to;
    }

    fn markStale(self: *Mesh, ref: Ref) void {
        if (ref.isNone() or ref.slot >= self.slots.items.len) return;
        self.slots.items[ref.slot].stale = true;
        self.any_stale = true;
    }

    /// Put an entity's link in. Returns its number, for `unplaceLink`, or null
    /// when the mesh has `most_placed` already.
    pub fn placeLink(self: *Mesh, link: Link) Allocator.Error!?u16 {
        const index = self.freePlace() orelse new: {
            if (self.placed.items.len >= most_placed) return null;
            try self.placed.append(self.allocator, .{ .link = link });
            break :new self.placed.items.len - 1;
        };
        self.noteChange();
        self.placed.items[index] = .{ .link = link, .salt = @intCast(self.revision & 0x7ff_ffff | 1) };
        self.any_stale = true;
        return @intCast(index);
    }

    fn freePlace(self: *Mesh) ?usize {
        if (self.placed_free == 0) return null;
        for (self.placed.items, 0..) |*entry, number| {
            if (entry.salt != 0) continue;
            self.placed_free -= 1;
            return number;
        }
        return null;
    }

    pub fn unplaceLink(self: *Mesh, index: u16) void {
        if (index >= self.placed.items.len) return;
        const entry = &self.placed.items[index];
        if (entry.salt == 0) return;
        self.markStale(entry.from);
        self.markStale(entry.to);
        entry.salt = 0;
        self.placed_free += 1;
        self.noteChange();
    }

    /// Something that was there is another one now, or gone.
    fn noteChange(self: *Mesh) void {
        self.revision += 1;
        self.changed_at = self.revision;
    }

    // ─── Polygons ────────────────────────────────────────────────────────────

    fn slotOf(self: *const Mesh, ref: Ref) ?*const Slot {
        if (ref.isNone() or ref.slot >= self.slots.items.len) return null;
        const slot = &self.slots.items[ref.slot];
        if (!slot.used or slot.salt != ref.salt or ref.item >= slot.tile.polygons.len) return null;
        return slot;
    }

    /// The polygon, or null when its tile was built again or taken away.
    pub fn polygonOf(self: *const Mesh, ref: Ref) ?*const Polygon {
        const slot = self.slotOf(ref) orelse return null;
        return &slot.tile.polygons[ref.item];
    }

    pub fn tileOf(self: *const Mesh, ref: Ref) ?*const Tile {
        const slot = self.slotOf(ref) orelse return null;
        return &slot.tile;
    }

    pub fn linkOf(self: *const Mesh, ref: Ref) ?*const Link {
        if (ref.isNone()) return null;
        if (ref.slot == placed_slot) {
            if (ref.item >= self.placed.items.len or self.placed.items[ref.item].salt != ref.salt) return null;
            return &self.placed.items[ref.item].link;
        }
        if (ref.slot >= self.slots.items.len) return null;
        const slot = &self.slots.items[ref.slot];
        if (!slot.used or slot.salt != ref.salt or ref.item >= slot.tile.links.len) return null;
        return &slot.tile.links[ref.item];
    }

    /// Every link that leads somewhere now: found in a tile, or placed.
    pub fn links(self: *const Mesh) Links {
        return .{ .mesh = self };
    }

    pub const Links = struct {
        mesh: *const Mesh,
        slot: usize = 0,
        item: usize = 0,

        pub fn next(self: *Links) ?*const Link {
            const slots = self.mesh.slots.items;
            while (self.slot < slots.len) {
                const slot = &slots[self.slot];
                if (!slot.used or self.item >= slot.tile.links.len) {
                    self.slot += 1;
                    self.item = 0;
                    continue;
                }
                defer self.item += 1;
                if (!slot.landings[self.item].isNone()) return &slot.tile.links[self.item];
            }
            while (self.item < self.mesh.placed.items.len) {
                const entry = &self.mesh.placed.items[self.item];
                self.item += 1;
                if (entry.salt != 0 and !entry.from.isNone() and !entry.to.isNone()) return &entry.link;
            }
            return null;
        }
    };

    /// Where a tile's own cells are counted from, in metres.
    fn cornerOf(self: *const Mesh, tile: *const Tile) [2]f32 {
        const cells: i32 = @intCast(tile_cells);
        return .{
            @as(f32, @floatFromInt(tile.x * cells)) * self.settings.cell,
            @as(f32, @floatFromInt(tile.z * cells)) * self.settings.cell,
        };
    }

    /// A point in cells from a tile's corner.
    fn toCells(self: *const Mesh, tile: *const Tile, point: [3]f32) [2]f32 {
        const corner = self.cornerOf(tile);
        return .{ (point[0] - corner[0]) / self.settings.cell, (point[2] - corner[1]) / self.settings.cell };
    }

    fn riseOf(self: *const Mesh) f32 {
        return self.settings.size.step + self.settings.cell * self.settings.slope_tan;
    }

    /// The point on the ground of `polygon` at `cells`, which lies in or on it.
    fn onGround(self: *const Mesh, tile: *const Tile, polygon: *const Polygon, cells: [2]f32) [3]f32 {
        const corner = self.cornerOf(tile);
        return .{
            corner[0] + cells[0] * self.settings.cell,
            tile.heightAt(polygon, cells[0], cells[1], self.riseOf()),
            corner[1] + cells[1] * self.settings.cell,
        };
    }

    /// The point of a polygon nearest to `point` seen from above, on the ground.
    pub fn closestIn(self: *const Mesh, ref: Ref, point: [3]f32) ?[3]f32 {
        const slot = self.slotOf(ref) orelse return null;
        const polygon = &slot.tile.polygons[ref.item];
        return self.onGround(&slot.tile, polygon, closest(polygon, self.toCells(&slot.tile, point)));
    }

    /// Whether all the ground of a polygon is at one height.
    pub fn isLevel(self: *const Mesh, ref: Ref) bool {
        const slot = self.slotOf(ref) orelse return true;
        return slot.tile.layers[slot.tile.polygons[ref.item].layer].width == 0;
    }

    /// The corners of a polygon, against the clock seen from above with x to
    /// the right and z up; none when it is gone.
    pub fn cornersOf(self: *const Mesh, ref: Ref, out: *[tile_mod.max_corners][3]f32) [][3]f32 {
        const slot = self.slotOf(ref) orelse return out[0..0];
        const polygon = &slot.tile.polygons[ref.item];
        const corner = self.cornerOf(&slot.tile);
        for (out[0..polygon.count], polygon.corners[0..polygon.count], polygon.heights[0..polygon.count]) |*to, from, height| {
            to.* = .{ corner[0] + @as(f32, @floatFromInt(from[0])) * self.settings.cell, height, corner[1] + @as(f32, @floatFromInt(from[1])) * self.settings.cell };
        }
        return out[0..polygon.count];
    }

    /// Square metres of a polygon, seen from above.
    pub fn squareMetresOf(self: *const Mesh, ref: Ref) f32 {
        var buffer: [tile_mod.max_corners][3]f32 = undefined;
        const corners = self.cornersOf(ref, &buffer);
        if (corners.len < 3) return 0;
        var total: f32 = 0;
        for (corners[1 .. corners.len - 1], corners[2..]) |one, other| total += squareMetres(corners[0], one, other);
        return total;
    }

    /// True when `point` is over (or under) the polygon.
    pub fn contains(self: *const Mesh, ref: Ref, point: [3]f32) bool {
        const slot = self.slotOf(ref) orelse return false;
        return holds(&slot.tile.polygons[ref.item], self.toCells(&slot.tile, point));
    }

    /// Whether a place in a polygon lies at its edge, within `margin` metres.
    pub fn isAtEdge(self: *const Mesh, spot: Spot, margin: f32) bool {
        const slot = self.slotOf(spot.ref) orelse return false;
        const polygon = &slot.tile.polygons[spot.ref.item];
        const point = self.toCells(&slot.tile, spot.point);
        const near = margin / self.settings.cell;
        for (0..polygon.count) |index| {
            const from = polygon.corners[index];
            const to = polygon.corners[polygon.next(index)];
            const from_x: f32 = @floatFromInt(from[0]);
            const from_z: f32 = @floatFromInt(from[1]);
            const along_x = @as(f32, @floatFromInt(to[0])) - from_x;
            const along_z = @as(f32, @floatFromInt(to[1])) - from_z;
            // The edge's length times how far the point is inside of it.
            const across = along_x * (point[1] - from_z) - along_z * (point[0] - from_x);
            if (across * @abs(across) <= near * near * (along_x * along_x + along_z * along_z)) return true;
        }
        return false;
    }

    /// The ground's height under a point over the polygon.
    pub fn heightIn(self: *const Mesh, ref: Ref, point: [3]f32) ?f32 {
        const slot = self.slotOf(ref) orelse return null;
        const cells = self.toCells(&slot.tile, point);
        return slot.tile.heightAt(&slot.tile.polygons[ref.item], cells[0], cells[1], self.riseOf());
    }

    /// The kind of ground of a polygon; 0 when it is gone.
    pub fn areaOf(self: *const Mesh, ref: Ref) u8 {
        return if (self.polygonOf(ref)) |polygon| polygon.area else 0;
    }

    /// How many bodies go side by side at a point over the polygon.
    pub fn roomAt(self: *const Mesh, ref: Ref, point: [3]f32) narrows.Room {
        // Nobody passes anybody in a side view, wherever they are.
        if (self.settings.flat) return .wide;
        const slot = self.slotOf(ref) orelse return .wide;
        const cells = self.toCells(&slot.tile, point);
        const polygon = &slot.tile.polygons[ref.item];
        const own = slot.tile.roomAt(polygon, cells[0], cells[1]);
        const across = if (own == .narrow) own else self.roomAcross(slot, polygon, cells);
        return if (@backingInt(across) > @backingInt(own)) across else own;
    }

    /// The same where the ground goes on into the next tile: each of the two
    /// knows its own part.
    fn roomAcross(self: *const Mesh, slot: *const Slot, polygon: *const Polygon, cells: [2]f32) narrows.Room {
        const cell = narrows.cellAt(cells[0], cells[1]) orelse return .wide;
        const limits: narrows.Limits = .of(&self.settings);
        const last = tile_cells - 1;
        var width = limits.tight + 1;
        for ([4]u32{ cell[0], last - cell[1], last - cell[0], cell[1] }, &slot.tile.sides[polygon.layer], 0..) |off, *own, side| {
            const along = cell[if (side % 2 == 0) 1 else 0];
            if (own[along] <= off or own[along] > limits.tight or slot.beside[side] == no_slot) continue;
            const height = slot.tile.heightAt(polygon, cells[0], cells[1], self.riseOf());
            const next = &self.slots.items[slot.beside[side]].tile;
            width = @min(width, own[along] + next.goesOn((side + 2) % 4, along, height, self.riseOf()));
        }
        return limits.room(width);
    }

    /// A polygon's or a link's place in the level as one number. Unlike a `Ref`
    /// it is the same on two machines that built their tiles in another order.
    pub fn placeOf(self: *const Mesh, ref: Ref) u64 {
        if (ref.isNone()) return 0;
        if (ref.slot == placed_slot) {
            const owner = if (self.linkOf(ref)) |link| link.owner else 0;
            return 1 << 63 | owner;
        }
        if (ref.slot >= self.slots.items.len) return 0;
        const tile = &self.slots.items[ref.slot].tile;
        const x: u64 = @as(u32, @bitCast(tile.x)) & 0x7f_ffff;
        const z: u64 = @as(u32, @bitCast(tile.z)) & 0x7f_ffff;
        return z << 39 | x << 16 | ref.item;
    }

    /// The nearest point of the mesh within `reach` metres along each axis.
    /// Height counts only past a step, so that ground right underfoot wins over
    /// a ledge a little nearer.
    pub fn nearest(self: *const Mesh, point: [3]f32, reach: [3]f32) ?Spot {
        return self.nearestOf(point, reach, std.math.maxInt(u64));
    }

    /// The same, on the kinds of ground whose bit is set in `areas`.
    pub fn nearestOf(self: *const Mesh, point: [3]f32, reach: [3]f32, areas: u64) ?Spot {
        var around = self.polygonsNear(point, reach, areas) orelse return null;
        var best: ?Spot = null;
        var least = std.math.inf(f32);
        while (around.next(least)) |found| {
            least = found.away;
            best = found.spot;
        }
        return best;
    }

    /// The polygons with ground within `reach` of a point, in an order that does
    /// not depend on when their tiles were built.
    pub fn polygonsNear(self: *const Mesh, point: [3]f32, reach: [3]f32, areas: u64) ?Around {
        for (point) |lane| if (!(@abs(lane) <= settings_mod.max_coordinate)) return null;
        const settings = &self.settings;
        const low = [2]i32{ settings.tileOf(point[0] - reach[0]), settings.tileOf(point[2] - reach[2]) };
        const high = [2]i32{ settings.tileOf(point[0] + reach[0]), settings.tileOf(point[2] + reach[2]) };
        return .{
            .mesh = self,
            .point = point,
            .reach = reach,
            .areas = areas,
            .low = low,
            .high = .{ @min(high[0], low[0] + 64), @min(high[1], low[1] + 64) },
            .at = low,
        };
    }

    pub const Around = struct {
        mesh: *const Mesh,
        point: [3]f32,
        reach: [3]f32,
        areas: u64,
        /// The first tile and the last, x and z, and where it is.
        low: [2]i32,
        high: [2]i32,
        at: [2]i32,
        item: u32 = 0,

        /// The place in a polygon nearest to the point, and the square of how
        /// far that is.
        pub const Found = struct { spot: Spot, away: f32 };

        /// The next one with ground nearer than this, squared.
        pub fn next(self: *Around, most: f32) ?Found {
            while (self.at[1] <= self.high[1]) {
                if (self.nextHere(most)) |found| return found;
                self.item = 0;
                self.at[0] += 1;
                if (self.at[0] <= self.high[0]) continue;
                self.at = .{ self.low[0], self.at[1] + 1 };
            }
            return null;
        }

        fn nextHere(self: *Around, most: f32) ?Found {
            const mesh = self.mesh;
            const point = self.point;
            const reach = self.reach;
            const cell = mesh.settings.cell;
            const index = mesh.slotAt(self.at[0], self.at[1]) orelse return null;
            const slot = &mesh.slots.items[index];
            const tile = &slot.tile;
            if (tile.polygons.len == 0 or tile.low > point[1] + reach[1] or tile.high < point[1] - reach[1]) return null;
            const cells = mesh.toCells(tile, point);
            const span = reach[0] / cell;
            const depth = reach[2] / cell;
            while (self.item < tile.polygons.len) {
                const number = self.item;
                self.item += 1;
                const polygon = &tile.polygons[number];
                if (!allows(self.areas, polygon.area)) continue;
                const in = closest(polygon, cells);
                const away_x = in[0] - cells[0];
                const away_z = in[1] - cells[1];
                if (@abs(away_x) > span or @abs(away_z) > depth) continue;
                const flat = (away_x * away_x + away_z * away_z) * cell * cell;
                if (flat >= most) continue;
                const ground = mesh.onGround(tile, polygon, in);
                const rise = @abs(ground[1] - point[1]);
                if (rise > reach[1]) continue;
                const over = @max(0, rise - mesh.settings.size.step);
                const away = flat + over * over;
                if (away >= most) continue;
                return .{ .spot = .{ .ref = .{ .item = @intCast(number), .slot = @intCast(index), .salt = slot.salt }, .point = ground }, .away = away };
            }
            return null;
        }
    };

    // ─── Neighbours ──────────────────────────────────────────────────────────

    /// A way out of a polygon.
    pub const Way = struct {
        /// The polygon it leads to; `none` when that tile is not built.
        to: Ref,
        /// The ends of the edge crossed, seen by whoever crosses it. For a link
        /// both are the point it lands on.
        left: [3]f32,
        right: [3]f32,
        /// The link taken, or `none`.
        link: Ref = .none,
        backwards: bool = false,
        /// Where the tile would be, when `to` is `none`.
        unbuilt: [2]i32 = .{ 0, 0 },
    };

    pub const Ways = struct {
        mesh: *const Mesh,
        slot: *const Slot,
        polygon: *const Polygon,
        ref: Ref,
        edge: u8 = 0,
        crossing: usize = 0,
        in_crossings: bool = false,
        end: usize,
        side: u8 = 0,

        pub fn next(self: *Ways) ?Way {
            while (self.edge < self.polygon.count) {
                const edge = self.edge;
                const side = self.polygon.sides[edge];
                if (side == tile_mod.inland) {
                    self.edge += 1;
                    if (self.polygon.beside[edge] == no_polygon) continue;
                    const ends = self.edgeEnds(edge);
                    return .{ .to = self.ref.with(self.polygon.beside[edge]), .left = ends[1], .right = ends[0] };
                }
                const beside = self.slot.beside[side];
                if (beside == no_slot) {
                    self.edge += 1;
                    const ends = self.edgeEnds(edge);
                    return .{
                        .to = .none,
                        .left = ends[1],
                        .right = ends[0],
                        .unbuilt = .{ self.slot.tile.x + open_field.step_x[side], self.slot.tile.z + open_field.step_z[side] },
                    };
                }
                const list = self.slot.crossings[side];
                if (!self.in_crossings) {
                    self.in_crossings = true;
                    self.crossing = firstCrossing(list, self.ref.item, edge);
                }
                if (self.crossing < list.len and list[self.crossing].polygon == self.ref.item and list[self.crossing].edge == edge) {
                    const found = list[self.crossing];
                    self.crossing += 1;
                    const other = &self.mesh.slots.items[beside];
                    const ends = self.crossingEnds(@intCast(side), found);
                    return .{
                        .to = .{ .item = found.other, .slot = @intCast(beside), .salt = other.salt },
                        .left = ends[1],
                        .right = ends[0],
                    };
                }
                self.in_crossings = false;
                self.edge += 1;
            }
            while (self.end < self.slot.ends.len and self.slot.ends[self.end].polygon == self.ref.item) {
                const end = self.slot.ends[self.end];
                self.end += 1;
                const link = self.mesh.linkOf(end.link) orelse continue;
                const landing = link.end(end.backwards);
                const tile = self.mesh.tileAt(landing);
                // Built by now, and no ground there.
                if (end.other.isNone() and self.mesh.has(tile[0], tile[1])) continue;
                return .{ .to = end.other, .left = landing, .right = landing, .link = end.link, .backwards = end.backwards, .unbuilt = tile };
            }
            return self.overSide();
        }

        /// The tile beside, when it is not built and this ground ends so near to
        /// it that somebody may leap there: a leap up is known to the tile it
        /// leads to, and to nobody else.
        fn overSide(self: *Ways) ?Way {
            const settings = &self.mesh.settings;
            if (settings.leap_cells == 0) return null;
            while (self.side < 4) {
                const side: u2 = @intCast(self.side);
                self.side += 1;
                if (self.slot.beside[side] != no_slot or (settings.flat and side & 1 == 1)) continue;
                const across: usize = if (side == 0 or side == 2) 0 else 1;
                const at_low_end = side == 0 or side == 3;
                var first: usize = 0;
                var least: u32 = std.math.maxInt(u32);
                for (self.polygon.corners[0..self.polygon.count], 0..) |corner, number| {
                    const off = if (at_low_end) corner[across] else tile_cells - corner[across];
                    if (off >= least) continue;
                    least = off;
                    first = number;
                }
                if (least > settings.leap_cells) continue;
                const corner = self.polygon.corners[first];
                const point = self.lift(@floatFromInt(corner[0]), @floatFromInt(corner[1]), self.polygon.heights[first]);
                return .{
                    .to = .none,
                    .left = point,
                    .right = point,
                    .unbuilt = .{ self.slot.tile.x + open_field.step_x[side], self.slot.tile.z + open_field.step_z[side] },
                };
            }
            return null;
        }

        fn edgeEnds(self: *const Ways, edge: usize) [2][3]f32 {
            const from = self.polygon.corners[edge];
            const to = self.polygon.corners[self.polygon.next(edge)];
            return .{
                self.lift(@floatFromInt(from[0]), @floatFromInt(from[1]), self.polygon.heights[edge]),
                self.lift(@floatFromInt(to[0]), @floatFromInt(to[1]), self.polygon.heights[self.polygon.next(edge)]),
            };
        }

        fn lift(self: *const Ways, x: f32, z: f32, height: f32) [3]f32 {
            const corner = self.mesh.cornerOf(&self.slot.tile);
            return .{ corner[0] + x * self.mesh.settings.cell, height, corner[1] + z * self.mesh.settings.cell };
        }

        /// The stretch of a side two polygons share, in the order the edge runs.
        fn crossingEnds(self: *const Ways, side: u2, found: Crossing) [2][3]f32 {
            const low = onSide(side, @floatFromInt(found.low));
            const high = onSide(side, @floatFromInt(found.high));
            const tile = &self.slot.tile;
            const rise = self.mesh.riseOf();
            const low_end = self.lift(low[0], low[1], tile.heightAt(self.polygon, low[0], low[1], rise));
            const high_end = self.lift(high[0], high[1], tile.heightAt(self.polygon, high[0], high[1], rise));
            const from = self.polygon.corners[found.edge];
            const to = self.polygon.corners[self.polygon.next(found.edge)];
            const along: usize = if (side == 0 or side == 2) 1 else 0;
            return if (from[along] < to[along]) .{ low_end, high_end } else .{ high_end, low_end };
        }
    };

    /// Every way out of a polygon, or null when it is gone.
    pub fn ways(self: *const Mesh, ref: Ref) ?Ways {
        const slot = self.slotOf(ref) orelse return null;
        return .{
            .mesh = self,
            .slot = slot,
            .polygon = &slot.tile.polygons[ref.item],
            .ref = ref,
            .end = firstEnd(slot.ends, ref.item),
        };
    }

    // ─── Edges of the ground ─────────────────────────────────────────────────

    /// Whether the ground ends all along an edge of a polygon. Where the tile
    /// beside is not built nobody can say, and it does not.
    pub fn endsAt(self: *const Mesh, ref: Ref, edge: usize) bool {
        const slot = self.slotOf(ref) orelse return true;
        const polygon = &slot.tile.polygons[ref.item];
        const side = polygon.sides[edge];
        if (side == tile_mod.inland) return polygon.beside[edge] == no_polygon;
        if (slot.beside[side] == no_slot) return false;
        const list = slot.crossings[side];
        const first = firstCrossing(list, ref.item, @intCast(edge));
        return first >= list.len or list[first].polygon != ref.item or list[first].edge != edge;
    }

    /// An edge where the ground ends, seen from above (x, z), with the ground
    /// on its left.
    pub const Border = struct { from: [2]f32, to: [2]f32 };

    /// The edges of the ground within `reach` metres of a point that is on the
    /// polygon `start`, as many as `out` holds, the ones round it first. Ground
    /// whose bit is not set in `areas` is past the edge.
    pub fn borders(self: *const Mesh, start: Ref, point: [3]f32, reach: f32, areas: u64, out: []Border) []Border {
        var queue: [24]Ref = undefined;
        queue[0] = start;
        var waiting: usize = 1;
        var at: usize = 0;
        var used: usize = 0;
        while (at < waiting) : (at += 1) {
            const ref = queue[at];
            const slot = self.slotOf(ref) orelse continue;
            const polygon = &slot.tile.polygons[ref.item];
            for (0..polygon.count) |edge| {
                const border = self.edgeOf(&slot.tile, polygon, edge);
                if (awayFrom(point, &border) > reach) continue;
                var ends = true;
                const side = polygon.sides[edge];
                if (side == tile_mod.inland) {
                    const beside = polygon.beside[edge];
                    if (beside != no_polygon and allows(areas, slot.tile.polygons[beside].area)) {
                        ends = false;
                        push(&queue, &waiting, ref.with(beside));
                    }
                } else if (slot.beside[side] != no_slot) {
                    const other = &self.slots.items[slot.beside[side]];
                    const list = slot.crossings[side];
                    for (list[firstCrossing(list, ref.item, @intCast(edge))..]) |crossing| {
                        if (crossing.polygon != ref.item or crossing.edge != edge) break;
                        if (!allows(areas, other.tile.polygons[crossing.other].area)) continue;
                        ends = false;
                        push(&queue, &waiting, .{ .item = crossing.other, .slot = @intCast(slot.beside[side]), .salt = other.salt });
                    }
                }
                if (!ends) continue;
                if (used == out.len) return out;
                out[used] = border;
                used += 1;
            }
        }
        return out[0..used];
    }

    fn edgeOf(self: *const Mesh, tile: *const Tile, polygon: *const Polygon, edge: usize) Border {
        const corner = self.cornerOf(tile);
        const from = polygon.corners[edge];
        const to = polygon.corners[polygon.next(edge)];
        return .{
            .from = .{ corner[0] + @as(f32, @floatFromInt(from[0])) * self.settings.cell, corner[1] + @as(f32, @floatFromInt(from[1])) * self.settings.cell },
            .to = .{ corner[0] + @as(f32, @floatFromInt(to[0])) * self.settings.cell, corner[1] + @as(f32, @floatFromInt(to[1])) * self.settings.cell },
        };
    }

    /// Bytes the mesh holds.
    pub fn memory(self: *const Mesh) usize {
        var total = self.slots.capacity * @sizeOf(Slot) + self.placed.capacity * @sizeOf(Placed);
        for (self.slots.items) |*slot| {
            if (!slot.used) continue;
            total += slot.tile.memory() + slot.landings.len * @sizeOf(Ref) + slot.ends.len * @sizeOf(LinkEnd);
            for (slot.crossings) |list| total += list.len * @sizeOf(Crossing);
        }
        return total;
    }

    pub fn polygonCount(self: *const Mesh) usize {
        var total: usize = 0;
        for (self.slots.items) |*slot| {
            if (slot.used) total += slot.tile.polygons.len;
        }
        return total;
    }
};

/// Of a triangle, seen from above.
pub fn squareMetres(first: [3]f32, one: [3]f32, other: [3]f32) f32 {
    return @abs((one[0] - first[0]) * (other[2] - first[2]) - (one[2] - first[2]) * (other[0] - first[0])) * 0.5;
}

fn allows(areas: u64, area: u8) bool {
    return areas >> @intCast(@min(area, 63)) & 1 != 0;
}

fn push(queue: []Ref, waiting: *usize, ref: Ref) void {
    if (waiting.* == queue.len) return;
    for (queue[0..waiting.*]) |known| if (known.eql(ref)) return;
    queue[waiting.*] = ref;
    waiting.* += 1;
}

/// Metres from a point to an edge, seen from above.
fn awayFrom(point: [3]f32, border: *const Mesh.Border) f32 {
    const near = closestOnLine(border.from, border.to, .{ point[0], point[2] });
    const x = near[0] - point[0];
    const z = near[1] - point[2];
    return @sqrt(x * x + z * z);
}

fn firstCrossing(list: []const Crossing, polygon: u16, edge: u8) usize {
    var low: usize = 0;
    var high = list.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const entry = list[middle];
        if (entry.polygon < polygon or (entry.polygon == polygon and entry.edge < edge)) low = middle + 1 else high = middle;
    }
    return low;
}

fn firstEnd(list: []const LinkEnd, polygon: u16) usize {
    var low: usize = 0;
    var high = list.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (list[middle].polygon < polygon) low = middle + 1 else high = middle;
    }
    return low;
}

/// The stretch of a tile's side an edge covers, in cells from its lower end.
fn alongSide(polygon: *const Polygon, edge: usize, side: u2) [2]u8 {
    const along: usize = if (side == 0 or side == 2) 1 else 0;
    const from = polygon.corners[edge][along];
    const to = polygon.corners[polygon.next(edge)][along];
    return .{ @min(from, to), @max(from, to) };
}

/// The point `along` cells up a side of a tile.
fn onSide(side: u2, along: f32) [2]f32 {
    const far: f32 = @floatFromInt(tile_cells);
    return switch (side) {
        0 => .{ 0, along },
        1 => .{ along, far },
        2 => .{ far, along },
        3 => .{ along, 0 },
    };
}

/// True when a point given in cells is inside the polygon or on its edge.
fn holds(polygon: *const Polygon, point: [2]f32) bool {
    for (0..polygon.count) |index| {
        const from = polygon.corners[index];
        const to = polygon.corners[polygon.next(index)];
        const from_x: f32 = @floatFromInt(from[0]);
        const from_z: f32 = @floatFromInt(from[1]);
        const across = (@as(f32, @floatFromInt(to[0])) - from_x) * (point[1] - from_z) -
            (@as(f32, @floatFromInt(to[1])) - from_z) * (point[0] - from_x);
        if (across < -1e-3) return false;
    }
    return true;
}

/// The point of the polygon nearest to a point, both in cells.
fn closest(polygon: *const Polygon, point: [2]f32) [2]f32 {
    if (holds(polygon, point)) return point;
    var best = point;
    var least = std.math.inf(f32);
    for (0..polygon.count) |index| {
        const from = polygon.corners[index];
        const to = polygon.corners[polygon.next(index)];
        const near = closestOnLine(
            .{ @floatFromInt(from[0]), @floatFromInt(from[1]) },
            .{ @floatFromInt(to[0]), @floatFromInt(to[1]) },
            point,
        );
        const away_x = near[0] - point[0];
        const away_z = near[1] - point[1];
        const distance = away_x * away_x + away_z * away_z;
        if (distance >= least) continue;
        least = distance;
        best = near;
    }
    return best;
}

fn closestOnLine(from: [2]f32, to: [2]f32, point: [2]f32) [2]f32 {
    const along_x = to[0] - from[0];
    const along_z = to[1] - from[1];
    const length = along_x * along_x + along_z * along_z;
    if (!(length > 0)) return from;
    const share = @min(@max(((point[0] - from[0]) * along_x + (point[1] - from[1]) * along_z) / length, 0), 1);
    return .{ from[0] + along_x * share, from[1] + along_z * share };
}

test {
    _ = @import("mesh_tests.zig");
}
