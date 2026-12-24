//! What a query finds of ground that only its keeper knows is what it finds of a body
//! there, bit for bit; and what has no ground yet is held, not dropped
//! (docs/PHYSICS.md → "Streamed terrain chunks").
const std = @import("std");
const zm = @import("zmath");
const zphy = @import("zphysics");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// Bumpy ground of two entities, eight pieces of it side by side, moved and turned.
const Bumps = struct {
    /// The pieces lie in the memory of the physics library, which is there for as long as
    /// any world is.
    library: *physics.PhysicsWorld,
    pieces: [8]physics.Piece = undefined,
    count: usize = 0,
    /// What of it the world is told of: nothing, for somebody who has none yet.
    known: bool = true,
    everything: bool = false,
    asked: usize = 0,
    movers: std.ArrayList(physics.Mover) = .empty,
    simulation: ?*physics.PhysicsWorld = null,

    const land = 500;
    const isle = 501;
    const cells = 12;
    const wide: f32 = 6;

    fn init() !Bumps {
        var self = Bumps{ .library = try physics.PhysicsWorld.create(allocator) };
        errdefer self.deinit();
        const turned = zm.normalize4(zm.f32x4(0.0871557, 0, 0.0608, 0.99433));
        for (&self.pieces, 0..) |*piece, index| {
            const column: f32 = @floatFromInt(index % 4);
            const isles = index >= 4;
            piece.* = .{
                .entity = if (isles) isle else land,
                .mesh = try bumpy(column * wide),
                // The second one stands above the first, turned.
                .position = if (isles) .{ 3, 5, -2 } else .{ -12, 0, 0 },
                .rotation = if (isles) turned else .{ 0, 0, 0, 1 },
            };
            self.count += 1;
        }
        return self;
    }

    fn deinit(self: *Bumps) void {
        for (self.pieces[0..self.count]) |piece| piece.mesh.release();
        self.movers.deinit(allocator);
        self.library.destroy();
    }

    /// A square of it that begins at `from` along x.
    fn bumpy(from: f32) !physics.GroundMesh {
        const side = cells + 1;
        const Vertex = extern struct { px: f32, py: f32, pz: f32, nx: f32 = 0, ny: f32 = 1, nz: f32 = 0 };
        var vertices: [side * side]Vertex = undefined;
        var indices: [cells * cells * 6]u32 = undefined;
        for (0..side) |row| for (0..side) |column| {
            const x = from + wide * @as(f32, @floatFromInt(column)) / cells;
            const z = wide * (@as(f32, @floatFromInt(row)) / cells - 0.5);
            vertices[row * side + column] = .{ .px = x, .py = 0.6 * @sin(x * 1.7) * @cos(z * 1.3) + 0.2 * @sin(5 * z + x), .pz = z };
        };
        for (0..cells) |row| for (0..cells) |column| {
            const corner: u32 = @intCast(row * side + column);
            indices[(row * cells + column) * 6 ..][0..6].* = .{ corner, corner + side, corner + 1, corner + 1, corner + side, corner + side + 1 };
        };
        const marks = try physics.ground_border.marksOf(Vertex, allocator, &vertices, &indices);
        defer allocator.free(marks);
        return physics.GroundMesh.build(Vertex, &vertices, &indices, marks);
    }

    fn standIn(self: *const Bumps, world: *physics.PhysicsWorld) !void {
        for (self.pieces, 0..) |piece, index| try world.setGroundMesh(index + 1, piece.entity, piece.mesh, piece.position, piece.rotation);
    }

    fn hook(self: *Bumps) physics.GroundHook {
        return .{ .ctx = self, .ask = ask, .beforeStep = beforeStep };
    }

    fn ask(ctx: *anyopaque, question: *physics.Question) void {
        const self: *Bumps = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        // The last first: whatever the order, it is the nearest that counts.
        var index = self.count;
        while (index > 0) {
            index -= 1;
            if (question.wants(self.pieces[index].entity, false)) question.show(self.pieces[index]);
        }
    }

    fn beforeStep(ctx: *anyopaque, dt: f32) physics.Held {
        const self: *Bumps = @ptrCast(@alignCast(ctx));
        const simulation = self.simulation orelse return .{};
        if (self.everything and !self.known) return .{ .everything = true };
        simulation.movers(allocator, dt, &self.movers) catch return .{ .everything = true };
        for (self.movers.items) |*mover| mover.held = !self.known;
        return .{ .movers = self.movers.items };
    }

    /// This one keeps the ground of `world`, and none of it stands.
    fn keep(self: *Bumps, world: *physics.PhysicsWorld) void {
        self.simulation = world;
        world.setGroundHook(self.hook());
    }

    /// The same, and the four pieces of the land do.
    fn carry(self: *Bumps, world: *physics.PhysicsWorld) !void {
        self.keep(world);
        for (self.pieces[0..4], 0..) |piece, index| try world.setGroundMesh(index + 1, piece.entity, piece.mesh, piece.position, piece.rotation);
    }

    /// How far over the land a place is, null beside it.
    fn over(world: *physics.PhysicsWorld, place: math.Vec) ?f32 {
        if (@abs(place[2]) > 2.9 or @abs(place[0]) > 11.9) return null;
        const share = world.castStatic(math.vec3(place[0], 1.5, place[2]), math.vec3(place[0], -1.5, place[2]), .{}) orelse return null;
        return place[1] - (1.5 - 3 * share);
    }
};

