//! The `@`/`/` completion popup's height, measured in a real dvui frame.
//!
//! ⚠ A `dvui.FloatingWidget` is GIVEN a rect and does not grow to fit its
//! children: anything taller than the rect is clipped, silently. The popup's
//! height was a hard-coded 26 px per row plus the frame's padding taken from
//! the wrong token, which is short of what an 11 px mono label with `space_2xs`
//! above and below actually needs — so every row of the `/` popup was cut off
//! top and bottom where it met the message list, on every completion (gate run
//! 2026-09-04).
//!
//! The test measures the row the pane really draws and compares it with the
//! height `mentions.popupHeight` asks for. It fails on the old constant by
//! construction, because 26 is smaller than the number the font reports.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const mentions = @import("mentions.zig");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");

/// One popup row, exactly as `ChatPane.drawMentionPopup` builds it, inside a
/// floating widget sized by `mentions.popupHeight`.
const Popup = struct {
    /// Use the height the pane asks for (true), or the old hard-coded 26 (false).
    derived: bool,
    /// The font the row draws in. The point of the derived height is that it
    /// tracks this; the constant did not.
    font_size: u16,
    /// The height the row reported it needs, from the previous frame.
    row_needs: f32 = 0,
    /// The height the frame gave it.
    frame_gives: f32 = 0,
    /// The tallest font in the row, as dvui measured it.
    text_height: f32 = 0,

    pub fn draw(self: *Popup) void {
        const theme = ds.tokens.current;
        const text_height = @max(
            ds.font(self.font_size).textHeight(),
            ds.fontMono(self.font_size).textHeight(),
        );
        self.text_height = text_height;
        const row_height = if (self.derived)
            mentions.popupRowHeight(text_height, theme.space_2xs)
        else
            26;
        const popup_height = if (self.derived)
            mentions.popupHeight(1, row_height, theme.space_2xs, theme.border_width)
        else
            row_height + theme.space_xs * 2;

        var floating: dvui.FloatingWidget = undefined;
        floating.init(@src(), .{}, .{
            .rect = .{ .x = 20, .y = 20, .w = 280, .h = popup_height },
            .background = true,
            .border = dvui.Rect.all(theme.border_width),
            .padding = ds.padding(theme.space_2xs),
        });
        defer floating.deinit();
        self.frame_gives = floating.data().contentRect().h;

        var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer column.deinit();

        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_xs }, .{
            .expand = .horizontal,
            .padding = ds.paddingXY(theme.space_sm, theme.space_2xs),
        });
        dvui.labelNoFmt(@src(), "/test", .{}, .{
            .font = ds.fontMono(self.font_size),
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        dvui.labelNoFmt(@src(), "Run the project's play tests", .{}, .{
            .font = ds.font(self.font_size),
            .gravity_y = 0.5,
        });
        // The row's own min size, as dvui measured it last frame: what the row
        // NEEDS, whatever the frame is willing to give it.
        self.row_needs = row.data().min_size.h;
        row.deinit();
    }
};

test "the completion popup is tall enough for the row it draws" {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();
    const theme = ds.tokens.current;
    // Comfortably past what a 26 px row can hold, so the constant's failure is
    // unambiguous rather than a rounding coin flip.
    const big_font: u16 = theme.font_size_md * 3;

    // The derived height fits the row at every font the popup could be themed
    // with — that is the whole point of deriving it.
    for ([_]u16{ theme.font_size_sm, theme.font_size_md, big_font }) |size| {
        var body: Popup = .{ .derived = true, .font_size = size };
        try harness.settle(&body, 4);
        try std.testing.expect(body.row_needs > 0);
        try std.testing.expect(body.frame_gives >= body.row_needs);
    }

    // ⚠ And the hard-coded 26 does not track the font. Stated as arithmetic
    // over the height dvui really reported, because the harness draws at scale
    // 1 and the live clip needed 175 %: at that scale the 11 px face rounds to
    // a taller line than it does at 100 %, so a constant that is a pixel over
    // at one scale is a pixel under at the other. The live capture is the
    // evidence for that one; this is the rule that makes it impossible.
    var measured: Popup = .{ .derived = true, .font_size = big_font };
    try harness.settle(&measured, 4);
    try std.testing.expect(measured.text_height > 0);
    const old_height = 26 + theme.space_xs * 2;
    const new_height = mentions.popupHeight(
        1,
        mentions.popupRowHeight(measured.text_height, theme.space_2xs),
        theme.space_2xs,
        theme.border_width,
    );
    try std.testing.expect(new_height > old_height);
    // …and the derived height is exactly the row plus the frame, no slack.
    try std.testing.expectApproxEqAbs(
        measured.text_height + mentions.popup_row_slack + theme.space_2xs * 2 + theme.space_2xs * 2 + theme.border_width * 2,
        new_height,
        0.01,
    );
}

test "popupHeight is the rows plus the frame, and never zero-height" {
    // Two rows of 20 in a frame with 4 a side and a 1 px border.
    try std.testing.expectApproxEqAbs(@as(f32, 50), mentions.popupHeight(2, 20, 4, 1), 1e-4);
    // An empty popup still draws its "No matches" line, so it is one row tall.
    try std.testing.expectApproxEqAbs(@as(f32, 30), mentions.popupHeight(0, 20, 4, 1), 1e-4);
    // A row is its text plus padding above and below, plus the slack that keeps
    // an exact fit from rendering blank at a fractional display scale.
    try std.testing.expectApproxEqAbs(@as(f32, 23) + mentions.popup_row_slack, mentions.popupRowHeight(15, 4), 1e-4);
    try std.testing.expect(mentions.popup_row_slack > 0);
}

test "the popup's frames give the shared device back" {
    // A `dvui.FloatingWidget` is a SUBWINDOW, and a subwindow is where dvui
    // reaches for a render target of its own — the kind of object that does not
    // show up in any allocator's leak check and takes down a later, innocent
    // test instead (docs/TESTING.md).
    const device = try headless.sharedDevice();
    const theme = ds.tokens.current;

    // Warm up: fonts, pipelines and dvui's caches are built once per process.
    try popupCycle(theme.font_size_md);
    const guard = headless.CensusGuard.take(device.instance);
    for (0..3) |_| try popupCycle(theme.font_size_md);
    try guard.expectFlat("three mention-popup harness cycles");
}

/// One window on the shared device with the popup drawn in it, given back.
fn popupCycle(font_size: u16) !void {
    var harness = try harness_mod.openShared(std.testing.allocator, 400, 300);
    defer harness.deinit();
    harness.drawn = true;
    var body: Popup = .{ .derived = true, .font_size = font_size };
    try harness.settle(&body, 3);
    try std.testing.expect(harness.picture == .whole);
}
