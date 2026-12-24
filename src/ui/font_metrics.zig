//! **How wide words are, with no window** (docs/UI.md -> "Text"): the advances,
//! the pair kerning and the line height of a face, read out of the font file.
//!
//! The simulation lays a screen out too: where a click lands, how tall a chat
//! line is, how far a list scrolls. Those must be the same numbers on every
//! machine, in a headless test and in a browser, so they cannot come from the
//! painter's own font code. They come from here, and here says what the painter
//! says: the outline's own advance, scaled and never hinted or rounded, plus the
//! face's `kern` feature (`GPOS`), else its `kern` table (held to the painter's
//! by `gpu/font_metrics_render_tests.zig`).
//!
//! The two faces the engine draws with are a table of numbers
//! (`geist_metrics.zig`) and not a file, so the browser build carries no second
//! copy of them.
//!
//! A font is a stranger's file: every offset is checked before it is read, and a
//! table that does not hold together answers 0 (the fuzz target `ui_font`).
const std = @import("std");
const span = @import("../util/span.zig");
const geist = @import("geist_metrics.zig");
const button_run = @import("button_run.zig");
const button_picture = @import("button_picture.zig");

/// One glyph of a face: which one, and how far the pen moves, in ems.
pub const Glyph = struct {
    index: u16 = 0,
    advance: f32 = 0,
};

const first_kept: u21 = 0x20;
const last_kept: u21 = 0x17F;

/// Where a face's kerning lookups start (`GPOS`).
const Subtable = struct {
    offset: u32,
    /// Subtables of one lookup: the first that applies ends it.
    lookup: u8,
};
const max_subtables = 128;
/// The most places one face's kerning is looked for in; a real one has hundreds.
const max_looks = 1 << 16;

/// **A face to measure with**, whichever way its numbers are kept.
pub const Metrics = union(enum) {
    table: *const Table,
    file: *const Face,

    pub fn glyph(self: Metrics, codepoint: u21) Glyph {
        return switch (self) {
            inline else => |held| held.glyph(codepoint),
        };
    }

    /// Between two glyphs, in ems.
    pub fn pair(self: Metrics, left: u16, right: u16) f32 {
        return switch (self) {
            inline else => |held| held.pair(left, right),
        };
    }

    /// How far below a line's top its letters stand, in whole pixels (the
    /// painter's rule), for words `size` pixels tall.
    pub fn baseline(self: Metrics, size: f32) f32 {
        return @trunc(size * switch (self) {
            inline else => |held| held.ascent,
        });
    }

    /// From the top of one line to the top of the next.
    pub fn lineHeight(self: Metrics, size: f32) f32 {
        return size * switch (self) {
            inline else => |held| held.ascent + held.descent,
        };
    }

    /// How far the pen moves over `text` on one line, `size` pixels tall.
    pub fn width(self: Metrics, text: []const u8, size: f32) f32 {
        var pen: Pen = .{ .metrics = self, .size = size };
        var index: usize = 0;
        while (index < text.len) index += pen.step(text[index..]);
        return pen.x;
    }

    /// The room a button drawn between the letters takes (`button_run.zig`), in ems:
    /// what `gpu/button_pictures.zig` leaves for it.
    fn pictureWidth(self: Metrics, picture: *const button_run.Picture) f32 {
        const drawing = button_picture.of(picture.shape, picture.mark);
        return drawing.advance(if (drawing.hasLetters()) self.width(picture.legend, 1) else 0);
    }
};

/// Walks a line one character at a time.
pub const Pen = struct {
    metrics: Metrics,
    size: f32,
    /// Where the next character starts, before it is pulled to the last one.
    x: f32 = 0,
    last: u16 = 0,

    /// Move over the first character of `text`; answers how many bytes it is.
    /// A byte that is no UTF-8 is one replacement character, and a button drawn
    /// between the letters is one character, whatever stands on it.
    pub fn step(self: *Pen, text: []const u8) usize {
        if (button_run.first(text)) |found| {
            self.x += self.metrics.pictureWidth(&found.picture) * self.size;
            self.last = 0;
            return found.len;
        }
        const character = decode(text);
        const glyph = self.metrics.glyph(character.codepoint);
        const kerned = if (self.last == 0) 0 else self.metrics.pair(self.last, glyph.index);
        self.x += (kerned + glyph.advance) * self.size;
        self.last = glyph.index;
        return character.length;
    }
};

pub const Character = struct { codepoint: u21, length: u8 };

