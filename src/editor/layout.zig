//! **Editor layout arithmetic: one place that knows about the pixel grid.**
//!
//! Every pane of the editor is laid out in LOGICAL pixels and drawn at a scale
//! the display chooses (1.0, 1.75 on a test machine, 2.0 on a retina one).
//! A logical length is only ever drawn cleanly when it lands on a whole
//! PHYSICAL pixel: at 1.75 a one-pixel border is 1.75 physical pixels, which the
//! rasteriser paints as two grey rows instead of one dark one, and every edge
//! below it inherits the fraction. That is most of what "blurry at 175 %" means,
//! and the `snapped` rule of `ui_lint.zig` is the measurement of it.
//!
//! So: **every editor-side padding, border, gap or size that draws or moves an
//! edge goes through `snap`.** The design system's own internals are the design
//! system's to snap; this file is the editor's side of the deal.
//!
//! Usage:
//!   .border = dvui.Rect.all(layout.snap(theme.border_width)),
//!   .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm)),
//!   const row_height = layout.snap(28);
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");

/// **A logical length whose physical edge lands on a whole pixel.** At scale 1
/// this is `@round`; at 1.75 it turns 1 into 1.1428…, which is exactly two
/// physical pixels; at 2 it turns 0.5 into 0.5 and leaves 12 alone.
///
/// A positive length never collapses to nothing: a hairline that rounds to zero
/// physical pixels is given one, because an invisible border is a worse answer
/// than a slightly thick one. Zero stays zero (a caller asking for no border).
pub fn snapAt(logical: f32, scale: f32) f32 {
    if (!std.math.isFinite(logical) or !std.math.isFinite(scale) or !(scale > 0)) return logical;
    if (logical == 0) return 0;
    const physical = @round(logical * scale);
    if (logical > 0 and physical < 1) return 1 / scale;
    if (logical < 0 and physical > -1) return -1 / scale;
    return physical / scale;
}

/// `snapAt` at the live window's scale. Only callable inside a frame (it reads
/// `dvui.windowNaturalScale`), which is where layout numbers are wanted anyway.
pub fn snap(logical: f32) f32 {
    return snapAt(logical, dvui.windowNaturalScale());
}

/// A whole rectangle of paddings or margins, each side snapped. dvui's `Rect`
/// carries `x`/`y` as the left/top inset and `w`/`h` as the right/bottom one,
/// so all four are lengths and all four are snapped the same way.
pub fn snapEdges(edges: dvui.Rect) dvui.Rect {
    return .{
        .x = snap(edges.x),
        .y = snap(edges.y),
        .w = snap(edges.w),
        .h = snap(edges.h),
    };
}

/// **Left edges for `count` cells across `span`, each on a physical pixel.**
///
/// Dividing a span into equal parts is what puts a vector row's lanes at
/// 61.25 and 82.33 logical pixels — fractions that are never whole physical
/// pixels at any scale. Snapping each cell's WIDTH separately does not fix it
/// either, because the errors accumulate along the row. Snapping the cumulative
/// OFFSET does: every boundary is on the grid, the widths differ by at most one
/// physical pixel, and they still add up to the span exactly.
///
/// Answers `count + 1` offsets (the last is `span`), relative to the group's
/// own left edge — so the group has to start on a pixel too.
pub fn cellEdges(offsets: []f32, span: f32, count: usize, scale: f32) void {
    std.debug.assert(offsets.len >= count + 1);
    if (count == 0) return;
    const total: f32 = @floatFromInt(count);
    for (0..count + 1) |index| {
        const share: f32 = @floatFromInt(index);
        offsets[index] = snapAt(span * share / total, scale);
    }
    offsets[count] = snapAt(span, scale);
}

/// **The height of one editor control**, and so of one row that holds them: a
/// tree row, a property row, a strip. The design system's `sm` size.
pub const control_height: f32 = 28;

