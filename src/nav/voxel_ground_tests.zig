//! Voxel worlds as ground: the one bodies stand on wherever a camera is, a cave
//! under a hill, and a tunnel that opens a way and rebuilds only what it
//! touches.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const chunk_world = @import("../procgen/chunk_world.zig");
const graph_mod = @import("../procgen/graph.zig");
const jobs = @import("../util/jobs.zig");
const grounds_mod = @import("grounds.zig");
const sources_mod = @import("sources.zig");
const search = @import("search.zig");

const ChunkWorld = chunk_world.ChunkWorld;
const Graph = graph_mod.Graph;
const Entity = sources_mod.Entity;
const allocator = testing.allocator;

const flat_json =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3}]}
;

const cave_json =
    \\{"surface": "hills", "caves": "holes", "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3},
    \\  {"name": "holes", "kind": "caves", "frequency": 0.05, "threshold": 0.7, "max_depth": 18, "surface_fade": 1}
    \\]}
;

/// Flat ground of 64 x 64 m with its top at y = 0, a cell every 0.53 m.
const flat = chunk_world.Spec{ .kind = .volume, .size = .{ 64, 32, 64 }, .seed = 9, .max_height = 0, .resolution = 16, .detail = 3 };

/// A level that is one voxel world.
const Diggings = struct {
    graph: Graph,
    voxels: ChunkWorld,
    world: sources_mod.World,
    entity: Entity,
    sources: sources_mod.Sources,
    grounds: grounds_mod.Grounds,
    pool: jobs.Pool,
    now: u64 = 0,

    fn init(json: []const u8, spec: chunk_world.Spec, place: Transform, threads: u32) !*Diggings {
        const self = try allocator.create(Diggings);
        errdefer allocator.destroy(self);
        self.* = .{
            .graph = try .parse(allocator, json),
            .voxels = undefined,
            .world = .init(allocator),
            .entity = undefined,
            .sources = .init(allocator, allocator),
            .grounds = .init(allocator, allocator),
            .pool = try .init(allocator, testing.io, threads),
        };
        self.voxels = try .init(allocator, &self.graph, spec, .{});
        self.entity = try self.world.createEntity();
        try self.world.setComponent(self.entity, Transform, place);
        try self.world.setComponent(self.entity, components.TerrainVolume, .{});
        return self;
    }

    fn deinit(self: *Diggings) void {
        self.pool.deinit();
        self.grounds.deinit();
        self.sources.deinit();
        self.world.deinit();
        self.voxels.deinit();
        self.graph.deinit();
        allocator.destroy(self);
    }

    fn voxelsOf(context: *anyopaque, _: Entity) ?*const ChunkWorld {
        const self: *Diggings = @ptrCast(@alignCast(context));
        return &self.voxels;
    }

    fn tick(self: *Diggings, most: usize) !usize {
        self.now += 1;
        const reader: sources_mod.Reader = .{ .context = self, .voxels = voxelsOf };
        try self.sources.update(&self.world, &reader);
        try self.grounds.mark(self.sources.changes.items, self.now);
        self.sources.changes.clearRetainingCapacity();
        return self.grounds.build(&self.sources, &self.pool, self.now, most);
    }

    /// Build every tile within `reach` metres of the middle.
    fn cover(self: *Diggings, reach: f32) !u8 {
        const ground = try self.grounds.groundFor(.{}, 0xffff, .{}, 0);
        try self.grounds.wantRound(ground, .{ 0, 0, 0 }, reach, self.now);
        while (self.grounds.isDue(self.now + 1)) _ = try self.tick(8);
        return ground;
    }

    /// Metres on foot from one place to another, or null when there is no way.
    fn walk(self: *Diggings, ground: u8, from: [3]f32, to: [3]f32) !?f32 {
        var searcher = search.Searcher.init(allocator);
        defer searcher.deinit();
        const mesh = &self.grounds.at(ground).mesh;
        const filter: search.Filter = .{};
        const start = mesh.nearestOf(from, .{ 0.5, 0.6, 0.5 }, filter.areas()) orelse return error.NoGroundAtStart;
        const end = mesh.nearestOf(to, .{ 0.5, 0.6, 0.5 }, filter.areas()) orelse return error.NoGroundAtEnd;
        const route = try searcher.find(mesh, &filter, start, &.{ .spot = end }, .{});
        if (route.outcome != .found) return null;
        var turns: [128]search.Turn = undefined;
        const corners = search.straighten(mesh, route.legs, start.point, end.point, &turns);
        return search.lengthOf(mesh, start.point, corners);
    }
};

