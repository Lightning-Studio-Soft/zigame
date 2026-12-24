//! The ground of a `Planet` or a `TerrainVolume` (docs/NAVIGATION.md → "What
//! counts as ground"): the triangles bodies stand on (`chunk_join.solidOf`), of
//! the finest chunks, made from the field and the edits alone. What is drawn
//! there gets coarser with the distance, and is never asked.
//!
//! A chunk is cut once and kept. The tiles that share it pay for it once, and a
//! tile built again after a dig only pays for the chunks the dig touched.
const std = @import("std");
const chunk_world = @import("../procgen/chunk_world.zig");
const chunk_mesher = @import("../procgen/chunk_mesher.zig");
const chunk_join = @import("../procgen/chunk_join.zig");
const edits_mod = @import("../procgen/edits.zig");
const jobs = @import("../util/jobs.zig");
const shapes_mod = @import("shapes.zig");
const voxels = @import("voxels.zig");

const Allocator = std.mem.Allocator;
pub const ChunkWorld = chunk_world.ChunkWorld;
const ChunkKey = chunk_world.ChunkKey;
const Edit = edits_mod.Edit;
const Box = edits_mod.Box;
const Shape = shapes_mod.Shape;
const Placement = shapes_mod.Placement;
const Bounds = shapes_mod.Bounds;

/// Chunks kept from one build to the next.
const most_cuts = 512;

/// The triangles of one chunk, set down in the level.
const Cut = struct {
    positions: [][3]f32 = &.{},
    indices: []u32 = &.{},
    /// The build that last needed it.
    used: u32 = 0,

    fn free(self: *const Cut, allocator: Allocator) void {
        allocator.free(self.positions);
        allocator.free(self.indices);
    }
};

