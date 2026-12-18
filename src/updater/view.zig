//! **How the updater window looks** (docs/PACKAGING.md -> "The updater
//! window"): one `model.State` drawn into a `raster.Canvas` with the editor's
//! own tokens (`theme_dvui.tokens`) and the design system's faces, at any
//! scale. The headline, the steps with a mark each, the bar and the Release
//! notes link while it works; after a failure the words that say what
//! happened and its buttons, laid out like the design system's (32 px high,
//! the primary one filled with the accent). `lay` measures the same layout
//! without drawing, so the window takes the height its words need.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const model = @import("model.zig");
const raster = @import("raster.zig");
const text = @import("text.zig");
const theme_dvui = @import("../editor/theme_dvui.zig");

const Rgba = raster.Rgba;
const Box = raster.Box;

/// The window's width, in logical pixels.
pub const width: f32 = 440;

/// What a click can hit.
pub const Target = union(enum) {
    button: model.Button,
    notes,
};

pub const Hit = struct { box: Box, target: Target };

/// Where things landed: the height in logical pixels, and what a click hits
/// (in physical pixels).
pub const Layout = struct {
    height: f32 = 0,
    hits: [4]Hit = undefined,
    hit_count: usize = 0,
    /// The progress bar, in physical pixels; null on a failure, which has none.
    bar: ?Box = null,

    /// What the point (`x`, `y`) in physical pixels is over.
    pub fn at(self: *const Layout, x: f32, y: f32) ?Target {
        for (self.hits[0..self.hit_count]) |hit| if (hit.box.contains(x, y)) return hit.target;
        return null;
    }

    fn add(self: *Layout, box: Box, target: Target) void {
        if (self.hit_count == self.hits.len) return;
        self.hits[self.hit_count] = .{ .box = box, .target = target };
        self.hit_count += 1;
    }
};

pub const Paint = struct {
    state: *const model.State,
    /// Physical pixels per logical pixel.
    scale: f32,
    /// What the pointer is over, drawn in its hover colour.
    hover: ?Target = null,
    theme: ds.Theme = theme_dvui.tokens,
};

/// The layout of `paint`, measured without drawing.
pub fn lay(fonts: *text.Fonts, paint: Paint) Layout {
    return draw(null, fonts, paint);
}

/// Draw `paint` into `canvas` (null: measure only).
pub fn draw(canvas: ?*raster.Canvas, fonts: *text.Fonts, paint: Paint) Layout {
    var painter: Painter = .{ .canvas = canvas, .fonts = fonts, .paint = paint };
    return painter.run();
}

