//! Memory that runs out in the middle of a tick. The tick is cut short and the
//! game goes on, so whatever was half done then has to be whole again, or gone,
//! by the time there is memory for the rest.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const jobs = @import("../util/jobs.zig");
const steady_memory = @import("../util/steady_memory.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const chunk_world = @import("../procgen/chunk_world.zig");
const Graph = @import("../procgen/graph.zig").Graph;
const height_map_mod = @import("../terrain/height_map.zig");
const sources_mod = @import("sources.zig");
const questions = @import("questions.zig");
const system = @import("system.zig");
const test_level = @import("test_level.zig");
const test_stage = @import("test_stage.zig");

const Entity = sources_mod.Entity;
const Sources = sources_mod.Sources;
const World = sources_mod.World;
const Stage = test_stage.Stage;
const enough = std.math.maxInt(usize);

/// The files and the voxels of a level that has some of everything.
const Files = struct {
    const corners = [_][3]f32{ .{ -1, 0, -1 }, .{ -1, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 0, -1 }, .{ 0, 1, 0 } };
    const faces = [_]u32{ 0, 1, 2, 0, 2, 3, 0, 1, 4, 1, 2, 4, 2, 3, 4, 3, 0, 4 };

    voxels: *chunk_world.ChunkWorld,
    heights: *const height_map_mod.HeightMap,
    blocks: usize = 2,

    fn of(context: *anyopaque) *Files {
        return @ptrCast(@alignCast(context));
    }

    fn geometry(_: *anyopaque, _: []const u8) ?sources_mod.Geometry {
        return .{ .positions = &corners, .indices = &faces };
    }

    fn heightMap(context: *anyopaque, _: Entity) ?height_map_mod.Handle {
        return .{ .map = of(context).heights, .id = 7 };
    }

    fn voxelsOf(context: *anyopaque, _: Entity) ?*const chunk_world.ChunkWorld {
        return of(context).voxels;
    }

    fn tiles(context: *anyopaque, _: Entity, out: []sources_mod.Block) usize {
        out[0] = .{ .centre = .{ 3, 0, 0 }, .half = .{ 3, 0.5, 0.5 } };
        out[1] = .{ .centre = .{ 4.5, 1, 0 }, .half = .{ 0.5, 1, 0.5 } };
        return of(context).blocks;
    }
};

/// Every list of the sources holds those it should, once each.
fn expectWhole(sources: *const Sources) !void {
    var used: usize = 0;
    var hot: usize = 0;
    var voxels: usize = 0;
    for (sources.list.items, 0..) |*source, number| {
        const index: u32 = @intCast(number);
        if (!source.used) {
            try testing.expectEqual(1, std.mem.countScalar(u32, sources.free.items, index));
            continue;
        }
        used += 1;
        hot += @intFromBool(source.hot);
        voxels += @intFromBool(source.voxels != null);
        try testing.expectEqual(index, sources.numbers.get(@bitCast(source.key)));
        try testing.expectEqual(@intFromBool(source.hot), std.mem.countScalar(u32, sources.hot.items, index));
        try testing.expectEqual(@intFromBool(source.voxels != null), std.mem.countScalar(u32, sources.diggable.items, index));
    }
    try testing.expectEqual(used, sources.numbers.count());
    try testing.expectEqual(used + sources.free.items.len, sources.list.items.len);
    try testing.expectEqual(hot, sources.hot.items.len);
    try testing.expectEqual(voxels, sources.diggable.items.len);
    var bins = sources.bins.valueIterator();
    while (bins.next()) |bin| for (bin.items) |index| {
        try testing.expect(sources.list.items[index].taken);
        try testing.expectEqual(1, std.mem.countScalar(u32, bin.items, index));
    };
    for (sources.wide.items) |index| try testing.expect(sources.list.items[index].taken);
}

/// What the sources said and hold in the end.
const Told = struct {
    changes: std.AutoArrayHashMapUnmanaged([6]u32, void) = .empty,
    solids: std.ArrayList([6]u32) = .empty,

    fn deinit(self: *Told) void {
        self.changes.deinit(testing.allocator);
        self.solids.deinit(testing.allocator);
    }

    fn bitsOf(bounds: *const sources_mod.Bounds) [6]u32 {
        return @bitCast([2][3]f32{ bounds.min, bounds.max });
    }
};

fn stand(world: *World, entity: Entity, collider: components.Collider, motion: components.MotionType) !void {
    try world.setComponent(entity, components.Collider, collider);
    try world.setComponent(entity, components.RigidBody, .{ .motion = motion });
}

/// A level that has some of everything and is changed, while request number
/// `request` for memory is refused and all after it in that tick. Answers how
/// many there were.
fn playLevel(request: usize, told: *Told) !usize {
    const allocator = testing.allocator;
    var graph = try Graph.parse(allocator,
        \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 1}]}
    );
    defer graph.deinit();
    var voxels = try chunk_world.ChunkWorld.init(allocator, &graph, .{ .kind = .volume, .size = .{ 32, 16, 32 }, .seed = 3, .max_height = 1, .resolution = 4, .detail = 1 }, .{});
    defer voxels.deinit();
    var heights = try test_level.hills(allocator, 8);
    defer heights.deinit();
    var files: Files = .{ .voxels = &voxels, .heights = &heights };
    const reader: sources_mod.Reader = .{ .context = &files, .geometry = Files.geometry, .height_map = Files.heightMap, .voxels = Files.voxelsOf, .tiles = Files.tiles };
    var pool = try jobs.Pool.init(allocator, testing.io, 1);
    defer pool.deinit();
    var world: World = .init(allocator);
    defer world.deinit();

    var things: [9]Entity = undefined;
    for (&things, 0..) |*thing, number| {
        thing.* = try world.createEntity();
        try world.setComponent(thing.*, Transform, .{ .position = math.vec3(@floatFromInt(number * 5), 0, @floatFromInt(number % 3 * 7)) });
    }
    const wall, const crate, const table, const rock, const hills, const map, const cave, const cells, const mud = things;
    var model: components.Collider = .{ .shape = .mesh, .mesh_len = 16 };
    model.mesh[0..16].* = "assets/table.glb".*;
    try stand(&world, wall, .{ .size = math.vec3(9, 1, 0.2) }, .static);
    try stand(&world, crate, .{}, .dynamic);
    try stand(&world, table, model, .static);
    model.shape = .convex;
    try stand(&world, rock, model, .static);
    try world.setComponent(hills, components.Terrain, .{ .size = 18, .resolution = 4, .height = 1 });
    var terrain: components.Terrain = .{ .size = 16, .height = 1, .heightmap_len = 5 };
    terrain.heightmap[0..5].* = "h.png".*;
    try world.setComponent(map, components.Terrain, terrain);
    try world.setComponent(cave, components.TerrainVolume, .{});
    try world.setComponent(cells, components.Tilemap, .{ .solid = .filled });
    try world.setComponent(mud, components.NavArea, .{});

    var memory: testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = request });
    var sources: Sources = .init(memory.allocator(), memory.allocator());
    defer sources.deinit();
    for (0..260) |tick| {
        switch (tick) {
            3 => _ = try voxels.edit(.{ .op = .dig, .center = .{ 0, 1, 0 }, .radius = 2 }),
            6 => for ([_]Entity{ wall, crate, rock }) |thing| {
                world.getComponentMut(thing, Transform).?.position[2] -= 40;
            },
            9 => world.destroyEntity(table),
            12 => {
                files.blocks = 1;
                world.getComponentMut(cells, components.Tilemap).?.edit_revision += 1;
            },
            15 => _ = try voxels.edit(.{ .op = .dig, .center = .{ 3, 1, 2 }, .radius = 1.5 }),
            18 => for ([_]Entity{ hills, mud }) |thing| world.destroyEntity(thing),
            120 => for ([_]Entity{ map, crate }) |thing| world.destroyEntity(thing),
            123 => {
                const late = try world.createEntity();
                try world.setComponent(late, Transform, .{});
                try stand(&world, late, model, .static);
            },
            else => {},
        }
        const whole = sources.update(&world, &reader);
        // By the next tick there is memory again.
        if (memory.has_induced_failure) memory.fail_index = enough;
        try expectWhole(&sources);
        whole catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        for (sources.changes.items) |*change| try told.changes.put(allocator, Told.bitsOf(&change.bounds), {});
        sources.changes.clearRetainingCapacity();
        if (tick != 20) continue;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        sources.prepare(arena.allocator(), &pool, &.{sources.list.items[sources.diggable.items[0]].bounds}) catch |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const near = try sources.near(arena.allocator(), &.{ .min = @splat(-200), .max = @splat(200) }, 0xffff);
    for (near.shapes) |shape| try told.solids.append(allocator, Told.bitsOf(&shape.bounds));
    try testing.expectEqual(0, near.volumes.len);
    return if (memory.has_induced_failure) enough else memory.alloc_index;
}

