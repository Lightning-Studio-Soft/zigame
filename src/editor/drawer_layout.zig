//! The inspect drawer's measured geometry (pure): what a frame measured of the
//! panel and the drawer (`PanelMeasure`, `DrawerMeasure`), the lane widths of a
//! vector row and a field row's width, and the tree's windowing and height
//! (`visibleRowWindow`, `treeListHeight`, `scrollToRow`). Re-exported by
//! `inspect_drawer.zig`.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const width = inspect_drawer.width;
const tree_rows_max = inspect_drawer.tree_rows_max;
const tree_rows_min = inspect_drawer.tree_rows_min;
const tree_rows_least = inspect_drawer.tree_rows_least;
const tree_block_fraction = inspect_drawer.tree_block_fraction;
const tree_height = inspect_drawer.tree_height;
const row_height = inspect_drawer.row_height;
const row_overscan = inspect_drawer.row_overscan;
const control_height = inspect_drawer.control_height;
const panel_floor = inspect_drawer.panel_floor;
const value_margin = drawer_fields.value_margin;
const field_label_max_width = drawer_fields.field_label_max_width;
const columnWidthFor = drawer_fields.columnWidthFor;
const field_min_width = drawer_widgets.field_min_width;

/// **What the property panel measured on the frame it last drew**, in PHYSICAL
/// pixels — the numbers "does the panel scroll to its last card" is answered
/// with, rather than by looking at a picture.
///
/// Everything here is written by `drawEntity` while it draws and read
/// afterwards (`InspectDrawer.panelMeasure`): a scroll extent is a relation
/// between three rects, and a rect a test computes for itself is a rect that
/// can agree with a broken layout.
///
/// ```zig
/// const measured = drawer.panelMeasure();
/// try std.testing.expect(measured.overshoot() <= 0); // the last card is in view
/// ```
pub const PanelMeasure = struct {
    /// The scroll container's content rect: what the panel actually shows.
    viewport: dvui.Rect.Physical = .{},
    /// The footer's border rect ("Add component" + "Delete entity"), which is
    /// OUTSIDE the scrolled content and must never cover a card.
    footer: dvui.Rect.Physical = .{},
    /// The border rect of the last card the panel drew, wherever the scroll
    /// offset put it — above the viewport, in it, or below it.
    last_card: dvui.Rect.Physical = .{},
    /// The scroll bar's THUMB, when the panel shows one. `null` is "everything
    /// fits"; dvui draws the overlay bar only while there is something to
    /// scroll, and a test that drags it has to know where it is.
    thumb: ?dvui.Rect.Physical = null,
    /// The scrolled content's whole height and the visible height, LOGICAL px.
    content_height: f32 = 0,
    viewport_height: f32 = 0,
    /// How far the panel is scrolled, and how far it is allowed to be
    /// (`dvui.ScrollInfo.scrollMax`), LOGICAL px.
    offset: f32 = 0,
    max_offset: f32 = 0,
    /// True while the panel has cards to show (a selection with components).
    drawn: bool = false,

    /// How far the last card's bottom edge falls below what the panel shows,
    /// in PHYSICAL pixels. `<= 0` is the whole card in view; a positive number
    /// is exactly the overlap a person sees behind the footer.
    pub fn overshoot(self: PanelMeasure) f32 {
        return (self.last_card.y + self.last_card.h) - (self.viewport.y + self.viewport.h);
    }

    /// How far the panel could still scroll but will not, LOGICAL px: the
    /// content that is taller than the extent dvui was given. `0` is a scroll
    /// extent that agrees with the content.
    pub fn unreachableHeight(self: PanelMeasure) f32 {
        return @max(0, self.content_height - self.viewport_height - self.max_offset);
    }
};

