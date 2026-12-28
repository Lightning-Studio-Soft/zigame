//! What grows on a landscape, as a game meets it (docs/PHYSICS.md → "What grows,
//! solid"): a ball stops at a trunk and rolls through what is not solid; a ray meets
//! every shape where it is drawn; only what something moving may touch stands; a
//! tree goes with the ground it stood on; and the game is the same on every host and
//! thread count.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const solid_growth_ops = @import("solid_growth_ops.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const scatter = @import("../terrain/scatter.zig");
const physics = @import("../physics/physics.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const steady_memory = @import("../util/steady_memory.zig");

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
const straight = "\"position\":[10.25,-5.5,20.75]";
const turned = "\"position\":[10.25,-5.5,20.75],\"rotation\":[0.0500068,0.3800515,-0.0300041,0.9231251]";

/// Level ground ten metres up.
fn level() !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    @memset(samples, 16384);
    return HeightMap.init(allocator, side, samples);
}

fn hills() !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    for (0..side) |row| for (0..side) |column| {
        const x = @as(f32, @floatFromInt(column)) - 128;
        const z = @as(f32, @floatFromInt(row)) - 128;
        samples[row * side + column] = @intFromFloat(@round((14 + 5 * @sin(x * 0.05) + 4 * @cos(z * 0.07)) / scale.height * 65535));
    };
    return HeightMap.init(allocator, side, samples);
}

/// One thing a metre or two across every eight metres and more.
fn ruleText(buffer: []u8, mesh: []const u8, more: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"mesh\":\"{s}\",\"density\":0.008,\"spacing\":9,\"slope_max\":90,\"scale_jitter\":0.3,{s}}}", .{ mesh, more });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    map: HeightMap,
    land: api.Entity,

    fn init(map: HeightMap, place: []const u8, rules: []const u8) !Fixture {
        var owned = map;
        errdefer owned.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "wood" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "wood", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "wood/assets");
        const bytes = try allocator.alloc(u8, owned.samples.len * 2);
        defer allocator.free(bytes);
        for (owned.samples, 0..) |sample, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], sample, .little);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wood/assets/land.r16", .data = bytes });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var self = Fixture{ .tmp = tmp, .root = root, .session = session, .map = owned, .land = undefined };
        const text = try std.fmt.allocPrint(allocator, "{{\"Transform\":{{{s}}},\"Terrain\":{{\"size\":256,\"height\":40,\"heightmap\":\"land.r16\"}},\"TerrainScatter\":{{\"rules\":[{s}]}}}}", .{ place, rules });
        defer allocator.free(text);
        self.land = try session.ops().spawn(.{ .name = "Land", .components_json = text });
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.map.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn at(self: *Fixture, entity: api.Entity) [3]f32 {
        const position = self.session.world.getComponent(entity, Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }

    /// Every place of a rule, on the whole map.
    fn places(self: *Fixture, rule: usize) ![]scatter.Placed {
        var placed: std.ArrayList(scatter.Placed) = .empty;
        errdefer placed.deinit(allocator);
        const set = self.session.world.getComponent(self.land, components.TerrainScatter).?;
        const across = scatter.cellsAcross(scale);
        for (0..across) |row| for (0..across) |column| {
            try scatter.place(allocator, .{ .map = &self.map, .scale = scale }, &set.used()[rule], null, @intCast(rule), @intCast(column), @intCast(row), &placed);
        };
        return placed.toOwnedSlice(allocator);
    }

    fn inWorld(self: *Fixture, point: [3]f32) [3]f32 {
        const transform = self.session.world.getComponent(self.land, Transform).?;
        const moved = zm.rotate(transform.rotation, math.vec3(point[0] * transform.scale[0], point[1] * transform.scale[1], point[2] * transform.scale[2])) + transform.position;
        return .{ moved[0], moved[1], moved[2] };
    }

    fn inLand(self: *Fixture, point: [3]f32) [3]f32 {
        const transform = self.session.world.getComponent(self.land, Transform).?;
        const back = zm.rotate(zm.conjugate(transform.rotation), math.vec3(point[0], point[1], point[2]) - transform.position);
        return .{ back[0] / transform.scale[0], back[1] / transform.scale[1], back[2] / transform.scale[2] };
    }

    fn ball(self: *Fixture, place: [3]f32, radius: f32) !api.Entity {
        var text: [320]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":{d}}}}}", .{ place[0], place[1], place[2], radius }) });
    }

    /// Have a ball be somewhere else, as wide as `radius`, in a physics world that has
    /// nothing in it yet.
    fn comeTo(self: *Fixture, body: api.Entity, place: [3]f32, radius: f32) !void {
        const session = self.session;
        session.world.getComponentMut(body, Transform).?.position = math.vec3(place[0], place[1], place[2]);
        session.world.getComponentMut(body, components.Collider).?.radius = radius;
        session.physics.?.reset();
        solid_growth_ops.fell(session);
        try expect(solid_growth_ops.tick(session));
        session.physics.?.sync(&session.world);
    }

    /// And what grows near it stand.
    fn standNear(self: *Fixture, body: api.Entity, place: [3]f32, radius: f32) !void {
        try self.comeTo(body, place, radius);
        solid_growth_ops.beforeStep(self.session, physics.fixed_dt);
    }

    fn standing(self: *Fixture) u32 {
        return self.session.procgen.growth.bodyCount(self.land);
    }
};

