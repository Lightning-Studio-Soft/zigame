//! A match that goes back (`rewind.zig`). The same story is told to two levels.
//! One of them hears wrong versions of what comes next, for up to eight ticks at
//! a time, and is put back; the other never does. After every tick they are the
//! same: where everybody is, whose turn it is, and the ground.
const std = @import("std");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const worldDigest = @import("../harness/digest.zig").worldDigest;
const chunk_world = @import("../procgen/chunk_world.zig");
const Graph = @import("../procgen/graph.zig").Graph;
const sources_mod = @import("sources.zig");
const rewind = @import("rewind.zig");
const questions = @import("questions.zig");
const test_stage = @import("test_stage.zig");

const Entity = test_stage.Entity;
const NavAgent = components.NavAgent;
const Stage = test_stage.Stage;
const allocator = testing.allocator;

/// Two halves of a floor with a doorway and a door between them, a loft up a
/// ladder, and a hill to dig in beside them.
const Story = struct {
    stage: Stage,
    graph: Graph,
    /// The hill, another land in its place, and the first one again with digs of
    /// its own: what a game may have there that makes its land anew.
    hills: [3]chunk_world.ChunkWorld,
    standing: usize = 0,
    crate: Entity,
    follower: Entity,
    /// What came of it, so that a test knows that it was about something.
    dug: usize = 0,
    reborn: usize = 0,
    remade: usize = 0,

    const corners = [_][3]f32{ .{ -1, 0, -1 }, .{ -1, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 0, -1 }, .{ 0, 1.5, 0 } };
    const faces = [_]u32{ 0, 1, 2, 0, 2, 3, 0, 1, 4, 1, 2, 4, 2, 3, 4, 3, 0, 4 };

    fn create(threads: u32) !*Story {
        const self = try allocator.create(Story);
        errdefer allocator.destroy(self);
        self.* = .{ .stage = try .init(threads), .graph = undefined, .hills = undefined, .crate = undefined, .follower = undefined };
        errdefer self.stage.deinit();
        self.graph = try .parse(allocator,
            \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 1}]}
        );
        errdefer self.graph.deinit();
        var made: usize = 0;
        errdefer for (self.hills[0..made]) |*hill| hill.deinit();
        for (&self.hills, [_]i32{ 3, 8, 3 }) |*hill, seed| {
            hill.* = try .init(allocator, &self.graph, .{ .kind = .volume, .size = .{ 32, 16, 32 }, .seed = seed, .max_height = 1, .resolution = 8, .detail = 2 }, .{});
            made += 1;
        }
        const stage = &self.stage;
        stage.reader = .{ .context = self, .geometry = geometry, .voxels = voxelsOf };
        const world = &stage.fixture.world;
        _ = try stage.box(.{ -14, -1, -10 }, .{ 14, 0, 10 });
        _ = try stage.box(.{ -14, 0, -0.1 }, .{ -0.6, 3, 0.1 });
        _ = try stage.box(.{ 0.6, 0, -0.1 }, .{ 14, 3, 0.1 });
        const leaf = try stage.box(.{ -0.6, 0, -0.05 }, .{ 0.6, 2.2, 0.05 });
        world.getComponentMut(leaf, components.RigidBody).?.motion = .kinematic;
        try world.setComponent(leaf, components.Door, .{});
        _ = try stage.box(.{ 8, 0, 4 }, .{ 13, 3, 9 });
        const ladder = try stage.box(.{ 7.8, 0, 6.2 }, .{ 8, 3, 6.8 });
        try world.setComponent(ladder, components.NavLink, .{ .kind = .ladder, .start = math.vec3(-0.6, -1.5, 0), .end = math.vec3(0.8, 1.5, 0) });
        self.crate = try stage.box(.{ 3, 0, -5 }, .{ 4.5, 1.5, -3 });
        const hill = try world.createEntity();
        try world.setComponent(hill, Transform, .{ .position = math.vec3(28, 0, 0) });
        try world.setComponent(hill, components.TerrainVolume, .{});
        for (0..5) |index| {
            const across = @as(f32, @floatFromInt(index)) * 2 - 4;
            const side: f32 = if (index % 2 == 0) 7 else -7;
            _ = try self.patrol(.{ across, 0, side }, .{ -across, 0, -side });
        }
        _ = try self.patrol(.{ 6, 0, 6.5 }, .{ 11, 3, 6.5 });
        _ = try self.patrol(.{ 10, 0, -6 }, .{ 24, 0, -4 });
        self.follower = try stage.agent(.{ -10, 0, -6 }, .{ .target = world.entitiesWith(NavAgent)[0], .stop_distance = 1 });
        // A long way needs more than one look.
        stage.navigation.agents.near.patience = 12;
        return self;
    }

    fn destroy(self: *Story) void {
        self.stage.deinit();
        for (&self.hills) |*hill| hill.deinit();
        self.graph.deinit();
        allocator.destroy(self);
    }

    fn geometry(_: *anyopaque, _: []const u8) ?sources_mod.Geometry {
        return .{ .positions = &corners, .indices = &faces };
    }

    fn voxelsOf(context: *anyopaque, _: Entity) ?*const chunk_world.ChunkWorld {
        const self: *Story = @ptrCast(@alignCast(context));
        return &self.hills[self.standing];
    }

    fn patrol(self: *Story, from: [3]f32, to: [3]f32) !Entity {
        var told: NavAgent = .{ .loop = .ping_pong, .point_count = 2 };
        told.points[0] = .{ .position = math.vec3(from[0], from[1], from[2]) };
        told.points[1] = .{ .position = math.vec3(to[0], to[1], to[2]) };
        return self.stage.agent(from, told);
    }

    fn somewhere(random: std.Random) [3]f32 {
        return .{ random.float(f32) * 24 - 12, 0, random.float(f32) * 17 - 8.5 };
    }

    /// One goal in three is up on the hill, so that its ground is asked for.
    fn anywhere(random: std.Random) [3]f32 {
        if (random.uintLessThan(u32, 3) > 0) return somewhere(random);
        return .{ 16 + random.float(f32) * 24, 0, random.float(f32) * 24 - 12 };
    }

    /// Half of what happens in a tick: before the agents walk, or after it.
    /// Each kind of thing comes once in `often` times.
    fn happen(self: *Story, seed: u64, often: u32) !void {
        var generator = std.Random.DefaultPrng.init(seed);
        const random = generator.random();
        const world = &self.stage.fixture.world;
        const people = world.entitiesWith(NavAgent);
        const one = people[random.uintLessThan(usize, people.len)];
        if (random.uintLessThan(u32, often) == 0 and one != self.follower) world.getComponentMut(one, NavAgent).?.goTo(anywhere(random));
        if (random.uintLessThan(u32, often) == 0) {
            const place = somewhere(random);
            world.getComponentMut(self.crate, Transform).?.position = math.vec3(place[0], 0.75, place[2]);
        }
        // Somebody falls, and another one comes on the same id.
        if (random.uintLessThan(u32, often) == 0 and one != self.follower) {
            world.destroyEntity(one);
            const next = try self.patrol(somewhere(random), somewhere(random));
            self.reborn += @intFromBool(next == one);
        }
        if (random.uintLessThan(u32, often) == 0) {
            const target = world.entitiesWith(NavAgent)[0];
            if (target != self.follower) {
                world.getComponentMut(self.follower, NavAgent).?.target = target;
                self.stage.navigation.agents.sendAfter(world, self.follower, target);
            }
        }
        // A table of a file's triangles is brought in, or taken away.
        if (random.uintLessThan(u32, often) == 0) {
            for (world.entitiesWith(components.Collider)) |entity| {
                if (world.getComponent(entity, components.Collider).?.shape != .mesh) continue;
                world.destroyEntity(entity);
                break;
            } else {
                var table: components.Collider = .{ .shape = .mesh, .mesh_len = 16 };
                table.mesh[0..16].* = "assets/table.glb".*;
                const entity = try world.createEntity();
                const place = somewhere(random);
                try world.setComponent(entity, Transform, .{ .position = math.vec3(place[0], 0, place[2]) });
                try world.setComponent(entity, components.Collider, table);
                try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
            }
        }
        if (random.uintLessThan(u32, often) == 0) {
            const place = [3]f32{ random.float(f32) * 24 - 12, 0, random.float(f32) * 24 - 12 };
            _ = try self.hills[self.standing].edit(.{ .op = if (random.boolean()) .dig else .fill, .center = place, .radius = 1.5 + random.float(f32) * 2 });
            self.dug += 1;
        }
        if (random.uintLessThan(u32, often) == 0) {
            self.standing = random.uintLessThan(usize, self.hills.len);
            self.remade += 1;
        }
    }

    fn turn(self: *Story, seed: u64, tick: u64, often: u32) !void {
        const own = seed *% 1_000_003 +% tick * 2;
        try self.happen(own, often);
        try self.stage.tick();
        try self.happen(own + 1, often);
    }

    fn digest(self: *Story) [4]u64 {
        const navigation = &self.stage.navigation;
        const world = &self.stage.fixture.world;
        return .{ navigation.digest() orelse 0, worldDigest(world, &self.stage.fixture.registry), navigation.grounds.built, navigation.grounds.stats().waiting };
    }
};

