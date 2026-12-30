//! Questions about the ground of small levels of boxes.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const support = @import("../components/behaviour_test_support.zig");
const Transform = @import("../math/transform.zig").Transform;
const test_stage = @import("test_stage.zig");
const system = @import("system.zig");
const search = @import("search.zig");
const questions = @import("questions.zig");

const Entity = support.Entity;
const Questions = questions.Questions;
const Stage = test_stage.Stage;
const sentTo = test_stage.sentTo;
const reader: system.Reader = .{};

fn asked(stage: *Stage) !Questions {
    return .ofGame(&stage.navigation, &stage.fixture.world, &reader, &stage.pool);
}

/// Two rooms with a doorway, a table and a roof nobody gets onto.
fn house(stage: *Stage) !void {
    _ = try stage.box(.{ -16, -1, -12 }, .{ 16, 0, 12 });
    _ = try stage.box(.{ -16, 0, -0.2 }, .{ 4, 3, 0.2 });
    _ = try stage.box(.{ 5.2, 0, -0.2 }, .{ 16, 3, 0.2 });
    _ = try stage.box(.{ -9, 0, 5 }, .{ -6, 2.5, 8 });
}

test "navmesh question: the nearest place to stand, and none where there is none near" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try house(&stage);
    var ask = try asked(&stage);
    // In the middle of the block: beside it, a body's width off.
    const beside = (try ask.nearest(&.{}, .{ .point = .{ -6.4, 0, 6.5 } }, 3)).?;
    try testing.expectApproxEqAbs(@as(f32, 0), beside[1], 0.02);
    try testing.expect(beside[0] > -5.7 and beside[0] < -5.4);
    try testing.expectEqual(null, try ask.nearest(&.{}, .{ .point = .{ 40, 0, 0 } }, 5));
    try testing.expectEqual(null, try ask.nearest(&.{}, .{ .point = .{ std.math.nan(f32), 0, 0 } }, 5));
    // On top of the block there is ground as well.
    const above = (try ask.nearest(&.{}, .{ .point = .{ -7.5, 2.6, 6.5 } }, 3)).?;
    try testing.expectApproxEqAbs(@as(f32, 2.5), above[1], 0.02);
}

test "navmesh question: a way is as long as it is on foot, and says where it ends when it does not get there" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    try house(&stage);
    var ask = try asked(&stage);
    var turns: [64]questions.Turn = undefined;
    const around = try ask.route(&.{}, .{ .point = .{ -8, 0, -4 } }, .{ .point = .{ -8, 0, 3 } }, 2, &turns);
    try testing.expectEqual(questions.Outcome.found, around.outcome);
    // Through the doorway at x 4.6 and back.
    try testing.expect(around.metres > 25 and around.metres < 28);
    try testing.expect(around.turns.len >= 2);
    try testing.expectApproxEqAbs(@as(f32, 3), around.turns[around.turns.len - 1].point[2], 0.05);
    try testing.expect(!around.short);

    const roof = try ask.route(&.{}, .{ .point = .{ 0, 0, 4 } }, .{ .point = .{ -7.5, 2.5, 6.5 } }, 1, &turns);
    try testing.expectEqual(questions.Outcome.partial, roof.outcome);
    try testing.expectApproxEqAbs(@as(f32, 2.5), roof.goal.?[1], 0.02);
    // As near as it gets: at the foot of the block.
    try testing.expect(search.flatDistance(roof.end, .{ -7.5, 0, 6.5 }) < 2.6);
    // Somebody who jumps that high gets up.
    const jumper: questions.Who = .{ .jump_up = 2.6, .drop = 3 };
    const up = try ask.route(&jumper, .{ .point = .{ 0, 0, 4 } }, .{ .point = .{ -7.5, 2.5, 6.5 } }, 1, &turns);
    try testing.expectEqual(questions.Outcome.found, up.outcome);
    // 5.4 m over the ground, 2.5 m up and a little on.

    try testing.expect(up.metres > 8 and up.metres < 10.5);
    // From nowhere there is no way at all.
    const nowhere = try ask.route(&.{}, .{ .point = .{ 60, 0, 0 } }, .{ .point = .{ 0, 0, 4 } }, 2, &turns);
    try testing.expectEqual(questions.Outcome.nowhere, nowhere.outcome);
}

