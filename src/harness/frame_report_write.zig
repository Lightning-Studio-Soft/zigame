//! The frame report as text and as JSON (`frame_report.zig`). Both start with
//! the words: the verdict, the culprit, the next step. The tables come after.
const std = @import("std");
const report = @import("frame_report.zig");
const words = @import("frame_report_words.zig");

const Writer = std.Io.Writer;

/// Spaces between a name and its note.
const gap = 2;
/// The widest a name column grows; a longer name pushes its own note along.
const widest_name = 44;
/// Hitches the text tells of: the game's own, and those it had no part in.
const most_hitches = 10;
const most_held_up = 3;
/// And the JSON without its tables: their frames, to be opened one by one.
const hitches_named = 5;

/// What `zigame perf` prints.
pub fn writeText(writer: *Writer, found: *const report.Report) Writer.Error!void {
    try writer.print("{s}\n", .{found.verdict});
    if (found.culprit()) |first| try writer.print("{s}\n", .{first.what});
    try writer.print("{s}{s}\n", .{ if (found.slow()) "Next: " else "", found.next() });

    if (found.findings.len > 1) {
        try writer.writeAll("\nAfter that:\n");
        for (found.findings[1..]) |*finding| try writer.print("  {s}\n", .{finding.what});
    }
    try writeHitches(writer, &found.hitches);

    if (found.stretch) |stretch| {
        const slowest = if (stretch.last - stretch.first + 1 < stretch.of) ", the slowest second" else "";
        try writer.print("\nMeasured over frames {d} to {d} of {d}{s}.\n", .{ stretch.first, stretch.last, stretch.of, slowest });
        if (found.others_ms != 0) try writer.print("Other programs had the processor for {f} ms of each frame meanwhile. None of these times has that in it.\n", .{words.ms(found.others_ms)});
    }

    // An opened frame is one, and every number is its own.
    const each = if (found.frames == 1) "" else " a frame";
    try writer.print("\nCPU {f} ms{s}", .{ words.ms(found.cpu_ms), each });
    if (found.frames > 1) try writer.print(" (mean of {f} frames, the slowest {f} ms)", .{ words.count(found.frames), words.ms(found.worst_ms) });
    try writer.writeByte('\n');
    try writeRows(writer, found.systems, 1);

    const gpu_ms = found.gpu_ms orelse {
        try writer.writeAll("\nGPU not timed\n");
        return writeRows(writer, found.passes, 1);
    };
    try writer.print("\nGPU {f} ms{s}", .{ words.ms(gpu_ms), each });
    if (found.width != 0) try writer.print(" ({d} x {d}", .{ found.width, found.height });
    if (found.scene) |scene| try writer.print(", the scene at {d} x {d}", .{ scene[0], scene[1] });
    if (found.width != 0) try writer.writeByte(')');
    try writer.writeByte('\n');
    try writeRows(writer, found.passes, 1);
    if (found.memory_bytes != 0) {
        try writer.print("\nMemory {f}", .{words.megabytes(found.memory_bytes)});
        if (found.memory_budget_bytes) |budget| try writer.print(" of the {f} the project allows", .{words.megabytes(budget)});
        // Not all that the game holds: `memory_report.zig` counts the rest.
        try writer.writeAll(" for textures, models, sounds, scripts and entities; `--memory` counts the rest too\n");
    }
}

/// The frames that stood out: the game's own, then those it had no part in.
fn writeHitches(writer: *Writer, hitches: *const report.Hitches) Writer.Error!void {
    const own = hitches.own();
    const last = if (own != 0 and hitches.list[own - 1].at_start) " and the first after Play last" else "";
    if (own != 0) try writer.print("\nFrames much longer than the ones before them, the worst first{s}:\n", .{last});
    try writeHitchRows(writer, hitches.list[0..own], most_hitches);
    if (own != hitches.list.len) try writer.writeAll("\nHeld up by what else this computer did:\n");
    try writeHitchRows(writer, hitches.list[own..], most_held_up);
}