/// The place nearest to the middle of the land.
fn nearestMiddle(placed: []const scatter.Placed) scatter.Placed {
    var best = placed[0];
    for (placed) |place| {
        if (@abs(place.position[0]) + @abs(place.position[2]) < @abs(best.position[0]) + @abs(best.position[2])) best = place;
    }
    return best;
}

test "ModelScatter: only a nearby copy stands, independently of the camera and draw distance" {
    var fixture = try Fixture.init(try level(), straight, "");
    defer fixture.deinit();
    const session = fixture.session;
    const mesh = try @import("../assets/fixtures.zig").boxGlb(allocator, .{ 2, 1, 2 });
    defer allocator.free(mesh);
    try session.project.writeFile("assets/rock.glb", mesh);
    var records: [92]u8 = @splat(0);
    @memcpy(records[0..12], "ZPLC\x01\x00\x00\x00\x02\x00\x00\x00");
    for ([_]f32{ 20, 500 }, 0..) |x, index| {
        for ([_]f32{ x, 12, 0, 0, 0, 0, 1, 1, 2, 1 }, 0..) |number, field| {
            std.mem.writeInt(u32, records[12 + index * 40 + field * 4 ..][0..4], @bitCast(number), .little);
        }
    }
    try session.project.writeFile("assets/rocks.places", &records);
    const rocks = try session.ops().spawn(.{ .name = "Rocks", .components_json =
        \\{"Transform":{"position":[5,0,0]},"ModelScatter":{"mesh":"assets/rock.glb","places":"assets/rocks.places","solid":true,"draw_distance":1}}
    });
    const walker = try session.ops().spawn(.{ .name = "Walker", .components_json =
        \\{"Transform":{"position":[25,17,0]},"CharacterBody":{}}
    });
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    _ = try session.ops().spawn(.{ .name = "Origin", .components_json =
        \\{"FloatingOrigin":{"cell":64,"threshold":125}}
    });
    try session.ops().setPlayState(.playing);
    try session.ops().step(120);
    try expectEqual(1, session.procgen.model_solids.active.count());
    try expect(session.physics.?.isGrounded(walker) orelse false);
    try std.testing.expectApproxEqAbs(@as(f32, 14.9), fixture.at(walker)[1], 0.12);
    session.world.getComponentMut(camera, Transform).?.position = math.vec3(505, 15, 0);
    try session.ops().step(60);
    try std.testing.expectApproxEqAbs(@as(f32, 25 - 512), fixture.at(walker)[0], 0.02);
    try std.testing.expectApproxEqAbs(@as(f32, 14.9), fixture.at(walker)[1], 0.12);
    try expectEqual(1, session.procgen.model_solids.active.count());
    try expect(session.physics.?.isGrounded(walker) orelse false);
    session.world.getComponentMut(rocks, components.ModelScatter).?.solid = false;
    try session.ops().step(100);
    try expectEqual(0, session.procgen.model_solids.active.count());
    try expect(fixture.at(walker)[1] < 8);
}

test "ModelScatter: a solid model rule uses its node offset at the generated place" {
    var fixture = try Fixture.init(try level(), straight,
        \\{"mesh":"assets/post.glb","density":0.004,"spacing":14,"scale":[1,2,1],"scale_jitter":0,"solid":"whole"}
    );
    defer fixture.deinit();
    const session = fixture.session;
    const model = try @import("../assets/fixtures.zig").boxGlbAt(allocator, .{ 1, 1, 1 }, .{ 0, 1, 0 });
    defer allocator.free(model);
    try session.project.writeFile("assets/post.glb", model);
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const at = fixture.inWorld(nearestMiddle(placed).position);
    const ball = try fixture.ball(.{ at[0], at[1] + 5, at[2] }, 0.4);
    try session.ops().setPlayState(.playing);
    try session.ops().step(90);
    try std.testing.expectApproxEqAbs(at[1] + 4.4, fixture.at(ball)[1], 0.03);
}

test "solid_growth: a ball stops at a trunk, and rolls through what is not solid" {
    for ([_][]const u8{ "\"solid\":\"trunk\",\"trunk_width\":0.8", "\"solid\":\"none\"" }, [_]bool{ true, false }) |solid, stops| {
        var buffer: [256]u8 = undefined;
        var more: [128]u8 = undefined;
        var fixture = try Fixture.init(try level(), straight, try ruleText(&buffer, "cone", try std.fmt.bufPrint(&more, "\"scale\":[3,8,3],{s}", .{solid})));
        defer fixture.deinit();
        const session = fixture.session;
        const placed = try fixture.places(0);
        defer allocator.free(placed);
        const tree = fixture.inWorld(nearestMiddle(placed).position);
        const ball = try fixture.ball(.{ tree[0] - 4, tree[1] + 0.3, tree[2] }, 0.3);
        try session.ops().setPlayState(.playing);
        try session.ops().step(10);
        try expect(session.physics.?.setVelocity(ball, math.vec3(6, 0, 0)));
        var furthest: f32 = -100;
        for (0..90) |_| {
            try session.ops().step(1);
            furthest = @max(furthest, fixture.at(ball)[0] - tree[0]);
        }
        errdefer std.debug.print("solid {}: the ball came to {d} m past the middle of the tree, {d} squares stand\n", .{ stops, furthest, fixture.standing() });
        if (stops) {
            // Against the bark, four tenths of a metre from the middle or a little
            // more or less: the tree has a size of its own.
            try expect(furthest < -0.3 - 0.4 * 0.65 and furthest > -0.3 - 0.4 * 1.35);
            try expect(fixture.standing() > 0);
        } else {
            try expect(furthest > 1);
            try expectEqual(@as(u32, 0), fixture.standing());
        }
    }
}

