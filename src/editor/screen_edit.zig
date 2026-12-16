//! Screen manipulation uses the exact rectangles the game's layout paints.
//! Coordinates entering this module are physical pixels, relative to the preview.
const std = @import("std");
const ui = @import("../ui/layout.zig");
const common = @import("../components/ui_common.zig");
const components = @import("../components/mod.zig");

pub const grid_step: f32 = 16;
pub const handle_radius: f32 = 7;
pub const Point = [2]f32;

pub fn contains(rect: ui.Rect, point: Point) bool {
    return point[0] >= rect.x and point[0] < rect.right() and point[1] >= rect.y and point[1] < rect.bottom();
}

pub fn pick(nodes: []const ui.Node, point: Point) ?u32 {
    var index = nodes.len;
    while (index > 0) {
        index -= 1;
        if (contains(nodes[index].rect, point)) return nodes[index].entity;
    }
    return null;
}

pub fn find(nodes: []const ui.Node, entity: u32) ?usize {
    for (nodes, 0..) |node, index| if (node.entity == entity) return index;
    return null;
}

pub fn resizeHandle(rect: ui.Rect) ui.Rect {
    return .{ .x = rect.right() - handle_radius, .y = rect.bottom() - handle_radius, .w = handle_radius * 2, .h = handle_radius * 2 };
}

pub fn parentRect(nodes: []const ui.Node, index: usize) ui.Rect {
    return nodes[nodes[index].parent orelse return nodes[index].rect].content;
}

pub fn parentFlow(world: *const ui.World, nodes: []const ui.Node, index: usize) common.Layout {
    const parent = nodes[index].parent orelse return .absolute;
    const panel = world.getComponent(nodes[parent].entity, components.Panel) orelse return .absolute;
    return panel.layout;
}

pub fn anchorArea(nodes: []const ui.Node, index: usize, box: ui.Box, theme: *const ui.Theme, scale: f32) ui.Rect {
    const parent = parentRect(nodes, index);
    return if (box.safe_area) parent.inset(theme.safe_area_x * scale, theme.safe_area_y * scale) else parent;
}

pub fn anchorPoint(area: ui.Rect, anchor: ui.Anchor) Point {
    // Keep the handle visible even when the parent fills the preview.
    // A tiny or collapsed parent has no room for a full handle: centre it
    // there instead of constructing an inverted clamp range.
    const width = @max(0, area.w);
    const height = @max(0, area.h);
    const inset_x = @min(handle_radius, width / 2);
    const inset_y = @min(handle_radius, height / 2);
    return .{ std.math.clamp(area.x + width * anchor.fractionX(), area.x + inset_x, area.x + width - inset_x), std.math.clamp(area.y + height * anchor.fractionY(), area.y + inset_y, area.y + height - inset_y) };
}

pub fn pickAnchor(area: ui.Rect, point: Point) ?ui.Anchor {
    inline for (std.meta.tags(ui.Anchor)) |anchor| {
        const handle = anchorPoint(area, anchor);
        if (@abs(point[0] - handle[0]) <= handle_radius and @abs(point[1] - handle[1]) <= handle_radius) return anchor;
    }
    return null;
}

/// The same widget, pinned to `anchor` instead, and left where it is — to
/// the nearest whole authored pixel (docs/UI.md -> "Units, and whole pixels").
pub fn reanchor(box: ui.Box, anchor: ui.Anchor, area: ui.Rect, flow: common.Layout, scale: f32) ui.Box {
    var result = box;
    if (flow != .row) result.offset[0] = @round(result.offset[0] + (box.anchor.fractionX() - anchor.fractionX()) * area.w / scale);
    if (flow != .column) result.offset[1] = @round(result.offset[1] + (box.anchor.fractionY() - anchor.fractionY()) * area.h / scale);
    result.anchor = anchor;
    return result;
}

