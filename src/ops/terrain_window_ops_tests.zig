//! A volume set into a landscape, as a game meets it (docs/PROCGEN.md → "A
//! volume set into a height map"): the two grounds are one for a ball, a
//! character and a ray, along the line they meet at and across it; a tunnel dug
//! through a ridge is walked in at one mouth and out at the other; a hole beside
//! the line has a wall there; the same game on every host and thread count; and a
//! volume that cannot be set in stands by itself.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const planet = @import("../procgen/planet.zig");
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const HeightMap = height_map.HeightMap;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const side: u32 = 257;
const scale = height_map.Scale{ .size = 256, .height = 40 };
/// Where the terrain stands: nothing in the scene is a round number away.
const land_place = [3]f32{ 10.25, -5.5, 20.75 };
const land_json =
    \\{"Transform":{"position":[10.25,-5.5,20.75]},"Terrain":{"size":256,"height":40,"heightmap":"land.r16"}}
;
/// The volume's middle, in the terrain's own metres.
const middle = [2]f32{ 1.3, -2.7 };
const cave_settings = "\"size\":[60,60,60],\"resolution\":16,\"detail\":3,\"lod_distance\":1,\"cuts_terrain\":true";

/// Level ground at ten metres with a ridge across it, fourteen metres high, and
/// `ripple` metres of small hills on all of it.
fn ridge(ripple: f32) !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    for (0..side) |row| for (0..side) |column| {
        const x = @as(f32, @floatFromInt(column)) - 128;
        const z = @as(f32, @floatFromInt(row)) - 128;
        const over = x + 0.1 * z;
        const hills = ripple * @sin(x * 0.31 + 0.4) * @cos(z * 0.23);
        const height = 10 + 14 * @exp(-(over * over) / 144) + hills;
        samples[row * side + column] = @round(height / scale.height * 65535);
    };
    return HeightMap.init(allocator, side, samples);
}

fn level() !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    @memset(samples, 16384);
    return HeightMap.init(allocator, side, samples);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    map: HeightMap,
    land: api.Entity,
    cave: api.Entity,

    fn init(map: HeightMap, settings: []const u8) !Fixture {
        var owned = map;
        errdefer owned.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "proj/assets");
        const bytes = try allocator.alloc(u8, owned.samples.len * 2);
        defer allocator.free(bytes);
        for (owned.samples, 0..) |sample, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], sample, .little);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/land.r16", .data = bytes });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var self = Fixture{ .tmp = tmp, .root = root, .session = session, .map = owned, .land = undefined, .cave = undefined };
        self.land = try session.ops().spawn(.{ .name = "Land", .components_json = land_json });
        self.cave = try self.volume(middle, settings);
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        session.world.getComponentMut(camera, Transform).?.position = math.vec3(self.inWorld(middle)[0], 40, self.inWorld(middle)[1]);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.map.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A volume whose middle is on the ground at a place of the terrain's.
    fn volume(self: *Fixture, spot: [2]f32, settings: []const u8) !api.Entity {
        const place = self.inWorld(spot);
        var text: [512]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Cave", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"TerrainVolume\":{{{s}}}}}", .{ place[0], self.groundAt(place[0], place[1]), place[1], settings }) });
    }

    fn inWorld(_: *const Fixture, spot: [2]f32) [2]f32 {
        return .{ spot[0] + land_place[0], spot[1] + land_place[2] };
    }

    /// The map's ground at a world point.
    fn groundAt(self: *const Fixture, x: f32, z: f32) f32 {
        return self.map.heightAt(scale, x - land_place[0], z - land_place[2]).? + land_place[1];
    }

    fn instance(self: *Fixture) *planet.Instance {
        procgen_ops.sync(self.session);
        return self.session.procgen.registry.get(self.cave).?;
    }

    /// The window's edges in the world: low X, low Z, high X, high Z.
    fn edges(self: *Fixture) [4]f32 {
        const window = self.instance().window.?;
        const place = self.at(self.cave);
        const wide = @as(f32, @floatFromInt(window.opening.quads)) * window.step;
        return .{ place[0] + window.base[0], place[2] + window.base[2], place[0] + window.base[0] + wide, place[2] + window.base[2] + wide };
    }

    fn at(self: *Fixture, entity: api.Entity) [3]f32 {
        const position = self.session.world.getComponent(entity, Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }

    fn ball(self: *Fixture, x: f32, z: f32, over: f32, radius: f32) !api.Entity {
        var text: [320]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":{d}}}}}", .{ x, self.groundAt(x, z) + over, z, radius }) });
    }

    fn walker(self: *Fixture, x: f32, z: f32) !api.Entity {
        var text: [320]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Walker", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"CharacterBody\":{{}}}}", .{ x, self.groundAt(x, z) + 1, z }) });
    }

    fn down(self: *Fixture, x: f32, z: f32) ?api_hit {
        const hit = self.session.physics.?.raycast(math.vec3(x, 60, z), math.vec3(0, -1, 0), 120) orelse return null;
        return .{ .y = hit.point[1], .entity = hit.entity };
    }

    const api_hit = struct { y: f32, entity: u64 };

    /// A tunnel through the ridge along X, two metres round, its floor level with
    /// the ground at both mouths. Answers the height of its middle.
    fn dig(self: *Fixture, from: f32, to: f32, z: f32) !f32 {
        // A dig answers for the chunks a camera wants.
        self.session.flushProcgen(null);
        const axis = @min(self.groundAt(from, z), self.groundAt(to, z)) + 1.9;
        var x = from;
        while (x <= to) : (x += 1) {
            const dug = try procgen_ops.edit(self.session, .{ .entity = self.cave, .op = .dig, .center = .{ x, axis, z }, .radius = 2.1 });
            try expect(dug.chunks > 0);
        }
        return axis;
    }
};

