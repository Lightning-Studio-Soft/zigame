//! A volume set into a height map (docs/PROCGEN.md → "A volume set into a height
//! map"): its ground is the map's until something changes it, and whatever its
//! levels are and whatever is dug, all of it is one surface that ends on the
//! map's own line, sample for sample, on every side.
const std = @import("std");
const chunk_world = @import("chunk_world.zig");
const chunk_mesher = @import("chunk_mesher.zig");
const graph_mod = @import("graph.zig");
const terrain_window = @import("terrain_window.zig");
const height_map = @import("../terrain/height_map.zig");
const height_tiles = @import("../terrain/height_tiles.zig");
const landscape = @import("../terrain/landscape.zig");
const opening_mod = @import("../terrain/opening.zig");

const ChunkWorld = chunk_world.ChunkWorld;
const Spec = chunk_world.Spec;
const Window = terrain_window.Window;
const HeightMap = height_map.HeightMap;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// Solid rock.
const rock = "{\"surface\":\"level\",\"nodes\":[{\"name\":\"level\",\"kind\":\"constant\",\"value\":0}]}";
/// Rock with caves that open at the ground.
const caves =
    \\{"surface": "level", "caves": "caves", "nodes": [
    \\  {"name": "level", "kind": "constant", "value": 0},
    \\  {"name": "caves", "kind": "caves", "frequency": 0.05, "octaves": 2, "threshold": 0.62, "max_depth": 24, "surface_fade": 1}
    \\]}
;

const side: u32 = 257;
const scale = height_map.Scale{ .size = 256, .height = 70 };

/// A landscape of hills with a cliff, a metre between samples, and a window in
/// it: the volume stands where nothing is a round number.
const Land = struct {
    map: HeightMap,
    graph: graph_mod.Graph,
    window: *Window,
    /// The volume's place in the terrain's space.
    place: [3]f32,

    /// `slope`: one hillside that rises as much a metre towards +Z, in place of hills.
    const Shape = struct { size: f32 = 60, height: f32 = 60, cell: f32 = 0.5, resolution: u32 = 16, graph: []const u8 = rock, slope: ?f32 = null };

    fn init(shape: Shape) !Land {
        const samples = try landscape.samples(allocator, side, .{});
        if (shape.slope) |slope| for (samples, 0..) |*sample, index| {
            const row: f32 = @floatFromInt(index / side);
            sample.* = @intFromFloat(std.math.clamp(0.5 + (row - 97) * slope / scale.height, 0, 1) * 65535);
        };
        var map = try HeightMap.init(allocator, side, samples);
        errdefer map.deinit();
        var graph = try graph_mod.Graph.parse(allocator, shape.graph);
        errdefer graph.deinit();
        const x: f32 = 21.3;
        const z: f32 = -30.7;
        const place = [3]f32{ x, map.heightAt(scale, x, z).?, z };
        const middle = [2]f32{ x + 128, z + 128 };
        const opening = terrain_window.Opening.over(map.quads(), middle, .{ shape.size, shape.size }).?;
        const window = try Window.create(allocator, &map, .{
            .opening = opening,
            .corner = .{ -128 - x, -128 - z },
            .step = 1,
            .unit = scale.unit(),
            .lift = -place[1],
            .height = shape.height,
            .resolution = shape.resolution,
            .cell = shape.cell,
        });
        return .{ .map = map, .graph = graph, .window = window, .place = place };
    }

    fn deinit(self: *Land) void {
        self.window.destroy();
        self.graph.deinit();
        self.map.deinit();
    }

    fn spec(self: *const Land) Spec {
        return .{ .kind = .volume, .size = .{ 60, 60, 60 }, .max_height = 8, .lod_distance = 1, .window = self.window };
    }

    /// The map's ground at a point of the volume's space.
    fn groundAt(self: *const Land, x: f32, z: f32) f32 {
        return self.map.heightAt(scale, x + self.place[0], z + self.place[2]).? - self.place[1];
    }
};

