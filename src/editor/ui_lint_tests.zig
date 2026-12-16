//! **One passing and one failing dump per rule.**
//!
//! Every test builds a synthetic `ui_lint.Frame` by hand — no dvui, no GPU, no
//! editor — and runs exactly ONE rule over it (`only`), so a finding names the
//! rule that produced it and a green test means that rule, not the absence of
//! another. The pairs are the specification: if you want to know what
//! `row_centre` means, read the two frames it is given.
const std = @import("std");
const ui_lint = @import("ui_lint.zig");

const Widget = ui_lint.Widget;
const Frame = ui_lint.Frame;
const Rule = ui_lint.Rule;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

/// Every rule except `wanted`, by value — a comptime array the caller keeps on
/// its own stack, because returning a pointer to one would escape its scope.
fn everythingBut(comptime wanted: Rule) [ui_lint.rule_count - 1]Rule {
    var out: [ui_lint.rule_count - 1]Rule = undefined;
    var slot: usize = 0;
    for (std.meta.tags(Rule)) |rule| {
        if (rule == wanted) continue;
        out[slot] = rule;
        slot += 1;
    }
    return out;
}

/// Run one rule over `widgets`.
fn only(comptime rule: Rule, widgets: []const Widget, scale: f32) !ui_lint.Findings {
    const skip = comptime everythingBut(rule);
    return ui_lint.lint(allocator, .{
        .pane = "test",
        .scale = scale,
        .widgets = widgets,
    }, .{ .skip = &skip, .snap_above_scale_one = true });
}

/// A parent box with one child, the shape most rules are about.
fn box(parent: ?usize, depth: u16, name: []const u8, rect: ui_lint.Rect) Widget {
    return .{
        .parent = parent,
        .depth = depth,
        .name = name,
        .src_file = "made_up.zig",
        .src_fn = "draw",
        .src_line = 10 + depth,
        .border = rect,
        .content = rect,
        .background_rect = rect,
        .physical = rect,
    };
}

// ─── centred ────────────────────────────────────────────────────────────────

test "centred: an icon in the middle of its chip passes" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 20, .h = 20 }),
        box(0, 1, "", .{ .x = 4, .y = 4, .w = 12, .h = 12 }),
    };
    widgets[0].background = true;
    var findings = try only(.centred, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "centred: an icon with no horizontal gravity is reported, with the number" {
    // The real chip: a 20x20 background box, a 12x12 icon at x = 0 because the
    // icon carries `gravity_y = 0.5` and no `gravity_x`.
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 20, .h = 20 }),
        box(0, 1, "", .{ .x = 0, .y = 4, .w = 12, .h = 12 }),
    };
    widgets[0].background = true;
    widgets[1].gravity_y = 0.5;
    var findings = try only(.centred, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(Rule.centred, findings.items[0].rule);
    // 6 (the icon's centre) against 10 (the chip's): four pixels left.
    try expectEqual(@as(f32, -4), findings.items[0].measured[0]);
    try expectEqual(@as(u32, 11), findings.items[0].src_line);
}

test "centred: a box with two children is not a chip" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "", .{ .x = 0, .y = 4, .w = 12, .h = 12 }),
        box(0, 1, "", .{ .x = 20, .y = 4, .w = 12, .h = 12 }),
    };
    widgets[0].background = true;
    var findings = try only(.centred, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

// ─── elided ─────────────────────────────────────────────────────────────────

test "elided: a label that fits passes" {
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].min_size = .{ .w = 58, .h = 15 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "elided: a label wider than its room is reported with how much is cut" {
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].min_size = .{ .w = 88, .h = 15 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 26), findings.items[0].measured[0]);
    try expectEqual(ui_lint.Severity.err, findings.items[0].severity);
}