test "navmesh voxels: the ground is the same whatever a camera has the world draw, with its caves and what was dug" {
    const spec = chunk_world.Spec{ .kind = .volume, .size = .{ 64, 32, 64 }, .seed = 9, .max_height = 5, .resolution = 8, .detail = 3 };
    // Nobody looks, somebody stands in the middle of it, somebody is far off.
    var digests: [3]u64 = undefined;
    for ([_]?[3]f32{ null, .{ 0, 3, 0 }, .{ 900, 40, 0 } }, &digests) |camera, *digest| {
        const diggings = try Diggings.init(cave_json, spec, .{}, 1);
        defer diggings.deinit();
        const world = &diggings.voxels;
        if (camera) |eye| try world.update(eye);
        _ = try world.edit(.{ .op = .dig, .center = .{ 3, 1, -2 }, .radius = 4 });
        _ = try world.edit(.{ .op = .fill, .shape = .box, .center = .{ -6, 2, 5 }, .half_extents = .{ 4, 2, 4 } });
        _ = try world.edit(.{ .op = .smooth, .center = .{ -10, 3, 9 }, .radius = 2 });
        if (camera) |eye| {
            try world.update(eye);
            try world.flush();
        }
        const ground = try diggings.cover(12);
        digest.* = diggings.grounds.digest();
        // On top of what was filled in, and at the bottom of what was dug.
        const mesh = &diggings.grounds.at(ground).mesh;
        const top = mesh.nearestOf(.{ -6, 4, 5 }, .{ 0.5, 1, 0.5 }, 0xffff_ffff) orelse return error.NoGround;
        try testing.expect(top.point[1] > 3);
        const under = mesh.nearestOf(.{ 3, -2.5, -2 }, .{ 0.5, 1, 0.5 }, 0xffff_ffff) orelse return error.NoGround;
        try testing.expect(under.point[1] < -2);
    }
    try testing.expectEqual(digests[0], digests[1]);
    try testing.expectEqual(digests[0], digests[2]);
}

test "navmesh voxels: a tunnel dug through a wall of earth opens a way, and only its tiles are built again" {
    const diggings = try Diggings.init(flat_json, flat, .{}, 2);
    defer diggings.deinit();
    // A bank across the whole of the ground that a walk will be.
    _ = try diggings.voxels.edit(.{ .op = .fill, .shape = .box, .center = .{ 0, 3, 0 }, .half_extents = .{ 40, 3.5, 5 } });
    const ground = try diggings.cover(20);
    const from = [3]f32{ 0, 0, -12 };
    const to = [3]f32{ 0, 0, 12 };
    try testing.expectEqual(@as(?f32, null), try diggings.walk(ground, from, to));
    try testing.expectEqual(@as(usize, 0), try diggings.tick(8));

    const before = diggings.grounds.built;
    for (0..6) |index| {
        _ = try diggings.voxels.edit(.{ .op = .dig, .center = .{ 1, 1, -6 + @as(f32, @floatFromInt(index)) * 2.4 }, .radius = 1.8 });
        _ = try diggings.tick(8);
    }
    for (0..60) |_| _ = try diggings.tick(8);
    const way = try diggings.walk(ground, from, to) orelse return error.NoWay;
    // Straight through, and not over or round it.
    try testing.expect(way > 24 and way < 25.5);
    try testing.expectEqual(@as(usize, 36), diggings.grounds.stats().tiles);
    try testing.expect(diggings.grounds.built - before <= 8);

    // Taking the digs back closes it.
    _ = try diggings.voxels.truncateEdits(1);
    for (0..60) |_| _ = try diggings.tick(8);
    try testing.expectEqual(@as(?f32, null), try diggings.walk(ground, from, to));
}