test "navmesh memory: whatever the level is made of is taken in whole or not at all, and all of it once there is memory" {
    var right: Told = .{};
    defer right.deinit();
    const requests = try playLevel(enough, &right);
    try testing.expect(requests > 60);
    for (0..requests) |request| {
        errdefer std.debug.print("request {d} of {d}\n", .{ request, requests });
        var told: Told = .{};
        defer told.deinit();
        _ = try playLevel(request, &told);
        try testing.expectEqualSlices([6]u32, right.solids.items, told.solids.items);
        // No change of the ground goes untold.
        for (right.changes.keys()) |change| try testing.expect(told.changes.contains(change));
        try testing.expectEqual(right.changes.count(), told.changes.count());
    }
}

/// One tile of ground with pillars on it, and a wall across it that has a door
/// at its far end.
fn oneTile(stage: *Stage) !void {
    const world = &stage.fixture.world;
    try world.setComponent(try world.createEntity(), components.NavMesh, .{ .cell = 0.4 });
    _ = try stage.box(.{ 1, -1, 1 }, .{ 24, 0, 24 });
    _ = try stage.box(.{ 1, 0, 11.8 }, .{ 20, 3, 12.2 });
    _ = try stage.box(.{ 21.6, 0, 11.8 }, .{ 24, 3, 12.2 });
    for ([_]f32{ 8, 12, 16 }) |x| _ = try stage.box(.{ x, 0, 6 }, .{ x + 1, 3, 9 });
    const door = try stage.box(.{ 20, 0, 11.9 }, .{ 21.6, 2.4, 12.1 });
    try world.setComponent(door, components.Door, .{});
}

