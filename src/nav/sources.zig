//! What the level is made of, as a navigation mesh sees it: every solid thing
//! with its shape, kept up to date while the level changes
//! (docs/NAVIGATION.md → "What counts as ground", "When the level changes").
//!
//! The shapes come from the components, by the rules physics makes its bodies
//! with, and not from the physics engine: they are then the same numbers on
//! every machine, and there in a build without one.
//!
//! What moves is not ground. A thing whose place or form is no longer what the
//! mesh was told is watched until it has stood still for a moment, then taken
//! in where it stands; one that keeps moving away from where it was is taken
//! out. All of it is counted in ticks and in the order of the level's lists,
//! so every machine that plays the same ticks sees the same ground.
//!
//! Places here are the level's own, with the shift of a floating origin added
//! back: moving the origin moves nothing in the mesh.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const layers_mod = @import("../physics/layers.zig");
const terrain_gen = @import("../procgen/terrain.zig");
const height_map_mod = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const settings_mod = @import("settings.zig");
const shapes_mod = @import("shapes.zig");
const areas_mod = @import("areas.zig");
const open_field = @import("open_field.zig");
const height_ground = @import("height_ground.zig");
const voxel_ground = @import("voxel_ground.zig");
const hull_mod = @import("hull.zig");
const jobs = @import("../util/jobs.zig");
const Transform = @import("../math/transform.zig").Transform;
const Lay = @import("lay.zig").Lay;
const Engaged = @import("engaged.zig").Engaged;

const Allocator = std.mem.Allocator;
pub const World = world_mod.World;
pub const Entity = world_mod.Entity;
const Shape = shapes_mod.Shape;
const Placement = shapes_mod.Placement;
const MeshIndex = shapes_mod.MeshIndex;
const HeightGround = height_ground.HeightGround;
const copies_ground = @import("copies_ground.zig");
const CopiesGround = copies_ground.CopiesGround;
const VoxelGround = voxel_ground.VoxelGround;
const ChunkWorld = voxel_ground.ChunkWorld;
pub const Bounds = shapes_mod.Bounds;
pub const Volume = open_field.Volume;
pub const Areas = areas_mod.Areas;

/// A thing on the move is looked at every so many ticks.
const visit_every = 4;
/// Visits a driven thing (a door, a lift) stands still before it is ground.
const settle_visits = 3;
/// The same for what physics pushes about: it rocks before it rests.
const rest_visits = 8;
/// Visits on the move after which a thing no longer stands where it did, and
/// the seconds a door may have to go yet to count as open.
const leave_visits = 12;
const all_but_open: f32 = 0.5;
/// Things of each kind looked at in one tick, beside those on the move.
const looks_a_tick = 512;
/// The side of a thing physics pushes about that is too small to walk round.
const pebble = 0.25;
/// How far a thing has moved when it counts as moved, in metres.
const moved = 0.005;
/// Side of a bin, in metres.
const bin_side: f32 = 16;
/// Bins a thing may lie in along one axis before it is asked about by every tile.
const most_bins = 4;
/// How far what is solid in a side view goes on before and behind its plane,
/// in metres: past what a tile looks at round the ground it keeps.
const depth: f32 = 24;

/// Triangles as a file gives them, borrowed from whoever read it.
pub const Geometry = struct {
    positions: []const [3]f32,
    indices: []const u32,
};

/// A solid box of a tile map, in its entity's own space.
pub const Block = struct {
    centre: [3]f32,
    half: [3]f32,
};

/// Boxes a tile map gives at most, as many as its body has.
pub const most_blocks = 512;

/// Where the parts of a level come from that are no component's numbers. A
/// field left null answers nothing.
pub const Reader = struct {
    context: *anyopaque = undefined,
    /// The triangles a `mesh` or `convex` collider names, or null when the file
    /// can't be had: the collider is then its box, as it is for physics.
    geometry: ?*const fn (context: *anyopaque, spec: []const u8) ?Geometry = null,
    /// The height map an entity's `Terrain` stands on, once it is read.
    height_map: ?*const fn (context: *anyopaque, entity: Entity) ?height_map_mod.Handle = null,
    /// The squares of that map which a volume set into it is the ground of.
    openings: ?*const fn (context: *anyopaque, entity: Entity, out: *[height_ground.most_openings]height_ground.Opening) []const height_ground.Opening = null,
    /// What grows solid on that map, or null while nothing does. It is borrowed
    /// until the level changes, and asked for again before every build.
    growth: ?*const fn (context: *anyopaque, entity: Entity) ?height_ground.Growth = null,
    /// The copies of a `ModelScatter` that are solid; null for one without.
    copies: ?*const fn (context: *anyopaque, entity: Entity) ?copies_ground.Copies = null,
    /// The voxels of a `Planet` or a `TerrainVolume`, or null while there are
    /// none or nobody can stand on them.
    voxels: ?*const fn (context: *anyopaque, entity: Entity) ?*const ChunkWorld = null,
    /// The solid cells of an entity's `Tilemap` as the boxes its body is made
    /// of, written into `out`. Answers how many.
    tiles: ?*const fn (context: *anyopaque, entity: Entity, out: []Block) usize = null,
    layers: layers_mod.Matrix = .init(),
    /// Where the level lies on the mesh.
    lay: Lay = .{},
    /// Whom a film or a conversation has now.
    engaged: Engaged = .{},
};

pub const Kind = enum(u8) { collider, terrain, area, planet, volume, tiles, copies };

/// How a thing gets about.
const Motion = enum(u8) {
    /// Not at all, or by a script now and then.
    still,
    /// By its transform: a door, a crane.
    driven,
    /// By physics.
    pushed,
};

pub const Pose = struct {
    position: [3]f32,
    rotation: [4]f32,
    scale: [3]f32,

    /// True when nothing within `reach` metres of its middle is farther than
    /// `moved` from where the other pose has it.
    fn near(self: *const Pose, other: *const Pose, reach: f32) bool {
        for (self.position, other.position) |mine, theirs| if (!(@abs(mine - theirs) <= moved)) return false;
        for (self.scale, other.scale) |mine, theirs| if (!(@abs(mine - theirs) * reach <= moved)) return false;
        var dot: f32 = 0;
        for (self.rotation, other.rotation) |mine, theirs| dot += mine * theirs;
        const sign: f32 = if (dot < 0) -1 else 1;
        // The distance between two unit quaternions is half the angle between them.
        var apart: f32 = 0;
        for (self.rotation, other.rotation) |mine, theirs| {
            const gap = mine - sign * theirs;
            apart += gap * gap;
        }
        const turn = 2 * reach;
        return apart * turn * turn <= moved * moved + 1e-9;
    }
};

/// What can be seen of a thing without making its shape.
const Look = struct {
    /// Of everything but the pose.
    hash: u64,
    pose: Pose,
    motion: Motion = .still,
};

const Key = packed struct(u64) {
    entity: Entity,
    kind: Kind,
    rest: u24 = 0,
};

/// Triangles kept for as long as something stands on them, or did when a save
/// was made that a match may go back to (`rewind.zig`). They are never changed.
pub const Model = struct {
    /// `m:` and the file, `c:` and the file for its hull, or `t:` and what a
    /// terrain is made by.
    key: []u8,
    positions: [][3]f32,
    indices: []u32,
    index: MeshIndex,
    /// The level, while something stands on it, and every such save.
    holders: u32 = 1,

    pub fn letGo(self: *Model, allocator: Allocator) void {
        self.holders -= 1;
        if (self.holders > 0) return;
        self.index.deinit(allocator);
        allocator.free(self.positions);
        allocator.free(self.indices);
        allocator.free(self.key);
        allocator.destroy(self);
    }
};

/// A model of the level, and how many things stand on it.
const Used = struct { model: *Model, users: u32 };

