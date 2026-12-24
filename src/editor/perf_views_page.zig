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

/// Draw the page into `column`, with `shown` on. `no_room`: the textures'
/// budget lacks some for what the picture shows. The view whose button was
/// pressed, or null.
pub fn draw(column: *page_rows.Column, shown: View, no_room: bool) ?View {
    const pressed = page_rows.choices(@src(), View, shown, buttonTag, column);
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
    for (shown.advices(no_room), 0..) |advice, index| {
        column.words(@src(), plain(arena, advice), wordOptions(chrome.onGlass(.muted), if (index == 0) advice_tag else null, index + 1));
    }
    return pressed;
}

test {
    _ = @import("perf_views_page_tests.zig");
}