const Corner = [6]u32;

fn cornerOf(vertex: chunk_mesher.Vertex) Corner {
    var corner: Corner = undefined;
    for ([6]f32{ vertex.px, vertex.py, vertex.pz, vertex.nx, vertex.ny, vertex.nz }, &corner) |value, *bits| bits.* = @bitCast(value + 0.0);
    return corner;
}

/// All that is solid of a world, as one surface: how often each edge is a
/// triangle's.
const Surface = struct {
    vertices: std.AutoHashMapUnmanaged(Corner, u32) = .empty,
    places: std.ArrayList([3]f32) = .empty,
    edges: std.AutoHashMapUnmanaged([2]u32, u32) = .empty,
    triangles: usize = 0,

    fn deinit(self: *Surface) void {
        self.vertices.deinit(allocator);
        self.places.deinit(allocator);
        self.edges.deinit(allocator);
    }

    fn of(world: *const ChunkWorld) !Surface {
        var self = Surface{};
        errdefer self.deinit();
        for (world.visibleChunks()) |key| {
            const mesh = world.chunkAt(key).?.drawn() orelse continue;
            const indices = mesh.surface();
            for (0..indices.len / 3) |triangle| {
                var ids: [3]u32 = undefined;
                for (&ids, indices[triangle * 3 ..][0..3]) |*id, index| {
                    const vertex = mesh.vertices[index];
                    const slot = try self.vertices.getOrPut(allocator, cornerOf(vertex));
                    if (!slot.found_existing) {
                        slot.value_ptr.* = @intCast(self.places.items.len);
                        try self.places.append(allocator, .{ vertex.px, vertex.py, vertex.pz });
                    }
                    id.* = slot.value_ptr.*;
                }
                self.triangles += 1;
                for (0..3) |corner| {
                    const a = ids[corner];
                    const b = ids[(corner + 1) % 3];
                    if (a == b) continue;
                    const slot = try self.edges.getOrPut(allocator, .{ @min(a, b), @max(a, b) });
                    if (!slot.found_existing) slot.value_ptr.* = 0;
                    slot.value_ptr.* += 1;
                }
            }
        }
        return self;
    }

    /// Every edge with nothing on its other side is one between two neighbouring
    /// samples of the map on the window's edge, and every such one is there.
    fn expectEndsOnTheMap(self: *const Surface, land: *const Land) !void {
        const window = land.window;
        const quads: i32 = @intCast(window.opening.quads);
        var found = try std.DynamicBitSetUnmanaged.initEmpty(allocator, @intCast(quads * 4));
        defer found.deinit(allocator);
        var strays: usize = 0;
        var edges = self.edges.iterator();
        while (edges.next()) |entry| {
            if (entry.value_ptr.* % 2 == 0) continue;
            const slot = borderEdge(window, self.places.items[entry.key_ptr[0]], self.places.items[entry.key_ptr[1]]) orelse {
                strays += 1;
                if (strays < 4) std.debug.print("open: {any} {any}\n", .{ self.places.items[entry.key_ptr[0]], self.places.items[entry.key_ptr[1]] });
                continue;
            };
            try expect(!found.isSet(slot));
            found.set(slot);
        }
        if (strays > 0 or found.count() != quads * 4) {
            std.debug.print("{d} triangles: {d} open edges are not the map's, and {d} of its {d} are not met\n", .{ self.triangles, strays, @as(usize, @intCast(quads * 4)) - found.count(), quads * 4 });
            return error.TestNotOneSurface;
        }
    }

    /// The number of the edge between two samples of the window's edge that `a`
    /// and `b` are the ends of, on the map's ground to the last bit.
    fn borderEdge(window: *const Window, a: [3]f32, b: [3]f32) ?usize {
        const quads: i32 = @intCast(window.opening.quads);
        const first = sampleOf(window, a) orelse return null;
        const second = sampleOf(window, b) orelse return null;
        for (0..2) |axis| {
            const along = 1 - axis;
            if (first[axis] != second[axis] or (first[axis] != 0 and first[axis] != quads)) continue;
            if (@abs(first[along] - second[along]) != 1) continue;
            const face: i32 = @as(i32, @intCast(axis)) * 2 + @intFromBool(first[axis] != 0);
            return @intCast(face * quads + @min(first[along], second[along]));
        }
        return null;
    }

    fn sampleOf(window: *const Window, p: [3]f32) ?[2]i32 {
        const column: i32 = @intFromFloat(@round((p[0] - window.base[0]) / window.step));
        const row: i32 = @intFromFloat(@round((p[2] - window.base[2]) / window.step));
        const same = p[0] == window.base[0] + @as(f32, @floatFromInt(column)) * window.step and p[2] == window.base[2] + @as(f32, @floatFromInt(row)) * window.step and p[1] == window.sampleHeight(column, row);
        return if (same) .{ column, row } else null;
    }
};

