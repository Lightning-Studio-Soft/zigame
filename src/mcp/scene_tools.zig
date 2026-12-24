//! The MCP tools for the scene: entities and their components, scene files, prefabs, ragdolls, the
//! scene tree, transforms, the selection, component schemas: the handlers `tools.call` dispatches
//! to (`callTool`'s switch), each one op through `ctx.ops` and its answer as the tool result's
//! text. Split out of `tools.zig`, which re-exports the public writers other doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");
const schema_summary = @import("../schema/schema_summary.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeRefusal = tool_args.writeRefusal;
const writeSentence = tool_args.writeSentence;
const writeErrorText = tool_args.writeErrorText;
const describeOpsError = tools.describeOpsError;
const entityList = tool_args.entityList;
const requiredTriple = tool_args.requiredTriple;

// ─── Handlers ────────────────────────────────────────────────────────────────

/// The `list_entities` tool: `{"total", "entities": [{id, name, components}],
/// "more", "next"}`. A lean answer (`answer_budget`): the rows stop at the
/// budget and `next` names what reads the rest — `offset`, `filter` (part of
/// a name, any case), `component`, or `detail` for every row at once.
pub fn listEntities(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const filter = (try args.optionalString("filter")) orelse "";
    const component = (try args.optionalString("component")) orelse "";
    const offset = try args.optionalU32("offset", 0);
    const detail = (try args.optionalBool("detail")) orelse false;
    const entities = ctx.ops.listEntities(ctx.arena) catch |err| return writeOpsError(out, err);
    var matched: std.ArrayList(api.EntitySummary) = .empty;
    for (entities) |entity| {
        if (!answer_budget.matches(entity.name, filter)) continue;
        if (component.len > 0 and !holdsComponent(entity, component)) continue;
        try matched.append(ctx.arena, entity);
    }
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("total");
    try json.write(entities.len);
    if (filter.len > 0 or component.len > 0) {
        try json.objectField("matched");
        try json.write(matched.items.len);
    }
    if (offset > 0) {
        try json.objectField("offset");
        try json.write(offset);
    }
    try json.objectField("entities");
    try json.beginArray();
    const first = @min(@as(usize, offset), matched.items.len);
    var shown: usize = 0;
    for (matched.items[first..]) |entity| {
        if (!detail and document.written().len >= answer_budget.rows_chars) break;
        try json.beginObject();
        try json.objectField("id");
        try json.write(entity.id);
        try json.objectField("name");
        try json.write(entity.name);
        try json.objectField("components");
        try json.write(entity.components);
        try json.endObject();
        shown += 1;
    }
    try json.endArray();
    const rest = matched.items.len - first - shown;
    if (rest > 0) {
        try json.objectField("more");
        try json.write(rest);
        try json.objectField("next");
        try json.print("\"{d} of {d} shown: offset {d} answers the next; filter (part of a name) or component narrows; detail: true answers every row\"", .{ shown, matched.items.len, first + shown });
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// Whether `entity` holds a component called `name` (any case).
fn holdsComponent(entity: api.EntitySummary, name: []const u8) bool {
    for (entity.components) |held| {
        if (std.ascii.eqlIgnoreCase(held, name)) return true;
    }
    return false;
}

/// The `get_entity` tool.
pub fn getEntity(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const detail = ctx.ops.getEntity(ctx.arena, entity) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("id");
    try json.write(detail.id);
    try json.objectField("name");
    try json.write(detail.name);
    try json.objectField("parent");
    try json.write(detail.parent);
    try json.objectField("children");
    try json.write(detail.children);
    try json.objectField("components");
    try json.print("{s}", .{detail.components_json});
    // An entity of a prefab instance: which prefab, which of its entities,
    // and what this one overrides (docs/PROJECT_FORMAT.md -> "Prefabs").
    if (detail.prefab_json.len > 0) {
        try json.objectField("prefab");
        try json.print("{s}", .{detail.prefab_json});
    }
    // Several scenes loaded: the file it is saved in, and its id there.
    if (detail.scene.len > 0) {
        try json.objectField("scene");
        try json.write(detail.scene);
        try json.objectField("file_id");
        try json.write(detail.file_id);
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `list_prefabs` tool.
pub fn listPrefabs(ctx: Context, out: *Stringify) CallError!void {
    const list = ctx.ops.listPrefabs(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginArray();
    for (list) |summary| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(summary.path);
        try json.objectField("name");
        try json.write(summary.name);
        try json.objectField("entities");
        try json.write(summary.entities);
        try json.objectField("used_by");
        try json.write(summary.used_by);
        try json.objectField("in_scene");
        try json.write(summary.in_scene);
        if (summary.problem.len > 0) {
            try json.objectField("problem");
            try json.write(summary.problem);
        }
        try json.endObject();
    }
    try json.endArray();
    try writeTextResult(out, document.written());
}

/// The `make_prefab` tool.
pub fn makePrefab(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const made = ctx.ops.makePrefab(ctx.arena, .{
        .entity = try args.requiredEntity("entity"),
        .path = try args.optionalString("path"),
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("prefab");
    try json.write(made.path);
    try json.objectField("instance");
    try json.write(made.entity);
    if (made.cleared > 0) {
        try json.objectField("note");
        try json.print("\"{d} reference(s) pointed outside the subtree: the prefab clears them and this instance keeps them as overrides\"", .{made.cleared});
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `make_ragdoll`: a humanoid ragdoll in the open scene; answers its root.
pub fn makeRagdoll(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = ctx.ops.makeRagdoll(.{
        .position = try args.optionalVec3("position"),
        .height = try args.optionalF32("height", 1.8),
        .mass = try args.optionalF32("mass", 70),
        .name = try args.optionalString("name"),
        .parent = try args.optionalEntity("parent"),
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("entity");
    try json.write(entity);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `break_now`: shatter a Breakable; answers how many pieces it made.
pub fn breakNow(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const pieces = ctx.ops.breakNow(try args.requiredEntity("entity")) catch |err| {
        // The op's own words: the registry's generic InvalidComponent would
        // say a component NAME is unknown, which is not what went wrong.
        return writeErrorText(out, switch (err) {
            error.InvalidComponent => "InvalidComponent: that entity has no Breakable (a wall broken while stopped is rubble, not a Breakable any more)",
            error.InvalidField => "InvalidField: it already broke in this run; Stop puts it back",
            else => describeOpsError(err),
        });
    };
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("pieces");
    try json.write(pieces);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `ragdoll_pose`: an active ragdoll's dials and pose. A dial left out is
/// left alone, so each is read only when given.
pub fn ragdollPose(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const strength: ?f32 = if (args.get("strength") != null) try args.optionalF32("strength", 1) else null;
    const balance: ?f32 = if (args.get("balance") != null) try args.optionalF32("balance", 1) else null;
    ctx.ops.ragdollPose(.{
        .entity = try args.requiredEntity("entity"),
        .strength = strength,
        .balance = balance,
        .limp = try args.optionalBool("limp"),
        .pose_json = try args.optionalObjectJson("pose"),
    }) catch |err| {
        return writeErrorText(out, switch (err) {
            error.InvalidComponent => "InvalidComponent: that entity is not a ragdoll's root (make_ragdoll's entity: its children are the jointed parts)",
            error.InvalidField => "InvalidField: strength and balance are 0 to 2, and pose is an object of a part the ragdoll has (Pelvis, Chest, Head, UpperArmLeft, ForearmLeft, ThighLeft, ShinLeft, and the Right ones) to an angle, [x, y, z] degrees, {angle|degrees, strength} or null",
            else => describeOpsError(err),
        });
    };
    try writeTextResult(out, "{\"ok\":true}");
}

/// The `instantiate` tool.
pub fn instantiate(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = ctx.ops.instantiate(.{
        .path = try args.requiredString("path"),
        .position = try args.optionalVec3("position"),
        .parent = try args.optionalEntity("parent"),
        .name = try args.optionalString("name"),
        .standing = (try args.optionalBool("standing")) orelse false,
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("entity");
    try json.write(entity);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `apply_prefab` tool.
pub fn applyPrefab(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const applied = ctx.ops.applyPrefab(ctx.arena, .{ .entity = try args.requiredEntity("entity") }) catch |err| return writeRefusal(ctx, out, "apply_prefab", err);
    try writeSentence(ctx, out, "Applied to {s}; {d} other instance(s) in this scene follow it.", .{ applied.path, applied.instances });
}

/// The `revert_overrides` tool.
pub fn revertOverrides(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const component = try args.optionalString("component");
    const field = try args.optionalString("field");
    if (field != null and component == null and !std.mem.eql(u8, field.?, "name")) return args.fail("argument \"field\" needs \"component\" (only \"name\" stands alone)", .{});
    ctx.ops.revertOverrides(.{
        .entity = try args.requiredEntity("entity"),
        .component = component,
        .field = field,
    }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Reverted to the prefab.", .{});
}

/// The `spawn` tool.
pub fn spawn(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const components_json = (try args.optionalObjectJson("components")) orelse "{}";
    const parent = try args.optionalEntity("parent");
    const entity = ctx.ops.spawn(.{
        .name = name,
        .components_json = components_json,
        .parent = parent,
    }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("entity");
    try json.write(entity);
    try json.objectField("name");
    try json.write(name);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `set_component` tool.
pub fn setComponent(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const component = try args.requiredString("component");
    const fields_json = try args.requiredObjectJson("fields");
    ctx.ops.setComponent(.{
        .entity = entity,
        .component = component,
        .fields_json = fields_json,
    }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Component \"{s}\" set on entity {d}.", .{ component, entity });
}

/// The `remove_component` tool.
pub fn removeComponent(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const component = try args.requiredString("component");
    ctx.ops.removeComponent(entity, component) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Component \"{s}\" removed from entity {d}.", .{ component, entity });
}

/// The `rename` tool.
pub fn rename(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const name = try args.requiredString("name");
    ctx.ops.rename(entity, name) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Entity {d} renamed to \"{s}\".", .{ entity, name });
}

/// The `destroy` tool.
pub fn destroy(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    ctx.ops.destroy(entity) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Entity {d} destroyed (with its children).", .{entity});
}

/// The `get_entities` tool, a lean answer (`answer_budget`): `{"total",
/// "matched", "offset", "entities": [{id, name, parent, components}],
/// "missing", "more", "next"}`. The rows stop at the budget and `next` names
/// what reads the rest: `offset`, `components` (fewer components a row),
/// `detail` for every row at once. At least one row is always answered.
pub fn getEntities(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const ids: []const api.Entity = if (args.get("entities")) |value| switch (value) {
        .null => &.{},
        else => try entityList(ctx, args, "entities"),
    } else &.{};
    if (ids.len > api.max_read_entities) return args.fail("argument \"entities\" names {d} ids; at most {d} a call", .{ ids.len, api.max_read_entities });
    const names = (try args.optionalStringArray("components")) orelse &.{};
    if (names.len > api.max_read_components) return args.fail("argument \"components\" names {d}; at most {d} a call", .{ names.len, api.max_read_components });
    const offset = try args.optionalU32("offset", 0);
    const detail = (try args.optionalBool("detail")) orelse false;
    // A selector (where, prefab, spawner, has) reads entities by what they are.
    var why: api.SelectorWhy = .{};
    const selector = if (args.map) |map| (api.parseSelector(map, &why) catch return writeErrorText(out, why.text())) else null;
    const request: api.GetEntitiesRequest = .{
        .entities = ids,
        .filter = (try args.optionalString("filter")) orelse "",
        .component = (try args.optionalString("component")) orelse "",
        .components = names,
        .all_fields = (try args.optionalBool("all_fields")) orelse false,
        // Only the page this answer shows is read and written.
        .offset = offset,
        .budget = if (detail) 0 else answer_budget.rows_chars,
        .select = selector,
    };
    const read = ctx.ops.getEntities(ctx.arena, request) catch |err| return writeOpsError(out, err);
    defer read.deinit();
    if (read.refused.len > 0) return writeErrorText(out, read.refused);

    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("total");
    try json.write(read.total);
    try json.objectField("matched");
    try json.write(read.matched);
    if (selector != null) {
        // Many similar entities in a few words: what is not the same in all.
        try json.objectField("differs");
        try json.write(read.differs);
    }
    if (offset > 0) {
        try json.objectField("offset");
        try json.write(offset);
    }
    if (!request.all_fields) {
        try json.objectField("fields");
        try json.write("those off their default (all_fields: true answers every one)");
    }
    try json.objectField("entities");
    try json.beginArray();
    const first = read.offset;
    var shown: usize = 0;
    var line: std.Io.Writer.Allocating = .init(ctx.arena);
    for (read.rows) |row| {
        // Each row is written whole first: one that would pass the budget
        // waits for the next page (the first row is always answered).
        line.clearRetainingCapacity();
        var one: Stringify = .{ .writer = &line.writer };
        try one.beginObject();
        try one.objectField("id");
        try one.write(row.id);
        try one.objectField("name");
        try one.write(row.name);
        if (row.parent) |parent| {
            try one.objectField("parent");
            try one.write(parent);
        }
        try one.objectField("components");
        try one.print("{s}", .{row.components_json});
        try one.endObject();
        if (!detail and shown > 0 and document.written().len + line.written().len > answer_budget.rows_chars) break;
        try json.beginWriteRaw();
        try json.writer.writeAll(line.written());
        json.endWriteRaw();
        shown += 1;
    }
    try json.endArray();
    if (read.missing.len > 0) {
        try json.objectField("missing");
        try json.write(read.missing);
    }
    const rest = read.matched - first - shown;
    if (rest > 0) {
        try json.objectField("more");
        try json.write(rest);
        try json.objectField("next");
        try json.print("\"{d} of {d} shown: offset {d} answers the next; components (e.g. [\\\"Transform\\\"]) makes each row smaller; detail: true answers every row\"", .{ shown, read.matched, first + shown });
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `edit_entities` tool: the rows checked whole, then applied in order,
/// answered with one line; a refused row is an error that names it, and
/// nothing changed. `edits` is the array of rows (or that array as a string,
/// as some clients send one).
pub fn editEntities(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const edits = args.get("edits") orelse return args.fail("missing required argument \"edits\"", .{});
    const edits_json = switch (edits) {
        .string => |text| text,
        .array => try args.valueJson("edits", edits),
        else => return args.fail("argument \"edits\" must be an array of rows", .{}),
    };
    const edited = ctx.ops.editEntities(ctx.arena, .{ .edits_json = edits_json }) catch |err| return writeOpsError(out, err);
    defer edited.deinit();
    if (edited.refused.len > 0) return writeErrorText(out, edited.refused);
    const summary = try edited.summary(ctx.arena);
    // While the game plays: the rows that did not reach the scene Stop restores.
    try writeSentence(ctx, out, "{s}.{s}{s}", .{ summary, if (edited.note.len > 0) " " else "", edited.note });
}

/// The `load_scene` tool.
pub fn loadScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    const mode_text = (try args.optionalString("mode")) orelse "replace";
    const mode = std.meta.stringToEnum(api.LoadMode, mode_text) orelse
        return args.fail("argument \"mode\" must be replace, additive or unload (got \"{s}\")", .{mode_text});
    ctx.ops.loadSceneWith(.{ .path = path, .mode = mode }) catch |err| return writeOpsError(out, err);
    switch (mode) {
        .replace => try writeSentence(ctx, out, "Scene \"{s}\" loaded.", .{path}),
        .additive => try writeSentence(ctx, out, "Scene \"{s}\" loaded under the scenes already loaded.", .{path}),
        .unload => try writeSentence(ctx, out, "Scene \"{s}\" unloaded.", .{path}),
    }
}

/// `list_scenes`: one object per scene file, flags only where they are true
/// so a list of twenty levels stays short.
pub fn listScenes(ctx: Context, out: *Stringify) CallError!void {
    const rows = ctx.ops.listScenes(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginArray() catch return error.OutOfMemory;
    for (rows) |row| {
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("path") catch return error.OutOfMemory;
        json.write(row.path) catch return error.OutOfMemory;
        json.objectField("loaded") catch return error.OutOfMemory;
        json.write(row.loaded) catch return error.OutOfMemory;
        if (row.base) {
            json.objectField("base") catch return error.OutOfMemory;
            json.write(true) catch return error.OutOfMemory;
        }
        if (row.active) {
            json.objectField("active") catch return error.OutOfMemory;
            json.write(true) catch return error.OutOfMemory;
        }
        if (row.start) {
            json.objectField("start") catch return error.OutOfMemory;
            json.write(true) catch return error.OutOfMemory;
        }
        if (row.loaded) {
            json.objectField("entities") catch return error.OutOfMemory;
            json.write(row.entities) catch return error.OutOfMemory;
        }
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `create_scene` tool.
pub fn createScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    ctx.ops.createScene(path) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Scene \"{s}\" created (empty). Load it with load_scene.", .{path});
}

/// The `duplicate_scene` tool.
pub fn duplicateScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const from_path = try args.requiredString("from");
    const to_path = try args.requiredString("to");
    ctx.ops.duplicateScene(.{ .from = from_path, .to = to_path }) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Scene \"{s}\" copied to \"{s}\".", .{ from_path, to_path });
}

/// The `rename_scene` tool.
pub fn renameScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const from_path = try args.requiredString("from");
    const to_path = try args.requiredString("to");
    const result = ctx.ops.renameScene(ctx.arena, .{ .from = from_path, .to = to_path }) catch |err| return writeOpsError(out, err);
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("from") catch return error.OutOfMemory;
    json.write(from_path) catch return error.OutOfMemory;
    json.objectField("to") catch return error.OutOfMemory;
    json.write(to_path) catch return error.OutOfMemory;
    json.objectField("references") catch return error.OutOfMemory;
    json.write(result.references) catch return error.OutOfMemory;
    json.objectField("files") catch return error.OutOfMemory;
    json.write(result.files) catch return error.OutOfMemory;
    json.objectField("mentions_not_changed") catch return error.OutOfMemory;
    json.write(result.mentions) catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// The `set_start_scene` tool.
pub fn setStartScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    ctx.ops.setStartScene(path) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "The game now opens with \"{s}\".", .{path});
}

/// The `set_active_scene` tool.
pub fn setActiveScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    ctx.ops.setActiveScene(path) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "New entities now go into \"{s}\".", .{path});
}

/// The `save_scene` tool.
pub fn saveScene(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    ctx.ops.saveScene(path) catch |err| return writeRefusal(ctx, out, "save_scene", err);
    try writeSentence(ctx, out, "Scene saved to \"{s}\".", .{path});
}

/// The `how_to` tool: the op's text as it is (`knowhow/answer.zig`).
pub fn howTo(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.HowToRequest = .{
        .about = try args.requiredString("about"),
        .detail = (try args.optionalBool("detail")) orelse false,
    };
    const text = ctx.ops.howTo(ctx.arena, request) catch |err| return writeOpsError(out, err);
    return writeTextResult(out, text);
}

/// The `get_schema` tool, a lean answer (`answer_budget`): with no argument,
/// the names of every component it answers (the whole scene file's schema
/// was 370k characters); with `component` or `components` (up to
/// `max_components`, each a name or `Name.field`), a short line per field
/// (`writeCompact`); with `detail`, each field's whole text
/// (`schema/schema_summary.zig`, run 6); with `full`, one component's JSON
/// Schema; with `scene: true`, the scene file's. A schema is minified and a
/// field's `title` that only restates its name is left out (`compactSchema`).
pub fn getSchema(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const component = try args.optionalString("component");
    const several = try args.optionalStringArray("components");
    const scene = (try args.optionalBool("scene")) orelse false;
    const full = (try args.optionalBool("full")) orelse false;
    if (component == null and several == null and !scene) return writeComponentNames(ctx, out);
    if (scene or full) {
        if (several != null) return args.fail("argument \"full\" answers ONE component's JSON Schema: name it in \"component\"", .{});
        const schema = ctx.ops.schema(ctx.arena, component) catch |err| return writeOpsError(out, err);
        return writeTextResult(out, try compactSchema(ctx.arena, schema));
    }
    var names: std.ArrayList([]const u8) = .empty;
    if (component) |name| try names.append(ctx.arena, name);
    if (several) |list| try names.appendSlice(ctx.arena, list);
    return writeFieldLines(ctx, args, out, names.items, (try args.optionalBool("detail")) orelse false);
}

/// Most components one `get_schema` call answers line by line.
pub const max_components = 8;

/// One component asked for, and the fields of it (none: `whole`).
const Group = struct { name: []const u8, fields: std.ArrayList([]const u8) = .empty, whole: bool = false };

/// `{"components": {"Name": {"about", "fields": {"field": "<kind>; default
/// <value>. <description>"}}}, "missing": [...], "next"}` for `requested`,
/// each `Name` or `Name.field` (grouped by component, in first-asked order).
fn writeFieldLines(ctx: Context, args: Args, out: *Stringify, requested: []const []const u8, detail: bool) CallError!void {
    var groups: std.ArrayList(Group) = .empty;
    for (requested) |entry| {
        const dot = std.mem.indexOfScalar(u8, entry, '.');
        const name = if (dot) |at| entry[0..at] else entry;
        const group = for (groups.items) |*existing| {
            if (std.mem.eql(u8, existing.name, name)) break existing;
        } else blk: {
            try groups.append(ctx.arena, .{ .name = name });
            break :blk &groups.items[groups.items.len - 1];
        };
        if (dot) |at| try group.fields.append(ctx.arena, entry[at + 1 ..]) else group.whole = true;
    }
    if (groups.items.len > max_components) return args.fail("at most {d} components a call; ask again for the rest", .{max_components});
    if (!detail) return writeCompact(ctx, out, groups.items);
    var missing: std.ArrayList([]const u8) = .empty;
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("components");
    try json.beginObject();
    var answered: usize = 0;
    for (groups.items) |group| {
        const text = ctx.ops.schema(ctx.arena, group.name) catch |err| switch (err) {
            error.InvalidComponent, error.NotFound => {
                try missing.append(ctx.arena, group.name);
                continue;
            },
            else => return writeOpsError(out, err),
        };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{ .parse_numbers = false }) catch
            return writeErrorText(out, "the component schema could not be read back (see logs)");
        var fields_missing: std.ArrayList([]const u8) = .empty;
        try json.objectField(group.name);
        _ = try schema_summary.writeComponent(ctx.arena, &json, parsed, .{ .names = if (group.whole) &.{} else group.fields.items }, &fields_missing);
        for (fields_missing.items) |field| try missing.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ group.name, field }));
        answered += 1;
    }
    try json.endObject();
    if (answered == 0) return writeErrorText(out, "no such component (get_schema with no argument lists the names)");
    if (missing.items.len > 0) {
        try json.objectField("missing");
        try json.write(missing.items);
    }
    try json.objectField("next");
    try json.write("full: true with one component answers its JSON Schema");
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// How long a field's clause may be, longest first: the first that fits is
/// used. Fields asked for by name start with their whole text.
const clause_lengths = [_]usize{ schema_summary.whole_clause, 110, 80, 55, 40, 0 };

/// **The default answer** (2026-12-13; the Lamplighter run spent 128k
/// characters on twelve calls): a component's name and what it is, then
/// `damping number 0..60 = 6: How quickly it catches up, per second`, a line a
/// field, the whole within `answer_budget.ceiling`. Where that is too little
/// the clauses go first, then the last components, which the answer names.
fn writeCompact(ctx: Context, out: *Stringify, groups: []const Group) CallError!void {
    var missing: std.ArrayList([]const u8) = .empty;
    var schemas: std.ArrayList(struct { group: Group, schema: std.json.Value }) = .empty;
    var narrow = true;
    for (groups) |group| {
        const text = ctx.ops.schema(ctx.arena, group.name) catch |err| switch (err) {
            error.InvalidComponent, error.NotFound => {
                try missing.append(ctx.arena, group.name);
                continue;
            },
            else => return writeOpsError(out, err),
        };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{ .parse_numbers = false }) catch
            return writeErrorText(out, "the component schema could not be read back (see logs)");
        for (group.fields.items) |field| {
            if (!schema_summary.hasField(parsed, field)) try missing.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ group.name, field }));
        }
        narrow = narrow and !group.whole;
        try schemas.append(ctx.arena, .{ .group = group, .schema = parsed });
    }
    if (schemas.items.len == 0) return writeErrorText(out, "no such component (get_schema with no argument lists the names)");
    // Room for the lines after the components.
    const room = answer_budget.ceiling - 300;
    var answer: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    for (clause_lengths[if (narrow) 0 else 1..]) |clause| {
        answer = .empty;
        shown = 0;
        for (schemas.items) |asked| {
            const before = answer.items.len;
            const about = schema_summary.aboutLine(asked.schema, if (narrow or clause == 0) 0 else 200);
            try answer.print(ctx.arena, "{s}{s}{s}\n", .{ asked.group.name, if (about.len == 0) "" else ": ", about });
            const filter: schema_summary.Filter = .{ .names = if (asked.group.whole) &.{} else asked.group.fields.items };
            for (try schema_summary.compactLines(ctx.arena, asked.schema, filter, clause)) |line| try answer.print(ctx.arena, " {s}\n", .{line});
            if (answer.items.len > room and shown != 0) {
                answer.shrinkRetainingCapacity(before);
                break;
            }
            shown += 1;
        }
        if (shown == schemas.items.len and answer.items.len <= room) break;
    }
    if (shown < schemas.items.len) {
        try answer.appendSlice(ctx.arena, "ask again for:");
        for (schemas.items[shown..]) |asked| try answer.print(ctx.arena, " {s}", .{asked.group.name});
        try answer.append(ctx.arena, '\n');
    }
    for (missing.items, 0..) |name, index| try answer.print(ctx.arena, "{s}{s}", .{ if (index == 0) "no such component or field: " else ", ", name });
    if (missing.items.len != 0) try answer.append(ctx.arena, '\n');
    if (!narrow) try answer.appendSlice(ctx.arena, "(one field, or a table's columns, in full: Name.field; detail: true for every word)\n");
    try writeTextResult(out, answer.items);
}

/// `{"components": [...], "next"}`: the names the scene schema's `$defs`
/// holds, in the registry's order (a project's native components included).
fn writeComponentNames(ctx: Context, out: *Stringify) CallError!void {
    const scene = ctx.ops.schema(ctx.arena, null) catch |err| return writeOpsError(out, err);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, scene, .{ .parse_numbers = false }) catch
        return writeErrorText(out, "the scene schema could not be read back (see logs)");
    const defs = objectAt(parsed, "$defs") orelse return writeErrorText(out, "the scene schema has no $defs");
    const components = objectAt(defs, "components") orelse return writeErrorText(out, "the scene schema has no components");
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("components");
    try json.write(components.object.keys());
    try json.objectField("next");
    try json.write("components: [\"FollowCamera\", \"Text.color\"] answers up to 8 components' fields, a line each, detail: true in full (ImportSettings: an asset's .import.json sidecar); full: true with one component, its JSON Schema; scene: true, the whole scene file's");
    try json.endObject();
    try writeTextResult(out, document.written());
}

fn objectAt(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .object) found else null;
}

/// `schema` minified, with every field `title` dropped that only restates
/// the field's name ("Spawn At Start" for `spawn_at_start`); a title that
/// says more stays. Numbers keep their written form (`parse_numbers` off).
/// Text that is not JSON is answered as it came.
pub fn compactSchema(arena: std.mem.Allocator, schema: []const u8) error{OutOfMemory}![]const u8 {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, schema, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return schema,
    };
    dropDerivedTitles(&parsed);
    return Stringify.valueAlloc(arena, parsed, .{});
}

fn dropDerivedTitles(value: *std.json.Value) void {
    switch (value.*) {
        .object => |*object| {
            if (object.getPtr("properties")) |properties| {
                if (properties.* == .object) {
                    for (properties.object.keys(), properties.object.values()) |name, *field| {
                        if (field.* != .object) continue;
                        const title = field.object.get("title") orelse continue;
                        if (title == .string and restatesName(name, title.string)) _ = field.object.orderedRemove("title");
                    }
                }
            }
            for (object.values()) |*child| dropDerivedTitles(child);
        },
        .array => |*array| for (array.items) |*child| dropDerivedTitles(child),
        else => {},
    }
}

/// Whether `title` is `name` with its underscores as spaces, in any case.
fn restatesName(name: []const u8, title: []const u8) bool {
    if (name.len != title.len) return false;
    for (name, title) |from_name, from_title| {
        const expected: u8 = if (from_name == '_') ' ' else std.ascii.toLower(from_name);
        if (std.ascii.toLower(from_title) != expected) return false;
    }
    return true;
}

/// The `reparent` tool.
pub fn reparent(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const parent = try args.optionalEntity("parent");
    const keep_world = (try args.optionalBool("keep_world")) orelse true;
    const index: ?u32 = if (try args.optionalU64("index")) |wanted|
        std.math.cast(u32, wanted) orelse return args.fail("argument \"index\" is out of range", .{})
    else
        null;
    ctx.ops.reparent(.{ .entity = entity, .parent = parent, .keep_world = keep_world, .index = index }) catch |err| return writeOpsError(out, err);
    if (index) |position| {
        return writeSentence(ctx, out, "Entity {d} was placed at position {d} among {s} (past the end means last; {s} its world transform). {s}", .{
            entity,
            position,
            if (parent != null) "its parent's children" else "the scene roots",
            if (keep_world) "keeping" else "not keeping",
            if (parent != null) "get_entity on the parent lists the order." else "zigame://scene lists the order as \"roots\".",
        });
    }
    if (parent) |value| {
        return writeSentence(ctx, out, "Entity {d} is now a child of {d} ({s} its world transform).", .{
            entity,
            value,
            if (keep_world) "keeping" else "not keeping",
        });
    }
    try writeSentence(ctx, out, "Entity {d} is now a root ({s} its world transform).", .{
        entity,
        if (keep_world) "keeping" else "not keeping",
    });
}

/// The `duplicate` tool.
pub fn duplicate(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("entities") orelse return args.fail("missing required argument \"entities\"", .{});
    const items = switch (value) {
        .array => |array| array.items,
        else => return args.fail("argument \"entities\" must be an array of entity ids", .{}),
    };
    if (items.len == 0) return args.fail("argument \"entities\" is empty", .{});
    const wanted = try ctx.arena.alloc(api.Entity, items.len);
    for (items, wanted) |item, *slot| {
        const number = switch (item) {
            .integer => |integer| integer,
            else => return args.fail("argument \"entities\" must be an array of entity ids", .{}),
        };
        if (number < 0 or number >= std.math.maxInt(api.Entity)) {
            return args.fail("argument \"entities\" holds something that is not an entity id", .{});
        }
        slot.* = @intCast(number);
    }
    const made = ctx.ops.duplicate(ctx.arena, wanted) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("entities");
    try json.write(made);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `transform` tool.
pub fn transform(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entities = try entityList(ctx, args, "entities");
    if (entities.len == 0) return args.fail("argument \"entities\" is empty", .{});
    const mode_text = (try args.optionalString("mode")) orelse "delta";
    const mode = std.meta.stringToEnum(api.TransformMode, mode_text) orelse
        return args.fail("argument \"mode\" must be delta or absolute", .{});
    const space_text = (try args.optionalString("space")) orelse "world";
    const space = std.meta.stringToEnum(api.TransformSpace, space_text) orelse
        return args.fail("argument \"space\" must be world or local", .{});
    const request: api.TransformRequest = .{
        .entities = entities,
        .mode = mode,
        .space = space,
        .position = if (args.get("position") != null) try requiredTriple(args, "position") else null,
        .rotation = if (args.get("rotation") != null) try requiredTriple(args, "rotation") else null,
        .scale = if (args.get("scale") != null) try requiredTriple(args, "scale") else null,
    };
    if (request.position == null and request.rotation == null and request.scale == null) {
        return args.fail("give at least one of \"position\", \"rotation\" or \"scale\"", .{});
    }
    ctx.ops.transform(request) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "{s} {d} entit{s} in {s} space. Nothing is checkpointed: call checkpoint when the change is finished.", .{
        if (mode == .delta) "Moved" else "Placed",
        entities.len,
        if (entities.len == 1) "y" else "ies",
        @tagName(space),
    });
}

/// The `select` tool.
pub fn select(ctx: Context, args: Args, out: *Stringify) CallError!void {
    // `filter` instead of `entities`: the scene tree's grammar picks them.
    if (try args.optionalString("filter")) |filter| {
        if (args.get("entities") != null) return args.fail("give entities or filter, not both", .{});
        ctx.ops.select(.{ .entities = &.{}, .filter = filter, .primary = try args.optionalEntity("primary") }) catch |err| return writeOpsError(out, err);
        const selection = ctx.ops.getSelection(ctx.arena) catch |err| return writeOpsError(out, err);
        return writeSentence(ctx, out, "Selected {d} entit{s} matching {s}; the editor's selection follows.", .{
            selection.entities.len,
            if (selection.entities.len == 1) "y" else "ies",
            filter,
        });
    }
    const entities = try entityList(ctx, args, "entities");
    const request: api.SelectRequest = .{
        .entities = entities,
        .primary = try args.optionalEntity("primary"),
    };
    ctx.ops.select(request) catch |err| return writeOpsError(out, err);
    if (entities.len == 0) return writeTextResult(out, "Selection cleared.");
    try writeSentence(ctx, out, "Selected {d} entit{s}; the editor's selection follows.", .{
        entities.len,
        if (entities.len == 1) "y" else "ies",
    });
}

/// The `get_selection` tool.
pub fn getSelection(ctx: Context, out: *Stringify) CallError!void {
    const selection = ctx.ops.getSelection(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeSelection(&json, selection);
    try writeTextResult(out, document.written());
}

/// The selection shape shared by the tool and the `zigame://selection` resource.
pub fn writeSelection(json: *Stringify, selection: api.SelectionResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("primary");
    try json.write(selection.primary);
    try json.objectField("entities");
    try json.beginArray();
    for (selection.entities, 0..) |entity, index| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(entity);
        try json.objectField("name");
        try json.write(if (index < selection.names.len) selection.names[index] else "");
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}