/// A box that moves by itself, `half` metres from its middle to every side.
fn putBox(scene: *World, place: math.Vec, half: f32, mass: f32) !u32 {
    const box = try scene.createEntity();
    try scene.setComponent(box, components.Transform, .{ .position = place });
    try scene.setComponent(box, components.RigidBody, .{ .mass = mass, .friction = 1 });
    try scene.setComponent(box, components.Collider, .{ .shape = .box, .size = math.vec3(half, half, half) });
    return box;
}

fn whereIs(scene: *World, entity: u32) math.Vec {
    return scene.getComponent(entity, components.Transform).?.position;
}

fn play(world: *physics.PhysicsWorld, scene: *World) void {
    world.sync(scene);
    world.step(physics.fixed_dt);
    world.writeBack(scene);
}

/// Things beside the ground, for a query to meet too.
fn furnish(world: *World) !void {
    var random = std.Random.DefaultPrng.init(7);
    for (0..14) |index| {
        const entity = try world.createEntity();
        const place = math.vec3(random.random().float(f32) * 22 - 11, random.random().float(f32) * 7, random.random().float(f32) * 5 - 2.5);
        try world.setComponent(entity, components.Transform, .{ .position = place });
        try world.setComponent(entity, components.RigidBody, .{ .motion = if (index % 3 == 0) .dynamic else .static });
        try world.setComponent(entity, components.Collider, .{ .shape = if (index % 2 == 0) .box else .sphere, .size = math.vec3(0.8, 0.3, 0.5) });
    }
}

/// Everything a query says of one place, for two worlds to agree on.
const Answers = struct {
    ray: ?physics.RaycastHit,
    all: [32]physics.RaycastHit = undefined,
    all_count: usize,
    ball: ?physics.RaycastHit,
    near: [16]u32 = undefined,
    near_count: usize,
    inside: [16]u32 = undefined,
    inside_count: usize,
    line: ?f32,
    blocked: bool,

    fn of(world: *physics.PhysicsWorld, random: std.Random, filter: physics.QueryFilter) Answers {
        const from = math.vec3(random.float(f32) * 24 - 12, random.float(f32) * 9 - 1, random.float(f32) * 6 - 3);
        const along = math.vec3(random.float(f32) * 2 - 1, random.float(f32) * 2 - 1.6, random.float(f32) * 2 - 1);
        const reach = 0.5 + random.float(f32) * 14;
        const radius = 0.05 + random.float(f32) * 1.2;
        const half = math.vec3(0.05 + random.float(f32) * 2, 0.05 + random.float(f32), 0.05 + random.float(f32));
        const turn = zm.normalize4(zm.f32x4(random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32)));
        const to = from + along * @as(math.Vec, @splat(reach));
        var self = Answers{
            .ray = world.raycastFiltered(from, along, reach, filter),
            .all_count = 0,
            .ball = world.sphereCast(from, radius, along, reach, filter),
            .near_count = 0,
            .inside_count = 0,
            .line = world.castStatic(from, to, .{ .ignore = filter.ignore }),
            .blocked = world.lineBlocked(from, to, 1, 2),
        };
        self.all_count = world.raycastAll(from, along, reach, filter, &self.all);
        self.near_count = world.overlapSphere(from, radius, filter, &self.near);
        self.inside_count = world.overlapBox(from, half, turn, filter, &self.inside);
        return self;
    }

    fn agree(self: *const Answers, other: *const Answers) bool {
        if (!std.meta.eql(self.ray, other.ray) or !std.meta.eql(self.ball, other.ball)) return false;
        if (!std.meta.eql(self.line, other.line) or self.blocked != other.blocked) return false;
        if (self.all_count != other.all_count or self.near_count != other.near_count or self.inside_count != other.inside_count) return false;
        for (self.all[0..self.all_count], other.all[0..self.all_count]) |one, two| if (!std.meta.eql(one, two)) return false;
        return std.mem.eql(u32, self.near[0..self.near_count], other.near[0..self.near_count]) and
            std.mem.eql(u32, self.inside[0..self.inside_count], other.inside[0..self.inside_count]);
    }

    fn found(self: *const Answers, entity: u32) usize {
        var count: usize = 0;
        for ([_]?physics.RaycastHit{ self.ray, self.ball }) |answer| if (answer) |hit| {
            count += @intFromBool(hit.entity == entity);
        };
        for (self.all[0..self.all_count]) |hit| count += @intFromBool(hit.entity == entity);
        for (self.near[0..self.near_count]) |one| count += @intFromBool(one == entity);
        for (self.inside[0..self.inside_count]) |one| count += @intFromBool(one == entity);
        return count;
    }
};

