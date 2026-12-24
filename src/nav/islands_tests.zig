//! Pieces of ground that hang together, and the gaps between them.
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const test_stage = @import("test_stage.zig");
const system = @import("system.zig");
const islands = @import("islands.zig");
const questions = @import("questions.zig");
const link_mod = @import("link.zig");
const search = @import("search.zig");
const tile = @import("tile.zig");
const Mesh = @import("mesh.zig").Mesh;
const Ref = @import("mesh.zig").Ref;

const Stage = test_stage.Stage;
const reader: system.Reader = .{};

test "navmesh island: a floor and a roof are two, and a stair makes them one" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -8, -1, -8 }, .{ 8, 0, 8 });
    _ = try stage.box(.{ -3, 0, -3 }, .{ 3, 0.9, 3 });
    for ([_]usize{ 2, 1 }, 0..) |wanted, round| {
        if (round == 1) for (0..3) |step| {
            const out = 3 + @as(f32, @floatFromInt(2 - step)) * 0.4;
            const high = @as(f32, @floatFromInt(step + 1)) * 0.225;
            _ = try stage.box(.{ out, 0, -1 }, .{ out + 0.4, high, 1 });
        };
        var own: system.Navigation = .init(testing.allocator, testing.allocator);
        defer own.deinit();
        var ask: questions.Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
        var turns: [32]questions.Turn = undefined;
        const from: questions.Place = .{ .point = .{ 7, 0, 7 } };
        const to: questions.Place = .{ .point = .{ 0, 0.9, 0 } };
        const way = try ask.route(&.{}, from, to, 1, &turns);
        _ = try ask.route(&.{}, from, .{ .point = .{ -7, 0, -7 } }, 1, &turns);
        const mesh = &own.grounds.at(way.ground).mesh;
        var found = try islands.find(testing.allocator, mesh, null);
        defer found.deinit(testing.allocator);
        const list = found.list;
        try testing.expectEqual(wanted, list.len);
        try testing.expectEqual(1, list[0].number);
        const low = mesh.nearest(.{ 7, 0, 7 }, .{ 1, 1, 1 }).?;
        const high = mesh.nearest(.{ 0, 0.9, 0 }, .{ 1, 0.3, 1 }).?;
        try testing.expectEqual(1, found.of(low.ref));
        try testing.expectEqual(list.len, found.of(high.ref));
        // A part of it knows nothing of the rest.
        var part = try islands.find(testing.allocator, mesh, .{ 0, 0, 0, 0 });
        defer part.deinit(testing.allocator);
        try testing.expect(part.list[0].square_metres < list[0].square_metres * 0.5);
        try testing.expectEqual(1, part.of(low.ref));
        try testing.expectEqual(0, part.of(mesh.nearest(.{ -7, 0, -7 }, .{ 1, 1, 1 }).?.ref));
        if (round == 1) {
            try testing.expectEqual(questions.Outcome.found, way.outcome);
            continue;
        }
        // The floor round the block, and the block's roof without its edge.
        try testing.expect(list[0].square_metres > 170 and list[0].square_metres < 215);
        try testing.expect(list[1].square_metres > 27 and list[1].square_metres < 36);
        try testing.expectApproxEqAbs(@as(f32, 0.9), list[1].place[1], 0.02);
        try testing.expectEqual(questions.Outcome.partial, way.outcome);
        // And why it does not get up: the edge of the roof is 0.9 m high.
        const reason = try ask.whyNot(&.{}, from, to, 1);
        try testing.expectEqual(link_mod.Kind.climb, reason.link.link.kindOf(reason.link.backwards));
        try testing.expectApproxEqAbs(0.9, reason.link.link.rise(reason.link.backwards), 0.02);
        try testing.expectApproxEqAbs(0, reason.link.link.gap, 0.02);
    }
}

