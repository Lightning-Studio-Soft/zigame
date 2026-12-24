//! **Who moves the transcript: one owner, three states.**
//!
//! Many things used to write the chat's scroll offset, each in its own place:
//! the follow and its glide, dvui's scroll bar (a fraction of a height that
//! grows under the hand), the wheel and the keys, dvui's own clamp, and rows
//! that changed height above the view and moved everything under them. Two of
//! them in one pass is a transcript that jumps. Now the rest only ASK, and
//! `Scroll.place` writes, once a pass, before the rows are laid out.
//!
//! **What is on screen stays where it is** is the ground rule, in every state.
//! The offset is not a number to keep but a place: the first row in view and
//! how far into it the view starts (`Anchor`). Each pass finds that place in
//! the layout it is about to draw, so a card that folds above, a picture that
//! arrives, a row measured for the first time or a column of another width
//! moves the number and never the picture. Then, by state:
//!
//! - **following** the end: glides from there to the end (`chat_motion.Glide`),
//!   and only ever toward it: no row in view ever comes back down. A long answer
//!   that came at once stops it at its first row (`readFrom`).
//! - **held** by the person, who scrolled up: does not move at all.
//! - **dragging** the thumb: only the pointer moves it (`Grab`). What arrives
//!   meanwhile waits below: the bar is frozen as it was when the hand took it,
//!   so the same pointer is the same place.
//!
//! What moves between them:
//!
//! | from | to | when |
//! | --- | --- | --- |
//! | following | held | the person moves up: wheel, touch, a key, a click in the track, a control focused above |
//! | following | held | the first row of an answer longer than the view is at its top |
//! | held | following | the person moves down to the end; Jump to latest; End; a message sent |
//! | any | dragging | the thumb is pressed |
//! | dragging | following | let go at the end (or never moved, having followed) |
//! | dragging | held | let go anywhere else |
//!
//! The person's own moves are read as what the offset did since it was last
//! written (`moved`): whichever way dvui let them move it, it is one number.
//!
//! Everything here is numbers, logical pixels from the content's top; the
//! dvui half is `chat_transcript.zig`.
const std = @import("std");
const transcript_window = @import("transcript_window.zig");
const chat_motion = @import("chat_motion.zig");
const Heights = transcript_window.Heights;

/// How far from the end (logical px) still counts as at it: a snapped offset
/// sits up to a physical pixel short of the fractional maximum.
pub const end_slack: f32 = 2;

/// Seconds a list let go stays held though it is still at its end: a wheel's
/// first small steps up have not left the slack yet.
pub const grace_seconds: f64 = 0.5;

/// Less of a row than this in view (logical px, under a line of text) is not
/// what the person reads: the row under it is, and it counts as above.
pub const sliver: f32 = 12;

/// Less than this is rounding, not a move.
const still: f32 = 0.01;

/// **The place that stays put**: row `row`, `into` px of it above the view.
pub const Anchor = struct {
    row: usize,
    into: f32,
    /// The row's height when the place was taken, whether it was measured,
    /// and the layout (`Heights.epoch`) it belongs to.
    height: f32,
    sure: bool,
    epoch: u32,
    /// The row as the last pass had it, and since when. For `memory_seconds`
    /// after a change the place is still remembered as it was taken, so a row
    /// that is another height for a pass or two leaves nothing moved.
    seen_row: usize,
    seen_height: f32,
    since: f64,

    pub const memory_seconds: f64 = 0.15;

    /// The row is another than when the place was taken, and has stayed so:
    /// what is on screen now is the reader's place, to be taken again.
    fn over(self: *Anchor, heights: *const Heights, row: usize, now: f64) bool {
        const height = heights.values.items[row];
        if (row != self.seen_row or @abs(height - self.seen_height) > still) {
            self.seen_row = row;
            self.seen_height = height;
            self.since = now;
            return false;
        }
        if (now - self.since < memory_seconds) return false;
        return row != self.row or @abs(height - self.height) > still;
    }

    /// Where the view starts now that the row is `heights`' height.
    ///
    /// - **The row grew** (words stream in, a card opened): its top stays, so
    ///   what is read in it, or the header just clicked, does.
    /// - **It shrank, or its first height was a guess**: what is under it
    ///   stays, the change goes up out of sight.
    /// - **Another width or scale**: the same share of it is above the view.
    fn offset(self: *Anchor, heights: *const Heights, row: usize) f32 {
        const top = heights.tops.items[row];
        if (row != self.row) {
            // Folded into the row above it: that row's own end.
            return top + heights.values.items[row];
        }
        const height = heights.values.items[row];
        const sure = heights.sure(row);
        const change = height - self.height;
        // At or above the row's top there is nothing of it to keep in place.
        var into = self.into;
        if (into > 0 and @abs(change) > still) {
            if (self.epoch != heights.epoch) {
                into = if (self.height > 0) into * height / self.height else into;
            } else if (!self.sure or change < 0) {
                into += change;
            }
        }
        if (sure and (!self.sure or self.epoch != heights.epoch)) {
            self.into = into;
            self.height = height;
            self.sure = true;
            self.epoch = heights.epoch;
        }
        return top + into;
    }
};

