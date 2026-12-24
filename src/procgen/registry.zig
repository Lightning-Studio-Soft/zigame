//! **The side table behind the `Planet` and `TerrainVolume` components**
//! (docs/PROCGEN.md): one `Instance` per entity — its
//! parsed graph, its chunk world, the file paths it was built from and the
//! material fallback — owned by the Session and read by the renderer, the
//! debug draw and the physics sync. A component holds numbers and paths only
//! (AGENTS.md → "runtime handles live in a side table keyed by entity").
//!
//! Core tier: no I/O here. The ops layer reads the files and decides when an
//! instance is rebuilt (`Instance.signature` says what it was built from).
const std = @import("std");
const graph_mod = @import("graph.zig");
const chunk_world = @import("chunk_world.zig");
const terrain_window = @import("terrain_window.zig");
const opening_mod = @import("../terrain/opening.zig");
const wfc = @import("wfc.zig");

const Graph = graph_mod.Graph;
const ChunkWorld = chunk_world.ChunkWorld;
const ChunkKey = chunk_world.ChunkKey;
/// The ECS entity id: what the side table is keyed by.
pub const Entity = @import("../ecs/sparse_set.zig").Entity;

/// One entity's live world.
pub const Instance = struct {
    entity: Entity,
    /// Never the same twice in a registry: one made again for its entity is
    /// another.
    serial: u64,
    /// The ground whose place it took while a game of 1.0.0 played, as long as some of that goes
    /// on being seen and stood on (`goOnFrom`).
    before: ?*Instance = null,
    /// Those chunks, the finest there are, by the keys they have in both.
    kept: []const ChunkKey = &.{},
    /// The edits it had from its file.
    came_with: usize = 0,
    /// Who has it: the table, or what is set aside, and every ground it is `before`.
    holders: u32 = 1,
    graph: Graph,
    world: ChunkWorld,
    /// The spec, the graph text and the edit file the instance was built
    /// from — equal means nothing to rebuild.
    signature: u64,
    /// The window in a height map that `world`'s ground is, and the terrain that
    /// is left open there: a volume with `cuts_terrain`. The instance's own.
    window: ?*terrain_window.Window = null,
    terrain: Entity = 0,
    /// The component's `material`: what a biome the graph names no material
    /// for is drawn with.
    fallback_material: [96]u8 = @splat(0),
    fallback_len: u8 = 0,
    cast_shadows: bool = true,
    receive_shadows: bool = true,
    collision: bool = true,
    /// The graph file's project-relative path ("" is the default graph).
    graph_path: [128]u8 = @splat(0),
    graph_path_len: u8 = 0,
    /// The edit log's project-relative path, when it has one.
    edits_path: [128]u8 = @splat(0),
    edits_path_len: u8 = 0,
    /// Edits made since the log was last written to its file.
    edits_dirty: bool = false,
    /// It was here when a trial began (`Registry.beginTrial`).
    before_trial: bool = false,
    /// The structures' tile set file (`assets/<name>.wfc.json`), when it
    /// names one, and the tile set read from it — the world's structures
    /// borrow it, so it lives here, as long as the instance.
    structures_path: [128]u8 = @splat(0),
    structures_path_len: u8 = 0,
    tileset: ?wfc.TileSet = null,

    pub fn fallbackMaterial(self: *const Instance) []const u8 {
        return self.fallback_material[0..self.fallback_len];
    }

    pub fn setFallbackMaterial(self: *Instance, name: []const u8) void {
        const len = @min(name.len, self.fallback_material.len);
        @memcpy(self.fallback_material[0..len], name[0..len]);
        self.fallback_len = @intCast(len);
    }

    pub fn graphPath(self: *const Instance) []const u8 {
        return self.graph_path[0..self.graph_path_len];
    }

    pub fn setGraphPath(self: *Instance, path: []const u8) void {
        const len = @min(path.len, self.graph_path.len);
        @memcpy(self.graph_path[0..len], path[0..len]);
        self.graph_path_len = @intCast(len);
    }

    pub fn editsPath(self: *const Instance) []const u8 {
        return self.edits_path[0..self.edits_path_len];
    }

    pub fn setEditsPath(self: *Instance, path: []const u8) void {
        const len = @min(path.len, self.edits_path.len);
        @memcpy(self.edits_path[0..len], path[0..len]);
        self.edits_path_len = @intCast(len);
    }

    pub fn structuresPath(self: *const Instance) []const u8 {
        return self.structures_path[0..self.structures_path_len];
    }

    pub fn setStructuresPath(self: *Instance, path: []const u8) void {
        const len = @min(path.len, self.structures_path.len);
        @memcpy(self.structures_path[0..len], path[0..len]);
        self.structures_path_len = @intCast(len);
    }

    /// Stand `set`'s structures on the world (the instance keeps the set).
    pub fn setTileSet(self: *Instance, set: ?wfc.TileSet) error{OutOfMemory}!void {
        self.world.clearStructures();
        self.tileset = set;
        if (self.tileset) |*kept| try self.world.placeStructures(kept);
    }

    /// The ground that one sees and stands on in the chunk at `key`: its own, or the one
    /// before it.
    pub fn groundAt(self: *const Instance, key: ChunkKey) *const Instance {
        const before = self.before orelse return self;
        for (self.kept) |kept| if (kept.eql(key)) return if (self.isChangedIn(kept)) self else before;
        return self;
    }

    /// Whether the camera still wants one of the chunks that are the ground before.
    pub fn isInSight(self: *const Instance) bool {
        for (self.kept) |key| if (self.world.wants(key)) return true;
        return false;
    }

    /// Whether somebody dug or filled there, beyond what its file says.
    fn isChangedIn(self: *const Instance, key: ChunkKey) bool {
        const changes = self.world.edits.slice();
        for (changes[@min(self.came_with, changes.len)..]) |change| if (self.world.editTouches(change, key)) return true;
        return false;
    }

    /// The material a biome id is drawn with: the graph's, else the fallback.
    pub fn materialFor(self: *const Instance, biome: u8) []const u8 {
        return self.graph.materialName(biome) orelse self.fallbackMaterial();
    }
};