test "elided: a margin the capture cannot see is estimated away, not reported" {
    // A label with an 8 px margin that FITS: dvui's min_size is 8 wider than
    // the border rect on both axes, and the rule must not read that as a cut.
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].min_size = .{ .w = 70, .h = 23 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "elided: a margin on one axis only is measured, not estimated from the other" {
    // dvui's capture records the margin rect now (`Debug.CapturedWidget.
    // rect_margin`), so the rule stops guessing. The guess read the margin off
    // the VERTICAL slack, which is zero for a widget whose margin is only
    // horizontal — so a dropdown with 4 px either side that fits exactly was
    // "8 px cut off".
    var widgets = [_]Widget{
        box(null, 0, "Dropdown", .{ .x = 4, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].margin = .{ .x = 0, .y = 0, .w = 70, .h = 15 };
    widgets[0].min_size = .{ .w = 70, .h = 15 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "elided: a widget squeezed on both axes reports the whole cut, not the cut minus a guess" {
    // No margin at all, and less height than it asked for: the estimate took
    // the 8 px of vertical squeeze for a margin and under-reported the cut by
    // exactly that. With the margin measured the number is the real one.
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].margin = widgets[0].border;
    widgets[0].min_size = .{ .w = 88, .h = 23 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 26), findings.items[0].measured[0]);
}

test "elided: a widget that expands horizontally is never elided" {
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].min_size = .{ .w = 200, .h = 15 };
    widgets[0].expand = .horizontal;
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

// ─── clipped ────────────────────────────────────────────────────────────────

/// One number box with a border, 10 px of padding a side, and a value in it.
/// `content_w` is the room the text really gets; `text_w` is what the call site
/// measured the text at.
fn numberBox(text: []const u8, text_w: f32, content_w: f32, out: *[1]Widget) []Widget {
    out[0] = box(null, 0, "TextEntry", .{ .x = 0, .y = 0, .w = content_w + 20, .h = 28 });
    out[0].content = .{ .x = 10, .y = 6, .w = content_w, .h = 16 };
    out[0].text = text;
    out[0].text_width = text_w;
    // A fixed-width control asks for exactly what it got, which is why `elided`
    // is blind to this and `clipped` is not.
    out[0].min_size = .{ .w = content_w + 20, .h = 28 };
    return out;
}

test "clipped: a number box wider than its value passes" {
    var storage: [1]Widget = undefined;
    const widgets = numberBox("45", 12.5, 45.7, &storage);
    var findings = try only(.clipped, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "clipped: a value wider than its box is reported with how much is cut" {
    // The Spinner's Speed box, as `tests/ui/drawer_end@1.75.png` drew it: `45`
    // in a box with room for about one glyph.
    var storage: [1]Widget = undefined;
    const widgets = numberBox("45", 12.5, 6.5, &storage);
    var findings = try only(.clipped, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(ui_lint.Rule.clipped, findings.items[0].rule);
    try expectEqual(ui_lint.Severity.err, findings.items[0].severity);
    try expectEqual(@as(f32, 6), findings.items[0].measured[0]);
}

test "clipped: `elided` cannot see the same box, which is why this rule exists" {
    var storage: [1]Widget = undefined;
    const widgets = numberBox("45", 12.5, 6.5, &storage);
    var findings = try only(.elided, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "clipped: a widget nobody measured is never reported" {
    // Text with no width, and a width with no text: both are "nobody said", and
    // a guess about a glyph is worse than a gap.
    var storage: [1]Widget = undefined;
    var widgets = numberBox("45", 0, 6.5, &storage);
    var without_width = try only(.clipped, widgets, 1);
    defer without_width.deinit();
    try expectEqual(@as(usize, 0), without_width.items.len);

    widgets[0].text = "";
    widgets[0].text_width = 40;
    var without_text = try only(.clipped, widgets, 1);
    defer without_text.deinit();
    try expectEqual(@as(usize, 0), without_text.items.len);
}

test "clipped: half a pixel over is not a finding" {
    var storage: [1]Widget = undefined;
    const widgets = numberBox("45", 46.2, 45.7, &storage);
    var findings = try only(.clipped, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "clipped: a widget that is not on screen is not reported" {
    var storage: [1]Widget = undefined;
    var widgets = numberBox("45", 12.5, 6.5, &storage);
    widgets[0].visible = false;
    var findings = try only(.clipped, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

// ─── column ─────────────────────────────────────────────────────────────────

/// Three field rows in a panel: label at x = 0, value at `value_x`.
fn columnFrame(value_x: [3]f32, out: *[10]Widget) []Widget {
    out[0] = box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 200, .h = 90 });
    var slot: usize = 1;
    for (value_x, 0..) |x, row| {
        const top: f32 = @floatFromInt(row * 30);
        out[slot] = box(0, 1, "Box", .{ .x = 0, .y = top, .w = 200, .h = 24 });
        const row_index = slot;
        slot += 1;
        out[slot] = box(row_index, 2, "Label", .{ .x = 0, .y = top, .w = 60, .h = 20 });
        slot += 1;
        out[slot] = box(row_index, 2, "TextEntry", .{ .x = x, .y = top, .w = 100, .h = 20 });
        slot += 1;
    }
    return out[0..slot];
}

/// The shell's own shape: a short caption row above a tall split pane. Both are
/// "a container with two or more children side by side", which is all the rule
/// used to require of a row.
fn chromeFrame(out: *[8]Widget) []Widget {
    out[0] = box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 1400, .h = 860 });
    // The title bar: a wordmark and a readout, 36 px tall.
    out[1] = box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 1400, .h = 36 });
    out[2] = box(1, 2, "Label", .{ .x = 12, .y = 10, .w = 60, .h = 16 });
    out[3] = box(1, 2, "Label", .{ .x = 1200, .y = 10, .w = 180, .h = 16 });
    // The paned under it: two panes side by side, 824 px tall.
    out[4] = box(0, 1, "Paned", .{ .x = 0, .y = 36, .w = 1400, .h = 824 });
    out[5] = box(4, 2, "Box", .{ .x = 0, .y = 36, .w = 530, .h = 824 });
    out[6] = box(4, 2, "Box", .{ .x = 534, .y = 36, .w = 866, .h = 824 });
    return out[0..7];
}

test "column: a title bar and the pane under it are not two rows of a grid" {
    // **Found by the live `/ui-dump` at 175 %** (2026-09-05): the shell's root
    // read as a two-row column and the rule asked the preview pane's left edge
    // (534) to line up with the wordmark's readout (1200). Invisible to a
    // headless dump, which draws no title bar. Rows of one grid are the same
    // KIND of row; 36 px and 824 px are not.
    var storage: [8]Widget = undefined;
    const widgets = chromeFrame(&storage);
    var findings = try only(.column, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "column: rows of comparable height still report a value out of the column" {
    // The narrowing must not blunt the rule: make the same two rows the same
    // height and the misaligned second lane comes straight back.
    var storage: [8]Widget = undefined;
    const widgets = chromeFrame(&storage);
    storage[4].border.h = 40;
    storage[5].border.h = 40;
    storage[6].border.h = 40;
    var findings = try only(.column, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
}

test "comparableHeights is the ratio, not the difference" {
    const rows = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 28 }),
        box(null, 0, "Box", .{ .x = 0, .y = 30, .w = 100, .h = 48 }),
        box(null, 0, "Box", .{ .x = 0, .y = 80, .w = 100, .h = 900 }),
    };
    // A two-line row beside a one-line one: the same kind of row.
    try std.testing.expect(ui_lint.comparableHeights(&rows, &.{ 0, 1 }));
    // A row and a whole pane: not.
    try std.testing.expect(!ui_lint.comparableHeights(&rows, &.{ 0, 2 }));
    // Exactly at the ratio still counts; a hair over does not.
    try std.testing.expect(ui_lint.comparableHeights(&.{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 10, .h = 20 }),
        box(null, 0, "Box", .{ .x = 0, .y = 30, .w = 10, .h = 60 }),
    }, &.{ 0, 1 }));
    try std.testing.expect(!ui_lint.comparableHeights(&.{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 10, .h = 20 }),
        box(null, 0, "Box", .{ .x = 0, .y = 30, .w = 10, .h = 61 }),
    }, &.{ 0, 1 }));
}

test "column: three rows whose values share a left edge pass" {
    var storage: [10]Widget = undefined;
    const widgets = columnFrame(.{ 62, 62, 62 }, &storage);
    var findings = try only(.column, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "column: the one row whose value starts elsewhere is reported" {
    var storage: [10]Widget = undefined;
    const widgets = columnFrame(.{ 62, 68, 62 }, &storage);
    var findings = try only(.column, widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 6), findings.items[0].measured[0]);
    try expectEqual(@as(f32, 62), findings.items[0].measured[2]);
}

// ─── row_centre ─────────────────────────────────────────────────────────────

test "row_centre: a label and a field on the row's centre line pass" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 200, .h = 24 }),
        box(0, 1, "Label", .{ .x = 0, .y = 5, .w = 60, .h = 14 }),
        box(0, 1, "TextEntry", .{ .x = 62, .y = 2, .w = 100, .h = 20 }),
    };
    var findings = try only(.row_centre, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "row_centre: a label sitting two pixels high is reported" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 200, .h = 24 }),
        box(0, 1, "Label", .{ .x = 0, .y = 3, .w = 60, .h = 14 }),
        box(0, 1, "TextEntry", .{ .x = 62, .y = 2, .w = 100, .h = 20 }),
    };
    var findings = try only(.row_centre, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, -2), findings.items[0].measured[0]);
}

