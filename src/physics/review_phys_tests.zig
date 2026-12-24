//! The pre-release review's physics findings (P1-P9), each pinned by a test
//! that failed before its fix. A script is a stranger's code and runs even in
//! an untrusted project, so every number it hands `zigame.physics.*` is
//! hostile: NaN, infinity, 2e38, a zero quaternion. Box2D's `B2_ASSERT` and
//! Jolt's `JPH_ASSERT` abort the process in the builds that compile them in
//! (Debug, which is what tests run), so these tests swap in handlers that
//! COUNT the asserts and carry on: a fix is "no assert fired", plus finite
//! numbers on the far side of a step.
const std = @import("std");
const box2d = @import("box2d");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const physics = @import("physics.zig");
const jolt_glue = @import("jolt_glue.zig");
const state_mod = @import("state.zig");
const steady_memory = @import("../util/steady_memory.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const PhysicsWorld = physics.PhysicsWorld;
const Engine = physics.Engine;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;

const engines = [_]Engine{ .three_d, .two_d };
const nan = std.math.nan(f32);
const inf = std.math.inf(f32);
const no_entity = std.math.maxInt(Entity);

/// Both engines' assert hooks, counting instead of trapping, for the length of
/// one test. `end` puts trapping handlers back so no other test runs soft.
const Asserts = struct {
    var seen: u32 = 0;

    fn box2dCount(condition: [*c]const u8, file: [*c]const u8, line: c_int) callconv(.c) c_int {
        if (seen == 0) std.debug.print("first Box2D assert: {s} at {s}:{d}\n", .{ condition, file, line });
        seen += 1;
        return 0;
    }

    fn box2dTrap(condition: [*c]const u8, file: [*c]const u8, line: c_int) callconv(.c) c_int {
        std.debug.print("BOX2D ASSERTION: {s}, {s}, line {d}\n", .{ condition, file, line });
        return 1;
    }

    fn joltCount(expression: ?[*:0]const u8, message: ?[*:0]const u8, file: ?[*:0]const u8, line: u32) callconv(.c) bool {
        _ = message;
        if (seen == 0) std.debug.print("first Jolt assert: {s} at {s}:{d}\n", .{ expression orelse "?", file orelse "?", line });
        seen += 1;
        return false;
    }

    fn begin() void {
        seen = 0;
        box2d.b2SetAssertFcn(&box2dCount);
        zphy.registerAssertFailed(&joltCount);
    }

    fn end() void {
        box2d.b2SetAssertFcn(&box2dTrap);
        zphy.registerAssertFailed(null);
    }
};

fn finite3(v: math.Vec) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
}

fn addBox(world: *World, name: []const u8, position: math.Vec, motion: components.MotionType, half: f32) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, .{ .position = position });
    try world.setComponent(entity, RigidBody, .{ .motion = motion });
    try world.setComponent(entity, Collider, .{ .shape = .box, .size = math.vec3(half, half, half) });
    return entity;
}

test "review_phys_p1_3d: NaN, infinite and huge numbers from a script are refused at the PhysicsWorld door (Jolt)" {
    try hostileNumbers(.three_d);
}

test "review_phys_p1_2d: NaN, infinite and huge numbers from a script are refused at the PhysicsWorld door (Box2D)" {
    try hostileNumbers(.two_d);
}

