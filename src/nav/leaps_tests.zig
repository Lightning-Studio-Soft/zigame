//! Links found by rule: what can be jumped, dropped off and climbed, and what
//! is in the way of it.
const std = @import("std");
const testing = std.testing;
const settings_mod = @import("settings.zig");
const link_mod = @import("link.zig");
const search = @import("search.zig");
const tile_mod = @import("tile.zig");
const test_level = @import("test_level.zig");

const Settings = settings_mod.Settings;
const Level = test_level.Level;
const Link = link_mod.Link;

fn jumper(far: f32, up: f32, drop: f32) Settings {
    return Settings.of(.{}, 0).withLeaps(.{ .far = far, .up = up, .drop = drop });
}

/// The links of the tile at the level's corner.
fn linksOf(level: *Level, settings: *const Settings) ![]Link {
    const tile = try level.tile(settings, 0, 0, null);
    return tile.links;
}

fn countOf(links: []const Link, kind: link_mod.Kind) usize {
    var count: usize = 0;
    for (links) |*link| count += @intFromBool(link.kind == kind);
    return count;
}

test "navmesh leaps: a gap is jumped where it is not too wide, and its width is the real one" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    // Two decks 3 m up with 2 m between them, and nothing below.
    try level.box(.{ 1, 2, 1 }, .{ 3.5, 3, 7 });
    try level.box(.{ 5.5, 2, 1 }, .{ 8, 3, 7 });
    const wide = jumper(2.5, 0, 0);
    const links = try linksOf(&level, &wide);
    // 6 m of edge, a link for every two.
    try testing.expect(links.len >= 2 and links.len <= 4);
    for (links) |*link| {
        try testing.expectEqual(link_mod.Kind.jump, link.kind);
        try testing.expect(link.both);
        try testing.expectApproxEqAbs(@as(f32, 2), link.gap, 0.02);
        try testing.expect(link.from[0] < 3.5 and link.to[0] > 5.5);
        try testing.expect(link.from[0] > 2.9 and link.to[0] < 6.1);
        try testing.expectApproxEqAbs(@as(f32, 3), link.from[1], 0.01);
        try testing.expectApproxEqAbs(link.from[2], link.to[2], 1e-4);
    }
    const short = jumper(1.5, 0, 0);
    try testing.expectEqual(@as(usize, 0), (try linksOf(&level, &short)).len);
    const plain = Settings.of(.{}, 0);
    try testing.expectEqual(@as(usize, 0), (try linksOf(&level, &plain)).len);
}

test "navmesh leaps: a deck's edges are dropped off, not through its railing or onto what is too deep" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    try level.box(.{ 2, 0, 2 }, .{ 6, 2, 6 });
    // A railing along one side.
    try level.box(.{ 5.9, 2, 2 }, .{ 6, 3, 6 });
    const deep = jumper(0, 0, 2);
    const links = try linksOf(&level, &deep);
    try testing.expectEqual(links.len, countOf(links, .drop));
    // Two for each side of 4 m without a railing.
    try testing.expect(links.len >= 5 and links.len <= 8);
    for (links) |*link| {
        try testing.expectApproxEqAbs(@as(f32, 2), link.from[1], 0.01);
        try testing.expectApproxEqAbs(@as(f32, 0), link.to[1], 0.01);
        try testing.expectEqual(@as(f32, 0), link.gap);
        try testing.expect(link.to[0] < 6);
        // Half a radius from the edge above, a whole one from the wall below.
        const x = link.from[0] - link.to[0];
        const z = link.from[2] - link.to[2];
        const flat = @sqrt(x * x + z * z);
        try testing.expect(flat > 0.55 and flat < 1);
    }
    const shy = jumper(0, 0, 1.5);
    try testing.expectEqual(@as(usize, 0), (try linksOf(&level, &shy)).len);
}

test "navmesh leaps: a balcony is dropped off and got up on when somebody can walk under it too" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    try level.box(.{ 2, 2.1, 2 }, .{ 6, 2.4, 6 });
    const able = jumper(0, 2.5, 2.5);
    const links = try linksOf(&level, &able);
    // Two for each side of 4 m.
    try testing.expect(links.len >= 7 and links.len <= 9);
    for (links) |*link| {
        errdefer std.debug.print("{t} from {any} to {any}\n", .{ link.kind, link.from, link.to });
        try testing.expect(link.both and link.gap == 0);
        try testing.expectApproxEqAbs(@as(f32, 2.4), link.from[1], 0.01);
        try testing.expectApproxEqAbs(@as(f32, 0), link.to[1], 0.01);
        // Clear of the balcony, and not far out in front of it.
        const beyond = @max(2 - link.to[0], link.to[0] - 6, 2 - link.to[2], link.to[2] - 6);
        try testing.expect(beyond > 0.38 and beyond < 0.8);
    }
}