// ─── hit_target ─────────────────────────────────────────────────────────────

test "hit_target: a 28 px icon button passes" {
    const widgets = [_]Widget{
        box(null, 0, "Button", .{ .x = 0, .y = 0, .w = 28, .h = 28 }),
    };
    var findings = try only(.hit_target, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "hit_target: a 20 px button is reported once, with both sides" {
    const widgets = [_]Widget{
        box(null, 0, "Button", .{ .x = 0, .y = 0, .w = 20, .h = 18 }),
    };
    var findings = try only(.hit_target, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 20), findings.items[0].measured[0]);
    try expectEqual(@as(f32, 18), findings.items[0].measured[1]);
}

test "hit_target: a tag is enough to make a plain box clickable" {
    var widgets = [_]Widget{
        box(null, 0, "", .{ .x = 0, .y = 0, .w = 16, .h = 16 }),
    };
    widgets[0].tag = "tree_row_toggle_button";
    var findings = try only(.hit_target, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
}

// ─── grid ───────────────────────────────────────────────────────────────────

test "grid: eight-pixel gaps pass" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 200, .h = 24 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "Box", .{ .x = 48, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "Box", .{ .x = 92, .y = 0, .w = 40, .h = 20 }),
    };
    var findings = try only(.grid, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "grid: a six-pixel gap is reported with the nearest step" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 200, .h = 24 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "Box", .{ .x = 46, .y = 0, .w = 40, .h = 20 }),
    };
    var findings = try only(.grid, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 6), findings.items[0].measured[0]);
    try expectEqual(@as(f32, 8), findings.items[0].measured[1]);
}