/// How far a point is from the outside of a form a metre across, about its middle.
fn offOf(mesh: []const u8, point: [3]f32) f32 {
    const around = @sqrt(point[0] * point[0] + point[2] * point[2]);
    if (std.mem.eql(u8, mesh, "cube")) return @abs(@max(@abs(point[0]), @abs(point[1]), @abs(point[2])) - 0.5);
    if (std.mem.eql(u8, mesh, "sphere")) return @abs(@sqrt(around * around + point[1] * point[1]) - 0.5);
    if (std.mem.eql(u8, mesh, "cylinder")) return @min(@abs(around - 0.5), @abs(@abs(point[1]) - 0.5));
    if (std.mem.eql(u8, mesh, "cone")) return @abs(around - 0.5 * (0.5 - point[1]));
    if (std.mem.eql(u8, mesh, "torus")) return @abs(@sqrt((around - 0.5) * (around - 0.5) + point[1] * point[1]) - 0.15);
    return 1;
}

test "solid_growth: a ray meets every shape where it is drawn, on land that is turned and stretched as well" {
    const evenly = "\"position\":[10.25,-5.5,20.75],\"rotation\":[0.0500068,0.3800515,-0.0300041,0.9231251],\"scale\":[1.5,1.5,1.5]";
    for ([_][]const u8{ straight, turned, evenly }) |place| for ([_][]const u8{ "cube", "sphere", "cylinder", "cone", "torus" }) |mesh| {
        var buffer: [256]u8 = undefined;
        // A sphere of the smaller kind and one of the bigger.
        const big = std.mem.eql(u8, mesh, "sphere") and place.ptr == straight.ptr;
        var fixture = try Fixture.init(try hills(), place, try ruleText(&buffer, mesh, if (big) "\"scale\":[3.6,4.2,3.4],\"solid\":\"whole\",\"tilt\":0.5" else "\"scale\":[1.4,2.2,1.6],\"solid\":\"whole\",\"tilt\":0.5"));
        defer fixture.deinit();
        const session = fixture.session;
        // Stopped, as a console asks.
        session.flushProcgen(null);
        const placed = try fixture.places(0);
        defer allocator.free(placed);
        try expect(placed.len > 100);
        var asked: usize = 0;
        for (placed, 0..) |thing, index| {
            if (index % 9 != 0) continue;
            for (0..3) |way| {
                // From three metres off, level or from over it, at a point in the
                // thing: the wall of a ring, beside the middle of the rest.
                const angle = @as(f32, @floatFromInt(index + 7 * way)) * 0.7;
                const aim: [3]f32 = if (std.mem.eql(u8, mesh, "torus")) .{ 0.5 * @cos(angle), 0, 0.5 * @sin(angle) } else .{ 0.1, -0.1, 0.05 };
                var target: [3]f32 = undefined;
                for (&target, thing.position, thing.axis_x, thing.axis_y, thing.axis_z) |*lane, foot, x, y, z| lane.* = foot + x * aim[0] + y * (aim[1] + 0.5) + z * aim[2];
                const from = [3]f32{ target[0] + 3.2 * @cos(angle), target[1] + 0.3 + 1.5 * @as(f32, @floatFromInt(way)), target[2] + 3.2 * @sin(angle) };
                const start = fixture.inWorld(from);
                const end = fixture.inWorld(target);
                const along = math.vec3(end[0] - start[0], end[1] - start[1], end[2] - start[2]);
                const hit = session.physics.?.raycast(math.vec3(start[0], start[1], start[2]), along, 20) orelse return error.TestUnexpectedResult;
                try expectEqual(fixture.land, hit.entity);
                const met = fixture.inLand(.{ hit.point[0], hit.point[1], hit.point[2] });
                // A slope may be in the way first.
                const ground = fixture.map.heightAt(scale, met[0], met[2]) orelse continue;
                if (@abs(met[1] - ground) < 0.05) continue;
                asked += 1;
                var own = [3]f32{ 0, -0.5, 0 };
                for (&own, [3][3]f32{ thing.axis_x, thing.axis_y, thing.axis_z }) |*lane, axis| {
                    var dot: f32 = 0;
                    var long: f32 = 0;
                    for (met, thing.position, axis) |there, foot, part| {
                        dot += (there - foot) * part;
                        long += part * part;
                    }
                    lane.* += dot / long;
                }
                // What is round is drawn in flat pieces, up to a hundredth inside.
                const off = offOf(mesh, own);
                errdefer std.debug.print("{s} on {s}: met at {any} of its own space, {d} from its outside\n", .{ mesh, place, own, off });
                try expect(off < if (std.mem.eql(u8, mesh, "cube")) 0.001 else @as(f32, 0.011));
            }
        }
        errdefer std.debug.print("{s}: {d} rays met something\n", .{ mesh, asked });
        try expect(asked > 20);
        // No question makes a body: the game begins with a physics world that has none.
        try expect(session.procgen.growth.made > 0);
        try expectEqual(@as(u32, 0), fixture.standing());
        try session.ops().setPlayState(.playing);
        try session.ops().step(1);
        try expectEqual(@as(u32, 0), fixture.standing());
    };
}

