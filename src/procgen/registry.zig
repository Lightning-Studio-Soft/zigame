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
const wfc = @import("wfc.zig");

const Graph = graph_mod.Graph;
const ChunkWorld = chunk_world.ChunkWorld;
/// The ECS entity id: what the side table is keyed by.
pub const Entity = @import("../ecs/sparse_set.zig").Entity;

/// One entity's live world.
pub const Instance = struct {
    entity: Entity,
    /// Never the same twice in a registry: one made again for its entity is
    /// another.
    serial: u64,
    /// What its picture and its bodies are known by, beside a chunk's version, which counts
    /// from the start in every world: its `serial`, or the `look` of the ground before it in
    /// a game where that goes on being seen (`ops/procgen_ops.zig`, `lookOfBefore`).
    look: u64,
    graph: Graph,
    world: ChunkWorld,
    /// The spec, the graph text and the edit file the instance was built
    /// from — equal means nothing to rebuild.
    signature: u64,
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
        while (instances.next()) |instance| self.destroy(instance.*);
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
            .look = self.made + 1,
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
        for (self.aside.items) |instance| self.destroy(instance);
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

    /// `instance` has left the table.
    fn retire(self: *Registry, instance: *Instance) void {
        if (instance.before_trial) self.aside.appendAssumeCapacity(instance) else self.destroy(instance);
    }

    pub fn count(self: *const Registry) usize {
        return self.instances.count();
    }

    pub fn iterator(self: *const Registry) std.AutoHashMapUnmanaged(Entity, *Instance).ValueIterator {
        return self.instances.valueIterator();
    }

    fn destroy(self: *Registry, instance: *Instance) void {
        instance.world.deinit();
        instance.graph.deinit();
        self.allocator.destroy(instance);
    }
};

test {
    _ = @import("registry_tests.zig");
}
