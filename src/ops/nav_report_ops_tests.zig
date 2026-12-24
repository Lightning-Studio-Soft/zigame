//! `nav_report`, `nav_route` and `zigame.nav.*` in a real `Session`
//! (docs/NAVIGATION.md → "Asking", "Seeing it").
const std = @import("std");
const api = @import("api.zig");
const support = @import("nav_test_support.zig");
const components = @import("../components/mod.zig");
const digest_mod = @import("../harness/digest.zig");

const Fixture = support.Fixture;
const Level = support.Level;
const Session = @import("ops.zig").Session;
const testing = std.testing;
const allocator = std.testing.allocator;

/// Two floors with 2.5 m of nothing between them. Ready goes across its own,
/// Cut is sent over to the other, and Idle was told nothing.
fn twoFloors() !Level {
    var level: Level = .{};
    try level.block(.{ 0, -1, 0 }, .{ 10, 0, 10 });
    try level.block(.{ 12.5, -1, 0 }, .{ 22.5, 0, 10 });
    try level.person("Ready", .{ 2, 0, 2 }, "\"points\":[{\"position\":[8,0,8]}]");
    try level.person("Cut", .{ 2, 0, 8 }, "\"points\":[{\"position\":[20,0,5]}]");
    try level.person("Idle", .{ 5, 0, 5 }, "");
    return level;
}

fn stateCount(report: *const api.NavReport, name: []const u8) u32 {
    for (api.nav_states, report.states) |state, count| if (std.mem.eql(u8, state, name)) return count;
    unreachable;
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in: {s}\n", .{ part, text });
    return error.NotInText;
}

test "navmesh report: a level that stands still says who is cut off, and by what" {
    var level = try twoFloors();
    var fixture = try level.open(2);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const before = digest_mod.worldDigest(&fixture.session.world, &fixture.session.registry);
    {
        const report = try ops.navReport(allocator, .{});
        defer report.deinit();
        try testing.expect(!report.playing and !report.cut);
        try testing.expectEqual(3, report.agent_count);
        try testing.expectEqual(1, stateCount(&report, "ready"));
        try testing.expectEqual(1, stateCount(&report, "cut off"));
        try testing.expectEqual(1, stateCount(&report, "idle"));
        // Whoever has something in the way comes first, with the place and the way out.
        const cut = &report.agents[0];
        try testing.expectEqualStrings("Cut", cut.name);
        try testing.expect(cut.trouble);
        try expectHas(cut.why, "the way needs a jump at (");
        try expectHas(cut.why, "a jump_far of 2.5 (it has 0.0)");
        try testing.expectEqual(1, cut.places.len);
        try testing.expect(!cut.places[0].reached);
        for (report.agents[1..]) |*agent| try testing.expect(!agent.trouble and agent.why.len == 0);
        // One mesh, two pieces of ground as big as the floors less their edge.
        try testing.expectEqual(1, report.meshes.len);
        const mesh = &report.meshes[0];
        try testing.expectEqual(3, mesh.agents);
        try testing.expectEqual(2, mesh.island_count);
        try testing.expectApproxEqAbs(9.6 * 9.6, mesh.islands[0].square_metres, 3);
        try testing.expect(mesh.tiles >= 4 and mesh.polygons >= 2 and mesh.bytes > 1000);
        try testing.expectEqual(0, mesh.links[0]);
    }
    // It jumps, so there is a way, and the report has the links of one.
    fixture.session.world.getComponentMut(fixture.named("Cut"), components.NavAgent).?.jump_far = 2.5;
    const report = try ops.navReport(allocator, .{ .entity = fixture.named("Cut") });
    defer report.deinit();
    try testing.expectEqual(1, report.agents.len);
    try testing.expectEqualStrings("ready", report.agents[0].state);
    try testing.expect(report.agents[0].places[0].reached);
    try testing.expect(report.agents[0].places[0].metres > 18);
    try testing.expect(report.meshes[0].links[0] > 0);
    // Nobody walks in a level that stands still, and nothing in it changed.
    try testing.expectEqual(0, fixture.session.nav.agents.walkers.items.len);
    fixture.session.world.getComponentMut(fixture.named("Cut"), components.NavAgent).?.jump_far = 0;
    try testing.expectEqual(before, digest_mod.worldDigest(&fixture.session.world, &fixture.session.registry));
}

