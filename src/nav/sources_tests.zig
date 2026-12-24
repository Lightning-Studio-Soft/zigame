//! The level as the mesh sees it: what counts, where it stands, and what
//! happens when it moves.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const settings_mod = @import("settings.zig");
const builder = @import("builder.zig");
const sources_mod = @import("sources.zig");
const areas_mod = @import("areas.zig");

const Sources = sources_mod.Sources;
const World = sources_mod.World;
const Entity = sources_mod.Entity;
const Bounds = sources_mod.Bounds;
const nobody = @import("../ecs/world.zig").null_entity;

const everything: Bounds = .{ .min = .{ -400, -1e6, -400 }, .max = .{ 400, 1e6, 400 } };

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    world: World,
    sources: Sources,
    reader: sources_mod.Reader = .{},

    fn init() Fixture {
        return .{
            .arena = .init(testing.allocator),
            .world = .init(testing.allocator),
            .sources = .init(testing.allocator, testing.allocator),
        };
    }

    fn deinit(self: *Fixture) void {
        self.sources.deinit();
        self.world.deinit();
        self.arena.deinit();
    }

    fn add(self: *Fixture, at: Transform, collider: components.Collider, motion: ?components.MotionType) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, at);
        try self.world.setComponent(entity, components.Collider, collider);
        if (motion) |kind| try self.world.setComponent(entity, components.RigidBody, .{ .motion = kind });
        return entity;
    }

    fn update(self: *Fixture, ticks: usize) !void {
        for (0..ticks) |_| try self.sources.update(&self.world, &self.reader);
    }

    fn near(self: *Fixture, bounds: Bounds) !sources_mod.Near {
        return self.sources.near(self.arena.allocator(), &bounds, 0xffff);
    }

    fn move(self: *Fixture, entity: Entity, to: math.Vec) void {
        self.world.getComponentMut(entity, Transform).?.position = to;
    }

    fn tileHash(self: *Fixture, x: i32, z: i32) !u64 {
        const settings = settings_mod.Settings.of(.{}, 0);
        const bounds = builder.boundsOf(&settings, x, z);
        const found = try self.near(bounds);
        const tile = try builder.build(self.arena.allocator(), &settings, found.shapes, found.volumes, x, z, null);
        var hasher = std.hash.Wyhash.init(0);
        tile.hash(&hasher);
        return hasher.final();
    }
};

fn placed(x: f32, y: f32, z: f32) Transform {
    return .{ .position = math.vec3(x, y, z) };
}

fn quarterTurn(place: Transform) Transform {
    var turned = place;
    turned.rotation = math.vec4(0, @sqrt(0.5), 0, @sqrt(0.5));
    return turned;
}

fn expectBounds(min: [3]f32, max: [3]f32, bounds: Bounds, tolerance: f32) !void {
    for (min, max, bounds.min, bounds.max) |low, high, is_low, is_high| {
        try testing.expectApproxEqAbs(low, is_low, tolerance);
        try testing.expectApproxEqAbs(high, is_high, tolerance);
    }
}

