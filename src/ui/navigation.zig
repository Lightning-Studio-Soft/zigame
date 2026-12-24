//! **Focus, by position** (docs/UI.md → "Navigation").
//!
//! There is no tab order to author: the focus walks between widgets by where
//! they actually are, so a menu is navigable by keyboard and by gamepad the
//! moment its buttons exist, and moving one in the preview changes the walk
//! without anybody editing an index.
//!
//! `ui_up` looks for the nearest focusable widget whose centre is above this
//! one, and prefers the one that is also closest horizontally: the cost is the
//! distance along the axis plus **twice** the distance across it, so a button
//! straight up beats a nearer one off to the side. Nothing wraps — a walk off
//! the end stays put, which is what a person expects at the top of a list and
//! what a gamepad stick doing 60 presses a second needs.
//!
//! Pure over a laid-out node list, so every rule here is testable with no
//! window and the same function answers for the mouse (`hit`).
const std = @import("std");
const layout = @import("layout.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const Entity = sparse_set.Entity;
pub const Node = layout.Node;

/// Which way the walk goes.
pub const Direction = enum { up, down, left, right };

/// How much more an off-axis pixel costs than an on-axis one.
pub const cross_axis_weight: f32 = 2;

/// Half a pixel: under this two centres are on the same line, so a row of
/// buttons does not accidentally answer `ui_up`.
pub const same_line: f32 = 0.5;

/// Stepped frames a direction is held before it starts repeating: 0.4 s.
pub const repeat_delay_frames: u32 = 24;
/// Stepped frames between two repeats once it has: 0.15 s.
pub const repeat_interval_frames: u32 = 9;

/// **A held direction, as the steps it is worth.** One step the frame it goes
/// down, nothing while it stays down for `repeat_delay_frames`, then one step
/// every `repeat_interval_frames` — the rhythm of every console menu.
///
/// It exists because a direction is HELD, not tapped: a person's quickest
/// press on a d-pad or an arrow is four to seven frames, and a stick stays over
/// for as long as the thumb does. Walking one widget per frame the direction
/// was down skipped the whole menu on a stick push (live drive, 2026-09-24).
/// Counted in stepped frames, so a replay walks the same way every time.
pub const Repeat = struct {
    /// Frames each direction (`Direction` order) has been down, 0 when up.
    held: [4]u32 = @splat(0),

    /// Feed one stepped frame of which directions are down; answers which of
    /// them move the focus this frame.
    pub fn step(self: *Repeat, down: [4]bool) [4]bool {
        var fire: [4]bool = @splat(false);
        for (down, &self.held, &fire) |is_down, *frames, *out| {
            if (!is_down) {
                frames.* = 0;
                continue;
            }
            frames.* +|= 1;
            out.* = frames.* == 1 or (frames.* > repeat_delay_frames and
                (frames.* - repeat_delay_frames - 1) % repeat_interval_frames == 0);
        }
        return fire;
    }

    /// Forget what is held (Stop, a scene load).
    pub fn reset(self: *Repeat) void {
        self.held = @splat(0);
    }
};

/// The widget the focus starts on: the topmost focusable one, and the leftmost
/// of those — which is the first button of a centred menu.
pub fn first(nodes: []const Node) ?Entity {
    var best: ?Entity = null;
    var best_y: f32 = 0;
    var best_x: f32 = 0;
    for (nodes) |node| {
        if (!node.focusable) continue;
        const x = node.rect.x + node.rect.w / 2;
        const y = node.rect.y + node.rect.h / 2;
        if (best == null or y < best_y - same_line or (@abs(y - best_y) <= same_line and x < best_x)) {
            best = node.entity;
            best_y = y;
            best_x = x;
        }
    }
    return best;
}

/// Where the focus goes from `from` in `direction`, or null when there is
/// nothing that way (the walk then stays put).
pub fn move(nodes: []const Node, from: Entity, direction: Direction) ?Entity {
    const current = find(nodes, from) orelse return first(nodes);
    const cx = current.rect.x + current.rect.w / 2;
    const cy = current.rect.y + current.rect.h / 2;

    var best: ?Entity = null;
    var best_cost: f32 = std.math.floatMax(f32);
    for (nodes) |node| {
        if (!node.focusable or node.entity == from) continue;
        const x = node.rect.x + node.rect.w / 2;
        const y = node.rect.y + node.rect.h / 2;
        const along: f32 = switch (direction) {
            .up => cy - y,
            .down => y - cy,
            .left => cx - x,
            .right => x - cx,
        };
        if (along <= same_line) continue;
        const across: f32 = switch (direction) {
            .up, .down => @abs(x - cx),
            .left, .right => @abs(y - cy),
        };
        const cost = along + across * cross_axis_weight;
        // Ties go to the lower entity id, so two buttons at the same place
        // behave the same way twice.
        if (cost < best_cost or (cost == best_cost and best != null and node.entity < best.?)) {
            best = node.entity;
            best_cost = cost;
        }
    }
    return best;
}

/// The focusable widget under a point, or null. Walks the list backwards, so
/// the widget drawn LAST — the one on top — is the one that answers.
pub fn hit(nodes: []const Node, x: f32, y: f32) ?Entity {
    var index = nodes.len;
    while (index > 0) {
        index -= 1;
        const node = nodes[index];
        if (!node.focusable) continue;
        if (x < node.rect.x or x > node.rect.right()) continue;
        if (y < node.rect.y or y > node.rect.bottom()) continue;
        return node.entity;
    }
    return null;
}

/// Whether an entity is a focusable widget in this layout.
pub fn isFocusable(nodes: []const Node, entity: Entity) bool {
    const node = find(nodes, entity) orelse return false;
    return node.focusable;
}

fn find(nodes: []const Node, entity: Entity) ?Node {
    for (nodes) |node| {
        if (node.entity == entity) return node;
    }
    return null;
}

test {
    _ = @import("navigation_tests.zig");
}
