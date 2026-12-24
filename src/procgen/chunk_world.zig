//! **The chunk world** (docs/PROCGEN.md → "Streaming"): the one object behind
//! a `Planet` or `TerrainVolume` at run time — the field, the edit log, the
//! octree of chunks around the camera, the cache of meshes, the scheduler
//! that builds them, and the numbers `planet_stats` answers.
//!
//! **The octree.** A cube of `rootHalf` around the entity is split `detail`
//! times; level 0 is the finest. Each `update(camera)` walks it from the root:
//! a node the field says cannot hold a surface is dropped; a node the camera
//! is within `lod_distance` chunk sizes of splits; the rest are the leaves
//! this frame WANTS. Leaves not yet built are queued nearest first and built
//! within `frame_budget_ms` (at least one a frame), so a walk from orbit to
//! the ground never stalls a frame on a whole shell of chunks. While a wanted
//! leaf is not built, the nearest built ancestor or the built descendants it
//! replaces stand in for it, so a split or a merge never opens a hole.
//!
//! **Determinism.** A chunk's mesh is a pure function of (spec, graph,
//! chunk key, the edits that touch it). The scheduler only decides WHEN a
//! chunk is built — with `threads` > 1 the builds of one batch run on that
//! many threads, and the results are stored in key order. `digest()` hashes
//! the wanted leaves' meshes in key order: after a `flush` it is the same
//! number for the same camera on any machine and any thread count. This is
//! the seam a jobs system slots into later.
//!
//! **Edits.** `edit` appends to the log and rebuilds exactly the cached chunks
//! whose box (apron included) the edit can reach; nothing else moves. A fresh
//! world replaying the log builds the same meshes.
const std = @import("std");
const builtin = @import("builtin");
const graph_mod = @import("graph.zig");
const field_mod = @import("field.zig");
const edits_mod = @import("edits.zig");
const mesher = @import("chunk_mesher.zig");
const scatter_mod = @import("scatter.zig");
const wfc = @import("wfc.zig");
const structures_mod = @import("structures.zig");

const Graph = graph_mod.Graph;
const Field = field_mod.Field;
const Edit = edits_mod.Edit;
const EditLog = edits_mod.EditLog;
const Box = edits_mod.Box;
pub const Spec = field_mod.Spec;
pub const ChunkMesh = mesher.ChunkMesh;
pub const ScatterInstance = scatter_mod.Instance;
pub const Structures = structures_mod.Structures;

/// How a world is scheduled — nothing here changes a chunk's bytes.
pub const Options = struct {
    /// Threads a batch of chunk builds runs on (1 = the caller's). Clamped
    /// to 1 in a single-threaded build.
    threads: u8 = 1,
    /// How long one `update` may spend building chunks (it always builds at
    /// least one when one is pending).
    frame_budget_ms: f32 = 8,
    /// Wanted leaves beyond this are not split further.
    max_chunks: u32 = 4096,
    /// The clock the budget and the stats are read on (`std.Io.Timestamp`
    /// at `.awake`, the one monotonic clock on this toolchain). Null: no
    /// timing at all, and an update builds exactly one batch.
    io: ?std.Io = null,
};

/// Most octree levels, so `per_level` and the key coordinates are fixed.
pub const max_levels: usize = field_mod.max_detail + 1;

/// One chunk's place in the octree: `level` 0 is the finest; the root is
/// `detail`; coordinates run over `2^(detail - level)` per axis.
pub const ChunkKey = struct {
    level: u8,
    x: u16,
    y: u16,
    z: u16,

    pub fn eql(self: ChunkKey, other: ChunkKey) bool {
        return self.level == other.level and self.x == other.x and self.y == other.y and self.z == other.z;
    }

    /// The node one level up.
    pub fn parent(self: ChunkKey) ChunkKey {
        return .{ .level = self.level + 1, .x = self.x >> 1, .y = self.y >> 1, .z = self.z >> 1 };
    }

    /// Child `index` (0..7), one level down.
    pub fn child(self: ChunkKey, index: u3) ChunkKey {
        return .{
            .level = self.level - 1,
            .x = (self.x << 1) | @as(u16, index & 1),
            .y = (self.y << 1) | @as(u16, (index >> 1) & 1),
            .z = (self.z << 1) | @as(u16, (index >> 2) & 1),
        };
    }

    /// Whether `self` is `other` or holds it.
    pub fn contains(self: ChunkKey, other: ChunkKey) bool {
        if (other.level > self.level) return false;
        const shift: u4 = @intCast(self.level - other.level);
        return (other.x >> shift) == self.x and (other.y >> shift) == self.y and (other.z >> shift) == self.z;
    }

    /// Order: level, then x, y, z — the order the digest and the stores use.
    pub fn lessThan(_: void, a: ChunkKey, b: ChunkKey) bool {
        if (a.level != b.level) return a.level < b.level;
        if (a.x != b.x) return a.x < b.x;
        if (a.y != b.y) return a.y < b.y;
        return a.z < b.z;
    }

    /// One number for hashing and side tables (the physics bodies).
    pub fn pack(self: ChunkKey) u64 {
        return (@as(u64, self.level) << 48) | (@as(u64, self.x) << 32) | (@as(u64, self.y) << 16) | @as(u64, self.z);
    }
};

