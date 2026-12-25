//! The flags of an effect behind a `/` command: each is passed on, or refused
//! by its name where it does nothing.
const std = @import("std");
const slash = @import("slash_commands.zig");

const testing = std.testing;

/// What `line` becomes: the tool with its arguments, or what is wrong with it.
fn built(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    const parts = slash.splitLine(line).?;
    var entities: slash.Entities = .{ .list = &.{} };
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (try slash.build(arena, slash.find(parts.name).?, parts.tail, &entities)) {
        .call => |call| {
            try out.writer.print("{s} ", .{call.tool});
            try std.json.Stringify.value(std.json.Value{ .object = call.arguments }, .{}, &out.writer);
        },
        .problem => |problem| try out.writer.print("problem: {s}", .{problem}),
        else => return error.TestUnexpectedResult,
    }
    return out.written();
}

test "effects: every flag of an effect typed after a / command reaches the tool" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "/make_effect a big fire --name boss --replace", "make_effect {\"words\":\"a big fire\",\"name\":\"boss\",\"replace\":true}" },
        .{ "/make_effect a portal --like vortex --no-strip", "make_effect {\"words\":\"a portal\",\"like\":\"vortex\",\"strip\":false}" },
        .{ "/make_effect a portal --set size=2 --set \"color=#3388ff speed=0.5\"", "make_effect {\"words\":\"a portal\",\"settings\":\"size=2 color=#3388ff speed=0.5\"}" },
        .{ "/effect_strip fire --simple --light night --motion swing --seed 3", "effect_strip {\"name\":\"fire\",\"light\":\"night\",\"motion\":\"swing\",\"seed\":3,\"simple\":true}" },
        .{ "/effect_strip fire --set size=2 --size 320x240 --lift 1.5 --frames 4 --seconds 2", "effect_strip {\"name\":\"fire\",\"settings\":\"size=2\",\"frames\":4,\"seconds\":2,\"width\":320,\"height\":240,\"lift\":1.5}" },
        .{ "/bake_effect my_fire --side 64 --sheet 8x4 --fluid flames --start 0.5", "bake_effect {\"name\":\"my_fire\",\"fluid\":\"flames\",\"columns\":8,\"rows\":4,\"side\":64,\"from\":0.5}" },
        // What another command's flag is called is that command's own.
        .{ "/play_look 30 --sheet", "play_look {\"moments\":[\"30\"],\"sheet\":true}" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqualStrings(case[1], try built(arena, case[0]));
    }
}

test "effects: a flag of an effect after another / command is refused by its name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "/spawn Cube --light night", "problem: --light does nothing for /spawn" },
        .{ "/spawn Cube --replace", "problem: --replace does nothing for /spawn" },
        .{ "/spawn Cube --sheet 8x8", "problem: --sheet does nothing for /spawn" },
        .{ "/bake_effect my_fire --light night", "problem: --light does nothing for /bake_effect" },
        .{ "/effect_strip fire --like portal", "problem: --like does nothing for /effect_strip" },
        .{ "/effects fire --simple", "problem: --simple does nothing for /effects" },
        .{ "/bake_effect my_fire --side wide", "problem: invalid option value" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expect(std.mem.startsWith(u8, try built(arena, case[0]), case[1]));
    }
}
