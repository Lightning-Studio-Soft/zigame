//! **A list that follows its newest line only while the person is at its end.**
//!
//! The log drawer used to put its scroll offset at the bottom every frame, so
//! a person who scrolled up to read an older line was pulled straight back
//! down by the next one. A terminal and an IDE's output panel do it the other
//! way: the list follows while you are at the bottom, stays where you put it
//! once you scroll up (by the wheel, the scroll bar or a key), and follows
//! again when you scroll back down or press "Jump to latest".
//!
//! The rule reads only the scroll offset, so it does not care which input
//! moved it: the offset this list was left at last frame is remembered, and an
//! offset smaller than that, away from the end, is the person scrolling up.
//! Content that GREW since last frame moves the end, not the offset, so a list
//! that is following keeps following while lines arrive.
//!
//! Two things more would move a list under a person who holds it still:
//!
//! - **A hand on the thumb.** dvui reads the thumb as a share of the whole
//!   list, so each line that arrives makes the same place another line, and a
//!   hand that trembles sends the list on. Here the bar is frozen as the hand
//!   took it and moves between the top and the end of that moment
//!   (`transcript_scroll.Grab`); what arrives waits below.
//! - **A list that drops its oldest lines** (the log keeps 200, a command's
//!   output 400): each line that leaves at the top pulls the rest up. `lost`
//!   says how much left, and the place being read goes up with its lines.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const transcript_scroll = @import("transcript_scroll.zig");

/// How far from the end (logical px) still counts as "at the end": a snapped
/// offset sits up to a physical pixel short of the fractional maximum.
pub const end_slack: f32 = 2;

pub const Follow = struct {
    /// Whether the list is pinned to its newest line.
    following: bool = true,
    /// The offset the list was left at last frame, logical px: on the pixel
    /// grid, and as it was before that.
    left_at: f32 = 0,
    exact: f32 = 0,
    /// The list's scroll, and what its bar shows of it.
    content: dvui.ScrollInfo = .{},
    bar: dvui.ScrollInfo = .{},
    /// The hand on the thumb, while there is one.
    grab: ?transcript_scroll.Grab = null,
    /// The number of the oldest line last drawn, and the box its lines were in.
    first: u64 = 0,
    lines: dvui.Id = .zero,

    /// The list's scroll area, already where it goes: at the end of what the
    /// content was last frame if it follows (dvui measures the new end when
    /// the area closes, and a list that grew is drawn again next frame), else
    /// where the person left it, `gone` px less when so much left at the top.
    /// `instance` tells lists drawn from one `src` apart.
    pub fn open(self: *Follow, src: std.builtin.SourceLocation, instance: usize, gone: f32) ds.ScrollAreaHandle {
        const end = self.content.scrollMax(.vertical);
        // Moved by the person since, or where it was left, fractions and all:
        // lines that leave one by one must not round the place away.
        var offset = self.content.viewport.y;
        self.following = if (self.grab == null) decide(self.following, self.left_at, offset, end) else self.following;
        if (@abs(offset - self.left_at) < 0.01) offset = self.exact;
        if (self.grab) |*grab| {
            offset = @max(0, offset - gone);
            grab.shift(-gone, end);
        } else {
            offset = if (self.following) end else @max(0, offset - gone);
            self.bar = .{ .viewport = self.content.viewport, .virtual_size = self.content.virtual_size };
            self.bar.viewport.y = offset;
        }
        self.content.viewport.y = layout.snapDown(offset);
        const shown = self.bar.viewport.y;
        const taken_at = self.bar.offsetFraction(.vertical);

        const area = ds.scrollArea(src).idExtra(instance).expand(.both).owned(&self.content, &self.bar).draw();

        const moved = @abs(self.bar.viewport.y - shown) > 0.01;
        if (area.bar_held and self.grab == null) self.grab = .{ .fraction = taken_at, .end = end };
        if (self.grab) |*grab| {
            if (moved) offset = grab.move(offset, self.bar.offsetFraction(.vertical));
            self.following = grab.end - offset < end_slack;
        } else if (moved) {
            // A click in the track, or the wheel over the bar.
            offset = std.math.clamp(self.bar.viewport.y, 0, end);
            self.following = decide(self.following, shown, offset, end);
        }
        if (!area.bar_held) self.grab = null;
        if (moved) {
            self.content.viewport.y = layout.snapDown(offset);
            // The area took the offset as it was made; its lines are not laid
            // out yet.
            area.sa.scroll.?.frame_viewport.y = self.content.viewport.y;
        }
        self.exact = offset;
        self.left_at = self.content.viewport.y;
        return area;
    }

    /// How much of the list left at its top since it was last drawn, logical
    /// px, now that its oldest line is number `first`: the lines before it, as
    /// tall as dvui remembers them. `src` is where a line is drawn, its number
    /// the `id_extra` there (`drew`).
    pub fn lost(self: *const Follow, src: std.builtin.SourceLocation, first: u64) f32 {
        if (self.lines == .zero or first <= self.first) return 0;
        var gone: f32 = 0;
        // Nothing older than a frame is remembered: a drawer opened again
        // after thousands of lines has none of the old ones to count.
        const last = @min(first, self.first + most_lines);
        for (self.first..last) |number| {
            if (dvui.minSizeGet(self.lines.extendId(src, number))) |size| gone += size.h;
        }
        return gone;
    }

    /// The list was drawn from line `first` on, in the box `lines`.
    pub fn drew(self: *Follow, lines: dvui.Id, first: u64) void {
        self.lines = lines;
        self.first = first;
    }

    /// "Jump to latest": follow again from this frame on.
    pub fn jump(self: *Follow) void {
        self.following = true;
        // Anything above the end now reads as "moved up" only after the
        // jump has landed, never as the jump itself.
        self.left_at = 0;
    }
};

/// More lines than any list here keeps.
const most_lines = 1024;

/// The whole rule, pure: whether the list follows this frame, given whether it
/// followed last frame, the offset it was left at, and where the offset and
/// the end are now (all logical px).
pub fn decide(following: bool, left_at: f32, offset: f32, max: f32) bool {
    const at_end = max - offset < end_slack;
    if (at_end) return true;
    // Moved up since last frame: the person scrolled. A list that was not
    // following stays where it is until it reaches the end again.
    if (offset < left_at - 0.5) return false;
    return following;
}

test "a following list keeps following while lines arrive" {
    // Left at the old end (300); the content grew, so the end is now 340 and
    // the offset has not moved.
    try std.testing.expect(decide(true, 300, 300, 340));
}

test "scrolling up stops the follow, and new lines do not bring it back" {
    // The wheel moved the offset from 300 to 240.
    try std.testing.expect(!decide(true, 300, 240, 300));
    // Next frame: more lines (end 380); the offset stays at 240.
    try std.testing.expect(!decide(false, 240, 240, 380));
}

test "scrolling back to the end follows again" {
    try std.testing.expect(decide(false, 240, 379, 380));
    // A short list is always at its end.
    try std.testing.expect(decide(false, 0, 0, 0));
}

test "a list that shrank under a following offset still follows" {
    // The log was cleared: dvui clamped the offset to the new, smaller end.
    try std.testing.expect(decide(true, 300, 20, 20));
}
