//! The trunks and the rocks on a height map are in the way as the bodies they are.
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const growth = @import("../physics/growth.zig");
const height_map_mod = @import("../terrain/height_map.zig");
const scatter = @import("../terrain/scatter.zig");
const planet = @import("../procgen/planet.zig");
const Transform = @import("../math/transform.zig").Transform;
const Questions = @import("questions.zig").Questions;
const HeightGround = @import("height_ground.zig").HeightGround;
const Growth = @import("growth_ground.zig").Growth;
const settings_mod = @import("settings.zig");
const shapes_mod = @import("shapes.zig");
const voxels = @import("voxels.zig");
const test_level = @import("test_level.zig");
const test_stage = @import("test_stage.zig");

const allocator = testing.allocator;
const ScatterRule = components.ScatterRule;
const Placement = shapes_mod.Placement;

/// Level land of 100 m a side, and what grows on it.
const Wood = struct {
    map: height_map_mod.HeightMap,
    scale: height_map_mod.Scale = .of(100, 10),
    rules: [2]ScatterRule,
    count: usize = 1,
    signature: u64 = 1,
    volumes: planet.Registry,

    fn init(rules: []const ScatterRule) !Wood {
        const samples = try allocator.alloc(u16, 17 * 17);
        @memset(samples, 0);
        var self: Wood = .{ .map = try .init(allocator, 17, samples), .rules = @splat(.{}), .count = rules.len, .volumes = .init(allocator) };
        @memcpy(self.rules[0..rules.len], rules);
        return self;
    }

    fn deinit(self: *Wood) void {
        self.volumes.deinit();
        self.map.deinit();
    }

    fn grown(self: *const Wood, entity: test_stage.Entity, stretch: [3]f32) Growth {
        var result: Growth = .{
            .entity = entity,
            .ground = .{ .map = &self.map, .scale = self.scale },
            .rules = self.rules[0..self.count],
            .kinds = @splat(null),
            .stretch = stretch,
            .signature = self.signature,
            .volumes = &self.volumes,
        };
        for (result.rules, result.kinds[0..self.count]) |*rule, *kind| kind.* = .of(rule);
        return result;
    }

    fn read(context: *anyopaque, _: test_stage.Entity) ?height_map_mod.Handle {
        const self: *const Wood = @ptrCast(@alignCast(context));
        return .{ .map = &self.map, .id = 1 };
    }

    fn growthOf(context: *anyopaque, entity: test_stage.Entity) ?Growth {
        const self: *const Wood = @ptrCast(@alignCast(context));
        const all = self.grown(entity, .{ 1, 1, 1 });
        return for (all.kinds) |kind| {
            if (kind != null) break all;
        } else null;
    }

    /// Everything solid there is, square by square as physics finds it.
    fn things(self: *const Wood, stretch: [3]f32) ![]growth.Thing {
        const all = self.grown(0, stretch);
        var found: std.ArrayList(growth.Thing) = .empty;
        errdefer found.deinit(allocator);
        var placed: std.ArrayList(scatter.Placed) = .empty;
        defer placed.deinit(allocator);
        for (all.rules, 0..) |*rule, index| {
            const kind = all.kinds[index] orelse continue;
            placed.clearRetainingCapacity();
            const across = scatter.cellsAcross(self.scale);
            for (0..across) |row| for (0..across) |column| {
                try scatter.place(allocator, all.ground, rule, null, @intCast(index), @intCast(column), @intCast(row), &placed);
            };
            var bounds: growth.Bounds = .{};
            for (placed.items) |*place| if (kind.thingAt(place, stretch, .{ 0, 0, 0 }, &bounds)) |thing| try found.append(allocator, thing);
        }
        return found.toOwnedSlice(allocator);
    }

    /// The land as part of a level.
    fn lieIn(self: *Wood, stage: *test_stage.Stage) !void {
        stage.reader = .{ .context = self, .height_map = read, .growth = growthOf };
        const world = &stage.fixture.world;
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, .{});
        var terrain: components.Terrain = .{ .size = self.scale.size, .height = self.scale.height };
        terrain.setHeightmap("assets/land.r16");
        try world.setComponent(entity, components.Terrain, terrain);
    }
};

/// Trunks 1.4 m across, seven or eight steps apart.
fn trees() ScatterRule {
    return .{ .density = 0.03, .spacing = 5, .scale = .{ 3, 8, 3, 0 }, .scale_jitter = 0.2, .solid = .trunk, .trunk_width = 1.4 };
}