test "navmesh question: a place nearby is on the ground, no farther than it was told, and anywhere in reach" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try house(&stage);
    var ask = try asked(&stage);
    const from = [3]f32{ 4.6, 0, -3 };
    var beyond: usize = 0;
    var left: usize = 0;
    var generator = std.Random.DefaultPrng.init(3);
    const draws = generator.random();
    var turns: [64]questions.Turn = undefined;
    for (0..200) |_| {
        const found = (try ask.random(&.{}, .{ .point = from }, 8, .{ draws.float(f32), draws.float(f32), draws.float(f32) })).?;
        try testing.expect(found.metres <= 8.01);
        const way = try ask.route(&.{}, .{ .point = from }, .{ .point = found.place }, 0.1, &turns);
        try testing.expectEqual(questions.Outcome.found, way.outcome);
        try testing.expect(way.metres <= 8.05);
        beyond += @intFromBool(found.place[2] > 0);
        left += @intFromBool(found.place[0] < from[0]);
    }
    // Some of them through the doorway, and as many to one side as to the other.
    try testing.expect(beyond > 20 and beyond < 100);
    try testing.expect(left > 70 and left < 130);
}

test "navmesh question: from a chest or a house it is the side that takes least, and nobody wanders about on a lid" {
    var generator = std.Random.DefaultPrng.init(5);
    const draws = generator.random();
    var turns: [64]questions.Turn = undefined;
    // On the chest there is room for one, and no way down.
    for ([_][2]f32{ .{ 0.5, 0.9 }, .{ 3, 6 } }) |size| {
        const half = size[0];
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -16, -1, -16 }, .{ 16, 0, 16 });
        const thing: questions.Place = .{ .entity = try stage.box(.{ -half, 0, -half }, .{ half, size[1], half }) };
        var ask = try asked(&stage);
        for ([_][2]f32{ .{ 9, 0 }, .{ 0, 9 }, .{ -9, 0 }, .{ 0, -9 } }) |lane| {
            const place: questions.Place = .{ .point = .{ lane[0], 0, lane[1] } };
            const back = try ask.route(&.{}, place, thing, 2, &turns);
            const there = try ask.route(&.{}, thing, place, 2, &turns);
            errdefer std.debug.print("{d} m wide, to {d} {d}: {t}, {d:.2} m from {d:.2}, and {d:.2} m back\n", .{ half * 2, lane[0], lane[1], there.outcome, there.metres, @as(@Vector(3, f32), there.start), back.metres });
            try testing.expectEqual(questions.Outcome.found, there.outcome);
            try testing.expectApproxEqAbs(8.6 - half, there.metres, 0.2);
            try testing.expectApproxEqAbs(back.metres, there.metres, 0.1);
            try testing.expect(try ask.reaches(&.{}, thing, place, 2));
        }
        // All round it.
        var sides: [2][2]u32 = @splat(@splat(0));
        for (0..80) |_| {
            const found = (try ask.random(&.{}, thing, 5, .{ draws.float(f32), draws.float(f32), draws.float(f32) })).?;
            try testing.expectApproxEqAbs(@as(f32, 0), found.place[1], 0.05);
            sides[@intFromBool(found.place[0] > 0)][@intFromBool(found.place[2] > 0)] += 1;
        }
        errdefer std.debug.print("{d} m wide: {any}\n", .{ half * 2, sides });
        for (sides) |row| for (row) |count| try testing.expect(count > 5);
        const spot = (try ask.bestSpot(&.{}, thing, &.{ .radius = 5 }, null)).?;
        try testing.expectApproxEqAbs(@as(f32, 0), spot.place[1], 0.05);
    }

    // A stage has steps, and is as good as the ground round it.
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -7, -1, -7 }, .{ 9, 0, 7 });
    const podium: questions.Place = .{ .entity = try stage.box(.{ -4, 0, -4 }, .{ 4, 1, 4 }) };
    for ([_]f32{ 4, 4.6, 5.2 }, [_]f32{ 0.75, 0.5, 0.25 }) |begins, high| _ = try stage.box(.{ begins, 0, -1 }, .{ begins + 0.6, high, 1 });
    var ask = try asked(&stage);
    var above: u32 = 0;
    for (0..80) |_| {
        const found = (try ask.random(&.{}, podium, 3, .{ draws.float(f32), draws.float(f32), draws.float(f32) })).?;
        above += @intFromBool(found.place[1] > 0.95);
    }
    errdefer std.debug.print("{d} of 80 on the stage\n", .{above});
    try testing.expect(above > 10 and above < 70);
}

