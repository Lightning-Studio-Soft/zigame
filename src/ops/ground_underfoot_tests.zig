//! What carries a body never depends on a camera (docs/PROCGEN.md →
//! "Collision"): under every character and every dynamic body the ground is the
//! finest there is, wherever a camera is, goes or cuts to, and with none at all;
//! two machines of a match that look through different cameras hold the same
//! bodies bit for bit; and a ray, whoever casts it and whenever, meets that same
//! ground and leaves the game as it was.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const voxel_ground_ops = @import("voxel_ground_ops.zig");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Hills of eighty metres down to five.
const rolling_graph =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.012, "octaves": 5}]}
;

/// Bumps four metres apart, their slopes up to sixty degrees.
const steep_graph =
    \\{"surface": "bumps", "nodes": [{"name": "bumps", "kind": "fbm", "frequency": 0.22, "octaves": 1}]}
;

/// A floor, on which what lies side by side touches.
const level_graph =
    \\{"surface": "floor", "nodes": [{"name": "floor", "kind": "constant", "value": 0}]}
;

/// The lands these games are played on; the finest cell of each is about a metre.
const lands = [_]Land{ .plain, .seamless, .planet };

const Land = enum {
    plain,
    seamless,
    planet,
    /// As a cave has it: the finest chunks are a metre wide.
    fine,
    /// The same, with slopes.
    steep,
    /// The same, with none.
    level,

    fn componentsJson(self: Land) []const u8 {
        return switch (self) {
            .plain =>
            \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[256,96,256],"seed":5,"max_height":18,"resolution":8,"detail":5,"seamless":false,"graph":"assets/rolling.gen.json"}}
            ,
            .seamless =>
            \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[256,96,256],"seed":5,"max_height":18,"resolution":8,"detail":5,"seamless":true,"graph":"assets/rolling.gen.json"}}
            ,
            .planet =>
            \\{"Transform":{"position":[0,0,0]},"Planet":{"radius":60,"seed":3,"max_height":6,"resolution":8,"detail":4,"seamless":false,"graph":"assets/rolling.gen.json"}}
            ,
            .fine =>
            \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[64,32,64],"seed":5,"max_height":4,"resolution":8,"detail":6,"seamless":false,"graph":"assets/rolling.gen.json"}}
            ,
            .steep =>
            \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[32,32,32],"seed":5,"max_height":5,"resolution":8,"detail":5,"seamless":false,"graph":"assets/steep.gen.json"}}
            ,
            .level =>
            \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[64,32,64],"seed":5,"max_height":4,"resolution":8,"detail":6,"seamless":false,"graph":"assets/level.gen.json"}}
            ,
        };
    }

    /// How far apart things are put: gravity pulls down, so on a planet they
    /// keep to the ground around its pole.
    fn spacing(self: Land) f32 {
        return switch (self) {
            .plain, .seamless => 13.7,
            .planet => 5.3,
            .fine, .level => 7.3,
            .steep => 2.7,
        };
    }

    /// Over the ground in the middle.
    fn top(self: Land) f32 {
        return if (self == .planet) 66 else 18;
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: api.Entity,
    land: api.Entity,
    kind: Land,
    /// What was put on the ground, or over it.
    things: std.ArrayList(Thing) = .empty,

    const Thing = struct { entity: api.Entity, what: What };
    const What = enum {
        person,
        /// A metre each way.
        crate,
        ball,
        pebble,

        /// How high its middle is over flat ground at rest.
        fn rest(self: What) f32 {
            return switch (self) {
                .person => 0.9,
                .crate => 0.5,
                .ball => 0.4,
                .pebble => 0.15,
            };
        }

        fn componentsJson(self: What) []const u8 {
            return switch (self) {
                .person => "\"CharacterBody\":{}",
                .crate => "\"RigidBody\":{\"motion\":\"dynamic\",\"friction\":1},\"Collider\":{\"shape\":\"box\",\"size\":[0.5,0.5,0.5]}",
                .ball => "\"RigidBody\":{\"motion\":\"dynamic\"},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.4}",
                .pebble => "\"RigidBody\":{\"motion\":\"dynamic\"},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.15}",
            };
        }
    };

    fn init(kind: Land) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "land" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "land", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "land/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/rolling.gen.json", .data = rolling_graph });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/steep.gen.json", .data = steep_graph });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/level.gen.json", .data = level_graph });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const land = try session.ops().spawn(.{ .name = "Land", .components_json = kind.componentsJson() });
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        var self = Fixture{ .tmp = tmp, .root = root, .session = session, .camera = camera, .land = land, .kind = kind };
        self.lookFrom(self.near());
        procgen_ops.sync(session);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.things.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn lookFrom(self: *Fixture, place: [3]f32) void {
        self.session.world.getComponentMut(self.camera, Transform).?.position = math.vec3(place[0], place[1], place[2]);
    }

    /// Over the middle of what stands there.
    fn near(self: *const Fixture) [3]f32 {
        return .{ 0, self.kind.top() + 8, 0 };
    }

    /// Two hundred metres off.
    fn far(self: *const Fixture) [3]f32 {
        return .{ 0, self.kind.top() + 8, -200 };
    }

    /// How far over the finest ground there is a place is, before it was dug.
    fn over(self: *Fixture, place: [3]f32) f32 {
        const world = &self.session.procgen.registry.get(self.land).?.world;
        const ground = world.surfacePoint(place);
        if (self.kind != .planet) return place[1] - ground[1];
        return lengthOf(place) - lengthOf(ground);
    }

    /// The ground over or under a place of the ground plan.
    fn groundAt(self: *Fixture, x: f32, z: f32) f32 {
        const world = &self.session.procgen.registry.get(self.land).?.world;
        if (self.kind != .planet) return world.surfacePoint(.{ x, 0, z })[1];
        // Down the line until it is under the surface: the hills are low.
        var high: f32 = 70;
        var low: f32 = 40;
        while (high - low > 1e-3) {
            const height = (high + low) / 2;
            if (self.over(.{ x, height, z }) > 0) high = height else low = height;
        }
        return high;
    }

    fn at(self: *Fixture, entity: api.Entity) [3]f32 {
        const position = self.session.world.getComponent(entity, Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }

    fn put(self: *Fixture, what: What, x: f32, z: f32, drop: f32) !void {
        var text: [320]u8 = undefined;
        const height = self.groundAt(x, z) + what.rest() + drop;
        const entity = try self.session.ops().spawn(.{ .name = @tagName(what), .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},{s}}}", .{ x, height, z, what.componentsJson() }) });
        try self.things.append(allocator, .{ .entity = entity, .what = what });
    }

    /// A box with its middle at `place` and `half` metres each way from there.
    fn putBox(self: *Fixture, body: []const u8, place: [3]f32, half: f32) !api.Entity {
        var text: [256]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Box", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{{s}}},\"Collider\":{{\"shape\":\"box\",\"size\":[{d},{d},{d}]}}}}", .{ place[0], place[1], place[2], body, half, half, half }) });
    }

    /// People and crates in turn, `across` each way, around the middle.
    fn populate(self: *Fixture, across: usize) !void {
        const spacing = self.kind.spacing();
        const half = @as(f32, @floatFromInt(across - 1)) / 2;
        for (0..across * across) |index| {
            const x = (@as(f32, @floatFromInt(index % across)) - half) * spacing + 0.4;
            const z = (@as(f32, @floatFromInt(index / across)) - half) * spacing - 0.7;
            try self.put(if (index % 2 == 0) .person else .crate, x, z, 0.1);
        }
    }

    /// How many of them are not on the finest ground: under it, or in the air.
    fn lost(self: *Fixture) usize {
        var count: usize = 0;
        for (self.things.items) |thing| {
            const off = self.over(self.at(thing.entity)) - thing.what.rest();
            // A crate that slides down a hill stands on an edge now and then.
            const above: f32 = if (thing.what == .person) 0.6 else 1.2;
            if (off < -0.45 or off > above) count += 1;
        }
        return count;
    }

    fn steps(self: *Fixture, count: usize) !void {
        for (0..count) |_| try self.session.ops().step(1);
    }

    /// Everything the physics says of what moves, in one number.
    fn note(self: *Fixture, hasher: *std.hash.Wyhash) void {
        for (self.things.items) |thing| {
            const transform = self.session.world.getComponent(thing.entity, Transform).?;
            hasher.update(std.mem.asBytes(&@as([4]f32, transform.position))[0..12]);
            hasher.update(std.mem.asBytes(&@as([4]f32, transform.rotation)));
        }
    }
};

