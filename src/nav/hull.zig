//! The convex hull of a model's points: a `convex` collider is that and not
//! the model, and agents walk on what physics holds solid. Quickhull (Barber,
//! Dobkin and Huhdanpaa, "The Quickhull Algorithm for Convex Hulls", 1996).
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Corners a hull has at most, and metres a point may stick out of it. Both
/// are physics' own numbers.
pub const most_corners = 256;
pub const tolerance = 1e-3;
/// The share of the model's size each point is moved by, at most, while it is
/// looked at: no four of them then lie on one plane, and no three on a line.
const nudge = 1e-6;
const none = std.math.maxInt(u32);

const Point = [3]f64;

pub const Hull = struct {
    positions: [][3]f32,
    /// Three a face, wound so that they face out.
    indices: []u32,

    pub fn deinit(self: *Hull, allocator: Allocator) void {
        allocator.free(self.positions);
        allocator.free(self.indices);
        self.* = undefined;
    }
};

/// Wrap `positions`. Null when they lie on one line, or are no numbers.
pub fn wrap(allocator: Allocator, positions: []const [3]f32) Allocator.Error!?Hull {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start = try Start.of(arena, positions) orelse return null;
    if (@abs(start.height) > tolerance) return try build(allocator, arena, positions, &start);
    // A sheet: physics has it as a plate, so it gets two sides.
    const plate = try arena.alloc([3]f32, start.points.len * 2);
    for (start.source, 0..) |source, index| for (0..3) |lane| {
        const off: f32 = @floatCast(start.normal[lane] * 2 * tolerance);
        plate[index * 2][lane] = positions[source][lane] + off;
        plate[index * 2 + 1][lane] = positions[source][lane] - off;
    };
    const thick = try Start.of(arena, plate) orelse return null;
    if (!(@abs(thick.height) > tolerance)) return null;
    return try build(allocator, arena, plate, &thick);
}

/// The points that are numbers, moved a very little, and four of them that lie
/// far from each other.
const Start = struct {
    points: []Point,
    /// Which position each point was.
    source: []u32,
    corners: [4]u32,
    /// Of the first three corners, of length one.
    normal: Point,
    /// How far over them the fourth is.
    height: f64,

    fn of(arena: Allocator, positions: []const [3]f32) Allocator.Error!?Start {
        var points: std.ArrayList(Point) = try .initCapacity(arena, positions.len);
        var source: std.ArrayList(u32) = try .initCapacity(arena, positions.len);
        var low: Point = @splat(std.math.inf(f64));
        var high: Point = @splat(-std.math.inf(f64));
        for (positions, 0..) |position, index| {
            if (!(std.math.isFinite(position[0]) and std.math.isFinite(position[1]) and std.math.isFinite(position[2]))) continue;
            points.appendAssumeCapacity(.{ position[0], position[1], position[2] });
            source.appendAssumeCapacity(@intCast(index));
            for (&low, &high, position) |*least, *most, lane| {
                least.* = @min(least.*, lane);
                most.* = @max(most.*, lane);
            }
        }
        if (points.items.len < 3) return null;
        const size = @max(high[0] - low[0], high[1] - low[1], high[2] - low[2]);
        if (!(size > tolerance)) return null;
        // The same nudges on every machine and in every run.
        var state: u64 = 0x9e3779b97f4a7c15;
        for (points.items) |*point| for (point) |*lane| {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            const share: f64 = @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(state >> 32)))));
            lane.* += share / (1 << 31) * size * nudge;
        };

        // The ends of its longest side, and what is farthest from the line
        // between them and from the plane through the three.
        var ends: [6]u32 = @splat(0);
        for (points.items, 0..) |point, index| for (0..3) |lane| {
            if (point[lane] < points.items[ends[lane * 2]][lane]) ends[lane * 2] = @intCast(index);
            if (point[lane] > points.items[ends[lane * 2 + 1]][lane]) ends[lane * 2 + 1] = @intCast(index);
        };
        var corners: [4]u32 = @splat(0);
        var longest: f64 = -1;
        for (ends, 0..) |one, first| for (ends[first + 1 ..]) |other| {
            const along = minus(points.items[other], points.items[one]);
            const length = dot(along, along);
            if (length <= longest) continue;
            longest = length;
            corners[0] = one;
            corners[1] = other;
        };
        const along = minus(points.items[corners[1]], points.items[corners[0]]);
        var widest: f64 = -1;
        for (points.items, 0..) |point, index| {
            const across = cross(along, minus(point, points.items[corners[0]]));
            const width = dot(across, across);
            if (width <= widest) continue;
            widest = width;
            corners[2] = @intCast(index);
        }
        const length = @sqrt(longest);
        if (!(@sqrt(widest) / length > tolerance)) return null;
        const flat = cross(along, minus(points.items[corners[2]], points.items[corners[0]]));
        const normal: Point = .{ flat[0] / @sqrt(widest), flat[1] / @sqrt(widest), flat[2] / @sqrt(widest) };
        var height: f64 = 0;
        for (points.items, 0..) |point, index| {
            const above = dot(normal, minus(point, points.items[corners[0]]));
            if (@abs(above) <= @abs(height)) continue;
            height = above;
            corners[3] = @intCast(index);
        }
        return .{ .points = points.items, .source = source.items, .corners = corners, .normal = normal, .height = height };
    }
};

