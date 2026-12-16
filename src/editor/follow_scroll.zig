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
const std = @import("std");
const dvui = @import("dvui");
const layout = @import("layout.zig");

/// How far from the end (logical px) still counts as "at the end": a snapped
/// offset sits up to a physical pixel short of the fractional maximum.
pub const end_slack: f32 = 2;

pub const Follow = struct {
    /// Whether the list is pinned to its newest line.
    following: bool = true,
    /// The offset the list was left at last frame, logical px.
    left_at: f32 = 0,

    /// Call right after the scroll area is made and before its content: it
    /// decides whether the list still follows, and if it does, moves it to
    /// the end the content had last frame (dvui measures the new end when the
    /// area closes, and a list that grew is drawn again next frame).
    pub fn begin(self: *Follow, info: *dvui.ScrollInfo) void {
        const offset = info.offset(.vertical);
        const max = info.scrollMax(.vertical);
        self.following = decide(self.following, self.left_at, offset, max);
        if (self.following) info.scrollToOffset(.vertical, layout.snapDown(max));
        self.left_at = info.offset(.vertical);
    }

    /// "Jump to latest": follow again from this frame on.
    pub fn jump(self: *Follow) void {
        self.following = true;
        // Anything above the end now reads as "moved up" only after the
        // jump has landed, never as the jump itself.
        self.left_at = 0;
    }
};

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
