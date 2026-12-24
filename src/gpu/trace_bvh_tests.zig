//! The tree rays are walked through (`gpu/trace_bvh.zig`), without a device:
//! that nothing is lost on the way down, that a ray finds what testing every
//! thing finds, and that no input makes a tree too deep for the walk's stack.
const std = @import("std");
const trace_bvh = @import("trace_bvh.zig");

const Box = trace_bvh.Box;
const Tree = trace_bvh.Tree;
const testing = std.testing;

/// A box around `centre`.
fn around(centre: [3]f32, half: [3]f32) Box {
    return .{
        .min = .{ centre[0] - half[0], centre[1] - half[1], centre[2] - half[2] },
        .max = .{ centre[0] + half[0], centre[1] + half[1], centre[2] + half[2] },
    };
}

fn inside(inner: Box, outer: Box) bool {
    for (inner.min, inner.max, outer.min, outer.max) |low, high, outer_low, outer_high| {
        if (low < outer_low or high > outer_high) return false;
    }
    return true;
}

/// Every one of `boxes` that is valid is in one leaf and inside every box above
/// it, and the walk's stack is enough.
fn expectWhole(tree: *const Tree, boxes: []const Box, leaf_size: u32) !void {
    const seen = try testing.allocator.alloc(u32, boxes.len);
    defer testing.allocator.free(seen);
    @memset(seen, 0);
    try expectWholeFrom(tree, boxes, leaf_size, seen, 0, null);
    for (boxes, seen) |box, times| try testing.expectEqual(@as(u32, @intFromBool(trace_bvh.isWhole(box))), times);
}

fn expectWholeFrom(tree: *const Tree, boxes: []const Box, leaf_size: u32, seen: []u32, index: u32, above: ?Box) !void {
    const node = &tree.nodes[index];
    for (node.children[0..node.count()], 0..) |child, slot| {
        const box = node.childBox(slot);
        if (trace_bvh.Leaf.of(child)) |leaf| {
            try testing.expect(leaf.count <= leaf_size);
            for (tree.order[leaf.first..][0..leaf.count]) |number| {
                seen[number] += 1;
                try testing.expect(inside(boxes[number], box));
                if (above) |outer| try testing.expect(inside(boxes[number], outer));
            }
            continue;
        }
        try testing.expect(child > index);
        try expectWholeFrom(tree, boxes, leaf_size, seen, child, box);
    }
    for (node.children[node.count()..]) |child| try testing.expectEqual(trace_bvh.no_child, child);
}

/// The nearest box a ray enters, found by the walk and by trying every one.
const Nearest = struct {
    tree: *const Tree,
    boxes: []const Box,
    ray: trace_bvh.Ray,
    found: ?u32 = null,
    tried: u32 = 0,

    pub fn leaf(self: *Nearest, first: u32, count: u32, limit: *f32) bool {
        for (self.tree.order[first..][0..count]) |number| {
            self.tried += 1;
            const at = enters(self.boxes[number], self.ray) orelse continue;
            // Boxes can overlap at one distance: the lower number is the answer.
            if (at < limit.* or (at == limit.* and (self.found == null or number < self.found.?))) {
                limit.* = at;
                self.found = number;
            }
        }
        return false;
    }
};

/// Where `ray` enters `box`, worked out in f64 so it judges the walk's f32.
fn enters(box: Box, ray: trace_bvh.Ray) ?f32 {
    var near: f64 = 0;
    var far: f64 = std.math.inf(f64);
    for (box.min, box.max, ray.origin, ray.direction) |low, high, from, along| {
        if (along == 0) {
            if (from < low or from > high) return null;
            continue;
        }
        const first = (@as(f64, low) - from) / along;
        const second = (@as(f64, high) - from) / along;
        near = @max(near, @min(first, second));
        far = @min(far, @max(first, second));
    }
    return if (near <= far) @floatCast(near) else null;
}

