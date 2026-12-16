//! **Several scenes in one World** (docs/PROJECT_FORMAT.md ->
//! "Several scenes at once").
//!
//! A session can have more than one scene file loaded: a persistent start
//! scene with the player, the camera and the UI, and a level or two loaded
//! **additively** under it. They all live in the one `World` the renderer, the
//! physics, the scripts and the harness already walk; what this file adds is
//! the bookkeeping that says which scene each entity came from and which id it
//! has in that file.
//!
//! - **The base keeps its ids.** The first scene loaded (the one `load_scene`
//!   replaces everything with) is loaded exactly as it always was, so its file
//!   ids ARE the live ids and a project that never loads a second scene is
//!   byte-for-byte what it was before this file existed.
//! - **Every further scene is remapped.** Two files may both use id 3, so an
//!   additive scene's entities get fresh live ids — above every id in use, in
//!   ascending file-id order, so the allocation is deterministic and a replay
//!   reproduces it — and a hidden `SceneMember` remembers the id each one has
//!   in its own file. Saving maps them back (`extract`), so the file keeps its
//!   own stable ids and an untouched scene re-saves byte-identical.
//! - **`SceneMember` is a component nobody registers.** The serializer, the
//!   schema, the digest, the inspector and Lua all walk the REGISTRY, so they
//!   never see it; the World removes it with its entity, so a recycled id can
//!   never inherit a dead entity's scene. It is a side table the World keeps
//!   clean for free.
//! - **An entity without one belongs to its parent's scene, else to the
//!   active scene** (`ownerOf`). That is how a spawn, a duplicate, a palette
//!   add or a drop lands somewhere without every creation path knowing about
//!   scenes: whatever was made while scene X was the edit target is X's. The
//!   rule holds because the active scene only ever changes through
//!   `setActive`, which `claim`s every unassigned entity for the old one first.
//!
//! Pure: no file I/O and no session. `ops.Session` owns a `SceneSet` and calls
//! these with the live world; the tests drive them with plain worlds.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const entity_remap = @import("entity_remap.zig");

pub const World = world_mod.World;
pub const Entity = world_mod.Entity;
pub const null_entity = world_mod.null_entity;
pub const ComponentRegistry = registry_mod.ComponentRegistry;

/// A loaded scene's handle for as long as it stays loaded. Never reused
/// within a session, so a stale `SceneMember` can never name another scene.
pub const Serial = u16;

/// The serial of a scene `load_scene` replaced everything with: the base whose
/// file ids are the live ids.
pub const base_serial: Serial = 0;

/// How many scenes may be loaded at once: the base and seven more. A game
/// wanting more is streaming, which is a different feature.
pub const max_loaded: usize = 8;

/// Longest scene path the set remembers — the ceiling a `load_scene` reaction
/// and a `SceneLoader` already have.
pub const max_path_len: usize = 127;

/// **Which scene an entity came from, and its id there.** Hidden: never
/// registered, so never saved, hashed, drawn or scripted.
pub const SceneMember = struct {
    scene: Serial = base_serial,
    /// The entity's id in its scene file; `null_entity` until the first save
    /// gives it one (a new entity, or one moved in from another scene).
    file_id: Entity = null_entity,
};

/// One loaded scene.
pub const Loaded = struct {
    serial: Serial = base_serial,
    path: [max_path_len + 1]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn getPath(self: *const Loaded) []const u8 {
        return self.path[0..self.path_len];
    }

    fn setPath(self: *Loaded, text: []const u8) void {
        const room = @min(text.len, max_path_len);
        @memcpy(self.path[0..room], text[0..room]);
        self.path[room] = 0;
        self.path_len = @intCast(room);
    }
};

pub const Error = error{
    /// `max_loaded` scenes are already up.
    TooManyScenes,
    /// A path longer than `max_path_len`.
    PathTooLong,
    OutOfMemory,
};