pub const Source = struct {
    key: Key,
    used: bool = false,
    /// Part of the ground now, by `what`.
    taken: bool = false,
    /// On the move, or waiting to stand still.
    hot: bool = false,
    /// Looked at and found to be nothing a mesh can hold.
    refused: bool = false,
    /// Its file could not be had: it is a box until that comes.
    boxed: bool = false,
    motion: Motion = .still,
    layer: u8 = 0,
    still: u8 = 0,
    away: u8 = 0,
    /// What it was made from, and where it stood.
    hash: u64 = 0,
    pose: Pose = undefined,
    /// While it is hot: the pose it has been standing in for `still` visits.
    anchor: Pose = undefined,
    anchor_hash: u64 = 0,
    bounds: Bounds = .empty,
    what: What = .nothing,
    model: ?*Model = null,
    ground: ?*HeightGround = null,
    copies: ?*CopiesGround = null,
    /// The number of the height map under `ground`: an address may be used again.
    map_id: u64 = 0,
    voxels: ?*VoxelGround = null,
    /// The bins it lies in (x0, z0, x1, z1); null when it is in the wide list.
    bins: ?[4]i32 = null,

    const What = union(enum) {
        nothing,
        shape: Shape,
        /// The boxes of a tile map, its own.
        blocks: []Shape,
        volume: Volume,
    };

    /// Whether its layer is one of `mask`, a bit each.
    fn isOn(self: *const Source, mask: u16) bool {
        return mask >> @intCast(self.layer & 15) & 1 != 0;
    }

    /// The kind of ground it is, or gives.
    fn kindOfGround(self: *const Source) u8 {
        return switch (self.what) {
            .nothing => areas_mod.plain,
            .shape => |*shape| shape.area,
            .volume => |*volume| volume.area,
            .blocks => |blocks| if (blocks.len > 0) blocks[0].area else areas_mod.plain,
        };
    }

    /// To say that the ground where it is, or was, is another.
    fn change(self: *const Source) Change {
        return .{ .bounds = self.bounds, .layer = if (self.what == .volume) Change.everywhere else self.layer };
    }

    /// Metres from its middle to its farthest corner.
    fn reach(self: *const Source) f32 {
        if (!self.taken) return 1;
        var total: f32 = 0;
        for (self.bounds.min, self.bounds.max) |low, high| total += (high - low) * (high - low);
        return @max(@sqrt(total) * 0.5, 0.1);
    }
};

/// Ground that is no longer what it was.
pub const Change = struct {
    bounds: Bounds,
    layer: u8,

    /// On every layer: a `NavArea` lies on whatever ground there is.
    pub const everywhere: u8 = 0xff;
};

/// What lies near a tile.
pub const Near = struct {
    shapes: []const *const Shape,
    volumes: []const Volume,
};