fn hostileNumbers(engine: Engine) !void {
    {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer sim.destroy();
        const crate = try addBox(&world, "Crate", math.vec3(3, 0, 0), .dynamic, 0.5);
        const hero = try world.createNamedEntity("Hero");
        try world.setComponent(hero, Transform, .{ .position = math.vec3(-3, 1, 0) });
        try world.setComponent(hero, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
        sim.sync(&world);
        const gravity = sim.getGravity();

        Asserts.begin();
        defer Asserts.end();
        const bad = math.vec3(nan, 0, 0);
        const huge = math.vec3(2e38, 0, 0);
        const ok = math.vec3(0, 0, 0);
        const right = math.vec3(1, 0, 0);
        var hits: [8]physics.RaycastHit = undefined;
        var found: [8]Entity = undefined;

        // Every write: refused, nothing reaches the engine.
        const writes = [_]bool{
            sim.teleport(crate, bad, null),
            sim.teleport(crate, math.vec3(inf, 0, 0), null),
            sim.setVelocity(crate, huge),
            sim.setAngularVelocity(crate, math.vec3(0, 0, inf)),
            sim.applyImpulse(crate, bad),
            sim.applyForce(crate, bad),
            sim.applyForceAtPoint(crate, right, bad),
            sim.applyImpulseAtPoint(crate, bad, ok),
            sim.applyTorque(crate, math.vec3(0, 0, nan)),
            sim.applyAngularImpulse(crate, math.vec3(0, 0, inf)),
            sim.shiftBody(crate, bad),
            sim.move(hero, huge),
            sim.jump(hero, nan),
            sim.setVelocity(hero, math.vec3(0, inf, 0)),
            sim.applyImpulse(hero, bad),
            sim.teleport(hero, math.vec3(0, -inf, 0), null),
        };
        sim.setGravity(bad);
        // Every query: the "nothing" answer.
        const nothing = [_]bool{
            sim.raycast(bad, right, 10) == null,
            sim.raycast(ok, bad, 10) == null,
            sim.raycast(ok, right, nan) == null,
            sim.raycastAll(ok, right, nan, .{}, &hits) == 0,
            sim.raycastAll(bad, right, 10, .{}, &hits) == 0,
            sim.sphereCast(bad, 0.5, right, 10, .{}) == null,
            sim.sphereCast(ok, 0.5, math.vec3(inf, 0, 0), 10, .{}) == null,
            sim.overlapSphere(bad, 1, .{}, &found) == 0,
            sim.overlapBox(bad, math.vec3(1, 1, 1), math.qidentity, .{}, &found) == 0,
            sim.overlapBox(math.vec3(3, 0, 0), math.vec3(1, 1, 1), math.Quat{ nan, 0, 0, 1 }, .{}, &found) == 0,
            !sim.lineBlocked(bad, math.vec3(6, 0, 0), no_entity, no_entity),
            sim.castStatic(bad, math.vec3(6, 0, 0), .{}) == null,
            sim.raycastWorld(math.vec3(0, inf, 0), right, 10) == null,
        };
        // `math.huge` as a distance means "as far as it goes": clamped, not refused.
        const far = sim.raycastAll(ok, right, inf, .{}, &hits);
        for (0..4) |_| {
            sim.step(physics.fixed_dt);
            sim.writeBack(&world);
        }

        try expectEqual(@as(u32, 0), Asserts.seen);
        for (writes, 0..) |accepted, index| {
            if (accepted) std.debug.print("{s}: write {d} was accepted\n", .{ @tagName(engine), index });
            try expect(!accepted);
        }
        for (nothing, 0..) |answered_nothing, index| {
            if (!answered_nothing) std.debug.print("{s}: query {d} answered something\n", .{ @tagName(engine), index });
            try expect(answered_nothing);
        }
        try expectEqual(@as(usize, 1), far);
        try expect(finite3(sim.getGravity()));
        try expectEqual(gravity[1], sim.getGravity()[1]);
        try expect(finite3(sim.getVelocity(crate).?));
        try expect(finite3(world.getComponent(crate, Transform).?.position));
        try expect(finite3(world.getComponent(hero, Transform).?.position));
    }
}

test "review_phys_p2: a 2D character moved at 2e38 m/s against a crate pushes it with a finite impulse" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .two_d);
    defer sim.destroy();
    const floor = try addBox(&world, "Floor", math.vec3(0, -0.5, 0), .static, 0.5);
    world.getComponentMut(floor, Collider).?.size = math.vec3(20, 0.5, 1);
    const crate = try addBox(&world, "Crate", math.vec3(1.0, 0.5, 0), .dynamic, 0.5);
    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Transform, .{ .position = math.vec3(0, 0.95, 0) });
    try world.setComponent(hero, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
    sim.sync(&world);

    Asserts.begin();
    defer Asserts.end();
    // A speed already in the character's record, past the door, still pushes
    // with a finite impulse…
    try expect(sim.backend.two_d.move(hero, math.vec3(2e38, 0, 0)));
    for (0..3) |_| {
        sim.step(physics.fixed_dt);
        sim.writeBack(&world);
    }
    try expectEqual(@as(u32, 0), Asserts.seen);
    try expect(finite3(sim.getVelocity(crate).?));
    try expect(finite3(world.getComponent(crate, Transform).?.position));
    // …and the door does not let it in.
    try expect(!sim.move(hero, math.vec3(2e38, 0, 0)));
}

