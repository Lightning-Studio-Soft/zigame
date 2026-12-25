//! **`blend_shapes`** (docs/RENDERING.md → "Animation" → "Morph targets"): which
//! shapes a character's model has, by name, and which of them it wears by hand
//! (`BlendShapes`); and wear others.
//!
//! A refusal is an answer (`refused`), never an error, and changes nothing.
const std = @import("std");
const api = @import("api.zig");
const entity_ops = @import("entity_ops.zig");
const Session = @import("ops.zig").Session;
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const animation = @import("../animation/animation.zig");
const layer_names = @import("../animation/layer_names.zig");
const answer_budget = @import("../mcp/answer_budget.zig");

const Allocator = std.mem.Allocator;
const Entity = world_mod.Entity;
const World = world_mod.World;
const BlendShapes = components.BlendShapes;
const blend_shapes = components.blend_shapes_mod;
const Report = api.BlendShapesReport;
const Stringify = std.json.Stringify;

/// How deep under the entity asked for its model is looked for.
const max_depth = 8;

/// `blend_shapes`, the vtable entry.
pub fn opBlendShapes(ctx: *anyopaque, allocator: Allocator, request: api.BlendShapesRequest) api.Error!Report {
    return run(@ptrCast(@alignCast(ctx)), allocator, request, .person);
}

/// `blend_shapes` as the agent calls it (`Session.agentOps()`): while the game
/// plays, what it wears is worn in the world Stop restores as well.
pub fn opAgentBlendShapes(ctx: *anyopaque, allocator: Allocator, request: api.BlendShapesRequest) api.Error!Report {
    return run(@ptrCast(@alignCast(ctx)), allocator, request, .agent);
}

fn run(session: *Session, allocator: Allocator, request: api.BlendShapesRequest, door: enum { person, agent }) api.Error!Report {
    var report = Report{ .arena = try api.newArena(allocator), .entity = request.entity };
    errdefer api.freeArena(report.arena);
    answer(session, &report, &request, door == .agent) catch |err| switch (err) {
        error.Refused => {},
        else => |other| return other,
    };
    return report;
}

const Refusal = error{Refused} || api.Error;

/// Say why not. What it returns is the error to return.
fn refuse(report: *Report, comptime format: []const u8, args: anytype) Refusal {
    report.refused = std.fmt.allocPrint(report.arena.allocator(), format, args) catch return error.OutOfMemory;
    return error.Refused;
}

fn answer(session: *Session, report: *Report, request: *const api.BlendShapesRequest, by_agent: bool) Refusal!void {
    const arena = report.arena.allocator();
    const world = &session.world;
    if (!world.isAlive(request.entity)) return refuse(report, "there is no entity {d}", .{request.entity});
    const wearer = wearerOf(session, request.entity, 0) orelse
        return refuse(report, "entity {d} draws no model with shapes (blend shapes, morph targets), and nothing under it does", .{request.entity});
    report.entity = wearer.entity;
    report.name = try arena.dupe(u8, world.getName(wearer.entity) orelse "");
    report.model = try arena.dupe(u8, wearer.path);

    const wanted = try rowsIn(arena, report, wearer.model, request.shapes_json);
    if (wanted.len > 0 or request.only or request.replace != null) {
        const before = if (world.getComponent(wearer.entity, BlendShapes)) |there| there.* else BlendShapes{};
        const change = Change{ .rows = wanted, .only = request.only, .replace = request.replace };
        const after = change.on(&before) catch |err| return refuse(report, "{s}", .{blend_shapes.whyNot(err)});
        if (!std.meta.eql(before, after)) {
            world.setComponent(wearer.entity, BlendShapes, after) catch return error.OutOfMemory;
            report.changed = true;
            if (by_agent) try entity_ops.editSnapshot(session, wearer.entity, .{ .blend_shapes = &change });
        }
    }
    try describe(session, report, &wearer, request.filter);
    report.ok = true;
}

/// Who wears the shapes: the entity whose `MeshRenderer` draws a model that has some.
const Wearer = struct { entity: Entity, model: *const gltf.Model, path: []const u8 };

