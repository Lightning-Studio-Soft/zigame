//! **Prefabs** (docs/PROJECT_FORMAT.md → "Prefabs").
//!
//! A prefab is an ordinary scene file with exactly one root, kept under
//! `prefabs/`. A scene (or another prefab) that uses one stores an INSTANCE:
//! one entity entry that names the file and keeps only what differs.
//!
//! ```json
//! { "id": 12, "name": "Player", "parent": null,
//!   "prefab": { "source": "prefabs/player.json",
//!               "ids": {"1": 13, "2": 14},
//!               "overrides": { "2": { "components": { "MeshRenderer": { "material": "red" } } } } },
//!   "components": { "Transform": { "position": [3, 0, 0] } } }
//! ```
//!
//! - `ids` maps every entity of the prefab file (by the id it has THERE) to the
//!   id it has in this scene, so an instance's entities keep their ids across
//!   save and load like every other entity; `null` means this instance deleted
//!   it (and its subtree). A prefab entity the map does not name (the prefab
//!   grew one since) gets a fresh id, written on the next save.
//! - the entry's own `components` are the ROOT's overrides; `overrides` holds
//!   every other entity's, keyed like `ids`. A component object lists only the
//!   fields that differ (a row table is replaced whole, as everywhere), `null`
//!   removes a component the prefab has, and a component the prefab entity
//!   lacks is written whole. `name` and `children` override the entity's name
//!   and its sibling order.
//! - entities a person ADDED under an instance are ordinary entries whose
//!   `parent` is one of the instance's ids.
//! - with nothing but `source` to say, `"prefab"` is the string shorthand.
//!
//! **In memory an instance is ordinary entities.** `loadDocument` expands every
//! entry (recursively: a prefab may hold instances of other prefabs, and a
//! prefab that contains itself is refused), and each expanded entity carries a
//! `Prefab` component (`components/prefab.zig`) saying which instance and
//! which of the prefab's entities it is. `writeDocument` is the inverse: it
//! diffs every instance against its prefab and writes the entry back. Nothing
//! else in the engine knows prefabs exist — the tick, the renderer, physics,
//! scripts and the digest all see plain entities.
//!
//! **Pure.** The core never opens a file: a `Library` reads prefab texts
//! through a `Reader` the host supplies, and keeps both the text each instance
//! was expanded from and the parsed prefab, so a save diffs against exactly
//! what the world was built from even if the file changed on disk since
//! (`reload` is how a change on disk reaches the instances, keeping their
//! overrides).
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const serialization = @import("serialization.zig");
const entity_remap = @import("entity_remap.zig");
const hierarchy = @import("hierarchy.zig");
const prefab_component = @import("../components/prefab.zig");
const formats = @import("../project/formats.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
/// The component every entity of an instance carries.
pub const Link = prefab_component.Prefab;
pub const Diag = serialization.Diag;
pub const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

/// Where prefab files live, project-relative.
pub const folder = "prefabs";
/// How deep prefabs may nest (a prefab holding an instance of a prefab …).
pub const max_depth: usize = 16;
/// **The most entities one expanded document may hold** — the scene format's
/// own limit (`serialization.max_entity_id`), so nothing is ever made that
/// could not be saved. Depth and cycles alone did not bound a load: five small
/// files of 64 instances each expand to billions of entities.
/// Checked before an instance is made, never after.
pub const max_entities: usize = @as(usize, serialization.max_entity_id) + 1;

/// Everything a document load can refuse: the scene format's own failures
/// plus the three a prefab adds.
pub const LoadError = serialization.LoadError || error{
    /// An instance names a prefab file that is not there or cannot be read.
    PrefabNotFound,
    /// A prefab contains itself, directly or through another prefab.
    PrefabCycle,
    /// A prefab file is not a prefab: not JSON, not exactly one root, or
    /// nested deeper than `max_depth`.
    InvalidPrefab,
};

/// The keys an instance entry may carry.
const instance_keys = [_][]const u8{ "id", "name", "parent", "children", "prefab", "components" };
const prefab_object_keys = [_][]const u8{ "source", "ids", "overrides" };
const override_keys = [_][]const u8{ "name", "children", "components" };

// ─── Diagnostics ───────────────────────────────────────────────────────────

fn setDiag(diag: *Diag, comptime fmt: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(&diag.buffer);
    writer.print(fmt, args) catch {};
    diag.len = writer.buffered().len;
}

/// Put `prefix` in front of the message already in `diag`.
fn prefixDiag(diag: *Diag, comptime fmt: []const u8, args: anytype) void {
    var copy: [256]u8 = undefined;
    const inner = diag.message();
    @memcpy(copy[0..inner.len], inner);
    var writer: std.Io.Writer = .fixed(&diag.buffer);
    writer.print(fmt, args) catch {};
    writer.writeAll(copy[0..inner.len]) catch {};
    diag.len = writer.buffered().len;
}

/// **Things a load forgave.** A prefab is shared: when its author deletes an
/// entity every scene's overrides of it go stale, and refusing every level
/// over that would be the wrong answer. The loader skips what no longer
/// applies and says so here; `zigame check` turns each note into a warning and
/// the next save drops it.
pub const Note = struct {
    /// The entry the note is about (the instance root), when there is one.
    entity: ?Entity,
    message: []u8,
};

/// A list of `Note`s, owned by `allocator`.
pub const Notes = struct {
    allocator: Allocator,
    list: std.ArrayList(Note) = .empty,

    pub fn init(allocator: Allocator) Notes {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Notes) void {
        for (self.list.items) |item| self.allocator.free(item.message);
        self.list.deinit(self.allocator);
    }

    /// Record one note. Running out of memory drops it: a note is advice.
    pub fn add(self: *Notes, entity: ?Entity, comptime fmt: []const u8, args: anytype) void {
        const message = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        self.list.append(self.allocator, .{ .entity = entity, .message = message }) catch self.allocator.free(message);
    }

    pub fn items(self: *const Notes) []const Note {
        return self.list.items;
    }
};

fn addNote(notes: ?*Notes, entity: ?Entity, comptime fmt: []const u8, args: anytype) void {
    if (notes) |list| list.add(entity, fmt, args);
}

// ─── The library: prefab texts and parsed prefabs ──────────────────────────

/// Where prefab files come from: the host's file system in the engine, a map
/// in a test. Returns bytes allocated with `allocator`.
pub const Reader = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) anyerror![]u8,
};

/// **A prefab, expanded**: its own world (the prefab file's ids), its one root,
/// the entities parents-first, and every prefab file it was built from.
pub const Base = struct {
    world: World,
    root: Entity,
    /// Parents before children, children in their order.
    order: []Entity,
    /// This file and every prefab it nests, so a change to one of them can
    /// find every instance it reaches.
    sources: [][]u8,

    pub fn deinit(self: *Base, allocator: Allocator) void {
        self.world.deinit();
        allocator.free(self.order);
        for (self.sources) |source| allocator.free(source);
        allocator.free(self.sources);
    }

    /// Whether the prefab has an entity with this (prefab-file) id.
    pub fn has(self: *const Base, local: Entity) bool {
        return self.world.isAlive(local);
    }

    /// The parent of a prefab entity, in prefab-file ids.
    pub fn parentOf(self: *const Base, local: Entity) ?Entity {
        return self.world.getParent(local);
    }

    /// Whether `path` is this prefab or one it nests.
    pub fn dependsOn(self: *const Base, path: []const u8) bool {
        for (self.sources) |source| {
            if (std.mem.eql(u8, source, path)) return true;
        }
        return false;
    }
};

/// **The prefab texts a world was built from, and the prefabs parsed from
/// them.** One per session. A text is read once and kept, so saving diffs
/// against exactly what the instances were expanded from; `setText` /
/// `forget` are how a new version arrives (hot reload, `apply_prefab`,
/// `make_prefab`), and every parsed prefab is dropped when any text changes,
/// because a prefab nesting the changed one changed too.
pub const Library = struct {
    allocator: Allocator,
    registry: *const ComponentRegistry,
    reader: ?Reader,
    texts: std.StringHashMapUnmanaged(TextEntry) = .empty,
    bases: std.StringHashMapUnmanaged(BaseEntry) = .empty,
    /// Moves whenever a text changes, so a cache over this library (the
    /// drawer's) knows to refresh.
    revision: u32 = 0,

    const TextEntry = union(enum) { text: []u8, missing, unreadable };
    const BaseEntry = union(enum) { base: *Base, failed: Failure };
    const Failure = struct { err: LoadError, message: []u8 };

    pub fn init(allocator: Allocator, registry: *const ComponentRegistry, reader: ?Reader) Library {
        return .{ .allocator = allocator, .registry = registry, .reader = reader };
    }

    pub fn deinit(self: *Library) void {
        self.clear();
        self.texts.deinit(self.allocator);
        self.bases.deinit(self.allocator);
    }

    /// Forget every text and every parsed prefab: the next use reads the
    /// files again. Every scene load starts here.
    pub fn clear(self: *Library) void {
        self.clearBases();
        var iter = self.texts.iterator();
        while (iter.next()) |entry| {
            switch (entry.value_ptr.*) {
                .text => |bytes| self.allocator.free(bytes),
                else => {},
            }
            self.allocator.free(entry.key_ptr.*);
        }
        self.texts.clearRetainingCapacity();
        self.revision +%= 1;
    }

    fn clearBases(self: *Library) void {
        var iter = self.bases.iterator();
        while (iter.next()) |entry| {
            switch (entry.value_ptr.*) {
                .base => |built| {
                    built.deinit(self.allocator);
                    self.allocator.destroy(built);
                },
                .failed => |failure| self.allocator.free(failure.message),
            }
            self.allocator.free(entry.key_ptr.*);
        }
        self.bases.clearRetainingCapacity();
    }

    /// The text of the prefab at `path`, read once and then kept.
    pub fn text(self: *Library, path: []const u8) error{ OutOfMemory, PrefabNotFound }![]const u8 {
        if (self.texts.get(path)) |entry| return switch (entry) {
            .text => |bytes| bytes,
            .missing, .unreadable => error.PrefabNotFound,
        };
        const entry: TextEntry = blk: {
            const reader = self.reader orelse break :blk .missing;
            const bytes = reader.read(reader.ctx, self.allocator, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound => break :blk .missing,
                else => break :blk .unreadable,
            };
            break :blk .{ .text = bytes };
        };
        const key = self.allocator.dupe(u8, path) catch |err| {
            switch (entry) {
                .text => |bytes| self.allocator.free(bytes),
                else => {},
            }
            return err;
        };
        self.texts.put(self.allocator, key, entry) catch |err| {
            self.allocator.free(key);
            switch (entry) {
                .text => |bytes| self.allocator.free(bytes),
                else => {},
            }
            return err;
        };
        return switch (entry) {
            .text => |bytes| bytes,
            .missing, .unreadable => error.PrefabNotFound,
        };
    }

    /// Whether the library holds a text for `path` (read or set).
    pub fn hasText(self: *const Library, path: []const u8) bool {
        const entry = self.texts.get(path) orelse return false;
        return entry == .text;
    }

    /// Replace the text of `path` (a copy is kept) and drop every parsed
    /// prefab. What `apply_prefab`, `make_prefab` and a reload call.
    pub fn setText(self: *Library, path: []const u8, bytes: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        if (self.texts.getEntry(path)) |entry| {
            switch (entry.value_ptr.*) {
                .text => |old| self.allocator.free(old),
                else => {},
            }
            entry.value_ptr.* = .{ .text = copy };
        } else {
            const key = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(key);
            try self.texts.put(self.allocator, key, .{ .text = copy });
        }
        self.clearBases();
        self.revision +%= 1;
    }

    /// Forget one text (the next use reads the file again) and every parsed
    /// prefab.
    pub fn forget(self: *Library, path: []const u8) void {
        if (self.texts.fetchRemove(path)) |removed| {
            switch (removed.value) {
                .text => |bytes| self.allocator.free(bytes),
                else => {},
            }
            self.allocator.free(removed.key);
        }
        self.clearBases();
        self.revision +%= 1;
    }

    /// **The prefab at `path`, expanded** (nested prefabs included), parsed
    /// once and kept until a text changes. A failure is kept too, with its
    /// message, so a broken prefab costs one parse, not one per frame.
    pub fn base(self: *Library, path: []const u8, diag: *Diag) LoadError!*const Base {
        var stack = Stack{};
        return self.baseNested(path, &stack, diag);
    }

    fn baseNested(self: *Library, path: []const u8, stack: *Stack, diag: *Diag) LoadError!*const Base {
        if (self.bases.get(path)) |entry| switch (entry) {
            .base => |found| return found,
            .failed => |failure| {
                setDiag(diag, "{s}", .{failure.message});
                return failure.err;
            },
        };
        if (stack.contains(path)) {
            var writer: std.Io.Writer = .fixed(&diag.buffer);
            writer.print("{s} contains itself (", .{path}) catch {};
            for (stack.slice()) |outer| writer.print("{s} -> ", .{outer}) catch {};
            writer.print("{s})", .{path}) catch {};
            diag.len = writer.buffered().len;
            // Not remembered: the cycle is a property of the chain being
            // loaded, and the outer loads remember their own failure.
            return error.PrefabCycle;
        }
        if (stack.len >= max_depth) {
            setDiag(diag, "{s}: prefabs nest more than {d} deep", .{ path, max_depth });
            return error.InvalidPrefab;
        }
        const built = self.build(path, stack, diag) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.remember(path, .{ .failed = .{ .err = err, .message = self.allocator.dupe(u8, diag.message()) catch return err } });
            return err;
        };
        const key = self.allocator.dupe(u8, path) catch {
            built.deinit(self.allocator);
            self.allocator.destroy(built);
            return error.OutOfMemory;
        };
        self.bases.put(self.allocator, key, .{ .base = built }) catch {
            self.allocator.free(key);
            built.deinit(self.allocator);
            self.allocator.destroy(built);
            return error.OutOfMemory;
        };
        return built;
    }

    fn remember(self: *Library, path: []const u8, entry: BaseEntry) void {
        const key = self.allocator.dupe(u8, path) catch {
            switch (entry) {
                .failed => |failure| self.allocator.free(failure.message),
                .base => {},
            }
            return;
        };
        self.bases.put(self.allocator, key, entry) catch {
            self.allocator.free(key);
            switch (entry) {
                .failed => |failure| self.allocator.free(failure.message),
                .base => {},
            }
        };
    }

    fn build(self: *Library, path: []const u8, stack: *Stack, diag: *Diag) LoadError!*Base {
        const bytes = self.text(path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PrefabNotFound => {
                setDiag(diag, "prefab {s} does not exist", .{path});
                return error.PrefabNotFound;
            },
        };
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const document = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                setDiag(diag, "{s}: not valid JSON ({s})", .{ path, @errorName(err) });
                return error.InvalidPrefab;
            },
        };

        const made = try self.allocator.create(Base);
        errdefer self.allocator.destroy(made);
        made.* = .{ .world = World.init(self.allocator), .root = null_entity, .order = &.{}, .sources = &.{} };
        errdefer made.world.deinit();

        var used: std.ArrayList([]const u8) = .empty;
        defer used.deinit(arena);
        stack.push(path);
        defer stack.pop();
        var context = Context{ .library = self, .arena = arena, .stack = stack, .diag = diag, .used = &used };
        context.loadInto(&made.world, document) catch |err| {
            if (err != error.OutOfMemory) prefixDiag(diag, "{s}: ", .{path});
            return err;
        };

        var roots: std.ArrayList(Entity) = .empty;
        defer roots.deinit(self.allocator);
        try made.world.appendRoots(self.allocator, &roots);
        if (roots.items.len != 1) {
            setDiag(diag, "{s}: a prefab has exactly one root entity (this one has {d})", .{ path, roots.items.len });
            return error.InvalidPrefab;
        }
        made.root = roots.items[0];
        made.order = try preorder(self.allocator, &made.world, made.root);
        errdefer self.allocator.free(made.order);

        var sources: std.ArrayList([]u8) = .empty;
        errdefer {
            for (sources.items) |source| self.allocator.free(source);
            sources.deinit(self.allocator);
        }
        try sources.append(self.allocator, try self.allocator.dupe(u8, path));
        for (used.items) |nested| {
            var seen = false;
            for (sources.items) |source| {
                if (std.mem.eql(u8, source, nested)) seen = true;
            }
            if (!seen) try sources.append(self.allocator, try self.allocator.dupe(u8, nested));
        }
        made.sources = try sources.toOwnedSlice(self.allocator);
        return made;
    }
};

