//! Triangles inside a set of closed outlines, holes and all: a constrained
//! Delaunay triangulation in whole numbers (docs/NAVIGATION.md → "How the
//! ground is found", step 5).
//!
//! The points go in one by one and edges are flipped until no triangle's circle
//! holds another point (Lawson 1977); then each outline edge is forced in by
//! flipping the edges it crosses (Sloan 1993). The points are cell corners, so
//! every test is exact: the same triangles on every machine, and no outline,
//! however thin or knotted, is worked out wrong. Outlines that cross are
//! refused, and the caller draws them more closely.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Nothing there: past the outermost edge, or no triangle.
pub const none: u32 = std.math.maxInt(u32);

pub const Point = [2]i32;

/// One edge of an outline, with the inside on its left (x to the right, z up).
pub const Edge = struct {
    from: u32,
    to: u32,
    /// What the caller wants back with the edge.
    tag: u32,
};

/// A triangle of the inside, its corners in the order that keeps the inside left.
pub const Triangle = struct {
    corners: [3]u32,
    /// Tag of the outline edge from corner `i` to the next, `inner` for an edge
    /// shared with another triangle.
    tags: [3]u32,
};

/// The tag of an edge between two triangles of the inside.
pub const inner: u32 = std.math.maxInt(u32);

/// Twice the area of a triangle; positive when `third` is left of `first → second`.
pub fn turn(first: Point, second: Point, third: Point) i64 {
    return @as(i64, second[0] - first[0]) * (third[1] - first[1]) -
        @as(i64, second[1] - first[1]) * (third[0] - first[0]);
}

/// Positive when `point` is inside the circle through a triangle's corners.
fn inCircle(corners: [3]Point, point: Point) i64 {
    var x: [3]i64 = undefined;
    var z: [3]i64 = undefined;
    var square: [3]i64 = undefined;
    for (corners, 0..) |corner, index| {
        x[index] = corner[0] - point[0];
        z[index] = corner[1] - point[1];
        square[index] = x[index] * x[index] + z[index] * z[index];
    }
    return square[0] * (x[1] * z[2] - x[2] * z[1]) +
        square[1] * (x[2] * z[0] - x[0] * z[2]) +
        square[2] * (x[0] * z[1] - x[1] * z[0]);
}

/// The triangles inside `edges`, or null when two edges cross, run over each
/// other or over a point. No two of `points` may be the same.
pub fn triangulate(arena: Allocator, points: []const Point, edges: []const Edge) Allocator.Error!?[]Triangle {
    if (points.len < 3 or edges.len < 3) return &.{};
    var net: Net = try .init(arena, points);
    for (0..points.len) |index| try net.insert(@as(u32, @intCast(index)) + outer_count);
    for (edges) |edge| {
        if (!try net.force(edge.from + outer_count, edge.to + outer_count)) return null;
    }
    try net.settle();
    return net.inside(edges);
}

fn next3(index: u32) u32 {
    return if (index == 2) 0 else index + 1;
}

fn previous3(index: u32) u32 {
    return if (index == 0) 2 else index - 1;
}

/// The corners of the triangle everything is put inside of, far past any cell.
const outer = [3]Point{ .{ -4000, -4000 }, .{ 12000, -4000 }, .{ -4000, 12000 } };
const outer_count: u32 = outer.len;

const Face = struct {
    corners: [3]u32,
    /// The face past the edge from corner `i` to the next.
    beside: [3]u32,
    fixed: [3]bool = .{ false, false, false },

    fn indexOf(self: *const Face, corner: u32) u32 {
        for (self.corners, 0..) |own, index| if (own == corner) return @intCast(index);
        unreachable;
    }

    /// The index of the edge that begins at `corner`, whose far side is `face`.
    fn edgeTo(self: *const Face, face: u32) u32 {
        for (self.beside, 0..) |other, index| if (other == face) return @intCast(index);
        unreachable;
    }
};

/// An edge by the face it is in and its place there.
const Side = struct { face: u32, edge: u32 };

