//! What grows, as shapes (docs/PHYSICS.md → "What grows, solid"): each stands where
//! its place says at the size it is drawn, turned as it is; it is inside the box
//! that says where it is; and it is the same bytes on every machine.
const std = @import("std");
const growth = @import("growth.zig");
const height_map = @import("../terrain/height_map.zig");
const scatter = @import("../terrain/scatter.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const ScatterRule = scatter.ScatterRule;

const meshes = [_][]const u8{ "cube", "sphere", "plane", "cylinder", "cone", "torus" };
const scale = height_map.Scale{ .size = 128, .height = 60 };

/// Hills of whole numbers, the same on every machine.
fn hills() !height_map.HeightMap {
    const side = 65;
    const samples = try allocator.alloc(u16, side * side);
    for (0..side) |row| for (0..side) |column| {
        const x: i64 = @as(i64, @intCast(column)) - 32;
        const z: i64 = @as(i64, @intCast(row)) - 20;
        samples[row * side + column] = @intCast(30000 + 11 * x * x - 9 * z * z + 13 * x * z);
    };
    return .init(allocator, side, samples);
}

fn ruleOf(mesh: []const u8) ScatterRule {
    var rule = ScatterRule{ .density = 0.05, .slope_max = 90, .scale = .{ 1.5, 2.5, 0.8, 0 }, .scale_jitter = 0.5, .tilt = 0.7, .sink = 0.1, .solid = .whole };
    rule.setMesh(mesh);
    return rule;
}

/// The places of a rule in a corner of the hills.
fn placesOf(map: *const height_map.HeightMap, rule: *const ScatterRule) !std.ArrayList(scatter.Placed) {
    var placed: std.ArrayList(scatter.Placed) = .empty;
    errdefer placed.deinit(allocator);
    for (0..2) |cell| try scatter.place(allocator, .{ .map = map, .scale = scale }, rule, null, 0, @intCast(cell), 1, &placed);
    try expect(placed.items.len > 20);
    return placed;
}

/// A point of a form where the thing puts it.
fn put(thing: growth.Thing, point: [3]f32) [3]f32 {
    const turn = thing.rotation;
    const sized = [3]f32{ point[0] * thing.scale[0], point[1] * thing.scale[1], point[2] * thing.scale[2] };
    // v + 2w(q × v) + 2q × (q × v)
    const once = crossed(.{ turn[0], turn[1], turn[2] }, sized);
    const twice = crossed(.{ turn[0], turn[1], turn[2] }, once);
    var out: [3]f32 = undefined;
    for (&out, thing.position, sized, once, twice) |*lane, at, own, one, two| lane.* = at + own + 2 * (turn[3] * one + two);
    return out;
}

/// The same point where the renderer draws it.
fn drawn(place: scatter.Placed, lift: f32, point: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, place.position, place.axis_x, place.axis_y, place.axis_z) |*lane, at, x, y, z| lane.* = at + x * point[0] + y * (point[1] + lift) + z * point[2];
    return out;
}

fn crossed(one: [3]f32, other: [3]f32) [3]f32 {
    return .{ one[1] * other[2] - one[2] * other[1], one[2] * other[0] - one[0] * other[2], one[0] * other[1] - one[1] * other[0] };
}

fn distance(one: [3]f32, other: [3]f32) f32 {
    var sum: f32 = 0;
    for (one, other) |here, there| sum += (here - there) * (here - there);
    return @sqrt(sum);
}

/// Points of a form that are on its outside: its corners, and a box's own.
fn pointsOf(form: growth.Form) ![][3]f32 {
    if (try growth.solidOf(allocator, form)) |solid| {
        allocator.free(solid.triangles);
        return @constCast(solid.corners);
    }
    const points = try allocator.alloc([3]f32, 8);
    for (points, 0..) |*point, index| point.* = .{ if (index & 1 == 0) -0.5 else 0.5, if (index & 2 == 0) -0.5 else 0.5, if (index & 4 == 0) -0.5 else 0.5 };
    return points;
}