/// **What the drawer's own three blocks measured on the frame it last drew**,
/// in PHYSICAL pixels — the numbers "does a short window still have a property
/// panel" is answered with.
///
/// Written while the drawer draws (`draw`, `drawTree`, `drawEntity`) and read
/// afterwards (`InspectDrawer.drawerMeasure`). It is deliberately NOT part of
/// `PanelMeasure`: `drawEntity` replaces that whole struct as the panel draws,
/// and two of these three rects exist before it runs.
///
/// ```zig
/// const measured = drawer.drawerMeasure();
/// try std.testing.expect(measured.contains(measured.footer_seen));
/// ```
pub const DrawerMeasure = struct {
    /// The glass panel's border rect: the whole drawer.
    drawer: dvui.Rect.Physical = .{},
    /// The tree's list box — its scroll area's content rect, so its height
    /// divided by a row is how many rows a person can see.
    tree_list: dvui.Rect.Physical = .{},
    /// The name-and-id row's border rect, or an empty rect when nothing is
    /// selected and the drawer shows its "click an entity" line instead.
    name_row: dvui.Rect.Physical = .{},
    /// True once the drawer has drawn at least one frame.
    drawn: bool = false,

    /// How many whole rows the tree shows at `scale` physical pixels per
    /// logical one. The ruling is "never fewer than three"
    /// (`inspect_drawer.tree_rows_min`).
    pub fn treeRows(self: DrawerMeasure, scale: f32) f32 {
        if (!(scale > 0)) return 0;
        return @floor(self.tree_list.h / (row_height * scale));
    }

    /// Whether `rect` is inside the drawer, within half a physical pixel. An
    /// empty rect is never inside anything: "the footer was not drawn" is not
    /// "the footer is on screen".
    pub fn contains(self: DrawerMeasure, rect: dvui.Rect.Physical) bool {
        if (rect.w <= 0 or rect.h <= 0) return false;
        const slop: f32 = 0.5;
        return rect.x >= self.drawer.x - slop and
            rect.y >= self.drawer.y - slop and
            rect.x + rect.w <= self.drawer.x + self.drawer.w + slop and
            rect.y + rect.h <= self.drawer.y + self.drawer.h + slop;
    }
};

/// The `X` / `Y` / `Z` caption in front of a lane, in logical pixels. On the
/// 4 px grid, so the number box beside it starts on a physical pixel at every
/// scale, and wide enough that a mono `W` is not clipped (7.2 px in the
/// caption's 12 px Geist Mono). It was 12; the four it gave back went to the
/// number beside it, which at the body's 13 px needs them.
pub const lane_label_width: f32 = 8;

/// The gap between a lane's caption and its number box. On the grid like every
/// other editor gap (`ui_lint.grid`), which `space_3xs` (2) is not.
pub const lane_caption_gap: f32 = 4;

/// **What a vector row needs BESIDE its label column**, in logical pixels: the
/// value column's margins, one caption and one number field per lane, and a gap
/// between every pair. This is the number the label column is capped against
/// (`columnWidthFor`), so a card with a colour in it keeps four usable lanes.
pub fn laneCellsWidth(lanes: usize) f32 {
    if (lanes == 0) return 0;
    const count: f32 = @floatFromInt(lanes);
    const cells = count * (lane_label_width + field_min_width);
    const gaps = count * lane_caption_gap + (count - 1) * laneGap();
    return 2 * value_margin + cells + gaps;
}

/// **The room a lane's NUMBER has when its row sits beside the label
/// column**, in logical pixels: the row less the column, the gap after it and
/// the value group's margins, split between the lanes, less what each cell
/// spends around the glyphs — the caption and its gap, the number box's
/// margins, borders and `lane_padding_x` insets (`textFieldEx` with
/// `fill_cell`).
///
/// A lane cannot grow to fit its number, so the number re-spells to fit the
/// lane (`FieldOpts.fit_value`) — but "-100" has no shorter spelling, and a
/// FollowCamera's bounds are -100 out of the box. `drawField` compares each
/// number's best spelling with this and moves a row whose numbers do not fit
/// to the whole line under its label (`lanes_below`). A floor on every lane
/// instead (46 px) widened `laneCellsWidth` so far that a Transform beside a
/// MeshRenderer's "Receive Shadows" lost its inline lanes at the default
/// drawer.
pub fn laneTextRoomBeside(row_width: f32, column: f32, lanes: usize) f32 {
    if (lanes == 0) return 0;
    const theme = ds.tokens.current;
    const count: f32 = @floatFromInt(lanes);
    const span = row_width - column - theme.space_2xs - 2 * value_margin;
    const cell = (span - (count - 1) * laneGap()) / count;
    const around = lane_label_width + lane_caption_gap + 2 * layout.snap(value_margin) + 2 * layout.snap(theme.border_width) + 2 * lane_padding_x;
    return cell - around;
}

/// **The narrowest a vector row can be drawn at**, in logical pixels: the label
/// column such a row is allowed, then everything beside it.
pub fn laneRowWidth(lanes: usize, scale: f32) f32 {
    return columnWidthFor(field_label_max_width, lanes, scale) + laneCellsWidth(lanes);
}

