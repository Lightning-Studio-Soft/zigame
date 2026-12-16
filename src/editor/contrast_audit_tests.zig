//! **The contrast audit's rules, on hand-written frames** (`contrast_audit.zig`):
//! each one passing and failing before it is ever pointed at a pane.
const std = @import("std");
const dvui = @import("dvui");
const ui_lint = @import("ui_lint.zig");
const audit = @import("contrast_audit.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const black: dvui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

fn rgba(hex: u32) [4]u8 {
    return .{ @intCast(hex >> 24), @intCast((hex >> 16) & 0xff), @intCast((hex >> 8) & 0xff), @intCast(hex & 0xff) };
}

test "white text on a black card passes; grey #5E5E5E on the page fails" {
    const widgets = [_]ui_lint.Widget{
        .{ .id = 1, .name = "Box", .background = true, .color_fill = rgba(0x000000ff) },
        .{ .id = 2, .parent = 0, .name = "Label", .text = "Readable", .color_text = rgba(0xffffffff) },
        .{ .id = 3, .parent = 0, .name = "Label", .text = "Ghost", .color_text = rgba(0x5e5e5eff) },
    };
    const pairs = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black });
    defer allocator.free(pairs);
    try expectEqual(@as(usize, 2), pairs.len);
    try std.testing.expectApproxEqAbs(@as(f32, 21), pairs[0].ratio, 0.01);
    try expect(pairs[0].passes());
    try std.testing.expectApproxEqAbs(@as(f32, 3.24), pairs[1].ratio, 0.01);
    try expect(!pairs[1].passes());
    try expectEqual(@as(usize, 1), audit.failures(pairs));
    try expectEqual(@as(usize, 2), audit.lowest(pairs).?.widget);
}

test "the surface under a label is the nearest ancestor that paints, not the page" {
    // A light card inside a black panel: the label on the card is measured on
    // the CARD. Dark text reads there and would not on the panel.
    const widgets = [_]ui_lint.Widget{
        .{ .id = 1, .name = "Box", .background = true, .color_fill = rgba(0x000000ff) },
        .{ .id = 2, .parent = 0, .name = "Box", .background = true, .color_fill = rgba(0xf0f0f0ff) },
        .{ .id = 3, .parent = 1, .name = "Box" },
        .{ .id = 4, .parent = 2, .name = "Label", .text = "Ink", .color_text = rgba(0x202020ff) },
    };
    const pairs = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black });
    defer allocator.free(pairs);
    try expectEqual(@as(usize, 1), pairs.len);
    try expectEqual(@as(u8, 0xf0), pairs[0].background.r);
    try expect(pairs[0].passes());
}

test "a translucent fill is composited over what is under it, and so is translucent text" {
    // A quarter-white wash over black is #404040: white text on it reads
    // (10.4:1), the same text at half its alpha does not (3.96:1).
    const widgets = [_]ui_lint.Widget{
        .{ .id = 1, .name = "Box", .background = true, .color_fill = rgba(0x000000ff) },
        .{ .id = 2, .parent = 0, .name = "Box", .background = true, .color_fill = rgba(0xffffff40) },
        .{ .id = 3, .parent = 1, .name = "Label", .text = "Solid", .color_text = rgba(0xffffffff) },
        .{ .id = 4, .parent = 1, .name = "Label", .text = "Faint", .color_text = rgba(0xffffff80) },
    };
    const pairs = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black });
    defer allocator.free(pairs);
    try expectEqual(@as(u8, 0x40), pairs[0].background.r);
    try expect(pairs[0].passes());
    try expect(!pairs[1].passes());
}

test "with no painting ancestor the text is measured on the page" {
    const widgets = [_]ui_lint.Widget{
        .{ .id = 1, .name = "Box" },
        .{ .id = 2, .parent = 0, .name = "Label", .text = "On the page", .color_text = rgba(0x909090ff) },
    };
    const on_black = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black });
    defer allocator.free(on_black);
    try expect(on_black[0].passes());
    const on_grey = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = .{ .r = 0x70, .g = 0x70, .b = 0x70, .a = 255 } });
    defer allocator.free(on_grey);
    try expect(!on_grey[0].passes());
}

