//! The dice: fair, repeatable, and pinned, since a compute shader rolls them too.
const std = @import("std");
const random = @import("random.zig");
const testing = std.testing;

test "effects: the hash is the one the shaders have" {
    // Pinned: a change here is a change in every effect's particles, and in
    // `shaders/effects_common.wgsl`.
    try testing.expectEqual(@as(u32, 129708002), random.hash(0));
    try testing.expectEqual(@as(u32, 2831084092), random.hash(1));
}

test "effects: the numbers fill 0 to 1 evenly, and two channels are two numbers" {
    var buckets: [10]u32 = @splat(0);
    var together: f64 = 0;
    const count = 20000;
    for (0..count) |serial| {
        const first = random.number(7, @intCast(serial), random.channel.life);
        const second = random.number(7, @intCast(serial), random.channel.speed);
        try testing.expect(first >= 0 and first < 1);
        buckets[@intFromFloat(first * 10)] += 1;
        together += (first - 0.5) * (second - 0.5);
    }
    for (buckets) |bucket| try testing.expect(bucket > count / 10 - 200 and bucket < count / 10 + 200);
    // Not tied to each other: the covariance of two fair dice is 0.
    try testing.expect(@abs(together / count) < 0.003);
}
