//! `Terrain` and `Water` without a device: defaults, descriptors, and the
//! wave maths the renderer displaces the water grid with.
const std = @import("std");
const terrain_mod = @import("terrain.zig");
const water_mod = @import("water.zig");

test "Terrain defaults: 64 m of ground at 64 vertices a side, 8 m tall, the ground preset" {
    var terrain = terrain_mod.Terrain{};
    try std.testing.expectEqual(@as(f32, 64), terrain.size);
    try std.testing.expectEqual(@as(u32, 64), terrain.resolution);
    try std.testing.expectEqual(@as(f32, 8), terrain.height);
    try std.testing.expectEqualStrings("ground", terrain.getMaterial());
    terrain.setMaterial("#336633");
    try std.testing.expectEqualStrings("#336633", terrain.getMaterial());
    try std.testing.expectEqual(@as(usize, 10), terrain_mod.fields.len);
}

test "a Terrain's height map is empty by default, left out of a file then, and kept whole up to 127 bytes" {
    var terrain = terrain_mod.Terrain{};
    try std.testing.expectEqualStrings("", terrain.getHeightmap());
    const field = terrain_mod.fields[terrain_mod.fields.len - 1];
    try std.testing.expectEqualStrings("heightmap", field.name);
    try std.testing.expect(field.omit_default);
    // It is ground a body stands on, never only a look.
    try std.testing.expect(!field.presentation);
    terrain.setHeightmap("land/tile_{x}_{y}.r16");
    try std.testing.expectEqualStrings("land/tile_{x}_{y}.r16", terrain.getHeightmap());
    terrain.setHeightmap(&@as([200]u8, @splat('p')));
    try std.testing.expectEqual(@as(usize, 127), terrain.getHeightmap().len);
}

test "ReflectionProbe defaults: a 10 m box, full strength, 128-pixel faces, captured on change" {
    const probe_mod = @import("reflection_probe.zig");
    const probe = probe_mod.ReflectionProbe{};
    try std.testing.expectEqual(@as(f32, 10), probe.size[0]);
    try std.testing.expectEqual(@as(f32, 1), probe.intensity);
    try std.testing.expectEqual(@as(u32, 128), probe.resolution);
    try std.testing.expect(!probe.realtime);
    try std.testing.expectEqual(@as(usize, 4), probe_mod.fields.len);
}

test "Occluder defaults to enabled and describes one field" {
    const occluder_mod = @import("occluder.zig");
    try std.testing.expect((occluder_mod.Occluder{}).enabled);
    try std.testing.expectEqual(@as(usize, 1), occluder_mod.fields.len);
}

test "Water defaults: the flat water of 1.0, and what it is made of beyond that is left out of a file and of the state" {
    const water = water_mod.Water{};
    try std.testing.expectEqual(@as(u32, 64), water.resolution);
    try std.testing.expect(water.color[3] < 1);
    try std.testing.expect(!water.isDeep());
    try std.testing.expect(!(water_mod.Water{ .clarity = std.math.nan(f32) }).isDeep());
    try std.testing.expect((water_mod.Water{ .clarity = 0.5 }).isDeep());
    try std.testing.expectEqual(@as(usize, 24), water_mod.fields.len);
    for (water_mod.fields[8..]) |field| {
        errdefer std.debug.print("{s}\n", .{field.name});
        // How high it stands and where it flows is play: a boat goes by it.
        const plays = for ([_][]const u8{ "depth", "tide", "tide_time", "current" }) |name| {
            if (std.mem.eql(u8, name, field.name)) break true;
        } else false;
        try std.testing.expect(field.omit_default and field.presentation != plays);
    }
}

test "the waves stay within wave_height from trough to crest, and still water is flat" {
    var water = water_mod.Water{ .wave_height = 0.6, .wave_length = 4 };
    const waves = water_mod.waves(.steady, &water);
    var lowest: f32 = std.math.inf(f32);
    var highest: f32 = -std.math.inf(f32);
    for (0..50) |step_x| {
        for (0..50) |step_z| {
            const sample = water_mod.surfaceAt(.steady, &waves, @as(f32, @floatFromInt(step_x)) * 0.37, @as(f32, @floatFromInt(step_z)) * 0.41, 3.2);
            lowest = @min(lowest, sample.height);
            highest = @max(highest, sample.height);
            const length = @sqrt(sample.normal[0] * sample.normal[0] + sample.normal[1] * sample.normal[1] + sample.normal[2] * sample.normal[2]);
            try std.testing.expectApproxEqAbs(@as(f32, 1), length, 1e-5);
            try std.testing.expect(sample.normal[1] > 0);
        }
    }
    try std.testing.expect(highest - lowest <= 0.6 + 1e-4);
    // Rough enough to see: the grid found most of the range.
    try std.testing.expect(highest - lowest > 0.3);

    water.wave_height = 0;
    const still = water_mod.waves(.steady, &water);
    const flat = water_mod.surfaceAt(.steady, &still, 1.3, -2.1, 7);
    try std.testing.expectEqual(@as(f32, 0), flat.height);
    try std.testing.expectEqual(@as(f32, 1), flat.normal[1]);
}

test "the waves travel: the same point rises and falls with time, and the same time gives the same water" {
    const water = water_mod.Water{};
    const waves = water_mod.waves(.steady, &water);
    const early = water_mod.surfaceAt(.steady, &waves, 2, 3, 0);
    const later = water_mod.surfaceAt(.steady, &waves, 2, 3, 0.7);
    try std.testing.expect(early.height != later.height);
    const again = water_mod.surfaceAt(.steady, &waves, 2, 3, 0.7);
    try std.testing.expectEqual(later.height, again.height);
    // A slope's normal leans against it: the surface's derivative, checked
    // against a finite difference.
    const step: f32 = 0.001;
    const ahead = water_mod.surfaceAt(.steady, &waves, 2 + step, 3, 0.7);
    const slope = (ahead.height - later.height) / step;
    try std.testing.expectApproxEqAbs(-slope, later.normal[0] / later.normal[1], 0.01);
}