/// **The loaded scenes**, the base first and then the additive ones in load
/// order. A value type with no allocation: Play copies it whole and Stop puts
/// the copy back.
pub const SceneSet = struct {
    scenes: [max_loaded]Loaded = @splat(.{}),
    count: usize = 0,
    /// The edit target: where a new root entity belongs (`ownerOf`).
    active: Serial = base_serial,
    next_serial: Serial = base_serial + 1,

    /// Nothing loaded (a session before its first scene).
    pub fn clear(self: *SceneSet) void {
        self.* = .{};
    }

    /// One scene, loaded as the base: what every `load_scene` replace leaves.
    pub fn reset(self: *SceneSet, base_path: []const u8) void {
        self.* = .{};
        self.scenes[0] = .{ .serial = base_serial };
        self.scenes[0].setPath(base_path);
        self.count = 1;
    }

    /// Every loaded scene, the base first.
    pub fn slice(self: *const SceneSet) []const Loaded {
        return self.scenes[0..self.count];
    }

    /// The base scene, or null when nothing is loaded.
    pub fn base(self: *const SceneSet) ?*const Loaded {
        if (self.count == 0) return null;
        return &self.scenes[0];
    }

    /// Whether the base was loaded by a replace, so its file ids are its live
    /// ids and a save may write the whole world exactly as it always did.
    pub fn baseIsIdentity(self: *const SceneSet) bool {
        return self.count == 1 and self.scenes[0].serial == base_serial;
    }

    /// Where `path` sits in the list, or null when it is not loaded.
    pub fn indexOf(self: *const SceneSet, path: []const u8) ?usize {
        for (self.slice(), 0..) |*loaded, index| {
            if (samePath(loaded.getPath(), path)) return index;
        }
        return null;
    }

    /// Where the scene with `serial` sits, or null.
    pub fn indexOfSerial(self: *const SceneSet, serial: Serial) ?usize {
        for (self.slice(), 0..) |*loaded, index| {
            if (loaded.serial == serial) return index;
        }
        return null;
    }

    /// The path of the scene with `serial`, or "" when it is not loaded.
    pub fn pathOf(self: *const SceneSet, serial: Serial) []const u8 {
        const index = self.indexOfSerial(serial) orelse return "";
        return self.scenes[index].getPath();
    }

    /// Rename the base (a `save_scene` to a new path, a `rename_scene`).
    pub fn setPathAt(self: *SceneSet, index: usize, path: []const u8) void {
        if (index >= self.count) return;
        self.scenes[index].setPath(path);
    }

    /// Put `path` at the end of the list and hand back its serial.
    pub fn add(self: *SceneSet, path: []const u8) Error!Serial {
        if (path.len > max_path_len) return error.PathTooLong;
        if (self.count >= max_loaded) return error.TooManyScenes;
        const serial = self.next_serial;
        self.next_serial +%= 1;
        // Serial 0 is the identity base's and never comes back.
        if (self.next_serial == base_serial) self.next_serial = base_serial + 1;
        self.scenes[self.count] = .{ .serial = serial };
        self.scenes[self.count].setPath(path);
        self.count += 1;
        return serial;
    }

    /// Take the scene at `index` out of the list. The entities are the
    /// caller's to destroy first (`destroyScene`). The active scene falls back
    /// to the base when it was the one removed; removing the base promotes the
    /// next scene to base.
    pub fn removeAt(self: *SceneSet, index: usize) void {
        if (index >= self.count) return;
        const removed = self.scenes[index].serial;
        for (index..self.count - 1) |cursor| self.scenes[cursor] = self.scenes[cursor + 1];
        self.count -= 1;
        self.scenes[self.count] = .{};
        if (self.active == removed) self.active = if (self.count > 0) self.scenes[0].serial else base_serial;
    }

    /// **Change the edit target.** Every entity that has no `SceneMember` yet
    /// is claimed for the OLD target first, so what was made while it was the
    /// target stays in it.
    pub fn setActive(self: *SceneSet, world: *World, serial: Serial) error{OutOfMemory}!void {
        if (self.active == serial) return;
        try claim(self, world);
        self.active = serial;
    }
};

/// Two project-relative paths name the same file: forward and back slashes
/// alike, case-insensitively on Windows (the rule the watcher uses).
pub fn samePath(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const na: u8 = if (a == '\\') '/' else a;
        const nb: u8 = if (b == '\\') '/' else b;
        if (@import("builtin").os.tag == .windows) {
            if (std.ascii.toLower(na) != std.ascii.toLower(nb)) return false;
        } else if (na != nb) return false;
    }
    return true;
}

