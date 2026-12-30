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

/// A figure with hips, a chest and two legs, in skirts pinned at the waist: a petticoat
/// and a skirt over it, of 270 and 290 points, unless told otherwise.
pub const Dressed = struct {
    world: world_mod.World,
    cloths: cloth.Cloths,
    parts: [6]world_mod.Entity = undefined,
    worn: usize = 0,
    /// Where the garments hang, seen from the middle of the waist.
    hang: Vec3 = math3.zero,
    /// How fast the figure runs, in m/s, swinging its legs; whether it runs where it faces, or straight on
    /// as it turns; and where it has got to.
    running: f32 = 0,
    runs_where_it_faces: bool = false,
    way: Vec3 = math3.zero,
    seconds: f32 = 0,

    pub const Told = struct {
        /// From the inside out, two at most.
        skirts: []const components.Cloth = &.{
            .{ .preset = .skirt, .layer = 0, .top_radius = 0.165, .bottom_radius = 0.36, .height = 0.46, .cols = 30, .rows = 8 },
            .{ .preset = .skirt, .layer = 1, .top_radius = 0.178, .bottom_radius = 0.40, .height = 0.55, .cols = 29, .rows = 9 },
        },
        thickness: f32 = 0.008,
        /// `World.cloth_settles`; false is a game that keeps to 1.0.
        stays_on: bool = true,
    };

    pub fn init(self: *Dressed, told: Told) !void {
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
        self.worn = told.skirts.len;
        for (told.skirts, self.garments()) |skirt, *part| {
            part.* = try world.createEntity();
            try world.setComponent(part.*, components.Transform, .{});
            try world.setComponent(part.*, components.Cloth, skirt);
            world.getComponentMut(part.*, components.Cloth).?.thickness = told.thickness;
        }
    }

    pub fn deinit(self: *Dressed) void {
        self.cloths.deinit();
        self.world.deinit();
    }

    pub fn garments(self: *Dressed) []world_mod.Entity {
        return self.parts[4..][0..self.worn];
    }

    /// One tick, turned by `yaw`.
    fn step(self: *Dressed, yaw: f32) !void {
        const facing = math.quatFromAxisAngle(math.vec3(0, 1, 0), yaw);
        for (self.parts[0 .. 4 + self.worn], 0..) |part, index| {
            const place = self.world.getComponentMut(part, components.Transform).?;
            place.rotation = facing;
            place.position = math.vec3(self.way[0], self.way[1], self.way[2]);
            if (index >= 4) place.position += math.rotate(facing, math.vec3(self.hang[0], self.hang[1], self.hang[2]));
        }
        const ahead = if (self.runs_where_it_faces) math.rotate(facing, math.vec3(0, 0, 1)) else math.vec3(0, 0, 1);
        self.way = math3.addScaled(self.way, .{ ahead[0], ahead[1], ahead[2] }, self.running * tick_dt);
        if (self.running > 0) for (self.parts[2..4], [2]f32{ 1, -1 }) |leg, side| {
            const swing = 0.7 * side * @sin(1.5 * std.math.tau * self.seconds);
            self.world.getComponentMut(leg, components.Transform).?.rotation = math.qmul(math.quatFromAxisAngle(math.vec3(1, 0, 0), swing), facing);
        };
        self.seconds += tick_dt;
        try self.cloths.tick(&self.world, null, tick_dt);
    }

    /// Seconds of standing.
    pub fn stand(self: *Dressed, seconds: f32, yaw: f32) !f32 {
        var far: f32 = 0;
        for (0..@intFromFloat(@round(seconds / tick_dt))) |_| {
            try self.step(yaw);
            far = @max(far, self.farthest());
        }
        return far;
    }

    /// Once around in `seconds`.
    fn turnOnce(self: *Dressed, seconds: f32) !f32 {
        return self.turn(1, seconds);
    }

    pub fn turn(self: *Dressed, around: f32, seconds: f32) !f32 {
        const ticks: usize = @intFromFloat(@round(seconds / tick_dt));
        var far: f32 = 0;
        for (1..ticks + 1) |tick| {
            try self.step(around * yawAt(tick, ticks));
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
        for (self.garments()) |part| for (self.cloths.instanceOf(part).?.sim.positions) |point| {
            far = @max(far, math3.len(point));
        };
        return far;
    }

    pub fn lowest(self: *Dressed, part: world_mod.Entity) f32 {
        var low: f32 = 0;
        for (self.cloths.instanceOf(part).?.sim.positions) |point| low = @min(low, point[1]);
        return low;
    }

    /// How fast the points go, all together, in m/s.
    fn meanSpeed(self: *Dressed) f32 {
        var sum: f32 = 0;
        var points: f32 = 0;
        for (self.garments()) |part| for (self.cloths.instanceOf(part).?.sim.velocities) |velocity| {
            sum += math3.len(velocity);
            points += 1;
        };
        return sum / points;
    }

    /// The longest edge, in times its length at rest.
    pub fn longestEdge(self: *Dressed) f32 {
        var longest: f32 = 0;
        for (self.garments()) |part| {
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

/// How many of a hundred points of `outer` that are within 8 cm of `inner` lie more than a millimetre on the
/// side that `inner` faces away from, or that it faces where it is turned around, after a second and a half of standing.
fn pointsInside(dressed: *Dressed, turned_around: [2]bool, at: math.Vec) !f32 {
    const inner, const outer = dressed.garments()[0..2].*;
    dressed.world.getComponentMut(outer, components.Transform).?.position = at;
    for ([2]world_mod.Entity{ inner, outer }, turned_around) |part, is_turned| {
        if (is_turned) dressed.world.getComponentMut(part, components.Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi);
    }
    for (0..90) |_| try dressed.cloths.tick(&dressed.world, null, tick_dt);
    const under = &dressed.cloths.instanceOf(inner).?.sim;
    var near: f32 = 0;
    var inside: f32 = 0;
    for (dressed.cloths.instanceOf(outer).?.sim.positions) |point| {
        var nearest: f32 = 0.08;
        var side: f32 = 0;
        for (under.topology.sim_triangles) |triangle| {
            const first, const second, const third = .{ under.positions[triangle[0]], under.positions[triangle[1]], under.positions[triangle[2]] };
            const middle = math3.scale(math3.add(first, math3.add(second, third)), 1.0 / 3.0);
            const far = math3.dist(point, middle);
            if (far >= nearest) continue;
            nearest = far;
            side = math3.dot(math3.sub(point, middle), math3.normalizeOr(math3.cross(math3.sub(second, first), math3.sub(third, first)), math3.zero));
        }
        if (nearest == 0.08) continue;
        near += 1;
        if ((if (turned_around[0]) -side else side) < -0.001) inside += 1;
    }
    try std.testing.expect(near > 20);
    return 100 * inside / near;
}

test "cloth layers: a cape stays outside a skirt and a lining behind its curtain, whichever way their meshes face" {
    const skirt: components.Cloth = .{ .preset = .skirt, .top_radius = 0.165, .bottom_radius = 0.65, .height = 0.46 };
    const wide: components.Cloth = .{ .preset = .skirt, .top_radius = 0.21, .bottom_radius = 0.36, .height = 0.46 };
    const cape: components.Cloth = .{ .preset = .sheet, .layer = 1, .width = 0.4, .height = 0.9 };
    // The wind blows it against its lining, which hangs 3 cm in front.
    const curtain: components.Cloth = .{ .preset = .sheet, .width = 1, .height = 1, .cols = 12, .rows = 12, .drag = 0.1, .wind = .{ 0, 0, 3, 0 } };
    var lining = curtain;
    lining.layer = 1;
    lining.wind = math.vec3(0, 0, 0);
    const cases = [_]struct { worn: [2]components.Cloth, at: math.Vec, turned: []const [2]bool }{
        .{ .worn = .{ skirt, cape }, .at = math.vec3(0, 0.36, -0.2), .turned = &.{ .{ false, false }, .{ false, true } } },
        // Pinned far above the skirt, close behind the body: its pose goes through the back of the waist.
        .{ .worn = .{ wide, cape }, .at = math.vec3(0, 0.36, -0.16), .turned = &.{ .{ false, false }, .{ false, true } } },
        .{ .worn = .{ curtain, lining }, .at = math.vec3(0, 0, 0.03), .turned = &.{ .{ false, false }, .{ false, true }, .{ true, false }, .{ true, true } } },
    };
    for (cases, 0..) |case, index| for (case.turned) |turned_around| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = &case.worn });
        defer dressed.deinit();
        const inside = try pointsInside(&dressed, turned_around, case.at);
        errdefer std.debug.print("case {d}, the two turned around {any}: {d} of a hundred points inside\n", .{ index, turned_around, inside });
        // One of a lining's eighty may lie on the very edge.
        try std.testing.expect(inside < 3);
    };
}

test "cloth layers: the higher layer ends outside, though its waist is the narrower one" {
    // The second one is so flared that it faces up more than outward.
    for ([_]f32{ 0.65, 0.9 }, [_]f32{ 0.46, 0.3 }) |hem, height| {
        const skirt: components.Cloth = .{ .preset = .skirt, .top_radius = 0.165, .bottom_radius = hem, .height = height };
        var outer = skirt;
        outer.layer = 1;
        outer.top_radius = 0.15;
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = &.{ skirt, outer } });
        defer dressed.deinit();
        const inside = try pointsInside(&dressed, .{ false, false }, math.vec3(0, 0, 0));
        errdefer std.debug.print("hem {d}: {d} of a hundred points inside\n", .{ hem, inside });
        // Its waist is pinned inside the other one, and only that stays there.
        try std.testing.expect(inside < 10);
    }
}

