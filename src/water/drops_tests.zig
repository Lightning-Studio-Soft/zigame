//! Tests for `drops.zig`: thrown water falls back and leaves a ring.
const std = @import("std");
const ripples = @import("ripples.zig");
const wading = @import("wading.zig");
const drops_mod = @import("drops.zig");

const expect = std.testing.expect;
const step: f32 = 1.0 / 60.0;
const half = [2]f32{ 10, 10 };

test "ripples: what is thrown flies out, falls back and leaves rings" {
    const field = try std.testing.allocator.create(ripples.Field);
    defer std.testing.allocator.destroy(field);
    field.init();
    const drops = try std.testing.allocator.create(drops_mod.Drops);
    defer std.testing.allocator.destroy(drops);
    drops.* = .empty;
    var stirred: wading.Stirred = .{ .hardest = 12, .splash = 0.3, .count = 1 };
    stirred.thrown[0] = .{ .at = .{ 0, 0 }, .out = .{ 1, 0 }, .push = 12 };
    drops.throw(&stirred, .{ 0, 0 }, 1, step);
    const thrown = drops.count;
    try expect(thrown > 5);
    var highest: f32 = 0;
    var out: f32 = 0;
    for (0..150) |_| {
        drops.step(field, half, step);
        for (drops.shown()) |*drop| {
            highest = @max(highest, drop.at[1]);
            out += drop.at[0];
            try expect(drop.opacity() >= 0 and drop.opacity() <= 1 and drop.width() > 0);
        }
    }
    errdefer std.debug.print("\n[ripples] {d} thrown, {d:.2} m up\n", .{ thrown, highest });
    try expect(highest > 0.1 and highest < 2);
    // Out, away from what threw it.
    try expect(out > 0);
    try std.testing.expectEqual(@as(usize, 0), drops.count);
    try expect(!field.still);
}

test "ripples: a drop that comes down past the water's edge leaves nothing, and there is room for so many" {
    const field = try std.testing.allocator.create(ripples.Field);
    defer std.testing.allocator.destroy(field);
    field.init();
    const drops = try std.testing.allocator.create(drops_mod.Drops);
    defer std.testing.allocator.destroy(drops);
    drops.* = .empty;
    for (0..200) |_| drops.drip(.{ 3, 0.05, 0 }, 0.05, .{ 0, 0, 0 }, 1, 4, step);
    try expect(drops.count > 50);
    for (0..60) |_| drops.step(field, .{ 1, 1 }, step);
    try std.testing.expectEqual(@as(usize, 0), drops.count);
    try expect(field.still);
    var stirred: wading.Stirred = .{ .hardest = 12, .splash = 1000, .count = 1 };
    stirred.thrown[0] = .{ .at = .{ 0, 0 }, .out = .{ 0, 0 }, .push = 12 };
    for (0..40) |_| drops.throw(&stirred, .{ 0, 0 }, 4, step);
    try std.testing.expectEqual(drops_mod.most, drops.count);
}