fn expectEndsOnTheMap(world: *const ChunkWorld, land: *const Land) !void {
    var surface = try Surface.of(world);
    defer surface.deinit();
    try surface.expectEndsOnTheMap(land);
}

/// How far the drawn ground is from the map's at most, straight up and down, over a net of
/// points all over the window.
fn worstOff(world: *const ChunkWorld, land: *const Land) !f32 {
    const window = land.window;
    const apart: f32 = 0.5;
    const count: usize = @intFromFloat(@as(f32, @floatFromInt(window.opening.quads)) * window.step / apart);
    const tops = try allocator.alloc(f32, count * count);
    defer allocator.free(tops);
    @memset(tops, -std.math.inf(f32));
    // Beside the lines anything is cut along.
    const first = [2]f32{ window.base[0] + 0.37 * apart, window.base[2] + 0.41 * apart };
    for (world.visibleChunks()) |key| {
        const mesh = world.chunkAt(key).?.drawn() orelse continue;
        const indices = mesh.surface();
        for (0..indices.len / 3) |triangle| {
            const a = mesh.vertices[indices[triangle * 3]];
            const b = mesh.vertices[indices[triangle * 3 + 1]];
            const c = mesh.vertices[indices[triangle * 3 + 2]];
            const area = (b.px - a.px) * (c.pz - a.pz) - (b.pz - a.pz) * (c.px - a.px);
            if (@abs(area) < 1e-9) continue;
            const low = [2]usize{ netAt(first[0], apart, @min(a.px, b.px, c.px)), netAt(first[1], apart, @min(a.pz, b.pz, c.pz)) };
            const high = [2]usize{ @min(count, netAt(first[0], apart, @max(a.px, b.px, c.px)) + 1), @min(count, netAt(first[1], apart, @max(a.pz, b.pz, c.pz)) + 1) };
            var row = low[1];
            while (row < high[1]) : (row += 1) {
                var column = low[0];
                while (column < high[0]) : (column += 1) {
                    const x = first[0] + @as(f32, @floatFromInt(column)) * apart - a.px;
                    const z = first[1] + @as(f32, @floatFromInt(row)) * apart - a.pz;
                    const to_b = (x * (c.pz - a.pz) - z * (c.px - a.px)) / area;
                    const to_c = ((b.px - a.px) * z - (b.pz - a.pz) * x) / area;
                    if (to_b < -1e-5 or to_c < -1e-5 or to_b + to_c > 1 + 1e-5) continue;
                    const top = &tops[row * count + column];
                    top.* = @max(top.*, a.py + to_b * (b.py - a.py) + to_c * (c.py - a.py));
                }
            }
        }
    }
    var worst: f32 = 0;
    for (tops, 0..) |top, index| {
        const x = first[0] + @as(f32, @floatFromInt(index % count)) * apart;
        const z = first[1] + @as(f32, @floatFromInt(index / count)) * apart;
        worst = @max(worst, @abs(top - land.groundAt(x, z)));
    }
    return worst;
}

