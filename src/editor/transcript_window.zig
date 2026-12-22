//! **The chat draws the entries a person can see**.
//!
//! An immediate-mode transcript lays out every entry on every pass, and the
//! editor draws every frame twice (the settle pass and the visible one,
//! `src/game.zig`). Run 2 of the real-game loop (docs/GAME_QUALITY.md) ended
//! on ONE turn of 275 tool cards and ~70 replies: ~2,700 widgets a pass, 11 to
//! 19 ms a pass in a Debug build — the chat alone held the editor at 27 fps
//! while the game it had made ran at 60 beside it. A card scrolled out of
//! sight costs the same as one on screen, and nothing on screen needs it.
//!
//! So the chat pane walks its entries with a `Walker`: an entry whose row was
//! measured on an earlier pass, that lies wholly outside the scroll viewport
//! grown by `bandMargin` on each side, and that the pane says may be
//! skipped (nothing in it is waiting on the person) is not drawn; a RUN of
//! such entries becomes ONE spacer exactly as tall as the rows and the gaps
//! between them, so the scroll area's content height, every visible row's
//! position and the scroll bar are what a full draw gives. An entry never
//! measured (it arrived this pass) is always drawn, which is how its height
//! is learned.
//!
//! Pure on purpose — positions, heights and the band are numbers — so the
//! walk is held in the fast `zig build test` tier; `chat_pane.zig` does the
//! dvui half (the heights come from dvui's own measure of each row) and
//! `transcript_window_tests.zig` in the editor tier draws a 300-card turn
//! through a real frame against the full draw.
const std = @import("std");

/// How far past the viewport a walked list still draws, in LOGICAL pixels, on
/// each side: two notches of the wheel (dvui scrolls 80 logical px a notch on
/// Windows and Linux). dvui's scroll container answers the wheel at the END of
/// a pass, after its children, so the rows a notch brings into view on the
/// visible pass must have been laid out (measured, with their own widgets'
/// sizes known) on the settle pass before it, or they would be drawn once
/// with their insides unmeasured.
///
/// It was a whole viewport each side until 2026-10-13, which in a maximised
/// window (a 915 logical px transcript at 175 %) laid out three screens of
/// cards to show one — 4.1 ms of a Debug frame for the chat alone; the
/// property panel (`panel_cards.zig`) is walked with the same margin.
pub const band_margin_logical: f32 = 160;

/// `band_margin_logical` in physical pixels at `scale`.
pub fn bandMargin(scale: f32) f32 {
    return band_margin_logical * (if (scale > 0) scale else 1);
}

/// The vertical band, in physical pixels, a row must touch to be drawn.
pub const Band = struct {
    top: f32,
    bottom: f32,

    /// The viewport `[top, top + height)`, grown by `margin` physical pixels
    /// above and below (`bandMargin`).
    pub fn aroundBy(top: f32, height: f32, margin: f32) Band {
        const grow = @max(margin, 0);
        return .{ .top = top - grow, .bottom = top + @max(height, 0) + grow };
    }
};