/// The first character of `text`, which is not empty.
pub fn decode(text: []const u8) Character {
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return .{ .codepoint = std.unicode.replacement_character, .length = 1 };
    if (length > text.len) return .{ .codepoint = std.unicode.replacement_character, .length = 1 };
    const codepoint = std.unicode.utf8Decode(text[0..length]) catch return .{ .codepoint = std.unicode.replacement_character, .length = 1 };
    return .{ .codepoint = codepoint, .length = length };
}

/// The engine's own faces, which every font name nothing answers to means.
pub fn builtin(is_mono: bool, is_bold: bool) Metrics {
    if (is_mono) return .{ .table = &geist.mono };
    return .{ .table = if (is_bold) &geist.bold else &geist.regular };
}

/// A stretch of characters in a `Table`, one after another.
pub const Run = struct {
    first: u21,
    count: u16,
    /// Where the first one's numbers are.
    start: u16,
};

/// **A face as a table of numbers** (`geist_metrics.zig`), for the ones the
/// engine draws with. Thousandths of an em; a glyph's index is its character's
/// place in the table, from 1.
pub const Table = struct {
    ascent: f32,
    descent: f32,
    /// The advance of a character the face lacks.
    missing: u16,
    /// In order of their characters.
    runs: []const Run,
    /// One for each character, or one for all of them.
    advances: []const u16,
    left_class: []const u8 = &.{},
    right_class: []const u8 = &.{},
    right_classes: u16 = 0,
    kerning: []const i16 = &.{},

    pub fn glyph(self: *const Table, codepoint: u21) Glyph {
        var low: usize = 0;
        var high = self.runs.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const run = self.runs[middle];
            if (codepoint < run.first) {
                high = middle;
            } else if (codepoint >= run.first + run.count) {
                low = middle + 1;
            } else {
                const place = run.start + (codepoint - run.first);
                const advance = self.advances[if (self.advances.len == 1) 0 else place];
                return .{ .index = @intCast(place + 1), .advance = @as(f32, @floatFromInt(advance)) / 1000 };
            }
        }
        return .{ .advance = @as(f32, @floatFromInt(self.missing)) / 1000 };
    }

    pub fn pair(self: *const Table, left: u16, right: u16) f32 {
        if (left == 0 or right == 0 or self.kerning.len == 0) return 0;
        const row: usize = self.left_class[left - 1];
        const cell = self.kerning[row * self.right_classes + self.right_class[right - 1]];
        return @as(f32, @floatFromInt(cell)) / 1000;
    }
};

