//! A `Terrain` on a height map through the Session's doors (docs/RENDERING.md
//! → "Height maps", docs/PHYSICS.md → "Height maps"): `zigame.terrain.*`
//! answers from the map in a process that never drew a frame; a body stands on
//! it wherever it is dropped, whatever the camera does; a long look around
//! before Play, a Stop and another machine change nothing a digest sees; a file
//! that changes is read again.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const landscape = @import("../terrain/landscape.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const HeightMap = height_map.HeightMap;
const Transform = @import("../math/transform.zig").Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const side: u32 = 257;
const scale = height_map.Scale{ .size = 512, .height = 90 };
const land_json =
    \\{"Transform":{"position":[10,-5,20]},"Terrain":{"size":512,"height":90,"heightmap":"land.r16"}}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// What the file holds.
    map: HeightMap,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "proj/assets");
        var map = try HeightMap.init(allocator, side, try landscape.samples(allocator, side, .{}));
        errdefer map.deinit();
        var self = Fixture{ .tmp = tmp, .root = root, .session = undefined, .map = map };
        try self.writeMap("proj/assets/land.r16", map.samples);
        self.session = try self.open();
        return self;
    }

    fn open(self: *Fixture) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return session;
    }

    fn reopen(self: *Fixture) !void {
        const fresh = try self.open();
        self.session.deinit();
        self.session = fresh;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.map.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn writeMap(self: *Fixture, path: []const u8, samples: []const u16) !void {
        const bytes = try allocator.alloc(u8, samples.len * 2);
        defer allocator.free(bytes);
        for (samples, 0..) |sample, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], sample, .little);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// The world height the file puts at a world point, for `land_json`.
    fn groundAt(self: *const Fixture, x: f32, z: f32) ?f32 {
        return (self.map.heightAt(scale, x - 10, z - 20) orelse return null) - 5;
    }

    fn evalNumber(self: *Fixture, source: []const u8) !?f32 {
        const result = try self.session.ops().eval(allocator, .{ .source = source });
        defer Session.freeEvalResult(allocator, result);
        if (result.err.len > 0) {
            std.debug.print("{s}: {s}\n", .{ source, result.err });
            return error.LuaEvalFailed;
        }
        return std.fmt.parseFloat(f32, result.value) catch null;
    }

    fn askHeight(self: *Fixture, x: f32, z: f32) !?f32 {
        var buffer: [96]u8 = undefined;
        return self.evalNumber(try std.fmt.bufPrint(&buffer, "return terrain.height({d}, {d})", .{ x, z }));
    }

    fn ball(self: *Fixture, x: f32, z: f32) !api.Entity {
        var buffer: [320]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(
            &buffer,
            "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"size\":[0.2,0.2,0.2]}}}}",
            .{ x, self.groundAt(x, z).? + 12, z },
        ) });
    }

    fn place(self: *Fixture, entity: api.Entity) [3]f32 {
        const position = self.session.world.getComponent(entity, Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }
};

test "height_terrain: a script reads the map's own height and normal before anything was drawn or stepped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.session.ops().spawn(.{ .name = "Land", .components_json = land_json });
    for ([_][2]f32{ .{ 10, 20 }, .{ -240, 270 }, .{ 133.7, -91.2 } }) |spot| {
        const height = (try fixture.askHeight(spot[0], spot[1])) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(fixture.groundAt(spot[0], spot[1]).?, height, 0.001);
        var buffer: [96]u8 = undefined;
        const up = (try fixture.evalNumber(try std.fmt.bufPrint(&buffer, "return terrain.normal({d}, {d}).y", .{ spot[0], spot[1] }))).?;
        try std.testing.expectApproxEqAbs(fixture.map.normalAt(scale, spot[0] - 10, spot[1] - 20).?[1], up, 0.001);
    }
    // Off the square there is no ground.
    try expectEqual(@as(?f32, null), try fixture.askHeight(300, 0));
}

