//! The navigation meshes of a level, one for each size of body, and the work of
//! keeping them built (docs/NAVIGATION.md → "Sizes", "Tiles", "When the level
//! changes").
//!
//! Nothing is built before somebody needs it. A tile that is asked for goes in
//! a list with the tick it was asked on, a tile whose ground changed with the
//! tick it may be built again; each tick the first few of the list are built
//! on the job pool and put in place in one order. How many threads there are
//! changes how long that takes and nothing else, so two machines that play the
//! same ticks have the same tiles on every one of them.
const std = @import("std");
const settings_mod = @import("settings.zig");
const builder = @import("builder.zig");
const mesh_mod = @import("mesh.zig");
const sources_mod = @import("sources.zig");
const jobs = @import("../util/jobs.zig");
const log = @import("../util/log.zig").scoped(.nav);

const Allocator = std.mem.Allocator;
pub const AgentSize = settings_mod.AgentSize;
pub const Settings = settings_mod.Settings;
pub const Mesh = mesh_mod.Mesh;
const Sources = sources_mod.Sources;
const Bounds = sources_mod.Bounds;
const Leaps = settings_mod.Leaps;

/// Meshes one level can have at a time. A body of one size more walks on the
/// mesh of the next bigger one, until nobody has needed one of them for a while.
pub const max_grounds = 8;
/// Tiles built in one tick.
pub const tiles_a_tick = 4;
/// Tiles built in the first tick of a level, where a pause is part of loading.
pub const tiles_at_first = 512;
/// Tiles one mesh keeps before those nobody needed for longest go.
pub const most_tiles = 2048;
/// Ticks a tile stays after somebody needed it, whatever the count, and a mesh.
pub const keep_ticks = 600;
/// Tiles a side of the square built ahead of anybody.
const most_ahead = 64;
/// Ticks without another change before a tile is built again, and the longest
/// it waits for them: a wall that falls in a hundred pieces is not a hundred
/// builds.
const quiet_ticks = 6;
const patience_ticks = 45;
/// Tiles built side by side, each in memory of its own.
const batch_size = jobs.max_threads;
/// Tiles of as many pieces as one may have that there is memory for at one time.
const most_at_once = 2;
/// What one of them keeps for the next tile; a tile takes about 4 MB.
pub const keep_bytes = 8 << 20;
/// Ticks without a build before that memory goes back.
const idle_ticks = 120;

/// When a tile may be built.
const Due = struct {
    at: u64,
    /// The tick the first change came on.
    since: u64,
    /// Its ways off the edges are shorter than bodies leap by now.
    outgrown: bool = false,
    /// Nobody needs it yet: it comes after all that somebody does.
    ahead: bool = false,
};

/// The first tile of a square and its last, x and z.
pub const Square = [4]i32;

/// The square of tiles somebody who looks on last asked for, all of it built.
/// They ask before every picture, and mostly nothing has changed since.
pub const Round = struct {
    square: Square = @splat(0),
    /// What `Mesh.revision` was then; null for no square.
    revision: ?u64 = null,
    /// Where its tiles are.
    slots: std.ArrayList(u32) = .empty,
};

/// One mesh, with the tiles it still has to build.
pub const Ground = struct {
    size: AgentSize,
    /// The collision layers that are solid to whoever walks on it, a bit each.
    mask: u16,
    mesh: Mesh,
    /// Tiles to build, by place.
    due: std.AutoArrayHashMapUnmanaged([2]i32, Due) = .empty,
    /// When somebody was last on it or asked about it.
    used_at: u64,
    /// No other mesh of the level has this one, nor had it.
    serial: u32,
    round: Round = .{},

    /// Whether the tiles of `square` are the ones `round` has, with none to build.
    pub fn hasRound(self: *const Ground, square: Square) bool {
        const revision = self.round.revision orelse return false;
        return revision == self.mesh.revision and std.meta.eql(square, self.round.square) and self.due.count() == 0 and !self.mesh.any_stale;
    }

    /// Note that all of `square` was asked for, so that the next who asks for it
    /// need not look for its tiles. Where some are missing nothing is noted.
    pub fn noteRound(self: *Ground, allocator: Allocator, square: Square) Allocator.Error!void {
        self.round.revision = null;
        self.round.slots.clearRetainingCapacity();
        var z = square[1];
        while (z <= square[3]) : (z += 1) {
            if (!self.mesh.settings.hasGround(z)) continue;
            var x = square[0];
            while (x <= square[2]) : (x += 1) try self.round.slots.append(allocator, self.mesh.slotAt(x, z) orelse return);
        }
        self.round.square = square;
        self.round.revision = self.mesh.revision;
    }

    fn destroy(self: *Ground, allocator: Allocator) void {
        self.round.slots.deinit(allocator);
        self.mesh.deinit();
        self.due.deinit(allocator);
        allocator.destroy(self);
    }
};