/// The first point of a net at or after `at`, which begins at `first`.
fn netAt(first: f32, apart: f32, at: f32) usize {
    return @intFromFloat(@max(@ceil((at - first) / apart), 0));
}

fn levelsDrawn(world: *const ChunkWorld) usize {
    var count: usize = 0;
    for (world.stats().per_level) |chunks| count += @intFromBool(chunks > 0);
    return count;
}

test "terrain_window: the lattice has a corner on every sample, whole chunks fill the window, and the octree is as tall as the ground" {
    for ([_]Land.Shape{ .{}, .{ .size = 100, .cell = 0.3, .resolution = 32 }, .{ .size = 30, .cell = 2, .resolution = 8 }, .{ .size = 200, .cell = 0.06, .height = 300 }, .{ .size = 250, .cell = 1, .resolution = 12 } }) |shape| {
        var land = try Land.init(shape);
        defer land.deinit();
        const window = land.window;
        try expect(window.resolution >= 8 and window.resolution <= 32 and window.detail <= 8 and window.across <= window.detail);
        try expectEqual(window.opening.quads << window.split, window.resolution << @intCast(window.across));
        try expectEqual(window.step, window.cell * @as(f32, @floatFromInt(@as(u32, 1) << window.split)));
        try expect(window.cell >= shape.cell * 0.7 or window.split == 0);
        try expect(window.base[1] <= window.whole.low - 1 and window.top >= window.whole.high + 1);
        try expect(window.base[1] <= -shape.height * 0.5 and window.top >= shape.height * 0.5);
        var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{});
        defer world.deinit();
        for ([_]u32{ 0, 1, window.opening.quads / 2, window.opening.quads }) |sample| {
            const index: i32 = @intCast(sample << window.split);
            try expectEqual(window.base[0] + @as(f32, @floatFromInt(sample)) * window.step, world.latticeOf(0).coordinate(0, index, 0));
        }
    }
}

test "terrain_window: its ground, light and pictures are the map's, and its own copy of them" {
    var land = try Land.init(.{});
    defer land.deinit();
    const window = land.window;
    var random = std.Random.DefaultPrng.init(3);
    const wide: f32 = @floatFromInt(window.opening.quads);
    for (0..2000) |_| {
        // Past its edge too, as far as the samples it keeps.
        const x = window.base[0] - 10 + random.random().float(f32) * (wide + 20);
        const z = window.base[2] - 10 + random.random().float(f32) * (wide + 20);
        try expectApproxEqAbs(land.groundAt(x, z), window.heightAt(x, z), 2e-3);
        const normal = window.normalAt(x, z);
        try expectApproxEqAbs(@as(f32, 1), normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2], 1e-4);
        const uv = window.uvOf(x, z);
        try expectApproxEqAbs((x + land.place[0] + 128) / 256, uv[0], 1e-5);
        try expectApproxEqAbs((z + land.place[2] + 128) / 256, uv[1], 1e-5);
    }
    const digest = window.digest;
    const before = window.heightAt(3, 4);
    @memset(land.map.samples, 0);
    try expectEqual(before, window.heightAt(3, 4));
    var other = try Land.init(.{ .height = 90 });
    defer other.deinit();
    try expect(other.window.digest != digest);
}