/// `entity`, or the first one under it that has shapes to wear.
fn wearerOf(session: *Session, entity: Entity, depth: usize) ?Wearer {
    const world = &session.world;
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        const path = asset_path.parseRef(renderer.getMesh()).path;
        if (asset_path.kindOf(path) == .gltf) if (session.animation_library.get(renderer.getMesh())) |entry| {
            if (mostInPart(&entry.model) > 0) return .{ .entity = entity, .model = &entry.model, .path = path };
        };
    }
    if (depth >= max_depth) return null;
    for (world.getChildren(entity) orelse return null) |child| if (wearerOf(session, child, depth + 1)) |found| return found;
    return null;
}

/// How many shapes the part of `model` with the most of them has.
pub fn mostInPart(model: *const gltf.Model) usize {
    var most: usize = 0;
    for (model.primitives) |*primitive| if (primitive.morph) |*morph| {
        most = @max(most, morph.targets.len);
    };
    return most;
}

const Row = struct { shape: []const u8, weight: f32 };

/// What a request does to the shapes an entity wears, here and in the scene that
/// Stop goes back to.
pub const Change = struct {
    rows: []const Row,
    only: bool,
    replace: ?bool,

    fn on(self: *const Change, before: *const BlendShapes) blend_shapes.SetError!BlendShapes {
        var worn = before.*;
        if (self.only) worn.clear();
        if (self.replace) |replace| worn.replace = replace;
        worn.tidy();
        // What is taken off first makes room for what comes.
        for ([_]bool{ true, false }) |off| for (self.rows) |row| {
            if ((row.weight == 0) == off) try worn.setTidy(row.shape, row.weight);
        };
        return worn;
    }

    /// Do it to the same entity of `scene`.
    pub fn again(self: *const Change, scene: *World, entity: Entity) error{OutOfMemory}!void {
        const before = if (scene.getComponent(entity, BlendShapes)) |there| there.* else BlendShapes{};
        // One too many for the scene stays the running game's.
        const after = self.on(&before) catch return;
        scene.setComponent(entity, BlendShapes, after) catch return error.OutOfMemory;
    }
};

/// The rows of `text`, each a shape the model has.
fn rowsIn(arena: Allocator, report: *Report, model: *const gltf.Model, text: []const u8) Refusal![]const Row {
    if (text.len == 0) return &.{};
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(report, "shapes is a JSON object like {{\"Smile\": 0.4, \"JawOpen\": 0.1}}", .{}),
    };
    if (value != .object) return refuse(report, "shapes is a JSON object like {{\"Smile\": 0.4, \"JawOpen\": 0.1}}", .{});
    const rows = try arena.alloc(Row, value.object.count());
    const most = mostInPart(model);
    for (rows, value.object.keys(), value.object.values()) |*row, name, weight| {
        row.* = .{ .shape = name, .weight = switch (weight) {
            .null => 0,
            .integer => |number| @floatFromInt(number),
            .float => |number| @floatCast(number),
            else => return refuse(report, "how much of \"{s}\" is worn is a number: 0 is none of it, 1 all", .{name}),
        } };
        if (model.shapes.find(name) != null) continue;
        if (blend_shapes.numberOf(name)) |number| {
            if (number < most) continue;
            return refuse(report, "no part of {s} has a shape {d}: the most one has is {d}, counted from 0", .{ report.model, number, most });
        }
        if (model.shapes.list.len == 0) return refuse(report, "{s} names none of its shapes: say a shape's number, 0 to {d}", .{ report.model, most - 1 });
        const near = layer_names.nearestShape(model, name) orelse return refuse(report, "{s} has no shape called \"{s}\": blend_shapes with the entity alone lists them", .{ report.model, name });
        return refuse(report, "{s} has no shape called \"{s}\" (did you mean \"{s}\"?)", .{ report.model, name, near });
    }
    return rows;
}