test "ground_question: ground its keeper answers for is found as a body of it would be, standing or not" {
    var scene = World.init(allocator);
    defer scene.deinit();
    try furnish(&scene);
    var bumps = try Bumps.init();
    defer bumps.deinit();
    // Its pieces as bodies like any other; kept, and nowhere to be seen; kept, and
    // standing where something moves.
    var worlds: [3]*physics.PhysicsWorld = undefined;
    for (&worlds, 0..) |*world, index| {
        world.* = try physics.PhysicsWorld.create(allocator);
        world.*.sync(&scene);
        if (index != 1) try bumps.standIn(world.*);
        if (index != 0) world.*.setGroundHook(bumps.hook());
    }
    defer for (worlds) |world| world.destroy();
    const ignored = [_]u32{ Bumps.isle, 3 };
    var found = [2]usize{ 0, 0 };
    for (0..600) |round| {
        const filter = physics.QueryFilter{ .ignore = if (round % 3 == 2) &ignored else &.{} };
        var answers: [3]Answers = undefined;
        for (worlds, &answers) |world, *answer| {
            var random = std.Random.DefaultPrng.init(round);
            answer.* = .of(world, random.random(), filter);
        }
        errdefer std.debug.print("question {d}: a body says {any}, {any}, {d} on the line; its keeper {any}, {any}, {d}\n", .{ round, answers[0].ray, answers[0].ball, answers[0].all_count, answers[1].ray, answers[1].ball, answers[1].all_count });
        try expect(answers[0].agree(&answers[1]));
        try expect(answers[0].agree(&answers[2]));
        found[0] += answers[1].found(Bumps.land);
        found[1] += answers[1].found(Bumps.isle);
        if (round % 3 == 2) try expectEqual(@as(usize, 0), answers[1].found(Bumps.isle));
    }
    errdefer std.debug.print("{any} of them found, {d} questions\n", .{ found, bumps.asked });
    try expect(found[0] > 150 and found[1] > 60);
    // Ground is on the first layer, and one that does not look there asks nobody.
    const asked = bumps.asked;
    try expect(worlds[1].raycastFiltered(math.vec3(-9, 8, 0), math.vec3(0, -1, 0), 20, .{ .layer_mask = 2 }) == null);
    try expectEqual(asked, bumps.asked);
}

test "ground_question: a line keeps the nearest there is room for" {
    var hits = physics.Question.Hits{};
    var random = std.Random.DefaultPrng.init(3);
    var all: [200]physics.RaycastHit = undefined;
    for (&all, 0..) |*hit, index| {
        hit.* = .{ .entity = @intCast(index % 7), .point = @splat(0), .normal = @splat(0), .distance = @floatFromInt(random.random().uintLessThan(u32, 90)) };
        hits.add(hit.*);
    }
    std.mem.sort(physics.RaycastHit, &all, {}, physics.Question.Hits.closer);
    try expectEqual(@as(usize, physics.Question.Hits.most), hits.count);
    for (hits.items, all[0..hits.items.len]) |kept, wanted| {
        try expectEqual(wanted.distance, kept.distance);
        try expectEqual(wanted.entity, kept.entity);
    }
}

test "ground_question: what has no ground yet stays where it is, and goes on when it has" {
    var scene = World.init(allocator);
    defer scene.deinit();
    const ball = try scene.createEntity();
    try scene.setComponent(ball, components.Transform, .{ .position = math.vec3(-9, 6, 0) });
    try scene.setComponent(ball, components.RigidBody, .{});
    try scene.setComponent(ball, components.Collider, .{ .shape = .sphere, .size = math.vec3(0.4, 0.4, 0.4) });
    const walker = try scene.createEntity();
    try scene.setComponent(walker, components.Transform, .{ .position = math.vec3(-3, 6, 0) });
    try scene.setComponent(walker, components.CharacterBody, .{});
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    var bumps = try Bumps.init();
    defer bumps.deinit();
    bumps.simulation = world;
    world.setGroundHook(bumps.hook());
    const placeOf = struct {
        fn of(from: *World, entity: u32) [3]f32 {
            const at = from.getComponent(entity, components.Transform).?.position;
            return .{ at[0], at[1], at[2] };
        }
    }.of;
    var speeds: [2][3]f32 = undefined;
    // A second of falling, then one without ground, then one without memory for it.
    for (0..20) |_| {
        world.sync(&scene);
        world.step(physics.fixed_dt);
        world.writeBack(&scene);
    }
    const before = [2][3]f32{ placeOf(&scene, ball), placeOf(&scene, walker) };
    const velocity = world.getVelocity(ball).?;
    speeds[0] = .{ velocity[0], velocity[1], velocity[2] };
    try expect(before[0][1] < 5.9 and before[1][1] < 5.9);
    bumps.known = false;
    for (0..120) |frame| {
        bumps.everything = frame >= 60;
        world.sync(&scene);
        world.step(physics.fixed_dt);
        world.writeBack(&scene);
    }
    errdefer std.debug.print("held at {any} and {any}, they came to {any} and {any}\n", .{ before[0], before[1], placeOf(&scene, ball), placeOf(&scene, walker) });
    try expectEqual(before[0], placeOf(&scene, ball));
    try expectEqual(before[1], placeOf(&scene, walker));
    const after = world.getVelocity(ball).?;
    speeds[1] = .{ after[0], after[1], after[2] };
    try expectEqual(speeds[0], speeds[1]);
    // It falls on, and lands on what is there now.
    bumps.known = true;
    try bumps.standIn(world);
    for (0..80) |_| {
        world.sync(&scene);
        world.step(physics.fixed_dt);
        world.writeBack(&scene);
    }
    for ([2]u32{ ball, walker }) |entity| {
        const at = placeOf(&scene, entity);
        try expect(at[1] > -1 and at[1] < 2.5);
    }
}