fn lengthOf(place: [3]f32) f32 {
    return @sqrt(place[0] * place[0] + place[1] * place[1] + place[2] * place[2]);
}

test "ground_underfoot: people and crates stay on the ground when the camera goes away and comes back" {
    for (lands) |kind| {
        var fixture = try Fixture.init(kind);
        defer fixture.deinit();
        try fixture.populate(5);
        try fixture.session.ops().setPlayState(.playing);
        try fixture.steps(40);
        var lost: [5]usize = undefined;
        lost[0] = fixture.lost();
        for (lost[1..], 0..) |*count, turn| {
            fixture.lookFrom(if (turn % 2 == 0) fixture.far() else fixture.near());
            try fixture.steps(30);
            count.* = fixture.lost();
        }
        errdefer std.debug.print("{s}: of {d}, off the ground with the camera there, away, back, away and back: {any}\n", .{ @tagName(kind), fixture.things.items.len, lost });
        try std.testing.expectEqualSlices(usize, &@as([5]usize, @splat(0)), &lost);
    }
}

test "ground_underfoot: balls find the ground whatever a camera cuts to while they fall" {
    for (lands) |kind| {
        var fixture = try Fixture.init(kind);
        defer fixture.deinit();
        const spacing = kind.spacing() * 0.3;
        for (0..64) |index| {
            const x = (@as(f32, @floatFromInt(index % 8)) - 3.5) * spacing;
            const z = (@as(f32, @floatFromInt(index / 8)) - 3.5) * spacing;
            // A low fall and a high one: pebbles come down with twenty metres a second.
            if (index % 4 == 3) {
                try fixture.put(.pebble, x, z, 20 + @as(f32, @floatFromInt(index % 7)) * 0.3);
            } else try fixture.put(.ball, x, z, 2 + @as(f32, @floatFromInt(index % 5)) * 0.4);
        }
        try fixture.session.ops().setPlayState(.playing);
        const looks = [_][3]f32{ fixture.near(), .{ 90, 30, 60 }, fixture.far(), .{ -70, 40, 10 } };
        for (0..16) |cut| {
            fixture.lookFrom(looks[cut % looks.len]);
            try fixture.steps(10);
        }
        var under: usize = 0;
        for (fixture.things.items) |thing| under += @intFromBool(fixture.over(fixture.at(thing.entity)) < -0.3);
        errdefer std.debug.print("{s}: {d} of 64 balls went through the ground\n", .{ @tagName(kind), under });
        try expectEqual(@as(usize, 0), under);
    }
}