/// Deepest hierarchy `ownerOf` walks before giving up (a cycle guard; the
/// World refuses cycles, so this is belt and braces).
const max_walk: usize = 256;

/// **The scene `entity` belongs to**: its own `SceneMember`, else its nearest
/// ancestor's, else the active scene.
pub fn ownerOf(set: *const SceneSet, world: *const World, entity: Entity) Serial {
    var node: ?Entity = entity;
    var depth: usize = 0;
    while (node) |current| : (depth += 1) {
        if (depth > max_walk) break;
        if (world.getComponent(current, SceneMember)) |member| return member.scene;
        node = world.getParent(current);
    }
    return set.active;
}

/// Give every entity without a `SceneMember` one naming the scene `ownerOf`
/// answers now. Called before the active scene changes and before anything
/// that must not have the answer drift (a Play snapshot).
pub fn claim(set: *const SceneSet, world: *World) error{OutOfMemory}!void {
    var pending: std.ArrayList(struct { entity: Entity, scene: Serial }) = .empty;
    defer pending.deinit(world.allocator);
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (world.hasComponent(entity, SceneMember)) continue;
        try pending.append(world.allocator, .{ .entity = entity, .scene = ownerOf(set, world, entity) });
    }
    // Computed first, written after: a parent claimed mid-walk must not change
    // what its children resolve to (it cannot, but the order must not matter).
    for (pending.items) |item| {
        world.setComponent(item.entity, SceneMember, .{ .scene = item.scene }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }
}

/// Every live entity that belongs to `serial`, in ascending live id. Caller frees.
pub fn members(allocator: std.mem.Allocator, set: *const SceneSet, world: *const World, serial: Serial) error{OutOfMemory}![]Entity {
    var list: std.ArrayList(Entity) = .empty;
    errdefer list.deinit(allocator);
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (ownerOf(set, world, entity) == serial) try list.append(allocator, entity);
    }
    return list.toOwnedSlice(allocator);
}

/// How many live entities belong to `serial`.
pub fn countOf(set: *const SceneSet, world: *const World, serial: Serial) usize {
    var total: usize = 0;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (ownerOf(set, world, entity) == serial) total += 1;
    }
    return total;
}

// ─── Loading additively ─────────────────────────────────────────────────────

/// A file id to reuse a live id for (an in-place reload keeps what the file
/// still has, so a selection and a reference survive the reload).
pub const Reuse = std.AutoHashMapUnmanaged(Entity, Entity);