test "navmesh report: of many who are cut off the first are told why, and the others are counted" {
    var level = try twoFloors();
    var names: [40][8]u8 = undefined;
    for (&names, 0..) |*name, index| {
        const along: f32 = @floatFromInt(index % 8);
        const across: f32 = @floatFromInt(index / 8);
        try level.person(try std.fmt.bufPrint(name, "Lost {d:0>3}", .{index}), .{ 1 + along, 0, 1 + across * 1.5 }, "\"points\":[{\"position\":[20,0,5]}]");
    }
    var fixture = try level.open(2);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const report = try ops.navReport(allocator, .{});
    defer report.deinit();
    try testing.expectEqual(41, stateCount(&report, "cut off"));
    try testing.expect(report.unexplained > 0 and report.unexplained < 41);
    // First those with a reason, then those without, then those in no trouble.
    const told = 41 - report.unexplained;
    for (report.agents, 0..) |*row, index| {
        try testing.expectEqual(index < 41, row.trouble);
        try testing.expectEqual(index >= told and index < 41, row.unexplained);
        if (index < told) try expectHas(row.why, "a jump_far of 2.5 (it has 0.0)");
        if (row.unexplained) try testing.expectEqualStrings("no way leads there", row.why);
    }
    // Asked about by name, one of the others is told its own.
    const one = try ops.navReport(allocator, .{ .entity = report.agents[told].entity });
    defer one.deinit();
    try testing.expectEqual(0, one.unexplained);
    try expectHas(one.agents[0].why, "a jump_far of 2.5 (it has 0.0)");
}

test "navmesh report: who has far to go is ready, and does not keep what is in another's way from being told" {
    var level: Level = .{};
    try level.block(.{ 0, -1, 0 }, .{ 420, 0, 10 });
    try level.block(.{ 16, 0, 2 }, .{ 24, 3, 8 });
    try level.person("Far", .{ 2, 0, 5 }, "\"points\":[{\"position\":[410,0,5]}]");
    try level.person("Shut", .{ 6, 0, 5 }, "\"points\":[{\"position\":[20,3,5]}]");
    try level.person("Idle", .{ 2, 0, 2 }, "");
    var fixture = try level.open(2);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const near = api.NavReportRequest{ .near = .{ 2, 0, 2 }, .reach = 1 };
    {
        var request = near;
        request.entity = fixture.named("Idle");
        const report = try ops.navReport(allocator, request);
        report.deinit();
    }
    // Not even half the ground of the way there.
    fixture.session.nav_asking.viewer.?.pace.looked = 40;
    const report = try ops.navReport(allocator, near);
    defer report.deinit();
    try testing.expectEqualStrings("Shut", report.agents[0].name);
    try testing.expectEqualStrings("cut off", report.agents[0].state);
    try expectHas(report.agents[0].why, "the way needs a climb at (");
    try expectHas(report.agents[0].why, "a jump_up of 3.0 (it has 0.0)");
    const far = for (report.agents) |*agent| {
        if (std.mem.eql(u8, agent.name, "Far")) break agent;
    } else unreachable;
    try testing.expectEqualStrings("ready", far.state);
    try testing.expect(!far.trouble and far.why.len == 0);
    try testing.expect(!far.places[0].reached);
    try expectHas(far.places[0].why, "in stretches: play it to see");
    try testing.expectApproxEqAbs(408, far.left, 1);
    // A question of its own about the same way says no less.
    const way = try ops.navRoute(allocator, .{ .entity = fixture.named("Far"), .to = .{ 410, 0, 5 } });
    defer way.deinit();
    try testing.expect(!way.reached);
    try expectHas(way.why, "in stretches: play it to see");
}