const Stack = struct {
    paths: [max_depth][]const u8 = undefined,
    len: usize = 0,

    fn contains(self: *const Stack, path: []const u8) bool {
        for (self.slice()) |candidate| {
            if (std.mem.eql(u8, candidate, path)) return true;
        }
        return false;
    }

    fn push(self: *Stack, path: []const u8) void {
        self.paths[self.len] = path;
        self.len += 1;
    }

    fn pop(self: *Stack) void {
        self.len -= 1;
    }

    fn slice(self: *const Stack) []const []const u8 {
        return self.paths[0..self.len];
    }
};

/// Every entity under `root` (root included), parents first, children in order.
fn preorder(allocator: Allocator, world: *const World, root: Entity) error{OutOfMemory}![]Entity {
    var out: std.ArrayList(Entity) = .empty;
    errdefer out.deinit(allocator);
    try appendPreorder(allocator, world, root, &out);
    return out.toOwnedSlice(allocator);
}

fn appendPreorder(allocator: Allocator, world: *const World, entity: Entity, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
    try out.append(allocator, entity);
    for (world.getChildren(entity) orelse &.{}) |child| try appendPreorder(allocator, world, child, out);
}

// ─── Instances, as a file says them ────────────────────────────────────────

/// One instance entry, parsed. Everything lives in the load's arena.
pub const Spec = struct {
    /// The instance root's id in the scene.
    id: Entity,
    /// The prefab file.
    source: []const u8,
    /// The root's name; null takes the prefab root's.
    name: ?[]const u8 = null,
    /// The root's parent; null is a scene root.
    parent: ?Entity = null,
    /// The root's sibling order, when the file gives one.
    children: ?[]const Entity = null,
    /// The root's component overrides (`{"Comp": {fields} | null}`).
    components: ?ObjectMap = null,
    /// Prefab id -> scene id; a null value is an entity this instance deleted.
    ids: std.AutoArrayHashMapUnmanaged(Entity, ?Entity) = .empty,
    /// Prefab id -> that entity's overrides (the root's are above).
    overrides: std.AutoArrayHashMapUnmanaged(Entity, Override) = .empty,
};

/// The overrides of one entity of an instance other than its root.
pub const Override = struct {
    name: ?[]const u8 = null,
    children: ?[]const Entity = null,
    components: ?ObjectMap = null,
};

fn isOneOf(key: []const u8, allowed: []const []const u8) bool {
    for (allowed) |candidate| {
        if (std.mem.eql(u8, candidate, key)) return true;
    }
    return false;
}

/// An entity id out of a file, or null past `serialization.max_entity_id`:
/// an instance's ids are CREATED, and the counter that numbers the prefab's
/// entities it does not name starts above the highest of them. (A prefab-
/// local id — an `ids` or `overrides` KEY — only looks an entity up: `idKey`.)
fn idOf(value: Value) ?Entity {
    return switch (value) {
        .integer => |raw| if (raw >= 0 and raw <= serialization.max_entity_id) @intCast(raw) else null,
        else => null,
    };
}

fn idKey(key: []const u8) ?Entity {
    const parsed = std.fmt.parseInt(Entity, key, 10) catch return null;
    if (parsed == null_entity) return null;
    return parsed;
}

fn idList(arena: Allocator, value: Value, diag: *Diag, owner: Entity, what: []const u8) LoadError![]const Entity {
    const items = switch (value) {
        .array => |array| array.items,
        else => {
            setDiag(diag, "entity {d}: \"{s}\" must be an array of entity ids", .{ owner, what });
            return error.InvalidEntity;
        },
    };
    const out = try arena.alloc(Entity, items.len);
    for (items, out) |item, *slot| {
        slot.* = idOf(item) orelse {
            setDiag(diag, "entity {d}: \"{s}\" must be an array of entity ids", .{ owner, what });
            return error.InvalidEntity;
        };
    }
    return out;
}

fn componentsObject(value: Value, diag: *Diag, owner: Entity) LoadError!?ObjectMap {
    return switch (value) {
        .null => null,
        .object => |object| {
            var iter = object.iterator();
            while (iter.next()) |entry| switch (entry.value_ptr.*) {
                .object, .null => {},
                else => {
                    setDiag(diag, "entity {d}: an instance's \"{s}\" must be an object of fields, or null to remove it", .{ owner, entry.key_ptr.* });
                    return error.InvalidEntity;
                },
            };
            return object;
        },
        else => {
            setDiag(diag, "entity {d}: \"components\" must be an object", .{owner});
            return error.InvalidEntity;
        },
    };
}

/// Parse one instance entry (an entity entry with a `"prefab"` key).
pub fn parseSpec(arena: Allocator, entry: ObjectMap, diag: *Diag) LoadError!Spec {
    const id = idOf(entry.get("id") orelse Value.null) orelse {
        setDiag(diag, "an instance entry needs a non-negative integer \"id\"", .{});
        return error.InvalidEntity;
    };
    diag.entity = id;
    for (entry.keys()) |key| {
        if (!isOneOf(key, &instance_keys)) {
            setDiag(diag, "entity {d}: unknown key \"{s}\" (expected id, name, parent, children, prefab, components)", .{ id, key });
            return error.InvalidEntity;
        }
    }
    var spec = Spec{ .id = id, .source = "" };
    if (entry.get("name")) |value| switch (value) {
        .string => |name| {
            if (name.len > world_mod.Name.max_len) {
                setDiag(diag, "entity {d}: name is longer than {d} bytes", .{ id, world_mod.Name.max_len });
                return error.InvalidEntity;
            }
            spec.name = name;
        },
        .null => {},
        else => {
            setDiag(diag, "entity {d}: \"name\" must be a string or null", .{id});
            return error.InvalidEntity;
        },
    };
    if (entry.get("parent")) |value| switch (value) {
        .null => {},
        else => spec.parent = idOf(value) orelse {
            setDiag(diag, "entity {d}: \"parent\" must be an entity id or null", .{id});
            return error.InvalidEntity;
        },
    };
    if (entry.get("children")) |value| spec.children = try idList(arena, value, diag, id, "children");
    if (entry.get("components")) |value| spec.components = try componentsObject(value, diag, id);

    switch (entry.get("prefab").?) {
        .string => |source| spec.source = source,
        .object => |object| {
            for (object.keys()) |key| {
                if (!isOneOf(key, &prefab_object_keys)) {
                    setDiag(diag, "entity {d}: \"prefab\" has an unknown key \"{s}\" (expected source, ids, overrides)", .{ id, key });
                    return error.InvalidEntity;
                }
            }
            spec.source = switch (object.get("source") orelse Value.null) {
                .string => |source| source,
                else => {
                    setDiag(diag, "entity {d}: \"prefab\" needs a \"source\" file", .{id});
                    return error.InvalidEntity;
                },
            };
            if (object.get("ids")) |ids| {
                const map = switch (ids) {
                    .object => |map| map,
                    else => {
                        setDiag(diag, "entity {d}: prefab \"ids\" must map prefab ids to scene ids", .{id});
                        return error.InvalidEntity;
                    },
                };
                var iter = map.iterator();
                while (iter.next()) |item| {
                    const local = idKey(item.key_ptr.*) orelse {
                        setDiag(diag, "entity {d}: prefab \"ids\" key \"{s}\" is not an entity id", .{ id, item.key_ptr.* });
                        return error.InvalidEntity;
                    };
                    const scene: ?Entity = switch (item.value_ptr.*) {
                        .null => null,
                        else => idOf(item.value_ptr.*) orelse {
                            setDiag(diag, "entity {d}: prefab \"ids\".{s} must be an entity id or null", .{ id, item.key_ptr.* });
                            return error.InvalidEntity;
                        },
                    };
                    try spec.ids.put(arena, local, scene);
                }
            }
            if (object.get("overrides")) |overrides| {
                const map = switch (overrides) {
                    .object => |map| map,
                    else => {
                        setDiag(diag, "entity {d}: prefab \"overrides\" must be an object keyed by prefab id", .{id});
                        return error.InvalidEntity;
                    },
                };
                var iter = map.iterator();
                while (iter.next()) |item| {
                    const local = idKey(item.key_ptr.*) orelse {
                        setDiag(diag, "entity {d}: prefab \"overrides\" key \"{s}\" is not an entity id", .{ id, item.key_ptr.* });
                        return error.InvalidEntity;
                    };
                    const fields = switch (item.value_ptr.*) {
                        .object => |fields| fields,
                        else => {
                            setDiag(diag, "entity {d}: prefab \"overrides\".{s} must be an object", .{ id, item.key_ptr.* });
                            return error.InvalidEntity;
                        },
                    };
                    var override = Override{};
                    for (fields.keys()) |key| {
                        if (!isOneOf(key, &override_keys)) {
                            setDiag(diag, "entity {d}: prefab \"overrides\".{s} has an unknown key \"{s}\" (expected name, children, components)", .{ id, item.key_ptr.*, key });
                            return error.InvalidEntity;
                        }
                    }
                    if (fields.get("name")) |value| switch (value) {
                        .string => |name| {
                            if (name.len > world_mod.Name.max_len) {
                                setDiag(diag, "entity {d}: an override's name is longer than {d} bytes", .{ id, world_mod.Name.max_len });
                                return error.InvalidEntity;
                            }
                            override.name = name;
                        },
                        .null => {},
                        else => {
                            setDiag(diag, "entity {d}: an override's \"name\" must be a string", .{id});
                            return error.InvalidEntity;
                        },
                    };
                    if (fields.get("children")) |value| override.children = try idList(arena, value, diag, id, "children");
                    if (fields.get("components")) |value| override.components = try componentsObject(value, diag, id);
                    try spec.overrides.put(arena, local, override);
                }
            }
        },
        else => {
            setDiag(diag, "entity {d}: \"prefab\" must be a file path or an object with a \"source\"", .{id});
            return error.InvalidEntity;
        },
    }
    if (spec.source.len == 0 or spec.source.len > prefab_component.max_source_len) {
        setDiag(diag, "entity {d}: the prefab path must be 1 to {d} bytes", .{ id, prefab_component.max_source_len });
        return error.InvalidEntity;
    }
    return spec;
}