/// **Add `loaded`'s entities to `world` as scene `serial`.** `loaded` holds a
/// scene exactly as the loader read it (file ids); it is not changed.
///
/// Fresh live ids are taken above every id the world has ever handed out, in
/// ascending file-id order: deterministic (a replay gets the same ids), never
/// a recycled id, and the new roots sort by live id exactly as they sort by
/// file id — which is what makes an untouched scene re-save byte-identical.
/// Entity fields are rewritten to the new ids; one naming an id the file does
/// not have is cleared (it would otherwise alias some other live entity).
/// On any failure every entity created here is destroyed again and `world`
/// is as it was. Returns how many entities were added.
pub fn merge(
    allocator: std.mem.Allocator,
    world: *World,
    registry: *const ComponentRegistry,
    loaded: *const World,
    serial: Serial,
    reuse: ?*const Reuse,
) error{ OutOfMemory, TooManyChildren }!usize {
    var mapping = entity_remap.Map.init(allocator);
    defer mapping.deinit();
    var created: std.ArrayList(Entity) = .empty;
    defer created.deinit(allocator);
    var file_ids: std.ArrayList(Entity) = .empty;
    defer file_ids.deinit(allocator);
    errdefer for (created.items) |entity| world.destroyEntity(entity);

    // 1. Ids, in ascending file id.
    var iterator = loaded.entityIterator();
    while (iterator.next()) |file_id| {
        const live = pickLiveId(world, reuse, file_id);
        world.createEntityWithId(live) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `pickLiveId` never picks an id that is alive.
            else => unreachable,
        };
        created.append(allocator, live) catch |err| {
            world.destroyEntity(live);
            return err;
        };
        try file_ids.append(allocator, file_id);
        try mapping.put(file_id, live);
    }

    // 2. Names, components and the membership record.
    for (created.items, file_ids.items) |live, file_id| {
        if (loaded.getName(file_id)) |name| try setOrFail(world.setName(live, name));
        for (registry.allMetas()) |*meta| {
            const bytes = loaded.getComponentByMeta(file_id, meta) orelse continue;
            try setOrFail(world.setComponentByMeta(live, meta, bytes[0..meta.size]));
        }
        try setOrFail(world.setComponent(live, SceneMember, .{ .scene = serial, .file_id = file_id }));
    }

    // 3. The hierarchy, each parent's children in the file's order.
    var parents = loaded.entityIterator();
    while (parents.next()) |file_parent| {
        const children = loaded.getChildren(file_parent) orelse continue;
        const live_parent = mapping.get(file_parent).?;
        for (children) |file_child| {
            const live_child = mapping.get(file_child) orelse continue;
            world.setParent(live_child, live_parent) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyChildren => return error.TooManyChildren,
                // Fresh entities under fresh parents: no cycle, all alive.
                else => unreachable,
            };
        }
    }

    // 4. Entity fields: the file's ids become the live ones.
    for (created.items) |live| {
        entity_remap.entity(world, registry, live, &mapping, .clear) catch unreachable;
    }

    // 5. A file that ordered its roots keeps that order among the world's.
    if (!loaded.rootsAscending()) {
        var roots: std.ArrayList(Entity) = .empty;
        defer roots.deinit(allocator);
        try world.appendRoots(allocator, &roots);
        var order: std.ArrayList(Entity) = .empty;
        defer order.deinit(allocator);
        for (roots.items) |root| {
            if (!isCreated(created.items, root)) try order.append(allocator, root);
        }
        for (loaded.rootOrder()) |file_root| {
            if (mapping.get(file_root)) |live| try order.append(allocator, live);
        }
        world.setRootOrder(order.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Every entry is an alive root, each once.
            else => unreachable,
        };
    }
    return created.items.len;
}

fn setOrFail(result: World.Error!void) error{OutOfMemory}!void {
    result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Every target here is a fresh, alive entity.
        else => unreachable,
    };
}

fn isCreated(created: []const Entity, entity: Entity) bool {
    return std.mem.indexOfScalar(Entity, created, entity) != null;
}

fn pickLiveId(world: *const World, reuse: ?*const Reuse, file_id: Entity) Entity {
    if (reuse) |table| {
        if (table.get(file_id)) |wanted| {
            if (!world.isAlive(wanted)) return wanted;
        }
    }
    return world.entities.next;
}

// ─── Saving one scene ───────────────────────────────────────────────────────

/// What `extract` found worth telling the person: entity fields that pointed
/// into ANOTHER scene (written as null — ids are per file) and entities
/// whose parent is in another scene (written as roots).
pub const ExtractReport = struct {
    cleared_references: usize = 0,
    detached: usize = 0,
    written: usize = 0,
};

