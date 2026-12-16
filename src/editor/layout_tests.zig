//! Tests for `layout.zig` — the pixel-grid arithmetic every editor padding,
//! border and cell width goes through. Pure numbers: no window, no frame.
const std = @import("std");
const layout = @import("layout.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// What the `snapped` lint rule allows, in physical pixels.
const snap_tolerance: f32 = 0.01;

fn isWholePhysical(logical: f32, scale: f32) bool {
    const physical = logical * scale;
    return @abs(physical - @round(physical)) <= snap_tolerance;
}

test "snapAt leaves a length alone when it is already on the grid" {
    try expectEqual(@as(f32, 12), layout.snapAt(12, 1));
    try expectEqual(@as(f32, 12), layout.snapAt(12, 1.75));
    try expectEqual(@as(f32, 12), layout.snapAt(12, 2));
    try expectEqual(@as(f32, 0), layout.snapAt(0, 1.75));
}

test "snapAt puts a one-pixel border on a whole physical pixel at 175 percent" {
    // 1 × 1.75 is 1.75 physical pixels: two grey rows instead of one dark one.
    try expect(!isWholePhysical(1, 1.75));
    const snapped = layout.snapAt(1, 1.75);
    try expect(isWholePhysical(snapped, 1.75));
    try expectApproxEqAbs(@as(f32, 2.0 / 1.75), snapped, 1e-6);
}

test "snapAt lands every scale of every length on a whole pixel" {
    const scales = [_]f32{ 1, 1.25, 1.5, 1.75, 2, 2.5, 3 };
    const lengths = [_]f32{ 0.5, 1, 2, 3, 6, 11, 12, 18, 22, 28, 61.25, 82.333, 208.5 };
    for (scales) |scale| {
        for (lengths) |length| {
            const snapped = layout.snapAt(length, scale);
            try expect(isWholePhysical(snapped, scale));
            // …and it is still recognisably the length that was asked for.
            try expect(@abs(snapped - length) <= 1 / scale);
        }
    }
}

test "a hairline never rounds away to nothing" {
    // Half a logical pixel at scale 1 would round to zero and vanish.
    const thin = layout.snapAt(0.4, 1);
    try expect(thin > 0);
    try expect(isWholePhysical(thin, 1));
    const negative = layout.snapAt(-0.4, 1);
    try expect(negative < 0);
}

test "snapAt answers the length unchanged when the scale is not a number" {
    try expectEqual(@as(f32, 7), layout.snapAt(7, 0));
    try expectEqual(@as(f32, 7), layout.snapAt(7, -1));
    try expect(std.math.isNan(layout.snapAt(std.math.nan(f32), 1.75)));
}

test "cellEdges puts every lane boundary on a physical pixel and still fills the span" {
    const scales = [_]f32{ 1, 1.75, 2 };
    const spans = [_]f32{ 251, 183.5, 96, 320 };
    for (scales) |scale| {
        for (spans) |span| {
            for ([_]usize{ 2, 3, 4 }) |count| {
                var offsets: [5]f32 = undefined;
                layout.cellEdges(&offsets, span, count, scale);
                try expectEqual(@as(f32, 0), offsets[0]);
                for (offsets[0 .. count + 1]) |edge| try expect(isWholePhysical(edge, scale));
                // Monotonic, and the last one IS the span (snapped), so the
                // lanes fill the row rather than leaving a ragged tail.
                for (1..count + 1) |index| try expect(offsets[index] > offsets[index - 1]);
                try expectEqual(layout.snapAt(span, scale), offsets[count]);
                // Every lane within one physical pixel of every other: three
                // lanes of a vector have to READ as one value.
                var narrowest: f32 = std.math.floatMax(f32);
                var widest: f32 = 0;
                for (1..count + 1) |index| {
                    const wide = offsets[index] - offsets[index - 1];
                    narrowest = @min(narrowest, wide);
                    widest = @max(widest, wide);
                }
                try expect(widest - narrowest <= 1 / scale + 1e-4);
            }
        }
    }
}

test "snapSplitRatio puts the pane boundary on a physical pixel" {
    const total: f32 = 1400;
    const handle: f32 = 4;
    for ([_]f32{ 1, 1.75, 2 }) |scale| {
        for ([_]f32{ 0.2, 0.3, 0.30001, 0.38, 0.617 }) |ratio| {
            const snapped = layout.snapSplitRatio(ratio, total, handle, scale);
            // What `PanedWidget.rectFor` gives the first pane.
            const first = (total - handle) * snapped;
            try expect(isWholePhysical(first, scale));
            // …and it is still the split that was asked for, to within a pixel.
            try expect(@abs(first - (total - handle) * ratio) <= 1 / scale);
        }
    }
}

test "snapSplitRatio leaves a window too small to split alone" {
    try expectEqual(@as(f32, 0.3), layout.snapSplitRatio(0.3, 4, 4, 1.75));
    try expectEqual(@as(f32, 0.3), layout.snapSplitRatio(0.3, 0, 4, 1.75));
}

test "cellEdges of no cells writes nothing and does not trap" {
    var offsets: [5]f32 = @splat(-1);
    layout.cellEdges(&offsets, 100, 0, 1.75);
    try expectEqual(@as(f32, -1), offsets[0]);
}