/// Everything there is of a story between two ticks.
const Save = struct {
    world: WorldSnapshot,
    navigation: ?rewind.Moment,
    standing: usize,
    edits: [3]usize,

    fn of(story: *Story) !Save {
        const navigation = &story.stage.navigation;
        const world = &story.stage.fixture.world;
        navigation.agents.noteBirths(world);
        var taken = try WorldSnapshot.capture(allocator, world);
        errdefer taken.deinit(allocator);
        var edits: [3]usize = undefined;
        for (&story.hills, &edits) |*hill, *count| count.* = hill.edits.count();
        return .{ .world = taken, .navigation = try rewind.save(navigation), .standing = story.standing, .edits = edits };
    }

    fn restore(self: *const Save, story: *Story) !void {
        const world = &story.stage.fixture.world;
        try self.world.restore(world);
        for (&story.hills, self.edits) |*hill, count| _ = try hill.truncateEdits(count);
        story.standing = self.standing;
        rewind.goBack(&story.stage.navigation, if (self.navigation) |*moment| moment else null, world, &story.stage.reader);
    }

    fn forget(self: *Save, story: *Story) void {
        self.world.deinit(allocator);
        if (self.navigation) |moment| rewind.forget(&story.stage.navigation, moment);
    }
};

test "navmesh rewind: what a wrong guess did to the agents and the ground under them is as if it never was, tick by tick" {
    const honest = try Story.create(1);
    defer honest.destroy();
    const misled = try Story.create(3);
    defer misled.destroy();
    for ([_]*Story{ honest, misled }) |story| story.stage.navigation.startRewinding();
    var generator = std.Random.DefaultPrng.init(12);
    const random = generator.random();
    var undone: usize = 0;
    for (0..300) |tick| {
        errdefer std.debug.print("tick {d}, after {d} guesses\n", .{ tick, undone });
        // Every machine of a match saves every tick, whether it goes back or not.
        var unused = try Save.of(honest);
        unused.forget(honest);
        var saves: [8]Save = undefined;
        saves[0] = try .of(misled);
        var count: usize = 1;
        defer for (saves[0..count]) |*save| save.forget(misled);
        const before = misled.digest();
        // The first guess comes before anybody navigated.
        if (tick % 5 == 0) {
            const wrong = random.intRangeAtMost(usize, 1, saves.len);
            for (0..wrong) |later| {
                try misled.turn(1000 + tick, later, 3);
                if (later + 1 == wrong) break;
                saves[count] = try .of(misled);
                count += 1;
            }
            try saves[0].restore(misled);
            undone += wrong;
            try testing.expectEqual(before, misled.digest());
        }
        for ([_]*Story{ honest, misled }) |story| try story.turn(7, tick, 40);
        try testing.expectEqual(honest.digest(), misled.digest());
    }
    // It was about something, in the story and in the guesses.
    try testing.expect(undone > 150);
    try testing.expect(honest.dug > 2 and misled.dug > 60);
    try testing.expect(honest.reborn > 2 and misled.reborn > 40);
    try testing.expect(honest.remade > 2 and misled.remade > 40);
    try testing.expect(honest.stage.navigation.grounds.built > 40);

    // The match is over: they go on in the memory they had, and the next level is like any other.
    for ([_]*Story{ honest, misled }) |story| {
        const navigation = &story.stage.navigation;
        navigation.stopRewinding();
        try story.turn(7, 300, 40);
        try testing.expect(navigation.standing != null);
        navigation.reset();
        try testing.expect(navigation.standing == null and !navigation.outgrown());
        try story.turn(7, 301, 40);
    }
    try testing.expectEqual(honest.digest(), misled.digest());
}

