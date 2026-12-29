//! The ground agents walk on is where physics has it: solids of every kind,
//! turned, sized and set off, are felt with rays from above and compared with
//! the mesh, and the mesh with them.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const scatter = @import("../terrain/scatter.zig");
const navmesh = @import("../nav/navmesh.zig");
const nav_ops = @import("nav_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const asset_render_ops_tests = @import("asset_render_ops_tests.zig");
const Transform = @import("../math/transform.zig").Transform;
const PhysicsWorld = @import("../physics/world.zig").PhysicsWorld;
const support = @import("nav_test_support.zig");

const testing = std.testing;
const allocator = std.testing.allocator;
const Fixture = support.Fixture;
const Level = support.Level;
const hills = support.hills;
const writeHills = support.writeHills;
const Mesh = navmesh.mesh.Mesh;
const Collider = components.Collider;

/// Metres the mesh may be off: round things are cut from flat pieces.
const exact = 0.04;
/// How far a height goes over into the one beside it, a cell and a half, and
/// how far off it may then be: an outline is drawn straight past the last cells.
const blurred = 0.2;
const rough = 0.1;
/// How far up ground looks that a person can surely walk on: up to 45 degrees
/// they do.
const walkable = 0.73;

/// Half the side of the level that is looked at.
const half_side = 13;

/// A model with a dent, an overhang and a step in it, so that its hull is not
/// its skin.
const stool = [_]asset_render_ops_tests.MarkedPart{
    .{ .name = "Foot", .center = .{ 0, 0.6, 0 }, .half = .{ 0.7, 0.6, 0.7 }, .color = .{ 1, 1, 1 }, .emissive = false },
    .{ .name = "Seat", .center = .{ 0, 1.3, 0 }, .half = .{ 1.8, 0.1, 1.5 }, .color = .{ 1, 1, 1 }, .emissive = false },
    .{ .name = "Back", .center = .{ -1.4, 1.8, 0 }, .half = .{ 0.4, 0.4, 1.5 }, .color = .{ 1, 1, 1 }, .emissive = false },
};

fn between(random: std.Random, low: f32, high: f32) f32 {
    return low + (high - low) * random.float(f32);
}

/// Nine solids of one shape, each with a turn, a size and an offset of its own.
fn addSolids(fixture: *Fixture, shape: components.ColliderShape, random: std.Random) !void {
    const world = &fixture.session.world;
    for (0..3) |row| for (0..3) |column| {
        const entity = try world.createEntity();
        var collider: Collider = .{ .shape = shape, .scaled = random.boolean() };
        collider.size = math.vec3(between(random, 0.7, 2.4), between(random, 0.2, 1.4), between(random, 0.7, 2.4));
        collider.radius = between(random, 0.8, 2.2);
        collider.height = 2 * collider.radius + between(random, 0, 3);
        for (0..3) |lane| {
            const off = between(random, -0.6, 0.6);
            switch (lane) {
                inline 0...2 => |known| collider.offset[known] = off,
                else => unreachable,
            }
        }
        if (shape.fromMesh()) {
            const path = "assets/stool.glb";
            @memcpy(collider.mesh[0..path.len], path);
            collider.mesh_len = path.len;
        }
        // Round about its own height, and tilted by up to 35 degrees or lying anyhow.
        const yaw = math.quatFromAxisAngle(math.vec3(0, 1, 0), between(random, 0, std.math.tau));
        const way = between(random, 0, std.math.tau);
        const tilt = if (random.uintLessThan(u32, 4) == 0) between(random, 0, std.math.pi) else between(random, 0, 0.6);
        const rotation = math.qmul(yaw, math.quatFromAxisAngle(math.vec3(@cos(way), 0, @sin(way)), tilt));
        const even = between(random, 0.7, 1.5);
        // A ball or a capsule only grows evenly.
        const scale: math.Vec = if (shape == .sphere or shape == .capsule) math.vec3(even, even, even) else math.vec3(even, between(random, 0.6, 1.6), between(random, 0.7, 1.5));
        const place = math.vec3((@as(f32, @floatFromInt(column)) - 1) * 8, between(random, -1, 1.2), (@as(f32, @floatFromInt(row)) - 1) * 8);
        try world.setComponent(entity, Transform, .{ .position = place, .rotation = rotation, .scale = scale });
        try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
        try world.setComponent(entity, Collider, collider);
    };
}

fn heightUnder(simulation: *PhysicsWorld, x: f32, y: f32, z: f32, deep: f32) ?f32 {
    const hit = simulation.raycast(math.vec3(x, y, z), math.vec3(0, -1, 0), deep) orelse return null;
    return hit.point[1];
}

/// What comparing one with the other came to.
const Tally = struct {
    /// Places of the mesh felt for, and those physics has to the centimetre.
    felt: u32 = 0,
    close: u32 = 0,
    /// Places a person can stand on, by what rays say.
    level: u32 = 0,
    wrong: u32 = 0,

    fn blame(self: *Tally, comptime what: []const u8, args: anytype) void {
        self.wrong += 1;
        if (self.wrong <= 6) std.debug.print(what ++ "\n", args);
    }
};

/// Every polygon of the mesh, felt for from half a metre above it.
fn feelMesh(mesh: *const Mesh, simulation: *PhysicsWorld, tally: *Tally) void {
    for (mesh.slots.items, 0..) |*slot, number| {
        if (!slot.used) continue;
        for (slot.tile.polygons, 0..) |*polygon, item| {
            const ref: navmesh.mesh.Ref = .{ .item = @intCast(item), .slot = @intCast(number), .salt = slot.salt };
            var room: [6][3]f32 = undefined;
            const corners = mesh.cornersOf(ref, &room);
            var middle: [3]f32 = @splat(0);
            for (corners) |corner| for (&middle, corner) |*sum, lane| {
                sum.* += lane / @as(f32, @floatFromInt(polygon.count));
            };
            for (corners) |corner| for ([_]f32{ 0, 0.45, 0.85, 1 }) |share| {
                const x = middle[0] + (corner[0] - middle[0]) * share;
                const z = middle[2] + (corner[2] - middle[2]) * share;
                const height = if (share == 1) corner[1] else mesh.heightIn(ref, .{ x, 0, z }) orelse continue;
                // A corner lies on the rim of what is there: right, but seldom to the centimetre.
                const inside = share < 1;
                tally.felt += @intFromBool(inside);
                if (heightUnder(simulation, x, height + 0.5, z, 1)) |there| if (@abs(there - height) < exact) {
                    tally.close += @intFromBool(inside);
                    continue;
                };
                // Beside a step it is somewhere between what is there and what is next to it.
                var low = std.math.inf(f32);
                var high = -std.math.inf(f32);
                for (0..25) |index| {
                    const dx = (@as(f32, @floatFromInt(index % 5)) - 2) * blurred / 2;
                    const dz = (@as(f32, @floatFromInt(index / 5)) - 2) * blurred / 2;
                    const there = heightUnder(simulation, x + dx, height + 0.5, z + dz, 1) orelse continue;
                    low = @min(low, there);
                    high = @max(high, there);
                }
                if (height < low - rough or height > high + rough) tally.blame("the mesh is at {d:.3} {d:.3} {d:.3}, physics between {d:.3} and {d:.3}", .{ x, height, z, low, high });
            };
        }
    }
}

/// The height a person can stand at in a place, by rays from above: on ground
/// they can walk up, with more of it all round and nothing over it.
fn standsAt(simulation: *PhysicsWorld, x: f32, z: f32) ?f32 {
    const hit = simulation.raycast(math.vec3(x, 40, z), math.vec3(0, -1, 0), 80) orelse return null;
    if (hit.normal[1] < walkable) return null;
    const y = hit.point[1];
    for (0..24) |turn| {
        const angle = @as(f32, @floatFromInt(turn)) * std.math.tau / 12;
        const far: f32 = if (turn < 12) 0.25 else 0.47;
        const dx = far * @cos(angle);
        const dz = far * @sin(angle);
        // From as high as a person is: nothing may hang there either.
        const there = simulation.raycast(math.vec3(x + dx, y + 1.85, z + dz), math.vec3(0, -1, 0), 3) orelse return null;
        const level = y - (hit.normal[0] * dx + hit.normal[2] * dz) / hit.normal[1];
        if (there.normal[1] < walkable or @abs(there.point[1] - level) > 0.1) return null;
    }
    return y;
}

/// Wherever rays from above find room for a person, the mesh has ground.
fn feelLevel(mesh: *const Mesh, simulation: *PhysicsWorld, tally: *Tally) void {
    var x: f32 = -half_side + 1;
    while (x < half_side - 1) : (x += 0.31) {
        var z: f32 = -half_side + 1;
        while (z < half_side - 1) : (z += 0.31) {
            const y = standsAt(simulation, x, z) orelse continue;
            tally.level += 1;
            if (mesh.nearest(.{ x, y, z }, .{ 0.2, 0.12, 0.2 }) != null) continue;
            var round: u32 = 0;
            for (0..25) |index| {
                const dx = (@as(f32, @floatFromInt(index % 5)) - 2) * 0.1;
                const dz = (@as(f32, @floatFromInt(index / 5)) - 2) * 0.1;
                round += @intFromBool(standsAt(simulation, x + dx, z + dz) != null);
            }
            tally.blame("a person can stand at {d:.3} {d:.3} {d:.3}, and there is no mesh ({d} of 25 places round it)", .{ x, y, z, round });
        }
    }
}

fn compare(fixture: *Fixture) !Tally {
    // Diggable ground is solid once it is built.
    fixture.session.flushProcgen(null);
    try fixture.session.ops().setPlayState(.playing);
    for (0..3) |_| fixture.session.tick(1.0 / 60.0);
    var ask = try nav_ops.ask(fixture.session, true);
    const view = try ask.viewFor(&.{});
    _ = try ask.cover(&view, .{ -half_side, -half_side }, .{ half_side, half_side });
    var tally: Tally = .{};
    feelMesh(view.mesh, fixture.session.physics.?, &tally);
    feelLevel(view.mesh, fixture.session.physics.?, &tally);
    return tally;
}

fn expectSame(tally: *const Tally, what: []const u8, round: usize, least: u32) !void {
    errdefer std.debug.print("{s} {d}: {d} places are wrong, {d} of {d} felt are exact, {d} level\n", .{ what, round, tally.wrong, tally.close, tally.felt, tally.level });
    try testing.expectEqual(0, tally.wrong);
    // Soft land is drawn with few polygons, and there are few places in it to feel for.
    try testing.expect(tally.felt > 200 and tally.level > least);
    try testing.expect(tally.close * 100 > tally.felt * 95);
}

test "navmesh physics: hills are as high as physics has them, made by numbers or from a height map" {
    const side = 65;
    var samples: [side * side * 2]u8 = undefined;
    for (0..side * side) |index| {
        const column: f32 = @floatFromInt(index % side);
        const row: f32 = @floatFromInt(index / side);
        const height = 0.5 + 0.2 * @sin(column * 0.5) * @cos(row * 0.4) + 0.1 * @sin(row * 0.21);
        std.mem.writeInt(u16, samples[index * 2 ..][0..2], @intFromFloat(height * 65535), .little);
    }
    for ([_][]const u8{
        "\"size\":40,\"resolution\":64,\"height\":16,\"frequency\":0.06",
        "\"size\":40,\"height\":8,\"heightmap\":\"assets/hills.r16\"",
    }, 0..) |fields, round| {
        var level: Level = .{};
        const writer = try level.begin("Hills", .{ 1.5, -4, 0.75 });
        // Turned by 40 degrees.
        writer.undo("}".len);
        try writer.print(",\"rotation\":[0,0.34202015,0,0.9396926]}},\"Terrain\":{{{s}}}", .{fields});
        var fixture = try level.open(1);
        defer fixture.deinit();
        try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/hills.r16", .data = &samples });
        const tally = try compare(&fixture);
        try expectSame(&tally, "hills", round, 300);
    }
}

test "navmesh physics: dug ground is where rays find it, on the hill and in the tunnel under it" {
    var level: Level = .{};
    const writer = try level.begin("Hill", .{ 0, 0, 0 });
    try writer.writeAll(",\"TerrainVolume\":{\"size\":[32,16,32],\"seed\":5,\"max_height\":12,\"resolution\":16,\"detail\":2,\"lod_distance\":8,\"graph\":\"assets/hill.gen.json\",\"edits\":\"assets/hill.edits.json\"}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/hill.gen.json", .data =
        \\{"surface":"land","materials":["#4f8a3c"],"nodes":[{"name":"land","kind":"fbm","frequency":0.036,"octaves":2,"persistence":0.35,"amplitude":1.6}]}
    });
    var digs: std.Io.Writer.Allocating = .init(allocator);
    defer digs.deinit();
    try digs.writer.writeAll("{\"version\":1,\"edits\":[");
    for (0..21) |index| try digs.writer.print("{s}{{\"op\":\"dig\",\"shape\":\"sphere\",\"at\":[{d},0.6,-10],\"radius\":1.5}}", .{ if (index == 0) "" else ",", @as(i32, @intCast(index)) - 5 });
    try digs.writer.writeAll("]}");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/hill.edits.json", .data = digs.written() });
    const tally = try compare(&fixture);
    try expectSame(&tally, "a dug hill", 0, 300);
    // One stands over the other.
    var ask = try nav_ops.ask(fixture.session, true);
    const view = try ask.viewFor(&.{});
    const inside = view.mesh.nearest(.{ 6, -0.9, -10 }, .{ 0.5, 0.5, 0.5 }) orelse return error.NoTunnel;
    const over = view.mesh.nearest(.{ 6, 3.8, -10 }, .{ 0.5, 0.8, 0.5 }) orelse return error.NoHill;
    try testing.expect(over.point[1] - inside.point[1] > 3.5);
}