test "ground_underfoot: a world nobody looks at carries what stands on it" {
    for (lands) |kind| {
        var fixture = try Fixture.init(kind);
        defer fixture.deinit();
        try fixture.populate(3);
        try fixture.session.ops().destroy(fixture.camera);
        try fixture.session.ops().setPlayState(.playing);
        try fixture.steps(60);
        errdefer std.debug.print("{s}: {d} of {d} are off the ground\n", .{ @tagName(kind), fixture.lost(), fixture.things.items.len });
        try expectEqual(@as(usize, 0), fixture.lost());
    }
}

test "ground_underfoot: what there is no room to carry stays where it is until there is" {
    var fixture = try Fixture.init(.plain);
    defer fixture.deinit();
    try fixture.populate(5);
    const ground = &fixture.session.procgen.ground;
    var begun: [25][3]f32 = undefined;
    for (fixture.things.items, &begun) |thing, *place| place.* = fixture.at(thing.entity);
    try fixture.session.ops().setPlayState(.playing);
    // Each of them has a chunk of its own under it, at least.
    for ([_]usize{ 6, 2048 }) |most| {
        ground.most_standing = most;
        for (0..60) |_| {
            try fixture.steps(1);
            try expect(ground.standing <= most);
        }
        // They began a little over the ground, so what has it moved.
        var moved: usize = 0;
        for (fixture.things.items, begun) |thing, place| {
            const now = fixture.at(thing.entity);
            moved += @intFromBool(lengthOf(.{ now[0] - place[0], now[1] - place[1], now[2] - place[2] }) > 0.002);
        }
        errdefer std.debug.print("room for {d}: {d} of 25 moved, {d} are off the ground\n", .{ most, moved, fixture.lost() });
        try expectEqual(@as(usize, 0), fixture.lost());
        try expect(ground.warned_full);
        if (most == 6) try expect(moved > 0 and moved <= 6) else try expectEqual(@as(usize, 25), moved);
    }
}

test "ground_underfoot: what sleeps leaves its ground to what moves when there is no other room" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const session = fixture.session;
    const ground = &session.procgen.ground;
    // A crate lies on four chunks or more, and needs as many again while it falls: of the two
    // thousand that stand, some hundreds of crates take all. Here it is a tenth of either.
    ground.most_standing = 200;
    for (0..64) |index| {
        const x = (@as(f32, @floatFromInt(index % 8)) - 3.5) * 5;
        const z = (@as(f32, @floatFromInt(index / 8)) - 3.5) * 5;
        // High enough that one which never came down is told from one that lies.
        try fixture.put(.crate, x, z, 2);
    }
    try fixture.put(.person, -15, 0, 0.1);
    const who = fixture.things.items[64].entity;
    try session.ops().setPlayState(.playing);
    try fixture.steps(600);
    const awake = ground.movers.items.len;
    const hanging = fixture.lost();
    const begun = fixture.at(who);
    for (0..300) |_| {
        _ = session.physics.?.move(who, math.vec3(3, 0, 0));
        try fixture.steps(1);
        try expect(ground.standing <= ground.most_standing);
    }
    const walked = fixture.at(who)[0] - begun[0];
    errdefer std.debug.print("after ten seconds {d} of 65 move and {d} are off the ground; of fifteen metres somebody walked {d:.2}, and {d} are off the ground\n", .{ awake, hanging, walked, fixture.lost() });
    try expect(walked > 14);
    try expectEqual(@as(usize, 0), hanging);
    // Somebody never sleeps.
    try expectEqual(@as(usize, 1), awake);
    // All at once, struck down where most have none.
    for (fixture.things.items[0..64]) |crate| try expect(session.physics.?.setVelocity(crate.entity, math.vec3(1, -8, 0)));
    try fixture.steps(480);
    errdefer std.debug.print("and once struck {d} move\n", .{ground.movers.items.len});
    try expectEqual(@as(usize, 0), fixture.lost());
    try expectEqual(@as(usize, 1), ground.movers.items.len);
}