/// Sight in a level of upright boxes.
const Boxes = struct {
    world: *const @TypeOf(@as(Stage, undefined).fixture.world),

    fn clear(context: *anyopaque, from: [3]f32, to: [3]f32, ignore: []const Entity) bool {
        const self: *const Boxes = @ptrCast(@alignCast(context));
        for (self.world.entitiesWith(components.Collider)) |entity| {
            if (std.mem.indexOfScalar(Entity, ignore, entity) != null) continue;
            const box = self.world.getComponent(entity, components.Collider).?;
            const middle = self.world.getComponent(entity, Transform).?.position;
            var enters: f32 = 0;
            var leaves: f32 = 1;
            inline for (0..3) |lane| {
                const way = to[lane] - from[lane];
                const low = middle[lane] - box.size[lane] - from[lane];
                const high = middle[lane] + box.size[lane] - from[lane];
                if (@abs(way) < 1e-6) {
                    if (low > 0 or high < 0) leaves = -1;
                } else {
                    enters = @max(enters, @min(low / way, high / way));
                    leaves = @min(leaves, @max(low / way, high / way));
                }
            }
            if (enters < leaves) return false;
        }
        return true;
    }
};

test "navmesh question: a spot to hide from somebody, one that sees them, and how far off" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try house(&stage);
    var boxes: Boxes = .{ .world = &stage.fixture.world };
    const eyes: questions.Eyes = .{ .context = &boxes, .clear = Boxes.clear };
    const guard = try stage.agent(.{ -3, 0, 7 }, .{});
    const player: questions.Place = .{ .point = .{ 2, 1.6, 10 } };
    var ask = try asked(&stage);

    const cover = (try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &.{ .radius = 15, .hidden_from = &.{player} }, eyes)).?;
    // Behind the block, out of the line from the player's eye, and the nearest such place.
    try testing.expect(!Boxes.clear(&boxes, .{ 2, 1.6, 10 }, .{ cover.place[0], 1.6, cover.place[2] }, &.{}));
    try testing.expect(cover.metres < 9);
    try testing.expect(cover.place[0] < -5.4);

    const post = (try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &.{ .radius = 15, .sees = player, .range = .{ 6, 9 }, .prefer = .far }, eyes)).?;
    const off = search.distance(post.place, .{ 2, 0, 10 });
    try testing.expect(off > 5.9 and off <= 9.1);
    try testing.expect(Boxes.clear(&boxes, .{ post.place[0], 1.62, post.place[2] }, .{ 2, 1.6, 10 }, &.{}));

    // Two who hide do not take the same spot.
    const second = try stage.agent(.{ -3, 0, 6 }, sentTo(cover.place));
    _ = second;
    const other = (try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &.{ .radius = 15, .hidden_from = &.{player}, .apart = 1.5 }, eyes)).?;
    try testing.expect(search.distance(other.place, cover.place) >= 1.5);
    // Nothing hides from somebody who is everywhere.
    const overhead: questions.Place = .{ .point = .{ -3, 40, 7 } };
    try testing.expectEqual(null, try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &.{ .radius = 6, .hidden_from = &.{overhead} }, eyes));
}

