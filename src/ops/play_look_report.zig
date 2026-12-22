//! `play_look`'s answer in words and as JSON (docs/TESTING.md → "Play and look in one call"):
//! what the MCP tool, `zigame play-look` and `/play_look` print. A few lines a moment, since
//! the agent re-reads every answer for the rest of its turn; the log (`logs`) and, unless the
//! game was stopped, the trace (`events`) hold what is folded or left out here.
const std = @import("std");
const api = @import("api.zig");

const Writer = std.Io.Writer;

/// Different events a moment's line names.
const shown_events: usize = 8;
/// Different log lines under a moment.
const shown_logs: usize = 3;
/// The longest log line and field value printed whole.
const shown_line: usize = 200;
const shown_value: usize = 400;

/// The most characters a moment left short takes: its number, name, frames and `until`.
const brief_row: usize = 70;

/// The report: how the drive went, then a line for each moment. Within `budget` characters (0: no
/// limit) a moment is told whole; the ones there is no room for keep their frame and how many
/// things happened. The first is always whole: a call for one moment gets what it asked for.
pub fn writeText(out: *Writer, result: *const api.PlayLookResult, budget: usize) Writer.Error!void {
    if (result.rows.len == 0) return out.print("Nothing was played: {s}.\n", .{result.problem});
    if (result.failed) |index| {
        try out.print("Moment {d} of {d} FAILED: {s}. ", .{ index + 1, result.asked, result.problem });
        if (index + 1 < result.asked) try out.writeAll("The ones after it were not played. ");
    } else if (result.problem.len > 0) try out.print("{s}. ", .{result.problem});
    const last = result.rows[result.rows.len - 1].frame;
    try out.print("{d} of {d} moments, frame {d} to {d}; the game is now {s}.\n", .{ result.rows.len, result.asked, result.first_frame, last, @tagName(result.play_state) });
    var written: usize = 0;
    var cut = false;
    var more = false;
    for (result.rows, 1..) |*row, number| {
        var counted: Writer.Discarding = .init(&.{});
        try writeRow(&counted.writer, row, number, true);
        const length: usize = @intCast(counted.fullCount());
        // Room is kept for a short line of every moment still to come.
        const whole = budget == 0 or number == 1 or written + length + (result.rows.len - number) * brief_row <= budget;
        try writeRow(out, row, number, whole);
        written += if (whole) length else brief_row;
        cut = cut or !whole;
        more = more or !whole or row.events.len > shown_events;
    }
    if (more and result.play_state == .stopped) try out.writeAll("(\"end\": \"paused\" keeps the run's trace for the events tool.)\n");
    if (cut) try out.writeAll("(What some moments held is left out: ask for fewer at once.)\n");
}

/// One moment: whole, or its first line with a count of what happened.
fn writeRow(out: *Writer, row: *const api.PlayLookRow, number: usize, whole: bool) Writer.Error!void {
    try out.print("{d}", .{number});
    if (row.name.len > 0) try out.print(" {s}", .{row.name});
    try out.print(": frame {d} (+{d})", .{ row.frame, row.stepped });
    if (row.until_met) |met| {
        if (met) try out.print(", {s} happened", .{row.until}) else try out.print(", {s} did NOT happen", .{row.until});
    }
    if (!whole) {
        if (row.events.len > 0) try out.print("; {d} different events", .{row.events.len});
        if (row.logs.len > 0) try out.print("; {d} different warnings and errors (logs)", .{row.logs.len});
        return out.writeByte('\n');
    }
    for (row.events[0..@min(row.events.len, shown_events)], 0..) |event, index| {
        try out.print("{s}{s}", .{ if (index == 0) "; " else ", ", event.what });
        if (event.count > 1) try out.print(" x{d}", .{event.count});
    }
    if (row.events.len > shown_events) try out.print(", and {d} more", .{row.events.len - shown_events});
    try out.writeByte('\n');
    for (row.reads) |read| {
        const value = cutText(read.value, shown_value);
        try out.print("  {s} = {s}{s}\n", .{ read.what, value, if (value.len < read.value.len) "… (name one field)" else "" });
    }
    if (row.perf) |perf| {
        try out.print("  {d:.2} ms a frame (worst {d:.2})", .{ perf.ms_per_frame, perf.worst_frame_ms });
        if (perf.draw_calls) |calls| try out.print(", {d} draw calls", .{calls});
        if (perf.triangles) |triangles| try out.print(", {d} triangles", .{triangles});
        try out.print(", {d} entities\n", .{perf.entities});
    }
    for (row.logs[0..@min(row.logs.len, shown_logs)]) |line| {
        try out.print("  [{s}] {s}", .{ line.level, cutText(line.text, shown_line) });
        if (line.count > 1) try out.print(" (x{d})", .{line.count});
        try out.writeByte('\n');
    }
    if (row.logs.len > shown_logs) try out.print("  and {d} more warnings and errors (logs)\n", .{row.logs.len - shown_logs});
}

/// `text` cut to `limit` bytes, never inside a character.
fn cutText(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Everything, as one JSON object (`zigame play-look --json`).
pub fn writeJson(json: *std.json.Stringify, result: *const api.PlayLookResult) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.problem.len == 0);
    try json.objectField("asked");
    try json.write(result.asked);
    try json.objectField("failed");
    // Counted from 1, as the report's lines are.
    try json.write(if (result.failed) |index| index + 1 else null);
    try json.objectField("problem");
    try json.write(result.problem);
    try json.objectField("first_frame");
    try json.write(result.first_frame);
    try json.objectField("play_state");
    try json.write(@tagName(result.play_state));
    try json.objectField("sheet");
    try json.write(result.sheet);
    try json.objectField("sheet_columns");
    try json.write(result.sheet_columns);
    try json.objectField("moments");
    try json.beginArray();
    for (result.rows) |*row| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(row.name);
        try json.objectField("frame");
        try json.write(row.frame);
        try json.objectField("stepped");
        try json.write(row.stepped);
        try json.objectField("until");
        try json.write(row.until);
        try json.objectField("until_met");
        try json.write(row.until_met);
        try json.objectField("events");
        try json.write(row.events);
        try json.objectField("logs");
        try json.write(row.logs);
        // `value` is the field's JSON as text, or why there is none.
        try json.objectField("reads");
        try json.write(row.reads);
        try json.objectField("perf");
        try json.write(row.perf);
        try json.objectField("pictures");
        try json.write(row.pictures);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

test {
    _ = @import("play_look_report_tests.zig");
}
