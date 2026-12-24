//! **Navigation as one pinned number** (docs/NAVIGATION.md): a level with a
//! house of two floors, a doorway, a door, a gap to jump, a slope that lies
//! anyhow and hills; the ground on it, twenty agents that are ten seconds about
//! their business and the answers to questions, folded into one digest. The
//! native `zig build test` and `zig build web-test` (wasm32-wasi under Node, one
//! thread) must both land on it: only additions, products, divisions and square
//! roots are used on the way.
//!
//! ⚠ A change to how ground is found, how agents walk or how they step round
//! each other moves the number: re-pin it from the failure's printout in the
//! same commit, and run `zig build web-test`.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const hull = @import("hull.zig");
const questions = @import("questions.zig");
const test_stage = @import("test_stage.zig");

const Entity = test_stage.Entity;
const NavAgent = components.NavAgent;
const Stage = test_stage.Stage;
const Questions = questions.Questions;
const Hasher = std.hash.Wyhash;

/// The pinned digests (native and wasm32 alike).
const pinned: u64 = 0x4370c9edc383af17;
const pinned_side: u64 = 0xa868e47457e4d6d2;

fn fold(hasher: *Hasher, numbers: []const f32) void {
    for (numbers) |number| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(number))));
}

/// Two rooms and a storey over one of them, stairs up to it, a roof across the
/// street, a slope, round things half in the floor, mud, and hills to the east.
fn build(stage: *Stage) !void {
    const world = &stage.fixture.world;
    _ = try stage.box(.{ -20, -1, -14 }, .{ 14, 0, 14 });
    _ = try stage.box(.{ -20, 0, -0.1 }, .{ -3.5, 3, 0.1 });
    _ = try stage.box(.{ -2.5, 0, -0.1 }, .{ 3, 3, 0.1 });
    _ = try stage.box(.{ 4.2, 0, -0.1 }, .{ 14, 3, 0.1 });
    const leaf = try stage.box(.{ 3, 0, -0.05 }, .{ 4.2, 2.2, 0.05 });
    try world.setComponent(leaf, components.RigidBody, .{ .motion = .kinematic });
    try world.setComponent(leaf, components.Door, .{});
    // The upper floor lies on the back room; its front is a balcony.
    _ = try stage.box(.{ -20, 2.2, 4 }, .{ -8, 2.4, 14 });
    for (0..8) |number| {
        const step: f32 = @floatFromInt(number);
        _ = try stage.box(.{ -8 + step * 0.35, 0, 8 }, .{ -7.65 + step * 0.35, 2.4 - 0.3 * step, 10 });
    }
    _ = try stage.box(.{ -20, 0, -8 }, .{ -14, 2.4, -2 });
    _ = try stage.box(.{ -12, 0, -8 }, .{ -8, 2.4, -2 });
    const ladder = try stage.box(.{ -8, 0, -5.2 }, .{ -7.8, 2.4, -4.8 });
    try world.setComponent(ladder, components.NavLink, .{ .kind = .ladder, .start = math.vec3(0.7, -1.2, 0), .end = math.vec3(-0.8, 1.2, 0) });
    // By 0.4 about the upright axis, and 0.35 up.
    const slope = try stage.box(.{ 6, -0.4, 5 }, .{ 12, -0.2, 9 });
    world.getComponentMut(slope, components.Transform).?.rotation = math.vec4(-0.0345, 0.1956, 0.1705, 0.9651);
    world.getComponentMut(slope, components.Transform).?.position = math.vec3(9, 0.7, 7);
    for ([_]components.ColliderShape{ .sphere, .capsule }, 0..) |shape, number| {
        const round = try stage.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
        world.getComponentMut(round, components.Transform).?.position = math.vec3(-6 + 4 * @as(f32, @floatFromInt(number)), -0.6, -8);
        world.getComponentMut(round, components.Transform).?.rotation = math.vec4(0.1957, 0, 0.4633, 0.8643);
        world.getComponentMut(round, components.Collider).?.* = .{ .shape = shape, .radius = 1.1, .height = 3 };
    }
    const mud = try world.createEntity();
    try world.setComponent(mud, components.Transform, .{ .position = math.vec3(0, 0, -5) });
    try world.setComponent(mud, components.NavArea, .{ .size = math.vec3(2, 1, 3), .cost = 5 });
    const hills = try world.createEntity();
    try world.setComponent(hills, components.Transform, .{ .position = math.vec3(33.9, -1.2, 0) });
    try world.setComponent(hills, components.Terrain, .{ .size = 40, .resolution = 48, .height = 5, .seed = 7 });
    try world.setComponent(hills, components.RigidBody, .{ .motion = .static });
}

fn populate(stage: *Stage, people: []Entity) !void {
    const places = [_][3]f32{ .{ -10, 0, 6 }, .{ 10, 0, -6 }, .{ -14, 2.4, 11 }, .{ -17, 2.4, -5 }, .{ -10, 2.4, -5 }, .{ 24, 0, 4 }, .{ 30, 0, -8 }, .{ 2, 0, 11 }, .{ -5, 0, -11 }, .{ 11, 2, 8 } };
    for (people, 0..) |*person, number| {
        const from = places[number % places.len];
        const other = places[(number * 7 + 3) % places.len];
        const third = places[(number * 3 + 5) % places.len];
        const aside: f32 = if (number < places.len) 0 else 0.9;
        var told: NavAgent = .{ .point_count = 2, .loop = .loop, .wait = 0.2 };
        told.points[0] = .{ .position = math.vec3(other[0], other[1], other[2]) };
        told.points[1] = .{ .position = math.vec3(third[0], third[1], third[2]) };
        // Some leap, some climb, some only walk.
        if (number % 3 != 0) {
            told.jump_far = 2.6;
            told.drop = 2.6;
        }
        if (number % 4 == 1) told.jump_up = 2.6;
        told.priority = @intCast(number % 5);
        person.* = try stage.agent(.{ from[0] + aside, from[1], from[2] + aside }, told);
    }
}

