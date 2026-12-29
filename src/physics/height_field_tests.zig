//! The ground of a height map (docs/PHYSICS.md → "Height maps"): every sample
//! of the map is solid from the first step, its edges and corners included; a
//! ray anywhere names the terrain; a fast ball does not pass through; a
//! character walks over it without a bump and a ball rolls with no hop. One
//! shape and one body, the smallest square Jolt takes that holds the map.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const jolt_height_field = @import("jolt_height_field.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const HeightField = physics.HeightField;
const Opening = @import("../terrain/opening.zig").Opening;
const HeightMap = height_map.HeightMap;
const Scale = height_map.Scale;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const still: [4]f32 = .{ 0, 0, 0, 1 };
/// The entity the ground belongs to in these tests.
const ground: u32 = 900;

/// Hills with a ridge that crosses the map, from sines: the same on every
/// machine, and quick enough for the largest map a Debug test reads.
fn hills(side: u32) !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    for (0..side) |row| {
        const along_z: f32 = @floatFromInt(row);
        const swell = @sin(along_z * 0.031);
        for (samples[row * side ..][0..side], 0..) |*sample, column| {
            const along_x: f32 = @floatFromInt(column);
            const height = 0.5 + 0.25 * swell * @sin(along_x * 0.043) + 0.2 * @sin(along_x * 0.007 + along_z * 0.005);
            sample.* = @round(height * 65535);
        }
    }
    return HeightMap.init(allocator, side, samples);
}

fn level(side: u32, value: u16) !HeightMap {
    const samples = try allocator.alloc(u16, @as(usize, side) * side);
    @memset(samples, value);
    return HeightMap.init(allocator, side, samples);
}

const Stage = struct {
    world: World,
    simulation: *PhysicsWorld,
    map: HeightMap,
    scale: Scale,
    field: *HeightField,

    fn init(self: *Stage, map: HeightMap, scale: Scale) !void {
        return self.initOpen(map, scale, &.{});
    }

    fn initOpen(self: *Stage, map: HeightMap, scale: Scale, openings: []const Opening) !void {
        self.* = .{ .world = World.init(allocator), .simulation = undefined, .map = map, .scale = scale, .field = undefined };
        errdefer self.map.deinit();
        self.simulation = try PhysicsWorld.create(allocator);
        errdefer self.simulation.destroy();
        self.field = try HeightField.build(allocator, &self.map, scale, .{ 1, 1, 1 }, openings);
        errdefer self.field.destroy();
        try self.simulation.setHeightField(ground, self.field, .{ 0, 0, 0 }, still);
    }

    fn deinit(self: *Stage) void {
        self.field.destroy();
        self.simulation.destroy();
        self.world.deinit();
        self.map.deinit();
    }

    /// Where the map says the ground is.
    fn at(self: *const Stage, x: f32, z: f32) f32 {
        return self.map.heightAt(self.scale, x, z).?;
    }

    fn ball(self: *Stage, position: [3]f32, radius: f32) !u32 {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(position[0], position[1], position[2]) });
        try self.world.setComponent(entity, RigidBody, .{ .motion = .dynamic, .friction = 0.9 });
        try self.world.setComponent(entity, Collider, .{ .shape = .sphere, .size = math.vec3(radius, radius, radius) });
        return entity;
    }

    fn step(self: *Stage, frames: usize) void {
        for (0..frames) |_| {
            self.simulation.sync(&self.world);
            self.simulation.step(physics.fixed_dt);
            self.simulation.writeBack(&self.world);
        }
    }

    fn placeOf(self: *const Stage, entity: u32) [3]f32 {
        const found = self.world.getComponent(entity, Transform).?.position;
        return .{ found[0], found[1], found[2] };
    }
};

test "a ray meets the ground where the map says it is, all over the map" {
    var stage: Stage = undefined;
    // 2347 samples: Jolt is given 2560 a side (512 blocks of 5), the rest of
    // it no ground at all.
    const quads = 2346;
    try stage.init(try hills(quads + 1), Scale.of(quads, 180));
    defer stage.deinit();
    try expectEqual(@as(usize, 1), stage.simulation.heightFieldCount());
    try expectEqual(@as(usize, 1), stage.simulation.staticMeshCount());
    stage.step(1);

    var worst: f32 = 0;
    for (0..60) |down| for (0..60) |across| {
        // Every third line runs exactly along a row of samples, where a ray
        // meets the edge of two triangles.
        const x = if (across % 3 == 0) -150 else -1172.0 + @as(f32, @floatFromInt(across)) * 39.71;
        const z = if (down % 3 == 0) 873 else -1172.0 + @as(f32, @floatFromInt(down)) * 39.71;
        const hit = stage.simulation.raycast(math.vec3(x, 500, z), math.vec3(0, -1, 0), 1000) orelse {
            std.debug.print("no ground at {d}, {d}\n", .{ x, z });
            return error.TestUnexpectedResult;
        };
        try expectEqual(@as(u64, ground), hit.entity);
        worst = @max(worst, @abs(hit.point[1] - stage.at(x, z)));
    };
    // A metre a sample, up to 63 degrees steep.
    try expect(worst < 0.04);
    // Off the map there is nothing, and from below there is nothing either way.
    try expect(stage.simulation.raycast(math.vec3(1180, 500, 0), math.vec3(0, -1, 0), 1000) == null);
}

