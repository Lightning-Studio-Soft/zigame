//! The density field over the graph: a planet and a volume, edits, biomes,
//! and the shell the LOD walk prunes with (docs/PROCGEN.md).
const std = @import("std");
const graph_mod = @import("graph.zig");
const field_mod = @import("field.zig");

const Graph = graph_mod.Graph;
const Field = field_mod.Field;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Hills and nothing else: no caves, so "below the surface" is rock for sure.
const plain_json =
    \\{"surface": "hills", "nodes": [{"name": "hills", "kind": "fbm", "frequency": 0.02, "octaves": 4}]}
;

test "a planet is rock inside, air far out and zero on its surface point" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const field = Field.init(&graph, .{ .kind = .planet, .radius = 100, .max_height = 10, .seed = 3 });
    try expect(field.base(.{ 0, 0, 0 }) < 0);
    try expect(field.base(.{ 0, 50, 0 }) < 0);
    try expect(field.base(.{ 0, 300, 0 }) > 0);
    try expect(field.base(.{ 130, 0, 0 }) > 0);
    var checked: u32 = 0;
    for (0..24) |step| {
        const angle = @as(f32, @floatFromInt(step)) * 0.26;
        // A ring of directions, without a platform sine: two axes mixed.
        const dir = [3]f32{ 1 - angle * 0.1, angle * 0.3 - 1, 0.5 };
        const point = field.surfacePoint(dir);
        const radius = @sqrt(point[0] * point[0] + point[1] * point[1] + point[2] * point[2]);
        try expect(radius >= 90 and radius <= 110);
        try expect(@abs(field.base(point)) < 0.05);
        checked += 1;
    }
    try expectEqual(@as(u32, 24), checked);
}

test "a volume is solid below its ground, air above it and air outside its box" {
    var graph = try Graph.parse(allocator, plain_json);
    defer graph.deinit();
    const field = Field.init(&graph, .{ .kind = .volume, .size = .{ 64, 32, 64 }, .max_height = 4, .seed = 5 });
    const ground = field.surfacePoint(.{ 3, 0, -7 });
    try expect(@abs(ground[1]) <= 4);
    try expect(@abs(field.base(ground)) < 0.05);
    try expect(field.base(.{ 3, ground[1] - 3, -7 }) < 0);
    try expect(field.base(.{ 3, ground[1] + 3, -7 }) > 0);
    // Outside the box on every side: air.
    try expect(field.base(.{ 40, -5, 0 }) > 0);
    try expect(field.base(.{ 0, -20, 0 }) > 0);
    try expect(field.base(.{ 0, -5, -40 }) > 0);
}

test "a dig makes air, a fill makes rock, a smooth stays between its neighbours" {
    var graph = try Graph.parse(allocator, plain_json);
    defer graph.deinit();
    const field = Field.init(&graph, .{ .kind = .planet, .radius = 100, .max_height = 10, .seed = 3 });
    const surface = field.surfacePoint(.{ 0, 1, 0 });
    const below = [3]f32{ surface[0], surface[1] - 1, surface[2] };
    const above = [3]f32{ surface[0], surface[1] + 1, surface[2] };
    try expect(field.density(below, &.{}, 1) < 0);
    try expect(field.density(above, &.{}, 1) > 0);

    const dig = [_]field_mod.Edit{.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 2 }};
    try expect(field.density(below, &dig, 1) > 0);
    // Outside the sphere the sign is what it was.
    try expect(field.density(.{ surface[0], surface[1] - 5, surface[2] }, &dig, 1) < 0);

    const fill = [_]field_mod.Edit{.{ .op = .fill, .shape = .box, .center = above, .half_extents = .{ 2, 2, 2 } }};
    try expect(field.density(above, &fill, 1) < 0);

    const smooth = [_]field_mod.Edit{ dig[0], .{ .op = .smooth, .shape = .sphere, .center = surface, .radius = 3 } };
    const smoothed = field.density(surface, &smooth, 0.5);
    var lowest: f32 = std.math.inf(f32);
    var highest: f32 = -std.math.inf(f32);
    const offsets = [7][3]f32{ .{ 0, 0, 0 }, .{ 0.5, 0, 0 }, .{ -0.5, 0, 0 }, .{ 0, 0.5, 0 }, .{ 0, -0.5, 0 }, .{ 0, 0, 0.5 }, .{ 0, 0, -0.5 } };
    for (offsets) |offset| {
        const value = field.density(.{ surface[0] + offset[0], surface[1] + offset[1], surface[2] + offset[2] }, &dig, 0.5);
        lowest = @min(lowest, value);
        highest = @max(highest, value);
    }
    try expect(smoothed >= lowest - 1e-5 and smoothed <= highest + 1e-5);
}

