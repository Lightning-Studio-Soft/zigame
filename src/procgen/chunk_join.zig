//! **Where detail levels meet** (docs/PROCGEN.md → "Where detail levels meet"):
//! what a `seamless` world draws of its chunks, so that a coarse one and a fine
//! one join like two halves of one mesh.
//!
//! **One cover, no overlap** (`Seams.settle`). The chunks drawn are leaves of one
//! octree: together they are the whole land, and no two share any of it. A leaf
//! the camera wants takes its place when everything that must change with it is
//! built, and all the view it belongs to is joined. Until then what was drawn
//! there stays.
//!
//! **One line across a face** (`Samples`). Two levels put the same ground at two
//! heights, a little apart, so it crosses the face between them along two lines.
//! There the finer chunk reads what the coarser one has: between that one's own
//! corners, what they say in between. Both then cross the face along one line,
//! and the last row of the finer one's cells takes up the difference.
//!
//! **One quad an edge** (`join`). The mesher makes a quad around every lattice
//! edge the surface crosses, between the vertices of the four cells there. A
//! chunk draws those between its own cells. An edge on its faces is the finest
//! chunk's around it, the one with the lowest key of several as fine: across to
//! a chunk as fine, the quad's far corners are in the chunk's own apron, which
//! is the same samples and so the same vertices bit for bit; across to a coarser
//! one, they are that chunk's vertices. So every edge of a triangle is another's
//! too, and every vertex has one normal: no crack, no overlap, no band. And all
//! of it is wound one way (`chunk_mesher.closedQuad`): no hole.
//!
//! Joining an octree's cells around its smallest edges is dual contouring's
//! (Ju, Losasso, Schaefer and Warren, 2002); the vertices are a surface net's.
//!
//! **To the map's own line** (`Joiner.toMap`). A window in a height map ends at
//! faces of chunks, and nothing but the map's ground crosses them. There the
//! cells against the face are joined to the map's samples along it, every one of
//! them whatever the level: the same points, edge for edge, as the landscape
//! ends on around the window.
//!
//! **What a game stands on is none of this** (`solidOf`). What is drawn is what a
//! camera wants and what the clock let be built. What carries a body is the finest
//! chunks joined to each other, each made from the density and the edits alone, in a
//! world that is not `seamless` too. Right before a camera the two are the same mesh, but
//! for the flat ground of a cave (`chunk_thin.zig`).
const std = @import("std");
const mesher = @import("chunk_mesher.zig");
const chunk_thin = @import("chunk_thin.zig");
const chunk_world = @import("chunk_world.zig");
const field_mod = @import("field.zig");

const edits_mod = @import("edits.zig");
const jobs = @import("../util/jobs.zig");
const terrain_window = @import("terrain_window.zig");
const height_tiles = @import("../terrain/height_tiles.zig");
const opening_mod = @import("../terrain/opening.zig");

const Window = terrain_window.Window;
const Allocator = std.mem.Allocator;
const Edit = edits_mod.Edit;
const ChunkWorld = chunk_world.ChunkWorld;
const ChunkKey = chunk_world.ChunkKey;
const Chunk = chunk_world.Chunk;
const ChunkMesh = mesher.ChunkMesh;
const Box = edits_mod.Box;
const Error = error{OutOfMemory};

/// What is on one side of a chunk.
pub const Neighbour = union(enum) {
    /// A chunk as fine as this one, or this one itself.
    same,
    /// Finer ones, and the edges there are theirs.
    finer,
    /// Nothing: past the root, or still to be built.
    none,
    /// The height map that the world is a window in.
    map,
    coarser: Far,
};

/// A coarser chunk on a side of one.
pub const Far = struct {
    key: ChunkKey,
    /// Null when it is not built.
    chunk: ?*const Chunk,
    /// One coarser still is so near that it has a say about what the two share.
    eased: bool = false,
};

/// What is all around a chunk, by `chunk_mesher.sideOf`.
pub const Around = [mesher.side_count]Neighbour;

/// Chunks that cover the land, and the nodes of the octree they are in, by packed
/// key.
const Tree = std.HashMapUnmanaged(u64, enum { leaf, over }, PackedKeys, std.hash_map.default_max_load_percentage);

/// A chunk's neighbours are looked up by the hundred, and a packed key is a number
/// as good as any once it is spread over all 64 bits.
const PackedKeys = struct {
    pub fn hash(_: PackedKeys, key: u64) u64 {
        const spread = key *% 0x9E37_79B9_7F4A_7C15;
        return spread ^ (spread >> 32);
    }

    pub fn eql(_: PackedKeys, one: u64, other: u64) bool {
        return one == other;
    }
};

/// Put `key` in `tree`, and every node over it.
fn plant(allocator: Allocator, tree: *Tree, key: ChunkKey, detail: u8) Error!void {
    try tree.put(allocator, key.pack(), .leaf);
    var over = key;
    while (over.level < detail) {
        over = over.parent();
        const slot = try tree.getOrPut(allocator, over.pack());
        if (slot.found_existing) return;
        slot.value_ptr.* = .over;
    }
}