const Face = struct {
    corners: [3]u32,
    /// The face across the edge from each corner to the next.
    beside: [3]u32 = @splat(none),
    normal: Point,
    offset: f64,
    /// The points outside of it, a list through `Wrapper.after`, and the
    /// farthest of them.
    outside: u32 = none,
    farthest: u32 = none,
    far: f64 = tolerance,
    used: bool = true,
    seen: bool = false,
};

/// An edge between a face the new point sees and one it does not.
const Rim = struct {
    from: u32,
    to: u32,
    behind: u32,
};

const Wrapper = struct {
    arena: Allocator,
    points: []const Point,
    after: []u32,
    /// Where on the rim the edge from a point is.
    rim_of: []u32,
    faces: std.ArrayList(Face) = .empty,
    seen: std.ArrayList(u32) = .empty,
    rim: std.ArrayList(Rim) = .empty,

    fn addFace(self: *Wrapper, corners: [3]u32) Allocator.Error!void {
        const first = self.points[corners[0]];
        const flat = cross(minus(self.points[corners[1]], first), minus(self.points[corners[2]], first));
        const length = @sqrt(dot(flat, flat));
        // No length: nothing is outside of it.
        const normal: Point = if (length > 0) .{ flat[0] / length, flat[1] / length, flat[2] / length } else @splat(0);
        try self.faces.append(self.arena, .{ .corners = corners, .normal = normal, .offset = dot(normal, first) });
    }

    fn above(self: *const Wrapper, face: u32, point: u32) f64 {
        const own = &self.faces.items[face];
        return dot(own.normal, self.points[point]) - own.offset;
    }

    /// Give a point to the first of the faces from `first` on it is outside of.
    fn sort(self: *Wrapper, point: u32, first: usize) void {
        for (self.faces.items[first..], first..) |*face, number| {
            const far = self.above(@intCast(number), point);
            if (far <= tolerance) continue;
            self.after[point] = face.outside;
            face.outside = point;
            if (far > face.far) {
                face.far = far;
                face.farthest = point;
            }
            return;
        }
    }

    /// The face with the point that sticks out farthest.
    fn worst(self: *const Wrapper) ?u32 {
        var best: ?u32 = null;
        var far: f64 = tolerance;
        for (self.faces.items, 0..) |*face, number| {
            if (!face.used or face.farthest == none or face.far <= far) continue;
            far = face.far;
            best = @intCast(number);
        }
        return best;
    }

    /// Raise the hull to one more point: the faces it sees go, and a fan from
    /// their rim to it takes their place. False when their rim is no ring.
    fn raise(self: *Wrapper, start: u32, point: u32) Allocator.Error!bool {
        self.seen.clearRetainingCapacity();
        self.rim.clearRetainingCapacity();
        self.faces.items[start].seen = true;
        try self.seen.append(self.arena, start);
        var at: usize = 0;
        while (at < self.seen.items.len) : (at += 1) {
            const face = self.faces.items[self.seen.items[at]];
            for (face.beside, 0..) |other, edge| {
                if (self.faces.items[other].seen) continue;
                if (self.above(other, point) > 0) {
                    self.faces.items[other].seen = true;
                    try self.seen.append(self.arena, other);
                } else {
                    const from = face.corners[edge];
                    self.rim_of[from] = @intCast(self.rim.items.len);
                    try self.rim.append(self.arena, .{ .from = from, .to = face.corners[(edge + 1) % 3], .behind = other });
                }
            }
        }
        const count: u32 = @intCast(self.rim.items.len);
        if (!self.isRing()) {
            for (self.seen.items) |number| self.faces.items[number].seen = false;
            return false;
        }
        const first: u32 = @intCast(self.faces.items.len);
        var turn: u32 = 0;
        for (0..count) |index| {
            const edge = self.rim.items[turn];
            const number = first + @as(u32, @intCast(index));
            try self.addFace(.{ edge.from, edge.to, point });
            self.faces.items[number].beside = .{
                edge.behind,
                first + (@as(u32, @intCast(index)) + 1) % count,
                first + (@as(u32, @intCast(index)) + count - 1) % count,
            };
            const behind = &self.faces.items[edge.behind];
            for (behind.corners, &behind.beside) |corner, *beside| if (corner == edge.to) {
                beside.* = number;
            };
            turn = self.rim_of[edge.to];
        }
        for (self.seen.items) |number| {
            const face = &self.faces.items[number];
            face.used = false;
            var other = face.outside;
            while (other != none) {
                const next = self.after[other];
                if (other != point) self.sort(other, first);
                other = next;
            }
        }
        return true;
    }

    /// Whether the rim is one ring, each edge going on where another ends.
    fn isRing(self: *const Wrapper) bool {
        const edges = self.rim.items;
        if (edges.len < 3) return false;
        for (edges, 0..) |edge, index| if (self.rim_of[edge.from] != index) return false;
        var at: u32 = 0;
        for (0..edges.len) |walked| {
            const to = edges[at].to;
            const next = self.rim_of[to];
            if (next >= edges.len or edges[next].from != to) return false;
            at = next;
            if (at == 0) return walked + 1 == edges.len;
        }
        return false;
    }
};