/// **The most a sheet's list asks for itself.** A scroll area asks for its
/// whole content, which would push the rows under it off the sheet, so the
/// list sits in a box that asks for no more than this and takes what is left.
/// `preview_pane.fittedSheetRect` gives such a sheet the list's real height.
pub const list_viewport: f32 = 25;

/// **Where a label's words start in its box** (dvui's own label inset). A row
/// of buttons, chips or a field under a sheet's words is moved in by as much,
/// so that everything on the sheet starts on one line.
pub const text_inset: f32 = 6;

/// What a row keeps for a name when its buttons need the room. A name with this
/// as its most takes whatever is left beside them, and ends in "…" there.
pub const name_least: f32 = 40;

/// **A design-system button at the editor's control height.**
///
/// `ds.button(...).size(.sm)` is 28 logical pixels tall — it pins its CONTENT
/// height to the target minus its own padding and border, so a row of mixed
/// variants shares one centre line and the height does not drift with the font
/// (dvui-ds `f42e631`). This wrapper is now only "the `sm` variant, named once"
/// so every editor button agrees without each call site saying `.size(.sm)`.
///
/// ⚠ It used to pass a padding computed from the caption's line height, because
/// the design system DERIVED the height from the font and the editor's 10 px
/// face came out at 25 — three pixels short of the icon buttons beside it, and
/// 43.75 physical at 175 %, a height no position can put on the grid. Measured
/// again at the new pin (`zigame ui dump --pane chat --scale 1.75`): 28.00
/// logical either way, same widths, so the workaround is gone.
///
/// Usage (everything else chains as before):
///   if (layout.button(@src(), "Copy", .ghost).draw()) { … }
pub const Button = @TypeOf(ds.button(dummy_source, ""));

/// A source location that exists only so `Button` can name the design system's
/// builder type, which is not exported under a name of its own.
const dummy_source: std.builtin.SourceLocation = .{
    .module = "editor",
    .file = "layout.zig",
    .fn_name = "button",
    .line = 0,
    .column = 0,
};

pub fn button(src: std.builtin.SourceLocation, label: []const u8, style: ds.tokens.Variant) Button {
    return ds.button(src, label)
        .size(.sm)
        .variant(style);
}

/// **A button without a frame that begins a line.** Nothing shows where such a button
/// starts, so its words stand on the edge of the text above it. One that follows another
/// button in its row is a plain `.ghost`: there the inset is the space between the two.
pub fn lineButton(src: std.builtin.SourceLocation, label: []const u8) Button {
    return button(src, label, .ghost).padding(ds.paddingXY(0, snap(ds.tokens.current.space_2xs)));
}

/// `lineButton` for what folds open under it, with the chevron the chat's own folds have.
pub fn foldButton(src: std.builtin.SourceLocation, label: []const u8, open: bool) Button {
    const line = lineButton(src, label);
    // Two names: the name is the picture's key in dvui's icon cache.
    return if (open) line.icon("fold_open", ds.icons.chevron_down) else line.icon("fold_shut", ds.icons.chevron_right);
}

/// **A logical length rounded UP to the next whole physical pixel.** For a box
/// that has to contain something of its natural height while still ending on
/// the grid: rounding down would clip it.
pub fn snapUp(logical: f32) f32 {
    const scale = dvui.windowNaturalScale();
    if (!std.math.isFinite(logical) or !(scale > 0)) return logical;
    return @ceil(logical * scale) / scale;
}

/// **A logical length rounded DOWN to a whole physical pixel.** For a value
/// that has a ceiling of its own — a scroll offset clamped to the content —
/// where rounding up would be clamped straight back to the fraction.
pub fn snapDown(logical: f32) f32 {
    const scale = dvui.windowNaturalScale();
    if (!std.math.isFinite(logical) or !(scale > 0)) return logical;
    return @floor(logical * scale) / scale;
}