/// The same for the same tiles, whenever each was built.
fn tilesOf(diggings: *Diggings, ground: u8) u64 {
    const mesh = &diggings.grounds.at(ground).mesh;
    var sum: u64 = 0;
    for (mesh.places.values()) |slot| sum +%= mesh.slots.items[slot].tile.digest();
    return sum;
}

test "navmesh voxels: ground whose dig a match took back is cut as if nobody had dug" {
    const diggings = try Diggings.init(flat_json, flat, .{}, 1);
    defer diggings.deinit();
    const ground = try diggings.cover(6);
    const before = tilesOf(diggings, ground);
    _ = try diggings.voxels.edit(.{ .op = .dig, .center = .{ 1, 0, 1 }, .radius = 2 });
    for (0..60) |_| _ = try diggings.tick(8);
    try testing.expect(before != tilesOf(diggings, ground));
    _ = try diggings.voxels.truncateEdits(0);
    const kept = diggings.sources.list.items[diggings.sources.diggable.items[0]].voxels.?;
    kept.goBack(&diggings.voxels, 0);
    // It tells of no change, for the tiles go back as well. Here they are built once more.
    try diggings.grounds.mark(&.{.{ .bounds = kept.bounds, .layer = sources_mod.Change.everywhere }}, diggings.now);
    for (0..60) |_| _ = try diggings.tick(8);
    try testing.expectEqual(before, tilesOf(diggings, ground));
}

test "navmesh voxels: land that was another one for a moment is what it was, also where ground was built meanwhile" {
    const hills = chunk_world.Spec{ .kind = .volume, .size = .{ 64, 32, 64 }, .seed = 9, .max_height = 4, .resolution = 16, .detail = 3 };
    var hashes: [2]u64 = undefined;
    for ([_]bool{ false, true }, &hashes) |is_made_anew, *hash| {
        const diggings = try Diggings.init(flat_json, hills, .{}, 1);
        defer diggings.deinit();
        _ = try diggings.cover(6);
        if (is_made_anew) {
            // The new one stands where the old one stood in memory.
            var next = hills;
            next.seed = 10;
            var other = try ChunkWorld.init(allocator, &diggings.graph, next, .{});
            defer other.deinit();
            std.mem.swap(ChunkWorld, &diggings.voxels, &other);
            _ = try diggings.cover(14);
            std.mem.swap(ChunkWorld, &diggings.voxels, &other);
        }
        const ground = try diggings.cover(14);
        for (0..60) |_| _ = try diggings.tick(8);
        hash.* = tilesOf(diggings, ground);
    }
    try testing.expectEqual(hashes[0], hashes[1]);
}

test "navmesh voxels: hills with caves under them, the same on any number of threads" {
    var hashes: [3]u64 = undefined;
    const spec = chunk_world.Spec{ .kind = .volume, .size = .{ 64, 40, 64 }, .seed = 4, .max_height = 5, .resolution = 16, .detail = 3 };
    for ([_]u32{ 1, 3, 8 }, &hashes) |threads, *hash| {
        var place: Transform = .{ .position = math.vec3(3, 2, -1) };
        place.rotation = math.vec4(0, 0.382683, 0, 0.92388);
        const diggings = try Diggings.init(cave_json, spec, place, threads);
        defer diggings.deinit();
        const ground = try diggings.cover(10);
        hash.* = diggings.grounds.digest();
        if (threads != 1) continue;
        // Ground over ground: somewhere there is a floor well below the hill's own.
        const mesh = &diggings.grounds.at(ground).mesh;
        var deep: usize = 0;
        for (0..40) |index| {
            const x = @as(f32, @floatFromInt(index % 8)) * 2.4 - 8;
            const z = @as(f32, @floatFromInt(index / 8)) * 3.6 - 8;
            const top = mesh.nearestOf(.{ x, 9, z }, .{ 0.3, 12, 0.3 }, 0xffff_ffff) orelse continue;
            const under = mesh.nearestOf(.{ x, top.point[1] - 6, z }, .{ 0.3, 3.5, 0.3 }, 0xffff_ffff) orelse continue;
            if (top.point[1] - under.point[1] > 2) deep += 1;
        }
        try testing.expect(deep > 0);
    }
    try testing.expectEqual(hashes[0], hashes[1]);
    try testing.expectEqual(hashes[0], hashes[2]);
}
