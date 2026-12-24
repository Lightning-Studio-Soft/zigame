//! **Where a painter draws what moves** (docs/UI.md -> "Movement"). The layout's nodes say
//! where everything stands at rest, and stay as they are: a press and a check go by them.
//! Here the copies a frame is painted from are told how big, how far away and how faint
//! each of them is now (`layout.Drawn`), a widget with everything in it.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const layout = @import("layout.zig");
const motion_layout = @import("motion_layout.zig");
const motions_mod = @import("motions.zig");

const Drawn = layout.Drawn;
const Motion = motions_mod.Motion;
const Motions = motions_mod.Motions;
const Node = layout.Node;
const Rect = layout.Rect;
const Shift = motions_mod.Shift;

/// Move `drawn`, the copies of the nodes `rest` of one screen, to where they are in this
/// frame. `scale` is how many pixels one at 1080p is.
pub fn apply(world: *const World, motions: *const Motions, rest: []const Node, drawn: []Node, scale: f32) void {
    if (!motions.is_moving) return;
    for (rest, 0..) |*node, index| {
        if (node.part != .none) continue;
        const track = motions.trackOf(.{ .entity = node.entity, .row = node.row }) orelse continue;
        const motion = world.getComponent(node.entity, Motion) orelse continue;
        const end = endOf(rest, index);
        const group = Group{ .rest = rest, .drawn = drawn, .scale = scale };
        group.move(index, end, motions.shiftOf(track, motion, null));
        if (!movesEach(motion)) continue;
        // What is right on a screen is as deep as the screen itself.
        const inside = if (node.kind == .screen) node.depth else node.depth + 1;
        var place: u32 = 0;
        var at = index + 1;
        while (at < end) {
            if (rest[at].depth != inside or !motion_layout.isOneOf(node, &rest[at])) {
                at += 1;
                continue;
            }
            const next = @min(endOf(rest, at), end);
            group.move(at, next, motions.shiftOf(track, motion, place));
            place += 1;
            at = next;
        }
    }
}

fn movesEach(motion: *const Motion) bool {
    for (motion.getMoves()) |*move| if (move.each > 0) return true;
    return false;
}

/// Where a widget and all that is in it ends among the nodes: they come right after it and
/// are deeper. The ring round a row lies over the row and goes with it, and all there is
/// goes with the screen.
fn endOf(nodes: []const Node, index: usize) usize {
    const own = &nodes[index];
    var end = index + 1;
    while (end < nodes.len) : (end += 1) {
        const node = &nodes[end];
        if (node.over != own.over) break;
        if (node.depth > own.depth or own.kind == .screen) continue;
        if (own.part == .row and node.part == .row_ring and node.row == own.row) continue;
        break;
    }
    return end;
}

const Group = struct {
    rest: []const Node,
    drawn: []Node,
    scale: f32,

    /// What a movement does to a widget, about its middle. A screen's own is the window's,
    /// and what it darkens goes on covering all of that.
    fn move(self: *const Group, from: usize, end: usize, shift: Shift) void {
        if (shift.isRest()) return;
        const box = self.rest[from].rect;
        const middle = [2]f32{ box.x + box.w / 2, box.y + box.h / 2 };
        var by: [2]f32 = undefined;
        for (&by, shift.by, middle) |*out, pixels, about| {
            // Whole pixels, or the letters would swim on their way.
            const away = pixels * self.scale;
            out.* = if (shift.size == 1) @round(away) else away + about * (1 - shift.size);
        }
        const own = Drawn{ .zoom = shift.size, .by = by, .seen = shift.seen };
        const seen_in = self.drawn[from].clip;
        const limit = self.rest[from].clip;
        for (self.rest[from..end], self.drawn[from..end]) |*at_rest, *node| {
            if (at_rest.kind == .screen) {
                node.drawn.seen *= own.seen;
                continue;
            }
            const before = node.drawn;
            node.drawn = (Drawn{
                .zoom = before.zoom * own.zoom,
                .by = .{ own.by[0] * before.zoom + before.by[0], own.by[1] * before.zoom + before.by[1] },
                .seen = before.seen * own.seen,
            }).bounded();
            // What cuts the widget itself stays where it is, and what cuts something in
            // it goes along.
            if (at_rest.clip) |clip| {
                node.clip = if (std.meta.eql(at_rest.clip, limit)) seen_in else layout.seenThrough(seen_in, node.drawn.of(clip));
            }
        }
    }
};

test {
    _ = @import("motion_paint_tests.zig");
}
