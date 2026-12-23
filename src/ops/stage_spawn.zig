//! **A stage's model stands in the scene at once** (docs/ASSETS.md → "Side by
//! side"): `spawn` on a shipped Blender stage is a row of `place`'s, or a list
//! of them, and what they draw is the `.glb` that stage writes. The entities
//! are made when the stage starts: whoever watches sees the scene fill from the
//! first minute, and a camera, a controller or a script has its entity while
//! Blender works. Until the file is in, the renderer draws a plain box of about
//! its size there (`Renderer.expectAsset`).
//!
//! **A stage sent again only makes its model again**: when an entity of the
//! open scene draws it already, nothing is added and nothing is moved.
//!
//! **A model that will not come** (the stage failed, or was stopped) leaves its
//! entities in the scene, drawn by nothing: `leftWithout` names them.
const std = @import("std");
const api = @import("api.zig");
const blender_news = @import("blender_news.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("ops.zig");
const place_ops = @import("place_ops.zig");

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Session = ops_mod.Session;
const Value = std.json.Value;

/// What `stand` did.
pub const Stood = struct {
    /// Why nothing was made ("" when it was): the stage is not started.
    refused: []const u8 = "",
    /// The new entities, a row each.
    entities: []const Entity = &.{},
    /// Why none was needed ("" otherwise).
    note: []const u8 = "",
};

/// Stand the model `request`'s stage writes, `asset`, in the open scene, as
/// `request.spawn_json` says. The answer is `arena`'s.
pub fn stand(session: *Session, arena: Allocator, request: api.BlenderRunRequest, asset: []const u8) api.Error!Stood {
    if (request.stage.len == 0) return .{ .refused = "spawn: it stands a shipped stage's model; a script's own goes in with spawn or place once it is made" };
    if (asset.len == 0) return .{ .refused = try std.fmt.allocPrint(arena, "spawn: {s} is not exported (its .export.json says so), so there is no model to stand in the scene", .{request.file}) };
    const given = std.json.parseFromSliceLeaky(Value, arena, request.spawn_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = not_rows },
    };
    const rows: []const Value = switch (given) {
        .object => try arena.dupe(Value, &.{given}),
        .array => |list| list.items,
        else => return .{ .refused = not_rows },
    };
    if (drawnBy(session, asset)) |entity| {
        return .{ .note = try std.fmt.allocPrint(arena, "entity {d} draws it already: nothing was added", .{entity}) };
    }
    const name = try modelName(arena, request);
    const made = try arena.alloc(Value, rows.len);
    for (rows, made, 1..) |row, *slot, number| {
        if (row != .object) return .{ .refused = not_rows };
        slot.* = try rowOf(arena, row.object, .{
            .name = if (rows.len == 1) name else try std.fmt.allocPrint(arena, "{s} {d}", .{ name, number }),
            .mesh = asset,
            .clip = clipOf(arena, request),
        });
    }
    const placed = try place_ops.opPlace(session, arena, .{
        .entities_json = try std.json.Stringify.valueAlloc(arena, made, .{}),
        .checkpoint = false,
    });
    if (placed.refused.len > 0) return .{ .refused = try std.fmt.allocPrint(arena, "spawn: {s}", .{placed.refused}) };
    return .{ .entities = placed.roots };
}

const not_rows = "spawn: give where it stands, {\"name\": \"Fox\", \"position\": [0, 0, 0]}, or a list of such rows for copies of it";

const Defaults = struct { name: []const u8, mesh: []const u8, clip: ?[]const u8 };

/// The row as `place` takes it: what it leaves out filled in, and `standing`
/// left out, because a stage's model stands on its origin.
fn rowOf(arena: Allocator, given: std.json.ObjectMap, defaults: Defaults) error{OutOfMemory}!Value {
    var row = try given.clone(arena);
    _ = row.orderedRemove("standing");
    if (row.get("name") == null) try row.put(arena, "name", .{ .string = defaults.name });
    const own = row.get("components") orelse Value{ .object = .empty };
    // Not an object: `place` says so.
    if (own != .object) return .{ .object = row };
    var worn = try own.object.clone(arena);
    if (row.get("position") == null and worn.get("Transform") == null) try row.put(arena, "position", try originOf(arena));
    var drawn: std.json.ObjectMap = if (worn.get("MeshRenderer")) |mesh| (if (mesh == .object) try mesh.object.clone(arena) else .empty) else .empty;
    try drawn.put(arena, "mesh", .{ .string = defaults.mesh });
    try worn.put(arena, "MeshRenderer", .{ .object = drawn });
    if (defaults.clip) |clip| {
        if (worn.get("Animator") == null) {
            var animator: std.json.ObjectMap = .empty;
            try animator.put(arena, "clip", .{ .string = clip });
            try worn.put(arena, "Animator", .{ .object = animator });
        }
    }
    try row.put(arena, "components", .{ .object = worn });
    return .{ .object = row };
}