test "a ray meets ground that curves between its samples where the map says it is, and not where straight lines would lie" {
    var stage: Stage = undefined;
    // Swells of six metres, eight samples from crest to crest: four metres a
    // sample, a metre a quad.
    const samples = try allocator.alloc(u16, 301 * 301);
    for (samples, 0..) |*sample, index| {
        const along_x: f32 = @floatFromInt(index % 301);
        const along_z: f32 = @floatFromInt(index / 301);
        sample.* = @round((0.5 + 0.008 * @sin(along_x * 0.8) * @cos(along_z * 0.7)) * 65535);
    }
    try stage.init(try HeightMap.initCurved(allocator, 301, samples, 4), Scale.of(1200, 700));
    defer stage.deinit();
    var straight = try HeightMap.init(allocator, 301, try allocator.dupe(u16, samples));
    defer straight.deinit();
    stage.step(1);
    var worst: f32 = 0;
    var apart: f32 = 0;
    for (0..50) |down| for (0..50) |across| {
        const x = -590 + @as(f32, @floatFromInt(across)) * 23.9;
        const z = -590 + @as(f32, @floatFromInt(down)) * 23.9;
        const hit = stage.simulation.raycast(math.vec3(x, 900, z), math.vec3(0, -1, 0), 1000) orelse return error.TestUnexpectedResult;
        worst = @max(worst, @abs(hit.point[1] - stage.at(x, z)));
        apart = @max(apart, @abs(hit.point[1] - straight.heightAt(stage.scale, x, z).?));
    };
    errdefer std.debug.print("off the curve {d}, off the straight lines {d}\n", .{ worst, apart });
    try expect(worst < 0.04);
    try expect(apart > 0.3);
}

test "what reaches past the far edges of the ground finds nothing there" {
    // 130 samples: Jolt is given 160 a side (32 blocks of 5), and the 30 rows
    // and columns past the map are no ground.
    var stage: Stage = undefined;
    try stage.init(try hills(130), Scale.of(129, 40));
    defer stage.deinit();
    stage.step(1);
    for (0..129) |index| {
        const along = @as(f32, @floatFromInt(index)) - 64;
        for ([_]f32{ 0.4, 3, 9, 20 }) |over| for ([_]bool{ false, true }) |to_x| {
            const from = if (to_x) math.vec3(55, stage.at(55, along) + over, along) else math.vec3(along, stage.at(along, 55) + over, 55);
            const way = if (to_x) math.vec3(1, 0.01, 0.02) else math.vec3(0.02, 0.01, 1);
            if (stage.simulation.raycast(from, way, 300)) |hit| {
                try std.testing.expectApproxEqAbs(stage.map.heightAt(stage.scale, hit.point[0], hit.point[2]) orelse return error.TestUnexpectedResult, hit.point[1], 0.05);
            }
            if (stage.simulation.sphereCast(from, 0.3, way, 300, .{})) |hit| try expect(@abs(hit.point[0]) < 64.6 and @abs(hit.point[2]) < 64.6);
        };
    }
}

