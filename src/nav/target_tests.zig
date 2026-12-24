//! Sent to something solid, such as a chest or a closed door: the ground on
//! every side of it is as near, and the way goes to the one that takes least.
//! Sent to something on a wall it is the ground on this side of the wall.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const nobody = @import("../ecs/world.zig").null_entity;
const settings_mod = @import("settings.zig");
const search = @import("search.zig");
const Reader = @import("sources.zig").Reader;
const questions = @import("questions.zig");
const test_level = @import("test_level.zig");
const test_stage = @import("test_stage.zig");

const Target = search.Target;
const Stage = test_stage.Stage;
/// A place, to print it.
const Place = @Vector(3, f32);
const reach = [3]f32{ 1.4, 4, 1.4 };
const everywhere = std.math.maxInt(u64);

test "navmesh target: of several ends a way leads to the one that takes least" {
    var generator = std.Random.DefaultPrng.init(0x7a26);
    const random = generator.random();
    const settings: settings_mod.Settings = .of(.{}, 0);
    const side = 2 * settings.tileSize();
    const filter: search.Filter = .{};
    var searcher: search.Searcher = .init(testing.allocator);
    defer searcher.deinit();
    var several: usize = 0;
    var bad: usize = 0;
    for (0..40) |round| {
        var level: test_level.Level = .init(testing.allocator);
        defer level.deinit();
        try level.box(.{ 0.5, -1, 0.5 }, .{ side - 0.5, 0, side - 0.5 });
        // Walls, chests and tables, some of them against each other.
        var places: [8][3]f32 = undefined;
        for (&places) |*place| {
            const long = 0.1 + random.float(f32) * (if (random.boolean()) @as(f32, 4) else 0.8);
            const half = if (random.boolean()) [2]f32{ long, 0.1 + random.float(f32) * 0.7 } else [2]f32{ 0.1 + random.float(f32) * 0.7, long };
            place.* = .{ 1 + random.float(f32) * (side - 2), 0.5, 1 + random.float(f32) * (side - 2) };
            try level.box(.{ place[0] - half[0], 0, place[2] - half[1] }, .{ place[0] + half[0], 1, place[2] + half[1] });
        }
        var mesh = try test_level.meshOf(testing.allocator, &level, &settings, .{ 0, 0 }, .{ 1, 1 });
        defer mesh.deinit();
        for (places) |place| for (0..4) |_| {
            const from = [3]f32{ random.float(f32) * side, 0, random.float(f32) * side };
            const start = mesh.nearest(from, .{ 2, 0.5, 2 }) orelse continue;
            const target = Target.at(&mesh, place, nobody, reach, everywhere, null) orelse continue;
            several += @intFromBool(target.count > 0);
            // Each of them alone.
            var least = std.math.inf(f32);
            for (0..@as(usize, target.count) + 1) |number| {
                const end = target.endAt(number);
                const alone = try searcher.find(&mesh, &filter, start, &.{ .spot = end.spot }, .{});
                if (alone.outcome == .found) least = @min(least, alone.cost + end.more);
            }
            const route = try searcher.find(&mesh, &filter, start, &target, .{});
            if (route.outcome != .found) {
                bad += @intFromBool(std.math.isFinite(least));
                continue;
            }
            const last = route.legs[route.legs.len - 1].ref;
            const end = target.endAt(target.endIn(last) orelse return error.EndsElsewhere);
            try testing.expectEqual(end.spot.point, route.end);
            // Where a way enters a polygon is a guess, a little off now and then.
            if (route.cost + end.more <= least * 1.1 + 0.05) continue;
            std.debug.print("round {d}: from {d:.2} to {d:.2}: {d:.3} m and {d:.3} on top, the best of {d} alone is {d:.3}\n", .{ round, @as(Place, start.point), @as(Place, place), route.cost, end.more, target.count + 1, least });
            bad += 1;
        };
    }
    try testing.expect(several > 400);
    try testing.expectEqual(0, bad);
}

