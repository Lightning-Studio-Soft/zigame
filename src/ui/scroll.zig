//! **How far a scroll area or a list is scrolled** (docs/UI.md -> "Scrolling"):
//! the wheel, a drag, the stick and the keys all move one number, and the bar
//! shows it. Pure; lengths are pixels at 1080p, so the place on a page is the
//! same in a small window and at 4K.
//!
//! The wheel and the keys say where to go and the page glides there over a few
//! frames; a finger and the bar's thumb hold the page itself. Counted in frames
//! of the game, never by the clock, so a replay scrolls the same way.
const std = @import("std");

/// Pixels at 1080p. A hundred thousand rows are more of them than an `f32` counts.
pub const Length = f64;

/// One turn of the wheel's notch, and one press of a key that scrolls a line.
pub const wheel_step: Length = 90;
/// A stick held all the way scrolls this far in one frame of a 60th.
pub const stick_step: Length = 22;
/// How much of the way left is gone each frame of a glide.
const glide: Length = 0.35;
/// Closer than this the glide is over.
const settled: Length = 0.5;
/// The shortest the bar's thumb gets: something to put a finger on.
pub const min_thumb: Length = 28;
/// What is left of a flung page's speed after each frame.
const drift: Length = 0.95;
/// Slower than this, in pixels a frame, a flung page stands.
const slowest: Length = 0.4;

pub const Scroll = struct {
    /// How far the page is moved up (or left), now.
    offset: Length = 0,
    /// …and where it is going.
    target: Length = 0,
    /// How much page there is, and how much of it the area shows; as the last
    /// layout found them.
    content: Length = 0,
    room: Length = 0,
    /// What a finger let go of it with, a frame.
    speed: Length = 0,

    /// The furthest it goes.
    pub fn limit(self: *const Scroll) Length {
        return @max(self.content - self.room, 0);
    }

    pub fn canScroll(self: *const Scroll) bool {
        return self.limit() > settled;
    }

    pub fn isAtEnd(self: *const Scroll) bool {
        return self.target >= self.limit() - settled;
    }

    pub fn isMoving(self: *const Scroll) bool {
        return self.offset != self.target or self.speed != 0;
    }

    /// Whether it still goes on from a finger that let go of it.
    pub fn isFlung(self: *const Scroll) bool {
        return self.speed != 0;
    }

    /// Take what the layout found: a page that got shorter is not left hanging
    /// past its end.
    pub fn measure(self: *Scroll, content: Length, room: Length) void {
        self.content = finite(content);
        self.room = finite(room);
        self.offset = self.held(self.offset);
        self.target = self.held(self.target);
    }

    fn held(self: *const Scroll, at: Length) Length {
        if (std.math.isNan(at)) return 0;
        return std.math.clamp(at, 0, self.limit());
    }

    /// Glide `distance` further. True when that goes anywhere: an area already at
    /// its end hands the wheel to the one around it.
    pub fn by(self: *Scroll, distance: Length) bool {
        self.speed = 0;
        const target = self.held(self.target + distance);
        if (target == self.target) return false;
        self.target = target;
        return true;
    }

    /// Be `distance` further, at once: a stick. True when that goes anywhere.
    pub fn push(self: *Scroll, distance: Length) bool {
        const before = self.offset;
        self.jump(self.offset + distance);
        return self.offset != before;
    }

    /// Go on at `speed` a frame, slower and slower: a finger let go of the page.
    pub fn fling(self: *Scroll, speed: Length) void {
        self.speed = if (std.math.isFinite(speed) and @abs(speed) > slowest and self.canScroll()) speed else 0;
    }

    /// Glide to a place.
    pub fn to(self: *Scroll, at: Length) void {
        self.speed = 0;
        self.target = self.held(at);
    }

    /// Be at a place, at once: a finger or the thumb holds the page.
    pub fn jump(self: *Scroll, at: Length) void {
        self.speed = 0;
        self.offset = self.held(at);
        self.target = self.offset;
    }

    /// Be at a place with as much of the glide left as there was: the page under
    /// it changed, and what is seen did not.
    pub fn place(self: *Scroll, at: Length, left: Length) void {
        self.offset = self.held(at);
        self.target = self.held(at + left);
    }

    /// Glide just far enough that `start`..`end` of the page is in sight, with
    /// `margin` around it when there is room. Of what is taller than the room, the start
    /// is: told the same again, it stays there.
    pub fn reveal(self: *Scroll, start: Length, end: Length, margin: Length) void {
        if (end - start > self.room) return self.to(start);
        const around = @min(margin, @max((self.room - (end - start)) / 2, 0));
        if (start - around < self.target) {
            self.to(start - around);
        } else if (end + around > self.target + self.room) {
            self.to(end + around - self.room);
        }
    }

    /// One frame of the glide. True when the page moved.
    pub fn step(self: *Scroll) bool {
        if (self.speed != 0) {
            const before = self.offset;
            self.offset = self.held(before + self.speed);
            self.target = self.offset;
            self.speed *= drift;
            if (@abs(self.speed) < slowest or self.offset == before) self.speed = 0;
            return self.offset != before;
        }
        const left = self.target - self.offset;
        if (left == 0) return false;
        self.offset = if (@abs(left) <= settled) self.target else self.offset + left * glide;
        return true;
    }

    /// A page of the area, less a line: what Page Down goes by.
    pub fn page(self: *const Scroll) Length {
        return @max(self.room - wheel_step / 2, self.room / 2);
    }

    /// Where the thumb is on a track `track` long: its start and its length.
    pub fn thumb(self: *const Scroll, track: Length) struct { start: Length, length: Length } {
        if (!self.canScroll() or !(track > 0)) return .{ .start = 0, .length = @max(track, 0) };
        const length = @min(@max(track * self.room / self.content, min_thumb), track);
        return .{ .start = (track - length) * self.offset / self.limit(), .length = length };
    }

    /// The offset that puts the thumb's start at `start` on a track `track` long.
    pub fn offsetAt(self: *const Scroll, start: Length, track: Length) Length {
        const free = track - self.thumb(track).length;
        if (!(free > 0)) return 0;
        return self.held(self.limit() * start / free);
    }
};

fn finite(length: Length) Length {
    return if (std.math.isFinite(length)) @max(length, 0) else 0;
}

test {
    _ = @import("scroll_tests.zig");
}