test "navmesh sources: a collider's shape is where physics has it" {
    const Case = struct { place: Transform, collider: components.Collider, min: [3]f32, max: [3]f32, tolerance: f32 = 1e-3 };
    var stretched = placed(3, 1, 4);
    stretched.scale = math.vec3(2, 3, 1);
    const cases = [_]Case{
        .{ .place = quarterTurn(placed(3, 1, 4)), .collider = .{ .size = math.vec3(1, 0.5, 2) }, .min = .{ 1, 0.5, 3 }, .max = .{ 5, 1.5, 5 } },
        // The model's size is not the collider's, unless it says so.
        .{ .place = stretched, .collider = .{}, .min = .{ 2.5, 0.5, 3.5 }, .max = .{ 3.5, 1.5, 4.5 } },
        .{ .place = stretched, .collider = .{ .scaled = true }, .min = .{ 2, -0.5, 3.5 }, .max = .{ 4, 2.5, 4.5 } },
        // An offset turns with the body and is not stretched with the shape.
        .{ .place = quarterTurn(stretched), .collider = .{ .scaled = true, .offset = math.vec3(1, 0, 0) }, .min = .{ 2.5, -0.5, 2 }, .max = .{ 3.5, 2.5, 4 } },
        .{ .place = placed(0, 2, 0), .collider = .{ .shape = .plane }, .min = .{ -500, 1, -500 }, .max = .{ 500, 2, 500 } },
        .{ .place = placed(1, 1, 1), .collider = .{ .shape = .sphere, .radius = 0.5 }, .min = .{ 0.5, 0.5, 0.5 }, .max = .{ 1.5, 1.5, 1.5 }, .tolerance = 0.02 },
        .{ .place = placed(1, 1, 1), .collider = .{ .shape = .capsule, .radius = 0.5, .height = 2 }, .min = .{ 0.5, 0, 0.5 }, .max = .{ 1.5, 2, 1.5 }, .tolerance = 0.02 },
        // A mesh whose file is not there is its box, as it is for physics.
        .{ .place = placed(0, 0, 0), .collider = .{ .shape = .mesh }, .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var fixture = Fixture.init();
        defer fixture.deinit();
        _ = try fixture.add(case.place, case.collider, .static);
        try fixture.update(1);
        const found = try fixture.near(everything);
        try testing.expectEqual(@as(usize, 1), found.shapes.len);
        try expectBounds(case.min, case.max, found.shapes[0].bounds, case.tolerance);
    }
}

test "navmesh sources: what walks, rides, triggers or is switched off is no ground" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    _ = try fixture.add(placed(0, 0, 0), .{ .enabled = false }, .static);
    const trigger = try fixture.add(placed(0, 0, 0), .{}, .static);
    world.getComponentMut(trigger, components.RigidBody).?.is_trigger = true;
    const walker = try fixture.add(placed(0, 0, 0), .{}, null);
    try world.setComponent(walker, components.CharacterBody, .{});
    const sword = try fixture.add(placed(1, 0, 0), .{}, .kinematic);
    try world.setParent(sword, walker);
    const guard = try fixture.add(placed(0, 0, 0), .{}, .kinematic);
    try world.setComponent(guard, components.NavAgent, .{});
    const lift = try fixture.add(placed(0, 0, 0), .{}, .kinematic);
    try world.setComponent(lift, components.Mover, .{});
    const pebble = try fixture.add(placed(0, 0, 0), .{ .size = math.vec3(0.05, 0.05, 0.05) }, .dynamic);
    _ = pebble;
    // Physics has no body for it, so everybody goes through it.
    _ = try fixture.add(placed(0, 0, 0), .{}, null);
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 0), fixture.sources.count());

    // A turret that only turns is in the way, and so is a crate, and a rock: it
    // is as big as its model, whatever the size of a box would be.
    const turret = try fixture.add(placed(0, 0, 0), .{}, .kinematic);
    try world.setComponent(turret, components.Mover, .{ .mode = .look_at });
    _ = try fixture.add(placed(0, 0, 0), .{}, .dynamic);
    _ = try fixture.add(placed(0, 0, 0), .{ .shape = .convex, .size = math.vec3(0.05, 0.05, 0.05) }, .dynamic);
    fixture.sources.reset();
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 3), fixture.sources.count());
}

test "navmesh sources: a pushed crate is gone while it slides and ground where it comes to rest" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.add(placed(0, 0.5, 0), .{}, .dynamic);
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
    try testing.expectEqual(@as(usize, 0), fixture.sources.changes.items.len);
    // A nudge below half a centimetre is no move.
    fixture.move(crate, math.vec3(0.004, 0.5, 0));
    try fixture.update(60);
    try testing.expectEqual(@as(usize, 0), fixture.sources.changes.items.len);

    // 2 m/s for two seconds.
    for (1..121) |tick| {
        fixture.move(crate, math.vec3(@as(f32, @floatFromInt(tick)) / 30.0, 0.5, 0));
        try fixture.update(1);
        if (tick == 80) try testing.expectEqual(@as(usize, 0), fixture.sources.count());
    }
    try testing.expectEqual(@as(usize, 1), fixture.sources.changes.items.len);
    try expectBounds(.{ -0.5, 0, -0.5 }, .{ 0.5, 1, 0.5 }, fixture.sources.changes.items[0].bounds, 1e-3);
    // It takes about half a second at rest.
    try fixture.update(20);
    try testing.expectEqual(@as(usize, 0), fixture.sources.count());
    try fixture.update(20);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
    const found = try fixture.near(everything);
    try expectBounds(.{ 3.5, 0, -0.5 }, .{ 4.5, 1, 0.5 }, found.shapes[0].bounds, 1e-3);
    try testing.expectEqual(@as(usize, 2), fixture.sources.changes.items.len);
}