test "terrain_window: untouched ground is the map's own triangles' height and light, all of it, at every level" {
    var land = try Land.init(.{ .cell = 0.25, .resolution = 12 });
    defer land.deinit();
    var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{});
    defer world.deinit();
    try world.update(.{ 4, 3, 6 });
    try world.flush();
    try expect(levelsDrawn(&world) >= 3 and world.whole);
    var counted: usize = 0;
    var clamped: usize = 0;
    var folded: usize = 0;
    for (world.visibleChunks()) |key| {
        const chunk = world.chunkAt(key).?;
        const mesh = chunk.drawn() orelse continue;
        for (mesh.surface()) |index| {
            const vertex = mesh.vertices[index];
            try expectEqual(terrain_window.map_biome, mesh.biomes[index]);
            counted += 1;
            // A vertex stays in its cell: between the corners of a wide one the
            // ground may rise out of it.
            const away = @abs(vertex.py - land.window.heightAt(vertex.px, vertex.pz));
            if (away > 1e-3) clamped += 1;
            try expect(away < world.cellSize(key.level + 1));
            const normal = land.window.normalAt(vertex.px, vertex.pz);
            try expect(vertex.nx * normal[0] + vertex.ny * normal[1] + vertex.nz * normal[2] > 0.9999);
        }
        // On a cliff the quad between four cells can lie over itself, a sliver
        // of it; nothing else of the ground faces down.
        for (0..mesh.indices.len / 3) |triangle| {
            const corners = mesh.indices[triangle * 3 ..][0..3];
            const a = mesh.vertices[corners[0]];
            const b = mesh.vertices[corners[1]];
            const c = mesh.vertices[corners[2]];
            const up = (b.pz - a.pz) * (c.px - a.px) - (b.px - a.px) * (c.pz - a.pz);
            const cell = world.cellSize(key.level);
            if (up < -1e-4) folded += 1;
            try expect(up > -cell * cell);
        }
    }
    try expect(counted > 20_000);
    try expect(clamped * 100 < counted);
    try expect(folded * 1000 < counted / 3);
}

test "terrain_window: at any level and from anywhere it is one surface that ends on the map's own line" {
    // In the middle, at a corner, past an edge, far over it, and so far that it is one chunk.
    const places = [_][3]f32{ .{ 4, 3, 6 }, .{ -30, 0, -28 }, .{ 60, 4, 10 }, .{ 10, 300, 0 }, .{ 10, 900, 0 } };
    const Case = struct { shape: Land.Shape, from: []const [3]f32, levels: usize };
    for ([_][]const u8{ rock, caves }) |graph| {
        for ([_]Case{
            .{ .shape = .{}, .from = &places, .levels = 2 },
            .{ .shape = .{ .size = 90, .cell = 1, .resolution = 8 }, .from = &places, .levels = 1 },
            .{ .shape = .{ .size = 40, .cell = 0.25, .resolution = 12 }, .from = &places, .levels = 3 },
            // As wide as the map: cells wider than a sample begin in it, 192 samples off.
            .{ .shape = .{ .size = 250 }, .from = places[2..4], .levels = 3 },
        }) |case| {
            var shape = case.shape;
            shape.graph = graph;
            var land = try Land.init(shape);
            defer land.deinit();
            var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{ .threads = 3 });
            defer world.deinit();
            var levels: usize = 0;
            for (case.from) |camera| {
                try world.update(camera);
                try world.flush();
                try expect(world.whole);
                levels = @max(levels, levelsDrawn(&world));
                errdefer std.debug.print("{d} m wide, from {any}: levels {any}\n", .{ shape.size, camera, world.stats().per_level });
                try expectEndsOnTheMap(&world, &land);
            }
            errdefer std.debug.print("{d} m wide: at most {d} levels at once\n", .{ shape.size, levels });
            try expect(levels >= case.levels);
        }
    }
}

