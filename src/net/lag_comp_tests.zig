//! Lag compensation's pieces: the pose history a host keeps, the rewound view
//! of one slot (blended between ticks, held to the newest when there is no
//! lag, the present when nothing that old is kept), and the plain geometry the
//! past players are tested with (a ray and a sphere against a box, a sphere
//! and a capsule, turned or not).
const std = @import("std");
const lag_comp = @import("lag_comp.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;
const World = world_mod.World;
const Pose = lag_comp.Pose;

const take_all = struct {
    pub fn take(_: @This(), _: Pose) bool {
        return true;
    }
}{};

fn pose(entity: u32, centre: [3]f32, shape: lag_comp.Shape) Pose {
    return .{ .entity = entity, .slot = 2, .centre = centre, .rotation = .{ 0, 0, 0, 1 }, .shape = shape, .trigger = false };
}

test "lag compensation: a ray meets a box, a sphere and a capsule at their near surface, and misses past them" {
    const box = pose(1, .{ 0, 0, -10 }, .{ .box = .{ 0.5, 1, 0.5 } });
    const hit = lag_comp.raycast(&.{box}, .{ 0, 0, 0 }, .{ 0, 0, -2 }, 100, take_all).?;
    try expectApproxEqAbs(@as(f32, 9.5), hit.distance, 1e-4);
    try expectApproxEqAbs(@as(f32, 1), hit.normal[2], 1e-4);
    try expect(lag_comp.raycast(&.{box}, .{ 0.6, 0, 0 }, .{ 0, 0, -1 }, 100, take_all) == null);
    try expect(lag_comp.raycast(&.{box}, .{ 0, 0, 0 }, .{ 0, 0, -1 }, 9, take_all) == null);

    const ball = pose(2, .{ 0, 0, -10 }, .{ .sphere = 1 });
    try expectApproxEqAbs(@as(f32, 9), lag_comp.raycast(&.{ball}, .{ 0, 0, 0 }, .{ 0, 0, -1 }, 100, take_all).?.distance, 1e-4);
    try expect(lag_comp.raycast(&.{ball}, .{ 1.01, 0, 0 }, .{ 0, 0, -1 }, 100, take_all) == null);
    try expect(lag_comp.raycast(&.{ball}, .{ 0, 0, 0 }, .{ 0, 0, 1 }, 100, take_all) == null);

    // A capsule on Y: its side from the front, its cap from above.
    const capsule = pose(3, .{ 0, 0, -10 }, .{ .capsule = .{ .radius = 0.4, .half = 0.5 } });
    try expectApproxEqAbs(@as(f32, 9.6), lag_comp.raycast(&.{capsule}, .{ 0, 0.3, 0 }, .{ 0, 0, -1 }, 100, take_all).?.distance, 1e-4);
    try expectApproxEqAbs(@as(f32, 9.1), lag_comp.raycast(&.{capsule}, .{ 0, 10, -10 }, .{ 0, -1, 0 }, 100, take_all).?.distance, 1e-4);
    try expect(lag_comp.raycast(&.{capsule}, .{ 0, 0.95, 0 }, .{ 0, 0, -1 }, 100, take_all) == null);

    // The nearest of several; what `accept` refuses is passed through.
    const near = pose(4, .{ 0, 0, -5 }, .{ .sphere = 0.5 });
    try expectEqual(@as(u32, 4), lag_comp.raycast(&.{ ball, near }, .{ 0, 0, 0 }, .{ 0, 0, -1 }, 100, take_all).?.entity);
    const not_four = struct {
        pub fn take(_: @This(), candidate: Pose) bool {
            return candidate.entity != 4;
        }
    }{};
    try expectEqual(@as(u32, 2), lag_comp.raycast(&.{ ball, near }, .{ 0, 0, 0 }, .{ 0, 0, -1 }, 100, not_four).?.entity);
}

test "lag compensation: a turned box is tested in its own frame" {
    // 90 degrees about Y: its long x side now runs along z.
    const half_sqrt2: f32 = @sqrt(0.5);
    var long = pose(1, .{ 0, 0, -10 }, .{ .box = .{ 2, 0.5, 0.25 } });
    long.rotation = .{ 0, half_sqrt2, 0, half_sqrt2 };
    try expectApproxEqAbs(@as(f32, 8), lag_comp.raycast(&.{long}, .{ 0, 0, 0 }, .{ 0, 0, -1 }, 100, take_all).?.distance, 1e-4);
    try expect(lag_comp.raycast(&.{long}, .{ 0.5, 0, 0 }, .{ 0, 0, -1 }, 100, take_all) == null);
    try expect(lag_comp.sphereOverlaps(long, .{ 0, 0, -11.9 }, 0.1));
    try expect(!lag_comp.sphereOverlaps(long, .{ 1, 0, -10 }, 0.5));
}

test "lag compensation: a sphere overlaps each shape within reach and not past it" {
    try expect(lag_comp.sphereOverlaps(pose(1, .{ 0, 0, 0 }, .{ .sphere = 1 }), .{ 1.4, 0, 0 }, 0.5));
    try expect(!lag_comp.sphereOverlaps(pose(1, .{ 0, 0, 0 }, .{ .sphere = 1 }), .{ 1.6, 0, 0 }, 0.5));
    try expect(lag_comp.sphereOverlaps(pose(1, .{ 0, 0, 0 }, .{ .box = .{ 1, 1, 1 } }), .{ 1.4, 1.0, 0 }, 0.5));
    try expect(!lag_comp.sphereOverlaps(pose(1, .{ 0, 0, 0 }, .{ .box = .{ 1, 1, 1 } }), .{ 1.4, 1.4, 0 }, 0.5));
    try expect(lag_comp.sphereOverlaps(pose(1, .{ 0, 0, 0 }, .{ .capsule = .{ .radius = 0.4, .half = 0.5 } }), .{ 0, 1.2, 0 }, 0.35));
    try expect(!lag_comp.sphereOverlaps(pose(1, .{ 0, 0, 0 }, .{ .capsule = .{ .radius = 0.4, .half = 0.5 } }), .{ 0, 1.3, 0 }, 0.35));
}

/// A world with one player (slot 2) whose box collider moves along x, and a
/// crate no one plays.
fn playerWorld(world: *World) !u32 {
    const player = try world.createNamedEntity("Two");
    try world.setComponent(player, components.Transform, .{});
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    try world.setComponent(player, components.Collider, .{ .shape = .box, .size = math.vec3(0.4, 0.4, 0.4) });
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, components.Transform, .{});
    try world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5) });
    return player;
}

