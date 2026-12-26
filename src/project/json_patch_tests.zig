const std = @import("std");
const json_patch = @import("json_patch.zig");

const allocator = std.testing.allocator;

test "a settings patch keeps the spelling of every number it does not change" {
    const document =
        \\{
        \\  "gravity": [0, -9.810, 9.80665012],
        \\  "audio": { "buses": { "music": 0.80, "sfx": 1e0 } },
        \\  "seed": 12345678901234567890123,
        \\  "ids": [16777217, 2.50, 3]
        \\}
    ;
    const Case = struct { patch: []const u8, has: []const []const u8 };
    for ([_]Case{
        // An array is sent whole: here only its first number is another.
        .{ .patch = "{\"gravity\":[1.6,-9.81,9.80665]}", .has = &.{ " 1.6,", "-9.810,", "9.80665012", "0.80,", "1e0", "12345678901234567890123", "2.50" } },
        .{ .patch = "{\"gravity\":[0,-9.8100004196167,2]}", .has = &.{ " 0,", "-9.810,", " 2\n", "0.80" } },
        .{ .patch = "{\"audio\":{\"buses\":{\"sfx\":0.6}}}", .has = &.{ "\"music\": 0.80", "\"sfx\": 0.6\n", "-9.810" } },
        // Whole ones differ by one; of another length it is another array.
        .{ .patch = "{\"ids\":[16777216,2.5,3]}", .has = &.{ "16777216,", "2.50," } },
        .{ .patch = "{\"ids\":[16777217,2.5]}", .has = &.{ "16777217,", " 2.5\n" } },
    }) |case| {
        const merged = try json_patch.mergeBytes(allocator, document, case.patch);
        defer allocator.free(merged);
        errdefer std.debug.print("{s} over it is\n{s}\n", .{ case.patch, merged });
        for (case.has) |words| try std.testing.expect(std.mem.indexOf(u8, merged, words) != null);
    }
}