fn expectSameNearest(tree: *const Tree, boxes: []const Box, ray: trace_bvh.Ray) !u32 {
    var expected: ?u32 = null;
    var expected_at: f32 = std.math.floatMax(f32);
    for (boxes, 0..) |box, number| {
        if (!trace_bvh.isWhole(box)) continue;
        const at = enters(box, ray) orelse continue;
        if (at < expected_at) {
            expected_at = at;
            expected = @intCast(number);
        }
    }
    var nearest: Nearest = .{ .tree = tree, .boxes = boxes, .ray = ray };
    var limit: f32 = std.math.floatMax(f32);
    trace_bvh.walk(tree.nodes, ray, &limit, &nearest);
    try testing.expectEqual(expected, nearest.found);
    if (expected != null) try testing.expectEqual(expected_at, limit);
    return nearest.tried;
}

fn randomIn(random: std.Random, reach: f32) f32 {
    return (random.float(f32) * 2 - 1) * reach;
}

/// `count` boxes scattered in a cube of `reach`, up to `size` a side.
fn scatter(allocator: std.mem.Allocator, random: std.Random, count: usize, reach: f32, size: f32) ![]Box {
    const boxes = try allocator.alloc(Box, count);
    for (boxes) |*box| box.* = around(
        .{ randomIn(random, reach), randomIn(random, reach), randomIn(random, reach) },
        .{ random.float(f32) * size, random.float(f32) * size, random.float(f32) * size },
    );
    return boxes;
}

test "a ray finds the nearest thing through the tree that trying every one finds, and tries few of them" {
    var generator: std.Random.DefaultPrng = .init(0x7472616365);
    const random = generator.random();
    for ([_]struct { count: usize, leaf: u32 }{ .{ .count = 1, .leaf = 4 }, .{ .count = 5, .leaf = 1 }, .{ .count = 700, .leaf = 4 }, .{ .count = 3000, .leaf = 1 } }) |case| {
        const boxes = try scatter(testing.allocator, random, case.count, 20, 0.6);
        defer testing.allocator.free(boxes);
        for ([_]bool{ false, true }) |balanced| {
            var tree = try trace_bvh.build(testing.allocator, boxes, .{ .leaf = case.leaf, .balanced = balanced });
            defer tree.deinit(testing.allocator);
            try expectWhole(&tree, boxes, case.leaf);
            var tried: u64 = 0;
            const rays = 300;
            for (0..rays) |number| {
                var ray: trace_bvh.Ray = .{
                    .origin = .{ randomIn(random, 25), randomIn(random, 25), randomIn(random, 25) },
                    .direction = .{ randomIn(random, 1), randomIn(random, 1), randomIn(random, 1) },
                };
                // Every tenth runs along an axis, where a division by 0 waits.
                if (number % 10 == 0) ray.direction = .{ 0, if (number % 20 == 0) 2 else -2, 0 };
                tried += try expectSameNearest(&tree, boxes, ray);
            }
            if (case.count >= 700) try testing.expect(tried / rays < case.count / 12);
        }
    }
}

test "a tree stretched around things that moved holds them all, and a ray finds the nearest through it" {
    var generator: std.Random.DefaultPrng = .init(5);
    const random = generator.random();
    for ([_]usize{ 1, 3, 60, 700 }, [_]u32{ 1, 4, 1, 4 }) |count, leaf| {
        const boxes = try testing.allocator.alloc(Box, count);
        defer testing.allocator.free(boxes);
        for (boxes) |*box| box.* = around(.{ random.float(f32) * 40, random.float(f32) * 40, random.float(f32) * 40 }, .{ random.float(f32), random.float(f32), random.float(f32) });
        var tree = try trace_bvh.build(testing.allocator, boxes, .{ .leaf = leaf });
        defer tree.deinit(testing.allocator);
        const first = (try trace_bvh.stretch(testing.allocator, &tree, boxes)).?;
        try expectWhole(&tree, boxes, leaf);
        var last = first;
        for (0..5) |_| {
            for (boxes) |*box| for (&box.min, &box.max) |*low, *high| {
                const by = (random.float(f32) - 0.5) * 6;
                low.* += by;
                high.* += by;
            };
            last = (try trace_bvh.stretch(testing.allocator, &tree, boxes)).?;
            try expectWhole(&tree, boxes, leaf);
        }
        // It says that it is no longer the tree to have.
        if (count > 50) try testing.expect(last > 1.3 * first);
        // Not these.
        try testing.expectEqual(null, try trace_bvh.stretch(testing.allocator, &tree, boxes[1..]));
        boxes[0].min[0] = std.math.nan(f32);
        try testing.expectEqual(null, try trace_bvh.stretch(testing.allocator, &tree, boxes));
    }
}