// ─── Expanding a document ──────────────────────────────────────────────────

/// Where a fresh id comes from while an instance is expanded.
const IdSource = union(enum) {
    /// A document load: the next id no entry of the document claims.
    counter: *Entity,
    /// A live world (`instantiate`, a rebuild): whatever it hands out.
    world,
};

const Mode = enum { fresh, rebuild };

/// Prefab id -> scene id for one expanded instance.
pub const Mapping = std.AutoArrayHashMapUnmanaged(Entity, Entity);

const Context = struct {
    library: *Library,
    arena: Allocator,
    stack: *Stack,
    diag: *Diag,
    notes: ?*Notes = null,
    /// Every prefab path this load used (for `Base.sources`).
    used: ?*std.ArrayList([]const u8) = null,

    fn registry(self: *const Context) *const ComponentRegistry {
        return self.library.registry;
    }

    fn baseFor(self: *Context, spec: *const Spec) LoadError!*const Base {
        const found = self.library.baseNested(spec.source, self.stack, self.diag) catch |err| {
            if (err != error.OutOfMemory) prefixDiag(self.diag, "entity {d}: ", .{spec.id});
            self.diag.entity = spec.id;
            return err;
        };
        if (self.used) |used| {
            for (found.sources) |source| try used.append(self.arena, source);
        }
        return found;
    }

    /// Replace `out`'s contents with the document, expanding every instance.
    fn loadInto(self: *Context, out: *World, written: Value) LoadError!void {
        const registry_ptr = self.registry();
        const document = try serialization.sceneOfToday(self.arena, written, self.diag);
        const object = switch (document) {
            .object => |object| object,
            else => return serialization.worldFromValueDiag(out, registry_ptr, document, self.diag),
        };
        const entries = switch (object.get("entities") orelse Value.null) {
            .array => |array| array.items,
            else => return serialization.worldFromValueDiag(out, registry_ptr, document, self.diag),
        };
        var any_instance = false;
        for (entries) |entry| {
            if (entry == .object and entry.object.get("prefab") != null) any_instance = true;
        }
        // A scene with no instance is exactly what it always was.
        if (!any_instance) return serialization.worldFromValueDiag(out, registry_ptr, document, self.diag);

        // Every id the document claims, so a fresh one never collides.
        var specs: std.ArrayList(Spec) = .empty;
        var spec_index = std.AutoHashMap(usize, usize).init(self.arena);
        var highest: ?Entity = null;
        for (entries, 0..) |entry, position| {
            if (entry != .object) continue;
            if (idOf(entry.object.get("id") orelse Value.null)) |id| highest = @max(highest orelse id, id);
            if (entry.object.get("prefab") == null) continue;
            const spec = try parseSpec(self.arena, entry.object, self.diag);
            for (spec.ids.values()) |maybe| {
                if (maybe) |scene| highest = @max(highest orelse scene, scene);
            }
            try spec_index.put(position, specs.items.len);
            try specs.append(self.arena, spec);
        }
        var next: Entity = if (highest) |top| top + 1 else 0;

        // The plain entries alone, without links: every link is made below,
        // in file order, once every id exists.
        var plain_entries = std.json.Array.init(self.arena);
        for (entries, 0..) |entry, position| {
            if (spec_index.contains(position)) continue;
            if (entry != .object) {
                try plain_entries.append(entry);
                continue;
            }
            var copy: ObjectMap = .empty;
            var iter = entry.object.iterator();
            while (iter.next()) |item| {
                if (std.mem.eql(u8, item.key_ptr.*, "parent") or std.mem.eql(u8, item.key_ptr.*, "children")) continue;
                try copy.put(self.arena, item.key_ptr.*, item.value_ptr.*);
            }
            try plain_entries.append(.{ .object = copy });
        }
        var plain: ObjectMap = .empty;
        var top_iter = object.iterator();
        while (top_iter.next()) |item| {
            if (std.mem.eql(u8, item.key_ptr.*, "entities") or std.mem.eql(u8, item.key_ptr.*, "roots")) continue;
            try plain.put(self.arena, item.key_ptr.*, item.value_ptr.*);
        }
        try plain.put(self.arena, "entities", .{ .array = plain_entries });

        var fresh = World.init(out.allocator);
        errdefer fresh.deinit();
        try serialization.worldFromValueDiag(&fresh, registry_ptr, .{ .object = plain }, self.diag);

        // Each instance, expanded; ids that name nothing any more (a prefab
        // entity since deleted) remember whose they were, so an entity added
        // under one can move up to the instance instead of failing the load.
        var stale_parents = std.AutoHashMap(Entity, Entity).init(self.arena);
        var mappings: std.ArrayList(Mapping) = .empty;
        // Every prefab this document places, and what they add up to — BEFORE
        // one entity of them is made.
        const found_bases = try self.arena.alloc(*const Base, specs.items.len);
        var total: usize = fresh.entityCount();
        for (specs.items, found_bases) |*spec, *found| {
            found.* = try self.baseFor(spec);
            total +|= found.*.order.len;
        }
        if (total > max_entities) {
            setDiag(self.diag, "expands to {d} entities, more than one scene may hold ({d})", .{ total, max_entities });
            return error.InvalidPrefab;
        }
        for (specs.items, found_bases) |*spec, found| {
            const mapping = try materialize(self.arena, &fresh, registry_ptr, found, spec, .fresh, .{ .counter = &next }, self.diag, self.notes);
            for (spec.ids.values()) |maybe| {
                const scene = maybe orelse continue;
                if (!fresh.isAlive(scene)) try stale_parents.put(scene, spec.id);
            }
            try mappings.append(self.arena, mapping);
        }

        // Links, in file order — the order a plain scene makes them in.
        for (entries, 0..) |entry, position| {
            if (entry != .object) continue;
            const id = idOf(entry.object.get("id") orelse Value.null) orelse continue;
            self.diag.entity = id;
            const parent_value: Value = if (spec_index.get(position)) |index|
                (if (specs.items[index].parent) |parent| Value{ .integer = parent } else Value.null)
            else
                entry.object.get("parent") orelse Value.null;
            const parent: Entity = switch (parent_value) {
                .null => continue,
                else => idOf(parent_value) orelse {
                    setDiag(self.diag, "entity {d}: \"parent\" must be an entity id or null", .{id});
                    return error.InvalidEntity;
                },
            };
            var target = parent;
            if (!fresh.isAlive(target)) {
                const root = stale_parents.get(target) orelse {
                    setDiag(self.diag, "entity {d}: parent {d} is not in the scene", .{ id, parent });
                    return error.UnknownParent;
                };
                addNote(self.notes, id, "entity {d}: its parent {d} was an entity of the instance {d} that its prefab no longer has; it moved up to the instance", .{ id, parent, root });
                target = root;
            }
            fresh.setParent(id, target) catch |err| switch (err) {
                error.HierarchyCycle => {
                    setDiag(self.diag, "entity {d}: parent {d} creates a cycle", .{ id, target });
                    return error.HierarchyCycle;
                },
                error.TooManyChildren => {
                    setDiag(self.diag, "entity {d}: parent {d} already has {d} children", .{ id, target, world_mod.Children.max_children });
                    return error.TooManyChildren;
                },
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    setDiag(self.diag, "entity {d}: parent {d} is not in the scene", .{ id, target });
                    return error.UnknownParent;
                },
            };
        }

        // Sibling orders: a plain entry's list is held to the scene rules; an
        // instance's is forgiving, because the prefab under it may have moved.
        for (entries, 0..) |entry, position| {
            if (entry != .object) continue;
            const id = idOf(entry.object.get("id") orelse Value.null) orelse continue;
            if (spec_index.get(position)) |index| {
                const spec = &specs.items[index];
                if (spec.children) |order| try forgivingOrder(self.arena, &fresh, spec.id, order);
                const mapping = &mappings.items[index];
                var iter = spec.overrides.iterator();
                while (iter.next()) |item| {
                    const order = item.value_ptr.children orelse continue;
                    const scene = mapping.get(item.key_ptr.*) orelse continue;
                    try forgivingOrder(self.arena, &fresh, scene, order);
                }
                continue;
            }
            const order_value = entry.object.get("children") orelse continue;
            self.diag.entity = id;
            const listed = try idList(self.arena, order_value, self.diag, id, "children");
            const current = fresh.getChildren(id) orelse &[_]Entity{};
            for (listed, 0..) |child, index| {
                if (std.mem.indexOfScalar(Entity, current, child) == null) {
                    setDiag(self.diag, "entity {d}: \"children\" lists {d}, which is not its child", .{ id, child });
                    return error.InvalidEntity;
                }
                if (std.mem.indexOfScalar(Entity, listed[0..index], child) != null) {
                    setDiag(self.diag, "entity {d}: \"children\" lists {d} twice", .{ id, child });
                    return error.InvalidEntity;
                }
            }
            fresh.setChildOrder(id, listed) catch return error.OutOfMemory;
        }
        if (object.get("roots")) |roots_value| {
            self.diag.entity = null;
            const listed = switch (roots_value) {
                .array => try idList(self.arena, roots_value, self.diag, 0, "roots"),
                else => {
                    setDiag(self.diag, "\"roots\" must be an array of entity ids", .{});
                    return error.InvalidEntity;
                },
            };
            fresh.setRootOrder(listed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotASibling, error.DuplicateEntity => {
                    setDiag(self.diag, "\"roots\" is not a list of this scene's roots", .{});
                    return error.InvalidEntity;
                },
            };
        }
        self.diag.entity = null;
        out.deinit();
        out.* = fresh;
    }
};

/// Apply a sibling order leniently: ids that are not (or no longer) children
/// of `parent`, and repeats, are skipped.
fn forgivingOrder(arena: Allocator, world: *World, parent: Entity, order: []const Entity) error{OutOfMemory}!void {
    const current = world.getChildren(parent) orelse return;
    var kept: std.ArrayList(Entity) = .empty;
    for (order) |child| {
        if (std.mem.indexOfScalar(Entity, current, child) == null) continue;
        if (std.mem.indexOfScalar(Entity, kept.items, child) != null) continue;
        try kept.append(arena, child);
    }
    world.setChildOrder(parent, kept.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Filtered above; nothing left to refuse.
        error.NotASibling, error.DuplicateEntity => {},
    };
}

/// Apply one `{"Comp": {fields} | null}` object to an entity. Strict: a
/// component or field the engine does not know is the scene format's error.
fn applyComponents(world: *World, registry: *const ComponentRegistry, entity: Entity, object: ObjectMap, diag: *Diag) LoadError!void {
    var iter = object.iterator();
    while (iter.next()) |item| {
        const meta = registry.getMetaByName(item.key_ptr.*) orelse {
            setDiag(diag, "entity {d}: unknown component \"{s}\"", .{ entity, item.key_ptr.* });
            return error.UnknownComponent;
        };
        // The link is the engine's to write, never an override.
        if (meta.type_id == prefab_component.meta.type_id) continue;
        if (serialization.saidAnew(object, item.key_ptr.*, meta)) continue;
        diag.component = meta.name;
        switch (item.value_ptr.*) {
            .null => world.removeComponentByMeta(entity, meta),
            else => {
                const ptr = world.ensureComponentByMeta(entity, meta) catch return error.OutOfMemory;
                try serialization.applyComponentJsonRegistryDiag(registry, meta, ptr, item.value_ptr.*, diag);
            },
        }
        diag.component = null;
    }
}