test "review_phys_p3: a NaN or infinite sphere radius never builds a Jolt sphere it asserts on" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .three_d);
    defer sim.destroy();
    const crate = try addBox(&world, "Crate", math.vec3(3, 0, 0), .static, 0.5);
    sim.sync(&world);

    Asserts.begin();
    defer Asserts.end();
    var found: [8]Entity = undefined;
    const right = math.vec3(1, 0, 0);
    // Through the door.
    const cast_nan = sim.sphereCast(math.vec3_zero, nan, right, 5, .{});
    const overlap_nan = sim.overlapSphere(math.vec3_zero, nan, .{}, &found);
    const overlap_inf = sim.overlapSphere(math.vec3_zero, inf, .{}, &found);
    const overlap_inf_first = found[0];
    // Straight at the C glue, which other callers reach too.
    const system: *const anyopaque = @ptrCast(sim.backend.three_d.system);
    const origin = [3]f32{ 0, 0, 0 };
    const dir = [3]f32{ 1, 0, 0 };
    var hit = jolt_glue.QueryHit{};
    var left: f32 = 0;
    const glue_cast_nan = jolt_glue.JPC_ZG_Query_SphereCast(system, &origin, nan, &dir, 5, null, null, &hit, &left);
    const glue_cast_inf = jolt_glue.JPC_ZG_Query_SphereCast(system, &origin, 0.5, &dir, inf, null, null, &hit, &left);
    var ids: [8]u32 = undefined;
    const glue_overlap_nan = jolt_glue.JPC_ZG_Query_OverlapSphere(system, &origin, nan, null, null, &ids, ids.len);
    const glue_overlap_inf = jolt_glue.JPC_ZG_Query_OverlapSphere(system, &origin, inf, null, null, &ids, ids.len);

    try expectEqual(@as(u32, 0), Asserts.seen);
    try expect(cast_nan == null);
    try expectEqual(@as(usize, 0), overlap_nan);
    try expectEqual(@as(usize, 1), overlap_inf);
    try expectEqual(crate, overlap_inf_first);
    try expect(!glue_cast_nan);
    try expect(!glue_cast_inf);
    try expectEqual(@as(u32, 0), glue_overlap_nan);
    try expectEqual(@as(u32, 0), glue_overlap_inf);
}

test "review_phys_p4: a NaN, huge or zero box rotation and infinite half extents never reach Jolt's normalized assert" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .three_d);
    defer sim.destroy();
    const crate = try addBox(&world, "Crate", math.vec3(0, 0, 0), .static, 0.5);
    sim.sync(&world);

    Asserts.begin();
    defer Asserts.end();
    var found: [8]Entity = undefined;
    const one = math.vec3(1, 1, 1);
    // Through the door: NaN refused, 1e30 lanes normalized, huge extents clamped.
    const door_nan = sim.overlapBox(math.vec3_zero, one, math.Quat{ nan, 0, 0, 1 }, .{}, &found);
    const door_huge = sim.overlapBox(math.vec3_zero, one, math.Quat{ 1e30, 1e30, 1e30, 1e30 }, .{}, &found);
    const door_huge_first = found[0];
    const door_inf_extents = sim.overlapBox(math.vec3_zero, math.vec3(inf, inf, inf), math.qidentity, .{}, &found);
    // Straight at the C glue.
    const system: *const anyopaque = @ptrCast(sim.backend.three_d.system);
    const centre = [3]f32{ 0, 0, 0 };
    const half = [3]f32{ 1, 1, 1 };
    var ids: [8]u32 = undefined;
    const glue_nan = jolt_glue.JPC_ZG_Query_OverlapBox(system, &centre, &half, &.{ nan, 0, 0, 1 }, null, null, &ids, ids.len);
    const glue_huge = jolt_glue.JPC_ZG_Query_OverlapBox(system, &centre, &half, &.{ 1e30, 1e30, 1e30, 1e30 }, null, null, &ids, ids.len);
    const glue_zero = jolt_glue.JPC_ZG_Query_OverlapBox(system, &centre, &half, &.{ 0, 0, 0, 0 }, null, null, &ids, ids.len);
    const glue_inf_extents = jolt_glue.JPC_ZG_Query_OverlapBox(system, &centre, &.{ inf, inf, inf }, &.{ 0, 0, 0, 1 }, null, null, &ids, ids.len);

    try expectEqual(@as(u32, 0), Asserts.seen);
    try expectEqual(@as(usize, 0), door_nan);
    try expectEqual(@as(usize, 1), door_huge);
    try expectEqual(crate, door_huge_first);
    try expectEqual(@as(usize, 1), door_inf_extents);
    try expectEqual(@as(u32, 1), glue_nan);
    try expectEqual(@as(u32, 1), glue_huge);
    try expectEqual(@as(u32, 1), glue_zero);
    try expectEqual(@as(u32, 0), glue_inf_extents);
}

