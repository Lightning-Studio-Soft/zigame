//! **The scene's entities**: list, get, spawn, set and remove a
//! component, rename, destroy, reparent and duplicate — and the agent's
//! three edits while the game plays, which also reach the play snapshot
//! (`agentOps`) — plus the scene's game variables. `Session` wires them into
//! its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const scene_ops = @import("scene_ops.zig");
const art_style_ops = @import("art_style_ops.zig");
const environment_ops = @import("environment_ops.zig");
const settings_ops = @import("settings_ops.zig");
const tick_ops = @import("tick_ops.zig");
const script_ops = @import("script_ops.zig");
const pose_ops = @import("pose_ops.zig");
const shape_ops = @import("shape_ops.zig");
const variables_mod = @import("../components/variables.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const prefab_mod = @import("../scene/prefab.zig");
const spawner_ops = @import("spawner_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Free a `listEntities` result.
pub fn freeEntitySummaries(allocator: Allocator, list: []api.EntitySummary) void {
    for (list) |summary| {
        allocator.free(summary.name);
        allocator.free(summary.components);
    }
    allocator.free(list);
}

/// Free a `getEntity` result.
pub fn freeEntityDetail(allocator: Allocator, detail: api.EntityDetail) void {
    allocator.free(detail.name);
    allocator.free(detail.children);
    allocator.free(detail.components_json);
    allocator.free(detail.prefab_json);
    if (detail.scene.len > 0) allocator.free(detail.scene);
}

/// The `listEntities` op: `Session.ops()` calls it through the vtable.
pub fn opListEntities(ctx: *anyopaque, allocator: Allocator) api.Error![]api.EntitySummary {
    const self = from(ctx);
    var list: std.ArrayList(api.EntitySummary) = .empty;
    errdefer {
        for (list.items) |summary| {
            allocator.free(summary.name);
            allocator.free(summary.components);
        }
        list.deinit(allocator);
    }
    var entities = self.world.entityIterator();
    while (entities.next()) |entity| {
        var names: std.ArrayList([]const u8) = .empty;
        errdefer names.deinit(allocator);
        for (self.registry.allMetas()) |*meta| {
            if (self.world.hasComponentByMeta(entity, meta)) try names.append(allocator, meta.name);
        }
        const name = try allocator.dupe(u8, self.world.getName(entity) orelse "");
        errdefer allocator.free(name);
        try list.append(allocator, .{ .id = entity, .name = name, .components = try names.toOwnedSlice(allocator) });
    }
    return list.toOwnedSlice(allocator);
}

/// The `getEntity` op: `Session.ops()` calls it through the vtable.
pub fn opGetEntity(ctx: *anyopaque, allocator: Allocator, entity: Entity) api.Error!api.EntityDetail {
    const self = from(ctx);
    if (!self.world.isAlive(entity)) return error.NotFound;
    const name = try allocator.dupe(u8, self.world.getName(entity) orelse "");
    errdefer allocator.free(name);
    const children = try allocator.dupe(Entity, self.world.getChildren(entity) orelse &.{});
    errdefer allocator.free(children);
    const components_json = try serialization.entityComponentsToJson(allocator, &self.world, &self.registry, entity);
    errdefer allocator.free(components_json);
    // An entity of a prefab instance says so, with what it overrides.
    var prefab_json: []const u8 = "";
    if (try prefab_mod.describe(self.allocator, &self.prefabs, &self.world, entity)) |found| {
        var info = found;
        defer info.deinit(self.allocator);
        prefab_json = try prefab_mod.infoJson(allocator, &info);
    }
    errdefer allocator.free(prefab_json);
    // Several scenes: which file it is in, and its id there.
    const where = try scene_ops.whereIs(self, allocator, entity);
    return .{
        .id = entity,
        .name = name,
        .parent = self.world.getParent(entity),
        .children = children,
        .components_json = components_json,
        .prefab_json = prefab_json,
        .scene = where.scene,
        .file_id = where.file_id,
    };
}

/// The `spawn` op: `Session.ops()` calls it through the vtable.
pub fn opSpawn(ctx: *anyopaque, request: api.SpawnRequest) api.Error!Entity {
    const self = from(ctx);
    if (request.parent) |parent| {
        if (!self.world.isAlive(parent)) return fail("spawn", "parent is not alive", error.NotFound);
    }
    var parsed = try self.parseObject(request.components_json);
    defer parsed.deinit();
    const object = parsed.value.object;

    // Validate the component names before creating anything.
    var names = object.iterator();
    while (names.next()) |entry| {
        if (self.registry.getMetaByName(entry.key_ptr.*) == null) return fail("spawn: unknown component", entry.key_ptr.*, error.InvalidComponent);
    }
    return spawnParsed(self, request.name, object, request.parent);
}

/// `spawn` once the request is parsed and its component names are known
/// (`opSpawn`, and an `edit_entities` row, `entity_batch_ops.zig`).
pub fn spawnParsed(self: *Session, name: []const u8, object: std.json.ObjectMap, parent: ?Entity) api.Error!Entity {
    const entity = self.world.createNamedEntity(name) catch return error.OutOfMemory;
    errdefer self.world.destroyEntity(entity);
    var iter = object.iterator();
    while (iter.next()) |entry| {
        const meta = self.registry.getMetaByName(entry.key_ptr.*).?;
        const ptr = self.world.ensureComponentByMeta(entity, meta) catch return error.OutOfMemory;
        procgen_ops.startNew(meta, ptr);
        var diag = serialization.Diag{};
        serialization.applyComponentJsonRegistryDiag(&self.registry, meta, ptr, entry.value_ptr.*, &diag) catch |err| return Session.mapLoadError(err, &diag);
        // A Spawner's variation rows name real fields (the new entity goes
        // with the error).
        try spawner_ops.refuseBadRows(self, meta, ptr);
    }
    if (parent) |under| {
        self.world.setParent(entity, under) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail("spawn: parent", @errorName(err), error.InvalidField),
        };
    }
    // In a styled project a new mesh wears the style; what the request
    // named wins (docs/RENDERING.md -> "Art styles").
    art_style_ops.styleNew(self, entity, object);
    self.recordEvent(.spawn, entity, "{}");
    log.info("spawned {d} \"{s}\"", .{ entity, name });
    return entity;
}

/// The `setComponent` op: `Session.ops()` calls it through the vtable.
pub fn opSetComponent(ctx: *anyopaque, request: api.SetComponentRequest) api.Error!void {
    const self = from(ctx);
    return setComponentIn(self, &self.world, request);
}

/// `set_component` against `world` (the live one, or the world Stop
/// restores — `editSnapshot`).
fn setComponentIn(self: *Session, world: *World, request: api.SetComponentRequest) api.Error!void {
    if (!world.isAlive(request.entity)) return error.NotFound;
    const meta = self.registry.getMetaByName(request.component) orelse return fail("set_component: unknown component", request.component, error.InvalidComponent);
    var parsed = try self.parseObject(request.fields_json);
    defer parsed.deinit();
    return setComponentValue(self, world, request.entity, meta, parsed.value);
}

/// `set_component` with its fields already parsed: the component added with
/// its defaults when missing, then the fields applied (all or none). The
/// single tool and an `edit_entities` row both end here.
pub fn setComponentValue(self: *Session, world: *World, entity: Entity, meta: *const world_mod.ComponentMeta, fields: std.json.Value) api.Error!void {
    const fresh = !world.hasComponentByMeta(entity, meta);
    const ptr = world.ensureComponentByMeta(entity, meta) catch return error.OutOfMemory;
    if (fresh) procgen_ops.startNew(meta, ptr);
    // A Spawner's variation rows must name real fields: kept as it was to
    // put back when they do not.
    var before: components.Spawner = undefined;
    const guarded = meta.type_id == components.typeId(components.Spawner);
    if (guarded) @memcpy(std.mem.asBytes(&before), ptr[0..meta.size]);
    var diag = serialization.Diag{};
    // Through the REGISTRY: a `Script` also takes the fields its own file
    // declares (docs/SCRIPTING.md), validated against their declared range.
    serialization.applyComponentJsonRegistryDiag(&self.registry, meta, ptr, fields, &diag) catch |err| return Session.mapLoadError(err, &diag);
    if (guarded) {
        spawner_ops.refuseBadRows(self, meta, ptr) catch |err| {
            @memcpy(ptr[0..meta.size], std.mem.asBytes(&before));
            return err;
        };
    }
}

/// The `removeComponent` op: `Session.ops()` calls it through the vtable.
pub fn opRemoveComponent(ctx: *anyopaque, entity: Entity, component: []const u8) api.Error!void {
    const self = from(ctx);
    return removeComponentIn(self, &self.world, entity, component);
}

/// `remove_component` against `world`: the single tool, the play snapshot
/// and an `edit_entities` row.
pub fn removeComponentIn(self: *Session, world: *World, entity: Entity, component: []const u8) api.Error!void {
    if (!world.isAlive(entity)) return error.NotFound;
    const meta = self.registry.getMetaByName(component) orelse return fail("remove_component: unknown component", component, error.InvalidComponent);
    if (!world.hasComponentByMeta(entity, meta)) return error.NotFound;
    world.removeComponentByMeta(entity, meta);
}

/// The `rename` op: `Session.ops()` calls it through the vtable.
pub fn opRename(ctx: *anyopaque, entity: Entity, name: []const u8) api.Error!void {
    return renameIn(from(ctx), entity, name);
}

/// `rename` on the live world: the single tool and an `edit_entities` row.
pub fn renameIn(self: *Session, entity: Entity, name: []const u8) api.Error!void {
    if (!self.world.isAlive(entity)) return error.NotFound;
    self.world.setName(entity, name) catch return error.OutOfMemory;
    log.info("renamed {d} to \"{s}\"", .{ entity, self.world.getName(entity) orelse "" });
}

// ─── The agent's door while the game plays (`agentOps`) ─────────────

/// The `setComponent` op as the agent calls it: `Session.agentOps()`'s vtable.
pub fn opAgentSetComponent(ctx: *anyopaque, request: api.SetComponentRequest) api.Error!void {
    const self = from(ctx);
    try setComponentIn(self, &self.world, request);
    try editSnapshot(self, request.entity, .{ .set_component = request });
}

/// The `removeComponent` op as the agent calls it: `Session.agentOps()`'s vtable.
pub fn opAgentRemoveComponent(ctx: *anyopaque, entity: Entity, component: []const u8) api.Error!void {
    const self = from(ctx);
    try removeComponentIn(self, &self.world, entity, component);
    try editSnapshot(self, entity, .{ .remove_component = component });
}

/// The `rename` op as the agent calls it: `Session.agentOps()`'s vtable.
pub fn opAgentRename(ctx: *anyopaque, entity: Entity, name: []const u8) api.Error!void {
    try opRename(ctx, entity, name);
    try editSnapshot(from(ctx), entity, .{ .rename = name });
}

/// The `setEnvironment` op as the agent calls it: `Session.agentOps()`'s vtable.
pub fn opAgentSetEnvironment(ctx: *anyopaque, json: []const u8) api.Error!void {
    try settings_ops.opSetEnvironment(ctx, json);
    try editSnapshot(from(ctx), 0, .{ .environment = json });
}

/// One edit the agent made to the running game, to make again in the
/// world Stop restores.
pub const SnapshotEdit = union(enum) {
    set_component: api.SetComponentRequest,
    remove_component: []const u8,
    rename: []const u8,
    /// What `pose_bones` did to a character's bones and limbs.
    pose_bones: *const pose_ops.Done,
    /// What `blend_shapes` had a character wear.
    blend_shapes: *const shape_ops.Change,
    /// A `set_environment` request, which is about the scene and no entity.
    environment: []const u8,
};

/// **An agent's edit while the game plays reaches the scene**
/// (`agentOps`): once it landed on the running game, the same edit is
/// made to the snapshot Play took — the world Stop restores and a save
/// while playing writes (`sceneWorld`). Stopped, there is nothing to do;
/// an entity the game made while it played is not in the snapshot, so
/// an edit to it stays the running game's alone, like the entity.
pub fn editSnapshot(self: *Session, entity: Entity, edit: SnapshotEdit) api.Error!void {
    if (self.play_state == .stopped) return;
    const json = self.snapshot orelse return;
    var scene_world = World.init(self.allocator);
    defer scene_world.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, &scene_world, &self.registry, json, &diag) catch |err| return Session.mapLoadError(err, &diag);
    if (edit != .environment and !scene_world.isAlive(entity)) return;
    switch (edit) {
        .environment => |request| _ = try environment_ops.apply(self.allocator, &scene_world, &self.registry, request),
        .set_component => |request| try setComponentIn(self, &scene_world, request),
        .remove_component => |component| removeComponentIn(self, &scene_world, entity, component) catch |err| switch (err) {
            // Already without it at Play: the scene has what was asked.
            error.NotFound => return,
            else => return err,
        },
        .rename => |name| scene_world.setName(entity, name) catch return error.OutOfMemory,
        .pose_bones => |done| try done.again(&scene_world),
        .blend_shapes => |change| try change.again(&scene_world, entity),
    }
    const fresh = try serialization.worldToJson(self.allocator, &scene_world, &self.registry);
    self.allocator.free(json);
    self.snapshot = fresh;
}