test "navmesh rewind: ground a guess asked for on other land is not there on the land that was" {
    var digests: [2][4]u64 = undefined;
    for ([_]bool{ false, true }, &digests) |guesses, *digest| {
        const story = try Story.create(1);
        defer story.destroy();
        const stage = &story.stage;
        stage.navigation.startRewinding();
        for (0..5) |_| try stage.tick();
        // A corner of the hill nobody walks to, a few of its pieces from who does, and no dig on it.
        const corner: questions.Place = .{ .point = .{ 39, 0, 11 } };
        var save = try Save.of(story);
        defer save.forget(story);
        if (guesses) {
            story.standing = 1;
            var ask: questions.Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
            try testing.expect(try ask.nearest(&.{}, corner, 2) != null);
            try stage.tick();
            try save.restore(story);
        }
        var ask: questions.Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
        try testing.expect(try ask.nearest(&.{}, corner, 2) != null);
        for (0..5) |_| try stage.tick();
        digest.* = story.digest();
    }
    try testing.expectEqual(digests[0], digests[1]);
}

test "navmesh rewind: who comes on the id of whom somebody follows, right before a save, is not followed after it" {
    for ([_]bool{ false, true }) |goes_back| {
        var stage = try Stage.init(1);
        defer stage.deinit();
        _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
        const navigation = &stage.navigation;
        const world = &stage.fixture.world;
        navigation.startRewinding();
        const hare = try stage.agent(.{ 8, 0, 0 }, .{});
        const hound = try stage.agent(.{ -8, 0, 0 }, .{ .target = hare });
        try stage.run(0.5);
        world.destroyEntity(hare);
        try testing.expectEqual(hare, try stage.agent(.{ 8, 0, 8 }, .{}));
        navigation.agents.noteBirths(world);
        var before = try WorldSnapshot.capture(allocator, world);
        defer before.deinit(allocator);
        const moment = (try rewind.save(navigation)).?;
        defer rewind.forget(navigation, moment);
        if (goes_back) {
            try stage.tick();
            try before.restore(world);
            rewind.goBack(navigation, &moment, world, &stage.reader);
        }
        try testing.expectEqual(hare, world.getComponent(hound, NavAgent).?.target);
        try stage.tick();
        try testing.expectEqual(world_mod.null_entity, world.getComponent(hound, NavAgent).?.target);
    }
}