test "review_phys_p5_3d: teleport refuses a zero, NaN or length-2 rotation and hands Jolt a unit one" {
    try teleportRotations(.three_d);
}

test "review_phys_p5_2d: teleport refuses a zero, NaN or length-2 rotation in Box2D too" {
    try teleportRotations(.two_d);
}

fn teleportRotations(engine: Engine) !void {
    {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer sim.destroy();
        const crate = try addBox(&world, "Crate", math.vec3(0, 0, 0), .dynamic, 0.5);
        const pillar = try addBox(&world, "Pillar", math.vec3(5, 0, 0), .static, 0.5);
        sim.sync(&world);

        Asserts.begin();
        defer Asserts.end();
        const to = math.vec3(1, 2, 0);
        const zero_rot = sim.teleport(crate, to, math.Quat{ 0, 0, 0, 0 });
        const nan_rot = sim.teleport(crate, to, math.Quat{ nan, 0, 0, 1 });
        const double_rot = sim.teleport(pillar, to, math.Quat{ 0, 0, 0, 2 });
        const huge_rot = sim.teleport(pillar, to, math.Quat{ 1e30, 0, 0, 1e30 });
        // Within rounding of unit length: accepted, and normalized on the way in.
        const near_unit = sim.teleport(crate, to, math.Quat{ 0, 0, 0, 1.0004 });
        const quarter = sim.teleport(pillar, math.vec3(5, 0, 0), math.Quat{ 0, 0, 0.70710677, 0.70710677 });
        for (0..3) |_| {
            sim.step(physics.fixed_dt);
            sim.writeBack(&world);
        }

        try expectEqual(@as(u32, 0), Asserts.seen);
        try expect(!zero_rot);
        try expect(!nan_rot);
        try expect(!double_rot);
        try expect(!huge_rot);
        try expect(near_unit);
        try expect(quarter);
        if (engine == .three_d) {
            const jolt = sim.backend.three_d;
            for ([_]Entity{ crate, pillar }) |entity| {
                const q = jolt.bodies.get(entity).?.body.getRotation();
                const length = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
                try std.testing.expectApproxEqAbs(@as(f32, 1), length, 1e-5);
            }
        }
    }
}

/// 100 boxes along +x, every other one dynamic (the engines keep static and
/// moving bodies in separate trees), made in a shuffled order so neither entity order
/// nor creation order is distance order.
fn rowOfBoxes(world: *World, out: *[100]Entity) !void {
    for (0..100) |n| {
        const slot = (n * 37) % 100;
        var name: [16]u8 = undefined;
        const label = try std.fmt.bufPrint(&name, "Box{d}", .{slot});
        const motion: components.MotionType = if (slot % 2 == 1) .dynamic else .static;
        out[slot] = try addBox(world, label, math.vec3(@as(f32, @floatFromInt(slot)) * 2 + 2, 0, 0), motion, 0.4);
    }
}

test "review_phys_p6_3d: more hits than slots keeps the closest hits and the lowest entities (Jolt)" {
    try moreHitsThanSlots(.three_d);
}

