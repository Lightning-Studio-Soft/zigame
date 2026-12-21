//! The tiles of a height map, without a device: every piece of the map drawn
//! once, every border edge matched by its neighbour's bit for bit from any eye
//! and with any tiles missing, and nothing that moves the ground in a jump.
const std = @import("std");
const height_map = @import("height_map.zig");
const height_tiles = @import("height_tiles.zig");
const landscape = @import("landscape.zig");

const HeightMap = height_map.HeightMap;
const Key = height_tiles.Key;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const none_missing: [height_map.max_levels]f32 = @splat(std.math.inf(f32));

/// One frame's choice of tiles.
const Frame = struct {
    map: *const HeightMap,
    scale: height_map.Scale,
    grid: height_tiles.Grid,
    eye: height_tiles.Eye,
    reach: height_tiles.Reach,
    picks: std.ArrayList(height_tiles.Pick) = .empty,

    fn at(map: *const HeightMap, scale: height_map.Scale, stretch: [3]f32, local: [3]f32, missing: [height_map.max_levels]f32) !Frame {
        const grid = height_tiles.Grid.of(map, scale, stretch);
        const eye = height_tiles.Eye.over(map, scale, stretch, local);
        const reach = height_tiles.Reach.wanted(map, grid, 1).settle(grid, missing, null);
        var self = Frame{ .map = map, .scale = scale, .grid = grid, .eye = eye, .reach = reach };
        try height_tiles.pick(allocator, map, grid, eye, &reach, &self.picks);
        return self;
    }

    fn deinit(self: *Frame) void {
        self.picks.deinit(allocator);
    }

    const Point = [3]u32;
    const Edge = struct { from: Point, to: Point };

    /// Walk every drawn quadrant's border as the GPU would place it; an edge
    /// inside the map must be some neighbour's edge the other way round. Answers
    /// how many are not.
    fn openEdges(self: *const Frame) !usize {
        var edges: std.AutoHashMap(Edge, i32) = .init(allocator);
        defer edges.deinit();
        const half = height_map.tile_quads / 2;
        for (self.picks.items) |chosen| for (0..4) |index| {
            if (chosen.quadrants & (@as(u4, 1) << @intCast(index)) == 0) continue;
            const left: u32 = @intCast((index & 1) * half);
            const top: u32 = @intCast((index >> 1) * half);
            var last = self.point(chosen.key, left, top);
            for (1..half * 4 + 1) |step_index| {
                const step: u32 = @intCast(step_index);
                const side = (step - 1) / half;
                const along = step - side * half;
                const next = switch (side) {
                    0 => self.point(chosen.key, left, top + along),
                    1 => self.point(chosen.key, left + along, top + half),
                    2 => self.point(chosen.key, left + half, top + half - along),
                    else => self.point(chosen.key, left + half - along, top),
                };
                // A vertex that has slid onto its neighbour leaves no edge.
                if (std.meta.eql(last, next)) continue;
                const seen = try edges.getOrPutValue(.{ .from = last, .to = next }, 0);
                seen.value_ptr.* += 1;
                last = next;
            }
        };
        var open: usize = 0;
        var entries = edges.iterator();
        while (entries.next()) |entry| {
            const edge = entry.key_ptr.*;
            const back = edges.get(.{ .from = edge.to, .to = edge.from }) orelse 0;
            if (back == entry.value_ptr.* or self.onOutline(edge)) continue;
            open += 1;
        }
        return open;
    }

    fn point(self: *const Frame, key: Key, across: u32, down: u32) Point {
        return @bitCast(height_tiles.vertex(self.map, self.scale, self.grid, self.eye, &self.reach, key, across, down));
    }

    /// Along the map's own edge: nothing is on the other side. A vertex that
    /// slides along it is blended from two equal coordinates, which rounds.
    fn onOutline(self: *const Frame, edge: Edge) bool {
        const half = self.scale.size * 0.5;
        const from: [3]f32 = @bitCast(edge.from);
        const to: [3]f32 = @bitCast(edge.to);
        for ([_]usize{ 0, 2 }) |axis| for ([_]f32{ -half, half }) |outline| {
            if (@abs(from[axis] - outline) < half * 1e-6 and @abs(to[axis] - outline) < half * 1e-6) return true;
        };
        return false;
    }

    /// Samples squared of the map under the drawn quadrants.
    fn drawnArea(self: *const Frame) u64 {
        var area: u64 = 0;
        for (self.picks.items) |chosen| for (0..4) |index| {
            if (chosen.quadrants & (@as(u4, 1) << @intCast(index)) == 0) continue;
            const half = height_map.tile_quads / 2;
            const left: u32 = @intCast((index & 1) * half);
            const top: u32 = @intCast((index >> 1) * half);
            const low = height_tiles.sampleOf(self.map, chosen.key, left, top);
            const high = height_tiles.sampleOf(self.map, chosen.key, left + half, top + half);
            area += @as(u64, high[0] - low[0]) * (high[1] - low[1]);
        };
        return area;
    }
};

fn groundOf(side: u32) !HeightMap {
    return HeightMap.init(allocator, side, try landscape.samples(allocator, side, .{}));
}

