//! Which finest chunks something may meet, against asking every chunk there is.
const std = @import("std");
const ground_chunks = @import("ground_chunks.zig");
const ground_place = @import("ground_place.zig");
const planet = @import("../procgen/planet.zig");
const chunk_join = @import("../procgen/chunk_join.zig");
const terrain_window = @import("../procgen/terrain_window.zig");
const height_map = @import("../terrain/height_map.zig");
const physics = @import("../physics/physics.zig");
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Chunks of five metres, the ground between -6 and 6 of the 40 there are.
fn worldOf(graph: *const planet.Graph) !planet.ChunkWorld {
    return planet.ChunkWorld.init(allocator, graph, .{ .kind = .volume, .size = .{ 40, 24, 40 }, .max_height = 6, .resolution = 8, .detail = 3, .seed = 4 }, .{});
}

/// Every chunk that `swath` comes to before `left` of its way and that may hold ground, the
/// slow way.
fn allOn(lay: *const ground_chunks.Lay, swath: ground_place.Swath, left: f32, out: *std.ArrayList(u64)) !void {
    out.clearRetainingCapacity();
    const along = lay.world.finestAlong();
    for (0..along[0]) |x| for (0..along[1]) |y| for (0..along[2]) |z| {
        const key = planet.ChunkKey{ .level = 0, .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) };
        const box = lay.boxOf(key);
        const share = swath.enters(box.min, box.max) orelse continue;
        if ((share == 0 or share < left) and lay.mayHold(key)) try out.append(allocator, key.pack());
    };
    std.mem.sort(u64, out.items, {}, std.sort.asc(u64));
}

test "ground_chunks: a line comes to every chunk on its way that may hold ground, and to none past what it met" {
    var graph = try planet.Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var world = try worldOf(&graph);
    defer world.deinit();
    const lay: ground_chunks.Lay = .of(&world);
    var random = std.Random.DefaultPrng.init(11);
    var found: std.ArrayList(u64) = .empty;
    defer found.deinit(allocator);
    var wanted: std.ArrayList(u64) = .empty;
    defer wanted.deinit(allocator);
    var most: usize = 0;
    for (0..400) |round| {
        var from = math.vec3(random.random().float(f32) * 60 - 30, random.random().float(f32) * 40 - 20, random.random().float(f32) * 60 - 30);
        // Down where four chunks meet, as well as anywhere.
        if (round % 8 == 0) from = math.vec3(@round(from[0] / 5) * 5, from[1], @round(from[2] / 5) * 5);
        const along = switch (round % 4) {
            0 => math.vec3(0, -1, 0),
            1 => math.vec3(random.random().float(f32) - 0.5, 0, 0),
            else => math.vec3(random.random().float(f32) - 0.5, random.random().float(f32) - 0.5, random.random().float(f32) - 0.5),
        };
        const sweep: physics.Sweep = .ray(from, along, random.random().float(f32) * 70, if (round % 3 == 0) random.random().float(f32) * 3 else 0);
        const swath = (ground_place.Place{}).swathOf(sweep);
        var question: physics.Question = .of(.ray, sweep, 1, .{});
        for ([_]f32{ 1, 0.4 }) |left| {
            question.left = left;
            try allOn(&lay, swath, left, &wanted);
            found.clearRetainingCapacity();
            var near: ground_chunks.Near = .along(&lay, swath);
            while (near.next(&question)) |met| {
                const box = lay.boxOf(.unpack(met.key));
                try expectEqual(swath.enters(box.min, box.max), met.share);
                try found.append(allocator, met.key);
            }
            std.mem.sort(u64, found.items, {}, std.sort.asc(u64));
            errdefer std.debug.print("line {d} from {any} along {any}: {d} chunks, wanted {d}\n", .{ round, from, sweep.along, found.items.len, wanted.items.len });
            try std.testing.expectEqualSlices(u64, wanted.items, found.items);
            most = @max(most, found.items.len);
        }
    }
    try expect(most > 8);
}

test "ground_chunks: a line down through the land comes to the upper chunks first" {
    var graph = try planet.Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var world = try worldOf(&graph);
    defer world.deinit();
    const lay: ground_chunks.Lay = .of(&world);
    for (0..8) |column| for (0..8) |row| {
        const from = math.vec3(@as(f32, @floatFromInt(column)) * 5 - 17.5, 30, @as(f32, @floatFromInt(row)) * 5 - 17.5);
        const sweep: physics.Sweep = .ray(from, math.vec3(0, -1, 0), 60, 0);
        const question: physics.Question = .of(.ray, sweep, 60, .{});
        var near: ground_chunks.Near = .along(&lay, (ground_place.Place{}).swathOf(sweep));
        var upper: ?planet.ChunkKey = null;
        var count: usize = 0;
        while (near.next(&question)) |met| {
            const key: planet.ChunkKey = .unpack(met.key);
            if (upper) |above| try expect(key.y < above.y);
            upper = key;
            count += 1;
        }
        // The band the ground is in, and the volume's floor.
        try expect(count >= 3);
    };
}

