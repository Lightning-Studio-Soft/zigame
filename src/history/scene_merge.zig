//! **A scene merged by entity id** (docs/HISTORY.md → "Merging"): the
//! three-way merge `merge_lane` runs on a scene file that both a lane and the
//! main copy changed since the lane began. Each side is parsed into a
//! throwaway world with the real loader, as `compare` does (`scene_diff.zig`),
//! and the merge goes entity by entity, field by field, against the base:
//!
//! - a change on one side only is taken; the same change on both is taken once;
//! - a field both sides changed to different values is a **conflict**, offered
//!   as a choice (`Choices`) and never written as markers;
//! - an id both sides added is **renumbered on the lane's side**, as D19 remaps
//!   an additive scene's ids: above every id the three sides use, in ascending
//!   order of the lane's ids, and the lane's references follow it
//!   (`scene/entity_remap.zig`);
//! - an entity one side removed and the other changed is a conflict too;
//! - the lane's new entities land beside their lane siblings, and the lane's
//!   reorder of a group is taken when the main copy kept that group's order;
//! - the result is written by the engine's own writer, so it reads exactly
//!   like a file the editor saved.
//!
//! A file with a prefab instance is merged entry by entry instead, by the same
//! rules (`instance_merge.zig`): an instance's members are not entries of
//! their own. A file a side cannot load goes back to the caller (`fallback`),
//! which merges it as text.
//!
//! Pure: no git, no files. Everything lives in the caller's arena.
const std = @import("std");

