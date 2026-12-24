//! **Boxes, letters and small shapes drawn straight into dvui's frame**: what a
//! screen's widgets are painted from (`hud_dvui.zig`).
//!
//! A screen's layout says where everything is, so nothing here is a dvui widget:
//! a widget has an id, a rectangle kept from frame to frame and a size for the
//! next one, and a list has hundreds of boxes and lines. These end in the calls
//! dvui's own box and label end in, with the same numbers, so the pixels are the
//! ones a widget would have drawn.
//!
//! A `dvui.Rect` here is measured from the widget that is open (`dvui.parentGet`).
const std = @import("std");
const dvui = @import("dvui");
const arc_mod = @import("../ui/arc.zig");
const bidi = @import("../ui/bidi.zig");
const marks = @import("../ui/marks.zig");
const button_pictures = @import("button_pictures.zig");
const ui_fonts = @import("../ui/fonts.zig");
const project_fonts = @import("../project/fonts.zig");

/// A colour as the layout has it: 0 to 1, not multiplied by its alpha.
pub const Color = [4]f32;

/// **A widget on its way** (`Node.drawn`) is painted as it stands at rest, and only the
/// finished drawing is made bigger, put somewhere else and made fainter: at the end of its
/// way it is the picture that was there all along, letters and glow with it.
pub const Moved = struct {
    /// About the target's own corner; `by`, in its pixels, comes after it.
    zoom: f32 = 1,
    by: [2]f32 = .{ 0, 0 },
    seen: f32 = 1,

    fn place(self: *const Moved, at: dvui.RectScale) dvui.RectScale {
        if (self.zoom == 1 and self.by[0] == 0 and self.by[1] == 0) return at;
        return .{
            .r = .{ .x = at.r.x * self.zoom + self.by[0], .y = at.r.y * self.zoom + self.by[1], .w = at.r.w * self.zoom, .h = at.r.h * self.zoom },
            .s = at.s * self.zoom,
        };
    }
};

/// How what is painted now is moved.
var moved: Moved = .{};

/// Paint what follows moved like this. Give back what is returned when that is done.
pub fn move(how: Moved) Moved {
    defer moved = how;
    return moved;
}

/// What `by` and `size`, measured in the open widget, are on what is being drawn into.
pub fn movedInOpen(size: f32, by: [2]f32, share: f32) Moved {
    if (size == 1 and by[0] == 0 and by[1] == 0) return .{ .seen = share };
    const open = dvui.parentGet().data().contentRectScale();
    return .{
        .zoom = size,
        .by = .{ open.r.x * (1 - size) + by[0] * open.s, open.r.y * (1 - size) + by[1] * open.s },
        .seen = share,
    };
}

/// How much bigger than at rest things are painted now.
pub fn zoom() f32 {
    return moved.zoom;
}

/// How much of what is painted now is seen.
pub fn seen() f32 {
    return moved.seen;
}

/// Whether what is painted now is not where it stands at rest.
pub fn isMoved() bool {
    return moved.zoom != 1 or moved.by[0] != 0 or moved.by[1] != 0 or moved.seen != 1;
}

/// Where a rectangle of the open widget is on what is being drawn into.
pub fn onTarget(box: dvui.Rect) dvui.RectScale {
    return moved.place(atRest(box));
}

/// `onTarget` of a widget that stands still.
pub fn atRest(box: dvui.Rect) dvui.RectScale {
    const open = dvui.parentGet().data().contentRectScale();
    return open.rectToRectScale(box);
}

/// What is at `at` when nothing moves, where it is drawn now.
pub fn placed(at: dvui.RectScale) dvui.RectScale {
    return moved.place(at);
}

/// `box` in one colour, its corners rounded by `radius`.
pub fn fill(box: dvui.Rect, color: Color, radius: f32) void {
    const area = onTarget(box);
    if (!area.r.visible()) return;
    area.r.fill(cornersOf(radius, area.s), .{ .color = .{ .color = tintOf(color) }, .fade = 1 });
}

/// A line `thickness` wide round the inside of `box`.
pub fn stroke(box: dvui.Rect, color: Color, thickness: f32, radius: f32) void {
    if (!onTarget(box).r.visible()) return;
    const middle = onTarget(box.insetAll(thickness / 2));
    middle.r.stroke(cornersOf(radius, middle.s), .{ .thickness = thickness * middle.s, .color = .{ .color = tintOf(color) } });
}

/// How a picture is cut at its corners.
pub const Corner = struct {
    radius: f32 = 0,
    /// As smooth as a filled box; else its edge has stairs.
    is_soft: bool = true,
};