test "a map left open for a volume has no ground in the opening, but for a strip a quad wide that sinks from its edge" {
    var stage: Stage = undefined;
    const openings = [_]Opening{ .{ .column = 32, .row = 48, .quads = 16 }, .{ .column = 96, .row = 0, .quads = 32 } };
    try stage.initOpen(try hills(130), Scale.of(129, 20), &openings);
    defer stage.deinit();
    stage.step(1);
    var random = std.Random.DefaultPrng.init(8);
    var counts: [3]usize = @splat(0);
    for (0..6000) |_| {
        const column = random.random().float(f32) * 129;
        const row = random.random().float(f32) * 129;
        const x = column - 64.5;
        const z = row - 64.5;
        // How far inside an opening it is, in quads.
        var inside: f32 = -1000;
        for (openings) |opening| {
            const wide: f32 = @floatFromInt(opening.quads);
            const across = column - @as(f32, @floatFromInt(opening.column));
            const down = row - @as(f32, @floatFromInt(opening.row));
            inside = @max(inside, @min(@min(across, wide - across), @min(down, wide - down)));
        }
        const hit = stage.simulation.raycast(math.vec3(x, 500, z), math.vec3(0, -1, 0), 1000);
        if (inside > 1) {
            counts[0] += 1;
            try expect(hit == null);
            continue;
        }
        const lower = stage.at(x, z) - (hit orelse return error.TestUnexpectedResult).point[1];
        counts[if (inside < 0) 1 else 2] += 1;
        // An 8-bit sample of a block four metres high is good to 8 mm.
        const sunk: f32 = if (inside < 0) 0 else 0.02 * inside;
        try std.testing.expectApproxEqAbs(sunk, lower, 0.012);
    }
    for (counts) |count| try expect(count > 40);
}

test "a body dropped anywhere comes to rest on the ground, near its edges and corners included" {
    var stage: Stage = undefined;
    try stage.init(try hills(2047), Scale.of(2046, 120));
    defer stage.deinit();

    const spots = [_]f32{ -1020, -700.3, -512, -64, -0.2, 0, 0.2, 64, 333.7, 1020 };
    var balls: [spots.len * spots.len]u32 = undefined;
    for (spots, 0..) |z, down| for (spots, 0..) |x, across| {
        // High enough to arrive at 30 m/s: half a metre a step for a ball
        // whose radius is a tenth.
        balls[down * spots.len + across] = try stage.ball(.{ x, stage.at(x, z) + 46, z }, 0.1);
    };
    var lowest: f32 = 1000;
    for (0..60 * 6) |_| {
        stage.step(1);
        for (balls) |entity| {
            const now = stage.placeOf(entity);
            const below = stage.map.heightAt(stage.scale, now[0], now[2]) orelse continue;
            lowest = @min(lowest, now[1] - below);
        }
    }
    // Never a centre under the ground it rolled over.
    try expect(lowest > 0);
}

test "a bullet-fast body is stopped by the ground it would step over" {
    var stage: Stage = undefined;
    try stage.init(try level(1025, 32768), Scale.of(1024, 100));
    defer stage.deinit();
    // 300 m/s is five metres a step: without a sweep it lands below.
    var balls: [5]u32 = undefined;
    for (&balls, [_]f32{ -300, -0.05, 0, 0.05, 411.4 }) |*entity, x| entity.* = try stage.ball(.{ x, 53.3, x }, 0.05);
    stage.simulation.sync(&stage.world);
    for (balls) |entity| try expect(stage.simulation.setVelocity(entity, math.vec3(0, -300, 0)));
    stage.step(120);
    for (balls) |entity| try expect(stage.placeOf(entity)[1] > 49.9);
}

test "a character walks along a row of samples and across the map's middle without a bump" {
    var stage: Stage = undefined;
    try stage.init(try level(2047, 32768), Scale.of(2046, 100));
    defer stage.deinit();
    const top = stage.at(0, 0);
    const walker = try stage.world.createEntity();
    try stage.world.setComponent(walker, Transform, .{ .position = math.vec3(-4, top + 0.9, 0) });
    try stage.world.setComponent(walker, CharacterBody, .{});
    stage.step(30);
    const rest = stage.placeOf(walker)[1];
    try std.testing.expectApproxEqAbs(top + 0.9, rest, 0.05);
    var off: f32 = 0;
    for (0..150) |_| {
        _ = stage.simulation.move(walker, math.vec3(4, 0, 0));
        stage.step(1);
        off = @max(off, @abs(stage.placeOf(walker)[1] - rest));
        try expect(stage.simulation.isGrounded(walker).?);
    }
    errdefer std.debug.print("the character left its height by {d} m\n", .{off});
    // Not a millimetre, crossing a column of samples every metre.
    try expect(off < 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 6), stage.placeOf(walker)[0], 0.2);
}

test "a ball rolls over the map without a hop where it crosses the edge of a triangle" {
    var stage: Stage = undefined;
    try stage.init(try level(2047, 32768), Scale.of(2046, 100));
    defer stage.deinit();
    // Along a row of samples, the worst line: a vertex every metre. Without
    // Jolt's internal edge removal on the ground, a contact just past an edge
    // keeps its own slant, and this ball hopped 10 cm, as on any mesh.
    const top = stage.at(0, 0);
    const ball = try stage.ball(.{ -4, top + 0.5, 3 }, 0.5);
    stage.step(30);
    const rest = stage.placeOf(ball);
    try std.testing.expectApproxEqAbs(top + 0.5, rest[1], 0.02);
    try expect(stage.simulation.setVelocity(ball, math.vec3(6, 0, 0)));
    var hop: f32 = 0;
    for (0..150) |_| {
        stage.step(1);
        hop = @max(hop, @abs(stage.placeOf(ball)[1] - rest[1]));
    }
    errdefer std.debug.print("the ball hopped {d} m\n", .{hop});
    try expect(hop < 0.005);
    try expect(stage.placeOf(ball)[0] - rest[0] > 8);
}