const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const formats = @import("../project/formats.zig");
const json_depth = @import("../util/json_depth.zig");
const entity_remap = @import("../scene/entity_remap.zig");
const instance_merge = @import("instance_merge.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const EntitySet = std.AutoHashMapUnmanaged(Entity, void);

/// Which side a conflict takes.
pub const Side = enum { lane, main };

/// One item's choice: a conflict's `item`, or anything enclosing it (an
/// entity, `scenes/main.json#4`, or a file, `scenes/main.json`).
pub const Choice = struct {
    item: []const u8,
    take: Side,
};

/// The choices `merge_lane` was called with.
pub const Choices = struct {
    /// The side for every conflict no item names (`--take lane|main`).
    all: ?Side = null,
    items: []const Choice = &.{},

    /// The side for `item`: its own choice, else the nearest enclosing one,
    /// else `all`; null when nothing chose.
    pub fn of(self: Choices, item: []const u8) ?Side {
        var best: ?Side = null;
        var best_len: usize = 0;
        for (self.items) |choice| {
            if (!covers(choice.item, item)) continue;
            if (best == null or choice.item.len > best_len) {
                best = choice.take;
                best_len = choice.item.len;
            }
        }
        return best orelse self.all;
    }
};

/// Whether a choice for `outer` decides `item`: the same item, or `item`
/// inside it — an entity of a file (`#` after the path) or a part of an entity
/// (`.` after `#id`). A file's name is never a prefix of another file's.
pub fn covers(outer: []const u8, item: []const u8) bool {
    if (!std.mem.startsWith(u8, item, outer)) return false;
    if (item.len == outer.len) return true;
    const in_entity = std.mem.indexOfScalar(u8, outer, '#') != null;
    return switch (item[outer.len]) {
        '#' => !in_entity,
        '.' => in_entity,
        else => false,
    };
}

/// A change both sides made differently, offered as a choice.
pub const Conflict = struct {
    /// What a choice names: `path`, `path#id`, `path#id.Component`,
    /// `path#id.Component.field`, `path#id.name` or `path#id.parent`.
    item: []const u8,
    path: []const u8,
    /// The entity (its id in the base, which both sides share); null for a file.
    entity: ?Entity = null,
    /// The entity's name in the main copy (else the lane's).
    name: []const u8 = "",
    /// The component, or "" for the entity's own name and parent, or a file.
    component: []const u8 = "",
    /// The field (or `name`, `parent`), or "" for a whole component, entity or file.
    field: []const u8 = "",
    /// Each side's value as the file spells it; null where it is not there.
    base: ?[]const u8 = null,
    lane: ?[]const u8 = null,
    main: ?[]const u8 = null,
    /// What happened, in words ("both changed it").
    what: []const u8,
    /// The side the choices took; null while open.
    chosen: ?Side = null,
};

/// **One entity the lane brought** (the merge sheet's rows, which the person
/// ticks): `id` is its id in the lane's file, the one `Options.only` and
/// `merge_lane --entities path#id` name.
pub const EntityChange = struct {
    id: Entity,
    name: []const u8,
    change: Kind,

    pub const Kind = enum { added, removed, changed };
};

/// A lane entity given a new id because the main copy had added one with its id.
pub const Renumbered = struct {
    /// Its id in the lane's file.
    from: Entity,
    /// Its id in the merged file.
    to: Entity,
    name: []const u8,
};

pub const Options = struct {
    /// The file's project-relative path, for the conflicts' items.
    path: []const u8,
    choices: Choices = .{},
    /// Take only these entities from the lane (ids in the lane's file; what
    /// the lane added under one comes with it); null takes every change.
    only: ?[]const Entity = null,
};

pub const Result = struct {
    /// Why the file is not merged by entity; the caller merges it as text.
    fallback: ?[]const u8 = null,
    /// Every conflict, chosen or open.
    conflicts: []const Conflict = &.{},
    /// The merged scene; null while a conflict is open, or on `fallback`.
    text: ?[]const u8 = null,
    renumbered: []const Renumbered = &.{},
    /// What was taken from the lane: entities added, removed, changed.
    added: u32 = 0,
    removed: u32 = 0,
    changed: u32 = 0,
    /// The same, entity by entity, in id order (`EntityChange`).
    entities: []const EntityChange = &.{},
    /// Things done that a person should hear about.
    notes: []const []const u8 = &.{},

    /// Conflicts no choice decided.
    pub fn open(self: Result) usize {
        var count: usize = 0;
        for (self.conflicts) |conflict| {
            if (conflict.chosen == null) count += 1;
        }
        return count;
    }
};

/// Merge one scene: `base` (null when neither side had the file), the lane's
/// and the main copy's texts. See the file's comment for the rules.
pub fn merge(
    arena: Allocator,
    registry: *const ComponentRegistry,
    base_text: ?[]const u8,
    lane_text: []const u8,
    main_text: []const u8,
    options: Options,
) error{OutOfMemory}!Result {
    const base_doc: ?Value = if (base_text) |text| (try parse(arena, text)) orelse return .{ .fallback = "the base does not read as a scene" } else null;
    const lane_doc = (try parse(arena, lane_text)) orelse return .{ .fallback = "the lane's file does not read as a scene" };
    const main_doc = (try parse(arena, main_text)) orelse return .{ .fallback = "the main copy's file does not read as a scene" };
    for ([_]?Value{ base_doc, lane_doc, main_doc }) |doc| {
        if (doc == null or !hasInstance(doc.?)) continue;
        if (options.only != null) return .{ .fallback = "it holds a prefab instance, whose members are not entries of their own" };
        return instance_merge.merge(arena, registry, base_text, lane_text, main_text, options);
    }

    var m: Merger = .{
        .arena = arena,
        .registry = registry,
        .options = options,
        .base = World.init(arena),
        .lane = World.init(arena),
        .main = World.init(arena),
        .out = World.init(arena),
    };
    defer m.deinitWorlds();
    if (base_doc) |doc| {
        if (try m.load(&m.base, doc, "the base")) |why| return .{ .fallback = why };
    }
    if (try m.load(&m.lane, lane_doc, "the lane's file")) |why| return .{ .fallback = why };
    if (try m.load(&m.main, main_doc, "the main copy's file")) |why| return .{ .fallback = why };
    if (try m.load(&m.out, main_doc, "the main copy's file")) |why| return .{ .fallback = why };

    // An id both sides added: the same entity when both made it alike (an
    // earlier merge of this lane brought it over), else two entities, and the
    // lane's is renumbered above every id there is.
    var next: u64 = @max(m.base.idLimit(), @max(m.lane.idLimit(), m.main.idLimit()));
    var clashes: std.ArrayList(Entity) = .empty;
    var lane_entities = m.lane.entityIterator();
    while (lane_entities.next()) |id| {
        if (m.base.isAlive(id) or !m.main.isAlive(id)) continue;
        if (std.mem.eql(u8, try m.wholeText(&m.lane, id), try m.wholeText(&m.main, id))) continue;
        try clashes.append(arena, id);
    }
    var mapping = entity_remap.Map.init(arena);
    for (clashes.items) |id| {
        if (next > serialization.max_entity_id) return .{ .fallback = "the renumbered ids would pass the largest id a scene may use" };
        try mapping.put(id, @intCast(next));
        next += 1;
    }
    if (mapping.count() > 0) {
        rewriteIds(lane_doc, &mapping);
        m.lane.deinit();
        m.lane = World.init(arena);
        if (try m.load(&m.lane, lane_doc, "the lane's file")) |why| return .{ .fallback = why };
        var entities = m.lane.entityIterator();
        while (entities.next()) |entity| entity_remap.entity(&m.lane, registry, entity, &mapping, .keep) catch {};
    }

    try m.run(&mapping);
    var renumbered: std.ArrayList(Renumbered) = .empty;
    for (clashes.items) |from| {
        const to = mapping.get(from).?;
        if (!m.wanted(to)) continue;
        try renumbered.append(arena, .{ .from = from, .to = to, .name = try arena.dupe(u8, m.lane.getName(to) orelse "") });
    }

    var result: Result = .{
        .conflicts = m.conflicts.items,
        .renumbered = renumbered.items,
        .added = m.added,
        .removed = m.removed,
        .changed = m.changed_entities.count(),
        .notes = m.notes.items,
        .entities = try m.entityChanges(renumbered.items),
    };
    if (result.open() == 0) result.text = try serialization.worldToJson(arena, &m.out, registry);
    return result;
}

/// The ids of the entries named `name` in a scene's text (`--entities
/// scenes/main.json#Enemy`); empty when the text is not a scene.
pub fn idsNamed(arena: Allocator, text: []const u8, name: []const u8) error{OutOfMemory}![]const Entity {
    const document = (try parse(arena, text)) orelse return &.{};
    var ids: std.ArrayList(Entity) = .empty;
    for (entries(document)) |entry| {
        if (entry != .object) continue;
        const entry_name = entry.object.get("name") orelse continue;
        if (entry_name != .string or !std.mem.eql(u8, entry_name.string, name)) continue;
        try ids.append(arena, idOf(entry.object.get("id") orelse continue) orelse continue);
    }
    return ids.items;
}

/// A scene document at today's number, or null when the text is not one.
fn parse(arena: Allocator, text: []const u8) error{OutOfMemory}!?Value {
    const written = json_depth.parseLeaky(arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const document = formats.today(arena, .scene, written) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A newer one, or one that says no number, as its reader refuses it.
        error.NewerFile, error.NoNumber => return null,
    };
    if (document != .object) return null;
    const entities = document.object.get("entities") orelse return null;
    if (entities != .array) return null;
    return document;
}

fn entries(document: Value) []Value {
    return document.object.get("entities").?.array.items;
}

fn hasInstance(document: Value) bool {
    for (entries(document)) |entry| {
        if (entry == .object and entry.object.get("prefab") != null) return true;
    }
    return false;
}

fn idOf(value: Value) ?Entity {
    return switch (value) {
        .integer => |raw| std.math.cast(Entity, raw),
        else => null,
    };
}

/// Give the lane's renumbered entities their new ids where the file names an
/// entity by id: `id`, `parent`, `children`, `roots`. (References inside
/// components follow once the world is loaded: `entity_remap`.)
fn rewriteIds(document: Value, mapping: *const entity_remap.Map) void {
    for (entries(document)) |entry| {
        if (entry != .object) continue;
        if (entry.object.getPtr("id")) |value| remapValue(value, mapping);
        if (entry.object.getPtr("parent")) |value| remapValue(value, mapping);
        if (entry.object.getPtr("children")) |value| remapList(value, mapping);
    }
    if (document.object.getPtr("roots")) |value| remapList(value, mapping);
}

fn remapList(value: *Value, mapping: *const entity_remap.Map) void {
    if (value.* != .array) return;
    for (value.array.items) |*item| remapValue(item, mapping);
}

fn remapValue(value: *Value, mapping: *const entity_remap.Map) void {
    const id = idOf(value.*) orelse return;
    if (mapping.get(id)) |to| value.* = .{ .integer = to };
}

/// What `three` says about one value on the three sides.
const Verdict = enum {
    /// The lane did not change it, or both made the same change.
    keep,
    /// Only the lane changed it.
    take_lane,
    /// Both changed it, differently.
    conflict,
};

fn three(base: ?[]const u8, lane: ?[]const u8, main: ?[]const u8) Verdict {
    if (same(lane, base)) return .keep;
    if (same(main, base)) return .take_lane;
    if (same(main, lane)) return .keep;
    return .conflict;
}

fn same(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

const Merger = struct {
    arena: Allocator,
    registry: *const ComponentRegistry,
    options: Options,
    base: World,
    /// The lane's side, in the merged ids (renumbered, references followed).
    lane: World,
    main: World,
    /// The main copy's side with the lane's changes on it: the result.
    out: World,
    conflicts: std.ArrayList(Conflict) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    /// The lane's entities to take (`Options.only`), in the merged ids; null takes all.
    selected: ?EntitySet = null,
    /// Lane entities to create in `out`.
    adds: std.ArrayList(Entity) = .empty,
    /// Entities whose parent (and place) come from the lane.
    moves: EntitySet = .empty,
    /// Entities to take out of `out`; true takes what is under them too.
    removals: std.AutoArrayHashMapUnmanaged(Entity, bool) = .empty,
    changed_entities: EntitySet = .empty,
    added: u32 = 0,
    removed: u32 = 0,

    fn deinitWorlds(self: *Merger) void {
        self.base.deinit();
        self.lane.deinit();
        self.main.deinit();
        self.out.deinit();
    }

    /// Load one side; the reason it did not load, or null.
    fn load(self: *Merger, world: *World, document: Value, side: []const u8) error{OutOfMemory}!?[]const u8 {
        var diag: serialization.Diag = .{};
        serialization.worldFromValueDiag(world, self.registry, document, &diag) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
            return try std.fmt.allocPrint(self.arena, "{s} does not load as a scene ({s})", .{ side, detail });
        };
        return null;
    }

    fn note(self: *Merger, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.notes.append(self.arena, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    fn run(self: *Merger, mapping: *const entity_remap.Map) error{OutOfMemory}!void {
        if (self.options.only) |only| try self.select(only, mapping);
        const limit = @max(self.base.idLimit(), @max(self.lane.idLimit(), self.main.idLimit()));
        for (0..limit) |raw| {
            const id: Entity = @intCast(raw);
            const in_base = self.base.isAlive(id);
            const in_lane = self.lane.isAlive(id);
            const in_main = self.main.isAlive(id);
            if (!self.wanted(id)) continue;
            if (!in_base and in_lane and !in_main) {
                try self.adds.append(self.arena, id);
                self.added += 1;
            } else if (in_base and in_lane and in_main) {
                try self.mergeEntity(id);
            } else if (in_base and !in_lane and in_main) {
                try self.laneRemoved(id);
            } else if (in_base and in_lane and !in_main) {
                try self.mainRemoved(id);
            }
        }
        try self.applyAdds();
        try self.applyMoves();
        try self.applyRemovals();
        try self.applyOrder();
    }

    fn wanted(self: *const Merger, id: Entity) bool {
        const set = self.selected orelse return true;
        return set.contains(id);
    }

    /// The entities `only` names, in the merged ids, with what the lane added
    /// above (so it has somewhere to go) and under each of them.
    fn select(self: *Merger, only: []const Entity, mapping: *const entity_remap.Map) error{OutOfMemory}!void {
        var set: EntitySet = .empty;
        for (only) |asked| {
            const id = mapping.get(asked) orelse asked;
            if (!self.lane.isAlive(id) and !self.base.isAlive(id)) {
                try self.note("entity {d} is not in the lane's file", .{asked});
                continue;
            }
            try set.put(self.arena, id, {});
            if (self.base.isAlive(id) or !self.lane.isAlive(id)) continue;
            var parent = self.lane.getParent(id);
            while (parent) |above| : (parent = self.lane.getParent(above)) {
                if (self.base.isAlive(above)) break;
                try set.put(self.arena, above, {});
            }
            var stack: std.ArrayList(Entity) = .empty;
            try stack.append(self.arena, id);
            while (stack.pop()) |current| {
                for (self.lane.getChildren(current) orelse &.{}) |child| {
                    if (self.base.isAlive(child)) continue;
                    try set.put(self.arena, child, {});
                    try stack.append(self.arena, child);
                }
            }
        }
        self.selected = set;
    }

    fn nameOf(self: *const Merger, id: Entity) []const u8 {
        return self.main.getName(id) orelse self.lane.getName(id) orelse self.base.getName(id) orelse "";
    }

    /// Record a conflict and answer the side the choices took (null: open).
    fn conflict(self: *Merger, id: Entity, part: []const u8, component: []const u8, field: []const u8, base: ?[]const u8, lane: ?[]const u8, main: ?[]const u8, what: []const u8) error{OutOfMemory}!?Side {
        const item = try std.fmt.allocPrint(self.arena, "{s}#{d}{s}", .{ self.options.path, id, part });
        const chosen = self.options.choices.of(item);
        try self.conflicts.append(self.arena, .{
            .item = item,
            .path = self.options.path,
            .entity = id,
            .name = try self.arena.dupe(u8, self.nameOf(id)),
            .component = component,
            .field = field,
            .base = base,
            .lane = lane,
            .main = main,
            .what = what,
            .chosen = chosen,
        });
        return chosen;
    }

    /// What the lane brought, entity by entity, by its id in the lane's
    /// file (a renumbered one by the id it had there), in that id's order.
    /// An entity is listed once: added, else removed, else changed.
    fn entityChanges(self: *Merger, renumbered: []const Renumbered) error{OutOfMemory}![]const EntityChange {
        var list: std.ArrayList(EntityChange) = .empty;
        var seen: EntitySet = .empty;
        for (self.adds.items) |id| {
            // The main copy removed it and the lane changed it: a change.
            if (self.changed_entities.contains(id)) continue;
            try seen.put(self.arena, id, {});
            try list.append(self.arena, .{ .id = laneIdOf(id, renumbered), .name = try self.arena.dupe(u8, self.lane.getName(id) orelse ""), .change = .added });
        }
        for (self.removals.keys()) |id| {
            if ((try seen.getOrPut(self.arena, id)).found_existing) continue;
            try list.append(self.arena, .{ .id = id, .name = try self.arena.dupe(u8, self.base.getName(id) orelse ""), .change = .removed });
        }
        var changed = self.changed_entities.keyIterator();
        while (changed.next()) |id| {
            if ((try seen.getOrPut(self.arena, id.*)).found_existing) continue;
            try list.append(self.arena, .{ .id = laneIdOf(id.*, renumbered), .name = try self.arena.dupe(u8, self.lane.getName(id.*) orelse ""), .change = .changed });
        }
        std.mem.sort(EntityChange, list.items, {}, struct {
            fn less(_: void, a: EntityChange, b: EntityChange) bool {
                return a.id < b.id;
            }
        }.less);
        return list.items;
    }

    fn laneIdOf(id: Entity, renumbered: []const Renumbered) Entity {
        for (renumbered) |one| {
            if (one.to == id) return one.from;
        }
        return id;
    }

    fn touched(self: *Merger, id: Entity) error{OutOfMemory}!void {
        try self.changed_entities.put(self.arena, id, {});
    }

    // ─── One entity all three sides have ─────────────────────────────────

    fn mergeEntity(self: *Merger, id: Entity) error{OutOfMemory}!void {
        const name_base = self.base.getName(id) orelse "";
        const name_lane = self.lane.getName(id) orelse "";
        const name_main = self.main.getName(id) orelse "";
        switch (three(name_base, name_lane, name_main)) {
            .keep => {},
            .take_lane => try self.rename(id, name_lane),
            .conflict => if (try self.conflict(id, ".name", "", "name", name_base, name_lane, name_main, "both renamed it") == .lane) try self.rename(id, name_lane),
        }

        const parent_base = try self.entityText(self.base.getParent(id));
        const parent_lane = try self.entityText(self.lane.getParent(id));
        const parent_main = try self.entityText(self.main.getParent(id));
        switch (three(parent_base, parent_lane, parent_main)) {
            .keep => {},
            .take_lane => try self.move(id),
            .conflict => if (try self.conflict(id, ".parent", "", "parent", parent_base, parent_lane, parent_main, "both moved it under another parent") == .lane) try self.move(id),
        }

        for (self.registry.allMetas()) |*meta| try self.mergeComponent(id, meta);
    }

    fn rename(self: *Merger, id: Entity, name: []const u8) error{OutOfMemory}!void {
        self.out.setName(id, name) catch return error.OutOfMemory;
        try self.touched(id);
    }

    fn move(self: *Merger, id: Entity) error{OutOfMemory}!void {
        try self.moves.put(self.arena, id, {});
        try self.touched(id);
    }

    fn entityText(self: *Merger, entity: ?Entity) error{OutOfMemory}![]const u8 {
        const id = entity orelse return "null";
        return std.fmt.allocPrint(self.arena, "{d}", .{id});
    }

    fn mergeComponent(self: *Merger, id: Entity, meta: *const ComponentMeta) error{OutOfMemory}!void {
        const base = self.base.getComponentByMeta(id, meta);
        const lane = self.lane.getComponentByMeta(id, meta);
        const main = self.main.getComponentByMeta(id, meta);
        const has_base = base != null;
        const has_lane = lane != null;
        const has_main = main != null;
        const part = try std.fmt.allocPrint(self.arena, ".{s}", .{meta.name});

        if (has_lane != has_base) {
            if (has_main == has_base) {
                if (has_lane) return self.takeComponent(id, meta);
                // The lane took it away; did the main copy change it meanwhile?
                const base_text = try self.componentText(meta, base.?);
                const main_text = try self.componentText(meta, main.?);
                if (std.mem.eql(u8, base_text, main_text)) return self.dropComponent(id, meta);
                if (try self.conflict(id, part, meta.name, "", base_text, null, main_text, "removed in the lane, changed in the main copy") == .lane) try self.dropComponent(id, meta);
                return;
            }
            // Both added it (or both removed it).
            if (!has_lane) return;
            const lane_text = try self.componentText(meta, lane.?);
            const main_text = try self.componentText(meta, main.?);
            if (std.mem.eql(u8, lane_text, main_text)) return;
            if (try self.conflict(id, part, meta.name, "", null, lane_text, main_text, "both added it, differently") == .lane) try self.takeComponent(id, meta);
            return;
        }
        if (has_main != has_base) {
            // The main copy added or removed it, the lane kept it as it was or changed it.
            if (!has_base) return;
            const base_text = try self.componentText(meta, base.?);
            const lane_text = try self.componentText(meta, lane.?);
            if (std.mem.eql(u8, base_text, lane_text)) return;
            if (try self.conflict(id, part, meta.name, "", base_text, lane_text, null, "changed in the lane, removed in the main copy") == .lane) try self.takeComponent(id, meta);
            return;
        }
        if (!has_base) return;

        // All three have it: field by field, then the row tables and the
        // fields its instance declares (a `Script`'s).
        for (meta.fields) |*descriptor| {
            try self.mergeItem(id, meta, descriptor.name, try fieldText(self.arena, descriptor, base.?), try fieldText(self.arena, descriptor, lane.?), try fieldText(self.arena, descriptor, main.?));
        }
        for (meta.rows) |*table| {
            try self.mergeItem(id, meta, table.name, try rowsText(self.arena, table, base.?), try rowsText(self.arena, table, lane.?), try rowsText(self.arena, table, main.?));
        }
        var names: std.ArrayList([]const u8) = .empty;
        for ([_][*]const u8{ base.?, lane.?, main.? }) |ptr| {
            for (self.registry.extraFields(meta, ptr)) |*descriptor| {
                for (names.items) |known| {
                    if (std.mem.eql(u8, known, descriptor.name)) break;
                } else try names.append(self.arena, descriptor.name);
            }
        }
        for (names.items) |name| {
            try self.mergeItem(id, meta, name, try self.extraText(meta, base.?, name), try self.extraText(meta, lane.?, name), try self.extraText(meta, main.?, name));
        }
    }

    fn mergeItem(self: *Merger, id: Entity, meta: *const ComponentMeta, name: []const u8, base: ?[]const u8, lane: ?[]const u8, main: ?[]const u8) error{OutOfMemory}!void {
        switch (three(base, lane, main)) {
            .keep => {},
            .take_lane => try self.takeItem(id, meta, name, lane),
            .conflict => {
                const part = try std.fmt.allocPrint(self.arena, ".{s}.{s}", .{ meta.name, name });
                if (try self.conflict(id, part, meta.name, name, base, lane, main, "both changed it") == .lane) try self.takeItem(id, meta, name, lane);
            },
        }
    }

    /// Put the lane's value of one field (or row table) on the result.
    fn takeItem(self: *Merger, id: Entity, meta: *const ComponentMeta, name: []const u8, text: ?[]const u8) error{OutOfMemory}!void {
        const json = text orelse {
            try self.note("{s}#{d}: the lane's {s} no longer has {s}; the main copy's value stays", .{ self.options.path, id, meta.name, name });
            return;
        };
        const ptr = self.out.getComponentByMetaMut(id, meta) orelse return;
        const value = std.json.parseFromSliceLeaky(Value, self.arena, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // The engine's own writer wrote it.
        };
        var object: std.json.ObjectMap = .empty;
        try object.put(self.arena, name, value);
        var diag: serialization.Diag = .{};
        serialization.applyComponentJsonRegistryDiag(self.registry, meta, ptr, .{ .object = object }, &diag) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.note("{s}#{d}: the lane's {s}.{s} did not apply ({s}); the main copy's value stays", .{ self.options.path, id, meta.name, name, diag.message() });
            return;
        };
        try self.touched(id);
    }

    fn takeComponent(self: *Merger, id: Entity, meta: *const ComponentMeta) error{OutOfMemory}!void {
        const bytes = self.lane.getComponentByMeta(id, meta) orelse return;
        self.out.setComponentByMeta(id, meta, bytes[0..meta.size]) catch return error.OutOfMemory;
        try self.touched(id);
    }

    fn dropComponent(self: *Merger, id: Entity, meta: *const ComponentMeta) error{OutOfMemory}!void {
        self.out.removeComponentByMeta(id, meta);
        try self.touched(id);
    }

    /// A whole component as the file spells it.
    fn componentText(self: *Merger, meta: *const ComponentMeta, ptr: [*]const u8) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        var json: serialization.Stringify = .{ .writer = &out.writer };
        serialization.writeComponentAs(&json, meta, ptr, self.registry.extraFields(meta, ptr), .every) catch return error.OutOfMemory;
        return out.written();
    }

    fn extraText(self: *Merger, meta: *const ComponentMeta, ptr: [*]const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
        for (self.registry.extraFields(meta, ptr)) |*descriptor| {
            if (std.mem.eql(u8, descriptor.name, name)) return try fieldText(self.arena, descriptor, ptr);
        }
        return null;
    }

    /// Everything about an entity but where it sits: its name, parent and components.
    fn wholeText(self: *Merger, world: *const World, id: Entity) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        out.writer.print("{s}|{?d}|", .{ world.getName(id) orelse "", world.getParent(id) }) catch return error.OutOfMemory;
        var json: serialization.Stringify = .{ .writer = &out.writer };
        serialization.writeComponentsAs(&json, world, self.registry, id, .every) catch return error.OutOfMemory;
        return out.written();
    }

    // ─── An entity one side removed ──────────────────────────────────────

    fn laneRemoved(self: *Merger, id: Entity) error{OutOfMemory}!void {
        const base_text = try self.wholeText(&self.base, id);
        const main_text = try self.wholeText(&self.main, id);
        if (!std.mem.eql(u8, base_text, main_text)) {
            if (try self.conflict(id, "", "", "", "kept", null, "changed", "removed in the lane, changed in the main copy") == .lane) try self.remove(id, true);
            return;
        }
        // What the main copy added under it would be left without a parent.
        var added_under: usize = 0;
        for (self.main.getChildren(id) orelse &.{}) |child| {
            if (!self.base.isAlive(child)) added_under += 1;
        }
        if (added_under > 0) {
            const words = try std.fmt.allocPrint(self.arena, "removed in the lane; the main copy added {d} entit{s} under it", .{ added_under, if (added_under == 1) "y" else "ies" });
            if (try self.conflict(id, "", "", "", "kept", null, "kept", words) == .lane) try self.remove(id, true);
            return;
        }
        try self.remove(id, false);
    }

    fn mainRemoved(self: *Merger, id: Entity) error{OutOfMemory}!void {
        const base_text = try self.wholeText(&self.base, id);
        const lane_text = try self.wholeText(&self.lane, id);
        if (std.mem.eql(u8, base_text, lane_text)) return;
        if (try self.conflict(id, "", "", "", "kept", "changed", null, "changed in the lane, removed in the main copy") == .lane) {
            try self.adds.append(self.arena, id);
            try self.touched(id);
        }
    }

    fn remove(self: *Merger, id: Entity, with_subtree: bool) error{OutOfMemory}!void {
        try self.removals.put(self.arena, id, with_subtree);
        self.removed += 1;
    }

    // ─── Putting the lane's changes on the result ─────────────────────────

    fn applyAdds(self: *Merger) error{OutOfMemory}!void {
        for (self.adds.items) |id| {
            self.out.createEntityWithId(id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try self.note("{s}#{d}: the lane's entity could not be added ({s})", .{ self.options.path, id, @errorName(err) });
                    continue;
                },
            };
            if (self.lane.getName(id)) |name| self.out.setName(id, name) catch return error.OutOfMemory;
            for (self.registry.allMetas()) |*meta| {
                const bytes = self.lane.getComponentByMeta(id, meta) orelse continue;
                self.out.setComponentByMeta(id, meta, bytes[0..meta.size]) catch return error.OutOfMemory;
            }
        }
        // Parents before children, each beside its lane sibling.
        for (try self.laneTreeOrder()) |id| {
            if (std.mem.indexOfScalar(Entity, self.adds.items, id) != null) try self.place(id);
        }
    }

    fn applyMoves(self: *Merger) error{OutOfMemory}!void {
        if (self.moves.count() == 0) return;
        for (try self.laneTreeOrder()) |id| {
            if (self.moves.contains(id)) try self.place(id);
        }
    }

    fn applyRemovals(self: *Merger) error{OutOfMemory}!void {
        for (self.removals.keys(), self.removals.values()) |id, with_subtree| {
            if (with_subtree) {
                var stack: std.ArrayList(Entity) = .empty;
                try stack.append(self.arena, id);
                var doomed: std.ArrayList(Entity) = .empty;
                while (stack.pop()) |current| {
                    try doomed.append(self.arena, current);
                    for (self.out.getChildren(current) orelse &.{}) |child| try stack.append(self.arena, child);
                }
                var index = doomed.items.len;
                while (index > 0) {
                    index -= 1;
                    self.out.destroyEntity(doomed.items[index]);
                }
            } else {
                self.out.destroyEntity(id);
            }
        }
    }

    /// Every lane entity, parents before children, siblings in order.
    fn laneTreeOrder(self: *Merger) error{OutOfMemory}![]const Entity {
        var roots: std.ArrayList(Entity) = .empty;
        try self.lane.appendRoots(self.arena, &roots);
        var order: std.ArrayList(Entity) = .empty;
        var stack: std.ArrayList(Entity) = .empty;
        var index = roots.items.len;
        while (index > 0) {
            index -= 1;
            try stack.append(self.arena, roots.items[index]);
        }
        while (stack.pop()) |id| {
            try order.append(self.arena, id);
            const children = self.lane.getChildren(id) orelse &.{};
            var at = children.len;
            while (at > 0) {
                at -= 1;
                try stack.append(self.arena, children[at]);
            }
        }
        return order.items;
    }

    /// Put `id` under its lane parent, just after the nearest lane sibling
    /// before it that the result has there (first when none).
    fn place(self: *Merger, id: Entity) error{OutOfMemory}!void {
        var parent = self.lane.getParent(id);
        if (parent) |above| {
            if (!self.out.isAlive(above)) {
                try self.note("{s}#{d}: its lane parent {d} is not in the main copy, so it is placed at the top", .{ self.options.path, id, above });
                parent = null;
            }
        }
        const lane_siblings = try self.siblings(&self.lane, self.lane.getParent(id));
        const out_siblings = try self.siblings(&self.out, parent);
        var index: usize = 0;
        const own = std.mem.indexOfScalar(Entity, lane_siblings, id) orelse 0;
        var before = own;
        while (before > 0) {
            before -= 1;
            const sibling = lane_siblings[before];
            if (sibling == id) continue;
            var position: usize = 0;
            const found = for (out_siblings) |candidate| {
                if (candidate == id) continue;
                if (candidate == sibling) break true;
                position += 1;
            } else false;
            if (found) {
                index = position + 1;
                break;
            }
        }
        self.out.setParentAt(id, parent, index) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try self.note("{s}#{d}: could not be placed under its lane parent ({s})", .{ self.options.path, id, @errorName(err) }),
        };
    }

    /// A sibling group: a parent's children, or the scene's roots.
    fn siblings(self: *Merger, world: *const World, parent: ?Entity) error{OutOfMemory}![]const Entity {
        if (parent) |above| return world.getChildren(above) orelse &.{};
        var roots: std.ArrayList(Entity) = .empty;
        try world.appendRoots(self.arena, &roots);
        return roots.items;
    }

    /// The lane's reorder of a group is taken when the main copy kept that
    /// group's order; when both reordered it, the main copy's order stays.
    fn applyOrder(self: *Merger) error{OutOfMemory}!void {
        if (self.selected == null) try self.orderGroup(null);
        var entities = self.out.entityIterator();
        while (entities.next()) |id| {
            if (!self.base.isAlive(id) or !self.lane.isAlive(id)) continue;
            if (!self.wanted(id)) continue;
            try self.orderGroup(id);
        }
    }

    fn orderGroup(self: *Merger, parent: ?Entity) error{OutOfMemory}!void {
        const base = try self.siblings(&self.base, parent);
        const lane = try self.siblings(&self.lane, parent);
        const main = try self.siblings(&self.main, parent);
        const lane_moved = try reordered(self.arena, base, lane);
        if (!lane_moved) return;
        if (try reordered(self.arena, base, main)) {
            if (try reordered(self.arena, lane, main)) {
                if (parent) |above| {
                    try self.note("{s}#{d}: both copies reordered what is under it; the main copy's order stays", .{ self.options.path, above });
                } else {
                    try self.note("{s}: both copies reordered the scene's top level; the main copy's order stays", .{self.options.path});
                }
            }
            return;
        }
        // The result's group, with the lane's members put in the lane's order
        // in the places they hold.
        const current = try self.arena.dupe(Entity, try self.siblings(&self.out, parent));
        var slots: std.ArrayList(usize) = .empty;
        var members: std.ArrayList(Entity) = .empty;
        for (current, 0..) |id, slot| {
            if (std.mem.indexOfScalar(Entity, lane, id) == null) continue;
            try slots.append(self.arena, slot);
            try members.append(self.arena, id);
        }
        std.mem.sort(Entity, members.items, lane, struct {
            fn lessThan(order: []const Entity, a: Entity, b: Entity) bool {
                return std.mem.indexOfScalar(Entity, order, a).? < std.mem.indexOfScalar(Entity, order, b).?;
            }
        }.lessThan);
        for (slots.items, members.items) |slot, id| current[slot] = id;
        if (parent) |above| {
            self.out.setChildOrder(above, current) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            try self.touched(above);
        } else {
            self.out.setRootOrder(current) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
    }
};

/// Whether the members `a` and `b` share are in another order in `b`.
fn reordered(arena: Allocator, a: []const Entity, b: []const Entity) error{OutOfMemory}!bool {
    var shared_a: std.ArrayList(Entity) = .empty;
    for (a) |id| {
        if (std.mem.indexOfScalar(Entity, b, id) != null) try shared_a.append(arena, id);
    }
    var at: usize = 0;
    for (b) |id| {
        if (std.mem.indexOfScalar(Entity, a, id) == null) continue;
        if (shared_a.items[at] != id) return true;
        at += 1;
    }
    return false;
}

/// One field as the scene file spells it.
fn fieldText(arena: Allocator, descriptor: *const FieldDescriptor, ptr: [*]const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: serialization.Stringify = .{ .writer = &out.writer };
    serialization.writeField(&json, descriptor, ptr) catch return error.OutOfMemory;
    return out.written();
}

/// One row table as the scene file spells it.
fn rowsText(arena: Allocator, table: *const component_meta.RowsDescriptor, ptr: [*]const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: serialization.Stringify = .{ .writer = &out.writer };
    serialization.writeRows(&json, table, ptr) catch return error.OutOfMemory;
    return out.written();
}

test {
    _ = @import("scene_merge_tests.zig");
}