test "navmesh sources: a door is out of the way when it vanishes, and moves over when it slides" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const wall = try fixture.add(placed(0, 1, 0), .{}, .static);
    const door = try fixture.add(placed(2, 1, 0), .{}, .static);
    try fixture.update(1);
    fixture.world.getComponentMut(wall, components.Collider).?.enabled = false;
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
    try testing.expectEqual(@as(usize, 1), fixture.sources.changes.items.len);
    fixture.world.getComponentMut(wall, components.Collider).?.enabled = true;
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 2), fixture.sources.count());

    fixture.sources.changes.clearRetainingCapacity();
    for (1..31) |tick| {
        fixture.move(door, math.vec3(2, 1 + @as(f32, @floatFromInt(tick)) / 10.0, 0));
        try fixture.update(1);
    }
    // Half a second on the move is too short to be worth two builds.
    try testing.expectEqual(@as(usize, 0), fixture.sources.changes.items.len);
    try fixture.update(20);
    try testing.expectEqual(@as(usize, 2), fixture.sources.changes.items.len);
    const found = try fixture.near(.{ .min = .{ 1, 3.4, -1 }, .max = .{ 3, 5, 1 } });
    try testing.expectEqual(@as(usize, 1), found.shapes.len);

    // Gone from the level is gone from the ground.
    _ = fixture.world.destroyEntity(door);
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
}

test "navmesh sources: the ground is the same whatever order the level was made in" {
    const places = [_][3]f32{ .{ 1, 0.5, 1 }, .{ 1.5, 0.75, 1.2 }, .{ 4, 0.2, 3 }, .{ 4.4, 0.35, 3.1 }, .{ 6, 1.5, 6 } };
    var hashes: [2]u64 = undefined;
    for (&hashes, 0..) |*hash, turn| {
        var fixture = Fixture.init();
        defer fixture.deinit();
        if (turn == 0) _ = try fixture.add(placed(0, 0, 0), .{ .shape = .plane }, .static);
        for (0..places.len) |number| {
            const place = places[if (turn == 0) number else places.len - 1 - number];
            _ = try fixture.add(quarterTurn(placed(place[0], place[1], place[2])), .{ .size = math.vec3(0.7, place[1], 0.4) }, .static);
        }
        if (turn == 1) _ = try fixture.add(placed(0, 0, 0), .{ .shape = .plane }, .static);
        try fixture.update(1);
        hash.* = try fixture.tileHash(0, 0);
    }
    try testing.expectEqual(hashes[0], hashes[1]);
}

test "navmesh sources: moving the origin moves nothing" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    var walls: [40]Entity = undefined;
    for (&walls, 0..) |*wall, number| wall.* = try fixture.add(quarterTurn(placed(@as(f32, @floatFromInt(number)) * 3.3, 1, 7)), .{}, .static);
    try fixture.update(1);
    for (walls) |wall| fixture.world.getComponentMut(wall, Transform).?.position -= math.vec3(1024, 0, -512);
    fixture.reader.lay.origin = .{ 1024, 0, -512 };
    try fixture.update(80);
    try testing.expectEqual(@as(usize, 0), fixture.sources.changes.items.len);
    try testing.expectEqual(@as(usize, 40), fixture.sources.count());
}

