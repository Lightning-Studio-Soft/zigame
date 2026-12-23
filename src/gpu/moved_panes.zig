//! The see-through things that moved by themselves since the last frame, as rectangles
//! on the picture (docs/RENDERING.md → "Motion vectors" → "What has no surface").
//! Glass leaves no motion vector: behind its edge the picture's past is still the one
//! through the glass. Whether the light there is another one, `shaders/layer_change.wgsl`
//! asks for every texel, but a pane that stands still has edges that jump with the
//! frame's jitter too, so it has to be told where a pane moved.
const std = @import("std");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");

const Mat = math.Mat;

/// The most rectangles one frame has; more things than that share the last.
pub const most = 16;

/// Left, top, right and bottom, from 0 to 1.
pub const Rect = [4]f32;

/// A see-through thing: its box, and its place on this frame and on the last.
pub const Pane = struct {
    box: culling.Box,
    now: Mat,
    before: Mat,
    /// Its shape changes too: it moves wherever it stands.
    bends: bool = false,
};

pub const Rects = struct {
    items: [most]Rect = @splat(.{ 0, 0, 0, 0 }),
    count: usize = 0,

    /// Where `panes` are and were, on a picture of `width` by `height` pixels: one
    /// that is where it was on the screen, a windscreen before a driver, is not among
    /// them, however fast it goes.
    pub fn of(panes: []const Pane, view_proj: Mat, previous_view_proj: Mat, width: u32, height: u32) Rects {
        var rects = Rects{};
        const size = [2]f32{ @floatFromInt(@max(width, 1)), @floatFromInt(@max(height, 1)) };
        for (panes) |pane| {
            const now = cornersOf(pane.box, math.mul(pane.now, view_proj));
            const before = cornersOf(pane.box, math.mul(pane.before, previous_view_proj));
            if (!pane.bends and sameAs(&now, &before, size)) continue;
            // Behind what stands still its last place is looked for with this frame's
            // camera, and the last frame had it with its own.
            const stood = cornersOf(pane.box, math.mul(pane.before, view_proj));
            const rect = around(&.{ now, before, stood }, size) orelse continue;
            if (rects.count < most) {
                rects.items[rects.count] = rect;
                rects.count += 1;
            } else rects.items[most - 1] = joined(rects.items[most - 1], rect);
        }
        return rects;
    }
};

/// A box's corners on the picture, from 0 to 1, or null with one behind the camera.
const Corners = ?[8][2]f32;

fn cornersOf(box: culling.Box, clip_from_box: Mat) Corners {
    var corners: [8][2]f32 = undefined;
    for (&corners, 0..) |*corner, index| {
        const at = math.vec4(
            if (index & 1 != 0) box.max[0] else box.min[0],
            if (index & 2 != 0) box.max[1] else box.min[1],
            if (index & 4 != 0) box.max[2] else box.min[2],
            1,
        );
        const clip = math.mul(at, clip_from_box);
        if (!(clip[3] > 1e-4)) return null;
        corner.* = .{ clip[0] / clip[3] * 0.5 + 0.5, 0.5 - clip[1] / clip[3] * 0.5 };
    }
    return corners;
}

/// Whether no corner moved by half a pixel.
fn sameAs(now: *const Corners, before: *const Corners, size: [2]f32) bool {
    const here = now.* orelse return false;
    const there = before.* orelse return false;
    for (here, there) |one, other| for (0..2) |axis| {
        if (!(@abs(one[axis] - other[axis]) * size[axis] < 0.5)) return false;
    };
    return true;
}

/// What holds all of them and two pixels more; null off the picture.
fn around(places: []const Corners, size: [2]f32) ?Rect {
    var rect = Rect{ 1, 1, 0, 0 };
    for (places) |place| {
        const corners = place orelse return .{ 0, 0, 1, 1 };
        for (corners) |corner| for (0..2) |axis| {
            rect[axis] = @min(rect[axis], corner[axis] - 2 / size[axis]);
            rect[axis + 2] = @max(rect[axis + 2], corner[axis] + 2 / size[axis]);
        };
    }
    for (0..2) |axis| {
        rect[axis] = @max(rect[axis], 0);
        rect[axis + 2] = @min(rect[axis + 2], 1);
        if (!(rect[axis] < rect[axis + 2])) return null;
    }
    return rect;
}

fn joined(one: Rect, other: Rect) Rect {
    return .{ @min(one[0], other[0]), @min(one[1], other[1]), @max(one[2], other[2]), @max(one[3], other[3]) };
}

test {
    _ = @import("moved_panes_tests.zig");
}