/// **Chunks that are the whole land together, and no two of them share any**:
/// each is joined to those around it in the cover and to no other. Read on any
/// thread while nobody changes the world.
pub const Cover = struct {
    world: *const ChunkWorld,
    tree: *const Tree,

    /// One chunk's place in the cover.
    pub const Place = struct {
        around: Around,
        /// What the join of it is made from: another number, another mesh to
        /// make. 0 when there is nothing of it.
        signature: u64,
    };

    /// What is around `chunk`, and what a join of it reads: the chunk itself,
    /// whose the quads on each side are, and the coarser chunks (`coarserNear`).
    pub fn placeOf(self: Cover, chunk: *const Chunk) Place {
        var around = self.aroundOf(chunk);
        var whose: [mesher.side_count]u8 = undefined;
        for (&around, &whose, 0..) |*neighbour, *side_is, side| side_is.* = switch (neighbour.*) {
            .finer, .map => 0,
            .none => 1,
            .same => @intFromBool(side > mesher.own_side),
            .coarser => 2,
        };
        var hasher: std.hash.Wyhash = .init(chunk.version);
        hasher.update(&whose);
        if (!isBesideCoarser(&around)) return .{ .around = around, .signature = if (chunk.rim == null) 0 else hasher.final() | 1 };
        // On every side: where a border moves the surface along by a cell, it may
        // come to a side that it is not near by the chunk's own corners.
        const coarser = self.coarserNear(chunk.key, chunk.key);
        for (&coarser, 0..) |*beside, side| {
            if (beside.* != .coarser or isAgain(&coarser, side)) continue;
            const far = &beside.coarser;
            hashFar(&hasher, far);
            const eased = self.hashCoarser(&hasher, far.key, chunk.key);
            for (&around) |*neighbour| {
                if (neighbour.* == .coarser and neighbour.coarser.key.eql(far.key)) neighbour.coarser.eased = eased;
            }
        }
        return .{ .around = around, .signature = hasher.final() | 1 };
    }

    fn hashFar(hasher: *std.hash.Wyhash, far: *const Far) void {
        hasher.update(std.mem.asBytes(&[2]u64{ far.key.pack(), if (far.chunk) |there| there.version else 0 }));
    }

    /// Hash the chunks coarser than the one at `key`, around it and near `reader`,
    /// and those around them. Answers whether there is any.
    fn hashCoarser(self: Cover, hasher: *std.hash.Wyhash, key: ChunkKey, reader: ChunkKey) bool {
        const coarser = self.coarserNear(key, reader);
        var any = false;
        for (&coarser, 0..) |*beside, side| {
            if (beside.* != .coarser or isAgain(&coarser, side)) continue;
            any = true;
            hashFar(hasher, &beside.coarser);
            _ = self.hashCoarser(hasher, beside.coarser.key, reader);
        }
        return any;
    }

    /// The chunks around the one at `key` that are coarser than it, by its sides,
    /// of those that may have a say about what `reader` shares with its neighbours.
    ///
    /// What is at a corner is up to the coarsest chunk there, which reads its own
    /// corners round about, and those may be on one coarser still. Each step is half
    /// as long as the next at the most, so all of them together are less than a cell
    /// of the last: one that is further than its own cell from `reader` has no say.
    fn coarserNear(self: Cover, key: ChunkKey, reader: ChunkKey) Around {
        const detail = self.world.field.spec.detail;
        const resolution: i64 = self.world.field.spec.resolution;
        // In the finest chunks, from the first to past the last of each.
        const wide = @as(i64, 1) << @intCast(key.level);
        const reader_wide = @as(i64, 1) << @intCast(reader.level);
        const at = [3]i64{ key.x, key.y, key.z };
        const reader_at = [3]i64{ reader.x, reader.y, reader.z };
        var around: Around = @splat(.same);
        for (&around, 0..) |*neighbour, side| {
            if (side == mesher.own_side) continue;
            var gap: i64 = 0;
            for (at, reader_at, [3]usize{ side / 9, side / 3 % 3, side % 3 }) |place, reader_place, way| {
                const low = (place + @as(i64, @intCast(way)) - 1) * wide;
                const reader_low = reader_place * reader_wide;
                gap = @max(gap, low - (reader_low + reader_wide), reader_low - (low + wide));
            }
            var from = key.level + 1;
            while (from <= detail and (@as(i64, 1) << @intCast(from)) < gap * resolution) from += 1;
            if (from > detail) continue;
            const found = self.neighbourOf(key, side, from);
            if (found == .coarser) neighbour.* = found;
        }
        return around;
    }

    /// The signatures of the chunks at `keys`, 0 for one that is not built, on
    /// `pool` or the caller's thread.
    pub fn signaturesOf(self: Cover, pool: ?*jobs.Pool, keys: []const ChunkKey, out: []u64) void {
        var looking = Looking{ .cover = self, .keys = keys, .out = out };
        if (pool) |several| {
            several.run(keys.len, @intCast((keys.len + 63) / 64), &looking, Looking.partition);
        } else looking.partition(0, 0, keys.len);
    }

    const Looking = struct {
        cover: Cover,
        keys: []const ChunkKey,
        out: []u64,

        fn partition(self: *Looking, _: u32, start: usize, end: usize) void {
            for (self.keys[start..end], self.out[start..end]) |key, *out| {
                out.* = if (self.cover.world.chunkAt(key)) |chunk| self.cover.placeOf(chunk).signature else 0;
            }
        }
    };

    fn has(self: Cover, key: ChunkKey) bool {
        return self.tree.get(key.pack()) == .leaf;
    }

    /// What is around `chunk`: on the sides its surface comes near. Between the
    /// corners of a coarser chunk the surface moves over, to such a side and no
    /// other: as long as its cells end where the chunk does. The cells of a wide one
    /// may not, and beside one of those every side is looked at.
    fn aroundOf(self: Cover, chunk: *const Chunk) Around {
        const near: u32 = if (chunk.rim) |*rim| rim.sides else 0;
        const wide = chunk.key.level + @as(u8, @ctz(self.world.field.spec.resolution)) + 1;
        var around: Around = @splat(.same);
        var beside_wide = false;
        for (&around, 0..) |*neighbour, side| {
            if (side == mesher.own_side) continue;
            if (near & (@as(u32, 1) << @intCast(side)) != 0) {
                neighbour.* = self.neighbourOf(chunk.key, side, chunk.key.level);
                if (neighbour.* == .coarser and neighbour.coarser.key.level >= wide) beside_wide = true;
            } else if (!beside_wide and wide <= self.world.field.spec.detail) {
                beside_wide = self.neighbourOf(chunk.key, side, wide) == .coarser;
            }
        }
        if (beside_wide) for (&around, 0..) |*neighbour, side| {
            if (side != mesher.own_side) neighbour.* = self.neighbourOf(chunk.key, side, chunk.key.level);
        };
        return around;
    }

    /// What is on one side of the chunk at `key`, looking at chunks of `from`
    /// levels and up.
    fn neighbourOf(self: Cover, key: ChunkKey, side: usize, from: u8) Neighbour {
        const detail = self.world.field.spec.detail;
        const at = besideOf(key, side);
        if (pastEnd(self.world, key.level, at)) |end| return end;
        var over = ChunkKey{ .level = key.level, .x = @intCast(at[0]), .y = @intCast(at[1]), .z = @intCast(at[2]) };
        if (from == key.level) if (self.tree.get(over.pack())) |node| switch (node) {
            .leaf => return .same,
            .over => return .finer,
        };
        while (over.level < detail) {
            over = over.parent();
            if (over.level < from) continue;
            if (self.has(over)) return .{ .coarser = .{ .key = over, .chunk = self.world.chunkAt(over) } };
        }
        return .none;
    }
};

/// Where the chunk on one side of `key` is among those of its level.
fn besideOf(key: ChunkKey, side: usize) [3]i32 {
    return .{
        @as(i32, key.x) + @as(i32, @intCast(side / 9)) - 1,
        @as(i32, key.y) + @as(i32, @intCast(side / 3 % 3)) - 1,
        @as(i32, key.z) + @as(i32, @intCast(side % 3)) - 1,
    };
}

/// What is there when it is past the end of the land; null inside it.
fn pastEnd(world: *const ChunkWorld, level: u8, at: [3]i32) ?Neighbour {
    if (world.field.spec.window) |window| {
        const columns: i32 = @intCast(window.columns(level));
        if (at[0] < 0 or at[0] >= columns or at[2] < 0 or at[2] >= columns) return .map;
    }
    const across = @as(i32, 1) << @intCast(world.field.spec.detail - level);
    for (at) |coordinate| if (coordinate < 0 or coordinate >= across) return .none;
    return null;
}

fn isBesideCoarser(around: *const Around) bool {
    for (around) |*neighbour| {
        if (neighbour.* == .coarser) return true;
    }
    return false;
}

/// Whether the coarser chunk on `side` is on one before it too: a wide one is on
/// several.
fn isAgain(around: *const Around, side: usize) bool {
    const key = around[side].coarser.key;
    for (around[0..side]) |*before| {
        if (before.* == .coarser and before.coarser.key.eql(key)) return true;
    }
    return false;
}