test "navmesh question: a road is worth a detour, though it leads away from the goal at first" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -30, -1, -8 }, .{ 30, 0, 16 });
    // To one side, along, and back.
    try stage.patch(.{ -20, 5 }, .{ 1.2, 6 }, 0.3);
    try stage.patch(.{ 0, 10 }, .{ 21.2, 1.2 }, 0.3);
    try stage.patch(.{ 20, 5 }, .{ 1.2, 6 }, 0.3);
    const ends = [2]questions.Place{ .{ .point = .{ -20, 0, 0 } }, .{ .point = .{ 20, 0, 0 } } };
    var ask = try asked(&stage);
    // That there is a way is seen from the straight one.
    try testing.expect(try ask.reaches(&.{}, ends[0], ends[1], 1));
    const for_any = stage.navigation.grounds.stats().tiles;
    var turns: [64]questions.Turn = undefined;
    const way = try ask.route(&.{}, ends[0], ends[1], 1, &turns);
    errdefer std.debug.print("{d:.2} m\n", .{way.metres});
    try testing.expectEqual(questions.Outcome.found, way.outcome);
    // 40 m straight on, or all of 60 m on the road.
    try testing.expect(way.metres > 52 and way.metres < 61);
    try testing.expect(!way.short);
    try testing.expect(stage.navigation.grounds.stats().tiles > for_any);
}

test "navmesh question: beside cheap ground that lies behind it, the way goes straight on" {
    for ([_]f32{ 2.5, 3.2, 4 }) |from| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -30, -1, -30 }, .{ 30, 0, 30 });
        try stage.patch(.{ 0, 5 }, .{ 1.2, 6 }, 0.3);
        var ask = try asked(&stage);
        var turns: [64]questions.Turn = undefined;
        // Over the corner of a tile, where one polygon is come into in more than one way.
        const way = try ask.route(&.{}, .{ .point = .{ from, 0, -0.3 } }, .{ .point = .{ 20, 0, 0.3 } }, 1, &turns);
        errdefer std.debug.print("from {d}: {t}, {d:.3} m\n", .{ from, way.outcome, way.metres });
        try testing.expectEqual(questions.Outcome.found, way.outcome);
        try testing.expectApproxEqAbs(@sqrt((20 - from) * (20 - from) + 0.36), way.metres, 0.02);
    }
}

test "navmesh question: a way is the same one whatever of the ground was built before" {
    var later: usize = 0;
    for (0..4) |seed| {
        var generator = std.Random.DefaultPrng.init(seed);
        const random = generator.random();
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -30, -1, -14 }, .{ 30, 0, 14 });
        for (0..12) |number| {
            const middle = placeIn(random);
            const long = 3 + random.float(f32) * 8;
            const half: [2]f32 = if (number % 2 == 0) .{ long, 0.2 } else .{ 0.2, long };
            _ = try stage.box(.{ middle[0] - half[0], 0, middle[2] - half[1] }, .{ middle[0] + half[0], 3, middle[2] + half[1] });
        }
        for ([_]f32{ 0.3, 0.6, 4 }) |cost| {
            const middle = placeIn(random);
            try stage.patch(.{ middle[0], middle[2] }, .{ 2 + random.float(f32) * 9, 2 + random.float(f32) * 5 }, cost);
        }
        const ends = [2]questions.Place{ .{ .point = placeIn(random) }, .{ .point = placeIn(random) } };
        var ask = try asked(&stage);
        var turns: [128]questions.Turn = undefined;
        const first = try ask.route(&.{}, ends[0], ends[1], 1, &turns);
        const tiles = stage.navigation.grounds.stats().tiles;
        // All there is to walk on.
        _ = try ask.random(&.{}, ends[0], 400, .{ 0.5, 0.5, 0.5 });
        later += stage.navigation.grounds.stats().tiles - tiles;
        const last = try ask.route(&.{}, ends[0], ends[1], 1, &turns);
        errdefer std.debug.print("level {d}: {t}, {d:.2} m and then {d:.2} m\n", .{ seed, first.outcome, first.metres, last.metres });
        try testing.expectEqual(last.outcome, first.outcome);
        try testing.expectApproxEqAbs(last.metres, first.metres, 0.01);
    }
    try testing.expect(later > 20);
}

fn placeIn(random: std.Random) [3]f32 {
    return .{ random.float(f32) * 56 - 28, 0, random.float(f32) * 24 - 12 };
}