/// **A font file, as numbers.** Borrows the bytes; no allocation.
pub const Face = struct {
    bytes: []const u8,
    units: f32,
    /// Above and below the baseline, in ems; both positive.
    ascent: f32,
    descent: f32,
    cmap: u32,
    cmap_format: u16,
    hmtx: u32,
    metric_count: u16,
    glyph_count: u16,
    subtables: [max_subtables]Subtable = undefined,
    subtable_count: u8 = 0,
    /// The legacy `kern` table's pairs, for a face with no `GPOS` kerning.
    legacy: u32 = 0,
    legacy_count: u32 = 0,
    /// The Latin glyphs, looked up once.
    kept: [last_kept - first_kept + 1]Glyph = @splat(.{}),

    /// Null when `bytes` is no font this can read (its text is then measured
    /// as the engine's own face).
    pub fn init(bytes: []const u8) ?Face {
        const start: u32 = if (tagAt(bytes, 0, "ttcf")) (readU32(bytes, 12) orelse return null) else 0;
        const head = findTable(bytes, start, "head") orelse return null;
        const hhea = findTable(bytes, start, "hhea") orelse return null;
        const maxp = findTable(bytes, start, "maxp") orelse return null;
        const units = readU16(bytes, head + 18) orelse return null;
        if (units == 0) return null;
        const per_em: f32 = @floatFromInt(units);
        var face = Face{
            .bytes = bytes,
            .units = per_em,
            .ascent = @as(f32, @floatFromInt(readI16(bytes, hhea + 4) orelse return null)) / per_em,
            .descent = -@as(f32, @floatFromInt(readI16(bytes, hhea + 6) orelse return null)) / per_em,
            .cmap = 0,
            .cmap_format = 0,
            .hmtx = findTable(bytes, start, "hmtx") orelse return null,
            .metric_count = readU16(bytes, hhea + 34) orelse return null,
            .glyph_count = readU16(bytes, maxp + 4) orelse return null,
        };
        if (face.metric_count == 0) return null;
        face.findCharacters(findTable(bytes, start, "cmap") orelse return null) orelse return null;
        if (findTable(bytes, start, "GPOS")) |table| face.findKerning(table);
        if (face.subtable_count == 0) {
            if (findTable(bytes, start, "kern")) |table| face.findLegacyKerning(table);
        }
        for (&face.kept, first_kept..) |*held, codepoint| held.* = face.lookUp(@intCast(codepoint));
        return face;
    }

    /// The glyph a character is drawn with; the face's first one (an empty box)
    /// when it lacks the character, as the painter draws it.
    pub fn glyph(self: *const Face, codepoint: u21) Glyph {
        if (codepoint >= first_kept and codepoint <= last_kept) return self.kept[codepoint - first_kept];
        return self.lookUp(codepoint);
    }

    fn lookUp(self: *const Face, codepoint: u21) Glyph {
        const index = self.indexOf(codepoint);
        const row: u32 = @min(index, self.metric_count - 1);
        const advance = readU16(self.bytes, self.hmtx + row * 4) orelse 0;
        return .{ .index = index, .advance = @as(f32, @floatFromInt(advance)) / self.units };
    }

    /// How much nearer (less than 0) or farther `right` is drawn after `left`.
    pub fn pair(self: *const Face, left: u16, right: u16) f32 {
        if (left == 0 or right == 0) return 0;
        var units: i32 = 0;
        var done: ?u8 = null;
        for (self.subtables[0..self.subtable_count]) |subtable| {
            if (done != null and done.? == subtable.lookup) continue;
            const value = pairValue(self.bytes, subtable.offset, left, right) orelse continue;
            units += value;
            done = subtable.lookup;
        }
        if (self.subtable_count == 0 and self.legacy_count != 0) units = self.legacyPair(left, right);
        return @as(f32, @floatFromInt(units)) / self.units;
    }

    // ─── Which glyph a character is (`cmap`) ───────────────────────────────

    /// The best table of characters the face has: every plane (format 12) over
    /// the first one alone (format 4).
    fn findCharacters(self: *Face, table: u32) ?void {
        const count = readU16(self.bytes, table + 2) orelse return null;
        for (0..count) |index| {
            const record = table + 4 + @as(u32, @intCast(index)) * 8;
            const platform = readU16(self.bytes, record) orelse break;
            const encoding = readU16(self.bytes, record + 2) orelse break;
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            if (!unicode) continue;
            const at = add(table, readU32(self.bytes, record + 4) orelse break) orelse continue;
            const format = readU16(self.bytes, at) orelse continue;
            if (format != 4 and format != 12) continue;
            if (self.cmap_format == 12) continue;
            self.cmap = at;
            self.cmap_format = format;
        }
        return if (self.cmap_format == 0) null else {};
    }

    fn indexOf(self: *const Face, codepoint: u21) u16 {
        const found = if (self.cmap_format == 12) self.inGroups(codepoint) else self.inSegments(codepoint);
        const index = found orelse return 0;
        return if (index < self.glyph_count) index else 0;
    }

    fn inGroups(self: *const Face, codepoint: u21) ?u16 {
        var low: u32 = 0;
        var high: u32 = @min(readU32(self.bytes, self.cmap + 12) orelse return null, 0xFFFFF);
        while (low < high) {
            const middle = low + (high - low) / 2;
            const group = self.cmap + 16 + middle * 12;
            const first = readU32(self.bytes, group) orelse return null;
            const last = readU32(self.bytes, group + 4) orelse return null;
            if (codepoint < first) {
                high = middle;
            } else if (codepoint > last) {
                low = middle + 1;
            } else {
                const base = readU32(self.bytes, group + 8) orelse return null;
                return std.math.cast(u16, @as(u64, base) + (codepoint - first));
            }
        }
        return null;
    }

    fn inSegments(self: *const Face, codepoint: u21) ?u16 {
        if (codepoint > 0xFFFF) return null;
        const doubled: u32 = readU16(self.bytes, self.cmap + 6) orelse return null;
        const segments = doubled / 2;
        const ends = self.cmap + 14;
        const starts = ends + doubled + 2;
        var low: u32 = 0;
        var high: u32 = segments;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const end = readU16(self.bytes, ends + middle * 2) orelse return null;
            if (end < codepoint) low = middle + 1 else high = middle;
        }
        if (low == segments) return null;
        const start = readU16(self.bytes, starts + low * 2) orelse return null;
        if (codepoint < start) return null;
        const delta = readU16(self.bytes, starts + doubled + low * 2) orelse return null;
        const range_at = starts + doubled * 2 + low * 2;
        const range = readU16(self.bytes, range_at) orelse return null;
        if (range == 0) return @as(u16, @intCast(codepoint)) +% delta;
        const index = readU16(self.bytes, range_at + range + (@as(u32, codepoint) - start) * 2) orelse return null;
        return if (index == 0) null else index +% delta;
    }

    // ─── Pairs (`GPOS`, else `kern`) ───────────────────────────────────────

    /// Note every pair-adjustment subtable of every lookup a `kern` feature
    /// names, in lookup order.
    fn findKerning(self: *Face, table: u32) void {
        const features = table + (readU16(self.bytes, table + 6) orelse return);
        const lookups = table + (readU16(self.bytes, table + 8) orelse return);
        const lookup_count = @min(readU16(self.bytes, lookups) orelse return, 1024);
        const feature_count = readU16(self.bytes, features) orelse return;
        var wanted: std.StaticBitSet(1024) = .empty;
        // Features that all claim every lookup are a file's way to take minutes.
        var looks_left: usize = max_looks;
        for (0..feature_count) |number| {
            const record = features + 2 + @as(u32, @intCast(number)) * 6;
            if (record >= self.bytes.len) break;
            if (!tagAt(self.bytes, record, "kern")) continue;
            const feature = features + (readU16(self.bytes, record + 4) orelse break);
            const count = readU16(self.bytes, feature + 2) orelse continue;
            for (0..count) |place| {
                if (looks_left == 0) break;
                looks_left -= 1;
                const lookup = readU16(self.bytes, feature + 4 + @as(u32, @intCast(place)) * 2) orelse break;
                if (lookup < lookup_count) wanted.set(lookup);
            }
        }
        var iterator = wanted.iterator(.{});
        var order: u8 = 0;
        while (iterator.next()) |lookup_index| : (order +|= 1) {
            const lookup = lookups + (readU16(self.bytes, lookups + 2 + @as(u32, @intCast(lookup_index)) * 2) orelse continue);
            self.noteSubtables(lookup, order);
        }
    }

    fn noteSubtables(self: *Face, lookup: u32, order: u8) void {
        const kind = readU16(self.bytes, lookup) orelse return;
        const count = readU16(self.bytes, lookup + 4) orelse return;
        for (0..count) |number| {
            if (self.subtable_count == max_subtables) return;
            var offset = lookup + (readU16(self.bytes, lookup + 6 + @as(u32, @intCast(number)) * 2) orelse return);
            var real = kind;
            if (kind == 9) {
                // An extension: the real kind, and an offset of its own.
                real = readU16(self.bytes, offset + 2) orelse return;
                offset = add(offset, readU32(self.bytes, offset + 4) orelse return) orelse continue;
            }
            if (real != 2) continue;
            self.subtables[self.subtable_count] = .{ .offset = offset, .lookup = order };
            self.subtable_count += 1;
        }
    }

    fn findLegacyKerning(self: *Face, table: u32) void {
        if ((readU16(self.bytes, table) orelse return) != 0) return;
        const coverage = readU16(self.bytes, table + 8) orelse return;
        if (coverage >> 8 != 0 or coverage & 1 == 0) return;
        self.legacy = table + 18;
        self.legacy_count = readU16(self.bytes, table + 10) orelse 0;
    }

    fn legacyPair(self: *const Face, left: u16, right: u16) i32 {
        const wanted = @as(u32, left) << 16 | right;
        var low: u32 = 0;
        var high = self.legacy_count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const key = readU32(self.bytes, self.legacy + middle * 6) orelse return 0;
            if (key == wanted) return readI16(self.bytes, self.legacy + middle * 6 + 4) orelse 0;
            if (key < wanted) low = middle + 1 else high = middle;
        }
        return 0;
    }
};