test "navmesh sources: an area gives its own ground or a box, and the smaller box lies on top" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const floor = try fixture.add(placed(0, 0, 0), .{ .shape = .plane }, .static);
    var mud: components.NavArea = .{ .covers = .own_ground, .cost = 3 };
    mud.setName("mud");
    try world.setComponent(floor, components.NavArea, mud);
    var road: components.NavArea = .{ .size = math.vec3(1, 1, 20), .cost = 0.5 };
    road.setName("road");
    var pit: components.NavArea = .{ .size = math.vec3(5, 1, 50) };
    pit.setName("pit");
    for ([_]components.NavArea{ road, pit }) |area| {
        const entity = try world.createEntity();
        try world.setComponent(entity, Transform, placed(0, 0, 0));
        try world.setComponent(entity, components.NavArea, area);
    }
    try fixture.update(1);
    const found = try fixture.near(everything);
    const areas = &fixture.sources.areas;
    try testing.expectEqualStrings("mud", areas.nameOf(found.shapes[0].area));
    try testing.expectEqual(@as(usize, 2), found.volumes.len);
    try testing.expectEqualStrings("pit", areas.nameOf(found.volumes[0].area));
    try testing.expectEqualStrings("road", areas.nameOf(found.volumes[1].area));
}

test "navmesh sources: a price that changes again and again leaves room for other kinds of ground" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    _ = try fixture.add(placed(0, 0, 0), .{ .shape = .plane }, .static);
    var zones: [2]Entity = undefined;
    for (&zones, [_][]const u8{ "danger", "ice" }, 0..) |*zone, name, number| {
        zone.* = try world.createEntity();
        var area: components.NavArea = .{ .size = math.vec3(1, 1, 1), .cost = 3 };
        area.setName(name);
        try world.setComponent(zone.*, Transform, placed(@as(f32, @floatFromInt(number)) * 5, 0, 0));
        try world.setComponent(zone.*, components.NavArea, area);
    }
    // More and more dangerous, a little every second.
    for (0..100) |number| {
        world.getComponentMut(zones[0], components.NavArea).?.cost = 1 + @as(f32, @floatFromInt(number)) * 0.5;
        try fixture.update(60);
    }
    var mud: components.NavArea = .{ .size = math.vec3(1, 1, 1), .cost = 7 };
    mud.setName("mud");
    const wet = try world.createEntity();
    try world.setComponent(wet, Transform, placed(-5, 0, 0));
    try world.setComponent(wet, components.NavArea, mud);
    try fixture.update(80);
    const found = try fixture.near(everything);
    const areas = &fixture.sources.areas;
    const prices = areas.prices("");
    try testing.expectEqual(@as(usize, 3), found.volumes.len);
    for (found.volumes) |*volume| {
        const name = areas.nameOf(volume.area);
        errdefer std.debug.print("\"{s}\" costs {d} at x {d}\n", .{ name, prices[volume.area], volume.centre[0] });
        const wanted: f32 = if (volume.centre[0] < 0) 7 else if (volume.centre[0] > 0) 3 else 50.5;
        try testing.expectEqual(wanted, prices[volume.area]);
        try testing.expectEqualStrings(if (volume.centre[0] < 0) "mud" else if (volume.centre[0] > 0) "ice" else "danger", name);
    }
}

test "navmesh sources: when every kind of ground there can be changes in one tick, each keeps a number of its own" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var zones: [areas_mod.max_areas - areas_mod.plain - 1]Entity = undefined;
    for (&zones, 0..) |*zone, number| {
        const along: f32 = @floatFromInt(number);
        zone.* = try world.createEntity();
        try world.setComponent(zone.*, Transform, placed(along * 4, 0, 0));
        try world.setComponent(zone.*, components.NavArea, .{ .size = math.vec3(1, 1, 1), .cost = 2 + along });
    }
    try fixture.update(1);
    for (zones) |zone| world.getComponentMut(zone, components.NavArea).?.cost += 100;
    try fixture.update(60);
    const found = try fixture.near(everything);
    const prices = fixture.sources.areas.prices("");
    try testing.expectEqual(zones.len, found.volumes.len);
    for (found.volumes) |*volume| {
        errdefer std.debug.print("at x {d}\n", .{volume.centre[0]});
        try testing.expectEqual(102 + volume.centre[0] / 4, prices[volume.area]);
    }
}

