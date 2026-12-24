//! Tiles joined into a mesh, and ways over it.
const std = @import("std");
const testing = std.testing;
const steady_memory = @import("../util/steady_memory.zig");
const settings_mod = @import("settings.zig");
const mesh_mod = @import("mesh.zig");
const search = @import("search.zig");
const link_mod = @import("link.zig");
const narrows = @import("narrows.zig");
const tile_mod = @import("tile.zig");
const test_level = @import("test_level.zig");

const Settings = settings_mod.Settings;
const Level = test_level.Level;
const Mesh = mesh_mod.Mesh;
const Filter = search.Filter;
const Searcher = search.Searcher;

/// A level with its mesh and a searcher, for one test.
const Stage = struct {
    level: Level,
    settings: Settings,
    mesh: Mesh,
    searcher: Searcher,
    turns: [64]search.Turn = undefined,

    fn init(level: Level, low: [2]i32, high: [2]i32) !Stage {
        return .withLeaps(level, .{}, low, high);
    }

    fn withLeaps(level: Level, leaps: settings_mod.Leaps, low: [2]i32, high: [2]i32) !Stage {
        var own = level;
        const settings = Settings.of(.{}, 0).withLeaps(leaps);
        const mesh = try test_level.meshOf(testing.allocator, &own, &settings, low, high);
        return .{ .level = own, .settings = settings, .mesh = mesh, .searcher = .init(testing.allocator) };
    }

    fn deinit(self: *Stage) void {
        self.searcher.deinit();
        self.mesh.deinit();
        self.level.deinit();
    }

    fn spot(self: *Stage, x: f32, y: f32, z: f32) !mesh_mod.Spot {
        return self.mesh.nearest(.{ x, y, z }, .{ 1, 1, 1 }) orelse error.NoGround;
    }

    const Way = struct { route: search.Route, turns: []search.Turn, length: f32 };

    fn way(self: *Stage, filter: *const Filter, from: [3]f32, to: [3]f32) !Way {
        const start = try self.spot(from[0], from[1], from[2]);
        const goal = try self.spot(to[0], to[1], to[2]);
        const route = try self.searcher.find(&self.mesh, filter, start, &.{ .spot = goal }, .{});
        const turns = search.straighten(&self.mesh, route.legs, start.point, route.end, &self.turns);
        return .{ .route = route, .turns = turns, .length = search.lengthOf(&self.mesh, start.point, turns) };
    }
};

fn openGround(size: f32) !Level {
    var level = Level.init(testing.allocator);
    errdefer level.deinit();
    try level.box(.{ -size, -1, -size }, .{ size, 0, size });
    return level;
}

test "navmesh way: across open ground it is the straight line, however many tiles it crosses" {
    var stage = try Stage.init(try openGround(40), .{ -3, -3 }, .{ 2, 2 });
    defer stage.deinit();
    const filter: Filter = .{};
    for ([_][2][3]f32{
        .{ .{ -20, 0, -20 }, .{ 20, 0, 19 } },
        .{ .{ 3, 0, 15.5 }, .{ 3.1, 0, -18 } },
        .{ .{ 12, 0, 12 }, .{ -22, 0, 1 } },
    }) |ends| {
        const found = try stage.way(&filter, ends[0], ends[1]);
        try testing.expectEqual(search.Outcome.found, found.route.outcome);
        try testing.expectApproxEqAbs(search.distance(ends[0], ends[1]), found.length, 0.05);
    }
}

test "navmesh way: round a wall it touches the wall's corners a body's radius off" {
    var level = try openGround(40);
    try level.box(.{ -6, 0, -0.2 }, .{ 6, 3, 0.2 });
    var stage = try Stage.init(level, .{ -2, -2 }, .{ 1, 1 });
    defer stage.deinit();
    const filter: Filter = .{};
    const found = try stage.way(&filter, .{ 1, 0, -3 }, .{ 1, 0, 3 });
    try testing.expectEqual(search.Outcome.found, found.route.outcome);
    // Round the nearer end, x = 6, the taut string is two tangents of 5.717 m to
    // the corners rounded by 0.4 m, their two arcs of 0.452 m, and 0.4 m between.
    try testing.expectApproxEqAbs(@as(f32, 12.74), found.length, 0.12);
    for (found.turns[0 .. found.turns.len - 1]) |turn| {
        const past_x = @max(0, @max(-6 - turn.point[0], turn.point[0] - 6));
        const past_z = @max(0, @max(-0.2 - turn.point[2], turn.point[2] - 0.2));
        // An outline drawn straight may cut a corner by up to a cell.
        try testing.expect(@sqrt(past_x * past_x + past_z * past_z) > 0.4 - 1.3 * stage.settings.cell);
    }
}