test "navmesh physics: a volume set into a landscape is the ground there, with a hole dug in it, and the map is it all round" {
    var level: Level = .{};
    var writer = try level.begin("Hills", .{ 0, -4, 0 });
    try writer.writeAll(hills);
    // Its square of the map is the one from -16 to 0: its sides are among what is felt for.
    writer = try level.begin("Cave", .{ -8, 0, -8 });
    try writer.writeAll(",\"TerrainVolume\":{\"size\":[15,16,15],\"resolution\":16,\"detail\":2,\"cuts_terrain\":true,\"edits\":\"assets/cave.edits.json\"}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    try writeHills(&fixture);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/cave.edits.json", .data =
        \\{"version":1,"edits":[{"op":"dig","shape":"box","at":[2,0,2],"half_extents":[2.5,3,2.5]}]}
    });
    const tally = try compare(&fixture);
    const session = fixture.session;
    var room: [navmesh.height_ground.most_openings]navmesh.height_ground.Opening = undefined;
    try testing.expectEqual(1, session.procgen.registry.openingsOf(fixture.named("Hills"), .solid, &room).len);
    try expectSame(&tally, "a volume set into a map", 0, 300);
    var ask = try nav_ops.ask(session, true);
    const view = try ask.viewFor(&.{});
    try testing.expect(view.mesh.nearest(.{ -6, -3, -6 }, .{ 0.5, 0.5, 0.5 }) != null);
    try testing.expectEqual(null, view.mesh.nearest(.{ -6, 0, -6 }, .{ 0.5, 1.5, 0.5 }));
}

