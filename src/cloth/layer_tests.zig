//! Clothes over each other (docs/CLOTH.md → "Layers"): a push beside a pinned
//! edge throws no point, no push moves one farther than the limit, and cloth that
//! stays under it moves as zigame 1.0 had it when the game keeps to that.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const cloth = @import("cloth.zig");

const math3 = cloth.math3;
const garment = cloth.garment;
const solver = cloth.solver;
const Vec3 = math3.Vec3;
const allocator = std.testing.allocator;
const tick_dt: f32 = 1.0 / 60.0;

/// A figure with hips, a chest and two legs, in a petticoat and a skirt over it:
/// 270 and 290 points, the waist pinned.
const Dressed = struct {
    world: world_mod.World,
    cloths: cloth.Cloths,
    parts: [6]world_mod.Entity = undefined,

    const Told = struct {
        thickness: f32 = 0.008,
        /// `World.cloth_settles`; false is a game that keeps to 1.0.
        stays_on: bool = true,
    };

    fn init(self: *Dressed, told: Told) !void {
        self.* = .{ .world = .init(allocator), .cloths = .init(allocator, std.testing.io) };
        errdefer self.deinit();
        const world = &self.world;
        world.cloth_settles = told.stays_on;
        const bones = [4]components.ClothCollider{
            .{ .kind = .capsule, .offset_a = .{ -0.045, -0.07, 0, 0 }, .offset_b = .{ 0.045, -0.07, 0, 0 }, .radius_a = 0.12, .radius_b = 0.12 },
            .{ .kind = .tapered_capsule, .offset_a = .{ 0, 0.02, 0, 0 }, .offset_b = .{ 0, 0.42, 0, 0 }, .radius_a = 0.115, .radius_b = 0.145 },
            .{ .kind = .tapered_capsule, .offset_a = .{ 0.09, -0.09, 0, 0 }, .offset_b = .{ 0.09, -0.93, 0, 0 }, .radius_a = 0.082, .radius_b = 0.036 },
            .{ .kind = .tapered_capsule, .offset_a = .{ -0.09, -0.09, 0, 0 }, .offset_b = .{ -0.09, -0.93, 0, 0 }, .radius_a = 0.082, .radius_b = 0.036 },
        };
        for (bones, self.parts[0..4]) |bone, *part| {
            part.* = try world.createEntity();
            try world.setComponent(part.*, components.Transform, .{});
            try world.setComponent(part.*, components.ClothCollider, bone);
        }
        const skirts = [2]components.Cloth{
            .{ .preset = .skirt, .layer = 0, .thickness = told.thickness, .top_radius = 0.165, .bottom_radius = 0.36, .height = 0.46, .cols = 30, .rows = 8 },
            .{ .preset = .skirt, .layer = 1, .thickness = told.thickness, .top_radius = 0.178, .bottom_radius = 0.40, .height = 0.55, .cols = 29, .rows = 9 },
        };
        for (skirts, self.parts[4..]) |skirt, *part| {
            part.* = try world.createEntity();
            try world.setComponent(part.*, components.Transform, .{});
            try world.setComponent(part.*, components.Cloth, skirt);
        }
    }

    fn deinit(self: *Dressed) void {
        self.cloths.deinit();
        self.world.deinit();
    }

    /// One tick, turned by `yaw`.
    fn step(self: *Dressed, yaw: f32) !void {
        for (self.parts) |part| {
            self.world.getComponentMut(part, components.Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), yaw);
        }
        try self.cloths.tick(&self.world, null, tick_dt);
    }

    /// Seconds of standing.
    fn stand(self: *Dressed, seconds: f32, yaw: f32) !f32 {
        var far: f32 = 0;
        for (0..@intFromFloat(@round(seconds / tick_dt))) |_| {
            try self.step(yaw);
            far = @max(far, self.farthest());
        }
        return far;
    }

    /// Once around in `seconds`.
    fn turnOnce(self: *Dressed, seconds: f32) !f32 {
        const ticks: usize = @intFromFloat(@round(seconds / tick_dt));
        var far: f32 = 0;
        for (1..ticks + 1) |tick| {
            try self.step(yawAt(tick, ticks));
            far = @max(far, self.farthest());
        }
        return far;
    }

    /// The yaw of a turn once around, speeding up and slowing down as a character does.
    fn yawAt(tick: usize, ticks: usize) f32 {
        const share = @min(1, @as(f32, @floatFromInt(tick)) / @as(f32, @floatFromInt(ticks)));
        return std.math.tau * share * share * (3 - 2 * share);
    }

    /// How far the farthest point is from the middle of the waist.
    fn farthest(self: *Dressed) f32 {
        var far: f32 = 0;
        for (self.parts[4..]) |part| for (self.cloths.instanceOf(part).?.sim.positions) |point| {
            far = @max(far, math3.len(point));
        };
        return far;
    }

    /// The small steps of the last tick.
    fn steps(self: *Dressed) u32 {
        return self.cloths.instanceOf(self.parts[4]).?.sim.stats.substeps;
    }

    /// How fast the points go, all together, in m/s.
    fn meanSpeed(self: *Dressed) f32 {
        var sum: f32 = 0;
        var points: f32 = 0;
        for (self.parts[4..]) |part| for (self.cloths.instanceOf(part).?.sim.velocities) |velocity| {
            sum += math3.len(velocity);
            points += 1;
        };
        return sum / points;
    }

    /// The longest edge, in times its length at rest.
    fn longestEdge(self: *Dressed) f32 {
        var longest: f32 = 0;
        for (self.parts[4..]) |part| {
            const sim = &self.cloths.instanceOf(part).?.sim;
            for (sim.topology.stretch_edges[0..sim.topology.structural_edge_count]) |edge| {
                longest = @max(longest, math3.dist(sim.positions[edge.p0], sim.positions[edge.p1]) / edge.rest_len);
            }
        }
        return longest;
    }
};