test "review_phys_p6_2d: more hits than slots keeps the closest hits and the lowest entities (Box2D)" {
    try moreHitsThanSlots(.two_d);
}

fn moreHitsThanSlots(engine: Engine) !void {
    {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer sim.destroy();
        var boxes: [100]Entity = undefined;
        try rowOfBoxes(&world, &boxes);
        sim.setGravity(math.vec3_zero);
        sim.sync(&world);

        // The rays, both ways along the row: the 8 closest boxes, closest first.
        var hits: [8]physics.RaycastHit = undefined;
        const count = sim.raycastAll(math.vec3(0, 0, 0), math.vec3(1, 0, 0), 500, .{}, &hits);
        var ray: [8]Entity = undefined;
        for (hits[0..count], 0..) |hit, index| ray[index] = hit.entity;
        const back_count = sim.raycastAll(math.vec3(204, 0, 0), math.vec3(-1, 0, 0), 500, .{}, &hits);
        var back: [8]Entity = undefined;
        for (hits[0..back_count], 0..) |hit, index| back[index] = hit.entity;
        var farthest: [8]Entity = undefined;
        for (&farthest, 0..) |*slot, index| slot.* = boxes[99 - index];
        // The overlaps: the 8 lowest entity ids.
        var lowest: [100]Entity = boxes;
        std.mem.sort(Entity, &lowest, {}, std.sort.asc(Entity));
        var sphere: [8]Entity = undefined;
        const sphere_count = sim.overlapSphere(math.vec3(100, 0, 0), 150, .{}, &sphere);
        var box: [8]Entity = undefined;
        const box_count = sim.overlapBox(math.vec3(100, 0, 0), math.vec3(150, 2, 2), math.qidentity, .{}, &box);

        const answers = [_]struct { name: []const u8, want: []const Entity, got: []const Entity }{
            .{ .name = "raycastAll", .want = boxes[0..8], .got = ray[0..count] },
            .{ .name = "raycastAll back", .want = &farthest, .got = back[0..back_count] },
            .{ .name = "overlapSphere", .want = lowest[0..8], .got = sphere[0..sphere_count] },
            .{ .name = "overlapBox", .want = lowest[0..8], .got = box[0..box_count] },
        };
        var wrong: usize = 0;
        for (answers) |answer| {
            if (std.mem.eql(Entity, answer.want, answer.got)) continue;
            std.debug.print("{s} {s}: want {any}, got {any}\n", .{ @tagName(engine), answer.name, answer.want, answer.got });
            wrong += 1;
        }
        try expectEqual(@as(usize, 0), wrong);
    }
}

const Ride = struct { rider_x: f32, crate_x: f32, pusher_first: bool };

