//! **Buttons drawn between the letters** (docs/CONTROLS.md → "Button
//! prompts"): a line that has pictures in it (`ui/button_run.zig`), measured
//! and painted with dvui. What a picture is made of is
//! `ui/button_picture.zig`'s; the web page draws the same ones.
//!
//! `hud_dvui.zig` asks `has` first, so a line of plain words goes the way it
//! always went.
const std = @import("std");
const dvui = @import("dvui");
const button_run = @import("../ui/button_run.zig");
const button_picture = @import("../ui/button_picture.zig");
const paint_mod = @import("paint.zig");

const Drawing = button_picture.Drawing;
const Picture = button_run.Picture;
const Physical = dvui.Point.Physical;

pub const has = button_run.has;
/// Where the next character begins, past a whole picture (`textLines` breaks
/// nowhere else).
pub const next = button_run.next;

/// The smallest letters on a button, in pixels: under it they are dots.
const min_letters: f32 = 6;

/// What of a picture is painted.
pub const Part = enum {
    /// All of it.
    whole,
    /// Its outline filled in, in one colour: for a shadow, an outline and a
    /// glow, which are of the button and not of what is on it.
    outside,
};

/// The colours of one, from the colour of the words around it.
const Inks = struct {
    ink: dvui.Color,
    paper: dvui.Color,
    faint: dvui.Color,

    fn of(color: dvui.Color) Inks {
        const bright = 0.299 * @as(f32, @floatFromInt(color.r)) + 0.587 * @as(f32, @floatFromInt(color.g)) + 0.114 * @as(f32, @floatFromInt(color.b));
        const paper: u8 = if (bright > 127) 18 else 246;
        return .{
            .ink = color,
            .paper = .{ .r = paper, .g = paper, .b = paper +| 4, .a = color.a },
            .faint = .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a / 2 },
        };
    }

    fn at(self: Inks, tone: button_picture.Tone) dvui.Color {
        return switch (tone) {
            .ink => self.ink,
            .paper => self.paper,
            .faint => self.faint,
        };
    }
};

/// How wide the letters on `picture` are in the words' own size, one unit
/// being the height of the letters.
fn lettersWidth(font: dvui.Font, picture: Picture, drawing: *const Drawing) f32 {
    if (picture.legend.len == 0 or !drawing.hasLetters() or !(font.size > 0)) return 0;
    return font.textSize(paint_mod.standing(font, picture.legend)).w / font.size;
}

/// The size of `text` with its pictures, as `Font.textSize` answers for one
/// without: every line of it, one under the other.
pub fn textSize(font: dvui.Font, text: []const u8) dvui.Size {
    if (!has(text)) return font.textSize(text);
    var size: dvui.Size = .{};
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        size.h += if (size.h > 0) rowHeight(font) else font.textHeight();
        size.w = @max(size.w, rowWidth(font, row));
    }
    return size;
}

/// From the top of one line to the top of the next.
fn rowHeight(font: dvui.Font) f32 {
    return font.textHeight() * font.line_height_factor;
}

fn rowWidth(font: dvui.Font, row: []const u8) f32 {
    var width: f32 = 0;
    var runs = button_run.iterate(row);
    while (runs.next()) |run| {
        width += switch (run) {
            .words => |words| font.textSize(words).w,
            .picture => |picture| one: {
                const drawing = button_picture.of(picture.shape, picture.mark);
                break :one drawing.advance(lettersWidth(font, picture, &drawing)) * font.size;
            },
        };
    }
    return width;
}

/// **Paint `text`**, its top left corner at `at`, in the target's own pixels:
/// where a dvui label puts its letters.
pub fn paint(font: dvui.Font, text: []const u8, at: Physical, scale: f32, color: dvui.Color, part: Part) void {
    var pen = at;
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        paintRow(font, row, pen, scale, color, part);
        pen.y += rowHeight(font) * scale;
    }
}