/// The `destroy` op: `Session.ops()` calls it through the vtable.
pub fn opDestroy(ctx: *anyopaque, entity: Entity) api.Error!void {
    return destroyIn(from(ctx), entity);
}

/// `destroy` on the live world, children first: the single tool and an
/// `edit_entities` row.
pub fn destroyIn(self: *Session, entity: Entity) api.Error!void {
    if (!self.world.isAlive(entity)) return error.NotFound;
    // Recorded BEFORE the destroy, because the name is part of the row and
    // the entity is what carries it.
    self.recordEvent(.destroy, entity, "{}");
    destroyRecursive(self, entity);
}

fn destroyRecursive(self: *Session, entity: Entity) void {
    // Copy the list: destroying a child edits the parent's children.
    var children: [world_mod.Children.max_children]Entity = undefined;
    const list = self.world.getChildren(entity) orelse &.{};
    const count = list.len;
    @memcpy(children[0..count], list);
    for (children[0..count]) |child| destroyRecursive(self, child);
    self.world.destroyEntity(entity);
}

/// Free an `api.ImportResult`.
/// `set_variable`: write one of the game's numbers (docs/PROJECT_FORMAT.md
/// → `Variables`). The scene's table is the truth, so this refuses a name
/// it does not hold unless `declare` says to add it.
pub fn opSetVariable(ctx: *anyopaque, request: api.SetVariableRequest) api.Error!void {
    const self = from(ctx);
    if (request.name.len == 0) return fail("set_variable", "the variable needs a name", error.InvalidField);
    if (request.name.len > variables_mod.max_name_len) {
        return fail("set_variable: name is too long", request.name, error.InvalidField);
    }
    const owner = variables_mod.owner(&self.world) orelse
        return fail("set_variable", "this scene has no Variables component (add one to a Game entity)", error.NotFound);
    const table = self.world.getComponentMut(owner, components.Variables) orelse
        return fail("set_variable", "this scene has no Variables component", error.NotFound);
    if (table.find(request.name) == null) {
        if (!request.declare) return fail("set_variable: no such variable", request.name, error.NotFound);
        _ = table.declare(request.name) orelse
            return fail("set_variable", "the scene's Variables table is full", error.InvalidField);
    }
    const change = blk: {
        if (request.text) |text| {
            if (text.len > variables_mod.max_text_len) return fail("set_variable: text is too long", request.name, error.InvalidField);
            break :blk variables_mod.setText(&self.world, request.name, text);
        }
        if (request.flag) |flag| break :blk variables_mod.setFlag(&self.world, request.name, flag);
        const number = request.number orelse 0;
        if (!std.math.isFinite(number)) return fail("set_variable", "the value must be a finite number", error.InvalidField);
        if (request.add) break :blk variables_mod.addNumber(&self.world, request.name, number);
        break :blk variables_mod.setNumber(&self.world, request.name, number);
    };
    const applied = change orelse return fail("set_variable: no such variable", request.name, error.NotFound);
    // The same event a reaction's write emits, so a `variable` row and
    // `zigame.on("variable", …)` see an edit from the drawer or the agent
    // as they see one from the game.
    if (applied.different) self.bus.noteWritten(request.name, applied.entity, applied.number);
    var ctx_value = script_ops.behaviourContext(self);
    components.behaviours.resolveLabels(&ctx_value);
    log.info("set_variable {s}", .{request.name});
}

