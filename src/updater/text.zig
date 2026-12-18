//! **The updater window's words**: the design system's own faces (Geist,
//! embedded in the binary through `ds.tokens.embeddedFonts`) set with
//! FreeType, the same rasteriser and hinting the editor's text uses
//! (FT_LOAD_TARGET_LIGHT, fractional advances), drawn into a `raster.Canvas`.
//! One `Fonts` per window, used from one thread.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const raster = @import("raster.zig");

const c = dvui.c;

pub const Weight = enum { regular, medium, bold };

/// A face at a size, in physical pixels (the token size times the scale).
pub const Style = struct {
    weight: Weight = .regular,
    pixels: f32,
};

/// FT_LOAD_TARGET_LIGHT: vertical hinting only, as the editor's text.
const load_light: i32 = 1 << 16;

pub const Error = error{FontError};

pub const Fonts = struct {
    library: c.FT_Library,
    faces: [3]c.FT_Face,
    /// The size each face was last set to.
    sizes: [3]f32 = @splat(0),

    pub fn init() Error!Fonts {
        var library: c.FT_Library = undefined;
        if (c.FT_Init_FreeType(&library) != 0) return error.FontError;
        errdefer _ = c.FT_Done_FreeType(library);
        var faces: [3]c.FT_Face = undefined;
        var opened: usize = 0;
        errdefer for (faces[0..opened]) |opened_face| {
            _ = c.FT_Done_Face(opened_face);
        };
        for (std.enums.values(Weight), 0..) |weight, index| {
            const bytes = sourceBytes(weight) orelse return error.FontError;
            if (c.FT_New_Memory_Face(library, bytes.ptr, @intCast(bytes.len), 0, &faces[index]) != 0) return error.FontError;
            opened += 1;
        }
        return .{ .library = library, .faces = faces };
    }

    pub fn deinit(self: *Fonts) void {
        for (self.faces) |each| _ = c.FT_Done_Face(each);
        _ = c.FT_Done_FreeType(self.library);
        self.* = undefined;
    }

    fn face(self: *Fonts, style: Style) ?c.FT_Face {
        const index = @backingInt(style.weight);
        const chosen = self.faces[index];
        if (self.sizes[index] != style.pixels) {
            const size: c.FT_F26Dot6 = @intFromFloat(@round(@max(1, style.pixels) * 64));
            if (c.FT_Set_Char_Size(chosen, 0, size, 72, 72) != 0) return null;
            self.sizes[index] = style.pixels;
        }
        return chosen;
    }

    pub const Metrics = struct {
        /// How far above the baseline the face reaches.
        ascent: f32,
        /// How far below it (positive).
        descent: f32,
    };

    pub fn metrics(self: *Fonts, style: Style) Metrics {
        const chosen = self.face(style) orelse return .{ .ascent = style.pixels * 0.8, .descent = style.pixels * 0.2 };
        const size = chosen.*.size.*.metrics;
        return .{
            .ascent = @as(f32, @floatFromInt(size.ascender)) / 64,
            .descent = @abs(@as(f32, @floatFromInt(size.descender)) / 64),
        };
    }

    /// How wide `text` is.
    pub fn measure(self: *Fonts, style: Style, text: []const u8) f32 {
        const chosen = self.face(style) orelse return 0;
        var width: f32 = 0;
        var points = codepoints(text);
        while (points.next()) |point| {
            if (c.FT_Load_Char(chosen, point, load_light) != 0) continue;
            width += advance(chosen);
        }
        return width;
    }

    /// Draw `text` with its baseline at `baseline` and its pen starting at
    /// `x`; returns where the pen ended.
    pub fn draw(self: *Fonts, canvas: *raster.Canvas, style: Style, x: f32, baseline: f32, text: []const u8, color: raster.Rgba) f32 {
        const chosen = self.face(style) orelse return x;
        const top_line: i32 = @intFromFloat(@round(baseline));
        var pen = x;
        var points = codepoints(text);
        while (points.next()) |point| {
            if (c.FT_Load_Char(chosen, point, load_light) != 0) continue;
            const slot = chosen.*.glyph;
            const whole = @floor(pen);
            if (slot.*.format == c.FT_GLYPH_FORMAT_OUTLINE) {
                // The pen's fraction moves the outline, so spacing stays even.
                c.FT_Outline_Translate(&slot.*.outline, @intFromFloat(@round((pen - whole) * 64)), 0);
            }
            if (slot.*.format == c.FT_GLYPH_FORMAT_BITMAP or c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_NORMAL) == 0) {
                const bitmap = slot.*.bitmap;
                if (bitmap.pixel_mode == c.FT_PIXEL_MODE_GRAY and bitmap.buffer != null and bitmap.pitch > 0) {
                    const rows: usize = bitmap.rows;
                    const width: usize = bitmap.width;
                    const pitch: usize = @intCast(bitmap.pitch);
                    canvas.coverage(@as(i32, @intFromFloat(whole)) + slot.*.bitmap_left, top_line - slot.*.bitmap_top, bitmap.buffer[0 .. rows * pitch], width, rows, pitch, color);
                }
            }
            pen += advance(chosen);
        }
        return pen;
    }

    /// `text` broken into lines no wider than `width`, at spaces; a word wider
    /// than the line stands alone on its own. Writes at most `lines.len`.
    pub fn wrap(self: *Fonts, style: Style, text: []const u8, width: f32, lines: [][]const u8) [][]const u8 {
        var count: usize = 0;
        var start: usize = 0;
        while (start < text.len and count < lines.len) {
            var end = start;
            var fit = start;
            while (end < text.len) {
                const space = std.mem.indexOfScalarPos(u8, text, end + 1, ' ') orelse text.len;
                if (fit != start and self.measure(style, text[start..space]) > width) break;
                fit = space;
                end = space;
                if (space == text.len) break;
            }
            if (fit == start) fit = std.mem.indexOfScalarPos(u8, text, start, ' ') orelse text.len;
            lines[count] = text[start..fit];
            count += 1;
            start = fit;
            while (start < text.len and text[start] == ' ') start += 1;
        }
        return lines[0..count];
    }
};

fn advance(face: c.FT_Face) f32 {
    // 16.16, unhinted: fractional advances, as the editor sets text.
    return @as(f32, @floatFromInt(face.*.glyph.*.linearHoriAdvance)) / 65536;
}

fn sourceBytes(weight: Weight) ?[]const u8 {
    const wanted: dvui.Font.Weight = switch (weight) {
        .regular => .normal,
        .medium => .medium,
        .bold => .bold,
    };
    for (ds.tokens.embeddedFonts()) |source| {
        if (!std.mem.eql(u8, std.mem.sliceTo(&source.family, 0), "Geist")) continue;
        if (source.weight == wanted) return source.bytes;
    }
    return null;
}

/// The code points of `text`; a byte that is not UTF-8 stands for itself.
fn codepoints(text: []const u8) Codepoints {
    return .{ .text = text };
}

const Codepoints = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *Codepoints) ?u32 {
        if (self.index >= self.text.len) return null;
        const length = std.unicode.utf8ByteSequenceLength(self.text[self.index]) catch 1;
        if (self.index + length <= self.text.len) {
            if (std.unicode.utf8Decode(self.text[self.index..][0..length])) |point| {
                self.index += length;
                return point;
            } else |_| {}
        }
        self.index += 1;
        return self.text[self.index - 1];
    }
};
