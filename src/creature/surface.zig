//! Sample the first UV set at 512 by 512 cell centres. A sample represents
//! the triangle's true area divided by its area in grid cells.
const std = @import("std");
const space = @import("space.zig");
const report = @import("report.zig");
const Point = space.Point;
const add = space.add;
const sub = space.sub;
const scale = space.scale;
const number = space.number;
pub const Dot = struct {
    point: Point,
    normal: Point,
    uv: [2]f64,
    cm2: f64,
    tip: Point,
    way: Point = space.zero,
    lean: f64 = 0,
    length: f64 = 0,
    thin: bool = false,
    jump: f64 = 0,
};
const side = 512;
const UV = [2]f64;
fn delta(left: UV, right: UV) UV {
    return .{ left[0] - right[0], left[1] - right[1] };
}
fn determinant(left: UV, right: UV) f64 {
    return left[0] * right[1] - left[1] * right[0];
}
// A cell centre on the diagonal of two triangles belongs to just one of
// them. Direct each edge in positive winding before the top-left test.
fn includesEdge(edge: UV, det: f64) bool {
    const top_left = edge[1] < 0 or (edge[1] == 0 and edge[0] > 0);
    return top_left == (det > 0);
}
fn cell(value: f64) usize {
    return @intFromFloat(std.math.clamp(value, 0, side));
}
pub fn spread(review: *report.Review) ![]Dot {
    const arena = review.arena;
    const used = try arena.alloc(u8, side * side);
    @memset(used, 0);
    var dots: std.ArrayList(Dot) = .empty;
    var budget: usize = 32_000_000;
    var overlap: report.Spots = .empty;
    for (review.body.faces) |face| {
        const first = review.body.vertices[face[0]];
        const second = review.body.vertices[face[1]];
        const third = review.body.vertices[face[2]];
        var low: [2]usize = undefined;
        var high: [2]usize = undefined;
        for (0..2) |axis| {
            low[axis] = cell(@ceil(@min(first.uv[axis], second.uv[axis], third.uv[axis]) * side - 0.5));
            high[axis] = cell(@floor(@max(first.uv[axis], second.uv[axis], third.uv[axis]) * side - 0.5) + 1);
        }
        const left = delta(second.uv, first.uv);
        const right = delta(third.uv, first.uv);
        const det = determinant(left, right);
        if (@abs(det) * side * side < 1e-9) continue;
        const cm2 = space.length(space.cross(sub(second.point, first.point), sub(third.point, first.point))) * 1e4 / (@abs(det) * side * side);
        const count = (high[0] - low[0]) * (high[1] - low[1]);
        if (count > budget) return error.TooManyUvCells;
        budget -= count;
        for (low[1]..high[1]) |row| for (low[0]..high[0]) |column| {
            const uv: UV = .{ (number(column) + 0.5) / side, (number(row) + 0.5) / side };
            const offset = delta(uv, first.uv);
            const next = delta(third.uv, second.uv);
            const first_weight = determinant(next, delta(uv, second.uv)) / det;
            const second_weight = determinant(offset, right) / det;
            const third_weight = determinant(left, offset) / det;
            if (@min(first_weight, second_weight, third_weight) < 0) continue;
            if ((first_weight == 0 and !includesEdge(next, det)) or
                (second_weight == 0 and !includesEdge(right, -det)) or
                (third_weight == 0 and !includesEdge(left, det))) continue;
            const point = add(add(scale(first.point, first_weight), scale(second.point, second_weight)), scale(third.point, third_weight));
            const normal = space.unit(add(add(scale(first.normal, first_weight), scale(second.normal, second_weight)), scale(third.normal, third_weight)));
            if (@min(first_weight, second_weight, third_weight) > 0.04) {
                const hits = &used[row * side + column];
                hits.* +|= 1;
                if (hits.* == 2) try overlap.append(arena, .{ .point = point });
            }
            if (dots.items.len >= 524288) return error.TooManyUvSamples;
            try dots.append(arena, .{ .point = point, .normal = normal, .uv = uv, .cm2 = cm2, .tip = point });
        };
    }
    if (dots.items.len == 0) {
        try review.skip("No usable UV cells. Unwrap the skin to check layout and fur.");
        return dots.items;
    }
    var covered: usize = 0;
    for (used) |value| covered += @intFromBool(value != 0);
    const percent = 100 * number(overlap.items.len) / number(@max(1, covered));
    const limits = review.config.limits;
    if (percent > limits.uv_overlap_pct) {
        for (overlap.items) |spot| try review.mark(spot.point);
        try review.emit(review.body.name, "picture layout used twice", percent, limits.uv_overlap_pct, "%", overlap.items, "Move overlapping islands apart so painting changes only one spot.", false);
    }
    const sizes = try arena.alloc(f64, dots.items.len);
    for (dots.items, sizes) |sample, *size| size.* = @sqrt(sample.cm2);
    const cutoff = space.percentile(sizes, 0.5) * limits.uv_thin_x;
    var thin: report.Spots = .empty;
    var area: f64 = 0;
    for (dots.items) |sample| {
        if (@sqrt(sample.cm2) <= cutoff) continue;
        area += sample.cm2;
        try thin.append(arena, .{ .point = sample.point, .amount = sample.cm2 });
    }
    if (area > 3) {
        try review.patches("skin with too few pixels", thin.items, 0.012, 3, "cm2", "Give these islands more room in the picture.", .coverage);
    }
    return dots.items;
}