/// `spawn_now`: make a `Spawner` produce one copy right now (or, with a
/// `burst`, the whole burst again).
///
/// The clock is skipped; the caps are not — "make another" must never be a
/// way round `max_alive`, or a person holding the button would fill the
/// world. The `spawned` reactions run immediately rather than next frame,
/// because a verb happens when it is called.
pub fn opSpawnNow(ctx: *anyopaque, entity: api.Entity) api.Error!api.Entity {
    const self = from(ctx);
    if (!self.world.isAlive(entity)) return fail("spawn_now", "no such entity", error.NotFound);
    if (self.world.getComponent(entity, components.Spawner) == null) {
        return fail("spawn_now", "that entity has no Spawner", error.InvalidComponent);
    }
    var context = script_ops.behaviourContext(self);
    const made = components.spawner_mod.spawnNow(&context, entity) orelse
        return fail("spawn_now", "nothing was spawned (no prefab, or the caps are full)", error.InvalidField);
    for (context.requestedScenes()) |*request| tick_ops.queueScene(self, request);
    // Every copy joins the spawner's scene (a burst makes many); stopped,
    // they are ordinary entities the scene saves.
    spawner_ops.claimCopies(self, entity);
    self.event_log.recordFmt(.spawn, made, self.world.getName(made) orelse "", "{{\"from\":{d}}}", .{entity});
    log.info("spawn_now: entity {d} from spawner {d}", .{ made, entity });
    return made;
}