/// **A hand on the thumb.** `fraction` is where on the track it is and `end`
/// the transcript's end as it was when the hand took hold: the pointer moves
/// between the top and that end, whatever arrives below.
pub const Grab = struct {
    fraction: f32,
    end: f32,
    /// What the hand's small moves are measured from.
    place: ?Place = null,

    /// A place on the track, the offset there, and how much of the content a
    /// whole track is above it and below it.
    const Place = struct { fraction: f32, at: f32, above: f32, below: f32 };

    /// A hand that holds still trembles by this much of the track. The place is
    /// kept for as long as it does, so a pointer that comes back to where it was
    /// comes back to the same line, however much was laid out anew between.
    const tremble: f32 = 0.03;

    /// The offset for the pointer at `fraction`, from `current`: on the line
    /// from where the hand is to the end it moves toward. A straight map
    /// (`fraction * end`) would jump when the two ends moved since; this one
    /// starts where the transcript is and still reaches both ends exactly.
    pub fn move(self: *Grab, current: f32, fraction: f32) f32 {
        if (self.place == null or @abs(fraction - self.place.?.fraction) > tremble) {
            const from = self.fraction;
            self.place = .{
                .fraction = from,
                .at = current,
                .above = if (from > 0) current / from else 0,
                .below = if (from < 1) (self.end - current) / (1 - from) else 0,
            };
        }
        self.fraction = fraction;
        if (fraction <= 0) return 0;
        if (fraction >= 1) return self.end;
        const place = self.place.?;
        const away = fraction - place.fraction;
        return std.math.clamp(place.at + away * (if (away < 0) place.above else place.below), 0, self.end);
    }

    /// What is on screen is `by` further down in this pass's layout, which is
    /// `max` px long.
    pub fn shift(self: *Grab, by: f32, max: f32) void {
        self.end = std.math.clamp(self.end + by, 0, max);
        if (self.place) |*place| place.at += by;
    }
};

/// What one pass gives `Scroll.place`.
pub const Input = struct {
    /// The offset as the pass found it: what was written last, and whatever
    /// the person did to it since.
    offset: f32,
    /// The furthest the content scrolls as this pass lays it out, and the view's
    /// height.
    max: f32,
    viewport: f32,
    /// The rows as this pass lays them out (`Heights.lay` has run), and the gap
    /// between two of them.
    heights: *const Heights,
    gap: f32 = 0,
    /// What is about to leave at the bottom (the New messages button, the activity
    /// line of a turn that ended): the end comes up by it, so whoever goes to the end,
    /// the follow or the person, goes to where it will be (`end`) and is not brought
    /// back up by what leaves.
    returning: f32 = 0,
    /// Following is allowed (not under a card read from its top).
    may_follow: bool = true,
    /// No motion: everything is at its end at once.
    reduced: bool = false,
    /// Physical pixels per logical one: what is written lies on the grid.
    scale: f32 = 1,

    /// The end, once what is leaving has left.
    fn end(self: *const Input) f32 {
        return @max(0, self.max - self.returning);
    }
};