test "navmesh question: when no more ground may be built, it is the best way over what there is" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    _ = try stage.box(.{ -70, -1, -50 }, .{ 70, 0, 50 });
    // A road far off, for the sake of which it would look at all of the level.
    try stage.patch(.{ 0, 44 }, .{ 60, 2 }, 0.1);
    const ends = [2]questions.Place{ .{ .point = .{ -60, 0, 0.5 } }, .{ .point = .{ 60, 0, 0.5 } } };
    var ask = try asked(&stage);
    var turns: [64]questions.Turn = undefined;
    const view = try ask.viewFor(&.{});
    // A strip from one to the other.
    _ = try ask.cover(&view, .{ -62, 0 }, .{ 62, 1 });
    ask.left = 0;
    const way = try ask.route(&.{}, ends[0], ends[1], 1, &turns);
    try testing.expectEqual(questions.Outcome.found, way.outcome);
    try testing.expectApproxEqAbs(@as(f32, 120), way.metres, 0.01);
    try testing.expect(way.short);
    try testing.expect(try ask.reaches(&.{}, ends[0], ends[1], 1));
    // There is nothing beyond the strip to go over.
    try testing.expect(!try ask.reaches(&.{}, ends[0], .{ .point = .{ 60, 0, 30 } }, 1));
    ask.left = 400;
    const better = try ask.route(&.{}, ends[0], ends[1], 1, &turns);
    try testing.expect(better.metres > 130 and !better.short);
}

test "navmesh question: a low wall hides who crouches behind it, and from who crouches before it" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    _ = try stage.box(.{ -12, 0, -0.2 }, .{ 8, 1.5, 0.2 });
    var boxes: Boxes = .{ .world = world };
    const eyes: questions.Eyes = .{ .context = &boxes, .clear = Boxes.clear };
    const guard = try stage.agent(.{ 0, 0.9, 3 }, .{});
    const player = try stage.agent(.{ 0, 0.9, -5 }, .{});
    for ([_]Entity{ guard, player }) |who| try world.setComponent(who, components.CharacterBody, .{});
    const wish: questions.Wish = .{ .radius = 6, .hidden_from = &.{.{ .entity = player }} };
    var ask = try asked(&stage);
    // The head of who stands shows over it.
    try testing.expectEqual(null, try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &wish, eyes));
    // Who will crouch there asks for a place that is high enough for that.
    const low = (try ask.bestSpot(&.{ .entity = guard, .height = 1 }, .{ .entity = guard }, &wish, eyes)).?;
    try testing.expect(low.place[2] > 0.5);
    world.getComponentMut(guard, components.CharacterBody).?.crouch = true;
    const own = (try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &wish, eyes)).?;
    try testing.expectEqual(low.place, own.place);
    // And who crouches does not see over it.
    world.getComponentMut(guard, components.CharacterBody).?.crouch = false;
    world.getComponentMut(player, components.CharacterBody).?.crouch = true;
    try testing.expect(try ask.bestSpot(&.{ .entity = guard }, .{ .entity = guard }, &wish, eyes) != null);
}

test "navmesh question: somebody who looks on changes nothing in the game" {
    var plain: ?u64 = null;
    for ([_]bool{ false, true }) |looks| {
        var stage = try Stage.init(2);
        defer stage.deinit();
        try house(&stage);
        _ = try stage.agent(.{ -8, 0, -4 }, sentTo(.{ -8, 0, 3 }));
        var own: system.Navigation = .init(testing.allocator, testing.allocator);
        defer own.deinit();
        for (0..120) |number| {
            try stage.tick();
            if (!looks or number % 30 != 0) continue;
            var ask: Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
            var turns: [64]questions.Turn = undefined;
            const way = try ask.route(&.{}, .{ .point = .{ -8, 0, 3 } }, .{ .point = .{ 14, 0, -10 } }, 2, &turns);
            try testing.expectEqual(questions.Outcome.found, way.outcome);
        }
        const digest = stage.navigation.digest().?;
        if (plain) |known| try testing.expectEqual(known, digest);
        plain = digest;
    }
}