pub const Sources = struct {
    allocator: Allocator,
    /// Memory that several threads may use at once.
    shared: Allocator,
    /// Where the models stand: a save holds on to them and copies the rest.
    outside: Allocator,
    list: std.ArrayList(Source) = .empty,
    free: std.ArrayList(u32) = .empty,
    numbers: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    hot: std.ArrayList(u32) = .empty,
    bins: std.AutoHashMapUnmanaged([2]i32, std.ArrayList(u32)) = .empty,
    wide: std.ArrayList(u32) = .empty,
    /// The voxel worlds among them.
    diggable: std.ArrayList(u32) = .empty,
    /// Those on a height map, which belongs to somebody else.
    mapped: std.ArrayList(u32) = .empty,
    /// Those whose model and places do.
    copied: std.ArrayList(u32) = .empty,
    dug: std.ArrayList(Bounds) = .empty,
    models: std.StringArrayHashMapUnmanaged(Used) = .empty,
    areas: Areas = .{},
    /// What `update` found changed. Whoever holds meshes over it reads and clears it.
    changes: std.ArrayList(Change) = .empty,
    /// Where the next look at each kind's list begins, and at the list here.
    cursors: [std.enums.values(Kind).len]u32 = @splat(0),
    gone_cursor: u32 = 0,
    /// All of the level was seen once.
    started: bool = false,
    tick: u32 = 0,

    pub fn init(allocator: Allocator, shared: Allocator) Sources {
        return .{ .allocator = allocator, .shared = shared, .outside = allocator };
    }

    pub fn deinit(self: *Sources) void {
        self.reset();
        self.list.deinit(self.allocator);
        self.free.deinit(self.allocator);
        self.numbers.deinit(self.allocator);
        self.hot.deinit(self.allocator);
        self.bins.deinit(self.allocator);
        self.wide.deinit(self.allocator);
        self.diggable.deinit(self.allocator);
        self.mapped.deinit(self.allocator);
        self.copied.deinit(self.allocator);
        self.dug.deinit(self.allocator);
        self.models.deinit(self.allocator);
        self.changes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget the level: the next `update` looks at all of it anew.
    pub fn reset(self: *Sources) void {
        for (self.list.items) |*source| if (source.used) self.discard(source);
        self.list.clearRetainingCapacity();
        self.free.clearRetainingCapacity();
        self.numbers.clearRetainingCapacity();
        self.hot.clearRetainingCapacity();
        var bins = self.bins.valueIterator();
        while (bins.next()) |held| held.deinit(self.allocator);
        self.bins.clearRetainingCapacity();
        self.wide.clearRetainingCapacity();
        self.diggable.clearRetainingCapacity();
        self.mapped.clearRetainingCapacity();
        self.copied.clearRetainingCapacity();
        self.changes.clearRetainingCapacity();
        self.areas = .{};
        self.cursors = @splat(0);
        self.gone_cursor = 0;
        self.started = false;
        self.tick = 0;
    }

    /// Bytes it holds, the triangles of its meshes included.
    pub fn memory(self: *const Sources) usize {
        var total = self.list.capacity * @sizeOf(Source) + self.wide.capacity * @sizeOf(u32) + self.hot.capacity * @sizeOf(u32);
        total += self.numbers.capacity() * (@sizeOf(u64) + @sizeOf(u32) + 1);
        var bins = self.bins.valueIterator();
        while (bins.next()) |held| total += held.capacity * @sizeOf(u32) + @sizeOf([2]i32) + @sizeOf(std.ArrayList(u32));
        for (self.models.values()) |used| {
            const model = used.model;
            total += model.positions.len * @sizeOf([3]f32) + model.indices.len * @sizeOf(u32) + model.index.memory();
        }
        for (self.list.items) |*source| if (source.used and source.what == .blocks) {
            total += source.what.blocks.len * @sizeOf(Shape);
        };
        return total + self.sharedMemory();
    }

    /// Of those, what stands in `shared`: the ground of the voxel worlds.
    pub fn sharedMemory(self: *const Sources) usize {
        var total: usize = 0;
        for (self.diggable.items) |index| total += self.list.items[index].voxels.?.memory();
        return total;
    }

    /// Things that are ground or in its way now.
    pub fn count(self: *const Sources) usize {
        var total: usize = 0;
        for (self.list.items) |*source| total += @intFromBool(source.used and source.taken);
        return total;
    }

    /// The box round everything that is solid on one of the layers of `mask`,
    /// or null when nothing is.
    pub fn extent(self: *const Sources, mask: u16) ?Bounds {
        var box: ?Bounds = null;
        for (self.list.items) |*source| {
            if (!source.used or !source.taken or source.what == .volume or !source.isOn(mask)) continue;
            box = if (box) |known| known.join(source.bounds) else source.bounds;
        }
        return box;
    }

    /// Bring the list up to date with the level. The first call takes in all of
    /// it as it stands; the later ones look at a part of it a tick, and at
    /// everything on the move. One that runs out of memory leaves the list as
    /// right as it was, and the next goes on from there.
    pub fn update(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        self.tick +%= 1;
        const first = !self.started;
        try self.refresh(world, reader);
        for (std.enums.values(Kind)) |kind| {
            const entities = entitiesOf(world, kind);
            if (entities.len == 0) continue;
            const cursor = &self.cursors[@backingInt(kind)];
            const looks = if (first) entities.len else @min(entities.len, looks_a_tick);
            var at: usize = if (cursor.* < entities.len) cursor.* else 0;
            for (0..looks) |_| {
                try self.examine(world, reader, .{ .entity = entities[at], .kind = kind }, first);
                at = if (at + 1 == entities.len) 0 else at + 1;
            }
            cursor.* = @intCast(at);
        }
        if (first) {
            self.started = true;
            self.changes.clearRetainingCapacity();
            return;
        }
        try self.dropGone(world);
        try self.visitHot(world, reader);
    }

    /// Take in all of the level as it stands now, for somebody who looks on and
    /// was not there while it changed.
    pub fn updateAll(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        self.tick +%= 1;
        self.started = true;
        try self.refresh(world, reader);
        for (std.enums.values(Kind)) |kind| {
            for (entitiesOf(world, kind)) |entity| try self.examine(world, reader, .{ .entity = entity, .kind = kind }, true);
        }
        for (self.list.items, 0..) |*source, index| {
            if (source.used and !carries(world, source.key)) try self.forget(@intCast(index));
        }
    }

    /// Before ground is built from it, whoever asks: a height map and a voxel
    /// world belong to somebody else, who may have made another of them, or let
    /// go of it, since the last look.
    pub fn refresh(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        try self.followMaps(world, reader);
        try self.followCopies(world, reader);
        try self.followDigs(world, reader);
    }

    /// The land a thing gives is another one now, or gone: let go of the old one,
    /// and take in what is there for whoever asks before the next look.
    fn takeAnew(self: *Sources, world: *const World, reader: *const Reader, index: u32) Allocator.Error!void {
        const key = self.list.items[index].key;
        try self.forget(index);
        if (carries(world, key)) try self.examine(world, reader, key, true);
    }

    /// See what was dug and filled since the last tick. A voxel world changes a
    /// little at a time, and only the ground round each edit is another one.
    fn followDigs(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        var at = self.diggable.items.len;
        while (at > 0) {
            at -= 1;
            const index = self.diggable.items[at];
            const source = &self.list.items[index];
            const voxels = voxelsOf(reader, source.key.entity);
            // Made anew from another seed, size or graph: no chunk of the old land fits it.
            if (voxels == null or voxel_ground.landOf(voxels.?) != source.voxels.?.land) {
                try self.takeAnew(world, reader, index);
                continue;
            }
            // A match goes back to the ground its saves hold: that one keeps its digs.
            if (source.voxels.?.holders > 1 and source.voxels.?.loses(voxels.?)) {
                const own = try source.voxels.?.copy();
                source.voxels.?.letGo();
                source.voxels = own;
                source.what = .{ .shape = own.shape() };
            }
            const ground = source.voxels.?;
            // An edit is taken in when there is room to tell of it, or not at all.
            try self.changes.ensureUnusedCapacity(self.allocator, ground.news(voxels.?));
            self.dug.clearRetainingCapacity();
            try ground.follow(voxels.?, self.allocator, &self.dug);
            const overhang = self.overhangOfGrowth();
            for (self.dug.items) |bounds| {
                var change: Change = .{ .bounds = bounds, .layer = source.layer };
                // A tree goes with the ground it stood on, all of it, and is on the layer of its land.
                if (overhang > 0) {
                    for ([_]usize{ 0, 2 }) |axis| {
                        change.bounds.min[axis] -= overhang;
                        change.bounds.max[axis] += overhang;
                    }
                    change.layer = Change.everywhere;
                }
                self.changes.appendAssumeCapacity(change);
            }
        }
    }

    /// How far what grows on a height map goes past the place it stands on, metres.
    fn overhangOfGrowth(self: *const Sources) f32 {
        var most: f32 = 0;
        for (self.mapped.items) |index| most = @max(most, self.list.items[index].ground.?.overhang);
        return most;
    }

    /// Let go of the height maps that are another one now, or grow something
    /// else, or are gone.
    fn followMaps(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        var at = self.mapped.items.len;
        while (at > 0) {
            at -= 1;
            const index = self.mapped.items[at];
            const key = self.list.items[index].key;
            const read = reader.height_map orelse continue;
            const handle = if (carries(world, key)) read(reader.context, key.entity) else null;
            const ground = self.list.items[index].ground.?;
            const grown = if (handle != null) growthOf(reader, key.entity) else null;
            if (handle == null or handle.?.id != self.list.items[index].map_id or signatureOf(grown) != signatureOf(ground.growth)) {
                try self.takeAnew(world, reader, index);
                continue;
            }
            // The same rules, wherever they stand in the world's memory now.
            ground.growth = grown;
        }
    }

    /// The same for copies: their model or their places may have been read again.
    fn followCopies(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        var at = self.copied.items.len;
        while (at > 0) {
            at -= 1;
            const index = self.copied.items[at];
            const key = self.list.items[index].key;
            const ground = self.list.items[index].copies.?;
            const now = if (carries(world, key)) copiesOf(reader, key.entity) else null;
            if (now == null or now.?.signature != ground.copies.signature) try self.takeAnew(world, reader, index);
        }
    }

    /// Get ready what tiles over `areas` need and is made by many threads at
    /// once. A tile whose ground is not ready makes it itself.
    pub fn prepare(self: *Sources, arena: Allocator, pool: *jobs.Pool, areas: []const Bounds) Allocator.Error!void {
        for (self.diggable.items) |index| {
            const source = &self.list.items[index];
            var over: std.ArrayList(Bounds) = .empty;
            for (areas) |*area| if (source.taken and source.bounds.touches(area)) try over.append(arena, area.*);
            if (over.items.len > 0) try source.voxels.?.prepare(arena, pool, over.items);
        }
    }

    /// Take out what is no longer in the level.
    fn dropGone(self: *Sources, world: *const World) Allocator.Error!void {
        const total = self.list.items.len;
        if (total == 0) return;
        var at: usize = if (self.gone_cursor < total) self.gone_cursor else 0;
        for (0..@min(total, looks_a_tick * 2)) |_| {
            const source = &self.list.items[at];
            if (source.used and !carries(world, source.key)) try self.forget(@intCast(at));
            at = if (at + 1 == total) 0 else at + 1;
        }
        self.gone_cursor = @intCast(at);
    }

    fn examine(self: *Sources, world: *const World, reader: *const Reader, key: Key, first: bool) Allocator.Error!void {
        const known = self.numbers.get(@bitCast(key));
        if (known) |index| if (self.list.items[index].hot) return;
        const seen = self.look(world, reader, key) orelse {
            if (known) |index| try self.forget(index);
            return;
        };
        const index = known orelse try self.add(key);
        const source = &self.list.items[index];
        source.motion = seen.motion;
        if ((source.taken or source.refused) and source.hash == seen.hash and source.pose.near(&seen.pose, source.reach())) return;
        // What stands still by nature is where it was put; the rest has to prove it.
        if (first or (seen.motion == .still and !source.taken)) return self.takeIn(world, reader, index, &seen);
        try self.hot.append(self.allocator, index);
        source.hot = true;
        source.still = 0;
        source.away = 0;
        source.anchor = seen.pose;
        source.anchor_hash = seen.hash;
    }

    fn visitHot(self: *Sources, world: *const World, reader: *const Reader) Allocator.Error!void {
        var at: usize = 0;
        while (at < self.hot.items.len) {
            const index = self.hot.items[at];
            if ((self.tick +% index) % visit_every != 0 or try self.visit(world, reader, index)) {
                at += 1;
                continue;
            }
            _ = self.hot.orderedRemove(at);
        }
    }

    /// Look at a thing on the move. Answers whether it still is.
    fn visit(self: *Sources, world: *const World, reader: *const Reader, index: u32) Allocator.Error!bool {
        const source = &self.list.items[index];
        const seen = self.look(world, reader, source.key) orelse {
            source.hot = false;
            errdefer source.hot = true;
            try self.forget(index);
            return false;
        };
        source.motion = seen.motion;
        if (source.anchor_hash == seen.hash and source.anchor.near(&seen.pose, source.reach())) {
            source.still +|= 1;
        } else {
            source.anchor = seen.pose;
            source.anchor_hash = seen.hash;
            source.still = 0;
        }
        source.away +|= 1;
        if (source.still >= @as(u8, if (seen.motion == .pushed) rest_visits else settle_visits)) {
            const same = source.taken and source.hash == seen.hash and source.pose.near(&seen.pose, source.reach());
            if (!same) try self.takeIn(world, reader, index, &seen);
            source.hot = false;
            return false;
        }
        if (source.taken and source.away >= leave_visits and self.hasLeft(source, &seen.pose) and !isOpening(world, source.key.entity)) try self.takeOut(source, index);
        return true;
    }

    /// Whether it is a door that nobody gets through yet: a gate half way up is
    /// as good as shut.
    fn isOpening(world: *const World, entity: Entity) bool {
        const door = world.getComponent(entity, components.Door) orelse return false;
        if (!door.open or door.settled or !door.enabled) return false;
        const left = math.length3(door.move)[0] * (1 - door.progress);
        return left > @max(door.speed, 0.01) * all_but_open;
    }

    /// True when a thing on the move is no longer about where it was taken in.
    /// One that turns on the spot stays: a turret is in the way whichever way
    /// it looks.
    fn hasLeft(_: *const Sources, source: *const Source, pose: *const Pose) bool {
        var gap: f32 = 0;
        for (source.pose.position, pose.position) |was, is| gap += (is - was) * (is - was);
        const width = @min(source.bounds.max[0] - source.bounds.min[0], source.bounds.max[2] - source.bounds.min[2]);
        return gap > @max(0.25, width * 0.25) * @max(0.25, width * 0.25);
    }

    fn add(self: *Sources, key: Key) Allocator.Error!u32 {
        try self.numbers.ensureUnusedCapacity(self.allocator, 1);
        const index = self.free.pop() orelse index: {
            // Room to let go of every one there is, whatever memory is left.
            try self.free.ensureTotalCapacity(self.allocator, self.list.items.len + 1);
            try self.list.append(self.allocator, undefined);
            break :index @as(u32, @intCast(self.list.items.len - 1));
        };
        self.list.items[index] = .{ .key = key, .used = true };
        self.numbers.putAssumeCapacity(@bitCast(key), index);
        return index;
    }

    /// Drop a thing for good, or leave it as it was when there is no memory to
    /// tell of it.
    fn forget(self: *Sources, index: u32) Allocator.Error!void {
        const source = &self.list.items[index];
        if (source.taken) try self.takeOut(source, index);
        if (source.hot) {
            if (std.mem.indexOfScalar(u32, self.hot.items, index)) |at| _ = self.hot.orderedRemove(at);
        }
        _ = self.numbers.remove(@bitCast(source.key));
        self.letGo(source, index);
        source.* = .{ .key = .{ .entity = world_mod.null_entity, .kind = .collider } };
        self.free.appendAssumeCapacity(index);
    }

    /// Give back the triangles it stands on, and its kind of ground.
    fn letGo(self: *Sources, source: *Source, index: u32) void {
        self.areas.release(source.kindOfGround());
        if (source.voxels != null) {
            if (std.mem.indexOfScalar(u32, self.diggable.items, index)) |at| _ = self.diggable.orderedRemove(at);
        }
        if (source.ground != null) {
            if (std.mem.indexOfScalar(u32, self.mapped.items, index)) |at| _ = self.mapped.orderedRemove(at);
        }
        if (source.copies != null) {
            if (std.mem.indexOfScalar(u32, self.copied.items, index)) |at| _ = self.copied.orderedRemove(at);
        }
        self.discard(source);
    }

    fn discard(self: *Sources, source: *Source) void {
        if (source.model) |model| self.release(model);
        if (source.ground) |ground| self.allocator.destroy(ground);
        if (source.copies) |ground| self.allocator.destroy(ground);
        if (source.voxels) |voxels| voxels.letGo();
        if (source.what == .blocks) self.allocator.free(source.what.blocks);
        source.model = null;
        source.ground = null;
        source.copies = null;
        source.voxels = null;
        source.what = .nothing;
    }

    /// Take it out of the ground, or leave it in when there is no memory to
    /// tell of it.
    fn takeOut(self: *Sources, source: *Source, index: u32) Allocator.Error!void {
        try self.changes.append(self.allocator, source.change());
        self.unbin(source, index);
        source.taken = false;
        self.letGo(source, index);
    }

    /// Make it part of the ground as it is seen now. Without memory for that it
    /// is none, and is looked at again.
    fn takeIn(self: *Sources, world: *const World, reader: *const Reader, index: u32, seen: *const Look) Allocator.Error!void {
        try self.changes.ensureUnusedCapacity(self.allocator, 2);
        try self.diggable.ensureUnusedCapacity(self.allocator, 1);
        try self.mapped.ensureUnusedCapacity(self.allocator, 1);
        try self.copied.ensureUnusedCapacity(self.allocator, 1);
        // The new triangles first: the old ones may be the same. The number of
        // its kind of ground can go to the kind it is now.
        var made: Source = .{ .key = self.list.items[index].key };
        const kind = self.list.items[index].kindOfGround();
        self.areas.release(kind);
        const failed = self.make(world, reader, &made, seen);
        self.areas.hold(kind);
        failed catch |err| {
            self.discard(&made);
            return err;
        };
        const source = &self.list.items[index];
        if (source.taken) {
            self.changes.appendAssumeCapacity(source.change());
            self.unbin(source, index);
        }
        self.letGo(source, index);
        source.taken = false;
        source.hash = seen.hash;
        source.pose = seen.pose;
        source.layer = made.layer;
        source.model = made.model;
        source.ground = made.ground;
        source.copies = made.copies;
        source.map_id = made.map_id;
        source.voxels = made.voxels;
        source.what = made.what;
        self.areas.hold(source.kindOfGround());
        source.bounds = made.bounds;
        source.refused = made.what == .nothing;
        source.boxed = made.boxed;
        if (source.voxels != null) self.diggable.appendAssumeCapacity(index);
        if (source.ground != null) self.mapped.appendAssumeCapacity(index);
        if (source.copies != null) self.copied.appendAssumeCapacity(index);
        if (source.refused) return;
        self.bin(source, index) catch |err| {
            self.unbin(source, index);
            self.letGo(source, index);
            return err;
        };
        source.taken = true;
        self.changes.appendAssumeCapacity(source.change());
    }

    // ─── What a thing looks like ─────────────────────────────────────────────

    fn look(self: *const Sources, world: *const World, reader: *const Reader, key: Key) ?Look {
        _ = self;
        return switch (key.kind) {
            .collider => lookAtCollider(world, reader, key.entity),
            .terrain => lookAtTerrain(world, reader, key.entity),
            .area => lookAtArea(world, reader, key.entity),
            .planet => lookAtVoxels(world, reader, key.entity),
            // An entity with both is a planet.
            .volume => if (world.hasComponent(key.entity, components.Planet)) null else lookAtVoxels(world, reader, key.entity),
            .tiles => lookAtTiles(world, reader, key.entity),
            .copies => lookAtCopies(world, reader, key.entity),
        };
    }

    fn make(self: *Sources, world: *const World, reader: *const Reader, source: *Source, seen: *const Look) Allocator.Error!void {
        const entity = source.key.entity;
        switch (source.key.kind) {
            .collider => if (reader.lay.flat) try self.makeFlat(world, reader, source, seen) else try self.makeCollider(world, reader, source, seen),
            .terrain => try self.makeTerrain(world, reader, source, seen),
            .tiles => try self.makeTiles(reader, source, seen),
            .copies => {
                const copies = copiesOf(reader, entity) orelse return;
                const ground = try self.allocator.create(CopiesGround);
                ground.* = .init(copies, .of(seen.pose.position, seen.pose.rotation, copies.stretch));
                source.copies = ground;
                source.what = .{ .shape = ground.shape() };
            },
            .planet, .volume => {
                const voxels = voxelsOf(reader, entity) orelse return;
                // Physics stands it at its own size, whatever the entity's scale.
                source.voxels = try .create(self.shared, voxels, .of(seen.pose.position, seen.pose.rotation, .{ 1, 1, 1 }));
                source.what = .{ .shape = source.voxels.?.shape() };
            },
            .area => {
                const area = world.getComponent(entity, components.NavArea) orelse return;
                const volume: Volume = .{
                    .centre = seen.pose.position,
                    .axes = if (reader.lay.flat) flatAxes(seen.pose.rotation) else shapes_mod.rotationAxes(seen.pose.rotation),
                    .half = .{ @abs(area.size[0]), @abs(area.size[1]), if (reader.lay.flat) depth else @abs(area.size[2]) },
                    .area = self.kindOf(area),
                };
                const flat = volume.bounds();
                var tall: f32 = 0;
                for (volume.axes, volume.half) |axis, half| tall += @abs(axis[1]) * half;
                source.bounds = .{
                    .min = .{ flat[0], volume.centre[1] - tall, flat[1] },
                    .max = .{ flat[2], volume.centre[1] + tall, flat[3] },
                };
                if (isPlaceable(&source.bounds)) source.what = .{ .volume = volume };
            },
        }
        switch (source.what) {
            .nothing, .volume => {},
            .shape => |*shape| {
                shape.area = self.groundOf(world, entity);
                source.bounds = shape.bounds;
                if (!isPlaceable(&source.bounds)) source.what = .nothing;
            },
            .blocks => |blocks| {
                const area = self.groundOf(world, entity);
                source.bounds = .empty;
                for (blocks) |*block| {
                    block.area = area;
                    source.bounds = source.bounds.join(block.bounds);
                }
                if (isPlaceable(&source.bounds)) return;
                self.allocator.free(blocks);
                source.what = .nothing;
            },
        }
    }

    /// The walls and floors a tile map's solid cells make. Physics stands them
    /// at the entity's place and turn, whatever its scale.
    fn makeTiles(self: *Sources, reader: *const Reader, source: *Source, seen: *const Look) Allocator.Error!void {
        const read = reader.tiles orelse return;
        var boxes: [most_blocks]Block = undefined;
        const found = boxes[0..read(reader.context, source.key.entity, &boxes)];
        if (found.len == 0) return;
        const flat = reader.lay.flat;
        const placement: Placement = if (flat)
            .{ .axes = flatAxes(seen.pose.rotation), .origin = seen.pose.position }
        else
            .of(seen.pose.position, seen.pose.rotation, .{ 1, 1, 1 });
        const blocks = try self.allocator.alloc(Shape, found.len);
        for (blocks, found) |*block, box| {
            var own = placement;
            own.origin = placement.apply(box.centre);
            block.* = .ofBlock(own, .{ least(box.half[0]), least(box.half[1]), if (flat) depth else least(box.half[2]) });
        }
        source.what = .{ .blocks = blocks };
    }

    /// The kind of ground an entity's own collider, terrain or tile map gives.
    fn groundOf(self: *Sources, world: *const World, entity: Entity) u8 {
        const area = world.getComponent(entity, components.NavArea) orelse return areas_mod.plain;
        if (!area.enabled or area.covers != .own_ground) return areas_mod.plain;
        return self.kindOf(area);
    }

    /// The number of the kind of ground an area gives.
    fn kindOf(self: *Sources, area: *const components.NavArea) u8 {
        return if (area.blocked) areas_mod.closed else self.areas.of(area.getName(), area.cost);
    }

    fn makeCollider(self: *Sources, world: *const World, reader: *const Reader, source: *Source, seen: *const Look) Allocator.Error!void {
        const entity = source.key.entity;
        const drawn = world.getComponent(entity, components.MeshRenderer);
        const collider = (world.getComponent(entity, components.Collider) orelse return).withOwnModel(drawn);
        source.layer = reader.layers.indexOrDefault(collider.getLayer());
        const pose = &seen.pose;
        var placement = Placement.of(pose.position, pose.rotation, .{ 1, 1, 1 });
        placement.origin = placement.apply(.{ collider.offset[0], collider.offset[1], collider.offset[2] });
        const scale: [3]f32 = if (collider.scaled) .{ least(pose.scale[0]), least(pose.scale[1]), least(pose.scale[2]) } else .{ 1, 1, 1 };
        for (&placement.axes, scale) |*axis, size| for (axis) |*lane| {
            lane.* *= size;
        };
        switch (collider.shape) {
            .box => source.what = .{ .shape = solidBox(&collider, placement) },
            .sphere => source.what = .{ .shape = .ofPill(placement, least(collider.radius), 0) },
            .capsule => {
                const radius = least(collider.radius);
                source.what = .{ .shape = .ofPill(placement, radius, @max((collider.height - 2 * radius) * 0.5, 0)) };
            },
            // Its top is at the entity's height: the slab it is hangs under it.
            .plane => {
                placement.origin[1] -= plane_half_thickness;
                source.what = .{ .shape = .ofBlock(placement, .{ plane_half_side, plane_half_thickness, plane_half_side }) };
            },
            .mesh, .convex => {
                const model = try self.modelOf(reader, collider.getMesh(), collider.shape == .convex) orelse {
                    source.boxed = true;
                    source.what = .{ .shape = solidBox(&collider, placement) };
                    return;
                };
                source.model = model;
                source.what = .{ .shape = .ofSurface(&model.index, placement) };
                source.what.shape.form.surface.solid = collider.shape == .convex;
            },
        }
        if (collider.one_way) source.what = oneWay(&collider, &placement, .{ least(collider.size[0]), least(collider.size[1]), least(collider.size[2]) }, pose);
    }

    /// A collider as 2D physics has it: turned about z alone, a mesh as its box,
    /// and here as deep as the ground of a side view needs it.
    fn makeFlat(self: *Sources, world: *const World, reader: *const Reader, source: *Source, seen: *const Look) Allocator.Error!void {
        const collider = world.getComponent(source.key.entity, components.Collider) orelse return;
        source.layer = reader.layers.indexOrDefault(collider.getLayer());
        const pose = &seen.pose;
        const scale: [2]f32 = if (collider.scaled) .{ least(pose.scale[0]), least(pose.scale[1]) } else .{ 1, 1 };
        const radius = least(collider.radius * @max(scale[0], scale[1]));
        var placement: Placement = .{ .axes = flatAxes(pose.rotation), .origin = pose.position };
        placement.origin = placement.apply(.{ collider.offset[0] * scale[0], collider.offset[1] * scale[1], 0 });
        switch (collider.shape) {
            .box, .mesh, .convex => source.what = .{ .shape = .ofBlock(placement, .{ least(collider.size[0] * scale[0]), least(collider.size[1] * scale[1]), depth }) },
            .sphere => source.what = .{ .shape = roundOf(&placement, 0, radius) },
            .capsule => {
                const half = @max((collider.height * scale[1] - 2 * radius) * 0.5, 0.001);
                const parts = try self.allocator.alloc(Shape, 3);
                parts[0] = roundOf(&placement, -half, radius);
                parts[1] = .ofBlock(placement, .{ radius, half, depth });
                parts[2] = roundOf(&placement, half, radius);
                source.what = .{ .blocks = parts };
                return;
            },
            .plane => {
                placement.origin[1] -= plane_half_thickness;
                source.what = .{ .shape = .ofBlock(placement, .{ plane_half_side, plane_half_thickness, depth }) };
            },
        }
        if (collider.one_way) source.what = oneWay(collider, &placement, .{ least(collider.size[0] * scale[0]), least(collider.size[1] * scale[1]), depth }, pose);
    }

    fn makeTerrain(self: *Sources, world: *const World, reader: *const Reader, source: *Source, seen: *const Look) Allocator.Error!void {
        const terrain = world.getComponent(source.key.entity, components.Terrain) orelse return;
        const pose = &seen.pose;
        if (terrain.getHeightmap().len > 0) {
            const read = reader.height_map orelse return;
            const handle = read(reader.context, source.key.entity) orelse return;
            const ground = try self.allocator.create(HeightGround);
            // As physics sizes the ground of a map, and what grows on it.
            ground.* = .init(handle.map, .of(terrain.size, terrain.height), .of(pose.position, pose.rotation, height_map_mod.stretchOf(pose.scale)));
            var squares: [height_ground.most_openings]height_ground.Opening = undefined;
            if (reader.openings) |openingsOf| ground.open(openingsOf(reader.context, source.key.entity, &squares));
            if (growthOf(reader, source.key.entity)) |grown| ground.grow(grown);
            source.ground = ground;
            source.map_id = handle.id;
            source.what = .{ .shape = ground.shape() };
            return;
        }
        const model = try self.terrainModel(terrain) orelse return;
        source.model = model;
        source.what = .{ .shape = .ofSurface(&model.index, .of(pose.position, pose.rotation, pose.scale)) };
    }

    // ─── Triangles ───────────────────────────────────────────────────────────

    /// The triangles of a collider's file, kept from the first use.
    fn modelOf(self: *Sources, reader: *const Reader, spec: []const u8, wrapped: bool) Allocator.Error!?*Model {
        if (spec.len == 0 or spec.len > components.collider_mod.max_mesh_len) return null;
        var name: [components.collider_mod.max_mesh_len + 2]u8 = undefined;
        const key = std.fmt.bufPrint(&name, "{s}{s}", .{ if (wrapped) "c:" else "m:", spec }) catch unreachable;
        if (self.models.getPtr(key)) |used| {
            used.users += 1;
            return used.model;
        }
        const read = reader.geometry orelse return null;
        const geometry = read(reader.context, spec) orelse return null;
        if (wrapped) if (try hull_mod.wrap(self.outside, geometry.positions)) |hull| {
            var own = hull;
            errdefer own.deinit(self.outside);
            return try self.keepModel(key, own.positions, own.indices);
        };
        const positions = try self.outside.dupe([3]f32, geometry.positions);
        errdefer self.outside.free(positions);
        const indices = try self.outside.dupe(u32, geometry.indices);
        errdefer self.outside.free(indices);
        return try self.keepModel(key, positions, indices);
    }

    /// The hills a `Terrain` without a height map makes, by the numbers physics
    /// makes them with (`ops/procgen_ops.zig`).
    fn terrainModel(self: *Sources, terrain: *const components.Terrain) Allocator.Error!?*Model {
        const params: terrain_gen.TerrainParams = .{
            .size = @max(terrain.size, 0.1),
            .resolution = std.math.clamp(terrain.resolution, 2, 256),
            .height_scale = terrain.height * 0.5,
            .frequency = @max(terrain.frequency, 0.0001),
            .octaves = std.math.clamp(terrain.octaves, 1, 8),
            .seed = terrain.seed,
        };
        var hasher = std.hash.Wyhash.init(0);
        inline for (@typeInfo(terrain_gen.TerrainParams).@"struct".field_names) |field| hasher.update(std.mem.asBytes(&@field(params, field)));
        var name: [32]u8 = undefined;
        const key = std.fmt.bufPrint(&name, "t:{x}", .{hasher.final()}) catch unreachable;
        if (self.models.getPtr(key)) |used| {
            used.users += 1;
            return used.model;
        }
        // Its maker leaves behind what it had when memory runs out: that goes
        // with the arena.
        var scratch = std.heap.ArenaAllocator.init(self.outside);
        defer scratch.deinit();
        const mesh = try terrain_gen.generateTerrain(scratch.allocator(), params);
        const positions = try self.outside.alloc([3]f32, mesh.vertices.len);
        errdefer self.outside.free(positions);
        for (positions, mesh.vertices) |*point, vertex| point.* = .{ vertex.px, vertex.py, vertex.pz };
        const indices = try self.outside.dupe(u32, mesh.indices);
        errdefer self.outside.free(indices);
        return try self.keepModel(key, positions, indices);
    }

    fn keepModel(self: *Sources, key: []const u8, positions: [][3]f32, indices: []u32) Allocator.Error!*Model {
        try self.models.ensureUnusedCapacity(self.allocator, 1);
        const model = try self.outside.create(Model);
        errdefer self.outside.destroy(model);
        const name = try self.outside.dupe(u8, key);
        errdefer self.outside.free(name);
        model.* = .{
            .key = name,
            .positions = positions,
            .indices = indices,
            .index = try .init(self.outside, positions, indices),
        };
        self.models.putAssumeCapacity(name, .{ .model = model, .users = 1 });
        return model;
    }

    fn release(self: *Sources, model: *Model) void {
        const used = self.models.getPtr(model.key).?;
        used.users -= 1;
        if (used.users > 0) return;
        _ = self.models.swapRemove(model.key);
        model.letGo(self.outside);
    }

    /// Forget the triangles of a file that changed on disk: what stands on them
    /// is looked at again. A path that can't be read right drops all of them.
    pub fn invalidateFile(self: *Sources, path: []const u8) Allocator.Error!void {
        // All of them or none.
        try self.changes.ensureUnusedCapacity(self.allocator, self.list.items.len);
        const file = fileOf(path);
        for (self.list.items, 0..) |*source, index| {
            if (!source.used) continue;
            if (source.key.kind == .tiles or source.boxed) {
                // Which file it was made from is not kept: it is looked at anew.
                source.hash = 0;
                source.refused = false;
            }
            const model = source.model orelse continue;
            if (!std.mem.eql(u8, fileOf(model.key[2..]), file)) continue;
            if (source.taken) try self.takeOut(source, @intCast(index));
            source.hash = 0;
            source.refused = false;
        }
    }

    // ─── Bins ────────────────────────────────────────────────────────────────

    fn bin(self: *Sources, source: *Source, index: u32) Allocator.Error!void {
        const range = [4]i32{
            settings_mod.floorCell(source.bounds.min[0], bin_side),
            settings_mod.floorCell(source.bounds.min[2], bin_side),
            settings_mod.floorCell(source.bounds.max[0], bin_side),
            settings_mod.floorCell(source.bounds.max[2], bin_side),
        };
        if (range[2] - range[0] >= most_bins or range[3] - range[1] >= most_bins) {
            source.bins = null;
            return self.wide.append(self.allocator, index);
        }
        source.bins = range;
        var z = range[1];
        while (z <= range[3]) : (z += 1) {
            var x = range[0];
            while (x <= range[2]) : (x += 1) {
                const found = try self.bins.getOrPut(self.allocator, .{ x, z });
                if (!found.found_existing) found.value_ptr.* = .empty;
                try found.value_ptr.append(self.allocator, index);
            }
        }
    }

    fn unbin(self: *Sources, source: *const Source, index: u32) void {
        const range = source.bins orelse {
            if (std.mem.indexOfScalar(u32, self.wide.items, index)) |at| _ = self.wide.swapRemove(at);
            return;
        };
        var z = range[1];
        while (z <= range[3]) : (z += 1) {
            var x = range[0];
            while (x <= range[2]) : (x += 1) {
                const found = self.bins.getPtr(.{ x, z }) orelse continue;
                if (std.mem.indexOfScalar(u32, found.items, index)) |at| _ = found.swapRemove(at);
                if (found.items.len > 0) continue;
                found.deinit(self.allocator);
                _ = self.bins.remove(.{ x, z });
            }
        }
    }

    /// The lists with everything that may touch `bounds`: those of the bins it
    /// lies in, and the wide one. One thing can be in several.
    fn listsOver(self: *const Sources, bounds: *const Bounds) Lists {
        const low = [2]i32{ settings_mod.floorCell(bounds.min[0], bin_side), settings_mod.floorCell(bounds.min[2], bin_side) };
        return .{
            .sources = self,
            .low = low,
            .high = .{
                @min(settings_mod.floorCell(bounds.max[0], bin_side), low[0] + 256),
                @min(settings_mod.floorCell(bounds.max[2], bin_side), low[1] + 256),
            },
            .at = low,
        };
    }

    const Lists = struct {
        sources: *const Sources,
        low: [2]i32,
        high: [2]i32,
        at: [2]i32,
        done: bool = false,

        fn next(self: *Lists) ?[]const u32 {
            while (self.at[1] <= self.high[1]) {
                const here = self.at;
                self.at[0] += 1;
                if (self.at[0] > self.high[0]) self.at = .{ self.low[0], self.at[1] + 1 };
                if (self.sources.bins.getPtr(here)) |held| return held.items;
            }
            if (self.done) return null;
            self.done = true;
            return self.sources.wide.items;
        }
    };

    /// Whether something solid is on the straight line from one point to
    /// another, on one of the layers of `mask` (`Shape.isBetween`). `own` and
    /// what is under it do not count. Reads only, as `near` does.
    pub fn isBetween(self: *const Sources, world: *const World, from: [3]f32, to: [3]f32, mask: u16, own: Entity) bool {
        var line: Bounds = .{ .min = from, .max = from };
        line.add(to);
        var lists = self.listsOver(&line);
        while (lists.next()) |list| for (list) |index| {
            const source = &self.list.items[index];
            if (!source.taken or !source.isOn(mask) or !source.bounds.touches(&line)) continue;
            const is_between = switch (source.what) {
                .nothing, .volume => false,
                .shape => |*shape| shape.isBetween(from, to),
                .blocks => |blocks| for (blocks) |*block| {
                    if (block.bounds.touches(&line) and block.isBetween(from, to)) break true;
                } else false,
            };
            if (is_between and !hierarchy.isDescendant(world, own, source.key.entity)) return true;
        };
        return false;
    }

    /// How far something solid, with what is under it, reaches from a place:
    /// metres to its farther side along x, down to its foot, and to its farther
    /// side along z, `most` of each at the most. Nothing for what is not solid,
    /// such as whoever walks.
    pub fn sizeFrom(self: *const Sources, world: *const World, own: Entity, place: [3]f32, mask: u16, most: f32) [3]f32 {
        var size: [3]f32 = .{ 0, 0, 0 };
        if (own == world_mod.null_entity or goesAbout(world, own)) return size;
        const has_parts = if (world.getChildren(own)) |parts| parts.len > 0 else false;
        var round: Bounds = .{ .min = place, .max = place };
        for (&round.min, &round.max) |*low, *high| {
            low.* -= most;
            high.* += most;
        }
        var lists = self.listsOver(&round);
        while (lists.next()) |list| for (list) |index| {
            const source = &self.list.items[index];
            if (!source.taken or source.what == .volume or !source.isOn(mask) or !source.bounds.touches(&round)) continue;
            const low = source.bounds.min;
            const high = source.bounds.max;
            const sides = [3]f32{ @max(place[0] - low[0], high[0] - place[0]), place[1] - low[1], @max(place[2] - low[2], high[2] - place[2]) };
            if (sides[0] <= size[0] and sides[1] <= size[1] and sides[2] <= size[2]) continue;
            const is_own = source.key.entity == own or (has_parts and hierarchy.isDescendant(world, own, source.key.entity));
            if (is_own) for (&size, sides) |*lane, side| {
                lane.* = @min(@max(lane.*, side), most);
            };
        };
        return size;
    }

    /// Everything that touches `bounds` and is on one of the layers of `mask`
    /// (a bit each), made with `arena`. Reads only, so any thread may ask while
    /// nothing updates.
    pub fn near(self: *const Sources, arena: Allocator, bounds: *const Bounds, mask: u16) Allocator.Error!Near {
        var found: std.ArrayList(u32) = .empty;
        var lists = self.listsOver(bounds);
        while (lists.next()) |list| try found.appendSlice(arena, list);
        // One thing lies in several bins, and the bins are in no order that
        // two machines need share.
        std.mem.sort(u32, found.items, self, before);
        var shapes: std.ArrayList(*const Shape) = .empty;
        var volumes: std.ArrayList(Volume) = .empty;
        var last: ?u32 = null;
        for (found.items) |index| {
            if (last != null and last.? == index) continue;
            last = index;
            const source = &self.list.items[index];
            if (!source.taken or !source.bounds.touches(bounds)) continue;
            switch (source.what) {
                .nothing => {},
                .shape => |*shape| if (source.isOn(mask)) try shapes.append(arena, shape),
                .blocks => |blocks| if (source.isOn(mask)) for (blocks) |*block| {
                    if (block.bounds.touches(bounds)) try shapes.append(arena, block);
                },
                .volume => |volume| try volumes.append(arena, volume),
            }
        }
        // A small area inside a big one is laid over it: a road through mud.
        std.mem.sort(Volume, volumes.items, {}, biggerFirst);
        return .{ .shapes = shapes.items, .volumes = volumes.items };
    }

    fn before(self: *const Sources, left: u32, right: u32) bool {
        return @as(u64, @bitCast(self.list.items[left].key)) < @as(u64, @bitCast(self.list.items[right].key));
    }

    fn biggerFirst(_: void, left: Volume, right: Volume) bool {
        return left.half[0] * left.half[1] * left.half[2] > right.half[0] * right.half[1] * right.half[2];
    }
};

/// The slab a `plane` collider is, as `physics/jolt_world.zig` builds it.
const plane_half_side = 500;
const plane_half_thickness = 0.5;

/// No side of a body is thinner than this, for physics and so for the mesh.
fn least(value: f32) f32 {
    return @max(@abs(value), 0.001);
}

/// The turn about z a rotation carries, all that a side view keeps of it: where
/// a step along x, y and z goes.
fn flatAxes(rotation: [4]f32) [3][3]f32 {
    var cosine = 1 - 2 * (rotation[1] * rotation[1] + rotation[2] * rotation[2]);
    var sine = 2 * (rotation[3] * rotation[2] + rotation[0] * rotation[1]);
    const length = @sqrt(cosine * cosine + sine * sine);
    if (length > 1e-6) {
        cosine /= length;
        sine /= length;
    } else {
        cosine = 1;
        sine = 0;
    }
    return .{ .{ cosine, sine, 0 }, .{ -sine, cosine, 0 }, .{ 0, 0, 1 } };
}

/// Something round in a side view, `up` along the placement's y: a roll that
/// lies along z.
fn roundOf(placement: *const Placement, up: f32, radius: f32) Shape {
    const across = placement.axes[0];
    const along = placement.axes[1];
    return .ofPill(.{
        .axes = .{ across, .{ 0, 0, 1 }, .{ -along[0], -along[1], 0 } },
        .origin = placement.apply(.{ 0, up, 0 }),
    }, radius, depth);
}

fn solidBox(collider: *const components.Collider, placement: Placement) Shape {
    return .ofBlock(placement, .{ least(collider.size[0]), least(collider.size[1]), least(collider.size[2]) });
}

/// A thing solid from one side only. Held up from above it is a skin to stand
/// on that nothing under it bumps into; any other way round it is no ground.
fn oneWay(collider: *const components.Collider, placement: *const Placement, half: [3]f32, pose: *const Pose) Source.What {
    const turn = Placement.of(.{ 0, 0, 0 }, pose.rotation, .{ 1, 1, 1 });
    const normal = [3]f32{ collider.one_way_normal[0], collider.one_way_normal[1], collider.one_way_normal[2] };
    if (!(turn.apply(normal)[1] > 0.7) or collider.shape != .box) return .nothing;
    var face: usize = 0;
    for (normal, 0..) |lane, axis| if (@abs(lane) > @abs(normal[face])) {
        face = axis;
    };
    var middle = [3]f32{ 0, 0, 0 };
    middle[face] = if (normal[face] < 0) -half[face] else half[face];
    var skin = half;
    skin[face] = 0.0005;
    var top = placement.*;
    top.origin = placement.apply(middle);
    return .{ .shape = .ofBlock(top, skin) };
}

/// True when the bounds are numbers a mesh can hold.
fn isPlaceable(bounds: *const Bounds) bool {
    for (bounds.min, bounds.max) |low, high| {
        if (!(low <= high) or !(@abs(low) <= settings_mod.max_coordinate) or !(@abs(high) <= settings_mod.max_coordinate)) return false;
    }
    return true;
}

/// The file of an asset reference, without the `#Part`.
fn fileOf(spec: []const u8) []const u8 {
    return spec[0 .. std.mem.indexOfScalar(u8, spec, '#') orelse spec.len];
}

fn entitiesOf(world: *const World, kind: Kind) []const Entity {
    return switch (kind) {
        .collider => world.entitiesWith(components.Collider),
        .terrain => world.entitiesWith(components.Terrain),
        .area => world.entitiesWith(components.NavArea),
        .planet => world.entitiesWith(components.Planet),
        .volume => world.entitiesWith(components.TerrainVolume),
        .tiles => world.entitiesWith(components.Tilemap),
        .copies => world.entitiesWith(components.ModelScatter),
    };
}

pub fn voxelsOf(reader: *const Reader, entity: Entity) ?*const ChunkWorld {
    // Physics has no such thing in 2D.
    if (reader.lay.flat) return null;
    const read = reader.voxels orelse return null;
    return read(reader.context, entity);
}

/// What grows solid on an entity's height map.
fn growthOf(reader: *const Reader, entity: Entity) ?height_ground.Growth {
    const read = reader.growth orelse return null;
    return read(reader.context, entity);
}

/// The copies of an entity's model that are solid.
fn copiesOf(reader: *const Reader, entity: Entity) ?copies_ground.Copies {
    if (reader.lay.flat) return null;
    const read = reader.copies orelse return null;
    return read(reader.context, entity);
}

fn signatureOf(grown: ?height_ground.Growth) u64 {
    return if (grown) |some| some.signature else 0;
}

fn carries(world: *const World, key: Key) bool {
    if (!world.isAlive(key.entity)) return false;
    return switch (key.kind) {
        .collider => world.hasComponent(key.entity, components.Collider),
        .terrain => world.hasComponent(key.entity, components.Terrain),
        .area => world.hasComponent(key.entity, components.NavArea),
        .planet => world.hasComponent(key.entity, components.Planet),
        .volume => world.hasComponent(key.entity, components.TerrainVolume),
        .tiles => world.hasComponent(key.entity, components.Tilemap),
        .copies => world.hasComponent(key.entity, components.ModelScatter),
    };
}

fn poseOf(world: *const World, reader: *const Reader, entity: Entity) Pose {
    const transform = world_matrices.transformOf(world, entity);
    return .{
        .position = reader.lay.on(.{ transform.position[0], transform.position[1], transform.position[2] }),
        .rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] },
        .scale = .{ transform.scale[0], transform.scale[1], transform.scale[2] },
    };
}