test "height_terrain: a map that is not there leaves no ground, and the game goes on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json =
        \\{"Transform":{},"Terrain":{"size":512,"height":90,"heightmap":"nowhere.r16"}}
    });
    const ball = try fixture.ball(10, 20);
    try expectEqual(@as(?f32, null), try fixture.askHeight(0, 0));
    try ops.setPlayState(.playing);
    try ops.step(120);
    // No map, and no noise in its place either: it fell.
    try expect(fixture.place(ball)[1] < fixture.groundAt(10, 20).?);
}

test "height_terrain: a body dropped anywhere stands on the map, and a ray across the valley hits it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const land = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    var balls: [25]api.Entity = undefined;
    for (&balls, 0..) |*entity, index| {
        const column: f32 = @floatFromInt(index % 5);
        const row: f32 = @floatFromInt(index / 5);
        entity.* = try fixture.ball(-230 + column * 120, -220 + row * 120);
    }
    try ops.setPlayState(.playing);
    var lowest: f32 = 1000;
    for (0..300) |_| {
        try ops.step(1);
        for (balls) |entity| {
            const now = fixture.place(entity);
            const ground = fixture.groundAt(now[0], now[2]) orelse continue;
            lowest = @min(lowest, now[1] - ground);
        }
    }
    try expect(lowest > 0);
    const simulation = fixture.session.physics.?;
    const hit = simulation.raycast(math.vec3(260, 60, 270), math.vec3(-1, -0.12, -1), 700) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, land), hit.entity);
    try std.testing.expectApproxEqAbs(fixture.groundAt(hit.point[0], hit.point[2]).?, hit.point[1], 0.05);
}

test "height_terrain: a script that starts behind a pausing title finds the ground with a ray, and what it puts there stands when the title goes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    try session.project.writeFile("ui/title.json",
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"title","pauses_world":true,"captures_input":true}}}]}
    );
    try session.project.writeFile("scripts/landing.lua",
        \\function on_start(self)
        \\  local hit = zigame.physics.raycast({ x = 10, y = 200, z = 20 }, { x = 0, y = -1, z = 0 }, 400)
        \\  if hit then self:set("Transform", { position = { x = 10, y = hit.point.y + 0.2, z = 20 } }) end
        \\end
    );
    _ = try ops.spawn(.{ .name = "Menus", .components_json = "{\"Screens\":{\"screens\":[{\"name\":\"title\",\"path\":\"ui/title.json\",\"show_on_start\":true}]}}" });
    // The ball comes before the land, and far above it.
    const ball = try ops.spawn(.{ .name = "Ball", .components_json =
        \\{"Transform":{"position":[10,150,20]},"RigidBody":{"motion":"dynamic"},"Collider":{"shape":"sphere","radius":0.2},"Script":{"path":"scripts/landing.lua"}}
    });
    _ = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    try session.startGame();
    session.tick(Session.fixed_dt);
    try expect(session.screens.pausesWorld());
    try std.testing.expectApproxEqAbs(fixture.groundAt(10, 20).? + 0.2, fixture.place(ball)[1], 0.05);

    try ops.hideScreen(.{ .name = "title" });
    for (0..60) |_| session.tick(Session.fixed_dt);
    try expect(!session.screens.pausesWorld());
    const now = fixture.place(ball);
    const above = now[1] - fixture.groundAt(now[0], now[2]).?;
    try expect(above > 0 and above < 0.5);
}