/// How far a hard push moves the free corner of a triangle whose other two are
/// pinned, where a point of the inner cloth comes `depth` through it, a
/// thousandth of the way from the pinned edge to that corner.
fn movedFreeCorner(depth: f32, settles: bool) !f32 {
    var outer = try sheet(1);
    defer outer.deinit();
    var inner = try sheet(0);
    defer inner.deinit();
    const triangle = for (outer.topology.sim_triangles) |corners| {
        var pinned: usize = 0;
        for (corners) |corner| pinned += @intFromBool(outer.topology.inv_masses[corner] == 0);
        if (pinned == 2) break corners;
    } else return error.NoTriangleAtTheWaist;
    var free: u32 = undefined;
    var middle = math3.zero;
    for (triangle) |corner| {
        const is_free = outer.topology.inv_masses[corner] != 0;
        if (is_free) free = corner;
        middle = math3.addScaled(middle, outer.positions[corner], if (is_free) 0.001 else 0.4995);
    }
    const corner = [3]Vec3{ outer.positions[triangle[0]], outer.positions[triangle[1]], outer.positions[triangle[2]] };
    const normal = math3.normalizeOr(math3.cross(math3.sub(corner[1], corner[0]), math3.sub(corner[2], corner[0])), .{ 0, 0, 1 });
    // Every other point of the inner cloth is out of reach.
    for (inner.positions, 0..) |*point, index| point.* = .{ 0, -20, @floatFromInt(index) };
    inner.positions[0] = math3.addScaled(middle, normal, depth);
    try outer.rebuildSpatialHashes(0.02);
    try inner.rebuildSpatialHashes(0.02);
    var scratch: solver.CrossScratch = .{};
    defer scratch.deinit(allocator);
    inner.bounds.include(inner.positions[0]);
    try solver.gatherLayerPair(allocator, &outer, &inner, 0.022, &scratch);
    try std.testing.expect(scratch.inner_tri_pairs.items.len > 0);
    const before = outer.positions[free];
    solver.pushLayers(&outer, &inner, &scratch, .{ .substep_dt = tick_dt / 8, .is_hard_pass = true, .settles = settles });
    return math3.dist(before, outer.positions[free]);
}

fn sheet(layer: u8) !solver.Simulation {
    const topology = try garment.buildPreset(allocator, .{ .preset = .sheet, .cols = 4, .rows = 4, .width = 0.4, .height = 0.4, .pin_mode = .top });
    var sim: solver.Simulation = try .init(allocator, topology, .{ .layer = layer });
    sim.resetToTransform(math.identity());
    return sim;
}

