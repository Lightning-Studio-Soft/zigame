//! **The property panel draws the cards a person can see**.
//!
//! The inspect drawer's property panel is a scroll area of cards — the prefab
//! card, the import card, one card per component — and an immediate-mode
//! scroll area lays out every card on every pass, whether the panel shows it or
//! not. The editor draws every frame twice (the settle pass and the visible
//! one, `src/game.zig`), so on the fox game of run 2 (docs/GAME_QUALITY.md) a
//! glTF model with four components cost 4.2 ms a frame in a Debug build for
//! cards a 1280 x 720 window did not show at all — its panel had room for the
//! name row and the import card's heading — and held the editor at 50 fps.
//!
//! So the panel walks its cards with the transcript's own `Walker`
//! (`transcript_window.zig`): a card whose height was measured on an earlier
//! pass, that lies wholly outside the panel's viewport grown by `bandMargin`,
//! and that holds nothing the person is using (the keyboard) is not drawn; a
//! run of such cards becomes one spacer exactly as tall as they were, so the
//! scroll extent, the scroll bar and every drawn card's position are what
//! drawing them all gives. A card never measured is always drawn — that is how
//! its height is learned.
//!
//! This file is the pure half: which card is which key, what the panel
//! remembers between passes, and where each card inside a spacer would have
//! been (`SpacerCards`), so `PanelMeasure` and the keyboard's card tops are the
//! full draw's even for cards that were not drawn. `inspect_drawer.zig` does
//! the dvui half; `drawer_window_tests.zig` holds it to the full draw.
const std = @import("std");
const transcript_window = @import("transcript_window.zig");

/// How far past the viewport the panel still draws, in LOGICAL pixels, on each
/// side: the transcript's two wheel notches (`transcript_window.bandMargin`
/// says why). A whole viewport each side would draw every card of a maximised
/// panel.
pub const band_margin_logical = transcript_window.band_margin_logical;

/// `band_margin_logical` in physical pixels at `scale`.
pub const bandMargin = transcript_window.bandMargin;

/// One card of the property panel, in the order the panel draws them.
pub const Card = union(enum) {
    /// The prefab this entity came from.
    prefab,
    /// How the file this entity shows is imported (docs/ASSETS.md).
    import,
    /// One component, by its index in the registry.
    component: usize,

    /// The card's place in `Heights`: stable while the registry is, whatever
    /// else the entity carries.
    pub fn key(self: Card) usize {
        return switch (self) {
            .prefab => 0,
            .import => 1,
            .component => |index| index + 2,
        };
    }
};

/// How many keys a registry of `metas` components needs.
pub fn keyCount(metas: usize) usize {
    return metas + 2;
}

/// Whose cards the remembered heights are: the entity the panel shows (its
/// primary), how many entities the cards edit, and the panel's width. Any
/// change and every height is forgotten — another entity's Transform card is
/// another card, a set draws other cards, and a new width wraps text anew.
pub const Owner = struct {
    entity: u32,
    selected: usize,
    /// Logical pixels.
    width: f32,

    fn same(self: Owner, other: Owner) bool {
        return self.entity == other.entity and self.selected == other.selected and
            @abs(self.width - other.width) <= 0.25;
    }
};

/// The height each card measured, by `Card.key`, in LOGICAL pixels (0 = never
/// measured), for the pane they were measured in.
pub const Heights = struct {
    values: std.ArrayListUnmanaged(f32) = .empty,
    owner: ?Owner = null,

    pub fn deinit(self: *Heights, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
        self.* = .{};
    }

    /// Room for `keys` keys, for `owner`'s cards. Another owner forgets every
    /// height. False when the memory is not there (the caller then draws every
    /// card, as the panel always did).
    pub fn sync(self: *Heights, allocator: std.mem.Allocator, keys: usize, owner: Owner) bool {
        const same = if (self.owner) |was| was.same(owner) else false;
        if (!same) {
            @memset(self.values.items, 0);
            self.owner = owner;
        }
        const before = self.values.items.len;
        if (keys > before) {
            self.values.resize(allocator, keys) catch return false;
            @memset(self.values.items[before..], 0);
        }
        return true;
    }

    /// Card `key` measured `height` logical pixels on the last pass.
    pub fn note(self: *Heights, key: usize, height: f32) void {
        if (key < self.values.items.len) self.values.items[key] = height;
    }

    /// What card `key` last measured, or 0.
    pub fn get(self: *const Heights, key: usize) f32 {
        return if (key < self.values.items.len) self.values.items[key] else 0;
    }
};

/// Where each card a spacer stands in for would have been laid out: its top
/// (physical) and its height (physical), in order. `heights` are the walk's
/// logical heights, `top` the physical y the spacer starts at.
pub const SpacerCards = struct {
    heights: []const f32,
    index: usize,
    end: usize,
    y: f32,
    gap: f32,
    scale: f32,

    pub fn init(heights: []const f32, first: usize, count: usize, top: f32, gap: f32, scale: f32) SpacerCards {
        return .{
            .heights = heights,
            .index = first,
            .end = @min(first + count, heights.len),
            .y = top,
            .gap = gap,
            .scale = if (scale > 0) scale else 1,
        };
    }

    pub const Place = struct { index: usize, y: f32, h: f32 };

    pub fn next(self: *SpacerCards) ?Place {
        if (self.index >= self.end) return null;
        const height = @max(self.heights[self.index], 0);
        const place: Place = .{ .index = self.index, .y = self.y, .h = height * self.scale };
        self.y += (height + self.gap) * self.scale;
        self.index += 1;
        return place;
    }
};

test {
    _ = @import("panel_cards_tests.zig");
}
