//! `zigame nav <dir> report`: what of the start scene can be walked on, and
//! how its agents do (the `nav_report` op, docs/NAVIGATION.md → "Seeing it").
//! A fresh process opens the scene stopped, where every agent's way is tried;
//! `--frames N` plays it N frames first and tells the agents as they are then.
//!
//! `zigame nav <dir> route <id|x,y,z> <id|x,y,z>`: the way from one place or
//! entity to another, or why there is none (the `nav_route` op).
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const mcp_tools = @import("../mcp/tools.zig");
const words = @import("../nav/words.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const at = words.at;

pub fn runNav(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const action = invocation.nav_action.?;
    var ends: [2]End = undefined;
    if (action == .route) for (&ends, invocation.rest()[0..2]) |*end, text| {
        end.* = End.read(text) orelse {
            try out.print("zigame: a way goes from and to an entity's id or a place x,y,z, not \"{s}\"\n", .{text});
            return commands.exit_usage;
        };
    };
    if (action == .route and hasTwoWalkers(ends[0], invocation.entity)) {
        try out.writeAll("zigame: the way of an entity begins where it stands. For the way of --entity from somewhere else give that place as x,y,z, and for the way of the entity named first leave --entity out\n");
        return commands.exit_usage;
    }
    const session = (try command_session.openScene(init, invocation.dir.?, out)) orelse return commands.exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const map: api.NavMapRequest = .{ .out = invocation.out, .allow_outside_project = true, .floor = invocation.nav.floor };
    var document: Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &document.writer };
    switch (action) {
        .report => {
            const frames = invocation.frames orelse 0;
            if (frames > 0) session.ops().step(frames) catch |err| return command_session.describeOpsError(err, out);
            const report = session.ops().navReport(arena, .{
                .entity = invocation.entity,
                .near = invocation.at_position,
                .reach = invocation.radius orelse 40,
                .map = map,
            }) catch |err| return command_session.describeOpsError(err, out);
            if (invocation.json) try mcp_tools.writeNavReport(&json, report, .{ .detail = true }) else try writeReport(out, &report);
        },
        .route => {
            const own = &invocation.nav;
            const way = session.ops().navRoute(arena, .{
                .entity = invocation.entity orelse ends[0].entity,
                .from = ends[0].place,
                .to = ends[1].place,
                .target = ends[1].entity,
                .radius = invocation.radius orelse 0,
                .height = own.height orelse 0,
                .jump_far = own.jump_far,
                .jump_up = own.jump_up,
                .drop = own.drop,
                .map = map,
            }) catch |err| return command_session.describeOpsError(err, out);
            if (invocation.json) try mcp_tools.writeNavRoute(&json, way, null) else try writeRoute(out, &way);
        },
    }
    if (invocation.json) try out.print("{s}\n", .{document.written()});
    return commands.exit_ok;
}

/// One end of a way: an entity's id, or a place.
const End = struct {
    entity: ?api.Entity = null,
    place: ?[3]f32 = null,

    fn read(text: []const u8) ?End {
        if (std.fmt.parseInt(api.Entity, text, 10)) |entity| return .{ .entity = entity } else |_| {}
        const place = args_mod.vec3Value(text) catch return null;
        return .{ .place = place };
    }
};

/// Whether the way is to begin at one entity and `--entity` names who walks it
/// as well.
fn hasTwoWalkers(begin: End, walker: ?api.Entity) bool {
    return begin.entity != null and walker != null;
}

/// The report as lines a person reads.
fn writeReport(out: *Writer, report: *const api.NavReport) !void {
    for (report.meshes) |*mesh| {
        try out.print("Ground for a radius of {d:.2} m and a height of {d:.2} m (steps {d:.2} m, slopes {d:.0} degrees): {d:.0} m2 in {d} polygons, {d} tiles, {d} KB\n", .{
            mesh.radius, mesh.height, mesh.step_height, mesh.max_slope_deg, mesh.square_metres, mesh.polygons, mesh.tiles, mesh.bytes / 1024,
        });
        var some = false;
        for (mesh.links, api.nav_link_kinds) |count, kind| {
            if (count == 0) continue;
            try out.print("{s}{d} {s}", .{ if (some) ", " else "  links: ", count, kind });
            some = true;
        }
        if (some) try out.writeAll("\n");
        for (mesh.islands, 1..) |*island, number| {
            try out.print("  island {d}: {d:.0} m2 round {f}, from {f} to {f}, {d} links\n", .{ number, island.square_metres, at(island.place), at(island.low), at(island.high), island.links });
        }
        if (mesh.island_count > mesh.islands.len) try out.print("  and {d} smaller islands\n", .{mesh.island_count - mesh.islands.len});
    }
    if (report.cut) try out.writeAll("The level goes on past what was looked at: --at x,y,z and --radius M name another part\n");
    try out.print("{d} agent(s)", .{report.agent_count});
    var some = false;
    for (report.states, api.nav_states) |count, name| {
        if (count == 0) continue;
        try out.print("{s}{d} {s}", .{ if (some) ", " else ": ", count, name });
        some = true;
    }
    if (report.ticks > 1) try out.print("; {d:.3} ms a tick, {d:.3} ms the longest", .{ report.mean_ms, report.worst_ms });
    try out.writeAll("\n");
    for (report.agents) |*row| {
        try out.print("  {d} \"{s}\" is {s} at {f}", .{ row.entity, row.name, row.state, at(row.place) });
        if (row.goal) |goal| try out.print(", {d:.1} m from {f}", .{ row.left, at(goal) });
        if (report.meshes.len > 1) try out.print(", ground {d}", .{row.mesh});
        if (row.island > 0) try out.print(", island {d}", .{row.island});
        if (row.why.len > 0) try out.print(": {s}", .{row.why});
        try out.writeAll("\n");
        for (row.places) |*place| {
            try out.print("    {f}: ", .{at(place.place)});
            if (place.reached) try out.print("{d:.1} m\n", .{place.metres}) else try out.print("not reached, {s}\n", .{place.why});
        }
    }
    if (report.unexplained > 0) try out.print("For {d} of them the reason was not looked for, as that takes long: --entity <id> tells why no way leads there for one\n", .{report.unexplained});
    if (report.map) |*map| try writeMap(out, map);
}

