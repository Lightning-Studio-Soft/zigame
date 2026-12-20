//! `nearest_name.zig`: which name a misspelt one is taken for.
const std = @import("std");
const Nearest = @import("nearest_name.zig").Nearest;

fn nearest(wanted: []const u8, names: []const []const u8) ?[]const u8 {
    var found = Nearest.init(wanted);
    for (names) |name| found.consider(name);
    return found.best;
}

fn expectNearest(expected: []const u8, wanted: []const u8, names: []const []const u8) !void {
    try std.testing.expectEqualStrings(expected, nearest(wanted, names) orelse return error.NothingNear);
}

test "nearest name: another case, then a name that holds it, then a typo" {
    try expectNearest("Spine", "spine", &.{ "Spine1", "Spine" });
    try expectNearest("mixamorig:Spine", "Spine", &.{ "Spike", "mixamorig:Spine1", "mixamorig:Spine" });
    try expectNearest("hand.L", "Hand", &.{ "foot.L", "hand.L", "hand.R" });
    try expectNearest("Spine", "Spnie", &.{ "Hips", "Spine", "Head" });
    try expectNearest("Slash", "Slahs", &.{ "Stand", "Walk", "Slash" });
    try expectNearest("upper_arm.R", "upper_arm_R", &.{ "upper_arm.L", "upper_arm.R" });
}

test "nearest name: nothing close is no guess" {
    try std.testing.expectEqual(@as(?[]const u8, null), nearest("Tail", &.{ "Hips", "Spine", "Head" }));
    try std.testing.expectEqual(@as(?[]const u8, null), nearest("", &.{"Hips"}));
    const filler: [100]u8 = @splat('x');
    try std.testing.expectEqual(@as(?[]const u8, null), nearest("Hips", &.{ "", &filler }));
    // Longer than the distance is measured over, and still found when it holds the name.
    const long = filler ++ "Hips".*;
    try expectNearest(&long, "Hips", &.{&long});
}
