//! **Many entities in one call** (docs/PROJECT_FORMAT.md → "Many entities in one call"):
//! `get_entities` reads many entities with their components' fields, `edit_entities`
//! applies a list of edits all or nothing. An agent that looped over `get_entity` and
//! `set_component` paid one round trip, one chat card and one answer per entity, and one
//! more turn of the checkpoint reminder per edit.
//!
//! An edit list is checked whole before any row applies: a dry run walks the rows over a
//! view of the world (what each row would leave: components on scratch copies, entities
//! a row above destroyed, children a row above added), so a bad row is named and the
//! world is untouched. Then the rows apply in order through the very helpers the single
//! ops use (`entity_ops.setComponentValue`, `removeComponentIn`, `renameIn`, `destroyIn`,
//! `spawnParsed`): a batch leaves the same scene and digest as the same rows called one
//! by one. Through the agent's door, while the game plays, the rows that edit an entity
//! that was there at Play reach the snapshot Stop restores too, in one rewrite of it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const serialization = @import("../scene/serialization.zig");
const entity_ops = @import("entity_ops.zig");
const json_depth = @import("../util/json_depth.zig");
const spawner_ops = @import("spawner_ops.zig");
const spawner_mod = @import("../components/spawner.zig");
const entity_select = @import("entity_select.zig");

const World = world_mod.World;
const ComponentMeta = component_meta.ComponentMeta;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Session = ops_mod.Session;
const log = @import("../util/log.zig").scoped(.ops);

const component_alignment = std.mem.Alignment.fromByteUnits(component_meta.max_component_alignment);

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── Reading many ────────────────────────────────────────────────────

/// The `getEntities` op: `Session.ops()` calls it through the vtable.
pub fn opGetEntities(ctx: *anyopaque, allocator: Allocator, request: api.GetEntitiesRequest) api.Error!api.EntitiesRead {
    const self = from(ctx);
    const arena_state = try allocator.create(std.heap.ArenaAllocator);
    arena_state.* = .init(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();

    if (request.entities.len > api.max_read_entities or request.components.len > api.max_read_components) {
        log.err("get_entities: {d} ids and {d} component names; at most {d} and {d} a call", .{ request.entities.len, request.components.len, api.max_read_entities, api.max_read_components });
        return error.InvalidField;
    }

    // The components to answer: every one the entity holds, or these, each
    // once (a name asked twice would write its key twice).
    var only: std.ArrayList(*const ComponentMeta) = .empty;
    for (request.components) |name| {
        const meta = self.registry.getMetaByName(name) orelse {
            log.err("get_entities: unknown component: {s}", .{name});
            return error.InvalidComponent;
        };
        if (std.mem.indexOfScalar(*const ComponentMeta, only.items, meta) == null) try only.append(arena, meta);
    }
    const holding: ?*const ComponentMeta = if (request.component.len == 0) null else self.registry.getMetaByName(request.component) orelse {
        log.err("get_entities: unknown component: {s}", .{request.component});
        return error.InvalidComponent;
    };

    // Which entities match, each once, in the order they are answered.
    var matched: std.ArrayList(Entity) = .empty;
    var missing: std.ArrayList(Entity) = .empty;
    if (request.select) |selector| {
        // By what they are: the matches, narrowed as ever.
        var why: api.SelectorWhy = .{};
        const found = entity_select.matches(self, arena, selector, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return .{ .arena = arena_state, .total = self.world.entityCount(), .refused = try arena.dupe(u8, why.text()) },
        };
        for (found) |entity| {
            if (request.entities.len > 0 and std.mem.indexOfScalar(Entity, request.entities, entity) == null) continue;
            if (wanted(self, entity, request.filter, holding)) try matched.append(arena, entity);
        }
    } else if (request.entities.len > 0) {
        var seen: std.AutoHashMapUnmanaged(Entity, void) = .empty;
        for (request.entities) |entity| {
            if ((try seen.getOrPut(arena, entity)).found_existing) continue;
            if (!self.world.isAlive(entity)) {
                try missing.append(arena, entity);
                continue;
            }
            if (wanted(self, entity, request.filter, holding)) try matched.append(arena, entity);
        }
    } else {
        var entities = self.world.entityIterator();
        while (entities.next()) |entity| {
            if (wanted(self, entity, request.filter, holding)) try matched.append(arena, entity);
        }
    }

    // Only the page is written: from `offset`, until the rows pass `budget`.
    const first = @min(request.offset, matched.items.len);
    var rows: std.ArrayList(api.EntityFields) = .empty;
    var written: usize = 0;
    for (matched.items[first..]) |entity| {
        if (request.budget > 0 and rows.items.len > 0 and written >= request.budget) break;
        const row = try readOne(self, arena, entity, only.items, request.all_fields);
        written += row.name.len + row.components_json.len;
        try rows.append(arena, row);
    }
    return .{
        .arena = arena_state,
        .total = self.world.entityCount(),
        .matched = matched.items.len,
        .offset = first,
        .rows = rows.items,
        .missing = missing.items,
        // Every match, not only the page: what is not the same in all.
        .differs = if (request.select != null) try entity_select.differing(self, arena, matched.items) else &.{},
    };
}

/// Whether `entity` passes `filter` (part of its name, any case) and holds `holding`.
fn wanted(self: *Session, entity: Entity, filter: []const u8, holding: ?*const ComponentMeta) bool {
    if (filter.len > 0 and std.ascii.findIgnoreCase(self.world.getName(entity) orelse "", filter) == null) return false;
    if (holding) |meta| {
        if (!self.world.hasComponentByMeta(entity, meta)) return false;
    }
    return true;
}

/// One entity's row: its components (`only`, or every one it holds) as one
/// minified object.
fn readOne(self: *Session, arena: Allocator, entity: Entity, only: []const *const ComponentMeta, all_fields: bool) api.Error!api.EntityFields {
    var document: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &document.writer };
    writeComponents(self, &json, entity, only, all_fields) catch return error.OutOfMemory;
    return .{
        .id = entity,
        .name = try arena.dupe(u8, self.world.getName(entity) orelse ""),
        .parent = self.world.getParent(entity),
        .components_json = document.written(),
    };
}