const Net = struct {
    arena: Allocator,
    points: []Point,
    faces: std.ArrayList(Face) = .empty,
    /// A face that has each point as a corner.
    at: []u32,
    pending: std.ArrayList(Side) = .empty,
    recent: u32 = 0,

    fn init(arena: Allocator, points: []const Point) Allocator.Error!Net {
        const all = try arena.alloc(Point, points.len + outer.len);
        @memcpy(all[0..outer.len], &outer);
        @memcpy(all[outer.len..], points);
        const at = try arena.alloc(u32, all.len);
        @memset(at, 0);
        var net: Net = .{ .arena = arena, .points = all, .at = at };
        try net.faces.ensureTotalCapacity(arena, points.len * 2 + 1);
        net.faces.appendAssumeCapacity(.{ .corners = .{ 0, 1, 2 }, .beside = .{ none, none, none } });
        return net;
    }

    fn turnOf(self: *const Net, first: u32, second: u32, third: u32) i64 {
        return turn(self.points[first], self.points[second], self.points[third]);
    }

    /// The face a point lies in or on, walking there from the last one touched.
    fn locate(self: *const Net, point: u32) u32 {
        var at = self.recent;
        walk: while (true) {
            const face = &self.faces.items[at];
            for (0..3) |index| {
                const edge: u32 = @intCast(index);
                if (self.turnOf(face.corners[edge], face.corners[next3(edge)], point) < 0) {
                    at = face.beside[edge];
                    continue :walk;
                }
            }
            return at;
        }
    }

    fn setBeside(self: *Net, face: u32, old: u32, new: u32) void {
        if (face == none) return;
        const target = &self.faces.items[face];
        target.beside[target.edgeTo(old)] = new;
    }

    fn claim(self: *Net, face: u32) void {
        for (self.faces.items[face].corners) |corner| self.at[corner] = face;
    }

    /// Put a point in: its face becomes three, or the two faces beside the edge
    /// it lies on become four.
    fn insert(self: *Net, point: u32) Allocator.Error!void {
        const home = self.locate(point);
        const face = self.faces.items[home];
        for (0..3) |index| {
            const edge: u32 = @intCast(index);
            if (self.turnOf(face.corners[edge], face.corners[next3(edge)], point) == 0) return self.insertOnEdge(point, home, edge);
        }
        const second: u32 = @intCast(self.faces.items.len);
        const third = second + 1;
        const corners = face.corners;
        const beside = face.beside;
        try self.faces.appendSlice(self.arena, &.{
            .{ .corners = .{ corners[1], corners[2], point }, .beside = .{ beside[1], third, home } },
            .{ .corners = .{ corners[2], corners[0], point }, .beside = .{ beside[2], home, second } },
        });
        self.faces.items[home] = .{ .corners = .{ corners[0], corners[1], point }, .beside = .{ beside[0], second, third } };
        self.setBeside(beside[1], home, second);
        self.setBeside(beside[2], home, third);
        for ([3]u32{ home, second, third }) |made| {
            self.claim(made);
            try self.pending.append(self.arena, .{ .face = made, .edge = 0 });
        }
        self.recent = home;
        try self.legalize(point);
    }

    fn insertOnEdge(self: *Net, point: u32, home: u32, edge: u32) Allocator.Error!void {
        const other = self.faces.items[home].beside[edge];
        const near = self.faces.items[home];
        const far = self.faces.items[other];
        const back = far.edgeTo(home);
        const from = near.corners[edge];
        const to = near.corners[next3(edge)];
        const top = near.corners[previous3(edge)];
        const bottom = far.corners[previous3(back)];
        const third: u32 = @intCast(self.faces.items.len);
        const fourth = third + 1;
        // home: from, point, top; third: point, to, top; other: to, point, bottom; fourth: point, from, bottom.
        const after_near = near.beside[next3(edge)];
        const before_near = near.beside[previous3(edge)];
        const after_far = far.beside[next3(back)];
        const before_far = far.beside[previous3(back)];
        try self.faces.appendSlice(self.arena, &.{
            .{ .corners = .{ to, top, point }, .beside = .{ after_near, home, other } },
            .{ .corners = .{ from, bottom, point }, .beside = .{ after_far, other, home } },
        });
        self.faces.items[home] = .{ .corners = .{ top, from, point }, .beside = .{ before_near, fourth, third } };
        self.faces.items[other] = .{ .corners = .{ bottom, to, point }, .beside = .{ before_far, third, fourth } };
        self.setBeside(after_near, home, third);
        self.setBeside(after_far, other, fourth);
        for ([4]u32{ home, other, third, fourth }) |made| {
            self.claim(made);
            try self.pending.append(self.arena, .{ .face = made, .edge = 0 });
        }
        self.recent = home;
        try self.legalize(point);
    }

    /// Flip the edges across from a new point until none of their circles holds it.
    fn legalize(self: *Net, point: u32) Allocator.Error!void {
        while (self.pending.pop()) |entry| {
            const face = self.faces.items[entry.face];
            // The edge opposite the new point, wherever flips have put it.
            const edge = next3(face.indexOf(point));
            const other = face.beside[edge];
            if (other == none) continue;
            const far = &self.faces.items[other];
            const across = far.corners[previous3(far.edgeTo(entry.face))];
            if (inCircle(self.cornersOf(entry.face), self.points[across]) <= 0) continue;
            self.flip(entry.face, edge);
            try self.pending.append(self.arena, .{ .face = entry.face, .edge = 0 });
            try self.pending.append(self.arena, .{ .face = other, .edge = 0 });
        }
    }

    fn cornersOf(self: *const Net, face: u32) [3]Point {
        const corners = self.faces.items[face].corners;
        return .{ self.points[corners[0]], self.points[corners[1]], self.points[corners[2]] };
    }

    /// Turn an edge to the other diagonal of the two faces it lies between:
    /// (from, to, top) and (to, from, bottom) become (from, bottom, top) and
    /// (bottom, to, top).
    fn flip(self: *Net, home: u32, edge: u32) void {
        const near = self.faces.items[home];
        const other = near.beside[edge];
        const far = self.faces.items[other];
        const back = far.edgeTo(home);
        const from = near.corners[edge];
        const to = near.corners[next3(edge)];
        const top = near.corners[previous3(edge)];
        const bottom = far.corners[previous3(back)];
        self.faces.items[home] = .{
            .corners = .{ from, bottom, top },
            .beside = .{ far.beside[next3(back)], other, near.beside[previous3(edge)] },
            .fixed = .{ far.fixed[next3(back)], false, near.fixed[previous3(edge)] },
        };
        self.faces.items[other] = .{
            .corners = .{ bottom, to, top },
            .beside = .{ far.beside[previous3(back)], near.beside[next3(edge)], home },
            .fixed = .{ far.fixed[previous3(back)], near.fixed[next3(edge)], false },
        };
        self.setBeside(far.beside[next3(back)], other, home);
        self.setBeside(near.beside[next3(edge)], home, other);
        self.claim(home);
        self.claim(other);
    }

    /// The edge from one point to another where a face has it, else the edge
    /// that the straight line between them crosses first.
    const Way = union(enum) { edge: Side, crosses: Side, blocked };

    fn wayTo(self: *const Net, from: u32, to: u32) Way {
        const start = self.at[from];
        var at = start;
        while (true) {
            const face = &self.faces.items[at];
            const index = face.indexOf(from);
            const right = face.corners[next3(index)];
            const left = face.corners[previous3(index)];
            if (right == to) return .{ .edge = .{ .face = at, .edge = index } };
            if (left == to) return .{ .edge = .{ .face = at, .edge = previous3(index) } };
            const past_right = self.turnOf(from, right, to);
            const past_left = self.turnOf(from, left, to);
            if (past_right > 0 and past_left < 0) return .{ .crosses = .{ .face = at, .edge = next3(index) } };
            if (past_right == 0 and self.isAhead(from, right, to)) return .blocked;
            if (past_left == 0 and self.isAhead(from, left, to)) return .blocked;
            at = face.beside[previous3(index)];
            if (at == start or at == none) return .blocked;
        }
    }

    /// True when `point`, on the line through `from` and `to`, is on `to`'s side.
    fn isAhead(self: *const Net, from: u32, point: u32, to: u32) bool {
        const start = self.points[from];
        const here = self.points[point];
        const end = self.points[to];
        return @as(i64, here[0] - start[0]) * (end[0] - start[0]) + @as(i64, here[1] - start[1]) * (end[1] - start[1]) > 0;
    }

    /// Make the edge between two points one of the net's, for good. False when
    /// it can't be: another fixed edge or a point is in its way, or it is there twice.
    fn force(self: *Net, from: u32, to: u32) Allocator.Error!bool {
        if (from == to) return false;
        const first = switch (self.wayTo(from, to)) {
            .blocked => return false,
            .edge => |side| return self.fix(side),
            .crosses => |side| side,
        };
        // The edges the line crosses, by their ends: flips move them between faces.
        var crossed: std.ArrayList([2]u32) = .empty;
        defer crossed.deinit(self.arena);
        var side = first;
        while (true) {
            const face = &self.faces.items[side.face];
            if (face.fixed[side.edge]) return false;
            const right = face.corners[side.edge];
            const left = face.corners[next3(side.edge)];
            try crossed.append(self.arena, .{ right, left });
            const other = face.beside[side.edge];
            const far = &self.faces.items[other];
            const back = far.edgeTo(side.face);
            const across = far.corners[previous3(back)];
            if (across == to) break;
            const where = self.turnOf(from, to, across);
            if (where == 0) return false;
            // The far face is (left, right, across): go on past the side the line leaves by.
            side = .{ .face = other, .edge = if (where > 0) next3(back) else previous3(back) };
        }
        var head: usize = 0;
        var left_to_try = crossed.items.len * crossed.items.len * 4 + 64;
        while (head < crossed.items.len) : (head += 1) {
            if (left_to_try == 0) return false;
            left_to_try -= 1;
            const ends = crossed.items[head];
            const at = self.edgeBetween(ends[0], ends[1]) orelse return false;
            const face = self.faces.items[at.face];
            const other = face.beside[at.edge];
            const far = &self.faces.items[other];
            const top = face.corners[previous3(at.edge)];
            const bottom = far.corners[previous3(far.edgeTo(at.face))];
            const start = face.corners[at.edge];
            const end = face.corners[next3(at.edge)];
            // Only a pair of faces that bulges on both sides can swap its diagonal.
            if (self.turnOf(bottom, top, start) <= 0 or self.turnOf(top, bottom, end) <= 0) {
                try crossed.append(self.arena, ends);
                continue;
            }
            self.flip(at.face, at.edge);
            if (top == from or top == to or bottom == from or bottom == to) continue;
            const over = self.turnOf(from, to, top);
            const under = self.turnOf(from, to, bottom);
            if ((over > 0) != (under > 0)) try crossed.append(self.arena, .{ top, bottom });
        }
        return switch (self.wayTo(from, to)) {
            .edge => |made| self.fix(made),
            else => false,
        };
    }

    fn fix(self: *Net, side: Side) bool {
        const face = &self.faces.items[side.face];
        if (face.fixed[side.edge]) return false;
        face.fixed[side.edge] = true;
        const other = face.beside[side.edge];
        if (other == none) return false;
        const far = &self.faces.items[other];
        far.fixed[far.edgeTo(side.face)] = true;
        return true;
    }

    /// The edge between two points that are joined, in either of its faces.
    fn edgeBetween(self: *const Net, from: u32, to: u32) ?Side {
        const start = self.at[from];
        var at = start;
        while (true) {
            const face = &self.faces.items[at];
            const index = face.indexOf(from);
            if (face.corners[next3(index)] == to) return .{ .face = at, .edge = index };
            if (face.corners[previous3(index)] == to) return .{ .face = at, .edge = previous3(index) };
            at = face.beside[previous3(index)];
            if (at == start or at == none) return null;
        }
    }

    /// Flip every edge that is not an outline's until the circles are empty
    /// again: forcing edges in leaves slivers behind.
    fn settle(self: *Net) Allocator.Error!void {
        self.pending.clearRetainingCapacity();
        for (0..self.faces.items.len) |face| for (0..3) |edge| {
            try self.pending.append(self.arena, .{ .face = @intCast(face), .edge = @intCast(edge) });
        };
        while (self.pending.pop()) |entry| {
            const face = &self.faces.items[entry.face];
            const other = face.beside[entry.edge];
            if (other == none or face.fixed[entry.edge]) continue;
            const far = &self.faces.items[other];
            const across = far.corners[previous3(far.edgeTo(entry.face))];
            if (inCircle(self.cornersOf(entry.face), self.points[across]) <= 0) continue;
            self.flip(entry.face, entry.edge);
            for ([2]u32{ entry.face, other }) |made| for (0..3) |edge| {
                try self.pending.append(self.arena, .{ .face = made, .edge = @intCast(edge) });
            };
        }
    }

    /// The faces inside the outlines: those left of an outline edge, and all
    /// that can be reached from them without crossing one.
    fn inside(self: *Net, edges: []const Edge) Allocator.Error!?[]Triangle {
        const found = try self.arena.alloc(bool, self.faces.items.len);
        @memset(found, false);
        var tags: std.AutoArrayHashMapUnmanaged([2]u32, u32) = .empty;
        try tags.ensureTotalCapacity(self.arena, edges.len);
        self.pending.clearRetainingCapacity();
        for (edges) |edge| {
            const from = edge.from + outer_count;
            const to = edge.to + outer_count;
            tags.putAssumeCapacity(.{ from, to }, edge.tag);
            const side = self.edgeBetween(from, to) orelse return null;
            const face = &self.faces.items[side.face];
            const home = if (face.corners[side.edge] == from) side.face else face.beside[side.edge];
            if (found[home]) continue;
            found[home] = true;
            try self.pending.append(self.arena, .{ .face = home, .edge = 0 });
        }
        while (self.pending.pop()) |entry| {
            const face = self.faces.items[entry.face];
            for (face.corners) |corner| if (corner < outer_count) return null;
            for (face.beside, face.fixed) |other, fixed| {
                if (fixed or found[other]) continue;
                found[other] = true;
                try self.pending.append(self.arena, .{ .face = other, .edge = 0 });
            }
        }
        var triangles: std.ArrayList(Triangle) = .empty;
        for (self.faces.items, found) |*face, is_inside| {
            if (!is_inside) continue;
            var triangle: Triangle = undefined;
            for (0..3) |index| {
                const corner = face.corners[index];
                triangle.corners[index] = corner - outer_count;
                triangle.tags[index] = if (!face.fixed[index]) inner else tags.get(.{ corner, face.corners[next3(@intCast(index))] }) orelse return null;
            }
            try triangles.append(self.arena, triangle);
        }
        return triangles.items;
    }
};

