//! Goals that are far off (docs/NAVIGATION.md → "Far goals"): ways in stretches,
//! the long look, and the ground that is let go behind somebody who walks on.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const settings_mod = @import("settings.zig");
const builder = @import("builder.zig");
const mesh_mod = @import("mesh.zig");
const search = @import("search.zig");
const walker_mod = @import("walker.zig");
const test_level = @import("test_level.zig");
const test_stage = @import("test_stage.zig");

const Entity = test_stage.Entity;
const Stage = test_stage.Stage;
const NavAgent = components.NavAgent;
const Mesh = mesh_mod.Mesh;
const sentTo = test_stage.sentTo;
const dt = test_stage.dt;
const never = walker_mod.never;

/// Walls 6 m apart with huts between them, each wall with one gap, now at one
/// end and now at the other.
fn rowsOfWalls() !test_level.Level {
    var level: test_level.Level = .init(testing.allocator);
    errdefer level.deinit();
    try level.box(.{ -40, -1, -40 }, .{ 40, 0, 40 });
    for (0..9) |number| {
        const x = -24 + 6 * @as(f32, @floatFromInt(number));
        const gap: f32 = if (number % 2 == 0) 20 else -20;
        try level.box(.{ x - 0.2, 0, -40 }, .{ x + 0.2, 3, gap - 1.5 });
        try level.box(.{ x - 0.2, 0, gap + 1.5 }, .{ x + 0.2, 3, 40 });
        for (0..12) |hut| {
            const z = -36 + 6 * @as(f32, @floatFromInt(hut)) + @as(f32, @floatFromInt(number % 3));
            try level.box(.{ x + 2.6, 0, z }, .{ x + 3.6, 3, z + 1.3 });
        }
    }
    return level;
}

