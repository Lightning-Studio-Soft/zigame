//! **A scene with prefab instances, merged entry by entry** (docs/HISTORY.md →
//! "Merging"): `scene_merge` hands it the scenes it cannot load into a world,
//! because an instance's entry keeps only what differs from its prefab and the
//! prefab's file is not at hand. The three files are merged as documents
//! instead: an entry at a time, a component at a time, a field at a time, with
//! the same rules, conflicts and choices as a scene without instances.
//!
//! - **Every id stays one entity's.** An id in a scene belongs to an entry or
//!   to a member of an instance (`prefab.ids`). One both sides gave to
//!   something new is renumbered on the lane's side, above every id the three
//!   files use, and the lane's `parent`, `children`, `roots`, `prefab.ids` and
//!   entity fields follow it. Merged as text, the two additions were either a
//!   conflict whose choice dropped one of them, or two entities with one id.
//! - A new member both sides gave an id to under the same instance (its prefab
//!   grew one) is one entity: the main copy's id stands.
//! - An instance whose prefab differs between the sides is taken whole.
//! - Numbers are kept as the file spells them.
//!
//! Pure: no git, no files. Everything lives in the caller's arena.
const std = @import("std");
const scene_merge = @import("scene_merge.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const old_names = @import("../scene/old_names.zig");
const formats = @import("../project/formats.zig");
const json_depth = @import("../util/json_depth.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Stringify = std.json.Stringify;
const Entity = sparse_set.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const FieldDescriptor = component_meta.FieldDescriptor;
const Oom = error{OutOfMemory};
const Mapping = std.AutoArrayHashMapUnmanaged(Entity, Entity);

/// A scene's entries by id, and every id it uses.
const Document = struct {
    root: ObjectMap = .empty,
    entries: std.AutoArrayHashMapUnmanaged(Entity, ObjectMap) = .empty,
    /// The entries' ids and the instances' members'.
    ids: std.AutoArrayHashMapUnmanaged(Entity, void) = .empty,

    /// Null when `text` does not read as a scene whose ids are each one
    /// entity's.
    fn read(arena: Allocator, text: []const u8) Oom!?Document {
        const written = json_depth.parseLeaky(arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const root = formats.today(arena, .scene, written) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NewerFile, error.NoNumber => return null,
        };
        if (root != .object) return null;
        return index(arena, root.object);
    }

    fn index(arena: Allocator, root: ObjectMap) Oom!?Document {
        var self: Document = .{ .root = root };
        const list = root.get("entities") orelse return null;
        if (list != .array) return null;
        for (list.array.items) |*item| {
            if (item.* != .object) return null;
            // `"prefab": "a.json"` is short for an object with that `source`.
            if (item.object.getPtr("prefab")) |prefab| switch (prefab.*) {
                .string => {
                    var object: ObjectMap = .empty;
                    try object.put(arena, "source", prefab.*);
                    prefab.* = .{ .object = object };
                },
                .object => {},
                else => return null,
            };
            const id = idOf(item.object.get("id") orelse return null) orelse return null;
            if (!try self.claim(arena, id)) return null;
            if (objectIn(item.object, "prefab")) |prefab| if (objectIn(prefab, "ids")) |ids| for (ids.values()) |value| {
                if (value == .null) continue;
                if (!try self.claim(arena, idOf(value) orelse return null)) return null;
            };
            try self.entries.put(arena, id, item.object);
        }
        return self;
    }

    fn claim(self: *Document, arena: Allocator, id: Entity) Oom!bool {
        return !(try self.ids.getOrPut(arena, id)).found_existing;
    }
};

/// Merge one scene in which a side has a prefab instance (`scene_merge.merge`
/// has the parameters' meaning; `options.only` is not for it).
pub fn merge(
    arena: Allocator,
    registry: *const ComponentRegistry,
    base_text: ?[]const u8,
    lane_text: []const u8,
    main_text: []const u8,
    options: scene_merge.Options,
) Oom!scene_merge.Result {
    // One copy may have been upgraded and another not: compared in one set of names.
    const base: Document = if (base_text) |text|
        (try Document.read(arena, try old_names.current(arena, registry, .entities, text))) orelse return .{ .fallback = "the base does not read as a scene" }
    else
        .{};
    var lane = (try Document.read(arena, try old_names.current(arena, registry, .entities, lane_text))) orelse return .{ .fallback = "the lane's file does not read as a scene" };
    const main = (try Document.read(arena, try old_names.current(arena, registry, .entities, main_text))) orelse return .{ .fallback = "the main copy's file does not read as a scene" };

    var m: Merger = .{ .arena = arena, .registry = registry, .options = options, .base = base, .lane = undefined, .main = main };
    var mapping: Mapping = .empty;
    const clashes = try findClashes(arena, &base, &lane, &main, &mapping);
    if (mapping.count() > 0) {
        var root: Value = .{ .object = lane.root };
        try m.remapDocument(&root.object, &mapping);
        lane = (try Document.index(arena, root.object)) orelse return .{ .fallback = "the renumbered ids clash" };
    }
    for (clashes) |id| {
        if (mapping.get(id).? > serialization.max_entity_id) return .{ .fallback = "the renumbered ids would pass the largest id a scene may use" };
        // A member's name is in its prefab.
        const name = if (lane.entries.get(mapping.get(id).?)) |entry| nameOf(entry) else continue;
        try m.renumbered.append(arena, .{ .from = id, .to = mapping.get(id).?, .name = name });
    }
    m.lane = lane;

    var root: ObjectMap = .empty;
    if (try m.run(&root)) |why| return .{ .fallback = why };
    std.mem.sort(scene_merge.EntityChange, m.changes.items, {}, struct {
        fn less(_: void, a: scene_merge.EntityChange, b: scene_merge.EntityChange) bool {
            return a.id < b.id;
        }
    }.less);
    var result: scene_merge.Result = .{
        .conflicts = m.conflicts.items,
        .renumbered = m.renumbered.items,
        .notes = m.notes.items,
        .entities = m.changes.items,
    };
    for (m.changes.items) |change| switch (change.change) {
        .added => result.added += 1,
        .removed => result.removed += 1,
        .changed => result.changed += 1,
    };
    if (result.open() == 0) result.text = try documentText(arena, root);
    return result;
}

/// **The lane's ids that have to change**, into `mapping`. Returned: the ones
/// both sides gave to different new entities, ascending.
fn findClashes(arena: Allocator, base: *const Document, lane: *const Document, main: *const Document, mapping: *Mapping) Oom![]const Entity {
    var clashes: std.ArrayList(Entity) = .empty;
    for (lane.entries.keys(), lane.entries.values()) |id, entry| {
        const in_main = main.entries.get(id);
        const shared = base.entries.contains(id) or (in_main != null and equal(.{ .object = entry }, .{ .object = in_main.? }));
        if (!shared and !base.ids.contains(id) and main.ids.contains(id)) try clashes.append(arena, id);
        const prefab = objectIn(entry, "prefab") orelse continue;
        const members = objectIn(prefab, "ids") orelse continue;
        const main_members: ?ObjectMap = if (shared and in_main != null) blk: {
            const other = objectIn(in_main.?, "prefab") orelse break :blk null;
            break :blk objectIn(other, "ids");
        } else null;
        for (members.keys(), members.values()) |key, value| {
            const member = idOf(value) orelse continue;
            if (main_members) |others| if (others.get(key)) |other| if (idOf(other)) |theirs| {
                if (theirs != member) try mapping.put(arena, member, theirs);
                continue;
            };
            if (!base.ids.contains(member) and main.ids.contains(member)) try clashes.append(arena, member);
        }
    }
    std.mem.sort(Entity, clashes.items, {}, std.sort.asc(Entity));
    var next: Entity = 0;
    for ([_]*const Document{ base, lane, main }) |document| for (document.ids.keys()) |id| {
        next = @max(next, id +| 1);
    };
    for (clashes.items) |id| {
        try mapping.put(arena, id, next);
        next +|= 1;
    }
    return clashes.items;
}

const Verdict = enum { keep, take_lane, conflict };

/// `scene_merge`'s rule, on values: what the lane alone changed is taken.
fn three(base: ?Value, lane: ?Value, main: ?Value) Verdict {
    if (equal(lane, base) or equal(lane, main)) return .keep;
    return if (equal(main, base)) .take_lane else .conflict;
}

const Merger = struct {
    arena: Allocator,
    registry: *const ComponentRegistry,
    options: scene_merge.Options,
    base: Document,
    lane: Document,
    main: Document,
    conflicts: std.ArrayList(scene_merge.Conflict) = .empty,
    renumbered: std.ArrayList(scene_merge.Renumbered) = .empty,
    changes: std.ArrayList(scene_merge.EntityChange) = .empty,
    notes: std.ArrayList([]const u8) = .empty,

    /// The merged document into `root`; why it cannot be one, or null.
    fn run(self: *Merger, root: *ObjectMap) Oom!?[]const u8 {
        for (try self.keysOf(self.main.root, self.lane.root)) |key| {
            if (std.mem.eql(u8, key, "entities") or std.mem.eql(u8, key, "roots")) continue;
            const ours = self.main.root.get(key);
            const theirs = self.lane.root.get(key);
            const taken = switch (three(self.base.root.get(key), theirs, ours)) {
                .keep => ours,
                .take_lane => theirs,
                .conflict => return "both changed the file's own settings",
            };
            if (taken) |value| try root.put(self.arena, key, value);
        }

        var out: std.AutoArrayHashMapUnmanaged(Entity, ObjectMap) = .empty;
        for (self.main.entries.keys(), self.main.entries.values()) |id, entry| {
            const base = self.base.entries.get(id);
            const lane = self.lane.entries.get(id) orelse {
                if (base != null and try self.laneRemoved(id, base.?, entry)) continue;
                try out.put(self.arena, id, entry);
                continue;
            };
            try out.put(self.arena, id, if (base) |was| try self.entryOf(id, was, lane, entry) else entry);
        }
        for (self.lane.entries.keys(), self.lane.entries.values()) |id, entry| {
            if (self.main.entries.contains(id)) continue;
            if (self.base.entries.get(id)) |was| {
                if (equal(.{ .object = was }, .{ .object = entry })) continue;
                if (try self.conflict(id, "", "", "", "kept", "changed", null, "changed in the lane, removed in the main copy") != .lane) continue;
                try self.changed(id, entry, .changed);
            } else try self.changed(id, entry, .added);
            try out.put(self.arena, id, entry);
        }

        // Every id one entity's, every parent there.
        var ids: std.AutoArrayHashMapUnmanaged(Entity, void) = .empty;
        for (out.keys(), out.values()) |id, entry| {
            if ((try ids.getOrPut(self.arena, id)).found_existing) return "two of its entities would have one id";
            const prefab = objectIn(entry, "prefab") orelse continue;
            const members = objectIn(prefab, "ids") orelse continue;
            for (members.values()) |value| {
                const member = idOf(value) orelse continue;
                if ((try ids.getOrPut(self.arena, member)).found_existing) return "two of its entities would have one id";
            }
        }
        for (out.values()) |entry| {
            const parent = idOf(entry.get("parent") orelse .null) orelse continue;
            if (!ids.contains(parent)) return "an entity one side added is under one the other removed";
        }

        // A list names only what is there (the loader refuses any other).
        for (out.values()) |*entry| if (entry.getPtr("children")) |list| {
            const id = idOf(entry.get("id").?).?;
            try self.keepListed(list, &out, id);
        };
        if (try self.listOf(self.base.root.get("roots"), self.lane.root.get("roots"), self.main.root.get("roots"))) |roots| {
            var list = roots;
            try self.keepListed(&list, &out, null);
            try root.put(self.arena, "roots", list);
        }

        out.sort(struct {
            keys: []const Entity,
            pub fn lessThan(context: @This(), a: usize, b: usize) bool {
                return context.keys[a] < context.keys[b];
            }
        }{ .keys = out.keys() });
        var entries = std.json.Array.init(self.arena);
        for (out.values()) |entry| try entries.append(.{ .object = entry });
        try root.put(self.arena, "entities", .{ .array = entries });
        return null;
    }

    /// Drop from a sibling list each entry that is not under `parent` (null:
    /// a root). An id that is no entry is an instance's own member: kept.
    fn keepListed(self: *Merger, list: *Value, out: *const std.AutoArrayHashMapUnmanaged(Entity, ObjectMap), parent: ?Entity) Oom!void {
        if (list.* != .array) return;
        var kept = std.json.Array.init(self.arena);
        for (list.array.items) |item| {
            const id = idOf(item) orelse continue;
            if (out.get(id)) |entry| {
                if (idOf(entry.get("parent") orelse .null) != parent) continue;
            } else if (parent == null or self.base.entries.contains(id) or self.lane.entries.contains(id) or self.main.entries.contains(id)) continue;
            try kept.append(item);
        }
        list.* = .{ .array = kept };
    }

    /// Whether the main copy's entry goes, the lane having removed it.
    fn laneRemoved(self: *Merger, id: Entity, base: ObjectMap, main: ObjectMap) Oom!bool {
        var what: ?[]const u8 = if (equal(.{ .object = base }, .{ .object = main })) null else "removed in the lane, changed in the main copy";
        if (what == null) for (self.main.entries.keys(), self.main.entries.values()) |other, entry| {
            if (self.base.entries.contains(other)) continue;
            const parent = idOf(entry.get("parent") orelse .null) orelse continue;
            if (parent == id or isMember(main, parent)) what = "removed in the lane; the main copy added to it";
        };
        if (what) |words| if (try self.conflict(id, "", "", "", "kept", null, "changed", words) != .lane) return false;
        try self.changed(id, base, .removed);
        return true;
    }

    /// One entry all three sides have.
    fn entryOf(self: *Merger, id: Entity, base: ObjectMap, lane: ObjectMap, main: ObjectMap) Oom!ObjectMap {
        switch (three(.{ .object = base }, .{ .object = lane }, .{ .object = main })) {
            .keep => return main,
            .take_lane => {
                try self.changed(id, lane, .changed);
                return lane;
            },
            .conflict => {},
        }
        const before = self.conflicts.items.len;
        const prefabs = [_]?ObjectMap{ objectIn(base, "prefab"), objectIn(lane, "prefab"), objectIn(main, "prefab") };
        if (!sameSource(prefabs[0], prefabs[1]) or !sameSource(prefabs[0], prefabs[2])) {
            if (try self.conflict(id, "", "", "", "kept", "changed", "changed", "one side changed which prefab it is, the other changed it too") != .lane) return main;
            try self.changed(id, lane, .changed);
            return lane;
        }
        var out = try main.clone(self.arena);
        var took = try self.partsOf(id, &out, base, lane, main);
        if (prefabs[0]) |base_prefab| {
            var prefab = try prefabs[2].?.clone(self.arena);
            if (try self.membersOf(id, &prefab, base_prefab, prefabs[1].?, prefabs[2].?)) took = true;
            try out.put(self.arena, "prefab", .{ .object = prefab });
        }
        for (self.conflicts.items[before..]) |one| took = took or one.chosen == .lane;
        if (took) try self.changed(id, lane, .changed);
        return out;
    }

    /// What an entry and an instance's override share: the name, the parent,
    /// the children's order and the components. Whether the lane's was taken.
    fn partsOf(self: *Merger, id: Entity, out: *ObjectMap, base: ObjectMap, lane: ObjectMap, main: ObjectMap) Oom!bool {
        var took = false;
        inline for (.{ .{ "name", "both renamed it" }, .{ "parent", "both moved it under another parent" } }) |part| {
            if (try self.leaf(id, "." ++ part[0], "", part[0], part[1], base.get(part[0]), lane.get(part[0]), main.get(part[0]))) {
                try self.set(out, part[0], lane.get(part[0]));
                took = true;
            }
        }
        if (try self.listOf(base.get("children"), lane.get("children"), main.get("children"))) |children| {
            if (!equal(children, main.get("children"))) took = true;
            try out.put(self.arena, "children", children);
        } else _ = out.orderedRemove("children");

        const none: ObjectMap = .empty;
        const base_components = objectIn(base, "components") orelse none;
        const lane_components = objectIn(lane, "components") orelse none;
        const main_components = objectIn(main, "components") orelse none;
        var components = try main_components.clone(self.arena);
        for (try self.keysOf(base_components, lane_components)) |name| {
            if (try self.component(id, name, &components, base_components.get(name), lane_components.get(name), main_components.get(name))) took = true;
        }
        if (components.count() > 0 or main.contains("components")) try out.put(self.arena, "components", .{ .object = components });
        return took;
    }

    fn component(self: *Merger, id: Entity, name: []const u8, out: *ObjectMap, base: ?Value, lane: ?Value, main: ?Value) Oom!bool {
        switch (three(base, lane, main)) {
            .keep => return false,
            .take_lane => {
                try self.set(out, name, lane);
                return true;
            },
            .conflict => {},
        }
        const part = try std.fmt.allocPrint(self.arena, ".{s}", .{name});
        if (lane == null or main == null or lane.? != .object or main.? != .object) {
            const words = if (lane == null or lane.? != .object) "removed in the lane, changed in the main copy" else "changed in the lane, removed in the main copy";
            if (try self.conflict(id, part, name, "", try self.spelled(base), try self.spelled(lane), try self.spelled(main), words) != .lane) return false;
            try self.set(out, name, lane);
            return true;
        }
        const none: ObjectMap = .empty;
        const was = if (base) |value| if (value == .object) value.object else none else none;
        var fields = try main.?.object.clone(self.arena);
        var took = false;
        for (try self.keysOf(was, lane.?.object)) |field| {
            const field_part = try std.fmt.allocPrint(self.arena, ".{s}.{s}", .{ name, field });
            if (!try self.leaf(id, field_part, name, field, "both changed it", was.get(field), lane.?.object.get(field), main.?.object.get(field))) continue;
            try self.set(&fields, field, lane.?.object.get(field));
            took = true;
        }
        try out.put(self.arena, name, .{ .object = fields });
        return took;
    }

    /// An instance's `ids` and `overrides`.
    fn membersOf(self: *Merger, id: Entity, out: *ObjectMap, base: ObjectMap, lane: ObjectMap, main: ObjectMap) Oom!bool {
        const none: ObjectMap = .empty;
        var took = false;
        const base_ids = objectIn(base, "ids") orelse none;
        const lane_ids = objectIn(lane, "ids") orelse none;
        var ids = try (objectIn(main, "ids") orelse none).clone(self.arena);
        for (lane_ids.keys(), lane_ids.values()) |key, value| {
            // Ids the sides gave differently are one already (`findClashes`);
            // what is left is a member one side deleted, which stays deleted.
            if (three(base_ids.get(key), value, ids.get(key)) != .take_lane) continue;
            try ids.put(self.arena, key, value);
            took = true;
        }
        if (ids.count() > 0) try out.put(self.arena, "ids", .{ .object = ids });

        const base_overrides = objectIn(base, "overrides") orelse none;
        const lane_overrides = objectIn(lane, "overrides") orelse none;
        const main_overrides = objectIn(main, "overrides") orelse none;
        var overrides = try main_overrides.clone(self.arena);
        for (try self.keysOf(base_overrides, lane_overrides)) |key| {
            // A conflict in a member names the member: it has an id of its own.
            const member = idOf(ids.get(key) orelse .null) orelse id;
            var merged = try (objectIn(main_overrides, key) orelse none).clone(self.arena);
            if (!try self.partsOf(member, &merged, objectIn(base_overrides, key) orelse none, objectIn(lane_overrides, key) orelse none, objectIn(main_overrides, key) orelse none)) continue;
            took = true;
            if (objectIn(merged, "components")) |components| if (components.count() == 0) {
                _ = merged.orderedRemove("components");
            };
            try self.set(&overrides, key, if (merged.count() > 0) .{ .object = merged } else null);
        }
        if (overrides.count() > 0) try out.put(self.arena, "overrides", .{ .object = overrides }) else _ = out.orderedRemove("overrides");
        return took;
    }

    /// Whether the lane's value of one name, parent or field is taken.
    fn leaf(self: *Merger, id: Entity, part: []const u8, component_name: []const u8, field: []const u8, words: []const u8, base: ?Value, lane: ?Value, main: ?Value) Oom!bool {
        return switch (three(base, lane, main)) {
            .keep => false,
            .take_lane => true,
            .conflict => try self.conflict(id, part, component_name, field, try self.spelled(base), try self.spelled(lane), try self.spelled(main), words) == .lane,
        };
    }

    /// A sibling list merged: the side that changed it, or, when both did, the
    /// main copy's order with what the lane listed and it does not.
    fn listOf(self: *Merger, base: ?Value, lane: ?Value, main: ?Value) Oom!?Value {
        switch (three(base, lane, main)) {
            .keep => return main,
            .take_lane => return lane,
            .conflict => {},
        }
        const ours = main orelse return lane;
        const theirs = lane orelse return main;
        if (ours != .array or theirs != .array) return main;
        var list = std.json.Array.init(self.arena);
        for (ours.array.items) |item| try list.append(item);
        for (theirs.array.items) |item| {
            for (list.items) |have| {
                if (equal(have, item)) break;
            } else try list.append(item);
        }
        return .{ .array = list };
    }

    fn set(self: *Merger, object: *ObjectMap, key: []const u8, value: ?Value) Oom!void {
        if (value) |given| try object.put(self.arena, key, given) else _ = object.orderedRemove(key);
    }

    fn keysOf(self: *Merger, a: ObjectMap, b: ObjectMap) Oom![]const []const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        try keys.appendSlice(self.arena, a.keys());
        for (b.keys()) |key| if (!a.contains(key)) try keys.append(self.arena, key);
        return keys.items;
    }

    fn changed(self: *Merger, id: Entity, entry: ObjectMap, change: scene_merge.EntityChange.Kind) Oom!void {
        try self.changes.append(self.arena, .{ .id = self.laneId(id), .name = nameOf(entry), .change = change });
    }

    /// The id an entity has in the lane's file.
    fn laneId(self: *const Merger, id: Entity) Entity {
        for (self.renumbered.items) |one| if (one.to == id) return one.from;
        return id;
    }

    fn conflict(self: *Merger, id: Entity, part: []const u8, component_name: []const u8, field: []const u8, base: ?[]const u8, lane: ?[]const u8, main: ?[]const u8, what: []const u8) Oom!?scene_merge.Side {
        const item = try std.fmt.allocPrint(self.arena, "{s}#{d}{s}", .{ self.options.path, id, part });
        const chosen = self.options.choices.of(item);
        const entry = self.main.entries.get(id) orelse self.lane.entries.get(id);
        try self.conflicts.append(self.arena, .{
            .item = item,
            .path = self.options.path,
            .entity = id,
            .name = if (entry) |found| nameOf(found) else "",
            .component = component_name,
            .field = field,
            .base = base,
            .lane = lane,
            .main = main,
            .what = what,
            .chosen = chosen,
        });
        return chosen;
    }

    fn spelled(self: *Merger, value: ?Value) Oom!?[]const u8 {
        return try Stringify.valueAlloc(self.arena, value orelse return null, .{});
    }

    // ─── Renumbering ─────────────────────────────────────────────────────

    fn remapDocument(self: *Merger, root: *ObjectMap, mapping: *const Mapping) Oom!void {
        if (root.getPtr("roots")) |list| try self.remapList(list, mapping);
        for (root.getPtr("entities").?.array.items) |*item| {
            const entry = &item.object;
            if (entry.getPtr("id")) |value| try self.remapId(value, mapping);
            try self.remapParts(entry, mapping);
            const prefab = entry.getPtr("prefab") orelse continue;
            if (prefab.object.getPtr("ids")) |ids| if (ids.* == .object) {
                for (ids.object.values()) |*value| try self.remapId(value, mapping);
            };
            if (prefab.object.getPtr("overrides")) |overrides| if (overrides.* == .object) {
                for (overrides.object.values()) |*value| if (value.* == .object) try self.remapParts(&value.object, mapping);
            };
        }
    }

    fn remapParts(self: *Merger, entry: *ObjectMap, mapping: *const Mapping) Oom!void {
        if (entry.getPtr("parent")) |value| try self.remapId(value, mapping);
        if (entry.getPtr("children")) |list| try self.remapList(list, mapping);
        const components = entry.getPtr("components") orelse return;
        if (components.* != .object) return;
        for (components.object.keys(), components.object.values()) |name, *value| {
            if (value.* == .object) try self.remapComponent(name, &value.object, mapping);
        }
    }

    /// The entity fields of one component: its own, its row tables' and a
    /// script's parameters.
    fn remapComponent(self: *Merger, name: []const u8, object: *ObjectMap, mapping: *const Mapping) Oom!void {
        const meta = self.registry.getMetaByName(name) orelse return;
        var extra: ?[]const FieldDescriptor = null;
        for (object.keys(), object.values()) |key, *value| {
            if (meta.field(key)) |descriptor| {
                if (descriptor.field_type == .entity) try self.remapId(value, mapping);
            } else if (meta.rowTable(key)) |table| {
                if (value.* != .array) continue;
                for (value.array.items) |*row| {
                    if (row.* != .object) continue;
                    for (row.object.keys(), row.object.values()) |cell, *cell_value| {
                        for (table.fields) |*descriptor| {
                            if (descriptor.field_type == .entity and std.mem.eql(u8, descriptor.name, cell)) try self.remapId(cell_value, mapping);
                        }
                    }
                }
            } else {
                if (extra == null) extra = try self.parametersOf(meta, object.*);
                for (extra.?) |*descriptor| {
                    if (descriptor.field_type == .entity and std.mem.eql(u8, descriptor.name, key)) try self.remapId(value, mapping);
                }
            }
        }
    }

    /// The parameters this component's script declares (its path is among the
    /// component's own fields; an override that leaves it out has none).
    fn parametersOf(self: *Merger, meta: *const component_meta.ComponentMeta, object: ObjectMap) Oom![]const FieldDescriptor {
        const defaults = meta.default_bytes orelse return &.{};
        var own: ObjectMap = .empty;
        for (object.keys(), object.values()) |key, value| if (meta.field(key) != null) try own.put(self.arena, key, value);
        const text = try Stringify.valueAlloc(self.arena, Value{ .object = own }, .{});
        const bytes = try self.arena.alignedAlloc(u8, .@"16", meta.size);
        @memcpy(bytes, defaults[0..meta.size]);
        var diag: serialization.Diag = .{};
        serialization.applyComponentJsonText(self.arena, meta, bytes.ptr, text, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        return self.registry.extraFields(meta, bytes.ptr);
    }

    fn remapList(self: *Merger, list: *Value, mapping: *const Mapping) Oom!void {
        if (list.* != .array) return;
        for (list.array.items) |*item| try self.remapId(item, mapping);
    }

    fn remapId(self: *Merger, value: *Value, mapping: *const Mapping) Oom!void {
        const to = mapping.get(idOf(value.*) orelse return) orelse return;
        value.* = .{ .number_string = try std.fmt.allocPrint(self.arena, "{d}", .{to}) };
    }
};

// ─── Values ──────────────────────────────────────────────────────────────

fn idOf(value: Value) ?Entity {
    return switch (value) {
        .number_string => |text| std.fmt.parseInt(Entity, text, 10) catch null,
        .integer => |raw| std.math.cast(Entity, raw),
        else => null,
    };
}

fn objectIn(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn nameOf(entry: ObjectMap) []const u8 {
    const value = entry.get("name") orelse return "";
    return if (value == .string) value.string else "";
}

fn isMember(entry: ObjectMap, id: Entity) bool {
    const ids = objectIn(objectIn(entry, "prefab") orelse return false, "ids") orelse return false;
    for (ids.values()) |value| if (idOf(value) == id) return true;
    return false;
}

/// Both are instances of one prefab, or neither is an instance.
fn sameSource(a: ?ObjectMap, b: ?ObjectMap) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return equal(left.get("source"), right.get("source"));
}

/// The same value, whatever order an object's keys are in.
fn equal(a: ?Value, b: ?Value) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    switch (left) {
        .null => return true,
        .bool => |value| return value == right.bool,
        .integer => |value| return value == right.integer,
        .float => |value| return value == right.float,
        .number_string => |text| {
            if (std.mem.eql(u8, text, right.number_string)) return true;
            const x = std.fmt.parseFloat(f64, text) catch return false;
            const y = std.fmt.parseFloat(f64, right.number_string) catch return false;
            return x == y;
        },
        .string => |text| return std.mem.eql(u8, text, right.string),
        .array => |list| {
            if (list.items.len != right.array.items.len) return false;
            for (list.items, right.array.items) |x, y| if (!equal(x, y)) return false;
            return true;
        },
        .object => |object| {
            if (object.count() != right.object.count()) return false;
            for (object.keys(), object.values()) |key, value| if (!equal(value, right.object.get(key))) return false;
            return true;
        },
    }
}

// ─── Writing ─────────────────────────────────────────────────────────────

/// The document as the engine's writer lays a scene out: two spaces a level,
/// a list of numbers and an instance's `ids` on one line.
fn documentText(arena: Allocator, root: ObjectMap) Oom![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeValue(&out.writer, .{ .object = root }, "", 0) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

fn writeValue(writer: *std.Io.Writer, value: Value, key: []const u8, depth: usize) std.Io.Writer.Error!void {
    switch (value) {
        .object => |object| {
            // An instance with nothing but its source is written as that.
            if (std.mem.eql(u8, key, "prefab") and object.count() == 1 and object.contains("source")) return writeValue(writer, object.get("source").?, "", depth);
            if (object.count() == 0) return writer.writeAll("{}");
            const inline_ids = std.mem.eql(u8, key, "ids");
            try writer.writeByte('{');
            for (object.keys(), object.values(), 0..) |name, child, index| {
                if (index > 0) try writer.writeAll(if (inline_ids) ", " else ",");
                if (!inline_ids) try newLine(writer, depth + 1);
                try Stringify.value(name, .{}, writer);
                try writer.writeAll(": ");
                try writeValue(writer, child, name, depth + 1);
            }
            if (!inline_ids) try newLine(writer, depth);
            try writer.writeByte('}');
        },
        .array => |list| {
            if (list.items.len == 0) return writer.writeAll("[]");
            const numbers = for (list.items) |item| {
                if (item != .number_string and item != .integer and item != .float) break false;
            } else true;
            try writer.writeByte('[');
            for (list.items, 0..) |item, index| {
                if (index > 0) try writer.writeAll(if (numbers) ", " else ",");
                if (!numbers) try newLine(writer, depth + 1);
                try writeValue(writer, item, "", depth + 1);
            }
            if (!numbers) try newLine(writer, depth);
            try writer.writeByte(']');
        },
        .number_string => |text| try writer.writeAll(text),
        else => try Stringify.value(value, .{}, writer),
    }
}

fn newLine(writer: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    try writer.writeByte('\n');
    for (0..depth) |_| try writer.writeAll("  ");
}

test {
    _ = @import("instance_merge_tests.zig");
}