/// How far the first of a pair is moved by one subtable, or null when the pair
/// is not its business and the next one is asked.
fn pairValue(bytes: []const u8, at: u32, left: u16, right: u16) ?i32 {
    const format = readU16(bytes, at) orelse return null;
    const covered = coverageIndex(bytes, at + (readU16(bytes, at + 2) orelse return null), left) orelse return null;
    const first_format = readU16(bytes, at + 4) orelse return null;
    const second_format = readU16(bytes, at + 6) orelse return null;
    const first_size: u32 = @as(u32, @popCount(first_format & 0xFF)) * 2;
    const second_size: u32 = @as(u32, @popCount(second_format & 0xFF)) * 2;
    if (format == 1) {
        if (covered >= readU16(bytes, at + 8) orelse return null) return null;
        const pairs = at + (readU16(bytes, at + 10 + covered * 2) orelse return null);
        const stride = 2 + first_size + second_size;
        var low: u32 = 0;
        var high: u32 = readU16(bytes, pairs) orelse return null;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const record = pairs + 2 + middle * stride;
            const second = readU16(bytes, record) orelse return null;
            if (second == right) return advanceOf(bytes, record + 2, first_format);
            if (second < right) low = middle + 1 else high = middle;
        }
        return null;
    }
    if (format != 2) return null;
    const first_class = classOf(bytes, at + (readU16(bytes, at + 8) orelse return null), left);
    const second_class = classOf(bytes, at + (readU16(bytes, at + 10) orelse return null), right);
    const first_count: u32 = readU16(bytes, at + 12) orelse return null;
    const second_count: u32 = readU16(bytes, at + 14) orelse return null;
    if (first_class >= first_count or second_class >= second_count) return null;
    const cell = first_class * second_count + second_class;
    return advanceOf(bytes, add(at + 16, std.math.mul(u32, cell, first_size + second_size) catch return null) orelse return null, first_format);
}