/// How far a point is from the nearest middle of a thing, less half its width.
fn roomAt(things: []const growth.Thing, place: [3]f32) f32 {
    var least = std.math.inf(f32);
    for (things) |*thing| {
        const dx = thing.position[0] - place[0];
        const dz = thing.position[2] - place[2];
        least = @min(least, @sqrt(dx * dx + dz * dz) - thing.scale[0] * 0.5);
    }
    return least;
}

/// The place nearest to one with two metres of room.
fn clearing(things: []const growth.Thing, near: [3]f32) [3]f32 {
    var place = near;
    while (roomAt(things, place) < 2) place[2] += 0.5;
    return place;
}

test "navmesh growth: a tile is solid where a trunk or a rock is and nowhere else, on land that is turned and stretched too" {
    const settings = settings_mod.Settings.of(.{}, 0);
    for ([_][]const u8{ "cone", "cube", "sphere", "cylinder", "cone", "torus", "sphere" }, 0..) |mesh, number| {
        // With no spacing they stand anywhere in their squares: some reach over from beside a tile.
        var rule: ScatterRule = .{ .density = 0.03, .scale = .{ 1.6, 2, 2.2, 0 }, .solid = if (number == 0) .trunk else .whole, .trunk_width = 1.2 };
        // The last ones are big enough to be made of their triangles, and need more room.
        if (number == 6) {
            rule.scale = .{ 4, 4, 5, 0 };
            rule.density = 0.01;
        }
        rule.setMesh(mesh);
        var wood = try Wood.init(&.{rule});
        defer wood.deinit();
        for ([_]f32{ 0, 30 }, [_][3]f32{ .{ 1, 1, 1 }, .{ 1.5, 0.7, 1.5 } }) |degrees, stretch| {
            errdefer std.debug.print("a {s} (number {d}), turned by {d} degrees\n", .{ mesh, number, degrees });
            const placement = Placement.of(.{ 5, -3, 11 }, test_level.aboutY(degrees), stretch);
            const stands = Placement.of(.{ 5, -3, 11 }, test_level.aboutY(degrees), .{ 1, 1, 1 });
            const things = try wood.things(stretch);
            defer allocator.free(things);
            var ground = HeightGround.init(&wood.map, wood.scale, placement);
            ground.grow(wood.grown(0, stretch));
            const shape = ground.shape();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var inside: usize = 0;
            var outside: usize = 0;
            var over: usize = 0;
            for ([_][2]i32{ .{ 0, 0 }, .{ -1, 1 }, .{ 1, 0 }, .{ 2, 2 }, .{ -2, -1 }, .{ 0, 3 } }) |tile| {
                var rasterizer = try voxels.Rasterizer.init(arena.allocator(), &settings, .of(&settings, tile[0], tile[1]));
                try shape.emit(arena.allocator(), &rasterizer);
                const field = try rasterizer.finish();
                const grid = &field.grid;
                const limits = grid.bounds();
                var close: std.ArrayList(*const growth.Thing) = .empty;
                for (things) |*thing| {
                    const middle = stands.apply(thing.position);
                    const reach = @max(thing.scale[0], thing.scale[2]);
                    if (middle[0] < limits[0] - reach or middle[0] > limits[2] + reach or middle[2] < limits[1] - reach or middle[2] > limits[3] + reach) continue;
                    try close.append(arena.allocator(), thing);
                    const is_beside = middle[0] < limits[0] or middle[0] > limits[2] or middle[2] < limits[1] or middle[2] > limits[3];
                    over += @intFromBool(is_beside);
                }
                for (0..grid.side) |z| for (0..grid.side) |x| {
                    const column = field.column(grid.columnAt(@intCast(x), @intCast(z)));
                    const at = [2]f32{ grid.edgeX(@intCast(x)) + grid.cell * 0.5, grid.edgeZ(@intCast(z)) + grid.cell * 0.5 };
                    var near = false;
                    for (close.items) |thing| {
                        const middle = stands.apply(thing.position);
                        const away = [2]f32{ at[0] - middle[0], at[1] - middle[2] };
                        const far = @sqrt(away[0] * away[0] + away[1] * away[1]);
                        near = near or far < @max(thing.scale[0], thing.scale[2]) * 0.75 + grid.cell;
                        // As parts of its size along its own axes, half way up.
                        const axes = shapes_mod.rotationAxes(thing.rotation);
                        var part: [2]f32 = undefined;
                        for (&part, [_]usize{ 0, 2 }) |*lane, axis| {
                            const turned = (Placement{ .axes = stands.axes }).apply(axes[axis]);
                            lane.* = (away[0] * turned[0] + away[1] * turned[2]) / thing.scale[axis];
                        }
                        const round = @sqrt(part[0] * part[0] + part[1] * part[1]);
                        const is_in = switch (thing.form) {
                            .box, .sheet => @max(@abs(part[0]), @abs(part[1])) < 0.45,
                            .cone => round < 0.22,
                            .ring => round > 0.4 and round < 0.6,
                            else => round < 0.45,
                        };
                        if (!is_in) continue;
                        inside += 1;
                        for (column) |*solid| {
                            if (solid.min < middle[1] and solid.max > middle[1]) {
                                // Up on a trunk nobody stands.
                                if (number == 0) try testing.expectEqual(0, solid.top.area);
                                break;
                            }
                        } else {
                            std.debug.print("nothing at {d:.2} {d:.2} {d:.2}\n", .{ at[0], middle[1], at[1] });
                            return error.NotSolid;
                        }
                    }
                    if (near) continue;
                    outside += 1;
                    try testing.expectEqual(1, column.len);
                    try testing.expectApproxEqAbs(@as(f32, -3), column[0].top.floor, 0.01);
                };
            }
            errdefer std.debug.print("{d} places in a thing, {d} clear of all, {d} from beside a tile\n", .{ inside, outside, over });
            try testing.expect(inside > 100 and outside > 1000 and over > 2);
        }
    }
}