test "terrain_window: a cliff keeps its edge from afar, as the map around it does" {
    // Seventy metres of it in twenty-three, with a sharp edge above and below. As it is
    // drawn all in cells of a sample:
    const cliff = Land.Shape{ .slope = 3, .cell = 1 };
    const fine = blk: {
        var land = try Land.init(cliff);
        defer land.deinit();
        var spec = land.spec();
        spec.lod_distance = 8;
        var world = try ChunkWorld.init(allocator, &land.graph, spec, .{ .threads = 3 });
        defer world.deinit();
        try world.update(.{ 0, 0, 0 });
        try world.flush();
        try expectEqual(@as(usize, 1), levelsDrawn(&world));
        break :blk try worstOff(&world, &land);
    };
    var land = try Land.init(.{ .slope = 3 });
    defer land.deinit();
    var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{ .threads = 3 });
    defer world.deinit();
    // Metres from the edge of the window, sixty-four wide: the map is drawn in its finest
    // quads up to 192.
    for ([_]f32{ 45, 80, 115, 150 }) |away| {
        try world.update(.{ land.window.base[0] - away, 20, 0 });
        try world.flush();
        const off = try worstOff(&world, &land);
        errdefer std.debug.print("{d} m from it the ground is {d} m off the map's, and {d} at best; levels {any}\n", .{ away, off, fine, world.stats().per_level });
        try expect(off <= fine + 0.02);
    }
}

test "terrain_window: from any distance its cells are no wider than the map's quads there" {
    var land = try Land.init(.{ .size = 250 });
    defer land.deinit();
    var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{ .threads = 3 });
    defer world.deinit();
    const grid = height_tiles.Grid.of(&land.map, scale, .{ 1, 1, 1 });
    const reach = height_tiles.Reach.wanted(&land.map, grid, 1);
    const window = land.window;
    var wider: usize = 0;
    for ([_]f32{ 5, 100, 250, 380, 600 }) |away| {
        const camera = [3]f32{ window.base[0] - away, 10, 0 };
        try world.update(camera);
        try world.flush();
        for (world.visibleChunks()) |key| {
            const box = world.chunkBox(key);
            var squares: f32 = 0;
            for (camera, box.min, box.max) |at, low, high| {
                const over = @max(low - at, at - high, 0);
                squares += over * over;
            }
            const apart = @sqrt(squares);
            // The map's last level goes on without an end.
            if (apart < reach.ends[reach.levels - 2]) {
                var quad = window.step;
                for (reach.ends[0 .. reach.levels - 1]) |end| {
                    if (apart >= end) quad *= 2;
                }
                errdefer std.debug.print("{d} m off, a chunk {d} m away has cells of {d} m, and the map quads of {d}\n", .{ away, apart, world.cellSize(key.level), quad });
                try expect(world.cellSize(key.level) <= quad);
            }
            wider += @intFromBool(world.cellSize(key.level) > window.step);
        }
    }
    // And no finer than that everywhere: it would cost four times as much.
    try expect(wider > 50);
}

test "terrain_window: a landscape's worth of it leaves room for the ground right before the camera" {
    var land = try Land.init(.{ .size = 250, .cell = 1 });
    defer land.deinit();
    // Too few for all that is as near as the map is drawn fine.
    var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{ .threads = 3, .max_chunks = 256 });
    defer world.deinit();
    const window = land.window;
    const wide = @as(f32, @floatFromInt(window.opening.quads)) * window.step;
    for ([_][2]f32{ .{ 0.06, 0.06 }, .{ 0.94, 0.06 }, .{ 0.06, 0.94 }, .{ 0.94, 0.94 } }) |share| {
        const x = window.base[0] + wide * share[0];
        const z = window.base[2] + wide * share[1];
        const ground = window.heightAt(x, z);
        try world.update(.{ x, ground + 2, z });
        try world.flush();
        const under = for (world.visibleChunks()) |key| {
            const box = world.chunkBox(key);
            if (x >= box.min[0] and x < box.max[0] and z >= box.min[2] and z < box.max[2] and ground >= box.min[1] and ground < box.max[1]) break key;
        } else return error.TestUnexpectedResult;
        errdefer std.debug.print("at {any} of it the ground under the camera is of level {d}: {any}\n", .{ share, under.level, world.stats().per_level });
        try expectEqual(@as(u8, 0), under.level);
        try expectEndsOnTheMap(&world, &land);
    }
}

