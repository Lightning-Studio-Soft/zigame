//! **The contrast of what a frame actually draws** (Phase 16, "a
//! high-contrast theme").
//!
//! A token table says what the palette CAN do; it cannot say which pairs the
//! panes pick. A label drawn in `text_ghost` on a hover surface, a status ink
//! on the wrong tint, a caption on a card the table never listed — each is a
//! pairing that exists only in some call site. So this reads a captured frame
//! (`ui_dump.zig`, which records the colours dvui resolved for every widget:
//! the option it was given, else the theme's) and measures every text and
//! glyph against the surface under it:
//!
//!  - **the foreground** is the widget's `color_text`;
//!  - **the background** is found by walking up the tree: every ancestor that
//!    paints a background contributes its fill, down to the first opaque one,
//!    and translucent fills are composited over it in order — what the
//!    rasteriser does, minus anything that is not a widget's own background
//!    (a picture under a glass panel, which is why the high-contrast theme has
//!    no translucent glass at all);
//!  - **text** has to clear 4.5:1 (WCAG 1.4.3, AA for body text).
//!
//! ⚠ **Glyphs are not measured here, and cannot be.** An icon is painted with
//! the colours handed to `dvui.icon`'s RENDER options (`fill_color`,
//! `stroke_color`), which the capture never sees — it records the widget's
//! `color_text`, the theme's default white, so a dark glyph on a solid accent
//! chip read as white-on-blue at 1.94:1 the first time this ran. Every ink an
//! icon is drawn in is a theme token, so the icon pairs are in the token table
//! instead (`contrast_tests.zig`, at 3:1 — WCAG 1.4.11, non-text contrast).
//!
//! Pure: a `ui_lint.Frame` in, pairs out, so every rule is unit-tested on a
//! hand-written frame (`contrast_audit_tests.zig`) before it is pointed at a
//! pane (`contrast_tests.zig`).
const std = @import("std");
const ds = @import("dvui_ds");
const dvui = @import("dvui");
const ui_lint = @import("ui_lint.zig");

/// WCAG AA for body text.
pub const text_minimum: f32 = 4.5;
/// WCAG AA for non-text: a glyph, a control's edge, the focus ring — the
/// token table's threshold for those (`contrast_tests.zig`).
pub const glyph_minimum: f32 = 3.0;

/// One text over the surface under it.
pub const Pair = struct {
    /// Index into the frame's widgets.
    widget: usize,
    foreground: dvui.Color,
    /// Opaque: every translucent fill on the way down already composited.
    background: dvui.Color,
    ratio: f32,

    pub fn passes(self: Pair) bool {
        return self.ratio + 0.005 >= text_minimum;
    }
};

pub const Options = struct {
    /// What is under the whole window: the theme's page colour
    /// (`surface_0`), which every walk that finds no opaque ancestor ends on.
    page: dvui.Color,
    /// Skip what dvui says is not visible (scrolled out, clipped away).
    visible_only: bool = true,
    /// **Only texts on one of these surfaces**, when not empty — the
    /// highlighted fills (`highlightSurfaces`), which are held to AA in the
    /// standard palette too.
    only_on: []const dvui.Color = &.{},
};

/// How many surfaces `highlightSurfaces` names.
pub const highlight_count = 9;

/// **The highlighted fills a theme derives** — a selected row or card, a
/// kept-aside set, the solid accent, a status chip and a status panel. The
/// standard palette's quiet end of the text ladder is tuned for the neutral
/// surfaces beside a rendered picture, not for these: text on a highlight
/// must clear 4.5:1 in EVERY palette, or it is the grey-on-blue meta line the
/// history sheet's kept-aside row drew (the clean-account live gate,
/// 2026-09-27, `49-history-crate.png`) that an audit of the high-contrast
/// palette alone could never see.
pub fn highlightSurfaces(theme: ds.Theme) [highlight_count]dvui.Color {
    return .{
        theme.accentSoft(),
        theme.accentSoftHover(),
        theme.accent,
        theme.statusSoft(theme.destructive),
        theme.statusSoft(theme.warning),
        theme.statusSoft(theme.success),
        theme.statusWash(theme.destructive),
        theme.statusWash(theme.warning),
        theme.statusWash(theme.success),
    };
}

fn isOneOf(color: dvui.Color, colors: []const dvui.Color) bool {
    for (colors) |candidate| {
        if (candidate.r == color.r and candidate.g == color.g and candidate.b == color.b) return true;
    }
    return false;
}