test "navmesh target: a place on the ground, over it or just beside it has one end, one in a thing has one on every side" {
    const settings: settings_mod.Settings = .of(.{}, 0);
    var level: test_level.Level = .init(testing.allocator);
    defer level.deinit();
    // A house of two floors with a wall in the middle of both and another only
    // downstairs, a table wide enough to stand on and a chest that is not.
    try level.box(.{ 0.5, -1, 0.5 }, .{ 8, 0, 8 });
    try level.box(.{ 0.5, 2.8, 0.5 }, .{ 8, 3, 5 });
    try level.box(.{ 3.9, 0, 0.5 }, .{ 4.1, 2.8, 4 });
    try level.box(.{ 3.9, 3, 0.5 }, .{ 4.1, 6, 4 });
    try level.box(.{ 5.9, 0, 0.5 }, .{ 6.1, 2.8, 3 });
    try level.box(.{ 1.2, 0, 5.6 }, .{ 3, 0.9, 7.2 });
    try level.box(.{ 5.75, 0, 6.15 }, .{ 6.25, 0.7, 6.65 });
    var mesh = try test_level.meshOf(testing.allocator, &level, &settings, .{ 0, 0 }, .{ 0, 0 });
    defer mesh.deinit();
    const Case = struct { place: [3]f32, others: [2]u8, floor: f32 };
    for ([_]Case{
        .{ .place = .{ 2, 0, 2 }, .others = .{ 0, 0 }, .floor = 0 },
        // Somebody's middle, and somebody high up between two floors.
        .{ .place = .{ 2, 0.9, 2 }, .others = .{ 0, 0 }, .floor = 0 },
        .{ .place = .{ 2, 1.6, 2 }, .others = .{ 0, 0 }, .floor = 0 },
        .{ .place = .{ 2, 3.1, 2 }, .others = .{ 0, 0 }, .floor = 3 },
        // A little nearer to the wall than a body gets.
        .{ .place = .{ 3.6, 0, 2 }, .others = .{ 0, 0 }, .floor = 0 },
        // In the wall, on either floor, and in the chest.
        .{ .place = .{ 4, 1, 2 }, .others = .{ 1, Target.most_others }, .floor = 0 },
        .{ .place = .{ 4, 3.9, 2 }, .others = .{ 1, Target.most_others }, .floor = 3 },
        .{ .place = .{ 6, 0.35, 6.4 }, .others = .{ 3, Target.most_others }, .floor = 0 },
        // On a wall under a floor somebody could stand on.
        .{ .place = .{ 5.9, 1.5, 2 }, .others = .{ 0, Target.most_others }, .floor = 0 },
    }) |case| {
        const target = Target.at(&mesh, case.place, nobody, reach, everywhere, null).?;
        errdefer std.debug.print("{d}: {d} ends more, the first at {d:.2}\n", .{ @as(Place, case.place), target.count, @as(Place, target.spot.point) });
        try testing.expect(target.count >= case.others[0] and target.count <= case.others[1]);
        try testing.expectEqual(case.others[1] > 0, target.foot != null);
        for (0..@as(usize, target.count) + 1) |number| try testing.expectApproxEqAbs(case.floor, target.endAt(number).spot.point[1], 0.02);
    }
    // The table has ground on its top, which nobody gets onto, and round it.
    const table = Target.at(&mesh, .{ 2.1, 0.45, 6.4 }, nobody, reach, everywhere, null).?;
    try testing.expectApproxEqAbs(@as(f32, 0.9), table.spot.point[1], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0), table.foot.?.point[1], 0.02);
    try testing.expect(table.count >= 1);
    for (table.others[0..table.count]) |*other| try testing.expectApproxEqAbs(@as(f32, 0), other.spot.point[1], 0.02);
    // A thing whose place is where it stands is reached there.
    const low = Target.at(&mesh, .{ 2.1, 0, 6.4 }, nobody, reach, everywhere, null).?;
    try testing.expectApproxEqAbs(@as(f32, 0), low.spot.point[1], 0.02);
    // Sent onto the top itself it is the top, and nothing else.
    try testing.expectEqual(0, Target.at(&mesh, .{ 2.1, 0.9, 6.4 }, nobody, reach, everywhere, null).?.count);
}