fn writeComponents(self: *Session, json: *std.json.Stringify, entity: Entity, only: []const *const ComponentMeta, all_fields: bool) std.json.Stringify.Error!void {
    try json.beginObject();
    if (only.len > 0) {
        for (only) |meta| try writeComponent(self, json, entity, meta, all_fields);
    } else {
        for (self.registry.allMetas()) |*meta| try writeComponent(self, json, entity, meta, all_fields);
    }
    try json.endObject();
}

/// One component the entity holds, every field or only those off the
/// component's default (`all_fields`); nothing when it does not hold it.
fn writeComponent(self: *Session, json: *std.json.Stringify, entity: Entity, meta: *const ComponentMeta, all_fields: bool) std.json.Stringify.Error!void {
    const ptr = self.world.getComponentByMeta(entity, meta) orelse return;
    try json.objectField(meta.name);
    try writeFields(self, json, meta, ptr, all_fields);
}

/// A component's fields as one object, every one or only those off its default.
pub fn writeFields(self: *Session, json: *std.json.Stringify, meta: *const ComponentMeta, ptr: [*]const u8, all_fields: bool) std.json.Stringify.Error!void {
    const extra = self.registry.extraFields(meta, ptr);
    if (all_fields or meta.default_bytes == null) return serialization.writeComponentWith(json, meta, ptr, extra);
    const defaults = meta.default_bytes.?.ptr;
    try json.beginObject();
    for (meta.fields) |*descriptor| {
        if (serialization.atDefault(descriptor, ptr, defaults)) continue;
        try json.objectField(descriptor.name);
        try serialization.writeField(json, descriptor, ptr);
    }
    for (meta.rows) |*table| {
        if (field_access.rowCount(ptr, table) == 0) continue;
        try json.objectField(table.name);
        try serialization.writeRows(json, table, ptr);
    }
    // A script's own fields have no default in the metadata: every one.
    for (extra) |*descriptor| {
        try json.objectField(descriptor.name);
        try serialization.writeField(json, descriptor, ptr);
    }
    try json.endObject();
}