test "terrain_window: what is dug beside its edge, at a corner and across it leaves the edge as it was" {
    var land = try Land.init(.{});
    defer land.deinit();
    var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{});
    defer world.deinit();
    try world.update(.{ 4, 3, 6 });
    try world.flush();
    const window = land.window;
    const wide = @as(f32, @floatFromInt(window.opening.quads)) * window.step;
    const triangles = world.stats().triangles;
    // Across the -X edge, at the far corner, in the middle of the +Z one, and a
    // tunnel from one edge to the other.
    const spots = [_][3]f32{ .{ window.base[0], 0, 5 }, .{ window.base[0] + wide, 0, window.base[2] + wide }, .{ 3, 0, window.base[2] + wide - 2 } };
    for (spots, 0..) |spot, index| {
        const ground = window.heightAt(spot[0], spot[2]);
        const dug = try world.edit(.{ .op = .dig, .center = .{ spot[0], ground - 1, spot[2] }, .radius = 6 });
        try expect(dug.chunks > 0);
        try expectEndsOnTheMap(&world, &land);
        if (index == 1) continue;
        // A step and a cell or two in it is a hole, and the edge stands.
        const inward = [3]f32{ if (index == 0) 3.5 else 0, 0, if (index == 2) -2 else 0 };
        const inside = [3]f32{ spot[0] + inward[0], ground - 2, spot[2] + inward[2] };
        try expect(world.density(inside) > 0);
        try expect(world.density(.{ window.base[0], window.heightAt(window.base[0], 5) - 0.2, 5 }) < 0);
    }
    for (0..12) |step| {
        const x = window.base[0] - 4 + @as(f32, @floatFromInt(step)) * (wide + 8) / 11;
        _ = try world.edit(.{ .op = .dig, .center = .{ x, window.heightAt(x, -9) - 5, -9 }, .radius = 4 });
    }
    _ = try world.edit(.{ .op = .fill, .shape = .box, .center = .{ window.base[0] + 6, window.heightAt(window.base[0] + 6, 20) + 1, 20 }, .half_extents = .{ 8, 2, 3 } });
    _ = try world.edit(.{ .op = .smooth, .center = .{ 0, window.heightAt(0, 0), 0 }, .radius = 6 });
    try expectEndsOnTheMap(&world, &land);
    try expect(world.stats().triangles > triangles + 2000);
    // From a corner, with other levels where the holes are.
    try world.update(.{ window.base[0] + wide, 8, window.base[2] });
    try world.flush();
    try expectEndsOnTheMap(&world, &land);
}