/// What a seamless world keeps to draw its chunks.
///
/// **What it draws changes all at once.** The chunks of the view to come are joined
/// to one another first, over as many frames as that takes (`begin`, `goOn`), and
/// until then the view before is drawn, whole.
pub const Seams = struct {
    /// The leaves the last camera wanted, and which list of them it is of.
    wanted_tree: Tree = .empty,
    wanted_list: u64 = std.math.maxInt(u64),
    /// The chunks drawn.
    drawn_tree: Tree = .empty,
    /// The view to come, in key order, whether it is all of the land, and which
    /// leaves and builds of the world it was settled from. It is on its way while
    /// `coming`.
    next: std.ArrayList(ChunkKey) = .empty,
    next_tree: Tree = .empty,
    next_whole: bool = false,
    next_of: ?[2]u64 = null,
    coming: bool = false,
    /// Its chunks that are still to join, and what each of its chunks is joined to.
    stale: std.ArrayList(Stale) = .empty,
    signatures: std.ArrayList(u64) = .empty,
    /// Joins made since the start.
    joins: u64 = 0,
    /// The wanted leaves that are not built, and what was drawn in each.
    bare: std.AutoHashMapUnmanaged(u64, void) = .empty,
    before: std.ArrayList(Before) = .empty,

    const Before = struct {
        leaf: u64,
        key: ChunkKey,

        fn lessThan(_: void, a: Before, b: Before) bool {
            if (a.leaf != b.leaf) return a.leaf < b.leaf;
            return ChunkKey.lessThan({}, a.key, b.key);
        }

        fn order(leaf: u64, item: Before) std.math.Order {
            return std.math.order(leaf, item.leaf);
        }
    };

    const Stale = struct {
        key: ChunkKey,
        signature: u64,
        state: enum { left, made, failed } = .left,
        mesh: ?ChunkMesh = null,
    };

    /// Chunks a thread is handed at once.
    const run_per_thread: usize = 8;

    pub fn deinit(self: *Seams, allocator: Allocator) void {
        self.wanted_tree.deinit(allocator);
        self.drawn_tree.deinit(allocator);
        self.next.deinit(allocator);
        self.next_tree.deinit(allocator);
        self.bare.deinit(allocator);
        self.before.deinit(allocator);
        self.stale.deinit(allocator);
        self.signatures.deinit(allocator);
        self.* = undefined;
    }

    /// What is drawn.
    pub fn drawn(self: *const Seams, world: *const ChunkWorld) Cover {
        return .{ .world = world, .tree = &self.drawn_tree };
    }

    /// The leaves the last camera wanted, built or not.
    pub fn wanted(self: *Seams, world: *const ChunkWorld) Error!Cover {
        if (self.wanted_list != world.lists) {
            self.wanted_tree.clearRetainingCapacity();
            for (world.wanted.items) |key| try plant(world.allocator, &self.wanted_tree, key, world.field.spec.detail);
            self.wanted_list = world.lists;
        }
        return .{ .world = world, .tree = &self.wanted_tree };
    }

    /// The view to come.
    fn coverOfNext(self: *const Seams, world: *const ChunkWorld) Cover {
        return .{ .world = world, .tree = &self.next_tree };
    }

    // ─── Which chunks are drawn next ───────────────────────────────────

    /// Whether the world wants other leaves or has other chunks than when a view
    /// was last settled.
    pub fn isBehind(self: *const Seams, world: *const ChunkWorld) bool {
        const seen = self.next_of orelse return true;
        return seen[0] != world.lists or seen[1] != world.revision;
    }

    /// How many chunks what is drawn waits for though they are built, as far as is
    /// known: one at the least until it is up to date.
    pub fn left(self: *const Seams, world: *const ChunkWorld) usize {
        if (self.coming) return @max(self.stale.items.len, 1);
        return @intFromBool(self.isBehind(world));
    }

    /// Settle what is to be drawn next, and which chunks have to be joined for it.
    /// A view that was on its way is given up; what was joined for it serves this
    /// one where it fits.
    pub fn begin(self: *Seams, world: *ChunkWorld) Error!void {
        const allocator = world.allocator;
        self.coming = false;
        self.next_whole = try self.settle(world);
        try self.signatures.resize(allocator, self.next.items.len);
        self.coverOfNext(world).signaturesOf(world.poolOf(), self.next.items, self.signatures.items);
        self.stale.clearRetainingCapacity();
        for (self.next.items, self.signatures.items) |key, signature| {
            const chunk = world.chunks.getPtr(key.pack()).?;
            chunk.next.as = signature;
            if (signature == 0 or signature == chunk.joined_as or signature == chunk.next.made_as) continue;
            try self.stale.append(allocator, .{ .key = key, .signature = signature });
        }
        self.next_of = .{ world.lists, world.revision };
        self.coming = true;
    }

    /// The view on its way is given up: chunks of it are gone or others.
    pub fn giveUp(self: *Seams) void {
        self.coming = false;
        self.next_of = null;
    }

    /// Settle `next`: the wanted leaves that are built and, where one is not, what
    /// covers its place whole: what is drawn in it, or the nearest node over it that
    /// is built, with nothing drawn inside that. Answers whether that is all of the
    /// land.
    fn settle(self: *Seams, world: *ChunkWorld) Error!bool {
        const allocator = world.allocator;
        _ = try self.wanted(world);
        self.bare.clearRetainingCapacity();
        for (world.wanted.items) |key| {
            if (!world.chunks.contains(key.pack())) try self.bare.put(allocator, key.pack(), {});
        }
        self.before.clearRetainingCapacity();
        if (self.bare.count() > 0) {
            for (world.visible.items) |key| {
                if (!world.chunks.contains(key.pack())) continue;
                var over = key;
                while (over.level < world.field.spec.detail) {
                    over = over.parent();
                    if (!self.bare.contains(over.pack())) continue;
                    try self.before.append(allocator, .{ .leaf = over.pack(), .key = key });
                    break;
                }
            }
            std.mem.sort(Before, self.before.items, {}, Before.lessThan);
        }
        for (self.next.items) |key| {
            if (world.chunks.getPtr(key.pack())) |chunk| chunk.next.visible = false;
        }
        self.next.clearRetainingCapacity();
        const whole = try self.coverNode(world, world.rootKey());
        std.mem.sort(ChunkKey, self.next.items, {}, ChunkKey.lessThan);
        self.next_tree.clearRetainingCapacity();
        for (self.next.items) |key| {
            world.chunks.getPtr(key.pack()).?.next.visible = true;
            try plant(allocator, &self.next_tree, key, world.field.spec.detail);
        }
        return whole;
    }

    /// Cover `node`, and answer whether all of it is.
    fn coverNode(self: *Seams, world: *ChunkWorld, node: ChunkKey) Error!bool {
        const allocator = world.allocator;
        const number = node.pack();
        const start = self.next.items.len;
        const wanted_node = self.wanted_tree.get(number);
        if (wanted_node == .over) {
            var whole = true;
            for (0..8) |index| {
                if (!try self.coverNode(world, node.child(@intCast(index)))) whole = false;
            }
            if (whole) return true;
            if (!world.chunks.contains(number)) return false;
            self.next.shrinkRetainingCapacity(start);
            try self.next.append(allocator, node);
            return true;
        }
        if (self.bare.contains(number)) {
            const found = std.sort.equalRange(Before, self.before.items, number, Before.order);
            for (self.before.items[found[0]..found[1]]) |item| try self.next.append(allocator, item.key);
            return found[0] != found[1];
        }
        // A wanted leaf that is built, or land with no surface.
        if (wanted_node == .leaf) try self.next.append(allocator, node);
        return true;
    }

    // ─── Joining them ──────────────────────────────────────────────────

    /// Join chunks of the view to come until `deadline` has passed, one at the
    /// least, or all of them without one, on the world's pool, a partition a chunk.
    /// Once none is left that view is what is drawn.
    pub fn goOn(self: *Seams, world: *ChunkWorld, deadline: ?i96) Error!void {
        while (self.stale.items.len > 0) {
            const count = if (deadline == null) self.stale.items.len else @min(self.stale.items.len, world.threadCount() * run_per_thread);
            try self.joinLast(world, count, deadline);
            if (deadline) |until| if (world.now() >= until) break;
        }
        if (self.stale.items.len == 0) self.show(world);
    }

    /// Join the last `count` of those to join. Past `deadline` none is begun but
    /// the first, and those stay on the list.
    fn joinLast(self: *Seams, world: *ChunkWorld, count: usize, deadline: ?i96) Error!void {
        const first = self.stale.items.len - count;
        const items = self.stale.items[first..];
        var run = Run{ .cover = self.coverOfNext(world), .items = items, .deadline = deadline };
        if (world.poolOf()) |pool| {
            pool.run(count, @intCast(count), &run, Run.partition);
        } else run.partition(0, 0, count);
        var kept = first;
        var failed = false;
        for (items) |item| {
            if (item.state == .made) {
                const chunk = world.chunks.getPtr(item.key.pack()).?;
                if (chunk.next.mesh) |*old| old.deinit();
                chunk.next.mesh = item.mesh;
                chunk.next.made_as = item.signature;
                self.joins += 1;
                continue;
            }
            failed = failed or item.state == .failed;
            self.stale.items[kept] = item;
            self.stale.items[kept].state = .left;
            kept += 1;
        }
        self.stale.shrinkRetainingCapacity(kept);
        if (failed) return error.OutOfMemory;
    }

    const Run = struct {
        cover: Cover,
        items: []Stale,
        deadline: ?i96,

        fn partition(self: *Run, _: u32, start: usize, end: usize) void {
            const world = self.cover.world;
            for (self.items[start..end], start..) |*item, index| {
                if (index > 0) if (self.deadline) |deadline| if (world.now() >= deadline) return;
                const chunk = world.chunkAt(item.key).?;
                item.mesh = join(self.cover, chunk, &self.cover.placeOf(chunk).around) catch {
                    item.state = .failed;
                    continue;
                };
                item.state = .made;
            }
        }
    };

    /// Draw the view that was on its way: every chunk of it is joined.
    fn show(self: *Seams, world: *ChunkWorld) void {
        for (world.visible.items) |key| {
            if (world.chunks.getPtr(key.pack())) |chunk| chunk.visible = false;
        }
        std.mem.swap(std.ArrayList(ChunkKey), &world.visible, &self.next);
        std.mem.swap(Tree, &self.drawn_tree, &self.next_tree);
        for (world.visible.items) |key| {
            const chunk = world.chunks.getPtr(key.pack()).?;
            chunk.visible = true;
            if (chunk.joined_as != chunk.next.as) {
                if (chunk.joined) |*old| old.deinit();
                chunk.joined = null;
                chunk.joined_as = chunk.next.as;
                if (chunk.joined_as != 0) {
                    std.debug.assert(chunk.next.made_as == chunk.joined_as);
                    std.mem.swap(?ChunkMesh, &chunk.joined, &chunk.next.mesh);
                    chunk.joined_version = world.next_version;
                    world.next_version +%= 1;
                }
            }
            chunk.next.clear();
        }
        self.coming = false;
        world.whole = self.next_whole;
        world.settlings += 1;
    }
};