test "height_tiles: from anywhere every piece of the map is drawn once and no edge is left open" {
    // A power of two and one, a square that leaves partial tiles at every
    // level, and one a tile cannot fill.
    for ([_]u32{ 1025, 900, 40 }) |side| {
        var map = try groundOf(side);
        defer map.deinit();
        const size: f32 = @floatFromInt(side - 1);
        const scale = height_map.Scale.of(size, size * 0.2);
        var random = std.Random.DefaultPrng.init(0x7E22);
        for (0..24) |trial| {
            const reach = size * 0.7;
            const local = [3]f32{
                (random.random().float(f32) * 2 - 1) * reach,
                random.random().float(f32) * size * 0.3,
                (random.random().float(f32) * 2 - 1) * reach,
            };
            // Every third frame stretched, as a scaled entity is.
            const stretch: [3]f32 = if (trial % 3 == 2) .{ 2, 1.5, 0.7 } else .{ 1, 1, 1 };
            var frame = try Frame.at(&map, scale, stretch, local, none_missing);
            defer frame.deinit();
            try expectEqual(@as(u64, side - 1) * (side - 1), frame.drawnArea());
            try expectEqual(@as(usize, 0), try frame.openEdges());
        }
    }
}

test "height_tiles: tiles that are not loaded yet open no edge either: the coarser level stands in" {
    var map = try groundOf(1025);
    defer map.deinit();
    const scale = height_map.Scale.of(1024, 200);
    var random = std.Random.DefaultPrng.init(0x7E23);
    for (0..24) |_| {
        var missing = none_missing;
        for (missing[0..map.levels]) |*nearest| {
            if (random.random().boolean()) nearest.* = random.random().float(f32) * 900;
        }
        const local = [3]f32{ random.random().float(f32) * 800 - 400, 120, random.random().float(f32) * 800 - 400 };
        var frame = try Frame.at(&map, scale, .{ 1, 1, 1 }, local, missing);
        defer frame.deinit();
        try expectEqual(@as(u64, 1024 * 1024), frame.drawnArea());
        try expectEqual(@as(usize, 0), try frame.openEdges());
        for (frame.picks.items) |chosen| {
            if (chosen.key.level + 1 == map.levels) continue;
            try expect(frame.grid.distance(frame.eye, chosen.key) < missing[chosen.key.level]);
        }
    }
}

test "height_tiles: the ring's own test: a level's end moved without its rule does open edges" {
    // The same walk over a reach `settle` did not make: were it blind, the two
    // tests above would prove nothing.
    var map = try groundOf(1025);
    defer map.deinit();
    const scale = height_map.Scale.of(1024, 200);
    var frame = try Frame.at(&map, scale, .{ 1, 1, 1 }, .{ 10, 90, -30 }, none_missing);
    defer frame.deinit();
    frame.reach.ends[1] = frame.reach.ends[0] * 1.1;
    frame.picks.clearRetainingCapacity();
    try height_tiles.pick(allocator, &map, frame.grid, frame.eye, &frame.reach, &frame.picks);
    try expect(try frame.openEdges() > 0);
}

test "height_tiles: near the eye the ground is every sample, and far off it is coarse" {
    var map = try groundOf(2049);
    defer map.deinit();
    const scale = height_map.Scale.of(2048, 300);
    var frame = try Frame.at(&map, scale, .{ 1, 1, 1 }, .{ 0, (map.heightAt(scale, 0, 0).?) + 1.7, 0 }, none_missing);
    defer frame.deinit();
    var triangles: u64 = 0;
    for (frame.picks.items) |chosen| triangles += @as(u64, @popCount(chosen.quadrants)) * 2048;
    // Whole, the map is 8.4 million triangles.
    try expect(triangles < 1_200_000);
    for (frame.picks.items) |chosen| {
        if (frame.grid.distance(frame.eye, chosen.key) < 100) try expectEqual(@as(u8, 0), chosen.key.level);
    }
    // High over it the near levels are not worth drawing.
    var high = try Frame.at(&map, scale, .{ 1, 1, 1 }, .{ 0, 2500, 0 }, none_missing);
    defer high.deinit();
    for (high.picks.items) |chosen| try expect(chosen.key.level >= 2);
}

test "height_tiles: walking moves no vertex in a jump, and a level handed over stands where it stood" {
    var map = try groundOf(1025);
    defer map.deinit();
    const scale = height_map.Scale.of(1024, 200);
    // What is drawn at a spot on the ground is the same whichever tile draws
    // it: walk 60 m in small steps and follow the drawn height at fixed spots.
    var last: [16]?f32 = @splat(null);
    var largest: f32 = 0;
    for (0..120) |frame_index| {
        const along = @as(f32, @floatFromInt(frame_index)) * 0.5;
        var frame = try Frame.at(&map, scale, .{ 1, 1, 1 }, .{ along - 30, 80, along * 0.6 }, none_missing);
        defer frame.deinit();
        for (&last, 0..) |*before, spot| {
            const sample = [2]u32{ @intCast(60 + spot * 57), @intCast(900 - spot * 51) };
            const height = drawnHeight(&frame, sample) orelse return error.TestUnexpectedResult;
            if (before.*) |old| largest = @max(largest, @abs(height - old));
            before.* = height;
        }
    }
    // Half a metre of walking: the whole morph spread over tens of metres.
    try expect(largest < 0.01);
    try expect(largest > 0);
}