pub const VoxelGround = struct {
    /// Memory that several threads may use at once.
    shared: Allocator,
    world: *const ChunkWorld,
    /// Which land it is cut from (`landOf`). It is the ground of no other.
    land: u64,
    placement: Placement,
    bounds: Bounds,
    cuts: std.AutoHashMapUnmanaged(u64, Cut) = .empty,
    /// The edits the ground has so far, to tell which are new, and the box about
    /// all they can have changed.
    edits: std.ArrayList(Edit) = .empty,
    dug: ?Box = null,
    builds: u32 = 0,
    /// The level it is part of, and every save of a match that can go back to
    /// when it was (`rewind.zig`).
    holders: u32 = 1,

    pub fn create(shared: Allocator, world: *const ChunkWorld, placement: Placement) Allocator.Error!*VoxelGround {
        const self = try shared.create(VoxelGround);
        errdefer shared.destroy(self);
        const whole = grown(world.chunkBox(world.rootKey()), pastOf(world));
        const own: Bounds = .{ .min = whole.min, .max = whole.max };
        self.* = .{ .shared = shared, .world = world, .land = landOf(world), .placement = placement, .bounds = placement.boundsOf(&own) };
        try self.edits.appendSlice(shared, world.edits.slice());
        self.noteDug();
        return self;
    }

    /// The same ground with the same digs, held by nobody else and with no
    /// chunk cut yet.
    pub fn copy(self: *const VoxelGround) Allocator.Error!*VoxelGround {
        const made = try self.shared.create(VoxelGround);
        errdefer self.shared.destroy(made);
        made.* = .{ .shared = self.shared, .world = self.world, .land = self.land, .placement = self.placement, .bounds = self.bounds, .dug = self.dug };
        try made.edits.appendSlice(self.shared, self.edits.items);
        return made;
    }

    /// The last one to let go of it frees it.
    pub fn letGo(self: *VoxelGround) void {
        self.holders -= 1;
        if (self.holders > 0) return;
        var cuts = self.cuts.valueIterator();
        while (cuts.next()) |cut| cut.free(self.shared);
        self.cuts.deinit(self.shared);
        self.edits.deinit(self.shared);
        self.shared.destroy(self);
    }

    /// The shape that cuts this ground. It holds a pointer to `self`.
    pub fn shape(self: *const VoxelGround) Shape {
        return .{ .bounds = self.bounds, .form = .{ .maker = .{ .context = self, .emit = emit } } };
    }

    /// Bytes it holds.
    pub fn memory(self: *const VoxelGround) usize {
        var total = @sizeOf(VoxelGround) + self.edits.capacity * @sizeOf(Edit) + self.cuts.capacity() * (@sizeOf(Cut) + @sizeOf(u64) + 1);
        var cuts = self.cuts.valueIterator();
        while (cuts.next()) |cut| total += cut.positions.len * @sizeOf([3]f32) + cut.indices.len * @sizeOf(u32);
        return total;
    }

    // ─── Digging ─────────────────────────────────────────────────────────────

    /// How many edits came or went since the last look.
    pub fn news(self: *const VoxelGround, world: *const ChunkWorld) usize {
        return self.edits.items.len + world.edits.slice().len - 2 * self.sameEdits(world);
    }

    /// Whether an edit it has is there no more. One that a save holds is never
    /// told so (`copy`): the match may go back to when it was.
    pub fn loses(self: *const VoxelGround, world: *const ChunkWorld) bool {
        return self.sameEdits(world) < self.edits.items.len;
    }

    /// The edits it has that are still there: they come and go at the end of the log.
    fn sameEdits(self: *const VoxelGround, world: *const ChunkWorld) usize {
        const log = world.edits.slice();
        const known = self.edits.items;
        const most = @min(known.len, log.len);
        if (world == self.world and (most == 0 or std.meta.eql(known[most - 1], log[most - 1]))) return most;
        var same: usize = 0;
        while (same < most and std.meta.eql(known[same], log[same])) same += 1;
        return same;
    }

    /// Take in the edits made since the last look, and let go of those taken
    /// back. The parts of the level they changed are added to `changed`. Without
    /// memory for all of it, it stays as it was.
    pub fn follow(self: *VoxelGround, world: *const ChunkWorld, allocator: Allocator, changed: *std.ArrayList(Bounds)) Allocator.Error!void {
        const same = self.sameEdits(world);
        const log = world.edits.slice();
        try changed.ensureUnusedCapacity(allocator, self.edits.items.len + log.len - 2 * same);
        try self.edits.ensureTotalCapacity(self.shared, log.len);
        self.world = world;
        for (self.edits.items[same..]) |*gone| self.disturb(gone, changed);
        self.edits.shrinkRetainingCapacity(same);
        for (log[same..]) |*made| {
            self.edits.appendAssumeCapacity(made.*);
            self.disturb(made, changed);
        }
        if (changed.items.len > 0) self.noteDug();
    }

    /// As it was when it had the first `count` of its edits: a match went back
    /// to then, and so did `world`, its voxels, or null when they are gone. No
    /// change is told of. Whoever stood on it is as they were then too.
    pub fn goBack(self: *VoxelGround, world: ?*const ChunkWorld, count: usize) void {
        if (self.edits.items.len <= count) return;
        if (world) |there| {
            self.world = there;
            for (self.edits.items[count..]) |*gone| self.dropTouched(gone);
        } else {
            var cuts = self.cuts.valueIterator();
            while (cuts.next()) |cut| cut.free(self.shared);
            self.cuts.clearRetainingCapacity();
        }
        self.edits.shrinkRetainingCapacity(count);
        self.noteDug();
    }

    fn noteDug(self: *VoxelGround) void {
        self.dug = null;
        for (self.edits.items) |*edit| {
            const box = edit.bounds(self.world.editReach(0));
            const known = if (self.dug) |*known| known else {
                self.dug = box;
                continue;
            };
            for (&known.min, &known.max, box.min, box.max) |*low, *high, from, to| {
                low.* = @min(low.*, from);
                high.* = @max(high.*, to);
            }
        }
    }

    fn disturb(self: *VoxelGround, edit: *const Edit, changed: *std.ArrayList(Bounds)) void {
        const cell = self.world.cellSize(0);
        const box = edit.bounds(4 * cell);
        const own: Bounds = .{ .min = box.min, .max = box.max };
        changed.appendAssumeCapacity(self.placement.boundsOf(&own));
        self.dropTouched(edit);
    }

    fn dropTouched(self: *VoxelGround, edit: *const Edit) void {
        var gone: [64]u64 = undefined;
        while (true) {
            var count: usize = 0;
            var keys = self.cuts.keyIterator();
            while (keys.next()) |packed_key| {
                if (!self.world.editTouches(edit.*, .unpack(packed_key.*))) continue;
                gone[count] = packed_key.*;
                count += 1;
                if (count == gone.len) break;
            }
            for (gone[0..count]) |packed_key| self.drop(packed_key);
            if (count < gone.len) return;
        }
    }

    fn drop(self: *VoxelGround, packed_key: u64) void {
        const cut = self.cuts.fetchRemove(packed_key) orelse return;
        cut.value.free(self.shared);
    }

    // ─── Chunks ──────────────────────────────────────────────────────────────

    /// Cut the chunks that tiles over `areas` need and that are not kept yet,
    /// each on its own, so on any thread.
    pub fn prepare(self: *VoxelGround, arena: Allocator, pool: *jobs.Pool, areas: []const Bounds) Allocator.Error!void {
        self.builds +%= 1;
        var keys: std.ArrayList(ChunkKey) = .empty;
        for (areas) |*area| try self.collect(arena, area, &keys);
        std.mem.sort(ChunkKey, keys.items, {}, ChunkKey.lessThan);
        var missing: std.ArrayList(ChunkKey) = .empty;
        for (keys.items, 0..) |key, index| {
            if (index > 0 and keys.items[index - 1].eql(key)) continue;
            if (self.cuts.getPtr(key.pack())) |cut| {
                cut.used = self.builds;
            } else try missing.append(arena, key);
        }
        if (missing.items.len == 0) return;

        const made = try arena.alloc(?Cut, missing.items.len);
        @memset(made, null);
        var cutting: Cutting = .{ .ground = self, .keys = missing.items, .made = made };
        pool.run(made.len, @intCast(@min(made.len, 64)), &cutting, Cutting.run);
        errdefer for (made) |cut| if (cut) |held| held.free(self.shared);
        try self.makeRoom(arena, made.len);
        try self.cuts.ensureUnusedCapacity(self.shared, @intCast(made.len));
        for (made, missing.items) |cut, key| {
            // One there was no memory for is tried again by the tile itself.
            var held = cut orelse continue;
            held.used = self.builds;
            self.cuts.putAssumeCapacity(key.pack(), held);
        }
    }

    const Cutting = struct {
        ground: *const VoxelGround,
        keys: []const ChunkKey,
        made: []?Cut,

        fn run(self: *Cutting, _: u32, start: usize, end: usize) void {
            for (self.keys[start..end], self.made[start..end]) |key, *made| {
                made.* = self.ground.cutOf(self.ground.shared, key) catch null;
            }
        }
    };

    /// Let go of the chunks needed longest ago when `more` would be too many.
    fn makeRoom(self: *VoxelGround, arena: Allocator, more: usize) Allocator.Error!void {
        const total = self.cuts.count() + more;
        if (total <= most_cuts) return;
        const Old = struct {
            used: u32,
            key: u64,

            fn before(_: void, left: @This(), right: @This()) bool {
                return if (left.used != right.used) left.used < right.used else left.key < right.key;
            }
        };
        var old: std.ArrayList(Old) = .empty;
        var cuts = self.cuts.iterator();
        while (cuts.next()) |entry| if (entry.value_ptr.used != self.builds) try old.append(arena, .{ .used = entry.value_ptr.used, .key = entry.key_ptr.* });
        std.mem.sort(Old, old.items, {}, Old.before);
        for (old.items[0..@min(old.items.len, total - most_cuts)]) |chosen| self.drop(chosen.key);
    }

    /// The finest chunks that can have ground over an area of the level.
    fn collect(self: *const VoxelGround, arena: Allocator, area: *const Bounds, keys: *std.ArrayList(ChunkKey)) Allocator.Error!void {
        const inside: Bounds = .{
            .min = .{ area.min[0], self.bounds.min[1], area.min[2] },
            .max = .{ area.max[0], self.bounds.max[1], area.max[2] },
        };
        const own = self.placement.ownBounds(&inside) orelse return;
        try self.descend(arena, self.world.rootKey(), &.{ .min = own.min, .max = own.max }, keys);
    }

    fn descend(self: *const VoxelGround, arena: Allocator, key: ChunkKey, area: *const Box, keys: *std.ArrayList(ChunkKey)) Allocator.Error!void {
        const world = self.world;
        if (world.field.spec.window) |window| if (window.outside(key)) return;
        const box = world.chunkBox(key);
        if (!grown(box, pastOf(world)).intersects(area.*)) return;
        const around = grown(box, world.cellSize(key.level));
        const was_dug = if (self.dug) |dug| dug.intersects(around) else false;
        if (!was_dug and !world.landMayCross(key, around)) return;
        if (key.level == 0) return keys.append(arena, key);
        for (0..8) |index| try self.descend(arena, key.child(@intCast(index)), area, keys);
    }

    /// One chunk's triangles, on any thread.
    fn cutOf(self: *const VoxelGround, keep: Allocator, key: ChunkKey) Allocator.Error!Cut {
        var mesh = try chunk_join.solidOf(self.world, key) orelse return .{};
        defer mesh.deinit();
        return self.setDown(keep, &mesh);
    }

    fn setDown(self: *const VoxelGround, keep: Allocator, mesh: *const chunk_mesher.ChunkMesh) Allocator.Error!Cut {
        const positions = try keep.alloc([3]f32, mesh.vertices.len);
        errdefer keep.free(positions);
        for (positions, mesh.vertices) |*point, *vertex| point.* = self.placement.apply(.{ vertex.px, vertex.py, vertex.pz });
        return .{ .positions = positions, .indices = try keep.dupe(u32, mesh.solid()) };
    }

    fn emit(context: *const anyopaque, scratch: Allocator, rasterizer: *voxels.Rasterizer, area: u8) Allocator.Error!void {
        const self: *const VoxelGround = @ptrCast(@alignCast(context));
        const limits = rasterizer.grid.bounds();
        var keys: std.ArrayList(ChunkKey) = .empty;
        defer keys.deinit(scratch);
        try self.collect(scratch, &.{ .min = .{ limits[0], 0, limits[1] }, .max = .{ limits[2], 0, limits[3] } }, &keys);
        for (keys.items) |key| {
            const kept = self.cuts.get(key.pack());
            const cut = kept orelse try self.cutOf(scratch, key);
            defer if (kept == null) cut.free(scratch);
            var at: usize = 0;
            while (at + 3 <= cut.indices.len) : (at += 3) {
                const corners = [3][3]f32{ cut.positions[cut.indices[at]], cut.positions[cut.indices[at + 1]], cut.positions[cut.indices[at + 2]] };
                try rasterizer.triangle(corners, area);
            }
        }
    }
};

/// The land a voxel world is made of, as one number: whatever was dug in it, and
/// wherever it stands in memory.
pub fn landOf(world: *const ChunkWorld) u64 {
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&[_]u64{ world.field.spec.digest(), world.graph.digest() }));
}

/// How far the triangles of a chunk go past its box, metres: they end in the
/// first cells of the ones beside it, and against the side of an opening in a
/// height map on the map's own samples (`ops/ground_chunks.zig`).
fn pastOf(world: *const ChunkWorld) f32 {
    const cell = world.cellSize(0) * 1.0625;
    return if (world.field.spec.window) |window| cell + window.step else cell;
}

fn grown(box: Box, past: f32) Box {
    var out = box;
    for (&out.min, &out.max) |*low, *high| {
        low.* -= past;
        high.* += past;
    }
    return out;
}

test {
    _ = @import("voxel_ground_tests.zig");
}