/// A rider stands on a crate a pusher walks into. `grow` widens the character
/// map first — what spawn/despawn churn leaves behind — which changes the
/// order the map walks its characters in, and nothing else.
fn riderOnPushedCrate(engine: Engine, grow: u32) !Ride {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
    defer sim.destroy();
    const floor = try addBox(&world, "Floor", math.vec3(0, -0.5, 0), .static, 0.5);
    world.getComponentMut(floor, Collider).?.size = math.vec3(20, 0.5, 2);
    const crate = try addBox(&world, "Crate", math.vec3(2, 0.5, 0), .dynamic, 0.5);
    world.getComponentMut(crate, RigidBody).?.mass = 2;
    const rider = try world.createNamedEntity("Rider");
    try world.setComponent(rider, Transform, .{ .position = math.vec3(2, 1.91, 0) });
    try world.setComponent(rider, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
    const pusher = try world.createNamedEntity("Pusher");
    try world.setComponent(pusher, Transform, .{ .position = math.vec3(0.5, 0.95, 0) });
    try world.setComponent(pusher, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
    sim.sync(&world);
    const first = switch (sim.backend) {
        inline else => |backend| blk: {
            if (grow != 0) try backend.characters.ensureTotalCapacity(backend.allocator, grow);
            var keys = backend.characters.keyIterator();
            break :blk keys.next().?.*;
        },
    };
    try expect(sim.move(pusher, math.vec3(4, 0, 0)));
    for (0..40) |_| {
        sim.step(physics.fixed_dt);
        sim.writeBack(&world);
    }
    return .{
        .rider_x = world.getComponent(rider, Transform).?.position[0],
        .crate_x = world.getComponent(crate, Transform).?.position[0],
        .pusher_first = first == pusher,
    };
}

/// The same scene twice, its character map walked in the two orders: the
/// floats must agree bit for bit (a replay after churn is a fresh replay).
fn characterOrder(engine: Engine) !void {
    const fresh = try riderOnPushedCrate(engine, 0);
    var grow: u32 = 8;
    while (grow <= 4096) : (grow *= 2) {
        const churned = try riderOnPushedCrate(engine, grow);
        if (churned.pusher_first == fresh.pusher_first) continue;
        if (fresh.rider_x != churned.rider_x or fresh.crate_x != churned.crate_x)
            std.debug.print("{s}: map order flipped at capacity {d}: rider {d} vs {d}, crate {d} vs {d}\n", .{ @tagName(engine), grow, fresh.rider_x, churned.rider_x, fresh.crate_x, churned.crate_x });
        try expectEqual(fresh.rider_x, churned.rider_x);
        try expectEqual(fresh.crate_x, churned.crate_x);
        return;
    }
    std.debug.print("{s}: no capacity flipped the map order; the scene proves nothing\n", .{@tagName(engine)});
    return error.TestUnexpectedResult;
}

test "review_phys_p7_2d: characters step in entity order, so churn in the character map cannot change a replay (Box2D)" {
    try characterOrder(.two_d);
}

test "review_phys_p7_3d: characters step in entity order, so churn in the character map cannot change a replay (Jolt)" {
    try characterOrder(.three_d);
}

/// 70 characters shoulder to shoulder, more than the 64 one separation pass
/// takes; `grow` widens the map as in `riderOnPushedCrate`. Answers where
/// each one stands after two steps.
fn crowd(engine: Engine, grow: u32) ![70]f32 {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
    defer sim.destroy();
    const floor = try addBox(&world, "Floor", math.vec3(0, -0.5, 0), .static, 0.5);
    world.getComponentMut(floor, Collider).?.size = math.vec3(60, 0.5, 2);
    var people: [70]Entity = undefined;
    for (&people, 0..) |*person, index| {
        person.* = try world.createEntity();
        const x = @as(f32, @floatFromInt(index)) * 0.5 - 17.5;
        try world.setComponent(person.*, Transform, .{ .position = math.vec3(x, 0.95, 0) });
        try world.setComponent(person.*, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
    }
    sim.sync(&world);
    switch (sim.backend) {
        inline else => |backend| if (grow != 0) try backend.characters.ensureTotalCapacity(backend.allocator, grow),
    }
    for (0..2) |_| {
        sim.step(physics.fixed_dt);
        sim.writeBack(&world);
    }
    var where: [70]f32 = undefined;
    for (people, &where) |person, *x| x.* = world.getComponent(person, Transform).?.position[0];
    return where;
}

/// Which 64 characters separate must not hang on the map's history either.
fn crowdOrder(engine: Engine) !void {
    const fresh = try crowd(engine, 0);
    var grow: u32 = 128;
    while (grow <= 4096) : (grow *= 2) {
        const churned = try crowd(engine, grow);
        if (std.mem.eql(f32, &fresh, &churned)) continue;
        std.debug.print("{s}: the crowd stood elsewhere after the map grew to {d}\n", .{ @tagName(engine), grow });
        return error.TestUnexpectedResult;
    }
}

test "review_phys_p7_crowd_2d: past 64 characters, the lowest 64 separate whatever the map's order (Box2D)" {
    try crowdOrder(.two_d);
}

test "review_phys_p7_crowd_3d: past 64 characters, the lowest 64 separate whatever the map's order (Jolt)" {
    try crowdOrder(.three_d);
}

test "review_phys_p8: a state saved before the wall fields (version 2) is refused, not misread" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .two_d);
    defer sim.destroy();
    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Transform, .{ .position = math.vec3(0, 1, 0) });
    try world.setComponent(hero, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
    sim.sync(&world);
    const bytes = try sim.saveState(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    // The state as it is restores…
    try sim.restoreState(bytes);
    // …and the same bytes stamped with the layout before `wallInfo` do not.
    std.mem.writeInt(u16, bytes[state_mod.magic.len..][0..2], 2, .little);
    try std.testing.expectError(error.StateMismatch, sim.restoreState(bytes));
}

test "review_phys_p9: a hot reload that cannot list what to drop forgets every built shape instead of keeping stale ones" {
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .three_d);
    defer sim.destroy();
    const jolt = sim.backend.three_d;
    const cases = [_]struct { path: []const u8, fail_index: usize }{
        // The list of keys to drop cannot grow.
        .{ .path = "assets/rock.glb", .fail_index = 0 },
        // The path does not normalize (longer than any asset path).
        .{ .path = "assets/" ++ @as([600]u8, @splat('x')) ++ ".glb", .fail_index = std.math.maxInt(usize) },
    };
    for (cases) |case| {
        const settings = try zphy.BoxShapeSettings.create(.{ 1, 1, 1 });
        const key = try std.testing.allocator.dupe(u8, "m:assets/rock.glb");
        try jolt.built_shapes.entries.put(std.testing.allocator, key, settings.asShapeSettings());
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = case.fail_index });
        jolt.built_shapes.invalidate(failing.allocator(), case.path);
        try expectEqual(@as(u32, 0), jolt.built_shapes.entries.count());
    }
}

