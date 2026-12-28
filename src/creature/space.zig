//! Rest-space measurements in metres. One balanced tree serves nearest-bone,
//! filled-rim and surface-neighbour queries without storing all pairs.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Point = [3]f64;
pub const zero: Point = @splat(0);
pub fn sub(left: Point, right: Point) Point {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}
pub fn add(left: Point, right: Point) Point {
    return .{ left[0] + right[0], left[1] + right[1], left[2] + right[2] };
}
pub fn scale(point: Point, by: f64) Point {
    return .{ point[0] * by, point[1] * by, point[2] * by };
}
pub fn dot(left: Point, right: Point) f64 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}
pub fn cross(left: Point, right: Point) Point {
    return .{ left[1] * right[2] - left[2] * right[1], left[2] * right[0] - left[0] * right[2], left[0] * right[1] - left[1] * right[0] };
}
pub fn length(point: Point) f64 {
    return @sqrt(dot(point, point));
}
pub fn unit(point: Point) Point {
    return scale(point, 1 / @max(length(point), 1e-15));
}
pub fn degrees(cosine: f64) f64 {
    return std.math.acos(std.math.clamp(cosine, -1, 1)) * (180.0 / std.math.pi);
}
pub fn number(value: anytype) f64 {
    return @floatFromInt(value);
}
pub fn percentile(values: []f64, fraction: f64) f64 {
    if (values.len == 0) return 0;
    std.mem.sortUnstable(f64, values, {}, std.sort.asc(f64));
    const index = number(values.len - 1) * fraction;
    const lower: usize = @intFromFloat(index);
    return values[lower] + (values[@min(lower + 1, values.len - 1)] - values[lower]) * (index - number(lower));
}
pub const Bounds = struct {
    low: Point = @splat(std.math.inf(f64)),
    high: Point = @splat(-std.math.inf(f64)),
    pub fn push(self: *Bounds, point: Point) void {
        for (0..3) |axis| {
            self.low[axis] = @min(self.low[axis], point[axis]);
            self.high[axis] = @max(self.high[axis], point[axis]);
        }
    }
    pub fn span(self: Bounds) f64 {
        const size = sub(self.high, self.low);
        return @max(size[0], size[1], size[2]);
    }
    pub fn center(self: Bounds) Point {
        return scale(add(self.low, self.high), 0.5);
    }
};

pub const Tree = struct {
    points: []const Point,
    order: []usize,
    // Refuse coincident or extremely dense samples before quadratic work.
    remaining: usize = 180_000_000,
    pub fn init(arena: Allocator, points: []const Point) !Tree {
        const order = try arena.alloc(usize, points.len);
        for (order, 0..) |*index, offset| index.* = offset;
        split(order, .{ .points = points, .axis = 0 });
        return .{ .points = points, .order = order };
    }
    const ByAxis = struct {
        points: []const Point,
        axis: usize,
        fn less(self: ByAxis, left: usize, right: usize) bool {
            return self.points[left][self.axis] < self.points[right][self.axis];
        }
    };
    fn split(order: []usize, by: ByAxis) void {
        if (order.len < 2) return;
        std.mem.sortUnstable(usize, order, by, ByAxis.less);
        const half = order.len / 2;
        const next = ByAxis{ .points = by.points, .axis = (by.axis + 1) % 3 };
        split(order[0..half], next);
        split(order[half + 1 ..], next);
    }
    pub const Hit = struct { index: usize = 0, squared: f64 = std.math.inf(f64) };
    /// On an empty tree the distance stays infinite.
    pub fn nearest(self: *Tree, point: Point) !Hit {
        var hit: Hit = .{};
        try self.visit(self.order, 0, point, &hit, null);
        return hit;
    }
    pub const List = struct { items: [4096]usize = undefined, count: usize = 0 };
    pub fn around(self: *Tree, index: usize, radius: f64, list: *List) ![]const usize {
        list.count = 0;
        var hit: Hit = .{ .index = index, .squared = radius * radius };
        try self.visit(self.order, 0, self.points[index], &hit, list);
        return list.items[0..list.count];
    }
    fn visit(self: *Tree, order: []const usize, axis: usize, point: Point, hit: *Hit, list: ?*List) error{TooDense}!void {
        if (order.len == 0) return;
        if (self.remaining == 0) return error.TooDense;
        self.remaining -= 1;
        const half = order.len / 2;
        const index = order[half];
        const delta = sub(point, self.points[index]);
        const squared = dot(delta, delta);
        if (squared <= hit.squared) {
            if (list) |matches| {
                if (index > hit.index) {
                    if (matches.count == matches.items.len) return error.TooDense;
                    matches.items[matches.count] = index;
                    matches.count += 1;
                }
            } else if (squared < hit.squared or index < hit.index) hit.* = .{ .squared = squared, .index = index };
        }
        const left = order[0..half];
        const right = order[half + 1 ..];
        const next = (axis + 1) % 3;
        try self.visit(if (delta[axis] < 0) left else right, next, point, hit, list);
        if (delta[axis] * delta[axis] <= hit.squared) try self.visit(if (delta[axis] < 0) right else left, next, point, hit, list);
    }
};

/// Connected components for both mesh edges and patches of skin samples.
pub const Groups = struct {
    parent: []usize,
    pub fn init(arena: Allocator, count: usize) !Groups {
        const parent = try arena.alloc(usize, count);
        for (parent, 0..) |*value, index| value.* = index;
        return .{ .parent = parent };
    }
    pub fn root(self: Groups, index: usize) usize {
        var current = index;
        while (self.parent[current] != current) {
            self.parent[current] = self.parent[self.parent[current]];
            current = self.parent[current];
        }
        return current;
    }
    pub fn join(self: Groups, first: usize, second: usize) void {
        const left = self.root(first);
        const right = self.root(second);
        self.parent[@max(left, right)] = @min(left, right);
    }
};