test "navmesh question: somebody who looks on sees the level as it is now" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try house(&stage);
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    const world = &stage.fixture.world;
    var turns: [64]questions.Turn = undefined;
    const from: questions.Place = .{ .point = .{ 4.6, 0, -4 } };
    const to: questions.Place = .{ .point = .{ 4.6, 0, 4 } };
    // And two places 20 m from the doorway, where nothing changes.
    const far_from: questions.Place = .{ .point = .{ -14, 0, -10 } };
    const far_to: questions.Place = .{ .point = .{ -14, 0, 10 } };
    var open: Questions = try .ofOnlooker(&own, world, &reader, &stage.pool);
    try testing.expectApproxEqAbs(@as(f32, 8), (try open.route(&.{}, from, to, 1, &turns)).metres, 0.05);
    const long = (try open.route(&.{}, far_from, far_to, 1, &turns)).metres;
    try testing.expect(long > 40);
    // The doorway is walled up, and a new one broken through at once.
    const plug = try stage.box(.{ 3.8, 0, -0.2 }, .{ 5.4, 3, 0.2 });
    var shut: Questions = try .ofOnlooker(&own, world, &reader, &stage.pool);
    try testing.expectEqual(questions.Outcome.partial, (try shut.route(&.{}, far_from, far_to, 1, &turns)).outcome);
    try testing.expectEqual(questions.Outcome.partial, (try shut.route(&.{}, from, to, 1, &turns)).outcome);
    world.destroyEntity(plug);
    var again: Questions = try .ofOnlooker(&own, world, &reader, &stage.pool);
    try testing.expectApproxEqAbs(long, (try again.route(&.{}, far_from, far_to, 1, &turns)).metres, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 8), (try again.route(&.{}, from, to, 1, &turns)).metres, 0.05);
}

test "navmesh question: the ground round somebody who looks on is looked for once, until something changes" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try house(&stage);
    const world = &stage.fixture.world;
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    const Look = struct {
        /// Tiles looked for and tiles built for one picture from `eye`.
        fn at(on: *Stage, navigation: *system.Navigation, eye: [3]f32) ![2]u64 {
            const before = [2]u64{ navigation.grounds.looked_for, navigation.grounds.built };
            var ask: Questions = try .ofOnlooker(navigation, &on.fixture.world, &reader, &on.pool);
            const view = try ask.viewFor(&.{});
            try ask.coverRound(&view, eye);
            // What it is asked for is there, and nobody lets go of it.
            const settings = &view.mesh.settings;
            for ([_][2]f32{ .{ -15, -11 }, .{ 15, 11 }, .{ 4.6, 0 } }) |place| {
                const slot = view.mesh.slotAt(settings.tileOf(place[0]), settings.tileOf(place[1])) orelse return error.TileMissing;
                try testing.expectEqual(navigation.now, view.mesh.slots.items[slot].wanted_at);
            }
            return .{ navigation.grounds.looked_for - before[0], navigation.grounds.built - before[1] };
        }
    };
    const first = try Look.at(&stage, &own, .{ 0, 2, 0 });
    try testing.expect(first[0] > 12 and first[1] == first[0]);
    // Wherever they go: it is the same square.
    for ([_]f32{ 0, 0, 3, 9 }) |x| try testing.expectEqual([2]u64{ 0, 0 }, try Look.at(&stage, &own, .{ x, 2, 1 }));
    // A box is put down: only the ground round it is made anew.
    const crate = try stage.box(.{ 9, 0, 5 }, .{ 10, 1, 6 });
    const changed = try Look.at(&stage, &own, .{ 0, 2, 0 });
    try testing.expect(changed[0] == first[0] and changed[1] > 0 and changed[1] < first[1]);
    try testing.expectEqual([2]u64{ 0, 0 }, try Look.at(&stage, &own, .{ 0, 2, 0 }));
    world.destroyEntity(crate);
    try testing.expectEqual(changed, try Look.at(&stage, &own, .{ 0, 2, 0 }));
    // The level grows past the square.
    _ = try stage.box(.{ 16, -1, -12 }, .{ 40, 0, 12 });
    const grown = try Look.at(&stage, &own, .{ 0, 2, 0 });
    try testing.expect(grown[0] > first[0] and grown[1] > 0);
    try testing.expectEqual([2]u64{ 0, 0 }, try Look.at(&stage, &own, .{ 0, 2, 0 }));
}