/// The advance in a value record: after the two placements, when it has them.
fn advanceOf(bytes: []const u8, record: u32, format: u16) i32 {
    if (format & 4 == 0) return 0;
    return readI16(bytes, record + @as(u32, @popCount(format & 3)) * 2) orelse 0;
}

fn coverageIndex(bytes: []const u8, at: u32, glyph: u16) ?u32 {
    const format = readU16(bytes, at) orelse return null;
    var low: u32 = 0;
    var high: u32 = readU16(bytes, at + 2) orelse return null;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (format == 1) {
            const here = readU16(bytes, at + 4 + middle * 2) orelse return null;
            if (here == glyph) return middle;
            if (here < glyph) low = middle + 1 else high = middle;
        } else {
            const range = at + 4 + middle * 6;
            const first = readU16(bytes, range) orelse return null;
            const last = readU16(bytes, range + 2) orelse return null;
            if (glyph < first) {
                high = middle;
            } else if (glyph > last) {
                low = middle + 1;
            } else {
                return @as(u32, readU16(bytes, range + 4) orelse return null) + (glyph - first);
            }
        }
    }
    return null;
}

fn classOf(bytes: []const u8, at: u32, glyph: u16) u32 {
    const format = readU16(bytes, at) orelse return 0;
    if (format == 1) {
        const first = readU16(bytes, at + 2) orelse return 0;
        const count = readU16(bytes, at + 4) orelse return 0;
        if (glyph < first or glyph - first >= count) return 0;
        return readU16(bytes, at + 6 + @as(u32, glyph - first) * 2) orelse 0;
    }
    var low: u32 = 0;
    var high: u32 = readU16(bytes, at + 2) orelse return 0;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const range = at + 4 + middle * 6;
        const first = readU16(bytes, range) orelse return 0;
        const last = readU16(bytes, range + 2) orelse return 0;
        if (glyph < first) {
            high = middle;
        } else if (glyph > last) {
            low = middle + 1;
        } else {
            return readU16(bytes, range + 4) orelse 0;
        }
    }
    return 0;
}

// ─── Reading a stranger's bytes ────────────────────────────────────────────

fn findTable(bytes: []const u8, start: u32, tag: *const [4]u8) ?u32 {
    const count = readU16(bytes, add(start, 4) orelse return null) orelse return null;
    for (0..count) |index| {
        const record = add(start, 12 + @as(u32, @intCast(index)) * 16) orelse return null;
        if (record >= bytes.len) return null;
        if (!tagAt(bytes, record, tag)) continue;
        const offset = readU32(bytes, record + 8) orelse return null;
        // Kept this far from the top so the small sums below cannot wrap.
        return if (offset < bytes.len and offset < 1 << 30) offset else null;
    }
    return null;
}

fn tagAt(bytes: []const u8, at: u32, tag: *const [4]u8) bool {
    if (!span.fits(usize, at, 4, bytes.len)) return false;
    return std.mem.eql(u8, bytes[at..][0..4], tag);
}

fn readU16(bytes: []const u8, at: u32) ?u16 {
    if (!span.fits(usize, at, 2, bytes.len)) return null;
    return std.mem.readInt(u16, bytes[at..][0..2], .big);
}

fn readI16(bytes: []const u8, at: u32) ?i16 {
    return @bitCast(readU16(bytes, at) orelse return null);
}

fn readU32(bytes: []const u8, at: u32) ?u32 {
    if (!span.fits(usize, at, 4, bytes.len)) return null;
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

/// A sum of two offsets, or null past what a font may be.
fn add(left: u32, right: u32) ?u32 {
    const sum = @as(u64, left) + right;
    return if (sum < 1 << 31) @intCast(sum) else null;
}

test {
    _ = @import("font_metrics_tests.zig");
}