test "terrain_window: a volume that cuts the terrain is the ground in its square, and the map is around it" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const window = fixture.instance().window orelse return error.TestUnexpectedResult;
    try expectEqual(fixture.land, fixture.instance().terrain);
    try expect(window.opening.quads >= 64 and window.opening.quads <= 80);
    try fixture.session.ops().setPlayState(.playing);
    for (0..40) |_| try fixture.session.ops().step(1);
    const edge = fixture.edges();
    var random = std.Random.DefaultPrng.init(5);
    var counts = [2]usize{ 0, 0 };
    var worst: f32 = 0;
    for (0..1500) |_| {
        const x = edge[0] - 12 + random.random().float(f32) * (edge[2] - edge[0] + 24);
        const z = edge[1] - 12 + random.random().float(f32) * (edge[3] - edge[1] + 24);
        const inside = x > edge[0] and x < edge[2] and z > edge[1] and z < edge[3];
        const hit = fixture.down(x, z) orelse {
            std.debug.print("no ground at {d} {d}\n", .{ x, z });
            return error.TestUnexpectedResult;
        };
        // A strip of the map goes on under the volume's edge, and the volume's
        // under the map's.
        const near = @min(@min(@abs(x - edge[0]), @abs(x - edge[2])), @min(@abs(z - edge[1]), @abs(z - edge[3]))) < 0.05;
        if (!near) try expectEqual(@as(u64, if (inside) fixture.cave else fixture.land), hit.entity);
        counts[@intFromBool(inside)] += 1;
        worst = @max(worst, @abs(hit.y - fixture.groundAt(x, z)));
    }
    try expect(counts[0] > 300 and counts[1] > 300);
    errdefer std.debug.print("the ground is {d} m off the map's\n", .{worst});
    // The far corners of the square are a few cells wide.
    try expect(worst < 0.2);
}

test "terrain_window: a ray exactly on the line the two grounds meet at finds the ground, at every sample and between" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    for (0..40) |_| try fixture.session.ops().step(1);
    const edge = fixture.edges();
    const quads = fixture.instance().window.?.opening.quads;
    var missed: usize = 0;
    var step: f32 = 0;
    for (0..4) |line| for (0..quads * 4 + 1) |part| {
        const along = @as(f32, @floatFromInt(part)) * 0.25;
        for ([_]f32{ -0.02, -1e-4, -1e-5, 0, 1e-5, 1e-4, 0.02 }) |off| {
            const across = edge[line] + off;
            const x = if (line % 2 == 0) across else edge[0] + along;
            const z = if (line % 2 == 0) edge[1] + along else across;
            const hit = fixture.down(x, z) orelse {
                missed += 1;
                continue;
            };
            step = @max(step, @abs(hit.y - fixture.groundAt(x, z)));
        }
    };
    errdefer std.debug.print("{d} rays found no ground, and it was {d} m off\n", .{ missed, step });
    try expectEqual(@as(usize, 0), missed);
    // Two centimetres a metre in is where one goes under the other.
    try expect(step < 0.012);
}