const Painter = struct {
    canvas: ?*raster.Canvas,
    fonts: *text.Fonts,
    paint: Paint,
    layout: Layout = .{},

    fn run(self: *Painter) Layout {
        const theme = self.paint.theme;
        const state = self.paint.state;
        if (self.canvas) |canvas| canvas.clear(rgba(theme.surface_1));
        const pad = theme.space_xl;
        const inner = width - 2 * pad;
        var y = pad;

        // The headline, on up to two lines.
        var headline_words: [320]u8 = undefined;
        const heading: text.Style = .{ .weight = .bold, .pixels = self.px(@floatFromInt(theme.font_size_lg)) };
        var lines: [3][]const u8 = undefined;
        for (self.fonts.wrap(heading, state.headline(&headline_words), self.px(inner), &lines)) |line| {
            self.words(heading, pad, y, theme.line_height_lg, line, rgba(theme.text_primary));
            y += theme.line_height_lg;
        }
        y += theme.space_md;

        // The steps.
        var steps: [model.max_steps]model.Step = undefined;
        const body: text.Style = .{ .pixels = self.px(@floatFromInt(theme.font_size_md)) };
        const body_now: text.Style = .{ .weight = .medium, .pixels = body.pixels };
        const row = theme.line_height_md + theme.space_2xs;
        for (state.steps(&steps)) |step| {
            const step_look = self.look(step);
            self.mark(pad + 8, y + row / 2, step_look);
            var step_words: [160]u8 = undefined;
            const ink = switch (step_look) {
                .done => theme.text_secondary,
                .now, .failed, .late => theme.text_primary,
                .waiting => theme.text_muted,
            };
            self.words(if (step_look == .waiting or step_look == .done) body else body_now, pad + 26, y + theme.space_3xs, theme.line_height_md, state.stepWords(step, &step_words), rgba(ink));
            y += row;
        }
        y += theme.space_md;

        if (state.failure == null) {
            // The bar, and the version's notes.
            const bar: Box = .{ .x = pad, .y = y, .w = inner, .h = 6 };
            self.fill(bar, 3, rgba(theme.surface_3));
            self.fill(.{ .x = bar.x, .y = bar.y, .w = @max(bar.h, bar.w * state.fraction()), .h = bar.h }, 3, rgba(theme.accent));
            self.layout.bar = self.physical(bar);
            y += bar.h + theme.space_lg;
            const link: text.Style = .{ .weight = .medium, .pixels = body.pixels };
            const link_width = self.fonts.measure(link, model.State.notes_words) / self.paint.scale;
            const hovered = self.isHovered(.notes);
            const ink = if (hovered) theme.accentHover() else theme.accent;
            self.words(link, pad, y, theme.line_height_md, model.State.notes_words, rgba(ink));
            if (hovered) self.fill(.{ .x = pad, .y = y + theme.line_height_md - 3, .w = link_width, .h = 1 }, 0, rgba(ink));
            self.layout.add(self.physical(.{ .x = pad, .y = y, .w = link_width, .h = theme.line_height_md }), .notes);
            y += theme.line_height_md;
        } else {
            // What happened, and what to do.
            var sentence: [480]u8 = undefined;
            var sentence_lines: [6][]const u8 = undefined;
            for (self.fonts.wrap(body, state.failureWords(&sentence), self.px(inner), &sentence_lines)) |line| {
                self.words(body, pad, y, theme.line_height_md, line, rgba(theme.text_secondary));
                y += theme.line_height_md;
            }
            y += theme.space_lg;
            self.buttons(pad, inner, y);
            y += 32;
        }
        self.layout.height = y + pad;
        return self.layout;
    }

    const Look = enum { done, now, waiting, failed, late };

    fn look(self: *const Painter, step: model.Step) Look {
        const state = self.paint.state;
        const marked = state.mark(step);
        if (marked != .now) return switch (marked) {
            .done => .done,
            .waiting => .waiting,
            .now => unreachable,
        };
        const failure = state.failure orelse return .now;
        return if (failure == .too_long) .late else .failed;
    }

    /// A step's mark, centred on (`cx`, `cy`).
    fn mark(self: *Painter, cx: f32, cy: f32, shape: Look) void {
        const canvas = self.canvas orelse return;
        const theme = self.paint.theme;
        const scale = self.paint.scale;
        const x = cx * scale;
        const y = cy * scale;
        const radius = 7 * scale;
        const stroke = 1.5 * scale;
        switch (shape) {
            .done => {
                canvas.disc(x, y, radius, rgba(theme.accent));
                const ink = rgba(theme.surface_0);
                canvas.line(x - 3.2 * scale, y + 0.2 * scale, x - 0.9 * scale, y + 2.5 * scale, stroke, ink);
                canvas.line(x - 0.9 * scale, y + 2.5 * scale, x + 3.4 * scale, y - 2.4 * scale, stroke, ink);
            },
            .now => {
                canvas.ring(x, y, radius, stroke, rgba(theme.accent));
                canvas.disc(x, y, 3 * scale, rgba(theme.accent));
            },
            .late => {
                canvas.ring(x, y, radius, stroke, rgba(theme.warning));
                canvas.disc(x, y, 3 * scale, rgba(theme.warning));
            },
            .failed => {
                canvas.disc(x, y, radius, rgba(theme.destructive));
                const ink = rgba(theme.surface_0);
                canvas.line(x - 2.6 * scale, y - 2.6 * scale, x + 2.6 * scale, y + 2.6 * scale, stroke, ink);
                canvas.line(x - 2.6 * scale, y + 2.6 * scale, x + 2.6 * scale, y - 2.6 * scale, stroke, ink);
            },
            .waiting => canvas.ring(x, y, radius, stroke, rgba(theme.border_strong)),
        }
    }

    /// The failure's buttons, right-aligned at `y`; the first is the primary.
    fn buttons(self: *Painter, left: f32, inner: f32, y: f32) void {
        const theme = self.paint.theme;
        const state = self.paint.state;
        var list: [3]model.Button = undefined;
        const shown = state.buttons(&list);
        const font: text.Style = .{ .weight = .bold, .pixels = self.px(@floatFromInt(theme.font_size_md)) };
        var label_words: [3][64]u8 = undefined;
        var labels: [3][]const u8 = undefined;
        var widths: [3]f32 = undefined;
        var total: f32 = 0;
        for (shown, 0..) |button, index| {
            labels[index] = state.buttonWords(button, &label_words[index]);
            widths[index] = @ceil(self.fonts.measure(font, labels[index]) / self.paint.scale) + 2 * theme.space_lg;
            total += widths[index];
        }
        total += theme.space_sm * @as(f32, @floatFromInt(shown.len -| 1));
        // Go back when it is offered, else Close.
        const primary_button: model.Button = if (shown[0] == .go_back) .go_back else .close;
        var x = left + @max(0, inner - total);
        for (shown, 0..) |button, index| {
            const primary = button == primary_button;
            const box: Box = .{ .x = x, .y = y, .w = widths[index], .h = 32 };
            const hovered = self.isHovered(.{ .button = button });
            if (primary) {
                self.fill(box, theme.radius_md, rgba(if (hovered) theme.accentHover() else theme.accent));
            } else {
                const subtle = ds.alpha(.white, if (hovered) theme.opacity_subtle_hover else theme.opacity_subtle_rest);
                self.fill(box, theme.radius_md, rgba(subtle));
                self.outline(box, theme.radius_md, theme.border_width, rgba(theme.border_subtle));
            }
            const ink = if (primary) theme.surface_0 else theme.text_secondary;
            const label_x = x + (widths[index] - self.fonts.measure(font, labels[index]) / self.paint.scale) / 2;
            self.words(font, label_x, y + (32 - theme.line_height_md) / 2, theme.line_height_md, labels[index], rgba(ink));
            self.layout.add(self.physical(box), .{ .button = button });
            x += widths[index] + theme.space_sm;
        }
    }

    fn isHovered(self: *const Painter, target: Target) bool {
        const hover = self.paint.hover orelse return false;
        return std.meta.eql(hover, target);
    }

    fn px(self: *const Painter, logical: f32) f32 {
        return logical * self.paint.scale;
    }

    fn physical(self: *const Painter, box: Box) Box {
        const scale = self.paint.scale;
        return .{ .x = box.x * scale, .y = box.y * scale, .w = box.w * scale, .h = box.h * scale };
    }

    /// One line of words in a line box `line_height` tall whose top is `y`.
    fn words(self: *Painter, style: text.Style, x: f32, y: f32, line_height: f32, line: []const u8, color: Rgba) void {
        const canvas = self.canvas orelse return;
        const metrics = self.fonts.metrics(style);
        // The face's height centred in the line box.
        const baseline = self.px(y) + (self.px(line_height) - (metrics.ascent + metrics.descent)) / 2 + metrics.ascent;
        _ = self.fonts.draw(canvas, style, @round(self.px(x)), @round(baseline), line, color);
    }

    fn fill(self: *Painter, logical: Box, radius: f32, color: Rgba) void {
        const canvas = self.canvas orelse return;
        canvas.roundRect(self.physical(logical), self.px(radius), color);
    }

    fn outline(self: *Painter, logical: Box, radius: f32, thickness: f32, color: Rgba) void {
        const canvas = self.canvas orelse return;
        canvas.roundRectLine(self.physical(logical), self.px(radius), @max(1, @round(self.px(thickness))), color);
    }
};

fn rgba(color: dvui.Color) Rgba {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}

test {
    _ = @import("view_tests.zig");
}
