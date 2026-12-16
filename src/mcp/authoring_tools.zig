//! The MCP handlers for the authoring doors run 6 lacked (docs/GAME_QUALITY.md):
//! `aim`, `place` and `make_texture`. Each is one `ops` call; the answers stay lean.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeOpsError = tool_args.writeOpsError;
const writeSentence = tool_args.writeSentence;
const writeErrorText = tool_args.writeErrorText;

/// `aim`: turn an entity to look at a point or another entity.
pub fn aim(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.requiredEntity("entity");
    const at = try args.optionalVec3("at");
    const target = try args.optionalEntity("target");
    if (at == null and target == null) return args.fail("give at (a world point [x, y, z]) or target (an entity id)", .{});
    if (at != null and target != null) return args.fail("give at or target, not both", .{});
    const aimed = ctx.ops.aim(.{
        .entity = entity,
        .at = at,
        .target = target,
        .flat = try args.optionalBool("flat") orelse false,
    }) catch |err| switch (err) {
        error.InvalidField => return writeErrorText(out, "aim: there is no way to look -- the point is where the entity stands (or straight above or below it with flat), or the target is the entity itself"),
        else => return writeOpsError(out, err),
    };
    try writeSentence(ctx, out, "Entity {d} now faces yaw {d:.1}, pitch {d:.1} degrees (rotation [{d:.4}, {d:.4}, {d:.4}, {d:.4}]).", .{
        entity,
        aimed.yaw,
        aimed.pitch,
        aimed.rotation[0],
        aimed.rotation[1],
        aimed.rotation[2],
        aimed.rotation[3],
    });
}

/// Roots listed by id in a `place` answer up to this many; past it, the first and last.
const max_listed_roots = 24;

/// `place`: a table of entities and prefab instances into a scene in one call.
pub fn place(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entities = (try args.optionalJson("entities")) orelse return args.fail("missing required argument \"entities\" (an array of rows)", .{});
    var placed = ctx.ops.place(ctx.arena, .{
        .scene = (try args.optionalString("scene")) orelse "",
        .group = (try args.optionalString("group")) orelse "",
        .clear = (try args.optionalBool("clear")) orelse false,
        .entities_json = entities,
    }) catch |err| return writeOpsError(out, err);
    defer placed.deinit();
    if (placed.refused.len > 0) {
        const text = try std.fmt.allocPrint(ctx.arena, "Nothing was placed: {s}", .{placed.refused});
        return writeErrorText(out, text);
    }
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    const writer = &text.writer;
    writer.print("Placed {d} row(s), {d} entities, in {s}", .{ placed.rows, placed.entities, placed.scene }) catch return error.OutOfMemory;
    if (placed.removed > 0) writer.print(", after removing {d}", .{placed.removed}) catch return error.OutOfMemory;
    writer.writeAll(if (placed.live) " (loaded; saved)" else " (not loaded; the file written)") catch return error.OutOfMemory;
    if (placed.roots.len > 0) {
        writer.writeAll(if (placed.live) ". Ids: " else ". Ids in the file: ") catch return error.OutOfMemory;
        if (placed.roots.len <= max_listed_roots) {
            for (placed.roots, 0..) |root, index| writer.print("{s}{d}", .{ if (index == 0) "" else ", ", root }) catch return error.OutOfMemory;
        } else {
            writer.print("{d} … {d}", .{ placed.roots[0], placed.roots[placed.roots.len - 1] }) catch return error.OutOfMemory;
        }
    }
    if (placed.commit.len > 0) writer.print(". Checkpoint {s}.", .{placed.commit[0..@min(placed.commit.len, 8)]}) catch return error.OutOfMemory else writer.writeAll(".") catch return error.OutOfMemory;
    try tool_args.writeTextResult(out, text.written());
}

/// `make_texture`: a small PNG drawn by the engine, credited as made.
pub fn makeTexture(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var request: api.MakeTextureRequest = .{
        .shape = try args.requiredString("shape"),
        .size = try args.optionalU32("size", 64),
        .softness = try args.optionalF32("softness", 0.5),
        .points = try args.optionalU32("points", 4),
        .seed = try args.optionalU32("seed", 1),
        .path = (try args.optionalString("path")) orelse "",
    };
    if (args.get("color")) |value| {
        const items = switch (value) {
            .array => |array| array.items,
            else => return args.fail("argument \"color\" must be [r, g, b] or [r, g, b, a], each 0-1", .{}),
        };
        if (items.len != 3 and items.len != 4) return args.fail("argument \"color\" must be [r, g, b] or [r, g, b, a], each 0-1", .{});
        for (items, 0..) |item, index| request.color[index] = switch (item) {
            .float => |number| @floatCast(number),
            .integer => |number| @floatFromInt(number),
            else => return args.fail("argument \"color\" must be [r, g, b] or [r, g, b, a], each 0-1", .{}),
        };
    }
    const made = ctx.ops.makeTexture(ctx.arena, request) catch |err| return writeOpsError(out, err);
    defer made.deinit();
    if (made.refused.len > 0) {
        const text = try std.fmt.allocPrint(ctx.arena, "Nothing was made: {s}", .{made.refused});
        return writeErrorText(out, text);
    }
    try writeSentence(ctx, out, "{s} {s} ({d}x{d} px, the shape covers {d:.0}%, {d} bytes){s}.", .{
        if (made.remade) "Made again:" else "Made",
        made.path,
        made.width,
        made.height,
        made.coverage * 100,
        made.bytes,
        if (made.credited) ", credited as made for this game" else "",
    });
}