test "navmesh rewind: when more changes than its memory holds it says so, and it can still go back to when it did not" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    _ = try stage.box(.{ -20, -1, -20 }, .{ 20, 0, 20 });
    _ = try stage.agent(.{ 0, 0, 0 }, test_stage.sentTo(.{ 8, 0, 8 }));
    const navigation = &stage.navigation;
    const world = &stage.fixture.world;
    navigation.room = 256 * 1024;
    navigation.startRewinding();
    try stage.tick();
    try testing.expect(!navigation.outgrown());
    navigation.agents.noteBirths(world);
    var before = try WorldSnapshot.capture(allocator, world);
    defer before.deinit(allocator);
    const moment = (try rewind.save(navigation)).?;
    defer rewind.forget(navigation, moment);
    const digest = navigation.digest();

    for (0..500) |index| {
        const place = [3]f32{ @as(f32, @floatFromInt(index % 25)) * 1.4 - 17, 0, @as(f32, @floatFromInt(index / 25)) * 1.6 - 16 };
        _ = try stage.agent(place, test_stage.sentTo(.{ -place[0], 0, -place[2] }));
    }
    try stage.tick();
    try testing.expect(navigation.outgrown());
    try before.restore(world);
    rewind.goBack(navigation, &moment, world, &stage.reader);
    try testing.expect(!navigation.outgrown());
    try testing.expectEqual(digest, navigation.digest());
    try stage.tick();
    try testing.expect(!navigation.outgrown());
}