test "navmesh growth: who walks through a wood without a body goes round every trunk" {
    var wood = try Wood.init(&.{trees()});
    defer wood.deinit();
    const things = try wood.things(.{ 1, 1, 1 });
    defer allocator.free(things);
    const start = clearing(things, .{ -40, 0, -6 });
    const end = clearing(things, .{ 40, 0, 4 });
    for ([_]bool{ true, false }) |is_solid| {
        var stage = try test_stage.Stage.init(2);
        defer stage.deinit();
        try wood.lieIn(&stage);
        // As if nothing of it stopped anybody: the way across is no other then.
        if (!is_solid) stage.reader.growth = null;
        const person = try stage.agent(start, test_stage.sentTo(end));
        var least = std.math.inf(f32);
        var walked: f32 = 0;
        var before = start;
        for (0..60 * 60) |_| {
            try stage.tick();
            const place = stage.at(person);
            walked += @sqrt((place[0] - before[0]) * (place[0] - before[0]) + (place[2] - before[2]) * (place[2] - before[2]));
            before = place;
            least = @min(least, roomAt(things, place));
            if (stage.walker(person).state == .arrived) break;
        } else return error.NeverArrived;
        errdefer std.debug.print("solid: {}, {d:.2} m from a trunk's side at the least, {d:.1} m on the way\n", .{ is_solid, least, walked });
        if (is_solid) try testing.expect(least > stage.walker(person).radius - 0.1) else try testing.expect(least < 0);
        try testing.expect(walked < 90);
    }
}

test "navmesh growth: right after a wood was felled a question is answered over the ground there is, also where nobody asked before" {
    var wood = try Wood.init(&.{trees()});
    defer wood.deinit();
    const things = try wood.things(.{ 1, 1, 1 });
    defer allocator.free(things);
    var stage = try test_stage.Stage.init(1);
    defer stage.deinit();
    try wood.lieIn(&stage);
    const world = &stage.fixture.world;
    var ask: Questions = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
    try testing.expect(try ask.nearest(&.{}, .{ .point = clearing(things, .{ -30, 0, -30 }) }, 1) != null);
    try stage.run(1);
    const foot = for (things) |*thing| {
        if (thing.position[0] > 20 and thing.position[2] > 20) break [3]f32{ thing.position[0], 0, thing.position[2] };
    } else return error.NoTree;
    wood.rules[0].solid = .none;
    wood.signature = 2;
    ask = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
    try testing.expect(try ask.nearest(&.{}, .{ .point = foot }, 0.5) != null);
}

test "navmesh growth: a rule that changes makes other ground, as soon as it has been quiet for a moment" {
    var wood = try Wood.init(&.{trees()});
    defer wood.deinit();
    const things = try wood.things(.{ 1, 1, 1 });
    defer allocator.free(things);
    var stage = try test_stage.Stage.init(1);
    defer stage.deinit();
    try wood.lieIn(&stage);
    const world = &stage.fixture.world;
    const foot = [3]f32{ things[0].position[0], 0, things[0].position[2] };
    for ([_]components.terrain_scatter_mod.ScatterSolid{ .trunk, .none, .trunk }, 1..) |solid, signature| {
        wood.rules[0].solid = solid;
        wood.signature = signature;
        // The first question has the level looked at from here on.
        if (signature == 1) _ = try Questions.ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
        try stage.run(1);
        var ask: Questions = try .ofGame(&stage.navigation, world, &stage.reader, &stage.pool);
        const found = try ask.nearest(&.{}, .{ .point = foot }, 0.5);
        try testing.expectEqual(solid == .none, found != null);
    }
}