test "navmesh way: from the very edge between two tiles it is the way from beside it" {
    var level = try openGround(20);
    try level.box(.{ -0.15, 0, -20 }, .{ 0.15, 3, -0.5 });
    try level.box(.{ -0.15, 0, 0.5 }, .{ 0.15, 3, 20 });
    var stage = try Stage.init(level, .{ -2, -2 }, .{ 1, 1 });
    defer stage.deinit();
    const filter: Filter = .{};
    const side = stage.settings.tileSize();
    // On an edge between two tiles, between four, and in the doorway itself.
    for ([_][2][3]f32{
        .{ .{ -6, 0, 0 }, .{ 3, 0, 7 } },
        .{ .{ 3, 0, 0 }, .{ -5, 0, -7 } },
        .{ .{ -side, 0, 0 }, .{ 9, 0, 3 } },
        .{ .{ -side, 0, side }, .{ 5, 0, -side } },
        .{ .{ 0, 0, 0 }, .{ 7, 0, -9 } },
        .{ .{ 0, 0, 0 }, .{ -9, 0, 9 } },
    }) |ends| {
        errdefer std.debug.print("from {any} to {any}\n", .{ ends[0], ends[1] });
        const on_edge = try stage.way(&filter, ends[0], ends[1]);
        try testing.expectEqual(search.Outcome.found, on_edge.route.outcome);
        for ([_][2]f32{ .{ 0.03, 0.02 }, .{ -0.03, -0.02 }, .{ 0.02, -0.03 } }) |off| {
            const beside = try stage.way(&filter, .{ ends[0][0] + off[0], 0, ends[0][2] + off[1] }, ends[1]);
            try testing.expectApproxEqAbs(beside.length, on_edge.length, 0.08);
        }
    }
}

test "navmesh way: a link that begins tiles away is told of, and the way goes on from its end" {
    // Two ditches 2 m wide, 12 m apart.
    var level = Level.init(testing.allocator);
    try level.box(.{ -20, -1, -20 }, .{ -7, 0, 20 });
    try level.box(.{ -5, -1, -20 }, .{ 7, 0, 20 });
    try level.box(.{ 9, -1, -20 }, .{ 20, 0, 20 });
    var stage = try Stage.withLeaps(level, .{ .far = 5 }, .{ -3, -3 }, .{ 2, 2 });
    defer stage.deinit();
    const filter: Filter = .{ .abilities = .{ .jump_far = 2.5 } };
    for ([_][2][3]f32{
        .{ .{ -18, 0, -3 }, .{ 18, 0, 4 } },
        .{ .{ 18, 0, 2 }, .{ -18, 0, 2 } },
        .{ .{ -18, 0, 12 }, .{ 12, 0, -15 } },
    }) |ends| {
        errdefer std.debug.print("from {any} to {any}\n", .{ ends[0], ends[1] });
        const found = try stage.way(&filter, ends[0], ends[1]);
        try testing.expectEqual(search.Outcome.found, found.route.outcome);
        var jumps: u32 = 0;
        for (found.turns) |*turn| {
            const link = stage.mesh.linkOf(turn.link) orelse continue;
            jumps += 1;
            try testing.expect(search.distance(turn.point, link.start(turn.backwards)) < 0.01);
        }
        try testing.expectEqual(2, jumps);
        // A ditch is crossed the short way, not on the slant.
        const straight = search.distance(ends[0], ends[1]);
        try testing.expect(found.length > straight - 0.01 and found.length < straight + 2);
    }
}