/// True for a part of something that walks or rides: it is never ground, and
/// not in its own way.
fn goesAbout(world: *const World, entity: Entity) bool {
    var at = entity;
    for (0..hierarchy.max_depth) |_| {
        if (world.hasComponent(at, components.CharacterBody) or world.hasComponent(at, components.NavAgent)) return true;
        if (world.getComponent(at, components.Mover)) |mover| {
            if (mover.enabled and mover.mode != .look_at) return true;
        }
        at = world.getParent(at) orelse return false;
    }
    return false;
}

fn hashArea(hasher: *std.hash.Wyhash, world: *const World, entity: Entity) void {
    const area = world.getComponent(entity, components.NavArea) orelse return;
    hasher.update(area.getName());
    hasher.update(std.mem.asBytes(&area.size));
    hasher.update(std.mem.asBytes(&area.cost));
    hasher.update(&.{ @backingInt(area.covers), @intFromBool(area.blocked), @intFromBool(area.enabled) });
}

fn lookAtCollider(world: *const World, reader: *const Reader, entity: Entity) ?Look {
    const collider = world.getComponent(entity, components.Collider) orelse return null;
    if (!collider.enabled) return null;
    // Without a body it is scenery: physics lets everybody through it.
    const body = world.getComponent(entity, components.RigidBody) orelse return null;
    if (body.is_trigger or !world.hasComponent(entity, Transform)) return null;
    const motion: Motion = switch (body.motion) {
        .static => .still,
        .kinematic => .driven,
        .dynamic => .pushed,
    };
    const pose = poseOf(world, reader, entity);
    if (motion == .pushed and isPebble(collider, if (collider.scaled) pose.scale else .{ 1, 1, 1 })) return null;
    if (goesAbout(world, entity)) return null;
    var hasher = std.hash.Wyhash.init(1);
    hasher.update(&.{ @backingInt(collider.shape), @intFromBool(collider.scaled), @intFromBool(collider.one_way) });
    hasher.update(std.mem.asBytes(&[_]f32{
        collider.size[0],           collider.size[1],           collider.size[2],           collider.radius,
        collider.offset[0],         collider.offset[1],         collider.offset[2],         collider.height,
        collider.one_way_normal[0], collider.one_way_normal[1], collider.one_way_normal[2],
    }));
    hasher.update(collider.getLayer());
    if (collider.shape.fromMesh()) {
        hasher.update(collider.getMesh());
        if (collider.mesh_len == 0) if (world.getComponent(entity, components.MeshRenderer)) |drawn| hasher.update(drawn.getMesh());
    }
    hashArea(&hasher, world, entity);
    return .{ .hash = hasher.final(), .pose = pose, .motion = motion };
}