/// A corner of a level's lattice, or the cell from it up: the same number for
/// every chunk of the world.
const Corner = struct { level: u8, index: [3]i32 };

/// Something kept for each of some corners.
fn CornerMap(comptime Value: type) type {
    return std.HashMapUnmanaged(Corner, Value, struct {
        pub fn hash(_: @This(), corner: Corner) u64 {
            const index: [3]u32 = @bitCast(corner.index);
            const first = (@as(u64, index[0]) << 32 | index[1]) *% 0x9E37_79B9_7F4A_7C15;
            const both = (first ^ (first >> 32) ^ (@as(u64, index[2]) << 8 | corner.level)) *% 0xD6E8_FEB8_6659_FD93;
            return both ^ (both >> 32);
        }

        pub fn eql(_: @This(), one: Corner, other: Corner) bool {
            return one.level == other.level and one.index[0] == other.index[0] and one.index[1] == other.index[1] and one.index[2] == other.index[2];
        }
    }, std.hash_map.default_max_load_percentage);
}

/// What the surface is made from around a chunk, at the corners of any level.
const Samples = struct {
    world: *const ChunkWorld,
    tree: *const Tree,
    allocator: Allocator,
    /// What was asked before.
    known: CornerMap(f32) = .empty,
    /// The edits that reach a chunk, for those asked about.
    touching: std.AutoHashMapUnmanaged(u64, std.ArrayList(Edit)) = .empty,

    fn deinit(self: *Samples) void {
        self.known.deinit(self.allocator);
        var lists = self.touching.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        self.touching.deinit(self.allocator);
    }

    /// The density at `corner` for the chunks of its level: on the face of a
    /// coarser chunk of the cover, what is between that one's own corners.
    fn at(self: *Samples, corner: Corner) Error!f32 {
        if (self.known.get(corner)) |value| return value;
        const over = self.coarsestAt(corner);
        const value = if (over == corner.level) try self.sampled(corner) else try self.between(corner, over);
        try self.known.put(self.allocator, corner, value);
        return value;
    }

    fn between(self: *Samples, corner: Corner, level: u8) Error!f32 {
        const shift: u5 = @intCast(level - corner.level);
        const mask = (@as(i32, 1) << shift) - 1;
        const part = 1.0 / @as(f32, @floatFromInt(mask + 1));
        var sum: f32 = 0;
        for (0..8) |pick| {
            var weight: f32 = 1;
            var index: [3]i32 = undefined;
            for (0..3) |axis| {
                const high: i32 = @intCast(pick >> @intCast(axis) & 1);
                const along = @as(f32, @floatFromInt(corner.index[axis] & mask)) * part;
                weight *= if (high == 1) along else 1 - along;
                index[axis] = (corner.index[axis] >> shift) + high;
            }
            if (weight > 0) sum += weight * try self.at(.{ .level = level, .index = index });
        }
        return sum;
    }

    /// The density itself, as a chunk of the corner's level samples it.
    fn sampled(self: *Samples, corner: Corner) Error!f32 {
        return self.world.densityAt(corner.level, corner.index, try self.editsAt(corner));
    }

    /// The edits that reach the chunk of the corner's level that the corner is in.
    fn editsAt(self: *Samples, corner: Corner) Error![]const Edit {
        const world = self.world;
        const resolution: i32 = @intCast(world.field.spec.resolution);
        const last = (@as(i32, 1) << @intCast(world.field.spec.detail - corner.level)) - 1;
        var place: [3]u16 = undefined;
        for (corner.index, &place) |along, *chunk| chunk.* = @intCast(std.math.clamp(@divFloor(along, resolution), 0, last));
        const key = ChunkKey{ .level = corner.level, .x = place[0], .y = place[1], .z = place[2] };
        const slot = try self.touching.getOrPut(self.allocator, key.pack());
        if (!slot.found_existing) {
            errdefer _ = self.touching.remove(key.pack());
            slot.value_ptr.* = try world.editsTouching(key);
        }
        return slot.value_ptr.items;
    }

    /// The level of the coarsest chunk of the cover that `corner` is in or on,
    /// or its own.
    fn coarsestAt(self: *const Samples, corner: Corner) u8 {
        const world = self.world;
        const resolution: i32 = @intCast(world.field.spec.resolution);
        const detail = world.field.spec.detail;
        var coarsest = corner.level;
        // The cells of the finest level around it, one a chunk.
        octants: for (0..8) |octant| {
            var cell: [3]i32 = undefined;
            for (&cell, corner.index, 0..) |*along, index, axis| {
                along.* = index << @intCast(corner.level);
                if (octant >> @intCast(axis) & 1 == 0) continue;
                if (@mod(along.*, resolution) != 0) continue :octants;
                along.* -= 1;
            }
            // From there up: a chunk that is no wider than those already found, or
            // one that holds such chunks, ends it.
            var level = coarsest;
            while (level <= detail) : (level += 1) {
                const side = resolution << @intCast(level);
                const last = (@as(i32, 1) << @intCast(detail - level)) - 1;
                var place: [3]u16 = undefined;
                for (cell, &place) |along, *chunk| {
                    const number = @divFloor(along, side);
                    if (number < 0 or number > last) continue :octants;
                    chunk.* = @intCast(number);
                }
                const key = ChunkKey{ .level = level, .x = place[0], .y = place[1], .z = place[2] };
                const node = self.tree.get(key.pack()) orelse continue;
                if (node == .leaf) coarsest = level;
                break;
            }
        }
        return coarsest;
    }
};

