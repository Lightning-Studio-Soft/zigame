//! World — container for all entities and their components.
//!
//! Every component type gets one `ErasedStore` (raw bytes, keyed by `typeId`).
//! Two APIs share those stores:
//! - the comptime API (`setComponent(entity, T, value)`, `getComponent(entity, T)`)
//!   for engine code that knows the type, and
//! - the runtime API (`ensureComponentByMeta`, `getComponentByMeta`, …) driven by
//!   a `*const ComponentMeta`, for the serializer, the MCP tools, the inspector
//!   and the scripting layer, which only know a component by its registry entry.
//!
//! Entity ids are dense `u32`s recycled through a free list; `createEntityWithId`
//! lets a scene loader keep the ids a file was saved with, and a far one costs
//! its page, not every id below it (`entity_table.zig`). Names and the
//! parent/child hierarchy are built-in components with their own typed stores.
//! The World is single-threaded by construction (docs/ARCHITECTURE.md).
const std = @import("std");
const sparse_set_mod = @import("sparse_set.zig");
const component_meta = @import("component_meta.zig");
const erased_store = @import("erased_store.zig");
const entity_table_mod = @import("entity_table.zig");
const change_stamps = @import("change_stamps.zig");
const viewer_mod = @import("viewer.zig");
const WorldJournal = @import("world_journal.zig").WorldJournal;

pub const Entity = sparse_set_mod.Entity;
pub const null_entity = sparse_set_mod.null_entity;
pub const SparseSet = sparse_set_mod.SparseSet;
pub const EntityAllocator = sparse_set_mod.EntityAllocator;
pub const EntityTable = entity_table_mod.EntityTable;
pub const ErasedStore = erased_store.ErasedStore;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Changes = change_stamps.Changes;
const typeId = component_meta.typeId;

/// Entity name component (stored separately for fast lookup).
pub const Name = struct {
    /// Entity display name.
    value: [64]u8 = @splat(0),
    /// Length of the name string.
    len: u8 = 0,

    /// Longest name kept; longer names are cut.
    pub const max_len = 63;

    pub fn init(name: []const u8) Name {
        var n = Name{};
        n.set(name);
        return n;
    }

    pub fn set(self: *Name, name: []const u8) void {
        const copy_len = @min(name.len, max_len);
        @memcpy(self.value[0..copy_len], name[0..copy_len]);
        self.value[copy_len] = 0;
        self.len = @intCast(copy_len);
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.value[0..self.len];
    }
};

/// Parent-child hierarchy component.
pub const Parent = struct {
    entity: Entity = null_entity,
};

/// Children list (stored per parent entity), **in order**: the order is the
/// scene tree's, it is what `World.setParentAt` edits, and a scene file keeps
/// it (`"children"` in scene/serialization.zig). Every edit here keeps the
/// other siblings where they were.
pub const Children = struct {
    items: [16]Entity = @splat(null_entity),
    count: u8 = 0,

    /// Most children one entity can have.
    pub const max_children = 16;

    /// Append `child` as the last sibling.
    pub fn add(self: *Children, child: Entity) error{TooManyChildren}!void {
        return self.insert(self.count, child);
    }

    /// Put `child` at `index` (clamped to the end), shifting the siblings from
    /// there one place down.
    pub fn insert(self: *Children, index: usize, child: Entity) error{TooManyChildren}!void {
        if (self.count >= max_children) return error.TooManyChildren;
        const at: usize = @min(index, self.count);
        var cursor: usize = self.count;
        while (cursor > at) : (cursor -= 1) self.items[cursor] = self.items[cursor - 1];
        self.items[at] = child;
        self.count += 1;
    }

    /// Take `child` out (no-op when it is not here). **Order-preserving**: the
    /// siblings after it each move up one place. It used to be a swap-remove,
    /// which moved the LAST sibling into the gap, so unparenting or deleting
    /// one row silently reordered the rest.
    pub fn remove(self: *Children, child: Entity) void {
        const at = self.indexOf(child) orelse return;
        for (at..self.count - 1) |cursor| self.items[cursor] = self.items[cursor + 1];
        self.count -= 1;
        self.items[self.count] = null_entity;
    }

    /// Move a child that is already here to `index` (clamped to the last
    /// place): its position once it has moved, so 0 makes it the first.
    pub fn move(self: *Children, child: Entity, index: usize) void {
        if (self.indexOf(child) == null) return;
        self.remove(child);
        // Cannot fail: the remove just made the room.
        self.insert(index, child) catch unreachable;
    }

    /// Where `child` sits among its siblings, or null.
    pub fn indexOf(self: *const Children, child: Entity) ?usize {
        return std.mem.indexOfScalar(Entity, self.slice(), child);
    }

    pub fn slice(self: *const Children) []const Entity {
        return self.items[0..self.count];
    }
};