fn foldAnswers(stage: *Stage, hasher: *Hasher) !void {
    var ask: Questions = try .ofGame(&stage.navigation, &stage.fixture.world, &stage.reader, &stage.pool);
    var turns: [64]questions.Turn = undefined;
    const who: questions.Who = .{ .jump_far = 2.5, .drop = 2.5 };
    for (0..12) |number| {
        const x = -18 + 3 * @as(f32, @floatFromInt(number));
        const from: questions.Place = .{ .point = .{ x, 0, 7 } };
        const to: questions.Place = .{ .point = .{ -x * 0.8, 2, -6 } };
        if (try ask.nearest(&who, from, 4)) |place| fold(hasher, &place);
        const way = try ask.route(&who, from, to, 3, &turns);
        fold(hasher, &.{way.metres});
        for (way.turns) |turn| fold(hasher, &turn.point);
        const share: f32 = @as(f32, @floatFromInt(number)) / 12;
        if (try ask.random(&who, from, 12, .{ share, 1 - share, 0.37 })) |found| fold(hasher, &found.place);
    }
    if (try ask.bestSpot(&who, .{ .point = .{ 0, 0, 7 } }, &.{ .hidden_from = &.{.{ .point = .{ 6, 1.6, 5 } }} }, null)) |found| fold(hasher, &found.place);
}

test "navmesh golden: the ground, twenty agents on it and the answers about it are one pinned digest" {
    var stage = try Stage.init(if (builtin.single_threaded) 1 else 3);
    defer stage.deinit();
    try build(&stage);
    var people: [20]Entity = undefined;
    try populate(&stage, &people);
    try stage.run(10);

    var hasher = Hasher.init(29);
    hasher.update(std.mem.asBytes(&stage.navigation.grounds.digest()));
    hasher.update(std.mem.asBytes(&stage.navigation.digest().?));
    for (people) |person| {
        const transform = stage.fixture.world.getComponent(person, components.Transform).?;
        for (0..3) |lane| fold(&hasher, &.{([3]f32{ transform.position[0], transform.position[1], transform.position[2] })[lane]});
        fold(&hasher, &.{ transform.rotation[1], transform.rotation[3] });
    }
    try foldAnswers(&stage, &hasher);
    // And a hull round points that lie anyhow.
    var prng = std.Random.DefaultPrng.init(11);
    var cloud: [300][3]f32 = undefined;
    for (&cloud) |*point| for (point) |*lane| {
        lane.* = prng.random().float(f32) * 2 - 1;
    };
    var wrapped = (try hull.wrap(testing.allocator, &cloud)).?;
    defer wrapped.deinit(testing.allocator);
    for (wrapped.positions) |point| fold(&hasher, &point);
    hasher.update(std.mem.sliceAsBytes(wrapped.indices));

    // It is about something: they arrive, and leave the ground on the way.
    try testing.expect(stage.fixture.recorder.count(.arrived) > 10);
    try testing.expect(stage.fixture.recorder.sawTopic("link"));
    const digest = hasher.final();
    errdefer std.debug.print("navigation digest: 0x{x:0>16}\n", .{digest});
    try testing.expectEqual(pinned, digest);
}

test "navmesh golden: a level seen from the side is one pinned digest" {
    var stage = try Stage.init(1);
    defer stage.deinit();
    stage.reader = .{ .lay = .{ .flat = true } };
    _ = try stage.box(.{ -20, -1, -1 }, .{ 6, 0, 1 });
    _ = try stage.box(.{ 8, -1, -1 }, .{ 30, 0, 1 });
    _ = try stage.box(.{ -4, 1.1, -1 }, .{ 0, 1.4, 1 });
    const slope = try stage.box(.{ 12, 0, -1 }, .{ 20, 0.3, 1 });
    stage.fixture.world.getComponentMut(slope, components.Transform).?.rotation = math.vec4(0, 0, 0.1305, 0.9914);
    var people: [6]Entity = undefined;
    for (&people, 0..) |*person, number| {
        var told: NavAgent = .{ .point_count = 2, .loop = .ping_pong, .jump_far = 2.5, .jump_up = 1.5, .drop = 2 };
        const along: f32 = @floatFromInt(number);
        told.points[0] = .{ .position = math.vec3(-18 + along * 3, 0, 0) };
        told.points[1] = .{ .position = math.vec3(28 - along * 2, 0, 0) };
        person.* = try stage.agent(.{ -10 + along * 2, 0, 0 }, told);
    }
    try stage.run(10);
    var hasher = Hasher.init(30);
    hasher.update(std.mem.asBytes(&stage.navigation.grounds.digest()));
    hasher.update(std.mem.asBytes(&stage.navigation.digest().?));
    for (people) |person| fold(&hasher, &stage.at(person));
    try testing.expect(stage.fixture.recorder.sawTopic("link"));
    const digest = hasher.final();
    errdefer std.debug.print("side view digest: 0x{x:0>16}\n", .{digest});
    try testing.expectEqual(pinned_side, digest);
}
