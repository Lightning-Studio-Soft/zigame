//! Weld duplicate positions for topology only. Keep the original UVs and
//! normals for cuts and for face orientation.
const std = @import("std");
const space = @import("space.zig");
const report = @import("report.zig");
const Point = space.Point;
const Part = report.Part;
const Review = report.Review;
const Spots = report.Spots;
const add = space.add;
const sub = space.sub;
const scale = space.scale;
const number = space.number;
const Allocator = std.mem.Allocator;

pub fn key(point: Point) [3]i64 {
    var result: [3]i64 = undefined;
    for (point, &result) |coordinate, *lane| lane.* = @intFromFloat(@round(coordinate * 1e6));
    return result;
}
const Surface = struct { normal: Point, center: Point, area: f64 };
const Edge = struct { count: usize = 0, first: Surface = undefined, second: Surface = undefined, length: f64 };
const Edges = std.AutoArrayHashMapUnmanaged([2]usize, Edge);
const Piece = struct {
    count: usize = 0,
    sum: Point = space.zero,
    fn push(self: *Piece, point: Point) void {
        self.sum = add(self.sum, point);
        self.count += 1;
    }
    fn center(self: Piece) Point {
        return scale(self.sum, 1 / number(self.count));
    }
};

pub fn inspect(review: *Review, part: Part, others: *space.Tree, main: bool) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const limits = review.config.limits;
    var unique: std.AutoArrayHashMapUnmanaged([3]i64, Point) = .empty;
    const weld = try arena.alloc(usize, part.vertices.len);
    var weights: Spots = .empty;
    for (part.vertices, weld) |vertex, *index| {
        const entry = try unique.getOrPut(arena, key(vertex.point));
        index.* = entry.index;
        entry.value_ptr.* = vertex.point;
        if (@abs(vertex.weight - 1) > limits.weight_off) try weights.append(arena, .{ .point = vertex.point, .amount = vertex.weight });
    }
    const points = unique.values();
    var edges: Edges = .empty;
    var turned: Spots = .empty;
    for (part.faces) |face| {
        var normal = space.zero;
        var ids: [3]usize = undefined;
        for (face, &ids) |index, *id| {
            id.* = weld[index];
            normal = add(normal, part.vertices[index].normal);
        }
        if (ids[0] == ids[1] or ids[1] == ids[2] or ids[0] == ids[2]) continue;
        const first = points[ids[0]];
        const second = points[ids[1]];
        const third = points[ids[2]];
        const perpendicular = space.cross(sub(second, first), sub(third, first));
        const surface: Surface = .{ .normal = space.unit(perpendicular), .area = space.length(perpendicular) * 0.5, .center = scale(add(first, add(second, third)), 1.0 / 3.0) };
        if (surface.area > 1e-7 and space.dot(surface.normal, space.unit(normal)) < -0.35) try turned.append(arena, .{ .point = surface.center });
        for (ids, 0..) |left, index| {
            const right = ids[(index + 1) % 3];
            const pair = [2]usize{ @min(left, right), @max(left, right) };
            const entry = try edges.getOrPut(arena, pair);
            const edge = entry.value_ptr;
            if (!entry.found_existing) edge.* = .{ .length = space.length(sub(points[left], points[right])), .first = surface } else if (edge.count == 1) edge.second = surface;
            edge.count += 1;
        }
    }
    if (edges.count() == 0) return error.NoUsableFaces;
    const pieces = try space.Groups.init(arena, points.len);
    const rims = try space.Groups.init(arena, points.len);
    var many: Spots = .empty;
    var folds: Spots = .empty;
    var valleys: Spots = .empty;
    const lengths = try arena.alloc(f64, edges.count());
    var longest: report.Spot = .{ .amount = 0, .point = space.zero };
    for (edges.keys(), edges.values(), lengths) |pair, edge, *size| {
        const left = pair[0];
        const right = pair[1];
        pieces.join(left, right);
        const mid = scale(add(points[left], points[right]), 0.5);
        size.* = edge.length;
        if (edge.length > longest.amount) longest = .{ .point = mid, .amount = edge.length };
        if (edge.count == 1) {
            rims.join(left, right);
        } else if (edge.count > 2) {
            try many.append(arena, .{ .point = mid, .amount = number(edge.count) });
        } else {
            const a_face = edge.first;
            const b_face = edge.second;
            if (space.dot(sub(b_face.center, a_face.center), a_face.normal) <= 0) continue;
            const angle = space.degrees(space.dot(a_face.normal, b_face.normal));
            const area = @min(a_face.area, b_face.area);
            if (angle > limits.fold_deg and area > 2e-8) {
                try folds.append(arena, .{ .point = mid, .amount = angle });
            } else if (main and angle > limits.crease_deg and area > 1e-6) {
                const mm = edge.length * 1000;
                if (!review.excuse(mid, "valley_mm", mm)) try valleys.append(arena, .{ .point = mid, .amount = mm });
            }
        }
    }
    try holes(review, arena, part.name, points, edges, rims, others, main);
    try review.count(part.name, "edges shared by 3 or more faces", many.items, "Separate the skins or remove the extra faces.");
    if (main) {
        const chunks = try arena.alloc(Piece, points.len);
        @memset(chunks, .{});
        var largest: usize = 0;
        for (points, 0..) |point, index| {
            const root = pieces.root(index);
            chunks[root].push(point);
            if (chunks[root].count > chunks[largest].count) largest = root;
        }
        var loose: Spots = .empty;
        for (chunks, 0..) |chunk, index| if (chunk.count > 0 and index != largest) {
            try loose.append(arena, .{ .point = chunk.center(), .amount = number(chunk.count) });
        };
        for (points, 0..) |point, index| if (pieces.root(index) != largest) {
            try review.mark(point);
        };
        try review.emit(part.name, "pieces that are not joined", number(loose.items.len + 1), 1, "pieces", loose.items, "Join the loose pieces of the skin.", false);
        try review.patches("sharp valleys", valleys.items, 0.009, limits.crease_mm, "mm", "Soften the inward bend or declare an intentional crease.", .length);
    }
    try review.count(part.name, "skin folded onto itself", folds.items, "Unfold the skin and smooth the bend.");
    const ratio = longest.amount / space.percentile(lengths, 0.5);
    if (ratio > limits.long_edge_x) {
        try review.mark(longest.point);
        longest.amount *= 1000;
        try review.emit(part.name, "longest edge", ratio, limits.long_edge_x, "times median", &.{longest}, "Check for a face bridging two parts and subdivide long edges.", true);
    }
    try review.count(part.name, "faces lit from the wrong side", turned.items, "Make the face winding and outward normals agree.");
    try review.count(part.name, "bad bone weights", weights.items, "Normalize each vertex's bone weights to one.");
}

