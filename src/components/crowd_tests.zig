//! Tests for the Crowd component (struct + descriptors only — the simulation
//! lives in `crowd/`, tested there).
const std = @import("std");
const components = @import("mod.zig");

test "Crowd defaults" {
    const crowd = components.Crowd{};
    try std.testing.expectEqual(@as(u32, 10_000), crowd.capacity);
    try std.testing.expectEqual(@as(u32, 0), crowd.spawn_at_start);
    try std.testing.expectEqual(@as(f32, 100), crowd.region_size);
    try std.testing.expectEqual(@as(f32, 30), crowd.tick_rate);
    try std.testing.expectEqual(@as(f32, 3), crowd.climb_height);
    try std.testing.expectEqualStrings("", crowd.getTargetTag());
    try std.testing.expectEqualStrings("", crowd.getAvoidLayers());
    try std.testing.expectEqualStrings("cube", crowd.getMesh());
    try std.testing.expectEqualStrings("orange", crowd.getMaterial());
    try std.testing.expectEqual(@as(f32, 0), crowd.attack_damage);
    try std.testing.expectEqualStrings("", crowd.getAttackTags());
    // A unit wears Material until someone asks for the model's own look.
    try std.testing.expectEqual(components.Crowd.Look.material, crowd.look);
    // No mid-distance level, no attack or climb clip until they are named.
    try std.testing.expectEqualStrings("", crowd.getLodModel());
    try std.testing.expectEqual(@as(f32, 0), crowd.lod_distance);
    try std.testing.expectEqualStrings("", crowd.getAttackClip());
    try std.testing.expectEqualStrings("", crowd.getClimbClip());
}

test "the draw-only clip and level fields come after every older Crowd field, in this order" {
    const fields = components.crowd_meta.fields;
    const names = [_][]const u8{ "lod_model", "lod_distance", "attack_clip", "climb_clip" };
    var look_at: usize = fields.len;
    for (fields, 0..) |descriptor, index| {
        if (std.mem.eql(u8, descriptor.name, "look")) look_at = index;
    }
    for (names, 0..) |name, offset| {
        try std.testing.expect(look_at + 1 + offset < fields.len);
        try std.testing.expectEqualStrings(name, fields[look_at + 1 + offset].name);
    }
}

test "Crowd set/get strings truncate at the buffer" {
    var crowd = components.Crowd{};
    crowd.setTargetTag("base");
    try std.testing.expectEqualStrings("base", crowd.getTargetTag());
    const long_name: [80]u8 = @splat('x');
    crowd.setTargetTag(&long_name);
    try std.testing.expectEqual(@as(u8, 31), crowd.target_tag_len);
    crowd.setAvoidLayers("walls, towers");
    try std.testing.expectEqualStrings("walls, towers", crowd.getAvoidLayers());
    crowd.setAvoidLayers(&long_name);
    try std.testing.expectEqual(@as(u8, 63), crowd.avoid_layers_len);
}

test "crowd_meta describes every field" {
    try std.testing.expectEqualStrings("Crowd", components.crowd_meta.name);
    try std.testing.expectEqualStrings("Effects", components.crowd_meta.category);
    try std.testing.expectEqual(@as(usize, 33), components.crowd_meta.fields.len);
}

test "the draw-only Crowd fields are marked presentation, and only they" {
    const draw_only = [_][]const u8{ "followers", "impostor_distance", "model", "walk_clip", "idle_clip", "look", "lod_model", "lod_distance", "attack_clip", "climb_clip" };
    for (components.crowd_meta.fields) |descriptor| {
        var listed = false;
        for (draw_only) |name| listed = listed or std.mem.eql(u8, name, descriptor.name);
        try std.testing.expectEqual(listed, descriptor.presentation);
    }
}