test "terrain_window: nothing falls along the line, at its corners or in the square, and what lands there lies on the map's ground" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const edge = fixture.edges();
    var balls: std.ArrayList(api.Entity) = .empty;
    defer balls.deinit(allocator);
    for (0..4) |line| for (0..14) |index| {
        const along = @as(f32, @floatFromInt(index)) * (edge[2] - edge[0]) / 13;
        const off = @as(f32, @floatFromInt(@as(i32, @intCast(index % 3)) - 1)) * 0.11;
        const x = if (line % 2 == 0) edge[line] + off else edge[0] + along;
        const z = if (line % 2 == 0) edge[1] + along else edge[line] + off;
        try balls.append(allocator, try fixture.ball(x, z, 9, 0.15));
    };
    for (0..36) |index| {
        const x = edge[0] + 3 + @as(f32, @floatFromInt(index % 6)) * 12;
        const z = edge[1] + 3 + @as(f32, @floatFromInt(index / 6)) * 12;
        try balls.append(allocator, try fixture.ball(@min(x, edge[2] - 1), @min(z, edge[3] - 1), 9, 0.15));
    }
    try fixture.session.ops().setPlayState(.playing);
    var lowest: f32 = 100;
    for (0..240) |_| {
        try fixture.session.ops().step(1);
        for (balls.items) |ball| {
            const now = fixture.at(ball);
            lowest = @min(lowest, now[1] - fixture.groundAt(now[0], now[2]));
        }
    }
    errdefer std.debug.print("a ball of 15 cm was {d} m over the map's ground\n", .{lowest});
    try expect(lowest > 0.02);
}