test "grid: a one-pixel divider is exempt" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 200, .h = 24 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "Box", .{ .x = 45, .y = 0, .w = 1, .h = 20 }),
        box(0, 1, "Box", .{ .x = 51, .y = 0, .w = 40, .h = 20 }),
    };
    var findings = try only(.grid, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

// ─── contained ──────────────────────────────────────────────────────────────

test "contained: a child inside its parent's content rect passes" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 40 }),
        box(0, 1, "Label", .{ .x = 4, .y = 4, .w = 80, .h = 20 }),
    };
    widgets[0].content = .{ .x = 4, .y = 4, .w = 92, .h = 32 };
    var findings = try only(.contained, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "contained: a child hanging out of the right edge is reported" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 40 }),
        box(0, 1, "Label", .{ .x = 4, .y = 4, .w = 120, .h = 20 }),
    };
    widgets[0].content = .{ .x = 4, .y = 4, .w = 92, .h = 32 };
    var findings = try only(.contained, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    // 124 against a content edge at 96.
    try expectEqual(@as(f32, 28), findings.items[0].measured[0]);
}

test "contained: a scroll container's children are its own business" {
    var widgets = [_]Widget{
        box(null, 0, "ScrollContainer", .{ .x = 0, .y = 0, .w = 100, .h = 40 }),
        box(0, 1, "Label", .{ .x = 4, .y = 60, .w = 80, .h = 20 }),
    };
    widgets[0].content = .{ .x = 0, .y = 0, .w = 100, .h = 40 };
    var findings = try only(.contained, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "contained: below the fold of a scroll is fine, wider than it is not" {
    // The row's parent is a plain box INSIDE a scroll container: scrolled off
    // the bottom is normal, hanging off the right is the bug.
    var widgets = [_]Widget{
        box(null, 0, "ScrollContainer", .{ .x = 0, .y = 0, .w = 100, .h = 40 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 200 }),
        box(1, 2, "Label", .{ .x = 0, .y = 180, .w = 90, .h = 20 }),
        box(1, 2, "Label", .{ .x = 0, .y = 210, .w = 130, .h = 20 }),
    };
    widgets[1].content = .{ .x = 0, .y = 0, .w = 100, .h = 200 };
    var findings = try only(.contained, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 30), findings.items[0].measured[0]);
}

test "contained: a popup menu is placed against the window, but what is inside it is still checked" {
    // A row menu opened from a tree list is taller and wider than the list:
    // dvui put it at the pointer and pushed it back inside the window. dvui
    // captures a `FloatingMenu` with NO name, in its parent's subwindow (1);
    // what is inside it lives in the subwindow it opens, keyed by its id (7).
    var widgets = [_]Widget{
        box(null, 0, "Context", .{ .x = 394, .y = 100, .w = 292, .h = 224 }),
        box(0, 1, "", .{ .x = 369, .y = 150, .w = 331, .h = 330 }),
        box(1, 2, "Menu", .{ .x = 369, .y = 150, .w = 331, .h = 330 }),
        box(2, 3, "MenuItem", .{ .x = 369, .y = 150, .w = 400, .h = 28 }),
    };
    for (&widgets, [_]u64{ 1, 7, 8, 9 }, [_]u64{ 1, 1, 7, 7 }) |*widget, id, subwindow| {
        widget.id = id;
        widget.subwindow = subwindow;
    }
    var findings = try only(.contained, &widgets, 1);
    defer findings.deinit();
    // Only the item hanging out of the menu: 769 against 700.
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 69), findings.items[0].measured[0]);
    try expectEqual(@as(u32, 13), findings.items[0].src_line);

    // The control: the same rect as a box the editor placed (named, like a
    // `ds.glass` panel's `Floating`) is still measured against its parent.
    widgets[1].name = "Floating";
    var named = try only(.contained, &widgets, 1);
    defer named.deinit();
    try expectEqual(@as(usize, 2), named.items.len);
    // …and so is an unnamed box that opens no subwindow of its own.
    widgets[1].name = "";
    widgets[2].subwindow = 1;
    widgets[3].subwindow = 1;
    var plain = try only(.contained, &widgets, 1);
    defer plain.deinit();
    try expectEqual(@as(usize, 2), plain.items.len);
}