/// **Scene `serial` alone, under its file ids**, into the empty world `out` —
/// ready for `serialization.worldToJson`. Members without a file id get one:
/// the base keeps identity (a new entity's file id is its live id, as it
/// always was), an additive scene takes the next id above its highest; the
/// id is written back into the member's `SceneMember`, so the next save
/// agrees with this one.
pub fn extract(
    allocator: std.mem.Allocator,
    set: *const SceneSet,
    world: *World,
    registry: *const ComponentRegistry,
    serial: Serial,
    out: *World,
) error{OutOfMemory}!ExtractReport {
    var report = ExtractReport{};
    const list = try members(allocator, set, world, serial);
    defer allocator.free(list);

    // File ids: kept, identity for the base, or the next free one.
    var to_file = entity_remap.Map.init(allocator);
    defer to_file.deinit();
    var taken = std.AutoHashMap(Entity, void).init(allocator);
    defer taken.deinit();
    var highest: ?Entity = null;
    for (list) |entity| {
        const known = knownFileId(world, entity, serial) orelse continue;
        if (taken.contains(known)) continue;
        try taken.put(known, {});
        try to_file.put(entity, known);
        if (highest == null or known > highest.?) highest = known;
    }
    for (list) |entity| {
        if (to_file.contains(entity)) continue;
        var candidate: Entity = if (highest) |value| value + 1 else 0;
        while (taken.contains(candidate)) candidate += 1;
        try taken.put(candidate, {});
        try to_file.put(entity, candidate);
        highest = candidate;
        // Remember it, so the next save writes the same id.
        world.setComponent(entity, SceneMember, .{ .scene = serial, .file_id = candidate }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    // Entities in ascending FILE id, so the stores fill in file order.
    const ordered = try allocator.dupe(Entity, list);
    defer allocator.free(ordered);
    const ByFileId = struct {
        map: *const entity_remap.Map,
        fn lessThan(context: @This(), left: Entity, right: Entity) bool {
            return context.map.get(left).? < context.map.get(right).?;
        }
    };
    std.mem.sort(Entity, ordered, ByFileId{ .map = &to_file }, ByFileId.lessThan);

    for (ordered) |entity| {
        const file_id = to_file.get(entity).?;
        out.createEntityWithId(file_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        if (world.getName(entity)) |name| try setOrFail(out.setName(file_id, name));
        for (registry.allMetas()) |*meta| {
            const bytes = world.getComponentByMeta(entity, meta) orelse continue;
            try setOrFail(out.setComponentByMeta(file_id, meta, bytes[0..meta.size]));
        }
        report.written += 1;
    }

    // The hierarchy, in the live order; a parent in another scene is not in
    // this file, so its child is a root here.
    for (ordered) |entity| {
        const children = world.getChildren(entity) orelse &[_]Entity{};
        const file_parent = to_file.get(entity).?;
        for (children) |child| {
            const file_child = to_file.get(child) orelse continue;
            out.setParent(file_child, file_parent) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Mirrors a valid live hierarchy.
                else => unreachable,
            };
        }
        if (world.getParent(entity)) |parent| {
            if (!to_file.contains(parent)) report.detached += 1;
        }
    }

    // Roots: the live order, this scene's only, in file ids.
    var roots: std.ArrayList(Entity) = .empty;
    defer roots.deinit(allocator);
    try world.appendRoots(allocator, &roots);
    var order: std.ArrayList(Entity) = .empty;
    defer order.deinit(allocator);
    for (roots.items) |root| {
        if (to_file.get(root)) |file_id| try order.append(allocator, file_id);
    }
    if (!world_mod.isAscending(order.items)) {
        out.setRootOrder(order.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Every entry is a root of `out`, each once.
            else => unreachable,
        };
    }

    // Entity fields: live ids become file ids; one pointing out of this scene
    // cannot be written and becomes null.
    var outs = out.entityIterator();
    while (outs.next()) |file_id| {
        report.cleared_references += countForeign(out, registry, file_id, &to_file);
        entity_remap.entity(out, registry, file_id, &to_file, .clear) catch unreachable;
    }
    return report;
}

/// The file id `entity` already has in `serial`, or null when it needs one.
fn knownFileId(world: *const World, entity: Entity, serial: Serial) ?Entity {
    if (world.getComponent(entity, SceneMember)) |member| {
        if (member.scene == serial and member.file_id != null_entity) return member.file_id;
    }
    // The identity base: the live id IS the file id.
    if (serial == base_serial) return entity;
    return null;
}

/// How many entity fields of `entity` point at something not in `mapping`.
fn countForeign(world: *World, registry: *const ComponentRegistry, entity: Entity, mapping: *const entity_remap.Map) usize {
    const access = @import("../ecs/field_access.zig");
    var total: usize = 0;
    for (registry.allMetas()) |*meta| {
        const bytes = world.getComponentByMeta(entity, meta) orelse continue;
        for (meta.fields) |*descriptor| {
            if (descriptor.field_type != .entity) continue;
            const value = access.readEntity(bytes, descriptor);
            if (value != null_entity and !mapping.contains(value)) total += 1;
        }
        for (meta.rows) |*table| {
            for (0..access.rowCount(bytes, table)) |index| {
                const row = access.rowPtr(bytes, table, index);
                for (table.fields) |*descriptor| {
                    if (descriptor.field_type != .entity) continue;
                    const value = access.readEntity(row, descriptor);
                    if (value != null_entity and !mapping.contains(value)) total += 1;
                }
            }
        }
    }
    return total;
}

// ─── Unloading ──────────────────────────────────────────────────────────────

/// Destroy every entity of scene `serial`. Children in another scene lose
/// their parent and become roots. Returns how many went.
pub fn destroyScene(allocator: std.mem.Allocator, set: *const SceneSet, world: *World, serial: Serial) error{OutOfMemory}!usize {
    const list = try members(allocator, set, world, serial);
    defer allocator.free(list);
    for (list) |entity| world.destroyEntity(entity);
    return list.len;
}

/// The `Reuse` table an in-place reload of `serial` passes to `merge`: each
/// member's file id and the live id it has now.
pub fn reuseTable(allocator: std.mem.Allocator, set: *const SceneSet, world: *const World, serial: Serial) error{OutOfMemory}!Reuse {
    var table: Reuse = .empty;
    errdefer table.deinit(allocator);
    const list = try members(allocator, set, world, serial);
    defer allocator.free(list);
    for (list) |entity| {
        const member = world.getComponent(entity, SceneMember) orelse continue;
        if (member.file_id == null_entity) continue;
        try table.put(allocator, member.file_id, entity);
    }
    return table;
}

// ─── Play and Stop ──────────────────────────────────────────────────────────

/// One entity's membership, for a Play snapshot (the scene JSON a Play takes
/// holds registered components only, so the hidden record travels beside it).
pub const MemberRecord = struct { entity: Entity, member: SceneMember };

/// **What Stop needs to put the scenes back**: the set, and every membership.
pub const Snapshot = struct {
    set: SceneSet,
    records: []MemberRecord,

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        self.* = undefined;
    }
};

/// Capture the set and every explicit membership (claiming the rest first, so
/// nothing is left to the active scene's rule while the world is away).
pub fn capture(allocator: std.mem.Allocator, set: *const SceneSet, world: *World) error{OutOfMemory}!Snapshot {
    // A lone identity base needs no records: nothing in it has one, and
    // nothing in it needs one.
    if (set.baseIsIdentity() and world.entitiesWith(SceneMember).len == 0) {
        return .{ .set = set.*, .records = &.{} };
    }
    try claim(set, world);
    var records: std.ArrayList(MemberRecord) = .empty;
    errdefer records.deinit(allocator);
    for (world.entitiesWith(SceneMember)) |entity| {
        const member = world.getComponent(entity, SceneMember) orelse continue;
        try records.append(allocator, .{ .entity = entity, .member = member.* });
    }
    // Store order is not id order; a snapshot compares equal across runs.
    std.mem.sort(MemberRecord, records.items, {}, struct {
        fn lessThan(_: void, left: MemberRecord, right: MemberRecord) bool {
            return left.entity < right.entity;
        }
    }.lessThan);
    return .{ .set = set.*, .records = try records.toOwnedSlice(allocator) };
}

/// Put a captured membership back onto a world restored from the same
/// snapshot (the ids are the ones it was taken with).
pub fn restore(snapshot: *const Snapshot, set: *SceneSet, world: *World) error{OutOfMemory}!void {
    set.* = snapshot.set;
    for (snapshot.records) |record| {
        if (!world.isAlive(record.entity)) continue;
        world.setComponent(record.entity, SceneMember, record.member) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }
}

/// **Moving a subtree between scenes** (a reparent across them): `entity`
/// and everything under it follow their new parent's scene and lose their old
/// file ids (the next save gives them new ones in the new file). Nothing
/// happens when the scene does not change.
pub fn followParent(allocator: std.mem.Allocator, set: *const SceneSet, world: *World, entity: Entity) error{OutOfMemory}!void {
    const parent = world.getParent(entity) orelse return;
    const scene = ownerOf(set, world, parent);
    var stack: std.ArrayList(Entity) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, entity);
    while (stack.pop()) |current| {
        // An entity with no record already resolves through its new parent;
        // one with a record for another scene is moved.
        if (world.getComponent(current, SceneMember)) |member| {
            if (member.scene != scene) {
                world.setComponent(current, SceneMember, .{ .scene = scene }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        }
        for (world.getChildren(current) orelse &[_]Entity{}) |child| try stack.append(allocator, child);
    }
}

test {
    _ = @import("scene_set_tests.zig");
}