test "terrain_window: the sun ends on the edge of a hole in a hillside, not in steps to and fro across it" {
    var land = try Land.init(.{ .cell = 0.25, .slope = 1.3 });
    defer land.deinit();
    var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{});
    defer world.deinit();
    const centre = [3]f32{ 0.37, 0.4, -0.21 };
    const radius: f32 = 5;
    _ = try world.edit(.{ .op = .dig, .center = centre, .radius = radius });
    try world.update(.{ 0, 1, 0 });
    try world.flush();
    const cell = world.cellSize(0);
    // On the hill and away from the wall under one side of the edge.
    const sun = [3]f32{ -0.7, 0.5, -0.5 };
    const steep: f32 = 1.3;
    const hill = [3]f32{ 0, 1 / @sqrt(1 + steep * steep), -steep / @sqrt(1 + steep * steep) };
    // Where the light of a triangle's side goes from lit to unlit: how far round the
    // hole, and how many cells from its edge (up on the hill's ground, down along the
    // wall).
    const Place = struct {
        round: f32,
        across: f32,

        fn before(_: void, first: @This(), second: @This()) bool {
            return if (first.round != second.round) first.round < second.round else first.across < second.across;
        }
    };
    var places: std.ArrayList(Place) = .empty;
    defer places.deinit(allocator);
    for (world.visibleChunks()) |key| {
        if (key.level != 0) continue;
        const mesh = world.chunkAt(key).?.drawn() orelse continue;
        const indices = mesh.surface();
        for (0..indices.len) |at| {
            const next = if (at % 3 == 2) at - 2 else at + 1;
            const from = mesh.vertices[indices[at]];
            const to = mesh.vertices[indices[next]];
            const lit = from.nx * sun[0] + from.ny * sun[1] + from.nz * sun[2];
            const lit_after = to.nx * sun[0] + to.ny * sun[1] + to.nz * sun[2];
            if ((lit > 0) == (lit_after > 0)) continue;
            const share = lit / (lit - lit_after);
            const point = [3]f32{ from.px + (to.px - from.px) * share, from.py + (to.py - from.py) * share, from.pz + (to.pz - from.pz) * share };
            const out = [3]f32{ point[0] - centre[0], point[1] - centre[1], point[2] - centre[2] };
            const away = @sqrt(out[0] * out[0] + out[1] * out[1] + out[2] * out[2]);
            // Where the wall is turned well away from the sun.
            if ((out[0] * sun[0] + out[1] * sun[1] + out[2] * sun[2]) / away < 0.4) continue;
            const over = (point[1] - land.window.heightAt(point[0], point[2])) * hill[1];
            const across = (away - radius + over) / cell;
            if (@abs(across) > 3) continue;
            // Round the hole as seen from straight off the hill.
            const climb = out[2] * hill[1] - out[1] * hill[2];
            try places.append(allocator, .{ .round = std.math.atan2(climb, out[0]) * radius, .across = across });
        }
    }
    std.mem.sort(Place, places.items, {}, Place.before);
    try expect(places.items.len > 100);
    // Each against the middle of what lies within two cells of it along the edge: the
    // line may bend slowly, as the wall turns, and may not step.
    var squares: f32 = 0;
    var most: f32 = 0;
    for (places.items) |place| {
        var sum: f32 = 0;
        var near: f32 = 0;
        for (places.items) |other| {
            if (@abs(other.round - place.round) > 2 * cell) continue;
            sum += other.across;
            near += 1;
        }
        const step = place.across - sum / near;
        squares += step * step;
        most = @max(most, @abs(step));
    }
    const stray = @sqrt(squares / @as(f32, @floatFromInt(places.items.len)));
    std.debug.print("the light's end steps {d:.3} cells to and fro along the edge, at most {d:.3} ({d} places)\n", .{ stray, most, places.items.len });
    try expect(stray < 0.1);
}

test "terrain_window: a window's chunks are the same on one, three and eight threads" {
    var digests: [3]u64 = undefined;
    var drawn: [3]u64 = undefined;
    for ([_]u8{ 1, 3, 8 }, &digests, &drawn) |threads, *digest, *joined| {
        var land = try Land.init(.{ .graph = caves });
        defer land.deinit();
        var world = try ChunkWorld.init(allocator, &land.graph, land.spec(), .{ .threads = threads });
        defer world.deinit();
        _ = try world.edit(.{ .op = .dig, .center = .{ 0, land.window.heightAt(0, 0), 0 }, .radius = 5 });
        try world.update(.{ 4, 3, 6 });
        try world.flush();
        digest.* = world.digest();
        var hasher = std.hash.Wyhash.init(0);
        for (world.visibleChunks()) |key| if (world.chunkAt(key).?.drawn()) |mesh| hasher.update(std.mem.asBytes(&mesh.digest()));
        joined.* = hasher.final();
    }
    try expectEqual(digests[0], digests[1]);
    try expectEqual(digests[0], digests[2]);
    try expectEqual(drawn[0], drawn[1]);
    try expectEqual(drawn[0], drawn[2]);
}