// ─── overlap ────────────────────────────────────────────────────────────────

test "overlap: siblings that only touch pass" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 24 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "Box", .{ .x = 40, .y = 0, .w = 40, .h = 20 }),
    };
    var findings = try only(.overlap, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "overlap: siblings sharing pixels are reported with the area" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 24 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 40, .h = 20 }),
        box(0, 1, "Box", .{ .x = 35, .y = 0, .w = 40, .h = 20 }),
    };
    var findings = try only(.overlap, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 100), findings.items[0].measured[0]);
}

// ─── snapped ────────────────────────────────────────────────────────────────

test "snapped: whole physical pixels at 1.75 pass" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 20, .h = 20 }),
    };
    widgets[0].background = true;
    widgets[0].physical = .{ .x = 7, .y = 14, .w = 35, .h = 35 };
    var findings = try only(.snapped, &widgets, 1.75);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "snapped: a border landing on a third of a pixel is reported" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 20, .h = 20 }),
    };
    widgets[0].background = true;
    widgets[0].physical = .{ .x = 7.25, .y = 14, .w = 35, .h = 35 };
    var findings = try only(.snapped, &widgets, 1.75);
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqual(@as(f32, 0.25), findings.items[0].measured[0]);
}

test "snapped: at scale 1 the rule says nothing" {
    var widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 20, .h = 20 }),
    };
    widgets[0].background = true;
    widgets[0].physical = .{ .x = 7.25, .y = 14, .w = 35, .h = 35 };
    var findings = try only(.snapped, &widgets, 1);
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

// ─── Orientation, the inference every geometric rule rests on ───────────────