// ─── Changing many ───────────────────────────────────────────────────

/// What one row does, once read and checked.
const Row = struct {
    kind: Kind,
    entity: Entity = 0,
    meta: ?*const ComponentMeta = null,
    /// `set_component`'s fields, `spawn`'s components (an object either way).
    value: Value = .null,
    /// `remove_component`'s component, `rename`'s and `spawn`'s name.
    text: []const u8 = "",
    parent: ?Entity = null,
    /// The index of the row as written that made it (a selector's row makes
    /// one for every match).
    item: usize = 0,

    const Kind = enum { set_component, remove_component, rename, destroy, spawn };
};

/// The keys a row of each kind may hold, `do` aside: any other is refused,
/// so a typo is not dropped.
fn allowedKeys(kind: Row.Kind) []const []const u8 {
    return switch (kind) {
        .set_component => &.{ "entity", "component", "fields" },
        .remove_component => &.{ "entity", "component" },
        .rename => &.{ "entity", "name" },
        .destroy => &.{"entity"},
        .spawn => &.{ "name", "components", "parent" },
    };
}

/// A component as the rows above would leave it.
const Pending = struct {
    present: bool,
    bytes: []align(component_meta.max_component_alignment) u8 = &.{},
};

const PendingKey = struct { entity: Entity, type_id: u64 };

/// **The world as the rows checked so far would leave it**, never touching it.
const View = struct {
    session: *Session,
    arena: Allocator,
    destroyed: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    pending: std.AutoHashMapUnmanaged(PendingKey, Pending) = .empty,
    added_children: std.AutoHashMapUnmanaged(Entity, u32) = .empty,

    fn alive(self: *const View, entity: Entity) bool {
        return self.session.world.isAlive(entity) and !self.destroyed.contains(entity);
    }

    /// The entity and everything under it are gone for the rows below.
    fn destroyTree(self: *View, entity: Entity) error{OutOfMemory}!void {
        try self.destroyed.put(self.arena, entity, {});
        for (self.session.world.getChildren(entity) orelse &.{}) |child| {
            if (!self.destroyed.contains(child)) try self.destroyTree(child);
        }
    }

    fn childCount(self: *const View, parent: Entity) usize {
        var count: usize = self.added_children.get(parent) orelse 0;
        for (self.session.world.getChildren(parent) orelse &.{}) |child| {
            if (!self.destroyed.contains(child)) count += 1;
        }
        return count;
    }

    fn holds(self: *const View, entity: Entity, meta: *const ComponentMeta) bool {
        if (self.pending.get(.{ .entity = entity, .type_id = meta.type_id })) |slot| return slot.present;
        return self.session.world.hasComponentByMeta(entity, meta);
    }

    /// A scratch copy of the component as the rows above leave it, or of its
    /// defaults when it is not there (what `ensureComponentByMeta` adds).
    fn scratch(self: *View, entity: ?Entity, meta: *const ComponentMeta) error{OutOfMemory}![]align(component_meta.max_component_alignment) u8 {
        const copy = try self.arena.alignedAlloc(u8, component_alignment, @max(meta.size, 1));
        if (meta.default_bytes) |defaults| @memcpy(copy[0..meta.size], defaults[0..meta.size]) else @memset(copy, 0);
        const owner = entity orelse return copy;
        if (self.pending.get(.{ .entity = owner, .type_id = meta.type_id })) |slot| {
            if (slot.present) @memcpy(copy[0..meta.size], slot.bytes[0..meta.size]);
        } else if (self.session.world.getComponentByMeta(owner, meta)) |bytes| {
            @memcpy(copy[0..meta.size], bytes[0..meta.size]);
        }
        return copy;
    }
};

/// Counts for the answer, gathered while checking.
const Tally = struct {
    fields_set: usize = 0,
    components_added: usize = 0,
    components_removed: usize = 0,
    renamed: usize = 0,
    destroyed: usize = 0,
    entities: std.AutoHashMapUnmanaged(Entity, void) = .empty,
};