test "growth: every thing is where it is drawn, as big and turned the same way" {
    var map = try hills();
    defer map.deinit();
    for (meshes) |mesh| {
        const rule = ruleOf(mesh);
        const kind = growth.Kind.of(&rule).?;
        var placed = try placesOf(&map, &rule);
        defer placed.deinit(allocator);
        const anchor = [3]f32{ -48, 21, -16 };
        for (placed.items) |place| {
            var bounds: growth.Bounds = .{};
            const thing = kind.thingAt(&place, .{ 1, 1, 1 }, anchor, &bounds).?;
            const points = try pointsOf(thing.form);
            defer allocator.free(points);
            const plane = std.mem.eql(u8, mesh, "plane");
            for (points) |point| {
                const here = put(thing, point);
                // A plane is drawn ten metres a side, with no thickness.
                const there = drawn(place, if (plane) 0 else 0.5, if (plane) .{ point[0] * 10, 0, point[2] * 10 } else point);
                var world: [3]f32 = undefined;
                for (&world, here, anchor) |*lane, at, from| lane.* = at + from;
                try expect(distance(world, there) < if (plane) 0.0101 else @as(f32, 0.0002));
                // And inside what says where it is.
                for (here, bounds.min, bounds.max) |at, low, high| try expect(at >= low - 0.0002 and at <= high + 0.0002);
            }
            // No further from its foot than the rule may put it.
            for ([_]usize{ 0, 2 }) |axis| for ([2]f32{ bounds.min[axis], bounds.max[axis] }) |at| {
                try expect(@abs(at + anchor[axis] - place.position[axis]) <= kind.reachOf(&rule));
            };
        }
    }
}

test "growth: a trunk is a post up the middle, thicker where the thing is bigger" {
    var map = try hills();
    defer map.deinit();
    var rule = ruleOf("cone");
    rule.solid = .trunk;
    rule.trunk_width = 0.3;
    const kind = growth.Kind.of(&rule).?;
    var placed = try placesOf(&map, &rule);
    defer placed.deinit(allocator);
    var least: f32 = 1;
    var most: f32 = 0;
    for (placed.items) |place| {
        var bounds: growth.Bounds = .{};
        const thing = kind.thingAt(&place, .{ 1, 1, 1 }, .{ 0, 0, 0 }, &bounds).?;
        try expectEqual(growth.Form.post, thing.form);
        const height = distance(.{ 0, 0, 0 }, place.axis_y);
        try std.testing.expectApproxEqAbs(height, thing.scale[1], 1e-4);
        try std.testing.expectApproxEqAbs(0.3 * height / 2.5, thing.scale[0], 1e-4);
        // Its foot is the thing's and its top the tip.
        try expect(distance(put(thing, .{ 0, -0.5, 0 }), place.position) < 2e-4);
        try expect(distance(put(thing, .{ 0, 0.5, 0 }), drawn(place, 0.5, .{ 0, 0.5, 0 })) < 2e-4);
        least = @min(least, thing.scale[0]);
        most = @max(most, thing.scale[0]);
    }
    try expect(least < 0.2 and most > 0.4);
}

test "growth: a small sphere is within a hundredth of a real one from every side, and a big one is the drawn one" {
    const solid = (try growth.solidOf(allocator, .pebble)).?;
    defer solid.deinit(allocator);
    try expect(solid.corners.len <= 256);
    var narrowest: f32 = 1;
    for (0..4000) |index| {
        // Directions of their own, between the corners.
        const height = 1 - (@as(f32, @floatFromInt(index)) + 0.5) / 2000;
        const angle = @as(f32, @floatFromInt(index)) * 1.234567;
        const wide = @sqrt(1 - height * height);
        const way = [3]f32{ @cos(angle) * wide, height, @sin(angle) * wide };
        var furthest: f32 = 0;
        for (solid.corners) |corner| furthest = @max(furthest, corner[0] * way[0] + corner[1] * way[1] + corner[2] * way[2]);
        narrowest = @min(narrowest, furthest);
    }
    try expect(narrowest > 0.5 * 0.985);

    var rule = ruleOf("sphere");
    const place = scatter.Placed{ .axis_x = .{ 2, 0, 0 }, .axis_y = .{ 0, 2, 0 }, .axis_z = .{ 0, 0, 2 }, .position = .{ 0, 0, 0 }, .rank = 0 };
    var bounds: growth.Bounds = .{};
    try expectEqual(growth.Form.ball, growth.Kind.of(&rule).?.thingAt(&place, .{ 1, 1, 1 }, .{ 0, 0, 0 }, &bounds).?.form);
    try expectEqual(growth.Form.pebble, growth.Kind.of(&rule).?.thingAt(&place, .{ 1, 1.2, 1 }, .{ 0, 0, 0 }, &bounds).?.form);
    try expectEqual(growth.Form.boulder, growth.Kind.of(&rule).?.thingAt(&place, .{ 2, 2, 2 }, .{ 0, 0, 0 }, &bounds).?.form);
}

