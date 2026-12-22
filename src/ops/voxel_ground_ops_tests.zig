//! The ground of a `TerrainVolume` as a game meets it (docs/PROCGEN.md →
//! "Collision"): whatever the host does between two ticks — draw them all, draw
//! none, take pictures from elsewhere, look around for a while before Play —
//! and however many threads mesh the chunks, a ball a hundred metres off lands
//! on the same ground and a ray across the land meets the same hill on the same
//! tick; a dig is there for the ray cast right after it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const voxel_ground_ops = @import("voxel_ground_ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const land_json =
    \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[512,128,512],"seed":5,"max_height":14,"resolution":8,"detail":5,"graph":"assets/hills.gen.json"}}
;
const hills_graph =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 3}
    \\]}
;
/// Smaller hills on the long ones.
const rolling_graph =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 5}]}
;
/// Long enough to fall thirty metres and lie still.
const ticks: usize = 180;
/// Where the balls are dropped: beside the camera's path, and far from it.
const ball_places = [_][2]f32{ .{ -100, 4 }, .{ 40, 130 }, .{ -20, -150 }, .{ 190, 60 } };

/// What a host does before each tick of the game.
const Host = enum {
    /// Nothing: a test that only steps.
    bare,
    /// A window's frame.
    drawn,
    /// A picture of what the camera sees, every chunk of it.
    pictured,
    /// A picture from the other end of the land.
    elsewhere,
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: api.Entity,
    land: api.Entity,
    balls: [ball_places.len]api.Entity,

    fn init() !Fixture {
        return initOn(land_json, &ball_places);
    }

    fn initOn(land_components: []const u8, places: *const [ball_places.len][2]f32) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "land" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "land", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "land/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/hills.gen.json", .data = hills_graph });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/rolling.gen.json", .data = rolling_graph });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        const land = try ops.spawn(.{ .name = "Land", .components_json = land_components });
        var balls: [ball_places.len]api.Entity = undefined;
        for (places, &balls) |place, *ball| {
            var text: [256]u8 = undefined;
            ball.* = try ops.spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},16,{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":0.5}}}}", .{ place[0], place[1] }) });
        }
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        var self = Fixture{ .tmp = tmp, .root = root, .session = session, .camera = camera, .land = land, .balls = balls };
        self.placeCamera(0);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The camera flies along at 40 m/s, so the chunks it wants keep changing.
    fn placeCamera(self: *Fixture, tick: usize) void {
        const transform = self.session.world.getComponentMut(self.camera, Transform).?;
        transform.position = math.vec3(-120 + @as(f32, @floatFromInt(tick)) * 40.0 / 60.0, 26, 0);
    }

    fn at(self: *Fixture, entity: api.Entity) math.Vec {
        return self.session.world.getComponent(entity, Transform).?.position;
    }

    /// Play `ticks` ticks as `host` does and answer all the game saw of its
    /// ground, in one number.
    fn play(self: *Fixture, host: Host) !u64 {
        var witness = Witness{ .fixture = self };
        self.session.after_physics = .{ .ctx = &witness, .call = Witness.look };
        defer self.session.after_physics = null;
        try self.session.ops().setPlayState(.playing);
        for (0..ticks) |tick| {
            self.placeCamera(tick);
            switch (host) {
                .bare => {},
                .drawn => _ = self.session.pump(),
                .pictured => self.session.flushProcgen(null),
                .elsewhere => self.session.flushProcgen(.{ 200, 30, 200 }),
            }
            try self.session.ops().step(1);
        }
        return witness.hasher.final();
    }
};

/// Asked in the middle of every tick, where a script asks.
const Witness = struct {
    fixture: *Fixture,
    hasher: std.hash.Wyhash = .init(7),
    asked: usize = 0,
    hits: usize = 0,

    fn look(ctx: *anyopaque, session: *Session) void {
        const self: *Witness = @ptrCast(@alignCast(ctx));
        for (self.fixture.balls) |ball| {
            const position = self.fixture.at(ball);
            self.hasher.update(std.mem.asBytes(&[3]f32{ position[0], position[1], position[2] }));
        }
        const simulation = session.physics.?;
        const eye = self.fixture.at(self.fixture.camera);
        for (0..6) |index| {
            const angle = @as(f32, @floatFromInt(index)) * std.math.tau / 6.0 + 0.3;
            const hit = simulation.raycast(eye, math.vec3(@cos(angle), -0.12, @sin(angle)), 200);
            const distance: f32 = if (hit) |found| found.distance else -1;
            self.hasher.update(std.mem.asBytes(&distance));
            self.asked += 1;
            self.hits += @intFromBool(hit != null);
        }
    }
};