test "ground_underfoot: what lies against another leaves its ground to it when there is no other room" {
    var fixture = try Fixture.init(.level);
    defer fixture.deinit();
    const ground = &fixture.session.procgen.ground;
    ground.most_standing = 100;
    // Thirty-two crates that lie apart, then one beside each. As long as one of the two has no
    // ground and is held, the other can't sleep.
    for (0..64) |index| {
        const pair = index % 32;
        const x = (@as(f32, @floatFromInt(pair % 8)) - 3.5) * 5 + @as(f32, @floatFromInt(index / 32));
        const z = (@as(f32, @floatFromInt(pair / 8)) - 1.5) * 5;
        // High enough that one which never came down is told from one that lies, and not so
        // high that the two pass each other.
        try fixture.put(.crate, x, z, 0.6);
    }
    try fixture.session.ops().setPlayState(.playing);
    var seconds: usize = 0;
    var hanging: usize = 64;
    while (seconds < 20 and (hanging > 0 or ground.movers.items.len > 0)) : (seconds += 1) {
        try fixture.steps(60);
        try expect(ground.standing <= ground.most_standing);
        hanging = 0;
        for (fixture.things.items) |crate| hanging += @intFromBool(fixture.over(fixture.at(crate.entity)) > crate.what.rest() + 0.4);
    }
    errdefer std.debug.print("after {d} seconds {d} of 64 crates are awake and {d} hang over the ground\n", .{ seconds, ground.movers.items.len, hanging });
    try expectEqual(@as(usize, 0), hanging);
    try expectEqual(@as(usize, 0), ground.movers.items.len);
}

/// Where everything is and which ground stands after each step of a game with little room for
/// it, on a machine that keeps every shape it made, or none it can spare.
fn playInLittleRoom(forgets: bool, told: []u64) !void {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const session = fixture.session;
    const ground = &session.procgen.ground;
    ground.most_standing = 160;
    if (forgets) ground.most_kept = 0;
    for (0..64) |index| try fixture.put(.crate, (@as(f32, @floatFromInt(index % 8)) - 3.5) * 5, (@as(f32, @floatFromInt(index / 8)) - 3.5) * 5, 0.2);
    for (0..4) |index| try fixture.put(.person, (@as(f32, @floatFromInt(index)) - 1.5) * 10 + 2.5, 2.5, 0.1);
    try session.ops().setPlayState(.playing);
    var generator = std.Random.DefaultPrng.init(3);
    const random = generator.random();
    var hasher = std.hash.Wyhash.init(5);
    for (told, 0..) |*number, step| {
        const simulation = session.physics.?;
        if (step > 0) for (fixture.things.items[64..], 0..) |person, index| {
            const angle = @as(f32, @floatFromInt(step)) * 0.004 + @as(f32, @floatFromInt(index)) * 1.6;
            _ = simulation.move(person.entity, math.vec3(4 * @cos(angle), 0, 4 * @sin(angle)));
        };
        // What sleeps where it gave its ground up needs it again.
        if (step % 25 == 24) _ = simulation.setVelocity(fixture.things.items[random.uintLessThan(usize, 64)].entity, math.vec3(random.float(f32) * 6 - 3, 3, random.float(f32) * 6 - 3));
        try fixture.steps(1);
        fixture.note(&hasher);
        var stood = try voxel_ground_ops.Marks.of(session);
        defer stood.deinit(allocator);
        for (stood.standing.items) |chunk| hasher.update(std.mem.asBytes(&chunk.key));
        number.* = hasher.final();
    }
}

test "ground_underfoot: a machine that keeps fewer shapes plays the same game when there is little room" {
    var games: [2][500]u64 = undefined;
    for (&games, [_]bool{ false, true }) |*game, forgets| try playInLittleRoom(forgets, game);
    if (std.mem.indexOfDiff(u64, &games[0], &games[1])) |step| {
        std.debug.print("the two are apart from step {d} on\n", .{step});
        return error.TestUnexpectedResult;
    }
}