test "navmesh sources: a layer the asker does not touch is not there for it" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.reader.layers.count = 2;
    fixture.reader.layers.names[1][0..6].* = "ghosts".*;
    fixture.reader.layers.name_lens[1] = 6;
    var collider: components.Collider = .{};
    collider.layer[0..6].* = "ghosts".*;
    collider.layer_len = 6;
    _ = try fixture.add(placed(0, 0, 0), collider, .static);
    try fixture.update(1);
    const arena = fixture.arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try fixture.sources.near(arena, &everything, 0b10)).shapes.len);
    try testing.expectEqual(@as(usize, 0), (try fixture.sources.near(arena, &everything, 0b01)).shapes.len);
    try testing.expect(fixture.sources.isBetween(&fixture.world, .{ -3, 0.1, 0.2 }, .{ 3, 0.1, 0.2 }, 0b10, nobody));
    try testing.expect(!fixture.sources.isBetween(&fixture.world, .{ -3, 0.1, 0.2 }, .{ 3, 0.1, 0.2 }, 0b01, nobody));
}

test "navmesh sources: what is between two places, wherever it is kept, but for the one that is looked at" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    // A wall that lies in four bins, one too long to be in any, and a pillar.
    const small = try fixture.add(placed(16, 1, 16), .{ .size = math.vec3(1, 1, 0.05) }, .static);
    const long = try fixture.add(placed(0, 1, 40), .{ .size = math.vec3(200, 1, 0.05) }, .static);
    _ = try fixture.add(placed(0, 1, -5), .{ .shape = .capsule, .radius = 0.5, .height = 2 }, .static);
    try fixture.update(1);
    const Case = struct { from: [3]f32, to: [3]f32, own: Entity = nobody, is: bool };
    for ([_]Case{
        .{ .from = .{ 15.5, 1, 15 }, .to = .{ 15.5, 1, 17 }, .is = true },
        .{ .from = .{ 16.5, 1, 17 }, .to = .{ 16.5, 1, 15 }, .is = true },
        .{ .from = .{ 15.5, 1, 15 }, .to = .{ 15.5, 1, 17 }, .own = long, .is = true },
        .{ .from = .{ 15.5, 1, 15 }, .to = .{ 15.5, 1, 17 }, .own = small, .is = false },
        // Over it, up to it and beside it.
        .{ .from = .{ 15.5, 2.1, 15 }, .to = .{ 15.5, 2.1, 17 }, .is = false },
        .{ .from = .{ 15.5, 1, 15 }, .to = .{ 15.5, 1, 15.94 }, .is = false },
        .{ .from = .{ 14.9, 1, 15 }, .to = .{ 14.9, 1, 17 }, .is = false },
        .{ .from = .{ -150, 1, 39 }, .to = .{ -150, 1, 41 }, .is = true },
        .{ .from = .{ -150, 1, 39 }, .to = .{ -150, 1, 41 }, .own = long, .is = false },
        // Nobody hides behind a pillar for long.
        .{ .from = .{ 0, 1, -7 }, .to = .{ 0, 1, -3 }, .is = false },
    }, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        try testing.expectEqual(case.is, fixture.sources.isBetween(&fixture.world, case.from, case.to, 0xffff, case.own));
    }
    // No part of a thing hides it, but it hides what hangs on it.
    const thing = try fixture.world.createEntity();
    try fixture.world.setParent(small, thing);
    try testing.expect(!fixture.sources.isBetween(&fixture.world, .{ 15.5, 1, 15 }, .{ 15.5, 1, 17 }, 0xffff, thing));
    try testing.expect(fixture.sources.isBetween(&fixture.world, .{ -150, 1, 39 }, .{ -150, 1, 41 }, 0xffff, thing));
    const picture = try fixture.world.createEntity();
    try fixture.world.setParent(picture, small);
    try testing.expect(fixture.sources.isBetween(&fixture.world, .{ 15.5, 1, 15 }, .{ 15.5, 1, 17 }, 0xffff, picture));
    fixture.world.destroyEntity(small);
    try fixture.update(60);
    try testing.expect(!fixture.sources.isBetween(&fixture.world, .{ 15.5, 1, 15 }, .{ 15.5, 1, 17 }, 0xffff, nobody));
}