test "solid_growth: an agent's Lua finds a tree between two ticks, far from all that moves, and none stands for it" {
    var buffer: [256]u8 = undefined;
    var fixture = try Fixture.init(try level(), straight, try ruleText(&buffer, "cylinder", "\"scale\":[1,5,1],\"solid\":\"trunk\",\"trunk_width\":0.8"));
    defer fixture.deinit();
    const session = fixture.session;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const tree = fixture.inWorld(nearestMiddle(placed).position);
    try session.ops().setPlayState(.playing);
    for (0..4) |tick| {
        if (tick == 2) try session.ops().setPlayState(.paused);
        try session.ops().step(1);
        var source: [320]u8 = undefined;
        var result = try session.agentOps().runLua(allocator, .{ .source = try std.fmt.bufPrint(&source,
            \\local hit = zigame.physics.raycast({{x = {d}, y = {d}, z = {d}}}, {{x = 1, y = 0, z = 0}}, 20)
            \\return hit and hit.distance or -1
        , .{ tree[0] - 4, tree[1] + 1, tree[2] }) });
        defer result.deinit();
        errdefer std.debug.print("after tick {d} the ray answered {s} {s}\n", .{ tick, result.value_json, result.err });
        // Four tenths of a metre before the middle or a little more or less: the
        // tree has a size of its own.
        const distance = try std.fmt.parseFloat(f32, result.value_json);
        try expect(distance > 4 - 0.4 * 1.35 and distance < 4 - 0.4 * 0.65);
        try expectEqual(@as(u32, 0), fixture.standing());
    }
}

