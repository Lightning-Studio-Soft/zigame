//! **The chunk world** (docs/PROCGEN.md → "Streaming"): the one object behind
//! a `Planet` or `TerrainVolume` at run time — the field, the edit log, the
//! octree of chunks around the camera, the cache of meshes, the scheduler
//! that builds them, and the numbers `planet_stats` answers.
//!
//! **The octree.** A cube of `rootHalf` around the entity is split `detail`
//! times; level 0 is the finest. Each `update(camera)` walks it from the root:
//! a node the field says cannot hold a surface is dropped; a node the camera
//! is within `lod_distance` chunk sizes of splits (set into a height map from
//! farther off too, `splitReach`); the rest are the leaves this frame WANTS.
//! Leaves not yet built are queued nearest first and built within
//! `frame_budget_ms` (at least one a frame), so a walk from orbit to the ground
//! never stalls a frame on a whole shell of chunks. While a wanted leaf is not
//! built, the nearest built ancestor or the built descendants it replaces stand
//! in for it, so a split or a merge never opens a hole. A `seamless` world draws
//! one whole cover instead, its chunks joined where they meet (`chunk_join.zig`).
//!
//! **Determinism.** A chunk's mesh is a pure function of (spec, graph,
//! chunk key, the edits that touch it). The scheduler only decides WHEN a
//! chunk is built: a run of them goes on the job pool (`util/jobs.zig`), one
//! partition a chunk, and the caller stores the results in the order it asked
//! for them. `digest()` hashes the wanted leaves' meshes in key order: after a
//! `flush` it is the same number for the same camera on any machine and any
//! thread count.
//!
//! **Edits.** `edit` appends to the log and rebuilds exactly the cached chunks
//! whose box (apron included) the edit can reach; nothing else moves. A fresh
//! world replaying the log builds the same meshes.
const std = @import("std");
const builtin = @import("builtin");
const graph_mod = @import("graph.zig");
const field_mod = @import("field.zig");
const edits_mod = @import("edits.zig");
const EditSquares = @import("edit_squares.zig").EditSquares;
const mesher = @import("chunk_mesher.zig");
const scatter_mod = @import("scatter.zig");
const chunk_join = @import("chunk_join.zig");
const wfc = @import("wfc.zig");
const structures_mod = @import("structures.zig");
const height_tiles = @import("../terrain/height_tiles.zig");
const jobs = @import("../util/jobs.zig");
const blocking_io = @import("../util/blocking_io.zig");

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
    /// The job pool the chunks are built on, borrowed: whoever owns it keeps
    /// it alive as long as the world.
    pool: ?*jobs.Pool = null,
    /// Without a `pool`, the threads of one the world makes for itself (1 =
    /// the caller's). Clamped to 1 in a single-threaded build.
    threads: u8 = 1,
    /// Where the chunks and what building them takes come from: several
    /// threads at once with a pool, so one that allows that. Null is the
    /// world's own.
    chunk_allocator: ?std.mem.Allocator = null,
    /// How long one `update` may spend building chunks and joining those of a
    /// seamless world (it always does at least one when one is pending, and
    /// finishes those it has begun).
    frame_budget_ms: f32 = 8,
    /// Wanted leaves beyond this are not split further.
    max_chunks: u32 = 4096,
    /// The clock the budget and the stats are read on (`std.Io.Timestamp`
    /// at `.awake`, the one monotonic clock on this toolchain). Null: no
    /// timing at all, and an update builds exactly one batch and joins it.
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

    /// The key `pack` made the number of. Numbers and keys sort the same way.
    pub fn unpack(number: u64) ChunkKey {
        return .{ .level = @truncate(number >> 48), .x = @truncate(number >> 32), .y = @truncate(number >> 16), .z = @truncate(number) };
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
    /// Bumped by every build, so a renderer knows when to replace what it
    /// uploaded.
    version: u32,
    /// Set by `finishUpdate`: wanted this frame, or standing in for one.
    visible: bool = false,
    /// In a seamless world (`chunk_join.zig`): what the mesh joins its
    /// neighbours with, the mesh joined to those drawn now, what it was joined
    /// to (0 for none), and the number that changes with it.
    rim: ?mesher.Rim = null,
    joined: ?ChunkMesh = null,
    joined_as: u64 = 0,
    joined_version: u32 = 0,
    next: Next = .{},

    /// A chunk in the view to come (`chunk_join.Seams`): whether it is in it, what
    /// it is to be joined to there, and the last mesh that was joined for such a
    /// view, with what to.
    pub const Next = struct {
        visible: bool = false,
        as: u64 = 0,
        mesh: ?ChunkMesh = null,
        made_as: u64 = 0,

        pub fn clear(self: *Next) void {
            if (self.mesh) |*mesh| mesh.deinit();
            self.* = .{};
        }
    };

    /// What is drawn for the chunk, or null.
    pub fn drawn(self: *const Chunk) ?*const ChunkMesh {
        if (self.rim != null or self.joined_as != 0) return if (self.joined) |*mesh| mesh else null;
        return if (self.mesh) |*mesh| mesh else null;
    }

    /// Another number for every mesh `drawn` answers.
    pub fn drawnVersion(self: *const Chunk) u32 {
        return if (self.rim != null or self.joined_as != 0) self.joined_version else self.version;
    }
};