/// Every live instance, by entity.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    instances: std.AutoHashMapUnmanaged(Entity, *Instance) = .empty,
    /// Bumped whenever an instance is made or dropped, so a reader knows to
    /// look again.
    revision: u32 = 0,
    on_trial: bool = false,
    /// What was replaced or dropped since `beginTrial`, and may come back.
    aside: std.ArrayList(*Instance) = .empty,
    /// Instances made so far.
    made: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        self.keepTrial();
        self.aside.deinit(self.allocator);
        var instances = self.instances.valueIterator();
        while (instances.next()) |instance| self.letGo(instance.*);
        self.instances.deinit(self.allocator);
        self.* = undefined;
    }

    /// Make the instance for `entity` from a parsed graph (ownership of the
    /// graph moves in), replacing any it had.
    pub fn create(self: *Registry, entity: Entity, graph: Graph, spec: chunk_world.Spec, options: chunk_world.Options, signature: u64) error{OutOfMemory}!*Instance {
        var owned_graph = graph;
        errdefer owned_graph.deinit();
        const instance = try self.allocator.create(Instance);
        errdefer self.allocator.destroy(instance);
        instance.* = .{
            .entity = entity,
            .serial = self.made + 1,
            .graph = owned_graph,
            .world = undefined,
            .signature = signature,
        };
        instance.world = try ChunkWorld.init(self.allocator, &instance.graph, spec, options);
        errdefer instance.world.deinit();
        if (self.instances.fetchRemove(entity)) |old| self.retire(old.value);
        try self.instances.put(self.allocator, entity, instance);
        self.revision +%= 1;
        self.made += 1;
        return instance;
    }

    /// The instance for `entity`, or null.
    pub fn get(self: *const Registry, entity: Entity) ?*Instance {
        return self.instances.get(entity);
    }

    /// Drop `entity`'s instance, if any.
    pub fn remove(self: *Registry, entity: Entity) void {
        if (self.instances.fetchRemove(entity)) |old| {
            self.retire(old.value);
            self.revision +%= 1;
        }
    }

    /// Drop every instance.
    pub fn clear(self: *Registry) void {
        var instances = self.instances.valueIterator();
        while (instances.next()) |instance| self.retire(instance.*);
        self.instances.clearRetainingCapacity();
        self.revision +%= 1;
    }

    /// **From now on what is replaced or dropped is set aside**, not destroyed,
    /// until `undoTrial` or `keepTrial`: a chunk of the agent's Lua that fails
    /// gets each world back with what it had built (`ops/lua_take_back.zig`).
    pub fn beginTrial(self: *Registry) error{OutOfMemory}!void {
        self.keepTrial();
        try self.aside.ensureTotalCapacity(self.allocator, self.instances.count());
        self.on_trial = true;
        var instances = self.instances.valueIterator();
        while (instances.next()) |instance| instance.*.before_trial = true;
    }

    /// What was set aside is gone for good.
    pub fn keepTrial(self: *Registry) void {
        for (self.aside.items) |instance| {
            // Whoever else has it may put it back (`putBack`).
            instance.before_trial = false;
            self.letGo(instance);
        }
        self.endTrial();
    }

    /// The instances are the ones there were when the trial began.
    pub fn undoTrial(self: *Registry) void {
        if (!self.on_trial) return;
        while (self.madeSince()) |entity| self.remove(entity);
        // No more of them than there were, so there is room.
        for (self.aside.items) |instance| self.instances.putAssumeCapacity(instance.entity, instance);
        if (self.aside.items.len > 0) self.revision +%= 1;
        self.endTrial();
    }

    fn endTrial(self: *Registry) void {
        self.on_trial = false;
        self.aside.clearRetainingCapacity();
        var instances = self.instances.valueIterator();
        while (instances.next()) |instance| instance.*.before_trial = false;
    }

    fn madeSince(self: *const Registry) ?Entity {
        var instances = self.instances.valueIterator();
        while (instances.next()) |instance| {
            if (!instance.*.before_trial) return instance.*.entity;
        }
        return null;
    }

    /// **`instance` goes on from `before`**, which it took the place of while a game of 1.0.0
    /// played: what stands right before the camera (within `reach` of `camera`, in its own space)
    /// stays the ground it was, to see and to stand on, until the camera has left all of it
    /// (`leaveBehind`). A chunk that either has nothing in is the new one's, and so is one that
    /// somebody dug in. `before` is held (`hold`), and is the caller's no more.
    pub fn goOnFrom(self: *Registry, instance: *Instance, before: *Instance, camera: [3]f32, reach: f32) error{OutOfMemory}!void {
        errdefer self.letGo(before);
        try instance.world.updateNear(camera, reach);
        var kept: std.ArrayList(ChunkKey) = .empty;
        defer kept.deinit(self.allocator);
        // However often it changes in one place, it goes on from the first.
        const first = before.before orelse before;
        for (instance.world.wantedChunks()) |key| {
            if (key.level > 0 or chunk_world.distanceToBox(camera, instance.world.chunkBox(key)) > reach) continue;
            if (before.groundAt(key) != first or first.isChangedIn(key)) continue;
            const old = first.world.chunkAt(key) orelse continue;
            const new = instance.world.chunkAt(key) orelse continue;
            if (old.drawn() != null and new.mesh != null) try kept.append(self.allocator, key);
        }
        instance.kept = try kept.toOwnedSlice(self.allocator);
        first.holders += 1;
        self.letGo(before);
        instance.before = first;
    }

    /// `instance` is what its own numbers say, everywhere.
    pub fn leaveBehind(self: *Registry, instance: *Instance) void {
        const before = instance.before orelse return;
        self.letGo(before);
        self.allocator.free(instance.kept);
        instance.before = null;
        instance.kept = &.{};
    }

    /// Have `instance` stay when it leaves the table, until it is `letGo`.
    pub fn hold(instance: *Instance) *Instance {
        instance.holders += 1;
        return instance;
    }

    /// `instance`, which somebody held (`hold`), is in the table again, in the place of what is
    /// there for its entity now.
    pub fn putBack(self: *Registry, instance: *Instance) error{OutOfMemory}!void {
        const slot = try self.instances.getOrPut(self.allocator, instance.entity);
        if (slot.found_existing) {
            if (slot.value_ptr.* == instance) return;
            self.retire(slot.value_ptr.*);
        }
        slot.value_ptr.* = hold(instance);
        self.revision +%= 1;
    }

    /// **`entity`'s edit log is about to be another**: a world that somebody holds keeps its own
    /// for them and leaves the table. Whoever looks at the components next makes one from its
    /// files.
    pub fn leaveToHolders(self: *Registry, entity: Entity) void {
        const instance = self.get(entity) orelse return;
        if (instance.holders > 1) self.remove(entity);
    }

    /// The same for every world that was dug.
    pub fn leaveDug(self: *Registry) void {
        while (self.dugAndHeld()) |entity| self.remove(entity);
    }

    fn dugAndHeld(self: *const Registry) ?Entity {
        var instances = self.instances.valueIterator();
        while (instances.next()) |instance| {
            if (instance.*.edits_dirty and instance.*.holders > 1) return instance.*.entity;
        }
        return null;
    }

    /// One less has `instance`, and with the last one it goes.
    pub fn letGo(self: *Registry, instance: *Instance) void {
        instance.holders -= 1;
        if (instance.holders == 0) self.destroy(instance);
    }

    /// `instance` has left the table.
    fn retire(self: *Registry, instance: *Instance) void {
        if (instance.before_trial) self.aside.appendAssumeCapacity(instance) else self.letGo(instance);
    }

    /// Which of the squares a terrain is left open in: those where something
    /// solid stands, or those whose ground is drawn, all of it.
    pub const Openings = enum { solid, drawn };

    /// The squares of `terrain`'s height map that worlds set into it are the
    /// ground of, lowest entity first.
    pub fn openingsOf(self: *const Registry, terrain: Entity, which: Openings, out: *[opening_mod.most_openings]opening_mod.Opening) []const opening_mod.Opening {
        var entities: [opening_mod.most_openings]Entity = undefined;
        var found: usize = 0;
        var instances = self.instances.valueIterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            if (instance.window == null or instance.terrain != terrain) continue;
            const counts = switch (which) {
                .solid => instance.collision,
                .drawn => instance.world.whole,
            };
            if (!counts or found == entities.len) continue;
            entities[found] = instance.entity;
            found += 1;
        }
        std.mem.sort(Entity, entities[0..found], {}, std.sort.asc(Entity));
        for (entities[0..found], out[0..found]) |entity, *opening| opening.* = self.instances.get(entity).?.window.?.opening;
        return out[0..found];
    }

    pub fn count(self: *const Registry) usize {
        return self.instances.count();
    }

    pub fn iterator(self: *const Registry) std.AutoHashMapUnmanaged(Entity, *Instance).ValueIterator {
        return self.instances.valueIterator();
    }

    fn destroy(self: *Registry, instance: *Instance) void {
        self.leaveBehind(instance);
        instance.world.deinit();
        if (instance.window) |window| window.destroy();
        instance.graph.deinit();
        self.allocator.destroy(instance);
    }
};

test {
    _ = @import("registry_tests.zig");
}