test "ground_question: a small ball that falls fast stops at the ground" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    // Whoever is told first of whom: the balls, or that somebody keeps ground.
    for ([_]bool{ false, true }) |late| {
        var scene = World.init(allocator);
        defer scene.deinit();
        const world = try physics.PhysicsWorld.create(allocator);
        defer world.destroy();
        var balls: [40]u32 = undefined;
        for (&balls, 0..) |*ball, index| {
            ball.* = try scene.createEntity();
            const part: f32 = @floatFromInt(index);
            // Each comes to the ground at another moment of its step.
            try scene.setComponent(ball.*, components.Transform, .{ .position = math.vec3(-8 + 0.35 * part, 4 + 0.09 * part, 0) });
            try scene.setComponent(ball.*, components.RigidBody, .{ .restitution = 0 });
            try scene.setComponent(ball.*, components.Collider, .{ .shape = .sphere, .radius = 0.12 });
        }
        if (late) world.sync(&scene);
        world.setGroundHook(bumps.hook());
        for (bumps.pieces[0..4], 0..) |piece, index| try world.setGroundMesh(index + 1, piece.entity, piece.mesh, piece.position, piece.rotation);
        if (!late) world.sync(&scene);
        // Over half a metre a step.
        for (balls) |ball| try expect(world.setVelocity(ball, math.vec3(0, -35, 0)));
        var under: [balls.len]bool = @splat(false);
        for (0..20) |_| {
            world.step(physics.fixed_dt);
            world.writeBack(&scene);
            for (balls, &under) |ball, *is_under| {
                const at = scene.getComponent(ball, components.Transform).?.position;
                // One that slid down a slope and over the end of it did not go through.
                if (at[1] < -1.2 and @abs(at[2]) < 2.5) is_under.* = true;
            }
        }
        var through: usize = 0;
        for (under) |is_under| through += @intFromBool(is_under);
        errdefer std.debug.print("told of the ground {s}: {d} of {d} went through\n", .{ if (late) "after them" else "first", through, balls.len });
        try expectEqual(@as(usize, 0), through);
    }
}

test "ground_question: what something heavy presses into the ground does not go through it" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    try bumps.carry(world);
    // Crates of a kilogram on the slopes, and two tonnes over each that fall on it.
    var crates: [21]u32 = undefined;
    var blocks: [crates.len]u32 = undefined;
    for (&crates, &blocks, 0..) |*crate, *block, index| {
        const x = -11 + 1.8 * @as(f32, @floatFromInt(index % 7));
        const z = 2 * (@as(f32, @floatFromInt(index / 7)) - 1);
        const ground = -(Bumps.over(world, math.vec3(x, 0, z)) orelse return error.TestUnexpectedResult);
        crate.* = try putBox(&scene, math.vec3(x, ground + 0.35, z), 0.25, 1);
        block.* = try putBox(&scene, math.vec3(x, ground + 1.6, z), 0.6, 2000);
    }
    var under: [crates.len]bool = @splat(false);
    for (0..180) |tick| {
        play(world, &scene);
        if (tick % 5 != 0) continue;
        for (crates, &under) |crate, *is_under| {
            if (Bumps.over(world, whereIs(&scene, crate))) |height| is_under.* = is_under.* or height < -0.02;
        }
    }
    var through: usize = 0;
    for (under) |is_under| through += @intFromBool(is_under);
    errdefer std.debug.print("of {d} crates {d} went through the ground\n", .{ crates.len, through });
    try expectEqual(@as(usize, 0), through);
    // Once the weight is off, each comes up again. One that sleeps does not know it is.
    for (blocks) |block| scene.destroyEntity(block);
    play(world, &scene);
    world.wakeIn(.{ -13, -3, -4 }, .{ 13, 3, 4 });
    for (0..120) |_| play(world, &scene);
    for (crates) |crate| {
        const height = Bumps.over(world, whereIs(&scene, crate)) orelse continue;
        errdefer std.debug.print("a crate stays {d} m over the ground, at {any} m/s\n", .{ height, world.getVelocity(crate) });
        try expect(height > 0.15);
    }
}

test "ground_question: what goes along the ground instead of into it does not go through a wall" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    // None of it stands: what keeps a crate out of the ground is the look at the way it went.
    bumps.keep(world);
    var crates: [12]u32 = undefined;
    var places: [crates.len]math.Vec = undefined;
    for (&crates, &places, 0..) |*crate, *place, index| {
        // Each on a slope, with a wall on every side, three centimetres from it.
        const x = -8.3 + 1.5 * @as(f32, @floatFromInt(index));
        const ground = -(Bumps.over(world, math.vec3(x, 0, 0.2)) orelse return error.TestUnexpectedResult);
        place.* = math.vec3(x, ground + 0.3, 0.2);
        crate.* = try putBox(&scene, place.*, 0.25, 1);
        for ([_]math.Vec{ math.vec3(-0.33, 0, 0), math.vec3(0.33, 0, 0), math.vec3(0, 0, -0.33), math.vec3(0, 0, 0.33) }) |aside| {
            const wall = try scene.createEntity();
            const size = if (aside[0] != 0) math.vec3(0.05, 1, 0.38) else math.vec3(0.38, 1, 0.05);
            try scene.setComponent(wall, components.Transform, .{ .position = place.* + aside });
            try scene.setComponent(wall, components.RigidBody, .{ .motion = .static });
            try scene.setComponent(wall, components.Collider, .{ .shape = .box, .size = size });
        }
    }
    world.sync(&scene);
    // A metre and a half a step, straight down.
    for (crates) |crate| try expect(world.setVelocity(crate, math.vec3(0, -90, 0)));
    for (0..20) |_| play(world, &scene);
    var out: usize = 0;
    var through: usize = 0;
    for (crates, places) |crate, place| {
        const now = whereIs(&scene, crate);
        out += @intFromBool(@max(@abs(now[0] - place[0]), @abs(now[2] - place[2])) > 0.3);
        through += @intFromBool((Bumps.over(world, now) orelse 1) < -0.02);
    }
    errdefer std.debug.print("of {d} crates {d} went through a wall and {d} into the ground\n", .{ crates.len, out, through });
    try expectEqual(@as(usize, 0), out);
    try expectEqual(@as(usize, 0), through);
}