test "navmesh far: a search that waits for tiles goes on where it was, and finds the way a look at all of the ground finds" {
    const count = 10;
    var level = try rowsOfWalls();
    defer level.deinit();
    const settings = settings_mod.Settings.of(.{}, 0);
    var tiles: [count * count]builder.Tile = undefined;
    var whole: Mesh = .init(testing.allocator, settings);
    defer whole.deinit();
    for (&tiles, 0..) |*tile, number| {
        tile.* = try level.tile(&settings, @as(i32, @intCast(number % count)) - count / 2, @as(i32, @intCast(number / count)) - count / 2, null);
        try whole.place(try tile.clone(testing.allocator), 0);
    }
    try whole.settle();
    const filter: search.Filter = .{};
    var searcher: search.Searcher = .init(testing.allocator);
    defer searcher.deinit();
    var slow: search.Searcher = .init(testing.allocator);
    defer slow.deinit();
    slow.keeps = true;
    var turns: [128]search.Turn = undefined;
    var wrong: usize = 0;
    for (0..60) |round| {
        const share: f32 = @floatFromInt(round);
        const from = [3]f32{ -28 + @mod(share * 6, 24), 0, -34 + @mod(share * 7.7, 68) };
        const to = [3]f32{ 29 - @mod(share * 6, 18), 0, 34 - @mod(share * 5.3, 68) };
        const start = whole.nearest(from, .{ 2, 1, 2 }).?;
        const all = try searcher.find(&whole, &filter, start, &.{ .spot = whole.nearest(to, .{ 2, 1, 2 }).? }, .{});
        try testing.expectEqual(search.Outcome.found, all.outcome);
        const length = search.lengthOf(&whole, start.point, search.straighten(&whole, all.legs, start.point, all.end, &turns));

        // The same with nothing but the ground at both ends, a few polygons at a time.
        var mesh: Mesh = .init(testing.allocator, settings);
        defer mesh.deinit();
        const Ground = struct {
            fn give(of: *Mesh, given: []const builder.Tile, place: [2]i32) !void {
                for (given) |*tile| if (tile.x == place[0] and tile.z == place[1] and !of.has(place[0], place[1])) try of.place(try tile.clone(testing.allocator), 0);
            }
        };
        for ([_][3]f32{ from, to }) |place| for ([_]f32{ -2, 2 }) |x| for ([_]f32{ -2, 2 }) |z| {
            try Ground.give(&mesh, &tiles, .{ settings.tileOf(place[0] + x), settings.tileOf(place[2] + z) });
        };
        try mesh.settle();
        const goal: search.Target = .{ .spot = mesh.nearest(to, .{ 2, 1, 2 }).? };
        const limits: search.Limits = .{ .patience = 1 << 20, .detour = 1 << 20, .tiles = @intCast(1 + round % 12) };
        try testing.expect(try slow.begin(&mesh, &filter, mesh.nearest(from, .{ 2, 1, 2 }).?, &goal));
        var waits: usize = 0;
        const ended = while (waits < 400) {
            const ended = try slow.go(&mesh, &filter, &goal, &limits, slow.trial.visited + 1 + @as(u32, @intCast(round % 7)));
            if (ended == .going) continue;
            if (ended != .missing) break ended;
            waits += 1;
            try testing.expect(slow.wanted.items.len > 0 and slow.wanted.items.len <= limits.tiles);
            for (slow.wanted.items) |place| try Ground.give(&mesh, &tiles, place);
            // Past the last tile there is none.
            for (slow.wanted.items) |place| if (!mesh.has(place[0], place[1])) try mesh.place(try (try level.tile(&settings, place[0], place[1], null)).clone(testing.allocator), 0);
            try mesh.settle();
            try slow.goOn(&mesh, &filter, &goal);
        } else return error.NeverEnds;
        const way = try slow.answer(&mesh, &goal, ended);
        const own = search.lengthOf(&mesh, start.point, search.straighten(&mesh, way.legs, start.point, way.end, &turns));
        // Nothing is looked at from the start again.
        if (way.outcome == .found and @abs(own - length) < 0.02 * length and way.visited < all.visited * 2 and waits > 1) continue;
        std.debug.print("round {d}: {t}, {t}: {d:.2} m against {d:.2} m over {d} and {d} polygons, {d} waits, {d} tiles\n", .{ round, ended, way.outcome, own, length, way.visited, all.visited, waits, mesh.count() });
        wrong += 1;
    }
    try testing.expectEqual(0, wrong);
}

const portals = 12;

/// From a room with portals to twelve others look for a place that none of them
/// leads to. The search gets every tile it waits for but that of one room.
fn throughPortals(never_built: ?usize) !struct { ended: search.Ended, visited: u32, waits: usize, edges: usize } {
    var level: test_level.Level = .init(testing.allocator);
    defer level.deinit();
    const settings = settings_mod.Settings.of(.{}, 0);
    const middle = settings.tileSize() / 2;
    var mesh: Mesh = .init(testing.allocator, settings);
    defer mesh.deinit();
    // Each in the middle of a tile of its own, with two empty ones before the next.
    for (0..portals + 2) |number| {
        const x = middle + 3 * settings.tileSize() * @as(f32, @floatFromInt(number));
        try level.box(.{ x - 1.5, -1, middle - 1.5 }, .{ x + 1.5, 0, middle + 1.5 });
        if (number == 0 or number > portals) continue;
        _ = try mesh.placeLink(.{ .from = .{ middle, 0, middle }, .to = .{ x, 0, middle }, .kind = .custom, .owner = 1 });
    }
    for ([_]i32{ 0, 3 * (portals + 1) }) |x| try mesh.place(try (try level.tile(&settings, x, 0, null)).clone(testing.allocator), 0);
    try mesh.settle();
    const filter: search.Filter = .{ .abilities = .{} };
    const start = mesh.nearest(.{ middle, 0, middle }, .{ 1, 1, 1 }).?;
    const goal: search.Target = .{ .spot = mesh.nearest(.{ middle + 3 * settings.tileSize() * (portals + 1), 0, middle }, .{ 1, 1, 1 }).? };
    const limits: search.Limits = .{ .patience = 1 << 20, .detour = 1 << 20, .tiles = 1 };
    var searcher: search.Searcher = .init(testing.allocator);
    defer searcher.deinit();
    searcher.keeps = true;
    try testing.expect(try searcher.begin(&mesh, &filter, start, &goal));
    var waits: usize = 0;
    var edges: usize = 0;
    while (true) {
        const ended = try searcher.go(&mesh, &filter, &goal, &limits, std.math.maxInt(u32));
        edges = @max(edges, searcher.edges.count());
        if (ended != .missing) return .{ .ended = ended, .visited = searcher.trial.visited, .waits = waits, .edges = edges };
        waits += 1;
        const place = searcher.wanted.items[0];
        if (never_built == null or place[0] != 3 * @as(i32, @intCast(never_built.?))) {
            try mesh.place(try (try level.tile(&settings, place[0], place[1], null)).clone(testing.allocator), 0);
            try mesh.settle();
        }
        try searcher.goOn(&mesh, &filter, &goal);
    }
}