const no_vertex: u32 = std.math.maxInt(u32);
/// Most corners along a face of a chunk, and one before them.
const most_corners: usize = 32 + 2;

/// A joined mesh as it is put together. Cells and corners are the grid's, as
/// the mesher counts them: 0 is the apron's.
const Joiner = struct {
    world: *const ChunkWorld,
    allocator: Allocator,
    chunk: *const Chunk,
    around: *const Around,
    /// The sides with a coarser chunk, a bit each.
    coarse: u32,
    levels: [27]u8,
    resolution: u32,
    samples: Samples,
    /// Where each of the chunk's own vertices went.
    moved: []u32,
    /// Where the others did, by cell.
    made: CornerMap(u32) = .empty,
    vertices: std.ArrayList(mesher.Vertex) = .empty,
    biomes: std.ArrayList(u8) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,
    /// Those under the map around a window, and those further than a quad under.
    lip: std.ArrayList([3]u32) = .empty,
    fringe: std.ArrayList([3]u32) = .empty,

    fn deinit(self: *Joiner) void {
        self.samples.deinit();
        self.made.deinit(self.allocator);
        self.vertices.deinit(self.allocator);
        self.biomes.deinit(self.allocator);
        self.triangles.deinit(self.allocator);
        self.lip.deinit(self.allocator);
        self.fringe.deinit(self.allocator);
        self.allocator.free(self.moved);
    }

    fn add(self: *Joiner, vertex: mesher.Vertex, biome: u8) Error!u32 {
        const index: u32 = @intCast(self.vertices.items.len);
        try self.vertices.append(self.allocator, vertex);
        try self.biomes.append(self.allocator, biome);
        return index;
    }

    /// One of the chunk's own vertices, its apron's among them.
    fn own(self: *Joiner, vertex: u32) Error!u32 {
        const slot = &self.moved[vertex];
        if (slot.* == no_vertex) {
            const mesh = &self.chunk.mesh.?;
            slot.* = try self.add(mesh.vertices[vertex], mesh.biomes[vertex]);
        }
        return slot.*;
    }

    /// The world's number of the grid's corner or cell `at` of `chunk`.
    fn globalOf(self: *const Joiner, chunk: *const Chunk, at: [3]u32) [3]i32 {
        const resolution: i32 = @intCast(self.resolution);
        return .{
            @as(i32, chunk.key.x) * resolution - 1 + @as(i32, @intCast(at[0])),
            @as(i32, chunk.key.y) * resolution - 1 + @as(i32, @intCast(at[1])),
            @as(i32, chunk.key.z) * resolution - 1 + @as(i32, @intCast(at[2])),
        };
    }

    /// The vertex of the cell `at` of `chunk`'s grid, drawn on a face of a
    /// chunk that is coarser than it: where the surface is between what is at
    /// its corners now. It looks the way the ground does, not the way of the
    /// step to the coarser chunk, so no light tells where one begins.
    fn eased(self: *Joiner, chunk: *const Chunk, at: [3]u32) Error!?u32 {
        const cell = Corner{ .level = chunk.key.level, .index = self.globalOf(chunk, at) };
        if (self.made.get(cell)) |vertex| return vertex;
        var corners: [8]f32 = undefined;
        for (mesher.corner_offsets, &corners) |offset, *value| {
            value.* = try self.samples.at(.{ .level = cell.level, .index = .{ cell.index[0] + @as(i32, @intCast(offset[0])), cell.index[1] + @as(i32, @intCast(offset[1])), cell.index[2] + @as(i32, @intCast(offset[2])) } });
        }
        const lattice = self.world.latticeOf(cell.level);
        var vertex = mesher.crossingVertex(lattice, cell.index, &corners) orelse return null;
        const kept = keptOf(chunk, at);
        const windowed = self.world.field.spec.window != null;
        if (kept == null or windowed) for (mesher.corner_offsets, &corners) |offset, *value| {
            value.* = try self.samples.sampled(.{ .level = cell.level, .index = .{ cell.index[0] + @as(i32, @intCast(offset[0])), cell.index[1] + @as(i32, @intCast(offset[1])), cell.index[2] + @as(i32, @intCast(offset[2])) } });
        };
        const normal = if (kept) |found| [3]f32{ found.nx, found.ny, found.nz } else mesher.normalOf(&corners);
        vertex.nx = normal[0];
        vertex.ny = normal[1];
        vertex.nz = normal[2];
        const index = try self.add(vertex, 0);
        const edits: []const Edit = if (windowed) try self.samples.editsAt(cell) else &.{};
        const changed = mesher.Changed{ .edits = edits, .reading = self.world.readingFor(cell.level, edits) };
        self.biomes.items[index] = mesher.settle(&self.world.field, lattice, cell.index, &corners, changed, &self.vertices.items[index]);
        try self.made.put(self.allocator, cell, index);
        return index;
    }

    /// The vertex of a coarser chunk for the cell of its that the cell `at` of
    /// the grid is in.
    fn across(self: *Joiner, beside: Far, at: [3]u32) Error!?u32 {
        const far = beside.chunk.?;
        const shift: u5 = @intCast(far.key.level - self.chunk.key.level);
        const first = self.globalOf(far, .{ 0, 0, 0 });
        var cell: [3]u32 = undefined;
        for (self.globalOf(self.chunk, at), first, &cell) |along, start, *index| index.* = @intCast((along >> shift) - start);
        if (beside.eased and self.touchesCoarser(far, cell)) return self.eased(far, cell);
        const number = Corner{ .level = far.key.level, .index = self.globalOf(far, cell) };
        if (self.made.get(number)) |vertex| return vertex;
        const rim = if (far.rim) |*kept| kept else return null;
        const vertex = rim.vertexOf(cell) orelse return null;
        const index = try self.add(far.mesh.?.vertices[vertex], far.mesh.?.biomes[vertex]);
        try self.made.put(self.allocator, number, index);
        return index;
    }

    /// Whether a corner of the cell `at` of `chunk`'s grid is on a chunk that
    /// is coarser than it.
    fn touchesCoarser(self: *const Joiner, chunk: *const Chunk, at: [3]u32) bool {
        const cell = self.globalOf(chunk, at);
        for (mesher.corner_offsets) |offset| {
            const corner = Corner{ .level = chunk.key.level, .index = .{ cell[0] + @as(i32, @intCast(offset[0])), cell[1] + @as(i32, @intCast(offset[1])), cell[2] + @as(i32, @intCast(offset[2])) } };
            if (self.samples.coarsestAt(corner) > chunk.key.level) return true;
        }
        return false;
    }

    /// The level of the coarsest chunk that the grid's corner `at` is on, or the
    /// chunk's own.
    inline fn levelAt(self: *const Joiner, at: [3]u32) u8 {
        var spot: usize = 0;
        for (at) |along| spot = spot * 3 + @as(usize, @intFromBool(along > 1)) + @intFromBool(along > self.resolution);
        return self.levels[spot];
    }

    /// `levels` for the chunk: a corner is on its low face, between or on the
    /// high one, along each axis.
    fn levelsOf(chunk: *const Chunk, around: *const Around, coarse: u32, resolution: u32) [27]u8 {
        var levels: [27]u8 = @splat(chunk.key.level);
        if (coarse == 0) return levels;
        const places = [3]u32{ 1, 2, resolution + 1 };
        for (&levels, 0..) |*level, spot| {
            var sides = mesher.sidesOfCorner(.{ places[spot / 9], places[spot / 3 % 3], places[spot % 3] }, resolution) & coarse;
            while (sides != 0) : (sides &= sides - 1) level.* = @max(level.*, around[@ctz(sides)].coarser.key.level);
        }
        return levels;
    }

    /// Whether the chunk found the grid's corner `at` in rock.
    fn sampledRock(self: *Joiner, at: [3]u32) Error!bool {
        if (self.chunk.rim) |*rim| {
            const side = self.resolution + 3;
            return rim.rock.isSet((@as(usize, at[2]) * side + at[1]) * side + at[0]);
        }
        // With no surface in it, all of it is as its first corner.
        return try self.samples.sampled(.{ .level = self.chunk.key.level, .index = self.globalOf(self.chunk, .{ 1, 1, 1 }) }) < 0;
    }

    /// Whether the grid's corner `at`, on a chunk of `level`, is in rock.
    fn rock(self: *Joiner, at: [3]u32, level: u8) Error!bool {
        if (level == self.chunk.key.level) return self.sampledRock(at);
        if (try self.rockAllRound(at, level)) |all| return all;
        return try self.samples.at(.{ .level = self.chunk.key.level, .index = self.globalOf(self.chunk, at) }) < 0;
    }

    /// What the corners of `level` around the grid's corner `at` all are, rock
    /// or not: then what is between them is too. Null when they differ, or when
    /// the chunk does not have them.
    fn rockAllRound(self: *Joiner, at: [3]u32, level: u8) Error!?bool {
        const wide = @as(i32, 1) << @intCast(level - self.chunk.key.level);
        const global = self.globalOf(self.chunk, at);
        var low: [3]i32 = undefined;
        var high: [3]i32 = undefined;
        for (global, at, &low, &high) |number, here, *from, *to| {
            const past = number & (wide - 1);
            from.* = @as(i32, @intCast(here)) - past;
            to.* = if (past == 0) from.* else from.* + wide;
            if (from.* < 1 or to.* > self.resolution + 1) return null;
        }
        var all: ?bool = null;
        for (0..8) |pick| {
            var corner: [3]u32 = undefined;
            for (&corner, low, high, 0..) |*along, from, to, axis| along.* = @intCast(if (pick >> @intCast(axis) & 1 == 1) to else from);
            if (self.levelAt(corner) != level) return null;
            const found = try self.sampledRock(corner);
            if (all) |before| {
                if (before != found) return null;
            } else all = found;
        }
        return all;
    }

    /// The quad around the edge from the grid's corner `at` along `axis`, when
    /// it is the chunk's. `corners` are the cells' vertices as the mesher found
    /// them, if it did.
    fn quad(self: *Joiner, axis: u8, at: [3]u32, solid_low: bool, corners: ?[4]u32) Error!void {
        const cells = mesher.quadCells(axis, at);
        var sides: [4]usize = undefined;
        for (cells, &sides) |cell, *side| {
            side.* = mesher.sideOf(cell, self.resolution);
            if (side.* == mesher.own_side) continue;
            switch (self.around[side.*]) {
                .finer, .map => return,
                .same => if (side.* < mesher.own_side) return,
                .none, .coarser => {},
            }
        }
        // Two cells in one coarse cell are one corner.
        var ring: [4]u32 = undefined;
        var count: usize = 0;
        for (cells, sides, 0..) |cell, side, corner| {
            const vertex = switch (self.around[side]) {
                .coarser => |far| try self.across(far, cell),
                else => if (mesher.sidesOfCell(cell, self.resolution) & self.coarse != 0)
                    try self.eased(self.chunk, cell)
                else
                    try self.own(corners.?[corner]),
            } orelse return;
            if (count > 0 and ring[count - 1] == vertex) continue;
            ring[count] = vertex;
            count += 1;
        }
        if (count > 1 and ring[count - 1] == ring[0]) count -= 1;
        if (count < 3) return;
        if (count == 4) {
            try self.triangles.appendSlice(self.allocator, &mesher.closedQuad(self.vertices.items, ring, solid_low));
        } else try self.triangles.append(self.allocator, mesher.wound(ring[0..3].*, solid_low));
    }

    /// The quads around the chunk's edges that have an end on a coarser chunk.
    fn onCoarser(self: *Joiner) Error!void {
        const own_level = self.chunk.key.level;
        const last = self.resolution + 1;
        var rocks: [most_corners]std.StaticBitSet(most_corners) = undefined;
        var seen: [3][2]bool = @splat(@splat(false));
        for (0..6) |face| {
            if (!self.faceIsCoarse(face)) continue;
            const out = face / 2;
            const ways = [2]usize{ (out + 1) % 3, (out + 2) % 3 };
            var at: [3]u32 = undefined;
            at[out] = self.planeOf(face);
            // Every corner of the face is asked for once.
            for (1..last + 1) |u| for (1..last + 1) |v| {
                at[ways[0]] = @intCast(u);
                at[ways[1]] = @intCast(v);
                rocks[u].setValue(v, try self.rock(at, self.levelAt(at)));
            };
            defer seen[out][face % 2] = true;
            for (1..last + 1) |u| {
                for (1..last + 1) |v| {
                    at[ways[0]] = @intCast(u);
                    at[ways[1]] = @intCast(v);
                    if (self.levelAt(at) == own_level) continue;
                    // A corner on two such faces is the first one's.
                    const before = for (ways) |axis| {
                        if ((at[axis] == 1 and seen[axis][0]) or (at[axis] == last and seen[axis][1])) break true;
                    } else false;
                    if (before) continue;
                    const here = rocks[u].isSet(v);
                    for (0..3) |axis| {
                        if (at[axis] < last) {
                            var ahead = at;
                            ahead[axis] += 1;
                            const there = if (axis == out)
                                try self.rock(ahead, self.levelAt(ahead))
                            else if (axis == ways[0]) rocks[u + 1].isSet(v) else rocks[u].isSet(v + 1);
                            if (there != here) try self.quad(@intCast(axis), at, here, null);
                        }
                        if (at[axis] > 1) {
                            var behind = at;
                            behind[axis] -= 1;
                            // With both ends on one it is the other corner's.
                            if (self.levelAt(behind) != own_level) continue;
                            if (try self.sampledRock(behind) != here) try self.quad(@intCast(axis), behind, !here, null);
                        }
                    }
                }
            }
        }
    }

    fn planeOf(self: *const Joiner, face: usize) u32 {
        return if (face % 2 == 0) 1 else self.resolution + 1;
    }

    // ─── A window's faces ──────────────────────────────────────────────

    /// End the ground on the map's own line at every face of the window that
    /// the chunk is against.
    fn toMap(self: *Joiner, window: *const Window) Error!void {
        const key = self.chunk.key;
        const last = window.columns(key.level) - 1;
        for ([2]usize{ 0, 2 }, [2]u16{ key.x, key.z }) |axis, place| {
            if (place == 0) try self.alongFace(window, .{ .axis = axis, .far = false });
            if (place == last) try self.alongFace(window, .{ .axis = axis, .far = true });
        }
    }

    /// A face of the window: across X or Z, at the low end or the far one.
    const Side = struct {
        axis: usize,
        far: bool,

        /// The other way across the ground: what the face's line runs along.
        fn along(self: Side) usize {
            return 2 - self.axis;
        }

        /// Whether the window is on the left of who walks that way.
        fn leftward(self: Side) bool {
            return (self.axis == 0) != self.far;
        }
    };

    /// The ground crosses the face's lattice as a height map does: once in every
    /// column. So of a cell against it that the line passes, one edge is where it
    /// comes in and one where it leaves, and each has a sample of the map nearest
    /// to it (`sampleAt`). From the first sample to the second the cell's vertex
    /// is joined to every one between them; and where the line goes from one cell
    /// into the next, both their vertices are to that edge's.
    fn alongFace(self: *Joiner, window: *const Window, side: Side) Error!void {
        const last = self.resolution + 1;
        const along = side.along();
        var rocks: [most_corners]std.StaticBitSet(most_corners) = @splat(.empty);
        var here: [3]u32 = undefined;
        here[side.axis] = if (side.far) last else 1;
        for (1..last + 1) |up| for (1..last + 1) |place| {
            here[1] = @intCast(up);
            here[along] = @intCast(place);
            if (try self.rock(here, self.levelAt(here))) rocks[up].set(place);
        };
        for (1..last + 1) |up| for (1..last + 1) |place| {
            here[1] = @intCast(up);
            here[along] = @intCast(place);
            const solid = rocks[up].isSet(place);
            const upright = up < last and rocks[up + 1].isSet(place) != solid;
            const level = place < last and rocks[up].isSet(place + 1) != solid;
            if (upright) {
                const sample = try self.sampleAt(window, side, here, true);
                try self.betweenCells(window, side, sample, self.cellAt(side, up, place - 1), self.cellAt(side, up, place));
            }
            if (level) {
                const sample = try self.sampleAt(window, side, here, false);
                const lower = self.cellAt(side, up - 1, place);
                const upper = self.cellAt(side, up, place);
                // Out of rock the ground sinks through the edge.
                if (solid) try self.betweenCells(window, side, sample, upper, lower) else try self.betweenCells(window, side, sample, lower, upper);
            }
            if (up == last or place == last) continue;
            const above = rocks[up + 1].isSet(place);
            const ahead = rocks[up].isSet(place + 1);
            const beyond = rocks[up + 1].isSet(place + 1);
            if (solid == above and solid == ahead and solid == beyond) continue;
            var over = here;
            over[1] += 1;
            var next = here;
            next[along] += 1;
            const from = if (solid != above) try self.sampleAt(window, side, here, true) else try self.sampleAt(window, side, if (solid) over else here, false);
            const to = if (ahead != beyond) try self.sampleAt(window, side, next, true) else try self.sampleAt(window, side, if (ahead) over else here, false);
            if (from >= to) continue;
            const vertex = try self.vertexIn(self.cellAt(side, up, place)) orelse continue;
            var sample = from;
            while (sample < to) : (sample += 1) {
                const first = try self.onMap(window, side, sample, 0);
                const second = try self.onMap(window, side, sample + 1, 0);
                try self.triangles.append(self.allocator, if (side.leftward()) .{ first, second, vertex } else .{ second, first, vertex });
                try self.under(window, side, sample, first, second);
            }
        };
    }

    /// The cell against the face that a corner of it is the first of.
    fn cellAt(self: *const Joiner, side: Side, up: usize, place: usize) [3]u32 {
        var cell: [3]u32 = undefined;
        cell[side.axis] = if (side.far) self.resolution else 1;
        cell[1] = @intCast(up);
        cell[side.along()] = @intCast(place);
        return cell;
    }

    /// Join the vertices of two cells against the face to the sample that the
    /// line passes from one into the other at, when the edge there is the
    /// chunk's as in `quad`.
    fn betweenCells(self: *Joiner, window: *const Window, side: Side, sample: i32, before: [3]u32, after: [3]u32) Error!void {
        for ([2][3]u32{ before, after }) |cell| {
            const at = mesher.sideOf(cell, self.resolution);
            if (at == mesher.own_side) continue;
            switch (self.around[at]) {
                .finer, .map => return,
                .same => if (at < mesher.own_side) return,
                .none, .coarser => {},
            }
        }
        const first = try self.vertexIn(before) orelse return;
        const second = try self.vertexIn(after) orelse return;
        // One coarse cell is on both sides of an edge inside it.
        if (first == second) return;
        const point = try self.onMap(window, side, sample, 0);
        try self.triangles.append(self.allocator, if (side.leftward()) .{ point, second, first } else .{ point, first, second });
    }

    /// The vertex the join gives the grid's cell `cell`, whoever's it is.
    fn vertexIn(self: *Joiner, cell: [3]u32) Error!?u32 {
        switch (self.around[mesher.sideOf(cell, self.resolution)]) {
            .coarser => |far| return self.across(far, cell),
            else => {},
        }
        if (mesher.sidesOfCell(cell, self.resolution) & self.coarse != 0) return self.eased(self.chunk, cell);
        const rim = if (self.chunk.rim) |*kept| kept else return null;
        return try self.own(rim.vertexOf(cell) orelse return null);
    }

    /// The sample along a face nearest to where the ground crosses the lattice
    /// edge from the grid's corner `at`, up or along, counted from the window's
    /// first. An edge that is part of a coarser chunk's is crossed where that
    /// one says, to the last bit, or the two would leave a sample between them.
    fn sampleAt(self: *Joiner, window: *const Window, side: Side, at: [3]u32, upright: bool) Error!i32 {
        const along = side.along();
        const own_level = self.chunk.key.level;
        const here = self.globalOf(self.chunk, at);
        if (upright) {
            const half = (@as(i32, 1) << window.split) >> 1;
            return ((here[along] << @intCast(own_level)) + half) >> window.split;
        }
        var ahead = at;
        ahead[along] += 1;
        const level = @min(self.levelAt(at), self.levelAt(ahead));
        var low = Corner{ .level = level, .index = undefined };
        for (here, &low.index) |index, *out| out.* = index >> @intCast(level - own_level);
        var high = low;
        high.index[along] += 1;
        const start = try self.samples.at(low);
        const end = try self.samples.at(high);
        const part = if ((start < 0) == (end < 0)) 0.5 else start / (start - end);
        const cells = (@as(f32, @floatFromInt(low.index[along])) + part) * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(level)));
        return @intFromFloat(@floor(cells / @as(f32, @floatFromInt(@as(u32, 1) << window.split)) + 0.5));
    }

    /// The map's own vertex on sample `sample` along a face, or the one `past`
    /// quads out from there, a little under the map.
    fn onMap(self: *Joiner, window: *const Window, side: Side, sample: i32, past: u32) Error!u32 {
        const quads: i32 = @intCast(window.opening.quads);
        const out: i32 = @intCast(past);
        var at: [3]i32 = .{ 0, 0, 0 };
        at[side.axis] = if (side.far) quads + out else -out;
        at[side.along()] = sample;
        // No chunk is of these levels.
        const number = Corner{ .level = if (past == 0) 255 else 254, .index = at };
        if (self.made.get(number)) |vertex| return vertex;
        const sunk = if (past == 0) 0 else window.step * opening_mod.overlap_depth;
        const position = [3]f32{
            window.base[0] + @as(f32, @floatFromInt(at[0])) * window.step,
            window.sampleHeight(at[0], at[2]) - sunk,
            window.base[2] + @as(f32, @floatFromInt(at[2])) * window.step,
        };
        const index = try self.add(mesher.vertexWith(position, window.sampleNormal(at[0], at[2])), terrain_window.map_biome);
        try self.made.put(self.allocator, number, index);
        return index;
    }

    /// The lip beside two samples of a face, `first` and `second` being their
    /// vertices: the ground goes on under the map, a quad of it, and in rows twice
    /// as wide each as far as a drawn quad of the map is wide from here
    /// (`lipWidth`). The map's coarser tiles end on every second or fourth sample
    /// of the line, and where theirs runs above this one an eye would look between
    /// the two. Cut as the map's own quads are.
    fn under(self: *Joiner, window: *const Window, side: Side, sample: i32, first: u32, second: u32) Error!void {
        const wide = @min(self.lipWidth(window), window.quadsPast(side.axis / 2, side.far));
        var near = [2]u32{ first, second };
        var past: u32 = 0;
        while (past < wide) {
            const next = @min(@max(past * 2, 1), wide);
            const far = [2]u32{ try self.onMap(window, side, sample, next), try self.onMap(window, side, sample + 1, next) };
            const quad_of = if (side.far) [2][3]u32{ .{ near[0], near[1], far[1] }, .{ near[0], far[1], far[0] } } else [2][3]u32{ .{ near[1], near[0], far[0] }, .{ near[1], far[0], far[1] } };
            for (quad_of) |triangle| {
                // Those are counter-clockwise where the window is on the left at
                // its low end and on the right at its far one.
                const turned = side.leftward() == side.far;
                const list = if (past == 0) &self.lip else &self.fringe;
                try list.append(self.allocator, if (turned) .{ triangle[0], triangle[2], triangle[1] } else triangle);
            }
            near = far;
            past = next;
        }
    }

    /// Quads of the map the lip is wide: one of the widest the map is drawn with
    /// where a chunk of this level is (`height_tiles.reach_quads`; a level begins
    /// at half of it). One as wide as the window has no parent to split, and is
    /// drawn from anywhere.
    fn lipWidth(self: *const Joiner, window: *const Window) u32 {
        const level = self.chunk.key.level;
        const parent = self.world.splitReach(2 * self.world.chunkSize(level), 2 * self.world.cellSize(level));
        const furthest = parent / window.step * @as(f32, if (level < window.across) 1 else 4);
        return @intFromFloat(std.math.clamp(@ceil(2 * furthest / height_tiles.reach_quads), 1, @as(f32, @floatFromInt(terrain_window.most_lip))));
    }

    /// Whether a coarser chunk is on one of the nine sides past a face.
    fn faceIsCoarse(self: *const Joiner, face: usize) bool {
        const past: usize = if (face % 2 == 0) 0 else 2;
        var sides = self.coarse;
        while (sides != 0) : (sides &= sides - 1) {
            const side = @ctz(sides);
            const along = [3]usize{ side / 9, side / 3 % 3, side % 3 };
            if (along[face / 2] == past) return true;
        }
        return false;
    }
};