test "navmesh physics: who walks over diggable hills no camera is near stands on them all the way" {
    var level: Level = .{};
    var writer = try level.begin("Hill", .{ 0, 0, 0 });
    try writer.writeAll(",\"TerrainVolume\":{\"size\":[128,32,128],\"seed\":5,\"max_height\":4,\"resolution\":16,\"detail\":4,\"lod_distance\":8,\"graph\":\"assets/hill.gen.json\"}");
    writer = try level.begin("Eye", .{ 900, 60, 0 });
    try writer.writeAll(",\"Camera\":{}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/hill.gen.json", .data =
        \\{"surface":"land","materials":["#4f8a3c"],"nodes":[{"name":"land","kind":"fbm","frequency":0.04,"octaves":1}]}
    });
    const session = fixture.session;
    session.flushProcgen(null);
    try session.ops().setPlayState(.playing);
    session.tick(1.0 / 60.0);
    const world = &session.world;
    const start = heightUnder(session.physics.?, -14, 20, -9, 60) orelse return error.NoHill;
    const end = heightUnder(session.physics.?, 13, 20, 11, 60) orelse return error.NoHill;
    const walker = try world.createNamedEntity("Walker");
    try world.setComponent(walker, Transform, .{ .position = math.vec3(-14, start + 1, -9) });
    try world.setComponent(walker, components.CharacterBody, .{});
    var agent: components.NavAgent = .{};
    agent.goTo(.{ 13, end, 11 });
    try world.setComponent(walker, components.NavAgent, agent);
    var off: f32 = 0;
    var low = start;
    var high = start;
    for (0..1200) |tick| {
        session.tick(1.0 / 60.0);
        if (tick < 30) continue;
        const place = fixture.walker("Walker").place;
        const ground = (session.physics.?.raycastWorld(math.vec3(place[0], place[1] + 1.5, place[2]), math.vec3(0, -1, 0), 6) orelse return error.FellThrough).point[1];
        off = @max(off, @abs(place[1] - ground));
        low = @min(low, ground);
        high = @max(high, ground);
        if (fixture.walker("Walker").state == .arrived) break;
    }
    errdefer std.debug.print("at most {d:.2} m off the ground, over hills from {d:.2} to {d:.2}\n", .{ off, low, high });
    try testing.expectEqual(navmesh.walker.State.arrived, fixture.walker("Walker").state);
    try testing.expect(off < 0.3);
    // They are hills, that a chunk drawn from afar would have flattened.
    try testing.expect(high - low > 1);
}