fn moveTo(world: *World, entity: u32, x: f32) void {
    world.getComponentMut(entity, components.Transform).?.position = math.vec3(x, 0, 0);
}

test "lag compensation: the history keeps the players only, and a slot's view goes back its lag, blended between ticks" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try playerWorld(&world);
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    for (0..20) |tick| {
        moveTo(&world, player, @floatFromInt(tick));
        try history.record(&world, null, tick);
    }

    var poses: std.ArrayList(Pose) = .empty;
    defer poses.deinit(allocator);
    // No lag: the present, and nothing counted.
    try expect(!try lag_comp.viewOf(allocator, &history, &world, 1, &poses));
    try expectEqual(@as(usize, 1), poses.items.len);
    try expectApproxEqAbs(@as(f32, 19), poses.items[0].centre[0], 1e-5);
    try expectEqual(@as(u8, 2), poses.items[0].slot);

    // Slot 1 drew the others 5.5 ticks back (22 quarters): x = 13.5.
    history.setLags(&.{ 22, 0 });
    poses.clearRetainingCapacity();
    try expect(try lag_comp.viewOf(allocator, &history, &world, 1, &poses));
    try expectApproxEqAbs(@as(f32, 13.5), poses.items[0].centre[0], 1e-5);
    try expectEqual(@as(u64, 1), history.rewinds);

    // Further back than is kept: the present.
    history.setLags(&.{ 255, 0 });
    var short = lag_comp.History.init(allocator);
    defer short.deinit();
    try short.record(&world, null, 100);
    short.setLags(&.{ 40, 0 });
    poses.clearRetainingCapacity();
    try expect(!try lag_comp.viewOf(allocator, &short, &world, 1, &poses));
    try expectApproxEqAbs(@as(f32, 19), poses.items[0].centre[0], 1e-5);

    // No history at all (offline): the present.
    poses.clearRetainingCapacity();
    try expect(!try lag_comp.viewOf(allocator, null, &world, 1, &poses));
    try expectEqual(@as(usize, 1), poses.items.len);
}