/// `part` of a picture (all of it is 1 by 1) over `box`, cut at its corners.
pub fn picture(texture: dvui.Texture, box: dvui.Rect, part: dvui.Rect, corner: Corner) void {
    dvui.renderTexture(texture, onTarget(box), .{
        .uv = part,
        .colormod = dvui.Color.white.opacity(seen()),
        .corners = corners(corner.radius),
        .fade = if (corner.radius > 0 and corner.is_soft) 1 else 0,
    }) catch {};
}

fn cornersOf(radius: f32, scale: f32) dvui.CornerRect.Physical {
    return corners(radius).scale(scale, dvui.CornerRect.Physical);
}

/// Corners the way the theme cuts them, resolved as a widget's are: a path takes one that is
/// still "the theme's" for a square one.
fn corners(radius: f32) dvui.CornerRect {
    return dvui.CornerRect.all(radius).finalize(null);
}

/// `text` from the left and top of `box`, cut off where the words end or where
/// `box` does: one line, or one for each line break in it. Of a button drawn in it
/// (`button_pictures.zig`) only `part`.
pub fn letters(text: []const u8, font: dvui.Font, box: dvui.Rect, color: Color, part: button_pictures.Part) void {
    const area = atRest(box);
    const size = button_pictures.textSize(font, text);
    const taken: dvui.Rect.Physical = .{
        .x = area.r.x,
        .y = area.r.y,
        .w = @min(area.r.w, size.w * area.s),
        .h = @min(area.r.h, size.h * area.s),
    };
    const shown = moved.place(.{ .r = taken, .s = area.s });
    if (moved.zoom == 1) return lettersAt(text, font, shown.r, area.s, tintOf(color), part);

    const clip = dvui.clip(shown.r);
    defer dvui.clipSet(clip);
    // A button is drawn, not set in letters: it is as sharp at any size.
    if (button_pictures.has(text)) return button_pictures.paint(font, text, shown.r.topLeft(), shown.s, tintOf(color), part);
    var top = taken.y;
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        grownLetters(row, font, .{ .x = taken.x, .y = top }, area.s, tintOf(color)) catch {};
        if (rows.peek() == null) break;
        top += area.s * rowPitch(font, row);
    }
}

/// `text` as it stands on the glass, from left to right, which is all a painter knows:
/// Hebrew and Arabic are turned round (`ui/bidi.zig`). It lasts as long as the frame.
/// A screen's words come from its layout, which has done it.
pub fn standing(font: dvui.Font, text: []const u8) []const u8 {
    if (!bidi.isNeeded(text)) return text;
    const arena = dvui.currentWindow().arena();
    // A project font's family is the name the game gave it.
    var faces = ui_fonts.Fonts.init(arena, project_fonts.get);
    const look = bidi.Look{ .metrics = faces.find(font.familyName(), font.weight == .bold), .size = font.size };
    return bidi.standing(arena, text, look) catch text;
}

/// `letters` where it is known how much of the target the words take.
pub fn lettersAt(text: []const u8, font: dvui.Font, area: dvui.Rect.Physical, scale: f32, color: dvui.Color, part: button_pictures.Part) void {
    const clip = dvui.clip(area);
    defer dvui.clipSet(clip);
    if (button_pictures.has(text)) return button_pictures.paint(font, text, area.topLeft(), scale, color, part);
    var top = area.y;
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        dvui.renderText(.{ .font = font, .text = row, .p = .{ .x = area.x, .y = top }, .rs = .{ .r = area, .s = scale }, .color = color }) catch {};
        if (rows.peek() == null) break;
        top += scale * rowPitch(font, row);
    }
}

/// From the top of the line `row` to that of the next one.
fn rowPitch(font: dvui.Font, row: []const u8) f32 {
    return font.textSize(row).h + font.textHeight() * (font.line_height_factor - 1);
}