test "growth: the triangles of a form close it, and face out" {
    for ([_]growth.Form{ .boulder, .ring }) |form| {
        const solid = (try growth.solidOf(allocator, form)).?;
        defer solid.deinit(allocator);
        var edges: std.AutoHashMapUnmanaged([2]u32, i32) = .empty;
        defer edges.deinit(allocator);
        var volume: f32 = 0;
        var index: usize = 0;
        while (index < solid.triangles.len) : (index += 3) {
            const corners = solid.triangles[index..][0..3].*;
            for (0..3) |step| {
                const from = corners[step];
                const to = corners[(step + 1) % 3];
                const slot = try edges.getOrPutValue(allocator, .{ @min(from, to), @max(from, to) }, 0);
                slot.value_ptr.* += if (from < to) 1 else -1;
            }
            const one = solid.corners[corners[0]];
            const turn = crossed(solid.corners[corners[1]], solid.corners[corners[2]]);
            volume += (one[0] * turn[0] + one[1] * turn[1] + one[2] * turn[2]) / 6;
        }
        var sums = edges.valueIterator();
        while (sums.next()) |sum| try expectEqual(@as(i32, 0), sum.*);
        // Negative for a mesh whose faces are the wrong way round.
        const real: f32 = if (form == .boulder) 0.5236 else 2 * std.math.pi * std.math.pi * 0.5 * 0.15 * 0.15;
        try std.testing.expectApproxEqRel(real, volume, 0.04);
    }
}

test "growth: what is not drawn, not named or too thin is not solid" {
    var rule = ruleOf("cube");
    try expect(growth.Kind.of(&rule) != null);
    rule.solid = .none;
    try expect(growth.Kind.of(&rule) == null);
    rule = ruleOf("assets/tree.glb#Crown");
    try expect(growth.Kind.of(&rule) == null);
    rule.solid = .trunk;
    try expect(growth.Kind.of(&rule).?.trunk);
    // No file and no primitive, whatever it is called.
    rule = ruleOf("model");
    rule.solid = .trunk;
    try expect(growth.Kind.of(&rule) == null);
    rule = ruleOf("capsule");
    try expect(growth.Kind.of(&rule) == null);
    rule = ruleOf("cube");
    rule.density = 0;
    try expect(growth.Kind.of(&rule) == null);
    rule = ruleOf("cube");
    rule.draw_distance = std.math.nan(f32);
    try expect(growth.Kind.of(&rule) == null);
    rule = ruleOf("cube");
    rule.solid = .trunk;
    rule.trunk_width = 0;
    try expect(growth.Kind.of(&rule) == null);

    rule = ruleOf("cube");
    const kind = growth.Kind.of(&rule).?;
    var bounds: growth.Bounds = .{};
    var place = scatter.Placed{ .axis_x = .{ 1, 0, 0 }, .axis_y = .{ 0, 1, 0 }, .axis_z = .{ 0, 0, 0.0004 }, .position = .{ 0, 0, 0 }, .rank = 0 };
    try expect(kind.thingAt(&place, .{ 1, 1, 1 }, .{ 0, 0, 0 }, &bounds) == null);
    place.axis_z = .{ 0, 0, std.math.inf(f32) };
    try expect(kind.thingAt(&place, .{ 1, 1, 1 }, .{ 0, 0, 0 }, &bounds) == null);
    place.axis_z = .{ 0, 0, 1 };
    place.position[1] = std.math.nan(f32);
    try expect(kind.thingAt(&place, .{ 1, 1, 1 }, .{ 0, 0, 0 }, &bounds) == null);
    try expect(bounds.empty());
}

test "growth: the same things, byte for byte, on every machine" {
    var map = try hills();
    defer map.deinit();
    var hasher = std.hash.Wyhash.init(0);
    for (meshes ++ [_][]const u8{"cone"}, 0..) |mesh, index| {
        var rule = ruleOf(mesh);
        rule.seed = @intCast(index);
        if (index == meshes.len) rule.solid = .trunk;
        const kind = growth.Kind.of(&rule).?;
        var placed = try placesOf(&map, &rule);
        defer placed.deinit(allocator);
        for (placed.items) |place| {
            var bounds: growth.Bounds = .{};
            // A terrain that is itself stretched, and unevenly.
            const thing = kind.thingAt(&place, .{ 1.5, 0.75, 1.25 }, .{ 3.5, 20, -7.25 }, &bounds).?;
            hasher.update(std.mem.asBytes(&thing));
            hasher.update(std.mem.asBytes(&bounds));
        }
    }
    for (std.enums.values(growth.Form)) |form| if (try growth.solidOf(allocator, form)) |solid| {
        defer solid.deinit(allocator);
        hasher.update(std.mem.sliceAsBytes(solid.corners));
        hasher.update(std.mem.sliceAsBytes(solid.triangles));
    };
    try expectEqual(@as(u64, 8197669279094272664), hasher.final());
}