/// The bar as it is drawn (`ds.ScrollArea.bar`): its own numbers, so that a
/// height being settled or a hand on the thumb does not make it jump.
pub const Bar = struct {
    /// Where on the track the thumb is, 0 to 1.
    fraction: f32 = 1,
    /// The content's height as the thumb's length shows it.
    height: f32 = 0,
    viewport: f32 = 0,
    /// Something is still on its way to what it should be.
    moving: bool = false,

    /// How fast the thumb takes a new length, seconds.
    const settle_seconds: f64 = 0.08;

    /// The offset of the drawn bar.
    pub fn offset(self: Bar) f32 {
        return self.fraction * @max(0, self.height - self.viewport);
    }

    fn update(self: *Bar, input: Input, at: f32, following: bool, person: bool, held: bool, dt: f64) void {
        self.viewport = input.viewport;
        const whole = input.max + input.viewport;
        const jump = input.reduced or self.height <= 0 or input.max <= 0;
        self.moving = false;
        // Under a hand the thumb is where the hand is, as long as it was.
        if (held and self.height > input.viewport) return;
        const share: f32 = if (jump) 1 else @floatCast(1 - @exp(-@max(dt, 0) / settle_seconds));
        self.height = self.toward(self.height, whole, share, 0.5);
        const end = input.end();
        const real: f32 = if (end > 0) std.math.clamp(at / end, 0, 1) else 1;
        if (following) {
            // At the end the thumb is at the track's end: what arrives makes
            // it shorter, never sends it up and back down.
            const there: f32 = if (end - at < end_slack) 1 else real;
            self.fraction = @max(self.fraction, there);
        } else if (person) {
            self.fraction = real;
        } else self.fraction = self.toward(self.fraction, real, share, 0.0005);
    }

    fn toward(self: *Bar, from: f32, to: f32, share: f32, near: f32) f32 {
        const next = from + (to - from) * share;
        if (@abs(to - next) <= near) return to;
        self.moving = true;
        return next;
    }
};