test "navmesh leaps: a drop goes over what sticks out below the edge" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    try level.box(.{ 2, 0, 2 }, .{ 6, 3, 6 });
    try level.box(.{ 1.6, 2.2, 1.6 }, .{ 6.4, 2.4, 6.4 });
    const able = jumper(0, 0, 3);
    const links = try linksOf(&level, &able);
    try testing.expect(links.len >= 7 and links.len <= 9);
    for (links) |*link| {
        errdefer std.debug.print("{t} from {any} to {any}\n", .{ link.kind, link.from, link.to });
        try testing.expectApproxEqAbs(@as(f32, 3), link.from[1], 0.01);
        try testing.expectApproxEqAbs(@as(f32, 0), link.to[1], 0.01);
        const beyond = @max(2 - link.to[0], link.to[0] - 6, 2 - link.to[2], link.to[2] - 6);
        try testing.expect(beyond > 0.6 and beyond < 1.4);
    }
}

test "navmesh leaps: over a street there is the way down into it and the way across" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    try level.box(.{ 1, 0, 1 }, .{ 3, 3, 7 });
    // The same roof, and one a metre lower, each 2 m off.
    try level.box(.{ 5, 0, 1 }, .{ 8, 3, 3.5 });
    try level.box(.{ 5, 0, 4.5 }, .{ 8, 2, 7 });
    const able = jumper(2.5, 0, 3.5);
    var across: usize = 0;
    var lower: usize = 0;
    var down: usize = 0;
    for (try linksOf(&level, &able)) |*link| {
        if (link.from[0] > 3 or link.to[0] < 3) continue;
        errdefer std.debug.print("{t} from {any} to {any} over {d:.2}\n", .{ link.kind, link.from, link.to, link.gap });
        if (link.to[1] < 0.1) {
            // A body and a bit from the wall, or it would hang at the edge.
            try testing.expect(link.kind == .drop and link.gap == 0 and link.to[0] > 3.5);
            down += 1;
            continue;
        }
        try testing.expectApproxEqAbs(@as(f32, 2), link.gap, 0.02);
        if (link.kind == .jump) across += 1 else lower += 1;
        try testing.expectApproxEqAbs(@as(f32, if (link.kind == .jump) 3 else 2), link.to[1], 0.01);
    }
    try testing.expect(down >= 2 and across >= 1 and lower >= 1);
}

test "navmesh leaps: no jump under a beam, over a wall or into one" {
    const Case = struct { min: [3]f32, max: [3]f32, jumps: bool };
    const cases = [_]Case{
        // A beam at the height of the head, one well above it, a wall in the gap, a low one.
        .{ .min = .{ 4, 4.5, 0 }, .max = .{ 5, 5, 8 }, .jumps = false },
        .{ .min = .{ 4, 6, 0 }, .max = .{ 5, 6.5, 8 }, .jumps = true },
        .{ .min = .{ 4.4, 0, 0 }, .max = .{ 4.6, 4, 8 }, .jumps = false },
        .{ .min = .{ 4.4, 0, 0 }, .max = .{ 4.6, 3.1, 8 }, .jumps = true },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var level = Level.init(testing.allocator);
        defer level.deinit();
        try level.box(.{ 1, 2, 1 }, .{ 3.5, 3, 7 });
        try level.box(.{ 5.5, 2, 1 }, .{ 8, 3, 7 });
        try level.box(case.min, case.max);
        const settings = jumper(2.5, 0, 0);
        try testing.expectEqual(case.jumps, (try linksOf(&level, &settings)).len > 0);
    }
}

test "navmesh leaps: a way over the roofs, across the border of two tiles, for whoever jumps that far" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    const settings = jumper(2, 1.2, 3);
    const side = settings.tileSize();
    // The gap lies on the border between two tiles; the last roof is a ledge higher.
    try level.box(.{ 1, 0, 1 }, .{ side - 0.9, 3, 4 });
    try level.box(.{ side + 0.9, 0, 1 }, .{ side + 5, 3, 4 });
    try level.box(.{ side + 5, 0, 1 }, .{ side + 7.5, 4, 4 });
    var mesh = try test_level.meshOf(testing.allocator, &level, &settings, .{ 0, 0 }, .{ 1, 0 });
    defer mesh.deinit();
    var searcher = search.Searcher.init(testing.allocator);
    defer searcher.deinit();
    const start = mesh.nearestOf(.{ 2, 3, 2.5 }, .{ 1, 1, 1 }, 0xff).?;
    const end = mesh.nearestOf(.{ side + 6.5, 4, 2.5 }, .{ 1, 1, 1 }, 0xff).?;

    const able: search.Filter = .{ .abilities = .{ .jump_far = 2, .jump_up = 1.2 } };
    const there = try searcher.find(&mesh, &able, start, &.{ .spot = end }, .{});
    try testing.expectEqual(search.Outcome.found, there.outcome);
    var kinds: [4]link_mod.Kind = undefined;
    var count: usize = 0;
    for (there.legs) |*leg| if (!leg.link.isNone()) {
        kinds[count] = mesh.linkOf(leg.link).?.kindOf(leg.backwards);
        count += 1;
    };
    try testing.expectEqualSlices(link_mod.Kind, &.{ .jump, .climb }, kinds[0..count]);

    // Back it drops off the ledge, and needs no more than that for it.
    const back = try searcher.find(&mesh, &.{ .abilities = .{ .jump_far = 2, .drop = 1 } }, end, &.{ .spot = start }, .{});
    try testing.expectEqual(search.Outcome.found, back.outcome);
    // One who can't get onto the ledge, one who can't jump, one who can do neither.
    for ([_]link_mod.Abilities{ .{ .jump_far = 2, .jump_up = 0.8 }, .{ .jump_far = 1.5, .jump_up = 1.2 }, .none }) |abilities| {
        const none_there = try searcher.find(&mesh, &.{ .abilities = abilities }, start, &.{ .spot = end }, .{});
        try testing.expect(none_there.outcome != .found);
    }
}