/// **Make one instance's entities** from its prefab and its spec: every
/// prefab entity the instance did not delete gets its id (from the spec, or a
/// fresh one), its name, the prefab's components with every reference moved
/// into the scene's ids, the spec's overrides on top, the link, and the
/// prefab's parents and sibling order. The ROOT's parent and any sibling
/// order a file gives are the caller's (they may name entities that do not
/// exist yet).
///
/// `.rebuild` reuses entities that are alive (their components are replaced,
/// their children that are not the prefab's stay); `.fresh` creates each one.
fn materialize(
    arena: Allocator,
    world: *World,
    registry: *const ComponentRegistry,
    base: *const Base,
    spec: *const Spec,
    mode: Mode,
    ids: IdSource,
    diag: *Diag,
    notes: ?*Notes,
) LoadError!Mapping {
    var mapping: Mapping = .empty;
    var removed = std.AutoHashMap(Entity, void).init(arena);

    // Which prefab entity is which scene entity.
    for (base.order) |local| {
        if (local != base.root) {
            if (removed.contains(base.parentOf(local).?)) {
                try removed.put(local, {});
                continue;
            }
            if (spec.ids.get(local)) |maybe| {
                if (maybe == null) {
                    try removed.put(local, {});
                    continue;
                }
            }
        }
        const wanted: ?Entity = if (local == base.root) spec.id else if (spec.ids.get(local)) |maybe| maybe.? else null;
        const scene: Entity = blk: {
            if (wanted) |id| {
                if (mode == .rebuild and world.isAlive(id)) break :blk id;
                if (id != null_entity) {
                    world.createEntityWithId(id) catch |err| switch (err) {
                        error.EntityInUse => {
                            setDiag(diag, "entity {d}: id {d} (entity {d} of {s}) is used twice", .{ spec.id, id, local, spec.source });
                            diag.entity = spec.id;
                            return error.DuplicateEntity;
                        },
                        else => return error.OutOfMemory,
                    };
                    break :blk id;
                }
            }
            switch (ids) {
                .counter => |counter| {
                    while (world.isAlive(counter.*)) counter.* += 1;
                    const id = counter.*;
                    counter.* += 1;
                    world.createEntityWithId(id) catch return error.OutOfMemory;
                    break :blk id;
                },
                .world => break :blk world.createEntity() catch return error.OutOfMemory,
            }
        };
        try mapping.put(arena, local, scene);
    }
    for (spec.ids.keys()) |local| {
        if (!base.has(local)) addNote(notes, spec.id, "entity {d}: {s} has no entity {d} any more; the instance's record of it is dropped on the next save", .{ spec.id, spec.source, local });
    }
    var override_iter = spec.overrides.iterator();
    while (override_iter.next()) |item| {
        if (!base.has(item.key_ptr.*)) {
            addNote(notes, spec.id, "entity {d}: overrides entity {d} of {s}, which the prefab no longer has; the override is dropped on the next save", .{ spec.id, item.key_ptr.*, spec.source });
        }
    }

    var remap: entity_remap.Map = entity_remap.Map.init(arena);
    for (mapping.keys(), mapping.values()) |local, scene| try remap.put(local, scene);

    const root_scene = mapping.get(base.root).?;
    for (mapping.keys(), mapping.values()) |local, scene| {
        // The prefab's components, byte for byte, replacing whatever a
        // rebuilt entity had.
        for (registry.allMetas()) |*meta| {
            if (mode == .rebuild) world.removeComponentByMeta(scene, meta);
            const bytes = base.world.getComponentByMeta(local, meta) orelse continue;
            world.setComponentByMeta(scene, meta, bytes[0..meta.size]) catch return error.OutOfMemory;
        }
        const name: ?[]const u8 = if (local == base.root)
            spec.name orelse base.world.getName(local)
        else if (spec.overrides.get(local)) |override| override.name orelse base.world.getName(local) else base.world.getName(local);
        if (name) |text| {
            world.setName(scene, text) catch return error.OutOfMemory;
        } else {
            world.removeName(scene);
        }
        if (local != base.root) {
            const parent = mapping.get(base.parentOf(local).?).?;
            world.setParent(scene, parent) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    setDiag(diag, "entity {d}: cannot place entity {d} of {s} ({s})", .{ spec.id, local, spec.source, @errorName(err) });
                    diag.entity = spec.id;
                    return error.InvalidEntity;
                },
            };
        }
    }
    // References inside the prefab now point at the scene's entities; one at
    // an entity this instance deleted is cleared.
    for (mapping.values()) |scene| entity_remap.entity(world, registry, scene, &remap, .clear) catch unreachable;

    diag.entity = spec.id;
    if (spec.components) |object| try applyComponents(world, registry, root_scene, object, diag);
    var iter = spec.overrides.iterator();
    while (iter.next()) |item| {
        const object = item.value_ptr.components orelse continue;
        const scene = mapping.get(item.key_ptr.*) orelse continue;
        try applyComponents(world, registry, scene, object, diag);
    }
    diag.entity = null;

    for (mapping.keys(), mapping.values()) |local, scene| {
        const link = Link.link(if (local == base.root) spec.source else "", root_scene, local) catch {
            setDiag(diag, "entity {d}: the prefab path is too long", .{spec.id});
            return error.InvalidEntity;
        };
        world.setComponent(scene, Link, link) catch return error.OutOfMemory;
    }
    // The prefab's own sibling order; anything else under an entity keeps its
    // place after the prefab's.
    for (mapping.keys(), mapping.values()) |local, scene| {
        const children = base.world.getChildren(local) orelse continue;
        var order: std.ArrayList(Entity) = .empty;
        for (children) |child| {
            if (mapping.get(child)) |mapped| try order.append(arena, mapped);
        }
        world.setChildOrder(scene, order.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotASibling, error.DuplicateEntity => {},
        };
    }
    return mapping;
}

/// **Load a scene (or prefab) document into `world`**, expanding every
/// instance. On any failure the world is untouched and `diag` names the
/// problem (with `diag.entity` the entry it is about). `notes` collects what
/// was forgiven.
pub fn loadDocument(library: *Library, world: *World, document: Value, diag: *Diag, notes: ?*Notes) LoadError!void {
    diag.* = .{};
    var arena_state = std.heap.ArenaAllocator.init(library.allocator);
    defer arena_state.deinit();
    var stack = Stack{};
    var context = Context{ .library = library, .arena = arena_state.allocator(), .stack = &stack, .diag = diag, .notes = notes };
    return context.loadInto(world, document);
}