test "ground_underfoot: ground stays under what sleeps while there is room, and goes once that is gone" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const ground = &fixture.session.procgen.ground;
    for (0..9) |index| try fixture.put(.crate, (@as(f32, @floatFromInt(index % 3)) - 1) * 7.3, (@as(f32, @floatFromInt(index / 3)) - 1) * 7.3, 0.1);
    try fixture.session.ops().setPlayState(.playing);
    var stood: [2]usize = undefined;
    for (&stood) |*count| {
        try fixture.steps(400);
        try expectEqual(@as(usize, 0), ground.movers.items.len);
        count.* = ground.standing;
    }
    errdefer std.debug.print("under nine crates that sleep {any} chunks stood\n", .{stood});
    try expect(stood[0] >= 9);
    try expectEqual(stood[0], stood[1]);
    for (fixture.things.items) |crate| try fixture.session.ops().destroy(crate.entity);
    try fixture.steps(200);
    try expectEqual(@as(usize, 0), ground.standing);
}

test "ground_underfoot: a ball that reaches into the ground finds it, wherever else was dug" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    try fixture.steps(1);
    // A mast in one corner of the land and a hole in the other: the box about both is the land.
    _ = try session.ops().editPlanet(.{ .entity = fixture.land, .op = .fill, .shape = .box, .center = .{ -30, 2, -30 }, .half_extents = .{ 1, 13, 1 } });
    _ = try session.ops().editPlanet(.{ .entity = fixture.land, .op = .dig, .shape = .box, .center = .{ 30, -8, 30 }, .half_extents = .{ 1, 7, 1 } });
    const bottom = -10.7;
    for ([_]f32{ fixture.groundAt(0.1, 0.1), bottom }) |floor| {
        // Then a pit thirty metres wide.
        if (floor == bottom) _ = try session.ops().editPlanet(.{ .entity = fixture.land, .op = .dig, .shape = .box, .center = .{ 0, bottom + 13, 0 }, .half_extents = .{ 15, 13, 15 } });
        // In a ball of twelve metres there are seven thousand chunks.
        for ([_]f32{ 3, 5, 8, 12 }) |reach| for ([_]bool{ false, true }) |in_it| {
            var out: [16]u32 = undefined;
            // A metre into the floor, or short of any: over the land that slopes.
            const up = if (in_it) reach - 1 else if (floor == bottom) reach + 0.1 else reach * 1.15;
            const count = session.physics.?.overlapSphere(math.vec3(0.1, floor + up, 0.1), reach, .{}, &out);
            errdefer std.debug.print("a ball of {d} m, {d} m over the ground at {d}, finds {d} things\n", .{ reach, up, floor, count });
            try expectEqual(in_it, std.mem.indexOfScalar(u32, out[0..count], fixture.land) != null);
        };
    }
}

test "ground_underfoot: what stands and what lies still has the ground it touches, and no more" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    try fixture.populate(4);
    const ground = &fixture.session.procgen.ground;
    // A dozen chunks of a metre for each of them: of two thousand there is enough for more
    // than a hundred and fifty.
    ground.most_standing = 16 * 12;
    try fixture.session.ops().setPlayState(.playing);
    var most: usize = 0;
    for (0..60) |_| {
        try fixture.steps(1);
        most = @max(most, ground.standing);
    }
    errdefer std.debug.print("{d} people and crates had {d} chunks, {d} are off the ground\n", .{ fixture.things.items.len, most, fixture.lost() });
    try expect(!ground.warned_full);
    try expectEqual(@as(usize, 0), fixture.lost());
}

test "ground_underfoot: ground stands around what is driven fast, for what it knocks away" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const session = fixture.session;
    const ram = try fixture.putBox("\"motion\":\"kinematic\"", .{ -10, fixture.groundAt(-10, 0) + 1, 0 }, 0.5);
    try session.ops().setPlayState(.playing);
    var stood: [2]usize = undefined;
    // Two metres a second, a lift, and thirty.
    for ([_]f32{ 0.03, 0.5 }, &stood) |stride, *count| {
        for (0..10) |_| {
            session.world.getComponentMut(ram, Transform).?.position[0] += stride;
            try fixture.steps(1);
        }
        count.* = session.procgen.ground.standing;
    }
    errdefer std.debug.print("chunks around a lift: {d}, around a ram: {d}\n", .{ stood[0], stood[1] });
    try expectEqual(@as(usize, 0), stood[0]);
    try expect(stood[1] > 0);
}