test "solid_growth: a rule that grows a few on the whole land has every one of them solid" {
    // One every seventy metres: many stand in another square than they are counted in.
    var fixture = try Fixture.init(try hills(), straight, "{\"mesh\":\"cylinder\",\"density\":0.0002,\"slope_max\":90,\"scale\":[2,6,2],\"solid\":\"whole\"},{\"mesh\":\"cube\",\"density\":0.02,\"slope_max\":90,\"solid\":\"none\"},{\"mesh\":\"cube\",\"density\":0.00015,\"slope_max\":90,\"scale\":[3,5,3],\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    session.flushProcgen(null);
    for ([_]usize{ 0, 2 }) |rule| {
        const placed = try fixture.places(rule);
        defer allocator.free(placed);
        try expect(placed.len > 5);
        for (placed) |thing| {
            const foot = fixture.inWorld(thing.position);
            const hit = session.physics.?.raycast(math.vec3(foot[0], 80, foot[2]), math.vec3(0, -1, 0), 200) orelse return error.TestUnexpectedResult;
            try std.testing.expectApproxEqAbs(foot[1] + thing.axis_y[1], hit.point[1], 0.01);
        }
    }
}

test "solid_growth: what nobody asks for any more is let go, though no step is taken" {
    var buffer: [256]u8 = undefined;
    var fixture = try Fixture.init(try hills(), straight, try ruleText(&buffer, "cube", "\"scale\":[1,2,1],\"solid\":\"whole\""));
    defer fixture.deinit();
    const session = fixture.session;
    session.flushProcgen(null);
    const state = &session.procgen.growth;
    state.most_kept = 40;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    try expect(placed.len > 100);
    // All over the land, and all over it again.
    for (0..2) |_| for (placed, 0..) |thing, index| {
        const foot = fixture.inWorld(thing.position);
        const hit = session.physics.?.raycast(math.vec3(foot[0], 80, foot[2]), math.vec3(0, -1, 0), 200) orelse return error.TestUnexpectedResult;
        const kept = state.groves.getPtr(fixture.land).?.blocks.count();
        errdefer std.debug.print("thing {d}: {d} squares kept, its foot at {d} and met at {d}\n", .{ index, kept, foot[1], hit.point[1] });
        // Whatever was let go, a ray meets the thing and not the ground under it.
        try expect(hit.point[1] > foot[1] + 0.8);
        try expect(kept <= state.most_kept);
    };
    // More squares than the land has: what was let go is made again when it is asked for.
    const across = scatter.cellsAcross(scale);
    errdefer std.debug.print("{d} squares made on a land of {d}\n", .{ state.made, across * across });
    try expect(state.made > across * across);
}

test "solid_growth: what stands is what something moving may touch, and nothing where nothing moves" {
    var buffer: [256]u8 = undefined;
    var fixture = try Fixture.init(try level(), straight, try ruleText(&buffer, "cube", "\"scale\":[1,2,1],\"solid\":\"whole\""));
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(60);
    try expectEqual(@as(u32, 0), fixture.standing());
    // The map's own ground and nothing else.
    try expectEqual(@as(usize, 1), session.physics.?.staticMeshCount());
    try expectEqual(@as(u64, 0), session.procgen.growth.made);

    // One that flies the whole land across, low.
    const middle = fixture.inWorld(.{ 0, 10, 0 });
    const ball = try fixture.ball(.{ middle[0] - 110, middle[1] + 1.4, middle[2] + 4 }, 0.4);
    var most: u32 = 0;
    for (0..60 * 9) |tick| {
        // Kept on its way whatever it meets.
        const simulation = session.physics.?;
        if (tick > 0) _ = simulation.setVelocity(ball, math.vec3(25, 0.2, 0));
        try session.ops().step(1);
        most = @max(most, fixture.standing());
    }
    errdefer std.debug.print("{d} squares stood at most, {d} were made, the ball is at {any}\n", .{ most, session.procgen.growth.made, fixture.at(ball) });
    try expect(fixture.at(ball)[0] > middle[0] + 60);
    // A square and its neighbours, and those of the two seconds before.
    try expect(most >= 1 and most <= 6);
    try expect(session.procgen.growth.made < 24);
    // Gone again once it is: what stood, and later what was kept.
    try session.ops().destroy(ball);
    try session.ops().step(200);
    try expectEqual(@as(u32, 0), fixture.standing());
    try session.ops().step(700);
    try expectEqual(@as(u32, 0), session.procgen.growth.groves.getPtr(fixture.land).?.blocks.count());
}

test "solid_growth: the same game whatever its host draws, and on one thread, three and eight" {
    const hosts = [_]struct { threads: u32, drawn: bool, looked: bool }{ .{ .threads = 1, .drawn = false, .looked = false }, .{ .threads = 3, .drawn = true, .looked = false }, .{ .threads = 8, .drawn = false, .looked = true } };
    var first: ?u64 = null;
    for (hosts) |host| {
        var text: [1024]u8 = undefined;
        const rules = try std.fmt.bufPrint(&text, "{s},{s},{s}", .{
            "{\"mesh\":\"sphere\",\"density\":0.03,\"slope_max\":90,\"scale\":[1.3,0.9,1.5],\"tilt\":1,\"solid\":\"whole\"}",
            "{\"mesh\":\"cone\",\"density\":0.02,\"slope_max\":90,\"scale\":[2,7,2],\"solid\":\"trunk\"}",
            "{\"mesh\":\"sphere\",\"density\":0.001,\"slope_max\":90,\"scale\":[4,4,4],\"solid\":\"whole\"}",
        });
        var fixture = try Fixture.init(try hills(), turned, rules);
        defer fixture.deinit();
        const session = fixture.session;
        session.procgen.threads = host.threads;
        if (host.looked) {
            session.flushProcgen(null);
            for (0..40) |index| {
                const from = fixture.inWorld(.{ @as(f32, @floatFromInt(index)) * 5 - 100, 60, 20 });
                _ = session.physics.?.raycast(math.vec3(from[0], from[1], from[2]), math.vec3(0.3, -1, 0.2), 200);
            }
            try expect(session.procgen.growth.made > 0);
        }
        var balls: [60]api.Entity = undefined;
        for (&balls, 0..) |*ball, index| {
            const place = fixture.inWorld(.{ @as(f32, @floatFromInt(index % 10)) * 20 - 90, 32, @as(f32, @floatFromInt(index / 10)) * 30 - 70 });
            ball.* = try fixture.ball(place, 0.35);
        }
        try session.ops().setPlayState(.playing);
        var hasher = std.hash.Wyhash.init(1);
        for (0..240) |_| {
            if (host.drawn) _ = session.pump();
            try session.ops().step(1);
            for (balls) |ball| hasher.update(std.mem.asBytes(&fixture.at(ball)));
        }
        try expect(fixture.standing() > 10);
        const seen = hasher.final();
        if (first) |before| try expectEqual(before, seen) else first = seen;
    }
}

test "solid_growth: a character stops at a rock and walks under a tree" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cube\",\"density\":0.004,\"spacing\":12,\"scale\":[2,3,2],\"solid\":\"whole\"},{\"mesh\":\"sphere\",\"density\":0.003,\"spacing\":12,\"scale\":[6,6,6],\"solid\":\"trunk\",\"trunk_width\":0.5}");
    defer fixture.deinit();
    const session = fixture.session;
    for ([_]usize{ 0, 1 }) |rule| {
        const placed = try fixture.places(rule);
        defer allocator.free(placed);
        const others = try fixture.places(1 - rule);
        defer allocator.free(others);
        // One with none of the other kind beside it.
        var chosen: ?scatter.Placed = null;
        for (placed) |thing| {
            var alone = @abs(thing.position[0]) < 100 and @abs(thing.position[2]) < 100;
            for (others) |other| alone = alone and (@abs(other.position[0] - thing.position[0]) > 9 or @abs(other.position[2] - thing.position[2]) > 5);
            if (alone) chosen = thing;
        }
        const thing = fixture.inWorld(chosen.?.position);
        const place = chosen.?;
        const ground = fixture.inWorld(.{ 0, 16384.0 / 65535.0 * 40.0, 0 })[1];
        var text: [256]u8 = undefined;
        const walker = try session.ops().spawn(.{ .name = "Walker", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"CharacterBody\":{{}}}}", .{ thing[0] - 6, ground + 1, thing[2] }) });
        const radius = session.world.getComponent(walker, components.CharacterBody).?.radius;
        try session.ops().setPlayState(.playing);
        try session.ops().step(20);
        var nearest: f32 = 100;
        for (0..150) |_| {
            // Straight at the middle of it, round whatever corner it slides.
            const now = fixture.at(walker);
            const away = [2]f32{ thing[0] - now[0], thing[2] - now[2] };
            const long = @sqrt(away[0] * away[0] + away[1] * away[1]);
            _ = session.physics.?.move(walker, math.vec3(4 * away[0] / long, 0, 4 * away[1] / long));
            try session.ops().step(1);
            const there = fixture.at(walker);
            const from = [2]f32{ there[0] - thing[0], there[2] - thing[2] };
            if (rule == 1) {
                nearest = @min(nearest, @sqrt(from[0] * from[0] + from[1] * from[1]) - 0.25 * place.axis_y[1] / 6);
                continue;
            }
            // From the side of a box that is turned.
            var outside: f32 = 0;
            for ([2][3]f32{ place.axis_x, place.axis_z }) |axis| {
                const half = 0.5 * @sqrt(axis[0] * axis[0] + axis[2] * axis[2]);
                const past = @max(@abs(from[0] * axis[0] + from[1] * axis[2]) / (2 * half) - half, 0);
                outside += past * past;
            }
            nearest = @min(nearest, @sqrt(outside));
        }
        errdefer std.debug.print("rule {d}: the character, {d} m round, came to {d} m from it\n", .{ rule, radius, nearest });
        // Against the rock's side, and in the tree's crown against its trunk.
        try std.testing.expectApproxEqAbs(radius, nearest, 0.04);
        try session.ops().setPlayState(.stopped);
        try session.ops().destroy(walker);
    }
}

