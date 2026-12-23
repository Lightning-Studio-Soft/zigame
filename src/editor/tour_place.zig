//! **Where a bubble of the tour goes**: pure arithmetic, a target, the room and
//! the bubble's size in, a rect and an arrow out. The drawing is `tour.zig`'s,
//! and `tour_tests.zig` holds the numbers.
//!
//! A bubble sits beside the control it is about and never on it: the sides a
//! step asks for first, then the other sides, then a corner of the room, then over
//! the control's edge. Only a target bigger than the bubble itself (the picture, a
//! sheet that fills the window) has the bubble inside it, at its bottom edge.
//!
//! A conversation with a card that waits for an answer is no room for a bubble:
//! that is what is right of it (`rightOf`), whatever the bubble is about.
const std = @import("std");

/// Widest a bubble gets, logical pixels: what fits over the chat at its
/// narrowest (`Shell.chat_min_width`), so a control of a sheet that fills
/// the smallest window is still pointed at from beside it.
pub const bubble_width: f32 = 304;
/// The first frame's height, before dvui has measured the content.
pub const estimated_height: f32 = 150;
/// How far the bubble stays from the edge of the room it has.
pub const edge_margin: f32 = 8;
/// The gap between a bubble and its target, which the arrow spans.
pub const arrow_size: f32 = 8;
/// Half the arrow's base.
pub const arrow_half_base: f32 = 8;

/// A rectangle in logical pixels.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn centerX(self: Rect) f32 {
        return self.x + self.w / 2;
    }

    pub fn centerY(self: Rect) f32 {
        return self.y + self.h / 2;
    }

    /// How much area the two share.
    pub fn shared(self: Rect, other: Rect) f32 {
        const width = @min(self.right(), other.right()) - @max(self.x, other.x);
        const height = @min(self.bottom(), other.bottom()) - @max(self.y, other.y);
        return @max(0, width) * @max(0, height);
    }

    /// Whether the two share any area (touching is not overlapping).
    pub fn overlaps(self: Rect, other: Rect) bool {
        return self.x < other.right() and other.x < self.right() and
            self.y < other.bottom() and other.y < self.bottom();
    }

    /// Whether `other` lies wholly inside this one, within `slack`.
    pub fn contains(self: Rect, other: Rect, slack: f32) bool {
        return other.x >= self.x - slack and other.y >= self.y - slack and
            other.right() <= self.right() + slack and other.bottom() <= self.bottom() + slack;
    }
};

/// Which side of its target a bubble sits on.
pub const Side = enum {
    above,
    below,
    left,
    right,
    /// On the target itself, at its bottom edge (a target much bigger than
    /// the bubble: the picture).
    inside,
    /// In a corner of the room, clear of a target that leaves no side free.
    corner,
    /// Over no more than the edge of a target that leaves no corner free either.
    edge,
    /// The target is not on screen: the middle of the room, or where the bubble
    /// was while it still had one (`stay`), no arrow.
    centred,

    pub fn hasArrow(self: Side) bool {
        return switch (self) {
            .above, .below, .left, .right => true,
            .inside, .corner, .edge, .centred => false,
        };
    }
};

/// **The part of `bounds` right of `taken`**, which a bubble leaves in sight. It
/// may come up to it within a pixel: the two are rounded each its own way.
pub fn rightOf(taken: Rect, bounds: Rect) Rect {
    const left = @max(bounds.x, taken.right() - 1 - edge_margin);
    return .{ .x = left, .y = bounds.y, .w = @max(0, bounds.right() - left), .h = bounds.h };
}

/// The order a bubble tries the sides in when its step asks for none.
pub const any_side = [_]Side{ .below, .above, .left, .right };

/// Where a bubble goes.
pub const Placement = struct {
    /// The bubble, without its arrow.
    bubble: Rect,
    side: Side,
    /// The arrow's tip, ON the target's edge (meaningless without an arrow).
    tip_x: f32 = 0,
    tip_y: f32 = 0,
};

