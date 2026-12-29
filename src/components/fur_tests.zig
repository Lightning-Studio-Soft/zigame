const std = @import("std");
const fur = @import("fur.zig");

test "Fur defaults to visible unmapped hair and can be cut to nothing or disabled" {
    var coat: fur.Fur = .{};
    try std.testing.expect(coat.active() and coat.layers == 32);
    try std.testing.expect(coat.shapeMap().len == 0 and coat.colorMap().len == 0 and coat.stateMap().len == 0 and coat.regionMap().len == 0);
    try std.testing.expectEqual(19, fur.fields.len);
    for (fur.fields) |field| try std.testing.expect(field.presentation);
    coat.enabled = false;
    try std.testing.expect(!coat.active());
    coat.enabled = true;
    coat.length = 0;
    try std.testing.expect(!coat.active());
}

test "Fur sampling follows length and screen size continuously within the authored limit" {
    var coat = fur.Fur{ .quality = .medium, .length = 0.08, .layers = 60 };
    try std.testing.expectEqual(24, coat.sampling(0, true).layers);
    try std.testing.expectEqual(12, coat.sampling(0.08 / 32.0, true).layers);
    try std.testing.expectEqual(6, coat.sampling(1, true).layers);
    const between = coat.sampling(0.08 / 34.0, true);
    try std.testing.expect(between.budget > 12 and between.budget < 13);
    try std.testing.expectEqual(13, between.layers);
    coat.length = 0.02;
    try std.testing.expectEqual(12, coat.sampling(0, true).layers);
    coat.length = 0.005;
    try std.testing.expectEqual(9, coat.sampling(0, true).layers);
    coat.layers = 8;
    try std.testing.expectEqual(6, coat.sampling(0, true).layers);
}

test "Fur quality selects shadow depth samples and auto follows the adapter" {
    var coat = fur.Fur{ .length = 0.1, .layers = 60, .quality = .auto };
    const low = coat.sampling(0, false);
    const medium = coat.sampling(0, true);
    try std.testing.expectEqual(12, low.layers);
    try std.testing.expectEqual(1, low.shadows);
    try std.testing.expectEqual(24, medium.layers);
    try std.testing.expectEqual(2, medium.shadows);
    coat.quality = .medium;
    try std.testing.expectEqualDeep(medium, coat.sampling(0, false));
    coat.quality = .low;
    try std.testing.expectEqualDeep(low, coat.sampling(0, true));
    coat.quality = .high;
    try std.testing.expectEqual(32, coat.sampling(0, true).layers);
    coat.quality = .full;
    const full = coat.sampling(1, false);
    try std.testing.expectEqual(60, full.layers);
    try std.testing.expectEqual(6, full.shadows);
    try std.testing.expectEqual(0, full.budget);
}
