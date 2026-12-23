//! `zigame subtitles`: the words of the game's sounds from the command line
//! (docs/AUDIO.md → "Subtitles").
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const ops_mod = @import("../ops/ops.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;

/// `zigame subtitles`.
pub fn runSubtitles(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try command_session.openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    return run(init.arena.allocator(), session, invocation, out);
}

/// `runSubtitles` on a session that is open.
pub fn run(arena: std.mem.Allocator, session: *ops_mod.Session, invocation: Invocation, out: *Writer) !u8 {
    var request: api.SubtitlesRequest = .{};
    const action = invocation.subtitles_action.?;
    if (!try read(action, invocation.rest(), &request, out)) return exit_usage;
    const answer = session.ops().subtitles(arena, request) catch |err| return command_session.describeOpsError(err, out);
    if (invocation.json) {
        try writeJson(out, &answer);
        return if (answer.refused.len == 0) exit_ok else exit_failure;
    }
    if (answer.refused.len != 0) {
        try out.print("zigame: {s}\n", .{answer.refused});
        return exit_failure;
    }
    switch (action) {
        .ls => try writeText(out, &answer),
        .set => if (answer.soundOf(request.sound)) |sound| try writeSound(out, sound),
        .rm => try out.print("{s} removed\n", .{if (request.sound.len != 0) request.sound else request.speaker orelse ""}),
        .speaker => for (answer.speakers) |*speaker| if (std.mem.eql(u8, speaker.speaker, request.speaker.?)) try writeSpeaker(out, speaker),
        .place => try out.print("at the {s} of the window\n", .{@tagName(answer.place)}),
    }
    if (action != .ls) try out.writeAll("kept in subtitles.json\n");
    return exit_ok;
}

/// The words after the action, or false when they are not what it takes.
fn read(action: args_mod.SubtitlesAction, words: []const []const u8, request: *api.SubtitlesRequest, out: *Writer) Writer.Error!bool {
    var plain: [2][]const u8 = undefined;
    var count: usize = 0;
    for (words, 0..) |word, index| {
        // What a sound says may have a `=` of its own.
        const is_text = action == .set and index == 1;
        const cut = if (is_text) null else std.mem.indexOfScalar(u8, word, '=');
        const name = if (cut) |at| word[0..at] else "";
        const value = if (cut) |at| word[at + 1 ..] else word;
        if (action != .speaker and std.mem.eql(u8, name, "speaker")) {
            request.speaker = value;
        } else if (action != .speaker and (std.mem.eql(u8, name, "at") or std.mem.eql(u8, name, "seconds"))) {
            const number = std.fmt.parseFloat(f32, value) catch {
                try out.print("zigame: {s}= is a number of seconds, not \"{s}\"\n", .{ name, value });
                return false;
            };
            if (name.len == 2) request.at = number else request.seconds = number;
        } else if (action == .speaker and std.mem.eql(u8, name, "name")) {
            request.name = value;
        } else if (count < plain.len) {
            plain[count] = word;
            count += 1;
        } else {
            try out.print("zigame: \"{s}\" is one word too many\n", .{word});
            return false;
        }
    }
    const said = plain[0..count];
    const fits = switch (action) {
        .ls => said.len == 0,
        .set => said.len == 2,
        .rm => said.len == 1 or (said.len == 0 and request.speaker != null and request.at == null),
        .speaker => said.len == 1 or said.len == 2,
        .place => said.len == 1 and std.meta.stringToEnum(api.SubtitlesPlace, said[0]) != null,
    };
    if (!fits) {
        try out.writeAll(switch (action) {
            .ls => "zigame: subtitles ls takes nothing more\n",
            .set => "zigame: subtitles set takes a sound and its words (`zigame subtitles . set assets/voice/gate.wav \"The gate is open.\" speaker=Mira`)\n",
            .rm => "zigame: subtitles rm takes a sound, or speaker=<who>\n",
            .speaker => "zigame: subtitles speaker takes who it is, a colour and name= (`zigame subtitles . speaker Mira #ffd37a`)\n",
            .place => "zigame: subtitles place takes bottom or top\n",
        });
        return false;
    }
    switch (action) {
        .ls => {},
        .set => {
            request.sound = said[0];
            request.text = said[1];
        },
        .rm => {
            request.remove = true;
            if (said.len == 1) request.sound = said[0];
        },
        .speaker => {
            request.speaker = said[0];
            if (said.len == 2) request.color = said[1];
        },
        .place => request.place = std.meta.stringToEnum(api.SubtitlesPlace, said[0]),
    }
    return true;
}

fn writeText(out: *Writer, answer: *const api.Subtitles) Writer.Error!void {
    for (answer.problems) |problem| try out.print("subtitles.json: {s}\n", .{problem});
    if (answer.speakers.len > 0) try out.writeAll("speakers:\n");
    for (answer.speakers) |*speaker| try writeSpeaker(out, speaker);
    try out.print("{d} sound(s) with words, at the {s} of the window\n", .{ answer.sounds.len, @tagName(answer.place) });
    for (answer.sounds) |*sound| try writeSound(out, sound);
    if (answer.without.len > 0) try out.writeAll("without words:\n");
    for (answer.without) |path| try out.print("  {s}\n", .{path});
}

fn writeSpeaker(out: *Writer, speaker: *const api.SubtitleSpeaker) Writer.Error!void {
    try out.print("  {s:<16} {s} {s}\n", .{ speaker.speaker, speaker.color, speaker.name });
}

fn writeSound(out: *Writer, sound: *const api.SubtitleSound) Writer.Error!void {
    try out.print("  {s}{s}\n", .{ sound.sound, if (sound.missing) " (no such file yet)" else "" });
    for (sound.lines) |*line| {
        try out.print("    {d:>5.1} s  ", .{line.at});
        if (line.speaker.len > 0) try out.print("{s}: ", .{line.speaker});
        try out.writeAll(line.text);
        if (line.seconds > 0) try out.print("  ({d} s)", .{line.seconds});
        try out.writeByte('\n');
    }
}

fn writeJson(out: *Writer, answer: *const api.Subtitles) Writer.Error!void {
    var jws: std.json.Stringify = .{ .writer = out };
    jws.write(.{
        .refused = answer.refused,
        .place = @tagName(answer.place),
        .speakers = answer.speakers,
        .sounds = answer.sounds,
        .without_words = answer.without,
        .problems = answer.problems,
    }) catch return error.WriteFailed;
    try out.writeByte('\n');
}

test {
    _ = @import("subtitle_commands_tests.zig");
}