const testing = std.testing;

/// Twice the area of the triangles, checking each is wound the right way.
fn areaOf(points: []const Point, triangles: []const Triangle) !i64 {
    var sum: i64 = 0;
    for (triangles) |triangle| {
        const area = turn(points[triangle.corners[0]], points[triangle.corners[1]], points[triangle.corners[2]]);
        try testing.expect(area > 0);
        sum += area;
    }
    return sum;
}

fn outline(arena: Allocator, edges: *std.ArrayList(Edge), first: u32, count: u32) !void {
    for (0..count) |index| {
        const at: u32 = @intCast(index);
        try edges.append(arena, .{ .from = first + at, .to = first + (at + 1) % count, .tag = 100 + first + at });
    }
}

test "navmesh triangulation: a square with a square hole keeps its area and its edges' tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const points = [_]Point{
        .{ 0, 0 }, .{ 10, 0 }, .{ 10, 10 }, .{ 0, 10 },
        .{ 4, 4 }, .{ 4, 6 },  .{ 6, 6 },   .{ 6, 4 },
    };
    var edges: std.ArrayList(Edge) = .empty;
    try outline(arena.allocator(), &edges, 0, 4);
    try outline(arena.allocator(), &edges, 4, 4);
    const triangles = (try triangulate(arena.allocator(), &points, edges.items)).?;
    try testing.expectEqual(@as(usize, 8), triangles.len);
    try testing.expectEqual(@as(i64, 2 * (100 - 4)), try areaOf(&points, triangles));
    var tagged: usize = 0;
    for (triangles) |triangle| for (triangle.tags, 0..) |tag, index| {
        if (tag == inner) continue;
        try testing.expectEqual(100 + triangle.corners[index], tag);
        tagged += 1;
    };
    try testing.expectEqual(@as(usize, 8), tagged);
}