/// The `editEntities` op through `Session.ops()`: the person's door (a `/`
/// command, the CLI). While the game plays the rows stay the running game's,
/// like the person's own single edits.
pub fn opEditEntities(ctx: *anyopaque, allocator: Allocator, request: api.EditEntitiesRequest) api.Error!api.EditedEntities {
    return edit(from(ctx), allocator, request, .person);
}

/// The `editEntities` op as the agent calls it (`Session.agentOps()`): while
/// the game plays, the rows that edit an entity that was there at Play also
/// reach the world Stop restores, as the agent's single edits do.
pub fn opAgentEditEntities(ctx: *anyopaque, allocator: Allocator, request: api.EditEntitiesRequest) api.Error!api.EditedEntities {
    return edit(from(ctx), allocator, request, .agent);
}

const Door = enum { person, agent };

fn edit(self: *Session, allocator: Allocator, request: api.EditEntitiesRequest, door: Door) api.Error!api.EditedEntities {
    const arena_state = try allocator.create(std.heap.ArenaAllocator);
    arena_state.* = .init(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    var result: api.EditedEntities = .{ .arena = arena_state };

    // A row is a few levels deep; a text deeper than the engine's own JSON ever
    // goes is refused before it is parsed (`util/json_depth.zig`).
    if (json_depth.exceeds(request.edits_json, json_depth.max_depth)) {
        result.refused = try std.fmt.allocPrint(arena, "edits nest arrays and objects deeper than {d} levels; nothing changed", .{json_depth.max_depth});
        return result;
    }
    const document = std.json.parseFromSliceLeaky(Value, arena, request.edits_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "edits are not valid JSON ({s})", .{@errorName(err)});
            return result;
        },
    };
    const items = switch (document) {
        .array => |array| array.items,
        else => {
            result.refused = "edits must be a JSON array of rows";
            return result;
        },
    };
    if (items.len > api.max_edit_rows) {
        result.refused = try std.fmt.allocPrint(arena, "{d} rows: at most {d} a call", .{ items.len, api.max_edit_rows });
        return result;
    }

    // Every row read and checked against the view before any applies; a row
    // with a selector is checked once for every entity it matches.
    var rows: std.ArrayList(Row) = .empty;
    var view: View = .{ .session = self, .arena = arena };
    var tally: Tally = .{};
    var said: Said = .{};
    for (items, 0..) |item, index| {
        said = .{};
        const before = rows.items.len;
        expand(self, &view, &tally, item, &rows, &said) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => {
                result.refused = try std.fmt.allocPrint(arena, "edits[{d}]: {s}; nothing changed", .{ index, said.message() });
                return result;
            },
        };
        for (rows.items[before..]) |*made| made.item = index;
    }

    // Then every row, in order, through the single ops' own helpers. What
    // this op keeps of them is sized first, so only the world's own growth
    // is left to fail.
    var spawn_rows: usize = 0;
    for (rows.items) |row| spawn_rows += @intFromBool(row.kind == .spawn);
    var spawned = try std.ArrayList(Entity).initCapacity(arena, spawn_rows);
    for (rows.items) |row| {
        switch (row.kind) {
            .set_component => try entity_ops.setComponentValue(self, &self.world, row.entity, row.meta.?, row.value),
            .remove_component => try entity_ops.removeComponentIn(self, &self.world, row.entity, row.text),
            .rename => try entity_ops.renameIn(self, row.entity, row.text),
            .destroy => try entity_ops.destroyIn(self, row.entity),
            .spawn => spawned.appendAssumeCapacity(try entity_ops.spawnParsed(self, row.text, row.value.object, row.parent)),
        }
    }
    if (door == .agent) result.note = editSnapshot(self, arena, rows.items);

    // The rows as written: a selector's row is one.
    result.rows = items.len;
    result.fields_set = tally.fields_set;
    result.components_added = tally.components_added;
    result.components_removed = tally.components_removed;
    result.renamed = tally.renamed;
    result.destroyed = tally.destroyed;
    result.entities = tally.entities.count();
    result.spawned = spawned.items;
    log.info("edit_entities: {d} rows applied ({d} edits)", .{ items.len, rows.items.len });
    return result;
}

