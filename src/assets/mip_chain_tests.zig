//! The CPU mip chain (`assets/mip_chain.zig`) in the fast tier: how many levels,
//! what each one holds, and that running out of memory part-way keeps the
//! levels already built and leaks nothing. The averaging rules themselves are
//! pinned in `texture_tests.zig` (sRGB in linear light, numbers as stored).
const std = @import("std");
const mip_chain = @import("mip_chain.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;

fn flatImage(alloc: std.mem.Allocator, width: u32, height: u32, color: [4]u8) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    for (0..@as(usize, width) * height) |index| @memcpy(rgba[index * 4 ..][0..4], &color);
    return rgba;
}

test "a chain halves to 1x1, each level the box filter of the one above" {
    const rgba = try flatImage(allocator, 8, 4, .{ 90, 140, 200, 255 });
    var chain = try mip_chain.build(allocator, rgba, 8, 4, .srgb, true);
    defer chain.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 4), chain.wanted);
    try std.testing.expectEqual(@as(u32, 4), chain.built);
    const sizes = [_][2]u32{ .{ 8, 4 }, .{ 4, 2 }, .{ 2, 1 }, .{ 1, 1 } };
    for (chain.levels(), sizes) |level, size| {
        try std.testing.expectEqual(size[0], level.width);
        try std.testing.expectEqual(size[1], level.height);
        try std.testing.expectEqual(@as(usize, size[0] * size[1] * 4), level.rgba.len);
        // A flat colour survives every halving: the linear round trip is one.
        try std.testing.expectEqualSlices(u8, &.{ 90, 140, 200, 255 }, level.rgba[0..4]);
    }
    try std.testing.expectEqual(@as(usize, (32 + 8 + 2 + 1) * 4), chain.byteCount());
}

test "no mips, or a 1x1 image, is a one-level chain that still owns its pixels" {
    const rgba = try flatImage(allocator, 16, 16, .{ 1, 2, 3, 4 });
    var chain = try mip_chain.build(allocator, rgba, 16, 16, .linear, false);
    defer chain.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), chain.wanted);
    try std.testing.expectEqual(@as(usize, 1), chain.levels().len);
    try std.testing.expectEqual(rgba.ptr, chain.levels()[0].rgba.ptr);

    const dot = try flatImage(allocator, 1, 1, .{ 9, 9, 9, 9 });
    var single = try mip_chain.build(allocator, dot, 1, 1, .srgb, true);
    defer single.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), single.wanted);
}

test "the level count follows the larger side" {
    try std.testing.expectEqual(@as(u32, 1), mip_chain.levelCount(1, 1));
    try std.testing.expectEqual(@as(u32, 3), mip_chain.levelCount(5, 3));
    try std.testing.expectEqual(@as(u32, 13), mip_chain.levelCount(4096, 64));
}

test "out of memory part-way keeps the levels above it, and never leaks" {
    // Count the allocations one whole chain makes...
    const needed = blk: {
        var counting = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        const rgba = try flatImage(counting.allocator(), 16, 16, .{ 50, 60, 70, 255 });
        var chain = try mip_chain.build(counting.allocator(), rgba, 16, 16, .srgb, true);
        chain.deinit(counting.allocator());
        break :blk counting.alloc_index;
    };
    // ...then fail each one in turn after the image itself.
    for (1..needed) |fail_index| {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = fail_index });
        const rgba = try flatImage(failing.allocator(), 16, 16, .{ 50, 60, 70, 255 });
        if (mip_chain.build(failing.allocator(), rgba, 16, 16, .srgb, true)) |built| {
            var chain = built;
            // The slots array is allocation 1; every later failure is a level.
            try std.testing.expectEqual(@as(u32, 5), chain.wanted);
            try std.testing.expectEqual(@as(u32, @intCast(fail_index - 1)), chain.built);
            chain.deinit(failing.allocator());
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 1), fail_index);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

/// Pixels no pattern favours: a small linear congruential sequence.
fn noiseImage(alloc: std.mem.Allocator, width: u32, height: u32, seed: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    var state = seed;
    for (rgba) |*byte| {
        state = state *% 1664525 +% 1013904223;
        byte.* = @truncate(state >> 21);
    }
    return rgba;
}