test "navmesh way: up the stairs to the room above, with the heights of the stairs" {
    var level = Level.init(testing.allocator);
    try level.box(.{ -1, -0.3, -1 }, .{ 9.5, 0, 9.5 });
    try level.box(.{ -1, 2.4, -1 }, .{ 9.5, 2.7, 5.5 });
    try level.box(.{ 4.9, 2.4, 5.5 }, .{ 9.5, 2.7, 9.5 });
    for (0..9) |index| {
        const start = 0.5 + @as(f32, @floatFromInt(index)) * 0.5;
        try level.box(.{ start, 0, 6 }, .{ 5.0, 0.3 * @as(f32, @floatFromInt(index + 1)), 7.4 });
    }
    var stage = try Stage.init(level, .{ -1, -1 }, .{ 1, 1 });
    defer stage.deinit();
    const filter: Filter = .{};
    const up = try stage.way(&filter, .{ 3, 0, 3 }, .{ 3, 2.7, 3 });
    try testing.expectEqual(search.Outcome.found, up.route.outcome);
    try testing.expectApproxEqAbs(@as(f32, 2.7), up.route.end[1], 0.01);
    const down = try stage.way(&filter, .{ 3, 2.7, 3 }, .{ 3, 0, 3 });
    try testing.expectApproxEqAbs(up.length, down.length, 0.6);
}

test "navmesh way: with no way through, it ends at the nearest place that can be reached" {
    var level = try openGround(20);
    // A closed yard round the goal.
    try level.box(.{ 4, 0, 4 }, .{ 12, 3, 4.3 });
    try level.box(.{ 4, 0, 11.7 }, .{ 12, 3, 12 });
    try level.box(.{ 4, 0, 4 }, .{ 4.3, 3, 12 });
    try level.box(.{ 11.7, 0, 4 }, .{ 12, 3, 12 });
    var stage = try Stage.init(level, .{ -2, -2 }, .{ 2, 2 });
    defer stage.deinit();
    const filter: Filter = .{};
    const found = try stage.way(&filter, .{ -8, 0, 8 }, .{ 5.5, 0, 8 });
    try testing.expectEqual(search.Outcome.partial, found.route.outcome);
    try testing.expectApproxEqAbs(@as(f32, 3.6), found.route.end[0], 0.15);
    try testing.expectApproxEqAbs(@as(f32, 8), found.route.end[2], 0.15);
}

test "navmesh way: dear ground is walked round when the way round is cheaper" {
    var level = try openGround(20);
    try level.volumes.append(level.arena.allocator(), .{ .centre = .{ 0, 0, 0 }, .half = .{ 2, 1, 4 }, .area = 5 });
    var stage = try Stage.init(level, .{ -2, -2 }, .{ 1, 1 });
    defer stage.deinit();
    var filter: Filter = .{};
    const through = try stage.way(&filter, .{ -6, 0, 0 }, .{ 6, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 12), through.length, 0.1);
    filter.costs[5] = 4;
    const round = try stage.way(&filter, .{ -6, 0, 0 }, .{ 6, 0, 0 });
    // Round the end of the mud: 2 * sqrt(16 + 16) + 4 = 15.3 m, against 8 + 4 * 4 = 24 through it.
    try testing.expectApproxEqAbs(@as(f32, 15.3), round.length, 0.6);
    try testing.expect(round.route.cost < 17);
    // Ground with no price is never entered, not even to be nearer the goal.
    filter.costs[5] = 0;
    const inside = try stage.way(&filter, .{ -6, 0, 0 }, .{ 0, 0, 0 });
    try testing.expectEqual(search.Outcome.partial, inside.route.outcome);
    try testing.expectApproxEqAbs(@as(f32, -2), inside.route.end[0], 0.2);
}

test "navmesh way: a search that runs into a tile that is not built asks for it, and answers with the way so far" {
    var stage = try Stage.init(try openGround(60), .{ -1, -1 }, .{ 0, 0 });
    defer stage.deinit();
    const filter: Filter = .{};
    const start = try stage.spot(1, 0, 1);
    const goal: mesh_mod.Spot = .{ .ref = .none, .point = .{ 30, 0, 2 } };
    const route = try stage.searcher.find(&stage.mesh, &filter, start, &.{ .spot = goal }, .{});
    try testing.expectEqual(search.Outcome.partial, route.outcome);
    try testing.expect(route.wanted.len >= 2);
    try testing.expectEqual([2]i32{ 1, 0 }, route.wanted[0]);
    // It walks to the edge of what is there, nearest to the goal.
    try testing.expectApproxEqAbs(stage.settings.tileSize(), route.end[0], 0.01);
}

