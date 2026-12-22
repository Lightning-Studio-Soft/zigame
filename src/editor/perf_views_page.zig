//! **The performance panel's "Views" page** (docs/RENDERING.md → "Views of
//! what a picture costs"): the game's picture in the colours of what it costs,
//! one question at a time, what each colour is, and what to do where it is.
//!
//! Which view is shown is the session's (`Session.debug_view`), so this page
//! and the agent's `set_debug_draw` can never disagree. It is shown for as
//! long as the panel is open (`PerfOverlay.syncView`).
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const views = @import("../debug_draw/views.zig");
const plain = @import("../harness/frame_report_words.zig").plain;
const page_rows = @import("perf_page_rows.zig");
const swatch = @import("perf_overlay.zig").swatch;

const View = views.View;
const wordOptions = page_rows.wordOptions;

/// The tags a test reads and presses the page by.
pub const shows_tag = "perf.views.shows";
pub const advice_tag = "perf.views.advice";

/// The tag of `view`'s button.
pub fn buttonTag(view: View) []const u8 {
    return switch (view) {
        inline else => |tag| "perf.view." ++ @tagName(tag),
    };
}

/// The tag of a colour's row, the first colour 0.
pub fn stepTag(index: usize) []const u8 {
    return switch (index) {
        inline 0...views.most_steps - 1 => |place| "perf.views.step." ++ [_]u8{'0' + place},
        else => unreachable,
    };
}

/// As many to a row as the panel is wide.
const button_rows = [_][]const View{
    &.{ .none, .overdraw, .lights, .shadows },
    &.{ .detail, .textures, .hidden },
};

/// Draw the page into `column`, with `shown` on. The view whose button was
/// pressed, or null.
pub fn draw(column: *page_rows.Column, shown: View) ?View {
    const pressed = drawButtons(column, shown);
    const arena = dvui.currentWindow().arena();
    column.words(@src(), shown.shows(), wordOptions(chrome.onGlass(.secondary), shows_tag, 0));
    if (shown.steps().len != 0) {
        // Rows of one list: closer than two paragraphs.
        var steps = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(ds.tokens.current.space_2xs) }, .{ .expand = .horizontal });
        defer steps.deinit();
        for (shown.steps(), 0..) |step, index| {
            const row = layout.snappedRow(@src(), index);
            defer row.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = page_rows.sides() });
            defer line.deinit();
            swatch(.{ .r = step.color[0], .g = step.color[1], .b = step.color[2] }, 0);
            var options = wordOptions(chrome.onGlass(.primary), stepTag(index), 0);
            options.padding = dvui.Rect.all(0);
            column.words(@src(), step.says, options);
        }
    }
    for (shown.advices(), 0..) |advice, index| {
        column.words(@src(), plain(arena, advice), wordOptions(chrome.onGlass(.muted), if (index == 0) advice_tag else null, index + 1));
    }
    return pressed;
}

fn drawButtons(column: *page_rows.Column, shown: View) ?View {
    var pressed: ?View = null;
    const height = layout.snap(layout.control_height);
    // As close to one another as the pages' own row above is: without the gap
    // that the body leaves between its lines.
    var rows = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer rows.deinit();
    for (button_rows, 0..) |row_views, row_index| {
        var row = dvui.box(@src(), .{}, .{ .id_extra = row_index, .expand = .horizontal, .min_size_content = .{ .w = 0, .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height } });
        defer row.deinit();
        column.drew(row.data());
        // One group of buttons, not a label and a value under the title's.
        var group = dvui.box(@src(), .{ .dir = .horizontal, .gap = page_rows.choiceGap() }, .{ .expand = .vertical });
        defer group.deinit();
        for (row_views, 0..) |view, index| {
            if (page_rows.choice(@src(), view.label(), view == shown, buttonTag(view), index)) pressed = view;
        }
    }
    return pressed;
}

test {
    _ = @import("perf_views_page_tests.zig");
}