test "navmesh far: a room with many portals is looked at once for each of them" {
    const all = try throughPortals(null);
    errdefer std.debug.print("{any}\n", .{all});
    try testing.expectEqual(search.Ended.all, all.ended);
    try testing.expectEqual(portals + 1, all.visited);
    try testing.expectEqual(portals, all.waits);
    try testing.expectEqual(portals, all.edges);
}

test "navmesh far: a tile that never comes is waited for once, and done without" {
    const all = try throughPortals(4);
    errdefer std.debug.print("{any}\n", .{all});
    try testing.expectEqual(search.Ended.all, all.ended);
    try testing.expectEqual(portals, all.visited);
    try testing.expectEqual(portals, all.waits);
}

/// Print how somebody does, for a test that is about to fail.
fn tell(stage: *Stage, person: Entity) void {
    const own = stage.walker(person);
    const place = stage.at(person);
    const agents = &stage.navigation.agents;
    std.debug.print("{t} ({t}) at {d:.1} {d:.1} {d:.1}, {d:.1} m left, {d} searches over {d} polygons, tick {d}\n", .{ own.state, own.holdup, place[0], place[1], place[2], own.toGo(), agents.searches, agents.visits, stage.navigation.now });
}

/// A field with a wall across it from one side to the other, and a gate in it
/// `far` metres off to one side.
fn walledField(stage: *Stage, far: f32) !void {
    _ = try stage.box(.{ -20, -1, -20 }, .{ far + 20, 0, 20 });
    _ = try stage.box(.{ -20, 0, -0.2 }, .{ far - 1, 3, 0.2 });
    _ = try stage.box(.{ far + 1, 0, -0.2 }, .{ far + 20, 3, 0.2 });
}

test "navmesh far: the gate is at the far end of the wall, and all of them find it, on any number of threads" {
    var digests: [3]u64 = undefined;
    for ([_]u32{ 1, 3, 8 }, &digests) |threads, *digest| {
        var stage = try Stage.init(threads);
        defer stage.deinit();
        // A look round the place where they stand does not show it.
        stage.navigation.agents.near.patience = 12;
        try walledField(&stage, 60);
        var told = sentTo(.{ 0, 0, 6 });
        told.speed = 10;
        told.acceleration = 40;
        var people: [4]Entity = undefined;
        for (&people, 0..) |*person, number| person.* = try stage.agent(.{ -8 + 4 * @as(f32, @floatFromInt(number)), 0, -6 }, told);
        // One of them follows somebody who is gone before its turn comes.
        const led = try stage.agent(.{ 8, 0, -6 }, .{ .target = try stage.fixture.spawnAt("led", math.vec3(8, 0, 6)) });
        try stage.tick();
        stage.fixture.world.destroyEntity(stage.fixture.world.getComponent(led, NavAgent).?.target);
        for (0..60 * 30) |_| {
            try stage.tick();
            for (people) |person| try testing.expect(stage.walker(person).state != .stuck);
            if (stage.fixture.recorder.count(.arrived) == people.len) break;
        } else {
            for (people) |person| tell(&stage, person);
            return error.NeverArrived;
        }
        try testing.expect(!stage.fixture.recorder.sawTopic("stuck"));
        digest.* = stage.navigation.digest().?;
    }
    try testing.expectEqual(digests[0], digests[1]);
    try testing.expectEqual(digests[0], digests[2]);
}

