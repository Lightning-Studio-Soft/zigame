//! **`zigame copies <dir> ls|place|remove <id>`**: the command-line door of `list_copies` and `edit_copies`
//! (docs/RENDERING.md → "Many copies of a model"). Core tier, like `planet_command.zig`: `game_commands.zig` opens the
//! session and hands its `api.Ops` here.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("../mcp/tools.zig");
const Invocation = @import("args.zig").Invocation;

const Writer = std.Io.Writer;

pub const exit_ok: u8 = 0;
/// Nothing was changed or told; the reason is printed.
pub const exit_failure: u8 = 1;

/// What the words ask for, or null when one is missing: which one is printed.
pub fn requestOf(arena: std.mem.Allocator, invocation: *const Invocation, entity: api.Entity, out: *Writer) (std.mem.Allocator.Error || Writer.Error)!?api.CopiesRequest {
    const action = invocation.copies_action.?;
    const at = invocation.at_position orelse {
        if (action == .ls and invocation.radius == null) return .{ .entity = entity, .most_listed = rowsOf(invocation) };
        try out.print("{s} needs --at x,y,z (metres in the level)\n", .{if (action == .ls) "--radius" else @tagName(action)});
        return null;
    };
    return switch (action) {
        .ls => .{ .entity = entity, .most_listed = rowsOf(invocation), .around = .{ .center = at, .radius = invocation.radius orelse std.math.inf(f32) } },
        .remove => .{ .entity = entity, .nearest_only = invocation.radius == null, .remove = .{ .center = at, .radius = invocation.radius orelse api.CopiesRequest.reach } },
        .place => .{ .entity = entity, .standing = invocation.standing, .place = try arena.dupe(api.Copy, &.{.{
            .position = at,
            .rotation = .{ 0, invocation.turn_degrees orelse 0, 0 },
            .scale = @splat(if (invocation.scale_given) invocation.scale.? else 1),
        }}) },
    };
}

fn rowsOf(invocation: *const Invocation) u32 {
    return @intCast(@min(invocation.limit orelse 1000, std.math.maxInt(u32)));
}

/// Ask for it and print the answer.
pub fn run(ops: api.Ops, arena: std.mem.Allocator, request: api.CopiesRequest, json: bool, out: *Writer) (api.Error || Writer.Error)!u8 {
    const result = try ops.copies(arena, request);
    defer result.deinit();
    if (result.refused.len > 0) {
        try out.print("zigame: {s}\n", .{result.refused});
        return exit_failure;
    }
    if (json) {
        var document: std.json.Stringify = .{ .writer = out };
        try tools.writeCopies(&document, &result);
        try out.writeAll("\n");
        return exit_ok;
    }
    if (request.most_listed == 0) {
        if (result.placed > 0) try out.print("placed {d} in {s}: {d} now\n", .{ result.placed, result.file, result.total });
        if (request.remove != null) try out.print("removed {d} from {s}: {d} now\n", .{ result.removed, result.file, result.total });
        return exit_ok;
    }
    try out.print("{s}: {d} copies", .{ result.file, result.total });
    if (result.found != result.total) try out.print(", {d} within the radius", .{result.found});
    try out.writeAll("\n");
    for (result.rows) |*copy| try out.print("{d:>7}  at {d:.2}, {d:.2}, {d:.2}  turned {d:.0}, {d:.0}, {d:.0}  size {d:.2}, {d:.2}, {d:.2}\n", .{
        copy.index,
        copy.position[0],
        copy.position[1],
        copy.position[2],
        copy.rotation[0],
        copy.rotation[1],
        copy.rotation[2],
        copy.scale[0],
        copy.scale[1],
        copy.scale[2],
    });
    if (result.found > result.rows.len) try out.print("and {d} more (--limit)\n", .{result.found - result.rows.len});
    return exit_ok;
}

test {
    _ = @import("copies_command_tests.zig");
}
