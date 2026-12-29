//! What of a picture stays on the CPU (`assets/small_picture.zig`): the same brightness
//! from its pixels and from its blocks, and nothing where nobody could know it.
const std = @import("std");
const testing = std.testing;
const steady_memory = @import("../util/steady_memory.zig");
const mip_chain = @import("mip_chain.zig");
const texture_cook = @import("texture_cook.zig");
const SmallPicture = @import("small_picture.zig").SmallPicture;

const allocator = testing.allocator;

/// A picture that is dark but for a bright band down its second quarter.
fn chainOf(width: u32, height: u32, mips: bool) !mip_chain.Chain {
    const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..rgba.len / 4) |index| {
        const lit = index % width * 4 / width == 1;
        rgba[index * 4 ..][0..4].* = if (lit) .{ 250, 180, 20, 255 } else .{ 0, 0, 0, 255 };
    }
    return mip_chain.build(allocator, rgba, width, height, .srgb, mips);
}

test "small_picture: a picture is as bright in its own small level as it was painted, from pixels and from blocks" {
    var plain = try chainOf(512, 256, true);
    defer plain.deinit(allocator);
    var quality: texture_cook.Quality = .{};
    var blocks = try texture_cook.compress(allocator, &plain, .color, .bc7, &quality, 1, null);
    defer blocks.deinit(allocator);
    for ([_]*const mip_chain.Chain{ &plain, &blocks }) |chain| {
        const small = SmallPicture.of(allocator, chain, .srgb).?;
        defer small.release();
        try testing.expectEqual([2]u32{ 128, 64 }, [2]u32{ small.width, small.height });
        const lights = small.brightness().?;
        const bright = mip_chain.toLinear(250, .srgb);
        for ([_]f32{ 0.05, 0.6, 0.95, 1.7, -0.3 }) |across| try testing.expectApproxEqAbs(@as(f32, 0), small.lightAt(lights, .{ across, 0.4 }), 0.01);
        // Once more to either side, where the picture is repeated.
        for ([_]f32{ 0.37, 1.37, -0.63 }) |across| try testing.expectApproxEqAbs(bright, small.lightAt(lights, .{ across, 7.9 }), 0.02);
        // Worked out once.
        try testing.expectEqual(lights.ptr, small.brightness().?.ptr);
        // A coordinate that is no number is a place like another.
        _ = small.lightAt(lights, .{ std.math.nan(f32), std.math.inf(f32) });
    }
}

test "small_picture: whoever holds one keeps it, and a picture without a small level has none" {
    var large = try chainOf(256, 256, false);
    defer large.deinit(allocator);
    try testing.expectEqual(null, SmallPicture.of(allocator, &large, .srgb));
    // One that is small as it is, as a palette, is its own.
    var palette = try chainOf(16, 16, false);
    defer palette.deinit(allocator);
    const small = SmallPicture.of(allocator, &palette, .srgb).?;
    const second = small.retain();
    small.release();
    try testing.expectEqual(@as(usize, 256), second.brightness().?.len);
    second.release();
    // Two numbers of a normal are no colours.
    palette.coding = .bc5;
    try testing.expectEqual(null, SmallPicture.of(allocator, &palette, .srgb));
    palette.coding = .rgba8;
    for (0..2) |refused| {
        var failing: testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = refused });
        try testing.expectEqual(null, SmallPicture.of(failing.allocator(), &palette, .srgb));
    }
    var failing: testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = 2 });
    const unread = SmallPicture.of(failing.allocator(), &palette, .srgb).?;
    defer unread.release();
    try testing.expectEqual(null, unread.brightness());
}

test "small_picture: a damaged block says nothing" {
    var plain = try chainOf(256, 256, true);
    defer plain.deinit(allocator);
    var quality: texture_cook.Quality = .{};
    var blocks = try texture_cook.compress(allocator, &plain, .color, .bc7, &quality, 1, null);
    defer blocks.deinit(allocator);
    const was = blocks.slots[2].rgba[5 * 16];
    blocks.slots[2].rgba[5 * 16] = 0;
    const small = SmallPicture.of(allocator, &blocks, .srgb).?;
    defer small.release();
    try testing.expectEqual(null, small.brightness());
    // Nor is it read again in every frame: it stays so even when it is mended.
    small.bytes[5 * 16] = was;
    try testing.expectEqual(null, small.brightness());
}