/// One row as written: checked as it is, or, with a selector (`where`,
/// `prefab`, `spawner`, `has`, `entity_select.zig`), once for every entity
/// it matches, each as if the row had named it.
fn expand(self: *Session, view: *View, tally: *Tally, item: Value, rows: *std.ArrayList(Row), said: *Said) CheckError!void {
    const object = switch (item) {
        .object => |object| object,
        else => return rows.append(view.arena, try check(self, view, tally, item, said)),
    };
    var why: api.SelectorWhy = .{};
    const found = api.parseSelector(object, &why) catch return refuse(said, "{s}", .{why.text()});
    const selector = found orelse return rows.append(view.arena, try check(self, view, tally, item, said));
    if (object.get("entity") != null) return refuse(said, "a row names entity or a selector (where, prefab, spawner, has), not both", .{});
    if (object.get("do")) |named| {
        if (named == .string and std.mem.eql(u8, named.string, "spawn")) return refuse(said, "a spawn row makes one entity: it takes no selector", .{});
    }
    const matched = entity_select.matches(self, view.arena, selector, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return refuse(said, "{s}", .{why.text()}),
    };
    // The row without its selector, naming each match in turn.
    var one: std.json.ObjectMap = .empty;
    var keys = object.iterator();
    while (keys.next()) |entry| {
        if (!api.isSelectorKey(entry.key_ptr.*)) try one.put(view.arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    var any = false;
    for (matched) |entity| {
        // A row above destroyed it: the selector no longer means it.
        if (!view.alive(entity)) continue;
        try one.put(view.arena, "entity", .{ .integer = entity });
        try rows.append(view.arena, try check(self, view, tally, .{ .object = one }, said));
        any = true;
    }
    if (!any) return refuse(said, "every entity the selector matches was destroyed by a row above", .{});
}
const CheckError = error{ OutOfMemory, Refused };

/// Read one row and check it against the view, which it then updates as the
/// row would leave the world. A refusal's words are in `said`.
fn check(self: *Session, view: *View, tally: *Tally, item: Value, said: *Said) CheckError!Row {
    const object = switch (item) {
        .object => |object| object,
        else => return refuse(said, "a row is an object such as {{\"entity\": 3, \"component\": \"Transform\", \"fields\": {{...}}}}", .{}),
    };
    const kind: Row.Kind = if (object.get("do")) |named| switch (named) {
        .string => |name| std.meta.stringToEnum(Row.Kind, name) orelse
            return refuse(said, "do \"{s}\" is not one of set_component, remove_component, rename, destroy, spawn", .{name}),
        else => return refuse(said, "do must be a string", .{}),
    } else .set_component;
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "do")) continue;
        for (allowedKeys(kind)) |allowed| {
            if (std.mem.eql(u8, allowed, key)) break;
        } else return refuse(said, "\"{s}\" is not a key of a {s} row", .{ key, @tagName(kind) });
    }

    var row: Row = .{ .kind = kind };
    if (kind != .spawn) {
        row.entity = (try entityOf(object, "entity", said)) orelse return refuse(said, "a {s} row needs entity", .{@tagName(kind)});
        if (!view.alive(row.entity)) return refuse(said, "entity {d} is not alive (or a row above destroyed it)", .{row.entity});
    }
    switch (kind) {
        .set_component => {
            const name = (try stringOf(object, "component", said)) orelse return refuse(said, "a set_component row needs component", .{});
            const meta = try metaOf(self, name, said);
            const fields = object.get("fields") orelse return refuse(said, "a set_component row needs fields", .{});
            if (fields != .object) return refuse(said, "fields must be an object", .{});
            const was_there = view.holds(row.entity, meta);
            const copy = try view.scratch(row.entity, meta);
            try apply(self, meta, copy, fields, said);
            try view.pending.put(view.arena, .{ .entity = row.entity, .type_id = meta.type_id }, .{ .present = true, .bytes = copy });
            row.meta = meta;
            row.value = fields;
            tally.fields_set += fields.object.count();
            if (!was_there) tally.components_added += 1;
        },
        .remove_component => {
            const name = (try stringOf(object, "component", said)) orelse return refuse(said, "a remove_component row needs component", .{});
            const meta = try metaOf(self, name, said);
            if (!view.holds(row.entity, meta)) return refuse(said, "entity {d} has no {s} to remove", .{ row.entity, meta.name });
            try view.pending.put(view.arena, .{ .entity = row.entity, .type_id = meta.type_id }, .{ .present = false });
            row.meta = meta;
            row.text = name;
            tally.components_removed += 1;
        },
        .rename => {
            row.text = (try stringOf(object, "name", said)) orelse return refuse(said, "a rename row needs name", .{});
            tally.renamed += 1;
        },
        .destroy => {
            try view.destroyTree(row.entity);
            tally.destroyed += 1;
        },
        .spawn => {
            row.text = (try stringOf(object, "name", said)) orelse return refuse(said, "a spawn row needs name", .{});
            row.value = object.get("components") orelse .{ .object = .{} };
            if (row.value != .object) return refuse(said, "components must be an object of {{\"Component\": {{fields}}}}", .{});
            var components = row.value.object.iterator();
            while (components.next()) |entry| {
                const meta = try metaOf(self, entry.key_ptr.*, said);
                try apply(self, meta, try view.scratch(null, meta), entry.value_ptr.*, said);
            }
            row.parent = try entityOf(object, "parent", said);
            if (row.parent) |parent| {
                if (!view.alive(parent)) return refuse(said, "parent {d} is not alive (or a row above destroyed it)", .{parent});
                if (view.childCount(parent) >= world_mod.Children.max_children) return refuse(said, "parent {d} already has {d} children, the most one holds", .{ parent, world_mod.Children.max_children });
                const entry = try view.added_children.getOrPut(view.arena, parent);
                entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
            }
            return row;
        },
    }
    try tally.entities.put(view.arena, row.entity, {});
    return row;
}

