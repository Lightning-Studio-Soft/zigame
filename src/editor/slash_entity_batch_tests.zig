//! **`/get_entities` and `/edit_entities`**: the chat's door to the batch
//! tools builds the arguments the agent would send (docs/PROJECT_FORMAT.md →
//! "Many entities in one call").
const std = @import("std");
const api = @import("../ops/api.zig");
const slash = @import("slash_commands.zig");

const expectEqualStrings = std.testing.expectEqualStrings;

const scene = [_]api.EntitySummary{
    .{ .id = 3, .name = "Cue", .components = &.{} },
    .{ .id = 4, .name = "Eight ball", .components = &.{} },
};

/// `/<line>` as `tool {json}` or `problem: …`, allocated in `arena`.
fn built(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    const parts = slash.splitLine(line).?;
    const command = slash.find(parts.name).?;
    var entities: slash.Entities = .{ .list = &scene };
    return switch (try slash.build(arena, command, parts.tail, &entities)) {
        .call => |call| blk: {
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.print("{s} ", .{call.tool});
            try std.json.Stringify.value(std.json.Value{ .object = call.arguments }, .{}, &out.writer);
            break :blk out.written();
        },
        .problem => |problem| try std.fmt.allocPrint(arena, "problem: {s}", .{problem}),
        .help => "help",
        .words => "words",
    };
}

test "/get_entities takes ids or names and the command line's narrowing flags; /edit_entities a JSON list of rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings("get_entities {\"entities\":[3,4]}", try built(arena, "/get_entities 3 4"));
    try expectEqualStrings("get_entities {\"entities\":[3,4]}", try built(arena, "/get_entities Cue,4"));
    try expectEqualStrings(
        "get_entities {\"filter\":\"ball\",\"component\":\"RigidBody\",\"components\":[\"Transform\",\"Collider\"]}",
        try built(arena, "/get_entities --filter ball --component RigidBody --components Transform,Collider"),
    );
    try expectEqualStrings(
        "edit_entities {\"edits\":[{\"entity\":3,\"component\":\"Transform\",\"fields\":{\"position\":[0,1,0]}},{\"do\":\"destroy\",\"entity\":4}]}",
        try built(arena, "/edit_entities [{\"entity\":3,\"component\":\"Transform\",\"fields\":{\"position\":[0,1,0]}},{\"do\":\"destroy\",\"entity\":4}]"),
    );
    // A list may destroy, so it asks first, as /destroy does; reading never asks.
    try std.testing.expect(slash.needsConfirmation(slash.find("edit_entities").?));
    try std.testing.expect(!slash.needsConfirmation(slash.find("get_entities").?));
}