/// `  84.2  frame 5210   scenes/level2.json was loaded`, for `most` of them.
fn writeHitchRows(writer: *Writer, hitches: []const report.Hitch, comptime most: usize) Writer.Error!void {
    var rows: [most]report.Row = undefined;
    var names: [most][32]u8 = undefined;
    const told = @min(hitches.len, most);
    for (rows[0..told], names[0..told], hitches[0..told]) |*row, *name, *hitch| row.* = .{
        .name = std.fmt.bufPrint(name, "frame {d}", .{hitch.frame}) catch "",
        .ms = hitch.ms,
        .note = hitch.cause,
    };
    try writeRows(writer, rows[0..told], 1);
    if (hitches.len > told) try writer.print("  and {f} more\n", .{words.count(hitches.len - told)});
}

/// `  19.8  scripts/slow.lua   Tower, line 12`, the rows under it further in.
fn writeRows(writer: *Writer, rows: []const report.Row, depth: usize) Writer.Error!void {
    var widest: usize = 0;
    for (rows) |*row| widest = @max(widest, @min(row.name.len, widest_name));
    for (rows) |*row| {
        try writer.splatByteAll(' ', depth * 2);
        if (row.ms) |cost| {
            var digits: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&digits, "{s}{f}", .{ if (row.how == .share) "~" else "", words.ms(cost) }) catch "";
            try writer.splatByteAll(' ', 6 -| text.len);
            try writer.writeAll(text);
        } else try writer.splatByteAll(' ', 6);
        try writer.print("  {s}", .{row.name});
        if (row.note.len != 0) {
            try writer.splatByteAll(' ', (widest -| row.name.len) + gap);
            try writer.writeAll(row.note);
        }
        try writer.writeByte('\n');
        try writeRows(writer, row.rows, depth + 3);
    }
}

pub const JsonOptions = struct {
    /// Findings told, the dearest first.
    findings: usize = report.max_findings,
    /// And both tables: every system and every pass, with what is under it.
    tables: bool = false,
    /// With them, of how many frames that stood out it is told what happened.
    hitches: usize = 20,
};

/// The report's fields inside an object the caller began: `why` and `next`
/// come first, so the first thing read is the answer.
pub fn writeJson(out: *std.json.Stringify, arena: std.mem.Allocator, found: *const report.Report, options: JsonOptions) error{ OutOfMemory, WriteFailed }!void {
    try out.objectField("why");
    try out.write(try found.why(arena));
    try out.objectField("next");
    try out.write(found.next());
    try out.objectField("over_budget");
    try out.write(found.over or found.over_memory);
    try out.objectField("budget_ms");
    try out.write(found.budget_ms);
    try number(out, "frame_ms", found.frame_ms);
    try number(out, "cpu_ms", found.cpu_ms);
    if (found.gpu_ms) |gpu_ms| try number(out, "gpu_ms", gpu_ms);
    if (found.others_ms != 0) try number(out, "other_programs_ms", found.others_ms);
    if (found.stretch) |stretch| {
        try out.objectField("measured_frames");
        try out.write([2]u64{ stretch.first, stretch.last });
        try out.objectField("run_frames");
        try out.write(stretch.of);
    }

    try out.objectField("findings");
    try out.beginArray();
    for (found.findings[0..@min(found.findings.len, options.findings)]) |*finding| {
        try out.beginObject();
        try out.objectField("kind");
        try out.write(@tagName(finding.kind));
        try out.objectField("side");
        try out.write(@tagName(finding.side));
        if (finding.side == .memory) {
            try out.objectField("bytes");
            try out.write(finding.bytes);
        } else {
            try number(out, "ms", finding.ms);
            if (finding.how == .share) {
                try out.objectField("estimated");
                try out.write(true);
            }
        }
        if (finding.entity) |entity| {
            try out.objectField("entity");
            try out.write(entity);
        }
        try out.objectField("name");
        try out.write(finding.name);
        try out.objectField("what");
        try out.write(finding.what);
        try out.objectField("next");
        try out.write(finding.next);
        try out.endObject();
    }
    try out.endArray();
    if (found.hitches.list.len != 0) try writeHitchesJson(out, &found.hitches, if (options.tables) options.hitches else null);
    if (!options.tables) return;

    try out.objectField("tables");
    try out.beginObject();
    try number(out, "slowest_frame_ms", found.worst_ms);
    try out.objectField("frames");
    try out.write(found.frames);
    if (found.width != 0) {
        try out.objectField("picture");
        try out.write([2]u32{ found.width, found.height });
    }
    if (found.scene) |scene| {
        try out.objectField("scene");
        try out.write(scene);
    }
    if (found.memory_bytes != 0) {
        try out.objectField("memory_bytes");
        try out.write(found.memory_bytes);
    }
    if (found.memory_budget_bytes) |budget| {
        try out.objectField("memory_budget_bytes");
        try out.write(budget);
    }
    try out.objectField("cpu");
    try writeRowsJson(out, found.systems);
    try out.objectField("gpu");
    try writeRowsJson(out, found.passes);
    try out.endObject();
}

