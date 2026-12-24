//! A triangle mesh that can be asked for the triangles near a box: a tree of
//! bounds over its triangles, built once a mesh and read by every tile that
//! touches it, from any thread.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Triangles in a leaf.
const leaf_size: u32 = 8;

pub const Bounds = struct {
    min: [3]f32,
    max: [3]f32,

    pub const empty: Bounds = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };

    pub fn add(self: *Bounds, point: [3]f32) void {
        for (&self.min, &self.max, point) |*low, *high, lane| {
            low.* = @min(low.*, lane);
            high.* = @max(high.*, lane);
        }
    }

    pub fn join(self: Bounds, other: Bounds) Bounds {
        var result = self;
        result.add(other.min);
        result.add(other.max);
        return result;
    }

    pub fn touches(self: *const Bounds, other: *const Bounds) bool {
        for (self.min, self.max, other.min, other.max) |low, high, other_low, other_high| {
            if (low > other_high or high < other_low) return false;
        }
        return true;
    }

    pub fn isEmpty(self: *const Bounds) bool {
        return !(self.min[0] <= self.max[0]);
    }

    pub fn eql(self: *const Bounds, other: *const Bounds) bool {
        return std.meta.eql(self.*, other.*);
    }
};

const Node = struct {
    bounds: Bounds,
    /// A leaf's first triangle in `order`, or the index of the second child
    /// (the first one follows its parent).
    first: u32,
    /// Triangles in a leaf; 0 for a node with children.
    count: u32,
};

pub const MeshIndex = struct {
    positions: []const [3]f32,
    indices: []const u32,
    nodes: []Node,
    /// The triangles in the order of the leaves.
    order: []u32,
    bounds: Bounds,

    /// Index `indices` (three a triangle) over `positions`, which must outlive
    /// it. A triangle that names a corner that is not there, or one that is not
    /// a number, is left out.
    pub fn init(allocator: Allocator, positions: []const [3]f32, indices: []const u32) Allocator.Error!MeshIndex {
        const total = indices.len / 3;
        var order: std.ArrayList(u32) = .empty;
        defer order.deinit(allocator);
        try order.ensureTotalCapacity(allocator, total);
        for (0..total) |number| {
            const usable = for (indices[number * 3 ..][0..3]) |corner| {
                if (corner >= positions.len) break false;
                const point = positions[corner];
                if (!(std.math.isFinite(point[0]) and std.math.isFinite(point[1]) and std.math.isFinite(point[2]))) break false;
            } else true;
            if (usable) order.appendAssumeCapacity(@intCast(number));
        }
        var nodes: std.ArrayList(Node) = .empty;
        defer nodes.deinit(allocator);
        var result: MeshIndex = .{
            .positions = positions,
            .indices = indices,
            .nodes = &.{},
            .order = &.{},
            .bounds = .empty,
        };
        if (order.items.len != 0) {
            try nodes.ensureTotalCapacity(allocator, 2 * (order.items.len / leaf_size + 1));
            _ = try result.grow(allocator, &nodes, order.items, 0);
            result.bounds = nodes.items[0].bounds;
        }
        result.order = try order.toOwnedSlice(allocator);
        errdefer allocator.free(result.order);
        result.nodes = try nodes.toOwnedSlice(allocator);
        return result;
    }

    pub fn deinit(self: *MeshIndex, allocator: Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.order);
        self.* = undefined;
    }

    pub fn memory(self: *const MeshIndex) usize {
        return self.nodes.len * @sizeOf(Node) + self.order.len * @sizeOf(u32);
    }

    pub fn triangle(self: *const MeshIndex, number: u32) [3][3]f32 {
        const corners = self.indices[@as(usize, number) * 3 ..][0..3];
        return .{ self.positions[corners[0]], self.positions[corners[1]], self.positions[corners[2]] };
    }

    /// The tree over `items`, whose first triangle is `first` in the order.
    fn grow(self: *const MeshIndex, allocator: Allocator, nodes: *std.ArrayList(Node), items: []u32, first: u32) Allocator.Error!u32 {
        const at: u32 = @intCast(nodes.items.len);
        var bounds: Bounds = .empty;
        var middles: Bounds = .empty;
        for (items) |number| {
            const corners = self.triangle(number);
            for (corners) |corner| bounds.add(corner);
            middles.add(middleOf(corners));
        }
        try nodes.append(allocator, .{ .bounds = bounds, .first = first, .count = @intCast(items.len) });
        if (items.len <= leaf_size) return at;
        var axis: usize = 0;
        for (1..3) |other| {
            if (middles.max[other] - middles.min[other] > middles.max[axis] - middles.min[axis]) axis = other;
        }
        const half = items.len / 2;
        const Order = struct {
            index: *const MeshIndex,
            axis: usize,

            pub fn before(context: @This(), left: u32, right: u32) bool {
                const mine = middleOf(context.index.triangle(left))[context.axis];
                const theirs = middleOf(context.index.triangle(right))[context.axis];
                return if (mine != theirs) mine < theirs else left < right;
            }
        };
        std.sort.pdq(u32, items, Order{ .index = self, .axis = axis }, Order.before);
        _ = try self.grow(allocator, nodes, items[0..half], first);
        const second = try self.grow(allocator, nodes, items[half..], first + @as(u32, @intCast(half)));
        nodes.items[at].first = second;
        nodes.items[at].count = 0;
        return at;
    }

    fn middleOf(corners: [3][3]f32) [3]f32 {
        var middle: [3]f32 = undefined;
        for (&middle, corners[0], corners[1], corners[2]) |*lane, one, two, three| lane.* = (one + two + three) / 3;
        return middle;
    }

    /// The triangles whose leaf touches a box.
    pub fn near(self: *const MeshIndex, bounds: Bounds) Near {
        return .{ .index = self, .bounds = bounds };
    }

    pub const Near = struct {
        index: *const MeshIndex,
        bounds: Bounds,
        at: u32 = 0,
        /// The nodes still to visit; a tree over halves is never this deep.
        stack: [48]u32 = undefined,
        depth: u32 = 0,
        leaf: []const u32 = &.{},
        done: bool = false,

        pub fn next(self: *Near) ?u32 {
            while (true) {
                if (self.leaf.len != 0) {
                    const number = self.leaf[0];
                    self.leaf = self.leaf[1..];
                    return number;
                }
                if (self.done or self.at >= self.index.nodes.len) return null;
                const node = &self.index.nodes[self.at];
                if (node.bounds.touches(&self.bounds)) {
                    if (node.count == 0) {
                        if (self.depth == self.stack.len) return null;
                        self.stack[self.depth] = node.first;
                        self.depth += 1;
                        self.at += 1;
                        continue;
                    }
                    self.leaf = self.index.order[node.first..][0..node.count];
                }
                if (self.depth == 0) {
                    self.done = true;
                    continue;
                }
                self.depth -= 1;
                self.at = self.stack[self.depth];
            }
        }
    };
};