test "navmesh island: a gap is told by the leap over it, and a wall or an abyss as what no leap gets over" {
    var turns: [32]questions.Turn = undefined;
    const from: questions.Place = .{ .point = .{ 2, 0, 5 } };
    const to: questions.Place = .{ .point = .{ 20, 0, 5 } };
    for ([_]f32{ 2.5, 0, 9 }) |gap| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ 0, -1, 0 }, .{ 10, 0, 10 });
        _ = try stage.box(.{ 10 + gap, -1, 0 }, .{ 24, 0, 10 });
        if (gap == 0) _ = try stage.box(.{ 9.9, 0, 0 }, .{ 10.1, 3, 10 });
        var own: system.Navigation = .init(testing.allocator, testing.allocator);
        defer own.deinit();
        var ask: questions.Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
        try testing.expectEqual(questions.Outcome.partial, (try ask.route(&.{}, from, to, 1, &turns)).outcome);
        const reason = try ask.whyNot(&.{}, from, to, 1);
        if (gap == 2.5) {
            const taken = reason.link;
            try testing.expectEqual(link_mod.Kind.jump, taken.link.kindOf(taken.backwards));
            try testing.expectApproxEqAbs(gap, taken.link.gap, 0.02);
            try testing.expect(taken.link.start(taken.backwards)[0] < 10 and taken.link.end(taken.backwards)[0] > 12.5);
            // The mesh still has none, and somebody who jumps that far finds the
            // way on ground that was built before anybody did.
            var links = own.grounds.at(0).mesh.links();
            try testing.expectEqual(null, links.next());
            try testing.expectEqual(questions.Outcome.found, (try ask.route(&.{ .jump_far = gap }, from, to, 1, &turns)).outcome);
            continue;
        }
        try testing.expect(@abs(reason.gap.across() - gap) < 1.1);
        try testing.expectApproxEqAbs(0, reason.gap.up(), 0.02);
    }
}

/// The smallest gap between two lists, found by trying every pair.
fn gapByTryingAll(mesh: *const Mesh, here: []const search.Reached, there: []const search.Reached) ?islands.Gap {
    var best: ?islands.Gap = null;
    var least = std.math.inf(f32);
    for (there) |*other| for (here) |*one| for ([_][2]Ref{ .{ one.ref, other.ref }, .{ other.ref, one.ref } }, 0..) |pair, side| {
        var buffer: [tile.max_corners][3]f32 = undefined;
        for (mesh.cornersOf(pair[0], &buffer)) |corner| {
            const near = mesh.closestIn(pair[1], corner) orelse continue;
            const gap: islands.Gap = if (side == 0) .{ .from = corner, .to = near } else .{ .from = near, .to = corner };
            const up = gap.up();
            const size = gap.across() + if (up > 0) up * 1.5 else -up * 0.75;
            if (size < least) {
                least = size;
                best = gap;
            }
        }
    };
    return best;
}

test "navmesh island: the smallest gap between two lists of polygons is the one that trying every pair finds" {
    var stage = try Stage.init(2);
    defer stage.deinit();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    // A floor with a hole in it, blocks of many heights on it and in the hole.
    _ = try stage.box(.{ -24, -1, -24 }, .{ 24, 0, -9 });
    _ = try stage.box(.{ -24, -1, 9 }, .{ 24, 0, 24 });
    _ = try stage.box(.{ -24, -1, -9 }, .{ -9, 0, 9 });
    for (0..40) |_| {
        const x = random.float(f32) * 40 - 21;
        const z = random.float(f32) * 40 - 21;
        const high = @as(f32, @floatFromInt(random.intRangeAtMost(u8, 1, 5))) * 0.7;
        _ = try stage.box(.{ x, -1, z }, .{ x + 1 + random.float(f32) * 3, high, z + 1 + random.float(f32) * 3 });
    }
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var ask: questions.Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
    const view = try ask.viewFor(&.{});
    _ = try ask.cover(&view, .{ -24, -24 }, .{ 24, 24 });
    const mesh = view.mesh;
    var all: std.ArrayList(search.Reached) = .empty;
    defer all.deinit(testing.allocator);
    for (mesh.slots.items, 0..) |*slot, index| {
        if (!slot.used) continue;
        for (slot.tile.polygons, 0..) |_, item| try all.append(testing.allocator, .{
            .ref = .{ .item = @intCast(item), .slot = @intCast(index), .salt = slot.salt },
            .point = @splat(0),
            .metres = 0,
        });
    }
    try testing.expect(all.items.len > 100);
    // Lists that touch, where many gaps are 0 and the first of them counts, and
    // lists of a few that lie apart.
    var apart: u32 = 0;
    for (0..60) |round| {
        random.shuffle(search.Reached, all.items);
        const few = 1 + random.uintLessThan(usize, if (round % 2 == 0) 6 else 60);
        const more = 1 + random.uintLessThan(usize, if (round % 2 == 0) 6 else 60);
        const here = all.items[0..few];
        const there = all.items[all.items.len - more ..];
        const wanted = gapByTryingAll(mesh, here, there);
        try testing.expectEqualDeep(wanted, try islands.gapBetween(testing.allocator, mesh, here, there));
        apart += @intFromBool(wanted.?.across() > 1);
    }
    try testing.expect(apart > 5);
    try testing.expectEqual(null, try islands.gapBetween(testing.allocator, mesh, &.{}, all.items));
    try testing.expectEqual(null, try islands.gapBetween(testing.allocator, mesh, all.items, &.{}));
}