test "navmesh far: a wall that falls where the long look has been already is not missed" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.navigation.agents.near.patience = 12;
    stage.navigation.pace = .{ .at_first = 12, .a_tick = 1 };
    _ = try stage.box(.{ -20, -1, -20 }, .{ 300, 0, 20 });
    // No gate at all in this one.
    var walls: [32]Entity = undefined;
    for (&walls, 0..) |*wall, number| {
        const x = -20 + 10 * @as(f32, @floatFromInt(number));
        wall.* = try stage.box(.{ x, 0, -0.2 }, .{ x + 10, 3, 0.2 });
    }
    // It stands at the wall already, so that nothing makes it look again.
    const person = try stage.agent(.{ 0, 0, -1 }, sentTo(.{ 0, 0, 6 }));
    errdefer tell(&stage, person);
    const far = &stage.navigation.agents.far;
    while (far.searcher.looked.count() < 40) {
        try stage.tick();
        try testing.expect(stage.navigation.now < 60 * 20);
    }
    // It has been past the first of them, and is far along the others.
    try testing.expectEqual(person, far.entity);
    stage.fixture.world.destroyEntity(walls[6]);
    const built = stage.navigation.grounds.built;
    try stage.run(0.5);
    try testing.expect(far.entity == person and stage.navigation.grounds.built > built + 20);
    for (0..60 * 40) |_| {
        try stage.tick();
        if (stage.fixture.recorder.count(.arrived) > 0) break;
    } else return error.NeverArrived;
}

/// Somebody as big as a car, on a level that has room for one: its tiles are 25.6 m.
fn drivenTo(place: [3]f32, speed: f32) NavAgent {
    var told = sentTo(place);
    told.radius = 1.2;
    told.height = 2;
    told.speed = speed;
    told.acceleration = speed * 2;
    return told;
}

test "navmesh far: it goes a mile, and only the ground near it is kept" {
    var stage = try Stage.init(3);
    defer stage.deinit();
    const grounds = &stage.navigation.grounds;
    grounds.most = 160;
    _ = try stage.box(.{ -2000, -1, -2000 }, .{ 2000, 0, 2000 });
    // Walls across its way, a gap in each, now left and now right of it.
    for (0..4) |number| {
        const x = -600 + 400 * @as(f32, @floatFromInt(number));
        const gap: f32 = if (number % 2 == 0) 90 else -90;
        _ = try stage.box(.{ x - 1, 0, -2000 }, .{ x + 1, 5, gap - 6 });
        _ = try stage.box(.{ x - 1, 0, gap + 6 }, .{ x + 1, 5, 2000 });
    }
    const from = [3]f32{ -800, 0, 0 };
    const to = [3]f32{ 800, 0, 0 };
    const driver = try stage.agent(from, drivenTo(to, 60));
    var most: usize = 0;
    var walked: f32 = 0;
    var last = from;
    while (stage.fixture.recorder.count(.arrived) == 0) {
        try stage.tick();
        const now = stage.at(driver);
        walked += search.distance(last, now);
        last = now;
        most = @max(most, grounds.stats().tiles);
        const own = stage.walker(driver);
        if (own.state == .stuck or stage.navigation.now > 60 * 90) {
            tell(&stage, driver);
            return error.NeverArrived;
        }
    }
    errdefer std.debug.print("{d:.0} m, {d} tiles at most, {d} built, {d} searches over {d} polygons\n", .{ walked, most, grounds.stats().built, stage.navigation.agents.searches, stage.navigation.agents.visits });
    // Through all of the gaps, and hardly farther than that is.
    try testing.expect(walked > 1750 and walked < 1850);
    // What it needed in the last ten seconds is there, and hardly more.
    try testing.expect(most < 450 and grounds.stats().built > 650);
    try testing.expect(stage.navigation.agents.visits < 14000);
    // Where it stands it needs next to nothing, and the rest goes.
    try stage.run(11);
    try testing.expect(grounds.stats().tiles <= grounds.most);
}