test "navmesh report: what is at a goal for who is asked about is at it for who walks" {
    var level: Level = .{};
    try level.block(.{ 0, -1, 0 }, .{ 20, 0, 10 });
    // Its nearest side is 2 m from its middle, and nobody gets onto it. Who is
    // sent to it gets there; to a place in it only who may stop that far off.
    try level.box("Statue", .{ 8, 0, 3 }, .{ 12, 3, 7 }, "static", "");
    try level.person("Close", .{ 2, 0, 3 }, "\"points\":[{\"position\":[10,1.5,5]}]");
    try level.person("Wide", .{ 2, 0, 7 }, "\"points\":[{\"position\":[10,1.5,5]}],\"stop_distance\":3");
    try level.person("Sent", .{ 2, 0, 5 }, "\"target\":1");
    var fixture = try level.open(2);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    {
        const report = try ops.navReport(allocator, .{});
        defer report.deinit();
        try testing.expectEqual(3, report.agents.len);
        for (report.agents) |*agent| {
            const state = if (std.mem.eql(u8, agent.name, "Close")) "cut off" else "ready";
            errdefer std.debug.print("{s}: {s}, {s}\n", .{ agent.name, agent.state, agent.why });
            try testing.expectEqualStrings(state, agent.state);
        }
    }
    try ops.setPlayState(.playing);
    _ = try fixture.arrive("Wide", 10);
    _ = try fixture.arrive("Sent", 10);
    for (0..240) |_| fixture.session.tick(1.0 / 60.0);
    errdefer fixture.tell();
    try testing.expectEqual(.stuck, fixture.walker("Close").state);
    try testing.expectEqual(.no_way, fixture.walker("Close").holdup);
}

test "navmesh report: whoever's speed is 0 says so, before the game starts and in it, and is in no trouble" {
    var level: Level = .{};
    try level.block(.{ 0, -1, 0 }, .{ 10, 0, 10 });
    try level.person("Halted", .{ 2, 0, 2 }, "\"speed\":0,\"points\":[{\"position\":[8,0,8]}]");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    for ([_][]const u8{ "ready", "walking" }, 0..) |state, round| {
        if (round > 0) {
            try ops.setPlayState(.playing);
            for (0..30) |_| fixture.session.tick(1.0 / 60.0);
        }
        const report = try ops.navReport(allocator, .{});
        defer report.deinit();
        const agent = &report.agents[0];
        errdefer std.debug.print("{s}: {s}\n", .{ agent.state, agent.why });
        try testing.expectEqualStrings(state, agent.state);
        try testing.expectEqualStrings("its speed is 0", agent.why);
        try testing.expect(!agent.trouble);
    }
}

test "navmesh report: a game goes on as if nobody had asked" {
    var fixtures: [2]Fixture = undefined;
    for (&fixtures) |*fixture| {
        var level = try twoFloors();
        fixture.* = try level.play(2);
    }
    defer for (&fixtures) |*fixture| fixture.deinit();
    const asked = fixtures[1].session;
    for (0..240) |index| {
        for (&fixtures) |*fixture| fixture.session.tick(1.0 / 60.0);
        if (index % 30 != 0) continue;
        const report = try asked.ops().navReport(allocator, .{});
        defer report.deinit();
        const way = try asked.ops().navRoute(allocator, .{ .from = .{ 1, 0, 1 }, .to = .{ 20, 0, 5 }, .jump_far = 3 });
        defer way.deinit();
        try testing.expect(way.reached);
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings("false", try evalOf(asked, "nav.can_reach({x=1,y=0,z=1}, {x=20,y=0,z=5})", &buffer));
    }
    try testing.expectEqual(fixtures[0].session.stateDigest(), asked.stateDigest());
    const report = try asked.ops().navReport(allocator, .{});
    defer report.deinit();
    try testing.expect(report.playing);
    try testing.expect(report.ticks >= 240 and report.mean_ms > 0);
    try testing.expectEqualStrings("Cut", report.agents[0].name);
    try testing.expectEqualStrings("stuck", report.agents[0].state);
    try expectHas(report.agents[0].why, "a jump_far of 2.5");
    try testing.expectEqual(1, stateCount(&report, "arrived"));
}