test "navmesh physics: the trunks and the rocks on a landscape are where rays find them, though nothing moves near them" {
    var level: Level = .{};
    var writer = try level.begin("Hills", .{ 0, -4, 0 });
    try writer.writeAll(hills ++ ",\"TerrainScatter\":{\"rules\":[" ++
        "{\"mesh\":\"cone\",\"density\":0.02,\"spacing\":5,\"scale\":[3,6,3],\"solid\":\"trunk\",\"trunk_width\":0.7}," ++
        "{\"mesh\":\"cube\",\"density\":0.006,\"spacing\":9,\"scale\":[2.4,1.2,3],\"solid\":\"whole\",\"seed\":1}," ++
        "{\"mesh\":\"sphere\",\"density\":0.006,\"spacing\":9,\"scale\":[2.4,2,2.4],\"sink\":0.5,\"solid\":\"whole\",\"seed\":2}," ++
        "{\"mesh\":\"cylinder\",\"density\":0.006,\"spacing\":9,\"scale\":[2.6,0.9,2.6],\"solid\":\"whole\",\"seed\":3}]}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    try writeHills(&fixture);
    const tally = try compare(&fixture);
    try expectSame(&tally, "what grows on a map", 0, 300);
    // They are there: nothing else reaches as high.
    var high: u32 = 0;
    var x: f32 = -half_side;
    while (x < half_side) : (x += 0.4) {
        var z: f32 = -half_side;
        while (z < half_side) : (z += 0.4) high += @intFromBool((heightUnder(fixture.session.physics.?, x, 40, z, 80) orelse -9) > 3);
    }
    try testing.expect(high > 20);
}

test "navmesh physics: with a body and without one, who walks through a dense wood gets past every trunk and rock" {
    var level: Level = .{};
    var writer = try level.begin("Hills", .{ 0, -4, 0 });
    try writer.writeAll(hills ++ ",\"TerrainScatter\":{\"rules\":[" ++
        "{\"mesh\":\"cone\",\"density\":0.07,\"spacing\":3,\"scale\":[2.5,7,2.5],\"solid\":\"trunk\",\"trunk_width\":0.8}," ++
        "{\"mesh\":\"sphere\",\"density\":0.02,\"spacing\":5,\"scale\":[1.8,1.6,1.8],\"solid\":\"whole\",\"seed\":1}]}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    try writeHills(&fixture);
    try walkAcross(&fixture, .{ -28, 0, -24 }, .{ 28, 0, 24 });
}

/// Somebody with a body goes from `from` to `to`, and somebody without one across their way: neither is ever in anything.
fn walkAcross(fixture: *Fixture, from: [3]f32, to: [3]f32) !void {
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    session.tick(1.0 / 60.0);
    const world = &session.world;
    const names = [_][]const u8{ "Walker", "Ghost" };
    for (names, [_]f32{ 1, -1 }, 0..) |name, way, number| {
        var ask = try nav_ops.ask(session, true);
        const start = try ask.nearest(&.{}, .{ .point = .{ from[0] * way, from[1], from[2] } }, 4) orelse return error.NoRoom;
        const end = try ask.nearest(&.{}, .{ .point = .{ to[0] * way, to[1], to[2] } }, 4) orelse return error.NoRoom;
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, .{ .position = math.vec3(start[0], start[1] + @as(f32, if (number == 0) 1 else 0), start[2]) });
        if (number == 0) try world.setComponent(entity, components.CharacterBody, .{});
        var agent: components.NavAgent = .{};
        agent.goTo(end);
        try world.setComponent(entity, components.NavAgent, agent);
    }
    var touched: u32 = 0;
    var arrived: usize = 0;
    for (0..60 * 60) |_| {
        session.tick(1.0 / 60.0);
        arrived = 0;
        for (names) |name| {
            const own = fixture.walker(name);
            arrived += @intFromBool(own.state == .arrived);
            const chest = math.vec3(own.place[0], own.place[1] + 0.7, own.place[2]);
            for ([_]math.Vec{ .{ 1, 0, 0, 0 }, .{ -1, 0, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, -1, 0 } }) |side| {
                const hit = session.physics.?.raycastWorld(chest, side, 0.12) orelse continue;
                if (touched < 4) std.debug.print("{s} is in something at {d:.2} {d:.2}\n", .{ name, hit.point[0], hit.point[2] });
                touched += 1;
            }
        }
        if (arrived == names.len) break;
    }
    if (arrived < names.len) fixture.tell();
    try testing.expectEqual(names.len, arrived);
    try testing.expectEqual(0, touched);
}

test "navmesh physics: with a body and without one, who walks among the copies of a model gets past every one" {
    var level: Level = .{};
    try level.block(.{ -40, -1, -40 }, .{ 40, 0, 40 });
    const writer = try level.begin("Stones", .{ 0, 0.5, 0 });
    try writer.writeAll(",\"ModelScatter\":{\"mesh\":\"assets/stone.glb\",\"places\":\"assets/stones.places\",\"solid\":true}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    const session = fixture.session;
    const mesh = try @import("../assets/fixtures.zig").boxGlb(allocator, .{ 1, 1, 1 });
    defer allocator.free(mesh);
    try session.project.writeFile("assets/stone.glb", mesh);
    var transforms: [100]Transform = undefined;
    for (&transforms, 0..) |*transform, index| {
        const turn = @as(f32, @floatFromInt(index)) * 0.4;
        // Every other row is half a gap further on: nobody comes through straight.
        const aside: f32 = if (index / 10 % 2 == 0) 0 else 2.5;
        transform.* = .{
            .position = math.vec3(@as(f32, @floatFromInt(index % 10)) * 5 - 25 + aside, 0, @as(f32, @floatFromInt(index / 10)) * 5 - 22.5),
            .rotation = .{ 0, @sin(turn), 0, @cos(turn) },
            .scale = math.vec3(1, 1.5, 1),
        };
    }
    const file = try @import("../assets/places.zig").encode(allocator, &transforms);
    defer allocator.free(file);
    try session.project.writeFile("assets/stones.places", file);
    try walkAcross(&fixture, .{ -28, 0, -28 }, .{ 28, 0, 28 });
}

test "navmesh physics: a rock that went with the ground dug from under it is in nobody's way, over all it was wide" {
    var level: Level = .{};
    var writer = try level.begin("Hills", .{ 0, -4, 0 });
    // Two metres from the corner of four tiles, and so wide that it reaches into
    // the ones behind, which see nothing of the hole itself. No rock has room to
    // stand anywhere but in the middle of its 20 m.
    try writer.writeAll(hills ++ ",\"NavMesh\":{\"links\":false},\"TerrainScatter\":{\"rules\":[{\"mesh\":\"cube\",\"density\":0.0025,\"spacing\":20,\"scale\":[16,3,16],\"scale_jitter\":0,\"solid\":\"whole\"}]}");
    writer = try level.begin("Cave", .{ 0, 0, 0 });
    try writer.writeAll(",\"TerrainVolume\":{\"size\":[15,16,15],\"resolution\":16,\"detail\":2,\"cuts_terrain\":true}");
    var fixture = try level.open(2);
    defer fixture.deinit();
    try writeHills(&fixture);
    const session = fixture.session;
    session.flushProcgen(null);
    try session.ops().setPlayState(.playing);
    for (0..3) |_| session.tick(1.0 / 60.0);

    const grown = nav_ops.readerOf(session).growth.?(session, fixture.named("Hills")).?;
    var placed: std.ArrayList(scatter.Placed) = .empty;
    defer placed.deinit(allocator);
    try scatter.placeBetween(allocator, grown.ground, &grown.rules[0], null, 0, .{ -3, -3 }, .{ -1, -1 }, &placed);
    try testing.expectEqual(1, placed.items.len);
    const foot = placed.items[0].position;
    var digests: [2]u64 = undefined;
    for (&digests, 0..) |*digest, round| {
        if (round == 1) {
            const dug = try procgen_ops.edit(session, .{ .entity = fixture.named("Cave"), .op = .dig, .center = .{ foot[0], foot[1] - 4, foot[2] }, .radius = 0.8 });
            try testing.expect(dug.chunks > 0);
            // The rules lie somewhere else in the world's memory from here on.
            for (0..64) |_| try session.world.setComponent(try session.world.createEntity(), components.TerrainScatter, .{});
            for (0..60) |_| session.tick(1.0 / 60.0);
        }
        var ask = try nav_ops.ask(session, false);
        const view = try ask.viewFor(&.{});
        _ = try ask.cover(&view, .{ -half_side, -half_side }, .{ half_side, half_side });
        digest.* = session.nav.grounds.digest();
        const above = heightUnder(session.physics.?, foot[0], 8, foot[2], 20) orelse return error.NoGround;
        try testing.expectEqual(round == 0, above > foot[1] - 4 + 2.5);
    }
    try testing.expect(digests[0] != digests[1]);
    // Whoever looks for the first time now sees the same ground as the game, which was there before.
    var game = try nav_ops.ask(session, false);
    const kept = try game.viewFor(&.{});
    const settings = &kept.mesh.settings;
    const felt = 0.8 + 1 + @as(f32, @floatFromInt(settings.pad)) * settings.cell;
    try testing.expect(settings.tileOf(foot[0] - felt) > settings.tileOf(foot[0] - 7.9));
    var onlooker = try nav_ops.ask(session, true);
    const fresh = try onlooker.viewFor(&.{});
    _ = try onlooker.cover(&fresh, .{ -half_side, -half_side }, .{ half_side, half_side });
    var same: u32 = 0;
    for (fresh.mesh.places.keys(), fresh.mesh.places.values()) |place, slot| {
        const other = kept.mesh.places.get(place) orelse continue;
        errdefer std.debug.print("the tile at {any} is another one\n", .{place});
        try testing.expectEqual(fresh.mesh.slots.items[slot].tile.digest(), kept.mesh.slots.items[other].tile.digest());
        same += 1;
    }
    try testing.expect(same > 9);
}

test "navmesh physics: the ground is where rays find it, whatever it is made of and however it lies" {
    const model = try asset_render_ops_tests.markedGlb(&stool);
    defer allocator.free(model);
    for ([_]components.ColliderShape{ .box, .sphere, .capsule, .mesh, .convex }) |shape| for (0..2) |round| {
        var random: std.Random.DefaultPrng = .init(round * 16 + @backingInt(shape));
        var level: Level = .{};
        try level.block(.{ -half_side - 3, -1, -half_side - 3 }, .{ half_side + 3, 0, half_side + 3 });
        var fixture = try level.open(1);
        defer fixture.deinit();
        try fixture.tmp.dir.createDirPath(testing.io, "proj/assets");
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/assets/stool.glb", .data = model });
        try addSolids(&fixture, shape, random.random());
        const tally = try compare(&fixture);
        try expectSame(&tally, @tagName(shape), round, 1500);
    };
}