fn paintRow(font: dvui.Font, row: []const u8, at: Physical, scale: f32, color: dvui.Color, part: Part) void {
    var pen = at;
    const inks: Inks = .of(color);
    var runs = button_run.iterate(row);
    while (runs.next()) |run| {
        switch (run) {
            .words => |words| {
                const size = font.textSize(words);
                dvui.renderText(.{
                    .font = font,
                    .text = words,
                    .p = pen,
                    .rs = .{ .r = .{ .x = pen.x, .y = pen.y, .w = size.w * scale, .h = size.h * scale }, .s = scale },
                    .color = color,
                }) catch {};
                pen.x += size.w * scale;
            },
            .picture => |picture| {
                const drawing = button_picture.of(picture.shape, picture.mark);
                const measured = lettersWidth(font, picture, &drawing);
                const unit = font.size * scale;
                // On whole pixels, as letters are, or its straight edges blur.
                const corner: Physical = .{
                    .x = @round(pen.x + button_picture.margin * unit),
                    .y = @round(pen.y + (font.textHeight() * scale - button_picture.height * unit) / 2),
                };
                draw(&drawing, .{ .font = font, .legend = picture.legend, .corner = corner, .unit = unit, .scale = scale, .wider = drawing.extra(measured), .inks = inks, .part = part });
                pen.x += drawing.advance(measured) * unit;
            },
        }
    }
}

/// One picture's place and colours.
const Place = struct {
    font: dvui.Font,
    legend: []const u8,
    corner: Physical,
    /// Pixels for one unit of the drawing.
    unit: f32,
    scale: f32,
    /// How much the letters stretch it.
    wider: f32,
    inks: Inks,
    part: Part,
};

fn draw(drawing: *const Drawing, place: Place) void {
    for (drawing.slice()) |op| {
        if (place.part == .outside and (op.tone() == .paper or op == .letters)) continue;
        const color = if (place.part == .outside) place.inks.ink else place.inks.at(op.tone());
        switch (op) {
            .box => |box| {
                const from = placed(drawing, place, box.from);
                const to = placed(drawing, place, box.to);
                const rect: dvui.Rect.Physical = .{ .x = from.x, .y = from.y, .w = to.x - from.x, .h = to.y - from.y };
                const most = @min(rect.w, rect.h) / 2;
                const upper = @min(box.upper * place.unit, most);
                const lower = @min(box.lower * place.unit, most);
                rect.fill(cornersOf(upper, lower), .{ .color = .{ .color = color }, .fade = 1 });
            },
            .shape => |shape| {
                var points: [button_picture.max_points]Physical = undefined;
                path(drawing, place, &shape.points, &points).fillConvex(.{ .color = .{ .color = color }, .fade = 1 });
            },
            .line => |line| {
                var points: [button_picture.max_points]Physical = undefined;
                path(drawing, place, &line.points, &points).stroke(.{
                    .thickness = @max(1, line.thickness * place.unit),
                    .color = .{ .color = color },
                    .closed = line.closed,
                    .endcap_style = .square,
                });
            },
            .letters => |letters| {
                if (place.legend.len == 0) continue;
                const font = place.font.withSize(@max(min_letters, @round(place.font.size * drawing.letters))).withWeight(.bold);
                // A key's word in Hebrew or Arabic, turned as the line around it is.
                const legend = paint_mod.standing(font, place.legend);
                const size = font.textSize(legend);
                const middle = placed(drawing, place, letters.at);
                const at: Physical = .{ .x = middle.x - size.w * place.scale / 2, .y = middle.y - size.h * place.scale / 2 };
                dvui.renderText(.{
                    .font = font,
                    .text = legend,
                    .p = at,
                    .rs = .{ .r = .{ .x = at.x, .y = at.y, .w = size.w * place.scale, .h = size.h * place.scale }, .s = place.scale },
                    .color = color,
                }) catch {};
            },
        }
    }
}

fn cornersOf(upper: f32, lower: f32) dvui.CornerRect.Physical {
    return .{ .tl = .round(upper), .tr = .round(upper), .br = .round(lower), .bl = .round(lower) };
}

fn placed(drawing: *const Drawing, place: Place, point: button_picture.Point) Physical {
    return .{ .x = place.corner.x + drawing.stretched(point[0], place.wider) * place.unit, .y = place.corner.y + point[1] * place.unit };
}

fn path(drawing: *const Drawing, place: Place, points: *const button_picture.Points, out: *[button_picture.max_points]Physical) dvui.Path {
    for (points.slice(), out[0..points.count]) |point, *slot| slot.* = placed(drawing, place, point);
    return .{ .points = out[0..points.count] };
}

test {
    _ = @import("button_pictures_tests.zig");
}