/// What a mesh costs, for a bench.
pub const Stats = struct {
    grounds: usize = 0,
    tiles: usize = 0,
    polygons: usize = 0,
    waiting: usize = 0,
    /// Tiles built since the level was loaded.
    built: u64 = 0,
    memory: usize = 0,
};

pub const Grounds = struct {
    allocator: Allocator,
    /// Where workers get their memory: an allocator any thread may use.
    shared: Allocator,
    /// Where the tiles stand (`Mesh.outside`).
    outside: Allocator,
    list: std.ArrayList(*Ground) = .empty,
    arenas: [batch_size]std.heap.ArenaAllocator,
    /// Side of a cell in metres for every mesh; 0 fits it to the body.
    cell: f32 = 0,
    /// Tiles a mesh keeps before some go.
    most: usize = most_tiles,
    /// The most pieces one tile is made of. All that are in work at one time are
    /// made of `most_at_once` times as many.
    most_pieces: u32 = settings_mod.most_pieces,
    /// Whether the level is a side view.
    flat: bool = false,
    /// Meshes made since the level was loaded.
    made: u32 = 0,
    built: u64 = 0,
    built_at: u64 = 0,
    /// Tiles looked for by their place, for whoever asked, since the level was loaded.
    looked_for: u64 = 0,
    warned: bool = false,
    warned_ahead: bool = false,
    warned_overfull: bool = false,
    warned_lost: bool = false,

    pub fn init(allocator: Allocator, shared: Allocator) Grounds {
        var arenas: [batch_size]std.heap.ArenaAllocator = undefined;
        for (&arenas) |*arena| arena.* = .init(shared);
        return .{ .allocator = allocator, .shared = shared, .outside = allocator, .arenas = arenas };
    }

    pub fn deinit(self: *Grounds) void {
        self.letGo();
        for (&self.arenas) |*arena| arena.deinit();
        self.* = undefined;
    }

    /// Free all of it but what the threads work in.
    pub fn letGo(self: *Grounds) void {
        self.reset();
        self.list.deinit(self.allocator);
        self.list = .empty;
    }

    pub fn reset(self: *Grounds) void {
        for (self.list.items) |ground| ground.destroy(self.allocator);
        self.list.clearRetainingCapacity();
        self.made = 0;
        self.built = 0;
        self.built_at = 0;
        self.looked_for = 0;
        self.warned = false;
        self.warned_ahead = false;
        self.warned_overfull = false;
        self.warned_lost = false;
    }

    /// The mesh for a body, made the first time one of its size asks. The ways
    /// off its edges reach as far as any body on it leaps.
    pub fn groundFor(self: *Grounds, body: AgentSize, mask: u16, leaps: Leaps, now: u64) Allocator.Error!u8 {
        const number = try self.numberFor(body, mask, now);
        self.at(number).used_at = now;
        if (leaps.any()) try self.grow(self.at(number), leaps, now);
        return number;
    }

    /// Look farther for ways off the edges: every tile is built again.
    fn grow(self: *Grounds, ground: *Ground, leaps: Leaps, now: u64) Allocator.Error!void {
        const mesh = &ground.mesh;
        const all = mesh.settings.leaps.with(&leaps);
        if (all.eql(&mesh.settings.leaps)) return;
        try ground.due.ensureUnusedCapacity(self.allocator, mesh.places.count());
        mesh.settings = mesh.settings.withLeaps(all);
        for (mesh.places.keys()) |place| {
            const entry = ground.due.getOrPutAssumeCapacity(place);
            // One whose ground has changed as well keeps its turn.
            const ahead = !entry.found_existing or entry.value_ptr.ahead;
            entry.value_ptr.* = .{ .at = now, .since = now, .outgrown = true, .ahead = ahead };
        }
    }

    /// Whether the tile at a place still waits for the ways that bodies which
    /// leap farther have off its edges.
    pub fn isOutgrown(self: *const Grounds, number: u8, place: [2]i32) bool {
        const due = self.at(number).due.get(place) orelse return false;
        return due.outgrown;
    }

    fn numberFor(self: *Grounds, body: AgentSize, mask: u16, now: u64) Allocator.Error!u8 {
        const size = body.rounded();
        var idlest: usize = 0;
        for (self.list.items, 0..) |ground, number| {
            if (ground.mask == mask and ground.size.eql(size)) return @intCast(number);
            if (ground.used_at < self.list.items[idlest].used_at) idlest = number;
        }
        // Past the most there are at one time, a size nobody has any more makes room.
        const is_full = self.list.items.len == max_grounds;
        if (is_full and self.list.items[idlest].used_at + keep_ticks > now) return self.nearestGround(size, mask);
        const ground = try self.allocator.create(Ground);
        errdefer self.allocator.destroy(ground);
        ground.* = .{
            .size = size,
            .mask = mask,
            .mesh = .init(self.allocator, .of(size, self.cell)),
            .used_at = now,
            .serial = self.made + 1,
        };
        ground.mesh.outside = self.outside;
        ground.mesh.settings.most_pieces = self.most_pieces;
        ground.mesh.settings.flat = self.flat;
        if (is_full) {
            self.list.items[idlest].destroy(self.allocator);
            self.list.items[idlest] = ground;
        } else {
            idlest = self.list.items.len;
            try self.list.append(self.allocator, ground);
        }
        self.made += 1;
        return @intCast(idlest);
    }

    /// The mesh a body fits on when there is none of its own: the smallest it
    /// is no bigger than, or the biggest.
    fn nearestGround(self: *Grounds, size: AgentSize, mask: u16) u8 {
        if (!self.warned) {
            self.warned = true;
            log.warn("more than {d} sizes of agent: some walk on the mesh of a bigger one. Give agents of about one size the same radius and height", .{max_grounds});
        }
        var best: usize = 0;
        var best_score: f32 = std.math.inf(f32);
        for (self.list.items, 0..) |ground, number| {
            var score = @abs(ground.size.radius - size.radius) * 4 + @abs(ground.size.height - size.height);
            if (ground.size.radius < size.radius or ground.size.height < size.height) score += 100;
            if (ground.mask != mask) score += 1000;
            if (score >= best_score) continue;
            best_score = score;
            best = number;
        }
        return @intCast(best);
    }

    pub fn at(self: *const Grounds, number: u8) *Ground {
        return self.list.items[number];
    }

    /// Ask for the tile at a place. A tile that is there is only noted as needed.
    pub fn want(self: *Grounds, number: u8, x: i32, z: i32, now: u64) Allocator.Error!void {
        return self.ask(number, x, z, now, false);
    }

    fn ask(self: *Grounds, number: u8, x: i32, z: i32, now: u64, ahead: bool) Allocator.Error!void {
        const ground = self.at(number);
        if (!ground.mesh.settings.hasTile(x, z)) return;
        if (ground.mesh.has(x, z)) return ground.mesh.touch(x, z, now);
        const entry = try ground.due.getOrPut(self.allocator, .{ x, z });
        if (!entry.found_existing) entry.value_ptr.* = .{ .at = now, .since = now, .ahead = ahead };
        if (!ahead) entry.value_ptr.ahead = false;
    }

    /// Ask for every tile within `reach` metres of a point.
    pub fn wantRound(self: *Grounds, number: u8, point: [3]f32, reach: f32, now: u64) Allocator.Error!void {
        return self.askRound(number, point, reach, now, false);
    }

    fn askRound(self: *Grounds, number: u8, point: [3]f32, reach: f32, now: u64, ahead: bool) Allocator.Error!void {
        if (!(@abs(point[0]) <= settings_mod.max_coordinate) or !(@abs(point[2]) <= settings_mod.max_coordinate)) return;
        const settings = &self.at(number).mesh.settings;
        const last_x = settings.tileOf(point[0] + reach);
        const last_z = settings.tileOf(point[2] + reach);
        var z = settings.tileOf(point[2] - reach);
        while (z <= last_z) : (z += 1) {
            var x = settings.tileOf(point[0] - reach);
            while (x <= last_x) : (x += 1) try self.ask(number, x, z, now, ahead);
        }
    }

    /// Ask for the ground that a level wants built before anybody walks on it,
    /// on every mesh it has. `reach` is in metres.
    pub fn wantAhead(self: *Grounds, middle: [3]f32, reach: f32, now: u64) Allocator.Error!void {
        for (self.list.items, 0..) |ground, number| {
            const most = ground.mesh.settings.tileSize() * most_ahead * 0.5;
            if (reach > most and !self.warned_ahead) {
                self.warned_ahead = true;
                log.warn("the NavMesh is built {d:.0} m ahead and not {d:.0}: that is {d} tiles a side. The rest is built where agents walk", .{ most, reach, most_ahead });
            }
            try self.askRound(@intCast(number), middle, @min(reach, most), now, true);
        }
    }

    /// Note that the ground changed: tiles that saw what changed are built
    /// again, once it has been quiet for a moment.
    pub fn mark(self: *Grounds, changes: []const sources_mod.Change, now: u64) Allocator.Error!void {
        for (changes) |*change| {
            for (self.list.items) |ground| {
                if (change.layer != sources_mod.Change.everywhere and ground.mask >> @intCast(change.layer & 15) & 1 == 0) continue;
                try self.markBounds(ground, &change.bounds, now);
            }
        }
    }

    fn markBounds(self: *Grounds, ground: *Ground, bounds: *const Bounds, now: u64) Allocator.Error!void {
        const settings = &ground.mesh.settings;
        const reach = @as(f32, @floatFromInt(settings.pad)) * settings.cell;
        const low_x = settings.tileOf(bounds.min[0] - reach);
        const low_z = settings.tileOf(bounds.min[2] - reach);
        const high_x = settings.tileOf(bounds.max[0] + reach);
        const high_z = settings.tileOf(bounds.max[2] + reach);
        // A change as wide as the level is looked for among the tiles there are.
        const across = @as(i64, high_x) - low_x + 1;
        const along = @as(i64, high_z) - low_z + 1;
        if (across * along > ground.mesh.count()) {
            for (ground.mesh.places.keys()) |place| {
                if (place[0] >= low_x and place[0] <= high_x and place[1] >= low_z and place[1] <= high_z) try self.markTile(ground, place, now);
            }
            return;
        }
        var z = low_z;
        while (z <= high_z) : (z += 1) {
            var x = low_x;
            while (x <= high_x) : (x += 1) {
                if (ground.mesh.has(x, z)) try self.markTile(ground, .{ x, z }, now);
            }
        }
    }

    fn markTile(self: *Grounds, ground: *Ground, place: [2]i32, now: u64) Allocator.Error!void {
        const entry = try ground.due.getOrPut(self.allocator, place);
        if (!entry.found_existing) entry.value_ptr.* = .{ .at = now, .since = now };
        entry.value_ptr.at = @min(now + quiet_ticks, entry.value_ptr.since + patience_ticks);
        entry.value_ptr.ahead = false;
    }

    /// One tile of the list, on its way through the pool.
    const Work = struct {
        ground: u8,
        place: [2]i32,
        at: u64,
        ahead: bool = false,
        /// Made with `Grounds.shared` once it is built.
        tile: ?builder.Tile = null,

        /// The order tiles are built in: what somebody needs, and of that the
        /// one that has waited longest first.
        fn before(_: void, left: Work, right: Work) bool {
            if (left.ahead != right.ahead) return right.ahead;
            if (left.at != right.at) return left.at < right.at;
            if (left.ground != right.ground) return left.ground < right.ground;
            if (left.place[1] != right.place[1]) return left.place[1] < right.place[1];
            return left.place[0] < right.place[0];
        }
    };

    const Batch = struct {
        grounds: *Grounds,
        sources: *const Sources,
        works: []const *Work,
        /// How many of them are in work at one time.
        side_by_side: u32,

        fn run(self: *Batch, partition: u32, start: usize, end: usize) void {
            const arena = &self.grounds.arenas[partition];
            for (self.works[start..end]) |work| {
                work.tile = self.build(arena.allocator(), work) catch null;
                // The others are not done yet, and may need as much.
                _ = arena.reset(.{ .retain_with_limit = keep_bytes });
            }
        }

        /// Null for a tile of more pieces than its share.
        fn build(self: *Batch, arena: Allocator, work: *const Work) Allocator.Error!?builder.Tile {
            const ground = self.grounds.at(work.ground);
            const settings = &ground.mesh.settings;
            const bounds = builder.boundsOf(settings, work.place[0], work.place[1]);
            const near = try self.sources.near(arena, &bounds, ground.mask);
            const within = shareOf(settings.most_pieces, self.side_by_side);
            const tile = try builder.buildWithin(arena, settings, near.shapes, near.volumes, work.place[0], work.place[1], within, null) orelse return null;
            return try tile.clone(self.grounds.shared);
        }
    };

    /// The pieces there is room for in each of so many tiles in work at one time.
    pub fn shareOf(most_pieces: u32, side_by_side: u32) u32 {
        return @min(most_pieces, most_at_once * most_pieces / side_by_side);
    }

    /// Build every one of `works`. All that are in work at one time have no more
    /// pieces together than two tiles may have, or eight towers would take eight
    /// times the memory of one. Few tiles have more than their share: those are
    /// begun again with fewer beside them, down to two at a time. One that there
    /// was no memory for is begun again too, in the end alone.
    fn buildAll(self: *Grounds, sources: *const Sources, pool: *jobs.Pool, works: []Work) void {
        var side_by_side: u32 = @min(pool.threadCount(), @as(u32, @intCast(works.len)));
        // The threads take one after another; later no more are handed out than may be in work.
        var handed_out: usize = works.len;
        while (side_by_side > 0) : ({
            side_by_side = if (side_by_side > 4) (side_by_side + 1) / 2 else side_by_side - 1;
            handed_out = side_by_side;
        }) {
            var left: [batch_size]*Work = undefined;
            var count: usize = 0;
            for (works) |*work| if (work.tile == null) {
                left[count] = work;
                count += 1;
            };
            var at_work: usize = 0;
            while (at_work < count) : (at_work += handed_out) {
                var batch: Batch = .{
                    .grounds = self,
                    .sources = sources,
                    .works = left[at_work..@min(count, at_work + handed_out)],
                    .side_by_side = side_by_side,
                };
                pool.run(batch.works.len, @intCast(batch.works.len), &batch, Batch.run);
            }
        }
    }

    /// Build the first `most` tiles that are due. Answers how many it built.
    pub fn build(self: *Grounds, sources: *Sources, pool: *jobs.Pool, now: u64, most: usize) Allocator.Error!usize {
        var ready: std.ArrayList(Work) = .empty;
        defer ready.deinit(self.allocator);
        for (self.list.items, 0..) |ground, number| {
            for (ground.due.keys(), ground.due.values()) |place, due| {
                if (due.at <= now) try ready.append(self.allocator, .{ .ground = @intCast(number), .place = place, .at = due.at, .ahead = due.ahead });
            }
        }
        if (ready.items.len == 0 or most == 0) {
            // What a tick without memory for it left undone.
            for (self.list.items) |ground| try ground.mesh.settle();
            return 0;
        }
        std.mem.sort(Work, ready.items, {}, Work.before);
        const chosen = ready.items[0..@min(ready.items.len, most)];
        // One in a tick is always one nobody needs yet, or its turn might never come.
        if (chosen.len > 1 and !chosen[chosen.len - 1].ahead) {
            for (ready.items[chosen.len..]) |*work| {
                if (!work.ahead) continue;
                std.mem.swap(Work, &chosen[chosen.len - 1], work);
                break;
            }
        }
        try self.make(sources, pool, chosen, now);
        return chosen.len;
    }

    /// Take out every tile whose ground has changed. Whoever only looks on has
    /// what they ask about built when they do, as the level is then.
    pub fn shed(self: *Grounds, number: u8) Allocator.Error!void {
        const ground = self.at(number);
        if (ground.due.count() == 0) return;
        for (ground.due.keys()) |place| ground.mesh.remove(place[0], place[1]);
        ground.due.clearRetainingCapacity();
        try ground.mesh.settle();
    }

    /// The links a tile would have if bodies leapt `leaps`, made with `arena`:
    /// for whoever wants to know what would get somebody across. The mesh stays
    /// as it is.
    pub fn linksWith(self: *const Grounds, arena: Allocator, sources: *Sources, pool: *jobs.Pool, number: u8, place: [2]i32, leaps: Leaps) Allocator.Error![]const mesh_mod.Link {
        const ground = self.at(number);
        const settings = ground.mesh.settings.withLeaps(leaps);
        const area = builder.boundsOf(&settings, place[0], place[1]);
        try sources.prepare(arena, pool, &.{area});
        const near = try sources.near(arena, &area, ground.mask);
        const tile = try builder.build(arena, &settings, near.shapes, near.volumes, place[0], place[1], null);
        return tile.links;
    }

    /// Build the tiles at `places` there and then, `most` at most: those that
    /// are missing or whose turn it is. Answers how many there were to build.
    pub fn ensure(self: *Grounds, sources: *Sources, pool: *jobs.Pool, number: u8, places: []const [2]i32, now: u64, most: usize) Allocator.Error!usize {
        const ground = self.at(number);
        var works: std.ArrayList(Work) = .empty;
        defer works.deinit(self.allocator);
        self.looked_for += places.len;
        for (places) |place| {
            if (!ground.mesh.settings.hasGround(place[1])) continue;
            if (ground.mesh.has(place[0], place[1])) {
                ground.mesh.touch(place[0], place[1], now);
                const due = ground.due.get(place) orelse continue;
                if (due.at > now) continue;
            }
            for (works.items) |*known| {
                if (known.place[0] == place[0] and known.place[1] == place[1]) break;
            } else try works.append(self.allocator, .{ .ground = number, .place = place, .at = now });
        }
        std.mem.sort(Work, works.items, {}, Work.before);
        const chosen = works.items[0..@min(works.items.len, most)];
        if (chosen.len > 0) try self.make(sources, pool, chosen, now) else try ground.mesh.settle();
        return works.items.len;
    }

    /// Build tiles on the pool and put them in place in the order given.
    fn make(self: *Grounds, sources: *Sources, pool: *jobs.Pool, chosen: []Work, now: u64) Allocator.Error!void {
        var at_work: usize = 0;
        while (at_work < chosen.len) : (at_work += batch_size) {
            const works = chosen[at_work..@min(chosen.len, at_work + batch_size)];
            defer for (works) |*work| if (work.tile) |*tile| tile.deinit(self.shared);
            var areas: [batch_size]Bounds = undefined;
            for (works, areas[0..works.len]) |*work, *area| area.* = builder.boundsOf(&self.at(work.ground).mesh.settings, work.place[0], work.place[1]);
            {
                defer _ = self.arenas[0].reset(.{ .retain_with_limit = keep_bytes });
                try sources.prepare(self.arenas[0].allocator(), pool, areas[0..works.len]);
            }
            self.buildAll(sources, pool, works);
            for (works) |*work| {
                const tile = work.tile orelse return error.OutOfMemory;
                const ground = self.at(work.ground);
                if (tile.overfull or tile.lost > 0) self.tellOf(&ground.mesh.settings, &tile);
                if (ground.mesh.hasSame(&tile)) {
                    ground.mesh.touch(tile.x, tile.z, now);
                } else {
                    try ground.mesh.place(try tile.clone(self.outside), now);
                }
                _ = ground.due.swapRemove(work.place);
            }
        }
        self.built += chosen.len;
        self.built_at = now;
        for (self.list.items) |ground| try ground.mesh.settle();
    }

    /// Say where a tile has less ground than the level.
    fn tellOf(self: *Grounds, settings: *const Settings, tile: *const builder.Tile) void {
        const told = if (tile.overfull) &self.warned_overfull else &self.warned_lost;
        if (told.*) return;
        told.* = true;
        const side = settings.tileSize();
        const place = .{
            @as(f32, @floatFromInt(tile.x)) * side,     @as(f32, @floatFromInt(tile.z)) * side,
            @as(f32, @floatFromInt(tile.x + 1)) * side, @as(f32, @floatFromInt(tile.z + 1)) * side,
        };
        if (tile.overfull) {
            log.warn("agents find no ground from x {d:.0} z {d:.0} to x {d:.0} z {d:.0}: the level is too dense there. Give its models simpler colliders", place);
        } else {
            log.warn("agents miss part of the ground from x {d:.0} z {d:.0} to x {d:.0} z {d:.0}: it could not be drawn, a fault of the engine. Moving what stands there a little may help", place);
        }
    }

    /// Tiles that could be built now.
    pub fn isDue(self: *const Grounds, now: u64) bool {
        for (self.list.items) |ground| {
            for (ground.due.values()) |due| if (due.at <= now) return true;
        }
        return false;
    }

    /// Let go of tiles nobody has needed for a while once a mesh has many, and
    /// of the memory builds take once there has been none for a while.
    pub fn trim(self: *Grounds, now: u64) Allocator.Error!void {
        if (now == self.built_at + idle_ticks) for (&self.arenas) |*arena| {
            _ = arena.reset(.free_all);
        };
        for (self.list.items) |ground| {
            const mesh = &ground.mesh;
            if (mesh.count() <= self.most) continue;
            const Old = struct {
                wanted_at: u64,
                place: [2]i32,

                fn before(_: void, left: @This(), right: @This()) bool {
                    if (left.wanted_at != right.wanted_at) return left.wanted_at < right.wanted_at;
                    if (left.place[1] != right.place[1]) return left.place[1] < right.place[1];
                    return left.place[0] < right.place[0];
                }
            };
            var olds: std.ArrayList(Old) = .empty;
            defer olds.deinit(self.allocator);
            for (mesh.places.keys(), mesh.places.values()) |place, slot| {
                const wanted_at = mesh.slots.items[slot].wanted_at;
                if (wanted_at + keep_ticks < now) try olds.append(self.allocator, .{ .wanted_at = wanted_at, .place = place });
            }
            std.mem.sort(Old, olds.items, {}, Old.before);
            // An eighth at a time, so that this is not done again next tick.
            const spare = mesh.count() - self.most + self.most / 8;
            for (olds.items[0..@min(olds.items.len, spare)]) |old| {
                mesh.remove(old.place[0], old.place[1]);
                _ = ground.due.swapRemove(old.place);
            }
            try mesh.settle();
        }
    }

    pub fn stats(self: *const Grounds) Stats {
        var result: Stats = .{ .grounds = self.list.items.len, .built = self.built };
        for (self.list.items) |ground| {
            result.tiles += ground.mesh.count();
            result.polygons += ground.mesh.polygonCount();
            result.waiting += ground.due.count();
            result.memory += ground.mesh.memory();
        }
        return result;
    }

    /// Every tile of every mesh as one number, whatever order they came in.
    pub fn digest(self: *const Grounds) u64 {
        var hasher = std.hash.Wyhash.init(self.list.items.len);
        for (self.list.items) |ground| hasher.update(std.mem.asBytes(&ground.mesh.digest));
        return hasher.final();
    }
};

test {
    _ = @import("grounds_tests.zig");
}