/// The width a vector row's lane group is expected to get, in logical pixels:
/// the field row minus the widest label column and the margins around the value
/// column. A **static estimate**, used only on the first frame — the real
/// number comes from dvui (`InspectDrawer.drawLanes` reads the group's own
/// content rect), because the margins dvui puts around a label and an entry are
/// not ours to predict.
pub fn laneFieldSpace(lanes: usize) f32 {
    _ = lanes;
    return laneFieldSpaceIn(fieldRowWidth());
}

/// `laneFieldSpace` in a field row `row_width` logical pixels wide.
pub fn laneFieldSpaceIn(row_width: f32) f32 {
    return row_width - field_label_max_width - 2 * value_margin;
}

/// The gap between two lane cells — the number `laneWidths` divides the span
/// by, exposed so a test states the rule instead of restating a constant. On
/// the 4 px grid: `space_3xs` (2) is not, and every gap in the editor is.
pub fn laneGap() f32 {
    return ds.tokens.current.space_2xs;
}

/// The side of a colour row's swatch, inside its border, in logical pixels.
const color_swatch_side: f32 = 20;

/// **How wide a colour row's swatch is, border included** — what comes off
/// the row's span before its four lanes divide the rest (`drawLanes`). Snapped
/// to a whole physical pixel, because the lanes start where it ends.
pub fn colorSwatchOuter(scale: f32) f32 {
    return layout.snapAt(color_swatch_side + 2 * ds.tokens.current.border_width, scale);
}

/// The swatch's content size that makes its outer box `colorSwatchOuter`.
pub fn colorSwatchInner(scale: f32) f32 {
    return colorSwatchOuter(scale) - 2 * ds.tokens.current.border_width;
}

/// **How wide each lane CELL of a vector field is**, in logical pixels, given
/// the width `span` the row really gave the lane group. A cell holds the
/// lane's caption and its number box; the cells and the gaps between them fill
/// `span` exactly.
///
/// The rule, and the whole of the fix for the clipped `vec3` Z lane and the
/// `vec4` W lane that was never drawn at all:
///
///  1. A lane's width comes from the ROW, never from its content. dvui grows a
///     text entry's minimum size with the text in it and a horizontal box does
///     not shrink — it overflows and its last child vanishes silently, so one
///     long number in X took Z off the screen at 175 %.
///  2. At rest every lane is the same width: `span` divided by the lane count.
///     Equal lanes are what makes a vector read as one value.
///  3. While a lane is FOCUSED it may take what is left after every other lane
///     keeps `lane_min_width`, because the focused lane is showing the exact
///     value (`writeExactNumberText`) and that is the one moment a person
///     needs to read every digit. The others stay on screen, narrower — never
///     pushed off, which is the invariant that matters.
///  4. **Every cell boundary lands on a physical pixel.** Dividing a span by
///     three gives 61.25 and 82.33 logical pixels, which are a quarter and a
///     third of a pixel at 175 % — soft edges all the way along the row. The
///     CUMULATIVE offsets are snapped rather than the widths
///     (`layout.cellEdges`), so the error cannot accumulate and no lane differs
///     from its neighbour by more than one physical pixel.
///
/// Only the first `lanes` entries are meaningful.
pub fn laneWidths(span: f32, lanes: usize, focused: ?usize, scale: f32) [4]f32 {
    var widths: [4]f32 = @splat(lane_min_width);
    if (lanes == 0 or lanes > 4) return widths;
    const count: f32 = @floatFromInt(lanes);
    const gap = layout.snapAt(laneGap(), scale);
    // ⚠ **The span is the budget, even when it is less than
    // `lane_min_width` a lane.** Rounding it UP to the floor made the cells
    // wider than the row, and dvui gives an overflowing row's LAST child what
    // is left — a Light's A lane drew as a 3 px box. Short of room, every lane
    // gives the same few pixels and its number re-spells to fit
    // (`FieldOpts.fit_value`); none of them is absent. The floor still decides
    // how narrow the OTHER lanes get while one is focused (below).
    const usable = @max(span - (count - 1) * gap, count * lane_content_floor);

    const wide_lane = focused orelse {
        var edges: [5]f32 = undefined;
        layout.cellEdges(&edges, usable, lanes, scale);
        for (0..lanes) |lane| widths[lane] = edges[lane + 1] - edges[lane];
        return widths;
    };
    if (wide_lane >= lanes or lanes == 1) {
        var edges: [5]f32 = undefined;
        layout.cellEdges(&edges, usable, lanes, scale);
        for (0..lanes) |lane| widths[lane] = edges[lane + 1] - edges[lane];
        return widths;
    }
    const others: f32 = @floatFromInt(lanes - 1);
    const narrow = layout.snapAt(lane_min_width, scale);
    const wide = layout.snapAt(usable - others * narrow, scale);
    if (wide <= usable / count) {
        var edges: [5]f32 = undefined;
        layout.cellEdges(&edges, usable, lanes, scale);
        for (0..lanes) |lane| widths[lane] = edges[lane + 1] - edges[lane];
        return widths;
    }
    for (0..lanes) |lane| widths[lane] = narrow;
    widths[wide_lane] = wide;
    return widths;
}