/// `told`: of how many it says what happened. Null: the worst by their numbers.
fn writeHitchesJson(out: *std.json.Stringify, hitches: *const report.Hitches, told: ?usize) error{WriteFailed}!void {
    try out.objectField("hitches");
    try out.beginObject();
    try out.objectField("count");
    try out.write(hitches.list.len);
    if (hitches.more) {
        try out.objectField("more");
        try out.write(true);
    }
    const held_up = hitches.list.len - hitches.own();
    if (held_up != 0) {
        try out.objectField("held_up");
        try out.write(held_up);
    }
    if (hitches.of_run == null) try number(out, "in_seconds", hitches.seconds);
    if (told == null) {
        try out.objectField("worst_frames");
        try out.beginArray();
        for (hitches.list[0..@min(hitches.list.len, hitches_named)]) |*hitch| try out.write(hitch.frame);
        try out.endArray();
        return out.endObject();
    }
    try out.objectField("worst");
    try out.beginArray();
    for (hitches.list[0..@min(hitches.list.len, told.?)]) |*hitch| {
        try out.beginObject();
        try out.objectField("frame");
        try out.write(hitch.frame);
        if (hitch.seconds_ago) |seconds| try number(out, "seconds_ago", seconds);
        try number(out, "ms", hitch.ms);
        try number(out, "usual_ms", hitch.usual_ms);
        try out.objectField("side");
        try out.write(@tagName(hitch.side));
        if (!hitch.ours or hitch.unsure) {
            try out.objectField(if (hitch.ours) "maybe_held_up" else "held_up");
            try out.write(true);
        }
        try out.objectField("what");
        try out.write(hitch.cause);
        try out.objectField("next");
        try out.write(hitch.next);
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
}

fn writeRowsJson(out: *std.json.Stringify, rows: []const report.Row) error{WriteFailed}!void {
    try out.beginArray();
    for (rows) |*row| {
        try out.beginObject();
        try out.objectField("name");
        try out.write(row.name);
        if (row.ms) |cost| try number(out, "ms", cost);
        if (row.how == .share) {
            try out.objectField("estimated");
            try out.write(true);
        }
        if (row.note.len != 0) {
            try out.objectField("note");
            try out.write(row.note);
        }
        if (row.rows.len != 0) {
            try out.objectField("rows");
            try writeRowsJson(out, row.rows);
        }
        try out.endObject();
    }
    try out.endArray();
}

/// A time to the hundredth: the digits past it are noise.
fn number(out: *std.json.Stringify, name: []const u8, value: f64) error{WriteFailed}!void {
    try out.objectField(name);
    try out.print("{d}", .{@round(value * 100) / 100});
}