/// The mesher's vertex for the cell `at` of `chunk`'s grid, if it made one.
fn keptOf(chunk: *const Chunk, at: [3]u32) ?mesher.Vertex {
    const rim = if (chunk.rim) |*kept| kept else return null;
    const vertex = rim.vertexOf(at) orelse return null;
    return chunk.mesh.?.vertices[vertex];
}

/// The mesh of `chunk` joined to what is `around` it in `cover`, or null when
/// that leaves it nothing. Pure over the chunks it reads, on any thread; every
/// one of them is built.
pub fn join(cover: Cover, chunk: *const Chunk, around: *const Around) Error!?ChunkMesh {
    const world = cover.world;
    const allocator = world.chunkAllocator();
    const count = if (chunk.mesh) |*mesh| mesh.vertices.len else 0;
    const moved = try allocator.alloc(u32, count);
    @memset(moved, no_vertex);
    const resolution = world.field.spec.resolution;
    var coarse: u32 = 0;
    for (around, 0..) |neighbour, side| {
        if (neighbour == .coarser) coarse |= @as(u32, 1) << @intCast(side);
    }
    var joiner = Joiner{
        .world = world,
        .allocator = allocator,
        .chunk = chunk,
        .around = around,
        .coarse = coarse,
        .levels = Joiner.levelsOf(chunk, around, coarse, resolution),
        .resolution = resolution,
        .samples = .{ .world = world, .tree = cover.tree, .allocator = allocator },
        .moved = moved,
    };
    defer joiner.deinit();
    if (chunk.rim) |*rim| {
        try joiner.triangles.ensureTotalCapacity(allocator, rim.inner.len + rim.edges.len * 2);
        try joiner.vertices.ensureTotalCapacity(allocator, count);
        try joiner.biomes.ensureTotalCapacity(allocator, count);
        for (rim.inner) |triangle| {
            joiner.triangles.appendAssumeCapacity(.{ try joiner.own(triangle[0]), try joiner.own(triangle[1]), try joiner.own(triangle[2]) });
        }
        for (rim.edges) |edge| {
            const at = [3]u32{ edge.at[0], edge.at[1], edge.at[2] };
            if (joiner.coarse != 0) {
                var ahead = at;
                ahead[edge.axis] += 1;
                if (joiner.levelAt(at) != chunk.key.level or joiner.levelAt(ahead) != chunk.key.level) continue;
            }
            try joiner.quad(edge.axis, at, edge.solid_low, edge.corners);
        }
    }
    if (joiner.coarse != 0) try joiner.onCoarser();
    if (world.field.spec.window) |window| try joiner.toMap(window);
    if (joiner.triangles.items.len == 0) return null;
    // Of the map's biome, which is the last: the last triangles of the mesh.
    try joiner.triangles.appendSlice(allocator, joiner.lip.items);
    try joiner.triangles.appendSlice(allocator, joiner.fringe.items);
    var mesh = try mesher.grouped(allocator, joiner.vertices.items, joiner.biomes.items, joiner.triangles.items);
    mesh.lip = @intCast(joiner.lip.items.len * 3);
    mesh.fringe = @intCast(joiner.fringe.items.len * 3);
    return mesh;
}