test "cloth layers: a hem that is rolled over does not say which way a mesh faces, though nothing else touches" {
    for ([_]f32{ 1, -1 }) |facing| {
        var inner = try sheet(0);
        defer inner.deinit();
        var outer = try sheet(1);
        defer outer.deinit();
        // A curtain that faces the way of its lining or against it, 10 cm in front of it...
        outer.resetToTransform(if (facing > 0) math.translation(0, 0, 0.1) else math.mul(math.rotationY(std.math.pi), math.translation(0, 0, 0.1)));
        // ...whose hem is folded up forward, as far as the curtain.
        var lowest: f32 = 0;
        for (inner.positions) |point| lowest = @min(lowest, point[1]);
        for (inner.positions) |*point| if (point[1] < 0.5 * lowest) {
            point.* = .{ point[0], lowest - point[1], 0.095 };
        };
        for ([_]*solver.Simulation{ &outer, &inner }) |sim| {
            sim.rebuildRenderMesh();
            try sim.rebuildSpatialHashes(0.022);
        }
        var scratch: solver.CrossScratch = .{};
        defer scratch.deinit(allocator);
        try solver.gatherLayerPair(allocator, &outer, &inner, 0.022, &scratch);
        try std.testing.expect(scratch.tri_pairs.items.len > 0);
        try std.testing.expectEqual(facing, scratch.facing);
    }
}

