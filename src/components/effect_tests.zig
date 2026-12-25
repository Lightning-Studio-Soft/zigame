//! `Effect` without a world: its defaults, its settings and what a scene file
//! keeps of it.
const std = @import("std");
const effect_mod = @import("effect.zig");
const testing = std.testing;

test "effects: an Effect plays from the start at the file's own look" {
    const effect: effect_mod.Effect = .{};
    try testing.expectEqualStrings("", effect.getEffect());
    try testing.expect(effect.playing);
    try testing.expectEqual(@as(f32, 1), effect.size);
    // Alpha 0: the file's own colour.
    try testing.expectEqual(@as(f32, 0), effect.color[3]);
    try testing.expectEqual(@as(usize, 0), effect.settingList().len);
}

test "effects: an Effect stands with the particles in the list of components, where one is looked for" {
    try testing.expectEqualStrings("Effects", effect_mod.meta.category);
}

test "effects: a setting has one row, and there are eight" {
    var effect: effect_mod.Effect = .{};
    effect.settingRow("density").?.value = 2;
    effect.settingRow("density").?.value = 3;
    try testing.expectEqual(@as(usize, 1), effect.settingList().len);
    try testing.expectEqual(@as(f32, 3), effect.settingList()[0].value);
    for (0..7) |index| {
        var buffer: [8]u8 = undefined;
        try testing.expect(effect.settingRow(try std.fmt.bufPrint(&buffer, "s{d}", .{index})) != null);
    }
    try testing.expect(effect.settingRow("one more") == null);
    effect.playing = false;
    effect.age = 3;
    effect.restart();
    try testing.expect(effect.playing and effect.age == 0);
}

test "effects: a name too long for its place is cut, never past it" {
    var effect: effect_mod.Effect = .{};
    const long: [200]u8 = @splat('x');
    effect.setEffect(&long);
    try testing.expectEqual(@as(usize, effect_mod.name_capacity - 1), effect.getEffect().len);
    effect.setEffect("fire");
    try testing.expectEqualStrings("fire", effect.getEffect());
    try testing.expectEqual(@as(u8, 0), effect.effect[4]);
}