/// Where the next `World.init` starts its `write_revision`: each world takes
/// the next epoch, shifted up by `world_epoch_shift`, so no two worlds in one
/// process ever share a revision (2^40 writes per world before its count
/// could reach the next world's start — weeks of a busy game — and 2^24
/// worlds). Atomic because a replay or a test may open a Session on another
/// thread; it is the only process-wide state the ECS keeps. A `u32`, not a
/// `u64`: wasm32 has no 64-bit `@atomicRmw` and the browser tier compiles
/// this file (`zig build web-check`).
var next_world_epoch: std.atomic.Value(u32) = .init(1);
/// See `next_world_epoch`.
pub const world_epoch_shift = 40;

/// World — manages all entities and component stores.
pub const World = struct {
    /// Sparse, per-entity paint. No pictures in component or scene bytes.
    fur_edits: @import("../fur/edits.zig").Store = .{},
    allocator: std.mem.Allocator,
    entities: EntityAllocator,
    /// Component stores keyed by type_id (heap-allocated so pointers are stable).
    stores: std.AutoHashMap(u64, *ErasedStore),
    /// The same stores in creation order, for deterministic enumeration.
    store_list: std.ArrayList(*ErasedStore) = .empty,
    /// Who is alive, by id, and each id's birth: the `write_revision` its
    /// latest create moved the world to (0 for an id never created; kept
    /// through `clear`). Flat for the dense ids, in pages past them, so a
    /// far id costs its page (`entity_table.zig`). A side table keyed by
    /// entity (a physics body, a playing sound) asks `bornAfter` before it
    /// reuses a record: an id destroyed and handed out again since its last
    /// sync is a new entity, never the old one.
    entity_table: EntityTable = .{},
    /// When each entity itself last changed (`entityChangesSince`).
    entity_stamps: change_stamps.ChangeStamps = .{},

    // Built-in component stores (always present)
    names: SparseSet(Name),
    parents: SparseSet(Parent),
    children: SparseSet(Children),
    /// **The scene roots in the order someone put them in.** Empty means
    /// "ascending id", which is every world nobody has reordered (and every
    /// scene file without a `"roots"` list); otherwise it holds EVERY root
    /// exactly once, and a new root — a spawn, an unparented child, an orphan
    /// of a destroyed parent — joins at the end. Whenever it is non-empty its
    /// capacity is at least `entityCount()`, so the paths that turn an entity
    /// into a root (`clearParent`, `destroyEntity`) never allocate and never
    /// fail. Children keep their order in their parent's `Children` list.
    root_order: std.ArrayList(Entity) = .empty,
    /// **Bumped by every call that changes the world** — an entity created
    /// or destroyed, a component set, added or removed, a name, a parent, a
    /// sibling order — and by every call that hands out WRITE access (a
    /// mutable component pointer, a mutable store), because whoever asked for
    /// one is about to write through it. Reads never move it, and neither
    /// does a call that changes nothing (destroying a dead entity, removing a
    /// component that is not there). `world_revision_tests.zig` holds the
    /// whole public API to that, method by method, and fails to compile when
    /// a method is added to neither list.
    ///
    /// A consumer that derives something from the world (the world-matrix
    /// pass, `scene/world_matrices.zig`) remembers the revision it derived
    /// from and skips its work while the number is unchanged: one integer
    /// compare instead of a pass over every entity. When the number did move,
    /// `changesSince` and `entityChangesSince` say who was written: the same
    /// calls that move it note the entity they were about.
    ///
    /// **Unique across worlds**, not only across time: each `World.init`
    /// starts its count at a fresh `2^40` boundary (`world_epoch_shift`), so
    /// a cache keyed on the revision alone cannot mistake a new world at the
    /// same address — a stack `World` in a test, a Session reopened — for
    /// the one it saw last. Wrapping, never overflowing.
    ///
    /// ⚠ A mutable pointer is write access for as long as it is used right
    /// away. Writing through one kept across a frame is invisible to the
    /// revision (it was bumped when the pointer was handed out, and a
    /// consumer may have caught up since); ask again instead. The same goes
    /// for the public `names`/`parents`/`children` sets above: they are
    /// public for the readers that sweep them (the world-matrix pass), and a
    /// write straight into one bypasses the revision — use the methods.
    write_revision: u64,
    /// What whoever looks at this world has asked of its picture
    /// (`viewer.zig`): only the hosts' renderers read it.
    viewer: viewer_mod.Viewer = .{},
    /// The `effects.System` that plays this world's effects, put here by the
    /// session that ticks it: what a renderer draws, and what plays one by
    /// name (`effects.play`). Null in a world nobody ticks; never saved,
    /// hashed or sent.
    effects: ?*anyopaque = null,
    /// **Who writes down what the world held before each write**, while a
    /// predicted action runs (`world_journal.zig`), so it can be taken back;
    /// null the rest of the time. Every writing call below tells it first.
    journal: ?*WorldJournal = null,
    /// `sky_follows_origin` in `project/behaviour.zig`, for the same renderers:
    /// whether an atmosphere keeps its height over flat land when a
    /// `FloatingOrigin` moves up or down. No scene, save or digest has it.
    sky_follows_origin: bool = true,
    /// `plant_every_leg` there, told the same way: whether `FootIk` bends a leg
    /// whose bones the model's file mirrors or gives as matrices.
    plants_every_leg: bool = true,
    /// `wear_every_shape` there: whether clips, a model's file and `Morph` reach
    /// the shapes of a part past the 64 that zigame 1.0 kept.
    wears_every_shape: bool = true,
    /// `overlaps_find_all` there: whether a script's overlap looks at every body
    /// in the place, or at the first 256.
    overlaps_find_all: bool = true,
    /// `shadows_meet_casters` there: whether the sun's shadow is asked for right
    /// beside each surface (`shaders/sun_meets.wgsl`), or with 1.0's bias.
    shadows_meet_casters: bool = true,
    /// `glass_lets_light_in` there: whether what has a `transmission` throws no
    /// shadow, or a solid one.
    glass_lets_light_in: bool = true,
    /// `thin_boxes_are_solid` there: whether a box collider under 10 cm thick is
    /// a body in 3D, or nothing.
    thin_boxes_are_solid: bool = true,
    /// `shaders_on_every_surface` there: whether a material's own shader is drawn
    /// on a `Terrain`, and on both sides of a `double_sided` surface.
    shaders_on_every_surface: bool = true,
    /// `rules_grow_models` there: whether a `TerrainScatter` rule that names a 3D
    /// model grows copies of it, or nothing.
    rules_grow_models: bool = true,
    /// `cloth_settles` there: whether a `Cloth` comes to rest and stays on in a fast
    /// turn, or moves as it did in 1.0.
    cloth_settles: bool = true,

    pub const Error = error{
        /// `createEntityWithId`: that id is already alive.
        EntityInUse,
        /// The entity is not alive.
        EntityNotAlive,
        /// A component type's alignment exceeds what the stores support.
        AlignmentTooLarge,
        /// `setParent`: the parent already has `Children.max_children`.
        TooManyChildren,
        /// `setParent`: the parent is the child or one of its descendants.
        HierarchyCycle,
        OutOfMemory,
    };

    /// `setChildOrder` / `setRootOrder` refusals. Nothing changes on any of them.
    pub const OrderError = error{
        /// An entry is not alive, not a child of that parent, or (for the
        /// root list) not a root.
        NotASibling,
        /// An entry appears twice.
        DuplicateEntity,
        OutOfMemory,
    };

    pub fn init(allocator: std.mem.Allocator) World {
        return .{
            .write_revision = @as(u64, next_world_epoch.fetchAdd(1, .monotonic)) << world_epoch_shift,
            .allocator = allocator,
            .entities = EntityAllocator.init(allocator),
            .stores = std.AutoHashMap(u64, *ErasedStore).init(allocator),
            .names = SparseSet(Name).init(allocator),
            .parents = SparseSet(Parent).init(allocator),
            .children = SparseSet(Children).init(allocator),
        };
    }

    pub fn deinit(self: *World) void {
        self.fur_edits.deinit(self.allocator);
        for (self.store_list.items) |store| {
            store.deinit();
            self.allocator.destroy(store);
        }
        self.store_list.deinit(self.allocator);
        self.stores.deinit();
        self.entity_table.deinit(self.allocator);
        self.entity_stamps.deinit(self.allocator);
        self.entities.deinit();
        self.names.deinit();
        self.parents.deinit();
        self.children.deinit();
        self.root_order.deinit(self.allocator);
    }

    /// Told all that `other` was told of `project/behaviour.zig`: for a copy made of
    /// that world, as no capture has it. Every `bool` of a world is one of those.
    pub fn behaveLike(self: *World, other: *const World) void {
        inline for (@typeInfo(World).@"struct".field_names) |name| {
            if (@FieldType(World, name) == bool) @field(self, name) = @field(other, name);
        }
    }

    /// Remove every entity and component but keep the stores and their capacity.
    pub fn clear(self: *World) void {
        self.fur_edits.deinit(self.allocator);
        self.bump();
        if (self.journal) |journal| journal.noteCleared();
        for (self.store_list.items) |store| {
            store.clear();
            store.noteAll(self.write_revision);
        }
        self.entity_stamps.noteAll(self.write_revision);
        self.entity_table.clear();
        self.entities.reset();
        self.names.clear();
        self.parents.clear();
        self.children.clear();
        self.root_order.clearRetainingCapacity();
    }

    /// Note a write (`write_revision`).
    fn bump(self: *World) void {
        self.write_revision +%= 1;
    }

    /// Note a write to `entity` itself (`entityChangesSince`).
    fn bumpEntity(self: *World, entity: Entity) void {
        self.bump();
        self.entity_stamps.note(self.allocator, entity, self.write_revision);
    }

    /// True when `revision` was read from another world than this one.
    fn isForeign(self: *const World, revision: u64) bool {
        return revision >> world_epoch_shift != self.write_revision >> world_epoch_shift;
    }

    /// **The entities whose `T` was written after the world stood at
    /// `revision`**: set, added, handed out for writing, or removed (such an
    /// entity may be gone since, or its id another's). `.all` when there is no
    /// telling them apart: the world was cleared or restored from a snapshot,
    /// the whole store was handed out, or `revision` is another world's.
    ///
    /// A reader keeps the `write_revision` it last looked at and asks with
    /// that. A row handed out and left as it was counts, so compare what
    /// matters before doing anything dear.
    pub fn changesSince(self: *const World, comptime T: type, revision: u64) Changes {
        return self.changesOfTypeSince(typeId(T), revision);
    }

    /// `changesSince` for the component type with this `type_id`.
    pub fn changesOfTypeSince(self: *const World, type_id: u64, revision: u64) Changes {
        if (self.isForeign(revision)) return .all;
        const store = self.stores.get(type_id) orelse return .none;
        return store.changesSince(revision);
    }

    /// **The entities that changed themselves after the world stood at
    /// `revision`**: made, destroyed, named, given or taken from a parent, or
    /// moved among their siblings. `.all` as `changesSince` answers it.
    pub fn entityChangesSince(self: *const World, revision: u64) Changes {
        if (self.isForeign(revision)) return .all;
        return self.entity_stamps.since(revision);
    }

    // ─── Entities ───────────────────────────────────────────────────────

    fn markAlive(self: *World, entity: Entity) !void {
        // Every create bumps right after this: the revision it moves to.
        try self.entity_table.markAlive(self.allocator, entity, self.write_revision +% 1);
    }

    /// The entity is gone. `idLimit` comes down to one past the highest id
    /// still alive, without a scan of every id (`EntityTable.markDead`).
    fn markDead(self: *World, entity: Entity) void {
        self.entity_table.markDead(entity);
    }

    /// A new entity is a root: with an explicit root order it joins at the
    /// end, and the capacity promise (`root_order`) grows with the world.
    fn noteNewRoot(self: *World, entity: Entity) Error!void {
        if (self.root_order.items.len == 0) return;
        try self.root_order.ensureTotalCapacity(self.allocator, self.entity_table.count);
        self.root_order.appendAssumeCapacity(entity);
    }

    /// Create a new entity.
    pub fn createEntity(self: *World) !Entity {
        const entity = self.entities.create();
        errdefer self.entities.destroy(entity);
        try self.markAlive(entity);
        errdefer self.markDead(entity);
        try self.noteNewRoot(entity);
        self.bumpEntity(entity);
        if (self.journal) |journal| journal.noteCreated(self, entity);
        return entity;
    }

    /// Create a named entity.
    pub fn createNamedEntity(self: *World, name: []const u8) !Entity {
        const entity = try self.createEntity();
        errdefer self.destroyEntity(entity);
        try self.names.insert(entity, Name.init(name));
        return entity;
    }

    /// Create an entity with a specific id (scene loading keeps saved ids).
    /// Fails with `EntityInUse` when that id is alive.
    pub fn createEntityWithId(self: *World, entity: Entity) Error!void {
        if (entity == null_entity) return error.EntityInUse;
        if (self.isAlive(entity)) return error.EntityInUse;
        try self.entities.reserve(entity);
        errdefer self.entities.destroy(entity);
        try self.markAlive(entity);
        errdefer self.markDead(entity);
        try self.noteNewRoot(entity);
        self.bumpEntity(entity);
        if (self.journal) |journal| journal.noteCreated(self, entity);
    }

    /// Destroy an entity and remove all its components (no-op when not alive).
    /// Its children are orphaned, not destroyed: they become roots, in their
    /// sibling order, at the end of an explicit root order.
    pub fn destroyEntity(self: *World, entity: Entity) void {
        if (!self.isAlive(entity)) return;
        self.bumpEntity(entity);
        const held = if (self.journal) |journal| journal.noteDestroyed(self, entity) else false;

        self.fur_edits.remove(self.allocator, entity);
        // Remove from all component stores
        for (self.store_list.items) |store| {
            if (!store.has(entity)) continue;
            store.remove(entity);
            store.note(entity, self.write_revision);
        }

        // Out of its parent's list, or out of the root order.
        if (self.getParent(entity)) |parent| {
            if (self.children.getMut(parent)) |list| list.remove(entity);
        } else {
            self.removeRoot(entity);
        }
        // Orphan any children
        if (self.children.get(entity)) |list| {
            for (list.slice()) |child| {
                self.parents.remove(child);
                self.entity_stamps.note(self.allocator, child, self.write_revision);
                // Never allocates: see `root_order`.
                if (self.root_order.items.len > 0) self.root_order.appendAssumeCapacity(child);
            }
        }

        self.names.remove(entity);
        self.parents.remove(entity);
        self.children.remove(entity);
        self.markDead(entity);
        if (!held) self.entities.destroy(entity);
    }

    /// Check if an entity is alive.
    pub fn isAlive(self: *const World, entity: Entity) bool {
        return self.entity_table.isAlive(entity);
    }

    /// True when `entity`'s id was handed out (created, or created again
    /// after a destroy) after the world stood at `revision`. A side table
    /// keyed by entity remembers the revision of its last sync and drops what
    /// it holds for such an id before syncing: the free list hands a
    /// destroyed id straight back, so a body or a sound kept for the old
    /// entity would otherwise pass to the new one. A world put back from a
    /// snapshot keeps the births of its entities, but for one whose id
    /// another had since: that one is born then (`world_snapshot.zig`).
    /// Whoever goes on as if nothing had happened since gives the older ones
    /// back (`EntityTable.putBirthsBack`, `ops/lua_take_back.zig`).
    pub fn bornAfter(self: *const World, entity: Entity, revision: u64) bool {
        return self.entity_table.birth(entity) > revision;
    }

    /// Number of alive entities.
    pub fn entityCount(self: *const World) usize {
        return self.entity_table.count;
    }

    /// **One past the highest alive entity id** — the size an array indexed
    /// by entity id needs to cover every live entity (the world-matrix pass's
    /// flat arrays). O(1): `markDead` keeps it exactly that.
    pub fn idLimit(self: *const World) usize {
        return self.entity_table.limit();
    }

    /// Iterate alive entities in ascending id order.
    pub const EntityIterator = struct {
        ids: EntityTable.Iterator,

        pub fn next(self: *EntityIterator) ?Entity {
            return self.ids.next();
        }
    };

    /// Alive entities in ascending id order (stable across runs, which keeps
    /// saved scenes diff-friendly).
    pub fn entityIterator(self: *const World) EntityIterator {
        return .{ .ids = self.entity_table.iterator() };
    }

    /// Get entity name (or null if unnamed).
    pub fn getName(self: *const World, entity: Entity) ?[]const u8 {
        const name = self.names.get(entity) orelse return null;
        return name.slice();
    }

    /// Set entity name.
    pub fn setName(self: *World, entity: Entity, name: []const u8) !void {
        if (self.journal) |journal| journal.noteName(self, entity);
        try self.names.insert(entity, Name.init(name));
        self.bumpEntity(entity);
    }

    /// Take the entity's name away (no-op when it has none).
    pub fn removeName(self: *World, entity: Entity) void {
        if (!self.names.has(entity)) return;
        if (self.journal) |journal| journal.noteName(self, entity);
        self.names.remove(entity);
        self.bumpEntity(entity);
    }

    // ─── Hierarchy ──────────────────────────────────────────────────────

    /// Set parent-child relationship: `child` becomes the LAST child of
    /// `parent`. Rejects cycles and full parents. A child that already has
    /// this parent keeps its place (use `setParentAt` to move it).
    pub fn setParent(self: *World, child: Entity, parent: Entity) Error!void {
        if (child != parent and self.getParent(child) == parent) return;
        return self.setParentAt(child, parent, std.math.maxInt(usize));
    }

    /// **Put `child` under `parent` (null = the scene roots) at sibling
    /// position `index`** — its position once it is there, clamped to the
    /// end, so 0 makes it the first and `maxInt` the last. With its current
    /// parent this is a reorder; with another one it is a reparent that lands
    /// at `index` rather than at the end. Every other sibling, old and new,
    /// keeps its order. Rejects cycles, full parents and dead entities, and
    /// changes nothing when it does.
    ///
    /// Placing a root makes the root order explicit (`root_order`): from then
    /// on the roots are in the order they were put in, not by id.
    pub fn setParentAt(self: *World, child: Entity, parent: ?Entity, index: usize) Error!void {
        if (!self.isAlive(child)) return error.EntityNotAlive;
        if (self.journal) |journal| journal.noteParent(self, child);
        const old_parent = self.getParent(child);
        const new_parent = parent orelse {
            try self.materializeRootOrder();
            if (old_parent) |previous| {
                if (self.children.getMut(previous)) |list| list.remove(child);
                self.parents.remove(child);
            } else {
                self.removeRoot(child);
            }
            // The capacity promise makes this an insert that cannot fail.
            const at = @min(index, self.root_order.items.len);
            self.root_order.insertAssumeCapacity(at, child);
            self.bumpEntity(child);
            return;
        };
        if (!self.isAlive(new_parent)) return error.EntityNotAlive;
        if (child == new_parent) return error.HierarchyCycle;
        var ancestor: ?Entity = new_parent;
        while (ancestor) |current| : (ancestor = self.getParent(current)) {
            if (current == child) return error.HierarchyCycle;
        }

        if (old_parent == new_parent) {
            if (self.children.getMut(new_parent)) |list| list.move(child, index);
            self.bumpEntity(child);
            return;
        }

        // Into the new parent's list first, so a full parent fails cleanly.
        if (self.children.getMut(new_parent)) |list| {
            list.insert(index, child) catch return error.TooManyChildren;
        } else {
            var list = Children{};
            list.insert(0, child) catch unreachable;
            try self.children.insert(new_parent, list);
        }
        // Then the link, undone if it cannot be stored…
        self.parents.insert(child, .{ .entity = new_parent }) catch |err| {
            if (self.children.getMut(new_parent)) |list| list.remove(child);
            return err;
        };
        // …and only then out of where it was, which cannot fail.
        if (old_parent) |previous| {
            if (self.children.getMut(previous)) |list| list.remove(child);
        } else {
            self.removeRoot(child);
        }
        self.bumpEntity(child);
    }

    /// Detach an entity from its parent (no-op when it has none). It becomes
    /// a root: at the end of an explicit root order, by id otherwise.
    pub fn clearParent(self: *World, child: Entity) void {
        const old_parent = self.getParent(child) orelse return;
        self.bumpEntity(child);
        if (self.journal) |journal| journal.noteParent(self, child);
        if (self.children.getMut(old_parent)) |list| list.remove(child);
        self.parents.remove(child);
        // Never allocates: see `root_order`.
        if (self.root_order.items.len > 0) self.root_order.appendAssumeCapacity(child);
    }

    /// The explicit root order, or empty for "ascending id" (see
    /// `root_order`). `appendRoots` answers the order either way.
    pub fn rootOrder(self: *const World) []const Entity {
        return self.root_order.items;
    }

    /// True when the roots are in ascending id order — the order a scene file
    /// gives them without a `"roots"` list.
    pub fn rootsAscending(self: *const World) bool {
        return isAscending(self.root_order.items);
    }

    /// Append every scene root, in order, to `out`.
    pub fn appendRoots(self: *const World, allocator: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
        if (self.root_order.items.len > 0) return out.appendSlice(allocator, self.root_order.items);
        var iter = self.entityIterator();
        while (iter.next()) |entity| {
            if (self.getParent(entity) == null) try out.append(allocator, entity);
        }
    }

    /// Where `entity` sits among its siblings — its parent's children, or the
    /// scene roots — or null when it is not alive. Counting roots by id is a
    /// pass over the entities; everything else is a lookup.
    pub fn siblingIndex(self: *const World, entity: Entity) ?usize {
        if (!self.isAlive(entity)) return null;
        if (self.getParent(entity)) |parent| {
            const list = self.children.get(parent) orelse return null;
            return list.indexOf(entity);
        }
        if (self.root_order.items.len > 0) {
            return std.mem.indexOfScalar(Entity, self.root_order.items, entity);
        }
        var before: usize = 0;
        for (0..entity) |raw| {
            const candidate: Entity = @intCast(raw);
            if (self.isAlive(candidate) and self.getParent(candidate) == null) before += 1;
        }
        return before;
    }

    /// **The scene loader's door for a `"children"` list:** the listed children
    /// of `parent` come first, in that order; any child not listed keeps its
    /// place relative to the others, after them. Refuses (changing nothing) an
    /// entry that is not a child of `parent`, or that appears twice.
    pub fn setChildOrder(self: *World, parent: Entity, order: []const Entity) OrderError!void {
        const list = self.children.getMut(parent) orelse {
            if (order.len == 0) return;
            return error.NotASibling;
        };
        for (order, 0..) |entity, position| {
            if (list.indexOf(entity) == null) return error.NotASibling;
            if (std.mem.indexOfScalar(Entity, order[0..position], entity) != null) return error.DuplicateEntity;
        }
        if (self.journal) |journal| {
            for (list.slice()) |child| journal.noteParent(self, child);
        }
        var result = Children{};
        // Neither add can fail: every entry is one of `list`'s, each once.
        for (order) |entity| result.add(entity) catch unreachable;
        for (list.slice()) |entity| {
            if (std.mem.indexOfScalar(Entity, order, entity) == null) result.add(entity) catch unreachable;
        }
        list.* = result;
        self.bump();
        for (list.slice()) |entity| self.entity_stamps.note(self.allocator, entity, self.write_revision);
    }

    /// **The scene loader's door for a `"roots"` list:** the listed roots come
    /// first, in that order, and every root not listed follows by ascending
    /// id. Refuses (changing nothing) an entry that is not an alive root, or
    /// that appears twice.
    pub fn setRootOrder(self: *World, order: []const Entity) OrderError!void {
        var seen = std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.idLimit()) catch return error.OutOfMemory;
        defer seen.deinit(self.allocator);
        for (order) |entity| {
            if (!self.isAlive(entity) or self.getParent(entity) != null) return error.NotASibling;
            if (seen.isSet(entity)) return error.DuplicateEntity;
            seen.set(entity);
        }
        // Room first, so running out of memory leaves the old order intact.
        self.root_order.ensureTotalCapacity(self.allocator, self.entity_table.count) catch return error.OutOfMemory;
        self.root_order.clearRetainingCapacity();
        self.root_order.appendSliceAssumeCapacity(order);
        var iter = self.entityIterator();
        while (iter.next()) |entity| {
            if (self.getParent(entity) == null and !seen.isSet(entity)) self.root_order.appendAssumeCapacity(entity);
        }
        self.bump();
        for (self.root_order.items) |entity| self.entity_stamps.note(self.allocator, entity, self.write_revision);
    }

    /// Write the implicit order (ascending id) into `root_order`, so it can be
    /// edited, and make sure it can take every entity as a root.
    fn materializeRootOrder(self: *World) Error!void {
        try self.root_order.ensureTotalCapacity(self.allocator, self.entity_table.count);
        if (self.root_order.items.len > 0) return;
        var iter = self.entityIterator();
        while (iter.next()) |entity| {
            if (self.getParent(entity) == null) self.root_order.appendAssumeCapacity(entity);
        }
    }

    /// Take `entity` out of an explicit root order, keeping the rest in order.
    fn removeRoot(self: *World, entity: Entity) void {
        const at = std.mem.indexOfScalar(Entity, self.root_order.items, entity) orelse return;
        _ = self.root_order.orderedRemove(at);
    }

    /// Get parent of an entity.
    pub fn getParent(self: *const World, entity: Entity) ?Entity {
        const parent = self.parents.get(entity) orelse return null;
        if (parent.entity == null_entity) return null;
        return parent.entity;
    }

    /// Get children of an entity.
    pub fn getChildren(self: *const World, entity: Entity) ?[]const Entity {
        const ch = self.children.get(entity) orelse return null;
        return ch.slice();
    }

    // ─── Component storage (shared by both APIs) ────────────────────────

    /// The store for `type_id`, or null when no component of that type was ever added.
    /// For READING: a write through the store it returns bypasses
    /// `write_revision` (write through `ensureStore` or the component calls).
    pub fn getStore(self: *const World, type_id: u64) ?*ErasedStore {
        return self.stores.get(type_id);
    }

    /// The store for `type_id`, created with `elem_size`/`alignment` when missing.
    /// The caller holds a mutable store afterwards (the particle pools are
    /// built in place through it), so this counts as a write, to every row.
    pub fn ensureStore(self: *World, type_id: u64, elem_size: usize, alignment: usize) Error!*ErasedStore {
        self.bump();
        const store = try self.storeFor(type_id, elem_size, alignment);
        store.noteAll(self.write_revision);
        return store;
    }

    /// `ensureStore` for the calls below, which note the one row they write.
    fn storeFor(self: *World, type_id: u64, elem_size: usize, alignment: usize) Error!*ErasedStore {
        if (self.stores.get(type_id)) |store| return store;
        const store = try self.allocator.create(ErasedStore);
        errdefer self.allocator.destroy(store);
        store.* = try ErasedStore.init(self.allocator, type_id, elem_size, alignment);
        errdefer store.deinit();
        try self.store_list.ensureUnusedCapacity(self.allocator, 1);
        try self.stores.put(type_id, store);
        self.store_list.appendAssumeCapacity(store);
        return store;
    }

    /// Every store in creation order (for systems that scan all component types).
    pub fn allStores(self: *const World) []const *ErasedStore {
        return self.store_list.items;
    }

    /// **Bytes the world's storage holds** — every component store, the
    /// names, the hierarchy, the entity table and free list and the root order, by
    /// capacity: the perf overlay's `ECS` memory category (docs/TESTING.md →
    /// "The perf monitor"). O(component types), no allocation.
    pub fn storageBytes(self: *const World) usize {
        var total: usize = self.entity_table.storageBytes() +
            self.root_order.capacity * @sizeOf(Entity) +
            self.store_list.capacity * @sizeOf(*ErasedStore) +
            self.stores.capacity() * (@sizeOf(u64) + @sizeOf(*ErasedStore) + 1) +
            self.entities.storageBytes() +
            self.names.storageBytes() + self.parents.storageBytes() + self.children.storageBytes() +
            self.entity_stamps.storageBytes();
        for (self.store_list.items) |store| total += @sizeOf(ErasedStore) + store.storageBytes();
        return total;
    }

    // ─── Comptime API ───────────────────────────────────────────────────

    fn checkComponentType(comptime T: type) void {
        if (@alignOf(T) > component_meta.max_component_alignment) {
            @compileError("component " ++ @typeName(T) ++ " is over-aligned for the runtime stores (max 16)");
        }
    }

    /// Add (or update) a component on an entity.
    pub fn setComponent(self: *World, entity: Entity, comptime T: type, component: T) Error!void {
        comptime checkComponentType(T);
        if (!self.isAlive(entity)) return error.EntityNotAlive;
        const store = try self.storeFor(typeId(T), @sizeOf(T), @alignOf(T));
        if (self.journal) |journal| journal.noteComponent(self, store, entity);
        try store.insertBytes(entity, std.mem.asBytes(&component));
        self.bump();
        store.note(entity, self.write_revision);
    }

    /// Get a component from an entity (read-only).
    pub fn getComponent(self: *const World, entity: Entity, comptime T: type) ?*const T {
        const store = self.stores.get(typeId(T)) orelse return null;
        const ptr = store.getPtr(entity) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    /// Get a mutable component from an entity. Write access: bumps
    /// `write_revision` when there is a component to hand out.
    pub fn getComponentMut(self: *World, entity: Entity, comptime T: type) ?*T {
        const store = self.stores.get(typeId(T)) orelse return null;
        const ptr = self.getInStoreMut(store, entity) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    /// Remove a component from an entity.
    pub fn removeComponent(self: *World, entity: Entity, comptime T: type) void {
        const store = self.stores.get(typeId(T)) orelse return;
        self.removeFrom(store, entity);
    }

    /// Check if an entity has a component.
    pub fn hasComponent(self: *const World, entity: Entity, comptime T: type) bool {
        const store = self.stores.get(typeId(T)) orelse return false;
        return store.has(entity);
    }

    /// The entities that have component `T`, in store order. Valid until a
    /// component of that type is added or removed.
    pub fn entitiesWith(self: *const World, comptime T: type) []const Entity {
        const store = self.stores.get(typeId(T)) orelse return &.{};
        return store.entities();
    }

    /// Every `T`, in the order `entitiesWith(T)` names their entities: walk
    /// the two side by side and no entity is looked up. Valid until the next
    /// insert or remove of a `T`.
    pub fn componentsWith(self: *const World, comptime T: type) []const T {
        const store = self.stores.get(typeId(T)) orelse return &.{};
        if (store.len() == 0) return &.{};
        std.debug.assert(store.elem_size == @sizeOf(T));
        const first: [*]const T = @ptrCast(@alignCast(store.dataAt(0)));
        return first[0..store.len()];
    }

    // ─── Runtime API (by ComponentMeta) ─────────────────────────────────

    /// The component's bytes for `entity`, adding it with the meta's defaults
    /// (`default_bytes`, or zeros) when missing. Existing values are untouched.
    pub fn ensureComponentByMeta(self: *World, entity: Entity, meta: *const ComponentMeta) Error![*]u8 {
        if (!self.isAlive(entity)) return error.EntityNotAlive;
        const store = try self.storeFor(meta.type_id, meta.size, meta.alignment);
        if (self.journal) |journal| journal.noteComponent(self, store, entity);
        const bytes = try store.ensure(entity, meta.default_bytes);
        self.bump();
        store.note(entity, self.write_revision);
        return bytes;
    }

    /// Overwrite (or add) the component with `bytes` (`meta.size` long).
    pub fn setComponentByMeta(self: *World, entity: Entity, meta: *const ComponentMeta, bytes: []const u8) Error!void {
        if (!self.isAlive(entity)) return error.EntityNotAlive;
        const store = try self.storeFor(meta.type_id, meta.size, meta.alignment);
        if (self.journal) |journal| journal.noteComponent(self, store, entity);
        try store.insertBytes(entity, bytes);
        self.bump();
        store.note(entity, self.write_revision);
    }

    /// The component's bytes for `entity` (read-only), or null.
    pub fn getComponentByMeta(self: *const World, entity: Entity, meta: *const ComponentMeta) ?[*]const u8 {
        const store = self.stores.get(meta.type_id) orelse return null;
        return store.getPtr(entity);
    }

    /// The component's bytes for `entity` (mutable), or null. Write access:
    /// bumps `write_revision` when there is a component to hand out.
    pub fn getComponentByMetaMut(self: *World, entity: Entity, meta: *const ComponentMeta) ?[*]u8 {
        const store = self.stores.get(meta.type_id) orelse return null;
        return self.getInStoreMut(store, entity);
    }

    /// `entity`'s component in `store` (one of this world's, from
    /// `getStore`), mutable — a write, as `getComponentByMetaMut` is. For a
    /// caller that reads the same kind for many entities and looked the
    /// store up once (the native systems' `get`).
    pub fn getInStoreMut(self: *World, store: *ErasedStore, entity: Entity) ?[*]u8 {
        const bytes = store.getPtrNoting(entity, self.write_revision +% 1) orelse return null;
        self.bump();
        if (self.journal) |journal| journal.noteComponent(self, store, entity);
        return bytes;
    }

    /// Remove the component from `entity` (no-op when absent).
    pub fn removeComponentByMeta(self: *World, entity: Entity, meta: *const ComponentMeta) void {
        const store = self.stores.get(meta.type_id) orelse return;
        self.removeFrom(store, entity);
    }

    fn removeFrom(self: *World, store: *ErasedStore, entity: Entity) void {
        if (!store.has(entity)) return;
        if (self.fur_edits.by_entity.count() != 0 and store.type_id == typeId(@import("../components/fur.zig").Fur)) self.fur_edits.remove(self.allocator, entity);
        if (self.journal) |journal| journal.noteComponent(self, store, entity);
        store.remove(entity);
        self.bump();
        store.note(entity, self.write_revision);
    }

    pub fn hasComponentByMeta(self: *const World, entity: Entity, meta: *const ComponentMeta) bool {
        const store = self.stores.get(meta.type_id) orelse return false;
        return store.has(entity);
    }

    /// Iterates the `type_id`s of the components an entity has, in store creation order.
    pub const ComponentIterator = struct {
        world: *const World,
        entity: Entity,
        next_index: usize = 0,

        pub fn next(self: *ComponentIterator) ?u64 {
            const stores = self.world.store_list.items;
            while (self.next_index < stores.len) {
                const store = stores[self.next_index];
                self.next_index += 1;
                if (store.has(self.entity)) return store.type_id;
            }
            return null;
        }
    };

    /// The component type ids present on `entity` (look them up in the registry).
    pub fn componentsOf(self: *const World, entity: Entity) ComponentIterator {
        return .{ .world = self, .entity = entity };
    }
};

/// True when `entities` is strictly ascending — how a sibling list reads when
/// nobody ordered it, which is the case a scene file does not spell out.
pub fn isAscending(entities: []const Entity) bool {
    if (entities.len < 2) return true;
    for (entities[0 .. entities.len - 1], entities[1..]) |earlier, later| {
        if (earlier >= later) return false;
    }
    return true;
}

test {
    _ = @import("world_tests.zig");
    _ = @import("world_revision_tests.zig");
    _ = @import("world_changes_tests.zig");
    _ = @import("world_journal.zig");
    _ = @import("entity_table.zig");
}
