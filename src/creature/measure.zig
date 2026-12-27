//! Ratios against the drawing. A convention, not a guess at anatomy:
//! eye* / nose* parts and the head and jaw bones. As with the drawing,
//! +Y is up, +Z is forward and the floor is y=0.
const std = @import("std");
const space = @import("space.zig");
const report = @import("report.zig");
const Dot = @import("surface.zig").Dot;
const Drawing = @import("places.zig").Drawing;
const Point = space.Point;
const number = space.number;
const equal = std.ascii.eqlIgnoreCase;

pub fn inspect(review: *report.Review, dots: []const Dot, parts: []const report.Part) !void {
    const arena = review.arena;
    var nose: ?space.Bounds = null;
    var eyes: std.ArrayList(space.Bounds) = .empty;
    for (parts) |part| {
        if (std.ascii.startsWithIgnoreCase(part.name, "eye")) try eyes.append(arena, part.bounds());
        if (nose == null and std.ascii.startsWithIgnoreCase(part.name, "nose")) nose = part.bounds();
    }
    if (eyes.items.len < 2 or dots.len == 0) return unavailable(review);
    var height: f64 = 0;
    var mid = space.zero;
    for (eyes.items) |eye| {
        mid = space.add(mid, eye.center());
        height += eye.high[1] - eye.low[1];
    }
    mid = space.scale(mid, 1 / number(eyes.items.len));
    height /= number(eyes.items.len);
    if (review.rims.items.len != 0) {
        height = 0;
        for (review.rims.items) |rim| height += rim;
        height /= number(review.rims.items.len);
    }
    var depth: std.ArrayList(f64) = .empty;
    for (review.body.vertices) |vertex| {
        if (equal(vertex.bone, "head") or equal(vertex.bone, "jaw")) try depth.append(arena, vertex.point[2]);
    }
    if (depth.items.len == 0) return unavailable(review);
    const front = space.percentile(depth.items, 0.7);
    var chin_points: std.ArrayList(f64) = .empty;
    for (review.body.vertices) |vertex| {
        if (vertex.point[2] > front and (equal(vertex.bone, "head") or equal(vertex.bone, "jaw"))) try chin_points.append(arena, vertex.point[1]);
    }
    if (chin_points.items.len == 0) return unavailable(review);
    const chin = space.percentile(chin_points.items, 0.01);
    const tips = try arena.alloc(f64, dots.len);
    var level: std.ArrayList(f64) = .empty;
    for (dots, tips) |sample, *tip| {
        tip.* = sample.tip[1];
        if (@abs(tip.* - mid[1]) < height * 0.5 and equal(try review.bone(sample.point), "head")) try level.append(arena, sample.tip[0]);
    }
    const top = space.percentile(tips, 0.998);
    const width = space.percentile(level.items, 0.99) - space.percentile(level.items, 0.01);
    if (width <= 1e-9 or top <= chin + 1e-9 or top <= 1e-9) return unavailable(review);
    const measured = &review.report.measured;
    measured.@"eye height / head width" = height / width;
    measured.@"distance between eyes / head width" = @abs(eyes.items[0].center()[0] - eyes.items[1].center()[0]) / width;
    measured.@"eyes above the chin / head height" = (mid[1] - chin) / (top - chin);
    measured.@"head height / whole height" = (top - chin) / top;
    if (nose) |box| measured.@"nose width / head width" = (box.high[0] - box.low[0]) / width;
    inline for (@typeInfo(Drawing).@"struct".field_names) |field| {
        if (@field(review.config.drawing, field)) |wanted| {
            if (@field(measured, field)) |*value| {
                value.* = @round(value.* * 1000) / 1000;
                const off = 100 * @abs(value.* / wanted - 1);
                if (off > review.config.limits.shape_off_pct) {
                    const place = if (std.mem.startsWith(u8, field, "nose")) nose.?.center() else mid;
                    try review.mark(place);
                    try review.emit("face", field, off, review.config.limits.shape_off_pct, "% off drawing", &.{.{ .point = place, .amount = value.*, .peak = wanted }}, "Compare the head and face proportions with the drawing.", true);
                }
            } else try review.skip("No nose part to compare with the drawing.");
        }
    }
}
fn unavailable(review: *report.Review) !void {
    inline for (@typeInfo(Drawing).@"struct".field_names) |field| if (@field(review.config.drawing, field) != null) return review.skip("Cannot compare the drawing. Check the eye parts, head weights, axes and UVs.");
}