/// **Place a `width x height` bubble next to `target` inside `bounds`**, trying
/// `sides` in order, then the others. A side fits when the whole bubble lies
/// inside `bounds` (less `edge_margin`) without covering the target, and its
/// arrow meets it; along the other axis the bubble centres on the target and
/// slides to stay in bounds, and the arrow's tip follows the target's centre as
/// far as the bubble's straight edge allows. No side fits: a corner the target
/// leaves free, or for a target left of the room the room's left edge, at its
/// height; else over the target's edge, and when that hides much of it as well,
/// over its lower end. No target: the middle of `bounds`.
pub fn place(target: ?Rect, bounds: Rect, width: f32, height: f32, sides: []const Side) Placement {
    const room: Rect = .{
        .x = bounds.x + edge_margin,
        .y = bounds.y + edge_margin,
        .w = @max(0, bounds.w - 2 * edge_margin),
        .h = @max(0, bounds.h - 2 * edge_margin),
    };
    const centred: Placement = .{
        .bubble = .{
            .x = room.x + @max(0, (room.w - width) / 2),
            .y = room.y + @max(0, (room.h - height) / 2),
            .w = width,
            .h = height,
        },
        .side = .centred,
    };
    const aim = target orelse return centred;
    for (sides) |side| {
        if (beside(side, aim, bounds, room, width, height)) |found| return found;
    }
    for (any_side) |side| {
        if (std.mem.indexOfScalar(Side, sides, side) != null) continue;
        if (beside(side, aim, bounds, room, width, height)) |found| return found;
    }
    if (aim.right() <= room.x) return .{ .side = .corner, .bubble = .{
        .x = room.x,
        .y = slide(aim.centerY() - height / 2, room.y, room.bottom() - height),
        .w = width,
        .h = height,
    } };
    if (width <= room.w and height <= room.h) {
        const corners = [_][2]f32{
            .{ room.x, room.bottom() - height },
            .{ room.x, room.y },
            .{ room.right() - width, room.bottom() - height },
            .{ room.right() - width, room.y },
        };
        for (corners) |corner| {
            const bubble: Rect = .{ .x = corner[0], .y = corner[1], .w = width, .h = height };
            if (!bubble.overlaps(aim)) return .{ .bubble = bubble, .side = .corner };
        }
    }
    // Over a part of it, then: at its lower end, as inside the picture, or for a
    // control smaller than the bubble at the end of the room that hides less of it.
    const low = @max(room.y, room.bottom() - height);
    const over = beside(.inside, aim, bounds, room, width, height) orelse lower: {
        const small = aim.w < width or aim.h < height;
        var at_end = centred;
        at_end.bubble.y = if (small and covered(aim, room.y, height) < covered(aim, low, height)) room.y else low;
        break :lower at_end;
    };
    // Beside it but for its edge, when that hides far less: a block of settings has
    // a margin there.
    const level = slide(aim.centerY() - height / 2, room.y, room.bottom() - height);
    const along = slide(aim.centerX() - width / 2, room.x, room.right() - width);
    for ([_][2]f32{ .{ room.x, level }, .{ room.right() - width, level }, .{ along, room.y }, .{ along, low } }) |at| {
        const bubble: Rect = .{ .x = at[0], .y = at[1], .w = width, .h = height };
        if (4 * bubble.shared(aim) < over.bubble.shared(aim)) return .{ .bubble = bubble, .side = .edge };
    }
    return over;
}

/// As much of a control as tells what it is, across its shorter side.
const least_in_sight: f32 = 24;