test "navmesh route: from place to place or to somebody, with the link it takes, drawn on a map" {
    var level = try twoFloors();
    var fixture = try level.open(2);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    {
        const way = try ops.navRoute(allocator, .{ .from = .{ 1, 0, 5 }, .to = .{ 20, 0, 5 } });
        defer way.deinit();
        try testing.expect(!way.reached);
        try expectHas(way.why, "a jump_far of 2.5");
        // It ends where it gets nearest: half a body's radius before the edge.
        try testing.expectApproxEqAbs(9.8, way.to.?[0], 0.15);
    }
    const way = try ops.navRoute(allocator, .{ .from = .{ 1, 0, 5 }, .to = .{ 20, 0, 5 }, .jump_far = 3, .map = .{ .out = "maps/way.png" } });
    defer way.deinit();
    try testing.expect(way.reached);
    try testing.expectEqualStrings("", way.why);
    try testing.expectApproxEqAbs(19, way.metres, 0.8);
    var jumps: u32 = 0;
    for (way.corners) |*corner| jumps += @intFromBool(std.mem.eql(u8, corner.how, "jump"));
    try testing.expectEqual(1, jumps);
    const map = way.map.?;
    try testing.expectEqualStrings("maps/way.png", map.path);
    try testing.expect(map.width > 200 and map.height > 60);
    try testing.expect(map.upper_left[0] <= 1 and map.lower_right[0] >= 20);
    var folder = try std.Io.Dir.cwd().openDir(testing.io, fixture.root, .{});
    defer folder.close(testing.io);
    const bytes = try folder.readFileAlloc(testing.io, "maps/way.png", allocator, .limited(1 << 22));
    defer allocator.free(bytes);
    try testing.expectEqualStrings("\x89PNG", bytes[0..4]);

    const met = try ops.navRoute(allocator, .{ .entity = fixture.named("Cut"), .target = fixture.named("Ready") });
    defer met.deinit();
    try testing.expect(met.reached);
    try testing.expectApproxEqAbs(6, met.metres, 0.3);
}

test "navmesh side view report: a 2D level is told of and drawn from the side" {
    var level: Level = .{};
    try level.box("Left", .{ -8, -1, 0 }, .{ 0, 0, 1 }, "static", "");
    try level.box("Right", .{ 2.5, -1, 0 }, .{ 12, 0, 1 }, "static", "");
    try level.box("High", .{ 5, 1.9, 0 }, .{ 9, 2.3, 1 }, "static", "");
    try level.person("Hopper", .{ -6, 0, 3 }, "\"points\":[{\"position\":[7,2.3,0]}],\"jump_far\":3,\"jump_up\":2.5,\"drop\":3");
    try level.person("Walker", .{ -3, 0, 0 }, "\"points\":[{\"position\":[10,0,0]}]");
    var fixture = try level.openWith(1, "{\"name\":\"proj\",\"physics\":\"2d\"}");
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const report = try ops.navReport(allocator, .{ .map = .{ .out = "side.png" } });
    defer report.deinit();
    try testing.expectEqual(1, stateCount(&report, "ready"));
    try testing.expectEqualStrings("Walker", report.agents[0].name);
    try expectHas(report.agents[0].why, "a jump_far of 2.5 (it has 0.0)");
    // A metre of floor counts as one: 8, 9.5 and 4 of them, less half a body at each end.
    const mesh = &report.meshes[0];
    try testing.expectApproxEqAbs(@as(f32, 21.5 - 6 * 0.2), mesh.square_metres, 0.8);
    try testing.expectEqual(3, mesh.island_count);
    const map = report.map.?;
    try testing.expect(map.from_the_side and map.width > map.height * 3);
    // Who stands on the highest shelf is on it, head and all.
    try testing.expect(map.upper_left[1] > 2.3 + 1.8 and map.lower_right[1] < -1);

    const way = try ops.navRoute(allocator, .{ .entity = fixture.named("Hopper"), .to = .{ 7, 2.3, 0 }, .map = .{ .out = "way.png" } });
    defer way.deinit();
    try testing.expect(way.reached and way.map.?.from_the_side);
    for (way.corners) |*corner| try testing.expectEqual(@as(f32, 0), corner.place[2]);
}