test "navmesh target: sent to a wall, a chest or a table everybody goes to the side they come from" {
    // Two tiles meet at the first wall. Round any of them it is a long way.
    for ([_]f32{ 0, 0.05, 0.1, 3 }) |middle| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
        const wall = try stage.box(.{ middle - 0.15, 0, -13 }, .{ middle + 0.15, 3, 11 });
        const sides = [_]f32{ -1, 1 };
        var people: [sides.len][4]test_stage.Entity = undefined;
        for (&people, sides) |*row, side| for (row, [_]f32{ -4, -1, 0, 2 }) |*person, along| {
            person.* = try stage.agent(.{ middle + side * 5, 0, along }, .{ .target = wall, .avoid = false });
        };
        try goStraight(&stage, 5.6);
        for (people, sides) |row, side| for (row) |person| try testing.expect((stage.at(person)[0] - middle) * side > 0.4);
    }
    // A closed door that hangs at one face of the wall, where that begins: one
    // thing, and one whose leaf is a part of it. Before the narrow one nobody
    // gets far enough into the wall to look past the end of that.
    for ([_]bool{ false, true, false, true }, [_]f32{ 0.9, 0.9, 0.6, 0.6 }) |has_leaf, wide| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
        _ = try stage.box(.{ -0.15, 0, -13 }, .{ 0.15, 3, 0 });
        _ = try stage.box(.{ -0.15, 0, wide }, .{ 0.15, 3, 11 });
        const world = &stage.fixture.world;
        const door = try world.createEntity();
        try world.setComponent(door, Transform, .{ .position = math.vec3(0.15, 0, 0) });
        const leaf = if (has_leaf) try world.createEntity() else door;
        if (has_leaf) {
            try world.setComponent(leaf, Transform, .{});
            try world.setParent(leaf, door);
        }
        try world.setComponent(leaf, components.Collider, .{ .size = math.vec3(0.03, 1, wide / 2), .offset = math.vec3(-0.03, 1, wide / 2) });
        try world.setComponent(leaf, components.RigidBody, .{ .motion = .static });
        for ([_]f32{ -5, 5 }) |from| _ = try stage.agent(.{ from, 0, 0.3 }, .{ .target = door, .avoid = false });
        try goStraight(&stage, 5);
    }
    // Round a chest, round a table one could stand on, round a statue somebody
    // is to stop before, and round a tower.
    const Thing = struct { half: f32, high: f32, stop: f32 = 0.3, from: f32 = 1, walks: f32 };
    for ([_]Thing{
        .{ .half = 0.5, .high = 0.9, .walks = 4.5 },
        .{ .half = 0.8, .high = 0.9, .walks = 4.2 },
        .{ .half = 2, .high = 3, .stop = 3, .from = 2, .walks = 5.4 },
        .{ .half = 3, .high = 12, .from = 2, .walks = 7.7 },
    }) |case| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -14, -1, -14 }, .{ 14, 0, 14 });
        const thing = try stage.box(.{ -case.half, 0, -case.half }, .{ case.half, case.high, case.half });
        for ([_][2]f32{ .{ 5, 0 }, .{ 3.5, 3.5 }, .{ 0, 5 }, .{ -3.5, 3.5 }, .{ -5, 0 }, .{ -3.5, -3.5 }, .{ 0, -5 }, .{ 3.5, -3.5 } }) |from| {
            _ = try stage.agent(.{ from[0] * case.from, 0, from[1] * case.from }, .{ .target = thing, .stop_distance = case.stop, .avoid = false });
        }
        try goStraight(&stage, case.walks);
        // Who asks where to stand at it is told a place at one of its sides, or on it.
        const reader: Reader = .{};
        var ask = try questions.Questions.ofGame(&stage.navigation, &stage.fixture.world, &reader, &stage.pool);
        const stand = (try ask.nearest(&.{}, .{ .entity = thing }, 1)) orelse return error.NoGround;
        try testing.expect(@max(@abs(stand[0]), @abs(stand[2])) < case.half + 0.6);
        // From a place in it that is no thing it is as far as it is.
        const inside: questions.Place = .{ .point = .{ 0, case.high * 0.5, 0 } };
        if (case.high > 9) try testing.expectEqual(null, try ask.nearest(&.{}, inside, 1));
    }
}

/// Everybody arrives, and none of them walks much farther than `metres`.
fn goStraight(stage: *Stage, metres: f32) !void {
    const walkers = &stage.navigation.agents.walkers;
    var walked: [16]f32 = @splat(0);
    for (0..5 * 60) |_| {
        try stage.tick();
        for (walkers.items, walked[0..walkers.items.len]) |*walker, *sum| sum.* += @sqrt(@reduce(.Add, walker.velocity * walker.velocity)) * test_stage.dt;
    }
    for (walkers.items, walked[0..walkers.items.len]) |*walker, sum| {
        errdefer std.debug.print("{t} ({t}) at {d:.2}, sent to {d:.2}, {d:.2} m walked\n", .{ walker.state, walker.holdup, @as(Place, walker.place), @as(Place, walker.goal.?.place), sum });
        try testing.expectEqual(.arrived, walker.state);
        try testing.expect(sum < metres + 0.4);
    }
}