/// In at one mouth of a tunnel and out at the other, with the camera `away` metres
/// from it along the ridge.
fn walkThrough(away: f32) !void {
    var fixture = try Fixture.init(try ridge(0), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const centre = fixture.inWorld(middle);
    const axis = try fixture.dig(centre[0] - 24, centre[0] + 24, centre[1]);
    const camera = session.findEntityByName("Camera").?;
    session.world.getComponentMut(camera, Transform).?.position[2] += away;
    const edge = fixture.edges();
    // From five metres outside the square to five metres past it.
    const walker = try fixture.walker(edge[0] - 5, centre[1]);
    try session.ops().setPlayState(.playing);
    for (0..30) |_| try session.ops().step(1);
    const stands = fixture.at(walker)[1] - fixture.groundAt(edge[0] - 5, centre[1]);
    var dark: usize = 0;
    var jump: f32 = 0;
    var before = fixture.at(walker);
    for (0..60 * 40) |_| {
        const now = fixture.at(walker);
        if (now[0] > edge[2] + 5) break;
        // Straight on, whatever the floor's round does to it.
        _ = session.physics.?.move(walker, math.vec3(4, 0, (centre[1] - now[2]) * 3));
        try session.ops().step(1);
        const after = fixture.at(walker);
        const ground = fixture.groundAt(after[0], after[2]);
        const outside = after[0] < centre[0] - 27 or after[0] > centre[0] + 27;
        if (outside) {
            jump = @max(jump, @abs(after[1] - before[1]));
            try std.testing.expectApproxEqAbs(ground + stands, after[1], 0.05);
        } else {
            // On the tunnel's floor, and the hill is over it: looked for from
            // over the walker's head.
            try expect(after[1] > axis - 2.1 + stands - 0.25 and after[1] < axis + 1);
            if (session.physics.?.raycast(math.vec3(after[0], after[1] + stands + 0.1, after[2]), math.vec3(0, 1, 0), 30)) |roof| {
                if (ground > roof.point[1] + 0.5) dark += 1;
            }
        }
        before = after;
    }
    errdefer std.debug.print("with the camera {d} m off it came to {any}, {d} ticks in the dark, and the steepest tick outside was {d} m\n", .{ away, fixture.at(walker), dark, jump });
    try expect(fixture.at(walker)[0] > edge[2] + 5);
    // Twenty metres of roof at four metres a second.
    try expect(dark > 240);
    try expect(jump < 0.03);
}

test "terrain_window: a tunnel through the ridge is walked in at one mouth and out at the other, over both lines" {
    try walkThrough(0);
}

test "terrain_window: the tunnel is walked by someone no camera is near" {
    try walkThrough(150);
}

test "terrain_window: level ground stays level over the line and over the chunks' borders, for a character and a ball" {
    var fixture = try Fixture.init(try level(), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const edge = fixture.edges();
    const z = fixture.inWorld(middle)[1] + 0.3;
    const walker = try fixture.walker(edge[0] - 3, z);
    const ball = try fixture.ball(edge[0] - 3, z + 4, 0.5, 0.5);
    try session.ops().setPlayState(.playing);
    for (0..40) |_| try session.ops().step(1);
    const rest = [2]f32{ fixture.at(walker)[1], fixture.at(ball)[1] };
    try expect(session.physics.?.setVelocity(ball, math.vec3(6, 0, 0)));
    var off = [2]f32{ 0, 0 };
    for (0..360) |_| {
        _ = session.physics.?.move(walker, math.vec3(5, 0, 0));
        try session.ops().step(1);
        off[0] = @max(off[0], @abs(fixture.at(walker)[1] - rest[0]));
        off[1] = @max(off[1], @abs(fixture.at(ball)[1] - rest[1]));
    }
    errdefer std.debug.print("the character left its height by {d} m, the ball by {d} m; they came to {any} and {any}\n", .{ off[0], off[1], fixture.at(walker), fixture.at(ball) });
    try expect(fixture.at(walker)[0] > edge[0] + 20 and fixture.at(ball)[0] > edge[0] + 10);
    try expect(off[0] < 0.001);
    try expect(off[1] < 0.005);
}

test "terrain_window: a hole beside the line has a wall there, and nothing falls out of it" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const edge = fixture.edges();
    const z = fixture.inWorld(middle)[1] + 9;
    const ground = fixture.groundAt(edge[0], z);
    try session.ops().setPlayState(.playing);
    // Until all of it stands: a ray between two ticks meets what does.
    for (0..40) |_| try session.ops().step(1);
    const dug = try procgen_ops.edit(session, .{ .entity = fixture.cave, .op = .dig, .center = .{ edge[0], ground, z }, .radius = 6 });
    try expect(dug.chunks > 0);
    // Solid for the ray cast right after it: the map outside, a step of ground
    // inside, then the hole.
    try std.testing.expectApproxEqAbs(fixture.groundAt(edge[0] - 1, z), fixture.down(edge[0] - 1, z).?.y, 0.02);
    try std.testing.expectApproxEqAbs(fixture.groundAt(edge[0] + 0.6, z), fixture.down(edge[0] + 0.6, z).?.y, 0.03);
    try expect(fixture.down(edge[0] + 3, z).?.y < ground - 4);
    const wall = session.physics.?.raycast(math.vec3(edge[0] + 3.5, ground - 2, z), math.vec3(-1, 0, 0), 20) orelse return error.TestUnexpectedResult;
    try expect(wall.point[0] > edge[0] + 0.9 and wall.point[0] < edge[0] + 2.2);
    var balls: [9]api.Entity = undefined;
    for (&balls, 0..) |*ball, index| ball.* = try fixture.ball(edge[0] - 1 + @as(f32, @floatFromInt(index)) * 0.8, z + 0.2, 2, 0.2);
    for (0..240) |_| try session.ops().step(1);
    for (balls) |ball| try expect(fixture.at(ball)[1] > ground - 6.3);
}

test "terrain_window: the same game whatever its host draws, and on one thread, three and eight" {
    var first: ?u64 = null;
    for ([_]struct { threads: u32, drawn: bool }{ .{ .threads = 1, .drawn = false }, .{ .threads = 3, .drawn = true }, .{ .threads = 8, .drawn = false } }) |host| {
        var fixture = try Fixture.init(try ridge(0.4), cave_settings);
        defer fixture.deinit();
        const session = fixture.session;
        session.procgen.threads = host.threads;
        const centre = fixture.inWorld(middle);
        _ = try fixture.dig(centre[0] - 24, centre[0] - 10, centre[1]);
        const edge = fixture.edges();
        var balls: [12]api.Entity = undefined;
        for (&balls, 0..) |*ball, index| ball.* = try fixture.ball(edge[0] - 2 + @as(f32, @floatFromInt(index)) * 1.7, centre[1] + 0.4, 6, 0.3);
        try session.ops().setPlayState(.playing);
        var hasher = std.hash.Wyhash.init(1);
        for (0..200) |_| {
            if (host.drawn) _ = session.pump();
            try session.ops().step(1);
            for (balls) |ball| hasher.update(std.mem.asBytes(&fixture.at(ball)));
        }
        const seen = hasher.final();
        if (first) |before| try expectEqual(before, seen) else first = seen;
    }
}

test "terrain_window: a script and a crowd find the ground there is: down in a pit, on what was heaped, over a tunnel" {
    var fixture = try Fixture.init(try ridge(1), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const at = fixture.inWorld(middle);
    const pit = [2]f32{ at[0] - 20, at[1] - 12 };
    const mound = [2]f32{ at[0] + 18, at[1] + 14 };
    _ = try fixture.dig(at[0] - 26, at[0] + 26, at[1]);
    _ = try procgen_ops.edit(session, .{ .entity = fixture.cave, .op = .dig, .center = .{ pit[0], fixture.groundAt(pit[0], pit[1]), pit[1] }, .radius = 4 });
    _ = try procgen_ops.edit(session, .{ .entity = fixture.cave, .op = .fill, .center = .{ mound[0], fixture.groundAt(mound[0], mound[1]), mound[1] }, .radius = 3 });
    session.flushProcgen(null);
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    // Beside the window, on ground nobody touched, over the tunnel, in the pit and
    // on its wall, on the mound.
    const edge = fixture.edges();
    const places = [_][2]f32{ .{ edge[0] - 5, at[1] }, .{ at[0] - 3, at[1] + 20 }, .{ at[0], at[1] }, pit, .{ pit[0] + 3, pit[1] }, mound };
    const own = [_]bool{ true, true, true, false, false, false };
    const crowd = procgen_ops.crowdGroundHook(session).?;
    for (places, own, 0..) |place, is_map, index| {
        errdefer std.debug.print("place {d} at {any}\n", .{ index, place });
        var source: [320]u8 = undefined;
        var result = try session.ops().runLua(allocator, .{ .source = try std.fmt.bufPrint(&source,
            \\local normal = zigame.terrain.normal({d}, {d})
            \\return {{ height = zigame.terrain.height({d}, {d}), x = normal.x, y = normal.y, z = normal.z }}
        , .{ place[0], place[1], place[0], place[1] }) });
        defer result.deinit();
        try std.testing.expectEqualStrings("", result.err);
        const Said = struct { height: f32, x: f32, y: f32, z: f32 };
        const said = try std.json.parseFromSlice(Said, allocator, result.value_json, .{});
        defer said.deinit();
        const height = said.value.height;
        // What a ray from above finds.
        const hit = session.physics.?.raycast(math.vec3(place[0], 60, place[1]), math.vec3(0, -1, 0), 120) orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("a script was told {any}, a ray found {any} facing {any}\n", .{ said.value, hit.point, hit.normal });
        // As far off as the triangles are from what was dug, measured across them.
        try std.testing.expectApproxEqAbs(hit.point[1] * hit.normal[1], height * hit.normal[1], @as(f32, if (is_map) 0.02 else 0.12));
        try expect(hit.normal[0] * said.value.x + hit.normal[1] * said.value.y + hit.normal[2] * said.value.z > 0.93);
        try expectEqual(is_map, @abs(height - fixture.groundAt(place[0], place[1])) < 1e-3);
        try std.testing.expectApproxEqAbs(height, crowd.heightAt(crowd.ctx, place[0], place[1], 0).?, 1e-4);
    }
}

test "terrain_window: an agent's Lua finds the ground between two ticks, from the first one on, and the game goes on as if nobody asked" {
    var first: ?u64 = null;
    for ([_]bool{ false, true }) |asked| {
        var fixture = try Fixture.init(try ridge(0.4), cave_settings);
        defer fixture.deinit();
        const session = fixture.session;
        const centre = fixture.inWorld(middle);
        const place = [2]f32{ centre[0] + 20, centre[1] + 14 };
        const ball = try fixture.ball(centre[0] - 9, centre[1] - 6, 3, 0.4);
        try session.ops().setPlayState(.playing);
        var hasher = std.hash.Wyhash.init(1);
        for (0..60) |tick| {
            if (tick == 30) try session.ops().setPlayState(.paused);
            try session.ops().step(1);
            hasher.update(std.mem.asBytes(&fixture.at(ball)));
            if (!asked) continue;
            var source: [320]u8 = undefined;
            var result = try session.agentOps().runLua(allocator, .{ .source = try std.fmt.bufPrint(&source,
                \\local hit = zigame.physics.raycast({{x = {d}, y = 60, z = {d}}}, {{x = 0, y = -1, z = 0}}, 120)
                \\return hit and hit.point.y or -1000
            , .{ place[0], place[1] }) });
            defer result.deinit();
            errdefer std.debug.print("after tick {d} the ray answered {s} {s}\n", .{ tick, result.value_json, result.err });
            try std.testing.expectApproxEqAbs(fixture.groundAt(place[0], place[1]), try std.fmt.parseFloat(f32, result.value_json), 0.02);
        }
        const seen = hasher.final();
        if (first) |before| try expectEqual(before, seen) else first = seen;
    }
}

test "terrain_window: beside its square a cave answers for no ground, and the next world there is does" {
    var fixture = try Fixture.init(try ridge(1), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const at = fixture.inWorld(middle);
    const edge = fixture.edges();
    // Over its square, from however high, and from in the rock at its corner.
    for ([_][3]f32{ .{ at[0] + 9, 30, at[1] + 4 }, .{ at[0] + 9, 900, at[1] + 4 }, .{ edge[0] + 0.5, -3, edge[1] + 0.5 } }) |point| {
        errdefer std.debug.print("in the square, at {any}\n", .{point});
        const ground = procgen_ops.scriptGround(session, point) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(fixture.groundAt(point[0], point[2]), ground[1], 0.02);
        try expect(procgen_ops.scriptNormal(session, point) != null);
        try expect(procgen_ops.scriptBiome(session, point) != null);
    }
    // Beside it the landscape is no world of its kind: right there, far off, and off the map.
    const beside = [_][3]f32{ .{ edge[0] - 0.5, 30, at[1] }, .{ edge[2] + 30, 10, edge[3] + 30 }, .{ 3000, 20, 3000 } };
    for (beside) |point| {
        errdefer std.debug.print("beside the square, at {any}\n", .{point});
        try expect(procgen_ops.scriptGround(session, point) == null);
        try expect(procgen_ops.scriptNormal(session, point) == null);
        try expect(procgen_ops.scriptBiome(session, point) == null);
        try expect(procgen_ops.scriptUp(session, point) == null);
    }
    // One that stands by itself, deep down: from high over it the cave's middle is nearer.
    const deep = [2]f32{ edge[2] + 60, at[1] };
    var text: [256]u8 = undefined;
    _ = try session.ops().spawn(.{ .name = "Deep", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},-90,{d}]}},\"TerrainVolume\":{{\"size\":[40,30,40],\"max_height\":4,\"resolution\":8,\"detail\":3}}}}", .{ deep[0], deep[1] }) });
    const ground = procgen_ops.scriptGround(session, .{ deep[0], 300, deep[1] }) orelse return error.TestUnexpectedResult;
    errdefer std.debug.print("its ground is at {any}\n", .{ground});
    try std.testing.expectApproxEqAbs(@as(f32, -90), ground[1], 4.5);
    for (beside) |point| try expect(procgen_ops.scriptGround(session, point) == null);
}