test "navmesh report: what can't be asked is refused by name" {
    var level = try twoFloors();
    var fixture = try level.open(1);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const cut = fixture.named("Cut");
    try testing.expectError(error.InvalidComponent, ops.navReport(allocator, .{ .entity = fixture.named("Block") }));
    try testing.expectError(error.NotFound, ops.navReport(allocator, .{ .entity = 9999 }));
    try testing.expectError(error.InvalidField, ops.navReport(allocator, .{ .reach = 0 }));
    try testing.expectError(error.InvalidField, ops.navReport(allocator, .{ .near = .{ std.math.nan(f32), 0, 0 } }));
    try testing.expectError(error.InvalidField, ops.navReport(allocator, .{ .map = .{ .out = "map.txt" } }));
    try testing.expectError(error.IoFailed, ops.navReport(allocator, .{ .map = .{ .out = "../map.png" } }));
    try testing.expectError(error.InvalidField, ops.navRoute(allocator, .{ .entity = cut }));
    try testing.expectError(error.InvalidField, ops.navRoute(allocator, .{ .to = .{ 1, 0, 1 } }));
    try testing.expectError(error.NotFound, ops.navRoute(allocator, .{ .entity = cut, .target = 9999 }));
    try testing.expectError(error.InvalidField, ops.navRoute(allocator, .{ .entity = cut, .to = .{ 1, 0, 1 }, .drop = -1 }));
}

// ─── From Lua ──────────────────────────────────────────────────────────────

/// A read-only line's rendered value.
fn evalOf(session: *Session, source: []const u8, out: []u8) ![]const u8 {
    const result = try session.ops().eval(allocator, .{ .source = source });
    defer Session.freeEvalResult(allocator, result);
    if (result.err.len > 0) {
        std.debug.print("eval `{s}`: {s}\n", .{ source, result.err });
        return error.LuaError;
    }
    const copied = @min(result.value.len, out.len);
    @memcpy(out[0..copied], result.value[0..copied]);
    return out[0..copied];
}

/// Whether a chunk of asserts holds; what it raises is printed.
fn expectLua(session: *Session, source: []const u8) !void {
    var result = try session.ops().runLua(allocator, .{ .source = source });
    defer result.deinit();
    if (result.err.len == 0) return;
    std.debug.print("{s}\n", .{result.err});
    return error.LuaError;
}

/// What a chunk raises has `part` in it.
fn expectRaises(session: *Session, source: []const u8, part: []const u8) !void {
    var result = try session.ops().runLua(allocator, .{ .source = source });
    defer result.deinit();
    try expectHas(result.err, part);
}

test "navmesh script: an agent is sent, asked how it does, and stopped" {
    var level = try twoFloors();
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    try expectLua(session,
        \\local idle = zigame.world.find("Idle")
        \\assert(zigame.nav.state(idle).state == "idle")
        \\assert(zigame.nav.state(zigame.world.find("Block")) == nil)
        \\zigame.nav.go_to(idle, { x = 8, y = 0, z = 5 }, { speed = 2, stop_distance = 0.5 })
        \\assert(idle:get("NavAgent").speed == 2)
    );
    for (0..30) |_| session.tick(1.0 / 60.0);
    try expectLua(session,
        \\local state = zigame.nav.state(zigame.world.find("Idle"))
        \\assert(state.state == "walking", state.state)
        \\assert(state.left > 1.5 and state.left < 3, state.left)
        \\assert(math.abs(state.goal.x - 8) < 0.01 and state.next_point == 1)
        \\zigame.world.find("Idle"):set("NavAgent", { speed = 0 })
    );
    for (0..5) |_| session.tick(1.0 / 60.0);
    try expectLua(session,
        \\local idle = zigame.world.find("Idle")
        \\local state = zigame.nav.state(idle)
        \\assert(state.state == "walking" and state.why == "halted", state.why)
        \\idle:set("NavAgent", { speed = 2 })
    );
    // Round the others, and to somebody it keeps after.
    try expectLua(session, "zigame.nav.go_to(zigame.world.find('Idle'), zigame.world.find('Ready'))");
    for (0..240) |_| session.tick(1.0 / 60.0);
    try expectLua(session,
        \\local idle, ready = zigame.world.find("Idle"), zigame.world.find("Ready")
        \\assert(zigame.nav.state(idle).state == "arrived", zigame.nav.state(idle).state)
        \\local one, other = idle:get("Transform").position, ready:get("Transform").position
        \\assert(math.abs(one.x - other.x) + math.abs(one.z - other.z) < 2)
        \\local cut = zigame.nav.state(zigame.world.find("Cut"))
        \\assert(cut.state == "stuck" and cut.why == "no_way", cut.why)
        \\zigame.nav.stop(idle)
    );
    session.tick(1.0 / 60.0);
    try expectLua(session, "assert(zigame.nav.state(zigame.world.find('Idle')).state == 'idle')");
    try expectRaises(session, "zigame.nav.go_to(zigame.world.find('Block'), { x = 1, y = 0, z = 1 })", "has no NavAgent");
    try expectRaises(session, "zigame.nav.go_to(zigame.world.find('Idle'), 'home')", "expected a place");
    try expectRaises(session, "zigame.nav.go_to(zigame.world.find('Idle'), { x = 0/0, y = 0, z = 1 })", "no place in the world");
    try expectRaises(session, "zigame.nav.go_to(zigame.world.find('Idle'), { x = 1, y = 0, z = 1 }, { speed = -1 })", "speed must be between");
}