pub const Drag = struct {
    entity: u32,
    kind: ui.Kind,
    start: Point,
    box: ui.Box,
    rect: ui.Rect,
    parent: ui.Rect,
    flow: common.Layout,
    scale: f32,
    resizing: bool = false,
    changed: bool = false,

    pub fn update(self: Drag, point: Point, snap: bool) ui.Box {
        var result = self.box;
        const delta: Point = .{ (point[0] - self.start[0]) / self.scale, (point[1] - self.start[1]) / self.scale };
        if (!self.resizing) {
            for (0..2) |axis| result.offset[axis] = snapped(self.box.offset[axis] + delta[axis], snap);
        } else {
            const old: Point = .{ self.rect.w / self.scale, self.rect.h / self.scale };
            const pivot: Point = .{ if (self.flow == .row) 0.5 else self.box.pivot.fractionX(), if (self.flow == .column) 0.5 else self.box.pivot.fractionY() };
            const parent: Point = .{ self.parent.w / self.scale, self.parent.h / self.scale };
            for (0..2) |axis| {
                const size = @max(8, snapped(old[axis] + delta[axis], snap));
                const mode = if (axis == 0) self.box.width_mode else self.box.height_mode;
                result.size[axis] = if (mode == .percent and parent[axis] > 0) tenths(size * 100 / parent[axis]) else size;
                result.offset[axis] = @round(self.box.offset[axis] + (size - old[axis]) * pivot[axis]);
            }
        }
        return result;
    }
};

/// An authored length: the nearest multiple of the grid with Ctrl held, else
/// the nearest WHOLE authored pixel. A physical pixel is `1080 / height` of an
/// authored one, so an unrounded drag at 175 % wrote `offset [63.144836,
/// 291.7727]` into `ui/title.json` (live drive, 2026-09-24).
fn snapped(value: f32, snap: bool) f32 {
    return if (snap) @round(value / grid_step) * grid_step else @round(value);
}

/// A percent lane to a tenth of a percent: fine enough to follow the pointer
/// (a tenth of 1920 is two pixels), coarse enough to read in a file.
fn tenths(percent: f32) f32 {
    return @round(percent * 10) / 10;
}

/// Partial component update: the ops layer owns validation, persistence and undo.
pub fn fieldsJson(box: ui.Box, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"anchor\":\"{s}\",\"offset\":[{d},{d}],\"size\":[{d},{d}]}}", .{ @tagName(box.anchor), box.offset[0], box.offset[1], box.size[0], box.size[1] });
}

test "resize preserves percent units and the opposite corner under a centred pivot" {
    const drag: Drag = .{ .entity = 1, .kind = .panel, .start = .{ 0, 0 }, .box = .{ .size = .{ 50, 50 }, .width_mode = .percent, .height_mode = .percent }, .rect = .{ .w = 200, .h = 100 }, .parent = .{ .w = 400, .h = 200 }, .flow = .absolute, .scale = 0.5, .resizing = true };
    const box = drag.update(.{ 40, 20 }, false);
    try std.testing.expectEqual(@as(f32, 60), box.size[0]);
    try std.testing.expectEqual(@as(f32, 60), box.size[1]);
    try std.testing.expectEqual(@as(f32, 40), box.offset[0]);
    try std.testing.expectEqual(@as(f32, 20), box.offset[1]);
}

test "anchor handles stay valid when their parent is smaller than a handle" {
    inline for (std.meta.tags(ui.Anchor)) |anchor| {
        try std.testing.expectEqual(Point{ 13, 22 }, anchorPoint(.{ .x = 10, .y = 20, .w = 6, .h = 4 }, anchor));
        try std.testing.expectEqual(Point{ 0, 0 }, anchorPoint(.{}, anchor));
    }
}

test "anchors preserve position and respect a flow panel's main axis" {
    const area: ui.Rect = .{ .w = 400, .h = 200 };
    const box = reanchor(.{}, .bottom_right, area, .column, 0.5);
    try std.testing.expectEqual(@as(f32, -400), box.offset[0]);
    try std.testing.expectEqual(@as(f32, 0), box.offset[1]);
}