test "terrain_window: a crowd asks for the ground of its whole field and the volumes are looked over once" {
    var fixture = try Fixture.init(try ridge(1), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const at = fixture.inWorld(middle);
    _ = try fixture.dig(at[0] - 26, at[0] + 26, at[1]);
    session.flushProcgen(null);
    const crowd = procgen_ops.crowdGroundHook(session).?;
    const before = session.procgen.windows.looks;
    _ = crowd.signature(crowd.ctx);
    for (0..400) |index| {
        const x = at[0] - 40 + 4 * @as(f32, @floatFromInt(index % 20));
        const z = at[1] - 40 + 4 * @as(f32, @floatFromInt(index / 20));
        try expect(crowd.heightAt(crowd.ctx, x, z, 0) != null);
    }
    try expectEqual(before + 1, session.procgen.windows.looks);
}

test "terrain_window: a moved origin takes the landscape and its cave along, and neither is made anew" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const centre = fixture.inWorld(middle);
    _ = try fixture.dig(centre[0] - 24, centre[0] + 24, centre[1]);
    _ = try session.ops().spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{\"cell\":64,\"threshold\":125}}" });
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    session.world.getComponentMut(camera, Transform).?.position[0] = 120;
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    const instance = fixture.instance();
    const serial = instance.serial;
    const window = instance.window.?;
    const builds = instance.world.stats().chunk_builds;
    const edge = fixture.edges();
    // On the map, on the line, on the hill over the tunnel, and in it.
    const places = [_][2]f32{ .{ edge[0] - 3, centre[1] }, .{ edge[0], centre[1] + 6.2 }, .{ centre[0], centre[1] }, .{ centre[0] - 22, centre[1] } };
    var before: [places.len]f32 = undefined;
    for (places, &before) |place, *height| height.* = (fixture.down(place[0], place[1]) orelse return error.TestUnexpectedResult).y;
    session.world.getComponentMut(camera, Transform).?.position[0] = 126;
    const high = fixture.at(camera)[1];
    try session.ops().step(1);
    try std.testing.expectApproxEqAbs(@as(f32, -2), fixture.at(camera)[0], 0.01);
    const down = high - fixture.at(camera)[1];
    try session.ops().step(60);
    try expectEqual(serial, fixture.instance().serial);
    try expectEqual(window, fixture.instance().window.?);
    // The camera wants a few chunks more from where it is now, no more than that.
    try expect(fixture.instance().world.stats().chunk_builds - builds < 40);
    for (places, before) |place, height| {
        try std.testing.expectApproxEqAbs(height - down, (fixture.down(place[0] - 128, place[1]) orelse return error.TestUnexpectedResult).y, 0.01);
    }
}