test "solid_growth: a tree goes with the ground dug from under it, and what slept on a rock falls" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cube\",\"density\":0.004,\"spacing\":14,\"scale\":[2.4,2,2.4],\"scale_jitter\":0,\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const rock = nearestMiddle(placed);
    const foot = fixture.inWorld(rock.position);
    var text: [512]u8 = undefined;
    const cave = try session.ops().spawn(.{ .name = "Cave", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"TerrainVolume\":{{\"size\":[40,40,40],\"resolution\":16,\"detail\":3,\"cuts_terrain\":true}}}}", .{ foot[0], foot[1], foot[2] }) });
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    session.world.getComponentMut(camera, Transform).?.position = math.vec3(foot[0], foot[1] + 12, foot[2] + 10);
    const ball = try fixture.ball(.{ foot[0] + 0.2, foot[1] + 2.45, foot[2] - 0.1 }, 0.4);
    try session.ops().setPlayState(.playing);
    try session.ops().step(180);
    // It lies on the rock, and sleeps.
    try std.testing.expectApproxEqAbs(foot[1] + 2.4, fixture.at(ball)[1], 0.02);
    const stands = fixture.standing();
    try expect(stands >= 1);
    const dug = try procgen_ops.edit(session, .{ .entity = cave, .op = .dig, .center = .{ foot[0] + 0.5, foot[1], foot[2] }, .radius = 1.2 });
    try expect(dug.chunks > 0);
    try session.ops().step(1);
    // On that tick: nothing is where the rock was.
    const eye = math.vec3(foot[0] - 5, foot[1] + 1.5, foot[2]);
    try expect(session.physics.?.raycast(eye, math.vec3(1, 0, 0), 8) == null);
    try session.ops().step(60);
    errdefer std.debug.print("the ball is {d} m over the rock's foot\n", .{fixture.at(ball)[1] - foot[1]});
    try expect(fixture.at(ball)[1] < foot[1] + 1);
}

test "solid_growth: a Stop, a moved land and a moved origin keep it where it is drawn" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cylinder\",\"density\":0.004,\"spacing\":14,\"scale\":[2,3,2],\"scale_jitter\":0,\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const post = nearestMiddle(placed);
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    _ = try session.ops().spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{\"cell\":64,\"threshold\":125}}" });
    const start = fixture.inWorld(post.position);
    const ball = try fixture.ball(.{ start[0], start[1] + 3.5, start[2] }, 0.4);
    var first: ?f32 = null;
    for (0..2) |_| {
        try session.ops().setPlayState(.playing);
        try session.ops().step(90);
        // It lies on the top.
        const rest = fixture.at(ball);
        try std.testing.expectApproxEqAbs(start[1] + 3.4, rest[1], 0.02);
        if (first) |before| try expectEqual(before, rest[1]) else first = rest[1];

        // The world is moved under it by two cells of 64 m.
        session.world.getComponentMut(camera, Transform).?.position[0] = 126;
        try session.ops().step(60);
        const shifted = fixture.at(ball);
        try std.testing.expectApproxEqAbs(rest[0] - 128, shifted[0], 0.02);
        try std.testing.expectApproxEqAbs(rest[1], shifted[1] + (start[1] - fixture.inWorld(post.position)[1]), 0.02);

        // The land goes down three metres in one tick, and the ball after it.
        session.world.getComponentMut(fixture.land, Transform).?.position[1] -= 3;
        try expect(session.physics.?.setVelocity(ball, math.vec3(0, -0.1, 0)));
        try session.ops().step(90);
        try std.testing.expectApproxEqAbs(fixture.inWorld(post.position)[1] + 3.4, fixture.at(ball)[1], 0.03);
        try session.ops().setPlayState(.stopped);
    }
}