test "flat, tiny and far-off things stay inside their boxes" {
    var generator: std.Random.DefaultPrng = .init(0x626f78);
    const random = generator.random();
    const boxes = try scatter(testing.allocator, random, 400, 3, 0.01);
    defer testing.allocator.free(boxes);
    for (boxes, 0..) |*box, number| switch (number % 4) {
        // A floor: no height at all.
        0 => box.max[1] = box.min[1],
        // A point.
        1 => box.max = box.min,
        // Thousands of kilometres out, where a metre is a few steps of an f32.
        2 => for (&box.min, &box.max) |*low, *high| {
            low.* += 4.0e6;
            high.* += 4.0e6;
        },
        else => {},
    };
    var tree = try trace_bvh.build(testing.allocator, boxes, .{});
    defer tree.deinit(testing.allocator);
    try expectWhole(&tree, boxes, 4);
}

test "a thousand things in one spot, and boxes each half the last, make trees the walk's stack holds" {
    const same = try testing.allocator.alloc(Box, 1000);
    defer testing.allocator.free(same);
    @memset(same, around(.{ 1, 2, 3 }, .{ 0.5, 0.5, 0.5 }));
    var one_spot = try trace_bvh.build(testing.allocator, same, .{});
    defer one_spot.deinit(testing.allocator);
    try expectWhole(&one_spot, same, 4);
    try testing.expect(one_spot.stack <= trace_bvh.stack_size / 2);

    // Each next box sits beside all that is left and is half its size: cutting
    // by cost peels them off one by one.
    var shrinking: [240]Box = undefined;
    var size: f32 = 1.0e30;
    for (&shrinking) |*box| {
        box.* = around(.{ size, 0, 0 }, .{ size * 0.2, size * 0.2, size * 0.2 });
        size *= 0.5;
    }
    var peeled = try trace_bvh.build(testing.allocator, &shrinking, .{ .leaf = 1 });
    defer peeled.deinit(testing.allocator);
    try expectWhole(&peeled, &shrinking, 1);
    var halved = try trace_bvh.build(testing.allocator, &shrinking, .{ .leaf = 1, .balanced = true });
    defer halved.deinit(testing.allocator);
    try expectWhole(&halved, &shrinking, 1);
    try testing.expect(halved.stack < peeled.stack);
    try testing.expect(halved.stack <= 16);
}

test "a box that isn't finite or is inside out is left out, and a tree of nothing meets no ray" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var boxes: [6]Box = @splat(around(.{ 0, 0, 0 }, .{ 1, 1, 1 }));
    boxes[1].max[2] = nan;
    boxes[2].min[0] = -inf;
    boxes[3].max[1] = -2;
    boxes[4] = around(.{ 5, 0, 0 }, .{ 1, 1, 1 });
    boxes[5].min[1] = nan;
    var tree = try trace_bvh.build(testing.allocator, &boxes, .{ .leaf = 1 });
    defer tree.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, 4 }, tree.order);
    try expectWhole(&tree, &boxes, 1);
    try testing.expectEqual(@as(f32, 6), tree.bounds.max[0]);

    var none = try trace_bvh.build(testing.allocator, boxes[1..4], .{});
    defer none.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), none.order.len);
    try testing.expectEqual(@as(usize, 1), none.nodes.len);
    try testing.expectEqual(@as(u32, 0), try expectSameNearest(&none, boxes[1..4], .{ .origin = .{ 0, 5, 0 }, .direction = .{ 0, -1, 0 } }));
}

test "the same boxes give the same tree" {
    var generator: std.Random.DefaultPrng = .init(77);
    const boxes = try scatter(testing.allocator, generator.random(), 500, 5, 0.3);
    defer testing.allocator.free(boxes);
    var first = try trace_bvh.build(testing.allocator, boxes, .{});
    defer first.deinit(testing.allocator);
    var second = try trace_bvh.build(testing.allocator, boxes, .{});
    defer second.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(first.nodes), std.mem.sliceAsBytes(second.nodes));
    try testing.expectEqualSlices(u32, first.order, second.order);
}