/// What a field row is given to draw in: the drawer, minus its own border, the
/// component stack's padding (`space_md` a side), the component card's
/// (`space_sm` a side) and the scroll area's bar.
///
/// `laneRowWidth(3) <= fieldRowWidth()` is the rule that keeps a `vec3`'s Z
/// lane on screen; dvui overflows rather than shrinking, so a row that does not
/// fit does not look cramped — its last child is simply not there.
pub fn fieldRowWidth() f32 {
    return fieldRowWidthAt(width);
}

/// `fieldRowWidth` in a drawer `drawer_width` logical pixels wide — the one
/// every row is budgeted from once the drawer is narrower than `width`.
pub fn fieldRowWidthAt(drawer_width: f32) f32 {
    const theme = ds.tokens.current;
    return drawer_width - theme.border_width - 2 * theme.space_md - 2 * theme.space_sm - scrollbar_width;
}

/// dvui's scroll bar, reserved out of a field row's width.
const scrollbar_width: f32 = 14;

/// Which rows of a `row_height`-tall list are worth building widgets for, given
/// the scroll viewport. Pure arithmetic, so a 5,000-row tree costs the same
/// twenty rows to draw as a 20-row one, and it is unit-tested rather than
/// eyeballed.
///
/// `viewport_height` of 0 is the first frame, before the scroll area has
/// measured itself: show a screenful so the tree is never blank.
pub fn visibleRowWindow(viewport_y: f32, viewport_height: f32, count: usize) struct { first: usize, last: usize } {
    if (count == 0) return .{ .first = 0, .last = 0 };
    const height = if (viewport_height > 1) viewport_height else tree_height;
    const top = @max(0, viewport_y);
    const first_visible: usize = @intFromFloat(@floor(top / row_height));
    const rows_across: usize = @intFromFloat(@ceil(height / row_height));
    const first = first_visible -| row_overscan;
    const last = @min(count, first_visible + rows_across + row_overscan + 1);
    return .{ .first = @min(first, count), .last = @max(last, @min(first, count)) };
}

/// **How tall the scene tree's LIST is in a drawer this tall**, in logical
/// pixels — always a whole number of rows, so the list never ends on half of
/// one.
///
/// The tree used to be a fixed eight-row block whatever the window was, and a
/// fixed block in a short drawer eats the thing under it: at 1280 x 720 on a
/// 175 % display the drawer is 411 logical px, the header takes 45 and the
/// tree's block took 282 — leaving 84 for a 52 px name row, a property panel
/// and an 81 px footer, so the inspector showed a tree and no panel at all.
///
/// Three numbers decide it, in this order:
///
///  1. **The fraction.** The block — filter field, gaps, frame and list — may
///     take at most `tree_block_fraction` of the drawer.
///  2. **The panel's guarantee.** Whatever is left after `panel_reserve` (the
///     header, the divider, the name row, one `panel_floor` of property panel
///     and the footer) is the ceiling, so the panel and the footer are on
///     screen at any height the fraction alone would not save.
///  3. **The floor.** At least `tree_rows_min` rows even when the fraction
///     would give fewer — but never at the guarantee's expense: the footer's
///     Add component and Delete entity are always whole and clickable, and the
///     tree scrolls where the footer cannot. Squeezed by both, the tree gives
///     rows back down to `tree_rows_least` (ruled 2026-09-24: at 1280 x 720 on
///     a 175 % display the drawer is 320 px tall under the tool bar's row, and
///     a third row crushed the Delete button to 0.57 px).
///
/// `block_overhead` is everything in the block that is not the list itself and
/// `panel_reserve` everything below it that must stay visible; both are the
/// caller's, measured from the live theme (`InspectDrawer.treeBlockOverhead`,
/// `InspectDrawer.panelReserve`), which is what keeps this pure and testable.
///
///   const list = inspect_drawer.treeListHeight(411.43, 58.29, 204.43); // 84
/// **Everything in the tree's block that is not the list itself**, in logical
/// pixels, measured from the live theme: the wrap's own padding above and
/// below, the filter field with the margin every value widget carries, the gap
/// under it and the list box's two borders. The input `treeListHeight` needs to
/// turn a block budget into a number of rows.
pub fn treeBlockOverhead() f32 {
    const theme = ds.tokens.current;
    return 2 * layout.snap(theme.space_sm) +
        control_height + 2 * layout.snap(value_margin) +
        theme.space_2xs +
        2 * layout.snap(theme.border_width);
}

