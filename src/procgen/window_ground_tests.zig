//! The ground of a landscape where a volume is set into it (`window_ground.zig`): the
//! map's to the bit where nobody dug, the topmost solid thing where somebody did,
//! and what grew there gone with it, and nothing else.
const std = @import("std");
const chunk_world = @import("chunk_world.zig");
const edits_mod = @import("edits.zig");
const graph_mod = @import("graph.zig");
const registry_mod = @import("registry.zig");
const terrain_window = @import("terrain_window.zig");
const window_ground = @import("window_ground.zig");
const height_map = @import("../terrain/height_map.zig");
const landscape = @import("../terrain/landscape.zig");
const scatter = @import("../terrain/scatter.zig");
const components = @import("../components/mod.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const HeightMap = height_map.HeightMap;

const side: u32 = 257;
const scale = height_map.Scale{ .size = 256, .height = 70 };
/// The volume's middle on the terrain, and the two entities.
const middle = [2]f32{ 21.3, -30.7 };
const land: registry_mod.Entity = 7;
const cave: registry_mod.Entity = 9;

const rock = "{\"surface\":\"level\",\"nodes\":[{\"name\":\"level\",\"kind\":\"constant\",\"value\":0}]}";

const Fixture = struct {
    map: HeightMap,
    registry: registry_mod.Registry,

    fn init(self: *Fixture) !void {
        self.map = try HeightMap.init(allocator, side, try landscape.samples(allocator, side, .{}));
        errdefer self.map.deinit();
        self.registry = .init(allocator);
        errdefer self.registry.deinit();
        try self.set(cave, middle);
    }

    /// A volume of 60 metres set into the land about a place of the terrain.
    fn set(self: *Fixture, entity: registry_mod.Entity, at: [2]f32) !void {
        const half = scale.size / 2;
        const lift = self.map.heightAt(scale, at[0], at[1]).?;
        const window = try terrain_window.Window.create(allocator, &self.map, .{
            .opening = terrain_window.Opening.over(self.map.quads(), .{ at[0] + half, at[1] + half }, .{ 60, 60 }).?,
            .corner = .{ -half - at[0], -half - at[1] },
            .step = 1,
            .unit = scale.unit(),
            .lift = -lift,
            .height = 60,
            .resolution = 16,
            .cell = 0.5,
        });
        errdefer window.destroy();
        const spec = chunk_world.Spec{ .kind = .volume, .size = .{ 60, 60, 60 }, .max_height = 8, .window = window };
        const instance = try self.registry.create(entity, try graph_mod.Graph.parse(allocator, rock), spec, .{}, 1);
        instance.window = window;
        instance.terrain = land;
    }

    fn deinit(self: *Fixture) void {
        self.registry.deinit();
        self.map.deinit();
    }

    /// Digs or fills a ball `over` metres over the map's ground. Answers its middle
    /// on the terrain.
    fn change(self: *Fixture, op: edits_mod.Op, at: [2]f32, over: f32, radius: f32) ![3]f32 {
        const instance = self.registry.get(cave).?;
        const x = at[0] - middle[0];
        const z = at[1] - middle[1];
        _ = try instance.world.edit(.{ .op = op, .center = .{ x, instance.window.?.heightAt(x, z) + over, z }, .radius = radius });
        return .{ at[0], self.groundAt(at) + over, at[1] };
    }

    /// The map's ground at a place of the terrain.
    fn groundAt(self: *const Fixture, at: [2]f32) f32 {
        return self.map.heightAt(scale, at[0], at[1]).?;
    }

    /// The most level place with four metres of ground around it, of those within
    /// `reach` metres of `at`.
    fn levelNear(self: *const Fixture, at: [2]f32, reach: f32) [2]f32 {
        var best = at;
        var least = std.math.inf(f32);
        var row = -reach;
        while (row <= reach) : (row += 1) {
            var column = -reach;
            while (column <= reach) : (column += 1) {
                const place = [2]f32{ at[0] + column, at[1] + row };
                var most: f32 = 0;
                for (0..16) |turn| {
                    const angle = @as(f32, @floatFromInt(turn)) * std.math.tau / 16;
                    most = @max(most, @abs(self.groundAt(.{ place[0] + 4 * @cos(angle), place[1] + 4 * @sin(angle) }) - self.groundAt(place)));
                }
                if (most >= least) continue;
                least = most;
                best = place;
            }
        }
        return best;
    }

    /// The topmost ground at a place of the terrain, over the terrain's own zero.
    fn topAt(self: *const Fixture, x: f32, z: f32) ?window_ground.Top {
        const part = window_ground.partOf(scale, .{ x, z });
        const spot = window_ground.spotAt(&self.registry, land, part[0], part[1]) orelse return null;
        var top = window_ground.topAt(spot);
        top.height -= spot.instance.window.?.lift;
        return top;
    }
};

test "window_ground: nobody dug: the map's ground, and none of a volume's beside it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var random = std.Random.DefaultPrng.init(0x6E0);
    var inside: usize = 0;
    for (0..2000) |_| {
        const x = (random.random().float(f32) - 0.5) * 250;
        const z = (random.random().float(f32) - 0.5) * 250;
        const top = fixture.topAt(x, z) orelse {
            try expect(@abs(x - middle[0]) > 28 or @abs(z - middle[1]) > 28);
            continue;
        };
        try expect(@abs(x - middle[0]) < 48 and @abs(z - middle[1]) < 48);
        inside += 1;
        try expect(top.own);
        try expectApproxEqAbs(fixture.map.heightAt(scale, x, z).?, top.height, 1e-3);
        const normal = fixture.map.normalAt(scale, x, z).?;
        try expect(normal[0] * top.normal[0] + normal[1] * top.normal[1] + normal[2] * top.normal[2] > 0.98);
    }
    try expect(inside > 60);
    // No ground of another terrain's.
    try expectEqual(null, window_ground.spotAt(&fixture.registry, land + 1, 0.55, 0.4));
}