test "ground_underfoot: what a ram knocks away meets the wall that nothing was near until then" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const session = fixture.session;
    // A room in the rock. Its wall is in the fourth cell of a chunk that begins 46 cm before
    // it: the chunk before that one ends in the first cell, and with the foot of the wall in
    // there it would stop a parcel itself.
    const floor = -9.9;
    const wall = 3.65;
    _ = try session.ops().editPlanet(.{ .entity = fixture.land, .op = .dig, .shape = .box, .center = .{ wall - 1.8, floor + 0.9, 0 }, .half_extents = .{ 1.8, 0.9, 5.6 } });
    var parcels: [7]api.Entity = undefined;
    var rams: [parcels.len]api.Entity = undefined;
    for (&parcels, &rams, 0..) |*parcel, *ram, index| {
        const across = (@as(f32, @floatFromInt(index)) - 3) * 1.5;
        // Five centimetres over the floor, which it is not to be held up by.
        parcel.* = try fixture.putBox("\"motion\":\"dynamic\"", .{ wall - 0.9, floor + 0.3, across }, 0.25);
        // A centimetre behind it, and all bounces off it.
        ram.* = try fixture.putBox("\"motion\":\"kinematic\",\"restitution\":1", .{ wall - 1.46, floor + 0.25, across }, 0.3);
    }
    try session.ops().setPlayState(.playing);
    try fixture.steps(2);
    // One blow at thirty metres a second: a parcel flies on at sixty, a metre in that very
    // step, and the wall is 65 cm before it.
    for (rams) |ram| session.world.getComponentMut(ram, Transform).?.position[0] += 0.5;
    try fixture.steps(1);
    var struck: usize = 0;
    // The ram alone would have pushed it to 16 cm before the wall.
    for (parcels) |parcel| struck += @intFromBool(fixture.at(parcel)[0] > wall - 0.25 - 0.08);
    try fixture.steps(60);
    var out: usize = 0;
    for (parcels) |parcel| {
        const place = fixture.at(parcel);
        out += @intFromBool(place[0] > wall or place[1] < floor);
    }
    errdefer std.debug.print("of {d} parcels {d} came to the wall and {d} went into the rock\n", .{ parcels.len, struck, out });
    try expectEqual(parcels.len, struck);
    try expectEqual(@as(usize, 0), out);
}

test "ground_underfoot: a light crate stays above the ground when something heavy comes down on it" {
    var fixture = try Fixture.init(.steep);
    defer fixture.deinit();
    var crates: [25]api.Entity = undefined;
    for (&crates, 0..) |*crate, index| {
        const x = (@as(f32, @floatFromInt(index % 5)) - 2) * fixture.kind.spacing() + 0.3;
        const z = (@as(f32, @floatFromInt(index / 5)) - 2) * fixture.kind.spacing() - 0.2;
        const ground = fixture.groundAt(x, z);
        crate.* = try fixture.putBox("\"motion\":\"dynamic\",\"friction\":1", .{ x, ground + 0.35, z }, 0.25);
        _ = try fixture.putBox("\"motion\":\"dynamic\",\"friction\":1,\"mass\":2000", .{ x, ground + 1.6, z }, 0.6);
    }
    try fixture.session.ops().setPlayState(.playing);
    try fixture.steps(180);
    var through: usize = 0;
    for (crates) |crate| through += @intFromBool(fixture.over(fixture.at(crate)) < -0.1);
    errdefer std.debug.print("of {d} crates {d} went through the ground\n", .{ crates.len, through });
    try expectEqual(@as(usize, 0), through);
}

test "ground_underfoot: people stay above the ground when what they stand on is struck down" {
    var fixture = try Fixture.init(.fine);
    defer fixture.deinit();
    const session = fixture.session;
    var crates: [9]api.Entity = undefined;
    for (&crates, 0..) |*crate, index| {
        const x = (@as(f32, @floatFromInt(index % 3)) - 1) * fixture.kind.spacing() + 0.4;
        const z = (@as(f32, @floatFromInt(index / 3)) - 1) * fixture.kind.spacing() - 0.7;
        crate.* = try fixture.putBox("\"motion\":\"dynamic\",\"friction\":1,\"mass\":200,\"restitution\":0", .{ x, fixture.groundAt(x, z) + 0.3, z }, 0.25);
        try fixture.put(.person, x, z, 0.6);
    }
    try session.ops().setPlayState(.playing);
    try fixture.steps(20);
    // Down at once, or only as far as the waist, where nothing pushes them up any more.
    for (crates, 0..) |crate, index| try expect(session.physics.?.setVelocity(crate, math.vec3(0, -70 - 10 * @as(f32, @floatFromInt(index)), 0)));
    try fixture.steps(60);
    var inside: usize = 0;
    for (fixture.things.items) |person| inside += @intFromBool(fixture.over(fixture.at(person.entity)) < 0.5);
    errdefer std.debug.print("of {d} people {d} are in the ground\n", .{ crates.len, inside });
    try expectEqual(@as(usize, 0), inside);
}

