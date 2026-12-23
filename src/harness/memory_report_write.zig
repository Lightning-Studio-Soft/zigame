//! The memory report as text and as JSON (`memory_report.zig`). Both start
//! with the words: the verdict, the culprit, the next step. The tables come
//! after.
const std = @import("std");
const report = @import("memory_report.zig");
const words = @import("memory_report_words.zig");

const Writer = std.Io.Writer;

/// Rows of each table the text tells of.
const most_rows = 16;
/// The widest a name column grows; a longer name pushes its own note along.
const widest_name = 44;

/// What `zigame perf --memory` prints.
pub fn writeText(writer: *Writer, found: *const report.Report) Writer.Error!void {
    try writer.print("{s}\n", .{found.verdict});
    if (found.culprit()) |first| try writer.print("{s}\n", .{first.what});
    try writer.print("{s}{s}\n", .{ if (found.culprit() == null) "" else "Next: ", found.next() });
    if (found.kinds.len == 0) return;

    if (found.findings.len > 1) {
        try writer.writeAll("\nAfter that:\n");
        for (found.findings[1..]) |*finding| try writer.print("  {s}\n", .{finding.what});
    }

    const compared = found.seconds > 0;
    try writer.print("\n{s: >14}{s: >15}", .{ "GPU", "RAM" });
    if (compared) {
        var buffer: [32]u8 = undefined;
        try writer.print("{s: >15}", .{std.fmt.bufPrint(&buffer, "grew in {d:.0} s", .{found.seconds}) catch "grew"});
    }
    try writer.writeByte('\n');
    for (found.kinds) |*row| try writeKind(writer, row, compared);

    if (compared) {
        try writer.writeAll(if (found.grew.len == 0) "\nNothing grew.\n" else "\nWhat grew:\n");
        try writeRows(writer, found.grew, .grown);
    }
    if (found.files.len != 0) try writer.writeAll("\nBy file:\n");
    try writeRows(writer, found.files, .held);
    if (found.others.len != 0) try writer.writeAll("\nWhat no file is behind:\n");
    try writeRows(writer, found.others, .held);
}

fn writeKind(writer: *Writer, row: *const report.Row, compared: bool) Writer.Error!void {
    try cell(writer, row.room.card, 14);
    try cell(writer, row.ram(), 15);
    if (compared) try change(writer, row.grew, 15);
    try writer.print("  {s}\n", .{row.name});
}

/// Bytes at the right of a column; nothing is a dash, and what was not counted
/// a question mark.
fn cell(writer: *Writer, bytes: ?u64, width: usize) Writer.Error!void {
    var buffer: [32]u8 = undefined;
    const text = if (bytes == null) "?" else if (bytes.? == 0) "-" else std.fmt.bufPrint(&buffer, "{f}", .{words.size(bytes.?)}) catch "";
    try writer.splatByteAll(' ', width -| text.len);
    try writer.writeAll(text);
}

fn change(writer: *Writer, grew: i64, width: usize) Writer.Error!void {
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{f}", .{words.change(grew)}) catch "";
    try writer.splatByteAll(' ', width -| text.len);
    try writer.writeAll(text);
}

/// `     341 MB  assets/noise.png   8192 x 8192 pixels, not compressed`.
fn writeRows(writer: *Writer, rows: []const report.Row, what: enum { held, grown }) Writer.Error!void {
    const told = rows[0..@min(rows.len, most_rows)];
    var widest: usize = 0;
    for (told) |*row| widest = @max(widest, @min(row.name.len, widest_name));
    for (told) |*row| {
        switch (what) {
            .held => try cell(writer, row.total(), 14),
            .grown => try change(writer, row.grew, 14),
        }
        try writer.print("  {s}", .{row.name});
        if (row.note.len != 0) {
            try writer.splatByteAll(' ', (widest -| row.name.len) + 2);
            try writer.writeAll(row.note);
        }
        try writer.writeByte('\n');
    }
    if (rows.len == told.len) return;
    var rest: u64 = 0;
    for (rows[told.len..]) |*row| rest +|= switch (what) {
        .held => row.room.total(),
        .grown => @intCast(@max(0, row.grew)),
    };
    try writer.print("  and {d} more, {f} together\n", .{ rows.len - told.len, words.size(rest) });
}