fn build(allocator: Allocator, arena: Allocator, positions: []const [3]f32, start: *const Start) Allocator.Error!Hull {
    var wrapper: Wrapper = .{
        .arena = arena,
        .points = start.points,
        .after = try arena.alloc(u32, start.points.len),
        .rim_of = try arena.alloc(u32, start.points.len),
    };
    @memset(wrapper.after, none);
    @memset(wrapper.rim_of, none);
    // The fourth corner is behind the first three.
    const one = start.corners[0];
    const two = start.corners[if (start.height > 0) 2 else 1];
    const three = start.corners[if (start.height > 0) 1 else 2];
    const four = start.corners[3];
    for ([4][3]u32{ .{ one, two, three }, .{ one, four, two }, .{ two, four, three }, .{ three, four, one } }) |corners| try wrapper.addFace(corners);
    wrapper.faces.items[0].beside = .{ 1, 2, 3 };
    wrapper.faces.items[1].beside = .{ 3, 2, 0 };
    wrapper.faces.items[2].beside = .{ 1, 3, 0 };
    wrapper.faces.items[3].beside = .{ 2, 1, 0 };
    for (0..start.points.len) |index| {
        const point: u32 = @intCast(index);
        if (point == one or point == two or point == three or point == four) continue;
        wrapper.sort(point, 0);
    }
    for (4..most_corners) |_| {
        const number = wrapper.worst() orelse break;
        const face = &wrapper.faces.items[number];
        const point = face.farthest;
        // What can't be raised stays as it is, a little too low there.
        if (!try wrapper.raise(number, point)) wrapper.faces.items[number].farthest = none;
    }

    // The corners that are left, in the order of the model.
    const numbers = wrapper.rim_of;
    @memset(numbers, none);
    var faces: usize = 0;
    for (wrapper.faces.items) |*face| if (face.used) {
        faces += 1;
        for (face.corners) |corner| numbers[corner] = 0;
    };
    var corners: u32 = 0;
    for (numbers) |*number| if (number.* != none) {
        number.* = corners;
        corners += 1;
    };
    const kept = try allocator.alloc([3]f32, corners);
    errdefer allocator.free(kept);
    for (numbers, start.source) |number, source| if (number != none) {
        kept[number] = positions[source];
    };
    const indices = try allocator.alloc(u32, faces * 3);
    var filled: usize = 0;
    for (wrapper.faces.items) |*face| if (face.used) {
        for (face.corners) |corner| {
            indices[filled] = numbers[corner];
            filled += 1;
        }
    };
    return .{ .positions = kept, .indices = indices };
}

fn minus(left: Point, right: Point) Point {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

fn dot(left: Point, right: Point) f64 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn cross(left: Point, right: Point) Point {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

test {
    _ = @import("hull_tests.zig");
}