test "navmesh triangulation: outlines that touch at a corner are one inside" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Two squares that share only the corner (4, 4), drawn as one loop through it twice.
    const points = [_]Point{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 0, 4 }, .{ 8, 4 }, .{ 8, 8 }, .{ 4, 8 } };
    const loop = [_]u32{ 0, 1, 2, 4, 5, 6, 2, 3 };
    var edges: std.ArrayList(Edge) = .empty;
    for (loop, 0..) |from, index| try edges.append(arena.allocator(), .{ .from = from, .to = loop[(index + 1) % loop.len], .tag = 0 });
    const triangles = (try triangulate(arena.allocator(), &points, edges.items)).?;
    try testing.expectEqual(@as(i64, 2 * 32), try areaOf(&points, triangles));
}

test "navmesh triangulation: outlines that cross, run over a point or double back are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bow = [_]Point{ .{ 0, 0 }, .{ 4, 4 }, .{ 4, 0 }, .{ 0, 4 } };
    var edges: std.ArrayList(Edge) = .empty;
    try outline(arena.allocator(), &edges, 0, 4);
    try testing.expectEqual(@as(?[]Triangle, null), try triangulate(arena.allocator(), &bow, edges.items));

    // The long edge at the bottom runs over a hole's corner.
    const over = [_]Point{ .{ 0, 0 }, .{ 8, 0 }, .{ 4, 8 }, .{ 4, 0 }, .{ 3, 2 }, .{ 5, 2 } };
    edges.clearRetainingCapacity();
    try outline(arena.allocator(), &edges, 0, 3);
    try outline(arena.allocator(), &edges, 3, 3);
    try testing.expectEqual(@as(?[]Triangle, null), try triangulate(arena.allocator(), &over, edges.items));

    const back = [_]Point{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 } };
    edges.clearRetainingCapacity();
    for ([_][2]u32{ .{ 0, 1 }, .{ 1, 0 }, .{ 0, 2 } }) |ends| try edges.append(arena.allocator(), .{ .from = ends[0], .to = ends[1], .tag = 0 });
    try testing.expectEqual(@as(?[]Triangle, null), try triangulate(arena.allocator(), &back, edges.items));
}