/// A machine of a match, and what its player looks at.
const Machine = enum {
    /// A camera in the middle that stays; the host only steps.
    still,
    /// A camera that cuts about, a picture drawn before every tick, and in the
    /// tick rays, casts and looks from it all over the land.
    restless,
    /// A server: the scene's own camera, far off.
    server,
};

/// Asks for ground everywhere a camera could, in the middle of a tick, and does
/// nothing with the answers.
const Looker = struct {
    fixture: *Fixture,
    tick: usize = 0,

    fn look(ctx: *anyopaque, session: *Session) void {
        const self: *Looker = @ptrCast(@alignCast(ctx));
        self.tick += 1;
        const simulation = session.physics.?;
        const eye = self.fixture.at(self.fixture.camera);
        const from = math.vec3(eye[0], eye[1], eye[2]);
        for (0..5) |index| {
            const angle = @as(f32, @floatFromInt(index + self.tick)) * 1.31;
            const way = math.vec3(@cos(angle), -0.35, @sin(angle));
            _ = simulation.raycast(from, way, 160);
            _ = simulation.castStatic(from, from + way * @as(math.Vec, @splat(60)), .{});
            var found: [8]api.Entity = undefined;
            _ = simulation.overlapSphere(math.vec3(eye[0] + way[0] * 30, 0, eye[2] + way[2] * 30), 6, .{}, &found);
        }
    }
};

fn match(kind: Land, machine: Machine) !u64 {
    var fixture = try Fixture.init(kind);
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.populate(4);
    // Piles that come down where nothing stood, one after the other, and touch each other
    // and the ground: what is solved in another order comes out otherwise, and that goes by
    // the numbers of the bodies, those of the ground among them.
    const out = kind.spacing() * 1.9;
    for (0..4) |pile| for (0..3) |level| {
        const x = if (pile % 2 == 0) -out else out;
        const z = if (pile / 2 == 0) -out else out;
        const drop = 2.5 + 1.5 * @as(f32, @floatFromInt(pile)) + 1.05 * @as(f32, @floatFromInt(level));
        try fixture.put(.crate, x + @as(f32, @floatFromInt(level)) * 0.2, z, drop);
    };
    var looker = Looker{ .fixture = &fixture };
    if (machine == .restless) session.after_physics = .{ .ctx = &looker, .call = Looker.look };
    defer session.after_physics = null;
    if (machine == .server) fixture.lookFrom(fixture.far());
    try session.ops().setPlayState(.playing);
    var hasher = std.hash.Wyhash.init(3);
    for (0..150) |tick| {
        if (machine == .restless) {
            const angle = @as(f32, @floatFromInt(tick / 7)) * 2.1;
            fixture.lookFrom(.{ @cos(angle) * 70, kind.top() + 5, @sin(angle) * 70 });
            _ = session.pump();
        }
        for (fixture.things.items, 0..) |thing, index| {
            if (thing.what != .person) continue;
            const angle = @as(f32, @floatFromInt(index)) * 0.7 + @as(f32, @floatFromInt(tick / 50));
            _ = session.physics.?.move(thing.entity, math.vec3(@cos(angle) * 4, 0, @sin(angle) * 4));
        }
        try session.ops().step(1);
        fixture.note(&hasher);
    }
    return hasher.final();
}

test "ground_underfoot: machines that look through different cameras play the same game bit for bit" {
    for (lands) |kind| {
        var games: [3]u64 = undefined;
        for (&games, std.enums.values(Machine)) |*game, machine| game.* = try match(kind, machine);
        errdefer std.debug.print("{s}: {any}\n", .{ @tagName(kind), games });
        try expectEqual(games[0], games[1]);
        try expectEqual(games[0], games[2]);
    }
}

/// Places a ray goes down at, to a side of a land. No multiple of three or four: a row
/// after the other then has another mix of borders.
const sounded = 13;
const Soundings = [sounded * sounded]?f32;

/// The ground straight under places over all the land, many of them on the
/// borders of chunks; `null` where a ray found nothing.
fn soundings(fixture: *Fixture, heights: *Soundings) void {
    const wide: f32 = if (fixture.kind == .planet) 34 else 190;
    const world = &fixture.session.procgen.registry.get(fixture.land).?.world;
    const chunk = world.chunkSize(0);
    for (heights, 0..) |*height, index| {
        var x = (@as(f32, @floatFromInt(index % sounded)) / (sounded - 1) - 0.5) * wide;
        var z = (@as(f32, @floatFromInt(index / sounded)) / (sounded - 1) - 0.5) * wide;
        // On a border, a hair beside it, and on the corner of four.
        if (index % 4 > 0) x = @round(x / chunk) * chunk + @as([4]f32, .{ 0, 0, 1e-5, -1e-5 })[index % 4];
        if (index % 3 == 0) z = @round(z / chunk) * chunk;
        const hit = fixture.session.physics.?.raycast(math.vec3(x, 100, z), math.vec3(0, -1, 0), 200);
        height.* = if (hit) |found| found.point[1] - fixture.groundAt(x, z) else null;
    }
}

