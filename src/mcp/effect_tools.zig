//! The MCP handlers for effect files (docs/EFFECTS.md): `effects`,
//! `make_effect`, `effect_strip` and `bake_effect`. Each is one `ops` call; a
//! refusal is an error result that says why.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");

const Stringify = std.json.Stringify;
const Writer = std.Io.Writer;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeOpsError = tool_args.writeOpsError;
const writeErrorText = tool_args.writeErrorText;
const writeTextResult = tool_args.writeTextResult;

/// `effects`: one line each, as many as an answer holds, or one and its file.
pub fn effects(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = (try args.optionalString("name")) orelse "";
    const report = ctx.ops.effects(ctx.arena, .{ .name = name, .check = name.len > 0 }) catch |err| return writeOpsError(out, err);
    defer report.deinit();
    if (report.refused.len > 0) return writeErrorText(out, report.refused);
    const filter = (try args.optionalString("filter")) orelse "";
    const offset = try args.optionalU32("offset", 0);
    var text: Writer.Allocating = .init(ctx.arena);
    listText(&text, &report, filter, offset) catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

fn listText(text: *Writer.Allocating, report: *const api.EffectsReport, filter: []const u8, offset: usize) Writer.Error!void {
    const writer = &text.writer;
    if (report.text.len > 0 or report.findings.len > 0) {
        for (report.rows) |*row| try rowText(writer, row, true);
        // One that will not read has said so in its row.
        if (report.text.len > 0) for (report.findings) |*finding| {
            try writer.print("{s}: {s}\n", .{ if (finding.severity == .err) "Wrong" else "To look at", finding.message });
        };
        return writer.writeAll(report.text);
    }
    var matched: usize = 0;
    var shown: usize = 0;
    for (report.rows) |*row| {
        if (!answer_budget.matches(row.name, filter) and !answer_budget.matches(row.about, filter)) continue;
        matched += 1;
        if (matched <= offset or offset + shown + 1 != matched or text.written().len >= answer_budget.rows_chars) continue;
        try rowText(writer, row, false);
        shown += 1;
    }
    if (matched == 0) return writer.print("No effect has `{s}` in its name or in what it is.\n", .{answer_budget.cut(filter, 80)});
    const next = @min(offset, matched) + shown;
    if (next < matched) try writer.print("{d} of {d}, the project's own first, then the ready ones; offset={d} answers the next, filter=<a word> those that have it.\n", .{ shown, matched, next });
    try writer.writeAll("name=<one of them> answers its settings and its file; make_effect makes another.\n");
}

/// One effect as a line; `full` with its settings and what it costs.
fn rowText(writer: *Writer, row: *const api.EffectRow, full: bool) Writer.Error!void {
    if (row.problem.len > 0) return writer.print("{s} ({s}) cannot be played: {s}\n", .{ row.name, row.file, row.problem });
    try writer.print("{s}{s}", .{ row.name, if (row.file.len > 0) " (own file)" else "" });
    if (!full) {
        // The list is for choosing: the first words say what it is.
        const end = std.mem.findAny(u8, row.about, ".:;") orelse row.about.len;
        return writer.print(": {s}\n", .{row.about[0..end]});
    }
    try writer.print(": {s}\n{s} {d} s, at most {d} particles; settings {s}\n", .{ row.about, if (row.loops) "goes on, one turn is" else "is seen for", row.seconds, row.particles, if (row.settings.len > 0) row.settings else "size, speed" });
}

/// `make_effect`: a new file, and the strip of it.
pub fn makeEffect(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const made = ctx.ops.makeEffect(ctx.arena, .{
        .name = (try args.optionalString("name")) orelse "",
        .words = (try args.optionalString("words")) orelse "",
        .like = (try args.optionalString("like")) orelse "",
        .settings = (try args.optionalString("settings")) orelse "",
        .json = (try args.optionalString("json")) orelse "",
        .replace = (try args.optionalBool("replace")) orelse false,
        .strip = (try args.optionalBool("strip")) orelse true,
    }) catch |err| return writeOpsError(out, err);
    defer made.deinit();
    if (made.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "Nothing was made: {s}", .{made.refused}));
    var text: Writer.Allocating = .init(ctx.arena);
    madeText(&text.writer, &made) catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

/// What was made, in lines a person and an agent both read.
pub fn madeText(writer: *Writer, made: *const api.MadeEffect) Writer.Error!void {
    try writer.print("{s} {s}", .{ if (made.replaced) "Wrote over" else "Made", made.path });
    if (made.like.len > 0) try writer.print(", from `{s}`", .{made.like});
    for (made.changes, 0..) |change, index| try writer.print("{s}{s}", .{ if (index == 0) ": " else ", ", change });
    try writer.writeAll(".\n");
    if (made.instead_of_ready) try writer.print("Wherever this project plays `{s}` it plays this file now, not the ready one. Another name keeps both.\n", .{made.name});
    if (made.unused.len > 0) try writer.print("Not used: {s}. Where and when it plays is for the game to say; anything else is still to do in the file.\n", .{made.unused});
    if (made.strip.len > 0) try writer.print("Look at {s}.\n", .{made.strip});
    for (made.notes) |note| try writer.print("- {s}\n", .{note});
}

/// `effect_strip`: the pictures' path and what stands out in them.
pub fn effectStrip(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const strip = ctx.ops.effectStrip(ctx.arena, .{
        .name = try args.requiredString("name"),
        .settings = (try args.optionalString("settings")) orelse "",
        .frames = try args.optionalU32("frames", 8),
        .seconds = try args.optionalF32("seconds", 0),
        .width = try args.optionalU32("width", 400),
        .height = try args.optionalU32("height", 300),
        .light = (try args.optionalString("light")) orelse "auto",
        .motion = (try args.optionalString("motion")) orelse "auto",
        .lift = if (args.get("lift") == null) null else try args.optionalF32("lift", 0),
        .seed = try args.optionalU32("seed", 1),
        .simple = (try args.optionalBool("simple")) orelse false,
    }) catch |err| return writeOpsError(out, err);
    defer strip.deinit();
    if (strip.refused.len > 0) return writeErrorText(out, strip.refused);
    var text: Writer.Allocating = .init(ctx.arena);
    stripText(&text.writer, &strip) catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

pub fn stripText(writer: *Writer, strip: *const api.EffectStrip) Writer.Error!void {
    try writer.print("{s} ({d}x{d}): {d} pictures", .{ strip.path, strip.width, strip.height, strip.frames.len });
    if (strip.frames.len > 0) try writer.print(" from {d:.2} s to {d:.2} s", .{ strip.frames[0].seconds, strip.frames[strip.frames.len - 1].seconds });
    try writer.writeAll(".\n");
    if (strip.notes.len == 0) try writer.writeAll("Nothing stands out in the numbers; the look is yours to judge.\n");
    for (strip.notes) |note| try writer.print("- {s}\n", .{note});
}

/// `bake_effect`: the sheet's path and the emitter that plays it.
pub fn bakeEffect(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const baked = ctx.ops.bakeEffect(ctx.arena, .{
        .name = try args.requiredString("name"),
        .fluid = (try args.optionalString("fluid")) orelse "",
        .columns = try args.optionalU32("columns", 8),
        .rows = try args.optionalU32("rows", 8),
        .side = try args.optionalU32("side", 128),
        .from = try args.optionalF32("from", 0),
        .seconds = try args.optionalF32("seconds", 0),
        .out = (try args.optionalString("out")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer baked.deinit();
    if (baked.refused.len > 0) return writeErrorText(out, baked.refused);
    var text: Writer.Allocating = .init(ctx.arena);
    bakedText(&text.writer, &baked) catch return error.OutOfMemory;
    try writeTextResult(out, text.written());
}

pub fn bakedText(writer: *Writer, baked: *const api.BakedEffect) Writer.Error!void {
    try writer.print("Baked {s} ({d} KB). The emitter that plays it:\n{s}\n", .{ baked.path, baked.bytes / 1024, baked.emitter });
    for (baked.notes) |note| try writer.print("- {s}\n", .{note});
}
