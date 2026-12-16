//! Tests for the CrowdWaves component (struct + descriptors; the schedule is
//! ticked by `crowd/system.zig` and tested there).
const std = @import("std");
const components = @import("mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

test "CrowdWaves defaults" {
    const waves = components.CrowdWaves{};
    try std.testing.expectEqual(sparse_set.null_entity, waves.crowd);
    try std.testing.expect(waves.enabled);
    try std.testing.expectEqual(@as(u32, 200), waves.count);
    try std.testing.expectEqual(@as(f32, 30), waves.interval);
    try std.testing.expectEqual(@as(f32, 5), waves.next_in);
    try std.testing.expectEqual(@as(u32, 0), waves.wave);
    try std.testing.expect(!waves.finished());
}

test "a wave's size grows by growth per wave sent, and a finite schedule finishes" {
    var waves = components.CrowdWaves{ .count = 100, .growth = 50, .waves = 3 };
    try std.testing.expectEqual(@as(u32, 100), waves.nextSize());
    waves.wave = 2;
    try std.testing.expectEqual(@as(u32, 200), waves.nextSize());
    try std.testing.expect(!waves.finished());
    waves.wave = 3;
    try std.testing.expect(waves.finished());
    // Saturates rather than wrapping.
    waves.growth = 1_000_000;
    waves.wave = 4_000;
    try std.testing.expectEqual(components.crowd_waves_mod.max_wave, waves.nextSize());
}

test "crowd_waves_meta describes every field" {
    try std.testing.expectEqualStrings("CrowdWaves", components.crowd_waves_meta.name);
    try std.testing.expectEqualStrings("Effects", components.crowd_waves_meta.category);
    try std.testing.expectEqual(@as(usize, 9), components.crowd_waves_meta.fields.len);
    // Registered after the Crowd it feeds.
    var crowd_at: ?usize = null;
    var waves_at: ?usize = null;
    for (components.builtin_metas, 0..) |meta, index| {
        if (std.mem.eql(u8, meta.name, "Crowd")) crowd_at = index;
        if (std.mem.eql(u8, meta.name, "CrowdWaves")) waves_at = index;
    }
    try std.testing.expect(waves_at.? > crowd_at.?);
}