test "navmesh island: what keeps somebody from a place is told in a level too big to look at whole" {
    var stage = try Stage.init(3);
    defer stage.deinit();
    _ = try stage.box(.{ -400, -1, -400 }, .{ 400, 0, 400 });
    _ = try stage.box(.{ 20, 0, -5 }, .{ 30, 3, 5 });
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    own.pace.looked = 160;
    var turns: [32]questions.Turn = undefined;
    const from: questions.Place = .{ .point = .{ -30, 0, 0 } };
    const to: questions.Place = .{ .point = .{ 25, 3, 0 } };
    var ask: questions.Questions = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
    const way = try ask.route(&.{}, from, to, 1, &turns);
    try testing.expect(way.outcome == .partial and way.short and !way.far);
    ask = try .ofOnlooker(&own, &stage.fixture.world, &reader, &stage.pool);
    const reason = try ask.whyNot(&.{}, from, to, 1);
    try testing.expect(reason == .link);
    try testing.expectEqual(link_mod.Kind.climb, reason.link.link.kindOf(reason.link.backwards));
    try testing.expectApproxEqAbs(3, reason.link.link.rise(reason.link.backwards), 0.02);
}

test "navmesh island: a way somebody else could take is named by what it takes" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -8, -1, -8 }, .{ 8, 0, 8 });
    const world = &stage.fixture.world;
    // A strip of water right across.
    const water = try stage.fixture.spawnAt("water", @import("../math/vec.zig").vec3(0, 0, 0));
    var area: components.NavArea = .{ .size = @import("../math/vec.zig").vec3(1, 1, 9), .cost = 5 };
    area.setName("water");
    try world.setComponent(water, components.NavArea, area);
    var agent: components.NavAgent = .{};
    agent.setCosts("water=0");
    const cat = try stage.agent(.{ -4, 0, 0 }, agent);
    var own: system.Navigation = .init(testing.allocator, testing.allocator);
    defer own.deinit();
    var ask: questions.Questions = try .ofOnlooker(&own, world, &reader, &stage.pool);
    var turns: [32]questions.Turn = undefined;
    const to: questions.Place = .{ .point = .{ 4, 0, 0 } };
    const way = try ask.route(&.{ .entity = cat }, .{ .entity = cat }, to, 1, &turns);
    try testing.expectEqual(questions.Outcome.partial, way.outcome);
    const reason = try ask.whyNot(&.{ .entity = cat }, .{ .entity = cat }, to, 1);
    try testing.expectEqualStrings("water", reason.area);
    try testing.expectEqual(questions.Questions.Reason.no_goal, try ask.whyNot(&.{}, .{ .entity = cat }, .{ .point = .{ 40, 0, 0 } }, 1));
    try testing.expectEqual(questions.Questions.Reason.no_start, try ask.whyNot(&.{}, .{ .point = .{ 40, 0, 0 } }, to, 1));
}