test "lag compensation: a crouch is hit where the capsule was, not where a standing one would be" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try world.createNamedEntity("Two");
    try world.setComponent(player, components.Transform, .{ .position = math.vec3(0, 0.9, 0) });
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    try world.setComponent(player, components.CharacterBody, .{});
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    for (0..20) |tick| {
        // Down (physics says by how much) from tick 10 on.
        if (tick == 10) world.getComponentMut(player, components.CharacterBody).?.crouch_drop = 0.8;
        try history.record(&world, null, tick);
    }
    var poses: std.ArrayList(Pose) = .empty;
    defer poses.deinit(allocator);
    _ = try lag_comp.viewOf(allocator, &history, &world, 1, &poses);
    // Now: a shot at head height goes over it, one at 0.8 m does not.
    try expect(lag_comp.raycast(poses.items, .{ -5, 1.6, 0 }, .{ 1, 0, 0 }, 10, take_all) == null);
    try expect(lag_comp.raycast(poses.items, .{ -5, 0.8, 0 }, .{ 1, 0, 0 }, 10, take_all) != null);
    try expect(lag_comp.raycast(poses.items, .{ -5, 0.1, 0 }, .{ 1, 0, 0 }, 10, take_all) != null);
    // A shooter who is 12 ticks behind still sees it standing, and hits.
    history.setLags(&.{ 48, 0 });
    poses.clearRetainingCapacity();
    try expect(try lag_comp.viewOf(allocator, &history, &world, 1, &poses));
    try expect(lag_comp.raycast(poses.items, .{ -5, 1.6, 0 }, .{ 1, 0, 0 }, 10, take_all) != null);
}

test "lag compensation: the longest view lag, 255 quarter ticks, is inside the ring" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try playerWorld(&world);
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    for (0..lag_comp.ring_len) |tick| {
        moveTo(&world, player, @floatFromInt(tick));
        try history.record(&world, null, tick);
    }
    history.setLags(&.{255});
    const newest: f64 = @floatFromInt(lag_comp.ring_len - 1);
    try expectApproxEqAbs(newest - lag_comp.max_rewind_ticks, history.viewTick(1).?, 1e-9);
    var poses: std.ArrayList(Pose) = .empty;
    defer poses.deinit(allocator);
    try expect(try lag_comp.viewOf(allocator, &history, &world, 1, &poses));
    try expectApproxEqAbs(@as(f32, @floatCast(newest - lag_comp.max_rewind_ticks)), poses.items[0].centre[0], 1e-4);
}

test "lag compensation: with more things than are written down the players are kept, and the history says how many it left out" {
    var world = World.init(allocator);
    defer world.deinit();
    for (0..lag_comp.max_poses + 1) |_| {
        const crate = try world.createEntity();
        try world.setComponent(crate, components.Transform, .{});
        try world.setComponent(crate, components.Collider, .{ .shape = .box });
        try world.setComponent(crate, components.Replicated, .{});
    }
    _ = try playerWorld(&world);
    var history = lag_comp.History.init(allocator);
    defer history.deinit();
    history.fair = .{ .snapshot_interval = 2 };
    try history.record(&world, null, 0);
    try expectEqual(lag_comp.max_poses, history.posesAt(0).?.len);
    try expectEqual(@as(usize, 2), history.left_out);
    var players: usize = 0;
    for (history.posesAt(0).?) |kept| players += @intFromBool(kept.slot == 2);
    try expectEqual(@as(usize, 1), players);
}

test "lag compensation: slotOf finds the PlayerSlot on the entity or above it" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try playerWorld(&world);
    const hand = try world.createNamedEntity("Hand");
    try world.setParent(hand, player);
    try expectEqual(@as(u8, 2), lag_comp.slotOf(&world, hand));
    const loose = try world.createNamedEntity("Loose");
    try expectEqual(@as(u8, 0), lag_comp.slotOf(&world, loose));
}
