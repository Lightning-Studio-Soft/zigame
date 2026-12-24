//! **Words as lines** (docs/UI.md -> "Text"): where a paragraph breaks, how wide
//! each line is, and which character is under a point.
//!
//! The painter's own rule, from the same numbers (`font_metrics.zig`): break at
//! the last space that fits, else between two characters of a word too long for
//! any line; the spaces at a break belong to neither line; `\n` always breaks.
const std = @import("std");
const bidi = @import("bidi.zig");
const font_metrics = @import("font_metrics.zig");

const Metrics = font_metrics.Metrics;

/// The most lines one text breaks into: as many as a field of new lines has.
pub const max_lines: usize = 16 * 1024 + 1;

/// One line, as a stretch of the text it came from.
pub const Line = struct {
    start: u32,
    /// One past its last character that is drawn.
    end: u32,
    /// Where the line after it begins: past the spaces at the break, or its `\n`.
    next: u32 = 0,
    width: f32 = 0,

    pub fn of(self: Line, text: []const u8) []const u8 {
        return text[self.start..self.end];
    }
};

/// Break `text` for a box `room` pixels wide (infinity keeps every line whole)
/// and append its lines to `out`. A text with nothing in it is no line.
pub fn wrap(
    allocator: std.mem.Allocator,
    metrics: Metrics,
    text: []const u8,
    size: f32,
    room: f32,
    out: *std.ArrayList(Line),
) error{OutOfMemory}!void {
    return wrapAs(allocator, metrics, text, size, room, bidi.isNeeded(text), out);
}

/// `wrap` where it is known whether letters join (`ui/bidi.zig`), and then are as wide as
/// their joined forms.
pub fn wrapAs(
    allocator: std.mem.Allocator,
    metrics: Metrics,
    text: []const u8,
    size: f32,
    room: f32,
    joins: bool,
    out: *std.ArrayList(Line),
) error{OutOfMemory}!void {
    const first = out.items.len;
    var start: usize = 0;
    while (start < text.len and out.items.len - first < max_lines) {
        var pen = font_metrics.Pen{ .metrics = metrics, .size = size };
        var end = start;
        var space: ?usize = null;
        while (end < text.len and text[end] != '\n') {
            const before = pen;
            const length = if (joins) bidi.step(&pen, text, end) else pen.step(text[end..]);
            if (end > start and pen.x > room) {
                if (space) |at| {
                    if (at > start) end = at;
                }
                pen = before;
                break;
            }
            if (text[end] == ' ' or text[end] == '\t') space = end;
            end += length;
        }
        const kept = std.mem.trimEnd(u8, text[start..end], " \t\r");
        const line = try out.addOne(allocator);
        line.* = .{
            .start = @intCast(start),
            .end = @intCast(start + kept.len),
            .width = if (joins) bidi.width(metrics, text, start, start + kept.len, size) else metrics.width(kept, size),
        };
        start = end;
        if (start < text.len and text[start] == '\n') {
            start += 1;
        } else {
            while (start < text.len and (text[start] == ' ' or text[start] == '\t')) start += 1;
        }
        line.next = @intCast(start);
    }
}

/// How tall `text` is in a box `room` wide.
pub fn height(allocator: std.mem.Allocator, metrics: Metrics, text: []const u8, size: f32, room: f32) error{OutOfMemory}!f32 {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);
    try wrap(allocator, metrics, text, size, room, &lines);
    return metrics.lineHeight(size) * @as(f32, @floatFromInt(@max(lines.items.len, 1)));
}

test {
    _ = @import("text_lines_tests.zig");
}