/// `get_variables`: the scene's table, in declaration order.
pub fn opGetVariables(ctx: *anyopaque, allocator: Allocator) api.Error![]api.VariableValue {
    const self = from(ctx);
    const table = variables_mod.tableConst(&self.world) orelse return allocator.alloc(api.VariableValue, 0);
    const rows = table.all();
    var out = try allocator.alloc(api.VariableValue, rows.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| freeVariable(allocator, row);
        allocator.free(out);
    }
    for (rows, 0..) |*row, index| {
        out[index] = .{
            .name = try allocator.dupe(u8, row.getName()),
            .kind = @tagName(row.kind),
            .number = row.number,
            .text = try allocator.dupe(u8, row.getText()),
            .flag = row.flag,
            .description = try allocator.dupe(u8, row.getDescription()),
        };
        filled = index + 1;
    }
    return out;
}

fn freeVariable(allocator: Allocator, row: api.VariableValue) void {
    allocator.free(row.name);
    allocator.free(row.text);
    allocator.free(row.description);
}

/// Release what `get_variables` returned.
pub fn freeVariables(allocator: Allocator, rows: []const api.VariableValue) void {
    for (rows) |row| freeVariable(allocator, row);
    if (rows.len != 0) allocator.free(rows);
}

// ─── Scene tree: reparent and duplicate ──────────────────────────────
//
// Both are what a drag in the entity tree does, so both are ops: the
// tree calls the same function the CLI and the MCP tool call, and one
// checkpoint covers the result.