test "cloth layers: a push beside two pinned corners moves the free one no farther than the layers are deep" {
    const depth = 0.012;
    // They are to end 8 mm apart, so 2 cm are asked for; three passes.
    try std.testing.expect(try movedFreeCorner(depth, true) < 3 * (depth + 0.008));
}

test "cloth layers: in a game of 1.0 such a push stops at the limit" {
    const most = solver.max_push_speed * tick_dt / 8;
    // Twenty metres, if nothing stopped it.
    try std.testing.expectApproxEqAbs(most, try movedFreeCorner(0.012, false), 1e-3);
}

test "cloth layers: thick skirts over each other stay on a figure that stands" {
    for ([_]bool{ true, false }) |stays_on| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .thickness = 0.016, .stays_on = stays_on });
        defer dressed.deinit();
        const far = try dressed.stand(1.5, 0);
        errdefer std.debug.print("stays_on {}: {d} m from the waist, an edge {d} times its length\n", .{ stays_on, far, dressed.longestEdge() });
        try std.testing.expect(far < 0.9);
    }
}

test "cloth layers: skirts stay on a figure that turns once in a quarter of a second" {
    for ([_]bool{ true, false }) |stays_on| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .stays_on = stays_on });
        defer dressed.deinit();
        var far = try dressed.stand(0.75, 0);
        far = @max(far, try dressed.turnOnce(0.25));
        far = @max(far, try dressed.stand(1, 0));
        errdefer std.debug.print("stays_on {}: {d} m from the waist, an edge {d} times its length\n", .{ stays_on, far, dressed.longestEdge() });
        try std.testing.expect(far < 0.9);
    }
}

test "cloth settles: in a game of 1.0 skirts that hold keep every bit" {
    var dressed: Dressed = undefined;
    try dressed.init(.{ .stays_on = false });
    defer dressed.deinit();
    _ = try dressed.stand(0.75, 0);
    _ = try dressed.turnOnce(0.8);
    _ = try dressed.stand(0.5, 0);
    // What zigame 1.0's code made of it.
    try std.testing.expectEqual(@as(u64, 1953455149178562254), dressed.cloths.digest());
}

test "cloth settles: a fast turn takes two or three times as many small steps, until the skirts are calm again" {
    for ([_]f32{ 0.35, 0.2 }, [_]u32{ 16, 24 }) |seconds, steps| {
        var dressed: Dressed = undefined;
        try dressed.init(.{});
        defer dressed.deinit();
        _ = try dressed.stand(0.75, 0);
        try std.testing.expectEqual(8, dressed.steps());
        const ticks: usize = @intFromFloat(@round(seconds / tick_dt));
        var most: u32 = 0;
        var turning: usize = 0;
        var more: usize = 0;
        for (1..ticks + 60) |tick| {
            try dressed.step(Dressed.yawAt(tick, ticks));
            const turns_fast = for (dressed.parts[4..]) |part| {
                if (dressed.cloths.instanceOf(part).?.sim.rush(tick_dt / 8, tick_dt).pins > solver.most_pin_rush) break true;
            } else false;
            if (turns_fast) try std.testing.expect(dressed.steps() > 8);
            turning += @intFromBool(turns_fast);
            more += @intFromBool(dressed.steps() > 8);
            most = @max(most, dressed.steps());
        }
        errdefer std.debug.print("a turn in {d} s: {d} steps, for {d} ticks, {d} of them turning fast\n", .{ seconds, most, more, turning });
        try std.testing.expectEqual(steps, most);
        // Not at the moment the waist slows down: the skirts fly on.
        try std.testing.expect(more > turning);
        try std.testing.expectEqual(8, dressed.steps());
        try std.testing.expect(dressed.longestEdge() < 1.3);
    }
}

test "cloth settles: a slow turn takes no more steps, and no turn takes more than there are" {
    var dressed: Dressed = undefined;
    try dressed.init(.{});
    defer dressed.deinit();
    _ = try dressed.stand(0.75, 0);
    _ = try dressed.turnOnce(0.8);
    try std.testing.expectEqual(8, dressed.steps());
    for (dressed.parts[4..]) |part| dressed.world.getComponentMut(part, components.Cloth).?.substeps = 20;
    _ = try dressed.turnOnce(0.1);
    try std.testing.expectEqual(solver.most_substeps, dressed.steps());
}