test "voxel_ground: a game sees the same ground on the same tick whatever its host draws" {
    const hosts = [_]Host{ .bare, .drawn, .pictured, .elsewhere };
    var seen: [hosts.len]u64 = undefined;
    for (&seen, hosts) |*number, host| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        number.* = try fixture.play(host);
        // They fell, and lie on the land: within a coarse chunk's cells of it.
        const instance = fixture.session.procgen.registry.get(fixture.land).?;
        for (fixture.balls) |ball| {
            const position = fixture.at(ball);
            const surface = instance.world.surfacePoint(.{ position[0], 0, position[2] })[1];
            if (@abs(position[1] - surface) < 4) continue;
            std.debug.print("host {s}: a ball ended at {d:.1} m where the ground is at {d:.1} m\n", .{ @tagName(host), position[1], surface });
            return error.TestFellThroughTheGround;
        }
    }
    try expectEqual(seen[0], seen[1]);
    try expectEqual(seen[0], seen[2]);
    try expectEqual(seen[0], seen[3]);
}

test "voxel_ground: a long look around before Play, and a Stop, change nothing of the game" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const straight = try fixture.play(.bare);
    try fixture.session.ops().setPlayState(.stopped);
    // The editor's camera wanders, and what it sees is solid meanwhile.
    for ([_][3]f32{ .{ 0, 30, 0 }, .{ 150, 40, -90 }, .{ -210, 25, 200 } }) |focus| {
        fixture.session.setProcgenFocus(focus);
        for (0..3) |_| _ = fixture.session.pump();
        fixture.session.flushProcgen(null);
        const simulation = fixture.session.physics.?;
        const hit = simulation.raycast(math.vec3(focus[0], focus[1], focus[2]), math.vec3(0, -1, 0), 100) orelse return error.TestUnexpectedResult;
        try expectEqual(fixture.land, hit.entity);
    }
    fixture.placeCamera(0);
    try expectEqual(straight, try fixture.play(.drawn));
}

/// Digs in the middle of a tick and looks where the ground went.
const Digger = struct {
    x: f32,
    z: f32,
    before: f32 = 0,
    after: f32 = 0,
    chunks: ?u32 = null,

    fn dig(ctx: *anyopaque, session: *Session) void {
        const self: *Digger = @ptrCast(@alignCast(ctx));
        self.before = self.groundOf(session);
        self.chunks = procgen_ops.scriptEdit(session, .dig, .{ self.x, self.before, self.z }, 5);
        self.after = self.groundOf(session);
    }

    fn groundOf(self: *const Digger, session: *Session) f32 {
        const hit = session.physics.?.raycast(math.vec3(self.x, 60, self.z), math.vec3(0, -1, 0), 200) orelse return -1000;
        return hit.point[1];
    }
};

test "voxel_ground: a dig is solid for the ray cast right after it, near and far, and answers the same number on every host" {
    // At the camera's feet, and where the ground is coarse.
    for ([_][2]f32{ .{ -118, 6 }, .{ 60, 110 } }) |place| {
        var answers: [2]Digger = undefined;
        for (&answers, [_]Host{ .bare, .pictured }) |*digger, host| {
            var fixture = try Fixture.init();
            defer fixture.deinit();
            digger.* = .{ .x = place[0], .z = place[1] };
            try fixture.session.ops().setPlayState(.playing);
            if (host == .pictured) fixture.session.flushProcgen(null);
            fixture.session.after_physics = .{ .ctx = digger, .call = Digger.dig };
            defer fixture.session.after_physics = null;
            try fixture.session.ops().step(1);
            try expect(digger.before > -40 and digger.after < digger.before - 2);
        }
        try expect(answers[0].chunks.? > 0);
        try expectEqual(answers[0], answers[1]);
    }
}