test "solid_growth: a camera looks past a trunk and not past the rock beside it" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cone\",\"density\":0.004,\"spacing\":14,\"scale\":[3,8,3],\"solid\":\"trunk\",\"trunk_width\":0.4},{\"mesh\":\"cube\",\"density\":0.003,\"spacing\":14,\"scale\":[2,4,2],\"scale_jitter\":0,\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    session.flushProcgen(null);
    const simulation = session.physics.?;
    for ([_]usize{ 0, 1 }) |rule| {
        const placed = try fixture.places(rule);
        defer allocator.free(placed);
        const others = try fixture.places(1 - rule);
        defer allocator.free(others);
        var looked: usize = 0;
        for (placed) |thing| {
            var alone = true;
            for (others) |other| alone = alone and (@abs(other.position[0] - thing.position[0]) > 5 or @abs(other.position[2] - thing.position[2]) > 3);
            if (!alone) continue;
            looked += 1;
            const foot = fixture.inWorld(thing.position);
            const from = math.vec3(foot[0] - 3, foot[1] + 1.5, foot[2]);
            const to = math.vec3(foot[0] + 3, foot[1] + 1.5, foot[2]);
            const near = simulation.castStatic(from, to, .{}) orelse return error.TestUnexpectedResult;
            try expect(near > 0.2 and near < 0.5);
            const past = simulation.castStatic(from, to, .{ .min_width = 1 });
            if (rule == 0) try expect(past == null) else try std.testing.expectApproxEqAbs(near, past.?, 1e-4);
            // The land's own name lets a line through all of it.
            try expect(simulation.castStatic(from, to, .{ .ignore = &.{fixture.land}, .min_width = 1 }) == null);
            // A sound is not shut out by either.
            try expect(!simulation.lineBlocked(from, to, 0, 0));
        }
        try expect(looked > 5);
    }
}

test "solid_growth: a rule changed while the game runs is solid as it is now" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cube\",\"density\":0.004,\"spacing\":14,\"scale\":[2,3,2],\"scale_jitter\":0,\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const foot = fixture.inWorld(nearestMiddle(placed).position);
    const ball = try fixture.ball(.{ foot[0], foot[1] + 3.5, foot[2] }, 0.4);
    try session.ops().setPlayState(.playing);
    try session.ops().step(150);
    try std.testing.expectApproxEqAbs(foot[1] + 3.4, fixture.at(ball)[1], 0.02);
    // Lower rocks: what slept on this one comes down with it.
    session.world.getComponentMut(fixture.land, components.TerrainScatter).?.rules[0].scale[1] = 1;
    try session.ops().step(90);
    try std.testing.expectApproxEqAbs(foot[1] + 1.4, fixture.at(ball)[1], 0.02);
    // And none at all.
    session.world.getComponentMut(fixture.land, components.TerrainScatter).?.rules[0].solid = .none;
    try session.ops().step(90);
    try std.testing.expectApproxEqAbs(foot[1] + 0.4, fixture.at(ball)[1], 0.02);
    try expectEqual(@as(u32, 0), fixture.standing());
    try expectEqual(@as(usize, 0), session.procgen.growth.groves.count());
}

test "solid_growth: other physics settings, another engine and back, and a loaded save leave it solid" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cylinder\",\"density\":0.004,\"spacing\":14,\"scale\":[2,3,2],\"scale_jitter\":0,\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const top = fixture.inWorld(nearestMiddle(placed).position);
    const down = math.vec3(0, -1, 0);
    const above = math.vec3(top[0], top[1] + 5, top[2]);
    session.flushProcgen(null);
    for ([_]?[]const u8{ null, "{\"gravity\":[0,-9,0]}", "{\"mode\":\"2d\"}", "{\"mode\":\"3d\"}" }) |change| {
        if (change) |settings| try session.ops().setPhysicsSettings(settings);
        _ = session.pump();
        if (session.physics.?.engine() == .two_d) continue;
        errdefer std.debug.print("after {s} nothing is solid\n", .{change orelse "nothing"});
        const hit = session.physics.?.raycast(above, down, 4) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(@as(f32, 2), hit.distance, 0.01);
        try expectEqual(fixture.land, hit.entity);
    }
    const ball = try fixture.ball(.{ top[0], top[1] + 3.5, top[2] }, 0.4);
    try session.world.setComponent(ball, components.Persist, .{});
    try session.ops().setPlayState(.playing);
    try session.ops().step(90);
    const rest = fixture.at(ball)[1];
    try std.testing.expectApproxEqAbs(top[1] + 3.4, rest, 0.02);
    try session.ops().saveGame(.{ .slot = "wood" });
    // Off it, and back with the save.
    try expect(session.physics.?.setVelocity(ball, math.vec3(5, 0, 0)));
    try session.ops().step(60);
    try expect(fixture.at(ball)[1] < rest - 2);
    try session.ops().loadGame("wood");
    try session.ops().step(60);
    const back = session.findEntityByName("Ball") orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(rest, fixture.at(back)[1], 0.02);
}

test "solid_growth: what memory ran out for stands before the next step" {
    var buffer: [256]u8 = undefined;
    var fixture = try Fixture.init(try level(), straight, try ruleText(&buffer, "cube", "\"scale\":[1,2,1],\"solid\":\"whole\""));
    defer fixture.deinit();
    const session = fixture.session;
    session.procgen.threads = 1;
    const middle = fixture.inWorld(.{ 0, 10, 0 });
    // As big as the land, for all of it to be near something. No step moves it.
    const giant = try fixture.ball(middle, 400);
    session.flushProcgen(null);
    try fixture.standNear(giant, middle, 400);
    const whole = fixture.standing();
    try expect(whole > 32);
    // That of the Session, and that of the workers who make the squares.
    for ([_]*std.mem.Allocator{ &session.allocator, &session.host_allocator }, [_][]const u8{ "the Session's", "a worker's" }) |memory, whose| {
        var failures: usize = 0;
        while (true) : (failures += 1 + failures / 16) {
            // Another land, some of it made and nothing of it standing.
            session.world.getComponentMut(fixture.land, components.TerrainScatter).?.rules[0].scale_jitter += 0.001;
            try fixture.standNear(giant, .{ middle[0] - 128, middle[1], middle[2] }, 100);
            const known = fixture.standing();
            try expect(known > 8 and known < whole);
            // The memory runs out later each time.
            var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = failures });
            try fixture.comeTo(giant, middle, 400);
            memory.* = failing.allocator();
            solid_growth_ops.beforeStep(session, physics.fixed_dt);
            memory.* = allocator;
            solid_growth_ops.beforeStep(session, physics.fixed_dt);
            errdefer std.debug.print("{s} allocation {d} failed: {d} of {d} squares stand, {d} were known\n", .{ whose, failures, fixture.standing(), whole, known });
            try expectEqual(whole, fixture.standing());
            if (!failing.has_induced_failure) break;
        }
        try expect(failures > 3);
    }
}

