//! The ground cut out of a height map is the ground everything else stands on.
const std = @import("std");
const testing = std.testing;
const height_map_mod = @import("../terrain/height_map.zig");
const settings_mod = @import("settings.zig");
const shapes_mod = @import("shapes.zig");
const voxels = @import("voxels.zig");
const test_level = @import("test_level.zig");
const test_stage = @import("test_stage.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const Questions = @import("questions.zig").Questions;
const height_ground = @import("height_ground.zig");
const HeightGround = height_ground.HeightGround;

/// A level's own height map. One that is read again lies where the old one lay,
/// or `elsewhere`.
const Land = struct {
    map: height_map_mod.HeightMap,
    elsewhere: ?*const height_map_mod.HeightMap = null,
    id: u64 = 1,
    /// The square that a volume set into it is the ground of.
    opening: ?height_ground.Opening = null,

    fn flat(height: u16) !height_map_mod.HeightMap {
        const samples = try testing.allocator.alloc(u16, 17 * 17);
        @memset(samples, height);
        return .init(testing.allocator, 17, samples);
    }

    fn read(context: *anyopaque, _: test_stage.Entity) ?height_map_mod.Handle {
        const self: *const Land = @ptrCast(@alignCast(context));
        return .{ .map = self.elsewhere orelse &self.map, .id = self.id };
    }

    fn openingsOf(context: *anyopaque, _: test_stage.Entity, out: *[height_ground.most_openings]height_ground.Opening) []const height_ground.Opening {
        const self: *const Land = @ptrCast(@alignCast(context));
        out[0] = self.opening orelse return out[0..0];
        return out[0..1];
    }
};

test "navmesh height ground: where a volume is set into the map the map is no ground, and is again once it is gone" {
    var stage = try test_stage.Stage.init(1);
    defer stage.deinit();
    var land: Land = .{ .map = try Land.flat(0) };
    defer land.map.deinit();
    stage.reader = .{ .context = &land, .height_map = Land.read, .openings = Land.openingsOf };
    const world = &stage.fixture.world;
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{});
    var terrain: components.Terrain = .{ .size = 200, .height = 10 };
    terrain.setHeightmap("assets/land.r16");
    try world.setComponent(entity, components.Terrain, terrain);
    // 50 m from side to side about the middle.
    for ([_]?height_ground.Opening{ null, .{ .column = 6, .row = 6, .quads = 4 }, null }) |opening| {
        land.opening = opening;
        // The first question has the level looked at from here on.
        for (0..2) |_| {
            var ask: Questions = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
            _ = try ask.nearest(&.{}, .{ .point = .{ 0, 0, 0 } }, 2);
            try stage.run(1);
        }
        var ask: Questions = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
        for ([_][3]f32{ .{ 0, 0, 0 }, .{ 23, 0, -23 }, .{ 27, 0, 0 }, .{ 60, 0, 60 } }, [_]bool{ true, true, false, false }) |point, inside| {
            const found = try ask.nearest(&.{}, .{ .point = point }, 1);
            errdefer std.debug.print("at {any}, opened: {}\n", .{ point, opening != null });
            try testing.expectEqual(inside and opening != null, found == null);
        }
    }
}

test "navmesh height ground: right after a map was read again a question is answered from the new one" {
    for ([_]bool{ false, true }) |is_elsewhere| {
        errdefer std.debug.print("the new map lies elsewhere: {}\n", .{is_elsewhere});
        var next = try Land.flat(13107);
        defer next.deinit();
        var stage = try test_stage.Stage.init(1);
        defer stage.deinit();
        var land: Land = .{ .map = try Land.flat(0) };
        defer land.map.deinit();
        stage.reader = .{ .context = &land, .height_map = Land.read };
        const world = &stage.fixture.world;
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{});
        var terrain: components.Terrain = .{ .size = 200, .height = 10 };
        terrain.setHeightmap("assets/land.r16");
        try world.setComponent(entity, components.Terrain, terrain);
        var ask: Questions = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
        try testing.expectApproxEqAbs(@as(f32, 0), (try ask.nearest(&.{}, .{ .point = .{ 0, 0, 0 } }, 2)).?[1], 0.02);

        if (is_elsewhere) land.elsewhere = &next else std.mem.swap(height_map_mod.HeightMap, &land.map, &next);
        land.id += 1;
        // Ground nobody asked about yet, with no tick in between: the old map is gone.
        ask = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
        const found = try ask.nearest(&.{}, .{ .point = .{ 60, 1, 60 } }, 4) orelse return error.NoGround;
        try testing.expectApproxEqAbs(@as(f32, 2), found[1], 0.02);
        try stage.run(1);
        ask = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
        for ([_]f32{ 0, 60, -60 }) |along| {
            try testing.expectApproxEqAbs(@as(f32, 2), (try ask.nearest(&.{}, .{ .point = .{ along, 2, along } }, 2)).?[1], 0.02);
        }
    }
}

test "navmesh height ground: every cell is as high as the map says, turned and stretched" {
    const allocator = testing.allocator;
    var map = try test_level.hills(allocator, 129);
    defer map.deinit();
    const scale = height_map_mod.Scale.of(200, 12);
    const settings = settings_mod.Settings.of(.{}, 0);
    for ([_]f32{ 0, 30, 200 }) |degrees| {
        const placement = shapes_mod.Placement.of(.{ 5, -3, 11 }, test_level.aboutY(degrees), .{ 1.5, 0.5, 1.5 });
        const ground = HeightGround.init(&map, scale, placement);
        const shape = ground.shape();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for ([_][2]i32{ .{ 0, 0 }, .{ -4, 6 } }) |place| {
            var rasterizer = try voxels.Rasterizer.init(arena.allocator(), &settings, .of(&settings, place[0], place[1]));
            try shape.emit(arena.allocator(), &rasterizer);
            const field = try rasterizer.finish();
            const grid = &field.grid;
            const back = shapes_mod.Placement.of(.{ 0, 0, 0 }, test_level.aboutY(-degrees), .{ 1, 1, 1 });
            var z: u32 = 0;
            while (z < grid.side) : (z += 7) {
                var x: u32 = 0;
                while (x < grid.side) : (x += 7) {
                    const column = field.column(grid.columnAt(x, z));
                    try testing.expectEqual(@as(usize, 1), column.len);
                    const at = [3]f32{ grid.edgeX(x) + grid.cell * 0.5, 0, grid.edgeZ(z) + grid.cell * 0.5 };
                    const own = back.apply(.{ at[0] - 5, 0, at[2] - 11 });
                    const wanted = map.heightAt(scale, own[0] / 1.5, own[2] / 1.5).? * 0.5 - 3;
                    try testing.expectApproxEqAbs(wanted, column[0].top.floor, 0.01);
                }
            }
        }
    }
}

test "navmesh height ground: past the map's edge there is nothing" {
    const allocator = testing.allocator;
    var map = try test_level.hills(allocator, 33);
    defer map.deinit();
    const settings = settings_mod.Settings.of(.{}, 0);
    const ground = HeightGround.init(&map, .of(20, 4), .{});
    const shape = ground.shape();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var rasterizer = try voxels.Rasterizer.init(arena.allocator(), &settings, .of(&settings, 4, 0));
    try shape.emit(arena.allocator(), &rasterizer);
    const field = try rasterizer.finish();
    try testing.expectEqual(@as(usize, 0), field.solids.len);
    try testing.expectApproxEqAbs(@as(f32, 10), shape.bounds.max[0], 1e-3);
}