test "review_phys_p10: a speed or a spin past Jolt's limit fires no assert, and the next step holds it to the limit" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .three_d);
    defer sim.destroy();
    const crate = try addBox(&world, "Crate", math.vec3(0, 0, 0), .dynamic, 0.5);
    sim.sync(&world);

    Asserts.begin();
    defer Asserts.end();
    for ([_]f32{ 501, 1.0e6, 1.0e9 }) |speed| {
        try expect(sim.setVelocity(crate, math.vec3(speed, 0, 0)));
        try expect(sim.setAngularVelocity(crate, math.vec3(0, speed, 0)));
        // What was asked for until the step, as a release build always kept it.
        try expectEqual(speed, sim.getVelocity(crate).?[0]);
        try expectEqual(speed, sim.getAngularVelocity(crate).?[1]);
        sim.step(physics.fixed_dt);
        try std.testing.expectApproxEqAbs(@as(f32, 500), math.length3(sim.getVelocity(crate).?)[0], 0.1);
        try std.testing.expectApproxEqAbs(@as(f32, 47.12), math.length3(sim.getAngularVelocity(crate).?)[0], 0.1);
        // The limit itself is as it was: a push cannot go past it either.
        try expect(sim.applyImpulse(crate, math.vec3(speed, 0, 0)));
        try std.testing.expectApproxEqAbs(@as(f32, 500), math.length3(sim.getVelocity(crate).?)[0], 0.1);
    }
    try expectEqual(@as(u32, 0), Asserts.seen);
}