test "navmesh script: the ground is asked for places, ways and lengths" {
    var level = try twoFloors();
    var fixture = try level.play(1);
    defer fixture.deinit();
    const session = fixture.session;
    session.tick(1.0 / 60.0);
    try expectLua(session,
        \\local nav = zigame.nav
        \\local here = nav.nearest({ x = -1, y = 0.5, z = 5 })
        \\assert(here.x > 0.1 and here.x < 0.3 and math.abs(here.y) < 0.05 and math.abs(here.z - 5) < 0.15, here.x)
        \\assert(nav.nearest({ x = 50, y = 0, z = 5 }) == nil)
        \\assert(nav.nearest({ x = -1, y = 0, z = 5 }, { within = 0.5 }) == nil)
        \\
        \\local from, to = { x = 1, y = 0, z = 5 }, { x = 20, y = 0, z = 5 }
        \\assert(nav.distance(from, to) == nil and not nav.can_reach(from, to))
        \\assert(nav.can_reach(from, to, { jump_far = 3 }))
        \\local metres = nav.distance(from, to, { jump_far = 3 })
        \\assert(math.abs(metres - 19) < 0.8, metres)
        \\local corners, reached, long = nav.route(from, to, { jump_far = 3 })
        \\assert(reached and long == metres)
        \\local jumps = 0
        \\for _, corner in ipairs(corners) do if corner.how == "jump" then jumps = jumps + 1 end end
        \\assert(jumps == 1 and corners[#corners].how == "walk")
        \\assert(math.abs(corners[#corners].x - 20) < 0.01)
        \\local part, all = nav.route(from, to)
        \\assert(not all and part[#part].x < 10)
        \\assert(nav.route({ x = 50, y = 0, z = 0 }, to) == nil)
        \\-- What somebody can do is what counts for them.
        \\local cut = zigame.world.find("Cut")
        \\assert(not nav.can_reach(cut, to))
        \\cut:set("NavAgent", { jump_far = 2.5 })
        \\assert(nav.can_reach(cut, to) and nav.can_reach(from, to, { entity = cut }))
    );
    try expectRaises(session, "zigame.nav.route({ x = 1, y = 0, z = 1 }, 9999)", "no entity 9999");
    try expectRaises(session, "zigame.nav.can_reach({ x = 1, y = 0, z = 1 }, { x = 2, y = 0, z = 1 }, { radius = -1 })", "radius must be between");
}

test "navmesh script: a random place is within reach, and a replay goes to the same ones" {
    const walk =
        \\local list = {}
        \\for turn = 1, 40 do
        \\  local place, metres = zigame.nav.random({ x = 5, y = 0, z = 5 }, 4)
        \\  assert(place.x > 0.1 and place.x < 9.9 and math.abs(place.y) < 0.05, place.x)
        \\  assert(metres <= 4.001 and (place.x - 5) ^ 2 + (place.z - 5) ^ 2 <= 16.1, metres)
        \\  list[turn] = string.format("%.4f,%.4f", place.x, place.z)
        \\end
        \\return table.concat(list, " ")
    ;
    var said: [2][]u8 = undefined;
    for (&said) |*text| {
        var level = try twoFloors();
        var fixture = try level.play(1);
        defer fixture.deinit();
        fixture.session.tick(1.0 / 60.0);
        var result = try fixture.session.ops().runLua(allocator, .{ .source = walk });
        defer result.deinit();
        if (result.err.len > 0) std.debug.print("{s}\n", .{result.err});
        try testing.expectEqual(0, result.err.len);
        text.* = try allocator.dupe(u8, result.value_json);
    }
    defer for (said) |text| allocator.free(text);
    try testing.expectEqualStrings(said[0], said[1]);
    // A watch would move the game's numbers on.
    var level = try twoFloors();
    var fixture = try level.play(1);
    defer fixture.deinit();
    const result = try fixture.session.ops().eval(allocator, .{ .source = "nav.random({x=5,y=0,z=5}, 4)" });
    defer Session.freeEvalResult(allocator, result);
    try expectHas(result.err, "random");
}

test "navmesh script: the best spot is hidden from one and sees another, at a range" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    // A wall across the middle, with the watcher north of it.
    try level.block(.{ -4, 0, -0.2 }, .{ 4, 2.5, 0.2 });
    try level.person("Watcher", .{ 0, 0, -6 }, "");
    try level.person("Hider", .{ 9, 0, 2 }, "");
    try level.person("Friend", .{ -8, 0, 6 }, "");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    // Physics has its bodies only while the level plays.
    try expectRaises(session, "zigame.nav.best_spot(zigame.world.find('Hider'), { hidden_from = zigame.world.find('Watcher') })", "only while the level plays");
    try session.ops().setPlayState(.playing);
    session.tick(1.0 / 60.0);
    try expectLua(session,
        \\local nav = zigame.nav
        \\local watcher, hider, friend = zigame.world.find("Watcher"), zigame.world.find("Hider"), zigame.world.find("Friend")
        \\local spot, metres = nav.best_spot(hider, { hidden_from = watcher, radius = 30 })
        \\-- In the shadow of the wall, which is wider the farther it is behind it.
        \\assert(spot and spot.z > 0.2 and math.abs(spot.x) < 4.2 * (spot.z + 6) / 5.8, spot and spot.x)
        \\assert(metres > 1 and metres < 9, metres)
        \\-- Hidden from both, one an entity and one a point.
        \\local both = nav.best_spot(hider, { hidden_from = { watcher, { x = -9, y = 1.6, z = -1 } }, radius = 30 })
        \\assert(both and both.z > 0.2, both and both.z)
        \\-- One that sees somebody and keeps its distance.
        \\local view, way = nav.best_spot(hider, { sees = friend, range = { 3, 5 }, radius = 40 })
        \\local off = math.sqrt((view.x + 8) ^ 2 + (view.z - 6) ^ 2)
        \\assert(off > 2.9 and off < 5.1, off)
        \\-- As far from the watcher as it gets.
        \\local away = nav.best_spot(hider, { hidden_from = watcher, prefer = "far", radius = 30 })
        \\assert(away.z > spot.z - 0.01)
        \\assert(nav.best_spot(hider, { sees = friend, range = 1, radius = 2 }) == nil)
    );
    try expectRaises(session, "zigame.nav.best_spot({ x = 0, y = 0, z = 5 }, { prefer = 'best' })", "near, far or close");
    try expectRaises(session, "zigame.nav.best_spot({ x = 0, y = 0, z = 5 }, { range = { 5, 2 } })", "the least first");
}

/// What docs/NAVIGATION.md has to copy, from where it begins to the end of its block.
fn toCopy(begins: []const u8) []const u8 {
    const text = @import("../project/engine_docs.zig").find("NAVIGATION.md").?.bytes;
    const start = std.mem.indexOf(u8, text, begins).?;
    return text[start..std.mem.indexOfPos(u8, text, start, "```").?];
}

test "navmesh docs: with the script to copy somebody who is hurt goes into cover" {
    var level: Level = .{};
    try level.block(.{ -10, -1, -10 }, .{ 10, 0, 10 });
    try level.block(.{ -4, 0, -0.2 }, .{ 4, 2.5, 0.2 });
    try (try level.begin("Player", .{ 0, 0.95, -6 })).writeAll(",\"CharacterBody\":{}");
    // The player sees it, and it stands in something that hurts: in the first
    // tick, when its script does not listen yet, and half a second later again.
    try (try level.begin("Guard", .{ 6, 0.95, 2 })).writeAll(",\"CharacterBody\":{},\"NavAgent\":{},\"Health\":{},\"Script\":{\"path\":\"scripts/cover.lua\"}");
    try (try level.begin("Thorns", .{ 6, 0.95, 2 })).writeAll(",\"Hitbox\":{},\"Damage\":{}");
    var fixture = try level.open(1);
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/cover.lua", toCopy("-- into cover"));
    try fixture.session.loadDefaultScene();
    try fixture.session.ops().setPlayState(.playing);
    _ = try fixture.arrive("Guard", 10);
    const place = fixture.at("Guard");
    errdefer std.debug.print("it stands at {d:.2} {d:.2}\n", .{ place[0], place[2] });
    // In the shadow of the wall, which is wider the farther it is behind it.
    try testing.expect(place[2] > 0.5 and @abs(place[0]) < 4.4 * (place[2] + 6) / 5.8);
}

test "navmesh docs: the level to copy does what the text over it says" {
    var fixture = try Fixture.init(toCopy("{ \"zigame_scene\""), 2);
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    {
        const report = try ops.navReport(allocator, .{});
        defer report.deinit();
        try testing.expectEqual(3, stateCount(&report, "ready"));
        try testing.expectEqual(3, report.agent_count);
    }
    try ops.setPlayState(.playing);
    var least_mud: f32 = std.math.inf(f32);
    var opened = false;
    var leapt = false;
    var ticks: u32 = 0;
    while (ticks < 60 * 20) : (ticks += 1) {
        session.tick(1.0 / 60.0);
        const guard = fixture.at("Guard");
        if (@abs(guard[0] + 5) < 1.5) least_mud = @min(least_mud, @abs(guard[2]));
        opened = opened or session.world.getComponent(fixture.named("Door"), components.Door).?.open;
        leapt = leapt or fixture.walker("Climber").state == .crossing;

        if (fixture.walker("Guard").state == .arrived) break;
    }
    errdefer fixture.tell();
    const guard = fixture.at("Guard");
    errdefer std.debug.print("after {d} ticks: a door {}, a leap {}, {d:.2} m from the middle of the mud\n", .{ ticks, opened, leapt, least_mud });
    try testing.expect(ticks < 60 * 20 and guard[0] > 8 and guard[1] > 3.2);
    // The mud is 3 m deep either way, to the nearest cell.
    try testing.expect(opened and leapt and least_mud > 2.9);
    // The climber has been over, and stands on the ledge or on the gallery.
    try testing.expect(fixture.at("Climber")[1] > 3.2);
    for (0..90) |_| session.tick(1.0 / 60.0);
    const dog = fixture.at("Dog");
    const away = @sqrt((dog[0] - guard[0]) * (dog[0] - guard[0]) + (dog[2] - guard[2]) * (dog[2] - guard[2]));
    try testing.expect(away < 4 and dog[1] > 2);

    // What the text says of the level without its ramp, and of a climber who can't jump.
    try ops.setPlayState(.stopped);
    session.world.destroyEntity(fixture.named("Ramp"));
    session.world.getComponentMut(fixture.named("Climber"), components.NavAgent).?.jump_far = 0;
    const report = try ops.navReport(allocator, .{});
    defer report.deinit();
    try testing.expectEqual(1, stateCount(&report, "ready"));
    try testing.expectEqual(2, stateCount(&report, "cut off"));
    for (report.agents) |*agent| {
        if (std.mem.eql(u8, agent.name, "Guard")) try expectHas(agent.why, "the way needs a climb at (");
        if (std.mem.eql(u8, agent.name, "Climber")) try expectHas(agent.why, "a jump_far of 2.0 (it has 0.0)");
    }
}