/// Somebody who has to look long for the way through that door, and somebody
/// who follows them, while request number `request` for memory is refused and
/// all after it in that tick. Answers how many there were.
fn walkThrough(request: usize, ground: *?u64) !usize {
    var memory: testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = request });
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.navigation.deinit();
    stage.navigation = .init(memory.allocator(), memory.allocator());
    stage.navigation.agents.near.patience = 1;
    try oneTile(&stage);
    var told = test_stage.sentTo(.{ 4, 0, 16 });
    told.speed = 20;
    told.acceleration = 200;
    const first = try stage.agent(.{ 4, 0, 10 }, told);
    told.target = first;
    const people = [_]Entity{ first, try stage.agent(.{ 6, 0, 10 }, told) };
    for (0..60 * 20) |_| {
        stage.tick() catch |err| try testing.expectEqual(error.OutOfMemory, err);
        if (memory.has_induced_failure and memory.fail_index != enough) {
            memory.fail_index = enough;
            // A script asks in that very tick, and has ground built.
            _ = try ask(&stage.navigation, &stage, false);
        }
        for (people) |person| {
            const walker = stage.navigation.agents.walkerOf(person) orelse break;
            if (walker.state != .arrived) break;
        } else break;
    } else {
        for (people) |person| {
            const walker = stage.navigation.agents.walkerOf(person) orelse continue;
            std.debug.print("{d} is {t} ({t}) at {any}, {d:.2} m left\n", .{ person, walker.state, walker.holdup, walker.place, walker.left });
        }
        return error.NeverArrived;
    }
    const own = stage.navigation.grounds.digest();
    try testing.expectEqual(ground.* orelse own, own);
    ground.* = own;
    try testing.expect(stage.navigation.agents.far.searcher.nodes.capacity > 0);
    return if (memory.has_induced_failure) enough else memory.alloc_index;
}

test "navmesh memory: whoever is on the way when it runs out goes on, and arrives" {
    var ground: ?u64 = null;
    const requests = try walkThrough(enough, &ground);
    try testing.expect(requests > 40);
    for (0..requests) |request| {
        errdefer std.debug.print("request {d} of {d}\n", .{ request, requests });
        _ = try walkThrough(request, &ground);
    }
}

test "navmesh memory: a question it ran out for is answered right when it is asked again" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    try oneTile(&stage);
    var metres: ?f32 = null;
    for ([_]bool{ false, true }) |looks_on| {
        var requests: usize = 0;
        while (true) : (requests += 1) {
            errdefer std.debug.print("request {d}, looks on {}\n", .{ requests, looks_on });
            var memory: testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = requests });
            var navigation: system.Navigation = .init(memory.allocator(), memory.allocator());
            defer navigation.deinit();
            const all = if (ask(&navigation, &stage, looks_on)) |known| known == metres orelse known else |err| fails: {
                try testing.expectEqual(error.OutOfMemory, err);
                break :fails false;
            };
            memory.fail_index = enough;
            const known = try ask(&navigation, &stage, looks_on);
            try testing.expectEqual(metres orelse known, known);
            metres = known;
            if (all) break;
        }
        try testing.expect(requests > 20);
    }
    try testing.expect(metres.? > 30);
}

/// Metres on foot from one side of the wall to the other.
fn ask(navigation: *system.Navigation, stage: *Stage, looks_on: bool) !f32 {
    const world = &stage.fixture.world;
    var one: questions.Questions = if (looks_on) try .ofOnlooker(navigation, world, &stage.reader, &stage.pool) else try .ofGame(navigation, world, &stage.reader, &stage.pool);
    var turns: [32]questions.Turn = undefined;
    const route = try one.route(&.{}, .{ .point = .{ 4, 0, 8 } }, .{ .point = .{ 4, 0, 16 } }, 1, &turns);
    try testing.expectEqual(questions.Outcome.found, route.outcome);
    return route.metres;
}