/// The transcript's scroll, kept between passes.
pub const Scroll = struct {
    /// The exact offset: what the person moved it to, fractions and all (a
    /// touchpad moves by less than a pixel at a time).
    at: f32 = 0,
    /// What was written, on the pixel grid.
    wrote: f32 = 0,
    anchor: ?Anchor = null,
    grab: ?Grab = null,
    bar: Bar = .{},
    /// The bar's offset as it was handed to dvui: another one after the area
    /// is made is a hand on it.
    bar_wrote: f32 = 0,
    /// The end and the view on the last pass, and the layout they belong to.
    end: f32 = 0,
    viewport: f32 = 0,
    epoch: u32 = 0,
    /// Passes left in which the end moves with the window's width or scale, not
    /// by news: a transcript at its end stays there without a glide.
    pinned: u8 = 0,
    /// Passes left in which a row that grows is one the person opened.
    opened: u8 = 0,
    /// The person moved the transcript on this pass.
    person: bool = false,
    /// The person asked for the top or the end by a key.
    asked: ?enum { top, end } = null,
    /// What came at once and is not placed yet (`readFrom`).
    answer: ?Answer = null,

    /// Rows `from` up to `to`.
    const Answer = struct { from: usize, to: usize };

    /// How many passes a new width takes to reach every row in view.
    const resize_passes = 4;
    /// How many passes a chat opened with rows in it takes to measure the ones
    /// in view.
    const opening_passes = 8;
    /// This many rows in one pass are a chat put back, not news: a chat that
    /// already held a note of its own when it was.
    const put_back = 32;

    pub const State = enum { following, held, dragging };

    /// The person opened a card: it grows under their pointer on the next pass.
    pub fn personOpened(self: *Scroll) void {
        self.opened = 4;
    }

    /// **Rows `from` up to `to` came at once, and are read from their beginning.**
    /// Longer than the view, they stop the follow at their first row, and the
    /// transcript is held there as if the person had scrolled to it. What fits
    /// the view is followed to the end like anything else.
    pub fn readFrom(self: *Scroll, from: usize, to: usize) void {
        self.answer = .{ .from = from, .to = to };
    }

    /// The offset that has the first row of a long answer at the top of the view, the
    /// gap over it included; null when there is none, and while it fits.
    fn answerStart(self: *const Scroll, input: Input) ?f32 {
        const answer = self.answer orelse return null;
        const tops = input.heights.tops.items;
        if (answer.from >= tops.len) return null;
        const above = tops[answer.from] - input.gap;
        const start: f32 = if (above > sliver) above else 0;
        return if (start < input.end() - end_slack) start else null;
    }

    /// Whether the answer is as tall as it will be.
    fn answerMeasured(self: *const Scroll, heights: *const Heights) bool {
        const answer = self.answer orelse return false;
        for (answer.from..answer.to) |row| {
            if (!heights.sure(row)) return false;
        }
        return true;
    }

    pub fn state(self: *const Scroll, following: bool) State {
        if (self.grab != null) return .dragging;
        return if (following) .following else .held;
    }

    /// **Place the transcript for this pass** and return the offset to write.
    /// `following` is the pane's own switch (`stick_to_bottom`), which the
    /// person's moves turn here; `hold_until` keeps it off for a moment
    /// though the list is at its end. `bar_offset` is the bar's offset as
    /// dvui left it and `held` whether a hand is on the thumb.
    pub fn place(
        self: *Scroll,
        input: Input,
        rows: anytype,
        motion: *chat_motion.Motion,
        following: *bool,
        hold_until: *f64,
        bar_offset: f32,
        held: bool,
    ) f32 {
        const heights = input.heights;
        self.person = false;
        var moved = input.offset - self.wrote;
        const was_at_end = self.end - self.at < end_slack;
        const end = input.end();
        const start = self.answerStart(input);

        // Where what is on screen is in this pass's layout.
        var base = self.anchored(heights, rows, motion.now);
        // An answer in an empty chat: its rows had no height on their first pass, and
        // the place kept can be one under its first.
        if (start) |first| base = @min(base, first);
        // The rows under one that grew (a reply still writing over the calls it
        // made) would go down with it and glide back up: they stay, and what is
        // over them goes up. Not under a card the person just opened, which
        // stays where they pressed it.
        if (following.* and self.grab == null and input.may_follow and self.pinned == 0 and self.opened == 0 and heights.epoch == self.epoch) {
            if (heights.rise(self.at, self.at + self.viewport, rows)) |down| {
                base = @max(base, @min(self.at + down, start orelse end));
            }
        }
        self.opened -|= 1;
        const shift = base - self.at;
        motion.glide.shift(shift);
        if (self.grab) |*grab| grab.shift(shift, @max(end, self.at));
        var at = base;

        // What the hand on the bar asked for.
        const range = @max(0, self.bar.height - self.bar.viewport);
        const bar_moved = bar_offset - self.bar_wrote;
        const fraction = if (range > 0) std.math.clamp(bar_offset / range, 0, 1) else self.bar.fraction;
        if (held and self.grab == null) self.grab = .{ .fraction = self.bar.fraction, .end = @max(end, @min(at, input.max)) };
        if (self.grab) |*grab| {
            if (@abs(bar_moved) > still) {
                at = grab.move(at, fraction);
                self.bar.fraction = fraction;
                following.* = grab.end - at < end_slack;
                hold_until.* = 0;
                moved = 0;
                self.anchor = null;
                self.person = true;
            }
        } else if (@abs(bar_moved) > still) {
            // A click in the track, a page; the wheel over the bar, a notch.
            // At its ends the bar says the end, however far the page went.
            moved = if (fraction <= 0) -at else if (fraction >= 1) @max(0, end - at) else moved + bar_moved;
        }

        // The person's moves turn the follow off and on.
        if (self.asked) |asked| {
            self.asked = null;
            following.* = asked == .end;
            at = if (asked == .end) end else 0;
            self.anchor = null;
            self.person = true;
            hold_until.* = 0;
        } else if (@abs(moved) > still) {
            at = if (moved > 0) @min(at + moved, @max(at, end)) else at + moved;
            self.person = true;
            self.anchor = null;
            if (moved < 0) {
                following.* = false;
                hold_until.* = @max(hold_until.*, motion.now + grace_seconds);
            } else if (end - at < end_slack) {
                following.* = true;
                hold_until.* = 0;
            }
        }
        if (!held) self.grab = null;
        const count = heights.values.items.len;
        if (self.answer) |answer| {
            const hand = self.person or self.grab != null;
            // The person moved it before it was placed: it rests where they put it.
            if (hand and start != null and following.*) following.* = end - at < end_slack;
            const fits = start == null and self.answerMeasured(heights);
            if (hand or fits or !input.may_follow or answer.to > count) self.answer = null;
        }

        // The window, not the chat, moved the end.
        if (heights.epoch != self.epoch) self.pinned = if (was_at_end) resize_passes else 0;
        // A chat put back at once is at its end from the start: none of it is news.
        if (count - heights.first_new >= put_back or (heights.first_new == 0 and count > 1)) self.pinned = @max(self.pinned, opening_passes);
        self.epoch = heights.epoch;

        const follows = following.* and self.grab == null and input.may_follow;
        if (follows) {
            const reading = if (self.answer != null) start else null;
            const target = if (reading) |first| @max(at, first) else if (at <= end + end_slack) end else input.max;
            // A view that got lower (the composer grew a line) takes what is at
            // its foot up with it at once: only news is glided after.
            const lower = self.viewport - input.viewport;
            if (lower > still) {
                motion.glide.shift(lower);
                at += lower;
            }
            // The last pixels of a glide are not worth steps of their own when
            // the layout moves anyway.
            if (@abs(shift) > still and @abs(target - at) < end_slack) at = target;
            at = motion.follow(@min(at, input.max), target, input.reduced or self.pinned > 0);
        } else motion.glide.running = false;
        self.pinned -|= 1;

        self.at = std.math.clamp(at, 0, input.max);
        // The end came up past the view: that is the reader's place now, and
        // what arrives next does not take them back down to the old one.
        if (self.at < at - still) self.anchor = null;
        if (!follows and self.grab == null and !following.* and end - self.at < end_slack and motion.now >= hold_until.*) following.* = true;
        // A long answer's first row is at the top: the rest is the person's to scroll to.
        if (follows and self.answer != null and start != null and self.at >= start.? - still) {
            self.answer = null;
            following.* = false;
        }
        self.end = end;
        self.viewport = input.viewport;
        self.wrote = snapped(self.at, input.max, input.scale);
        // Held, the place is kept as it was taken (`Anchor.over`).
        if (follows or self.anchor == null) self.take(heights, rows, motion.now);
        return self.wrote;
    }

    /// Where the view starts in this layout, from the place kept.
    fn anchored(self: *Scroll, heights: *const Heights, rows: anytype, now: f64) f32 {
        const anchor = if (self.anchor) |*value| value else return self.at;
        if (anchor.row >= heights.values.items.len) {
            // The chat was cleared.
            self.anchor = null;
            return self.at;
        }
        var row = anchor.row;
        while (row > 0 and transcript_window.isHidden(rows, row)) row -= 1;
        const at = anchor.offset(heights, row);
        if (anchor.over(heights, row, now)) self.anchor = null;
        return at;
    }

    /// Keep the first row in view (more than a `sliver` of it); above the rows there is only the offset.
    fn take(self: *Scroll, heights: *const Heights, rows: anytype, now: f64) void {
        self.anchor = null;
        const row = heights.rowAt(self.at + sliver, 0, rows) orelse return;
        const top = heights.tops.items[row];
        // The rows start further down: a card is over them, read as it is.
        if (top > self.at and row == firstRow(heights, rows)) return;
        self.anchor = .{
            .row = row,
            .into = self.at - top,
            .height = heights.values.items[row],
            .sure = heights.sure(row),
            .epoch = heights.epoch,
            .seen_row = row,
            .seen_height = heights.values.items[row],
            .since = now,
        };
    }

    /// Once a pass, after `place`: the bar for the next one. `dt` is 0 on a
    /// frame's second pass.
    pub fn showBar(self: *Scroll, input: Input, following: bool, dt: f64) void {
        // On its way to the first row of an answer, the thumb goes to where that is.
        self.bar.update(input, self.at, following and self.answerStart(input) == null, self.person, self.grab != null, dt);
        self.bar_wrote = self.bar.offset();
    }
};

fn firstRow(heights: *const Heights, rows: anytype) usize {
    var row: usize = 0;
    while (row + 1 < heights.values.items.len and transcript_window.isHidden(rows, row)) row += 1;
    return row;
}

/// `at` on the pixel grid, never past `max` (dvui clamps to it, and a clamped
/// offset is off the grid again).
fn snapped(at: f32, max: f32, scale_in: f32) f32 {
    const scale = if (scale_in > 0) scale_in else 1;
    const near = @round(at * scale) / scale;
    return if (near <= max) near else @max(0, @floor(max * scale) / scale);
}

test {
    _ = @import("transcript_scroll_tests.zig");
}
