const std = @import("std");
const math = @import("../math/vec.zig");
const moved_panes = @import("moved_panes.zig");

const Rects = moved_panes.Rects;
const Pane = moved_panes.Pane;
const box = @import("culling.zig").Box{ .min = .{ -0.5, -0.5, 0 }, .max = .{ 0.5, 0.5, 0 } };

/// Two metres to the picture's side, straight on.
const flat = math.mul(math.identity(), math.scalingV(math.vec3(1, 1, 0.1)));

fn at(x: f32) math.Mat {
    return math.translationV(math.vec3(x, 0, 0));
}

test "moved panes: a pane that moved is marked where it is and where it was" {
    const rects = Rects.of(&.{.{ .box = box, .now = at(0.2), .before = at(0) }}, flat, flat, 100, 100);
    try std.testing.expectEqual(@as(usize, 1), rects.count);
    for ([4]f32{ 0.23, 0.23, 0.87, 0.77 }, rects.items[0]) |expected, found| try std.testing.expectApproxEqAbs(expected, found, 1e-4);
}

test "moved panes: one that stands, or goes along with the camera, is not marked" {
    const drives = math.mul(at(-3), flat);
    const panes = [_]Pane{ .{ .box = box, .now = at(0), .before = at(0) }, .{ .box = box, .now = at(3), .before = at(3) } };
    try std.testing.expectEqual(@as(usize, 0), Rects.of(&panes, flat, flat, 100, 100).count);
    try std.testing.expectEqual(@as(usize, 0), Rects.of(&.{.{ .box = box, .now = at(3), .before = at(0) }}, drives, flat, 100, 100).count);
    // One that bends moves where it stands.
    try std.testing.expectEqual(@as(usize, 1), Rects.of(&.{.{ .box = box, .now = at(0), .before = at(0), .bends = true }}, flat, flat, 100, 100).count);
}

test "moved panes: off the picture there is none, behind the camera it may be anywhere, and too many share a place" {
    try std.testing.expectEqual(@as(usize, 0), Rects.of(&.{.{ .box = box, .now = at(9), .before = at(8) }}, flat, flat, 100, 100).count);
    var behind = flat;
    behind[3][3] = -1;
    const anywhere = Rects.of(&.{.{ .box = box, .now = at(0.2), .before = at(0) }}, behind, flat, 100, 100);
    try std.testing.expectEqual(moved_panes.Rect{ 0, 0, 1, 1 }, anywhere.items[0]);
    var many: [20]Pane = undefined;
    for (&many, 0..) |*pane, index| pane.* = .{ .box = .{ .min = .{ -0.01, -0.01, 0 }, .max = .{ 0.01, 0.01, 0 } }, .now = at(@as(f32, @floatFromInt(index)) * 0.04), .before = at(@as(f32, @floatFromInt(index)) * 0.04 - 0.02) };
    const rects = Rects.of(&many, flat, flat, 100, 100);
    try std.testing.expectEqual(moved_panes.most, rects.count);
    // The last holds what the others have no place for.
    try std.testing.expect(rects.items[moved_panes.most - 1][2] > 0.87);
    try std.testing.expect(rects.items[moved_panes.most - 1][0] < 0.8);
}