test "navmesh question: somebody who looks on is answered for the size they name, however many they named before" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // A door 1.3 m wide, and a way round it for whoever is too big.
    _ = try stage.box(.{ -12, -1, -8 }, .{ 12, 0, 8 });
    _ = try stage.box(.{ -12, 0, -0.2 }, .{ -0.65, 3, 0.2 });
    _ = try stage.box(.{ 0.65, 0, -0.2 }, .{ 7, 3, 0.2 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var turns: [64]questions.Turn = undefined;
    for ([_]f32{ 0.7, 0.75, 0.8, 0.85, 0.9, 0.95, 1, 1.05, 0.3, 0.4, 0.75, 0.35 }) |radius| {
        var ask: Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
        const way = try ask.route(&.{ .radius = radius }, .{ .point = .{ 0, 0, -4 } }, .{ .point = .{ 0, 0, 4 } }, 1, &turns);
        errdefer std.debug.print("{d} m wide: {t}, {d:.2} m\n", .{ radius * 2, way.outcome, way.metres });
        try testing.expectEqual(questions.Outcome.found, way.outcome);
        try testing.expect(if (radius < 0.6) way.metres < 8.1 else way.metres > 14);
    }
}

test "navmesh question: who leaps farther than anybody before is answered with those leaps, at once" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    // Two banks 2.5 m apart, and a bridge at their far end.
    _ = try stage.box(.{ -2, -1, -20 }, .{ 40, 0, 0 });
    _ = try stage.box(.{ -2, -1, 2.5 }, .{ 40, 0, 20 });
    _ = try stage.box(.{ 37, -1, -1 }, .{ 40, 0, 3.5 });
    var turns: [64]questions.Turn = undefined;
    const from: questions.Place = .{ .point = .{ 0, 0, -18 } };
    const to: questions.Place = .{ .point = .{ 0, 0, 18 } };
    var ask = try asked(&stage);
    const round = try ask.route(&.{}, from, to, 1, &turns);
    try testing.expectEqual(.found, round.outcome);
    try testing.expect(round.metres > 80);
    // The ground is there, built before anybody leapt.
    const over = try ask.route(&.{ .jump_far = 3 }, from, to, 1, &turns);
    try testing.expectEqual(.found, over.outcome);
    try testing.expectApproxEqAbs(36, over.metres, 0.5);
    var jumps: u32 = 0;
    for (over.turns) |*turn| jumps += @intFromBool(!turn.link.isNone());
    try testing.expectEqual(1, jumps);
    // So is what somebody reaches who leaps farther still.
    var beyond: u32 = 0;
    for (0..24) |number| {
        const draw = (@as(f32, @floatFromInt(number)) + 0.5) / 24;
        const spot = (try ask.random(&.{ .jump_far = 4 }, .{ .point = .{ 10, 0, -2 } }, 9, .{ draw, 0.3, 0.3 })).?;
        beyond += @intFromBool(spot.place[2] > 2.5);
    }
    try testing.expect(beyond > 2);
    try testing.expect(!ask.short);
}

test "navmesh question: one tick builds so much ground and no more, and says when that was not enough" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -4, -1, -4 }, .{ 2400, 0, 4 });
    var turns: [64]questions.Turn = undefined;
    var ask = try asked(&stage);
    const far = try ask.route(&.{}, .{ .point = .{ 0, 0, 0 } }, .{ .point = .{ 2390, 0, 0 } }, 2, &turns);
    try testing.expect(far.outcome != .found and far.short and far.far);
    try testing.expect(stage.navigation.grounds.built <= questions.tiles_a_tick);
    // What was not enough for that is enough for the next one.
    const near = try ask.route(&.{}, .{ .point = .{ 0, 0, 0 } }, .{ .point = .{ 60, 0, 0 } }, 2, &turns);
    try testing.expect(near.outcome == .found and !near.short and !near.far);
    // Another question in the same tick gets nothing built; one a tick later does.
    const second = try asked(&stage);
    try testing.expectEqual(0, second.left);
    stage.navigation.now += 1;
    const third = try asked(&stage);
    try testing.expectEqual(questions.tiles_a_tick, third.left);
}