test "orientation is read from where the children ended up" {
    const widgets = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 100 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 20, .h = 20 }),
        box(0, 1, "Box", .{ .x = 30, .y = 0, .w = 20, .h = 20 }),
    };
    try expectEqual(ui_lint.Orientation.horizontal, ui_lint.orientationOf(&widgets, &.{ 1, 2 }));

    const stacked = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 100 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 60, .h = 60 }),
        box(0, 1, "Box", .{ .x = 10, .y = 10, .w = 60, .h = 60 }),
    };
    try expectEqual(ui_lint.Orientation.stacked, ui_lint.orientationOf(&stacked, &.{ 1, 2 }));

    const column = [_]Widget{
        box(null, 0, "Box", .{ .x = 0, .y = 0, .w = 100, .h = 100 }),
        box(0, 1, "Box", .{ .x = 0, .y = 0, .w = 60, .h = 20 }),
        box(0, 1, "Box", .{ .x = 0, .y = 24, .w = 60, .h = 20 }),
    };
    try expectEqual(ui_lint.Orientation.vertical, ui_lint.orientationOf(&column, &.{ 1, 2 }));
}

// ─── Reports and the ratchet ────────────────────────────────────────────────

test "the report prints one compiler-shaped line per finding and a count per rule" {
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].min_size = .{ .w = 88, .h = 15 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try ui_lint.writeReport(&findings, .{ .pane = "test", .scale = 1, .widgets = &widgets }, &buffer.writer);
    const text = buffer.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "made_up.zig:10: error: elided:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "elided      1") != null);
}

test "the JSON report carries the rule, the file, the line and the numbers" {
    var widgets = [_]Widget{
        box(null, 0, "Label", .{ .x = 0, .y = 0, .w = 62, .h = 15 }),
    };
    widgets[0].min_size = .{ .w = 88, .h = 15 };
    var findings = try only(.elided, &widgets, 1);
    defer findings.deinit();
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try ui_lint.writeReportJson(&findings, .{ .pane = "test", .scale = 1, .widgets = &widgets }, &buffer.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, buffer.written(), .{});
    defer parsed.deinit();
    const first = parsed.value.object.get("findings").?.array.items[0];
    try std.testing.expectEqualStrings("elided", first.object.get("rule").?.string);
    try std.testing.expectEqualStrings("made_up.zig", first.object.get("file").?.string);
    try expectEqual(@as(i64, 10), first.object.get("line").?.integer);
    try expectEqual(@as(i64, 1), parsed.value.object.get("counts").?.object.get("elided").?.integer);
}

test "the ratchet: a new finding is added, a fixed one must be deleted" {
    const baseline = [_]ui_lint.BaselineEntry{
        .{ .rule = "elided", .file = "a.zig", .line = 10, .widget = "Label", .count = 2 },
        .{ .rule = "grid", .file = "b.zig", .line = 4, .widget = "Box", .count = 1 },
    };
    const measured = [_]ui_lint.BaselineEntry{
        // one of the two elisions was fixed
        .{ .rule = "elided", .file = "a.zig", .line = 10, .widget = "Label", .count = 1 },
        // and something new appeared
        .{ .rule = "overlap", .file = "c.zig", .line = 7, .widget = "Box", .count = 1 },
        .{ .rule = "grid", .file = "b.zig", .line = 4, .widget = "Box", .count = 1 },
    };
    var drift = try ui_lint.compareBaseline(allocator, &measured, &baseline);
    defer allocator.free(drift.added);
    defer allocator.free(drift.gone);
    try expectEqual(@as(usize, 1), drift.added.len);
    try std.testing.expectEqualStrings("overlap", drift.added[0].rule);
    try expectEqual(@as(usize, 1), drift.gone.len);
    try std.testing.expectEqualStrings("elided", drift.gone[0].rule);
    try expectEqual(@as(u32, 1), drift.gone[0].count);
    try std.testing.expect(!drift.clean());
}

test "the ratchet is quiet when nothing moved" {
    const baseline = [_]ui_lint.BaselineEntry{
        .{ .rule = "elided", .file = "a.zig", .line = 10, .widget = "Label", .count = 2 },
    };
    var drift = try ui_lint.compareBaseline(allocator, &baseline, &baseline);
    defer allocator.free(drift.added);
    defer allocator.free(drift.gone);
    try std.testing.expect(drift.clean());
}