test "biome ids stay within the graph's materials, and the sea floor is biome 4" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const field = Field.init(&graph, .{ .kind = .planet, .radius = 200, .max_height = 20, .seed = 11 });
    var seen: [16]bool = @splat(false);
    for (0..200) |step| {
        const angle = @as(f32, @floatFromInt(step)) * 0.031;
        const dir = [3]f32{ angle - 3, 1 - angle * 0.5, 2 - angle * 0.7 };
        const biome = field.biomeAt(field.surfacePoint(dir));
        try expect(biome < graph.material_count);
        seen[biome] = true;
        const frame = field.frameAt(dir);
        if (field.heightAt(frame) < -0.15 * 20) try expectEqual(@as(u8, 4), biome);
    }
    var distinct: u32 = 0;
    for (seen) |flag| {
        if (flag) distinct += 1;
    }
    try expect(distinct >= 2);
}

test "the shell says which boxes can hold a surface" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const planet = Field.init(&graph, .{ .kind = .planet, .radius = 100, .max_height = 10, .seed = 3 });
    const where = planet.shell();
    try expectEqual(@as(f32, 60), where.inner);
    try expectEqual(@as(f32, 110), where.outer);
    try expect(!planet.boxMayHaveSurface(.{ -10, -10, -10 }, .{ 10, 10, 10 }));
    try expect(!planet.boxMayHaveSurface(.{ 200, 200, 200 }, .{ 300, 300, 300 }));
    try expect(planet.boxMayHaveSurface(.{ 90, -5, -5 }, .{ 120, 5, 5 }));
    try expect(planet.boxMayHaveSurface(.{ -120, -120, -120 }, .{ 120, 120, 120 }));
    try expect(planet.rootHalf() > where.outer);

    const volume = Field.init(&graph, .{ .kind = .volume, .size = .{ 64, 32, 64 }, .max_height = 4, .seed = 5 });
    try expect(volume.boxMayHaveSurface(.{ -8, -8, -8 }, .{ 8, 8, 8 }));
    try expect(!volume.boxMayHaveSurface(.{ -8, 8, -8 }, .{ 8, 14, 8 }));
    try expect(!volume.boxMayHaveSurface(.{ 40, -8, -8 }, .{ 48, 8, 8 }));
    try expect(volume.boxMayHaveSurface(.{ 24, -8, -8 }, .{ 40, 8, 8 }));
    try expect(volume.boxMayHaveSurface(.{ -8, -16, -8 }, .{ 8, -12, 8 }));
}

test "a spec clamps its numbers and digests by seed" {
    const wild = field_mod.Spec{ .resolution = 1000, .detail = 20, .lod_distance = 0 };
    const sane = wild.clamped();
    try expectEqual(@as(u32, 32), sane.resolution);
    try expectEqual(field_mod.max_detail, sane.detail);
    try expectEqual(@as(f32, 0.5), sane.lod_distance);
    var other = sane;
    other.seed = 2;
    try expect(sane.digest() != other.digest());
    try expectEqual(sane.digest(), sane.clamped().digest());
}

test "a column of samples that shares its height is, sample by sample, the density asked for on its own" {
    var graph = try Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const edits = [_]@import("edits.zig").Edit{
        .{ .op = .dig, .center = .{ 6, 2, -3 }, .radius = 5 },
        .{ .op = .fill, .shape = .box, .center = .{ -8, 4, 5 }, .half_extents = .{ 3, 2, 4 } },
        .{ .op = .smooth, .center = .{ 6, 3, -3 }, .radius = 6 },
    };
    for ([_]field_mod.Spec{
        .{ .kind = .volume, .size = .{ 80, 60, 80 }, .seed = 4, .max_height = 9 },
        .{ .kind = .planet, .radius = 60, .seed = 4, .max_height = 9 },
    }) |spec| {
        const field = Field.init(&graph, spec);
        const lift: f32 = if (spec.kind == .planet) 60 else 0;
        for ([_][]const @import("edits.zig").Edit{ &.{}, &edits }) |log| {
            for (0..7) |across| {
                for (0..7) |deep| {
                    const x = @as(f32, @floatFromInt(across)) * 4.3 - 13;
                    const z = @as(f32, @floatFromInt(deep)) * 4.1 - 12;
                    var column: f32 = std.math.nan(f32);
                    for (0..40) |up| {
                        const point = [3]f32{ x, lift + 24 - @as(f32, @floatFromInt(up)) * 1.25, z };
                        const alone = field.density(point, log, 0.5);
                        const shared = field.densityOver(point, log, .of(0.5), &column);
                        try expectEqual(@as(u32, @bitCast(alone)), @as(u32, @bitCast(shared)));
                    }
                }
            }
        }
    }
}