/// Free a `duplicate` result.
pub fn freeEntityList(allocator: Allocator, entities: []Entity) void {
    allocator.free(entities);
}

/// Map a hierarchy refusal onto the ops contract. The plans reject exactly
/// what a drop target has to reject, so the messages are the ones a person
/// dragging in the tree would want.
fn failHierarchy(comptime what: []const u8, err: hierarchy.Error) api.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotAlive => fail(what, "the entity or the new parent is not alive", error.NotFound),
        error.HierarchyCycle => fail(what, "that parent is inside the entity's own subtree (it would make a cycle)", error.InvalidField),
        error.TooManyEntities => fail(what, "too many entities in one operation", error.InvalidField),
    };
}

/// The `reparent` op: `Session.ops()` calls it through the vtable.
pub fn opReparent(ctx: *anyopaque, request: api.ReparentRequest) api.Error!void {
    const self = from(ctx);
    // The plan is computed BEFORE the parent changes — that is the whole of
    // "keep_world" — and it is what refuses a dead entity and a cycle.
    const local = hierarchy.reparentPlan(&self.world, request.entity, request.parent, request.keep_world) catch |err|
        return failHierarchy("reparent", err);
    // The parent it already has: a reorder at most. Nothing about where it
    // is changes, so its `Transform` is left exactly as it is — writing the
    // plan back would push it through a matrix round trip for nothing.
    const same_parent = self.world.getParent(request.entity) == request.parent;
    if (same_parent and request.index == null) {
        log.info("{d} is already under {?d}; nothing to do", .{ request.entity, request.parent });
        return;
    }
    if (request.parent == null and request.index == null) {
        // To the roots with no position asked for: exactly what it always
        // was — a root at its id's place in a scene nobody reordered (so
        // no `"roots"` list appears in the file), the end of one somebody
        // did. Placing it would make the root order explicit for nothing.
        self.world.clearParent(request.entity);
    } else {
        const index: usize = if (request.index) |wanted| wanted else std.math.maxInt(usize);
        self.world.setParentAt(request.entity, request.parent, index) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyChildren => return fail("reparent", "that parent already has as many children as the ECS allows", error.InvalidField),
            else => return fail("reparent", @errorName(err), error.InvalidField),
        };
    }
    if (same_parent) {
        log.info("moved {d} to sibling position {d} under {?d}", .{ request.entity, self.world.siblingIndex(request.entity) orelse 0, request.parent });
        return;
    }
    // Without `keep_world` the plan IS the entity's current local transform,
    // so writing it would be a no-op; the entity keeps what it had and moves
    // to wherever that means under the new parent.
    if (request.keep_world) {
        self.world.setComponent(request.entity, components.Transform, local) catch return error.OutOfMemory;
    }
    scene_ops.afterReparent(self, request.entity);
    log.info("reparented {d} under {?d} at position {d} ({s} world transform)", .{
        request.entity,
        request.parent,
        self.world.siblingIndex(request.entity) orelse 0,
        if (request.keep_world) "keeping the" else "keeping the local",
    });
}