test "window_ground: the topmost ground: down in a pit, over a tunnel, on what was heaped" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pit = fixture.levelNear(.{ 8, -44 }, 8);
    const tunnel = fixture.levelNear(.{ 38, -12 }, 8);
    const mound = fixture.levelNear(.{ 36, -46 }, 8);
    const low = try fixture.change(.dig, pit, 0, 4);
    _ = try fixture.change(.dig, tunnel, -7, 3);
    _ = try fixture.change(.fill, mound, 0, 3);

    const bottom = fixture.topAt(pit[0], pit[1]).?;
    try expectApproxEqAbs(low[1] - 4, bottom.height, 0.01);
    try expect(!bottom.own and bottom.normal[1] > 0.99);
    // On the pit's side it looks at the pit's middle.
    const wall = fixture.topAt(pit[0] + 3, pit[1]).?;
    try expectApproxEqAbs(low[1] - @sqrt(16.0 - 9.0), wall.height, 0.01);
    try expect(!wall.own and wall.normal[0] < -0.7 and wall.normal[1] > 0.6);

    // A hollow seven metres down changes nothing over it.
    const roof = fixture.topAt(tunnel[0], tunnel[1]).?;
    try expect(roof.own);
    try expectApproxEqAbs(fixture.groundAt(tunnel), roof.height, 1e-3);

    const heap = fixture.topAt(mound[0], mound[1]).?;
    try expectApproxEqAbs(fixture.groundAt(mound) + 3, heap.height, 0.01);
    try expect(!heap.own and heap.normal[1] > 0.99);

    // A hollow that reaches up to the surface and no farther leaves nothing to
    // stand on there: the floor of the lower one.
    _ = try fixture.change(.dig, tunnel, -3, 3);
    const shaft = fixture.topAt(tunnel[0], tunnel[1]).?;
    try expect(!shaft.own);
    try expectApproxEqAbs(fixture.groundAt(tunnel) - 10, shaft.height, 0.01);

    // Everywhere the first solid thing from above, whatever is asked for it.
    const instance = fixture.registry.get(cave).?;
    var random = std.Random.DefaultPrng.init(0x6E1);
    for (0..400) |_| {
        const x = middle[0] + (random.random().float(f32) - 0.5) * 50;
        const z = middle[1] + (random.random().float(f32) - 0.5) * 50;
        const top = fixture.topAt(x, z).?;
        const height = top.height + instance.window.?.lift;
        const at = [2]f32{ x - middle[0], z - middle[1] };
        try expectApproxEqAbs(@as(f32, 0), instance.world.density(.{ at[0], height, at[1] }), 0.07);
        var over: f32 = 0.3;
        while (over < 12) : (over += 0.3) try expect(instance.world.density(.{ at[0], height + over, at[1] }) > 0);
    }
}