fn holes(review: *Review, arena: Allocator, name: []const u8, points: []const Point, edges: Edges, rims: space.Groups, others: *space.Tree, main: bool) !void {
    const Rim = struct { piece: Piece = .{}, bounds: space.Bounds = .{}, mm: f64 = 0, distances: std.ArrayList(f64) = .empty, open: bool = false };
    var loops: std.AutoArrayHashMapUnmanaged(usize, Rim) = .empty;
    for (edges.keys(), edges.values()) |pair, edge| {
        if (edge.count != 1) continue;
        const entry = try loops.getOrPut(arena, rims.root(pair[0]));
        if (!entry.found_existing) entry.value_ptr.* = .{};
        entry.value_ptr.mm += edge.length * 1000;
    }
    if (loops.count() == 0) return;
    for (points, 0..) |point, index| {
        const rim = loops.getPtr(rims.root(index)) orelse continue;
        rim.piece.push(point);
        rim.bounds.push(point);
        try rim.distances.append(arena, @sqrt((try others.nearest(point)).squared));
    }
    var bad: Spots = .empty;
    for (loops.values()) |*rim| {
        if (rim.mm <= review.config.limits.hole_mm) continue;
        if (others.points.len > 0 and space.percentile(rim.distances.items, 0.5) <= 0.006) {
            if (main) try review.rims.append(review.arena, rim.bounds.high[1] - rim.bounds.low[1]);
            continue;
        }
        rim.open = true;
        try bad.append(arena, .{ .point = rim.piece.center(), .amount = rim.mm });
    }
    for (points, 0..) |point, index| if (loops.getPtr(rims.root(index))) |rim| {
        if (rim.open) try review.mark(point);
    };
    try review.emit(name, "holes", number(bad.items.len), 0, "open rims", bad.items, "Close the opening or fit a part inside it.", false);
}