fn originOf(arena: Allocator) error{OutOfMemory}!Value {
    var lanes = std.json.Array.init(arena);
    try lanes.appendNTimes(.{ .integer = 0 }, 3);
    return .{ .array = lanes };
}

/// What the entity is called when its row does not say: the model's own name
/// in the file, else the file's.
fn modelName(arena: Allocator, request: api.BlenderRunRequest) error{OutOfMemory}![]const u8 {
    const params = std.json.parseFromSliceLeaky(Value, arena, request.params_json, .{}) catch Value{ .null = {} };
    if (params == .object) if (params.object.get("name")) |name| if (name == .string and name.string.len > 0) return name.string;
    const stem = try arena.dupe(u8, std.fs.path.stem(std.fs.path.basenamePosix(request.file)));
    if (stem.len == 0) return "Model";
    stem[0] = std.ascii.toUpper(stem[0]);
    return stem;
}

/// The clip a model that moves starts in: `idle`, when the stage makes one.
fn clipOf(arena: Allocator, request: api.BlenderRunRequest) ?[]const u8 {
    if (!std.mem.eql(u8, request.stage, "creature")) return null;
    const params = std.json.parseFromSliceLeaky(Value, arena, request.params_json, .{}) catch return "idle";
    const clips = (if (params == .object) params.object.get("clips") else null) orelse return "idle";
    if (clips != .array) return "idle";
    for (clips.array.items) |clip| if (clip == .string and std.mem.eql(u8, clip.string, "idle")) return "idle";
    return null;
}

/// An entity of the open scene that draws `asset`, whole or one node of it.
fn drawnBy(session: *const Session, asset: []const u8) ?Entity {
    for (session.world.entitiesWith(components.MeshRenderer)) |entity| {
        if (draws(session, entity, asset)) return entity;
    }
    return null;
}

fn draws(session: *const Session, entity: Entity, asset: []const u8) bool {
    const renderer = session.world.getComponent(entity, components.MeshRenderer) orelse return false;
    const mesh = renderer.getMesh();
    return std.mem.startsWith(u8, mesh, asset) and (mesh.len == asset.len or mesh[asset.len] == '#');
}

/// Most entities `leftWithout` names, and the longest name it writes out.
const most_named = 3;
const longest_name = 40;

/// Who draws one of `models` that is not on disk, in a sentence for the agent
/// whose job was to make it; "" when nobody does. The answer is `arena`'s.
pub fn leftWithout(session: *const Session, arena: Allocator, models: []const []const u8) error{OutOfMemory}![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const out = &text.writer;
    var count: usize = 0;
    for (models) |model| {
        if (model.len == 0 or session.project.exists(model)) continue;
        for (session.world.entitiesWith(components.MeshRenderer)) |entity| {
            if (!draws(session, entity, model)) continue;
            count += 1;
            if (count > most_named) continue;
            const name = blender_news.cut(session.world.getName(entity) orelse "", longest_name);
            out.print("{s}{s}{s}entity {d}{s}", .{ if (count > 1) ", " else "", name, if (name.len > 0) " (" else "", entity, if (name.len > 0) ")" else "" }) catch return error.OutOfMemory;
        }
    }
    if (count == 0) return "";
    if (count > most_named) out.print(" and {d} more", .{count - most_named}) catch return error.OutOfMemory;
    out.writeAll(if (count == 1)
        " stands in the scene without its model: make it again, or destroy the entity."
    else
        " stand in the scene without their model: make it again, or destroy them.") catch return error.OutOfMemory;
    return text.written();
}

test {
    _ = @import("stage_spawn_tests.zig");
}