/// A table top of two triangles, for a `mesh` collider with a file.
const table = struct {
    const positions = [_][3]f32{ .{ -1, 0, -1 }, .{ -1, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 0, -1 } };
    const indices = [_]u32{ 0, 1, 2, 0, 2, 3 };
    var reads: usize = 0;

    fn read(_: *anyopaque, spec: []const u8) ?sources_mod.Geometry {
        reads += 1;
        if (!std.mem.eql(u8, spec, "assets/table.glb#Top")) return null;
        return .{ .positions = &positions, .indices = &indices };
    }
};

test "navmesh sources: how far a thing reaches from a place counts its parts, and nobody who walks" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    // Two walls 3 m to one side of its place and 2 m to the other.
    const house = try world.createEntity();
    try world.setComponent(house, Transform, placed(20, 3, 5));
    for ([_]f32{ -3, 2 }) |beside| {
        const wall = try fixture.add(placed(beside, -1, 0), .{ .size = math.vec3(0.1, 2, 1.5) }, .static);
        try world.setParent(wall, house);
    }
    // A stranger next to it, and somebody who holds a big shield.
    const rock = try fixture.add(placed(24, 0, 5), .{ .size = math.vec3(1, 1, 1) }, .static);
    const guard = try fixture.add(placed(20, 1, 9), .{ .size = math.vec3(0.5, 1, 0.5) }, .static);
    try world.setComponent(guard, components.CharacterBody, .{});
    try fixture.update(1);
    const middle = [3]f32{ 20, 3, 5 };
    const Case = struct { own: Entity, mask: u16 = 1, most: f32 = 12, size: [3]f32 = .{ 0, 0, 0 } };
    for ([_]Case{
        .{ .own = house, .size = .{ 3.1, 3, 1.5 } },
        .{ .own = house, .most = 3.05, .size = .{ 3.05, 3, 1.5 } },
        // The farther wall is all beyond that.
        .{ .own = house, .most = 2.5, .size = .{ 2.1, 2.5, 1.5 } },
        .{ .own = house, .mask = 2 },
        .{ .own = rock, .size = .{ 5, 4, 1 } },
        .{ .own = guard },
        .{ .own = nobody },
    }) |case| {
        const size = fixture.sources.sizeFrom(world, case.own, middle, case.mask, case.most);
        for (case.size, size) |expected, lane| try testing.expectApproxEqAbs(expected, lane, 1e-3);
    }
    // From a place no level has.
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), 1e30 }) |far| {
        for (fixture.sources.sizeFrom(world, house, .{ far, 0, -far }, 1, 12)) |lane| try testing.expect(lane >= 0 and lane <= 12);
    }
}

test "navmesh sources: a file is read once for all who stand on it, and again when it changed" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.reader.geometry = table.read;
    table.reads = 0;
    var collider: components.Collider = .{ .shape = .mesh };
    collider.mesh[0..20].* = "assets/table.glb#Top".*;
    collider.mesh_len = 20;
    for (0..5) |number| _ = try fixture.add(placed(@as(f32, @floatFromInt(number)) * 3, 1, 0), collider, .static);
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 1), table.reads);
    try testing.expectEqual(@as(usize, 5), fixture.sources.count());
    try testing.expectEqual(@as(usize, 1), fixture.sources.models.count());
    const found = try fixture.near(.{ .min = .{ -1, 0, -1 }, .max = .{ 1, 2, 1 } });
    try expectBounds(.{ -1, 1, -1 }, .{ 1, 1, 1 }, found.shapes[0].bounds, 1e-3);

    try fixture.sources.invalidateFile("assets/table.glb");
    try testing.expectEqual(@as(usize, 0), fixture.sources.models.count());
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 2), table.reads);
    try testing.expectEqual(@as(usize, 5), fixture.sources.count());
}

/// A tile map as a file would give it: a wall of three cells and a floor of six.
const map_cells = struct {
    var wall: usize = 3;

    fn read(_: *anyopaque, _: Entity, out: []sources_mod.Block) usize {
        out[0] = .{ .centre = .{ 3, -3.5, 0 }, .half = .{ 3, 0.5, 0.5 } };
        if (wall == 0) return 1;
        const tall = @as(f32, @floatFromInt(wall)) * 0.5;
        out[1] = .{ .centre = .{ 4.5, -3 + tall, 0 }, .half = .{ 0.5, tall, 0.5 } };
        return 2;
    }
};