test "navmesh triangulation: a long comb of teeth is filled exactly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var points: std.ArrayList(Point) = .empty;
    var area: i64 = 0;
    // Teeth of width 1 with gaps of 1 on a bar 2 high: every point is on a line with many others.
    try points.append(arena.allocator(), .{ 0, 0 });
    try points.append(arena.allocator(), .{ 64, 0 });
    var x: i32 = 64;
    while (x > 0) : (x -= 2) {
        const top: i32 = 3 + @mod(x * 7, 40);
        try points.append(arena.allocator(), .{ x, top });
        try points.append(arena.allocator(), .{ x - 1, top });
        try points.append(arena.allocator(), .{ x - 1, 2 });
        if (x > 2) try points.append(arena.allocator(), .{ x - 2, 2 });
        area += 2 * (top - 2);
    }
    try points.append(arena.allocator(), .{ 0, 2 });
    area += 2 * 128;
    var edges: std.ArrayList(Edge) = .empty;
    try outline(arena.allocator(), &edges, 0, @intCast(points.items.len));
    const triangles = (try triangulate(arena.allocator(), points.items, edges.items)).?;
    try testing.expectEqual(area, try areaOf(points.items, triangles));
    // A polygon of n corners is n − 2 triangles.
    try testing.expectEqual(points.items.len - 2, triangles.len);
}