test "window_ground: a place is answered from the edits over it as from the whole log" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const world = &fixture.registry.get(cave).?.world;
    // A spiral of digs, some of them filled again.
    for (0..220) |index| {
        const count: f32 = @floatFromInt(index);
        const away = 2 + count * 0.1;
        const at = [2]f32{ middle[0] + away * @cos(count * 0.2), middle[1] + away * @sin(count * 0.2) };
        _ = try fixture.change(if (index % 6 == 5) .fill else .dig, at, -0.8, 1.6);
    }
    const count = world.edits.count();
    try expectEqual(count, world.edit_squares.count);
    var dug: usize = 0;
    var row: f32 = -31;
    while (row <= 31) : (row += 1.9) {
        var column: f32 = -31;
        while (column <= 31) : (column += 1.7) {
            const at = [2]f32{ middle[0] + column, middle[1] + row };
            const top = fixture.topAt(at[0], at[1]) orelse continue;
            dug += @intFromBool(!top.own);
            // Out of date, and nobody reads it.
            world.edit_squares.count = count + 1;
            defer world.edit_squares.count = count;
            try expectEqual(fixture.topAt(at[0], at[1]).?, top);
        }
    }
    try expect(dug > 40);
}

test "window_ground: what grew where it was dug goes, and nothing else" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const rule = components.ScatterRule{ .density = 1, .slope_max = 90 };
    const ground = scatter.Ground{ .map = &fixture.map, .scale = scale };
    const cell = [2]u32{ 4, 2 };
    var all: std.ArrayList(scatter.Placed) = .empty;
    defer all.deinit(allocator);
    try scatter.place(allocator, ground, &rule, null, 0, cell[0], cell[1], &all);
    try expect(all.items.len > 500);

    var kept: std.ArrayList(scatter.Placed) = .empty;
    defer kept.deinit(allocator);
    // Nobody dug: all of it, as it was.
    try kept.appendSlice(allocator, all.items);
    try window_ground.keepRooted(allocator, &fixture.registry, land, scale, &kept);
    try expectEqual(scatter.digest(all.items), scatter.digest(kept.items));

    const pit = try fixture.change(.dig, fixture.levelNear(.{ 9, -51 }, 4), 1, 4);
    const hollow = try fixture.change(.dig, fixture.levelNear(.{ 24, -42 }, 4), -8, 3);
    const mound = try fixture.change(.fill, .{ 25, -57 }, 0, 2);
    try window_ground.keepRooted(allocator, &fixture.registry, land, scale, &kept);
    var next: usize = 0;
    var gone: usize = 0;
    var over_hollow: usize = 0;
    for (all.items) |thing| {
        const stands = next < kept.items.len and std.meta.eql(kept.items[next], thing);
        if (stands) next += 1 else gone += 1;
        // Beside a hole and a heap it grows on, over a hollow as well.
        const off = [3]f32{ distance(thing.position, pit) - 4, distance(thing.position, mound) - 2, distance(thing.position, hollow) - 3 };
        const nearest = @min(off[0], @min(off[1], off[2]));
        errdefer std.debug.print("at {any}: {any} m from the pit, the mound and the hollow, {s}\n", .{ thing.position, off, if (stands) "stands" else "gone" });
        if (nearest < -0.1) try expect(!stands);
        if (nearest > 0.4) try expect(stands);
        if (stands and distance(thing.position, .{ hollow[0], thing.position[1], hollow[2] }) < 2) over_hollow += 1;
    }
    try expectEqual(kept.items.len, next);
    errdefer std.debug.print("{d} of {d} gone, {d} stand over the hollow\n", .{ gone, all.items.len, over_hollow });
    try expect(gone > 25);
    try expect(over_hollow > 6);

    // Another terrain's growth is not asked about.
    kept.clearRetainingCapacity();
    try kept.appendSlice(allocator, all.items);
    try window_ground.keepRooted(allocator, &fixture.registry, land + 1, scale, &kept);
    try expectEqual(all.items.len, kept.items.len);
}