test "height_terrain: a long look around, a Stop and a fresh start play the same game" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    const first = try fixture.ball(40, 60);
    const second = try fixture.ball(40.1, 60.1);
    _ = .{ first, second };
    try ops.saveScene("scenes/main.json");

    // Straight into Play: the map and the ground are waited for.
    try fixture.reopen();
    var digests: [3]u64 = undefined;
    try fixture.session.ops().setPlayState(.playing);
    try fixture.session.ops().step(200);
    digests[0] = fixture.session.stateDigest();

    // Stop, and Play again.
    try fixture.session.ops().setPlayState(.stopped);
    for (0..5) |_| _ = fixture.session.pump();
    try fixture.session.ops().setPlayState(.playing);
    try fixture.session.ops().step(200);
    digests[1] = fixture.session.stateDigest();

    // Another machine: many frames drawn first, the map there long before,
    // and the camera somewhere else.
    try fixture.reopen();
    fixture.session.setProcgenFocus(.{ 900, 40, -900 });
    while (true) {
        _ = fixture.session.pump();
        const state = &fixture.session.procgen.height_maps;
        if (state.maps.items.len == 1 and state.maps.items[0].shapes.items.len == 1 and state.maps.items[0].shapes.items[0].work.done) break;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    // Ready, and not in the physics world before a tick puts it there.
    try expectEqual(@as(usize, 0), fixture.session.physics.?.heightFieldCount());
    try fixture.session.ops().setPlayState(.playing);
    for (0..200) |_| {
        _ = fixture.session.pump();
        try fixture.session.ops().step(1);
    }
    digests[2] = fixture.session.stateDigest();
    try expectEqual(digests[0], digests[1]);
    try expectEqual(digests[0], digests[2]);
}

test "height_terrain: a file that changed is read again, and the ground under a running game with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    const before = (try fixture.askHeight(10, 20)).?;
    try ops.setPlayState(.playing);
    try ops.step(2);

    // Every sample a quarter of the height lower.
    for (fixture.map.samples) |*sample| sample.* = @intCast(@as(u32, sample.*) * 3 / 4);
    try fixture.writeMap("proj/assets/land.r16", fixture.map.samples);
    height_terrain_ops.onAssetChanged(fixture.session, "assets/other.r16");
    try std.testing.expectApproxEqAbs(before, (try fixture.askHeight(10, 20)).?, 0.0001);
    height_terrain_ops.onAssetChanged(fixture.session, "assets/land.r16");
    const after = (try fixture.askHeight(10, 20)).?;
    try std.testing.expectApproxEqAbs((before + 5) * 0.75 - 5, after, 0.01);
    try ops.step(1);
    const hit = fixture.session.physics.?.raycast(math.vec3(10, 200, 20), math.vec3(0, -1, 0), 400) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(after, hit.point[1], 0.05);
    // The old map and its shapes are gone.
    try expectEqual(@as(usize, 1), fixture.session.procgen.height_maps.maps.items.len);
}

test "height_terrain: a terrain with a curve is round between the samples for a script and a body, beside a straight one of the same file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const land = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    var curved = try HeightMap.initCurved(allocator, side, try allocator.dupe(u16, fixture.map.samples), 4);
    defer curved.deinit();
    // The place where the two grounds lie farthest apart.
    var at = [2]f32{ 0, 0 };
    var apart: f32 = 0;
    for (0..240) |down| for (0..240) |across| {
        const x = -240 + @as(f32, @floatFromInt(across)) * 2 + 1;
        const z = -240 + @as(f32, @floatFromInt(down)) * 2 + 1;
        const found = @abs(curved.heightAt(scale, x, z).? - fixture.map.heightAt(scale, x, z).?);
        if (found > apart) {
            apart = found;
            at = .{ x + 10, z + 20 };
        }
    };
    try expect(apart > 0.1);
    try std.testing.expectApproxEqAbs(fixture.groundAt(at[0], at[1]).?, (try fixture.askHeight(at[0], at[1])).?, 0.001);

    try ops.setComponent(.{ .entity = land, .component = "Terrain", .fields_json = "{\"curve\": 4}" });
    const wanted = curved.heightAt(scale, at[0] - 10, at[1] - 20).? - 5;
    try std.testing.expectApproxEqAbs(wanted, (try fixture.askHeight(at[0], at[1])).?, 0.001);
    _ = try ops.spawn(.{ .name = "Straight", .components_json =
        \\{"Transform":{"position":[2000,0,0]},"Terrain":{"size":512,"height":90,"heightmap":"land.r16"}}
    });
    try ops.setPlayState(.playing);
    try ops.step(1);
    const maps = fixture.session.procgen.height_maps.maps.items;
    try expectEqual(@as(usize, 2), maps.len);
    const simulation = fixture.session.physics.?;
    const hit = simulation.raycast(math.vec3(at[0], 200, at[1]), math.vec3(0, -1, 0), 400) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(wanted, hit.point[1], 0.02);
    const beside = simulation.raycast(math.vec3(at[0] + 1990, 200, at[1] - 20), math.vec3(0, -1, 0), 400) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(fixture.groundAt(at[0], at[1]).? + 5, beside.point[1], 0.02);
}