/// **Where an INACTIVE control draws its text** — the one exemption, and
/// WCAG's own: 1.4.3 sets no minimum for "text that is part of an inactive
/// user interface component". A button that cannot be pressed is dimmed on
/// purpose; dimming is what says "off". The design system draws every disabled
/// button's label in `drawDisabledButton`, so that call site IS the list.
///
/// It is also where the capture is wrong as well as exempt: a disabled
/// `.filled` button paints the neutral `surface_3` itself
/// (`ds.buttonDisabledColors`) while its widget still carries the accent as its
/// fill option, so the pair the capture reports is not the pair on screen.
pub const inactive_sources = [_]Source{
    .{ .file = "button.zig", .function = "drawDisabledButton" },
};

/// A call site: a file's base name and the function in it.
pub const Source = struct { file: []const u8, function: []const u8 };

/// Whether widget `index` is text an inactive control draws
/// (`inactive_sources`).
pub fn isInactive(widget: *const ui_lint.Widget) bool {
    for (inactive_sources) |source| {
        if (std.mem.eql(u8, widget.src_file, source.file) and std.mem.eql(u8, widget.src_fn, source.function)) return true;
    }
    return false;
}

/// **Every text the frame draws, with the surface under it.** The caller owns
/// the slice.
pub fn measure(allocator: std.mem.Allocator, frame: ui_lint.Frame, options: Options) ![]Pair {
    var pairs: std.ArrayList(Pair) = .empty;
    errdefer pairs.deinit(allocator);
    for (frame.widgets, 0..) |*widget, index| {
        if (options.visible_only and !widget.visible) continue;
        if (!drawsText(widget)) continue;
        if (isInactive(widget)) continue;
        const foreground = colorOf(widget.color_text);
        // Nobody said (a hand-written dump, or a widget dvui gave no colour).
        if (foreground.a == 0) continue;
        const background = surfaceUnder(frame, index, options.page);
        if (options.only_on.len > 0 and !isOneOf(background, options.only_on)) continue;
        const opaque_foreground = composite(foreground, background);
        try pairs.append(allocator, .{
            .widget = index,
            .foreground = opaque_foreground,
            .background = background,
            .ratio = ds.contrastRatio(opaque_foreground, background),
        });
    }
    return pairs.toOwnedSlice(allocator);
}

/// How many of `pairs` are under their threshold.
pub fn failures(pairs: []const Pair) usize {
    var count: usize = 0;
    for (pairs) |pair| {
        if (!pair.passes()) count += 1;
    }
    return count;
}

/// The lowest ratio, or null when the frame drew no text.
pub fn lowest(pairs: []const Pair) ?Pair {
    var found: ?Pair = null;
    for (pairs) |pair| {
        if (found == null or pair.ratio < found.?.ratio) found = pair;
    }
    return found;
}

/// What dvui's text widgets draw — a label's string, a text layout's runs (a
/// field's content or its placeholder).
pub fn drawsText(widget: *const ui_lint.Widget) bool {
    if (widget.text.len == 0) return false;
    return std.mem.eql(u8, widget.name, "Label") or std.mem.eql(u8, widget.name, "TextLayout");
}

/// The opaque colour under widget `index`: its own background if it paints
/// one (a text entry's TextLayout does not; the entry does), else each
/// ancestor's, composited from the first opaque one back down.
pub fn surfaceUnder(frame: ui_lint.Frame, index: usize, page: dvui.Color) dvui.Color {
    var layers: [max_layers]dvui.Color = undefined;
    var count: usize = 0;
    var cursor: ?usize = index;
    var base = page;
    while (cursor) |at| : (cursor = frame.widgets[at].parent) {
        const widget = &frame.widgets[at];
        if (!widget.background) continue;
        const fill = colorOf(widget.color_fill);
        if (fill.a == 0) continue;
        if (fill.a == 255) {
            base = fill;
            break;
        }
        if (count < layers.len) {
            layers[count] = fill;
            count += 1;
        }
    }
    // The layers were collected top-down; paint them bottom-up.
    var result = base;
    while (count > 0) : (count -= 1) result = composite(layers[count - 1], result);
    return result;
}

/// More translucent fills stacked over one widget than any pane draws.
const max_layers = 16;

/// `over` painted with its alpha on the opaque `under`.
pub fn composite(over: dvui.Color, under: dvui.Color) dvui.Color {
    if (over.a == 255) return over;
    const alpha = @as(f32, @floatFromInt(over.a)) / 255.0;
    return .{
        .r = blend(over.r, under.r, alpha),
        .g = blend(over.g, under.g, alpha),
        .b = blend(over.b, under.b, alpha),
        .a = 255,
    };
}

fn blend(top: u8, bottom: u8, alpha: f32) u8 {
    const mixed = @as(f32, @floatFromInt(top)) * alpha + @as(f32, @floatFromInt(bottom)) * (1 - alpha);
    return @intFromFloat(std.math.clamp(@round(mixed), 0, 255));
}

fn colorOf(rgba: [4]u8) dvui.Color {
    return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
}

test {
    _ = @import("contrast_audit_tests.zig");
}
