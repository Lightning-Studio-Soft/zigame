//! **Writes `geist_metrics.zig`** out of the design system's font files. Nothing
//! the engine runs: the test that holds the table to the faces
//! (`gpu/font_metrics_render_tests.zig`) writes a new one beside itself when they
//! differ, and that file is copied over the old one.
const std = @import("std");
const font_metrics = @import("font_metrics.zig");

const Face = font_metrics.Face;

/// The faces the engine draws with: words (regular and bold), and steady digits.
pub const Faces = struct { regular: *const Face, bold: *const Face, mono: *const Face };

const per_line = 24;
const last_codepoint: u21 = 0x1FFFF;

/// The whole of `geist_metrics.zig`.
pub fn write(arena: std.mem.Allocator, faces: Faces, writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\//! **The engine's own faces as numbers** (`font_metrics.zig`): Geist and Geist
        \\//! Mono, whose files only the painter has. Generated: do not edit.
        \\//!
        \\//! Written by `geist_metrics_writer.zig` from the design system's font files and
        \\//! held to them by `gpu/font_metrics_render_tests.zig`, which says what to do
        \\//! when a new Geist differs. Widths are thousandths of an em. Characters that
        \\//! are kerned alike share a class: `kerning` is one row per class of the first
        \\//! of a pair and one column per class of the second.
        \\const font_metrics = @import("font_metrics.zig");
        \\
        \\const Table = font_metrics.Table;
        \\const Run = font_metrics.Run;
        \\
        \\
    );
    try writeTable(arena, "regular", faces.regular, writer);
    try writeTable(arena, "bold", faces.bold, writer);
    try writeTable(arena, "mono", faces.mono, writer);
}

fn writeTable(arena: std.mem.Allocator, name: []const u8, face: *const Face, writer: *std.Io.Writer) !void {
    var indexes: std.ArrayList(u16) = .empty;
    var advances: std.ArrayList(i32) = .empty;
    var runs: std.ArrayList(font_metrics.Run) = .empty;
    var codepoint: u21 = 0x20;
    while (codepoint <= last_codepoint) : (codepoint += 1) {
        const glyph = face.glyph(codepoint);
        if (glyph.index == 0) continue;
        const open = if (runs.items.len == 0) null else &runs.items[runs.items.len - 1];
        if (open == null or open.?.first + open.?.count != codepoint) {
            try runs.append(arena, .{ .first = codepoint, .count = 1, .start = @intCast(indexes.items.len) });
        } else open.?.count += 1;
        try indexes.append(arena, glyph.index);
        try advances.append(arena, thousandths(glyph.advance));
    }
    const even = for (advances.items) |advance| {
        if (advance != advances.items[0]) break false;
    } else true;

    // The kerning of every pair, folded into classes.
    const count = indexes.items.len;
    const values = try arena.alloc(i32, count * count);
    var any = false;
    for (indexes.items, 0..) |left, row| {
        for (indexes.items, values[row * count ..][0..count]) |right, *value| {
            value.* = thousandths(face.pair(left, right));
            if (value.* != 0) any = true;
        }
    }

    try writer.print("pub const {s}: Table = .{{\n", .{name});
    try writer.print("    .ascent = {d},\n    .descent = {d},\n    .missing = {d},\n", .{ face.ascent, face.descent, thousandths(face.glyph(last_codepoint).advance) });
    try writer.writeAll("    .runs = &[_]Run{\n");
    for (runs.items) |run| try writer.print("        .{{ .first = 0x{X}, .count = {d}, .start = {d} }},\n", .{ run.first, run.count, run.start });
    try writer.writeAll("    },\n");
    try writeNumbers(writer, "advances", "u16", if (even) advances.items[0..1] else advances.items);
    if (!any) return writer.writeAll("};\n\n");

    const left = try classesOf(arena, values, count, .rows);
    const right = try classesOf(arena, values, count, .columns);
    try writeNumbers(writer, "left_class", "u8", left.class_of);
    try writeNumbers(writer, "right_class", "u8", right.class_of);
    const cells = try arena.alloc(i32, left.members.len * right.members.len);
    for (left.members, 0..) |row, class| {
        for (right.members, cells[class * right.members.len ..][0..right.members.len]) |column, *cell| {
            cell.* = values[row * count + column];
        }
    }
    try writer.print("    .right_classes = {d},\n", .{right.members.len});
    try writeNumbers(writer, "kerning", "i16", cells);
    try writer.writeAll("};\n\n");
}

const Classes = struct {
    /// Each character's class.
    class_of: []const i32,
    /// One character of each class.
    members: []const usize,
};

fn classesOf(arena: std.mem.Allocator, values: []const i32, count: usize, side: enum { rows, columns }) !Classes {
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    const class_of = try arena.alloc(i32, count);
    var members: std.ArrayList(usize) = .empty;
    for (class_of, 0..) |*class, member| {
        const line = try arena.alloc(i32, count);
        for (line, 0..) |*value, other| {
            value.* = if (side == .rows) values[member * count + other] else values[other * count + member];
        }
        const entry = try seen.getOrPut(arena, std.mem.sliceAsBytes(line));
        if (!entry.found_existing) try members.append(arena, member);
        class.* = @intCast(entry.index);
    }
    return .{ .class_of = class_of, .members = members.items };
}

fn writeNumbers(writer: *std.Io.Writer, name: []const u8, kind: []const u8, numbers: []const i32) !void {
    try writer.print("    .{s} = &[_]{s}{{", .{ name, kind });
    for (numbers, 0..) |number, index| {
        try writer.writeAll(if (index % per_line == 0) "\n        " else " ");
        try writer.print("{d},", .{number});
    }
    try writer.writeAll("\n    },\n");
}

fn thousandths(ems: f32) i32 {
    return @intFromFloat(@round(ems * 1000));
}