test "ground_question: what is in the ground comes out of it" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    try bumps.carry(world);
    var crates: [9]u32 = undefined;
    for (&crates, 0..) |*crate, index| {
        const x = -8 + 2 * @as(f32, @floatFromInt(index));
        const ground = -(Bumps.over(world, math.vec3(x, 0, 0)) orelse return error.TestUnexpectedResult);
        crate.* = try putBox(&scene, math.vec3(x, ground - 0.4, 0), 0.25, 1);
    }
    world.sync(&scene);
    for (crates) |crate| try expect(world.setVelocity(crate, math.vec3(0, 8, 0)));
    for (0..30) |_| play(world, &scene);
    var inside: usize = 0;
    for (crates) |crate| inside += @intFromBool((Bumps.over(world, whereIs(&scene, crate)) orelse 1) < 0);
    errdefer std.debug.print("of {d} crates {d} stay in the ground\n", .{ crates.len, inside });
    try expectEqual(@as(usize, 0), inside);
}

test "ground_question: what a blow wakes does not go into the ground within that step" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    bumps.keep(world);
    // Columns of three crates that float and sleep, the lowest just over the ground.
    var columns: [5][3]u32 = undefined;
    for (&columns, 0..) |*column, index| {
        const x = -8 + 4 * @as(f32, @floatFromInt(index));
        const ground = -(Bumps.over(world, math.vec3(x, 0, 0)) orelse return error.TestUnexpectedResult);
        for (column, 0..) |*crate, level| {
            crate.* = try putBox(&scene, math.vec3(x, ground + 0.35 + 0.5 * @as(f32, @floatFromInt(level)), 0), 0.25, if (level == 2) 20 else 1);
            scene.getComponentMut(crate.*, components.RigidBody).?.gravity_scale = 0;
        }
    }
    for (0..60) |_| play(world, &scene);
    try expectEqual(@as(usize, 0), bumps.movers.items.len);
    // The one on top is struck, and is all that is awake when the step begins.
    for (columns, 0..) |column, index| try expect(world.setVelocity(column[2], math.vec3(0, -40 - 20 * @as(f32, @floatFromInt(index)), 0)));
    play(world, &scene);
    try expectEqual(columns.len, bumps.movers.items.len);
    var inside: usize = 0;
    for (0..20) |_| {
        for (columns) |column| for (column) |crate| {
            inside += @intFromBool((Bumps.over(world, whereIs(&scene, crate)) orelse 1) < -0.02);
        };
        errdefer std.debug.print("of {d} crates {d} went into the ground\n", .{ 3 * columns.len, inside });
        try expectEqual(@as(usize, 0), inside);
        play(world, &scene);
    }
}

/// What Jolt calls a mistake in a build that looks for them, counted until `end` instead of
/// a stop at the first.
const Mistakes = struct {
    var count: usize = 0;

    fn begin() void {
        count = 0;
        zphy.registerAssertFailed(&note);
    }

    fn end() void {
        zphy.registerAssertFailed(null);
    }

    fn note(expression: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: u32) callconv(.c) bool {
        if (count == 0) std.debug.print("Jolt: {s}\n", .{expression orelse "?"});
        count += 1;
        return false;
    }
};

test "ground_question: what a joint wakes does not go into the ground within that step either" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    bumps.keep(world);
    // Pairs of crates that float and sleep, tied to each other, the lower just over the ground.
    var pairs: [5][2]u32 = undefined;
    for (&pairs, 0..) |*pair, index| {
        const x = -8 + 4 * @as(f32, @floatFromInt(index));
        const ground = -(Bumps.over(world, math.vec3(x, 0, 0)) orelse return error.TestUnexpectedResult);
        for (pair, 0..) |*crate, level| {
            crate.* = try putBox(&scene, math.vec3(x, ground + 0.35 + 1.2 * @as(f32, @floatFromInt(level)), 0), 0.25, if (level == 1) 20 else 1);
            scene.getComponentMut(crate.*, components.RigidBody).?.gravity_scale = 0;
        }
        try scene.setComponent(pair[1], components.Joint, .{ .kind = .point, .target = pair[0], .anchor = math.vec3(0, -1.2, 0) });
    }
    for (0..60) |_| play(world, &scene);
    try expectEqual(@as(usize, 0), bumps.movers.items.len);
    // The upper one is struck, and is all that is awake when the step begins.
    Mistakes.begin();
    defer Mistakes.end();
    for (pairs, 0..) |pair, index| try expect(world.setVelocity(pair[1], math.vec3(0, -40 - 20 * @as(f32, @floatFromInt(index)), 0)));
    play(world, &scene);
    try expectEqual(pairs.len, bumps.movers.items.len);
    var inside: usize = 0;
    for (0..20) |_| {
        for (pairs) |pair| for (pair) |crate| {
            inside += @intFromBool((Bumps.over(world, whereIs(&scene, crate)) orelse 1) < -0.02);
        };
        errdefer std.debug.print("of {d} tied crates {d} went into the ground; Jolt calls {d} things a mistake\n", .{ 2 * pairs.len, inside, Mistakes.count });
        try expectEqual(@as(usize, 0), inside);
        try expectEqual(@as(usize, 0), Mistakes.count);
        play(world, &scene);
    }
}

