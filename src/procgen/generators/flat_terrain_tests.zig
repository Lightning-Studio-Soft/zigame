const std = @import("std");
const expect = std.testing.expect;
const sdf = @import("flat_terrain.zig");

test "generateSdf produces valid volume" {
    const allocator = std.testing.allocator;
    var volume = try sdf.generateSdf(allocator, .{ .resolution = 8 });
    defer volume.deinit();

    try expect(volume.resolution == 8);
    try expect(volume.distances.len == 8 * 8 * 8);
    try expect(volume.cell_size > 0.0);
}

test "SDF has both positive and negative values" {
    const allocator = std.testing.allocator;
    var volume = try sdf.generateSdf(allocator, .{ .resolution = 16, .base_height = 0.5 });
    defer volume.deinit();

    var has_positive = false;
    var has_negative = false;
    for (volume.distances) |d| {
        if (d > 0.0) has_positive = true;
        if (d < 0.0) has_negative = true;
    }
    try expect(has_positive);
    try expect(has_negative);
}

test "generateSphereSdf has correct sign at center and boundary" {
    const allocator = std.testing.allocator;
    var volume = try sdf.generateSphereSdf(allocator, 16, 4.0);
    defer volume.deinit();

    // Center should be negative (inside sphere)
    const center = volume.getUnchecked(8, 8, 8);
    try expect(center < 0.0);

    // Corner should be positive (outside sphere)
    const corner = volume.getUnchecked(0, 0, 0);
    try expect(corner > 0.0);
}

test "SdfVolume.get bounds checking" {
    const allocator = std.testing.allocator;
    var volume = try sdf.generateSphereSdf(allocator, 8, 2.0);
    defer volume.deinit();

    // In-bounds should return a value
    try expect(volume.get(0, 0, 0) != null);
    try expect(volume.get(7, 7, 7) != null);
    // Out-of-bounds should return null
    try expect(volume.get(8, 0, 0) == null);
    try expect(volume.get(0, 8, 0) == null);
}