test "ground_chunks: a region comes to every chunk that may hold ground in it" {
    var graph = try planet.Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var world = try worldOf(&graph);
    defer world.deinit();
    const lay: ground_chunks.Lay = .of(&world);
    var random = std.Random.DefaultPrng.init(12);
    var wanted: std.ArrayList(u64) = .empty;
    defer wanted.deinit(allocator);
    var found: std.ArrayList(u64) = .empty;
    defer found.deinit(allocator);
    var counted: usize = 0;
    for (0..200) |round| {
        const center = math.vec3(random.random().float(f32) * 50 - 25, random.random().float(f32) * 24 - 12, random.random().float(f32) * 50 - 25);
        const radius = random.random().float(f32) * @as(f32, if (round % 5 == 0) 30 else 6);
        const sweep: physics.Sweep = .around(center, radius);
        const swath = (ground_place.Place{}).swathOf(sweep);
        const question: physics.Question = .of(.ball, sweep, 1, .{});
        try allOn(&lay, swath, 1, &wanted);
        found.clearRetainingCapacity();
        var near: ground_chunks.Near = .around(&lay, swath, null);
        while (near.next(&question)) |met| try found.append(allocator, met.key);
        std.mem.sort(u64, found.items, {}, std.sort.asc(u64));
        try std.testing.expectEqualSlices(u64, wanted.items, found.items);
        counted += found.items.len;
    }
    try expect(counted > 2000);
}

/// Solid rock.
const rock = "{\"surface\":\"level\",\"nodes\":[{\"name\":\"level\",\"kind\":\"constant\",\"value\":0}]}";

/// A cave's square in a hillside that rises 1.6 m a metre: thirty-two metres wide, its
/// chunks two and its cells a quarter.
const Hillside = struct {
    map: height_map.HeightMap,
    graph: planet.Graph,
    window: *terrain_window.Window,

    const side: u32 = 65;

    fn init() !Hillside {
        const scale = height_map.Scale{ .size = side - 1, .height = 70 };
        const samples = try allocator.alloc(u16, side * side);
        for (samples, 0..) |*sample, index| {
            const row: f32 = @floatFromInt(index / side);
            sample.* = @intFromFloat(std.math.clamp(0.5 + (row - 32) * 1.6 / scale.height, 0, 1) * 65535);
        }
        var map = try height_map.HeightMap.init(allocator, side, samples);
        errdefer map.deinit();
        var graph = try planet.Graph.parse(allocator, rock);
        errdefer graph.deinit();
        const window = try terrain_window.Window.create(allocator, &map, .{
            .opening = terrain_window.Opening.over(map.quads(), .{ 32, 32 }, .{ 32, 32 }).?,
            .corner = .{ -32, -32 },
            .step = 1,
            .unit = scale.unit(),
            .lift = -map.heightAt(scale, 0, 0).?,
            .height = 40,
            .resolution = 8,
            .cell = 0.25,
        });
        return .{ .map = map, .graph = graph, .window = window };
    }

    fn deinit(self: *Hillside) void {
        self.window.destroy();
        self.graph.deinit();
        self.map.deinit();
    }

    fn worldIn(self: *const Hillside) !planet.ChunkWorld {
        return planet.ChunkWorld.init(allocator, &self.graph, .{ .kind = .volume, .size = .{ 32, 40, 32 }, .max_height = 8, .window = self.window }, .{});
    }
};

test "ground_chunks: the ground of every chunk is in the box it is looked for in, at the sides of a cave's square too" {
    var hillside = try Hillside.init();
    defer hillside.deinit();
    var world = try hillside.worldIn();
    defer world.deinit();
    // Two holes that go on past a side.
    _ = try world.edit(.{ .op = .dig, .center = .{ -15, 0, 1 }, .radius = 3 });
    _ = try world.edit(.{ .op = .dig, .shape = .box, .center = .{ 3, 20, 15 }, .half_extents = .{ 2, 5, 3 } });
    const lay: ground_chunks.Lay = .of(&world);
    const along = world.finestAlong();
    try expectEqual([3]u32{ 16, along[1], 16 }, along);
    var outside: usize = 0;
    var far: usize = 0;
    var most: f32 = 0;
    for (0..along[0]) |x| for (0..along[1]) |y| for (0..along[2]) |z| {
        const key = planet.ChunkKey{ .level = 0, .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) };
        var mesh = try chunk_join.solidOf(&world, key) orelse continue;
        defer mesh.deinit();
        const box = lay.boxOf(key);
        const own = world.chunkBox(key);
        var past: f32 = 0;
        var out = false;
        for (mesh.solid()) |index| {
            const vertex = &mesh.vertices[index];
            for ([3]f32{ vertex.px, vertex.py, vertex.pz }, box.min, box.max) |at, low, high| out = out or at < low or at > high;
            past = @max(past, own.min[1] - vertex.py, vertex.py - own.max[1]);
        }
        outside += @intFromBool(out);
        // As steep as the map's line is here, a cell more and what goes on under the map are
        // not enough.
        far += @intFromBool(past > 1.0625 * world.cellSize(0) + 0.02);
        most = @max(most, past);
    };
    errdefer std.debug.print("the ground of {d} chunks is not in its box; that of {d} goes far past the chunk, up to {d:.2} m\n", .{ outside, far, most });
    try expectEqual(@as(usize, 0), outside);
    try expect(far > 8);
}