test "ground_question: a door that is hung in the ground stops at it and comes to rest" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    // The door has the joint, or the post that holds it.
    for ([_]bool{ false, true }) |by_post| {
        var scene = World.init(allocator);
        defer scene.deinit();
        const world = try physics.PhysicsWorld.create(allocator);
        defer world.destroy();
        try bumps.carry(world);
        // A metre wide and two high, their middle three centimetres in the ground.
        var doors: [14]u32 = undefined;
        var hinges: [doors.len]math.Vec = undefined;
        for (&doors, &hinges, 0..) |*door, *hinge, index| {
            const x = -10.5 + 3 * @as(f32, @floatFromInt(index % 7));
            const z: f32 = if (index < 7) -1.5 else 1.5;
            const place = math.vec3(x, -(Bumps.over(world, math.vec3(x, 0, z)) orelse return error.TestUnexpectedResult) - 0.03, z);
            hinge.* = place - math.vec3(0.5, 0, 0);
            door.* = try scene.createEntity();
            try scene.setComponent(door.*, components.Transform, .{ .position = place });
            try scene.setComponent(door.*, components.RigidBody, .{ .mass = 20 });
            try scene.setComponent(door.*, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 1, 0.05) });
            var joint = components.Joint{ .kind = .hinge, .axis = math.vec3(0, 1, 0), .limited = true, .limit_min = -120, .limit_max = 120, .friction = 10 };
            if (!by_post) {
                joint.anchor = math.vec3(-0.5, 0, 0);
                try scene.setComponent(door.*, components.Joint, joint);
                continue;
            }
            const post = try scene.createEntity();
            joint.target = door.*;
            try scene.setComponent(post, components.Transform, .{ .position = hinge.* });
            try scene.setComponent(post, components.RigidBody, .{ .motion = .static });
            try scene.setComponent(post, components.Collider, .{ .shape = .box, .size = math.vec3(0.05, 1, 0.05) });
            try scene.setComponent(post, components.Joint, joint);
        }
        var paths: [doors.len]f32 = @splat(0);
        // Whether the middle of each was over the ground yet, and how far under it since.
        var out: [doors.len]bool = @splat(false);
        var under: [doors.len]f32 = @splat(0);
        var before: [doors.len]math.Vec = undefined;
        for (0..1200) |tick| {
            // Somebody pushes at them twice, once from either side.
            if (tick == 1 or tick == 201) for (doors) |door| try expect(world.setVelocity(door, math.vec3(0, 0, if (tick == 1) 2 else -2)));
            play(world, &scene);
            for (doors, &before, &paths, &out, &under) |door, *then, *path, *is_out, *deep| {
                const now = whereIs(&scene, door);
                const way: [4]f32 = now - then.*;
                if (tick > 600) path.* += @sqrt(way[0] * way[0] + way[1] * way[1] + way[2] * way[2]);
                const over = Bumps.over(world, now) orelse return error.TestUnexpectedResult;
                is_out.* = is_out.* or over > 0.001;
                if (is_out.*) deep.* = @max(deep.*, -over);
                then.* = now;
            }
        }
        var restless: usize = 0;
        var sunk: usize = 0;
        for (paths, under) |path, deep| {
            restless += @intFromBool(path > 0.05);
            sunk += @intFromBool(deep > 0.02);
        }
        errdefer std.debug.print("held by a post {}: in the ten seconds from seven after the last push the doors went {any} m\n", .{ by_post, paths });
        errdefer std.debug.print("those that were over the ground went under it by {any} m\n", .{under});
        try expectEqual(@as(usize, 0), restless);
        try expectEqual(@as(usize, 0), sunk);
        for (doors, hinges) |door, hinge| {
            const arm: [4]f32 = whereIs(&scene, door) - hinge;
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), @sqrt(arm[0] * arm[0] + arm[1] * arm[1] + arm[2] * arm[2]), 0.05);
        }
    }
}

test "ground_question: who stands on a crate that is struck down is not taken into the ground" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    try bumps.carry(world);
    var people: [5]u32 = undefined;
    var crates: [people.len]u32 = undefined;
    for (&people, &crates, 0..) |*person, *crate, index| {
        const x = -8 + 4 * @as(f32, @floatFromInt(index));
        const ground = -(Bumps.over(world, math.vec3(x, 0, 0)) orelse return error.TestUnexpectedResult);
        crate.* = try putBox(&scene, math.vec3(x, ground + 0.6, 0), 0.25, 500);
        const body = scene.getComponentMut(crate.*, components.RigidBody).?;
        body.gravity_scale = 0;
        body.restitution = 0;
        person.* = try scene.createEntity();
        try scene.setComponent(person.*, components.Transform, .{ .position = math.vec3(x, ground + 0.6 + 0.25 + 0.9, 0) });
        try scene.setComponent(person.*, components.CharacterBody, .{});
    }
    for (0..5) |_| play(world, &scene);
    // Down at once, or only as far as the waist, where nothing pushes them up any more.
    for (people, crates, 0..) |person, crate, index| {
        try expectEqual(crate, (world.groundInfo(person) orelse return error.TestUnexpectedResult).entity);
        try expect(world.setVelocity(crate, math.vec3(0, -150 + 17 * @as(f32, @floatFromInt(index)), 0)));
    }
    var inside: usize = 0;
    for (0..60) |_| play(world, &scene);
    for (people) |person| inside += @intFromBool((Bumps.over(world, whereIs(&scene, person)) orelse 1) < 0.5);
    errdefer std.debug.print("of {d} people {d} are in the ground\n", .{ people.len, inside });
    try expectEqual(@as(usize, 0), inside);
}