/// What `planet_stats` answers.
pub const Stats = struct {
    /// Leaves the last update wanted.
    wanted: u32 = 0,
    /// Chunks drawn: wanted and built, plus stand-ins.
    visible: u32 = 0,
    /// Chunks with a mesh in the cache (empty ones included).
    cached: u32 = 0,
    /// Wanted chunks not built yet, and in a seamless world those that are built
    /// and not joined yet for what is to be drawn next.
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
    /// Chunks rebuilt: how many are built, and of which level, is up to the clock and the
    /// camera, so no game reads it.
    chunks: u32,
    ns: u64,
};

/// **Where the ground was changed, the last times**: what grows or stands on it
/// looks here for what it has to do over, instead of at every edit there is.
pub const Changes = struct {
    /// How often it was changed in all.
    count: u64 = 0,
    boxes: [kept]Box = undefined,

    /// Places remembered.
    pub const kept = 32;
    pub const everywhere = Box{ .min = @splat(-std.math.inf(f32)), .max = @splat(std.math.inf(f32)) };

    fn note(self: *Changes, box: Box) void {
        self.boxes[@intCast(self.count % kept)] = box;
        self.count += 1;
    }

    /// The places changed since the count was `seen`, oldest first: everywhere,
    /// when that is longer ago than is remembered.
    pub fn since(self: *const Changes, seen: u64, out: *[kept]Box) []const Box {
        if (seen == self.count) return &.{};
        if (seen > self.count or self.count - seen > kept) {
            out[0] = everywhere;
            return out[0..1];
        }
        const places: usize = @intCast(self.count - seen);
        for (out[0..places], 0..) |*box, index| box.* = self.boxes[@intCast((seen + index) % kept)];
        return out[0..places];
    }
};

/// Finest chunks along each axis, from the first to the last of them.
const Span = struct {
    low: [3]u32,
    high: [3]u32,

    fn meets(self: Span, key: ChunkKey) bool {
        for ([3]u32{ key.x, key.y, key.z }, self.low, self.high) |place, low, high| {
            const first = place << @intCast(key.level);
            if (first > high or first + ((@as(u32, 1) << @intCast(key.level)) - 1) < low) return false;
        }
        return true;
    }

    fn lessThan(_: void, one: Span, other: Span) bool {
        for (one.low ++ one.high, other.low ++ other.high) |here, there| if (here != there) return here < there;
        return false;
    }
};