/// Why a row is refused, in words: the answer names the row and says this.
const Said = struct {
    buffer: [320]u8 = undefined,
    len: usize = 0,

    fn message(self: *const Said) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Said, comptime format: []const u8, format_args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // A message longer than the buffer is simply cut.
        writer.print(format, format_args) catch {};
        self.len = writer.buffered().len;
    }
};

fn refuse(said: *Said, comptime format: []const u8, format_args: anytype) error{Refused} {
    said.set(format, format_args);
    return error.Refused;
}

/// Apply `fields` to a scratch copy: what the row would do, or its refusal.
fn apply(self: *Session, meta: *const ComponentMeta, copy: []u8, fields: Value, said: *Said) CheckError!void {
    var diag = serialization.Diag{};
    serialization.applyComponentJsonRegistryDiag(&self.registry, meta, copy.ptr, fields, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (diag.message().len > 0) return refuse(said, "{s}", .{diag.message()});
            return refuse(said, "{s}: {s}", .{ meta.name, @errorName(err) });
        },
    };
    // A Spawner's variation rows name real fields (`set_component` checks the same).
    var reason: spawner_mod.layout.Reason = .{};
    if (spawner_ops.badRows(self, meta, copy.ptr, &reason)) return refuse(said, "{s}", .{reason.text()});
}

fn metaOf(self: *Session, name: []const u8, said: *Said) CheckError!*const ComponentMeta {
    return self.registry.getMetaByName(name) orelse refuse(said, "no component \"{s}\" (get_schema lists them)", .{name});
}

fn stringOf(object: std.json.ObjectMap, key: []const u8, said: *Said) CheckError!?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        .null => null,
        else => refuse(said, "{s} must be a string", .{key}),
    };
}

fn entityOf(object: std.json.ObjectMap, key: []const u8, said: *Said) CheckError!?Entity {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| if (number < 0 or number > std.math.maxInt(Entity)) refuse(said, "{s} {d} is not an entity id", .{ key, number }) else @as(Entity, @intCast(number)),
        .null => null,
        else => refuse(said, "{s} must be an entity id (an integer)", .{key}),
    };
}