test "navmesh far: out of a dead end deeper than it plans ahead it comes the way it went in, once" {
    var stage = try Stage.init(3);
    defer stage.deinit();
    _ = try stage.box(.{ -700, -1, -400 }, .{ 900, 0, 400 });
    // A yard 600 m deep, open towards where it comes from.
    _ = try stage.box(.{ -300, 0, -40 }, .{ 300, 5, -38 });
    _ = try stage.box(.{ -300, 0, 38 }, .{ 300, 5, 40 });
    _ = try stage.box(.{ 298, 0, -40 }, .{ 300, 5, 40 });
    const from = [3]f32{ -400, 0, 0 };
    const driver = try stage.agent(from, drivenTo(.{ 500, 0, 0 }, 60));
    var walked: f32 = 0;
    var last = from;
    var turns: usize = 0;
    var ahead = true;
    while (stage.fixture.recorder.count(.arrived) == 0) {
        try stage.tick();
        const now = stage.at(driver);
        walked += search.distance(last, now);
        if ((now[0] > last[0]) != ahead and @abs(now[0] - last[0]) > 0.5) {
            ahead = !ahead;
            turns += 1;
        }
        last = now;
        if (stage.walker(driver).state == .stuck or stage.navigation.now > 60 * 90) {
            tell(&stage, driver);
            return error.NeverArrived;
        }
    }
    errdefer std.debug.print("{d:.0} m, {d} turns\n", .{ walked, turns });
    try testing.expectEqual(2, turns);
    // The way round is 915 m, and it went in as far as 390 m.
    try testing.expect(walked < 1750);
}

test "navmesh far: where no way leads it looks once, says that it is stuck, and goes when there is one" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.navigation.agents.near.patience = 12;
    _ = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
    // A block nobody gets up on.
    _ = try stage.box(.{ 4, 0, -10 }, .{ 24, 2.4, 10 });
    const person = try stage.agent(.{ -10, 0, 0 }, sentTo(.{ 14, 2.4, 0 }));
    const agents = &stage.navigation.agents;
    try stage.run(6);
    errdefer tell(&stage, person);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(person).state);
    try testing.expectEqual(walker_mod.Holdup.no_way, stage.walker(person).holdup);
    const visits = agents.visits;
    try testing.expect(agents.far.searcher.nodes.capacity > 0);
    try stage.run(20);
    try testing.expectEqual(visits, agents.visits);
    // The memory that took has gone back.
    try testing.expectEqual(0, agents.far.searcher.nodes.capacity);
    // Steps up to it, on its far side.
    for (0..8) |number| {
        const step: f32 = @floatFromInt(number);
        _ = try stage.box(.{ 24 + step * 0.4, 0, -1 }, .{ 24.4 + step * 0.4, 2.1 - 0.3 * step, 1 });
    }
    for (0..60 * 40) |_| {
        try stage.tick();
        if (stage.fixture.recorder.count(.arrived) > 0) break;
    } else return error.NeverArrived;
}

test "navmesh far: with a wide water in between it goes to the shore, stays there and says that it is stuck" {
    var stage = try Stage.init(3);
    defer stage.deinit();
    _ = try stage.box(.{ -300, -1, -200 }, .{ 300, 0, 200 });
    _ = try stage.box(.{ 1800, -1, -200 }, .{ 2200, 0, 200 });
    const driver = try stage.agent(.{ -250, 0, 150 }, drivenTo(.{ 2000, 0, 0 }, 60));
    var walked: f32 = 0;
    var last = stage.at(driver);
    for (0..60 * 60) |_| {
        try stage.tick();
        const now = stage.at(driver);
        walked += search.distance(last, now);
        last = now;
    }
    errdefer tell(&stage, driver);
    errdefer std.debug.print("{d:.0} m walked\n", .{walked});
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(driver).state);
    // It does not run up and down along the shore.
    try testing.expect(search.flatDistance(last, .{ 300, 0, 0 }) < 15);
    try testing.expect(walked < 640);
}