/// `loadDocument` over the text of a file.
pub fn loadText(library: *Library, world: *World, text: []const u8, diag: *Diag, notes: ?*Notes) LoadError!void {
    diag.* = .{};
    var parsed = std.json.parseFromSlice(Value, library.allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            setDiag(diag, "scene is not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    return loadDocument(library, world, parsed.value, diag, notes);
}

// ─── Instances, as the world holds them ────────────────────────────────────

/// The instance root `entity` belongs to — itself when it is one — or null
/// when it is not part of an instance. The cheap test (no prefab is read):
/// every entity from `entity` up to the root carries a link to that root.
pub fn instanceRoot(world: *const World, entity: Entity) ?Entity {
    if (!world.isAlive(entity)) return null;
    const link = world.getComponent(entity, Link) orelse return null;
    const root = link.root;
    if (!world.isAlive(root)) return null;
    const root_link = world.getComponent(root, Link) orelse return null;
    if (!root_link.isRootOf(root)) return null;
    var current = entity;
    var steps: usize = 0;
    while (current != root) : (steps += 1) {
        if (steps > world.entityCount()) return null;
        const parent = world.getParent(current) orelse return null;
        if (parent != root) {
            const parent_link = world.getComponent(parent, Link) orelse return null;
            if (parent_link.root != root) return null;
        }
        current = parent;
    }
    return root;
}

/// Every instance root in the world, ascending id.
pub fn instanceRoots(allocator: Allocator, world: *const World) error{OutOfMemory}![]Entity {
    var out: std.ArrayList(Entity) = .empty;
    errdefer out.deinit(allocator);
    for (world.entitiesWith(Link)) |entity| {
        const link = world.getComponent(entity, Link).?;
        if (link.isRootOf(entity)) try out.append(allocator, entity);
    }
    std.mem.sort(Entity, out.items, {}, std.sort.asc(Entity));
    return out.toOwnedSlice(allocator);
}

/// What differs about one component of one entity of an instance.
pub const ComponentDiff = struct {
    meta: *const ComponentMeta,
    kind: Kind,
    /// For `changed`: the fields that differ, in the order they are written.
    fields: []const FieldRef = &.{},

    pub const Kind = enum { changed, added, removed };
};

/// One field, or one row table, of a component.
pub const FieldRef = union(enum) {
    field: *const FieldDescriptor,
    rows: *const RowsDescriptor,

    pub fn name(self: FieldRef) []const u8 {
        return switch (self) {
            .field => |descriptor| descriptor.name,
            .rows => |table| table.name,
        };
    }
};

/// Everything that differs about one entity of an instance.
pub const EntityDiff = struct {
    local: Entity,
    scene: Entity,
    /// Its name is not the prefab's (never set on the root: its name is the
    /// instance's own).
    renamed: bool = false,
    /// Its sibling order, when it is not the default one.
    children: ?[]const Entity = null,
    components: []const ComponentDiff = &.{},

    pub fn isEmpty(self: *const EntityDiff) bool {
        return !self.renamed and self.children == null and self.components.len == 0;
    }
};

/// **One instance as the world holds it, measured against its prefab**: which
/// entities are its members (by prefab id), which prefab entities it deleted,
/// and — on demand — what differs about each member.
pub const Instance = struct {
    root: Entity,
    source: []const u8,
    base: *const Base,
    /// Prefab id -> scene id, parents first.
    members: Mapping,
    /// Scene id -> prefab id.
    locals: std.AutoHashMapUnmanaged(Entity, Entity),
    /// Prefab id -> scene id, and scene id -> prefab id, for reference remapping.
    to_scene: entity_remap.Map,

    /// Whether `entity` is a member.
    pub fn contains(self: *const Instance, entity: Entity) bool {
        return self.locals.contains(entity);
    }
};

/// Find an instance's members: the root is the prefab's root, and a child of a
/// member is a member when it links to this root as a prefab entity whose
/// prefab parent is that member's — the first such child wins. Anything else
/// under the instance was added to it.
pub fn measure(arena: Allocator, world: *const World, root: Entity, base: *const Base) error{OutOfMemory}!Instance {
    const link = world.getComponent(root, Link).?;
    var instance = Instance{
        .root = root,
        .source = try arena.dupe(u8, link.getSource()),
        .base = base,
        .members = .empty,
        .locals = .empty,
        .to_scene = entity_remap.Map.init(arena),
    };
    try instance.members.put(arena, base.root, root);
    try instance.locals.put(arena, root, base.root);
    var cursor: usize = 0;
    while (cursor < instance.members.count()) : (cursor += 1) {
        const parent_local = instance.members.keys()[cursor];
        const parent_scene = instance.members.values()[cursor];
        for (world.getChildren(parent_scene) orelse &.{}) |child| {
            const child_link = world.getComponent(child, Link) orelse continue;
            if (child_link.root != root) continue;
            const local = child_link.local;
            if (local == base.root or !base.has(local)) continue;
            if (base.parentOf(local) != parent_local) continue;
            if (instance.members.contains(local)) continue;
            try instance.members.put(arena, local, child);
            try instance.locals.put(arena, child, local);
        }
    }
    for (instance.members.keys(), instance.members.values()) |local, scene| try instance.to_scene.put(local, scene);
    return instance;
}

/// The canonical JSON of one field (or row table), for comparing.
fn fieldText(buffer: *std.Io.Writer.Allocating, ref: FieldRef, ptr: [*]const u8) error{OutOfMemory}![]const u8 {
    buffer.clearRetainingCapacity();
    var jws: Stringify = .{ .writer = &buffer.writer };
    switch (ref) {
        .field => |descriptor| serialization.writeField(&jws, descriptor, ptr) catch return error.OutOfMemory,
        .rows => |table| serialization.writeRows(&jws, table, ptr) catch return error.OutOfMemory,
    }
    return buffer.written();
}

fn sameText(arena: Allocator, ref: FieldRef, left: [*]const u8, right: [*]const u8) error{OutOfMemory}!bool {
    var first: std.Io.Writer.Allocating = .init(arena);
    defer first.deinit();
    var second: std.Io.Writer.Allocating = .init(arena);
    defer second.deinit();
    const a = try fieldText(&first, ref, left);
    const b = try fieldText(&second, ref, right);
    return std.mem.eql(u8, a, b);
}

/// The prefab's value of one component of prefab entity `local`, with its
/// references moved into the scene's ids — what the instance "would have".
/// Null when the prefab entity has no such component.
fn baseValue(arena: Allocator, registry: *const ComponentRegistry, instance: *const Instance, local: Entity, meta: *const ComponentMeta) error{OutOfMemory}!?[*]u8 {
    const bytes = instance.base.world.getComponentByMeta(local, meta) orelse return null;
    const copy = try arena.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(component_meta.max_component_alignment), @max(meta.size, 1));
    @memcpy(copy[0..meta.size], bytes[0..meta.size]);
    entity_remap.component(registry, meta, copy.ptr, &instance.to_scene, .clear) catch unreachable;
    return copy.ptr;
}

/// Everything that differs about member `scene` (prefab id `local`).
pub fn diffMember(arena: Allocator, world: *const World, registry: *const ComponentRegistry, instance: *const Instance, local: Entity) error{OutOfMemory}!EntityDiff {
    const scene = instance.members.get(local).?;
    var diff = EntityDiff{ .local = local, .scene = scene };
    if (local != instance.base.root) {
        const live_name = world.getName(scene) orelse "";
        const base_name = instance.base.world.getName(local) orelse "";
        diff.renamed = !std.mem.eql(u8, live_name, base_name);
    }

    // The sibling order the loader would give it: the prefab's children that
    // are still here, then anything added, by id.
    const live_children = world.getChildren(scene) orelse &[_]Entity{};
    var expected: std.ArrayList(Entity) = .empty;
    for (instance.base.world.getChildren(local) orelse &.{}) |child| {
        if (instance.members.get(child)) |mapped| {
            if (world.getParent(mapped) == scene) try expected.append(arena, mapped);
        }
    }
    var added: std.ArrayList(Entity) = .empty;
    for (live_children) |child| {
        if (std.mem.indexOfScalar(Entity, expected.items, child) == null) try added.append(arena, child);
    }
    std.mem.sort(Entity, added.items, {}, std.sort.asc(Entity));
    try expected.appendSlice(arena, added.items);
    if (!std.mem.eql(Entity, expected.items, live_children)) diff.children = try arena.dupe(Entity, live_children);

    var components: std.ArrayList(ComponentDiff) = .empty;
    for (registry.allMetas()) |*meta| {
        if (meta.type_id == prefab_component.meta.type_id) continue;
        const live = world.getComponentByMeta(scene, meta);
        const wanted = try baseValue(arena, registry, instance, local, meta);
        if (live == null and wanted == null) continue;
        if (live == null) {
            try components.append(arena, .{ .meta = meta, .kind = .removed });
            continue;
        }
        if (wanted == null) {
            try components.append(arena, .{ .meta = meta, .kind = .added });
            continue;
        }
        var fields: std.ArrayList(FieldRef) = .empty;
        for (meta.fields) |*descriptor| {
            if (!try sameText(arena, .{ .field = descriptor }, live.?, wanted.?)) try fields.append(arena, .{ .field = descriptor });
        }
        for (meta.rows) |*table| {
            if (!try sameText(arena, .{ .rows = table }, live.?, wanted.?)) try fields.append(arena, .{ .rows = table });
        }
        const live_extra = registry.extraFields(meta, live.?);
        const base_extra = registry.extraFields(meta, wanted.?);
        const same_layout = live_extra.ptr == base_extra.ptr and live_extra.len == base_extra.len;
        for (live_extra) |*descriptor| {
            if (!same_layout or !try sameText(arena, .{ .field = descriptor }, live.?, wanted.?)) try fields.append(arena, .{ .field = descriptor });
        }
        if (fields.items.len > 0) try components.append(arena, .{ .meta = meta, .kind = .changed, .fields = fields.items });
    }
    diff.components = components.items;
    return diff;
}

// ─── Writing a document ────────────────────────────────────────────────────

/// **The world as a scene file, every instance collapsed back to its entry.**
/// A world with no prefab link at all is written exactly as
/// `serialization.worldToJson` writes it. An instance whose prefab cannot be
/// read is written in full (its entities with their links), so nothing is
/// ever lost to a missing file, and a note says so. Caller frees.
pub fn writeDocument(allocator: Allocator, library: *Library, world: *const World, notes: ?*Notes) error{OutOfMemory}![]u8 {
    const registry = library.registry;
    if (world.entitiesWith(Link).len == 0) return serialization.worldToJson(allocator, world, registry);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const roots = try instanceRoots(arena, world);
    var instances = std.AutoHashMap(Entity, Instance).init(arena);
    // Members that are not a root: not written as entries of their own.
    var folded = std.AutoHashMap(Entity, void).init(arena);
    // Instances written in full because their prefab could not be read.
    var in_full = std.AutoHashMap(Entity, void).init(arena);
    for (roots) |root| {
        const link = world.getComponent(root, Link).?;
        var diag = Diag{};
        const found = library.base(link.getSource(), &diag) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            addNote(notes, root, "entity {d}: {s}; the instance was saved in full", .{ root, diag.message() });
            try in_full.put(root, {});
            continue;
        };
        const instance = try measure(arena, world, root, found);
        for (instance.members.values()) |scene| {
            if (scene != root) try folded.put(scene, {});
        }
        try instances.put(root, instance);
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeCollapsed(&jws, arena, world, registry, &instances, &folded, &in_full) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const WriteError = Stringify.Error || error{OutOfMemory};

fn writeCollapsed(
    jws: *Stringify,
    arena: Allocator,
    world: *const World,
    registry: *const ComponentRegistry,
    instances: *const std.AutoHashMap(Entity, Instance),
    folded: *const std.AutoHashMap(Entity, void),
    in_full: *const std.AutoHashMap(Entity, void),
) WriteError!void {
    try jws.beginObject();
    try formats.write(jws, .scene);
    if (!world.rootsAscending()) {
        try jws.objectField("roots");
        try writeIdList(jws, world.rootOrder());
    }
    try jws.objectField("entities");
    try jws.beginArray();
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (folded.contains(entity)) continue;
        if (instances.getPtr(entity)) |instance| {
            try writeInstance(jws, arena, world, registry, instance);
            continue;
        }
        // A link is kept only by an instance saved in full; anywhere else it
        // no longer describes an instance and is dropped.
        const keep_link = if (instanceRoot(world, entity)) |root| in_full.contains(root) else false;
        try writePlain(jws, world, registry, entity, keep_link);
    }
    try jws.endArray();
    try jws.endObject();
}

fn writeIdList(jws: *Stringify, ids: []const Entity) Stringify.Error!void {
    try jws.beginWriteRaw();
    try jws.writer.writeByte('[');
    for (ids, 0..) |id, index| {
        if (index != 0) try jws.writer.writeAll(", ");
        try jws.writer.print("{d}", .{id});
    }
    try jws.writer.writeByte(']');
    jws.endWriteRaw();
}

fn writePlain(jws: *Stringify, world: *const World, registry: *const ComponentRegistry, entity: Entity, keep_link: bool) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("id");
    try jws.write(entity);
    try jws.objectField("name");
    try serialization.writeText(jws, world.getName(entity));
    try jws.objectField("parent");
    try jws.write(world.getParent(entity));
    const children = world.getChildren(entity) orelse &[_]Entity{};
    if (!world_mod.isAscending(children)) {
        try jws.objectField("children");
        try writeIdList(jws, children);
    }
    try jws.objectField("components");
    try jws.beginObject();
    for (registry.allMetas()) |*meta| {
        if (!keep_link and meta.type_id == prefab_component.meta.type_id) continue;
        const ptr = world.getComponentByMeta(entity, meta) orelse continue;
        try jws.objectField(meta.name);
        try serialization.writeComponentAs(jws, meta, ptr, registry.extraFields(meta, ptr), .file);
    }
    try jws.endObject();
    try jws.endObject();
}

/// Write the component overrides of one diff as `{"Comp": {...} | null}`.
fn writeOverrideComponents(jws: *Stringify, world: *const World, registry: *const ComponentRegistry, diff: *const EntityDiff) Stringify.Error!void {
    try jws.beginObject();
    for (diff.components) |component| {
        try jws.objectField(component.meta.name);
        switch (component.kind) {
            .removed => try jws.write(null),
            .added => {
                const ptr = world.getComponentByMeta(diff.scene, component.meta).?;
                // Whole, onto a component that starts from its defaults.
                try serialization.writeComponentAs(jws, component.meta, ptr, registry.extraFields(component.meta, ptr), .file);
            },
            .changed => {
                const ptr = world.getComponentByMeta(diff.scene, component.meta).?;
                try jws.beginObject();
                for (component.fields) |ref| {
                    try jws.objectField(ref.name());
                    switch (ref) {
                        .field => |descriptor| try serialization.writeField(jws, descriptor, ptr),
                        .rows => |table| try serialization.writeRows(jws, table, ptr),
                    }
                }
                try jws.endObject();
            },
        }
    }
    try jws.endObject();
}

fn writeInstance(jws: *Stringify, arena: Allocator, world: *const World, registry: *const ComponentRegistry, instance: *const Instance) WriteError!void {
    const base = instance.base;
    const root_diff = try diffMember(arena, world, registry, instance, base.root);

    try jws.beginObject();
    try jws.objectField("id");
    try jws.write(instance.root);
    try jws.objectField("name");
    try serialization.writeText(jws, world.getName(instance.root));
    try jws.objectField("parent");
    try jws.write(world.getParent(instance.root));
    if (root_diff.children) |children| {
        try jws.objectField("children");
        try writeIdList(jws, children);
    }

    // Prefab ids in ascending order, for a stable file.
    const locals = try arena.dupe(Entity, base.order);
    std.mem.sort(Entity, locals, {}, std.sort.asc(Entity));
    var any_id = false;
    var diffs: std.ArrayList(EntityDiff) = .empty;
    for (locals) |local| {
        if (local == base.root) continue;
        if (instance.members.contains(local)) {
            any_id = true;
            const diff = try diffMember(arena, world, registry, instance, local);
            if (!diff.isEmpty()) try diffs.append(arena, diff);
        } else if (instance.members.contains(base.parentOf(local).?)) {
            // The top of a deleted subtree is recorded; what was under it
            // goes with it.
            any_id = true;
        }
    }

    try jws.objectField("prefab");
    if (!any_id and diffs.items.len == 0) {
        try jws.write(instance.source);
    } else {
        try jws.beginObject();
        try jws.objectField("source");
        try jws.write(instance.source);
        if (any_id) {
            try jws.objectField("ids");
            try jws.beginWriteRaw();
            try jws.writer.writeByte('{');
            var first = true;
            for (locals) |local| {
                if (local == base.root) continue;
                const value: ?Entity = if (instance.members.get(local)) |scene| scene else if (instance.members.contains(base.parentOf(local).?)) null else continue;
                if (!first) try jws.writer.writeAll(", ");
                first = false;
                if (value) |scene| try jws.writer.print("\"{d}\": {d}", .{ local, scene }) else try jws.writer.print("\"{d}\": null", .{local});
            }
            try jws.writer.writeByte('}');
            jws.endWriteRaw();
        }
        if (diffs.items.len > 0) {
            try jws.objectField("overrides");
            try jws.beginObject();
            for (diffs.items) |*diff| {
                var key_buffer: [16]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buffer, "{d}", .{diff.local}) catch unreachable;
                try jws.objectField(key);
                try jws.beginObject();
                if (diff.renamed) {
                    try jws.objectField("name");
                    try serialization.writeText(jws, world.getName(diff.scene));
                }
                if (diff.children) |children| {
                    try jws.objectField("children");
                    try writeIdList(jws, children);
                }
                if (diff.components.len > 0) {
                    try jws.objectField("components");
                    try writeOverrideComponents(jws, world, registry, diff);
                }
                try jws.endObject();
            }
            try jws.endObject();
        }
        try jws.endObject();
    }
    if (root_diff.components.len > 0) {
        try jws.objectField("components");
        try writeOverrideComponents(jws, world, registry, &root_diff);
    }
    try jws.endObject();
}

// ─── Reading an instance back into a spec (rebuilds) ───────────────────────