test "voxel_ground: what sleeps on ground that is dug away falls, and what sleeps beside it sleeps on" {
    for ([_]bool{ false, true }) |seamless| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        const ops = session.ops();
        session.world.getComponentMut(fixture.land, components.TerrainVolume).?.seamless = seamless;
        // Flat on the ground at the camera's feet, twelve metres apart.
        var crates: [2]api.Entity = undefined;
        for (&crates, [_]f32{ 6, -6 }) |*crate, z| {
            var text: [256]u8 = undefined;
            crate.* = try ops.spawn(.{ .name = "Crate", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[-118,16,{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\",\"friction\":1}},\"Collider\":{{\"shape\":\"box\",\"size\":[1.5,0.5,1.5]}}}}", .{z}) });
        }
        try ops.setPlayState(.playing);
        try ops.step(300);
        const rested = [2]math.Vec{ fixture.at(crates[0]), fixture.at(crates[1]) };
        try ops.step(1);
        for (crates, rested) |crate, before| try expect(@reduce(.And, before == fixture.at(crate)));
        const under = [3]f32{ rested[0][0], rested[0][1] - 0.5, rested[0][2] };
        const dug = try procgen_ops.edit(session, .{ .entity = fixture.land, .op = .dig, .center = under, .radius = 4 });
        try expect(dug.chunks > 0);
        try ops.step(60);
        errdefer std.debug.print("seamless {}: over the pit {d} m, before {d}; beside it {d} m, before {d}\n", .{ seamless, fixture.at(crates[0])[1], rested[0][1], fixture.at(crates[1])[1], rested[1][1] });
        try expect(fixture.at(crates[0])[1] < rested[0][1] - 2);
        try expect(@reduce(.And, rested[1] == fixture.at(crates[1])));
    }
}

test "voxel_ground: ground there was no memory for is solid on the next tick" {
    // It outlives what was made with it.
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    for ([_]bool{ false, true }) |seamless| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        session.world.getComponentMut(fixture.land, components.TerrainVolume).?.seamless = seamless;
        // On this thread alone: that memory is not for several.
        session.procgen.threads = 1;
        try session.ops().setPlayState(.playing);
        try session.ops().step(1);
        const world = &session.procgen.registry.get(fixture.land).?.world;
        world.options.chunk_allocator = failing.allocator();
        // A camera comes along, a pit is dug at its feet, and both are taken back.
        const looks = [_]struct { tick: usize, dug: bool }{ .{ .tick = 120, .dug = false }, .{ .tick = 120, .dug = true }, .{ .tick = 0, .dug = false } };
        var right: [looks.len]?[25]f32 = @splat(null);
        var failures: usize = std.math.maxInt(usize);
        while (true) {
            var ran_out = false;
            for (looks, &right) |now, *heights| {
                fixture.placeCamera(now.tick);
                const eye = fixture.at(fixture.camera);
                _ = if (now.dug) (try world.edit(.{ .op = .dig, .center = .{ eye[0], world.surfacePoint(.{ eye[0], 0, eye[2] })[1], eye[2] }, .radius = 5 })).chunks else try world.truncateEdits(0);
                try world.updateNear(.{ eye[0], eye[1], eye[2] }, voxel_ground_ops.reach_chunks * world.chunkSize(0));
                failing = .init(allocator, .{ .fail_index = failures, .resize_fail_index = 0 });
                session.allocator = failing.allocator();
                _ = voxel_ground_ops.tick(session);
                session.allocator = allocator;
                ran_out = ran_out or failing.has_induced_failure;
                failing = .init(allocator, .{});
                try session.ops().step(1);
                const found = heightsAround(session, eye);
                if (heights.* == null) heights.* = found;
                errdefer std.debug.print("seamless {}, camera at {d}, dug {}: allocation {d} failed\n", .{ seamless, eye[0], now.dug, failures });
                try std.testing.expectEqualSlices(f32, &heights.*.?, &found);
            }
            if (failures == std.math.maxInt(usize)) {
                failures = 0;
                continue;
            }
            if (!ran_out) break;
            failures += 1 + failures / 4;
        }
        try expect(failures > 4);
        // The pit is one.
        try expect(right[1].?[12] < right[0].?[12] - 3);
    }
}

/// How high what stands is at some places around the camera: a ray outside a tick
/// asks for nothing more.
fn heightsAround(session: *Session, eye: math.Vec) [25]f32 {
    var heights: [25]f32 = undefined;
    for (&heights, 0..) |*height, index| {
        const row = @as(f32, @floatFromInt(index / 5)) - 2;
        const column = @as(f32, @floatFromInt(index % 5)) - 2;
        const hit = session.physics.?.raycast(math.vec3(eye[0] + column * 4.3, 60, eye[2] + row * 4.3), math.vec3(0, -1, 0), 200);
        height.* = if (hit) |found| found.point[1] else -1000;
    }
    return heights;
}