/// True for a thing so small that nobody walks round it.
fn isPebble(collider: *const components.Collider, scale: [3]f32) bool {
    const most = @max(@abs(scale[0]), @abs(scale[1]), @abs(scale[2]));
    return switch (collider.shape) {
        .box => @max(collider.size[0] * @abs(scale[0]), collider.size[1] * @abs(scale[1]), collider.size[2] * @abs(scale[2])) * 2 < pebble,
        .sphere => collider.radius * most * 2 < pebble,
        .capsule => @max(collider.radius * 2, collider.height) * most < pebble,
        .plane, .mesh, .convex => false,
    };
}

fn lookAtTerrain(world: *const World, reader: *const Reader, entity: Entity) ?Look {
    if (reader.lay.flat) return null;
    const terrain = world.getComponent(entity, components.Terrain) orelse return null;
    var hasher = std.hash.Wyhash.init(2);
    hasher.update(std.mem.asBytes(&[_]f32{ terrain.size, terrain.height }));
    if (terrain.getHeightmap().len > 0) {
        const read = reader.height_map orelse return null;
        const handle = read(reader.context, entity) orelse return null;
        // The map's number and not its address: the address is another one on every machine.
        hasher.update(std.mem.asBytes(&handle.id));
        var squares: [height_ground.most_openings]height_ground.Opening = undefined;
        const open = if (reader.openings) |openingsOf| openingsOf(reader.context, entity, &squares) else squares[0..0];
        if (open.len > 0) hasher.update(std.mem.asBytes(&opening_mod.digestOf(open)));
        const grown = signatureOf(growthOf(reader, entity));
        if (grown != 0) hasher.update(std.mem.asBytes(&grown));
    } else {
        hasher.update(std.mem.asBytes(&[_]f32{terrain.frequency}));
        hasher.update(std.mem.asBytes(&[_]u32{ terrain.resolution, terrain.octaves, @bitCast(terrain.seed) }));
    }
    hashArea(&hasher, world, entity);
    return .{ .hash = hasher.final(), .pose = poseOf(world, reader, entity) };
}