/// **A line bigger or smaller than its letters are at rest.** dvui makes the letters of
/// every size anew, and something that grows has another size in each frame: this takes
/// those of the size it has at rest, each where `dvui.renderText` puts it, and lets the
/// graphics card draw them bigger. `start` is where the line stands at rest.
fn grownLetters(text: []const u8, font: dvui.Font, start: dvui.Point.Physical, scale: f32, color: dvui.Color) !void {
    if (text.len == 0 or scale == 0) return;
    const window = dvui.currentWindow();
    const written = try dvui.toUtf8(window.arena(), text);
    const size = font.size * scale;
    const face = try window.fonts.getOrCreate(window.gpa, font.withSize(size));
    var codepoints = std.unicode.Utf8View.initUnchecked(written).iterator();
    while (codepoints.nextCodepoint()) |codepoint| _ = try face.glyphInfoGetOrReplacement(window.gpa, codepoint);
    const atlas = try face.getTextureAtlas(window.gpa, window.backend);

    const snaps = window.snap_to_pixels;
    const fraction = if (snaps) 1 else size / face.em_height;
    const ascent = if (font.line_height_factor < 1) @round(face.ascent * font.line_height_factor) else face.ascent;
    const wide = @as(f32, @floatFromInt(atlas.width)) / face.atlas_scale;
    const tall = @as(f32, @floatFromInt(atlas.height)) / face.atlas_scale;
    var left = if (snaps) @round(start.x) else start.x;
    const top = if (snaps) @round(start.y) else start.y;

    var builder = try dvui.Triangles.Builder.init(window.arena(), 4 * written.len, 6 * written.len);
    const ink: dvui.Color.PMA = .fromColor(color.opacity(window.alpha));
    var pen = left;
    var last: u32 = 0;
    codepoints.i = 0;
    while (codepoints.nextCodepoint()) |codepoint| {
        const glyph = try face.glyphInfoGetOrReplacement(window.gpa, codepoint);
        if (window.kerning and last != 0) pen += fraction * face.kern(last, codepoint);
        last = codepoint;
        // One that reaches left of where the line begins moves all of the line.
        if (pen + glyph.leftBearing * fraction < left) {
            left -= glyph.leftBearing * fraction;
            pen = left;
        }
        const cell = if (snaps) face.penCellOf(pen) else @TypeOf(face.*).PenCell{ .whole = pen, .phase = 0 };
        pen += glyph.advance * fraction;
        if (glyph.w <= 0) continue;
        const uv = glyph.uvs[cell.phase];
        const box = moved.place(.{ .r = .{
            .x = cell.whole + glyph.leftBearing * fraction,
            .y = top + (ascent - glyph.topBearing) * fraction,
            .w = glyph.cell_w * fraction,
            .h = glyph.h * fraction,
        } }).r;
        const first: dvui.Vertex.Index = @intCast(builder.vertexes.items.len);
        for ([4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |corner| builder.appendVertex(.{
            .pos = .{ .x = box.x + corner[0] * box.w, .y = box.y + corner[1] * box.h },
            .col = ink,
            .uv = .{ uv[0] + corner[0] * glyph.cell_w / wide, uv[1] + corner[1] * glyph.h / tall },
        });
        builder.appendTriangles(&.{ first, first + 2, first + 1, first, first + 3, first + 2 });
    }
    if (builder.indices.items.len == 0) return;
    try dvui.renderTriangles(builder.build_unowned(), atlas);
}

/// Which way a `triangle` points.
pub const Way = enum { up, down, left, right };

/// A triangle that fills `box`, pointing `way`.
pub fn triangle(box: dvui.Rect, way: Way, color: Color) void {
    const area = onTarget(box).r;
    if (!area.visible()) return;
    const right = area.x + area.w;
    const bottom = area.y + area.h;
    const middle_x = area.x + area.w / 2;
    const middle_y = area.y + area.h / 2;
    const points: [3]dvui.Point.Physical = switch (way) {
        .up => .{ .{ .x = middle_x, .y = area.y }, .{ .x = area.x, .y = bottom }, .{ .x = right, .y = bottom } },
        .down => .{ .{ .x = area.x, .y = area.y }, .{ .x = middle_x, .y = bottom }, .{ .x = right, .y = area.y } },
        .left => .{ .{ .x = right, .y = area.y }, .{ .x = area.x, .y = middle_y }, .{ .x = right, .y = bottom } },
        .right => .{ .{ .x = area.x, .y = area.y }, .{ .x = area.x, .y = bottom }, .{ .x = right, .y = middle_y } },
    };
    (dvui.Path{ .points = &points }).fillConvex(.{ .color = .{ .color = tintOf(color) }, .fade = 1 });
}

/// A tick that fills `box`: down a little, then up to the right.
pub fn tick(box: dvui.Rect, color: Color) void {
    const area = onTarget(box).r;
    if (!area.visible()) return;
    const points = tickIn(.{ area.x, area.y, area.w, area.h });
    const drawn = [3]dvui.Point.Physical{
        .{ .x = points[0][0], .y = points[0][1] },
        .{ .x = points[1][0], .y = points[1][1] },
        .{ .x = points[2][0], .y = points[2][1] },
    };
    (dvui.Path{ .points = &drawn }).stroke(.{ .thickness = @max(area.w * tick_thickness, 1.5), .color = .{ .color = tintOf(color) } });
}

/// A piece of something round (`ui/arc.zig`), measured from the open widget.
pub fn arc(piece: arc_mod.Arc, color: Color) void {
    const area = onTarget(.{ .x = piece.box[0], .y = piece.box[1], .w = piece.box[2], .h = piece.box[3] });
    if (!area.r.visible()) return;
    const arena = dvui.currentWindow().arena();
    const mesh = arc_mod.mesh(arena, .{
        .box = .{ area.r.x, area.r.y, area.r.w, area.r.h },
        .radius = piece.radius * area.s,
        .thickness = piece.thickness * area.s,
        .from = piece.from,
        .to = piece.to,
        .rounded = piece.rounded,
    }) catch return;
    if (mesh.indices.len == 0) return;
    var builder = dvui.Triangles.Builder.init(arena, mesh.points.len, mesh.indices.len) catch return;
    const alpha = dvui.currentWindow().alpha;
    for (mesh.points) |point| builder.appendVertex(.{
        .pos = .{ .x = point.x, .y = point.y },
        .col = .fromColor(tintOf(.{ color[0], color[1], color[2], color[3] * point.cover * alpha })),
    });
    var index: usize = 0;
    while (index + 3 <= mesh.indices.len) : (index += 3) {
        builder.appendTriangles(&.{ @intCast(mesh.indices[index]), @intCast(mesh.indices[index + 1]), @intCast(mesh.indices[index + 2]) });
    }
    dvui.renderTriangles(builder.build(), null) catch {};
}

/// How thick a tick's line is, of its box's width.
pub const tick_thickness: f32 = 0.16;

/// A line through `points`, given in a box of 1 by 1 and drawn in `box`.
pub fn line(box: dvui.Rect, points: []const [2]f32, thick: f32, color: Color) void {
    const area = onTarget(box).r;
    if (!area.visible()) return;
    var drawn: [marks.max_points]dvui.Point.Physical = undefined;
    const count = @min(points.len, drawn.len);
    for (points[0..count], drawn[0..count]) |point, *out| out.* = .{ .x = area.x + point[0] * area.w, .y = area.y + point[1] * area.h };
    (dvui.Path{ .points = drawn[0..count] }).stroke(.{ .thickness = @max(area.w * thick, 1), .color = .{ .color = tintOf(color) } });
}

/// The three points of a tick in a box (left, top, width, height). The page draws the
/// same ones (`web/zigame-ui.js`).
pub fn tickIn(box: [4]f32) [3][2]f32 {
    const left, const top, const wide, const tall = box;
    return .{
        .{ left + wide * 0.08, top + tall * 0.54 },
        .{ left + wide * 0.38, top + tall * 0.84 },
        .{ left + wide * 0.92, top + tall * 0.2 },
    };
}

/// A colour as faint as what is painted now is seen (`Moved.seen`).
pub fn tintOf(rgba: Color) dvui.Color {
    return colorOf(.{ rgba[0], rgba[1], rgba[2], rgba[3] * moved.seen });
}

/// A colour in dvui's 8-bit channels.
pub fn colorOf(rgba: Color) dvui.Color {
    return .{
        .r = channel(rgba[0]),
        .g = channel(rgba[1]),
        .b = channel(rgba[2]),
        .a = channel(rgba[3]),
    };
}

fn channel(value: f32) u8 {
    return @intFromFloat(std.math.clamp(value, 0, 1) * 255.0 + 0.5);
}

test "a colour survives the trip to dvui's 8-bit channels" {
    const white = colorOf(.{ 1, 1, 1, 1 });
    try std.testing.expectEqual(@as(u8, 255), white.r);
    try std.testing.expectEqual(@as(u8, 255), white.a);
    const amber = colorOf(.{ 1, 0.768627, 0.360784, 1 });
    try std.testing.expectEqual(@as(u8, 196), amber.g);
    try std.testing.expectEqual(@as(u8, 92), amber.b);
    // Out-of-range values are clamped rather than wrapping to a wrong colour.
    const clamped = colorOf(.{ -1, 2, 0, 0.5 });
    try std.testing.expectEqual(@as(u8, 0), clamped.r);
    try std.testing.expectEqual(@as(u8, 255), clamped.g);
    try std.testing.expectEqual(@as(u8, 128), clamped.a);
}