test "navmesh sources: the solid cells of a tile map stand where the map does, and one that is dug out is gone" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    fixture.reader.tiles = map_cells.read;
    map_cells.wall = 3;
    const entity = try fixture.world.createEntity();
    // Its own size is the cells': physics leaves the entity's scale alone.
    var place = placed(10, 5, 2);
    place.scale = math.vec3(2, 2, 2);
    try fixture.world.setComponent(entity, Transform, place);
    try fixture.world.setComponent(entity, components.Tilemap, .{});
    try fixture.update(1);
    // Nothing of it is solid.
    try testing.expectEqual(@as(usize, 0), fixture.sources.count());

    fixture.world.getComponentMut(entity, components.Tilemap).?.solid = .filled;
    try fixture.update(1);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
    var found = try fixture.near(everything);
    try testing.expectEqual(@as(usize, 2), found.shapes.len);
    try expectBounds(.{ 10, 1, 1.5 }, .{ 16, 2, 2.5 }, found.shapes[0].bounds, 1e-4);
    try expectBounds(.{ 14, 2, 1.5 }, .{ 15, 5, 2.5 }, found.shapes[1].bounds, 1e-4);
    // Only what is near is answered.
    found = try fixture.near(.{ .min = .{ 10, 0, 0 }, .max = .{ 12, 9, 4 } });
    try testing.expectEqual(@as(usize, 1), found.shapes.len);
    try testing.expect(fixture.sources.extent(1).?.max[1] == 5);
    // Each of its boxes is in the way by itself.
    try testing.expect(fixture.sources.isBetween(&fixture.world, .{ 13, 4, 2.1 }, .{ 16, 4, 2.1 }, 1, nobody));
    try testing.expect(!fixture.sources.isBetween(&fixture.world, .{ 11, 4, 2.1 }, .{ 13, 4, 2.1 }, 1, nobody));

    // Lying down, as in a game seen from above, its rows go along z.
    fixture.world.getComponentMut(entity, Transform).?.* = .{ .position = math.vec3(0, 0.5, 0), .rotation = .{ -@sqrt(0.5), 0, 0, @sqrt(0.5) } };
    fixture.world.getComponentMut(entity, components.Tilemap).?.edit_revision += 1;
    try fixture.update(60);
    found = try fixture.near(everything);
    try expectBounds(.{ 4, 0, 0 }, .{ 5, 1, 3 }, found.shapes[1].bounds, 1e-4);

    fixture.sources.changes.clearRetainingCapacity();
    map_cells.wall = 0;
    fixture.world.getComponentMut(entity, components.Tilemap).?.edit_revision += 1;
    try fixture.update(60);
    try testing.expectEqual(@as(usize, 1), (try fixture.near(everything)).shapes.len);
    try testing.expectEqual(@as(usize, 2), fixture.sources.changes.items.len);

    // A `Collider` of its own is what counts, and without either it is gone.
    try fixture.world.setComponent(entity, components.Collider, .{});
    try fixture.update(60);
    try testing.expectEqual(@as(usize, 0), fixture.sources.count());
    fixture.world.removeComponent(entity, components.Collider);
    try fixture.update(60);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
    fixture.world.destroyEntity(entity);
    try fixture.update(60);
    try testing.expectEqual(@as(usize, 0), fixture.sources.count());
}

test "navmesh sources: numbers no level has are left out and stay out" {
    var fixture = Fixture.init();
    defer fixture.deinit();
    const nan = std.math.nan(f32);
    _ = try fixture.add(placed(nan, 0, 0), .{}, .static);
    _ = try fixture.add(placed(3e9, 0, 0), .{}, .static);
    _ = try fixture.add(placed(0, 0, 0), .{ .size = math.vec3(nan, 1, 1) }, .static);
    _ = try fixture.add(placed(0, 0, 0), .{ .size = math.vec3(std.math.inf(f32), 1, 1) }, .static);
    try fixture.update(30);
    try testing.expectEqual(@as(usize, 1), fixture.sources.count());
    try testing.expectEqual(@as(usize, 0), fixture.sources.changes.items.len);
}
