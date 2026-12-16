//! The WAVE a made sound is written as: a header any player reads, samples
//! rounded once and clamped, and the same bytes for the same samples.
const std = @import("std");
const wave_file = @import("wave_file.zig");

const testing = std.testing;

test "a stereo file has the header a player expects and its samples rounded" {
    const allocator = testing.allocator;
    const samples = [_]f32{ 0, 1, -1, 0.5, 2, -3, 0.25, -0.00001 };
    const bytes = try wave_file.encode(allocator, 2, 44_100, &samples);
    defer allocator.free(bytes);
    try testing.expectEqual(@as(usize, 44 + samples.len * 2), bytes.len);
    try testing.expectEqualStrings("RIFF", bytes[0..4]);
    try testing.expectEqualStrings("WAVE", bytes[8..12]);
    try testing.expectEqual(@as(u32, @intCast(bytes.len - 8)), std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[20..22], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[22..24], .little));
    try testing.expectEqual(@as(u32, 44_100), std.mem.readInt(u32, bytes[24..28], .little));
    try testing.expectEqual(@as(u32, 44_100 * 4), std.mem.readInt(u32, bytes[28..32], .little));
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, bytes[32..34], .little));
    try testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, bytes[34..36], .little));
    try testing.expectEqualStrings("data", bytes[36..40]);
    const expected = [_]i16{ 0, 32767, -32767, 16384, 32767, -32767, 8192, 0 };
    for (expected, 0..) |value, index| {
        try testing.expectEqual(value, std.mem.readInt(i16, bytes[44 + index * 2 ..][0..2], .little));
    }
}

test "the same samples make the same bytes" {
    const allocator = testing.allocator;
    var samples: [512]f32 = undefined;
    for (&samples, 0..) |*sample, index| sample.* = @as(f32, @floatFromInt(index)) / 512.0 - 0.5;
    const first = try wave_file.encode(allocator, 1, 44_100, &samples);
    defer allocator.free(first);
    const again = try wave_file.encode(allocator, 1, 44_100, &samples);
    defer allocator.free(again);
    try testing.expectEqualSlices(u8, first, again);
}