/// Render one diff's component overrides as a JSON object and parse it back,
/// so a rebuild can re-apply them after the entity was reset.
fn overridesValue(arena: Allocator, world: *const World, registry: *const ComponentRegistry, diff: *const EntityDiff) error{OutOfMemory}!?ObjectMap {
    if (diff.components.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jws: Stringify = .{ .writer = &out.writer };
    writeOverrideComponents(&jws, world, registry, diff) catch return error.OutOfMemory;
    const value = std.json.parseFromSliceLeaky(Value, arena, out.written(), .{}) catch return error.OutOfMemory;
    return value.object;
}

/// The spec a world's instance would be saved as — what a rebuild re-applies
/// on top of a new version of its prefab. `keep_overrides = false` keeps only
/// the root's placement (a "revert everything").
fn specOf(arena: Allocator, world: *const World, registry: *const ComponentRegistry, instance: *const Instance, keep_overrides: bool) error{OutOfMemory}!Spec {
    const base = instance.base;
    var spec = Spec{
        .id = instance.root,
        .source = instance.source,
        .name = if (world.getName(instance.root)) |name| try arena.dupe(u8, name) else null,
        .parent = world.getParent(instance.root),
    };
    for (base.order) |local| {
        if (local == base.root) continue;
        if (instance.members.get(local)) |scene| {
            try spec.ids.put(arena, local, scene);
        } else if (keep_overrides and instance.members.contains(base.parentOf(local).?)) {
            try spec.ids.put(arena, local, null);
        }
    }
    const root_diff = try diffMember(arena, world, registry, instance, base.root);
    if (keep_overrides) {
        spec.children = root_diff.children;
        spec.components = try overridesValue(arena, world, registry, &root_diff);
        for (base.order) |local| {
            if (local == base.root or !instance.members.contains(local)) continue;
            const diff = try diffMember(arena, world, registry, instance, local);
            if (diff.isEmpty()) continue;
            try spec.overrides.put(arena, local, .{
                .name = if (diff.renamed) (if (world.getName(diff.scene)) |name| try arena.dupe(u8, name) else null) else null,
                .children = diff.children,
                .components = try overridesValue(arena, world, registry, &diff),
            });
        }
    } else {
        spec.components = try placementValue(arena, world, registry, &root_diff);
    }
    return spec;
}

/// Only the root's placement (`Transform.position` and `.rotation`) out of its
/// overrides: where this instance stands is never the prefab's business.
fn placementValue(arena: Allocator, world: *const World, registry: *const ComponentRegistry, root_diff: *const EntityDiff) error{OutOfMemory}!?ObjectMap {
    for (root_diff.components) |component| {
        if (component.kind != .changed or !std.mem.eql(u8, component.meta.name, "Transform")) continue;
        var kept: std.ArrayList(FieldRef) = .empty;
        for (component.fields) |ref| {
            if (std.mem.eql(u8, ref.name(), "position") or std.mem.eql(u8, ref.name(), "rotation")) try kept.append(arena, ref);
        }
        if (kept.items.len == 0) return null;
        const only = [_]ComponentDiff{.{ .meta = component.meta, .kind = .changed, .fields = kept.items }};
        const diff = EntityDiff{ .local = root_diff.local, .scene = root_diff.scene, .components = &only };
        return overridesValue(arena, world, registry, &diff);
    }
    return null;
}

/// Re-make an instance in place over `base` from `spec`: members keep their
/// ids (so every reference and the selection survive), new prefab entities
/// get fresh ones, members the prefab no longer has are destroyed — anything
/// a person added under one moves up to the root first.
fn rebuild(arena: Allocator, world: *World, registry: *const ComponentRegistry, old_members: []const Entity, base: *const Base, spec: *const Spec, diag: *Diag, notes: ?*Notes) LoadError!void {
    const mapping = try materialize(arena, world, registry, base, spec, .rebuild, .world, diag, notes);
    var kept = std.AutoHashMap(Entity, void).init(arena);
    for (mapping.values()) |scene| try kept.put(scene, {});
    for (old_members) |scene| {
        if (kept.contains(scene) or !world.isAlive(scene)) continue;
        // Keep a person's own entities: they move up to the instance.
        var children: [world_mod.Children.max_children]Entity = undefined;
        const list = world.getChildren(scene) orelse &[_]Entity{};
        const count = list.len;
        @memcpy(children[0..count], list);
        for (children[0..count]) |child| {
            const link = world.getComponent(child, Link);
            const is_old_member = link != null and link.?.root == spec.id and std.mem.indexOfScalar(Entity, old_members, child) != null;
            if (is_old_member) continue;
            world.setParent(child, spec.id) catch {};
        }
    }
    for (old_members) |scene| {
        if (kept.contains(scene) or !world.isAlive(scene)) continue;
        world.destroyEntity(scene);
    }
    if (spec.children) |order| try forgivingOrder(arena, world, spec.id, order);
    var iter = spec.overrides.iterator();
    while (iter.next()) |item| {
        const order = item.value_ptr.children orelse continue;
        const scene = mapping.get(item.key_ptr.*) orelse continue;
        try forgivingOrder(arena, world, scene, order);
    }
}

/// What a `reload` did.
pub const Reloaded = struct {
    /// Instances rebuilt over the new text.
    instances: usize = 0,
};

/// **A prefab changed on disk: bring every instance that uses it (directly or
/// through a nested prefab) up to the new text, keeping its overrides.** The
/// instances are measured against the text they were built from, the library
/// takes the new text, and each is rebuilt in place. A new text that does not
/// load leaves the library and the world exactly as they were and answers the
/// error, with `diag` naming it.
pub fn reload(allocator: Allocator, library: *Library, world: *World, path: []const u8, new_text: []const u8, diag: *Diag, notes: ?*Notes) LoadError!Reloaded {
    diag.* = .{};
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = library.registry;

    // Measure every affected instance against what it was built from.
    const Pending = struct { spec: Spec, members: []Entity };
    var pending: std.ArrayList(Pending) = .empty;
    const roots = try instanceRoots(arena, world);
    for (roots) |root| {
        const link = world.getComponent(root, Link).?;
        var scratch = Diag{};
        const old = library.base(link.getSource(), &scratch) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        if (!old.dependsOn(path)) continue;
        const instance = try measure(arena, world, root, old);
        try pending.append(arena, .{
            .spec = try specOf(arena, world, registry, &instance, true),
            .members = try arena.dupe(Entity, instance.members.values()),
        });
    }

    const previous: ?[]u8 = if (library.texts.get(path)) |entry| switch (entry) {
        .text => |bytes| try arena.dupe(u8, bytes),
        else => null,
    } else null;
    try library.setText(path, new_text);
    // Every new prefab must load before anything in the world moves.
    var bases: std.ArrayList(*const Base) = .empty;
    for (pending.items) |item| {
        const found = library.base(item.spec.source, diag) catch |err| {
            if (previous) |bytes| library.setText(path, bytes) catch {} else library.forget(path);
            return err;
        };
        try bases.append(arena, found);
    }
    for (pending.items, bases.items) |*item, found| {
        try rebuild(arena, world, registry, item.members, found, &item.spec, diag, notes);
    }
    return .{ .instances = pending.items.len };
}

// ─── Instantiate, make, apply, revert ──────────────────────────────────────

/// **A new instance of `path`** in `world`, under `parent` (null: a scene
/// root), named `name` — null takes the prefab root's, made unique the way a
/// duplicate's is (`Player`, then `Player_2`, …). Answers the root.
pub fn instantiate(allocator: Allocator, library: *Library, world: *World, path: []const u8, parent: ?Entity, name: ?[]const u8, diag: *Diag) LoadError!Entity {
    diag.* = .{};
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try library.base(path, diag);
    if (parent) |value| {
        if (!world.isAlive(value)) {
            setDiag(diag, "parent {d} is not in the scene", .{value});
            return error.UnknownParent;
        }
    }
    var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
    const chosen: ?[]const u8 = name orelse if (found.world.getName(found.root)) |base|
        hierarchy.uniqueName(world, base, &name_buffer)
    else
        null;
    if (world.entityCount() + found.order.len > max_entities) {
        setDiag(diag, "{s}: {d} more entities would pass what one scene may hold ({d})", .{ path, found.order.len, max_entities });
        return error.InvalidPrefab;
    }
    var spec = Spec{ .id = null_entity, .source = path, .name = chosen };
    const mapping = try materialize(arena, world, library.registry, found, &spec, .fresh, .world, diag, null);
    const root = mapping.get(found.root).?;
    errdefer for (mapping.values()) |scene| world.destroyEntity(scene);
    if (parent) |value| {
        world.setParent(root, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                setDiag(diag, "cannot place the instance under {d} ({s})", .{ value, @errorName(err) });
                return error.InvalidEntity;
            },
        };
    }
    return root;
}

/// Why a prefab could not be made or applied.
pub const EditError = LoadError || error{
    /// The entity is inside an instance but is not its root.
    InsideInstance,
    /// The entity is not part of an instance.
    NotAnInstance,
    /// The entity is not in the world.
    NotFound,
};

/// **A prefab document from a subtree.** The subtree's entities get the
/// prefab ids `ids` gives them (or 0, 1, 2 … parents first when null), their
/// components with references moved into those ids (a reference out of the
/// subtree is cleared — a prefab cannot point outside itself), and the root's
/// `Transform` position and rotation from `origin` (the origin, when null).
/// `links` supplies each member's own link INSIDE the prefab (a nested
/// instance's); entities without one that carry a link to an instance wholly
/// inside the subtree keep it, so an instance under the subtree becomes a
/// nested instance in the file.
const Built = struct {
    text: []u8,
    /// Scene id -> prefab id, for every entity of the subtree.
    locals: std.AutoArrayHashMapUnmanaged(Entity, Entity),
    cleared: usize,
};

fn buildPrefab(
    arena: Allocator,
    allocator: Allocator,
    library: *Library,
    world: *const World,
    root: Entity,
    fixed: ?*const Instance,
    origin: ?Transform,
) error{OutOfMemory}!Built {
    const registry = library.registry;
    const subtree = try preorder(arena, world, root);
    var locals: std.AutoArrayHashMapUnmanaged(Entity, Entity) = .empty;
    var next: Entity = 0;
    if (fixed) |instance| {
        for (instance.base.order) |local| next = @max(next, local + 1);
    }
    for (subtree) |scene| {
        const local: Entity = blk: {
            if (fixed) |instance| {
                if (instance.locals.get(scene)) |known| break :blk known;
            }
            const fresh = next;
            next += 1;
            break :blk fresh;
        };
        try locals.put(arena, scene, local);
    }
    var in_subtree = std.AutoHashMap(Entity, void).init(arena);
    for (subtree) |scene| try in_subtree.put(scene, {});

    var made = World.init(allocator);
    defer made.deinit();
    const link_meta = &prefab_component.meta;
    for (subtree) |scene| {
        const local = locals.get(scene).?;
        made.createEntityWithId(local) catch return error.OutOfMemory;
        if (world.getName(scene)) |name| made.setName(local, name) catch return error.OutOfMemory;
        for (registry.allMetas()) |*meta| {
            const bytes = world.getComponentByMeta(scene, meta) orelse continue;
            if (meta.type_id == link_meta.type_id) {
                // A member's link to the instance being built is replaced
                // below; a link to an instance wholly inside the subtree
                // (other than the one being made) is a nested instance.
                // A member of the instance being applied gets the link its
                // prefab file had for it (below). Any other link survives
                // only when its instance lies wholly inside the subtree: an
                // instance under it (or the subtree root's own, for a
                // variant) becomes a nested instance in the file.
                const link = world.getComponent(scene, Link).?;
                const member_of_fixed = if (fixed) |instance| instance.contains(scene) else false;
                if (member_of_fixed) continue;
                if (!in_subtree.contains(link.root)) continue;
            }
            made.setComponentByMeta(local, meta, bytes[0..meta.size]) catch return error.OutOfMemory;
        }
    }
    for (subtree) |scene| {
        if (scene == root) continue;
        made.setParent(locals.get(scene).?, locals.get(world.getParent(scene).?).?) catch return error.OutOfMemory;
    }
    for (subtree) |scene| {
        const children = world.getChildren(scene) orelse continue;
        var order: std.ArrayList(Entity) = .empty;
        for (children) |child| try order.append(arena, locals.get(child).?);
        made.setChildOrder(locals.get(scene).?, order.items) catch return error.OutOfMemory;
    }

    // References: scene ids -> prefab ids; anything outside the subtree is cleared.
    var map = entity_remap.Map.init(arena);
    for (locals.keys(), locals.values()) |scene, local| try map.put(scene, local);
    var cleared: usize = 0;
    for (locals.values()) |local| {
        for (registry.allMetas()) |*meta| {
            const bytes = made.getComponentByMetaMut(local, meta) orelse continue;
            // Counted on a copy: a refused remap has already rewritten some
            // fields, and remapping those twice would be wrong.
            const probe = try arena.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(component_meta.max_component_alignment), @max(meta.size, 1));
            @memcpy(probe[0..meta.size], bytes[0..meta.size]);
            entity_remap.component(registry, meta, probe.ptr, &map, .reject) catch {
                cleared += 1;
            };
            entity_remap.component(registry, meta, bytes, &map, .clear) catch unreachable;
        }
    }
    // A member keeps the link the prefab file had for it (a nested instance's),
    // already in prefab ids.
    if (fixed) |instance| {
        for (instance.members.keys()) |local| {
            if (instance.base.world.getComponent(local, Link)) |inner| {
                made.setComponent(local, Link, inner.*) catch return error.OutOfMemory;
            }
        }
    }
    const root_local = locals.get(root).?;
    if (made.getComponentMut(root_local, Transform)) |transform| {
        const place = origin orelse Transform{};
        transform.position = place.position;
        transform.rotation = place.rotation;
    }
    const text = try writeDocument(allocator, library, &made, null);
    return .{ .text = text, .locals = locals, .cleared = cleared };
}