test "solid_growth: a rock goes with its ground though memory ran out just then" {
    var fixture = try Fixture.init(try level(), straight, "{\"mesh\":\"cube\",\"density\":0.004,\"spacing\":14,\"scale\":[2.4,2,2.4],\"scale_jitter\":0,\"solid\":\"whole\"}");
    defer fixture.deinit();
    const session = fixture.session;
    // The memory that fails is for one thread.
    session.procgen.threads = 1;
    const placed = try fixture.places(0);
    defer allocator.free(placed);
    const foot = fixture.inWorld(nearestMiddle(placed).position);
    var text: [512]u8 = undefined;
    const cave = try session.ops().spawn(.{ .name = "Cave", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"TerrainVolume\":{{\"size\":[40,40,40],\"resolution\":16,\"detail\":3,\"cuts_terrain\":true}}}}", .{ foot[0], foot[1], foot[2] }) });
    session.flushProcgen(null);
    const world = &(session.procgen.registry.get(cave) orelse return error.TestUnexpectedResult).world;
    const from = math.vec3(foot[0] - 5, foot[1] + 1.5, foot[2]);
    const across = math.vec3(1, 0, 0);
    // Beside it and beside the ray, for the rock to stand.
    const beside = [3]f32{ foot[0], foot[1] + 1.5, foot[2] - 2 };
    const ball = try fixture.ball(beside, 0.4);
    var failures: usize = 0;
    while (true) : (failures += 1) {
        errdefer std.debug.print("allocation {d} failed\n", .{failures});
        try fixture.standNear(ball, beside, 0.4);
        try expect(fixture.standing() > 0);
        try expect(session.physics.?.raycast(from, across, 8) != null);
        _ = try world.edit(.{ .op = .dig, .center = .{ 0.5, 0, 0 }, .radius = 1.2 });
        // The memory runs out one allocation later each time: once for what asks, and
        // once for what stands.
        var ran_out = false;
        for (0..2) |turn| {
            var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = failures });
            session.allocator = failing.allocator();
            if (turn == 0) _ = session.physics.?.raycast(from, across, 8) else solid_growth_ops.beforeStep(session, physics.fixed_dt);
            session.allocator = allocator;
            ran_out = ran_out or failing.has_induced_failure;
        }
        try expect(session.physics.?.raycast(from, across, 8) == null);
        solid_growth_ops.beforeStep(session, physics.fixed_dt);
        for (session.procgen.growth.groves.values()) |*grove| {
            var blocks = grove.blocks.valueIterator();
            while (blocks.next()) |block| try expect(!block.stands or (!block.stale and block.stood == block.digest));
        }
        // Back with the ground.
        _ = try world.truncateEdits(0);
        if (!ran_out) break;
    }
    try expect(failures > 1);
}

test "solid_growth: growth that stops nothing asks nothing, keeps nothing and says nothing in a file" {
    for ([_]bool{ false, true }) |solid| {
        var fixture = try Fixture.init(try level(), straight, if (solid) "{\"mesh\":\"cone\",\"density\":0.01,\"solid\":\"trunk\"}" else "{\"mesh\":\"cone\",\"density\":0.01}");
        defer fixture.deinit();
        const session = fixture.session;
        try session.ops().saveScene("scenes/main.json");
        const text = try session.project.readFile(allocator, "scenes/main.json", 1024 * 1024);
        defer allocator.free(text);
        try expect((std.mem.indexOf(u8, text, "\"solid\": \"trunk\"") != null) == solid);
        try expect((std.mem.indexOf(u8, text, "\"solid\"") != null) == solid);
        // At its default a width is not written either way.
        try expect(std.mem.indexOf(u8, text, "trunk_width") == null);
        _ = try fixture.ball(.{ 0, 20, 0 }, 0.4);
        var witness = Asked{};
        session.after_physics = .{ .ctx = &witness, .call = Asked.look };
        defer session.after_physics = null;
        try session.ops().setPlayState(.playing);
        try session.ops().step(5);
        try expectEqual(@as(usize, 5), witness.ticks);
        try expectEqual(@as(usize, if (solid) 5 else 0), witness.hooked);
        try expectEqual(@as(usize, @intFromBool(solid)), session.procgen.growth.groves.count());
        try expect((session.procgen.growth.made > 0) == solid);
    }
}

/// Whether the physics world asks anybody for ground, in the middle of a tick.
const Asked = struct {
    ticks: usize = 0,
    hooked: usize = 0,

    fn look(ctx: *anyopaque, session: *Session) void {
        const self: *Asked = @ptrCast(@alignCast(ctx));
        self.ticks += 1;
        self.hooked += @intFromBool(session.physics.?.backend.three_d.ground_hook != null);
    }
};