test "navmesh target: what is on one face of a wall is not seen from behind it, from however far aside" {
    for ([_]f32{ 0.03, 0.04, 0.06, 0.12, 0.3 }) |thick| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ 0, 0, -6 }, .{ thick, 3, 6 });
        const reader: Reader = .{};
        _ = try questions.Questions.ofGame(&stage.navigation, &stage.fixture.world, &reader, &stage.pool);
        const sight: search.Sight = .{ .world = &stage.fixture.world, .sources = &stage.navigation.sources, .mask = 1 };
        const look: search.Look = .{ .sight = sight, .place = .{ 0, 1.2, 0 }, .own = nobody, .eyes = 1.62 };
        for (0..61) |number| {
            const along = @as(f32, @floatFromInt(number)) * 0.1 - 3;
            for ([_]f32{ 0.1, 0.4, 0.9 }) |off| {
                errdefer std.debug.print("a wall of {d} m, {d} m off and {d:.1} m aside\n", .{ thick, off, along });
                try testing.expect(look.sees(.{ -off, 0, along }));
                try testing.expect(!look.sees(.{ thick + off, 0, along }));
            }
        }
    }
}

test "navmesh target: what is on a wall is reached in the room it is in, across a counter and in a corner as well" {
    // Rooms in a row, with no way from one to the next. The walls between them
    // are thinner than a cell or not much thicker, and each lies another way on
    // the cells. On one side they have a counter, and a wall that ends at them.
    const rooms = 12;
    const wide: f32 = 4.71;
    const thick = [_]f32{ 0.04, 0.08, 0.12, 0.2 };
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ 0, -1, 0 }, .{ rooms * wide, 0, 9 });
    var switches: [rooms - 1][2]test_stage.Entity = undefined;
    for (&switches, 1..) |*pair, number| {
        const middle = wide * @as(f32, @floatFromInt(number));
        const half = thick[number % thick.len] * 0.5;
        _ = try stage.box(.{ middle - half, 0, 0 }, .{ middle + half, 3, 9 });
        for (pair, [_]f32{ -1, 1 }) |*button, side| {
            const face = middle + side * half;
            button.* = try stage.box(.{ @min(face, face + side * 0.06), 1.1, 2.95 }, .{ @max(face, face + side * 0.06), 1.3, 3.05 });
            if ((number / 4 % 2 == 0) != (side > 0)) continue;
            _ = try stage.box(.{ @min(face, face + side * 0.6), 0, 5.5 }, .{ @max(face, face + side * 0.6), 0.9, 7.2 });
            _ = try stage.box(.{ @min(face, face + side), 0, 1.2 }, .{ @max(face, face + side), 3, 1.4 });
        }
    }
    const reader: Reader = .{};
    var ask = try questions.Questions.ofGame(&stage.navigation, &stage.fixture.world, &reader, &stage.pool);
    var turns: [32]questions.Turn = undefined;
    for ([_]questions.Who{ .{}, .{ .radius = 1 } }) |who| {
        const radius: f32 = if (who.radius > 0) who.radius else 0.4;
        for (&switches, 1..) |pair, number| {
            const middle = wide * @as(f32, @floatFromInt(number));
            const half = thick[number % thick.len] * 0.5;
            for (pair, [_]f32{ -1, 1 }) |button, side| {
                const face = middle + side * half;
                const before: questions.Place = .{ .point = .{ face + side * 2.2, 0, 4.2 } };
                for ([_]questions.Place{
                    .{ .point = .{ face, 1.2, 3.6 } },
                    .{ .entity = button },
                    // Over the counter, on the floor of the corner, and somebody
                    // thin who leans on the wall.
                    .{ .point = .{ face, 1.2, 6.3 } },
                    .{ .point = .{ face, 0, 1.4 } },
                    .{ .point = .{ face + side * 0.2, 0, 2 } },
                }, 0..) |place, which| {
                    const way = try ask.route(&who, before, place, radius + 1, &turns);
                    errdefer std.debug.print("a radius of {d}, a wall of {d:.2} m at {d:.2}, side {d}, place {d}: {t}, to {d:.2}\n", .{ radius, half * 2, middle, side, which, way.outcome, @as(Place, way.goal orelse [3]f32{ 0, 0, 0 }) });
                    try testing.expectEqual(.found, way.outcome);
                    // The ground goes on for up to half a cell, a sixth of the
                    // radius, after the last place somebody fits.
                    try testing.expect((way.end[0] - face) * side > radius * 0.8);
                    // Asked where to stand there, or for the way from there, it
                    // is on the same side.
                    const stand = (try ask.nearest(&who, place, radius + 1)) orelse return error.NoGround;
                    try testing.expect((stand[0] - face) * side > radius * 0.8);
                    try testing.expectEqual(.found, (try ask.route(&who, place, before, radius + 1, &turns)).outcome);
                }
                // Not from the next room.
                const behind: questions.Place = .{ .point = .{ middle - side * (half + 2.2), 0, 4.2 } };
                try testing.expectEqual(.partial, (try ask.route(&who, behind, .{ .entity = button }, radius + 1, &turns)).outcome);
            }
        }
    }
}