test "cloth layers: a cloth of no triangles has no side" {
    var inner = try sheet(0);
    defer inner.deinit();
    var outer = try sheet(1);
    defer outer.deinit();
    const triangles = inner.topology.sim_triangles;
    defer inner.topology.sim_triangles = triangles;
    inner.topology.sim_triangles = triangles[0..0];
    var scratch: solver.CrossScratch = .{};
    defer scratch.deinit(allocator);
    try inner.rebuildSpatialHashes(0.022);
    try solver.gatherLayerPair(allocator, &outer, &inner, 0.022, &scratch);
    try std.testing.expectEqual(1, scratch.side);
}

test "cloth layers: a narrow sheet hangs still under a skirt, whichever way its mesh faces" {
    const narrow: components.Cloth = .{ .preset = .sheet, .width = 0.14, .height = 0.45 };
    for ([_]f32{ 0.4, 0.65 }) |hem| for ([_]bool{ false, true }) |turned_around| {
        const skirt: components.Cloth = .{ .preset = .skirt, .layer = 1, .top_radius = 0.178, .bottom_radius = hem, .height = 0.55 };
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = &.{ narrow, skirt } });
        defer dressed.deinit();
        const place = dressed.world.getComponentMut(dressed.garments()[0], components.Transform).?;
        place.position = math.vec3(0, 0, -0.14);
        if (turned_around) place.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi);
        for (0..200) |_| try dressed.cloths.tick(&dressed.world, null, tick_dt);
        errdefer std.debug.print("hem {d}, turned around {}: an edge {d} times its length, {d} m/s\n", .{ hem, turned_around, dressed.longestEdge(), dressed.meanSpeed() });
        try std.testing.expect(dressed.longestEdge() < 1.3);
        try std.testing.expect(dressed.meanSpeed() < 0.05);
    };
}

test "cloth layers: a narrow sheet under a wide skirt faces one way all through a turn" {
    const narrow: components.Cloth = .{ .preset = .sheet, .width = 0.14, .height = 0.45 };
    const skirt: components.Cloth = .{ .preset = .skirt, .layer = 1, .top_radius = 0.178, .bottom_radius = 0.65, .height = 0.55 };
    for ([_]bool{ false, true }) |turned_around| {
        var dressed: Dressed = undefined;
        try dressed.init(.{ .skirts = &.{ narrow, skirt } });
        defer dressed.deinit();
        var scratch: solver.CrossScratch = .{};
        defer scratch.deinit(allocator);
        const inner, const outer = dressed.garments()[0..2].*;
        for (0..60) |now| {
            const yaw = std.math.tau * @as(f32, @floatFromInt(now)) / 60;
            const place = dressed.world.getComponentMut(inner, components.Transform).?;
            place.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), yaw + @as(f32, if (turned_around) std.math.pi else 0));
            place.position = math.rotate(math.quatFromAxisAngle(math.vec3(0, 1, 0), yaw), math.vec3(0, 0, -0.14));
            dressed.world.getComponentMut(outer, components.Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), yaw);
            try dressed.cloths.tick(&dressed.world, null, tick_dt);
            try solver.gatherLayerPair(allocator, &dressed.cloths.instanceOf(outer).?.sim, &dressed.cloths.instanceOf(inner).?.sim, 0.036, &scratch);
            errdefer std.debug.print("turned around {}, tick {d}: facing {d}, side {d}\n", .{ turned_around, now, scratch.facing, scratch.side });
            // The skirt faces outward. The sheet behind the figure faces the body, or outward where it is turned around.
            try std.testing.expectEqual(@as(f32, if (turned_around) 1 else -1), scratch.facing);
            try std.testing.expectEqual(scratch.facing, scratch.side);
        }
    }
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

test "cloth settles: a fast turn has the same bits on every machine" {
    var dressed: Dressed = undefined;
    try dressed.init(.{});
    defer dressed.deinit();
    _ = try dressed.stand(0.5, 0);
    for (1..45) |tick| try dressed.step(Dressed.yawAt(tick, 12));
    try std.testing.expectEqual(@as(u64, 661307960667476920), dressed.cloths.digest());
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