test "ground_chunks: no ground is passed over for what was dug and filled, and little air is looked at" {
    var graph = try planet.Graph.parse(allocator, planet.default_graph_json);
    defer graph.deinit();
    var hillside = try Hillside.init();
    defer hillside.deinit();
    for ([_]bool{ false, true }) |in_map| {
        var world = if (in_map) try hillside.worldIn() else try worldOf(&graph);
        defer world.deinit();
        const half: [3]f32 = if (in_map) .{ 16, 14, 16 } else .{ 20, 12, 20 };
        var random = std.Random.DefaultPrng.init(21);
        const number = random.random();
        for (0..40) |index| {
            var change = planet.Edit{ .op = if (index % 5 == 4) .smooth else if (index % 5 == 2) .fill else .dig, .shape = if (index % 2 == 0) .sphere else .box };
            for (&change.center, &change.half_extents, half) |*at, *across, most| {
                at.* = (number.float(f32) * 2 - 1) * most;
                across.* = most * (0.1 + 0.4 * number.float(f32));
            }
            // A hall now and then, which leaves whole chunks with nothing but air in them.
            change.radius = half[0] * if (index % 8 == 0) @as(f32, 0.7) else 0.1 + 0.2 * number.float(f32);
            _ = try world.edit(change);
        }
        // Out through a side of the cave's square, where the map's own ground closes it.
        if (in_map) _ = try world.edit(.{ .op = .dig, .shape = .box, .center = .{ 15, -8, 0 }, .half_extents = .{ 6, 6, 6 } });
        const lay: ground_chunks.Lay = .of(&world);
        const all = (ground_place.Place{}).swathOf(.around(math.vec3(0, 0, 0), 60));
        var changes: std.ArrayList(planet.Edit) = .empty;
        defer changes.deinit(allocator);
        try lay.changesIn(allocator, all, &changes);
        try expectEqual(world.edits.count(), changes.items.len);
        const along = world.finestAlong();
        var solid: usize = 0;
        var passed: usize = 0;
        var looked: usize = 0;
        var may: usize = 0;
        for (0..along[0]) |x| for (0..along[1]) |y| for (0..along[2]) |z| {
            const key = planet.ChunkKey{ .level = 0, .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) };
            var mesh = try chunk_join.solidOf(&world, key);
            defer if (mesh) |*one| one.deinit();
            const has = mesh != null and mesh.?.solid().len > 0;
            // It is looked at when every node it is in is.
            var holds = true;
            for (0..world.currentSpec().detail + 1) |level| {
                const node = planet.ChunkKey{ .level = @intCast(level), .x = @intCast(x >> @intCast(level)), .y = @intCast(y >> @intCast(level)), .z = @intCast(z >> @intCast(level)) };
                holds = holds and lay.holdsGround(node, changes.items);
            }
            solid += @intFromBool(has);
            passed += @intFromBool(has and !holds);
            looked += @intFromBool(holds);
            may += @intFromBool(lay.mayHold(key));
            // And of a place around the chunk alone, no edit that reaches it is left out.
            if (!has) continue;
            const box = lay.boxOf(key);
            const middle = math.vec3((box.min[0] + box.max[0]) / 2, (box.min[1] + box.max[1]) / 2, (box.min[2] + box.max[2]) / 2);
            var nearby: std.ArrayList(planet.Edit) = .empty;
            defer nearby.deinit(allocator);
            try lay.changesIn(allocator, (ground_place.Place{}).swathOf(.around(middle, 0.01)), &nearby);
            passed += @intFromBool(!lay.holdsGround(key, nearby.items));
        };
        errdefer std.debug.print("{s}: of {d} chunks with ground {d} are passed over; {d} are looked at, and {d} would be for the box about all edits\n", .{ if (in_map) "in a map" else "a land", solid, passed, looked, may });
        try expectEqual(@as(usize, 0), passed);
        try expect(solid > 50);
        try expect(looked < may);
    }
}