test "ground_underfoot: a ray far from every camera meets the finest ground, on the borders of chunks too" {
    const Sounder = struct {
        fixture: *Fixture,
        heights: Soundings = undefined,

        fn sound(ctx: *anyopaque, _: *Session) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            soundings(self.fixture, &self.heights);
        }
    };
    for (lands) |kind| {
        var first: ?Soundings = null;
        for ([_]bool{ true, false }) |away| {
            var fixture = try Fixture.init(kind);
            defer fixture.deinit();
            const session = fixture.session;
            fixture.lookFrom(if (away) fixture.far() else fixture.near());
            try session.ops().setPlayState(.playing);
            var sounder = Sounder{ .fixture = &fixture };
            session.after_physics = .{ .ctx = &sounder, .call = Sounder.sound };
            try session.ops().step(1);
            session.after_physics = null;
            var missed: usize = 0;
            var worst: f32 = 0;
            for (sounder.heights) |height| {
                missed += @intFromBool(height == null);
                worst = @max(worst, @abs(height orelse 0));
            }
            // Between two ticks, where a click and the agent's Lua ask.
            var outside: Soundings = undefined;
            soundings(&fixture, &outside);
            var differ: usize = 0;
            for (sounder.heights, outside) |inside, after| differ += @intFromBool(!std.meta.eql(inside, after));
            errdefer std.debug.print("{s}, the camera {s}: {d} of {d} rays found nothing, {d:.2} m off at the worst, {d} answered otherwise after the tick\n", .{ @tagName(kind), if (away) "far off" else "there", missed, sounder.heights.len, worst, differ });
            try expectEqual(@as(usize, 0), missed);
            try expect(worst < 0.6);
            try expectEqual(@as(usize, 0), differ);
            if (first) |before| try std.testing.expectEqualSlices(?f32, &before, &sounder.heights) else first = sounder.heights;
        }
    }
}

test "ground_underfoot: no limb of one who falls goes into the ground, on hills, on steep slopes and on a planet" {
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    for ([_]Land{ .plain, .steep, .planet }) |kind| {
        var fixture = try Fixture.init(kind);
        defer fixture.deinit();
        const session = fixture.session;
        try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "land/assets/climber.glb", .data = glb });
        for (0..9) |index| {
            const x = (@as(f32, @floatFromInt(index % 3)) - 1) * 4;
            const z = (@as(f32, @floatFromInt(index / 3)) - 1) * 4;
            try fixture.put(.person, x, z, 0.5);
            _ = try session.ops().spawn(.{ .name = "Model", .parent = fixture.things.items[index].entity, .components_json =
                \\{"Transform":{"position":[0,-0.9,0]},"MeshRenderer":{"mesh":"assets/climber.glb"},"Animator":{"clip":"Idle"},
                \\ "Ragdoll":{"state":"limp","get_up_after":0}}
            });
        }
        try session.ops().setPlayState(.playing);
        var deepest: f32 = std.math.inf(f32);
        var parts: usize = 0;
        for (0..420) |tick| {
            // Lifted a little and dropped again, hard.
            if (tick % 140 == 100) for (fixture.things.items, 0..) |thing, index| {
                const aside: f32 = @floatFromInt(@as(i32, @intCast(index % 3)) - 1);
                _ = session.physics.?.setVelocity(thing.entity, math.vec3(aside * 3, 4, 2));
            };
            if (tick % 140 == 125) for (fixture.things.items) |thing| {
                _ = session.physics.?.setVelocity(thing.entity, math.vec3(0, -14, 0));
            };
            try fixture.steps(1);
            var records = session.physics.?.backend.three_d.skeletons.records.valueIterator();
            while (records.next()) |record| for (record.*.parts[0..record.*.count]) |part| {
                const middle = part.body.getCenterOfMassPosition();
                deepest = @min(deepest, fixture.over(.{ @floatCast(middle[0]), @floatCast(middle[1]), @floatCast(middle[2]) }));
                parts += 1;
            };
        }
        std.debug.print("\n[limbs] {s}: the lowest middle of a limb was {d:.3} m over the ground", .{ @tagName(kind), deepest });
        try expect(parts > 9 * 10 * 400);
        // As far as the triangles are from the land they are cut from.
        try expect(deepest > -0.12);
    }
}