/// One texel the way the filter is defined: four taps through the curve's own
/// formula, averaged, and back through it.
fn exactTexel(level: mip_chain.Level, column: u32, row: u32, channel: usize) u8 {
    var total: f32 = 0;
    for ([_]u32{ row * 2, row * 2 + 1 }) |y| for ([_]u32{ column * 2, column * 2 + 1 }) |x| {
        const at = (@as(usize, @min(y, level.height - 1)) * level.width + @min(x, level.width - 1)) * 4;
        total += mip_chain.toLinear(level.rgba[at + channel], .srgb);
    };
    return mip_chain.fromLinear(total * 0.25, .srgb);
}

test "a colour chain is the curve's formula to the last bit" {
    // Odd sides too, whose last row and column are tapped twice.
    for ([_][2]u32{ .{ 128, 128 }, .{ 61, 33 }, .{ 3, 200 } }, 1..) |size, seed| {
        const rgba = try noiseImage(allocator, size[0], size[1], @intCast(seed));
        var chain = try mip_chain.build(allocator, rgba, size[0], size[1], .srgb, true);
        defer chain.deinit(allocator);
        for (chain.levels()[0 .. chain.built - 1], chain.levels()[1..]) |above, below| {
            var row: u32 = 0;
            while (row < below.height) : (row += 1) {
                var column: u32 = 0;
                while (column < below.width) : (column += 1) {
                    const at = (@as(usize, row) * below.width + column) * 4;
                    for (0..3) |channel| try std.testing.expectEqual(exactTexel(above, column, row, channel), below.rgba[at + channel]);
                }
            }
        }
    }
}

test "a colour chain asks the sRGB formula for next to nothing: the curve is a table" {
    // The first chain of the process may build the table.
    var first = try mip_chain.build(allocator, try noiseImage(allocator, 4, 4, 9), 4, 4, .srgb, true);
    first.deinit(allocator);
    const before = mip_chain.curve_evaluations.load(.monotonic);
    var chain = try mip_chain.build(allocator, try noiseImage(allocator, 256, 256, 10), 256, 256, .srgb, true);
    defer chain.deinit(allocator);
    const asked = mip_chain.curve_evaluations.load(.monotonic) - before;
    // 21,845 texels below level 0, three colours, four taps and one write each:
    // 327,675 when every one went through the formula.
    if (asked > 100) {
        std.debug.print("the chain evaluated the curve {d} times\n", .{asked});
        return error.TooManyCurveEvaluations;
    }
}

test "a picture longer than a texture may be is halved until it fits, and its own size is kept" {
    const blue = [4]u8{ 90, 140, 200, 255 };
    for ([_]struct { size: [2]u32, drawn: [2]u32 }{
        .{ .size = .{ 20_000, 2 }, .drawn = .{ 5000, 1 } },
        .{ .size = .{ 1, mip_chain.max_side + 1 }, .drawn = .{ 1, mip_chain.max_side / 2 } },
        .{ .size = .{ 2 * mip_chain.max_side, 4 }, .drawn = .{ mip_chain.max_side, 2 } },
        .{ .size = .{ mip_chain.max_side, 1 }, .drawn = .{ mip_chain.max_side, 1 } },
    }) |case| for ([_]bool{ false, true }) |mips| {
        const width, const height = case.size;
        var chain = try mip_chain.build(allocator, try flatImage(allocator, width, height, blue), width, height, .srgb, mips);
        defer chain.deinit(allocator);
        try std.testing.expectEqual(case.drawn, [2]u32{ chain.width(), chain.height() });
        try std.testing.expectEqual(if (mips) mip_chain.levelCount(chain.width(), chain.height()) else 1, chain.built);
        try std.testing.expectEqualSlices(u8, &blue, chain.levels()[0].rgba[0..4]);
        if (std.meta.eql(case.size, case.drawn)) {
            try std.testing.expectEqual(null, chain.whole);
            try std.testing.expectEqual(null, mip_chain.TooBig.of(width, height));
        } else {
            try std.testing.expectEqual(case.size, chain.whole.?);
            try std.testing.expectEqual(case.drawn, mip_chain.TooBig.of(width, height).?.drawn());
        }
    };
}

test "memory running out while a picture is halved to fit loses none of it" {
    for (0..4) |fail_index| {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = 1 + fail_index });
        const rgba = try flatImage(failing.allocator(), 4 * mip_chain.max_side, 1, .{ 1, 2, 3, 4 });
        if (mip_chain.build(failing.allocator(), rgba, 4 * mip_chain.max_side, 1, .linear, false)) |built| {
            var chain = built;
            try std.testing.expectEqual(@as(usize, 3), fail_index);
            chain.deinit(failing.allocator());
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