test "navmesh far: the tick a level begins with finds everybody's way, or as many as it has rounds for" {
    for ([_]usize{ 4, 512 }) |rounds| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        stage.navigation.agents.near.patience = 12;
        stage.navigation.pace.rounds = rounds;
        try walledField(&stage, 60);
        var people: [6]Entity = undefined;
        for (&people, 0..) |*person, number| person.* = try stage.agent(.{ -10 + 4 * @as(f32, @floatFromInt(number)), 0, -6 }, sentTo(.{ 0, 0, 6 }));
        try stage.tick();
        var ready: usize = 0;
        for (people) |person| ready += @intFromBool(stage.walker(person).outcome == .found);
        errdefer std.debug.print("{d} of {d} found theirs in {d} rounds, {d} searches\n", .{ ready, people.len, rounds, stage.navigation.agents.searches });
        try testing.expectEqual(rounds == 512, ready == people.len);
        // What was left over is done in the ticks after it.
        try stage.run(4);
        for (people) |person| {
            errdefer tell(&stage, person);
            try testing.expectEqual(search.Outcome.found, stage.walker(person).outcome);
        }
    }
}

test "navmesh far: to a place without ground it comes as near as it gets, and looks no farther" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.navigation.agents.near.patience = 12;
    try walledField(&stage, 60);
    // Over the ground beyond the wall, higher than anybody stands.
    const person = try stage.agent(.{ 0, 0, -8 }, sentTo(.{ 0, 9, 8 }));
    errdefer tell(&stage, person);
    try stage.run(8);
    try testing.expectEqual(walker_mod.State.stuck, stage.walker(person).state);
    try testing.expect(search.flatDistance(stage.at(person), .{ 0, 0, -0.6 }) < 0.3);
    try testing.expectEqual(0, stage.navigation.agents.far.searcher.nodes.capacity);
    try testing.expect(stage.navigation.agents.searches < 12);
}

test "navmesh far: who follows somebody behind a long wall goes round it, however much that one walks about" {
    var stage = try Stage.init(3);
    defer stage.deinit();
    stage.navigation.agents.near.patience = 12;
    try walledField(&stage, 60);
    var strolls: NavAgent = .{ .speed = 3, .point_count = 2, .loop = .ping_pong };
    strolls.points[0].position = math.vec3(-10, 0, 8);
    strolls.points[1].position = math.vec3(10, 0, 12);
    const led = try stage.agent(.{ 0, 0, 8 }, strolls);
    const hunter = try stage.agent(.{ 0, 0, -8 }, .{ .target = led, .speed = 8, .acceleration = 32, .stop_distance = 1.5 });
    var last = stage.at(hunter);
    var turns: usize = 0;
    var right = true;
    for (0..60 * 40) |_| {
        try stage.tick();
        errdefer tell(&stage, hunter);
        try testing.expect(stage.walker(hunter).state != .stuck);
        const now = stage.at(hunter);
        if (now[2] < 0 and (now[0] > last[0]) != right and @abs(now[0] - last[0]) > 0.05) {
            right = !right;
            turns += 1;
        }
        last = now;
        if (stage.fixture.recorder.countAbout(.arrived, hunter) > 0) break;
    } else {
        tell(&stage, hunter);
        return error.NeverArrived;
    }
    // It runs to the gate and does not turn back once.
    try testing.expectEqual(0, turns);
}

