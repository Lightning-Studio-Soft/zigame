//! The `subtitles` tool: what the game's sounds say in words
//! (docs/AUDIO.md → "Subtitles").
const std = @import("std");
const api = @import("../ops/api.zig");
const answer_budget = @import("answer_budget.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");

const Args = tool_args.Args;
const CallError = tools.CallError;
const Context = tools.Context;
const Stringify = std.json.Stringify;

/// `subtitles`: look, or change one thing and answer that one.
pub fn subtitles(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.SubtitlesRequest = .{
        .sound = (try args.optionalString("sound")) orelse "",
        .text = try args.optionalString("text"),
        .speaker = try args.optionalString("speaker"),
        .seconds = try number(args, "seconds"),
        .at = try number(args, "at"),
        .remove = (try args.optionalBool("remove")) orelse false,
        .name = try args.optionalString("name"),
        .color = try args.optionalString("color"),
        .place = if (try args.optionalString("place")) |word| std.meta.stringToEnum(api.SubtitlesPlace, word) orelse
            return args.fail("argument \"place\" must be bottom or top", .{}) else null,
    };
    const answer = ctx.ops.subtitles(ctx.arena, request) catch |err| return tool_args.writeOpsError(out, err);
    if (answer.refused.len != 0) return tool_args.writeErrorText(out, answer.refused);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    if (request.sound.len != 0) {
        try writeSound(&json, &answer, request.sound);
    } else if (request.speaker) |id| {
        try writeSpeaker(&json, &answer, id);
    } else {
        const detail = (try args.optionalBool("detail")) orelse false;
        try writeAll(ctx.arena, &json, &document, &answer, detail);
    }
    try json.endObject();
    try tool_args.writeTextResult(out, document.written());
}

/// A number, or null when the argument is not there.
fn number(args: Args, name: []const u8) CallError!?f32 {
    return if (args.get(name) == null) null else try args.optionalF32(name, 0);
}

fn writeSound(json: *Stringify, answer: *const api.Subtitles, asked: []const u8) CallError!void {
    const silent: api.SubtitleSound = .{ .sound = asked, .missing = false, .lines = &.{} };
    const sound = answer.soundOf(asked) orelse &silent;
    try json.objectField("sound");
    try json.write(sound.sound);
    try json.objectField("lines");
    try json.write(sound.lines);
    if (sound.missing) {
        try json.objectField("note");
        try json.write("the project has no such file yet; its words are shown all the same");
    }
}

fn writeSpeaker(json: *Stringify, answer: *const api.Subtitles, id: []const u8) CallError!void {
    for (answer.speakers) |*speaker| {
        if (!std.mem.eql(u8, speaker.speaker, std.mem.trim(u8, id, " \t\r\n"))) continue;
        try json.objectField("speaker");
        return json.write(speaker.*);
    }
    try json.objectField("speakers");
    try json.write(answer.speakers);
}

/// A sound a line, as far as an answer goes; `detail` has every one.
fn writeAll(arena: std.mem.Allocator, json: *Stringify, document: *const std.Io.Writer.Allocating, answer: *const api.Subtitles, detail: bool) CallError!void {
    if (answer.problems.len != 0) {
        try json.objectField("problems");
        try json.write(answer.problems[0..if (detail) answer.problems.len else @min(answer.problems.len, 5)]);
    }
    try json.objectField("place");
    try json.write(@tagName(answer.place));
    if (answer.now.len != 0) {
        try json.objectField("now");
        try json.write(answer.now);
    }
    try json.objectField("speakers");
    try json.write(answer.speakers[0..if (detail) answer.speakers.len else @min(answer.speakers.len, 8)]);
    try json.objectField("sounds");
    if (detail) {
        try json.write(answer.sounds);
    } else {
        try json.beginArray();
        for (answer.sounds) |*sound| {
            if (isFull(document)) break;
            try json.write(try summary(arena, sound));
        }
        try json.endArray();
        try json.objectField("count");
        try json.write(answer.sounds.len);
    }
    try json.objectField("without_words");
    try json.beginArray();
    var written: usize = 0;
    for (answer.without) |path| {
        if (!detail and isFull(document)) break;
        try json.write(path);
        written += 1;
    }
    try json.endArray();
    if (written < answer.without.len) {
        try json.objectField("more_without_words");
        try json.write(answer.without.len - written);
    }
}

fn isFull(document: *const std.Io.Writer.Allocating) bool {
    return document.writer.end >= answer_budget.rows_chars;
}

/// `assets/voice/gate.wav: Mira: The gate is open. (and 2 more lines)`.
fn summary(arena: std.mem.Allocator, sound: *const api.SubtitleSound) CallError![]const u8 {
    var line: std.Io.Writer.Allocating = .init(arena);
    const writer = &line.writer;
    try writer.print("{s}: ", .{sound.sound});
    if (sound.lines.len > 0) {
        const first = &sound.lines[0];
        if (first.speaker.len > 0) try writer.print("{s}: ", .{first.speaker});
        try writer.writeAll(first.text);
    }
    if (sound.lines.len > 1) try writer.print(" (and {d} more line{s})", .{ sound.lines.len - 1, if (sound.lines.len == 2) "" else "s" });
    if (sound.missing) try writer.writeAll(" (no such file yet)");
    return line.written();
}

test {
    _ = @import("subtitle_tools_tests.zig");
}