/// The drawn surface's height over a sample: on the triangle that is over it,
/// wherever its corners have slid to.
fn drawnHeight(frame: *const Frame, sample: [2]u32) ?f32 {
    const step = frame.scale.step(frame.map);
    const x = @as(f32, @floatFromInt(sample[0])) * step - frame.scale.size * 0.5;
    const z = @as(f32, @floatFromInt(sample[1])) * step - frame.scale.size * 0.5;
    for (frame.picks.items) |chosen| {
        const stride = @as(u32, 1) << @intCast(chosen.key.level);
        const span = height_map.tile_quads << @intCast(chosen.key.level);
        const left = chosen.key.column * span;
        const top = chosen.key.row * span;
        if (sample[0] < left or sample[1] < top or sample[0] >= left + span or sample[1] >= top + span) continue;
        const across = (sample[0] - left) / stride;
        const down = (sample[1] - top) / stride;
        const quadrant = (across / 32) + (down / 32) * 2;
        if (chosen.quadrants & (@as(u4, 1) << @intCast(quadrant)) == 0) continue;
        // A corner slides back by a vertex at most: the quad after may be the one.
        for (down..@min(down + 2, height_map.tile_quads)) |row| for (across..@min(across + 2, height_map.tile_quads)) |column| {
            var corners: [4][3]f32 = undefined;
            for (&corners, 0..) |*corner, index| corner.* = height_tiles.vertex(
                frame.map,
                frame.scale,
                frame.grid,
                frame.eye,
                &frame.reach,
                chosen.key,
                @intCast(column + (index & 1)),
                @intCast(row + (index >> 1)),
            );
            if (heightOn(.{ corners[0], corners[2], corners[3] }, x, z)) |height| return height;
            if (heightOn(.{ corners[0], corners[3], corners[1] }, x, z)) |height| return height;
        };
    }
    return null;
}

/// A triangle's height at a point over it, or null beside it.
fn heightOn(triangle: [3][3]f32, x: f32, z: f32) ?f32 {
    const one = [2]f32{ triangle[1][0] - triangle[0][0], triangle[1][2] - triangle[0][2] };
    const two = [2]f32{ triangle[2][0] - triangle[0][0], triangle[2][2] - triangle[0][2] };
    const area = one[0] * two[1] - one[1] * two[0];
    if (@abs(area) < 1e-6) return null;
    const off = [2]f32{ x - triangle[0][0], z - triangle[0][2] };
    const to_one = (off[0] * two[1] - off[1] * two[0]) / area;
    const to_two = (one[0] * off[1] - one[1] * off[0]) / area;
    if (to_one < -1e-4 or to_two < -1e-4 or to_one + to_two > 1 + 1e-4) return null;
    return triangle[0][1] + to_one * (triangle[1][1] - triangle[0][1]) + to_two * (triangle[2][1] - triangle[0][1]);
}

test "height_tiles: how high the eye is never jumps, and a summit beside it counts in full" {
    var map = try groundOf(513);
    defer map.deinit();
    const scale = height_map.Scale.of(512, 400);
    var before: ?f32 = null;
    for (0..400) |index| {
        const x = -250 + @as(f32, @floatFromInt(index)) * 1.25;
        const above = height_tiles.Eye.over(&map, scale, .{ 1, 1, 1 }, .{ x, 420, 40 }).above;
        if (before) |last| try expect(@abs(above - last) < 1.25);
        before = above;
        // Never over-stated: the summit of its own tile is at most this far down.
        try expect(above <= 420 - map.heightAt(scale, x, 40).? + 1e-3);
    }
    try expectEqual(@as(f32, 0), height_tiles.Eye.over(&map, scale, .{ 1, 1, 1 }, .{ 0, -50, 0 }).above);
}

test "height_tiles: what is asked for holds every tile that can be drawn, parents first" {
    var map = try groundOf(1025);
    defer map.deinit();
    const scale = height_map.Scale.of(1024, 200);
    var frame = try Frame.at(&map, scale, .{ 1, 1, 1 }, .{ 100, 60, 0 }, none_missing);
    defer frame.deinit();
    var asked: std.ArrayList(Key) = .empty;
    defer asked.deinit(allocator);
    const want = height_tiles.Reach.wanted(&map, frame.grid, 1);
    try height_tiles.within(allocator, &map, frame.grid, frame.eye, &want, height_tiles.ask_ahead, &asked);
    var seen: std.AutoHashMap(Key, void) = .init(allocator);
    defer seen.deinit();
    for (asked.items) |key| {
        if (key.level + 1 < map.levels) try expect(seen.contains(.of(key.level + 1, key.column / 2, key.row / 2)));
        try expect(!seen.contains(key));
        try seen.put(key, {});
    }
    for (frame.picks.items) |chosen| try expect(seen.contains(chosen.key));
}