test "cloth settles: the steps of a turn are the garment's own, so one put in its state goes on bit for bit" {
    var first: Dressed = undefined;
    try first.init(.{});
    defer first.deinit();
    _ = try first.stand(0.75, 0);
    const ticks = 15;
    const half = ticks / 2;
    for (1..half + 1) |tick| try first.step(Dressed.yawAt(tick, ticks));
    // In the middle of the turn, somebody whose game has only just begun is given its state.
    var second: Dressed = undefined;
    try second.init(.{});
    defer second.deinit();
    try second.step(Dressed.yawAt(half, ticks));
    for (first.parts[4..], second.parts[4..]) |from, to| {
        const sim = &first.cloths.instanceOf(from).?.sim;
        const other = &second.cloths.instanceOf(to).?.sim;
        @memcpy(other.positions, sim.positions);
        @memcpy(other.prev_positions, sim.prev_positions);
        @memcpy(other.velocities, sim.velocities);
        @memcpy(other.pin_prev, sim.pin_prev);
        @memcpy(other.pin_curr, sim.pin_curr);
        other.sim_time = sim.sim_time;
        other.rushed_for = sim.rushed_for;
        other.rushed_times = sim.rushed_times;
    }
    var more: usize = 0;
    for (half + 1..half + 80) |tick| {
        try first.step(Dressed.yawAt(tick, ticks));
        try second.step(Dressed.yawAt(tick, ticks));
        try std.testing.expectEqual(first.steps(), second.steps());
        try std.testing.expectEqual(first.cloths.digest(), second.cloths.digest());
        more += @intFromBool(first.steps() > 8);
    }
    try std.testing.expect(more > 2 and more < 70);
}

test "cloth settles: a fast turn has the same small steps and the same bits on every machine" {
    var dressed: Dressed = undefined;
    try dressed.init(.{});
    defer dressed.deinit();
    _ = try dressed.stand(0.5, 0);
    var steps: [3]u32 = @splat(0);
    for (1..45) |tick| {
        try dressed.step(Dressed.yawAt(tick, 12));
        steps[dressed.steps() / 8 - 1] += 1;
    }
    errdefer std.debug.print("ticks with 8, 16 and 24 steps: {any}, digest {d}\n", .{ steps, dressed.cloths.digest() });
    // How many ticks took 8, 16 and 24 of them.
    try std.testing.expectEqual([3]u32{ 26, 2, 16 }, steps);
    try std.testing.expectEqual(@as(u64, 12127535804379237799), dressed.cloths.digest());
}

test "cloth settles: a garment that is reset in a rush is calm" {
    var dressed: Dressed = undefined;
    try dressed.init(.{});
    defer dressed.deinit();
    _ = try dressed.stand(0.5, 0);
    for (1..8) |tick| try dressed.step(Dressed.yawAt(tick, 15));
    try std.testing.expect(dressed.steps() > 8);
    for (dressed.parts[4..]) |part| try std.testing.expect(dressed.cloths.resetEntity(&dressed.world, part));
    try dressed.step(Dressed.yawAt(7, 15));
    try std.testing.expectEqual(8, dressed.steps());
}

test "cloth settles: skirts on a figure that stands come to rest" {
    // Skirts 16 mm thick, which fell apart; and 8 mm, where the outer one slid round the inner and back for ever after a turn.
    for ([_]f32{ 0.016, 0.008 }) |thickness| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .thickness = thickness });
        defer dressed.deinit();
        _ = try dressed.stand(0.5, 0);
        _ = try dressed.turnOnce(0.8);
        _ = try dressed.stand(4, 0);
        const speed = dressed.meanSpeed();
        errdefer std.debug.print("{d} m thick: {d} m/s, an edge {d} times its length\n", .{ thickness, speed, dressed.longestEdge() });
        try std.testing.expect(speed < 0.03);
        try std.testing.expect(dressed.longestEdge() < 1.15);
    }
}