/// Cells from a point to a polygon, 0 inside it.
fn cellsOff(polygon: *const tile_mod.Polygon, x: f32, z: f32) f32 {
    if (test_level.contains(polygon, x, z)) return 0;
    var nearest = std.math.inf(f32);
    for (0..polygon.count) |index| {
        const from = polygon.corners[index];
        const to = polygon.corners[polygon.next(index)];
        const start = [2]f32{ @floatFromInt(from[0]), @floatFromInt(from[1]) };
        const along = [2]f32{ @as(f32, @floatFromInt(to[0])) - start[0], @as(f32, @floatFromInt(to[1])) - start[1] };
        const off = [2]f32{ x - start[0], z - start[1] };
        const share = std.math.clamp((off[0] * along[0] + off[1] * along[1]) / (along[0] * along[0] + along[1] * along[1]), 0, 1);
        nearest = @min(nearest, std.math.hypot(off[0] - along[0] * share, off[1] - along[1] * share));
    }
    return nearest;
}

test "navmesh leaps: a leap belongs to the polygon it begins in, also where the outline cuts that place off" {
    var random = std.Random.DefaultPrng.init(0x1ea9);
    const source = random.random();
    const settings = jumper(3, 2, 3);
    var cut_off: usize = 0;
    for (0..24) |_| {
        var level = Level.init(testing.allocator);
        defer level.deinit();
        try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
        for (0..10) |_| {
            const high = 0.2 + source.float(f32) * 1.4;
            const middle = [3]f32{ source.float(f32) * 9, high / 2, source.float(f32) * 9 };
            const half = [3]f32{ 0.8 + source.float(f32) * 2.5, high / 2, 0.8 + source.float(f32) * 2 };
            try level.turned(middle, half, test_level.aboutY(source.float(f32) * 180));
        }
        const tile = try level.tile(&settings, 0, 0, null);
        for (tile.links) |*link| {
            const off = cellsOff(&tile.polygons[link.polygon], link.from[0] / settings.cell, link.from[2] / settings.cell);
            // An outline is drawn at most that far from the cells it goes round.
            if (off > 1) {
                std.debug.print("the leap at {d:.2} {d:.2} belongs to a polygon {d:.1} cells away\n", .{ link.from[0], link.from[2], off });
                return error.AnotherPolygon;
            }
            cut_off += @intFromBool(off > 0);
        }
    }
    try testing.expect(cut_off > 0);
}

test "navmesh leaps: looking for them changes nothing else of a tile" {
    var level = Level.init(testing.allocator);
    defer level.deinit();
    try level.box(.{ -10, -1, -10 }, .{ 20, 0, 20 });
    for (0..12) |number| {
        const count: f32 = @floatFromInt(number);
        const x = @mod(count * 3.7, 9);
        const z = @mod(count * 5.3, 9);
        try level.box(.{ x, 0, z }, .{ x + 0.6 + @mod(count, 3) * 0.4, 0.4 + @mod(count, 4) * 0.8, z + 0.9 });
    }
    const plain = Settings.of(.{}, 0);
    const settings = jumper(3, 2, 3);
    var walked = try level.tile(&plain, 0, 0, null);
    var leapt = try level.tile(&settings, 0, 0, null);
    try testing.expect(leapt.links.len > 4);
    leapt.links = &.{};
    walked.links = &.{};
    var hashes: [2]u64 = undefined;
    for ([_]@TypeOf(&walked){ &walked, &leapt }, &hashes) |tile, *hash| {
        var hasher = std.hash.Wyhash.init(0);
        tile.hash(&hasher);
        hash.* = hasher.final();
    }
    try testing.expectEqual(hashes[0], hashes[1]);
}