test "navmesh mesh: a tile built again voids the old refs and joins its neighbours again" {
    var level = try openGround(40);
    var stage = try Stage.init(level, .{ -1, -1 }, .{ 1, 1 });
    level = undefined;
    defer stage.deinit();
    const filter: Filter = .{};
    const old = (try stage.spot(4, 0, 4)).ref;
    const beside = (try stage.spot(12, 0, 4)).ref;
    try testing.expect(stage.mesh.polygonOf(old) != null);
    // A wall across tile (0, 0) from side to side.
    try stage.level.box(.{ -1, 0, 4 }, .{ 9, 3, 4.4 });
    const again = try stage.level.tile(&stage.settings, 0, 0, null);
    try stage.mesh.place(try again.clone(testing.allocator), 1);
    try stage.mesh.settle();
    try testing.expectEqual(@as(?*const mesh_mod.Polygon, null), stage.mesh.polygonOf(old));
    try testing.expect(stage.mesh.polygonOf(beside) != null);
    const found = try stage.way(&filter, .{ 4, 0, 1 }, .{ 4, 0, 7 });
    try testing.expectEqual(search.Outcome.found, found.route.outcome);
    try testing.expect(found.length > 9);

    stage.mesh.remove(1, 0);
    try stage.mesh.settle();
    try testing.expectEqual(@as(?*const mesh_mod.Polygon, null), stage.mesh.polygonOf(beside));
    try testing.expectEqual(@as(usize, 8), stage.mesh.count());
}

/// Put in the tiles a mesh does not have, as a host does after it built them.
fn putIn(mesh: *Mesh, tiles: []const tile_mod.Tile) !void {
    for (tiles) |*tile| if (!mesh.hasSame(tile)) try mesh.place(try tile.clone(mesh.allocator), 0);
    try mesh.settle();
}

test "navmesh mesh: whatever there was no memory for is not there, and a second try makes the same ground" {
    var level = try openGround(9);
    defer level.deinit();
    // A roof across the border of two tiles, to drop off and get up on.
    try level.box(.{ -3, 0, 2 }, .{ 3, 1.2, 6 });
    const settings = Settings.of(.{}, 0).withLeaps(.{ .far = 2, .up = 1.5, .drop = 2 });
    var before: [4]tile_mod.Tile = undefined;
    for (&before, 0..) |*tile, index| tile.* = try level.tile(&settings, @as(i32, @intCast(index % 2)) - 1, @as(i32, @intCast(index / 2)) - 1, null);
    // Then a wall across all four of them.
    try level.box(.{ -9, 0, -2 }, .{ 9, 3, -1.6 });
    var after: [4]tile_mod.Tile = undefined;
    for (&after, before) |*tile, old| tile.* = try level.tile(&settings, old.x, old.z, null);

    var whole: Mesh = .init(testing.allocator, settings);
    defer whole.deinit();
    try putIn(&whole, &after);
    for ([_][]const tile_mod.Tile{ &.{}, &before }) |old| {
        // Every request for memory is refused in its turn, and all after it.
        var requests: usize = 0;
        while (true) : (requests += 1) {
            errdefer std.debug.print("request {d}, {d} tiles before\n", .{ requests, old.len });
            var memory: testing.FailingAllocator = .init(steady_memory.allocator, .{});
            var mesh: Mesh = .init(memory.allocator(), settings);
            defer mesh.deinit();
            try putIn(&mesh, old);
            memory.fail_index = memory.alloc_index + requests;
            const done = if (putIn(&mesh, &after)) true else |err| fails: {
                try testing.expectEqual(error.OutOfMemory, err);
                break :fails false;
            };
            // Whoever asks it meanwhile hears of ground that is there.
            for (0..19 * 19) |number| {
                const x = @as(f32, @floatFromInt(number % 19)) - 9;
                const z = @as(f32, @floatFromInt(number / 19)) - 9;
                const spot = mesh.nearest(.{ x, 0, z }, .{ 0.5, 0.5, 0.5 }) orelse continue;
                try testing.expect(mesh.polygonOf(spot.ref) != null);
            }
            memory.fail_index = std.math.maxInt(usize);
            try putIn(&mesh, &after);
            try testing.expectEqual(whole.digest, mesh.digest);
            for (&after) |*tile| {
                const here = &mesh.slots.items[mesh.slotAt(tile.x, tile.z).?];
                const there = &whole.slots.items[whole.slotAt(tile.x, tile.z).?];
                try testing.expectEqualDeep(there.crossings, here.crossings);
                try testing.expectEqual(there.ends.len, here.ends.len);
                try testing.expectEqual(there.landings.len, here.landings.len);
                for (there.landings, here.landings) |right, landing| try testing.expectEqual(right.item, landing.item);
            }
            if (done) break;
        }
        // Tiles, seams and leaps are all made of something.
        try testing.expect(requests > 20);
    }
}