test "navmesh far: who follows somebody that is gone all at once has not arrived where they were" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try walledField(&stage, 60);
    const led = try stage.fixture.spawnAt("led", math.vec3(0, 0, -4));
    // There is ground where they are going to be: somebody stands there.
    _ = try stage.agent(.{ 3, 0, 8 }, sentTo(.{ 3, 0, 8 }));
    const told: NavAgent = .{ .target = led, .stop_distance = 1, .speed = 10, .acceleration = 40 };
    const hunters = [_]Entity{ try stage.agent(.{ -2, 0, -6 }, told), try stage.agent(.{ -14, 0, -6 }, told) };
    try stage.run(1);
    try testing.expectEqual(.arrived, stage.walker(hunters[0]).state);
    try testing.expectEqual(.walking, stage.walker(hunters[1]).state);
    // Only a long look finds the way round the wall, and it waits for ground.
    stage.navigation.agents.near.patience = 1;
    stage.navigation.pace.a_tick = 0;
    stage.fixture.world.getComponentMut(led, Transform).?.position = math.vec3(0, 0, 8);
    for (0..4 * 60) |tick| {
        try stage.tick();
        if (tick < 20) continue;
        for (hunters) |hunter| {
            errdefer tell(&stage, hunter);
            try testing.expect(stage.walker(hunter).seeks_at != never);
            try testing.expect(stage.walker(hunter).state != .arrived and stage.walker(hunter).state != .stuck);
        }
    }
    try testing.expectEqual(0, stage.fixture.recorder.countAbout(.arrived, hunters[1]));
    stage.navigation.pace.a_tick = 8;
    try stage.run(25);
    for (hunters) |hunter| {
        errdefer tell(&stage, hunter);
        try testing.expectEqual(.arrived, stage.walker(hunter).state);
        try testing.expect(search.flatDistance(stage.at(hunter), .{ 0, 0, 8 }) < 2.5);
    }
}

test "navmesh far: a level that is left gives the memory of its long look back" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.navigation.agents.near.patience = 12;
    try walledField(&stage, 30);
    _ = try stage.agent(.{ 0, 0, -6 }, sentTo(.{ 0, 0, 6 }));
    try stage.run(1);
    const far = &stage.navigation.agents.far;
    try testing.expect(far.searcher.nodes.capacity > 0);
    stage.navigation.reset();
    try testing.expectEqual(0, far.searcher.nodes.capacity);
}

/// Mazes to try, and the first of them. A hunt takes more, and bigger ones.
const mazes = 2;
const maze_first = 1;