test "ground_question: people are told by the ball they stand on, and as far as their floor takes them" {
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    const floor = try scene.createEntity();
    try scene.setComponent(floor, components.Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try scene.setComponent(floor, components.RigidBody, .{ .motion = .static });
    try scene.setComponent(floor, components.Collider, .{ .shape = .box, .size = math.vec3(20, 0.5, 5) });
    const crate = try putBox(&scene, math.vec3(5, 0.25, 0), 0.25, 50);
    const low = try scene.createEntity();
    try scene.setComponent(low, components.Transform, .{ .position = math.vec3(-5, 0.9, 0) });
    try scene.setComponent(low, components.CharacterBody, .{ .crouch = true, .crouch_height = 1 });
    const rider = try scene.createEntity();
    try scene.setComponent(rider, components.Transform, .{ .position = math.vec3(5, 1.4, 0) });
    try scene.setComponent(rider, components.CharacterBody, .{});
    for (0..30) |_| play(world, &scene);
    try expectEqual(crate, (world.groundInfo(rider) orelse return error.TestUnexpectedResult).entity);
    // Something knocks the crate away: a metre a step.
    try expect(world.setVelocity(crate, math.vec3(60, 0, 0)));
    var movers: std.ArrayList(physics.Mover) = .empty;
    defer movers.deinit(allocator);
    try world.movers(allocator, physics.fixed_dt, &movers);
    try expectEqual(low, movers.items[0].who);
    try expectEqual(rider, movers.items[1].who);
    errdefer std.debug.print("a low one is told {d} m up and a rider {d}, who comes {d} m far\n", .{ movers.items[0].middle[1], movers.items[1].middle[1], movers.items[1].box.max[0] - whereIs(&scene, rider)[0] });
    // Both by the ball of 40 cm they stand on, the rider's on a crate of half a metre.
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), movers.items[0].middle[1], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), movers.items[1].middle[1], 0.05);
    try expect(movers.items[1].box.max[0] > whereIs(&scene, rider)[0] + 1.4);
}

test "ground_question: what moves on its own moves the same whether the way it went is looked at or not" {
    var bumps = try Bumps.init();
    defer bumps.deinit();
    var ends: [2][24]math.Vec = undefined;
    for (&ends, 0..) |*places, round| {
        var scene = World.init(allocator);
        defer scene.deinit();
        const world = try physics.PhysicsWorld.create(allocator);
        defer world.destroy();
        try bumps.carry(world);
        // Nobody says what moves.
        if (round == 1) bumps.simulation = null;
        var things: [places.len]u32 = undefined;
        for (&things, 0..) |*thing, index| {
            const part: f32 = @floatFromInt(index);
            thing.* = try putBox(&scene, math.vec3(-11 + 0.9 * part, 2 + 0.07 * part, 1.5 * @sin(part)), 0.2, 1 + part);
            if (index % 3 == 0) scene.getComponentMut(thing.*, components.Collider).?.* = .{ .shape = .sphere, .radius = 0.2 };
        }
        world.sync(&scene);
        for (things, 0..) |thing, index| {
            const part: f32 = @floatFromInt(index);
            try expect(world.setVelocity(thing, math.vec3(6 * @cos(part), -2 * part, 2 * @sin(part))));
        }
        for (0..240) |_| play(world, &scene);
        for (things, places) |thing, *place| place.* = whereIs(&scene, thing);
    }
    for (ends[0], ends[1]) |one, other| try expectEqual(@as([4]f32, one), @as([4]f32, other));
}