test "terrain_window: a cave that moves while the game plays is said once a game, with the time the map's collision took" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    const maps = &session.procgen.height_maps;
    try session.ops().setPlayState(.playing);
    // One that is in the scene is nothing to say, nor is a dig in it.
    try session.ops().step(2);
    _ = try procgen_ops.edit(session, .{ .entity = fixture.cave, .op = .dig, .center = fixture.at(fixture.cave), .radius = 3 });
    try session.ops().step(2);
    try expect(maps.stood_still_ms == null);
    session.world.getComponentMut(fixture.cave, Transform).?.position[0] += 32;
    try session.ops().step(1);
    const told = maps.stood_still_ms orelse return error.TestUnexpectedResult;
    try expect(told > 0);
    session.world.getComponentMut(fixture.cave, Transform).?.position[0] -= 48;
    try session.ops().step(1);
    try expectEqual(told, maps.stood_still_ms.?);
    // The next game says it again.
    try session.ops().setPlayState(.stopped);
    _ = session.pump();
    try expect(maps.stood_still_ms == null);
}

test "terrain_window: a volume that cannot be set in stands by itself, and the map stays whole" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    try expect(fixture.instance().window != null);
    const cave = fixture.cave;
    const place = session.world.getComponent(cave, Transform).?.*;
    const Case = enum { turned, scaled, off_the_map, no_map };
    for ([_]Case{ .turned, .scaled, .off_the_map, .no_map }) |case| {
        const transform = session.world.getComponentMut(cave, Transform).?;
        transform.* = place;
        switch (case) {
            .turned => transform.rotation = .{ 0, @sin(0.01), 0, @cos(0.01) },
            .scaled => transform.scale = math.vec3(2, 2, 2),
            .off_the_map => transform.position[0] += 400,
            .no_map => session.world.getComponentMut(fixture.land, components.Terrain).?.setHeightmap(""),
        }
        try expect(fixture.instance().window == null);
        if (case == .no_map) continue;
        try session.ops().setPlayState(.playing);
        try session.ops().step(1);
        const edge = fixture.inWorld(.{ -60, 40 });
        try std.testing.expectApproxEqAbs(fixture.groundAt(edge[0], edge[1]), fixture.down(edge[0], edge[1]).?.y, 0.02);
        try session.ops().setPlayState(.stopped);
    }
    session.world.getComponentMut(fixture.land, components.Terrain).?.setHeightmap("land.r16");
    session.world.getComponentMut(cave, Transform).?.* = place;
    try expect(fixture.instance().window != null);
    // Over another's square there is no second one; beside it there is.
    const over = try fixture.volume(.{ middle[0] + 30, middle[1] }, cave_settings);
    const beside = try fixture.volume(.{ middle[0] + 100, middle[1] }, "\"size\":[20,20,20],\"cuts_terrain\":true");
    procgen_ops.sync(session);
    try expect(session.procgen.registry.get(over).?.window == null);
    try expect(session.procgen.registry.get(beside).?.window != null);
    try expect(fixture.instance().window != null);
    // And whoever asks is told which is which.
    const rows = try session.ops().planetStats(allocator, .{});
    defer Session.freePlanetStats(allocator, rows);
    try expectEqual(@as(usize, 3), rows.len);
    for (rows) |row| try expectEqual(if (row.entity == over) null else @as(?api.Entity, fixture.land), row.terrain);
}