/// **A row whose height is its content's, rounded up to a whole physical
/// pixel.** The caller owns the box and must `deinit` it.
///
/// A design-system card sizes itself from its fonts — 63.43 logical pixels, say
/// — and a stack of them puts every card after the first at a fractional
/// physical y, however carefully the stack's own gaps are chosen. A row that
/// rounds its content up hands the NEXT row a whole pixel to start on, at a cost
/// of under one physical pixel of height. dvui measures a widget on the frame
/// BEFORE it lays it out, so the height comes from `minSizeGet` of the same id
/// this call is about to make; the first frame of a new row is unrounded and
/// every frame after it is not.
pub fn snappedRow(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = snappedHeight(src, id_extra, 0) },
    });
}

/// **The `min_size_content.h` that makes a box end on a whole physical pixel**:
/// what dvui measured for the widget this `src` and `id_extra` will make, last
/// frame, rounded up, minus the `frame` it adds around its content (padding,
/// border and margin, both sides).
///
/// â  `frame` is not optional bookkeeping: `WidgetData.min_size` INCLUDES the
/// frame, so feeding it back into `min_size_content` without subtracting it
/// grows the box by its own padding on every frame â a widget that creeps down
/// the window while nothing is happening.
///
/// **Nothing, under dvui's `snap_to_pixels`** (the default since the
/// 2026-09-24 pin): dvui then rounds every widget's measured min size up to a
/// whole physical pixel itself, so there is nothing left to round — and the
/// box's own last measure INCLUDES the minimum fed back here, so feeding it
/// back could only ever grow: a chat card that shrank in place kept its
/// tallest height and pushed the conversation down behind a gap (the Phase 13
/// live drive; `layout_frame_tests.zig`).
pub fn snappedHeight(src: std.builtin.SourceLocation, id_extra: usize, frame: f32) f32 {
    if (dvui.snapToPixels()) return 0;
    const id = dvui.parentGet().extendId(src, id_extra);
    const size = dvui.minSizeGet(id) orelse return 0;
    return @max(0, snapUp(size.h) - frame);
}

/// **A cell whose WIDTH is its content's, rounded up to a whole physical
/// pixel.** For a control whose width comes from a font — a label button — with
/// something after it in the row: the control expands into the cell, so both of
/// its vertical edges land on the grid, and so does whatever follows.
/// The caller owns the box and must `deinit` it. Under `snap_to_pixels` dvui
/// rounds the measure itself and nothing is fed back, so the cell shrinks with
/// its label ("Explaining…" back to "Explain") — see `snappedHeight`.
pub fn snappedCell(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    const id = dvui.parentGet().extendId(src, id_extra);
    const measured: f32 = if (dvui.snapToPixels()) 0 else if (dvui.minSizeGet(id)) |size| snapUp(size.w) else 0;
    return dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = measured, .h = 0 },
        .gravity_y = 0.5,
    });
}

/// **The split ratio of a horizontal `dvui.paned`, snapped so the two panes
/// meet on a physical pixel.**
///
/// `PanedWidget.rectFor` gives the first pane `(content - handle_gap) * ratio`,
/// and a ratio a person dragged to is any real number: 0.30 of 1396 is 418.8
/// logical, which is 732.9 physical at 175 % — so the chat's right edge, the
/// preview's left edge, the drawer's whole left edge and every padding, row and
/// icon inside it were a tenth of a pixel out, all from one number. Snapping
/// the WIDTH and answering the ratio that produces it fixes the column.
///
/// The ratio a person's drag SAVED is the unsnapped one; this is only what the
/// frame is laid out with, so the setting does not drift with the display.
pub fn snapSplitRatio(ratio: f32, total_width: f32, handle_gap: f32, scale: f32) f32 {
    const usable = total_width - handle_gap;
    if (!(usable > 1) or !std.math.isFinite(ratio)) return ratio;
    return snapAt(usable * ratio, scale) / usable;
}

test {
    _ = @import("layout_tests.zig");
    _ = @import("layout_frame_tests.zig");
    // One type scale: every size a pane draws text in comes from it.
    _ = @import("type_scale_tests.zig");
}