/// What the transcript remembers of each entry between passes: the height its
/// row has (logical pixels; 0 = never drawn), whether that height is
/// **measured** or still a guess, and where the row is laid out.
///
/// A height is a guess when the row was never drawn (a long chat reopened:
/// `guess`) or was last drawn in a column of another width or at another
/// scale, where its words wrapped differently. A guess is kept until the row
/// is measured, never thrown away: a column that forgot its heights is a
/// screen tall for one pass, and whoever was reading it is thrown to its end.
/// `plan` picks a few guessed rows a pass to be drawn out of sight and
/// measured, the nearest to the reader first, so a long chat settles within a
/// second of a resize and no pass draws all of it.
pub const Heights = struct {
    values: std.ArrayListUnmanaged(f32) = .empty,
    marks: std.ArrayListUnmanaged(Mark) = .empty,
    /// Each row's top on this pass, logical pixels from the content's top
    /// (`lay`). A row that is not there (folded) has the next one's.
    tops: std.ArrayListUnmanaged(f32) = .empty,
    /// The same on the pass before (`rise`).
    before: std.ArrayListUnmanaged(f32) = .empty,
    /// The column's logical width and the scale the heights belong to.
    width: f32 = 0,
    scale: f32 = 0,
    /// Another width or scale so far: a height that changes since is the same
    /// row laid out anew, not a row that grew.
    epoch: u32 = 0,
    /// The first entry the last `sync` added (the count, when it added none).
    first_new: usize = 0,
    /// Whether any row's height was still a guess at the last `plan`.
    guessing: bool = false,
    /// Passes so far, and where each row was last drawn on screen and on which
    /// of them (`shownAt`).
    pass: u32 = 0,
    shown: std.ArrayListUnmanaged(Shown) = .empty,

    const Shown = struct { pass: u32 = 0, y: f32 = 0 };

    const Mark = packed struct(u8) {
        /// Measured at this width and scale.
        sure: bool = false,
        /// Passes in a row this row was drawn at this width: dvui lays a row
        /// out before it knows its insides, so the second one measures it.
        passes: u2 = 0,
        /// Drawn out of sight on this pass, to be measured (`plan`).
        planned: bool = false,
        _: u4 = 0,
    };

    /// Rows measured out of sight per pass, at most.
    pub const batch_rows = 24;

    pub fn deinit(self: *Heights, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
        self.marks.deinit(allocator);
        self.tops.deinit(allocator);
        self.before.deinit(allocator);
        self.shown.deinit(allocator);
        self.* = .{};
    }

    /// Room for `count` entries in a column `width` logical pixels wide at
    /// `scale`. Another width or scale makes every height a guess (above); a
    /// SHORTER conversation than remembered (the chat was cleared) forgets
    /// them. False when the memory is not there; the caller then draws every
    /// entry.
    pub fn sync(self: *Heights, allocator: std.mem.Allocator, count: usize, width: f32, scale: f32) bool {
        self.pass +%= 1;
        if (count < self.values.items.len) {
            self.values.clearRetainingCapacity();
            self.marks.clearRetainingCapacity();
            self.shown.clearRetainingCapacity();
            self.tops.clearRetainingCapacity();
            self.epoch +%= 1;
        }
        if (@abs(width - self.width) > 0.25 or scale != self.scale) {
            self.width = width;
            self.scale = scale;
            self.epoch +%= 1;
            for (self.marks.items) |*mark| mark.* = .{};
            for (self.values.items) |*height| height.* = self.onGrid(height.*);
        }
        const before = self.values.items.len;
        self.first_new = before;
        self.values.ensureTotalCapacity(allocator, count) catch return false;
        self.marks.ensureTotalCapacity(allocator, count) catch return false;
        self.shown.ensureTotalCapacity(allocator, count) catch return false;
        self.tops.ensureTotalCapacity(allocator, count) catch return false;
        self.before.ensureTotalCapacity(allocator, count) catch return false;
        self.values.appendNTimesAssumeCapacity(0, count - before);
        self.marks.appendNTimesAssumeCapacity(.{}, count - before);
        self.shown.appendNTimesAssumeCapacity(.{}, count - before);
        // The new ones have no place yet (`lay`).
        self.before.clearRetainingCapacity();
        self.before.appendSliceAssumeCapacity(self.tops.items);
        self.tops.appendNTimesAssumeCapacity(0, count - before);
        return true;
    }

    /// Row `index` is about as tall as `height`: what it is laid out at until
    /// it is drawn. A row left at 0 is drawn on the next pass instead.
    pub fn guess(self: *Heights, index: usize, height: f32) void {
        if (index >= self.values.items.len or self.marks.items[index].sure) return;
        self.values.items[index] = self.onGrid(height);
    }

    /// A guess on the pixel grid, as every measured row is: the rows under it
    /// start on a whole pixel, and stay on theirs when another is measured.
    fn onGrid(self: *const Heights, height: f32) f32 {
        if (!(self.scale > 0)) return height;
        return @ceil(height * self.scale - 0.01) / self.scale;
    }

    /// Row `index` measured `height` logical pixels on the last pass, so that
    /// is what it is laid out at on this one.
    pub fn note(self: *Heights, index: usize, height: f32) void {
        if (index >= self.values.items.len) return;
        self.values.items[index] = height;
        const mark = &self.marks.items[index];
        if (mark.passes >= 2) {
            mark.sure = true;
            mark.planned = false;
        }
    }

    /// Row `index` is being drawn, its top `y` physical pixels down the
    /// screen; `first` when dvui did not know it (it was not drawn on the pass
    /// before).
    pub fn drew(self: *Heights, index: usize, first: bool, y: f32) void {
        if (index >= self.marks.items.len) return;
        self.shown.items[index] = .{ .pass = self.pass, .y = y };
        const mark = &self.marks.items[index];
        mark.passes = if (first) 1 else @min(mark.passes +| 1, 2);
    }

    /// Row `index` holds other things than it was measured with: its height is a
    /// guess again.
    pub fn stale(self: *Heights, index: usize) void {
        if (index < self.marks.items.len) self.marks.items[index] = .{};
    }

    /// Whether row `index` was drawn on the pass before this one.
    pub fn shownBefore(self: *const Heights, index: usize) bool {
        return index < self.shown.items.len and self.shown.items[index].pass != 0 and self.shown.items[index].pass +% 1 == self.pass;
    }

    /// Where row `index` was drawn on this pass, physical pixels down the
    /// screen; null when it was not drawn.
    pub fn shownAt(self: *const Heights, index: usize) ?f32 {
        if (index >= self.shown.items.len or self.shown.items[index].pass != self.pass) return null;
        return self.shown.items[index].y;
    }

    /// Whether row `index`'s height was measured at this width and scale.
    pub fn sure(self: *const Heights, index: usize) bool {
        return index < self.marks.items.len and self.marks.items[index].sure;
    }

    /// Whether row `index` is drawn on this pass though it is out of sight.
    pub fn planned(self: *const Heights, index: usize) bool {
        return index < self.marks.items.len and self.marks.items[index].planned;
    }

    /// Pick the guessed rows this pass draws out of sight: up to
    /// `batch_rows`, above entry `near` first, then below it. A row picked
    /// stays picked until it is measured (two passes).
    pub fn plan(self: *Heights, near: usize, rows: anytype) void {
        self.guessing = false;
        var room: usize = batch_rows;
        for (self.marks.items) |mark| {
            if (mark.planned) room -|= 1;
        }
        const count = self.marks.items.len;
        const from = @min(near, count);
        for (0..count) |step| {
            const index = if (step < from) from - 1 - step else step;
            const mark = &self.marks.items[index];
            if (mark.sure or isHidden(rows, index)) {
                mark.planned = false;
                continue;
            }
            self.guessing = true;
            if (mark.planned or room == 0) continue;
            mark.planned = true;
            room -= 1;
        }
    }

    /// Where every row is on this pass: the first one's top at `top`, `gap`
    /// between two, logical pixels from the content's top. Returns where the
    /// last one ends.
    pub fn lay(self: *Heights, top: f32, gap: f32, rows: anytype) f32 {
        var y = top;
        var end = top;
        for (self.values.items, self.tops.items, 0..) |height, *at, index| {
            at.* = y;
            if (isHidden(rows, index)) continue;
            end = y + height;
            y = end + gap;
        }
        return end;
    }

    /// How far down this pass's layout takes the rows the pass before had between
    /// `from` and `to`, at the most of any of them (less than 0: all of them go
    /// up). A row that covers the whole of it, from over `from` to under `to`, counts
    /// when none starts in it; null when there is no row at all.
    pub fn rise(self: *const Heights, from: f32, to: f32, rows: anytype) ?f32 {
        var most: ?f32 = null;
        var over: ?f32 = null;
        for (self.before.items, 0..) |was, index| {
            if (was >= to or isHidden(rows, index)) continue;
            const down = self.tops.items[index] - was;
            if (was < from) {
                over = down;
                continue;
            }
            most = if (most) |other| @max(other, down) else down;
        }
        return most orelse over;
    }

    /// The first row that ends below `offset` (its gap counted), or the last
    /// one there is; null when no entry has a row.
    pub fn rowAt(self: *const Heights, offset: f32, gap: f32, rows: anytype) ?usize {
        var last: ?usize = null;
        for (self.values.items, self.tops.items, 0..) |height, top, index| {
            if (isHidden(rows, index)) continue;
            last = index;
            if (top + height + gap > offset) return index;
        }
        return last;
    }

    /// Every remembered height, by entry.
    pub fn slice(self: *const Heights) []const f32 {
        return self.values.items;
    }
};