test "the ground is placed, turned and stretched with its entity, replaced, removed and reset" {
    var stage: Stage = undefined;
    try stage.init(try hills(130), Scale.of(258, 40));
    defer stage.deinit();
    const wide = try stage.simulation.buildHeightField(&stage.map, stage.scale, .{ 2, 0.5, 3 });
    defer wide.destroy();
    // A quarter turn about Y sends the map's +X to -Z.
    const half = @sqrt(0.5);
    try stage.simulation.setHeightField(ground, wide, .{ 100, -20, 7 }, .{ 0, half, 0, half });
    try expectEqual(@as(usize, 1), stage.simulation.heightFieldCount());
    try expectEqual(@as(usize, 1), stage.simulation.staticMeshCount());
    stage.step(1);
    const hit = stage.simulation.raycast(math.vec3(100 + 30 * 3, 200, 7 - 50 * 2), math.vec3(0, -1, 0), 500) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(stage.at(50, 30) * 0.5 - 20, hit.point[1], 0.03);

    stage.simulation.removeHeightField(ground);
    stage.simulation.removeHeightField(ground);
    try expectEqual(@as(usize, 0), stage.simulation.heightFieldCount());
    try expectEqual(@as(usize, 0), stage.simulation.staticMeshCount());

    // The shapes outlive a reset: the same ones are ground again.
    try stage.simulation.setHeightField(ground, stage.field, .{ 0, 0, 0 }, still);
    stage.simulation.reset();
    try expectEqual(@as(usize, 0), stage.simulation.heightFieldCount());
    try stage.simulation.setHeightField(ground, stage.field, .{ 0, 0, 0 }, still);
    stage.step(1);
    try expect(stage.simulation.raycast(math.vec3(0, 200, 0), math.vec3(0, -1, 0), 500) != null);
}

test "Jolt is given the smallest square of a power of two of blocks that holds the map" {
    const cases = [_][3]u32{ .{ 2, 8, 4 }, .{ 64, 64, 4 }, .{ 130, 160, 5 }, .{ 1025, 1280, 5 }, .{ 2049, 2560, 5 }, .{ 4097, 5120, 5 }, .{ 8193, 10240, 5 }, .{ 12799, 14336, 7 }, .{ 16385, 20480, 5 } };
    for (cases) |case| {
        const square = jolt_height_field.squareOf(case[0]);
        try expectEqual(case[1], square.side);
        try expectEqual(case[2], square.block);
    }
    // Every side a map may have: a power of two of blocks, at least two, and
    // few enough for Jolt (16,384 a side, a sub-shape ID in 32 bits).
    for (2..height_map.max_places + 1) |side| {
        const square = jolt_height_field.squareOf(@intCast(side));
        const blocks = square.side / square.block;
        try expect(square.side >= side and square.side % square.block == 0);
        try expect(std.math.isPowerOfTwo(blocks) and blocks >= 2 and blocks <= 1 << 14);
        try expect(2 * (32 - @clz(square.side - 1)) + 1 <= 32);
    }
}

test "the smallest maps are ground and the 2D engine declines" {
    for ([_]u32{ 2, 3, 5, 9, 65 }) |side| {
        var stage: Stage = undefined;
        try stage.init(try level(side, 65535), Scale.of(10, 2));
        defer stage.deinit();
        stage.step(1);
        for ([_]f32{ -4.9, 0, 4.9 }) |x| {
            const hit = stage.simulation.raycast(math.vec3(x, 5, -x), math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
            try std.testing.expectApproxEqAbs(@as(f32, 2), hit.point[1], 0.001);
        }
        try expect(stage.simulation.raycast(math.vec3(5.2, 5, 0), math.vec3(0, -1, 0), 20) == null);
    }

    const flat = try PhysicsWorld.createWith(allocator, .two_d);
    defer flat.destroy();
    var map = try level(3, 0);
    defer map.deinit();
    try std.testing.expectError(error.NotSupported, flat.buildHeightField(&map, Scale.of(1, 1), .{ 1, 1, 1 }));
    flat.removeHeightField(1);
    try expectEqual(@as(usize, 0), flat.heightFieldCount());
}
