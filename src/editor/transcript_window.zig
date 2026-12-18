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
/// row measured (logical pixels; 0 = never measured), at the column width
/// those heights were measured at.
pub const Heights = struct {
    values: std.ArrayListUnmanaged(f32) = .empty,
    /// The column's logical width the heights belong to.
    width: f32 = 0,

    pub fn deinit(self: *Heights, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
        self.* = .{};
    }

    /// Room for `count` entries in a column `width` logical pixels wide.
    /// **Another width forgets every height** — a reply's text wraps
    /// differently, so a remembered height would be a lie the spacer keeps
    /// telling until the row scrolls into view — and so does a SHORTER
    /// conversation than remembered (the chat was cleared): those rows are
    /// drawn and measured afresh on this pass. False when the memory is not
    /// there; the caller then draws every entry, as before.
    pub fn sync(self: *Heights, allocator: std.mem.Allocator, count: usize, width: f32) bool {
        if (count < self.values.items.len or @abs(width - self.width) > 0.25) {
            self.values.clearRetainingCapacity();
            self.width = width;
        }
        const before = self.values.items.len;
        if (count > before) {
            self.values.resize(allocator, count) catch return false;
            @memset(self.values.items[before..], 0);
        }
        return true;
    }

    /// Row `index` measured `height` logical pixels on the last pass.
    pub fn note(self: *Heights, index: usize, height: f32) void {
        if (index < self.values.items.len) self.values.items[index] = height;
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

fn isHidden(rows: anytype, index: usize) bool {
    if (comptime !@hasDecl(@TypeOf(rows), "hidden")) return false;
    return rows.hidden(index);
}

test {
    _ = @import("transcript_window_walk_tests.zig");
}