fn lookAtTiles(world: *const World, reader: *const Reader, entity: Entity) ?Look {
    const map = world.getComponent(entity, components.Tilemap) orelse return null;
    // One with a `Collider` of its own is solid as that says.
    if (map.solid == .none or world.hasComponent(entity, components.Collider) or goesAbout(world, entity)) return null;
    var hasher = std.hash.Wyhash.init(5);
    hasher.update(map.getMap());
    hasher.update(&.{@backingInt(map.solid)});
    hasher.update(std.mem.asBytes(&[_]i32{ map.solid_first, map.solid_last }));
    hasher.update(std.mem.asBytes(&[_]f32{ map.solid_depth, map.cell_size[0], map.cell_size[1] }));
    hasher.update(std.mem.asBytes(&map.edit_revision));
    hashArea(&hasher, world, entity);
    return .{ .hash = hasher.final(), .pose = poseOf(world, reader, entity) };
}

fn lookAtCopies(world: *const World, reader: *const Reader, entity: Entity) ?Look {
    const copies = copiesOf(reader, entity) orelse return null;
    var hasher = std.hash.Wyhash.init(6);
    hasher.update(std.mem.asBytes(&copies.signature));
    hashArea(&hasher, world, entity);
    return .{ .hash = hasher.final(), .pose = poseOf(world, reader, entity) };
}

/// The voxels as they are generated: what is dug in them is followed apart.
fn lookAtVoxels(world: *const World, reader: *const Reader, entity: Entity) ?Look {
    const voxels = voxelsOf(reader, entity) orelse return null;
    var hasher = std.hash.Wyhash.init(4);
    const land = voxel_ground.landOf(voxels);
    hasher.update(std.mem.asBytes(&land));
    hashArea(&hasher, world, entity);
    return .{ .hash = hasher.final(), .pose = poseOf(world, reader, entity) };
}

fn lookAtArea(world: *const World, reader: *const Reader, entity: Entity) ?Look {
    const area = world.getComponent(entity, components.NavArea) orelse return null;
    if (!area.enabled or area.covers != .box) return null;
    var hasher = std.hash.Wyhash.init(3);
    hashArea(&hasher, world, entity);
    return .{ .hash = hasher.final(), .pose = poseOf(world, reader, entity) };
}

test {
    _ = @import("sources_tests.zig");
}