pub const JsonOptions = struct {
    /// Rows of each table. The whole of each when nobody says.
    rows: usize = std.math.maxInt(usize),
    /// Findings after the first, whose words are already in `why`.
    findings: usize = report.max_findings,
};

/// The report's fields inside an object the caller began: `why` and `next`
/// come first, so the first thing read is the answer.
pub fn writeJson(out: *std.json.Stringify, arena: std.mem.Allocator, found: *const report.Report, options: JsonOptions) error{ OutOfMemory, WriteFailed }!void {
    try out.objectField("why");
    try out.write(try found.why(arena));
    try out.objectField("next");
    try out.write(found.next());
    try out.objectField("over_budget");
    try out.write(found.over);
    try out.objectField("grew_at_every_look");
    try out.write(found.grows);
    if (found.no_card) {
        try out.objectField("graphics_card_not_asked");
        try out.write(true);
    }
    try out.objectField("bytes");
    try out.beginObject();
    try room(out, found.room);
    try out.objectField("counted_by_budget");
    try out.write(found.counted_bytes);
    if (found.budget_bytes) |budget| {
        try out.objectField("budget");
        try out.write(budget);
    }
    try out.endObject();
    if (found.seconds > 0) {
        try out.objectField("compared_over_seconds");
        try out.print("{d}", .{@round(found.seconds * 10) / 10});
    }
    const listed = found.findings[@min(1, found.findings.len)..@min(found.findings.len, options.findings +| 1)];
    if (listed.len != 0) {
        try out.objectField("then");
        try out.beginArray();
        for (listed) |*finding| {
            try out.beginObject();
            try out.objectField("what");
            try out.write(finding.what);
            try out.objectField("next");
            try out.write(finding.next);
            if (finding.entity) |entity| {
                try out.objectField("entity");
                try out.write(entity);
            }
            try out.endObject();
        }
        try out.endArray();
    }
    try table(out, "kinds", found.kinds, found.kinds.len);
    try table(out, "grew", found.grew, options.rows);
    try table(out, "files", found.files, options.rows);
    try table(out, "others", found.others, options.rows);
}

fn room(out: *std.json.Stringify, held: report.Room) error{WriteFailed}!void {
    try out.objectField("gpu");
    try out.write(held.card);
    try out.objectField("ram");
    try out.write(held.beside);
}

/// Rows as arrays under one header would be shorter; an agent reads fields.
fn table(out: *std.json.Stringify, name: []const u8, rows: []const report.Row, most: usize) error{WriteFailed}!void {
    if (rows.len == 0) return;
    try out.objectField(name);
    try out.beginArray();
    for (rows[0..@min(rows.len, most)]) |*row| {
        try out.beginObject();
        try out.objectField("name");
        try out.write(row.name);
        if (row.room.card != 0) {
            try out.objectField("gpu");
            try out.write(row.room.card);
        }
        if (row.room.beside != 0) {
            try out.objectField("ram");
            try out.write(row.room.beside);
        }
        if (!row.counted) {
            try out.objectField("counted");
            try out.write(false);
        }
        if (@abs(row.grew) >= report.smallest_growth) {
            try out.objectField("grew");
            try out.write(row.grew);
        }
        if (row.note.len != 0) {
            try out.objectField("note");
            try out.write(row.note);
        }
        try out.endObject();
    }
    try out.endArray();
    if (rows.len > most) {
        var buffer: [32]u8 = undefined;
        try out.objectField(std.fmt.bufPrint(&buffer, "more_{s}", .{name}) catch return);
        try out.write(rows.len - most);
    }
}