/// A built chunk: its mesh (null when the chunk holds no surface) and the
/// build it came from.
pub const Chunk = struct {
    key: ChunkKey,
    mesh: ?ChunkMesh,
    /// The graph's scatter rules' instances on this chunk (owned; empty
    /// when none grows at its level).
    scatter: []ScatterInstance = &.{},
    /// Bumped by every build, so a renderer or a physics world knows when
    /// to replace what it uploaded.
    version: u32,
    /// Set by `finishUpdate`: wanted this frame, or standing in for one.
    visible: bool = false,
};

/// What `planet_stats` answers.
pub const Stats = struct {
    /// Leaves the last update wanted.
    wanted: u32 = 0,
    /// Chunks drawn: wanted and built, plus stand-ins.
    visible: u32 = 0,
    /// Chunks with a mesh in the cache (empty ones included).
    cached: u32 = 0,
    /// Wanted chunks not built yet.
    pending: u32 = 0,
    /// Cached chunks with no surface.
    empty: u32 = 0,
    /// Over the visible chunks.
    triangles: u64 = 0,
    vertices: u64 = 0,
    /// Visible chunks per level (0 the finest).
    per_level: [max_levels]u32 = @splat(0),
    /// Chunk builds since the world was made, and in the last update.
    chunk_builds: u32 = 0,
    builds_this_update: u32 = 0,
    /// Time in the field's samples and in the mesher, since the world was made.
    sample_ns: u64 = 0,
    mesh_ns: u64 = 0,
    /// The edit log's length, the last edit's chunks and time.
    edits: u32 = 0,
    last_edit_chunks: u32 = 0,
    last_edit_ns: u64 = 0,
    /// Scatter instances over the visible chunks.
    scatter_instances: u32 = 0,
    /// Structures placed on the world, and their pieces.
    structures: u32 = 0,
    structure_pieces: u32 = 0,
};

/// What an `edit` did.
pub const EditResult = struct {
    /// Chunks rebuilt.
    chunks: u32,
    ns: u64,
};