test "ground_question: what moves is told in one order, with all it may reach" {
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    var bodies: [6]u32 = undefined;
    for (&bodies, 0..) |*entity, index| {
        entity.* = try scene.createEntity();
        const at: f32 = @floatFromInt(index);
        try scene.setComponent(entity.*, components.Transform, .{ .position = math.vec3(10 * at, 20, 0) });
        if (index % 3 == 2) {
            try scene.setComponent(entity.*, components.CharacterBody, .{});
            continue;
        }
        try scene.setComponent(entity.*, components.RigidBody, .{ .motion = if (index == 4) .static else .dynamic });
        try scene.setComponent(entity.*, components.Collider, .{ .shape = .box, .size = math.vec3(1, 1, 1) });
    }
    world.sync(&scene);
    try expect(world.setVelocity(bodies[1], math.vec3(60, 0, 0)));
    var movers: std.ArrayList(physics.Mover) = .empty;
    defer movers.deinit(allocator);
    try world.movers(allocator, physics.fixed_dt, &movers);
    // Two characters, then three bodies: the static one goes nowhere by itself.
    try expectEqual(@as(usize, 5), movers.items.len);
    try expectEqual(bodies[2], movers.items[0].who);
    try expectEqual(bodies[5], movers.items[1].who);
    for (movers.items[0..2]) |mover| try expect(mover.character);
    for (movers.items[2..], 0..) |mover, index| {
        try expect(!mover.character and !mover.held);
        if (index > 0) try expect(mover.who > movers.items[1 + index].who);
    }
    // One at sixty metres a second is a metre further on after the step.
    var quick: usize = 0;
    for (movers.items) |mover| {
        if (mover.box.min[0] > 10 or mover.box.max[0] < 10) continue;
        quick += 1;
        try std.testing.expectApproxEqAbs(@as(f32, 9), mover.box.min[0], 0.2);
        try std.testing.expectApproxEqAbs(@as(f32, 12), mover.box.max[0], 0.2);
    }
    try expectEqual(@as(usize, 1), quick);
    // What they reach is the same whoever asks how often.
    var again: std.ArrayList(physics.Mover) = .empty;
    defer again.deinit(allocator);
    try world.movers(allocator, physics.fixed_dt, &again);
    for (movers.items, again.items) |one, other| try std.testing.expectEqualSlices(u8, std.mem.asBytes(&one), std.mem.asBytes(&other));
}

test "ground_question: a person reaches as far as a step, and what is driven says how far it goes" {
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    const person = try scene.createEntity();
    try scene.setComponent(person, components.Transform, .{ .position = math.vec3(0, 20, 0) });
    try scene.setComponent(person, components.CharacterBody, .{});
    var driven: [2]u32 = undefined;
    for (&driven, 0..) |*entity, index| {
        entity.* = try scene.createEntity();
        try scene.setComponent(entity.*, components.Transform, .{ .position = math.vec3(0, 20, 10 + 10 * @as(f32, @floatFromInt(index))) });
        // The second is a trigger: it pushes nothing.
        try scene.setComponent(entity.*, components.RigidBody, .{ .motion = .kinematic, .is_trigger = index == 1 });
        try scene.setComponent(entity.*, components.Collider, .{ .shape = .box, .size = math.vec3(1, 1, 1) });
    }
    world.sync(&scene);
    for (driven) |entity| scene.getComponentMut(entity, components.Transform).?.position[0] += 0.5;
    world.sync(&scene);
    var movers: std.ArrayList(physics.Mover) = .empty;
    defer movers.deinit(allocator);
    try world.movers(allocator, physics.fixed_dt, &movers);
    try expectEqual(@as(usize, 2), movers.items.len);
    // Its capsule, a stair either way, and what Jolt feels for around it.
    const one = movers.items[0];
    try expect(one.character and one.who == person);
    for ([3]f32{ 0.4 + 0.3, 0.9 + 0.3 + 0.3, 0.4 + 0.3 }, [3]f32{ 0, 20, 0 }, one.box.min, one.box.max) |reach, middle, low, high| {
        try std.testing.expectApproxEqAbs(middle - reach, low, 0.01);
        try std.testing.expectApproxEqAbs(middle + reach, high, 0.01);
    }
    const other = movers.items[1];
    try expect(other.driven and !other.character);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), other.way, 0.01);
    // It goes where it is told to, whoever has no ground for it.
    var bumps = try Bumps.init();
    defer bumps.deinit();
    bumps.simulation = world;
    bumps.known = false;
    world.setGroundHook(bumps.hook());
    world.step(physics.fixed_dt);
    const met = world.raycast(math.vec3(1.4, 30, 10), math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
    try expectEqual(driven[0], met.entity);
}

test "ground_question: what is tied to something fast goes as far within the step" {
    var scene = World.init(allocator);
    defer scene.deinit();
    const world = try physics.PhysicsWorld.create(allocator);
    defer world.destroy();
    // A ram; a crate tied to it, one whose joint is off, and one that is free.
    var things: [4]u32 = undefined;
    for (&things, 0..) |*entity, index| {
        entity.* = try scene.createEntity();
        try scene.setComponent(entity.*, components.Transform, .{ .position = math.vec3(0, 20, 4 * @as(f32, @floatFromInt(index))) });
        try scene.setComponent(entity.*, components.RigidBody, .{ .motion = if (index == 0) .kinematic else .dynamic });
        try scene.setComponent(entity.*, components.Collider, .{ .shape = .box, .size = math.vec3(1, 1, 1) });
        if (index == 1 or index == 2) try scene.setComponent(entity.*, components.Joint, .{ .kind = .point, .target = things[0], .anchor = math.vec3(0, 0, -2), .enabled = index == 1 });
    }
    world.sync(&scene);
    scene.getComponentMut(things[0], components.Transform).?.position[0] += 0.5;
    world.sync(&scene);
    var movers: std.ArrayList(physics.Mover) = .empty;
    defer movers.deinit(allocator);
    try world.movers(allocator, physics.fixed_dt, &movers);
    var far: usize = 0;
    var near: usize = 0;
    for (movers.items) |mover| {
        far += @intFromBool(mover.way > 0.49 and mover.way < 0.51);
        near += @intFromBool(mover.way == 0);
    }
    errdefer std.debug.print("of {d} that move {d} go half a metre and {d} nowhere\n", .{ movers.items.len, far, near });
    try expectEqual(@as(usize, 2), far);
    try expectEqual(@as(usize, 2), near);
}