/// Whether `bubble` leaves too little of `target` in sight to tell what it is: the
/// shorter side of the biggest part beside it, above it or under it counts.
pub fn hides(bubble: Rect, target: Rect) bool {
    if (!bubble.overlaps(target)) return false;
    const beside_it = @max(bubble.x - target.x, target.right() - bubble.right());
    const over_it = @max(bubble.y - target.y, target.bottom() - bubble.bottom());
    const left = @max(@min(beside_it, target.h), @min(over_it, target.w));
    return left < @min(least_in_sight, @min(target.w, target.h)) - 0.5;
}

/// How much of `aim`'s height a bubble from `top` down lies over.
fn covered(aim: Rect, top: f32, height: f32) f32 {
    return @max(0, @min(aim.bottom(), top + height) - @max(aim.y, top));
}

/// **A bubble whose control went out of sight** (scrolled away by hand): where it
/// was (`last`), as far as `bounds` allow, pointing at nothing.
pub fn stay(last: Rect, bounds: Rect, width: f32, height: f32) Placement {
    return .{ .side = .centred, .bubble = .{
        .x = slide(last.x, bounds.x + edge_margin, bounds.right() - edge_margin - width),
        .y = slide(last.y, bounds.y, bounds.bottom() - height),
        .w = width,
        .h = height,
    } };
}

/// The bubble on one side of `aim`, or null where it does not fit there.
fn beside(side: Side, aim: Rect, bounds: Rect, room: Rect, width: f32, height: f32) ?Placement {
    switch (side) {
        .above, .below => {
            const y = if (side == .above) aim.y - arrow_size - height else aim.bottom() + arrow_size;
            // A bubble under a target ABOVE the room (the title bar's agent
            // caption) may start at the room's very top: its arrow spans the
            // margin, up to the target. One over a target BELOW it (the status
            // strip) may end at the room's very bottom.
            const top = if (side == .below) bounds.y else room.y;
            const bottom = if (side == .above) bounds.bottom() else room.bottom();
            if (y < top or y + height > bottom) return null;
            const x = slide(aim.centerX() - width / 2, room.x, room.right() - width);
            const tip = slide(aim.centerX(), x + arrow_reach, x + width - arrow_reach);
            if (tip < aim.x or tip > aim.right()) return null;
            return .{
                .bubble = .{ .x = x, .y = y, .w = width, .h = height },
                .side = side,
                .tip_x = tip,
                .tip_y = if (side == .above) aim.y else aim.bottom(),
            };
        },
        .left, .right => {
            const x = if (side == .left) aim.x - arrow_size - width else aim.right() + arrow_size;
            if (x < room.x or x + width > room.right()) return null;
            const y = slide(aim.centerY() - height / 2, room.y, room.bottom() - height);
            const tip = slide(aim.centerY(), y + arrow_reach, y + height - arrow_reach);
            if (tip < aim.y or tip > aim.bottom()) return null;
            return .{
                .bubble = .{ .x = x, .y = y, .w = width, .h = height },
                .side = side,
                .tip_x = if (side == .left) aim.x else aim.right(),
                .tip_y = tip,
            };
        },
        .inside => {
            if (aim.w < width + 2 * edge_margin or aim.h < height + 2 * edge_margin) return null;
            const x = slide(aim.centerX() - width / 2, @max(room.x, aim.x + edge_margin), @min(room.right(), aim.right() - edge_margin) - width);
            const y = aim.bottom() - edge_margin - height;
            if (y < room.y or y + height > room.bottom()) return null;
            return .{ .bubble = .{ .x = x, .y = y, .w = width, .h = height }, .side = .inside };
        },
        .corner, .edge, .centred => return null,
    }
}

/// How far from the bubble's corner the arrow's centre may come: the corner's
/// radius plus half the base, so the arrow always meets a straight edge.
pub const arrow_reach: f32 = 12 + arrow_half_base;

/// `value` kept inside `[low, high]`; when the range is empty (the bubble is
/// wider than the room) the low end wins, so the bubble starts at the edge.
pub fn slide(value: f32, low: f32, high: f32) f32 {
    if (high < low) return low;
    return std.math.clamp(value, low, high);
}