/// **Everything below the tree that must stay on screen**, in logical pixels:
/// the header bar, the divider under the tree, the name-and-id row, one
/// `panel_floor` of property panel and the footer's two controls. The tree may
/// never grow into this — that is the ruling the short window produced
/// (`treeListHeight`).
pub fn panelReserve() f32 {
    const theme = ds.tokens.current;
    const edge = layout.snap(theme.border_width);
    const pad_y = 2 * layout.snap(theme.space_sm);
    const header = row_height + pad_y + edge;
    const name_row = control_height + 2 * layout.snap(value_margin) + pad_y;
    const footer = 2 * control_height + theme.space_sm + pad_y + edge;
    return header + edge + name_row + panel_floor + footer;
}

pub fn treeListHeight(drawer_height: f32, block_overhead: f32, panel_reserve: f32) f32 {
    const by_fraction = rowsIn(drawer_height * tree_block_fraction - block_overhead);
    const by_guarantee = rowsIn(drawer_height - panel_reserve - block_overhead);
    const rows = @min(@max(by_fraction, tree_rows_min), by_guarantee);
    return std.math.clamp(rows, tree_rows_least, tree_rows_max) * row_height;
}

/// Whole tree rows in `room` logical pixels; none in no room at all.
fn rowsIn(room: f32) f32 {
    return if (room > 0) @floor(room / row_height) else 0;
}

/// The scroll offset that keeps row `index` on screen: unchanged when it is
/// already inside the viewport, otherwise the smallest move that brings it to
/// the near edge. Pure, so "arrow-key navigation follows the selection" is a
/// test rather than a thing to squint at.
pub fn scrollToRow(viewport_y: f32, viewport_height: f32, index: usize, count: usize) f32 {
    if (count == 0) return viewport_y;
    const height = if (viewport_height > 1) viewport_height else tree_height;
    const top = @as(f32, @floatFromInt(index)) * row_height;
    const bottom = top + row_height;
    const limit = @max(0, @as(f32, @floatFromInt(count)) * row_height - height);
    if (top < viewport_y) return @min(top, limit);
    if (bottom > viewport_y + height) return @min(bottom - height, limit);
    return viewport_y;
}

/// **Room after the last glyph**, in logical pixels: a text entry draws a caret
/// at the end of its text, and a box sized to exactly its glyphs puts that
/// caret on the border. On the 4 px grid, like every other editor length.
pub const text_caret_slack: f32 = 4;
/// The SMALLEST the number box of a RANGED field is drawn — it shares its row
/// with a slider, and a box that shrank with its value would make the slider
/// jump every time the number lost a digit. On the 4 px grid so the slider
/// takes a whole-pixel remainder. Its own text raises it (`FieldOpts.min_text`).
pub const ranged_field_width: f32 = 68;
/// **The narrowest a slider's track is allowed to CLAIM**, in logical pixels.
/// `ds.slider` asks for 160, which does not fit a 360 px drawer's field row
/// beside a label column and a number box — and the child that gave way was the
/// number (`drawFloat`, and the ⚠ there). The slider expands, so this is only
/// what it reserves, never what it gets: on a normal row it still draws about a
/// hundred. On the 4 px grid.
pub const slider_min_width: f32 = 64;
/// Horizontal padding inside a vector lane's number box. Narrower than the
/// design system's `sm` input (10 a side): four lanes of a quaternion have to
/// share 360 px with their captions, and padding is the cheapest thing to give
/// up — an unreadable number in a roomy box is not a better trade.
pub const lane_padding_x: f32 = 4;
/// The narrowest a lane's cell may be drawn, OUTER width — its caption, its
/// number box, and that box's own padding and border. A lane squeezed to this
/// is one whose neighbour has the keyboard (`laneWidths`), and it still has to
/// be READ: at 30 px the box was eight pixels of text, which is "visible" in
/// the sense that a person can see there is a box there. Fifty-two shows about
/// four characters, and still leaves a focused lane of a quaternion ten.
const lane_min_width: f32 = 52;
/// The content floor a lane's entry asks for. Deliberately tiny: the CELL
/// around it is the width, and an entry whose minimum does not fit is exactly
/// how the last lane used to be pushed out of the drawer.
pub const lane_content_floor: f32 = 2;