test "only text widgets are measured, only visible ones, and only when a colour was recorded" {
    const widgets = [_]ui_lint.Widget{
        .{ .id = 1, .name = "Box", .background = true, .color_fill = rgba(0x000000ff) },
        // An icon: an unnamed leaf whose text is its accessibility label. Its
        // real colour is a render option the capture never sees.
        .{ .id = 2, .parent = 0, .name = "", .text = "gizmo_move", .color_text = rgba(0x000000ff) },
        // A button's own box names a label but draws none itself.
        .{ .id = 3, .parent = 0, .name = "Button", .text = "Play", .color_text = rgba(0x000000ff) },
        // Scrolled out of view.
        .{ .id = 4, .parent = 0, .name = "Label", .text = "Hidden", .visible = false, .color_text = rgba(0x000000ff) },
        // A hand-written dump: nobody said what colour.
        .{ .id = 5, .parent = 0, .name = "Label", .text = "Unknown" },
        .{ .id = 6, .parent = 0, .name = "TextLayout", .text = "field", .color_text = rgba(0x101010ff) },
    };
    const pairs = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black });
    defer allocator.free(pairs);
    try expectEqual(@as(usize, 1), pairs.len);
    try expectEqual(@as(usize, 5), pairs[0].widget);
    try expect(!pairs[0].passes());
}

test "an inactive control's label is not measured: WCAG exempts it, and the capture has its fill wrong" {
    const widgets = [_]ui_lint.Widget{
        // A disabled `.filled` button: the widget still carries the accent as
        // its fill option while the design system paints `surface_3` itself.
        .{ .id = 1, .name = "Button", .background = true, .color_fill = rgba(0x7cc0ffff) },
        .{ .id = 2, .parent = 0, .name = "Label", .text = "Make prefab", .src_file = "button.zig", .src_fn = "drawDisabledButton", .color_text = rgba(0xd0d0d0ff) },
        // The same label from a live button is measured, and fails.
        .{ .id = 3, .parent = 0, .name = "Label", .text = "Make prefab", .src_file = "button.zig", .src_fn = "drawAnimatedButton", .color_text = rgba(0xd0d0d0ff) },
    };
    const pairs = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black });
    defer allocator.free(pairs);
    try expectEqual(@as(usize, 1), pairs.len);
    try expectEqual(@as(usize, 2), pairs[0].widget);
    try expect(!pairs[0].passes());
    try expect(audit.isInactive(&widgets[1]));
}

test "only_on measures the texts on a highlighted fill and nothing else: grey meta on a selected row fails" {
    // The history sheet's kept-aside row (the clean-account live gate,
    // 49-history-crate.png): a tonal blue fill, its caption in white, its meta
    // line in the placeholder grey — 1.2:1, nearly invisible.
    const row_fill = rgba(0x3f5c7aff);
    const widgets = [_]ui_lint.Widget{
        .{ .id = 1, .name = "Box", .background = true, .color_fill = rgba(0x0c0e14ff) },
        .{ .id = 2, .parent = 0, .name = "Label", .text = "On the page", .color_text = rgba(0x5e5e5eff) },
        .{ .id = 3, .parent = 0, .name = "Box", .background = true, .color_fill = row_fill },
        .{ .id = 4, .parent = 2, .name = "Label", .text = "1 file kept from a rollback", .color_text = rgba(0xf2f2f2ff) },
        .{ .id = 5, .parent = 2, .name = "Label", .text = "9b88417 · just now · scripts/bounce.lua", .color_text = rgba(0x5e5e5eff) },
    };
    const highlights = [_]dvui.Color{.{ .r = 0x3f, .g = 0x5c, .b = 0x7a, .a = 255 }};
    const pairs = try audit.measure(allocator, .{ .widgets = &widgets }, .{ .page = black, .only_on = &highlights });
    defer allocator.free(pairs);
    // The grey on the PAGE is not a highlight's business; the row's two are.
    try expectEqual(@as(usize, 2), pairs.len);
    try expect(pairs[0].passes());
    try expect(!pairs[1].passes());
    try expectEqual(@as(usize, 4), pairs[1].widget);
}

test "the highlighted fills are the theme's own derived surfaces, distinct from its neutral ones" {
    const theme = @import("theme_dvui.zig").tokens;
    const highlights = audit.highlightSurfaces(theme);
    for ([_]dvui.Color{ theme.surface_0, theme.surface_1, theme.surface_2 }) |neutral| {
        for (highlights) |highlight| try expect(!(highlight.r == neutral.r and highlight.g == neutral.g and highlight.b == neutral.b));
    }
}