test "height_terrain: two terrains share one map, a size of its own has its own ground, and none is left behind" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const land = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    const far = try ops.spawn(.{ .name = "Far", .components_json =
        \\{"Transform":{"position":[2000,0,0],"scale":[2,1,2]},"Terrain":{"size":512,"height":90,"heightmap":"land.r16"}}
    });
    try ops.setPlayState(.playing);
    try ops.step(1);
    const state = &fixture.session.procgen.height_maps;
    try expectEqual(@as(usize, 1), state.maps.items.len);
    try expectEqual(@as(usize, 2), state.maps.items[0].shapes.items.len);
    try expectEqual(@as(usize, 2), fixture.session.physics.?.heightFieldCount());
    const hit = fixture.session.physics.?.raycast(math.vec3(2200, 200, 100), math.vec3(0, -1, 0), 400) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, far), hit.entity);
    try std.testing.expectApproxEqAbs(fixture.map.heightAt(scale, 100, 50).?, hit.point[1], 0.05);
    try std.testing.expectApproxEqAbs(hit.point[1], (try fixture.askHeight(2200, 100)).?, 0.05);

    try ops.destroy(far);
    try ops.step(1);
    try expectEqual(@as(usize, 1), fixture.session.physics.?.heightFieldCount());
    try expectEqual(@as(usize, 1), state.maps.items[0].shapes.items.len);
    try ops.setComponent(.{ .entity = land, .component = "Terrain", .fields_json = "{\"heightmap\": \"\"}" });
    try ops.step(1);
    try expectEqual(@as(usize, 0), fixture.session.physics.?.heightFieldCount());
    try expectEqual(@as(usize, 0), state.maps.items.len);
    try expect(fixture.session.world.getComponent(land, height_map.Handle) == null);
    // The noise it has without one is ground again.
    try expectEqual(@as(usize, 1), fixture.session.physics.?.staticMeshCount());
}

test "height_terrain: a crowd's ground is the map" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    _ = try ops.spawn(.{ .name = "Swarm", .components_json =
        \\{"Transform":{"position":[10,0,20]},"Crowd":{"capacity":64,"region_size":40}}
    });
    try ops.setPlayState(.playing);
    try ops.step(1);
    var instances = fixture.session.crowds.instances.iterator();
    const instance = (instances.next() orelse return error.TestUnexpectedResult).value_ptr.*;
    const field = &instance.sim.field;
    var checked: usize = 0;
    for (0..field.cellCount()) |index| {
        const cell: u32 = @intCast(index);
        const centre = field.cellCentre(cell);
        const ground = fixture.groundAt(centre[0], centre[1]) orelse continue;
        try std.testing.expectApproxEqAbs(ground, field.ground[cell], 0.01);
        checked += 1;
    }
    try expect(checked > 100);
}

test "height_terrain: other physics settings, and another engine and back, leave the map solid" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    for ([_][]const u8{ "{\"gravity\":[0,-3,0]}", "{\"mode\":\"2d\"}", "{\"mode\":\"3d\"}" }) |settings| {
        for ([_]api.PlayState{ .playing, .stopped }) |play_state| {
            try ops.setPlayState(play_state);
            if (play_state == .stopped) break;
            _ = fixture.session.pump();
            try ops.step(1);
            const simulation = fixture.session.physics.?;
            if (simulation.engine() == .two_d) continue;
            const hit = simulation.raycast(math.vec3(40, 300, 60), math.vec3(0, -1, 0), 600) orelse return error.TestUnexpectedResult;
            try std.testing.expectApproxEqAbs(fixture.groundAt(40, 60).?, hit.point[1], 0.02);
        }
        try ops.setPhysicsSettings(settings);
    }
}