test "terrain_window: turned with the terrain it is set in as well, and a volume with no collision leaves the map solid" {
    var fixture = try Fixture.init(try ridge(0.4), cave_settings);
    defer fixture.deinit();
    const session = fixture.session;
    // Both a third of a turn about the terrain's middle.
    const turn = math.Quat{ 0, @sin(0.35), 0, @cos(0.35) };
    session.world.getComponentMut(fixture.land, Transform).?.rotation = turn;
    const zm = @import("zmath");
    const transform = session.world.getComponentMut(fixture.cave, Transform).?;
    const away = zm.rotate(turn, transform.position - math.vec3(land_place[0], land_place[1], land_place[2]));
    transform.position = away + math.vec3(land_place[0], land_place[1], land_place[2]);
    transform.rotation = turn;
    const window = fixture.instance().window orelse return error.TestUnexpectedResult;
    const place = transform.position;
    try session.ops().setPlayState(.playing);
    for (0..40) |_| try session.ops().step(1);
    const spots = [_][2]f32{ .{ 0, 0 }, .{ 12, -9 }, .{ window.base[0], 5.5 }, .{ window.base[0] - 2, 3 } };
    for (spots) |spot| {
        const world_spot = place + zm.rotate(turn, math.vec3(spot[0], 0, spot[1]));
        const hit = fixture.down(world_spot[0], world_spot[2]) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(window.heightAt(spot[0], spot[1]) + place[1], hit.y, 0.03);
    }
    try session.ops().setPlayState(.stopped);
    session.world.getComponentMut(fixture.cave, components.TerrainVolume).?.collision = false;
    try session.ops().setPlayState(.playing);
    for (0..5) |_| try session.ops().step(1);
    try expectEqual(@as(u64, fixture.land), fixture.down(place[0], place[2]).?.entity);
}