/// One thing the transcript does next.
pub const Step = union(enum) {
    /// Draw this entry in full.
    draw: usize,
    /// Stand in for `count` entries from `first` with one empty box.
    spacer: Spacer,
};

/// A run of entries outside the band, drawn as one box.
pub const Spacer = struct {
    first: usize,
    count: usize,
    /// Logical pixels: the rows' heights plus the gaps between them (the
    /// column adds the gaps around the spacer itself; a folded call, `hidden`,
    /// has neither row nor gap), rounded to
    /// a whole physical pixel so nothing after it moves.
    height: f32,
};

/// Walks the entries top to bottom, deciding which are drawn. Every entry is
/// visited exactly once, in order, as a `draw` or inside a `spacer`.
pub const Walker = struct {
    /// Each entry's remembered height (`Heights.slice`).
    heights: []const f32,
    /// Physical y of the first entry's row (the column's content top).
    top: f32,
    /// Logical gap the column puts between two rows.
    gap: f32,
    /// Physical pixels per logical pixel.
    scale: f32,
    band: Band,
    index: usize = 0,
    /// Physical y of the next row, from the remembered heights: where the
    /// column lays it out on this pass, since a row is laid out at the height
    /// it measured last pass.
    cursor: ?f32 = null,

    /// The next step, or null after the last entry. `rows.canSkip(index)`
    /// says whether entry `index` may go undrawn while out of sight, and
    /// `rows.hidden(index)` (when `rows` has it) whether it has no row at
    /// all: a call folded into an earlier one's card (`chat_runs.zig`) is
    /// neither drawn nor counted in a spacer, and no gap is left for it.
    pub fn next(self: *Walker, rows: anytype) ?Step {
        const count = self.heights.len;
        while (self.index < count and isHidden(rows, self.index)) self.index += 1;
        if (self.index >= count) return null;
        const scale = if (self.scale > 0) self.scale else 1;
        var y = self.cursor orelse self.top;
        const first = self.index;
        var end = first;
        var total: f32 = 0;
        var shown: usize = 0;
        var below: ?bool = null;
        while (end < count) : (end += 1) {
            if (isHidden(rows, end)) continue;
            const height = self.heights[end];
            if (!(height > 0) or !rows.canSkip(end)) break;
            const bottom = y + height * scale;
            const is_below = if (bottom <= self.band.top) false else if (y >= self.band.bottom) true else break;
            if (below) |side| if (side != is_below) break;
            below = is_below;
            total += height;
            shown += 1;
            y += (height + self.gap) * scale;
        }
        if (shown > 0) {
            self.index = end;
            self.cursor = y;
            const logical = total + self.gap * @as(f32, @floatFromInt(shown - 1));
            return .{ .spacer = .{ .first = first, .count = end - first, .height = @round(logical * scale) / scale } };
        }
        self.cursor = y + (@max(self.heights[first], 0) + self.gap) * scale;
        self.index = first + 1;
        return .{ .draw = first };
    }
};

/// Whether entry `index` has no row (`Walker.next`).
pub fn isHidden(rows: anytype, index: usize) bool {
    if (comptime !@hasDecl(@TypeOf(rows), "hidden")) return false;
    return rows.hidden(index);
}

test {
    _ = @import("transcript_window_walk_tests.zig");
}