test "navmesh mesh: links past the most it numbers are left out, and one taken out makes room" {
    var mesh: Mesh = .init(testing.allocator, .of(.{}, 0));
    defer mesh.deinit();
    const ladder: link_mod.Link = .{ .from = .{ 0, 0, 0 }, .to = .{ 1, 3, 0 }, .kind = .ladder };
    for (0..mesh_mod.most_placed) |number| try testing.expectEqual(@as(?u16, @intCast(number)), try mesh.placeLink(ladder));
    try testing.expectEqual(@as(?u16, null), try mesh.placeLink(ladder));
    mesh.unplaceLink(40);
    mesh.unplaceLink(40);
    try testing.expectEqual(@as(?u16, 40), try mesh.placeLink(ladder));
    try testing.expectEqual(@as(?u16, null), try mesh.placeLink(ladder));
}

test "navmesh walker: a step slides along a wall and never through it" {
    var level = try openGround(20);
    try level.box(.{ -10, 0, 2 }, .{ 10, 3, 2.4 });
    var stage = try Stage.init(level, .{ -2, -2 }, .{ 1, 1 });
    defer stage.deinit();
    const filter: Filter = .{};
    var at = try stage.spot(-5, 0, 1);
    // Pushed into the wall at a slant for sixty steps.
    for (0..60) |_| {
        at = search.slide(&stage.mesh, &filter, at, .{ at.point[0] + 0.1, 0, at.point[2] + 0.1 });
        try testing.expect(at.point[2] < 1.75);
        try testing.expect(stage.mesh.contains(at.ref, at.point));
    }
    try testing.expectApproxEqAbs(@as(f32, 1), at.point[0], 0.1);
    try testing.expectApproxEqAbs(@as(f32, 1.6), at.point[2], 0.15);
}

test "navmesh walker: sight runs to the wall and no farther" {
    var level = try openGround(20);
    try level.box(.{ 3, 0, -3 }, .{ 3.4, 3, 3 });
    var stage = try Stage.init(level, .{ -2, -2 }, .{ 1, 1 });
    defer stage.deinit();
    const filter: Filter = .{};
    const start = try stage.spot(-7, 0, 0.3);
    try testing.expectApproxEqAbs(@as(f32, 9.6 / 20.0), search.sight(&stage.mesh, &filter, start, .{ 13, 0, 0.3 }), 0.01);
    try testing.expectEqual(@as(f32, 1), search.sight(&stage.mesh, &filter, start, .{ 1.5, 0, 9 }));
    try testing.expectEqual(@as(f32, 1), search.sight(&stage.mesh, &filter, start, .{ -14, 0, -9 }));
}

test "navmesh narrow: an opening across the border of two tiles is as wide as both parts of it" {
    // The wall stands on the border along x, and its opening at that along z.
    for ([_]struct { f32, narrows.Room }{ .{ 1, .narrow }, .{ 1.4, .narrow }, .{ 2.2, .tight }, .{ 3, .tight }, .{ 4.4, .wide } }) |case| {
        const wide, const room = case;
        for ([_]f32{ -0.9, -0.3, 0, 0.5, 1.1 }) |middle| {
            var level = try openGround(14);
            try level.box(.{ -14, 0, -0.15 }, .{ middle - wide / 2, 3, 0.15 });
            try level.box(.{ middle + wide / 2, 0, -0.15 }, .{ 14, 3, 0.15 });
            var stage = try Stage.init(level, .{ -1, -1 }, .{ 0, 0 });
            defer stage.deinit();
            const free = wide / 2 - stage.settings.size.radius;
            for ([_]f32{ -0.7, -0.2, 0.3, 0.8 }) |share| for ([_]f32{ -0.05, 0.05 }) |z| {
                const point = [3]f32{ middle + free * share, 0, z };
                errdefer std.debug.print("{d} m wide round {d}, at {any}\n", .{ wide, middle, point });
                const spot = try stage.spot(point[0], point[1], point[2]);
                try testing.expectEqual(room, stage.mesh.roomAt(spot.ref, point));
            };
        }
    }
}