fn describe(session: *Session, report: *Report, wearer: *const Wearer, filter: []const u8) error{OutOfMemory}!void {
    const arena = report.arena.allocator();
    const model = wearer.model;
    const most = mostInPart(model);
    report.shape_count = @intCast(model.shapes.list.len);
    report.most_in_part = @intCast(most);
    report.held_back = !session.world.wears_every_shape and most > animation.morph.first_shapes;
    var names: std.ArrayList([]const u8) = .empty;
    for (model.shapes.list) |name| if (answer_budget.matches(name, filter)) try names.append(arena, try arena.dupe(u8, name));
    report.shapes = names.items;
    const worn = session.world.getComponent(wearer.entity, BlendShapes) orelse return;
    report.replace = worn.replace;
    const rows = try arena.alloc(api.ShapeWorn, worn.list().len);
    for (rows, worn.list()) |*row, *from| {
        const name = from.getShape();
        const known = model.shapes.find(name) != null or if (from.number()) |number| number < most else false;
        row.* = .{ .shape = try arena.dupe(u8, name), .weight = from.weight, .known = known };
    }
    report.worn = rows;
}

/// How the shapes stand, in words; without `detail` no more of them than an agent
/// reads at a time.
pub fn writeText(writer: *std.Io.Writer, report: *const Report, detail: bool) std.Io.Writer.Error!void {
    try writer.print("{s} (entity {d}), {s}: ", .{ report.name, report.entity, report.model });
    if (report.shape_count == 0) {
        try writer.print("{d} shape{s} without names, worn by number from 0\n", .{ report.most_in_part, if (report.most_in_part == 1) "" else "s" });
    } else try writer.print("{d} shape{s}\n", .{ report.shape_count, if (report.shape_count == 1) "" else "s" });
    if (report.held_back) try writer.print("Clips, the file and a Morph reach the first {d} shapes of a part here, as in zigame 1.0: `zigame behaviour <dir> on wear_every_shape` has them reach all. What is worn by hand reaches all either way.\n", .{animation.morph.first_shapes});
    var room: usize = if (detail) std.math.maxInt(usize) else answer_budget.rows_chars;
    if (report.worn.len > 0 or report.replace) {
        try writer.print("worn by hand{s}:", .{if (report.replace) ", in place of what clips and the file wear" else ""});
        for (report.worn, 0..) |*row, index| {
            if (row.shape.len + 40 > room) {
                try writer.print(" and {d} more (detail lists them)", .{report.worn.len - index});
                break;
            }
            room -= row.shape.len + 16;
            try writer.print("{s} {s} {d}{s}", .{ if (index > 0) "," else "", row.shape, rounded(row.weight), if (row.known) "" else " (the model has none of that name)" });
        }
        try writer.writeByte('\n');
    }
    if (report.shapes.len == 0) return;
    try writer.writeAll("its shapes:");
    for (report.shapes, 0..) |name, index| {
        if (name.len + 2 > room) {
            try writer.print(" and {d} more (filter narrows them down, detail lists all)", .{report.shapes.len - index});
            break;
        }
        room -= name.len + 2;
        try writer.print("{s} {s}", .{ if (index > 0) "," else "", name });
    }
    try writer.writeByte('\n');
}

/// The whole report as JSON, for `--json`.
pub fn writeJson(json: *Stringify, report: *const Report) Stringify.Error!void {
    try json.beginObject();
    inline for (.{ "ok", "refused", "entity", "name", "model", "shape_count", "most_in_part", "replace", "held_back", "changed", "shapes" }) |field| {
        try json.objectField(field);
        try json.write(@field(report, field));
    }
    try json.objectField("worn");
    try json.beginArray();
    for (report.worn) |*row| {
        try json.beginObject();
        try json.objectField("shape");
        try json.write(row.shape);
        try json.objectField("weight");
        try json.write(rounded(row.weight));
        try json.objectField("known");
        try json.write(row.known);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// Three places are more than anybody sees of a shape.
fn rounded(weight: f32) f64 {
    return @round(@as(f64, weight) * 1000) / 1000;
}

test {
    _ = @import("shape_ops_tests.zig");
}