test "a baseline document round-trips through the file's own shape" {
    const entries = [_]ui_lint.BaselineEntry{
        .{ .rule = "elided", .file = "inspect_drawer.zig", .line = 2523, .widget = "Label", .count = 3 },
        .{ .rule = "grid", .file = "chat_pane.zig", .line = 1197, .widget = "Box", .count = 1 },
    };
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try buffer.writer.writeAll("{\"panes\":{\"drawer@1.00\":[\n");
    try ui_lint.writeEntries(&entries, &buffer.writer, "  ");
    try buffer.writer.writeAll("]}}");

    const parsed = (try ui_lint.parseBaseline(allocator, buffer.written(), "drawer@1.00")).?;
    defer ui_lint.freeBaseline(allocator, parsed);
    try expectEqual(@as(usize, 2), parsed.len);
    // Sorted by file, then line: chat_pane before inspect_drawer.
    try std.testing.expectEqualStrings("chat_pane.zig", parsed[0].file);
    try expectEqual(@as(u32, 3), parsed[1].count);
    try std.testing.expect((try ui_lint.parseBaseline(allocator, buffer.written(), "nobody@1.00")) == null);
}

test "summarise collapses repeats of one finding class into a count" {
    var storage: [10]Widget = undefined;
    const widgets = columnFrame(.{ 62, 68, 74 }, &storage);
    var findings = try only(.column, widgets, 1);
    defer findings.deinit();
    const entries = try ui_lint.summarise(allocator, &findings);
    defer allocator.free(entries);
    // Two rows are off the column, and both come from the same source line, so
    // the baseline holds ONE class with a count of two.
    try expectEqual(@as(usize, 1), entries.len);
    try expectEqual(@as(u32, 2), entries[0].count);
}

// ─── wordsCut ───────────────────────────────────────────────────────────────

/// A label given 160 px that asked for 400: a row's label cut with "…",
/// inside a plain box or, with `in_button`, as a button's caption.
fn cutLabel(text: []const u8, may_cut: bool, in_button: bool) [2]Widget {
    var widgets = [_]Widget{
        box(null, 0, if (in_button) "Button" else "Box", .{ .x = 0, .y = 0, .w = 160, .h = 24 }),
        box(0, 1, "Label", .{ .x = 0, .y = 0, .w = 160, .h = 24 }),
    };
    widgets[1].text = text;
    widgets[1].expand = .horizontal;
    widgets[1].margin = widgets[1].border;
    widgets[1].min_size = .{ .w = 400, .h = 24 };
    widgets[1].may_cut = may_cut;
    return widgets;
}

test "wordsCut: an explanation with no full stop is cut words all the same" {
    // The conflict sheet's note until 587cf962: the check asked for a full
    // stop, found none and passed a label cut to "…both sides' changes every…".
    const widgets = cutLabel("both changed the same lines; a choice keeps that side's lines there", false, false);
    try expectEqual(@as(f32, 240), ui_lint.wordsCut(&widgets, &widgets[1]));
}

test "wordsCut: a name drawn as one line may be cut, and is not reported" {
    const widgets = cutLabel("assets/models/the_knight_in_rusted_armour.glb", true, false);
    try expectEqual(@as(f32, 0), ui_lint.wordsCut(&widgets, &widgets[1]));
    // The same words with no mark are reported.
    const unmarked = cutLabel("assets/models/the_knight_in_rusted_armour.glb", false, false);
    try expectEqual(@as(f32, 240), ui_lint.wordsCut(&unmarked, &unmarked[1]));
}

test "wordsCut: the one-line mark does not excuse a sentence or a button's caption" {
    const sentence = cutLabel("Both sides changed these lines, so a choice keeps one side's.", true, false);
    try expectEqual(@as(f32, 240), ui_lint.wordsCut(&sentence, &sentence[1]));
    const caption = cutLabel("Keep this copy", true, true);
    try expectEqual(@as(f32, 240), ui_lint.wordsCut(&caption, &caption[1]));
}

test "wordsCut: a label within half a pixel of its room is whole" {
    var widgets = cutLabel("both changed it", false, false);
    widgets[1].min_size = .{ .w = 160.4, .h = 24 };
    try expectEqual(@as(f32, 0), ui_lint.wordsCut(&widgets, &widgets[1]));
}
