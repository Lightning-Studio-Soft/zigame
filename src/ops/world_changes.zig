//! **What one console line changed**, component by component.
//!
//! A Lua line or an op typed into the console can touch anything, and the
//! engine has no per-write hook to hear about it. So the world is read before
//! the line runs and compared after: every entity's components as the scene
//! serializer writes them, then, for each component that differs, the FIELDS
//! that differ — the same partial update `set_component` takes. That is exactly
//! what `Session.play_changes` records for the drawer, which is what lets a
//! write typed into the console while the game plays come back on the Keep card
//! at Stop "like any other play-mode edit".
//!
//! It costs two passes over the world per line — a person's Enter, never a
//! frame — and nothing when nothing is typed.
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const serialization = @import("../scene/serialization.zig");

const Entity = @import("../ecs/sparse_set.zig").Entity;
const Allocator = std.mem.Allocator;

/// What happened to one component (or one entity).
pub const Kind = enum {
    /// Some fields changed, or the component was added: `fields_json` is the
    /// partial update that reproduces it.
    set,
    /// The component was taken off.
    remove,
    /// The entity is new: made by the line.
    spawned,
    /// The entity is gone.
    destroyed,
};

pub const Change = struct {
    entity: Entity,
    kind: Kind,
    /// The component's registered name ("" for `spawned` / `destroyed`).
    component: []const u8,
    /// `{"position":[0,5,2]}` for a `set`; "" otherwise.
    fields_json: []const u8,
};

/// A list of changes and the arena that owns their strings.
pub const Changes = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Change,

    pub fn deinit(self: *Changes) void {
        self.arena.deinit();
    }
};

/// One entity as it was: its name and its components, serialized.
const Before = struct {
    name: []const u8,
    json: []const u8,
};

/// Every entity's components, serialized, as they were before the line.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.AutoHashMapUnmanaged(Entity, Before) = .empty,

    pub fn take(allocator: Allocator, world: *const World, registry: *const ComponentRegistry) error{OutOfMemory}!Snapshot {
        var snapshot: Snapshot = .{ .arena = .init(allocator) };
        errdefer snapshot.arena.deinit();
        const arena = snapshot.arena.allocator();
        var iterator = world.entityIterator();
        while (iterator.next()) |entity| {
            const json = try serialization.entityComponentsToJson(arena, world, registry, entity);
            const name = try arena.dupe(u8, world.getName(entity) orelse "");
            try snapshot.entries.put(arena, entity, .{ .name = name, .json = json });
        }
        return snapshot;
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }

    /// What differs between this snapshot and `world` now.
    pub fn diff(self: *const Snapshot, allocator: Allocator, world: *const World, registry: *const ComponentRegistry) error{OutOfMemory}!Changes {
        var changes: Changes = .{ .arena = .init(allocator), .items = &.{} };
        errdefer changes.arena.deinit();
        const arena = changes.arena.allocator();
        var list: std.ArrayList(Change) = .empty;

        var seen: std.AutoHashMapUnmanaged(Entity, void) = .empty;
        var iterator = world.entityIterator();
        while (iterator.next()) |entity| {
            const now = try serialization.entityComponentsToJson(arena, world, registry, entity);
            const before = self.entries.get(entity) orelse {
                try list.append(arena, .{ .entity = entity, .kind = .spawned, .component = "", .fields_json = "" });
                continue;
            };
            // ⚠ **An id the World handed out again is another entity.** Ids are
            // recycled, so `destroy(X); spawn("Y")` in one line gives Y the id
            // X had: compared by id alone, a destroy and a spawn read as an
            // edit of X — or, both having no components, as nothing at all.
            // The name is what tells them apart.
            if (!std.mem.eql(u8, before.name, world.getName(entity) orelse "")) {
                try list.append(arena, .{ .entity = entity, .kind = .destroyed, .component = "", .fields_json = "" });
                try list.append(arena, .{ .entity = entity, .kind = .spawned, .component = "", .fields_json = "" });
                try seen.put(arena, entity, {});
                continue;
            }
            try seen.put(arena, entity, {});
            if (std.mem.eql(u8, before.json, now)) continue;
            try diffComponents(arena, &list, entity, before.json, now);
        }
        var previous = self.entries.iterator();
        while (previous.next()) |entry| {
            if (seen.contains(entry.key_ptr.*)) continue;
            try list.append(arena, .{ .entity = entry.key_ptr.*, .kind = .destroyed, .component = "", .fields_json = "" });
        }
        // Entity order, so the play-change list and a test read the same way
        // every run (the map's order is not an order).
        std.mem.sort(Change, list.items, {}, lessThan);
        changes.items = list.items;
        return changes;
    }
};

fn lessThan(_: void, left: Change, right: Change) bool {
    if (left.entity != right.entity) return left.entity < right.entity;
    return std.mem.order(u8, left.component, right.component) == .lt;
}

/// One entity's components before and after, as `{"Name":{…}, …}` objects.
fn diffComponents(arena: Allocator, list: *std.ArrayList(Change), entity: Entity, before_json: []const u8, now_json: []const u8) error{OutOfMemory}!void {
    const before = parseObject(arena, before_json) orelse return;
    const now = parseObject(arena, now_json) orelse return;
    var components = now.iterator();
    while (components.next()) |entry| {
        const name = entry.key_ptr.*;
        const fields = entry.value_ptr.*;
        const old = before.get(name) orelse {
            // Added: the whole component is the update that puts it back.
            try list.append(arena, .{ .entity = entity, .kind = .set, .component = name, .fields_json = try stringify(arena, fields) });
            continue;
        };
        const partial = try changedFields(arena, old, fields) orelse continue;
        try list.append(arena, .{ .entity = entity, .kind = .set, .component = name, .fields_json = partial });
    }
    var old_components = before.iterator();
    while (old_components.next()) |entry| {
        if (now.contains(entry.key_ptr.*)) continue;
        try list.append(arena, .{ .entity = entity, .kind = .remove, .component = entry.key_ptr.*, .fields_json = "" });
    }
}

/// `{"field": value, …}` holding only the fields of `now` that differ from
/// `before`; null when none does.
fn changedFields(arena: Allocator, before: std.json.Value, now: std.json.Value) error{OutOfMemory}!?[]const u8 {
    if (before != .object or now != .object) {
        const same = std.mem.eql(u8, try stringify(arena, before), try stringify(arena, now));
        return if (same) null else try stringify(arena, now);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    var any = false;
    json.beginObject() catch return error.OutOfMemory;
    var fields = now.object.iterator();
    while (fields.next()) |entry| {
        const old = before.object.get(entry.key_ptr.*);
        if (old) |value| {
            if (std.mem.eql(u8, try stringify(arena, value), try stringify(arena, entry.value_ptr.*))) continue;
        }
        json.objectField(entry.key_ptr.*) catch return error.OutOfMemory;
        json.write(entry.value_ptr.*) catch return error.OutOfMemory;
        any = true;
    }
    json.endObject() catch return error.OutOfMemory;
    return if (any) out.written() else null;
}

fn parseObject(arena: Allocator, text: []const u8) ?std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return null;
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn stringify(arena: Allocator, value: std.json.Value) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch error.OutOfMemory;
}

test {
    _ = @import("world_changes_tests.zig");
}