const testing = std.testing;

test "navmesh mesh index: finds every triangle a plain scan finds, and none far away or with a corner too many" {
    var random = std.Random.DefaultPrng.init(7);
    const source = random.random();
    var positions: [300][3]f32 = undefined;
    var indices: [300]u32 = undefined;
    for (0..100) |number| {
        const middle = [3]f32{ source.float(f32) * 50, source.float(f32) * 10, source.float(f32) * 50 };
        for (0..3) |corner| {
            for (&positions[number * 3 + corner], middle) |*lane, at| lane.* = at + source.float(f32);
            indices[number * 3 + corner] = @intCast(number * 3 + corner);
        }
    }
    // The first corner that is not there, the last there can be, and one that is no place.
    indices[299] = positions.len;
    indices[294] = std.math.maxInt(u32);
    positions[3][1] = std.math.nan(f32);
    var index = try MeshIndex.init(testing.allocator, &positions, &indices);
    defer index.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 97), index.order.len);
    const box: Bounds = .{ .min = .{ 10, 0, 10 }, .max = .{ 22, 6, 25 } };
    var found: std.StaticBitSet(100) = .empty;
    var near = index.near(box);
    while (near.next()) |number| found.set(number);
    var inside: usize = 0;
    for (2..98) |number| {
        var bounds: Bounds = .empty;
        for (positions[number * 3 ..][0..3]) |corner| bounds.add(corner);
        if (!bounds.touches(&box)) continue;
        inside += 1;
        try testing.expect(found.isSet(number));
    }
    try testing.expect(inside > 0 and found.count() < 60);
}