/// The cave is in the landscape, and its ground is at the height the map has there.
fn expectSetIn(fixture: *Fixture) !void {
    const centre = fixture.inWorld(middle);
    const place = fixture.at(fixture.cave);
    const window = fixture.instance().window orelse return error.TestUnexpectedResult;
    const high = window.heightAt(centre[0] - place[0], centre[1] - place[2]) + place[1];
    try std.testing.expectApproxEqAbs(fixture.groundAt(centre[0], centre[1]), high, 0.05);
}

const Change = enum { lod_distance, seed, max_height, size, taken_off, destroyed };

/// Another value each `round`.
fn make(change: Change, fixture: *Fixture, round: u8) void {
    const world = &fixture.session.world;
    switch (change) {
        .taken_off => return world.removeComponent(fixture.cave, components.TerrainVolume),
        .destroyed => return world.destroyEntity(fixture.cave),
        else => {},
    }
    const cave = world.getComponentMut(fixture.cave, components.TerrainVolume).?;
    switch (change) {
        .lod_distance => cave.lod_distance = 2 + 0.5 * @as(f32, @floatFromInt(round)),
        .seed => cave.seed = 9 + @as(i32, round),
        .max_height => cave.max_height = 5 + @as(f32, @floatFromInt(round)),
        .size => cave.size[1] = 40 + 4 * @as(f32, @floatFromInt(round)),
        .taken_off, .destroyed => unreachable,
    }
}

test "terrain_window: a cave stays set in whatever is changed of it, before the game and while it plays" {
    for ([_]bool{ false, true }) |plays| for ([_]Change{ .lod_distance, .seed, .max_height, .size }) |change| {
        errdefer std.debug.print("{t}, playing: {}\n", .{ change, plays });
        var fixture = try Fixture.init(try ridge(0.4), cave_settings);
        defer fixture.deinit();
        const session = fixture.session;
        if (plays) {
            try session.ops().setPlayState(.playing);
            try session.ops().step(2);
        } else _ = session.pump();
        try expectSetIn(&fixture);
        // What was made anew is made anew once more.
        for (0..2) |round| {
            make(change, &fixture, @intCast(round));
            if (plays) try session.ops().step(2) else _ = session.pump();
            try expectSetIn(&fixture);
        }
    };
}

test "terrain_window: a match that goes back has the cave it had, whatever a guess did to it" {
    for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("the guess: {t}\n", .{change});
        var fixture = try Fixture.init(try ridge(0.4), cave_settings);
        defer fixture.deinit();
        const session = fixture.session;
        try session.ops().setPlayState(.playing);
        try session.ops().step(4);
        try expectSetIn(&fixture);
        const save = try StateSnapshot.capture(allocator, session);
        defer save.destroy(session);
        for (0..2) |round| {
            make(change, &fixture, @intCast(round));
            try session.ops().step(3);
            try save.restore(session);
            try expectSetIn(&fixture);
            try session.ops().step(3);
            try expectSetIn(&fixture);
        }
    }
}
