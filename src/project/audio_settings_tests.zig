const std = @import("std");
const manifest = @import("manifest.zig");

test "project audio settings validate names gains capacity and preserve high gains" {
    const allocator = std.testing.allocator;
    const parsed = try manifest.parse(allocator, "{\"name\":\"Audio\",\"audio\":{\"buses\":{\"master\":0.5,\"music\":2.5,\"ambience\":0.25}}}");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?f32, 2.5), parsed.value.audio.?.buses.map.get("music"));
    for ([_][]const u8{
        "{\"name\":\"Audio\",\"audio\":{\"buses\":{\"master\":-1}}}",
        "{\"name\":\"Audio\",\"audio\":{\"buses\":{\"music\":1e100}}}",
        "{\"name\":\"Audio\",\"audio\":{\"buses\":{\" x \":1}}}",
        "{\"name\":\"Audio\",\"audio\":{\"buses\":{\"abcdefghijklmnop\":1}}}",
        "{\"name\":\"Audio\",\"audio\":{\"buses\":{\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1}}}",
    }) |bad| try std.testing.expectError(error.InvalidAudioSettings, manifest.parse(allocator, bad));
}