/// **The agent's rows reach the scene while the game plays** (`agentOps`):
/// the rows that edit an entity that was there at Play are made again in the
/// snapshot Play took, read once and written once for the whole list. The
/// single ops make the same edit to it one call at a time (`entity_ops`
/// `editSnapshot`); a spawn or a destroy stays the running game's, as theirs do.
///
/// It never fails the call: the running game already has every row, and an
/// error would have the agent send them again (a spawn twice). A row the saved
/// copy cannot take (a `Script` field its saved copy does not declare) is left
/// out of it with a log line, and the rest still reach it. Answers the sentence
/// the doors add after the summary, or "" when every row reached the scene.
fn editSnapshot(self: *Session, arena: Allocator, rows: []const Row) []const u8 {
    if (self.play_state == .stopped) return "";
    var note: std.Io.Writer.Allocating = .init(arena);
    const writer = &note.writer;
    for (rows) |row| if (row.kind == .spawn or row.kind == .destroy) {
        writer.writeAll("The spawn and destroy rows changed the running game only: Stop puts back the scene without them.") catch return out_of_memory_note;
        break;
    };
    const json = self.snapshot orelse return note.written();
    var left_out: std.ArrayList(usize) = .empty;
    var why: []const u8 = "";
    snapshotRows(self, json, rows, arena, &left_out, &why) catch |err| {
        log.warn("edit_entities: the scene Stop restores did not get the rows ({s})", .{@errorName(err)});
        const separator: []const u8 = if (note.written().len > 0) " " else "";
        writer.print("{s}No row reached the scene Stop restores ({s}).", .{ separator, @errorName(err) }) catch return out_of_memory_note;
        return note.written();
    };
    if (left_out.items.len > 0) {
        if (note.written().len > 0) writer.writeByte(' ') catch return out_of_memory_note;
        for (left_out.items, 0..) |index, at| {
            writer.print("{s}edits[{d}]", .{ if (at > 0) ", " else "", index }) catch return out_of_memory_note;
        }
        writer.print(" did not reach the scene Stop restores ({s}).", .{why}) catch return out_of_memory_note;
    }
    return note.written();
}

/// What `editSnapshot` answers when even its sentence would not fit.
const out_of_memory_note = "Some rows may not have reached the scene Stop restores (out of memory).";

/// The rows made again in the snapshot `json`, written back once. A row the
/// saved copy refuses is left out (its index in `left_out`, the first refusal's
/// name in `why`); reading or writing the snapshot failing is the error.
fn snapshotRows(self: *Session, json: []u8, rows: []const Row, arena: Allocator, left_out: *std.ArrayList(usize), why: *[]const u8) api.Error!void {
    var scene_world = World.init(self.allocator);
    defer scene_world.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, &scene_world, &self.registry, json, &diag) catch |err| return Session.mapLoadError(err, &diag);
    var changed = false;
    for (rows) |row| {
        switch (row.kind) {
            .spawn, .destroy => continue,
            else => {},
        }
        if (!scene_world.isAlive(row.entity)) continue;
        const made: api.Error!void = switch (row.kind) {
            .set_component => entity_ops.setComponentValue(self, &scene_world, row.entity, row.meta.?, row.value),
            .remove_component => if (entity_ops.removeComponentIn(self, &scene_world, row.entity, row.text)) {} else |err| switch (err) {
                // Already without it at Play: the scene has what was asked.
                error.NotFound => {},
                else => err,
            },
            .rename => if (scene_world.setName(row.entity, row.text)) {} else |_| error.OutOfMemory,
            .spawn, .destroy => unreachable,
        };
        made catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("edit_entities: edits[{d}] left out of the scene Stop restores ({s})", .{ row.item, @errorName(err) });
                if (left_out.items.len == 0) why.* = @errorName(err);
                // A selector's row is named once, however many entities it reached.
                const named = left_out.items.len > 0 and left_out.items[left_out.items.len - 1] == row.item;
                if (!named) try left_out.append(arena, row.item);
                continue;
            },
        };
        changed = true;
    }
    if (!changed) return;
    const fresh = try serialization.worldToJson(self.allocator, &scene_world, &self.registry);
    self.allocator.free(json);
    self.snapshot = fresh;
}

test {
    _ = @import("entity_batch_ops_tests.zig");
}