/// What `makePrefab` prepared: the file to write, and the links to set once it
/// is on disk (`finishMake`).
pub const MadePrefab = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    text: []u8,
    root: Entity,
    locals: std.AutoArrayHashMapUnmanaged(Entity, Entity),
    /// References out of the subtree that the prefab could not keep.
    cleared: usize,

    pub fn deinit(self: *MadePrefab, allocator: Allocator) void {
        allocator.free(self.text);
        self.arena.deinit();
    }
};

/// **Prepare `make_prefab`**: the prefab document for `root`'s subtree (its
/// root at the origin). Refuses an entity inside an instance other than its
/// root (an instance root is fine: its prefab becomes a variant of the one it
/// came from). Write `text` to `path`, then call `finishMake`.
pub fn makePrefab(allocator: Allocator, library: *Library, world: *const World, root: Entity, path: []const u8, diag: *Diag) EditError!MadePrefab {
    diag.* = .{};
    if (!world.isAlive(root)) {
        setDiag(diag, "entity {d} is not in the scene", .{root});
        return error.NotFound;
    }
    if (instanceRoot(world, root)) |outer| {
        if (outer != root) {
            setDiag(diag, "entity {d} is part of an instance of {s}; make a prefab from outside it, or from the instance itself", .{ root, world.getComponent(outer, Link).?.getSource() });
            return error.InsideInstance;
        }
    }
    if (path.len == 0 or path.len > prefab_component.max_source_len) {
        setDiag(diag, "a prefab path is 1 to {d} bytes", .{prefab_component.max_source_len});
        return error.InvalidEntity;
    }
    var made = MadePrefab{ .arena = std.heap.ArenaAllocator.init(allocator), .path = "", .text = &.{}, .root = root, .locals = .empty, .cleared = 0 };
    errdefer made.arena.deinit();
    const arena = made.arena.allocator();
    made.path = try arena.dupe(u8, path);
    const built = try buildPrefab(arena, allocator, library, world, root, null, null);
    made.text = built.text;
    made.locals = built.locals;
    made.cleared = built.cleared;
    return made;
}

/// **Finish `make_prefab`** once the file is written: the library takes the
/// text and the subtree becomes an instance of it.
pub fn finishMake(library: *Library, world: *World, made: *const MadePrefab) error{OutOfMemory}!void {
    try library.setText(made.path, made.text);
    for (made.locals.keys(), made.locals.values()) |scene, local| {
        const link = Link.link(if (scene == made.root) made.path else "", made.root, local) catch unreachable;
        world.setComponent(scene, Link, link) catch return error.OutOfMemory;
    }
}

/// What `applyPrefab` prepared: the new prefab text, and the rebuilds to run
/// once it is on disk (`finishApply`).
pub const Applied = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    text: []u8,
    root: Entity,
    locals: std.AutoArrayHashMapUnmanaged(Entity, Entity),
    cleared: usize,
    /// Every OTHER instance the change reaches, measured against the old text.
    others: []Pending,

    const Pending = struct { spec: Spec, members: []Entity };

    pub fn deinit(self: *Applied, allocator: Allocator) void {
        allocator.free(self.text);
        self.arena.deinit();
    }

    /// How many other instances the change reaches.
    pub fn reach(self: *const Applied) usize {
        return self.others.len;
    }
};

/// **Prepare `apply_prefab`**: the instance `entity` belongs to becomes its
/// prefab's new content — every override, every added and deleted entity —
/// except where the instance stands (its root's position and rotation stay the
/// prefab's). Every other instance the change reaches is measured now, against
/// the old text, so its own overrides survive. Write `text` to `path`, then
/// call `finishApply`.
pub fn applyPrefab(allocator: Allocator, library: *Library, world: *const World, entity: Entity, diag: *Diag) EditError!Applied {
    diag.* = .{};
    const root = instanceRoot(world, entity) orelse {
        setDiag(diag, "entity {d} is not part of a prefab instance", .{entity});
        return error.NotAnInstance;
    };
    const registry = library.registry;
    const source = world.getComponent(root, Link).?.getSource();
    const old = try library.base(source, diag);

    var applied = Applied{ .arena = std.heap.ArenaAllocator.init(allocator), .path = "", .text = &.{}, .root = root, .locals = .empty, .cleared = 0, .others = &.{} };
    errdefer applied.arena.deinit();
    const arena = applied.arena.allocator();
    applied.path = try arena.dupe(u8, source);
    try refuseSelfNesting(arena, library, world, root, source, diag);
    const instance = try measure(arena, world, root, old);
    const origin: Transform = if (old.world.getComponent(old.root, Transform)) |transform| transform.* else .{};
    const built = try buildPrefab(arena, allocator, library, world, root, &instance, origin);
    applied.text = built.text;
    errdefer allocator.free(applied.text);
    applied.locals = built.locals;
    applied.cleared = built.cleared;

    var others: std.ArrayList(Applied.Pending) = .empty;
    const roots = try instanceRoots(arena, world);
    for (roots) |other| {
        if (other == root) continue;
        const link = world.getComponent(other, Link).?;
        var scratch = Diag{};
        const other_base = library.base(link.getSource(), &scratch) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        if (!other_base.dependsOn(source)) continue;
        const measured = try measure(arena, world, other, other_base);
        try others.append(arena, .{
            .spec = try specOf(arena, world, registry, &measured, true),
            .members = try arena.dupe(Entity, measured.members.values()),
        });
    }
    applied.others = others.items;
    return applied;
}

/// Refuse an apply that would write `source` holding an instance of itself: an
/// instance nested anywhere under `root` whose prefab IS `source`, or nests it.
/// The file would be written, then fail to load everywhere it is placed
///  — so the check comes before anything is built.
fn refuseSelfNesting(arena: Allocator, library: *Library, world: *const World, root: Entity, source: []const u8, diag: *Diag) EditError!void {
    var pending: std.ArrayList(Entity) = .empty;
    try pending.appendSlice(arena, world.getChildren(root) orelse &.{});
    var visited: usize = 0;
    while (pending.pop()) |entity| {
        visited += 1;
        if (visited > world.entityCount()) break;
        try pending.appendSlice(arena, world.getChildren(entity) orelse &.{});
        const link = world.getComponent(entity, Link) orelse continue;
        if (!link.isRootOf(entity)) continue;
        const nested = link.getSource();
        const cycles = std.mem.eql(u8, nested, source) or blk: {
            var scratch = Diag{};
            const nested_base = library.base(nested, &scratch) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :blk false;
            };
            break :blk nested_base.dependsOn(source);
        };
        if (cycles) {
            setDiag(diag, "applying would make {s} contain itself: entity {d} under it is an instance of {s}", .{ source, entity, nested });
            diag.entity = entity;
            return error.PrefabCycle;
        }
    }
}

/// **Finish `apply_prefab`** once the file is written: the library takes the
/// new text, the applied instance is exactly its prefab now (every entity of
/// it a member), and every other instance it reaches is rebuilt over it.
pub fn finishApply(library: *Library, world: *World, applied: *Applied, diag: *Diag, notes: ?*Notes) LoadError!void {
    try library.setText(applied.path, applied.text);
    for (applied.locals.keys(), applied.locals.values()) |scene, local| {
        const link = Link.link(if (scene == applied.root) applied.path else "", applied.root, local) catch unreachable;
        world.setComponent(scene, Link, link) catch return error.OutOfMemory;
    }
    const arena = applied.arena.allocator();
    for (applied.others) |*other| {
        const found = try library.base(other.spec.source, diag);
        try rebuild(arena, world, library.registry, other.members, found, &other.spec, diag, notes);
    }
}

/// What `revert` should put back.
pub const RevertScope = struct {
    /// The entity: a member reverts its own overrides, the ROOT with no
    /// component reverts the whole instance.
    entity: Entity,
    /// One component (null: every override of the entity).
    component: ?[]const u8 = null,
    /// One field of it (null: the whole component). With no component,
    /// `"name"` reverts the entity's name alone.
    field: ?[]const u8 = null,
};

/// **Put an instance (or one entity, component or field of it) back to its
/// prefab.** A whole instance keeps its placement, its name and whatever a
/// person added under it; deleted prefab entities come back with new ids.
pub fn revert(allocator: Allocator, library: *Library, world: *World, scope: RevertScope, diag: *Diag) EditError!void {
    diag.* = .{};
    const registry = library.registry;
    const root = instanceRoot(world, scope.entity) orelse {
        setDiag(diag, "entity {d} is not part of a prefab instance", .{scope.entity});
        return error.NotAnInstance;
    };
    const source = world.getComponent(root, Link).?.getSource();
    const found = try library.base(source, diag);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const instance = try measure(arena, world, root, found);
    const local = instance.locals.get(scope.entity) orelse {
        setDiag(diag, "entity {d} is under the instance {d} but is not one of its prefab's entities", .{ scope.entity, root });
        return error.NotAnInstance;
    };

    if (scope.component == null and scope.field != null) {
        if (!std.mem.eql(u8, scope.field.?, "name")) {
            setDiag(diag, "only \"name\" can be reverted without a component (got \"{s}\")", .{scope.field.?});
            return error.UnknownField;
        }
        if (found.world.getName(local)) |name| {
            world.setName(scope.entity, name) catch return error.OutOfMemory;
        } else world.removeName(scope.entity);
        return;
    }
    if (scope.component == null and scope.entity == root) {
        const spec = try specOf(arena, world, registry, &instance, false);
        return rebuild(arena, world, registry, instance.members.values(), found, &spec, diag, null);
    }
    if (scope.component == null) {
        for (registry.allMetas()) |*meta| {
            if (meta.type_id == prefab_component.meta.type_id) continue;
            try revertComponent(arena, world, registry, &instance, local, meta);
        }
        if (found.world.getName(local)) |name| {
            world.setName(scope.entity, name) catch return error.OutOfMemory;
        } else world.removeName(scope.entity);
        return;
    }
    const meta = registry.getMetaByName(scope.component.?) orelse {
        setDiag(diag, "unknown component \"{s}\"", .{scope.component.?});
        return error.UnknownComponent;
    };
    const field_name = scope.field orelse return revertComponent(arena, world, registry, &instance, local, meta);
    const wanted = try baseValue(arena, registry, &instance, local, meta) orelse {
        setDiag(diag, "the prefab's entity has no {s}; revert the whole component to remove it", .{meta.name});
        return error.UnknownField;
    };
    const live = world.getComponentByMetaMut(scope.entity, meta) orelse {
        // Taken off in this instance: the field comes back with its component.
        return revertComponent(arena, world, registry, &instance, local, meta);
    };
    if (meta.field(field_name)) |descriptor| return copyField(live, wanted, descriptor);
    if (meta.rowTable(field_name)) |table| {
        const span = table.capacity * table.stride;
        @memcpy(live[table.offset .. table.offset + span], wanted[table.offset .. table.offset + span]);
        live[table.count_offset] = wanted[table.count_offset];
        return;
    }
    for (registry.extraFields(meta, live)) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, field_name)) return copyField(live, wanted, descriptor);
    }
    setDiag(diag, "{s} has no field \"{s}\"", .{ meta.name, field_name });
    return error.UnknownField;
}

fn copyField(live: [*]u8, wanted: [*]const u8, descriptor: *const FieldDescriptor) void {
    @memcpy(live[descriptor.offset .. descriptor.offset + descriptor.size], wanted[descriptor.offset .. descriptor.offset + descriptor.size]);
    if (descriptor.len_offset) |offset| live[offset] = wanted[offset];
}

fn revertComponent(arena: Allocator, world: *World, registry: *const ComponentRegistry, instance: *const Instance, local: Entity, meta: *const ComponentMeta) error{OutOfMemory}!void {
    const scene = instance.members.get(local).?;
    const wanted = try baseValue(arena, registry, instance, local, meta) orelse {
        world.removeComponentByMeta(scene, meta);
        return;
    };
    world.setComponentByMeta(scene, meta, wanted[0..meta.size]) catch return error.OutOfMemory;
}