pub const ChunkWorld = struct {
    allocator: std.mem.Allocator,
    graph: *const Graph,
    field: Field,
    options: Options,
    /// The pool of a world that was given `threads` and no pool.
    own_pool: ?jobs.Pool = null,
    /// The ordered edit log; replaying it into a fresh world is this world.
    edits: EditLog,
    chunks: std.AutoHashMapUnmanaged(u64, Chunk) = .empty,
    wanted: std.ArrayList(ChunkKey) = .empty,
    pending: std.ArrayList(ChunkKey) = .empty,
    visible: std.ArrayList(ChunkKey) = .empty,
    camera: [3]f32 = .{ 0, 0, 0 },
    /// Where the ground is its finest however far the camera is (`keepFine`),
    /// in order, and those the walk of the octree is among.
    fine: std.ArrayList(Span) = .empty,
    fine_left: std.ArrayList(Span) = .empty,
    /// `wanted` and `pending` are what `camera` and `fine` ask for, so a camera
    /// that stands still walks no octree.
    settled: bool = false,
    /// Bumped whenever a chunk is built or dropped.
    revision: u64 = 0,
    changes: Changes = .{},
    /// How often `wanted` and `visible` were made again: the same number, the
    /// same list.
    choices: u64 = 0,
    settlings: u64 = 0,
    /// How often `wanted` came out another list than before.
    lists: u64 = 0,
    wanted_before: std.ArrayList(ChunkKey) = .empty,
    /// What a run of builds comes back in, kept between runs.
    results: std.ArrayList(Built) = .empty,
    /// How the chunks of a seamless world meet.
    seams: chunk_join.Seams = .{},
    /// Which edits are over a place, for a world set into a height map.
    edit_squares: EditSquares = .{},
    /// What is drawn of a seamless world is all of its land: while the first
    /// chunks are being built it is not.
    whole: bool = false,
    /// The octree's root: its low corner and its side.
    root_min: [3]f32,
    root_size: f32,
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
        const root_half = field.rootHalf();
        var threads = options.threads;
        if (builtin.single_threaded or threads == 0) threads = 1;
        var fixed = options;
        fixed.threads = threads;
        // A machine with no thread to give builds on the caller's.
        const own_pool: ?jobs.Pool = if (options.pool == null and threads > 1) jobs.Pool.init(allocator, options.io orelse blocking_io.io(), threads) catch null else null;
        var self = ChunkWorld{
            .allocator = allocator,
            .graph = graph,
            .field = field,
            .options = fixed,
            .own_pool = own_pool,
            .edits = EditLog.init(allocator),
            .root_min = if (field.spec.window) |window| window.base else @splat(-root_half),
            .root_size = if (field.spec.window) |window| window.rootSize() else root_half * 2,
        };
        if (field.spec.window) |window| self.edit_squares = .init(.{ window.base[0], window.base[2] }, @as(f32, @floatFromInt(window.opening.quads)) * window.step, self.editReach(0));
        return self;
    }

    pub fn deinit(self: *ChunkWorld) void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| self.freeChunk(chunk);
        if (self.structures) |*placed| placed.deinit();
        self.chunks.deinit(self.allocator);
        self.wanted.deinit(self.allocator);
        self.wanted_before.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.fine.deinit(self.allocator);
        self.fine_left.deinit(self.allocator);
        self.visible.deinit(self.allocator);
        self.results.deinit(self.allocator);
        self.seams.deinit(self.allocator);
        self.edit_squares.deinit(self.allocator);
        self.edits.deinit();
        if (self.own_pool) |*pool| pool.deinit();
        self.* = undefined;
    }

    pub fn currentSpec(self: *const ChunkWorld) Spec {
        return self.field.spec;
    }

    /// Draw the levels as one surface, or each chunk with its apron, from the next
    /// `update` on: the chunks are built again for it. The land, what was dug in it and
    /// the ground a body stands on are what they were. A world set into a height map is
    /// one surface always.
    pub fn setSeamless(self: *ChunkWorld, seamless: bool) void {
        if (self.field.spec.window != null or self.field.spec.seamless == seamless) return;
        self.field.spec.seamless = seamless;
        self.dropAll();
    }

    // ─── Geometry ──────────────────────────────────────────────────────

    /// The side of a chunk at `level`, metres.
    pub fn chunkSize(self: *const ChunkWorld, level: u8) f32 {
        const splits: u5 = @intCast(self.field.spec.detail - level);
        return self.root_size / @as(f32, @floatFromInt(@as(u32, 1) << splits));
    }

    /// A cell (voxel) of a chunk at `level`, metres.
    pub fn cellSize(self: *const ChunkWorld, level: u8) f32 {
        // To the last bit a part of a sample's step, or its corners miss them.
        if (self.field.spec.window) |window| return window.cell * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(level)));
        return self.chunkSize(level) / @as(f32, @floatFromInt(self.field.spec.resolution));
    }

    /// A chunk's box in the entity's local space.
    pub fn chunkBox(self: *const ChunkWorld, key: ChunkKey) Box {
        const size = self.chunkSize(key.level);
        const min = [3]f32{
            self.root_min[0] + @as(f32, @floatFromInt(key.x)) * size,
            self.root_min[1] + @as(f32, @floatFromInt(key.y)) * size,
            self.root_min[2] + @as(f32, @floatFromInt(key.z)) * size,
        };
        return .{ .min = min, .max = .{ min[0] + size, min[1] + size, min[2] + size } };
    }

    /// Whether the octree holds a point of local space: over a window, the
    /// window does.
    pub fn holds(self: *const ChunkWorld, p: [3]f32) bool {
        for (p, self.root_min) |at, low| if (!(at >= low and at <= low + self.root_size)) return false;
        return self.field.spec.window == null or self.field.covers(p);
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
        self.totals.builds_this_update = 0;
        const chosen = try self.choose(camera);
        if (self.field.spec.seamless) return self.updateSeamless();
        if (!chosen and self.pending.items.len == 0) return;
        try self.buildWithinBudget(self.now() + self.budget());
        try self.finishUpdate();
    }

    /// `update` for a seamless world, once its leaves are chosen: what is to be
    /// drawn has to be joined as well as built, and both are within the one budget.
    /// The view that is on its way has the first half of it, and what it leaves
    /// goes to the chunks the next one waits for.
    fn updateSeamless(self: *ChunkWorld) error{OutOfMemory}!void {
        const settlings = self.settlings;
        const started = self.now();
        const deadline: ?i96 = if (self.options.io == null) null else started + self.budget();
        if (self.seams.coming) {
            try self.seams.goOn(self, if (self.pending.items.len == 0) deadline else started + @divFloor(self.budget(), 2));
        }
        try self.buildWithinBudget(deadline);
        if (!self.seams.coming and self.seams.isBehind(self)) try self.seams.begin(self);
        if (self.seams.coming and (self.seams.stale.items.len == 0 or deadline == null or self.now() < deadline.?)) {
            try self.seams.goOn(self, deadline);
        }
        if (self.settlings != settlings) try self.evict();
    }

    /// The nanoseconds an update has.
    fn budget(self: *const ChunkWorld) i96 {
        return @intFromFloat(@max(self.options.frame_budget_ms, 0) * @as(f32, std.time.ns_per_ms));
    }

    /// Build every pending chunk now (a screenshot, a test, the CLI).
    pub fn flush(self: *ChunkWorld) error{OutOfMemory}!void {
        try self.build(self.pending.items, null);
        self.dequeueBuilt(self.pending.items.len);
        try self.finishUpdate();
    }

    /// Choose this frame's leaves around `camera` and build now exactly the
    /// pending ones within `radius` of it, whatever the budget says; the rest
    /// is left to that of the next `update`.
    pub fn updateNear(self: *ChunkWorld, camera: [3]f32, radius: f32) error{OutOfMemory}!void {
        const chosen = try self.choose(camera);
        // Nearest first, so the near ones are the head of the queue.
        const pending = self.pending.items;
        var near: usize = 0;
        while (near < pending.len and distanceToBox(camera, self.chunkBox(pending[near])) <= radius) near += 1;
        if (!chosen and near == 0) return;
        try self.build(pending[0..near], null);
        self.dequeueBuilt(near);
        // What a seamless world draws is up to the next `update`.
        if (!self.field.spec.seamless) return self.finishUpdate();
        try self.evict();
    }

    /// From now on the ground in `boxes` (local space) is the finest there is,
    /// however far the camera is: what a hand holds must not turn into a coarser
    /// rock because the view went away. Whole chunks at a time, so a place that
    /// moves a little asks for the same ones, in whatever order they are named.
    /// Answers whether they are others than before: the next `update` sees to it.
    pub fn keepFine(self: *ChunkWorld, boxes: []const Box) error{OutOfMemory}!bool {
        if (boxes.len == 0 and self.fine.items.len == 0) return false;
        const asked = &self.fine_left;
        asked.clearRetainingCapacity();
        for (boxes) |box| if (self.spanOf(box)) |span| try asked.append(self.allocator, span);
        std.mem.sort(Span, asked.items, {}, Span.lessThan);
        var kept: usize = 0;
        for (asked.items) |span| {
            if (kept > 0 and std.meta.eql(asked.items[kept - 1], span)) continue;
            asked.items[kept] = span;
            kept += 1;
        }
        asked.shrinkRetainingCapacity(kept);
        const same = asked.items.len == self.fine.items.len and for (asked.items, self.fine.items) |one, other| {
            if (!std.meta.eql(one, other)) break false;
        } else true;
        if (same) return false;
        std.mem.swap(std.ArrayList(Span), &self.fine, &self.fine_left);
        self.settled = false;
        return true;
    }

    /// The finest chunks a box is in; null when it is beside the world, or no box.
    fn spanOf(self: *const ChunkWorld, box: Box) ?Span {
        const size = self.chunkSize(0);
        const last: f32 = @floatFromInt((@as(u32, 1) << @intCast(self.field.spec.detail)) - 1);
        var span: Span = undefined;
        for (0..3) |axis| {
            const low = @floor((box.min[axis] - self.root_min[axis]) / size);
            const high = @floor((box.max[axis] - self.root_min[axis]) / size);
            // The negation refuses what is not a number.
            if (!(low <= last and high >= 0 and low <= high)) return null;
            span.low[axis] = @intFromFloat(@max(low, 0));
            span.high[axis] = @intFromFloat(@min(high, last));
        }
        return span;
    }

    /// The leaves `camera` wants and which of them are pending, walked only
    /// when it moved or the chunks changed. Answers whether it walked.
    fn choose(self: *ChunkWorld, camera: [3]f32) error{OutOfMemory}!bool {
        if (self.settled and std.meta.eql(camera, self.camera)) return false;
        self.camera = camera;
        self.settled = false;
        // Until it is whole again the list is no list.
        self.lists += 1;
        std.mem.swap(std.ArrayList(ChunkKey), &self.wanted, &self.wanted_before);
        // Without the memory for a whole one the list before it stands.
        errdefer std.mem.swap(std.ArrayList(ChunkKey), &self.wanted, &self.wanted_before);
        self.wanted.clearRetainingCapacity();
        self.fine_left.clearRetainingCapacity();
        try self.fine_left.appendSlice(self.allocator, self.fine.items);
        try self.select(self.rootKey(), self.fine_left.items);
        std.mem.sort(ChunkKey, self.wanted.items, {}, ChunkKey.lessThan);
        if (sameKeys(self.wanted.items, self.wanted_before.items)) self.lists -= 1;
        try self.queuePending();
        self.settled = true;
        self.choices += 1;
        return true;
    }

    /// Whether the chunk at `key` may hold any surface. A seamless world is
    /// surer of it, since a chunk left out is a hole its neighbours are joined
    /// to: by a cell on every side, and wherever an edit reaches.
    fn mayHoldSurface(self: *const ChunkWorld, key: ChunkKey, box: Box) bool {
        if (!self.field.spec.seamless) return self.field.boxMayHaveSurface(box.min, box.max);
        if (self.field.spec.window) |window| if (window.outside(key)) return false;
        const around = grownBy(box, self.cellSize(key.level));
        if (self.landMayCross(key, around)) return true;
        for (self.edits.slice()) |logged| {
            if (logged.bounds(0).intersects(around)) return true;
        }
        return false;
    }

    /// Whether the ground nobody has changed may be `around` the chunk at `key`.
    pub fn landMayCross(self: *const ChunkWorld, key: ChunkKey, around: Box) bool {
        const window = self.field.spec.window orelse return self.field.boxMayHaveSurface(around.min, around.max);
        const ground = window.rangeOf(key);
        return around.max[1] >= ground.low - self.graph.caveDepth() and around.min[1] <= ground.high;
    }

    /// Whether the last update wanted the leaf at `key`.
    pub fn wants(self: *const ChunkWorld, key: ChunkKey) bool {
        return std.sort.binarySearch(ChunkKey, self.wanted.items, key.pack(), struct {
            fn order(number: u64, item: ChunkKey) std.math.Order {
                return std.math.order(number, item.pack());
            }
        }.order) != null;
    }

    /// How near the camera has to be for a chunk `size` wide with cells of `cell` to
    /// split, metres.
    ///
    /// Set into a height map, one whose cells are wider than a sample splits as far out as
    /// the map around it is drawn in narrower quads than those (`terrain/height_tiles.zig`):
    /// where the map keeps the edge of a cliff, the volume in the middle of it does.
    pub fn splitReach(self: *const ChunkWorld, size: f32, cell: f32) f32 {
        const own = self.field.spec.lod_distance * size;
        const window = self.field.spec.window orelse return own;
        // Quads half as wide go on for `reach_quads` of their own.
        return if (cell > window.step * 1.001) @max(own, height_tiles.reach_quads * 0.5 * cell) else own;
    }

    /// The leaves of the node at `key`. `fine` is every place kept fine in its
    /// parent, and comes back in another order.
    fn select(self: *ChunkWorld, key: ChunkKey, fine: []Span) error{OutOfMemory}!void {
        const box = self.chunkBox(key);
        if (!self.mayHoldSurface(key, box)) return;
        const size = self.chunkSize(key.level);
        var count: usize = 0;
        for (fine) |*span| {
            if (!span.meets(key)) continue;
            std.mem.swap(Span, &fine[count], span);
            count += 1;
        }
        // One that is wider than its window is no chunk.
        const wide = if (self.field.spec.window) |window| key.level > window.across else false;
        // What is fine for the map's sake has half the room, or a square as wide as a
        // landscape would leave none for the ground right before the camera.
        const chosen = self.wanted.items.len;
        const reach = if (chosen < self.options.max_chunks / 2) self.splitReach(size, self.cellSize(key.level)) else self.field.spec.lod_distance * size;
        const split = key.level > 0 and (wide or
            (chosen < self.options.max_chunks and (count > 0 or distanceToBox(self.camera, box) < reach)));
        if (split) {
            for (0..8) |index| try self.select(key.child(@intCast(index)), fine[0..count]);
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
        std.mem.sort(ChunkKey, self.pending.items, NearestFirst{ .world = self, .camera = self.camera }, NearestFirst.lessThan);
    }

    /// Order: the distance of a chunk's box to a camera, then the key.
    pub const NearestFirst = struct {
        world: *const ChunkWorld,
        camera: [3]f32,

        pub fn lessThan(order: NearestFirst, a: ChunkKey, b: ChunkKey) bool {
            const da = distanceToBox(order.camera, order.world.chunkBox(a));
            const db = distanceToBox(order.camera, order.world.chunkBox(b));
            if (da != db) return da < db;
            return ChunkKey.lessThan({}, a, b);
        }
    };

    /// Build pending chunks until `deadline` has passed, one at the least. Without a
    /// clock there is none.
    fn buildWithinBudget(self: *ChunkWorld, deadline: ?i96) error{OutOfMemory}!void {
        const pending = self.pending.items;
        if (pending.len == 0) return;
        if (self.options.io == null) {
            // No clock: a chunk a thread, and the next frame takes the next.
            const count = @min(pending.len, self.threadCount());
            try self.build(pending[0..count], null);
            return self.dequeueBuilt(count);
        }
        var tried: usize = 0;
        while (tried < pending.len) {
            const count = @min(pending.len - tried, self.threadCount() * run_per_thread);
            try self.build(pending[tried..][0..count], deadline);
            tried += count;
            if (self.now() >= deadline.?) break;
        }
        self.dequeueBuilt(tried);
    }

    /// Chunks a thread is handed at once: enough that the threads seldom wait
    /// for the slowest, few enough that a budget is not spent handing them out.
    const run_per_thread: usize = 16;

    /// Take the chunks that are built now out of the first `count` pending.
    fn dequeueBuilt(self: *ChunkWorld, count: usize) void {
        const items = self.pending.items;
        var kept: usize = 0;
        for (items, 0..) |key, index| {
            if (index < count and self.chunks.contains(key.pack())) continue;
            items[kept] = key;
            kept += 1;
        }
        self.pending.shrinkRetainingCapacity(kept);
    }

    /// The pool the chunks are built on, or null for the caller's thread.
    pub fn poolOf(self: *ChunkWorld) ?*jobs.Pool {
        if (self.options.pool) |pool| return pool;
        return if (self.own_pool) |*pool| pool else null;
    }

    /// How many threads it builds and joins on.
    pub fn threadCount(self: *ChunkWorld) usize {
        return if (self.poolOf()) |pool| pool.threadCount() else 1;
    }

    /// Where a chunk's memory comes from.
    pub fn chunkAllocator(self: *const ChunkWorld) std.mem.Allocator {
        return self.options.chunk_allocator orelse self.allocator;
    }

    /// Build `keys` on the pool, a partition a chunk, and store what came out
    /// in the order given. Once `deadline` has passed no chunk is begun but the
    /// first, and those are left as they were.
    fn build(self: *ChunkWorld, keys: []const ChunkKey, deadline: ?i96) error{OutOfMemory}!void {
        if (keys.len == 0) return;
        try self.results.resize(self.allocator, keys.len);
        @memset(self.results.items, .{});
        var run = Run{ .world = self, .keys = keys, .results = self.results.items, .deadline = deadline };
        if (self.poolOf()) |pool| {
            pool.run(keys.len, @intCast(keys.len), &run, Run.partition);
        } else {
            run.partition(0, 0, keys.len);
        }
        var failed = false;
        for (keys, self.results.items) |key, *built| switch (built.state) {
            .left => {},
            .failed => failed = true,
            .built => self.store(key, built.*) catch {
                if (built.mesh) |*mesh| mesh.deinit();
                if (built.rim) |*rim| rim.deinit();
                if (built.scatter.len > 0) self.chunkAllocator().free(built.scatter);
                failed = true;
            },
        };
        if (failed) return error.OutOfMemory;
    }

    /// One run of chunk builds: a partition writes its own chunks' results.
    const Run = struct {
        world: *const ChunkWorld,
        keys: []const ChunkKey,
        results: []Built,
        deadline: ?i96,

        fn partition(self: *Run, _: u32, start: usize, end: usize) void {
            for (self.keys[start..end], self.results[start..end], start..) |key, *out, index| {
                if (index > 0) if (self.deadline) |deadline| if (self.world.now() >= deadline) return;
                out.* = self.world.buildChunk(key) catch .{ .state = .failed };
            }
        }
    };

    /// One chunk built, with what its two halves cost (read on the building
    /// thread, added to the totals by `store` on the caller's).
    const Built = struct {
        state: enum { left, failed, built } = .left,
        mesh: ?ChunkMesh = null,
        rim: ?mesher.Rim = null,
        scatter: []ScatterInstance = &.{},
        sample_ns: u64 = 0,
        mesh_ns: u64 = 0,
    };

    /// Sample and mesh one chunk, on any thread. Pure over (spec, graph, key,
    /// edits).
    fn buildChunk(self: *const ChunkWorld, key: ChunkKey) error{OutOfMemory}!Built {
        const allocator = self.chunkAllocator();
        const box = self.chunkBox(key);
        const cell = self.cellSize(key.level);
        const spec_now = self.field.spec;
        var touching = try self.editsTouching(key);
        defer touching.deinit(allocator);
        if (touching.items.len == 0 and self.surelyEmpty(key, box)) return .{ .state = .built };
        const resolution: i32 = @intCast(spec_now.resolution);
        const lattice = [3]i32{ @as(i32, key.x) * resolution, @as(i32, key.y) * resolution, @as(i32, key.z) * resolution };
        const started = self.now();
        const reading = self.readingFor(key.level, touching.items);
        var grid = try mesher.sampleGridAs(allocator, &self.field, touching.items, reading, self.latticeBase(), lattice, cell, spec_now.resolution);
        defer grid.deinit();
        const sampled = self.now();
        var rim: ?mesher.Rim = null;
        var mesh = if (spec_now.seamless) blk: {
            var kept: mesher.Rim = undefined;
            const made = try mesher.extractWith(allocator, &grid, &self.field, .{ .edits = touching.items, .reading = reading }, &kept);
            if (made != null) rim = kept;
            break :blk made;
        } else try mesher.extract(allocator, &grid, &self.field);
        errdefer if (rim) |*kept| kept.deinit();
        errdefer if (mesh) |*made| made.deinit();
        const scatter: []ScatterInstance = if (mesh) |*made| try scatter_mod.forChunk(allocator, made, self.graph, spec_now, key.level) else &.{};
        const meshed = self.now();
        return .{
            .state = .built,
            .mesh = mesh,
            .rim = rim,
            .scatter = scatter,
            .sample_ns = @intCast(@max(sampled - started, 0)),
            .mesh_ns = @intCast(@max(meshed - sampled, 0)),
        };
    }

    /// A finest chunk's surface, and what it is joined to those beside it with.
    pub const Ground = struct {
        mesh: ChunkMesh,
        rim: mesher.Rim,

        pub fn deinit(self: *Ground) void {
            self.mesh.deinit();
            self.rim.deinit();
        }
    };

    /// The surface of the finest chunk at `key` as a body stands on it, null where there
    /// is none (`chunk_join.solidOf`). What two of them share is one line in a world that
    /// is not `seamless` too: they read the density as its chunks do. From the density
    /// and the edits alone, whatever is built or drawn; on any thread while nobody
    /// changes the world. The caller's.
    pub fn groundOf(self: *const ChunkWorld, key: ChunkKey) error{OutOfMemory}!?Ground {
        std.debug.assert(key.level == 0);
        if (self.field.spec.window) |window| if (window.outside(key)) return null;
        const allocator = self.chunkAllocator();
        var touching = try self.editsTouching(key);
        defer touching.deinit(allocator);
        const cell = self.cellSize(0);
        if (touching.items.len == 0 and !self.landMayCross(key, grownBy(self.chunkBox(key), cell))) return null;
        const resolution: i32 = @intCast(self.field.spec.resolution);
        const lattice = [3]i32{ @as(i32, key.x) * resolution, @as(i32, key.y) * resolution, @as(i32, key.z) * resolution };
        const reading = self.sharedReading(0, touching.items);
        var grid = try mesher.sampleGridAs(allocator, &self.field, touching.items, reading, self.latticeBase(), lattice, cell, self.field.spec.resolution);
        defer grid.deinit();
        var rim: mesher.Rim = undefined;
        const mesh = try mesher.extractWith(allocator, &grid, &self.field, .{ .edits = touching.items, .reading = reading }, &rim) orelse return null;
        return .{ .mesh = mesh, .rim = rim };
    }

    /// How many finest chunks there are along each side of the land.
    pub fn finestAlong(self: *const ChunkWorld) [3]u32 {
        const along = @as(u32, 1) << @intCast(self.field.spec.detail);
        const window = self.field.spec.window orelse return @splat(along);
        return .{ window.columns(0), along, window.columns(0) };
    }

    /// How far outside its shape an edit can change a surface cell of a
    /// level: a cell's diagonal and a smooth's step, generously.
    pub fn editReach(self: *const ChunkWorld, level: u8) f32 {
        return 3 * self.cellSize(level);
    }

    /// The edits that can reach the chunk at `key`, its apron included.
    pub fn editsTouching(self: *const ChunkWorld, key: ChunkKey) error{OutOfMemory}!std.ArrayList(Edit) {
        const allocator = self.chunkAllocator();
        var touching: std.ArrayList(Edit) = .empty;
        errdefer touching.deinit(allocator);
        const reach = self.editReach(key.level);
        const grown = grownBy(self.chunkBox(key), self.cellSize(key.level));
        for (self.edits.slice()) |logged| {
            if (logged.bounds(reach).intersects(grown)) try touching.append(allocator, logged);
        }
        return touching;
    }

    /// How a chunk at `level` that `touching` reaches reads the density. In a
    /// seamless world a point is on the same side of the surface whichever
    /// level asks, and has one density for all that are as fine: a smooth reads
    /// its neighbours a finest cell away, and what it averages is never a bound.
    pub fn readingFor(self: *const ChunkWorld, level: u8, touching: []const Edit) field_mod.Reading {
        if (!self.field.spec.seamless) return .of(self.cellSize(level));
        return self.sharedReading(level, touching);
    }

    fn sharedReading(self: *const ChunkWorld, level: u8, touching: []const Edit) field_mod.Reading {
        const cell = self.cellSize(level);
        var reading = field_mod.Reading.of(cell);
        reading.step = self.cellSize(0);
        reading.limit = 2 * cell;
        for (touching) |logged| {
            if (logged.op == .smooth) reading.margin = 0;
        }
        return reading;
    }

    /// Where the lattice every chunk's corners are on begins.
    fn latticeBase(self: *const ChunkWorld) [3]f32 {
        return self.root_min;
    }

    /// The lattice of the chunks at `level`.
    pub fn latticeOf(self: *const ChunkWorld, level: u8) mesher.Lattice {
        return .{ .base = self.latticeBase(), .cell = self.cellSize(level) };
    }

    /// The density at the corner `index` of the lattice of `level`, bit for bit
    /// what a chunk there that the edits `touching` reach samples. On any
    /// thread.
    pub fn densityAt(self: *const ChunkWorld, level: u8, index: [3]i32, touching: []const Edit) f32 {
        const lattice = self.latticeOf(level);
        const point = [3]f32{ lattice.coordinate(0, index[0], 0), lattice.coordinate(1, index[1], 0), lattice.coordinate(2, index[2], 0) };
        return self.field.densityOver(point, touching, self.readingFor(level, touching), null);
    }

    /// Nine samples say the whole box is air or is rock deeper than any
    /// cave: no surface here, no grid to sample.
    fn surelyEmpty(self: *const ChunkWorld, key: ChunkKey, box: Box) bool {
        if (self.field.spec.window != null) return !self.mayHoldSurface(key, box);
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
        if (slot.found_existing) {
            self.freeChunk(slot.value_ptr);
            self.seams.giveUp();
        }
        slot.value_ptr.* = .{ .key = key, .mesh = built.mesh, .rim = built.rim, .scatter = built.scatter, .version = self.next_version };
        self.next_version +%= 1;
        self.revision += 1;
        self.totals.chunk_builds +|= 1;
        self.totals.builds_this_update +|= 1;
        self.totals.sample_ns +|= built.sample_ns;
        self.totals.mesh_ns +|= built.mesh_ns;
    }

    /// Settle what is visible, now: every wanted leaf that is built, and for one
    /// that is not, the nearest built ancestor or the built descendants;
    /// then drop what is neither wanted nor standing in.
    fn finishUpdate(self: *ChunkWorld) error{OutOfMemory}!void {
        if (self.field.spec.seamless) {
            if (self.seams.isBehind(self)) try self.seams.begin(self);
            if (!self.seams.coming) return;
            try self.seams.goOn(self, null);
            return self.evict();
        }
        self.settlings += 1;
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| chunk.visible = false;
        try self.standIn();
        try self.evict();
        std.mem.sort(ChunkKey, self.visible.items, {}, ChunkKey.lessThan);
    }

    /// Every wanted leaf that is built is visible, and for one that is not the
    /// nearest built ancestor or the built descendants.
    fn standIn(self: *ChunkWorld) error{OutOfMemory}!void {
        self.visible.clearRetainingCapacity();
        // The wanted leaves with nothing built over them to stand in.
        var bare: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer bare.deinit(self.allocator);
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
            if (!found) try bare.put(self.allocator, key.pack(), {});
        }
        // Down: the built descendants each of those is replacing.
        if (bare.count() > 0) {
            var cached = self.chunks.valueIterator();
            while (cached.next()) |chunk| {
                var over = chunk.key;
                while (over.level < self.field.spec.detail) {
                    over = over.parent();
                    if (!bare.contains(over.pack())) continue;
                    try self.markVisible(chunk);
                    break;
                }
            }
        }
    }

    /// Drop what nobody needs, in key order (a fixed order of frees).
    fn evict(self: *ChunkWorld) error{OutOfMemory}!void {
        var doomed: std.ArrayList(u64) = .empty;
        defer doomed.deinit(self.allocator);
        var wanted_set = std.AutoHashMapUnmanaged(u64, void).empty;
        defer wanted_set.deinit(self.allocator);
        for (self.wanted.items) |key| try wanted_set.put(self.allocator, key.pack(), {});
        var all = self.chunks.iterator();
        while (all.next()) |entry| {
            const chunk = entry.value_ptr;
            if (chunk.visible or chunk.next.visible or wanted_set.contains(entry.key_ptr.*)) continue;
            try doomed.append(self.allocator, entry.key_ptr.*);
        }
        std.mem.sort(u64, doomed.items, {}, std.sort.asc(u64));
        for (doomed.items) |packed_key| {
            if (self.chunks.fetchRemove(packed_key)) |removed| {
                var gone = removed.value;
                self.freeChunk(&gone);
            }
        }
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
        self.listEdits();
        self.changes.note(change.bounds(self.cellSize(0)));
        var touched: std.ArrayList(ChunkKey) = .empty;
        defer touched.deinit(self.allocator);
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| {
            if (self.editTouches(change, chunk.key)) try touched.append(self.allocator, chunk.key);
        }
        if (try self.chooseAgain()) for (self.pending.items) |key| {
            if (self.editTouches(change, key)) try touched.append(self.allocator, key);
        };
        std.mem.sort(ChunkKey, touched.items, {}, ChunkKey.lessThan);
        try self.build(touched.items, null);
        self.dequeueBuilt(self.pending.items.len);
        // Pending chunks are built with the log as it now is.
        const ns: u64 = @intCast(@max(self.now() - started, 0));
        self.totals.edits = @intCast(self.edits.count());
        self.totals.last_edit_chunks = @intCast(touched.items.len);
        self.totals.last_edit_ns = ns;
        try self.finishUpdate();
        return .{ .chunks = @intCast(touched.items.len), .ns = ns };
    }

    /// The log has more at its end than the squares know.
    fn listEdits(self: *ChunkWorld) void {
        if (self.field.spec.window != null) self.edit_squares.follow(self.allocator, self.edits.slice());
    }

    /// Whether the chunks of `other` are where these are, and as fine.
    pub fn sharesLattice(self: *const ChunkWorld, other: *const ChunkWorld) bool {
        return std.meta.eql(self.root_min, other.root_min) and std.meta.eql(self.finestAlong(), other.finestAlong()) and
            self.chunkSize(0) == other.chunkSize(0) and self.cellSize(0) == other.cellSize(0);
    }

    /// Whether `change` can alter chunk `key`'s mesh: its reach meets the
    /// chunk's box grown by the apron. The same rule `buildChunk` filters
    /// the log with, so a remesh and a fresh build agree.
    pub fn editTouches(self: *const ChunkWorld, change: Edit, key: ChunkKey) bool {
        return change.bounds(self.editReach(key.level)).intersects(grownBy(self.chunkBox(key), self.cellSize(key.level)));
    }

    /// The log of a seamless world changed, and which leaves it wants with it:
    /// an edit can make surface where there was none. Answers whether it walked.
    fn chooseAgain(self: *ChunkWorld) error{OutOfMemory}!bool {
        if (!self.field.spec.seamless or self.choices == 0) return false;
        self.settled = false;
        return self.choose(self.camera);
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
        for (self.edits.slice()[count..]) |dropped| self.changes.note(dropped.bounds(self.cellSize(0)));
        self.edit_squares.cut(self.edits.slice(), count);
        self.edits.items.shrinkRetainingCapacity(count);
        _ = try self.chooseAgain();
        try self.build(touched.items, null);
        self.dequeueBuilt(self.pending.items.len);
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
        for (builds) |*made| {
            const entry = chunks.next().?;
            made.* = .{ .chunk = entry.key_ptr.*, .version = entry.value_ptr.version };
        }
        return .{ .edits = self.edits.count(), .builds = builds, .next_version = self.next_version };
    }

    /// Back to `marked`: the edits made since are forgotten. A chunk that is
    /// again what it was has the version it had, so neither the renderer nor
    /// the physics world takes it for a new one.
    pub fn putBack(self: *ChunkWorld, marked: *const Mark) void {
        _ = self.truncateEdits(marked.edits) catch {
            // Without the memory to build them again now, the next update does.
            const left = @min(marked.edits, self.edits.count());
            self.edit_squares.cut(self.edits.slice(), left);
            self.edits.items.shrinkRetainingCapacity(left);
            self.changes.note(Changes.everywhere);
            self.totals.edits = @intCast(self.edits.count());
            self.dropAll();
        };
        for (marked.builds) |made| {
            const chunk = self.chunks.getPtr(made.chunk) orelse continue;
            chunk.version = made.version;
        }
        self.next_version = @max(self.next_version, marked.next_version);
    }

    /// Replace the log (a file read on open) and forget every built chunk,
    /// so the next update builds with it.
    pub fn resetEdits(self: *ChunkWorld, json: ?[]const u8) (edits_mod.ParseError)!void {
        self.edit_squares.clear();
        if (json) |text| try self.edits.loadJson(text) else self.edits.clear();
        self.log_resets +%= 1;
        self.listEdits();
        self.changes.note(Changes.everywhere);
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
        self.revision += 1;
        self.seams.giveUp();
        try self.queuePending();
        try self.finishUpdate();
        return @intCast(doomed.items.len);
    }

    /// Free what a chunk owns: its mesh and its scatter.
    fn freeChunk(self: *ChunkWorld, chunk: *Chunk) void {
        if (chunk.mesh) |*mesh| mesh.deinit();
        chunk.mesh = null;
        if (chunk.rim) |*rim| rim.deinit();
        chunk.rim = null;
        if (chunk.joined) |*mesh| mesh.deinit();
        chunk.joined = null;
        chunk.next.clear();
        if (chunk.scatter.len > 0) self.chunkAllocator().free(chunk.scatter);
        chunk.scatter = &.{};
    }

    fn dropAll(self: *ChunkWorld) void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| self.freeChunk(chunk);
        self.chunks.clearRetainingCapacity();
        self.visible.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        for (self.wanted.items) |key| self.pending.append(self.allocator, key) catch break;
        self.settled = false;
        self.revision += 1;
        self.seams.giveUp();
        self.whole = false;
    }

    /// Nanoseconds on the options' clock, or 0 without one.
    pub fn now(self: *const ChunkWorld) i96 {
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
        out.pending = @intCast(self.pending.items.len + if (self.field.spec.seamless) self.seams.left(self) else 0);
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
                if (built.drawn()) |mesh| {
                    out.triangles += mesh.triangleCount();
                    out.vertices += mesh.vertices.len;
                }
                out.scatter_instances +|= @intCast(built.scatter.len);
            }
        }
        return out;
    }
};

fn sameKeys(a: []const ChunkKey, b: []const ChunkKey) bool {
    if (a.len != b.len) return false;
    for (a, b) |one, other| if (!one.eql(other)) return false;
    return true;
}

/// `box` with `margin` more on every side.
fn grownBy(box: Box, margin: f32) Box {
    return .{
        .min = .{ box.min[0] - margin, box.min[1] - margin, box.min[2] - margin },
        .max = .{ box.max[0] + margin, box.max[1] + margin, box.max[2] + margin },
    };
}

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