/// The `duplicate` op: `Session.ops()` calls it through the vtable.
pub fn opDuplicate(ctx: *anyopaque, allocator: Allocator, entities: []const Entity) api.Error![]Entity {
    const self = from(ctx);
    // The plan drops a dead entity silently (it is a selection, and a
    // selection can go stale); the op is an explicit request, so naming one
    // is an error the caller wants to hear about.
    for (entities) |entity| {
        if (!self.world.isAlive(entity)) return error.NotFound;
    }

    // Who is copied, in what order, under whom, and under what name — all
    // four rules live in `scene/hierarchy.zig`, which is where their tests
    // are. This function only executes the steps.
    var plan = hierarchy.duplicatePlan(self.allocator, &self.world, entities) catch |err|
        return failHierarchy("duplicate", err);
    defer plan.deinit();

    const copies = self.allocator.alloc(Entity, plan.steps.len) catch return error.OutOfMemory;
    defer self.allocator.free(copies);

    // Every component is read out of the SAME store the copy is written
    // into, and writing can move that store's page: stage the source bytes
    // where nothing can free them. `ErasedStore.insertBytes` survives an
    // aliased source on its own now, but the ops layer does not lean on
    // that — a component pointer held across a write is the bug class, and
    // this is where it was found (a duplicate past a store's capacity read
    // freed memory and wrote `"UUUU..."` names into the scene file).
    var widest: usize = 0;
    for (self.registry.allMetas()) |*meta| widest = @max(widest, meta.size);
    const staging = self.allocator.alloc(u8, widest) catch return error.OutOfMemory;
    defer self.allocator.free(staging);
    var done: usize = 0;
    // A failure half way through would otherwise leave orphan copies in the
    // world, which is worse than the failure.
    errdefer for (copies[0..done]) |made| self.world.destroyEntity(made);

    var roots: std.ArrayList(Entity) = .empty;
    errdefer roots.deinit(allocator);
    for (plan.steps, 0..) |step, index| {
        const copy = self.world.createNamedEntity(plan.name(index)) catch return error.OutOfMemory;
        copies[index] = copy;
        done = index + 1;
        for (self.registry.allMetas()) |*meta| {
            const ptr = self.world.getComponentByMeta(step.source, meta) orelse continue;
            // A component's bytes are its whole value (no pointers by
            // design), so the copy is a copy.
            const source = staging[0..meta.size];
            @memcpy(source, ptr[0..meta.size]);
            self.world.setComponentByMeta(copy, meta, source) catch return error.OutOfMemory;
        }
        // Parent-first ordering is the plan's contract, so this copy's
        // parent copy already exists.
        const parent = if (step.parent_step) |parent_index| copies[parent_index] else step.parent;
        if (parent) |value| {
            self.world.setParent(copy, value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail("duplicate: parent", @errorName(err), error.InvalidField),
            };
        }
        if (step.is_root) roots.append(allocator, copy) catch return error.OutOfMemory;
    }
    // Forward links and cycles cannot be fixed until all destination IDs
    // are allocated. Only typed references within this copy set change.
    const remap = @import("../scene/entity_remap.zig");
    var mapping = remap.Map.init(self.allocator);
    defer mapping.deinit();
    for (plan.steps, copies) |step, copy| try mapping.put(step.source, copy);
    for (copies) |copy| remap.entity(&self.world, &self.registry, copy, &mapping, .keep) catch unreachable;
    // A copied instance member is not the prefab's entity any more; a
    // copied whole instance is a second instance.
    prefab_mod.detachCopies(&self.world, copies);
    // A copy is in its original's scene, not the edit target's.
    for (plan.steps, copies) |step, copy| {
        if (step.parent_step == null) scene_ops.claimLike(self, copy, step.source);
    }
    log.info("duplicated {d} entities ({d} copied in all)", .{ roots.items.len, plan.steps.len });
    return roots.toOwnedSlice(allocator);
}