pub const ChunkWorld = struct {
    allocator: std.mem.Allocator,
    graph: *const Graph,
    field: Field,
    options: Options,
    /// The ordered edit log; replaying it into a fresh world is this world.
    edits: EditLog,
    chunks: std.AutoHashMapUnmanaged(u64, Chunk) = .empty,
    wanted: std.ArrayList(ChunkKey) = .empty,
    pending: std.ArrayList(ChunkKey) = .empty,
    visible: std.ArrayList(ChunkKey) = .empty,
    camera: [3]f32 = .{ 0, 0, 0 },
    root_half: f32,
    next_version: u32 = 1,
    totals: Stats = .{},
    /// How often the log was replaced whole (`resetEdits`): what another machine was told
    /// of it before that is no longer so (`edit_sync.zig`).
    log_resets: u32 = 0,
    /// The ruins placed by rule (`placeStructures`), and the tile set they
    /// came from (borrowed: whoever owns it keeps it alive).
    structures: ?Structures = null,
    tileset: ?*const wfc.TileSet = null,

    pub fn init(allocator: std.mem.Allocator, graph: *const Graph, spec: Spec, options: Options) error{OutOfMemory}!ChunkWorld {
        const field = Field.init(graph, spec);
        var threads = options.threads;
        if (builtin.single_threaded or threads == 0) threads = 1;
        var fixed = options;
        fixed.threads = threads;
        return .{
            .allocator = allocator,
            .graph = graph,
            .field = field,
            .options = fixed,
            .edits = EditLog.init(allocator),
            .root_half = field.rootHalf(),
        };
    }

    pub fn deinit(self: *ChunkWorld) void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| self.freeChunk(chunk);
        if (self.structures) |*placed| placed.deinit();
        self.chunks.deinit(self.allocator);
        self.wanted.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.visible.deinit(self.allocator);
        self.edits.deinit();
        self.* = undefined;
    }

    pub fn currentSpec(self: *const ChunkWorld) Spec {
        return self.field.spec;
    }

    // ─── Geometry ──────────────────────────────────────────────────────

    /// The side of a chunk at `level`, metres.
    pub fn chunkSize(self: *const ChunkWorld, level: u8) f32 {
        const splits: u5 = @intCast(self.field.spec.detail - level);
        return (self.root_half * 2) / @as(f32, @floatFromInt(@as(u32, 1) << splits));
    }

    /// A cell (voxel) of a chunk at `level`, metres.
    pub fn cellSize(self: *const ChunkWorld, level: u8) f32 {
        return self.chunkSize(level) / @as(f32, @floatFromInt(self.field.spec.resolution));
    }

    /// A chunk's box in the entity's local space.
    pub fn chunkBox(self: *const ChunkWorld, key: ChunkKey) Box {
        const size = self.chunkSize(key.level);
        const min = [3]f32{
            -self.root_half + @as(f32, @floatFromInt(key.x)) * size,
            -self.root_half + @as(f32, @floatFromInt(key.y)) * size,
            -self.root_half + @as(f32, @floatFromInt(key.z)) * size,
        };
        return .{ .min = min, .max = .{ min[0] + size, min[1] + size, min[2] + size } };
    }

    /// The root of the octree.
    pub fn rootKey(self: *const ChunkWorld) ChunkKey {
        return .{ .level = self.field.spec.detail, .x = 0, .y = 0, .z = 0 };
    }

    /// The density at `p` with every edit (a script's "is this underground").
    pub fn density(self: *const ChunkWorld, p: [3]f32) f32 {
        return self.field.density(p, self.edits.slice(), self.cellSize(0));
    }

    /// The unedited surface point in direction `dir` (a planet) or above
    /// `dir.xz` (a volume).
    pub fn surfacePoint(self: *const ChunkWorld, dir: [3]f32) [3]f32 {
        return self.field.surfacePoint(dir);
    }

    // ─── Streaming ─────────────────────────────────────────────────────

    /// Choose this frame's leaves around `camera` (local space), build what
    /// the budget allows, and settle what is visible.
    pub fn update(self: *ChunkWorld, camera: [3]f32) error{OutOfMemory}!void {
        self.camera = camera;
        self.totals.builds_this_update = 0;
        self.wanted.clearRetainingCapacity();
        try self.select(self.rootKey());
        std.mem.sort(ChunkKey, self.wanted.items, {}, ChunkKey.lessThan);
        try self.queuePending();
        try self.buildWithinBudget();
        try self.finishUpdate();
    }

    /// Build every pending chunk now (a screenshot, a test, the CLI).
    pub fn flush(self: *ChunkWorld) error{OutOfMemory}!void {
        while (self.pending.items.len > 0) {
            const batch_len = @min(self.pending.items.len, @as(usize, self.options.threads));
            try self.buildBatch(self.pending.items[0..batch_len]);
            std.mem.copyForwards(ChunkKey, self.pending.items[0 .. self.pending.items.len - batch_len], self.pending.items[batch_len..]);
            self.pending.shrinkRetainingCapacity(self.pending.items.len - batch_len);
        }
        try self.finishUpdate();
    }

    /// Choose this frame's leaves around `camera` and build now exactly the
    /// pending ones within `radius` of it — what a body may stand on this
    /// frame — leaving the rest to the budget of the next `update`.
    pub fn updateNear(self: *ChunkWorld, camera: [3]f32, radius: f32) error{OutOfMemory}!void {
        self.camera = camera;
        self.wanted.clearRetainingCapacity();
        try self.select(self.rootKey());
        std.mem.sort(ChunkKey, self.wanted.items, {}, ChunkKey.lessThan);
        try self.queuePending();
        var index: usize = 0;
        while (index < self.pending.items.len) {
            const key = self.pending.items[index];
            if (distanceToBox(camera, self.chunkBox(key)) <= radius) {
                try self.buildBatch(self.pending.items[index..][0..1]);
                _ = self.pending.orderedRemove(index);
            } else {
                index += 1;
            }
        }
        try self.finishUpdate();
    }

    fn select(self: *ChunkWorld, key: ChunkKey) error{OutOfMemory}!void {
        const box = self.chunkBox(key);
        if (!self.field.boxMayHaveSurface(box.min, box.max)) return;
        const size = self.chunkSize(key.level);
        const split = key.level > 0 and
            self.wanted.items.len < self.options.max_chunks and
            distanceToBox(self.camera, box) < self.field.spec.lod_distance * size;
        if (split) {
            for (0..8) |index| try self.select(key.child(@intCast(index)));
        } else {
            try self.wanted.append(self.allocator, key);
        }
    }

    /// Wanted, not built: nearest to the camera first, then by key.
    fn queuePending(self: *ChunkWorld) error{OutOfMemory}!void {
        self.pending.clearRetainingCapacity();
        for (self.wanted.items) |key| {
            if (self.chunks.contains(key.pack())) continue;
            try self.pending.append(self.allocator, key);
        }
        const Order = struct {
            world: *const ChunkWorld,
            fn lessThan(order: @This(), a: ChunkKey, b: ChunkKey) bool {
                const da = distanceToBox(order.world.camera, order.world.chunkBox(a));
                const db = distanceToBox(order.world.camera, order.world.chunkBox(b));
                if (da != db) return da < db;
                return ChunkKey.lessThan({}, a, b);
            }
        };
        std.mem.sort(ChunkKey, self.pending.items, Order{ .world = self }, Order.lessThan);
    }

    fn buildWithinBudget(self: *ChunkWorld) error{OutOfMemory}!void {
        if (self.pending.items.len == 0) return;
        const budget_ns: i96 = @intFromFloat(@max(self.options.frame_budget_ms, 0) * @as(f32, std.time.ns_per_ms));
        const started = self.now();
        var built: usize = 0;
        while (built < self.pending.items.len) {
            const batch_len = @min(self.pending.items.len - built, @as(usize, self.options.threads));
            try self.buildBatch(self.pending.items[built..][0..batch_len]);
            built += batch_len;
            // No clock: one batch, and the next frame takes the next.
            const elapsed = self.now() - started;
            if (self.options.io == null or elapsed >= budget_ns) break;
        }
        std.mem.copyForwards(ChunkKey, self.pending.items[0 .. self.pending.items.len - built], self.pending.items[built..]);
        self.pending.shrinkRetainingCapacity(self.pending.items.len - built);
    }

    /// Build `keys` — on `threads` threads when there are several — and
    /// store the results in the order given.
    fn buildBatch(self: *ChunkWorld, keys: []const ChunkKey) error{OutOfMemory}!void {
        var results: [max_batch]Built = undefined;
        var failures: [max_batch]bool = @splat(false);
        std.debug.assert(keys.len <= max_batch);
        if (keys.len == 1 or self.options.threads <= 1 or builtin.single_threaded) {
            for (keys, 0..) |key, index| {
                results[index] = self.buildChunk(key) catch blk: {
                    failures[index] = true;
                    break :blk .{ .mesh = null };
                };
            }
        } else {
            var workers: [max_batch]?std.Thread = @splat(null);
            for (keys, 0..) |key, index| {
                workers[index] = std.Thread.spawn(.{}, buildOnThread, .{ self, key, &results[index], &failures[index] }) catch null;
                if (workers[index] == null) buildOnThread(self, key, &results[index], &failures[index]);
            }
            for (workers[0..keys.len]) |worker| {
                if (worker) |live| live.join();
            }
        }
        var failed = false;
        for (keys, 0..) |key, index| {
            if (failures[index]) {
                failed = true;
                continue;
            }
            try self.store(key, results[index]);
        }
        if (failed) return error.OutOfMemory;
    }

    /// A batch is at most this many chunks (one per thread).
    const max_batch: usize = 16;

    fn buildOnThread(self: *ChunkWorld, key: ChunkKey, out: *Built, failed: *bool) void {
        out.* = self.buildChunk(key) catch blk: {
            failed.* = true;
            break :blk .{ .mesh = null };
        };
    }

    /// One chunk built, with what its two halves cost (read on the building
    /// thread, added to the totals by `store` on the caller's).
    const Built = struct {
        mesh: ?ChunkMesh,
        scatter: []ScatterInstance = &.{},
        sample_ns: u64 = 0,
        mesh_ns: u64 = 0,
    };

    /// Sample and mesh one chunk. Pure over (spec, graph, key, edits).
    fn buildChunk(self: *const ChunkWorld, key: ChunkKey) error{OutOfMemory}!Built {
        const box = self.chunkBox(key);
        const cell = self.cellSize(key.level);
        const spec_now = self.field.spec;
        // The edits that can reach this chunk (apron included).
        var touching: std.ArrayList(Edit) = .empty;
        defer touching.deinit(self.allocator);
        const reach = self.editReach(key);
        const grown = Box{
            .min = .{ box.min[0] - cell, box.min[1] - cell, box.min[2] - cell },
            .max = .{ box.max[0] + cell, box.max[1] + cell, box.max[2] + cell },
        };
        for (self.edits.slice()) |logged| {
            if (logged.bounds(reach).intersects(grown)) try touching.append(self.allocator, logged);
        }
        if (touching.items.len == 0 and self.surelyEmpty(box)) return .{ .mesh = null };
        const resolution: i32 = @intCast(spec_now.resolution);
        const lattice = [3]i32{ @as(i32, key.x) * resolution, @as(i32, key.y) * resolution, @as(i32, key.z) * resolution };
        const base = [3]f32{ -self.root_half, -self.root_half, -self.root_half };
        const started = self.now();
        var grid = try mesher.sampleGrid(self.allocator, &self.field, touching.items, base, lattice, cell, spec_now.resolution);
        defer grid.deinit();
        const sampled = self.now();
        var mesh = try mesher.extract(self.allocator, &grid, &self.field);
        errdefer if (mesh) |*built| built.deinit();
        const scatter: []ScatterInstance = if (mesh) |*built| try scatter_mod.forChunk(self.allocator, built, self.graph, spec_now, key.level) else &.{};
        const meshed = self.now();
        return .{
            .mesh = mesh,
            .scatter = scatter,
            .sample_ns = @intCast(@max(sampled - started, 0)),
            .mesh_ns = @intCast(@max(meshed - sampled, 0)),
        };
    }

    /// How far outside its shape an edit can change a surface cell of this
    /// chunk's level: a cell's diagonal and a smooth's step, generously.
    fn editReach(self: *const ChunkWorld, key: ChunkKey) f32 {
        return 3 * self.cellSize(key.level);
    }

    /// Nine samples say the whole box is air or is rock deeper than any
    /// cave: no surface here, no grid to sample.
    fn surelyEmpty(self: *const ChunkWorld, box: Box) bool {
        const half = (box.max[0] - box.min[0]) * 0.5;
        const centre = [3]f32{ box.min[0] + half, box.min[1] + half, box.min[2] + half };
        // Over a box the density moves by at most its diameter plus the
        // surface's full range.
        const slack = 2 * half * 1.7320508 + 2 * self.field.spec.max_height + 1;
        const cave_depth = self.graph.caveDepth();
        const probe = self.field.base(centre);
        if (probe > slack) return true;
        if (probe < -(slack + cave_depth)) return true;
        return false;
    }

    fn store(self: *ChunkWorld, key: ChunkKey, built: Built) error{OutOfMemory}!void {
        const slot = try self.chunks.getOrPut(self.allocator, key.pack());
        if (slot.found_existing) self.freeChunk(slot.value_ptr);
        slot.value_ptr.* = .{ .key = key, .mesh = built.mesh, .scatter = built.scatter, .version = self.next_version };
        self.next_version +%= 1;
        self.totals.chunk_builds +|= 1;
        self.totals.builds_this_update +|= 1;
        self.totals.sample_ns +|= built.sample_ns;
        self.totals.mesh_ns +|= built.mesh_ns;
    }

    /// Settle what is visible: every wanted leaf that is built, and for one
    /// that is not, the nearest built ancestor or the built descendants;
    /// then drop what is neither wanted nor standing in.
    fn finishUpdate(self: *ChunkWorld) error{OutOfMemory}!void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| chunk.visible = false;
        self.visible.clearRetainingCapacity();
        for (self.wanted.items) |key| {
            if (self.chunks.getPtr(key.pack())) |chunk| {
                try self.markVisible(chunk);
                continue;
            }
            // Up: the nearest built ancestor.
            var ancestor = key;
            var found = false;
            while (ancestor.level < self.field.spec.detail) {
                ancestor = ancestor.parent();
                if (self.chunks.getPtr(ancestor.pack())) |chunk| {
                    try self.markVisible(chunk);
                    found = true;
                    break;
                }
            }
            if (found) continue;
            // Down: the built descendants it is replacing.
            var cached = self.chunks.valueIterator();
            while (cached.next()) |chunk| {
                if (key.contains(chunk.key)) try self.markVisible(chunk);
            }
        }
        // Evict what nobody needs, in key order (a fixed order of frees).
        var doomed: std.ArrayList(u64) = .empty;
        defer doomed.deinit(self.allocator);
        var wanted_set = std.AutoHashMapUnmanaged(u64, void).empty;
        defer wanted_set.deinit(self.allocator);
        for (self.wanted.items) |key| try wanted_set.put(self.allocator, key.pack(), {});
        var all = self.chunks.iterator();
        while (all.next()) |entry| {
            if (entry.value_ptr.visible or wanted_set.contains(entry.key_ptr.*)) continue;
            try doomed.append(self.allocator, entry.key_ptr.*);
        }
        std.mem.sort(u64, doomed.items, {}, std.sort.asc(u64));
        for (doomed.items) |packed_key| {
            if (self.chunks.fetchRemove(packed_key)) |removed| {
                var gone = removed.value;
                self.freeChunk(&gone);
            }
        }
        std.mem.sort(ChunkKey, self.visible.items, {}, ChunkKey.lessThan);
    }

    fn markVisible(self: *ChunkWorld, chunk: *Chunk) error{OutOfMemory}!void {
        if (chunk.visible) return;
        chunk.visible = true;
        try self.visible.append(self.allocator, chunk.key);
    }

    // ─── Editing ───────────────────────────────────────────────────────

    /// Append `edit` to the log and rebuild the cached chunks it reaches.
    pub fn edit(self: *ChunkWorld, change: Edit) error{ OutOfMemory, InvalidEdit, TooManyEdits }!EditResult {
        const started = self.now();
        try self.edits.append(change);
        var touched: std.ArrayList(ChunkKey) = .empty;
        defer touched.deinit(self.allocator);
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| {
            if (self.editTouches(change, chunk.key)) try touched.append(self.allocator, chunk.key);
        }
        std.mem.sort(ChunkKey, touched.items, {}, ChunkKey.lessThan);
        var built: usize = 0;
        while (built < touched.items.len) {
            const batch_len = @min(touched.items.len - built, @as(usize, self.options.threads));
            try self.buildBatch(touched.items[built..][0..batch_len]);
            built += batch_len;
        }
        // Pending chunks are built with the log as it now is.
        const ns: u64 = @intCast(@max(self.now() - started, 0));
        self.totals.edits = @intCast(self.edits.count());
        self.totals.last_edit_chunks = @intCast(touched.items.len);
        self.totals.last_edit_ns = ns;
        try self.finishUpdate();
        return .{ .chunks = @intCast(touched.items.len), .ns = ns };
    }

    /// Whether `change` can alter chunk `key`'s mesh: its reach meets the
    /// chunk's box grown by the apron. The same rule `buildChunk` filters
    /// the log with, so a remesh and a fresh build agree.
    pub fn editTouches(self: *const ChunkWorld, change: Edit, key: ChunkKey) bool {
        const box = self.chunkBox(key);
        const cell = self.cellSize(key.level);
        const grown = Box{
            .min = .{ box.min[0] - cell, box.min[1] - cell, box.min[2] - cell },
            .max = .{ box.max[0] + cell, box.max[1] + cell, box.max[2] + cell },
        };
        return change.bounds(self.editReach(key)).intersects(grown);
    }

    /// **Forget the edits past `count`** — a rollback to a save taken when
    /// the log was that long — and rebuild exactly the cached chunks those
    /// edits could reach, so the world is the one that save saw. Answers the
    /// chunks rebuilt; nothing when the log is no longer than `count`.
    pub fn truncateEdits(self: *ChunkWorld, count: usize) error{OutOfMemory}!u32 {
        const log_len = self.edits.count();
        if (count >= log_len) return 0;
        var touched: std.ArrayList(ChunkKey) = .empty;
        defer touched.deinit(self.allocator);
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| {
            for (self.edits.slice()[count..]) |dropped| {
                if (self.editTouches(dropped, chunk.key)) {
                    try touched.append(self.allocator, chunk.key);
                    break;
                }
            }
        }
        std.mem.sort(ChunkKey, touched.items, {}, ChunkKey.lessThan);
        self.edits.items.shrinkRetainingCapacity(count);
        var built: usize = 0;
        while (built < touched.items.len) {
            const batch_len = @min(touched.items.len - built, @as(usize, self.options.threads));
            try self.buildBatch(touched.items[built..][0..batch_len]);
            built += batch_len;
        }
        self.totals.edits = @intCast(self.edits.count());
        try self.finishUpdate();
        return @intCast(touched.items.len);
    }

    /// **A world as it was**, for whoever may have to take back what comes
    /// next (`ops/lua_take_back.zig`): how long its edit log was, and which
    /// build of each chunk stood.
    pub const Mark = struct {
        edits: usize,
        builds: []const Build,
        next_version: u32,

        const Build = struct { chunk: u64, version: u32 };

        pub fn deinit(self: *Mark, allocator: std.mem.Allocator) void {
            allocator.free(self.builds);
        }
    };

    /// Remember this world as it is. Free it with `Mark.deinit`.
    pub fn mark(self: *const ChunkWorld, allocator: std.mem.Allocator) error{OutOfMemory}!Mark {
        const builds = try allocator.alloc(Mark.Build, self.chunks.count());
        var chunks = self.chunks.iterator();
        for (builds) |*build| {
            const entry = chunks.next().?;
            build.* = .{ .chunk = entry.key_ptr.*, .version = entry.value_ptr.version };
        }
        return .{ .edits = self.edits.count(), .builds = builds, .next_version = self.next_version };
    }

    /// Back to `marked`: the edits made since are forgotten. A chunk that is
    /// again what it was has the version it had, so neither the renderer nor
    /// the physics world takes it for a new one.
    pub fn putBack(self: *ChunkWorld, marked: *const Mark) void {
        _ = self.truncateEdits(marked.edits) catch {
            // Without the memory to build them again now, the next update does.
            self.edits.items.shrinkRetainingCapacity(@min(marked.edits, self.edits.count()));
            self.totals.edits = @intCast(self.edits.count());
            self.dropAll();
        };
        for (marked.builds) |build| {
            const chunk = self.chunks.getPtr(build.chunk) orelse continue;
            chunk.version = build.version;
        }
        self.next_version = @max(self.next_version, marked.next_version);
    }

    /// Replace the log (a file read on open) and forget every built chunk,
    /// so the next update builds with it.
    pub fn resetEdits(self: *ChunkWorld, json: ?[]const u8) (edits_mod.ParseError)!void {
        if (json) |text| try self.edits.loadJson(text) else self.edits.clear();
        self.log_resets +%= 1;
        self.totals.edits = @intCast(self.edits.count());
        self.dropAll();
    }

    /// Forget the built chunks within `radius` of `center` (or every chunk
    /// with `center` null); they are pending again on the next update.
    /// Answers how many were dropped.
    pub fn regenerate(self: *ChunkWorld, center: ?[3]f32, radius: f32) error{OutOfMemory}!u32 {
        const where = center orelse {
            const count: u32 = @intCast(self.chunks.count());
            self.dropAll();
            return count;
        };
        var doomed: std.ArrayList(u64) = .empty;
        defer doomed.deinit(self.allocator);
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| {
            if (distanceToBox(where, self.chunkBox(chunk.key)) <= radius) try doomed.append(self.allocator, chunk.key.pack());
        }
        for (doomed.items) |packed_key| {
            if (self.chunks.fetchRemove(packed_key)) |removed| {
                var gone = removed.value;
                self.freeChunk(&gone);
            }
        }
        try self.queuePending();
        try self.finishUpdate();
        return @intCast(doomed.items.len);
    }

    /// Free what a chunk owns: its mesh and its scatter.
    fn freeChunk(self: *ChunkWorld, chunk: *Chunk) void {
        if (chunk.mesh) |*mesh| mesh.deinit();
        chunk.mesh = null;
        if (chunk.scatter.len > 0) self.allocator.free(chunk.scatter);
        chunk.scatter = &.{};
    }

    fn dropAll(self: *ChunkWorld) void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| self.freeChunk(chunk);
        self.chunks.clearRetainingCapacity();
        self.visible.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        for (self.wanted.items) |key| self.pending.append(self.allocator, key) catch break;
    }

    /// Nanoseconds on the options' clock, or 0 without one.
    fn now(self: *const ChunkWorld) i96 {
        const io = self.options.io orelse return 0;
        return std.Io.Timestamp.now(io, .awake).nanoseconds;
    }

    // ─── Reading ───────────────────────────────────────────────────────

    /// The chunks to draw this frame, in key order.
    pub fn visibleChunks(self: *const ChunkWorld) []const ChunkKey {
        return self.visible.items;
    }

    /// The leaves the last update wanted, in key order.
    pub fn wantedChunks(self: *const ChunkWorld) []const ChunkKey {
        return self.wanted.items;
    }

    /// A built chunk, or null.
    pub fn chunkAt(self: *const ChunkWorld, key: ChunkKey) ?*const Chunk {
        return self.chunks.getPtr(key.pack());
    }

    /// Hash of the wanted leaves' meshes, in key order. Equal after a
    /// `flush` for the same spec, graph, edits and camera anywhere.
    pub fn digest(self: *const ChunkWorld) u64 {
        var hasher: std.hash.Wyhash = .init(0xD16E_5700_0000_0027);
        for (self.wanted.items) |key| {
            const packed_key = key.pack();
            hasher.update(std.mem.asBytes(&packed_key));
            if (self.chunks.getPtr(packed_key)) |built| {
                const mesh_digest: u64 = if (built.mesh) |*mesh| mesh.digest() else 1;
                hasher.update(std.mem.asBytes(&mesh_digest));
                // A world with no scatter rules hashes exactly as before.
                if (built.scatter.len > 0) {
                    const scatter_digest = scatter_mod.digest(built.scatter);
                    hasher.update(std.mem.asBytes(&scatter_digest));
                }
            } else {
                hasher.update("pending");
            }
        }
        return hasher.final();
    }

    // ─── Structures ────────────────────────────────────────────────────

    /// Stand `set`'s structures on this world from its seed (`structures.zig`),
    /// replacing any placed before. `set` is borrowed: it must outlive the
    /// world or the next call.
    pub fn placeStructures(self: *ChunkWorld, set: *const wfc.TileSet) error{OutOfMemory}!void {
        const placed = try structures_mod.place(self.allocator, &self.field, set, self.field.spec.seed);
        if (self.structures) |*old| old.deinit();
        self.structures = placed;
        self.tileset = set;
    }

    /// Forget the structures (the component names no tile set any more).
    pub fn clearStructures(self: *ChunkWorld) void {
        if (self.structures) |*old| old.deinit();
        self.structures = null;
        self.tileset = null;
    }

    /// **The planet as one number**: the wanted chunks (meshes and scatter)
    /// and the structures. What the golden test pins natively and in the
    /// browser.
    pub fn worldDigest(self: *const ChunkWorld) u64 {
        var hasher: std.hash.Wyhash = .init(0xD16E_5700_0027_0002);
        const chunks = self.digest();
        hasher.update(std.mem.asBytes(&chunks));
        const placed: u64 = if (self.structures) |*structures| structures.digest() else 0;
        hasher.update(std.mem.asBytes(&placed));
        return hasher.final();
    }

    /// This frame's numbers.
    pub fn stats(self: *const ChunkWorld) Stats {
        var out = self.totals;
        out.wanted = @intCast(self.wanted.items.len);
        out.visible = @intCast(self.visible.items.len);
        out.cached = @intCast(self.chunks.count());
        out.pending = @intCast(self.pending.items.len);
        out.edits = @intCast(self.edits.count());
        out.per_level = @splat(0);
        out.triangles = 0;
        out.vertices = 0;
        out.scatter_instances = 0;
        if (self.structures) |*placed| {
            out.structures = @intCast(placed.sites.len);
            out.structure_pieces = @intCast(placed.pieces.len);
        }
        var empty: u32 = 0;
        var cached = self.chunks.valueIterator();
        while (cached.next()) |built| {
            if (built.mesh == null) empty += 1;
        }
        out.empty = empty;
        for (self.visible.items) |key| {
            out.per_level[key.level] += 1;
            if (self.chunks.getPtr(key.pack())) |built| {
                if (built.mesh) |*mesh| {
                    out.triangles += mesh.triangleCount();
                    out.vertices += mesh.vertices.len;
                }
                out.scatter_instances +|= @intCast(built.scatter.len);
            }
        }
        return out;
    }
};

/// Distance from a point to the nearest point of a box (0 inside).
pub fn distanceToBox(p: [3]f32, box: Box) f32 {
    var sum: f32 = 0;
    for (0..3) |axis| {
        const below = box.min[axis] - p[axis];
        const above = p[axis] - box.max[axis];
        const gap = @max(@max(below, above), 0);
        sum += gap * gap;
    }
    return @sqrt(sum);
}

test {
    _ = @import("chunk_world_tests.zig");
}