fn distance(one: [3]f32, other: [3]f32) f32 {
    var sum: f32 = 0;
    for (one, other) |here, there| sum += (here - there) * (here - there);
    return @sqrt(sum);
}

test "window_ground: a world tells where it was changed since it was last looked at" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const world = &fixture.registry.get(cave).?.world;
    var held: [chunk_world.Changes.kept]edits_mod.Box = undefined;
    const start = world.changes.count;
    try expectEqual(@as(usize, 0), world.changes.since(start, &held).len);
    _ = try fixture.change(.dig, .{ 12, -48 }, 0, 2);
    _ = try fixture.change(.dig, .{ 32, -20 }, 0, 3);
    const both = world.changes.since(start, &held);
    try expectEqual(@as(usize, 2), both.len);
    try expect(both[0].min[0] < 12 - middle[0] - 2 and both[0].max[0] < 32 - middle[0] - 3);
    try expect(both[1].max[2] > -20 - middle[1] + 3);
    const seen = world.changes.count;
    // Taken back: that place again.
    _ = try world.truncateEdits(1);
    const back = world.changes.since(seen, &held);
    try expectEqual(@as(usize, 1), back.len);
    try expect(back[0].min[0] > 0);
    // The whole log anew, or more than is remembered: everywhere.
    try world.resetEdits(null);
    try expect(std.math.isInf(world.changes.since(world.changes.count - 1, &held)[0].max[1]));
    for (0..chunk_world.Changes.kept + 1) |index| _ = try fixture.change(.dig, .{ 12 + @as(f32, @floatFromInt(index % 8)), -48 }, 0, 0.5);
    const long = world.changes.since(seen, &held);
    try expectEqual(@as(usize, 1), long.len);
    try expect(std.math.isInf(long[0].min[0]));
}

test "window_ground: what a look had no memory to say, the next one says" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const volumes = [2]registry_mod.Entity{ cave, cave + 1 };
    try fixture.set(volumes[1], .{ -60, 40 });
    var failures: usize = 0;
    while (true) : (failures += 1) {
        errdefer std.debug.print("allocation {d} failed\n", .{failures});
        // The memory runs out one allocation later each time.
        var ran_out = false;
        var watch: window_ground.Watch = .{};
        defer watch.deinit(allocator);
        // Two volumes that it never saw.
        try expectEqual(@as(usize, 2), try squaresSaid(&fixture, &watch, failures, &ran_out));
        // Both of them dug.
        for (volumes) |volume| for (0..6) |index| {
            _ = try fixture.registry.get(volume).?.world.edit(.{ .op = .dig, .center = .{ @floatFromInt(index), 0, 0 }, .radius = 1 });
        };
        try expectEqual(@as(usize, 12), try squaresSaid(&fixture, &watch, failures, &ran_out));
        // One made again, the other gone.
        fixture.registry.get(volumes[0]).?.serial += 100;
        fixture.registry.get(volumes[1]).?.terrain = land + 1;
        defer fixture.registry.get(volumes[1]).?.terrain = land;
        try expectEqual(@as(usize, 3), try squaresSaid(&fixture, &watch, failures, &ran_out));
        var twice = false;
        try expectEqual(@as(usize, 0), try squaresSaid(&fixture, &watch, failures, &twice));
        if (!ran_out) break;
    }
    try expect(failures > 1);
}

/// How many squares the watch says, asked again when it had memory for no more than
/// `allocations` the first time.
fn squaresSaid(fixture: *Fixture, watch: *window_ground.Watch, allocations: usize, ran_out: *bool) !usize {
    var said: std.ArrayList(window_ground.Square) = .empty;
    defer said.deinit(allocator);
    var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = allocations });
    watch.follow(failing.allocator(), &fixture.registry, land, scale, &said) catch {
        ran_out.* = true;
        said.clearRetainingCapacity();
        try watch.follow(allocator, &fixture.registry, land, scale, &said);
    };
    return said.items.len;
}