/// A copy of an instance member that is not part of a whole copied instance
/// is an ordinary entity: `duplicate` calls this so a copied child never
/// claims to be a prefab entity it is not.
pub fn detachCopies(world: *World, copies: []const Entity) void {
    for (copies) |copy| {
        const link = world.getComponent(copy, Link) orelse continue;
        // A link to nothing names no instance: it is data, and a copy is a copy.
        if (link.root == null_entity) continue;
        if (std.mem.indexOfScalar(Entity, copies, link.root) == null) world.removeComponent(copy, Link);
    }
}

// ─── What the drawer and get_entity show ───────────────────────────────────

/// One overridden thing on an entity of an instance.
pub const Mark = struct {
    /// The component, or "" for the entity's own name.
    component: []const u8,
    /// The field, or "" for the whole component (added or removed) or the name.
    field: []const u8,
    kind: Kind,

    pub const Kind = enum { changed, added, removed, renamed };
};

/// An entity's place in an instance, and what it overrides.
pub const Info = struct {
    root: Entity,
    source: []const u8,
    /// Its id inside the prefab file.
    local: Entity,
    marks: []Mark,
    /// Set when the prefab could not be read: the marks are then empty.
    problem: []const u8 = "",

    pub fn deinit(self: *Info, allocator: Allocator) void {
        allocator.free(self.source);
        for (self.marks) |mark| {
            allocator.free(mark.component);
            allocator.free(mark.field);
        }
        allocator.free(self.marks);
        allocator.free(self.problem);
    }

    /// Whether `component.field` (field "" for the component itself) is overridden.
    pub fn isMarked(self: *const Info, component: []const u8, field: []const u8) bool {
        for (self.marks) |mark| {
            if (!std.mem.eql(u8, mark.component, component)) continue;
            if (field.len == 0 or mark.field.len == 0 or std.mem.eql(u8, mark.field, field)) return true;
        }
        return false;
    }
};

/// **Where `entity` sits in an instance and what it overrides**, or null when
/// it is not part of one. Allocated with `allocator` (`Info.deinit`).
pub fn describe(allocator: Allocator, library: *Library, world: *const World, entity: Entity) error{OutOfMemory}!?Info {
    const root = instanceRoot(world, entity) orelse return null;
    const source = world.getComponent(root, Link).?.getSource();
    var diag = Diag{};
    const found = library.base(source, &diag) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{
            .root = root,
            .source = try allocator.dupe(u8, source),
            .local = world.getComponent(entity, Link).?.local,
            .marks = try allocator.alloc(Mark, 0),
            .problem = try allocator.dupe(u8, diag.message()),
        };
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const instance = try measure(arena, world, root, found);
    const local = instance.locals.get(entity) orelse return null;
    const diff = try diffMember(arena, world, library.registry, &instance, local);

    var marks: std.ArrayList(Mark) = .empty;
    errdefer {
        for (marks.items) |mark| {
            allocator.free(mark.component);
            allocator.free(mark.field);
        }
        marks.deinit(allocator);
    }
    if (diff.renamed) try appendMark(allocator, &marks, "", "name", .renamed);
    for (diff.components) |component| switch (component.kind) {
        .added => try appendMark(allocator, &marks, component.meta.name, "", .added),
        .removed => try appendMark(allocator, &marks, component.meta.name, "", .removed),
        .changed => for (component.fields) |ref| try appendMark(allocator, &marks, component.meta.name, ref.name(), .changed),
    };
    const source_copy = try allocator.dupe(u8, source);
    errdefer allocator.free(source_copy);
    return .{
        .root = root,
        .source = source_copy,
        .local = local,
        .marks = try marks.toOwnedSlice(allocator),
        .problem = try allocator.dupe(u8, ""),
    };
}

fn appendMark(allocator: Allocator, marks: *std.ArrayList(Mark), component: []const u8, field: []const u8, kind: Mark.Kind) error{OutOfMemory}!void {
    const component_copy = try allocator.dupe(u8, component);
    errdefer allocator.free(component_copy);
    const field_copy = try allocator.dupe(u8, field);
    errdefer allocator.free(field_copy);
    try marks.append(allocator, .{ .component = component_copy, .field = field_copy, .kind = kind });
}

/// `Info` as the JSON object `get_entity` carries under `"prefab"`.
pub fn infoJson(allocator: Allocator, info: *const Info) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer };
    writeInfo(&jws, info) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeInfo(jws: *Stringify, info: *const Info) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("source");
    try jws.write(info.source);
    try jws.objectField("root");
    try jws.write(info.root);
    try jws.objectField("entity");
    try jws.write(info.local);
    try jws.objectField("overrides");
    try jws.beginArray();
    for (info.marks) |mark| {
        try jws.beginObject();
        if (mark.component.len > 0) {
            try jws.objectField("component");
            try jws.write(mark.component);
        }
        if (mark.field.len > 0) {
            try jws.objectField("field");
            try jws.write(mark.field);
        }
        try jws.objectField("kind");
        try jws.write(@tagName(mark.kind));
        try jws.endObject();
    }
    try jws.endArray();
    if (info.problem.len > 0) {
        try jws.objectField("problem");
        try jws.write(info.problem);
    }
    try jws.endObject();
}

// ─── Reading documents without their prefabs ───────────────────────────────

/// Count every instance entry in a document by prefab path (`list_prefabs`'s
/// where-used). A document that is not a scene counts nothing. New keys are
/// copied with the map's allocator; the caller frees them.
pub fn countInstances(document: Value, counts: *std.StringHashMap(u32)) error{OutOfMemory}!void {
    if (document != .object) return;
    const entries = switch (document.object.get("entities") orelse return) {
        .array => |array| array.items,
        else => return,
    };
    for (entries) |entry| {
        if (entry != .object) continue;
        const source: []const u8 = switch (entry.object.get("prefab") orelse continue) {
            .string => |text| text,
            .object => |object| switch (object.get("source") orelse continue) {
                .string => |text| text,
                else => continue,
            },
            else => continue,
        };
        if (counts.getPtr(source)) |count| {
            count.* += 1;
            continue;
        }
        const key = try counts.allocator.dupe(u8, source);
        errdefer counts.allocator.free(key);
        try counts.put(key, 1);
    }
}

/// **A document's instances as single entities**, for a reader that has no
/// prefab files to hand (`compare` over two git revisions): each instance
/// entry becomes one entity with its own name, parent and component
/// overrides; its members are not there, and entities under them become
/// roots. The arena owns the result.
pub fn shallowDocument(arena: Allocator, document: Value) error{OutOfMemory}!Value {
    if (document != .object) return document;
    const entries = switch (document.object.get("entities") orelse return document) {
        .array => |array| array.items,
        else => return document,
    };
    // A document without an instance is read exactly as it is.
    var any_instance = false;
    for (entries) |entry| {
        if (entry == .object and entry.object.get("prefab") != null) any_instance = true;
    }
    if (!any_instance) return document;
    var ids = std.AutoHashMap(Entity, void).init(arena);
    var parents = std.AutoHashMap(Entity, ?Entity).init(arena);
    for (entries) |entry| {
        if (entry != .object) continue;
        if (idOf(entry.object.get("id") orelse Value.null)) |id| try ids.put(id, {});
    }
    for (entries) |entry| {
        if (entry != .object) continue;
        const id = idOf(entry.object.get("id") orelse Value.null) orelse continue;
        const parent = idOf(entry.object.get("parent") orelse Value.null);
        try parents.put(id, if (parent != null and ids.contains(parent.?)) parent else null);
    }
    var out_entries = std.json.Array.init(arena);
    for (entries) |entry| {
        if (entry != .object) {
            try out_entries.append(entry);
            continue;
        }
        var copy: ObjectMap = .empty;
        var iter = entry.object.iterator();
        const own_id = idOf(entry.object.get("id") orelse Value.null);
        while (iter.next()) |item| {
            const key = item.key_ptr.*;
            if (std.mem.eql(u8, key, "prefab")) continue;
            if (std.mem.eql(u8, key, "children")) {
                // Only the entries still under it (an instance's own
                // entities are not in this reading).
                if (item.value_ptr.* != .array or own_id == null) continue;
                var kept = std.json.Array.init(arena);
                for (item.value_ptr.array.items) |child| {
                    const child_id = idOf(child) orelse continue;
                    const child_parent = parents.get(child_id) orelse continue;
                    if (child_parent == own_id) try kept.append(child);
                }
                try copy.put(arena, key, .{ .array = kept });
                continue;
            }
            if (std.mem.eql(u8, key, "parent")) {
                const parent = idOf(item.value_ptr.*);
                const keep = parent != null and ids.contains(parent.?);
                try copy.put(arena, key, if (keep) item.value_ptr.* else Value.null);
                continue;
            }
            if (std.mem.eql(u8, key, "components")) {
                if (item.value_ptr.* != .object) continue;
                var components: ObjectMap = .empty;
                var fields = item.value_ptr.object.iterator();
                while (fields.next()) |component| {
                    if (component.value_ptr.* == .null) continue;
                    try components.put(arena, component.key_ptr.*, component.value_ptr.*);
                }
                try copy.put(arena, key, .{ .object = components });
                continue;
            }
            try copy.put(arena, key, item.value_ptr.*);
        }
        try out_entries.append(.{ .object = copy });
    }
    var top: ObjectMap = .empty;
    var top_iter = document.object.iterator();
    while (top_iter.next()) |item| {
        if (std.mem.eql(u8, item.key_ptr.*, "roots")) {
            if (item.value_ptr.* != .array) continue;
            var kept = std.json.Array.init(arena);
            for (item.value_ptr.array.items) |root| {
                const root_id = idOf(root) orelse continue;
                const root_parent = parents.get(root_id) orelse continue;
                if (root_parent == null) try kept.append(root);
            }
            try top.put(arena, "roots", .{ .array = kept });
            continue;
        }
        if (std.mem.eql(u8, item.key_ptr.*, "entities")) {
            try top.put(arena, "entities", .{ .array = out_entries });
            continue;
        }
        try top.put(arena, item.key_ptr.*, item.value_ptr.*);
    }
    return .{ .object = top };
}

/// Whether entity `id`'s entry in `document` is an instance (it has a
/// `"prefab"` key) — so `check` can point a failure inside one at its line.
pub fn isInstanceEntry(document: Value, id: Entity) bool {
    if (document != .object) return false;
    const entries = switch (document.object.get("entities") orelse return false) {
        .array => |array| array.items,
        else => return false,
    };
    for (entries) |entry| {
        if (entry != .object) continue;
        if (idOf(entry.object.get("id") orelse Value.null) != id) continue;
        return entry.object.get("prefab") != null;
    }
    return false;
}

/// The 1-based line of entity `id`'s entry in a scene file's text (the line
/// its `"id": <n>` sits on), or null when it cannot be found — how `check`
/// points a prefab diagnostic at the instance it is about.
pub fn lineOfEntity(text: []const u8, id: Entity) ?u32 {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, text, cursor, "\"id\"")) |at| {
        cursor = at + 4;
        var index = cursor;
        while (index < text.len and (text[index] == ' ' or text[index] == '\t' or text[index] == '\r' or text[index] == '\n')) index += 1;
        if (index >= text.len or text[index] != ':') continue;
        index += 1;
        while (index < text.len and (text[index] == ' ' or text[index] == '\t' or text[index] == '\r' or text[index] == '\n')) index += 1;
        const start = index;
        while (index < text.len and text[index] >= '0' and text[index] <= '9') index += 1;
        if (index == start) continue;
        const value = std.fmt.parseInt(Entity, text[start..index], 10) catch continue;
        if (value != id) continue;
        var line: u32 = 1;
        for (text[0..at]) |byte| {
            if (byte == '\n') line += 1;
        }
        return line;
    }
    return null;
}

/// A prefab's default file name for an entity name: lower case, letters,
/// digits and `_`, under `prefabs/` (`"Player 2"` -> `prefabs/player_2.json`).
pub fn defaultPath(buffer: []u8, name: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll(folder ++ "/") catch return "";
    var wrote: usize = 0;
    var last_underscore = true;
    for (name) |byte| {
        if (wrote >= 48) break;
        const lower = std.ascii.toLower(byte);
        if (std.ascii.isAlphanumeric(lower)) {
            writer.writeByte(lower) catch return "";
            last_underscore = false;
            wrote += 1;
        } else if (!last_underscore) {
            writer.writeByte('_') catch return "";
            last_underscore = true;
            wrote += 1;
        }
    }
    var produced = writer.buffered();
    while (produced.len > folder.len + 1 and produced[produced.len - 1] == '_') produced = produced[0 .. produced.len - 1];
    if (produced.len == folder.len + 1) {
        writer.writeAll("prefab") catch return "";
        produced = writer.buffered();
    }
    const end = produced.len;
    @memcpy(buffer[end .. end + 5], ".json");
    return buffer[0 .. end + 5];
}

test {
    _ = @import("prefab_tests.zig");
}