test "voxel_ground: one thread, three and eight build the same game" {
    var seen: [3]u64 = undefined;
    for (&seen, [_]u32{ 1, 3, 8 }) |*number, threads| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.session.procgen.threads = threads;
        number.* = try fixture.play(.drawn);
        try expectEqual(threads, fixture.session.procgen.pool.?.threadCount());
    }
    try expectEqual(seen[0], seen[1]);
    try expectEqual(seen[0], seen[2]);
}

test "voxel_ground: land that is moved takes its ground along" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(1);
    const simulation = fixture.session.physics.?;
    const down = math.vec3(0, -1, 0);
    const before = simulation.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    fixture.session.world.getComponentMut(fixture.land, Transform).?.position = math.vec3(0, -9, 0);
    try ops.step(1);
    const after = simulation.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    // The camera did not move, so the chunk under it is as fine as it was.
    try std.testing.expectApproxEqAbs(before.point[1] - 9, after.point[1], 0.01);
}

test "voxel_ground: other physics settings, and another engine and back, leave the land solid" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const down = math.vec3(0, -1, 0);
    session.flushProcgen(null);
    const before = session.physics.?.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "{\"gravity\":[0,-3,0]}", "{\"mode\":\"2d\"}", "{\"mode\":\"3d\"}" }) |settings| {
        try session.ops().setPhysicsSettings(settings);
        _ = session.pump();
        if (session.physics.?.engine() == .two_d) continue;
        const after = session.physics.?.raycast(math.vec3(-120, 60, 0), down, 200) orelse {
            std.debug.print("after {s} the land is not solid\n", .{settings});
            return error.TestUnexpectedResult;
        };
        try expectEqual(before.point, after.point);
    }
}

test "voxel_ground: a moved origin stands the land up again from the shapes it has" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{\"cell\":64,\"threshold\":125}}" });
    try ops.setPlayState(.playing);
    // Until every chunk the camera wants stands, and nothing is left to make.
    for (0..120) |_| try ops.step(1);
    const down = math.vec3(0, -1, 0);
    const before = session.physics.?.raycast(math.vec3(-120, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    const stood = session.procgen.ground.bodyCount(fixture.land);
    const made = session.procgen.ground.shapes_made;
    // Six metres on, past the threshold: the world moves by two cells.
    session.world.getComponentMut(fixture.camera, Transform).?.position[0] -= 6;
    try ops.step(1);
    try std.testing.expectApproxEqAbs(@as(f32, 2), fixture.at(fixture.camera)[0], 0.01);
    try expect(session.procgen.ground.bodyCount(fixture.land) + 8 > stood);
    // The camera wants a few chunks more from where it is now, no more than that.
    try expect(session.procgen.ground.shapes_made - made < 40);
    const after = session.physics.?.raycast(math.vec3(-120 + 128, 60, 0), down, 200) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(before.point[1], after.point[1], 0.01);
}

/// Balls dropped all over a place where three levels meet, and how many of
/// them went through the ground.
fn fallen(land: []const u8) !usize {
    // The four of the other tests far off, on the way down.
    var fixture = try Fixture.initOn(land, &.{ .{ 150, 150 }, .{ 153, 150 }, .{ 150, 153 }, .{ 153, 153 } });
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    session.world.getComponentMut(fixture.camera, Transform).?.position = math.vec3(10, 75, -6);
    procgen_ops.sync(session);
    const world = &session.procgen.registry.get(fixture.land).?.world;
    const across = 13;
    var balls: [across * across]api.Entity = undefined;
    for (&balls, 0..) |*ball, index| {
        const x = -20 + @as(f32, @floatFromInt(index % across)) * 1.5;
        const z = -18 + @as(f32, @floatFromInt(index / across)) * 1.5;
        var text: [256]u8 = undefined;
        ball.* = try ops.spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":0.4}}}}", .{ x, world.surfacePoint(.{ x, 0, z })[1] + 1.5, z }) });
    }
    try ops.setPlayState(.playing);
    for (0..90) |_| try ops.step(1);
    var count: usize = 0;
    for (balls) |ball| {
        const at = fixture.at(ball);
        if (at[1] < world.surfacePoint(.{ at[0], 0, at[2] })[1] - 2) count += 1;
    }
    return count;
}

test "voxel_ground: nothing falls through a seamless land where its levels meet" {
    const land =
        \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[400,80,400],"seed":5,"max_height":22,"resolution":8,"detail":5,"lod_distance":0.8,"seamless":true,"graph":"assets/rolling.gen.json"}}
    ;
    try expectEqual(@as(usize, 0), try fallen(land));
}