/// **The ground of the finest chunk at `key`, for what stands on it**: all of it
/// (`wholeOf`), and where the cells are as small as a cave's, few triangles where it is
/// flat (`chunk_thin.zig`). Null where there is none. Pure over what
/// `ChunkWorld.groundOf` is, on any thread; the caller's.
pub fn solidOf(world: *const ChunkWorld, key: ChunkKey) Error!?ChunkMesh {
    var mesh = try wholeOf(world, key) orelse return null;
    errdefer mesh.deinit();
    try chunk_thin.thin(&mesh, world.cellSize(0));
    return mesh;
}

/// The surface of the finest chunk at `key` joined to chunks as fine on every side,
/// whatever level any of them is drawn at and whether the world is `seamless` or not. All
/// such chunks are one surface, with no edge between two of them and nothing twice.
pub fn wholeOf(world: *const ChunkWorld, key: ChunkKey) Error!?ChunkMesh {
    var ground = try world.groundOf(key) orelse return null;
    defer ground.deinit();
    const chunk = Chunk{ .key = key, .mesh = ground.mesh, .rim = ground.rim, .version = 0 };
    var around: Around = @splat(.same);
    for (&around, 0..) |*neighbour, side| {
        if (side != mesher.own_side) neighbour.* = pastEnd(world, key.level, besideOf(key, side)) orelse .same;
    }
    // With nothing coarser around it, no other chunk is looked at.
    const alone: Tree = .empty;
    return join(.{ .world = world, .tree = &alone }, &chunk, &around);
}

test {
    _ = @import("chunk_join_tests.zig");
}