test "review_phys_p11: a Transform that is no place at all, or one out of all reach, never reaches an engine's assert" {
    const Kind = enum { dynamic, kinematic, static, character };
    const Case = struct { transform: Transform, a_place: bool = false };
    const cases = [_]Case{
        .{ .transform = .{ .position = math.vec3(nan, 0, 0) } },
        .{ .transform = .{ .position = math.vec3(0, inf, 0) } },
        .{ .transform = .{ .position = math.vec3(-1.0e30, 0, 1.0e30) }, .a_place = true },
        .{ .transform = .{ .rotation = .{ 0, 0, 0, 0 } }, .a_place = true },
        .{ .transform = .{ .rotation = .{ nan, 0, 0, 1 } } },
        .{ .transform = .{ .rotation = .{ 0, 0, 0, 2 } }, .a_place = true },
        .{ .transform = .{ .rotation = .{ 0, inf, 0, 1 } } },
    };
    var wrong: u32 = 0;
    for (engines) |engine| for (std.enums.values(Kind)) |kind| for (cases, 0..) |case, index| for ([_]bool{ false, true }) |born_there| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer sim.destroy();
        const thing = switch (kind) {
            .character => try world.createNamedEntity("Hero"),
            inline else => |motion| try addBox(&world, "Crate", math.vec3_zero, @field(components.MotionType, @tagName(motion)), 0.5),
        };
        try world.setComponent(thing, Transform, .{});
        if (kind == .character) try world.setComponent(thing, CharacterBody, .{ .radius = 0.4, .height = 1.8 });
        if (!born_there) {
            sim.sync(&world);
            sim.step(physics.fixed_dt);
            sim.writeBack(&world);
        }

        Asserts.begin();
        defer Asserts.end();
        try world.setComponent(thing, Transform, case.transform);
        for (0..3) |_| {
            sim.sync(&world);
            sim.step(physics.fixed_dt);
            sim.writeBack(&world);
        }
        // What it had is still there, and what waited for a place comes now that there is one.
        var back = true;
        if (!case.a_place) {
            try world.setComponent(thing, Transform, .{});
            sim.sync(&world);
            back = sim.raycast(math.vec3(-5, 0, 0), math.vec3(1, 0, 0), 10) != null;
        }
        if (Asserts.seen == 0 and back) continue;
        std.debug.print("{s}, {s}, case {d}, born there {}: {d} assert(s), there {}\n", .{ @tagName(engine), @tagName(kind), index, born_there, Asserts.seen, back });
        wrong += 1;
    };
    try expectEqual(@as(u32, 0), wrong);
}

test "review_phys_p12: a rotation that is no number leaves a body as it stands" {
    for (engines) |engine| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const sim = try PhysicsWorld.createWith(std.testing.allocator, engine);
        defer sim.destroy();
        const crate = try addBox(&world, "Crate", math.vec3_zero, .static, 0.5);
        const turned: Transform = .{ .rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), std.math.pi / 4.0) };
        try world.setComponent(crate, Transform, turned);
        sim.sync(&world);
        sim.step(physics.fixed_dt);
        const before = sim.raycast(math.vec3(-5, 0, 0), math.vec3(1, 0, 0), 10).?.distance;

        try world.setComponent(crate, Transform, .{ .rotation = .{ nan, 0, 0, 1 } });
        sim.sync(&world);
        sim.step(physics.fixed_dt);
        const after = sim.raycast(math.vec3(-5, 0, 0), math.vec3(1, 0, 0), 10).?.distance;
        // Its corner points at the ray; upright it is a flat side, 0.2 m farther in.
        try std.testing.expectApproxEqAbs(before, after, 0.01);
    }
}

test "review_phys_p13: a speed past Jolt's limit that is put back, or that a correction adds to, fires no assert" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sim = try PhysicsWorld.createWith(std.testing.allocator, .three_d);
    defer sim.destroy();
    const crate = try addBox(&world, "Crate", math.vec3(0, 0, 0), .dynamic, 0.5);
    sim.sync(&world);

    Asserts.begin();
    defer Asserts.end();
    // What a script asked for is there until the step, and an action that is
    // refused before it puts that back.
    try expect(sim.setVelocity(crate, math.vec3(800, 0, 0)));
    try expect(sim.setAngularVelocity(crate, math.vec3(0, 90, 0)));
    const before = sim.motionOf(crate).?;
    try expect(sim.setVelocity(crate, math.vec3_zero));
    try expect(sim.setAngularVelocity(crate, math.vec3_zero));
    sim.putMotion(crate, before);
    try expectEqual(@as(f32, 800), sim.getVelocity(crate).?[0]);
    try expectEqual(@as(f32, 90), sim.getAngularVelocity(crate).?[1]);
    sim.step(physics.fixed_dt);
    try std.testing.expectApproxEqAbs(@as(f32, 500), math.length3(sim.getVelocity(crate).?)[0], 0.1);
    // By how much a match's host has it faster than it is here.
    try expect(sim.addVelocity(crate, math.vec3(300, 0, 0)));
    try std.testing.expectApproxEqAbs(@as(f32, 800), sim.getVelocity(crate).?[0], 0.1);
    sim.step(physics.fixed_dt);
    try std.testing.expectApproxEqAbs(@as(f32, 500), math.length3(sim.getVelocity(crate).?)[0], 0.1);
    try expectEqual(@as(u32, 0), Asserts.seen);
}