/// A maze of so many rooms a side, 3 m each, with walls all round. Walls to the
/// east and to the north of a room are bits 1 and 2.
const Maze = struct {
    const side = 16;
    const room: f32 = 3;
    walls: [side * side]u8 = @splat(3),

    fn make(random: std.Random, loops: f32) Maze {
        var maze: Maze = .{};
        var seen: [side * side]bool = @splat(false);
        var stack: [side * side]usize = undefined;
        var depth: usize = 1;
        stack[0] = 0;
        seen[0] = true;
        while (depth > 0) {
            const at = stack[depth - 1];
            var ways: [4]usize = undefined;
            var count: usize = 0;
            for (0..4) |way| if (beside(at, way)) |next| if (!seen[next]) {
                ways[count] = way;
                count += 1;
            };
            if (count == 0) {
                depth -= 1;
                continue;
            }
            const way = ways[random.uintLessThan(usize, count)];
            const next = beside(at, way).?;
            maze.open(at, way);
            seen[next] = true;
            stack[depth] = next;
            depth += 1;
        }
        for (0..side * side) |at| for (0..2) |way| if (beside(at, way) != null and random.float(f32) < loops) maze.open(at, way);
        return maze;
    }

    /// East, north, west, south.
    fn beside(at: usize, way: usize) ?usize {
        const x = at % side;
        const z = at / side;
        return switch (way) {
            0 => if (x + 1 < side) at + 1 else null,
            1 => if (z + 1 < side) at + side else null,
            2 => if (x > 0) at - 1 else null,
            else => if (z > 0) at - side else null,
        };
    }

    fn open(self: *Maze, at: usize, way: usize) void {
        const owner = if (way < 2) at else beside(at, way).?;
        self.walls[owner] &= ~@as(u8, if (way % 2 == 0) 1 else 2);
    }

    /// Shut every way into a room.
    fn shut(self: *Maze, at: usize) void {
        for (0..4) |way| {
            const owner = if (way < 2) at else beside(at, way) orelse continue;
            self.walls[owner] |= @as(u8, if (way % 2 == 0) 1 else 2);
        }
    }

    fn middle(at: usize) [3]f32 {
        return .{ (@as(f32, @floatFromInt(at % side)) + 0.5) * room, 0, (@as(f32, @floatFromInt(at / side)) + 0.5) * room };
    }

    fn put(self: *const Maze, stage: *Stage) !void {
        const whole = @as(f32, side) * room;
        _ = try stage.box(.{ 0, -1, 0 }, .{ whole, 0, whole });
        for (self.walls, 0..) |walls, at| {
            const place = middle(at);
            const half = room / 2;
            if (walls & 1 != 0) _ = try stage.box(.{ place[0] + half - 0.1, 0, place[2] - half }, .{ place[0] + half + 0.1, 2, place[2] + half });
            if (walls & 2 != 0) _ = try stage.box(.{ place[0] - half, 0, place[2] + half - 0.1 }, .{ place[0] + half, 2, place[2] + half + 0.1 });
        }
    }

    /// Rooms from one to another, or null when no way leads there.
    fn steps(self: *const Maze, from: usize, to: usize) ?usize {
        var away: [side * side]?usize = @splat(null);
        var queue: [side * side]usize = undefined;
        var first: usize = 0;
        var last: usize = 1;
        queue[0] = from;
        away[from] = 0;
        while (first < last) : (first += 1) {
            const at = queue[first];
            for (0..4) |way| {
                const next = beside(at, way) orelse continue;
                const owner = if (way < 2) at else next;
                if (away[next] != null or self.walls[owner] & @as(u8, if (way % 2 == 0) 1 else 2) != 0) continue;
                away[next] = away[at].? + 1;
                queue[last] = next;
                last += 1;
            }
        }
        return away[to];
    }
};

test "navmesh far: in a maze it gets there whenever a way does, and says that it is stuck when none does" {
    var wrong: usize = 0;
    for (maze_first..maze_first + mazes) |number| {
        var prng = std.Random.DefaultPrng.init(number);
        const random = prng.random();
        var maze: Maze = .make(random, if (number % 2 == 0) 0 else 0.1);
        const last_room = Maze.side * Maze.side - 1;
        if (number % 3 == 2) maze.shut(last_room);
        const steps = maze.steps(0, last_room);
        var stage = try Stage.init(3);
        defer stage.deinit();
        try maze.put(&stage);
        // Small, so that this is far; and most of them do not see much at once.
        var told = sentTo(Maze.middle(last_room));
        told.radius = 0.15;
        told.height = 1;
        told.speed = 20;
        told.acceleration = 200;
        if (number % 4 != 0) stage.navigation.agents.near.patience = 20;
        const entity = try stage.agent(Maze.middle(0), told);
        var walked: f32 = 0;
        var last = stage.at(entity);
        const most = 60 * 60;
        while (stage.navigation.now < most) {
            try stage.tick();
            walked += search.flatDistance(last, stage.at(entity));
            last = stage.at(entity);
            if (stage.fixture.recorder.count(.arrived) > 0 or stage.fixture.recorder.sawTopic("stuck")) break;
        }
        const own = stage.walker(entity);
        const right = if (steps != null) own.state == .arrived else own.state == .stuck and own.holdup == .no_way;
        const agents = &stage.navigation.agents;

        if (right) continue;
        std.debug.print("maze {d}, {?d} rooms: {t} ({t}) after {d} ticks and {d:.0} m, {d} searches over {d} polygons\n", .{ number, steps, own.state, own.holdup, stage.navigation.now, walked, agents.searches, agents.visits });
        wrong += 1;
    }
    try testing.expectEqual(0, wrong);
}