/// The way as lines a person reads.
fn writeRoute(out: *Writer, way: *const api.NavRoute) !void {
    if (way.from) |from| {
        const to = way.to orelse from;
        try out.print("{s} from {f} to {f}: {d:.1} m\n", .{ if (way.reached) "The way" else "As near as it gets", at(from), at(to), way.metres });
    }
    if (way.why.len > 0) try out.print("  it does not get there: {s}\n", .{way.why});
    for (way.corners) |*corner| try out.print("  {s} to {f}\n", .{ corner.how, at(corner.place) });
    if (way.map) |*map| try writeMap(out, map);
}

fn writeMap(out: *Writer, map: *const api.NavMap) !void {
    try out.print("{s}: {d} x {d}, x {d:.1} to {d:.1} to the right, {s} {d:.1} to {d:.1} down\n", .{ map.path, map.width, map.height, map.upper_left[0], map.lower_right[0], if (map.from_the_side) "y" else "z", map.upper_left[1], map.lower_right[1] });
}

test "nav: a way's ends are an id or a place" {
    try std.testing.expectEqualDeep(@as(?End, .{ .entity = 12 }), End.read("12"));
    try std.testing.expectEqualDeep(@as(?End, .{ .place = .{ -6, 0.5, 2 } }), End.read("-6,0.5,2"));
    try std.testing.expectEqual(@as(?End, null), End.read("door"));
    try std.testing.expectEqual(@as(?End, null), End.read("1,2"));
}

test "nav: a way that begins at an entity takes no other one for the walk" {
    try std.testing.expect(hasTwoWalkers(End.read("12").?, 7));
    try std.testing.expect(!hasTwoWalkers(End.read("12").?, null));
    try std.testing.expect(!hasTwoWalkers(End.read("-6,0.5,2").?, 7));
}

test "nav: a report reads as lines, with what is in an agent's way" {
    var said: Writer.Allocating = .init(std.testing.allocator);
    defer said.deinit();
    const report: api.NavReport = .{
        .arena = undefined,
        .meshes = &.{.{
            .radius = 0.4,
            .height = 1.8,
            .step_height = 0.3,
            .max_slope_deg = 45,
            .agents = 1,
            .tiles = 4,
            .polygons = 12,
            .square_metres = 99.6,
            .bytes = 4096,
            .links = .{ 2, 0, 0, 1, 0, 0 },
            .islands = &.{.{ .square_metres = 90, .place = .{ 1, 0, 2 }, .low = .{ -5, 0, -5 }, .high = .{ 5, 0, 5 }, .links = 3 }},
            .island_count = 3,
        }},
        .agent_count = 1,
        .unexplained = 1,
        .states = .{ 0, 0, 0, 0, 0, 1, 0, 0 },
        .agents = &.{.{ .entity = 7, .name = "Guard", .state = "stuck", .trouble = true, .why = "no way leads there", .place = .{ 0, 0, 0 }, .goal = .{ 4, 2, 0 }, .left = 2.5, .island = 1 }},
        .map = .{ .path = "map.png", .width = 100, .height = 50, .upper_left = .{ -5, -5 }, .lower_right = .{ 5, 0 } },
    };
    try writeReport(&said.writer, &report);
    try std.testing.expectEqualStrings(
        \\Ground for a radius of 0.40 m and a height of 1.80 m (steps 0.30 m, slopes 45 degrees): 100 m2 in 12 polygons, 4 tiles, 4 KB
        \\  links: 2 jump, 1 ladder
        \\  island 1: 90 m2 round (1.0, 0.0, 2.0), from (-5.0, 0.0, -5.0) to (5.0, 0.0, 5.0), 3 links
        \\  and 2 smaller islands
        \\1 agent(s): 1 stuck
        \\  7 "Guard" is stuck at (0.0, 0.0, 0.0), 2.5 m from (4.0, 2.0, 0.0), island 1: no way leads there
        \\For 1 of them the reason was not looked for, as that takes long: --entity <id> tells why no way leads there for one
        \\map.png: 100 x 50, x -5.0 to 5.0 to the right, z -5.0 to 0.0 down
        \\
    , said.written());
}
